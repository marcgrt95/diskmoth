import AppKit
import Foundation

/// The words of the approval. Both views show the same frozen list, once by folder and once file by file.
struct MergeDialog {
    let title, folders, files: String
    /// A short list needs no summary.
    static let short = 20

    init(_ package: MergePackage) {
        let count = package.items.count
        title = count == 1 ? dm("1 Kopie mit einer identischen Datei zusammenlegen?"):dm("\(count.formatted(.number.locale(DiskLanguage.locale))) gleiche Dateien zusammenlegen?")
        let groups = MergePackage.groups(package.items)
        func amount(_ n: Int) -> String { n == 1 ? dm("1 Datei"):dm("\(n) Dateien") }
        func block(_ group: MergePackage.Group,_ lines: [String]) -> String {
            ([group.project,format(group.bytes),amount(group.items.count)].joined(separator:" · ")+"\n")+lines.joined(separator:"\n")
        }
        func size(_ n: Int64) -> String { format(n).padding(toLength:10,withPad:" ",startingAt:0) }
        files = groups.map { group in block(group,group.items.map { size($0.bytes)+$0.target.path }) }.joined(separator:"\n\n")
        folders = groups.map { group in
            block(group,Self.folders(group.items).map { size($0.bytes)+$0.path+" · "+amount($0.count) })
        }.joined(separator:"\n\n")
    }

    /// The first three folders below the project. Deeper ones count there.
    static func folders(_ items: [MergePackage.Item]) -> [(path: String,count: Int,bytes: Int64)] {
        var sums = [String:(Int,Int64)]()
        for item in items {
            let folder = (item.target.path as NSString).deletingLastPathComponent, root = TwinRoot(item.target.path)?.path ?? folder
            let parts = folder.dropFirst(root.count).split(separator:"/")
            let key = ([root]+parts.prefix(3).map(String.init)).joined(separator:"/")+(parts.count > 3 ? "/…":"")
            let old = sums[key] ?? (0,0)
            sums[key] = (old.0+1,old.1+item.bytes)
        }
        return sums.map { (path:$0.key,count:$0.value.0,bytes:$0.value.1) }.sorted { $0.bytes == $1.bytes ? $0.path < $1.path:$0.bytes > $1.bytes }
    }
}

/// Switches the list inside the open dialog.
final class MergeList: NSObject {
    private let words: MergeDialog
    let text: NSTextView
    let view: NSView

    init(_ words: MergeDialog,count: Int) {
        self.words = words
        let short = count <= MergeDialog.short
        text = NSTextView(frame:NSRect(x:0,y:0,width:560,height:0))
        text.isEditable = false
        text.drawsBackground = false
        text.font = NSFont.monospacedSystemFont(ofSize:11,weight:.regular)
        text.string = short ? words.files:words.folders
        text.setAccessibilityLabel(dm("Dateien, die danach dieselben Speicherblöcke nutzen"))
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width:560,height:CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.sizeToFit()
        let lines = text.string.split(separator:"\n",omittingEmptySubsequences:false).count
        let height = min(240,CGFloat(lines)*18+24), extra: CGFloat = short ? 0:28
        let scroll = NSScrollView(frame:NSRect(x:0,y:extra,width:560,height:height))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = text
        view = NSView(frame:NSRect(x:0,y:0,width:560,height:height+extra))
        view.addSubview(scroll)
        super.init()
        guard !short else { return }
        let box = NSButton(checkboxWithTitle:dm("Dateien einzeln anzeigen"),target:self,action:#selector(toggle(_:)))
        box.frame = NSRect(x:0,y:0,width:560,height:20)
        view.addSubview(box)
    }

    @objc func toggle(_ box: NSButton) {
        text.string = box.state == .on ? words.files:words.folders
        text.sizeToFit()
        text.scrollToBeginningOfDocument(nil)
    }
}
