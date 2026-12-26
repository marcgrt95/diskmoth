import Foundation

/// The size on a card against the volume itself. Every case is removed for real afterwards.
@main struct SizeTests {
    static var failed = 0
    static func check(_ ok: Bool,_ name: String) { if !ok { failed += 1; print("FEHLER",name) } }
    static let root = scanRoot, day = 86_400

    static func noise(_ path: String,_ mb: Int) throws {
        try FileManager.default.createDirectory(atPath:(path as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
        var data = Data(count:mb*Int(mib))
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress,$0.count) }
        try data.write(to:URL(fileURLWithPath:path))
    }
    static func clone(_ from: String,_ to: String) throws {
        try FileManager.default.createDirectory(atPath:(to as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
        guard clonefile(from,to,0) == 0 else { fatalError("clonefile \(errno)") }
    }
    static func patch(_ path: String,_ at: Int) throws {
        let h = FileHandle(forUpdatingAtPath:path)!
        try h.seek(toOffset:UInt64(at)); try h.write(contentsOf:Data(repeating:7,count:Int(mib))); try h.close()
    }
    static func files() -> FileManager { .default }
    static func free() -> Int64 {
        let fd = open(root,O_RDONLY); sp_flush(fd); close(fd)
        var last = capacity(at:root)!.free
        for _ in 0..<20 { usleep(250_000); let now = capacity(at:root)!.free; if now == last { break }; last = now }
        return last
    }
    static func stack(_ name: String) -> Stack {
        let place = root+"/"+name, now = epoch()
        let members = try! FileManager.default.contentsOfDirectory(atPath:place).sorted().map {
            Stack.Member(path:place+"/"+$0,bytes:40*mib,files:2,born:now,changed:now,folder:true) }
        return Stack(id:"st_"+name,sign:.pile,title:name,place:place,members:members,count:members.count,bytes:Int64(members.count)*40*mib,
                     restingBytes:0,restingCount:0,days:[])
    }
    /// Returns the reading and checks it against the volume, one percent at most.
    @discardableResult
    static func measure(_ name: String,upper: Bool = false,removes: Bool = true) throws -> OwnSize {
        _ = free()
        let size = try OwnSize.read(stack(name)), before = free()
        guard removes else { return size }
        try FileManager.default.removeItem(atPath:root+"/"+name)
        let back = free()-before
        // The volume books its own records as well, a few blocks per file.
        let off = abs(back-size.bytes)
        print("\(name): genannt \(format(size.bytes)), frei geworden \(format(back)), Abweichung \(String(format:"%.2f",100*Double(off)/Double(max(1,back)))) %")
        check(off <= max(back/100,512*1024),"\(name): \(size.bytes) gegen \(back)")
        check(size.upper == upper && !size.partial,"\(name): Kennzeichen \(size)")
        return size
    }

    static func main() throws {
        guard let home = Archive.testLocation, home.path.hasPrefix("/private/tmp/diskmoth-groessen."), root.hasPrefix("/private/tmp/diskmoth-groessen.") else { fatalError("eigenes Volume fehlt") }
        let limit = 100*mib
        var rules = StackRules()
        func speaks(_ s: Stack,_ size: OwnSize) -> Bool { rules.told = [:]; return !rules.due([s],sizes:[s.id:size],now:epoch(),limit:limit).isEmpty }

        // Clones of an original that stays: only what each run added counts.
        try noise(root+"/vorlage.bin",40)
        for i in 0..<8 { try clone(root+"/vorlage.bin",root+"/klone/lauf-\(i)/spiel.pck"); try noise(root+"/klone/lauf-\(i)/bild.bin",2) }
        var s = stack("klone"), size = try measure("klone",removes:false)
        check(s.bytes > limit && !speaks(s,size),"Klone lösen keine Meldung aus")
        try measure("klone")

        // The same with a changed part in every clone.
        for i in 0..<8 { let p = root+"/teilweise/lauf-\(i)/spiel.pck"; try clone(root+"/vorlage.bin",p); try patch(p,i*3*Int(mib)) }
        size = try measure("teilweise")
        check(size.loose == 40*mib && size.more,"gemeinsame Blöcke nur genannt: \(size)")

        // The original is gone. What the runs share belongs to them, but a changed copy elsewhere could hold it too.
        try noise(root+"/unter-sich/lauf-0/spiel.pck",40)
        for i in 1..<6 { try clone(root+"/unter-sich/lauf-0/spiel.pck",root+"/unter-sich/lauf-\(i)/spiel.pck") }
        try patch(root+"/unter-sich/lauf-3/spiel.pck",0)
        try measure("unter-sich",upper:true)

        // Every run was changed and the original is gone. The reading stays below the truth and says so.
        try noise(root+"/alle-anders/lauf-0/spiel.pck",40)
        for i in 1..<4 { try clone(root+"/alle-anders/lauf-0/spiel.pck",root+"/alle-anders/lauf-\(i)/spiel.pck") }
        for i in 0..<4 { try patch(root+"/alle-anders/lauf-\(i)/spiel.pck",i*3*Int(mib)) }
        size = try measure("alle-anders",removes:false)
        check(size.more && size.loose > 30*mib && size.bytes < 10*mib,"unklarer Anteil ist benannt: \(size)")
        try FileManager.default.removeItem(atPath:root+"/alle-anders")

        // Real copies: the whole size, and the message.
        try noise(root+"/kopien/lauf-0/spiel.pck",40)
        let data = try Data(contentsOf:URL(fileURLWithPath:root+"/kopien/lauf-0/spiel.pck"))
        for i in 1..<5 {
            try FileManager.default.createDirectory(atPath:root+"/kopien/lauf-\(i)",withIntermediateDirectories:true)
            try data.write(to:URL(fileURLWithPath:root+"/kopien/lauf-\(i)/spiel.pck"))
        }
        // An unpacked package carries old dates. It still arrived today.
        for i in 0..<5 { for p in ["/spiel.pck",""] { try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:1_600_000_000)],ofItemAtPath:root+"/kopien/lauf-\(i)"+p) } }
        s = stack("kopien"); size = try measure("kopien",removes:false)
        check(size.fresh == size.bytes && size.freshCount == 5 && speaks(s,size),"echte Kopien lösen die Meldung aus: \(size)")
        // A week later nothing of it is new.
        let old = try OwnSize.read(s,now:epoch()+8*day)
        check(old.fresh == 0 && old.bytes == size.bytes && !speaks(s,old),"nach acht Tagen keine Meldung")
        try measure("kopien")

        // Two names: inside they count once, with a name outside they give nothing back.
        try noise(root+"/namen/lauf-0/a.bin",20); try noise(root+"/namen/lauf-1/b.bin",10)
        guard link(root+"/namen/lauf-0/a.bin",root+"/namen/lauf-0/zwei.bin") == 0, link(root+"/namen/lauf-1/b.bin",root+"/draussen.bin") == 0 else { fatalError("link") }
        size = try measure("namen")
        check(size.bytes == 20*mib,"harte Links \(size.bytes)")

        // Dated snapshots: the newest package only adds a name to a file that lay here before.
        try noise(root+"/schnappschuss/a-alt/daten.bin",30)
        try files().createDirectory(atPath:root+"/schnappschuss/b-neu",withIntermediateDirectories:true)
        guard link(root+"/schnappschuss/a-alt/daten.bin",root+"/schnappschuss/b-neu/daten.bin") == 0 else { fatalError("link") }
        try noise(root+"/schnappschuss/b-neu/neu.bin",5)
        let later = epoch()+OwnSize.week-1
        sleep(3)
        try files().createDirectory(atPath:root+"/schnappschuss/zwischen",withIntermediateDirectories:true)
        try files().moveItem(atPath:root+"/schnappschuss/b-neu",toPath:root+"/umweg"); try files().moveItem(atPath:root+"/umweg",toPath:root+"/schnappschuss/b-neu")
        try files().removeItem(atPath:root+"/schnappschuss/zwischen")
        size = try OwnSize.read(stack("schnappschuss"),now:later+2)
        check(size.freshCount == 1 && size.fresh == 5*mib && size.bytes == 35*mib,"alter Platz bleibt alt: \(size)")

        // Git repacks its store. Only growth counts as new, and it does count.
        try noise(root+"/repo/.git/objects/pack/a.pack",30)
        func store(_ week: Int64?) -> Stack { Stack(id:"st_git",sign:.checkpoint,title:"g",place:root+"/repo",members:[],count:0,bytes:30*mib,restingBytes:0,restingCount:0,days:[],weekAgo:week) }
        check(try OwnSize.read(store(30*mib)).fresh == 0 && OwnSize.read(store(nil)).fresh == 0,"umgepackt ist nicht neu")
        let git = try OwnSize.read(store(10*mib))
        check(git.fresh == 20*mib && git.bytes == 30*mib,"Zwischenstände melden ihr Wachstum: \(git)")

        // A folder nobody may read leaves a lower bound with its mark.
        try noise(root+"/zu/lauf-0/a.bin",8); try noise(root+"/zu/lauf-1/b.bin",8); chmod(root+"/zu/lauf-1",0)
        size = try OwnSize.read(stack("zu"))
        chmod(root+"/zu/lauf-1",0o755)
        check(size.partial && size.bytes == 8*mib,"unlesbar: \(size)")

        let archive = try Archive()
        try archive.save([size.stackID:size])
        check(archive.ownSizes() == [size.stackID:size],"Messung überlebt das Speichern")
        print(failed == 0 ? "Eigener Platz gegen das Volume OK":"\(failed) Fehler"); exit(failed == 0 ? 0:1)
    }
}
