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

    private static func healthStamp(_ db: AgentStore,_ key: [String]) -> String? {
        let home = db.directory.deletingLastPathComponent()
        var values = key
        for path in ["agent/state.sqlite","agent/state.sqlite-wal","hooks-v3","hooks-v3/salt",
                     "hooks-v3/faults","hooks-v3/overflow","agent/hook-window-v1"] {
            var st = stat()
            guard lstat(home.appendingPathComponent(path).path,&st) == 0 else {
                if errno == ENOENT { values.append("-"); continue }
                return nil
            }
            values += [String(st.st_mode),String(st.st_dev),String(st.st_ino),String(st.st_size),
                       String(st.st_mtimespec.tv_sec),String(st.st_mtimespec.tv_nsec),
                       String(st.st_ctimespec.tv_sec),String(st.st_ctimespec.tv_nsec)]
        }
        return digest(values)
    }

    static func read(_ db: AgentStore, now: Int, previous: TracePanel?) throws -> TracePanel {
        let runs = try db.rows("""
          SELECT r.id,s.project,s.client,r.startedAt,r.endedAt,
                 s.revision+coalesce((SELECT sum(t.revision) FROM run_steps t WHERE t.runID=r.id),0)
          FROM (SELECT id,sessionID,startedAt,endedAt FROM runs WHERE sessionID IS NOT NULL
                ORDER BY startedAt DESC,id LIMIT 50) r JOIN sessions s ON s.id=r.sessionID
          ORDER BY r.startedAt DESC,r.id
          """).map { Choice(id:$0[0],title:$0[1],subtitle:$0[2],from:Int($0[3]) ?? 0,to:Int($0[4]),revision:Int($0[5]) ?? 0) }
        let incidents = try db.rows("""
          SELECT id,fromAt,toAt,revision,freeStart-freeEnd FROM loss_episodes ORDER BY fromAt DESC LIMIT 50
          """).map { Choice(id:$0[0],title:format(Int64($0[4]) ?? 0),subtitle:"",from:Int($0[1]) ?? 0,to:Int($0[2]),revision:Int($0[3]) ?? 0) }
        let last = try db.scalar("SELECT max(rowid) FROM hook_events") ?? "0"
        let changes = [last,String(now/60),runs.prefix(8).map { String($0.revision) }.joined(separator:",")]
        let before = healthStamp(db,changes)
        let health: String
        if let before, let previous, previous.healthRevision == before { health = previous.health }
        else { health = try String(decoding:jsonBytes(db.health(days:7,now:now)),as:UTF8.self) }
        let stable = before == healthStamp(db,changes) ? before:nil
        var panel = TracePanel(runs:runs,incidents:incidents,health:health,healthRevision:stable ?? "")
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
