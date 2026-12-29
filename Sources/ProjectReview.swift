import Foundation
import CryptoKit
import ImageIO

/// Separate, bounded evidence for a project owner. Never a deletion capability.
struct ProjectReview: Codable {
    struct Finding: Codable {
        let path, proof: String
        let keep: String?
        let privateBytes: Int64?
        let hold: String?
        var next: String?
    }
    var findings = [Finding]()
    var hookGap = false
    var partial = false
    var inspected = 0
    var skippedTrees = 0
    var heldApps = 0
    var needingProof = 0
    var scopedSessions = 0
    var next = "check_project_references"
    var requiresProjectReview = true

    static func place(_ path: String) -> String? {
        guard validAgentPath(path), !privateAgentPath(path), let root = ProjectRoot(path),
              ["review","builds"].contains(where:{ isUnder(path,root.path+"/"+$0) }),
              StackGate.outside(path) == nil, ArtifactStamp.read(path) != nil else { return nil }
        return root.path
    }

    /// Historical runners sometimes left a raster receipt instead of a session.
    /// A matching channel count is a lead only. Never infer origin or permission.
    static func rasterReceipt(_ path: String) -> Bool {
        let log = (path as NSString).deletingLastPathComponent+"/log.txt"
        guard let stamp = ArtifactStamp.read(log), !stamp.directory,
              let data = LegacyRunInspector.small(log,limit:64*1024),
              let text = String(data:data,encoding:.utf8), text.hasPrefix("Raster "),
              let first = text.split(separator:" ").dropFirst().first else { return false }
        let dimensions = first.split(separator:"x").compactMap { Int($0) }
        guard dimensions.count == 2, dimensions.allSatisfy({ (1...100000).contains($0) }),
              text.split(separator:"\n").contains(Substring("TIFF exakt "+String(3*dimensions[0]*dimensions[1]))) else { return false }
        return true
    }

    /// The caller already proved ownership of the session. A declaration covers
    /// exactly one newly created synthetic export, never a folder of images.
    static func synthetic(_ path: String, since: Double) -> Bool {
        guard place(path) != nil, let stamp = ArtifactStamp.read(path), !stamp.directory,
              stamp.created >= since, ["tif","tiff"].contains((path as NSString).pathExtension.lowercased()),
              let image = CGImageSourceCreateWithURL(URL(fileURLWithPath:path) as CFURL,nil),
              CGImageSourceGetType(image) as String? == "public.tiff", CGImageSourceGetCount(image) == 1,
              CGImageSourceGetStatus(image) == .statusComplete,
              let fields = CGImageSourceCopyPropertiesAtIndex(image,0,nil) as? [String:Any],
              fields[kCGImagePropertyGPSDictionary as String] == nil else { return false }
        let tiff = fields[kCGImagePropertyTIFFDictionary as String] as? [String:Any]
        let exif = fields[kCGImagePropertyExifDictionary as String] as? [String:Any]
        guard tiff?[kCGImagePropertyTIFFMake as String] == nil, tiff?[kCGImagePropertyTIFFModel as String] == nil,
              exif?[kCGImagePropertyExifDateTimeOriginal as String] == nil else { return false }
        return ArtifactStamp.read(path)?.generation == stamp.generation
    }

    static func declaration(_ path: String, db: AgentStore) throws -> Bool {
        guard let stamp = ArtifactStamp.read(path), let root = place(path) else { return false }
        let rows = try db.rows("""
            SELECT a.generation,x.sessionID,s.state,x.evidenceKind,x.purpose,x.kind,x.retain,
                   a.retain,a.reviewState,t.canonicalPath
            FROM artifacts a JOIN artifact_sources x ON x.artifactID=a.id
            JOIN sessions s ON s.id=x.sessionID JOIN session_roots t ON t.sessionID=s.id
            WHERE a.canonicalPath=? AND a.replacedAt IS NULL
            """,[path])
        guard rows.count == 1, let r = rows.first, r[0] == stamp.generation,
              r[2] == "succeeded", r[3] == "declared", r[4] == "synthetic-tiff-v1",
              r[5] == "review-evidence", r[6] == "until-finish", r[7] == r[6],
              r[8] == "released", r[9] == root else { return false }
        let session = try db.session(r[1])
        return session.ended != nil && session.sameRoot()
    }

    /// Inspect only explicitly requested review trees. No background hashing.
    static func inspect(_ path: String, view: StorageView, deadline: Date,
                        cancelled: @escaping () -> Bool) -> ProjectReview? {
        guard let root = place(path), let scan = view.scan, let db = view.database, !view.protection.unreadable,
              var gate = try? StackGate(view,db:db) else { return nil }
        var result = ProjectReview(), todo = [(path,0)], apps = [String](), exports = [String]()
        result.hookGap = view.protection.hookGap == true || gate.projectGap
        let fm = FileManager.default
        var left = 12000, receiptBudget = 256
        func stop() -> Bool { cancelled() || Date() >= deadline }
        func marked(_ name: String) -> Bool {
            var held = false
            RuleIndex.walk(name) { parent in
                guard isUnder(parent,root) else { return }
                var info = stat()
                if lstat(parent+"/.keep",&info) == 0 || (errno != ENOENT && errno != ENOTDIR) { held = true }
            }
            return held || StackMarks.marked(name,upTo:root)
        }
        while let (name,depth) = todo.popLast() {
            if stop() || left <= 0 || apps.count + exports.count >= 200 { result.partial = true; break }
            left -= 1
            guard validAgentPath(name), !privateAgentPath(name), !scan.denied.contains(where:{ isUnder(name,$0.path) }),
                  let stamp = ArtifactStamp.read(name) else { result.partial = true; continue }
            let ext = (name as NSString).pathExtension.lowercased()
            if !stamp.directory {
                if ["tif","tiff"].contains(ext) {
                    result.inspected += 1
                    if (try? declaration(name,db:db)) == true { exports.append(name) }
                    else {
                        result.needingProof += 1
                        if receiptBudget <= 0 { result.partial = true; continue }
                        receiptBudget -= 1
                        if result.findings.count < 20 && !marked(name) && rasterReceipt(name) {
                            result.findings.append(Finding(path:name,proof:"raster_log_only",keep:nil,
                                privateBytes:nil,hold:"owner_proof_required"))
                        }
                    }
                }
            } else if ext == "app" {
                apps.append(name); result.inspected += 1
            } else {
                guard depth < 16, !fm.fileExists(atPath:name+"/.git"),
                      let names = try? fm.contentsOfDirectory(atPath:name) else { result.partial = true; continue }
                if names.count > left { result.partial = true }
                for child in names.prefix(left).sorted().reversed() {
                    if [".DS_Store",".localized"].contains(child) { continue }
                    if child.hasPrefix(".") || ["node_modules","venv"].contains(child) {
                        result.partial = true; result.skippedTrees += 1; continue
                    }
                    todo.append((name+"/"+child,depth+1))
                }
            }
        }
        if apps.isEmpty && exports.isEmpty { return result }
        guard !stop() else { result.partial = true; return result }
        // One metadata pass excludes singleton shapes before reading any app content.
        var shapes = [String:[String]](), seals = [String:StackSeal](), remaining = 50000
        for file in apps {
            if stop() { result.partial = true; break }
            guard !marked(file), !scan.denied.contains(where:{ overlaps(file,$0.path) }),
                  let seal = try? StackSeal.read(file,deadline:deadline,cancelled:cancelled),
                  seal.entries.count <= 20000, seal.entries.count <= remaining,
                  seal.entries.allSatisfy({ $0.regular || $0.folder }) else { result.partial = true; continue }
            remaining -= seal.entries.count
            let key = digest(seal.entries.map { "\($0.parent):\($0.name):\($0.mode):\($0.regular ? $0.size:0)" })
            shapes[key,default:[]].append(file)
            seals[file] = seal
        }
        apps = shapes.values.filter { $0.count > 1 }.flatMap { $0 }.sorted {
            let lhs = seals[$0]?.bytes ?? 0, rhs = seals[$1]?.bytes ?? 0
            return lhs == rhs ? $0 < $1:lhs > rhs
        }
        if apps.isEmpty && exports.isEmpty { return result }
        gate.observe(apps+exports)
        // Never spend the read budget on a blocked group or reserve its witness.
        let safe = Set(apps.filter { file in
            guard let seal = seals[file], !view.protection.unresolvedKindRule(file) else { return false }
            return gate.comparisonHold(file,seal,proof:"identical_app") == nil
        })
        result.heldApps = apps.count - safe.count
        let worthReading = Set(shapes.values.flatMap { group -> [String] in
            let ready = group.filter(safe.contains)
            return ready.count > 1 ? ready : []
        })
        apps.removeAll { !worthReading.contains($0) }
        var budget: Int64 = 4*1024*1024*1024
        var groups = [String:[(String,StackSeal,Int64?)]]()
        func record(_ file: String,_ proof: String,_ seal: StackSeal,_ own: Int64?,_ witness: String?) {
            guard !stop(), !marked(file), let current = try? StackSeal.read(file,deadline:deadline,cancelled:cancelled),
                  current.seal == seal.seal else { result.partial = true; return }
            if let stopReason = gate.comparisonHold(file,current,proof:proof) {
                if witness != nil { result.partial = true }
                else { result.findings.append(Finding(path:file,proof:proof,keep:nil,privateBytes:nil,
                    hold:stopReason.code)) }
                return
            }
            let hold = view.protection.unresolvedKindRule(file) ? "policy_unresolved" :
                gate.projectHold(file,current,proof:proof)?.code
            if hold == nil { result.scopedSessions = max(result.scopedSessions,
                (view.protection.locks ?? []).filter { $0.code == "session_uncertain" && $0.covers(file) }.count) }
            result.findings.append(Finding(path:file,proof:proof,keep:witness,privateBytes:hold == nil ? own:nil,hold:hold,
                next:hold == "policy_unresolved" ? nil : (witness == nil ? "verify_unused_export":"verify_unused_copy")))
        }
        for file in exports+apps {
            if stop() { result.partial = true; break }
            guard !marked(file), let seal = seals[file] ?? (try? StackSeal.read(file,deadline:deadline,cancelled:cancelled))
                else { result.partial = true; continue }
            if !file.lowercased().hasSuffix(".app") {
                guard (try? declaration(file,db:db)) == true else { result.partial = true; continue }
                let n = private_size(file)
                record(file,"declared_synthetic_export",seal,n < 0 ? nil:n,nil)
                continue
            }
            guard !BuildShelf.permanent(String(file.dropFirst(root.count))),
                  let info = ArtifactStamp.read(file+"/Contents/Info.plist"), !info.directory,
                  let bin = ArtifactStamp.read(file+"/Contents/MacOS"), bin.directory,
                  let activity = gate.activity, activity.processListRead, activity.openFilesRead,
                  !StackGate.used(file,activity),
                  let (key,own) = fingerprint(file,seal,&budget,stop) else { result.partial = true; continue }
            groups[key,default:[]].append((file,seal,own))
        }
        // A claim or a new task may have arrived while hashing.
        guard !groups.isEmpty else { return result }
        guard !stop(), let current = try? StackGate(view,db:db) else { result.partial = true; return result }
        if current.projectGap { result.hookGap = true }
        gate = current
        gate.observe(groups.values.flatMap { $0.map { $0.0 } })
        for group in groups.values where group.count > 1 {
            let sorted = group.sorted { $0.1.changed == $1.1.changed ? $0.0 < $1.0 : $0.1.changed > $1.1.changed }
            let (keep,seal,_) = sorted[0]
            guard !stop(), !marked(keep), gate.comparisonHold(keep,seal,proof:"identical_app") == nil,
                  (try? StackSeal.read(keep,deadline:deadline,cancelled:cancelled))?.seal == seal.seal
                else { result.partial = true; continue }
            for (file,s,own) in sorted.dropFirst() { record(file,"identical_app",s,own,keep) }
        }
        result.findings.sort { ($0.privateBytes ?? -1) == ($1.privateBytes ?? -1) ? $0.path < $1.path :
            ($0.privateBytes ?? -1) > ($1.privateBytes ?? -1) }
        if result.findings.count > 20 { result.partial = true; result.findings = Array(result.findings.prefix(20)) }
        return result
    }

    /// Bind directory structure, exact UTF-8 names, modes and every file byte.
    private static func fingerprint(_ path: String,_ seal: StackSeal,_ budget: inout Int64,
                                    _ stop: () -> Bool) -> (String,Int64?)? {
        var hash = SHA256(), paths = [String](), own: Int64? = 0
        for e in seal.entries {
            let file = e.parent < 0 ? path:paths[Int(e.parent)]+"/"+e.name
            paths.append(file)
            guard !stop(), e.regular || e.folder, validAgentPath(file), !privateAgentPath(file), e.name != ".keep",
                  let attributes = StackAttributes.read(file), attributes.isEmpty else { return nil }
            hash.update(data:Data("\(e.parent):\(e.mode):\(e.name.utf8.count):\(e.name):\(e.regular ? e.size:0):".utf8))
            if !e.regular { continue }
            guard e.size >= 0, e.size <= budget else { return nil }
            budget -= e.size
            let fd = open_local_file(file)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd,&st) == 0, st.st_ino == e.inode, st.st_dev == seal.device, st.st_size == e.size,
                  st.st_nlink == 1, StackBytes.pieces(fd,e.size,{ bytes in
                      if stop() { return false }
                      hash.update(bufferPointer:bytes); return true
                  }) else { return nil }
            let n = private_size(file)
            own = n < 0 ? nil:own.map { $0+n }
        }
        return (Data(hash.finalize()).base64EncodedString(),own)
    }
}

extension ProjectReview {
    /// A sibling file can keep a worktree open. Require positive evidence for
    /// every lock, never waive a queued event, moved checkout or live owner.
    static func onlyStaleRoots(_ locks: [SessionLock], path: String, db: AgentStore, now: Int) -> Bool {
        guard let root = place(path), !locks.isEmpty, locks.count <= 256 else { return false }
        for lock in locks {
            guard lock.code == "session_uncertain", lock.path == root, lock.movedDevice == nil,
                  let s = try? db.session(lock.id), s.root == root, s.sameRoot(), s.ended == nil,
                  s.heartbeat <= now-900, SessionGuard.gone(s.pid,start:s.processStart),
                  let check = try? db.rows("SELECT blocker,lastCheckedAt FROM contact_checks WHERE sessionID=?",[s.id]).first,
                  check[0] == "files_open", let at = Int(check[1]), at >= s.heartbeat, at <= now, now-at < 3600
            else { return false }
        }
        return true
    }
}
