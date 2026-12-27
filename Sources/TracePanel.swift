import Foundation

struct TracePanel: Codable {
    struct Choice: Codable {
        let id, title, subtitle: String
        let from: Int
        let to: Int?
        let revision: Int
    }
    let runs, incidents: [Choice]
    let health: String
    let healthRevision: String
    var detail: String?
    var selected: String?
    var revision: Int?
    var error: String?

    static func read(_ db: AgentStore, now: Int, previous: TracePanel?) throws -> TracePanel {
        let runs = try db.rows("""
          SELECT r.id,s.project,s.client,r.startedAt,r.endedAt,s.revision+coalesce(sum(t.revision),0)
          FROM runs r JOIN sessions s ON s.id=r.sessionID LEFT JOIN run_steps t ON t.runID=r.id
          GROUP BY r.id ORDER BY r.startedAt DESC LIMIT 50
          """).map { Choice(id:$0[0],title:$0[1],subtitle:$0[2],from:Int($0[3]) ?? 0,to:Int($0[4]),revision:Int($0[5]) ?? 0) }
        let incidents = try db.rows("""
          SELECT id,fromAt,toAt,revision,freeStart-freeEnd FROM loss_episodes ORDER BY fromAt DESC LIMIT 50
          """).map { Choice(id:$0[0],title:format(Int64($0[4]) ?? 0),subtitle:"",from:Int($0[1]) ?? 0,to:Int($0[2]),revision:Int($0[3]) ?? 0) }
        let directory = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3")
        var st = stat()
        let queueStamp = lstat(directory.path,&st) == 0 ? "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)":"none"
        let last = try db.scalar("SELECT max(rowid) FROM hook_events") ?? "0"
        let version = digest([last,queueStamp,String(now/60),runs.prefix(8).map { String($0.revision) }.joined(separator:",")])
        let health: String
        if let previous, previous.healthRevision == version { health = previous.health }
        else { health = try String(decoding:jsonBytes(db.health(days:7,now:now)),as:UTF8.self) }
        var panel = TracePanel(runs:runs,incidents:incidents,health:health,healthRevision:version)
        if let old = previous, let id = old.selected,
           let entry = (runs+incidents).first(where:{ $0.id == id }) {
            panel.selected = id
            panel.revision = old.revision
            if old.revision == entry.revision { panel.detail = old.detail; panel.error = old.error }
            else if id.hasPrefix("L_") {
                panel.detail = try String(decoding:jsonBytes(db.incidents(AgentRequest(id:id,limit:50,focus:"paths"),local:true)),as:UTF8.self)
                panel.revision = entry.revision
            } else { panel.error = dm("Es gibt eine neuere Messung. Öffne den Eintrag erneut.") }
        }
        return panel
    }

    mutating func select(_ id: String, revision expected: Int, service: StorageService) throws {
        let db = try AgentStore(service.archive.folder)
        let current = try Self.read(db,now:service.clock(),previous:nil)
        guard let entry = (current.incidents+current.runs).first(where:{ $0.id == id }), entry.revision == expected
        else { throw AgentError.conflict }
        let data: JSONObject
        if id.hasPrefix("L_") {
            data = try db.incidents(AgentRequest(id:id,limit:50,focus:"paths"),local:true)
        } else {
            data = try service.sessionReport(.run,AgentRequest(id:id),db:db).data
        }
        selected = id
        revision = expected
        detail = try String(decoding:jsonBytes(data),as:UTF8.self)
        error = nil
    }
}
