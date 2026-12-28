import Foundation

/// Shared, synthetic receipt history for the functional and cost probes.
enum HealthFixture {
    static func populate(_ db: AgentStore, now: Int, tasks: Int) throws {
        let folder = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3")
        guard let home = Archive.testLocation, isUnder(Archive.physical(folder.deletingLastPathComponent()),Archive.physical(home)),
              home.path.hasPrefix("/private/tmp/") else { throw AgentError.invalid }
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let salt = folder.appendingPathComponent("salt")
        try JSONEncoder().encode(String(repeating:"a",count:32)).write(to:salt,options:.withoutOverwriting)
        chmod(salt.path,0o600)
        HookWindow.begin(db,now:now-180)
        try db.transaction {
            for client in ["codex","claude"] {
                for n in 0..<tasks {
                    for phase in 0..<4 { try add(db,client:client,index:n,phase:phase,at:now-120+phase) }
                }
            }
        }
    }

    static func add(_ db: AgentStore, client: String, index: Int, phase: Int, at: Int, pending: Bool = false) throws {
        let key = "\(client)_\(index)", t = String(at), run = "R_"+key, session = "S_"+key
        let tool = "T_"+key
        switch phase {
        case 0:
            try db.run("INSERT INTO sessions(id,client,state,startedAt,heartbeatAt,ownerDigest,revision) VALUES(?,?,'active',?,?,'fixture',1)",[session,client,t,t])
            try db.run("INSERT INTO runs(id,sessionID,startedAt) VALUES(?,?,?)",[run,session,t])
        case 1:
            try db.run("INSERT INTO run_steps(stepID,runID,toolKey,basis,startedAt,coverage) VALUES(?,?,?,'hook',?,'missing_end')",[key,run,tool,t])
        case 2:
            try db.run("UPDATE run_steps SET endedAt=?,coverage='no_output',revision=revision+1 WHERE stepID=?",[t,key])
        default:
            try db.run("UPDATE runs SET endedAt=? WHERE id=?",[t,run])
            try db.run("UPDATE sessions SET endedAt=?,state='succeeded',revision=revision+1 WHERE id=?",[t,session])
        }
        try db.run("""
          INSERT INTO hook_events(eventID,client,clientVersion,turnKey,toolKey,phase,seq,occurredAt,receivedAt,rootKey,
            payloadDigest,sessionID,state,attempts,updatedAt) VALUES(?,?,'3.0.r51',?,?,?,?,?,?,?,'sample',?,?,0,?)
          """,[key+"_\(phase)",client,key,(1...2).contains(phase) ? tool:nil,
              ["begin","step_begin","step_end","end"][phase],String(phase+1),t,t,"root_"+client,
              session,pending ? "recorded":"acknowledged",t])
    }
}
