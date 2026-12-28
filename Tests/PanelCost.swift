import Foundation

@main
struct PanelCost {
    static func time(_ id: clockid_t) -> Double {
        var t = timespec()
        precondition(clock_gettime(id,&t)==0)
        return Double(t.tv_sec)*1e3 + Double(t.tv_nsec)/1e6
    }
    static func main() throws {
        guard let home = Archive.testLocation,home.path.hasPrefix("/private/tmp/dm-panel-cost.") else { throw AgentError.invalid }
        let db = try AgentStore(home,write:true), now = epoch()
        try HealthFixture.populate(db,now:now,tasks:2500)
        let reader = try AgentStore(home)
        var previous: TracePanel?
        var rows = [[String:Double]]()
        let current = CommandLine.arguments.last=="new"
        var expected = 20000
        func publish(_ group: Int, _ measure: Bool) throws {
            let start = time(CLOCK_MONOTONIC_RAW), cpu = time(CLOCK_PROCESS_CPUTIME_ID)
            let panel = try TracePanel.read(reader,now:now,previous:previous)
            let cost = time(CLOCK_PROCESS_CPUTIME_ID)-cpu, duration = time(CLOCK_MONOTONIC_RAW)-start
            if measure { rows.append(["changed":Double(group),"cpu":cost,"wall":duration]) }
            if current {
                let h = try JSONSerialization.jsonObject(with:Data(panel.health.utf8)) as! JSONObject
                let clients = (h["sinceUpdate"] as! JSONObject)["clients"] as! [JSONObject]
                precondition(clients.reduce(0){$0+($1["acknowledged"] as! Int)}==expected)
            }
            previous = panel
        }
        for i in 0..<54 {
            try db.transaction {
                try HealthFixture.add(db,client:"codex",index:2500+i/4,phase:i%4,at:now-60+i)
            }
            expected += 1
            try publish(1,i>=4)
            try publish(0,i>=4)
        }
        try db.transaction { try HealthFixture.add(db,client:"codex",index:2513,phase:2,at:now-2,pending:true) }
        try publish(1,false)
        try db.run("UPDATE hook_events SET state='acknowledged' WHERE state='recorded'")
        expected += 1
        try publish(1,false)
        print(String(decoding:try JSONEncoder().encode(rows),as:UTF8.self))
    }
}
