import Foundation

@main
struct PanelIO {
    static func usage() -> rusage_info_v2 {
        var info = rusage_info_v2()
        precondition(read_process_usage(getpid(),&info) == 0)
        return info
    }

    static func main() throws {
        guard let home = Archive.testLocation,home.path.hasPrefix("/private/tmp/dm-panel-io.") else { throw AgentError.invalid }
        precondition(install_panel_probe() == 0)
        _ = try Archive(home)
        let db = try AgentStore(home,write:true), now = 3_000_000
        try HealthFixture.populate(db,now:now,tasks:500)
        // 1,000 sessions, 33 tools per session, mixed versions across the update.
        try db.transaction {
            try db.run("UPDATE hook_events SET seq=68 WHERE phase='end'")
            try db.run("UPDATE hook_events SET occurredAt=occurredAt-300,clientVersion='3.0.r54' WHERE rowid<=2000")
            for n in 1...32 {
                try db.run("""
                    INSERT INTO run_steps(stepID,runID,toolKey,basis,startedAt,endedAt,coverage)
                    SELECT stepID||':\(n)',runID,toolKey||':\(n)',basis,startedAt,endedAt,coverage
                    FROM run_steps WHERE instr(stepID,':')=0
                    """)
                try db.run("""
                    INSERT INTO hook_events(eventID,client,clientVersion,turnKey,toolKey,phase,seq,occurredAt,receivedAt,rootKey,payloadDigest,sessionID,state,attempts,updatedAt)
                    SELECT eventID||':\(n)',client,clientVersion,turnKey,toolKey||':\(n)',phase,seq+\(n*2),occurredAt,receivedAt,rootKey,payloadDigest,sessionID,state,attempts,updatedAt
                    FROM hook_events WHERE seq IN (2,3)
                    """)
            }
            try db.run("UPDATE run_steps SET startedAt=startedAt-300,endedAt=endedAt-300 WHERE runID LIKE 'R_codex%'")
        }
        let reader = try AgentStore(home)
        let count = try reader.scalar("SELECT count(*) FROM hook_events")
        precondition(count == "68000")
        let demand = PanelDemand()
        var old: TracePanel?, panel: TracePanel?
        var totals = [String:UInt64]()
        func measured(_ name: String,_ body: () throws -> Void) rethrows {
            let start = usage(), before = panel_bytes()
            try body()
            let end = usage(), delta = panel_bytes()-before
            totals[name,default:0] += delta
            print(name,"temp",delta,"process",end.ri_diskio_byteswritten-start.ri_diskio_byteswritten,
                  "footprint",end.ri_phys_footprint,"batches",demand.evaluated)
            fflush(stdout)
        }
        func compare(_ t: Int) throws {
            try measured("full") { old = try TracePanel.read(reader,now:t,previous:old) }
            try measured("system") { panel = try TracePanel.read(reader,now:t,previous:panel,demand:demand) }
            precondition(old!.health == panel!.health,"report mismatch at \(t)")
        }
        func hidden(_ t: Int) throws {
            let n = demand.refreshes
            try measured("hidden") { panel = try TracePanel.read(reader,now:t,previous:panel,demand:demand) }
            precondition(panel!.health.isEmpty && demand.refreshes == n)
        }
        try hidden(now)
        demand.show(true)
        try compare(now)
        let first = demand.evaluated
        try compare(now)
        try compare(now+60)
        precondition(first > 0 && first == demand.evaluated)
        try db.run("UPDATE sessions SET revision=revision+1 WHERE id='S_codex_0'")
        try compare(now+80)
        precondition(first == demand.evaluated)
        for i in 0..<4 {
            try HealthFixture.add(db,client:"claude",index:501,phase:i,at:now-10+i)
            try compare(now+100+i*20)
        }
        precondition(demand.evaluated <= first+4)
        try db.run("UPDATE hook_events SET code='baseline_missing' WHERE eventID='claude_501_1'")
        try compare(now+180)
        try db.run("UPDATE hook_events SET code=NULL WHERE eventID='claude_501_1'")
        try compare(now+200)
        demand.show(false)
        try hidden(now+220)
        demand.show(true)
        try compare(now+240)
        try db.run("UPDATE hook_events SET sessionID=NULL WHERE eventID='claude_501_2'")
        try compare(now+260)
        try db.run("UPDATE hook_events SET sessionID='S_claude_501' WHERE eventID='claude_501_2'")
        try compare(now+280)
        try compare(now+604800-419)
        try compare(now+604800)
        precondition(totals["hidden"] == 0)
        precondition(totals["full"]! > 0 && totals["system"]! < totals["full"]! / 5)
        print("68k parity",totals)
    }
}
