import AppKit
import Foundation
import Quartz
import ServiceManagement
import UserNotifications
import WebKit

final class StorageApp: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private let testing = Archive.testLocation != nil
    private var monitor: Monitor?
    private var board = Board()
    private var ready = false
    private var previewActive = false
    private var previewing = false
    private var loadFrames = [HealthFrame]()
    private var sentLoad = Set<Int>()
    private var loadFailed = false
    private var loadExpanded = false
    private var lastStale = true
    private var menuLoad = Archive.testLocation == nil && UserDefaults.standard.bool(forKey:"showSystemLoad")
    private var sentScan: Int?
    private var sentResidue: String?
    private var status: NSStatusItem!
    private var window: PreviewWindow!
    private var web: WKWebView!
    private var error: String?

    // Both editions share one production sampler per login. Keep the descriptor
    // open for the GUI lifetime. An isolated fixture still has its own archive lock.
    private var samplerLock: Int32 = -1
    private func claimSampler() -> Bool {
        guard let cache = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first else { return false }
        let fd = open(cache.appendingPathComponent("io.github.marcgrt95.diskmoth.monitor.lock").path,
                      O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var st = stat()
        guard fstat(fd,&st) == 0, st.st_uid == getuid(), st.st_nlink == 1,
              st.st_mode & S_IFMT == S_IFREG, flock(fd,LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        samplerLock = fd
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Never two symbols: whoever comes second shows the first one and leaves.
        if let pid = (try? Archive(create:false))?.owner(), pid != getpid() { yield(pid) }
        guard testing || claimSampler() else { exit(2) }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let symbol = NSImage(named: "MenuBarTemplate")
        symbol?.isTemplate = true
        symbol?.accessibilityDescription = "DiskMoth"
        status.button?.image = symbol ?? NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "DiskMoth")
        status.button?.target = self
        status.button?.action = #selector(showFromMenu)
        status.button?.toolTip = "DiskMoth"
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let source = DiskLanguage.pageScript {
            configuration.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        configuration.userContentController.add(self, name: "storage")
        web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        web.underPageBackgroundColor = .windowBackgroundColor
        window = PreviewWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = testing ? dm("DiskMoth (Prüfung)") : "DiskMoth"
        window.minSize = NSSize(width: 760, height: 520)
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        if !testing {
            window.setFrameAutosaveName("DiskMoth")
            if !window.setFrameUsingName("DiskMoth") { window.center() }
        } else {
            window.center()
        }
        if testing { loadPage() }

        do {
            let archive = try Archive()
            let monitor = Monitor(archive: archive) { [weak self] in self?.refresh($0) }
            monitor.onHealth = { [weak self] frames, failed in
                guard let self else { return }
                self.loadFrames = frames
                self.loadFailed = failed
                self.updateMenu()
                self.sendLoad()
            }
            monitor.confirmMerge = { [weak self] in self?.confirmMerge($0) ?? false }
            monitor.confirmSteps = { [weak self] in self?.confirmSteps($0) ?? false }
            monitor.confirmStack = { [weak self] in self?.confirmStack($0,mode:$1) ?? false }
            monitor.confirmSimulator = { [weak self] in self?.confirmSimulator($0) ?? false }
            monitor.onAlarm = { [weak self] stack,size,gain in self?.announce(stack,size:size,gain:gain) }
            monitor.confirm = { [weak self] members,plan in self?.confirmDeletion(members,plan:plan) ?? false }
            monitor.onScan = { [weak self] _ in self?.sendScan(force: true) }
            monitor.onOutage = { [weak self] outage in DispatchQueue.main.async { self?.announce(outage) } }
            monitor.onBusy = { [weak self] pid in if pid != getpid() { self?.yield(pid) } }
            self.monitor = monitor
            handleTermination()
            monitor.start()
        } catch {
            board.error = dm("Der Messverlauf lässt sich nicht anlegen. \(error.localizedDescription)")
        }

        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !ProcessInfo.processInfo.arguments.contains("--background") && !atLogin { show() }
        if testing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                let window = status.button?.window
                print("Menüleiste: sichtbar \(status.isVisible), Rahmen \(window?.frame ?? .zero), unverdeckt \(window?.occlusionState.contains(.visible) ?? false), Titel „\(status.button?.title ?? "")“")
                fflush(stdout)
            }
        }
        if testing, let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--skript"),
           index + 1 < ProcessInfo.processInfo.arguments.count {
            runScript(ProcessInfo.processInfo.arguments[index + 1])
        }
    }

    private func yield(_ pid: Int32) {
        if !ProcessInfo.processInfo.arguments.contains("--background"), let running = NSRunningApplication(processIdentifier:pid) {
            if #available(macOS 14, *) { running.activate(options: []) }
            else { running.activate(options: [.activateIgnoringOtherApps]) }
        }
        exit(0)
    }

    /// kill, an installer and the end of a session send this signal. It counts as an orderly end.
    /// A handler, not "ignore": children would inherit the latter and never stop on request.
    private func handleTermination() {
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal:SIGTERM,queue:.global(qos:.userInitiated))
        source.setEventHandler { [weak self] in
            self?.monitor?.leaving()
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
            DispatchQueue.global().asyncAfter(deadline:.now()+10) { exit(0) }
        }
        source.resume()
        termination = source
    }
    private var termination: DispatchSourceSignal?

    private func announce(_ outage: Outage) {
        guard !testing, Bundle.main.bundleIdentifier != nil else {
            try? (outage.title+"\n"+outage.text).write(to:Archive.location().appendingPathComponent("mitteilung.txt"),atomically:true,encoding:.utf8)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options:[.alert]) { allowed,_ in
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = outage.title
            content.body = outage.text
            center.add(UNNotificationRequest(identifier:"outage-\(outage.to)",content:content,trigger:nil))
        }
    }

    @objc private func showFromMenu() {
        show()
        openLoad = menuLoad && !ready && board.pendingDialogs.isEmpty
        if menuLoad && ready && board.pendingDialogs.isEmpty {
            web.evaluateJavaScript("window.storageHealth()")
        }
    }

    private func sendLoad() {
        guard ready, canShowPreview else { return }
        let panel = HealthPanel(loadFrames,known:sentLoad,expanded:loadExpanded,menu:menuLoad,
                                saveFailed:loadFailed,now:epoch())
        guard let data = try? JSONEncoder().encode(panel), let payload = String(data:data,encoding:.utf8) else { return }
        lastStale = panel.stale
        sentLoad = Set(panel.order)
        web.callAsyncJavaScript("window.storageLoad(JSON.parse(payload))",
            arguments:["payload":payload],in:nil,in:.page) { [weak self] result in
            if case .failure = result { self?.sentLoad = [] }
        }
    }

    private var pageRequested = false
    private var systemPage = false
    private func syncSystem() {
        monitor?.showSystem(systemPage && canShowPreview && (testing || window.occlusionState.contains(.visible)))
    }
    func windowDidChangeOcclusionState(_ notification: Notification) { syncSystem() }
    private var openLoad = false
    private func loadPage() {
        guard !pageRequested, let page = Bundle.main.url(forResource:"index",withExtension:"html") else { return }
        pageRequested = true
        web.loadFileURL(page,allowingReadAccessTo:page.deletingLastPathComponent())
    }

    @objc private func show() {
        loadPage()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        monitor?.setWatching(true)
        syncSystem()
        monitor?.setHealthVisible(loadExpanded)
        sendState()
        sendLoad()
        sendScan(force: false)
    }

    private func endPreview() {
        // Only the automatic start preview is tied to visibility. Keep manual selections.
        if previewActive {
            previewActive = false
            monitor?.select(from: nil, to: nil)
        }
    }

    // A window switch is not a cancellation. A closed window or an explicit stop is.
    private lazy var stackFocus = newStackFocus()
    private func newStackFocus() -> StackDialogFocus {
        StackDialogFocus { [weak self] in
            guard let self else { return false }
            return self.window.isVisible && self.attended
        }
    }

    func windowDidBecomeKey(_ notification: Notification) { stackFocus.resume() }

    private func cancelStackDialog() {
        stackFocus.cancel()
        stackFocus = newStackFocus()
    }

    func windowWillClose(_ notification: Notification) {
        cancelStackDialog()
        monitor?.forgetStack()
        endPreview()
        monitor?.setWatching(false)
    }

    func windowDidMiniaturize(_ notification: Notification) { pauseDetails() }
    func applicationDidHide(_ notification: Notification) { pauseDetails() }
    func windowDidDeminiaturize(_ notification: Notification) { resumeDetails() }
    func applicationDidUnhide(_ notification: Notification) { resumeDetails() }

    private func pauseDetails() {
        endPreview()
        monitor?.setWatching(false)
        monitor?.setHealthVisible(false)
    }

    private func resumeDetails() {
        guard canShowPreview else { return }
        monitor?.setWatching(true)
        syncSystem()
        monitor?.setHealthVisible(loadExpanded)
        sendLoad()
    }

    private var canShowPreview: Bool {
        window.isVisible && !window.isMiniaturized && !NSApp.isHidden
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.leaving()
        monitor?.finish()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        if openLoad && window.isVisible && board.pendingDialogs.isEmpty {
            web.evaluateJavaScript("window.storageHealth()")
        }
        systemPage = false
        syncSystem()
        openLoad = false
        loadExpanded = false
        monitor?.setHealthVisible(false)
        sentResidue = nil
        sentLoad = []
        sendState()
        sendLoad()
        sendScan(force: true)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let expected = Bundle.main.url(forResource: "index", withExtension: "html")
        decisionHandler(action.request.url == expected ? .allow : .cancel)
    }

    private func updateMenu() {
        guard let free = board.free else { return }
        let number = Double(free) / Double(gb)
        let falling = board.rate <= -200 * mib
        let alert = board.projectWatch?.leaders.first { $0.alert }
        status.button?.title = " \(Int(number)) GB" + (falling ? " ▼" : "") + (alert == nil ? "" : " •")
        let goal = Double(board.target) / Double(gb)
        var tip = board.target > 0
            ? String(format: dm("%.1f GB frei · Ziel %.0f GB"), locale: DiskLanguage.locale, number, goal)
            : String(format: dm("%.1f GB frei"), locale: DiskLanguage.locale, number)
        if falling { tip += dm(" · der freie Platz sinkt um ") + format(-board.rate) + dm(" pro Minute") }
        if let projected = board.trend?.projectedLoss15m {
            tip += dm("\nBleibt das Tempo gleich, sind in 15 Minuten etwa \(format(projected)) weniger frei.")
        }
        if let alert, let watch = board.projectWatch, let from = watch.from {
            tip += dm("\n\(alert.project) · \(alert.approximate ? "≈ " : "")\(format(alert.delta, signed: true)) von \(clock(from, day: true)) bis \(clock(watch.to, day: true))")
            if alert.excluded > 0 { tip += dm(" · \(alert.excluded) Ordner ohne Vergleich") }
        }
        if !board.pendingDialogs.isEmpty {
            status.button?.title += " •"
            tip += dm("\nÖffne DiskMoth, um die Auswahl zu bestätigen.")
        }
        if let latest = loadFrames.last, (0...HealthHistory.freshness).contains(epoch() - latest.at) {
            var readings: [String] = []
            if let cpu = latest.cpu { readings.append("CPU \(Int(cpu.rounded())) %") }
            if let used = latest.ram, let total = latest.total, total > 0 {
                readings.append("RAM \(Int((100 * Double(used) / Double(total)).rounded())) %")
            }
            if !readings.isEmpty {
                let text = readings.joined(separator:" · ")
                tip += "\n" + text
                if menuLoad { status.button?.title += " · " + text }
            }
        }
        status.button?.toolTip = tip
    }

    private func refresh(_ next: Board) {
        // Whatever begins to delete, also an approval from earlier: a film on show would be a file in use.
        if next.stacks?.active != nil, board.stacks?.active == nil { window?.closePreview() }
        board = next
        updateMenu()
        let stale = loadFrames.last.map { !(0...HealthHistory.freshness).contains(epoch() - $0.at) } ?? true
        if stale != lastStale { sendLoad() }
        sendState()
    }

    private func sendState() {
        guard ready, window.isVisible, testing || canShowPreview else { return }
        var state = board
        if state.residueKey == sentResidue { state.residues = nil }
        else {
            state.residues?.labels = ResidueReport.kinds
            state.residues?.messages = ResidueReport.reasons
        }
        guard let data = try? JSONEncoder().encode(state),
              let payload = String(data: data, encoding: .utf8) else { return }
        sentResidue = state.residueKey
        let service = SMAppService.mainApp.status
        let login = service == .enabled ? "enabled" : service == .requiresApproval ? "approval" : "off"
        web.callAsyncJavaScript("window.storageUpdate(JSON.parse(payload), login, error)",
                                arguments: ["payload": payload, "login": login, "error": error ?? ""],
                                in: nil, in: .page, completionHandler: nil)
    }

    /// The scan with all entries is large. It goes to the page once per scan, not with every pulse.
    private func sendScan(force: Bool) {
        guard ready, window.isVisible, testing || canShowPreview else { return }
        monitor?.currentScan { [weak self] scan in
            guard var scan else { return }
            scan.residue = nil
            guard let data = try? JSONEncoder().encode(scan),
                  let payload = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self, force || self.sentScan != scan.at else { return }
                self.sentScan = scan.at
                self.web.callAsyncJavaScript("window.storageScan(JSON.parse(payload))", arguments: ["payload": payload],
                                             in: nil, in: .page, completionHandler: nil)
            }
        }
    }

    private func setLogin(_ enabled: Bool) {
        do {
            let service = SMAppService.mainApp
            if enabled && service.status != .enabled && service.status != .requiresApproval { try service.register() }
            if !enabled && (service.status == .enabled || service.status == .requiresApproval) { try service.unregister() }
            error = nil
        } catch {
            self.error = dm("DiskMoth konnte den automatischen Start bei der Anmeldung nicht ändern. \(error.localizedDescription)")
        }
        sendState()
    }

    /// A person must have the window in front. Only a test with its own archive may run behind other apps,
    /// and the paths of its package must be artificial as well.
    private var attended: Bool {
        let environment = ProcessInfo.processInfo.environment
        return window.isKeyWindow || testing && (environment["DISKMOTH_TEST_ZUSAMMENLEGEN"] != nil || environment["DISKMOTH_TEST_STAPEL"] != nil || environment["DISKMOTH_TEST_SIMULATOR"] != nil ||
                                                 environment["DISKMOTH_TEST_BESTAETIGEN"] == "1")
    }

    /// The dialog is the only way into a merge. It lists every file that gets new blocks.
    private func confirmMerge(_ package: MergePackage) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let paths = package.items.flatMap { [$0.source.path,$0.target.path] }
        let simulated = testing && Archive.permitsTestConfirmation(paths:paths)
        if simulated, environment["DISKMOTH_TEST_BESTAETIGEN"] == "1" { return true }
        guard window.isVisible, window.isKeyWindow || simulated && attended else { return false }
        let count = package.items.count
        let alert = NSAlert()
        let words = MergeDialog(package)
        alert.messageText = words.title
        alert.informativeText = DiskLanguage.german ? """
            Du sparst schätzungsweise \(format(package.bytes)). Pfade, Inhalte, Zugriffsrechte und Datum bleiben gleich.

            Alle Kopien teilen sich danach dieselben Datenblöcke auf der Festplatte. Ist dort ein Block defekt, betrifft das alle Kopien. Ändert ein Programm eine Datei, belegt der geänderte Teil wieder eigenen Platz.

            DiskMoth prüft jede Datei direkt vor dem Tausch erneut. Geänderte Dateien und Dateien, die gerade in Gebrauch sind, bleiben unberührt.
            """ : """
            Estimated savings: \(format(package.bytes)). File paths, contents, permissions and dates stay the same.

            Copies will share disk blocks. If a shared block fails, every copy that uses it is affected. Editing a file allocates new space for the parts that change.

            DiskMoth checks each file again just before the swap. Changed files and files in use are left untouched.
            """
        // The list keeps the target of its checkbox alive until the answer.
        let list = MergeList(words,count:count)
        alert.accessoryView = list.view
        let cancel = alert.addButton(withTitle:dm("Abbrechen"))
        cancel.keyEquivalent = "\r"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        alert.window.initialFirstResponder = cancel
        let merge = alert.addButton(withTitle:dm("Zusammenlegen"))
        merge.keyEquivalent = ""
        let escape = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in
            if event.window == alert.window && event.keyCode == 53 { cancel.performClick(nil); return nil }
            return event
        }
        defer { if let escape { NSEvent.removeMonitor(escape) } }
        if simulated, let mode = environment["DISKMOTH_TEST_ZUSAMMENLEGEN"] {
            let click = Timer(timeInterval:0.6,repeats:false) { _ in
                // The words are the approval, so the test reads them instead of a picture.
                let shown = [alert.messageText,alert.informativeText]+(count <= MergeDialog.short ? []:[words.folders])+[words.files]+alert.buttons.map(\.title)
                try? shown.joined(separator:"\n\n").write(to:Archive.location().appendingPathComponent("dialog-"+mode+".txt"),atomically:true,encoding:.utf8)
                if mode == "confirm" { merge.performClick(nil) }
                else if let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
                    windowNumber:alert.window.windowNumber,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",
                    isARepeat:false,keyCode:53) { NSApp.sendEvent(key) }
            }
            RunLoop.main.add(click,forMode:.modalPanel)
        }
        if window.isKeyWindow { NSApplication.shared.activate(ignoringOtherApps:true) }
        return withExtendedLifetime(list) { alert.runModal() == .alertSecondButtonReturn }
    }

    /// The only way to delete packages of a stack. It shows the frozen list and says what is lost.
    private func confirmStack(_ package: StackPackage,mode: StackDesk.Mode) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let simulated = testing && Archive.permitsTestConfirmation(paths:package.units.map(\.path)+package.units.compactMap(\.witness))
        if simulated, environment["DISKMOTH_TEST_BESTAETIGEN"] == "1" { return true }
        guard package.sound, !package.isEmpty, window.isVisible, window.isKeyWindow || simulated && attended else { monitor?.stackUnseen(); return false }
        return ask(StackDialog(package,later:mode == .later),simulated:simulated)
    }

    /// The file states of Codex have a dialog of their own. It names what exists nowhere else.
    private func confirmSteps(_ finding: StackCheckpoint) -> Bool {
        let simulated = testing && Archive.permitsTestConfirmation(paths:[finding.repo])
        guard !finding.parts.isEmpty, window.isVisible, window.isKeyWindow || simulated && attended else { monitor?.stackUnseen(); return false }
        return ask(StackDialog(finding),simulated:simulated)
    }

    /// The only way to reset a simulated device. It names every app that goes.
    private func confirmSimulator(_ device: SimDevice) -> Bool {
        let simulated = testing && Archive.permitsTestConfirmation(paths:[device.path])
        guard window.isVisible, window.isKeyWindow || simulated && attended else { return false }
        let words = SimDialog(device)
        return ask(words.title,words.text,words.list,words.button,simulated:simulated,test:"DISKMOTH_TEST_SIMULATOR",label:dm("Das Gerät und seine Apps"))
    }

    private func ask(_ words: StackDialog,simulated: Bool) -> Bool {
        ask(words.title,words.text,words.list,words.button,tick:words.tick,simulated:simulated,test:"DISKMOTH_TEST_STAPEL",label:dm("Welche Pakete DiskMoth löscht und welche du behältst"))
    }

    private func ask(_ title: String,_ words: String,_ list: String,_ button: String,tick: String? = nil,simulated: Bool,test: String,label: String) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let alert = NSAlert()
        alert.alertStyle = tick == nil ? .warning:.critical
        alert.messageText = title
        alert.informativeText = words
        let text = NSTextView(frame:NSRect(x:0,y:0,width:560,height:0))
        text.isEditable = false
        text.drawsBackground = false
        text.font = NSFont.monospacedSystemFont(ofSize:11,weight:.regular)
        text.string = list
        text.setAccessibilityLabel(label)
        let lines = list.split(separator:"\n",omittingEmptySubsequences:false).count
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:560,height:min(240,CGFloat(lines)*17+16)))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = text
        text.autoresizingMask = [.width]
        text.sizeToFit()
        let lock = tick.map { TickLock($0,above:scroll) }
        alert.accessoryView = lock?.view ?? scroll
        let cancel = alert.addButton(withTitle:dm("Abbrechen"))
        cancel.keyEquivalent = "\r"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        alert.window.initialFirstResponder = cancel
        let delete = alert.addButton(withTitle:button)
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        lock?.guards(delete)
        let escape = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in
            if event.window == alert.window && event.keyCode == 53 { cancel.performClick(nil); return nil }
            return event
        }
        defer { if let escape { NSEvent.removeMonitor(escape) } }
        if simulated, let mode = environment[test] {
            let click = Timer(timeInterval:0.6,repeats:false) { _ in
                // A click on a locked button must not do anything.
                if mode == "confirm", let lock {
                    guard !delete.isEnabled else { return cancel.performClick(nil) }
                    delete.performClick(nil)
                    lock.box.performClick(nil)
                }
                let shown = [alert.messageText,alert.informativeText,text.string]+[tick].compactMap { $0 }+alert.buttons.map(\.title)
                if let view = alert.window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in:view.bounds) {
                    view.cacheDisplay(in:view.bounds,to:rep)
                    try? rep.representation(using:.png,properties:[:])?.write(to:Archive.location().appendingPathComponent("stapeldialog-"+mode+".png"),options:.atomic)
                }
                try? shown.joined(separator:"\n\n").write(to:Archive.location().appendingPathComponent((test.hasSuffix("STAPEL") ? "stapeldialog-":"simulatordialog-")+mode+".txt"),atomically:true,encoding:.utf8)
                if mode == "confirm" { delete.performClick(nil) }
                else if let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
                    windowNumber:alert.window.windowNumber,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",
                    isARepeat:false,keyCode:53) { NSApp.sendEvent(key) }
            }
            RunLoop.main.add(click,forMode:.modalPanel)
        }
        if window.isKeyWindow { NSApplication.shared.activate(ignoringOtherApps:true) }
        return withExtendedLifetime(lock) { alert.runModal() == .alertSecondButtonReturn && lock?.open != false }
    }

    /// One system message per stack and day. macOS asks the person for permission the first time.
    private func announce(_ stack: Stack,size: OwnSize,gain: Int64?) {
        guard !testing, Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options:[.alert]) { allowed,_ in
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = dm("Der Stapel \(stack.title) wächst")
            content.body = StackDialog.alarm(size,gain:gain)
            center.add(UNNotificationRequest(identifier:"stack-"+stack.id,content:content,trigger:nil))
        }
    }

    private func confirmDeletion(_ members: [Member], plan: PreparedPlan) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        if testing, environment["DISKMOTH_TEST_BESTAETIGEN"] == "1",
           Archive.permitsTestConfirmation(paths: members.map(\.path)) {
            return true
        }
        let total = members.reduce(Int64(0)) { $0 + $1.bytes }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = members.count == 1 ? dm("Diesen Ordner endgültig löschen?") : dm("Diese \(members.count) Ordner endgültig löschen?")
        let estimate = members.allSatisfy { $0.privateBytes != nil } ? format(members.reduce(Int64(0)) { $0 + ($1.privateBytes ?? 0) }) : dm("offen")
        let origin = plan.manual == true ? dm("Auswahl in der App") : dm("Anfrage über CLI oder MCP")
        let time = DateFormatter.localizedString(from:Date(timeIntervalSince1970:Double(plan.createdAt)),dateStyle:.short,timeStyle:.short)
        alert.informativeText = dm("\(origin) · \(time)\n\(plan.title)\n\n\(format(total)) belegt\nGeschätzter Gewinn · \(estimate)\n\nDiskMoth löscht die Auswahl endgültig, ohne sie in den Papierkorb zu legen. Danach misst DiskMoth den freien Platz.")
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 0))
        text.isEditable = false
        text.drawsBackground = false
        text.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        text.string = members.map { format($0.bytes).padding(toLength: 10, withPad: " ", startingAt: 0) + $0.path }.joined(separator: "\n")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: min(220, CGFloat(members.count) * 36 + 32)))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = text
        text.autoresizingMask = [.width]
        text.sizeToFit()
        alert.accessoryView = scroll
        let cancel = alert.addButton(withTitle:dm("Abbrechen"))
        cancel.keyEquivalent = "\r"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        alert.window.initialFirstResponder = cancel
        let delete = alert.addButton(withTitle: dm("Endgültig löschen"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in
            if event.window == alert.window && event.keyCode == 53 {
                cancel.performClick(nil)
                return nil
            }
            return event
        }
        defer { if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) } }
        if testing, Archive.permitsTestConfirmation(paths:members.map(\.path)),
           environment["DISKMOTH_TEST_ESCAPE"] == "1" {
            let escape = Timer(timeInterval:0.7,repeats:false) { _ in
                if let view = alert.window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in:view.bounds) {
                    view.cacheDisplay(in:view.bounds,to:rep)
                    try? rep.representation(using:.png,properties:[:])?.write(to:Archive.location().appendingPathComponent("dialog.png"),options:.atomic)
                }
                if let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
                    windowNumber:alert.window.windowNumber,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",
                    isARepeat:false,keyCode:53) { NSApp.sendEvent(key) }
            }
            RunLoop.main.add(escape,forMode:.modalPanel)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        let value = body["value"]
        switch action {
        case "systemView":
            guard let enabled = value as? Bool else { return }
            systemPage = enabled
            syncSystem()
        case "healthView":
            guard let enabled = value as? Bool else { return }
            loadExpanded = enabled
            monitor?.setHealthVisible(enabled)
            sendLoad()
        case "healthMenu":
            guard let enabled = value as? Bool, window.isVisible else { return }
            menuLoad = enabled
            if !testing { UserDefaults.standard.set(enabled,forKey:"showSystemLoad") }
            updateMenu()
            sendLoad()
        case "openPending","declinePending":
            guard message.webView === web, window.isKeyWindow, NSApp.isActive, let id = value as? String,
                  board.pendingDialogs.contains(where:{ $0.id == id && $0.expiresAt > epoch() }) else { return }
            monitor?.openPending(id,decline:action=="declinePending")
        case "decision":
            guard message.webView === web, window.isVisible, let request = value as? JSONObject,
                  let op = request["operation"] as? String, let args = request["args"] as? JSONObject else { return }
            if ["prepare","approve","close","resolve","continue","photoReading","readProvider","cancelReading","recheckClone"].contains(op), !window.isKeyWindow { return }
            if op == "preview" {
                guard !previewing, board.decisions?.operation == "reviews", let id = args["id"] as? String else { return }
                previewing = true
                DispatchQueue.global(qos:.userInitiated).async { [weak self] in
                    let db = try? AgentStore(Archive.location())
                    let item = db.flatMap { try? ReviewQueue.cases($0,id:id).first?.preview }
                    let preview = item.flatMap { output in db.flatMap { try? ReviewPreview.read(output,db:$0) } }
                    DispatchQueue.main.async { [weak self] in
                        self?.previewing = false
                        if let item { ReviewPreview.show(preview,item:item) }
                    }
                }
            } else { monitor?.decision(request) }
        case "trace":
            guard message.webView === web, let selection = value as? JSONObject,
                  let id = selection["id"] as? String, sessionKey(id), let revision = selection["revision"] as? Int,
                  let panel = board.traces, (panel.incidents + panel.runs).contains(where:{ $0.id == id && $0.revision == revision })
            else { return }
            monitor?.trace(id,revision:revision)
        case "workspace-add":
            guard message.webView === web, window.isKeyWindow, NSApp.isActive, !testing else { return }
            let panel = NSOpenPanel()
            panel.title = dm("Projektordner auswählen")
            panel.message = dm("Wähle den Hauptordner eines Git-Repositorys oder den gemeinsamen Ordner mehrerer Projekte.")
            panel.prompt = dm("Auswählen")
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = false
            panel.resolvesAliases = false
            panel.directoryURL = URL(fileURLWithPath:ProjectRoot.home)
            panel.beginSheetModal(for:window) { [weak self] response in
                guard response == .OK, let url = panel.url, url.isFileURL else { return }
                self?.monitor?.changeProjectFolder(url.path,remove:false)
            }
        case "workspace-remove":
            guard message.webView === web, window.isKeyWindow, NSApp.isActive,
                  let path = value as? String, board.projectFolders.contains(path) else { return }
            monitor?.changeProjectFolder(path,remove:true)
        case "scan": monitor?.scanNow()
        case "mergeTwins":
            guard message.webView === web, window.isVisible, attended else { return }
            monitor?.mergeTwins()
        case "stopMerge": monitor?.stopMerge()
        case "compareTwins": monitor?.compareTwins()
        case "stackWeigh":
            // Also from a window that just closed, and with any path: the page waits for an answer. Only members of the stack are looked at.
            guard message.webView === web, let request = value as? JSONObject, let id = request["id"] as? String, sessionKey(id),
                  let paths = request["paths"] as? [String], paths.count <= 100, Set(paths).count == paths.count else { return }
            monitor?.weighStack(id,paths)
        case "stackLook":
            guard message.webView === web, window.isVisible, let request = value as? JSONObject, let id = request["id"] as? String, sessionKey(id) else { return }
            if let views = monitor?.stackViews(id,request["path"] as? String) { window.preview(views.paths.map { URL(fileURLWithPath:$0) },at:views.at) }
        case "stackRun","stackLater":
            guard message.webView === web, window.isVisible, attended, let id = value as? String, sessionKey(id) else { return }
            window.closePreview()
            monitor?.runStack(id,focus:stackFocus,mode:action == "stackLater" ? .later:.now)
        case "stackSteps":
            guard message.webView === web, window.isVisible, attended, let id = value as? String, sessionKey(id) else { return }
            window.closePreview()
            monitor?.clearSteps(id,focus:stackFocus)
        case "stackChosen":
            guard message.webView === web, window.isVisible, attended, let request = value as? JSONObject,
                  let id = request["id"] as? String, sessionKey(id), let paths = request["paths"] as? [String],
                  (1...100).contains(paths.count), Set(paths).count == paths.count, paths.allSatisfy(validAgentPath) else { return }
            window.closePreview()
            monitor?.runStack(id,focus:stackFocus,mode:.now,paths:paths)
        case "simReset":
            guard message.webView === web, window.isVisible, attended, let id = value as? String, UUID(uuidString:id) != nil else { return }
            monitor?.resetSimulator(id)
        case "stackStop": cancelStackDialog(); monitor?.stopStack()
        case "stackRetry": monitor?.retryStack()
        case "stackNoted": monitor?.clearStackNotes()
        case "stackRules":
            guard message.webView === web, window.isVisible, attended else { return }
            monitor?.restartStackRules()
        case "stackOpen":
            if let ids = value as? [String], ids.count <= 3 { monitor?.openStacks(ids) }
        case "stackKeep":
            if window.isVisible, let request = value as? JSONObject, let id = request["id"] as? String, let keep = request["keep"] as? Int {
                monitor?.keepStack(id,keep)
            }
        case "stackSilent":
            if window.isVisible, let request = value as? JSONObject, let id = request["id"] as? String, let on = request["on"] as? Bool {
                monitor?.silenceStack(id,on)
            }
        case "stackRevoke":
            if let id = value as? String { monitor?.revokeStack(id) }
        case "stackDecline": monitor?.declineStack()
        case "stackUnwait": monitor?.forgetStack()
        case "planBuild":
            if let id = value as? String { monitor?.planBuild(id) }
        case "projectHours":
            if let hours = value as? Int { monitor?.setProjectHours(hours) }
        case "openLightroom":
            guard window.isKeyWindow,board.decisions?.operation=="providers", Archive.testLocation==nil,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.adobe.lightroomCC") else { return }
            NSWorkspace.shared.openApplication(at:url,configuration:.init())
        case "keepFamily":
            if window.isKeyWindow, let args = value as? JSONObject, let rev = args["revision"] as? Int,
               let project = args["project"] as? String,let purpose = args["purpose"] as? String,let amount = args["amount"] as? Int {
                monitor?.keepBuilds(amount,expected:rev,project:project,purpose:purpose)
            }
        case "keepBuilds":
            if let args = value as? [Int], args.count == 2 { monitor?.keepBuilds(args[0],expected:args[1]) }
        case "projectLimit":
            if let limit = value as? Int { monitor?.setProjectLimit(limit) }
        case "range":
            if let seconds = value as? Int { monitor?.setRange(seconds) }
        case "retainPreview": previewActive = false
        case "preview", "select":
            guard action != "preview" || canShowPreview else { return }
            previewActive = action == "preview"
            let pair = value as? [Int]
            monitor?.select(from: pair?.first, to: pair?.last)
        case "target":
            if let gigabytes = value as? Double, gigabytes == 0 || (1...100_000).contains(gigabytes) {
                monitor?.setTarget(Int64(gigabytes * Double(gb)))
            }
        case "keep", "release":
            if let path = value as? String { monitor?.keep(path, enabled: action == "keep") }
        case "completeReview":
            if let item = value as? [String:String], let id = item["id"], let generation = item["generation"] {
                monitor?.completeReview(id,generation:generation)
            }
        case "preference":
            if let rule = value as? [String:Any], let path = rule["path"] as? String,
               let scope = rule["scope"] as? String, let effect = rule["effect"] as? String {
                monitor?.preference(path: path, scope: scope, effect: effect, until: rule["until"] as? Int)
            }
        case "forgetPreference":
            if let id = value as? String { monitor?.forgetPreference(id) }
        case "evidence": monitor?.refreshEvidence()
        case "previewOutput":
            guard !previewing, let id = value as? String,
                  let item = board.inbox?.packages.flatMap(\.outputs).first(where:{ $0.id == id && $0.preview }) else { return }
            previewing = true
            DispatchQueue.global(qos:.utility).async { [weak self] in
                let preview = try? ReviewPreview.read(item,db:AgentStore(Archive.location()))
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    defer { self.previewing = false }
                    guard self.window.isVisible, self.board.inbox?.packages.flatMap(\.outputs).contains(where:{
                        $0.id == id && $0.generation == item.generation && $0.preview
                    }) == true else { return }
                    ReviewPreview.show(preview,item:item)
                }
            }
        case "inboxDelete":
            guard let ids = value as? [String], !ids.isEmpty, ids.count <= 100,
                  let outputs = board.inbox?.packages.flatMap(\.candidates) else { return }
            let selected = outputs.filter { item in item.candidateID.map(ids.contains) == true }
            guard selected.count == ids.count else { return }
            monitor?.delete(selected.map(\.path),title:dm("Abgeschlossene Aufgaben"),planID:nil,inboxIDs:ids)
        case "delete":
            if let request = value as? [String: Any], let paths = request["paths"] as? [String], !paths.isEmpty {
                monitor?.delete(paths, title: request["title"] as? String ?? dm("Aufräumen"), planID: request["planID"] as? String)
            }
        case "begin":
            if let id = value as? String { monitor?.begin(id) }
        case "settle":
            if let id = value as? String { monitor?.settle(id) }
        case "copy", "copyBrief":
            if let text = value as? String {
                NSPasteboard.general.clearContents()
                let copied = NSPasteboard.general.setString(text, forType: .string)
                if action == "copyBrief" {
                    web.callAsyncJavaScript("window.briefCopied(copied)", arguments: ["copied":copied],
                                            in: nil, in: .page, completionHandler: nil)
                }
            }
        case "launch":
            let bundles = ["fcp": "com.apple.FinalCut", "docker": "com.docker.docker", "xcode": "com.apple.dt.Xcode"]
            if let key = value as? String, key == "storage",
               let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
                NSWorkspace.shared.open(url)
            } else if let key = value as? String, let bundle = bundles[key],
                      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        case "reveal":
            if let path = value as? String, path.hasPrefix("/") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        case "privacy":
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        case "restarts": monitor?.setRestarts((value as? Bool) == true)
        case "outageRead": monitor?.outageRead()
        case "stackRecheck":
            if window.isVisible, let id = value as? String, sessionKey(id) { monitor?.recheckStack(id) }
        case "loginSettings": SMAppService.openSystemSettingsLoginItems()
        case "login": setLogin((value as? Bool) == true)
        case "quit": NSApplication.shared.terminate(nil)
        default: break
        }
    }

    // MARK: Scripted check of the real window (only with a separate test archive)

    private func runScript(_ path: String) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let steps = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        func step(_ index: Int) {
            guard index < steps.count else { return }
            let item = steps[index]
            let proceed = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { step(index + 1) } }
            if let seconds = item["wait"] as? Double {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { step(index + 1) }
            } else if let visible = item["visible"] as? Bool {
                if visible { show() } else { window.performClose(nil) }
                proceed()
            } else if let width = item["width"] as? Double {
                window.setContentSize(NSSize(width:max(760,width),height:780))
                proceed()
            } else if let script = item["js"] as? String {
                web.evaluateJavaScript(script) { _, _ in proceed() }
            } else if let file = item["text"] as? String {
                web.evaluateJavaScript("document.body.innerText") { result, _ in
                    try? Data(((result as? String) ?? "").utf8).write(to: URL(fileURLWithPath: file))
                    proceed()
                }
            } else if let file = item["snapshot"] as? String {
                web.takeSnapshot(with: nil) { image, _ in
                    if let tiff = image?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                       let png = bitmap.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: file))
                    }
                    proceed()
                }
            } else if let file = item["preview"] as? String {
                let line = (window.previewing.joined(separator:" · ")+"\n").data(using:.utf8)!
                if let log = FileHandle(forWritingAtPath:file) { log.seekToEndOfFile(); log.write(line); try? log.close() } else { try? line.write(to:URL(fileURLWithPath:file)) }
                proceed()
            } else if item["quit"] != nil {
                NSApplication.shared.terminate(nil)
            } else {
                proceed()
            }
        }
        step(0)
    }
}

func runApplication() {
    // After a few crashes AppKit asks whether to bring the windows back, and nothing starts until somebody answers.
    // There is one window, and it needs no state.
    UserDefaults.standard.register(defaults:["ApplePersistenceIgnoreState":true,"NSQuitAlwaysKeepsWindows":false])
    let app = NSApplication.shared
    let delegate = StorageApp()
    app.delegate = delegate
    // A normal app: Dock icon, own menu bar, reopens its window from the Dock.
    app.setActivationPolicy(.regular)
    app.mainMenu = mainMenu()
    withExtendedLifetime(delegate) { app.run() }
}

private func mainMenu() -> NSMenu {
    let menu = NSMenu()
    func submenu(_ title: String, _ items: [NSMenuItem]) {
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let inner = NSMenu(title: title)
        items.forEach(inner.addItem)
        holder.submenu = inner
        menu.addItem(holder)
    }
    func item(_ title: String, _ action: Selector?, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.keyEquivalentModifierMask = modifiers
        return entry
    }
    submenu("DiskMoth", [
        item(dm("Über DiskMoth"), #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
        .separator(),
        item(dm("DiskMoth ausblenden"), #selector(NSApplication.hide(_:)), "h"),
        item(dm("Andere ausblenden"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
        item(dm("Alle einblenden"), #selector(NSApplication.unhideAllApplications(_:)), ""),
        .separator(),
        item(dm("DiskMoth beenden"), #selector(NSApplication.terminate(_:)), "q"),
    ])
    submenu(dm("Bearbeiten"), [
        item(dm("Kopieren"), #selector(NSText.copy(_:)), "c"),
        item(dm("Einsetzen"), #selector(NSText.paste(_:)), "v"),
        item(dm("Alles auswählen"), #selector(NSText.selectAll(_:)), "a"),
    ])
    let window = [item(dm("Schließen"), #selector(NSWindow.performClose(_:)), "w"),
                  item(dm("Im Dock ablegen"), #selector(NSWindow.performMiniaturize(_:)), "m"),
                  item(dm("Zoomen"), #selector(NSWindow.performZoom(_:)), "")]
    submenu(dm("Fenster"), window)
    NSApplication.shared.windowsMenu = menu.items.last?.submenu
    return menu
}

/// The window shows files with Quick Look, like the space bar in the Finder. Nothing is opened, changed or copied.
@MainActor private final class PreviewWindow: NSWindow, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var files = [NSURL]()
    /// It fades out for a moment. A second order during that time brings it back for good.
    private var closing = false

    func preview(_ urls: [URL],at index: Int) {
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        files = urls.map { $0 as NSURL }
        closing = false
        if panel.isVisible, panel.dataSource === self { panel.reloadData() }
        panel.makeKeyAndOrderFront(nil)
        panel.updateController()
        // Somebody else may sit in front of the window in the chain of responders.
        if panel.dataSource !== self { beginPreviewPanelControl(panel); panel.reloadData() }
        panel.currentPreviewItemIndex = min(index,urls.count-1)
    }
    /// A film that is still playing would count as a file in use.
    func closePreview() {
        guard !closing, QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return }
        closing = true
        let front = panel.isKeyWindow
        panel.orderOut(nil)
        if front { makeKey() }
    }
    /// For the scripted check: the file on show, then how many there are.
    var previewing: [String] {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible, panel.dataSource === self else { return [] }
        return [panel.currentPreviewItem?.previewItemURL?.path ?? "",String(files.count)]
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { !files.isEmpty }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { files.count }
    func previewPanel(_ panel: QLPreviewPanel!,previewItemAt index: Int) -> QLPreviewItem! { files.indices.contains(index) ? files[index]:nil }
}

/// A box under the list of a dialog. The button that deletes stays locked until a person ticks it.
@MainActor private final class TickLock: NSObject {
    let view: NSView, box: NSButton
    private weak var button: NSButton?
    var open: Bool { box.state == .on }

    init(_ words: String,above list: NSView) {
        box = NSButton(checkboxWithTitle:words,target:nil,action:nil)
        box.font = .systemFont(ofSize:13,weight:.semibold)
        box.sizeToFit()
        let width = max(list.frame.width,box.frame.width)
        view = NSView(frame:NSRect(x:0,y:0,width:width,height:list.frame.height+box.frame.height+14))
        super.init()
        list.setFrameOrigin(NSPoint(x:0,y:box.frame.height+14))
        box.setFrameOrigin(NSPoint(x:0,y:2))
        view.addSubview(list); view.addSubview(box)
        box.target = self; box.action = #selector(change)
    }
    func guards(_ button: NSButton) { self.button = button; change() }
    @objc private func change() { button?.isEnabled = open }
}
