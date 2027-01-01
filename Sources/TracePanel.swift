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

    static func read(_ db: AgentStore, now: Int, previous: TracePanel?, demand: PanelDemand? = nil) throws -> TracePanel {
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
        let health: String, revision: String
        if let demand {
            health = try demand.report(db,now:now)
            revision = ""
        } else {
            let key = [String(now),try db.scalar("SELECT max(rowid) FROM hook_events") ?? "0"]
            let stamp = healthStamp(db,key)
            if let stamp,let previous,previous.healthRevision == stamp { health = previous.health }
            else { health = try String(decoding:jsonBytes(db.health(days:7,now:now)),as:UTF8.self) }
            revision = stamp == healthStamp(db,key) ? (stamp ?? ""):""
        }
        var panel = TracePanel(runs:runs,incidents:incidents,health:health,healthRevision:revision)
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
        let current = try Self.read(db,now:service.clock(),previous:nil,demand:PanelDemand())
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

/// Only the System page consumes the weekly display. Never reuse this value
/// for protection, CLI or MCP decisions. Coalesce UI ticks for at most 15 s.
final class PanelDemand {
    private var cache: PanelCoverage?
    private var last: (at:Int,text:String)?
    private(set) var refreshes = 0
    var evaluated: Int { cache?.evaluated ?? 0 }

    @discardableResult func show(_ visible: Bool) -> Bool {
        guard visible != (cache != nil) else { return false }
        cache = visible ? PanelCoverage():nil
        last = nil
        return true
    }

    func report(_ db: AgentStore,now: Int) throws -> String {
        guard let cache else { return "" }
        if let last, now >= last.at, now-last.at < 15 { return last.text }
        let text = try String(decoding:jsonBytes(db.health(days:7,now:now,cache:cache)),as:UTF8.self)
        last = (now,text)
        refreshes += 1
        return text
    }
}
