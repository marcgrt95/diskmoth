import AppKit
import ImageIO

/// Only a native button can request a preview. Neither MCP nor WebKit receives file contents.
struct ReviewPreview {
    let names: [String]
    let images: [CGImage]
    let count: Int

    static func read(_ item: CleanupInbox.Output, db: AgentStore) throws -> ReviewPreview {
        guard item.preview, !privateAgentPath(item.path),
              let c = try ReviewQueue.cases(db,id:item.id).first, c.path == item.path,
              c.generation == item.generation, !c.manifest.isEmpty, c.state == "pending",
              let stamp = ArtifactStamp.read(item.path), c.origin == "legacy" || stamp.generation == item.generation else { throw AgentError.conflict }
        let hash = c.manifest
        let kind = c.origin == "legacy" ? "legacy-test":"review-run"
        var files = [TreeManifest.Record]()
        let deadline = Date().addingTimeInterval(4)
        guard try TreeManifest.read(item.path,kind:kind,deadline:deadline,remember:{
            if $0.depth == 1 { files.append($0) }
        }) == hash else { throw AgentError.conflict }
        var images = [CGImage]()
        for file in files where file.name.hasSuffix(".png") && images.count < 3 {
            let path = item.path + "/" + file.name
            guard Date() < deadline, !privateAgentPath(path), file.info.st_size <= 16*mib,
                  file.info.st_mode & S_IFMT == S_IFREG else { continue }
            let fd = open_local_file(path)
            guard fd >= 0 else { throw AgentError.conflict }
            let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer { try? handle.close() }
            var st = stat()
            guard fstat(fd,&st) == 0, st.st_dev == file.info.st_dev, st.st_ino == file.info.st_ino,
                  st.st_nlink == 1, local_data(&st) != 0, st.st_size == file.info.st_size,
                  let bytes = try handle.read(upToCount:16*Int(mib)), bytes.count == st.st_size,
                  let source = CGImageSourceCreateWithData(bytes as CFData,nil),
                  CGImageSourceGetType(source) as String? == "public.png",
                  let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [String:Any],
                  let w = props[kCGImagePropertyPixelWidth as String] as? Int,
                  let h = props[kCGImagePropertyPixelHeight as String] as? Int,
                  (1...12000).contains(w), (1...12000).contains(h), w*h <= 40_000_000,
                  let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                    kCGImageSourceCreateThumbnailFromImageAlways:true,
                    kCGImageSourceThumbnailMaxPixelSize:480] as CFDictionary) else { continue }
            images.append(image)
        }
        guard try TreeManifest.read(item.path,kind:kind,deadline:deadline) == hash,
              ArtifactStamp.read(item.path)?.generation == stamp.generation else { throw AgentError.conflict }
        return ReviewPreview(names:Array(files.prefix(6).map(\.name)),images:images,count:files.count)
    }

    @MainActor static func show(_ preview: ReviewPreview?, item: CleanupInbox.Output) {
        let alert = NSAlert()
        alert.messageText = preview == nil ? dm("Vorschau nicht verfügbar") : dm("Prüfausgabe · \(item.purpose)")
        alert.informativeText = preview.map { p in
            dm("\(p.count) Einträge · \(p.images.count) Miniaturen\n") + p.names.joined(separator:"\n") + "\n\n" + item.path
        } ?? dm("Der Ordner hat sich geändert oder lässt sich gerade nicht prüfen.")
        if let preview, !preview.images.isEmpty {
            let stack = NSStackView()
            stack.orientation = .horizontal
            stack.spacing = 6
            stack.frame = NSRect(x:0,y:0,width:preview.images.count*186,height:154)
            for image in preview.images {
                let view = NSImageView(image:NSImage(cgImage:image,size:.zero))
                view.imageScaling = .scaleProportionallyDown
                view.widthAnchor.constraint(equalToConstant:180).isActive = true
                view.heightAnchor.constraint(equalToConstant:154).isActive = true
                stack.addArrangedSubview(view)
            }
            alert.accessoryView = stack
        }
        alert.addButton(withTitle:dm("Schließen"))
        alert.runModal()
    }
}
