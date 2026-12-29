import Foundation

if ProcessInfo.processInfo.environment["DISKMOTH_HOME"] != nil, Archive.testLocation == nil {
    FileHandle.standardError.write(Data("DISKMOTH_HOME braucht einen eigenen absoluten Verlaufspfad.\n".utf8))
    exit(2)
}

// launchd gives an app 256 descriptors. A merge holds five per file for a moment.
var files = rlimit()
if getrlimit(RLIMIT_NOFILE,&files) == 0, files.rlim_cur < 4096 { files.rlim_cur = min(4096,files.rlim_max); setrlimit(RLIMIT_NOFILE,&files) }

// Looking changes nothing, not even the date of the last access. Checks of signatures read on threads of macOS.
_ = setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES,IOPOL_SCOPE_PROCESS,IOPOL_ATIME_UPDATES_OFF)

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == RestartGuard.command {
    exit(RestartGuard.run(Array(CommandLine.arguments.dropFirst(2))))
}

if CommandLine.arguments.dropFirst().elementsEqual(["hook-receive"]) {
    do { try HookDelivery.receive(); exit(0) }
    catch { exit((error as? AgentError)?.status ?? 5) }
}

if !runCommandLine(CommandLine.arguments) {
    // A build product must never silently become the production monitor.
    if Bundle.main.bundleURL.resolvingSymlinksInPath().pathComponents.contains(".build") {
        guard Archive.testLocation != nil, scanRoot != dataRoot, scanRoot != "/",
              DirectoryStamp.read(readablePath(scanRoot)) != nil else { exit(2) }
    }
    runApplication()
}
