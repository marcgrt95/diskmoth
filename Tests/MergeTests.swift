import AppKit
import CryptoKit
import Foundation

/// One scenario per process and fixture. Files are invented, the engine and the disk are real.
@main
struct MergeTests {
    static let root = scanRoot
    static let alpha = scanRoot+"/Documents/Code-Projekte/alpha"
    static let beta = scanRoot+"/Documents/Code-Projekte/beta"
    static let size = 16*Int(mib)
    static var archive: Archive!
    static var db: AgentStore!
    static var service: StorageService!
    static var children = [Process]()

    static func expect(_ value: @autoclosure () throws -> Bool,_ text: String = "",_ line: Int = #line) rethrows {
        if try !value() {
            for child in children { child.terminate() }
            FileHandle.standardError.write(Data("MergeTests:\(line) \(text)\n".utf8))
            exit(1)
        }
    }
    static func noise(_ seed: UInt8,_ count: Int = size) -> Data {
        var state = UInt64(seed)+1, data = Data(count:count)
        data.withUnsafeMutableBytes { raw in
            for i in raw.bindMemory(to:UInt64.self).indices {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                raw.storeBytes(of:state,toByteOffset:i*8,as:UInt64.self)
            }
        }
        return data
    }
    @discardableResult
    static func put(_ path: String,_ data: Data,mode: mode_t = 0o644,date: Int = 1_700_000_000) throws -> String {
        try FileManager.default.createDirectory(atPath:(path as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
        try data.write(to:URL(fileURLWithPath:path))
        chmod(path,mode)
        var times = [timespec(tv_sec:date,tv_nsec:123),timespec(tv_sec:date,tv_nsec:456)]
        expect(utimensat(AT_FDCWD,path,&times,0) == 0)
        return path
    }
    static func look(_ path: String) -> stat { var st = stat(); expect(lstat(path,&st) == 0,path); return st }
    static func same(_ path: String,_ data: Data) throws -> Bool { try Data(contentsOf:URL(fileURLWithPath:path)) == data }
    static func stage() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath:Archive.physical(archive.folder)+"/ablage")) ?? []).sorted()
    }
    @discardableResult
    static func compare() throws -> TwinIndex {
        let scan = try inventory(ScanOptions(root:root))
        _ = try archive.save(scan)
        let index = try TwinIndexer(db:db,archive:archive,scan:scan).build(scanAt:scan.at)
        try archive.save(index)
        return index
    }
    static func package() throws -> MergePackage { try MergePackage.read(service.view(),db:db)! }
    static func targets() throws -> Set<String> { Set(try package().items.map(\.target.path)) }
    static func sessionStart(_ project: String,_ key: String) throws {
        _ = try service.startSession(AgentRequest(requestID:key,client:"claude",root:project,task:"test"),db:db,
                                     proof:String(repeating:"a",count:64),paths:[project])
    }
    static func merge(cancelled: @escaping () -> Bool = { false },confirm: (MergePackage) -> Bool = { _ in true },
                      checkpoint: @escaping MergeRun.Checkpoint = { _,_,_ in }) throws -> MergeRun.Report? {
        try MergeRun.perform(db,service:service,confirm:confirm,cancelled:cancelled,checkpoint:checkpoint)
    }
    static func steps(_ checkpoint: @escaping MergeRun.Checkpoint) throws -> MergeRun.Report? { try merge(checkpoint:checkpoint) }
    /// A separate process, as a build or an editor would be. It reports once the file is held.
    static func holder(_ code: String,_ path: String) throws -> Process {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
        p.arguments = ["-c","import mmap,os,sys,time\npath=sys.argv[1]\n"+code+"\nprint('ok',flush=True)\ntime.sleep(60)",path]
        p.standardOutput = out
        try p.run()
        children.append(p)
        expect(out.fileHandleForReading.availableData.count > 0)
        return p
    }
    static func finish(_ p: Process) { p.terminate(); p.waitUntilExit() }
    static func consistent() throws {
        try expect(try db.scalar("PRAGMA integrity_check") == "ok")
        try expect(try db.rows("PRAGMA foreign_key_check").isEmpty)
    }

    static func pair(_ seed: UInt8 = 1) throws -> (a: String,b: String,data: Data) {
        let data = noise(seed)
        return (try put(alpha+"/build/one.bin",data),try put(beta+"/build/two.bin",data),data)
    }

    static func main() throws {
        guard let location = Archive.testLocation, location.path.hasPrefix("/private/tmp/diskmoth-merge."),
              root.hasPrefix("/private/tmp/diskmoth-merge.") else { fatalError("own fixture required") }
        precondition(MergeRun.room(maxPages:16384,pages:16114,unused:1173,pageSize:4096) == 1970)
        precondition(MergeRun.room(maxPages:65536,pages:16114,unused:1173,pageSize:4096) == 10000)
        precondition(MergeRun.room(maxPages:20000,pages:20000,unused:0,pageSize:4096) == 0)
        archive = try Archive()
        db = try AgentStore(archive.folder,write:true)
        service = StorageService(archive:archive)
        defer { for child in children where child.isRunning { child.terminate() } }
        let arguments = CommandLine.arguments
        switch arguments[1] {
        case "content": try content()
        case "approval": try approval()
        case "race": try race()
        case "writers": try writers()
        case "exclusions": try exclusions()
        case "crash": try crash(arguments[2])
        case "recover": try recovered(arguments[2])
        case "stage": try foreignStage()
        case "resume": try resume()
        case "refusals": try refusals()
        case "shared": try shared()
        case "bundle": try bundle()
        case "rules": try rules()
        case "index": try indexing()
        case "replaced": try replaced()
        case "restore": try restored()
        case "late": try lateChanges()
        case "amounts": try amounts()
        case "journal": try journal()
        case "small": try small()
        case "chat": try chat()
        case "portions": try portions()
        case "nogit": try nogit()
        case "words": try words()
        case "slim": try slim()
        case "burst": try burst(arguments[2])
        case "burstcheck": try burstCheck(arguments[2])
        case "many": try many()
        default: fatalError("unknown scenario")
        }
        try consistent()
        print(arguments[1...].joined(separator:" "),"OK")
    }

    static let kib = 1024

    // A real legacy row, not a round trip through the new serializer. Verify
    // every byte, separate sample keys, last writer wins and torn tails.
    static func compactBook(_ probe: TwinIndex.File,raw: URL) throws {
        let local = try Archive(archive.folder.appendingPathComponent("compact"))
        let url = local.folder.appendingPathComponent(raw.lastPathComponent)
        var st = look(probe.path)
        st.st_size = 512*1024
        let file = TwinIndex.File(probe.path,st)
        let key = file.key.joined(separator:"|")
        let full = Data(SHA256.hash(data:Data(key.utf8)).prefix(16))
        let sample = Data(SHA256.hash(data:Data(("three-64KiB-v1|"+key).utf8)).prefix(16))
        let a = Data(0...31), b = Data(224...255)
        let expected = full+a+sample+b
        var rows = Data(repeating:0,count:48*10004)
        rows += full+b+expected
        rows.append(Data(repeating:0xff,count:47))
        try rows.write(to:url)
        let original = HashBook(local)
        expect(original.digest(file) == digestHex(a))
        expect(original.digest(file,sample:true) == digestHex(b))
        original.keep([file])
        try expect(try Data(contentsOf:url) == expected)
        let next = HashBook(local)
        next.note(file,digestHex(b).uppercased())
        next.note(file,String(repeating:"0",count:63))
        next.note(file,String(repeating:"z",count:64))
        expect(next.digest(file) == digestHex(b))
        next.save()
        expect(HashBook(local).digest(file) == digestHex(b))
        expect(HashBook(local).digest(file,sample:true) == digestHex(b))
    }

    // Small files follow the same way. Only a file whose blocks are all its own is worth it.
    static func small() throws {
        var pairs = [(String,Data)]()
        for i in 0..<300 {
            let data = noise(UInt8(i%200),64*kib+i*8)
            pairs.append((try put(alpha+"/build/a/\(i).bin",data),data)); pairs.append((try put(beta+"/out/b/\(i).bin",data,mode:0o600),data))
        }
        let edge = noise(210,Int(TwinIndex.minimum)-1), exact = noise(211,Int(TwinIndex.minimum))
        try put(alpha+"/build/unter.bin",edge); try put(beta+"/build/unter.bin",edge)
        try put(alpha+"/build/genau.bin",exact); try put(beta+"/build/genau.bin",exact)
        // Already a clone with one changed block: most of it brings nothing back.
        let part = noise(212,512*kib), one = try put(alpha+"/build/teil.bin",part)
        expect(clonefile(one,beta+"/build/teil.bin",0) == 0)
        let h = FileHandle(forUpdatingAtPath:beta+"/build/teil.bin")!; try h.write(contentsOf:part.prefix(4096)); try h.close()
        try compare()
        let found = try package(), names = Set(found.items.map { ($0.target.path as NSString).lastPathComponent })
        expect(found.items.count == 301 && names.contains("genau.bin") && !names.contains("unter.bin") && !names.contains("teil.bin"),"\(found.items.count)")
        try expect(try db.scalar("SELECT count(*) FROM file_hashes") == "0","kleine Prüfsummen liegen im eigenen Buch")
        let report = try merge()!
        expect(report.completed == 301 && report.skipped.isEmpty && report.unresolved == 0 && stage().isEmpty,"\(report)")
        for (path,data) in pairs { try expect(try same(path,data),path) }
        expect(look(beta+"/out/b/7.bin").st_mode & 0o777 == 0o600)
        // The next comparison knows every version, the merged ones included.
        var reads = 0
        let scan = try inventory(ScanOptions(root:root)), again = TwinIndexer(db:db,archive:archive,scan:scan)
        again.afterBlock = { _ in reads += 1 }
        _ = try again.build(scanAt:scan.at)
        expect(reads == 0,"\(reads) erneut gelesen")
        try expect(try package().items.isEmpty)
        // A cut or broken book costs reading and nothing else.
        let file = archive.folder.appendingPathComponent(HashBook.name)
        let raw = try Data(contentsOf:file)
        try raw.dropLast(17).write(to:file)
        let book = HashBook(archive), probe = TwinIndex.File.read(pairs[0].0)!
        book.note(probe,String(repeating:"ab",count:32)); book.save()
        expect(HashBook(archive).digest(probe) == String(repeating:"ab",count:32),"nach einem abgeschnittenen Eintrag")
        try compactBook(probe,raw:file)
        // A wrong checksum in the book is only a wrong lead. The bytes decide.
        let x = noise(213,80*kib), y = noise(214,80*kib)
        let fx = try put(alpha+"/build/x.bin",x), fy = try put(beta+"/build/y.bin",y)
        for p in [fx,fy] { book.note(TwinIndex.File.read(p)!,String(repeating:"cd",count:32)) }
        book.save()
        try compare()
        try expect(try package().items.count == 1)
        let wrong = try merge()!
        expect(wrong.completed == 0 && wrong.skipped == ["changed":1],"\(wrong)")
        try expect(try same(fx,x) && same(fy,y))
    }

    // Folders of ChatGPT: free without version control, git decides with it, and any work inside blocks all of it.
    static func chat() throws {
        let place = root+"/Documents/ChatGPT/skizzen", data = noise(21,300*kib)
        let mine = try put(place+"/ausgabe/lauf/bild.bin",data)
        let other = try put(alpha+"/build/bild.bin",data)
        try put(root+"/Documents/ChatGPT/lose.bin",data)
        try compare()
        var found = try package()
        expect(found.items.count == 1 && Set([found.items[0].source.path,found.items[0].target.path]) == [mine,other],"\(found.items)")
        // A program that works at the top blocks files far below.
        let p = try holder("os.chdir(os.path.dirname(os.path.dirname(os.path.dirname(path))))",mine)
        found = try package()
        expect(found.items.isEmpty && found.waiting.map(\.code) == ["process_open"],"\(found.waiting.map(\.code))")
        finish(p)
        try expect(try package().items.count == 1)
        // A repository below the root owns its files, also when it appears after the comparison.
        let report = try merge(confirm:{ _ in expect((try? run("/usr/bin/git",["init","-q",place+"/ausgabe"])) == 0); return true })!
        expect(report.completed == 0 && report.skipped == ["tracked":1],"\(report)")
        try FileManager.default.removeItem(atPath:place+"/ausgabe/.git")
        // A mirror without a working copy is git data, even without the name ".git".
        let pack = try put(place+"/spiegel/objects/pack/p.pack",data)
        try FileManager.default.createDirectory(atPath:place+"/spiegel/refs",withIntermediateDirectories:true); try put(place+"/spiegel/HEAD",Data("ref: refs/heads/main\n".utf8))
        expect(TwinRules.ignored([mine,pack]) == [mine])
        try FileManager.default.removeItem(atPath:place+"/spiegel")
        // With git at the root only ignored files are free.
        try expect(try run("/usr/bin/git",["init","-q",place]) == 0)
        try compare(); try expect(try package().items.isEmpty)
        try put(place+"/.gitignore",Data("ausgabe/\n".utf8))
        try compare(); try expect(try package().items.count == 1)
        let rule = Preference(id:"p",scope:"project",selector:"skizzen/build",effect:"keep",until:nil,revision:0)
        try db.changePolicy(expected:try db.revision(),rule:rule); try expect(try package().items.isEmpty)
        try db.changePolicy(expected:try db.revision(),removing:"p")
        try expect(try merge()!.completed == 1)
        try expect(try same(mine,data) && same(other,data))
    }

    // A folder without a repository costs one question, not one per file, and a stop is heard in between.
    static func nogit() throws {
        let place = root+"/Documents/Code-Projekte/ohne", data = noise(3,70*kib), other = root+"/Worktrees/demo/verwaist"
        var paths = [String]()
        for i in 0..<3000 { paths.append(place+"/build/\(i).bin"); paths.append(other+"/build/\(i).bin") }
        try put(paths[0],data); try put(other+"/.git",Data("gitdir: /private/tmp/gibt/es/nicht\n".utf8))
        var began = Date()
        expect(TwinRules.ignored(paths).isEmpty)
        expect(Date().timeIntervalSince(began) < 5,"\(Date().timeIntervalSince(began)) s")
        // Paths behind a link make git refuse the whole block. The good ones still get their answer.
        expect(symlink(beta,alpha+"/build") == 0 || errno == EEXIST)
        let good = (0..<50).map { alpha+"/out/\($0).bin" }, bad = alpha+"/build/x.bin"
        expect(TwinRules.ignored(good+[bad]) == Set(good))
        began = Date(); expect(TwinRules.ignored(good,running:{ false }).isEmpty)
    }

    // Short portions end up with the same result as one long run, largest gain first, and read every file once.
    static func portions() throws {
        for i in 0..<40 { let d = noise(UInt8(i),(64+i*4)*kib); try put(alpha+"/build/\(i).bin",d); try put(beta+"/build/\(i).bin",d) }
        let many = noise(99,101*kib+17); for i in 0..<30 { try put(beta+"/out/gleich-\(i).bin",many) }
        let scan = try inventory(ScanOptions(root:root)); _ = try archive.save(scan)
        let indexer = TwinIndexer(db:db,archive:archive,scan:scan)
        var reads = [String:Int](), order = [String](), rounds = 0, index: TwinIndex
        indexer.afterBlock = { reads[$0,default:0] += 1; order.append($0); usleep(4000) }
        repeat {
            index = try indexer.build(scanAt:scan.at,portion:0.1); rounds += 1
            let count = index.groups.reduce(0) { $0+$1.files.count }
            expect(index.partial == nil || index.partial == "time_limit" && count <= order.count,"\(index.partial ?? "")")
            expect(rounds < 200)
        } while index.partial != nil
        expect(rounds > 2 && reads.count == 110 && index.groups.count == 41,"\(rounds) \(reads.count) \(index.groups.count)")
        expect(reads.values.allSatisfy { $0 == 1 },"doppelt gelesen")
        expect(order.prefix(30).allSatisfy { $0.contains("gleich-") },"größter Gewinn zuerst")

        // One new file of an already indexed size. An unequal sample saves
        // a full read, a matching sample never establishes equality.
        let length = 2*Int(mib), original = noise(31,length)
        let a = try put(alpha+"/build/large-a.bin",original)
        let b = try put(beta+"/build/large-b.bin",original)
        let warm = try TwinIndexer(db:db,archive:archive,scan:scan).build(scanAt:scan.at)
        expect(warm.groups.contains { Set($0.files.map(\.path)) == Set([a,b]) })
        let c = try put(beta+"/build/large-c.bin",noise(32,length))
        func inspect() throws -> TwinIndex {
            try TwinIndexer(db:db,archive:archive,scan:scan).build(scanAt:scan.at)
        }
        let different = try inspect()
        expect(different.readBytes == 3*65536 && !different.groups.contains { $0.files.contains { $0.path == c } })
        var hidden = original
        hidden[length/4] ^= 1
        try put(c,hidden)
        let collision = try inspect()
        expect(collision.readBytes == Int64(length+3*65536))
        expect(!collision.groups.contains { $0.files.contains { $0.path == c } })
        try put(c,original)
        let equal = try inspect()
        expect(equal.groups.contains { Set($0.files.map(\.path)) == Set([a,b,c]) })
        // Repair a missing sample and still compare matching candidates in full.
        let d = try put(beta+"/build/large-d.bin",noise(33,length))
        let book = HashBook(archive)
        let other = try put(alpha+"/build/large-e.bin",noise(33,length))
        book.note(TwinIndex.File.read(other)!,String(decoding:SHA256Hex(other),as:UTF8.self))
        book.save()
        let imported = try inspect()
        expect(imported.groups.contains { Set($0.files.map(\.path)) == Set([d,other]) })
        expect(imported.readBytes == Int64(length+6*65536))
        try put(beta+"/build/large-f.bin",noise(34,length))
        let repaired = try inspect()
        expect(repaired.readBytes == 3*65536)
    }

    static func words() throws {
        let d = noise(5,70*kib)
        for i in 0..<30 { try put(alpha+"/build/eins/zwei/drei/vier/\(i).bin",d) }
        try put(beta+"/build/x.bin",d); try compare()
        let found = try package(), dialog = MergeDialog(found)
        expect(found.items.allSatisfy { dialog.files.contains($0.target.path) },"jede Datei steht in der Liste")
        expect(dialog.folders.contains("/alpha/build/eins/zwei/… · \(MergeDialog.folders(found.items)[0].count) Dateien"),dialog.folders)
        expect(MergeDialog.folders(found.items).reduce(0) { $0+$1.count } == found.items.count && MergeDialog.folders(found.items).reduce(0) { $0+$1.bytes } == found.bytes)
        // The long list is reachable to its end after the switch.
        let view = MergeList(dialog,count:30), low = view.text.frame.height, box = NSButton(); box.state = .on
        view.toggle(box)
        expect(view.text.string == dialog.files && view.text.frame.height > 30*11 && view.text.frame.height > low,"\(low) \(view.text.frame.height)")
        expect(dialog.folders.split(separator:"\n").count < 6 && dialog.title == "30 gleiche Dateien zusammenlegen?",dialog.title)
    }

    // Old runs lose their paths and keep their sums. The journal never fills the store.
    static func slim() throws {
        for i in 0..<20 { let d = noise(UInt8(i),70*kib); try put(alpha+"/build/\(i).bin",d); try put(beta+"/build/\(i).bin",d) }
        try compare()
        let first = try merge()!, before = try MergeReport.last(db,action:first.action)!
        for round in 1...2 {
            let d = noise(UInt8(100+round),70*kib); try put(alpha+"/build/neu\(round).bin",d); try put(beta+"/build/neu\(round).bin",d)
            try compare(); try expect(try merge()!.completed == 1); sleep(1)
        }
        let after = try MergeReport.last(db,action:first.action)!
        expect(after["count"] as? Int == 20 && after["privateBefore"] as? Int64 == before["privateBefore"] as? Int64,"\(after)")
        try expect(try db.scalar("SELECT count(*) FROM clone_items WHERE targetKey IS NULL") == "20")
        try expect(try db.scalar("SELECT count(*) FROM clone_items WHERE targetKey IS NOT NULL") == "2")
        try expect(try MergeRun.room(db) == MergeRun.maximum)
        try db.run("PRAGMA max_page_count="+String(Int(db.scalar("PRAGMA page_count")!)!+20))
        try expect(try MergeRun.room(db) < 40,"wenig Platz im Speicher, kleines Paket")
    }

    // The process dies in the middle of a large step. Every file is complete before and after the recovery.
    static let crowd = 150
    static func crowdData(_ i: Int) -> Data { noise(UInt8(i),(64+i%40)*kib) }
    static func burst(_ marker: String) throws {
        for i in 0..<crowd { try put(alpha+"/build/\(i).bin",crowdData(i)); try put(beta+"/build/\(i).bin",crowdData(i)) }
        try compare()
        var seen = 0
        _ = try steps { stage,_,_ in if stage == marker { seen += 1; if seen == 70 { kill(getpid(),SIGKILL) } } }
        expect(false,"checkpoint not reached")
    }
    static func burstCheck(_ marker: String) throws {
        func whole(_ text: String) throws { for i in 0..<crowd { for p in [alpha,beta] { try expect(try same(p+"/build/\(i).bin",crowdData(i)),"\(marker) \(text) \(i)") } } }
        try whole("vor der Wiederaufnahme")
        try MergeRun.recover(db,archive:archive)
        try whole("danach")
        expect(stage().isEmpty,"\(stage().count)")
        try expect(try db.scalar("SELECT count(*) FROM clone_items WHERE state NOT IN ('completed','failed')") == "0")
        try compare()
        let left = try package().items.count
        if left > 0 { try expect(try merge()!.completed == left) }
        try whole("am Ende"); try expect(try package().items.isEmpty)
    }

    /// Acceptance of 4.1 in an own volume: 10.000 files, the promise against the space that came back.
    static func many() throws {
        func settled() -> Int64 {
            let fd = open(root,O_RDONLY); sp_flush(fd); close(fd)
            var last = capacity(at:root)!.free
            for _ in 0..<20 { usleep(300_000); let now = capacity(at:root)!.free; if now == last { break }; last = now }
            return last
        }
        var clock = Date()
        func lap(_ text: String) { print(text,String(format:"%.1f s",Date().timeIntervalSince(clock))); fflush(stdout); clock = Date() }
        let place = root+"/Documents/ChatGPT/viele", homes = [alpha+"/build",beta+"/build",beta+"/out",place+"/lauf",alpha+"/out"]
        var paths = [String]()
        DispatchQueue.concurrentPerform(iterations:2000) { i in
            var data = Data(count:(64+(i*37)%220)*kib+i%4000)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress,$0.count) }
            for (n,home) in homes.enumerated() { try! put(home+"/g\(i%60)/\(i).bin",data,mode:[0o644,0o600,0o640][n%3],date:1_600_000_000+i*50+n) }
        }
        for i in 0..<2000 { for home in homes { paths.append(home+"/g\(i%60)/\(i).bin") } }
        lap("10.000 Dateien angelegt")
        func mark(_ path: String) -> String {
            let s = look(path)
            return [String(decoding:SHA256Hex(path),as:UTF8.self),String(s.st_mode),String(s.st_gid),"\(s.st_mtimespec)","\(s.st_birthtimespec)",String(s.st_size)].joined(separator:" ")
        }
        let before = paths.map(mark)
        lap("festgehalten")
        try compare(); lap("verglichen")
        let found = try package(); lap("Paket aus \(found.items.count) Dateien geprüft")
        expect(found.items.count == 8000,"\(found.items.count)")
        let free = settled()
        let report = try merge()!
        lap("zusammengelegt")
        let gain = settled()-free, off = 100*Double(abs(gain-found.bytes))/Double(found.bytes)
        print("Angesagt \(format(found.bytes)), gemessen \(format(gain)), Abweichung \(String(format:"%.2f",off)) %")
        expect(report.completed == 8000 && report.unresolved == 0 && report.skipped.isEmpty && stage().isEmpty,"\(report)")
        expect(off <= 5,"\(off)")
        let after = paths.map(mark)
        expect(after == before,"Inhalt, Rechte oder Datum geändert")
        try expect(try package().items.isEmpty)
        lap("geprüft")
    }
    static func SHA256Hex(_ path: String) -> Data {
        let fd = open(path,O_RDONLY); defer { close(fd) }
        return Data((FileBytes.hash(fd,look(path).st_size) ?? "").utf8)
    }

    // Everything a user or a program can see at the path stays. Only the blocks change.
    static func content() throws {
        let data = noise(3)
        let kept = try put(alpha+"/build/kept.bin",data,date:1_600_000_000)
        let copy = try put(beta+"/build/copy.bin",data,mode:0o600,date:1_650_000_000)
        let third = try put(beta+"/out/deep/third.bin",data,mode:0o644,date:1_690_000_000)
        try compare()
        let found = try package()
        expect(found.items.count == 2 && Set(found.items.map(\.source.path)).count == 1)
        let before = Dictionary(uniqueKeysWithValues:[kept,copy,third].map { ($0,look($0)) })
        let source = found.items[0].source.path
        var order = [String]()
        let report = try steps { stage,_,_ in if order.last != stage { order.append(stage) } }!
        expect(report.completed == 2 && report.unresolved == 0 && report.skipped.isEmpty,"\(report)")
        expect(order.first == "intent" && order.firstIndex(of:"swapped")! < order.firstIndex(of:"retire_intent")!)
        expect(report.bytes >= 2*Int64(size)-Int64(mib),"\(report.bytes)")
        for (path,old) in before {
            let now = look(path)
            try expect(try same(path,data),path)
            expect(now.st_mode == old.st_mode && now.st_gid == old.st_gid && now.st_uid == old.st_uid && now.st_flags == old.st_flags)
            expect(now.st_mtimespec.tv_sec == old.st_mtimespec.tv_sec && now.st_mtimespec.tv_nsec == old.st_mtimespec.tv_nsec)
            expect(now.st_birthtimespec.tv_sec == old.st_birthtimespec.tv_sec && now.st_birthtimespec.tv_nsec == old.st_birthtimespec.tv_nsec)
            expect((now.st_ino == old.st_ino) == (path == source))
            expect(private_size(path) == 0)
        }
        expect(stage().isEmpty)
        try expect(try package().items.isEmpty)
        // A later write separates the copies again and leaves the others alone.
        let handle = try FileHandle(forWritingTo:URL(fileURLWithPath:copy))
        try handle.write(contentsOf:Data([9,9,9])); try handle.close()
        try expect(try same(kept,data) && same(third,data) && !same(copy,data))
        // The proven digest is stored, so the next comparison reads only the changed file.
        var reads = Set<String>()
        let scan = try inventory(ScanOptions(root:root))
        let indexer = TwinIndexer(db:db,archive:archive,scan:scan)
        indexer.afterBlock = { reads.insert($0) }
        _ = try indexer.build(scanAt:scan.at)
        expect(reads == [copy],"\(reads)")
        let last = try MergeReport.last(db,action:report.action)!
        expect(last["count"] as? Int == 2 && last["state"] as? String == "completed")
        try MergeRun.followUp(db,now:epoch()+301)
        try expect((try MergeReport.last(db)!["privateLater"] as? Int64 ?? 0) > 0)
    }

    // The approval covers the listed versions only.
    static func approval() throws {
        let (a,b,data) = try pair()
        try compare()
        let found = try package()
        let target = found.items[0].target.path, inode = look(target).st_ino
        let id = found.id
        try expect(try merge(confirm:{ _ in false }) == nil)
        expect(look(target).st_ino == inode && stage().isEmpty)
        try expect(try db.scalar("SELECT count(*) FROM clone_plans") == "0")

        // Same size and date, one other byte.
        var changed = data; changed[size-1] ^= 1
        var report = try merge(confirm:{ _ in try! put(target,changed); return true })!
        expect(report.completed == 0 && report.skipped == ["changed":1],"\(report)")
        try expect(try same(target,changed))
        try expect(try package().items.isEmpty)

        // A task starts while the dialog is open.
        try put(target,data); try compare()
        expect(try! package().id != id)
        report = try merge(confirm:{ _ in try! sessionStart(beta,"during-dialog"); return true })!
        expect(report.completed == 0 && report.skipped == ["session_active":1],"\(report)")
        try expect(try same(a,data) && same(b,data))
        let waiting = try package()
        expect(waiting.items.isEmpty && waiting.waiting.map(\.code) == ["session_active"])
        expect(waiting.waitingBytes >= Int64(size))
        try db.run("DELETE FROM sessions")

        // A rule changes while the dialog is open.
        do {
            _ = try merge(confirm:{ _ in try! db.run("UPDATE meta SET policyRevision=policyRevision+1"); return true })
            expect(false)
        } catch let e as AgentError { expect(e.code == "policy_changed",e.code) }
        try expect(try same(a,data) && same(b,data))
        expect(stage().isEmpty)
    }

    static func race() throws {
        let (a,b,data) = try pair()
        try compare()
        let target = try package().items[0].target.path
        // Someone replaces the file in the last instant before the names change.
        let other = noise(77)
        var report = try steps { stage,path,_ in
            guard stage == "before_swap" else { return }
            try put(path+".new",other)
            expect(rename(path+".new",path) == 0)
        }!
        expect(report.completed == 0 && report.skipped == ["changed":1],"\(report)")
        try expect(try same(target,other))
        expect(stage().isEmpty)

        // A task starts between the check of the batch and the swap.
        try put(target,data); try compare()
        report = try steps { stage,_,_ in if stage == "swap_intent" { try sessionStart(alpha,"during-batch") } }!
        expect(report.completed == 0 && report.skipped == ["session_active":1],"\(report)")
        try db.run("DELETE FROM sessions")

        // A program had the old version open and writes after the swap. Its bytes win.
        let inode = look(target).st_ino
        var writer: FileHandle?
        report = try steps { stage,path,_ in
            if stage == "before_swap" { writer = FileHandle(forUpdatingAtPath:path) }
            if stage == "exchanged" { try writer!.write(contentsOf:Data("late".utf8)); try writer!.close() }
        }!
        expect(report.completed == 0 && report.skipped == ["late_write":1],"\(report)")
        expect(look(target).st_ino == inode)
        try expect(try Data(contentsOf:URL(fileURLWithPath:target)).prefix(4) == Data("late".utf8))
        let rest = target == a ? b:a
        try expect(try same(rest,data))
        expect(stage().isEmpty)

        // The swap is done, then both the clone and the old version change. Both stay.
        try put(target,data); try compare()
        report = try steps { stage,path,staged in
            guard stage == "exchanged" else { return }
            for (p,text) in [(path,"clone"),(staged,"other")] {
                let h = FileHandle(forUpdatingAtPath:p)!
                try h.write(contentsOf:Data(text.utf8)); try h.close()
            }
        }!
        expect(report.completed == 0 && report.unresolved == 1,"\(report)")
        expect(stage().count == 1)
        try MergeRun.recover(db,archive:archive)
        expect(stage().count == 1)
        try expect(try db.scalar("SELECT reason FROM clone_items WHERE state='swapped'") == "both_changed")
        let answer = try MergeReport.read(db,AgentRequest(),service:service,local:false).data["decision"] as! JSONObject
        expect(answer["state"] as? String == "needs_recovery")
    }

    static func writers() throws {
        let (_,_,data) = try pair()
        try compare()
        let target = try package().items[0].target.path, inode = look(target).st_ino
        for code in ["f=open(path,'rb')","f=open(path,'r+b')",
                     "f=open(path,'r+b');m=mmap.mmap(f.fileno(),0);f.close()","os.chdir(os.path.dirname(path))"] {
            let p = try holder(code,target)
            let now = try package()
            // The other copy may still become the target. The held file never does.
            expect(!now.items.contains { $0.target.path == target || $0.source.path == target },code)
            expect(now.waiting.map(\.code) == ["process_open"],code)
            finish(p)
            // A writable mapping alone renews the date, so the file needs a new comparison.
            if code.contains("mmap") { try compare() }
            try expect(try package().items.count == 1,code)
        }
        // The remaining cases need the first file as target again.
        try expect(try package().items[0].target.path == target)
        // Opened after the last check. The program keeps its file, then gets it back.
        for code in ["f=open(path,'r+b')","f=open(path,'r+b');m=mmap.mmap(f.fileno(),0);f.close()"] {
            var p: Process?
            let report = try steps { stage,path,_ in if stage == "before_swap" { p = try holder(code,path) } }!
            expect(report.completed == 0 && report.skipped == ["process_open":1],"\(code) \(report)")
            expect(look(target).st_ino == inode,code)
            try expect(try same(target,data))
            expect(stage().isEmpty)
            finish(p!)
            // Both renames count as a change, so the returned file is read again.
            try compare()
        }
        try expect(try merge()!.completed == 1)
        try expect(try same(target,data))
    }

    static func exclusions() throws {
        let data = noise(4)
        try put(alpha+"/build/plain.bin",data)
        var other = data; other[size-1] ^= 1
        try put(beta+"/build/lastbyte.bin",other)
        try put(beta+"/build/exec.bin",data,mode:0o755)
        try put(beta+"/build/open.bin",data,mode:0o666)
        let hard = try put(beta+"/build/hard.bin",data)
        expect(link(hard,beta+"/build/hard2.bin") == 0)
        let mark = try put(beta+"/build/xattr.bin",data)
        expect(setxattr(mark,"com.example.mark","1",1,0,0) == 0)
        let quarantine = try put(beta+"/build/quarantine.bin",data)
        expect(setxattr(quarantine,"com.apple.quarantine","0081;0;x;",9,0,0) == 0)
        let locked = try put(beta+"/build/flag.bin",data)
        expect(chflags(locked,UInt32(UF_IMMUTABLE)) == 0)
        let acl = try put(beta+"/build/acl.bin",data)
        let p = Process()
        p.executableURL = URL(fileURLWithPath:"/bin/chmod")
        p.arguments = ["+a","everyone deny delete",acl]
        try p.run(); p.waitUntilExit()
        expect(p.terminationStatus == 0)
        expect(symlink(alpha+"/build/plain.bin",beta+"/build/link.bin") == 0)
        try put(beta+"/src/tracked.bin",data)
        try put(beta+"/build/store.sqlite",data)
        try put(beta+"/build/store.sqlite-wal",data)
        try put(beta+"/node_modules/pkg/lib.bin",data)
        try put(root+"/Library/Caches/demo/cache.bin",data)
        try put(root+"/Documents/private.bin",data)
        let sparse = beta+"/build/sparse.bin"
        try put(sparse,Data([0]))
        expect(truncate(sparse,off_t(size)) == 0)
        try put(beta+"/build/zero.bin",Data(count:size))
        try put(alpha+"/build/small.bin",data.prefix(Int(TwinIndex.minimum)-1))
        try put(beta+"/build/small.bin",data.prefix(Int(TwinIndex.minimum)-1))
        try compare()
        defer { _ = chflags(locked,0) }
        let found = try package()
        expect(found.items.isEmpty,"\(found.items.map(\.target.path))")
        expect(found.waiting.isEmpty,"\(found.waiting.map(\.code))")
        // One ordinary copy is enough to show that the list above is not empty by accident.
        let good = try put(beta+"/build/good.bin",data)
        try compare()
        let next = try package()
        expect(next.items.count == 1 && [good,alpha+"/build/plain.bin"].contains(next.items[0].target.path))
        // Attributes that appear after the comparison count as well.
        let late = try merge(confirm:{ package in
            expect(setxattr(package.items[0].target.path,"com.example.late","1",1,0,0) == 0); return true
        })!
        expect(late.completed == 0 && late.skipped == ["changed":1],"\(late)")
    }

    // The process dies at every step of the journal. A second process decides afterwards.
    static func crash(_ marker: String) throws {
        _ = try pair()
        try compare()
        _ = try steps { stage,_,_ in if stage == marker { kill(getpid(),SIGKILL) } }
        expect(false,"checkpoint not reached")
    }
    static func recovered(_ marker: String) throws {
        let data = noise(1), files = [alpha+"/build/one.bin",beta+"/build/two.bin"]
        for f in files { try expect(try same(f,data),marker) }
        let open = try db.scalar("SELECT targetKey FROM clone_items WHERE state NOT IN ('completed','failed')")!
        // An open swap keeps its paths. No deletion plan may take them meanwhile.
        do { try db.guardClaims([(open as NSString).deletingLastPathComponent]); expect(false) }
        catch let e as AgentError { expect(["candidate_reserved","needs_recovery"].contains(e.code),e.code) }
        try MergeRun.recover(db,archive:archive)
        try MergeRun.recover(db,archive:archive)
        for f in files { try expect(try same(f,data),marker) }
        expect(stage().isEmpty,"\(marker) \(stage())")
        let after = ["exchanged","swapped","retire_intent","retired"].contains(marker)
        try expect(try db.scalar("SELECT state FROM clone_plans") == (after ? "completed":"failed"),marker)
        try db.guardClaims([alpha,beta])
        // The interrupted work can simply be repeated.
        try compare()
        if after { try expect(try package().items.isEmpty) }
        else { try expect(try merge()!.completed == 1) }
        for f in files { try expect(try same(f,data),marker) }
    }

    // A file that is not ours can sit in the stage. It is never removed and never swapped in.
    static func foreignStage() throws {
        let (_,_,data) = try pair()
        try compare()
        let target = try package().items[0].target.path
        var place = ""
        let report = try steps { stage,_,staged in
            guard stage == "before_swap" else { return }
            place = staged
            expect(rename(staged,staged+".moved") == 0)
            try Data("fremd".utf8).write(to:URL(fileURLWithPath:staged))
        }!
        expect(report.completed == 0 && report.skipped == ["changed":1],"\(report)")
        try expect(try same(target,data))
        try expect(try String(contentsOfFile:place,encoding:.utf8) == "fremd")
        expect(stage().count == 2)
        // A link in place of the stage folder stops everything.
        let folder = Archive.physical(archive.folder)+"/ablage"
        expect(rename(folder,folder+".alt") == 0 && symlink(folder+".alt",folder) == 0)
        do { _ = try merge(); expect(false) } catch let e as AgentError { expect(["unsupported","store_unavailable","store"].contains(e.code),e.code) }
        try expect(try same(target,data))
    }

    static func resume() throws {
        // 40 pairs in two batches. The stop arrives during the first one.
        var pairs = [(String,Data)]()
        for i in 0..<40 {
            let data = noise(UInt8(i+10))
            try put(alpha+"/build/\(i).bin",data)
            pairs.append((try put(beta+"/build/\(i).bin",data),data))
        }
        try compare()
        let all = try package()
        expect(all.items.count == 40)
        var swaps = 0
        let first = try merge(cancelled:{ swaps >= 5 },checkpoint:{ stage,_,_ in if stage == "exchanged" { swaps += 1 } })!
        expect(first.cancelled && first.completed == 5 && first.skipped == ["cancelled":35],"\(first)")
        expect(stage().isEmpty)
        for (path,data) in pairs { try expect(try same(path,data)) }
        // No new comparison is needed. The rest of the approved list is still current.
        let rest = try package()
        expect(rest.items.count == 35 && rest.id != all.id)
        let second = try merge()!
        expect(second.completed == 35 && !second.cancelled,"\(second)")
        for (path,data) in pairs { try expect(try same(path,data)) }
        try expect(try package().items.isEmpty)
        try expect(try db.scalar("SELECT count(*) FROM clone_items WHERE state='completed'") == "40")
    }

    static func refusals() throws {
        let (a,b,data) = try pair()
        try compare()
        let target = try package().items[0].target.path, folder = (target as NSString).deletingLastPathComponent
        // The folder turns read-only after the check.
        var report = try steps { stage,_,_ in if stage == "before_swap" { chmod(folder,0o555) } }!
        chmod(folder,0o755)
        expect(report.completed == 0 && report.skipped == ["not_permitted":1],"\(report)")
        expect(stage().isEmpty)
        // The disk fills up in the middle.
        do {
            _ = try steps { stage,_,_ in if stage == "staged" { throw AgentError("no_space","voll",4) } }
            expect(false)
        } catch let e as AgentError { expect(e.code == "no_space") }
        expect(stage().isEmpty)
        try expect(try db.scalar("SELECT count(*) FROM clone_items WHERE state NOT IN ('completed','failed')") == "0")
        // The path of the project now leads elsewhere.
        report = try merge(confirm:{ _ in
            expect(rename(folder,folder+".alt") == 0 && symlink(folder+".alt",folder) == 0); return true
        })!
        expect(report.completed == 0 && report.skipped == ["changed":1],"\(report)")
        unlink(folder); expect(rename(folder+".alt",folder) == 0)
        // A deletion plan reserved the folder first.
        try db.run("INSERT INTO plan_claims(archiveID,objectID,planID,path) VALUES(?,?,?,?)",[db.archiveID,"o","p_other",folder])
        try expect(try package().items.isEmpty)
        try db.run("DELETE FROM plan_claims")
        try expect(try same(a,data) && same(b,data))
        try expect(try merge()!.completed == 1)
    }

    // Shared blocks are never promised and never counted twice.
    static func shared() throws {
        let data = noise(5)
        let one = try put(alpha+"/build/one.bin",data)
        let two = try put(beta+"/build/two.bin",data)
        expect(clonefile(two,beta+"/build/clone.bin",0) == 0)
        try compare()
        let found = try package()
        // Two and its clone share everything. Only the lone copy brings a proven gain.
        expect(found.items.map(\.target.path) == [one],"\(found.items.map(\.target.path))")
        expect(found.bytes == private_size(one))
        // A parallel build can release more than the entire fixture.
        // Count only private blocks of these three paths, and verify all
        // payloads. The monitor still observes free space on the container.
        let paths = [one,two,beta+"/build/clone.bin"]
        let before = paths.map { private_size($0) }
        expect(before == [Int64(size),0,0],"\(before)")
        let report = try merge()!
        expect(report.completed == 1 && report.bytes == Int64(size),"\(report.bytes)")
        let after = paths.map { private_size($0) }
        expect(after == [0,0,0] && before.reduce(0,+)-after.reduce(0,+) == report.bytes,"\(before) -> \(after)")
        for path in paths { try expect(try same(path,data),path) }
        expect(report.before != nil && report.after != nil)
        try expect(try package().items.isEmpty)
        // A copy with a small own part stays below the threshold.
        let h = FileHandle(forUpdatingAtPath:one)!
        try h.write(contentsOf:data.prefix(4096)); try h.close()
        try compare()
        expect(private_size(one) > 0 && private_size(one) < mib)
        try expect(try package().items.isEmpty)
    }

    static func bundle() throws {
        let data = noise(6)
        var apps = [String]()
        for project in [alpha,beta] {
            let app = project+"/build/Demo.app"
            try put(app+"/Contents/Info.plist",Data("""
                <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.demo</string>
                <key>CFBundleExecutable</key><string>Demo</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>
                """.utf8))
            try put(app+"/Contents/Resources/data.pck",data)
            try FileManager.default.createDirectory(atPath:app+"/Contents/MacOS",withIntermediateDirectories:true)
            try FileManager.default.copyItem(atPath:"/bin/sleep",toPath:app+"/Contents/MacOS/Demo")
            try expect(try run("/usr/bin/codesign",["--force","--sign","-",app]) == 0)
            apps.append(app)
        }
        try compare()
        try expect(try package().items.count == 1)
        // A running app keeps its whole bundle.
        let p = Process()
        p.executableURL = URL(fileURLWithPath:apps[1]+"/Contents/MacOS/Demo")
        p.arguments = ["60"]
        try p.run(); children.append(p)
        let busy = try package()
        expect(busy.items.isEmpty && busy.waiting.map(\.code) == ["process_open"],"\(busy.waiting.map(\.code))")
        finish(p)
        try expect(try merge()!.completed == 1)
        for app in apps { try expect(try run("/usr/bin/codesign",["--verify","--deep","--strict",app]) == 0) }
    }
    static func run(_ tool: String,_ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath:tool)
        p.arguments = args
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    static func rules() throws {
        let (a,b,_) = try pair()
        try compare()
        let revision = { try db.revision() }
        // Kept paths and projects stay out and do not count as waiting.
        for (scope,selector) in [("path",b),("project","beta/build")] {
            let rule = Preference(id:scope,scope:scope,selector:selector,effect:"keep",until:nil,revision:0)
            try db.changePolicy(expected:try revision(),rule:rule)
            let found = try package()
            expect(found.items.isEmpty && found.waiting.isEmpty,selector)
            try db.changePolicy(expected:try revision(),removing:scope)
        }
        try expect(try package().items.count == 1)
        // A quiet period names the moment of the next useful look.
        setenv("DISKMOTH_RUHE","900",1)
        let fresh = try package()
        expect(fresh.items.isEmpty && fresh.waiting.map(\.code) == ["recent"])
        expect(fresh.retryAt! > epoch() && fresh.retryAt! <= epoch()+901)
        setenv("DISKMOTH_RUHE","0",1)
        // Registered results keep their identity.
        try db.run("""
            INSERT INTO artifacts(id,canonicalPath,generation,reviewState) VALUES('A_test',?,'g','released')
            """,[(b as NSString).deletingLastPathComponent])
        try expect(try package().items.isEmpty)
        try db.run("DELETE FROM artifacts")
        // Different letter case still means the same folder on this volume.
        try sessionStart(alpha,"case")
        try db.run("UPDATE session_roots SET canonicalPath=?",[alpha.replacingOccurrences(of:"alpha",with:"ALPHA")])
        try expect(try package().items.isEmpty)
        try db.run("DELETE FROM sessions")
        try expect(try package().items.count == 1)
        _ = a
    }

    static func indexing() throws {
        let (a,b,data) = try pair()
        // A stop keeps finished digests. The next run continues from there.
        let scan = try inventory(ScanOptions(root:root))
        _ = try archive.save(scan)
        for i in 0..<3 { for p in [alpha,beta] { try put(p+"/build/more\(i).bin",noise(UInt8(50+i))) } }
        var stop = false, blocks = 0
        let first = TwinIndexer(db:db,archive:archive,scan:scan,cancelled:{ stop })
        first.afterBlock = { _ in blocks += 1; if blocks == 30 { stop = true } }
        let part = try first.build(scanAt:scan.at)
        expect(part.partial == "cancelled","\(part.partial ?? "nil")")
        let stored = Int(try db.scalar("SELECT count(*) FROM file_hashes")!)!
        expect(stored > 0 && stored < 8,"\(stored)")
        let full = try compare()
        expect(full.partial == nil && full.groups.count == 4)
        // Changing a file while it is read never yields a digest.
        let c = try put(alpha+"/build/moving.bin",noise(90)), d = try put(beta+"/build/moving.bin",noise(90))
        let next = TwinIndexer(db:db,archive:archive,scan:scan)
        next.afterBlock = { path in if path == d { try! put(d,noise(90)+Data([1])) } }
        let moving = try next.build(scanAt:scan.at)
        expect(!moving.groups.contains { $0.files.contains { $0.path == c || $0.path == d } })
        // A nested repository belongs to nobody else.
        try FileManager.default.createDirectory(atPath:alpha+"/build/inner/.git",withIntermediateDirectories:true)
        try put(alpha+"/build/inner/copy.bin",data)
        let again = try compare()
        expect(!again.groups.contains { $0.files.contains { $0.path.contains("/inner/") } })
        try expect(try same(a,data) && same(b,data))
        // Without an index the answer says so instead of reporting zero.
        try FileManager.default.removeItem(at:archive.folder.appendingPathComponent("zwillinge.lzfse"))
        let brief = MergeBrief(service.view().merge())
        expect(brief.state == "index_missing" && brief.trigger == "next_scan")
    }

    static func remove(_ path: String) { expect(unlink(path) == 0,path) }
    static func openItems() throws -> [[String]] {
        try db.rows("SELECT state,coalesce(reason,'') FROM clone_items WHERE state NOT IN ('completed','failed')")
    }

    // After the swap something else is at the path. The newest file stays there, the old one is never removed.
    static func replaced() throws {
        let (_,_,data) = try pair()
        try compare()
        let target = try package().items[0].target.path, original = look(target).st_ino, newer = noise(77)
        for moment in ["exchanged","at_swap"] {
            var kept = ""
            let report = try steps { stage,path,staged in
                guard stage == moment else { return }
                kept = staged
                if moment == "exchanged" {
                    // A program saves a new version the usual way.
                    try put(path+".neu",newer); expect(rename(path+".neu",path) == 0)
                } else {
                    // Someone reaches into the private stage between the last look and the swap.
                    try put(staged+".fremd",newer); expect(rename(staged+".fremd",staged) == 0)
                }
            }!
            expect(report.completed == 0 && report.unresolved == 1 && report.bytes == 0,"\(moment) \(report)")
            try expect(try same(kept,data) && look(kept).st_ino == original,moment)
            try expect(try same(target,newer),moment)
            for _ in 0..<2 {
                try MergeRun.recover(db,archive:archive)
                try expect(try same(kept,data) && same(target,newer),moment)
                try expect(try openItems().map { $0[1] } == ["target_replaced"],"\(try openItems())")
            }
            // Only the person ends it: once the old version is taken away, the case closes.
            expect(rename(kept,target) == 0)
            try MergeRun.recover(db,archive:archive)
            try expect(try openItems().isEmpty && stage().isEmpty)
            try expect(look(target).st_ino == original && same(target,data))
            try compare()
        }
    }

    // An interruption after the swap, then the path is empty or the whole folder is elsewhere.
    static func restored() throws {
        struct Stop: Error {}
        let (_,_,data) = try pair()
        try compare()
        let target = try package().items[0].target.path, original = look(target).st_ino
        do { _ = try steps { stage,path,_ in if stage == "swapped" { remove(path); throw Stop() } }; expect(false) } catch is AgentError {}
        try expect(try same(target,data) && look(target).st_ino == original && stage().isEmpty)
        try expect(try db.scalar("SELECT reason FROM clone_items") == "restored")
        try compare()
        let folder = (target as NSString).deletingLastPathComponent
        do {
            _ = try steps { stage,_,_ in if stage == "swapped" { expect(rename(folder,folder+".weg") == 0); throw Stop() } }; expect(false)
        } catch is AgentError {}
        expect(stage().count == 1)
        try expect(try openItems().map { $0[1] } == ["folder_missing"])
        expect(rename(folder+".weg",folder) == 0)
        try MergeRun.recover(db,archive:archive)
        try expect(try same(target,data) && stage().isEmpty && openItems().isEmpty)
        try expect(try db.scalar("SELECT count(*) FROM clone_items WHERE state='completed'") == "1")
    }

    static func lateChanges() throws {
        let (_,_,data) = try pair()
        try compare()
        let target = try package().items[0].target.path, inode = look(target).st_ino
        let repo = ProjectRoot(target)!.path
        // Git takes the file into its index while the dialog is open. Bytes and dates stay the same.
        var report = try merge(confirm:{ _ in
            expect((try? run("/usr/bin/git",["-C",repo,"add","-f",target])) == 0); return true
        })!
        expect(report.completed == 0 && report.skipped == ["tracked":1],"\(report)")
        expect(look(target).st_ino == inode && stage().isEmpty)
        try expect(try run("/usr/bin/git",["-C",repo,"rm","-q","--cached",target]) == 0)
        // The old version cannot be removed. That is no success and stays open until it works.
        var kept = ""
        report = try steps { stage,_,staged in
            if stage == "retire_intent" { kept = staged; expect(chflags(staged,UInt32(UF_IMMUTABLE)) == 0) }
        }!
        expect(report.completed == 0 && report.unresolved == 1 && report.bytes == 0,"\(report)")
        try expect(try openItems() == [["retire_intent","remove_failed"]] && same(kept,data))
        try expect(try db.scalar("SELECT state FROM clone_plans ORDER BY rowid DESC LIMIT 1") == "needs_recovery")
        expect(chflags(kept,0) == 0)
        try MergeRun.recover(db,archive:archive)
        try expect(try openItems().isEmpty && stage().isEmpty && same(target,data))
    }

    // Every amount has a source that is really free, and nobody holds the freed blocks.
    static func amounts() throws {
        let data = noise(5)
        let a = try put(alpha+"/build/a.bin",data), b = try put(beta+"/build/b.bin",data)
        try compare()
        // One copy is kept for good, the other waits for a task. After the task nothing is free.
        let rule = Preference(id:"k",scope:"path",selector:a,effect:"keep",until:nil,revision:0)
        try db.changePolicy(expected:try db.revision(),rule:rule)
        try sessionStart(beta,"one")
        try expect(try package().waitingBytes == 0,"\(try package().waiting)")
        try db.changePolicy(expected:try db.revision(),removing:"k")
        // Two different events: neither is enough on its own.
        let user = try holder("f=open(path,'rb')",a)
        try expect(try package().waiting.map(\.code) == ["several"],"\(try package().waiting.map(\.code))")
        try expect(try package().waiting[0].held.count == 1)
        finish(user)
        // Now one copy is free, and the task alone decides about the other.
        try expect(try package().waiting.map(\.code) == ["session_active"] && package().waiting[0].held.projects == ["beta"],b)
    }

    static func journal() throws {
        // 40 copies in two batches. At the end no descriptor of a removed file is left.
        for i in 0..<40 { let d = noise(UInt8(i+90)); try put(alpha+"/build/\(i).bin",d); try put(beta+"/build/\(i).bin",d) }
        try compare()
        let full = try package()
        let part = try MergePackage.read(service.view(),db:db,limit:25)!
        expect(part.items.count == 25 && part.held["next_run"]?.count == 15 && part.bytes+part.waitingBytes == full.bytes)
        expect(MergeGate.trigger("next_run") == "next_merge")
        // Files that a run still holds: blocks of a removed file are only free without them.
        func descriptors() -> [String] {
            (0..<Int32(getdtablesize())).compactMap { fd in
                var path = [CChar](repeating:0,count:Int(MAXPATHLEN))
                return fcntl(fd,F_GETPATH,&path) == -1 ? nil:String(cString:path)
            }.filter { $0.contains("/build") || $0.contains("/ablage/") }
        }
        var last = ["unmeasured"]
        let watched = StorageService(archive:archive,capacityReading:{ last = descriptors(); return capacity(at:scanRoot)?.free })
        let report = try MergeRun.perform(db,service:watched,confirm:{ _ in true })!
        expect(report.completed == 40 && last.isEmpty,"\(last)")
        // A missing reading stays unknown and is no gain.
        try expect(try MergeReport.last(db)!["privateAfter"] is Int64)
        try db.run("UPDATE clone_items SET privateAfter=NULL WHERE seq=1")
        let partly = try MergeReport.last(db)!
        expect(partly["privateAfter"] is NSNull && partly["measuredCount"] as? Int == 39)
        // An interrupted pair from 3.2 keeps its files locked, but no longer blocks the rules.
        try db.run("INSERT INTO clone_plans VALUES('alt','m',1,0,'act','1','active',1,1,NULL,1,1)")
        try db.run("""
            INSERT INTO clone_items(planID,seq,sourceKey,targetKey,contentDigest,temporaryName,state)
            VALUES('alt',1,?,?,'d','.diskmoth-x','swapped')
            """,[alpha+"/build/0.bin",beta+"/build/0.bin"])
        try MergeRun.recover(db,archive:archive)
        try expect(try db.scalar("SELECT state FROM clone_plans WHERE id='alt'") == "needs_recovery")
        let rule = Preference(id:"k",scope:"path",selector:alpha+"/x",effect:"keep",until:nil,revision:0)
        try db.changePolicy(expected:try db.revision(),rule:rule)
        do { try db.guardClaims([beta+"/build"]); expect(false) } catch is AgentError {}
        // A prepared journal cannot send the recovery to other files.
        let outside = Archive.physical(archive.folder)+"/fremd.bin", secret = noise(9)
        try put(outside,secret)
        let ablage = Archive.physical(archive.folder)+"/ablage"
        try put(ablage+"/clone_x-1",secret); try put(ablage+"/anders",secret)
        try db.run("INSERT INTO clone_plans VALUES('clone_x','m',2,0,'act2','1','active',1,1,NULL,1,1)")
        for (seq,target,name) in [("1",outside,"clone_x-1"),("2",beta+"/build/leer.bin","anders"),("3",beta+"/build/leer3.bin","../fremd.bin")] {
            try db.run("""
                INSERT INTO clone_items(planID,seq,sourceKey,targetKey,contentDigest,temporaryName,state) VALUES('clone_x',?,?,?,'d',?,'intent')
                """,[seq,alpha+"/build/0.bin",target,name])
        }
        try MergeRun.recover(db,archive:archive)
        try expect(try db.rows("SELECT reason FROM clone_items WHERE planID='clone_x'").allSatisfy { $0[0] == "journal_invalid" })
        try expect(try same(outside,secret) && same(ablage+"/anders",secret) && same(ablage+"/clone_x-1",secret))
        expect(access(beta+"/build/leer.bin",F_OK) != 0)
    }
}
