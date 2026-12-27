import Foundation

extension ProviderRegistry {
    /// Never load an npm shim, Python virtualenv or executable from a workspace.
    /// No network services, shell, plugins, or shell initialization files.
    static func managerLocations(deadline: Date) -> [String] {
        guard Archive.testLocation==nil else { return [] }
        var result = [String]()
        let home = NSHomeDirectory()
        for tool in ["uv","pnpm"] {
            let path = "/opt/homebrew/bin/"+tool
            let binary = URL(fileURLWithPath:path).resolvingSymlinksInPath().path
            guard binary.hasPrefix("/opt/homebrew/Cellar/"+tool+"/"),let stamp = ArtifactStamp.read(binary),
                  !stamp.directory,FileManager.default.isExecutableFile(atPath:binary) else { continue }
            // Restrict the adapter to native installations. Ignore Corepack and project runtimes.
            let fd = open_local_file(binary)
            guard fd>=0 else { continue }
            defer { close(fd) }
            var magic: UInt32 = 0
            guard pread(fd,&magic,4,0)==4, [0xfeedfacf,0xbebafeca].contains(magic) else { continue }
            let flags = tool=="uv" ? ["--offline","--no-config","cache","dir"]:["store","path","--offline","--ignore-scripts"]
            func output(_ args: [String]) -> String? {
                let left = deadline.timeIntervalSinceNow
                guard left>0, let result = execute(binary,args,timeout:min(1,left),cwd:"/",outputLimit:65536,
                    environment:["HOME":home,"PATH":"/usr/bin:/bin","CI":"1","NO_UPDATE_NOTIFIER":"1",
                                 "PNPM_DISABLE_SELF_UPDATE_CHECK":"true","npm_config_userconfig":"/dev/null","npm_config_offline":"true"],clean:true),
                      result.status==0,let value = String(data:result.output,encoding:.utf8) else { return nil }
                return value.trimmingCharacters(in:.newlines)
            }
            guard let version = output(["--version"]),version.range(of:#"^(uv )?[0-9]+\.[0-9]+\.[0-9]+$"#,options:.regularExpression) != nil,
                  let location = output(flags), isUnder(location,home),owner(location)?.id=="packages",
                  ArtifactStamp.read(location)?.directory==true else { continue }
            result.append(tool+" · "+version+dm(" · lokaler Speicherort bestätigt"))
        }
        return result
    }

    static func enrich(_ r: inout ProviderReading,scan: Scan?,archive: Archive,activity: Activity? = nil) {
        guard let scan else { return }
        r.inventoryAt = scan.at
        switch r.providerID {
        case "clients":
            guard let index = archive.residue(for:scan),index.supplements==ResidueIndex.supplementVersion else { break }
            var clients = [String:SessionStorage]()
            for part in index.parts {
                guard let tool = SessionStorage.roots[part.key.location.worktree ?? ""],let logs = part.sessionStorage else { continue }
                clients[tool,default:SessionStorage()].merge(logs)
            }
            if !clients.isEmpty {
                r.state="available";r.reason="managed"
                r.allocatedBytes=checkedSum(clients.values.map(\.bytes))
                r.components=[:]
                for (tool,logs) in clients.sorted(by:{$0.key<$1.key}) {
                    r.components[tool+dm(" · Protokolle")]=logs.bytes
                    r.components[tool+dm(" · davon komprimiert")]=logs.compressedBytes
                    r.components[tool+dm(" · davon ältere Sitzungen")]=logs.olderPlainBytes
                }
            }
        case "packages","builds","models":
            if let activity {
                if r.providerID=="packages" { r.evidence += managerLocations(deadline:Date().addingTimeInterval(2)) }
                let roots = scan.entries.filter { owner($0.path)?.id==r.providerID }.prefix(64)
                let projects = Set(activity.processes.compactMap { process -> String? in
                    guard let cwd = process.cwd, let project = ProjectRoot(cwd),
                          activity.open.contains(where:{ file in file.pid==process.pid && roots.contains { isUnder(file.path,$0.path) } })
                    else { return nil }
                    return String(project.name.prefix(40))
                })
                if projects.isEmpty && r.providerID=="models" {
                    r.evidence.append(dm("Keine eindeutige Zuordnung zu einem laufenden Projekt. Weitere Nutzer sind möglich."))
                } else if !projects.isEmpty {
                    r.state="in_use"; r.reason="active"
                    r.evidence.append(dm("Geöffnete Dateien · ")+projects.sorted().prefix(3).joined(separator:", "))
                }
                if r.providerID=="packages" || r.providerID=="builds" {
                    let busy = roots.contains { item in
                        var st = stat()
                        return item.path.hasSuffix(".lock") || (lstat(item.path,&st)==0 && st.st_mode & S_IFMT == S_IFREG && st.st_nlink>1)
                    }
                    if busy { r.evidence.append(dm("Sperrdatei oder geteilte Datei im Inventar. Keine Freigabeschätzung.")) }
                }
            }
        default: break
        }
        if scan.incomplete { r.evidence.append(dm("Der letzte Scan erfasst nur einen Teil des Bestands.")) }
    }
}
