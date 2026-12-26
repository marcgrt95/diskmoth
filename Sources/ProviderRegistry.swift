import Foundation

extension ProviderRegistry {
    static func latest(_ p: LocalProvider,_ db: AgentStore) throws -> ProviderReading? {
        guard let value = try db.scalar("SELECT evidence FROM provider_readings WHERE providerID=? AND ruleVersion=? ORDER BY capturedAt DESC,rowid DESC LIMIT 1",[p.id,String(p.ruleVersion)]) else { return nil }
        return try decoded(ProviderReading.self,value)
    }

    @discardableResult
    static func save(_ r: ProviderReading,_ db: AgentStore,request: String? = nil) throws -> String {
        guard let version = all.first(where:{$0.id==r.providerID})?.ruleVersion else { throw AgentError.invalid }
        let id = randomID("reading_")
        try db.run("""
          INSERT INTO provider_readings VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
          """,[id,r.providerID,r.subjectID,r.generation,r.version,String(version),String(r.at),String(r.at+1800),r.basis,r.state,
               r.allocatedBytes.map(String.init),r.appReportedBytes.map(String.init),r.reclaimableBytes.map(String.init),
               r.settingValue.map(String.init),r.fingerprint,try encoded(r),r.reason,request])
        return id
    }

    // One inventory pass per scan, never on a summary read. A manual receipt remains independently accessible.
    static func record(_ scan: Scan,_ db: AgentStore,archive: Archive) throws {
        for p in all {
            if let last = try latest(p,db), last.at >= scan.at { continue }
            var r = p.inspect(scan.entries,at:scan.at,subject:subject(p,db),activity:nil)
            if p.id == "clients" { enrich(&r,scan:scan,archive:archive) }
            try db.transaction {
                if let last = try latest(p,db), last.at >= scan.at { return }
                try save(r,db)
            }
        }
    }

    static func report(_ db: AgentStore,_ a: AgentRequest,service: StorageService,refresh: Bool) throws -> AgentResponse {
        let now = service.clock()
        let providers = all.filter { p in
            (a.kind == nil || a.kind == p.id) && (a.id ?? a.subjectID ?? subject(p,db)) == subject(p,db)
        }
        guard let first = providers.first else { throw AgentError.invalid }
        var replay: ProviderReading?
        if refresh {
            guard let request = a.requestID, let key = a.subjectID, providers.count == 1 else { throw AgentError.invalid }
            if let value = try db.scalar("SELECT evidence FROM provider_readings WHERE requestID=?",[request]) {
                let prior = try decoded(ProviderReading.self,value)
                guard prior.subjectID == key else { throw AgentError.conflict }
                replay = prior
            } else {
                let scan = service.view().scan
                let entries = scan?.entries.filter { first.match($0.path) != nil } ?? []
                let activity = Activity.capture(under:Array(entries.prefix(128).map(\.path)),deadline:Date().addingTimeInterval(1))
                var reading = first.inspect(entries,at:now,subject:key,activity:activity)
                enrich(&reading,scan:scan,archive:service.archive,activity:activity)
                probe(first,&reading,entries:entries)
                guard service.beginCommit() else { throw AgentError.timeout }
                try db.transaction {
                    if let prior = try db.scalar("SELECT evidence FROM provider_readings WHERE requestID=?",[request]) {
                        reading = try decoded(ProviderReading.self,prior)
                        guard reading.subjectID == key else { throw AgentError.conflict }
                    } else { try save(reading,db,request:request) }
                }
                replay = reading
            }
        }
        let details = providers.count == 1
        let rows: [JSONObject] = try providers.map { p in
            let key = subject(p,db)
            var r = try replay ?? latest(p,db) ?? ProviderReading(providerID:p.id,subjectID:key,at:0)
            if r.basis=="user_report", let prior = try db.scalar("""
                SELECT evidence FROM provider_readings WHERE subjectKey=? AND ruleVersion=? AND basis='filesystem'
                ORDER BY capturedAt DESC,rowid DESC LIMIT 1
                """,[key,String(p.ruleVersion)]) {
                let disk = try decoded(ProviderReading.self,prior)
                r.allocatedBytes=disk.allocatedBytes; r.inventoryAt=disk.inventoryAt ?? disk.at; r.components=disk.components
            }
            if replay == nil && r.at > 0 && (now > r.at+1800 || now < r.at) {
                r.state = "unknown"; r.reason = "expired"; r.reclaimableBytes = nil
            }
            var row: JSONObject = ["providerID":p.id,"subjectID":key,"title":p.title,"detail":p.detail,
                "observedAt":nullable(r.at == 0 ? nil:r.at),"basis":r.basis,"state":r.state,"reasonCode":r.reason,
                "allocatedBytes":nullable(r.allocatedBytes),"appReportedBytes":nullable(r.appReportedBytes),
                "reclaimableBytes":nullable(r.reclaimableBytes)]
            if details {
                row["inventoryAt"] = nullable(r.inventoryAt ?? (r.basis=="filesystem" && r.at>0 ? r.at:nil))
                row["quality"] = r.allocatedBytes==nil && r.appReportedBytes==nil && r.reclaimableBytes==nil ? "unknown":"measured"
                row["guidance"] = p.guidance(r)
                row["stepsAllowed"] = p.id=="lightroom" ? ["open_preferences","remeasure"] :
                    ["models","packages","docker"].contains(p.id) ? ["inspect_versions","remeasure"]:["remeasure"]
                row["inventoryCurrent"] = r.inventoryAt.map { $0<=now && now-$0<=1800 } ?? false
                row["components"] = r.components
                row["evidence"] = r.evidence
                row["precisionBytes"] = nullable(r.precisionBytes)
                row["version"] = nullable(r.version)
                row["limitBytes"] = nullable(r.settingValue)
                if let action = try db.scalar("SELECT actionID FROM provider_steps WHERE subjectKey=? ORDER BY rowid DESC LIMIT 1",[key]) {
                    row["actionID"] = action
                    row["steps"] = try db.providerSteps(action)
                    if r.basis != "user_report",let text = try db.scalar("""
                      SELECT b.evidence FROM provider_steps s JOIN provider_readings b ON b.id=coalesce(s.afterID,s.beforeID)
                      WHERE actionID=? LIMIT 1
                      """,[action]) {
                        let manual = try decoded(ProviderReading.self,text)
                        row["manualAt"]=manual.at
                        row["manualCurrent"]=manual.at<=now && now-manual.at<=1800
                        row["precisionBytes"]=nullable(manual.precisionBytes)
                        row["limitBytes"]=nullable(manual.settingValue)
                        row["manualCacheBytes"]=nullable(manual.appReportedBytes)
                    }
                }
            }
            return row
        }
        var body = try page(rows,request:a,binding:digest([db.archiveID,try jsonBytes(rows).base64EncodedString()]),token:LocalToken(db.secret)) { $0 }
        let row = rows[0], id = subject(first,db)
        body["decision"] = details ? Decision.make(id,row["observedAt"] as? Int,row["state"] as! String,row["reasonCode"] as! String,
            row["guidance"] as! String,row,next:(row["actionID"] as? String).flatMap { Decision.read(.receipt,["id":$0]) }) :
            Decision.make("providers",rows.compactMap{$0["observedAt"] as? Int}.max(),"overview","managed",dm("App-Angaben zählen getrennt von geprüften Löschvorschlägen."),["count":rows.count])
        return AgentResponse(body)
    }

    static func lightroom(_ db: AgentStore,key: String,cache: Int64?,limit: Int64?,expected: Int64?,
                          prior: String?,now: Int,free: Int64?,reopened: Bool) throws {
        let p = all[0]
        guard key == subject(p,db), [cache,limit,expected].compactMap({$0}).allSatisfy({ (0...1_000_000*gb).contains($0) }) else { throw AgentError.invalid }
        var r = ProviderReading(providerID:p.id,subjectID:key,at:now,state:"available",basis:"user_report",reason:"manual")
        r.appReportedBytes = cache; r.settingValue = limit; r.precisionBytes = gb/10
        let action = prior ?? randomID("photo_")
        r.actionID = action
        try db.transaction {
            let open = try db.scalar("SELECT actionID FROM provider_steps WHERE subjectKey=? AND state='waiting'",[key])
            guard open == prior else { throw AgentError.conflict }
            if prior == nil {
                guard (limit == nil)==(expected == nil),cache != nil || limit != nil else { throw AgentError.invalid }
                let before = try save(r,db)
                for op in ["cache","limit"] where op == "cache" ? cache != nil:limit != nil {
                    try db.run("INSERT INTO provider_steps(stepID,providerID,subjectKey,actionID,operation,expectedValue,beforeID,state,updatedAt) VALUES(?,?,?,?,?,?,?,'waiting',?)",
                        [randomID("step_"),p.id,key,action,op,op=="cache" ? "0":expected.map(String.init),before,String(now)])
                }
            } else {
                let steps = try db.rows("SELECT stepID,operation,expectedValue,evidence FROM provider_steps JOIN provider_readings ON id=beforeID WHERE actionID=? AND provider_steps.state='waiting'",[action])
                guard !steps.isEmpty,reopened,steps.allSatisfy({ $0[1]=="cache" ? cache != nil:limit != nil }) else { throw AgentError.conflict }
                for step in steps {
                    let before = try decoded(ProviderReading.self,step[3])
                    let state = p.verify(step[1],expected:Int64(step[2])!,before:before,after:r)
                    r.steps[step[1]] = state
                    if step[1] == "limit" { r.reason = state }
                }
                let after = try save(r,db)
                for step in steps {
                    try db.run("UPDATE provider_steps SET state=?,checkedAt=?,afterID=?,updatedAt=?,revision=revision+1 WHERE stepID=?",
                               [r.steps[step[1]],String(now),after,String(now),step[0]])
                }
            }
            try db.reading(action,phase:prior == nil ? "before":"after",at:now,free:free)
        }
    }
}

extension AgentStore {
    func providerSteps(_ id: String) throws -> [JSONObject] {
        try rows("""
          SELECT stepID,operation,expectedValue,s.state,b.evidence,a.evidence FROM provider_steps s
          JOIN provider_readings b ON b.id=s.beforeID LEFT JOIN provider_readings a ON a.id=s.afterID
          WHERE actionID=? ORDER BY operation
          """,[id]).map { r in
            func amount(_ json: String) -> Int64? {
                guard let item = try? decoded(ProviderReading.self,json) else { return nil }
                return r[1]=="cache" ? item.appReportedBytes:item.settingValue
            }
            return ["stepID":r[0],"operation":r[1],"expectedBytes":nullable(Int64(r[2])),"state":r[3],
                    "beforeBytes":nullable(amount(r[4])),"afterBytes":nullable(amount(r[5]))]
        }
    }

    func providerReceipt(_ id: String) throws -> JSONObject {
        let steps = try providerSteps(id)
        guard !steps.isEmpty else { throw AgentError.invalid }
        let points: [JSONObject] = try rows("SELECT phase,observedAt,freeBytes FROM action_readings WHERE actionID=? ORDER BY observedAt,rowid",[id]).map {
            ["phase":$0[0],"at":nullable(Int($0[1])),"freeBytes":nullable(Int64($0[2]))]
        }
        let waiting = steps.contains { $0["state"] as? String == "waiting" }
        let net = (points.first?["freeBytes"] as? Int64).flatMap { first in (points.last?["freeBytes"] as? Int64).map { $0-first } }
        let state = waiting ? "waiting":steps.allSatisfy { $0["state"] as? String == "applied" } ? "applied":"partial"
        let check = !waiting && points.count == 2 ? (points.last?["at"] as? Int).map{$0+300}:nil
        let fields: JSONObject = ["actionID":id,"basis":"user_report","netFreeDeltaBytes":nullable(waiting ? nil:net),"steps":steps]
        return ["decision":Decision.make(id,points.last?["at"] as? Int,state,"user_report",dm("Foto-Cache und Limit laut manueller Ablesung."),fields,check:check),
                "actionID":id,"items":steps,"total":steps.count,"readings":points,"steps":steps,"netFreeDeltaBytes":nullable(waiting ? nil:net)]
    }
}

extension ProviderRegistry {
    // A user-selected Docker context can point off this Mac. Pin both the executable and the socket.
    static func dockerReport() -> String? {
        guard Archive.testLocation == nil else { return nil }
        let path = "/Applications/Docker.app/Contents/Resources/bin/docker"
        let socket = NSHomeDirectory()+"/.docker/run/docker.sock"
        var st = stat()
        guard lstat(socket,&st)==0, st.st_mode & S_IFMT == S_IFSOCK, st.st_uid == getuid(),
              let cli = execute(path,["--host","unix://"+socket,"system","df","--format",dm("{{.Type}}: {{.Size}}, davon freigebbar {{.Reclaimable}}")],
                timeout:3,cwd:"/",outputLimit:1048576,environment:["HOME":"/var/empty","PATH":"/usr/bin:/bin","DOCKER_CONFIG":"/var/empty"],clean:true),
              cli.status == 0, let data = String(data:cli.output,encoding:.utf8) else { return nil }
        return validatedDocker(data)
    }

    static func validatedDocker(_ raw: String) -> String? {
        let lines = raw.split(separator:"\n").map(String.init)
        guard lines.count == 4, Set(lines.map { String($0.prefix(while:{$0 != ":"})) }) == ["Images","Containers","Local Volumes","Build Cache"],
              lines.allSatisfy({ $0.range(of:#"^[A-Za-z ]+: \d+(\.\d+)?\s*[kMGTPE]?B, davon freigebbar \d+(\.\d+)?\s*[kMGTPE]?B( \(\d+%\))?$"#,options:.regularExpression) != nil }) else { return nil }
        return lines.joined(separator:" · ")
    }

    static func probe(_ p: LocalProvider,_ r: inout ProviderReading,entries: [Entry]) {
        if p.id == "docker" {
            let report = dockerReport()
            let status = SearchHistory.docker(report)
            r.reason = status.state
            guard let report else { r.state = "unavailable"; return }
            r.state = "available"; r.basis = "local_cli"; r.evidence = report.components(separatedBy:" · ")
            if status.state == "nothing_recoverable" { r.reclaimableBytes = 0 }
        }
        if p.id == "models" {
            let deadline = Date().addingTimeInterval(1)
            for entry in entries.prefix(20) where entry.path.hasSuffix("/huggingface/hub") {
                if let info = modelLinks(entry.path,deadline:deadline) { r.evidence.append(info) }
                else { r.reason = "partial" }
            }
        }
        if p.id == "chrome" || p.id == "lightroom" {
            let name = p.id=="chrome" ? "Google Chrome":"Adobe Lightroom/Adobe Lightroom"
            if Archive.testLocation == nil, let bundle = Bundle(path:"/Applications/"+name+".app"),
               bundle.bundleIdentifier == (p.id=="chrome" ? "com.google.Chrome":"com.adobe.lightroomCC") {
                r.version = bundle.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String
                if p.id=="chrome" && !(110...160).contains(Int(r.version?.split(separator:".").first ?? "") ?? 0) {
                    r.state = "unsupported_version"; r.reason = r.state
                }
            }
        }
    }

    // Only read local names and link targets. Never open a model, hydrate a placeholder or follow a snapshot link.
    static func modelLinks(_ root: String,deadline: Date) -> String? {
        let fm = FileManager.default
        func names(_ path: String) -> [String]? {
            var st = stat()
            guard Date()<deadline, let stamp = ArtifactStamp.read(path), stamp.directory,
                  lstat(path,&st)==0, local_data(&st) != 0, let values = try? fm.contentsOfDirectory(atPath:path), values.count <= 2000 else { return nil }
            return values
        }
        guard let models = names(root) else { return nil }
        var revisions = 0, partial = 0, refs = [String:Set<String>]()
        for m in models where m.hasPrefix("models--") {
            let path = root+"/"+m
            guard let blobs = names(path+"/blobs"),let ids = names(path+"/snapshots") else { return nil }
            partial += blobs.filter { $0.hasSuffix(".incomplete") }.count
            for key in ids {
                let snapshot = path+"/snapshots/"+key
                guard let files = names(snapshot) else { return nil }
                revisions += 1
                for file in files {
                    guard Date()<deadline, let link = try? fm.destinationOfSymbolicLink(atPath:snapshot+"/"+file),
                          link.hasPrefix("../../blobs/"), blobs.contains(String(link.dropFirst(12))) else { return nil }
                    refs[m+link,default:[]].insert(key)
                }
            }
        }
        return dm("\(revisions) Revisionen · \(refs.values.filter{$0.count>1}.count) gemeinsame Blobs · \(partial) unvollständig")
    }
}
