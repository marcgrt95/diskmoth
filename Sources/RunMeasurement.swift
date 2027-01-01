import Foundation

// Single-threaded CLI wrapper only. The handler only writes a sig_atomic_t.
// A caught signal (unlike SIG_IGN) resets to default when the child execs.
private var pendingRunSignal: sig_atomic_t = 0

enum RunMeasurement {
    struct Value {
        let state: String
        var bytes: Int64?
        var identity: String?
    }

    static func roots(_ paths: [String], under root: String) throws -> [String] {
        guard (1...100).contains(paths.count) else { throw AgentError.invalid }
        var result: [String] = []
        for path in Set(paths.map(readablePath)).sorted() {
            guard validAgentPath(path), isUnder(path,root), !privateAgentPath(path),
                  Archive.physical(URL(fileURLWithPath:path)) == path else { throw AgentError.invalid }
            if !result.contains(where:{ isUnder(path,$0) }) { result.append(path) }
        }
        return result
    }

    static func measure(_ paths: [String], budget: Double = 30, cancelled: () -> Bool = { false }) -> [String:Value] {
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        var result = [String:Value]()
        for (index,path) in paths.enumerated() {
            let time = (deadline - ProcessInfo.processInfo.systemUptime) / Double(paths.count - index)
            result[path] = Value(state:"partial")
            guard time > 0, !cancelled() else { continue }
            let value = read(path,budget:time)
            if ProcessInfo.processInfo.systemUptime <= deadline { result[path] = value }
        }
        return result
    }

    private static func read(_ path: String, budget: Double) -> Value {
        var info = stat(), volume = stat()
        guard validAgentPath(path), isUnder(path,readablePath(scanRoot)),
              Archive.physical(URL(fileURLWithPath:path)) == path,
              stat(scanRoot,&volume) == 0 else { return Value(state:"partial") }
        guard lstat(path,&info) == 0 else {
            guard errno == ENOENT else { return Value(state:"denied") }
            var parent = (path as NSString).deletingLastPathComponent
            while parent != "/", lstat(parent,&info) != 0 {
                guard errno == ENOENT else { return Value(state:"denied") }
                parent = (parent as NSString).deletingLastPathComponent
            }
            guard info.st_dev == volume.st_dev, info.st_mode & S_IFMT == S_IFDIR,
                  access(parent,X_OK) == 0, Archive.physical(URL(fileURLWithPath:parent)) == parent else {
                return Value(state:"partial")
            }
            return Value(state:"absent",bytes:0)
        }
        guard info.st_dev == volume.st_dev else { return Value(state:"partial") }
        let identity = "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        if info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_blocks <= Int64.max / 512 {
            return Value(state:"present",bytes:info.st_blocks * 512,identity:identity)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, let initial = DirectoryStamp.read(path) else { return Value(state:"partial") }
        var options = ScanOptions(root:path)
        options.includeRoot = true
        options.totalsOnly = true
        options.budget = budget
        options.stall = min(8,budget)
        guard let scan = try? inventory(options), !scan.incomplete, scan.vanished == 0 else { return Value(state:"partial") }
        guard scan.deniedCount == 0 else { return Value(state:"denied") }
        guard DirectoryStamp.read(path) == initial else { return Value(state:"replaced") }
        return Value(state:"present",bytes:scan.visible,identity:identity)
    }

    struct Samples {
        let start: Int64?
        var minimum: Int64?
        var count: Int
        var maxGap: Int
        var last: Int
        var io: UInt64?
        var peak: Int64? { start.flatMap { initial in minimum.map { max(0,initial - $0) } } }

        mutating func add(_ free: Int64?, at: Int) {
            guard let free, free >= 0 else { return }
            maxGap = max(maxGap, at < last ? 16 : at - last)
            minimum = min(minimum ?? free,free)
            count += 1
            last = at
        }
    }
}

extension AgentStore {
    func samples(_ run: String) throws -> RunMeasurement.Samples {
        guard let row = try rows("SELECT freeStart,freeMinimum,sampleCount,maxGap,coalesce(sampledAt,startedAt),ioBytes FROM runs WHERE id=?", [run]).first,
              let count = Int(row[2]), let gap = Int(row[3]), let last = Int(row[4]) else { throw AgentError.store }
        return RunMeasurement.Samples(start:Int64(row[0]),minimum:Int64(row[1]),count:count,maxGap:gap,last:last,io:UInt64(row[5]))
    }

    // A wrapper already samples every five seconds. Fill only longer gaps in
    // live sessions, without renewing a heartbeat or claiming process ownership.
    func sampleActive(free: Int64, at: Int) throws {
        let ids = try rows("""
            SELECT r.id FROM runs r JOIN sessions s ON s.id=r.sessionID
            WHERE r.endedAt IS NULL AND s.state='active' AND r.sampledAt<=?
            AND s.heartbeatAt>=? ORDER BY r.sampledAt LIMIT 32
            """,[String(at-5),String(at-300)])
        guard !ids.isEmpty else { return }
        try transaction {
            for row in ids { try updateSample(row[0],free:free,at:at,written:nil,minimumGap:5) }
        }
    }

    func sample(_ run: String, free: Int64?, at: Int, written: UInt64?, minimumGap: Int = 0) throws {
        try transaction { try updateSample(run,free:free,at:at,written:written,minimumGap:minimumGap) }
    }

    private func updateSample(_ run: String, free: Int64?, at: Int, written: UInt64?, minimumGap: Int) throws {
        var values = try samples(run)
        if minimumGap > 0 && at-values.last < minimumGap { return }
        values.add(free,at:at)
        try self.run("""
            UPDATE runs SET freeMinimum=?,sampleCount=?,maxGap=?,sampledAt=?,ioBytes=coalesce(?,ioBytes)
            WHERE id=? AND endedAt IS NULL
            """,[values.minimum.map(String.init),String(values.count),String(values.maxGap),String(values.last),
                 written.map(String.init),run])
    }
}

extension StorageService {
    /// Only the local CLI calls this function. MCP has no command parameter.
    func instrument(_ child: [String], args: AgentRequest, paths: [String], json: Bool) throws -> Int32 {
        let db = try AgentStore(archive.folder,write:true)
        let proof = randomID("") + randomID("")
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/env")
        process.arguments = child
        if json { process.standardOutput = FileHandle.standardError }
        let done = DispatchSemaphore(value:0)
        process.terminationHandler = { _ in done.signal() }
        pendingRunSignal = 0
        let previous = [SIGINT,SIGTERM,SIGHUP].map { number in
            (number,Darwin.signal(number,{ pendingRunSignal = $0 }))
        }
        defer { for (number,handler) in previous { Darwin.signal(number,handler) } }
        var session = try startSession(args,db:db,proof:proof,paths:paths)
        try? RecordedTool.save(child,run:session.runID,db:db)
        let load = HealthReport(folder:archive.folder,now:clock())
        if load.frame?.advice == "wait" || load.frame?.advice == "limit", load.state == "current" {
            let message = dm("Prüfe vor dem nächsten großen Build die Systemlast erneut mit `\(HealthReport.executable) agent health --json`. Lass laufende Arbeiten weiterlaufen.")
            try? FileHandle.standardError.write(contentsOf:Data((message + "\n").utf8))
        }
        let plan = try? beforeBuild(session,db:db)
        let note = plan?.message ?? dm("Bedarf unbekannt.")
        let gap = plan?.shortfall.map { shortfall in
            guard shortfall > 0 else { return "" }
            return plan?.target == nil ? dm(" Voraussichtlich fehlen \(format(shortfall)) für den Lauf.")
                : dm(" Bis zum Ziel fehlen voraussichtlich \(format(shortfall)).")
        } ?? ""
        try? FileHandle.standardError.write(contentsOf:Data(("DiskMoth · " + note + gap + "\n").utf8))
        if let reusable = plan?.reuse, !reusable.isEmpty {
            try? FileHandle.standardError.write(contentsOf:Data(dm("DiskMoth · Bestehende Builds im Projekt prüfen. Details über agent preflight.\n").utf8))
        }
        var warned = Set<String>()
        if pendingRunSignal != 0 {
            let code = 128 + pendingRunSignal
            _ = try finishSession(session,db:db,outcome:"cancelled")
            return code
        }
        do { try process.run() }
        catch {
            _ = try? finishSession(session,db:db,outcome:"failed")
            return 127
        }
        var beat = clock(), next = beat + 5
        var forwarded: Int32 = 0
        let childID = process.processIdentifier
        let childStart = SessionGuard.processStart(childID)
        while done.wait(timeout:.now() + .milliseconds(100)) == .timedOut {
            let sig = pendingRunSignal
            if sig != 0, forwarded == 0, process.isRunning, SessionGuard.processStart(childID) == childStart {
                forwarded = sig
                _ = kill(childID,sig)
            }
            let at = clock()
            if at >= next || at < next - 5 {
                var usage = rusage_info_v2()
                let read = read_process_usage(childID,&usage) == 0 && String(usage.ri_proc_start_abstime) == childStart
                let freeNow = capacityReading()
                for warning in (try? BuildBudget.warnings(db,free:freeNow,run:session.runID)) ?? [] where warned.insert(warning.reason).inserted {
                    try? FileHandle.standardError.write(contentsOf:Data(("DiskMoth · "+warning.message+dm(" Ursache offen.\n")).utf8))
                }
                try? db.sample(session.runID,free:freeNow,at:at,written:read ? usage.ri_diskio_byteswritten:nil)
                next = at + 5
            }
            if at - beat >= 60 {
                do {
                    session = try db.session(session.id,proof:proof)
                    try heartbeat(session,db:db)
                    beat = at
                } catch { beat = at - 55 }
            }
        }
        let signalled = process.terminationReason == .uncaughtSignal
        let code = (signalled ? 128 : 0) + process.terminationStatus
        let outcome = signalled || forwarded != 0 ? "cancelled" : code == 0 ? "succeeded" : "failed"
        // A newly created, explicit output is observable even when the caller
        // does not register it. Never claim pre-existing folders or source trees.
        var registrationFailed = false
        do {
            let newRoots = try db.rows("""
                SELECT path FROM run_roots WHERE runID=? AND beforeState='absent' AND source<>'shared'
                """,[session.runID])
            for row in newRoots {
                let path = row[0]
                guard !privateAgentPath(path), let stamp = ArtifactStamp.read(path), stamp.directory else { continue }
                let review = (path as NSString).deletingLastPathComponent == session.root + "/review"
                let leaf = (path as NSString).lastPathComponent
                let kind: String
                if review {
                    let app = try FileManager.default.contentsOfDirectory(atPath:path).contains { $0.lowercased().hasSuffix(".app") }
                    guard app || outcome == "succeeded" else { continue }
                    kind = app ? "test-export":"review-evidence"
                } else if outcome != "succeeded" { continue }
                else if path.hasSuffix("/game/.godot/imported") { kind = "import-cache" }
                else if leaf == "builds" || leaf.hasSuffix(".app") { kind = "test-export" }
                else if ["node_modules",".next",".build"].contains(leaf) { kind = "package-cache" }
                else { continue }
                let input = ArtifactInput(path:path,kind:kind,purpose:session.task,retain:review ? "until-review":"until-finish")
                // Heartbeats advance the revision. Reacquire ownership and the
                // current revision before each registration, including long runs.
                do {
                    let current = try db.session(session.id,proof:proof)
                    _ = try registerArtifacts(current,db:db,args:AgentRequest(artifacts:[input]),observedOnly:!review)
                } catch { registrationFailed = true }
            }
        } catch { registrationFailed = true }
        if registrationFailed {
            try? FileHandle.standardError.write(contentsOf:Data(dm("DiskMoth · Nicht alle Ausgaben konnten registriert werden. Bitte einzeln prüfen.\n").utf8))
        }
        let report = AgentResponse.envelope(clock()) {
            var result = try finishSession(db.session(session.id,proof:proof),db:db,outcome:outcome)
            if registrationFailed { result.warnings.append("registration_incomplete") }
            return result
        }
        if json, let data = try? jsonBytes(report.object) {
            try? FileHandle.standardOutput.write(contentsOf:data + Data([10]))
        } else {
            let data = report.object["data"] as? JSONObject
            let growth = (data?["comparableGrowth"] as? Int64).map { format($0,signed:true) } ?? dm("offen")
            let peak = (data?["observedPeak"] as? Int64).map { format($0) } ?? dm("offen")
            print(dm("DiskMoth · \(session.runID) · \(outcome) · Pfade \(growth) · Beobachtete Untergrenze der Spitze am Container \(peak)"))
            print(dm("Details mit agent summary --session \(session.id) --json"))
        }
        return code
    }
}
