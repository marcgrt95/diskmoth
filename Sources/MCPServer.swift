import Foundation
import CoreFoundation

final class MCPServer {
    static let versions = ["2025-11-25","2025-06-18"]
    private enum Phase { case new, initializing, ready }
    private var phase = Phase.new
    private let channel = SessionChannel(mcp:true)
    private let worker = DispatchQueue(label:"io.github.marcgrt95.diskmoth.mcp")
    private let lock = NSLock()
    private let output = NSLock()
    private var committing = Set<String>()
    private var waiting: [String:UUID] = [:]

    private func send(_ object: JSONObject) {
        output.lock()
        defer { output.unlock() }
        guard let data = try? jsonBytes(object) else { return }
        try? FileHandle.standardOutput.write(contentsOf:data + Data([10]))
    }

    private func error(_ code: Int, _ message: String, _ id: Any = NSNull()) {
        send(["jsonrpc":"2.0","id":id,"error":["code":code,"message":message] as JSONObject])
    }

    private func key(_ id: Any?) -> String? {
        if let text = id as? String { return "s:" + text }
        if let n = id as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let value = n as? Int { return "n:\(value)" }
        return nil
    }

    private func active(_ key: String, _ ticket: UUID, finish: Bool = false, commit: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard waiting[key] == ticket else { return false }
        if commit { committing.insert(key) }
        if finish { waiting.removeValue(forKey:key); committing.remove(key) }
        return true
    }

    private func dispatch(_ line: Data) {
        guard let value = try? JSONSerialization.jsonObject(with:line,options:[.fragmentsAllowed]) else {
            error(-32700,"Parse error")
            return
        }
        guard let request = value as? JSONObject, request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else { error(-32600,"Invalid request"); return }
        let params = request["params"] as? JSONObject ?? [:]
        guard let id = request["id"] else {
            if method == "notifications/initialized", phase == .initializing { phase = .ready }
            if method == "notifications/cancelled", let key = key(params["requestId"]) {
                lock.lock()
                if !committing.contains(key) { waiting.removeValue(forKey:key) }
                lock.unlock()
            }
            return
        }
        guard let key = key(id) else { error(-32600,"Invalid id"); return }
        guard request["params"] == nil || request["params"] is JSONObject else { error(-32602,"Invalid params",id); return }
        func reply(_ result: JSONObject) { send(["jsonrpc":"2.0","id":id,"result":result]) }
        if method == "ping" { reply([:]); return }
        if method == "initialize" {
            guard phase == .new, let requested = params["protocolVersion"] as? String,
                  params["capabilities"] is JSONObject, let client = params["clientInfo"] as? JSONObject,
                  client["name"] is String, client["version"] is String else { error(-32602,"Invalid initialization",id); return }
            channel.identify(client["name"] as? String ?? "")
            phase = .initializing
            reply(["instructions":AgentScope.note,"protocolVersion":Self.versions.contains(requested) ? requested : Self.versions[0],
                   "capabilities":["tools":["listChanged":false]],"serverInfo":["name":"diskmoth","version":AgentStore.product,"build":AgentStore.build,"planFormat":AgentStore.planFormat]])
            return
        }
        guard phase == .ready else { error(-32002,"Not initialized",id); return }
        switch method {
        case "tools/list": reply(["tools":ToolRegistry.tools])
        case "tools/call":
            guard let name = params["name"] as? String, name.hasPrefix("storage_"),
                  let op = Operation(rawValue:String(name.dropFirst(8))), op != .capabilities, !op.localOnly,
                  Set(params.keys).isSubset(of:["name","arguments","_meta"]),
                  let args = (params["arguments"] ?? JSONObject()) as? JSONObject else {
                error(-32602,"Unknown tool or invalid params",id)
                return
            }
            let ticket = UUID()
            lock.lock()
            guard waiting[key] == nil, waiting.count < 32 else { lock.unlock(); error(-32600,"Duplicate id or queue full",id); return }
            waiting[key] = ticket
            lock.unlock()
            worker.async { [self] in
                guard active(key,ticket) else { return }
                let response = AgentResponse.envelope(epoch()) {
                    let parsed = try ToolRegistry.validate(op,args)
                    ProjectFolders.shared.reload()
                    let service = try StorageService(archive:Archive(create:op == .sessionStart),cancelled:{ !self.active(key,ticket) })
                    service.beginCommit = { self.active(key,ticket,commit:true) }
                    return try service.perform(op,parsed,channel:channel)
                }
                guard active(key,ticket,finish:true) else { return }
                let data = response.object["data"] as? JSONObject ?? [:]
                let failure = response.object["error"] as? JSONObject
                var brief = failure ?? data.filter { ["sessionID","runID","outcome","projectHandoff","projectReview","dialogNext","pendingReview","observedPeak","comparableGrowth","free","missing","remaining","count","total","state","planID","jobID","next","final","freeDelta","pendingFreeLoss","latestPathAt","scan","decision","unexplained","peakMedian","peakP90","expectedFreeLow","n","partial","nextChecks"].contains($0.key) }
                if let items = data["items"] as? [JSONObject], op == .check {
                    if let review = items.first?["projectReview"] as? JSONObject {
                        brief["projectReview"] = review.filter { $0.key != "findings" }
                        brief["projectFindings"] = (review["findings"] as? [JSONObject] ?? []).count
                    }
                    brief["eligibleForDialog"] = items.map { $0["eligibleForDialog"] as? Bool ?? false }
                    brief["ownerReview"] = items.map { $0["ownerReview"] ?? NSNull() }
                    brief["dialogStatus"] = items.map { $0["dialogStatus"] as? String ?? "insufficient_evidence" }
                }
                if let insight = data["insight"] as? JSONObject { brief["verdict"] = insight["verdict"] }
                if op == .status || op == .cleanup {
                    for field in ["cleanupMode","target","recovery","priorities","targetGB","freeGB","missingGB",
                                  "estimatedRecoverableGB","stackGB","mergeGB","estimatedTotalGB",
                                  "remainingAfterAllGB","basis","approvalRequired"] {
                        if let value = data[field] { brief[field] = value }
                    }
                }
                if let load = data["load"] as? JSONObject {
                    brief["load"] = load.filter { ["state","at","advice","reason","recheckSeconds","cpuPercent","memoryPressure"].contains($0.key) }
                }
                if op == .preflight || op == .sessionStart {
                    let reserve = data["preflight"] as? JSONObject ?? data
                    for field in ["mode","target","projectedFree","shortfall","unknown","suggestedBytes","next"] {
                        if let value = reserve[field] { brief[field] = value }
                    }
                }
                let text = (try? jsonBytes(brief)).map { String(decoding:$0,as:UTF8.self) } ?? ""
                reply(["structuredContent":response.object,"isError":response.status != 0,
                       "content":[["type":"text","text":name + " " + text]]])
            }
        default: error(-32601,"Method not found",id)
        }
    }

    func serve() {
        signal(SIGPIPE,SIG_IGN)
        var line = Data(), overflow = false
        var buffer = [UInt8](repeating:0,count:16384)
        while true {
            let count = read(STDIN_FILENO,&buffer,buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { break }
            for byte in buffer.prefix(count) {
                if byte == 10 {
                    if overflow { error(-32600,"Message too large") }
                    else { autoreleasepool { dispatch(line) } }
                    line.removeAll(keepingCapacity:true)
                    overflow = false
                } else if line.count < 1_048_576 { line.append(byte) }
                else { overflow = true }
            }
        }
        lock.lock()
        waiting.removeAll()
        lock.unlock()
        worker.sync {}
    }
}
