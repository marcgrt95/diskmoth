import Foundation
import CryptoKit

typealias JSONObject = [String: Any]
func nullable<T>(_ value: T?) -> Any { value.map { $0 as Any } ?? NSNull() }
func jsonValue<T: Encodable>(_ value: T) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
}
func jsonBytes(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
}

enum Operation: String, CaseIterable {
    case providers, refreshProvider = "refresh_provider", clones, stacks, simulators, stackDialog = "stack_dialog"
    case reuseAcquire = "reuse_acquire", reuseRelease = "reuse_release", reuseCapture = "reuse_capture"
    var localOnly: Bool { [.reuseAcquire,.reuseRelease,.reuseCapture].contains(self) }
    case resolve, resolutions, resolution, resumeResolution = "continue", areas, reviews, receipt
    case incidents, health, mission, inbox, preflight, leftovers, cleanup, quality, learning
    case capabilities, status, changes, candidates, explain, check, policy, refresh, job, prepare, plan, dialog, result
    case sessionStart = "session_start", sessionHeartbeat = "session_heartbeat", sessionFinish = "session_finish"
    case sessions, register, runs, run, summary
    case investigate, duplicates, cancel, outcomes, forecast, prevent
    var writes: Bool { localOnly || [.refreshProvider,.stackDialog,.resolve, .resumeResolution, .investigate, .duplicates, .cancel, .refresh, .prepare, .dialog, .sessionStart, .sessionHeartbeat, .sessionFinish, .register].contains(self) }
}

struct AgentRequest: Codable {
    var path: String?
    var paths: [String]?
    var project: String?
    var kind: String?
    var worktree: String?
    var candidates: [String]?
    var snapshot: String?
    var requestID: String?
    var since: String?
    var id: String?
    var page: String?
    var limit: Int?
    var focus: String?
    var compare: Bool?
    var days: Int?
    var at: Int?
    var state: String?
    var client: String?
    var root: String?
    var task: String?
    var variant: String?
    var outcome: String?
    var session: String?
    var purpose: String?
    var retain: String?
    var artifacts: [ArtifactInput]?
    var from: Int?
    var to: Int?
    var fresh: Bool?
    var refresh: Bool?
    var budgetMiB: Int?
    var resume: String?
    var inspectConfig: Bool?
    var targetGB: Int?
    var gainGB: Int?
    var excludeProjects: [String]?
    var excludeKinds: [String]?
    var revision: Int?
    var resolution: String?
    var subjectID, artifact, generation, lease, architecture, toolchain: String?
}

struct AgentResponse {
    var data: JSONObject
    var warnings: [String] = []
    init(_ data: JSONObject, warnings: [String] = []) {
        self.data = data
        self.warnings = warnings
    }
    static func envelope(_ now: Int, _ body: () throws -> AgentResponse) -> (object: JSONObject, status: Int32) {
        do {
            let response = try body()
            return (["v":1,"ok":true,"at":now,"data":response.data,"warnings":response.warnings], 0)
        } catch {
            let e = error as? AgentError ?? AgentError.store
            var detail: JSONObject = ["code":e.code,"message":e.message,"retryable":e.status == 4 && e.code != "request_conflict" || e.next != nil]
            if let next = e.next { detail["next"] = next }
            if let time = e.nextCheckAt { detail["nextCheckAt"] = time }
            if let job = e.jobID { detail["jobID"] = job }
            return (["v":1,"ok":false,"at":now,"data":NSNull(),"warnings":[],"error":detail], e.status)
        }
    }
}

/// MAC protects both the baseline capacity and the archive/revision pair. Tokens never
/// address files. They carry no paths and do not consume a shared last-read position.
struct LocalToken {
    let key: SymmetricKey
    init(_ secret: String) { key = SymmetricKey(data: Data(secret.utf8)) }

    func seal(_ prefix: String, _ fields: [String]) -> String {
        let data = Data(fields.joined(separator: "|").utf8)
        let tag = HMAC<SHA256>.authenticationCode(for: Data(prefix.utf8) + data, using: key)
        return prefix + (data + Data(tag)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }
    func open(_ prefix: String, _ token: String) -> [String]? {
        guard token.hasPrefix(prefix), token.count <= 4096,
              let data = Data(base64Encoded: String(token.dropFirst(prefix.count))
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")),
              data.count > 32,
              HMAC<SHA256>.isValidAuthenticationCode(data.suffix(32), authenticating: Data(prefix.utf8) + data.dropLast(32), using: key),
              let body = String(data: data.dropLast(32), encoding: .utf8) else { return nil }
        let fields = body.components(separatedBy: "|")
        return seal(prefix, fields) == token ? fields : nil
    }
}

func page<T>(_ rows: [T], request: AgentRequest, binding: String, token: LocalToken,
             project: (T) throws -> JSONObject) throws -> JSONObject {
    var filter = request
    filter.page = nil
    let key = digest([binding, try encoded(filter)])
    var start = 0
    if let value = request.page {
        guard let fields = token.open("pg_", value), fields.count == 2, fields[0] == key,
              let offset = Int(fields[1]), rows.indices.contains(offset) else { throw AgentError.conflict }
        start = offset
    }
    let end = min(start + (request.limit ?? 10), rows.count)
    let next = end < rows.count ? token.seal("pg_", [key,String(end)]) : nil
    return ["total":rows.count, "items":try rows[start..<end].map(project), "nextPage":nullable(next)]
}

struct AgentCandidate {
    let id: String
    let kind: String
    let option: CleanupPlan.Option
    let member: Member
    var path: String { option.path }
    var project: ProjectRoot? { ProjectRoot(path) }

    func matches(_ args: AgentRequest) -> Bool {
        (args.project == nil || args.project == project?.name) &&
        (args.kind == nil || args.kind == kind) &&
        (args.worktree == nil || args.worktree == project?.worktree)
    }

    func detail(_ plan: CleanupPlan) -> JSONObject {
        var codes = member.policy?.reasonCodes ?? ["regenerable"]
        if option.lowReturn { codes.append("low_return") }
        if option.recentDeletes > 0 { codes.append("returned") }
        if option.privateBytes == nil { codes.append("private_unknown") }
        if option.postponed { codes.append("repeated_cancellation") }
        if option.feedback?.recurringChoice == true { codes.append("repeated_choice") }
        return ["candidateId":id,"feedback":nullable(option.feedback.flatMap { try? jsonValue($0) }), "path":path, "project":nullable(project?.name), "worktree":nullable(project?.worktree),
                "kind":kind,"allocatedBytes":option.bytes,"privateBytes":nullable(option.privateBytes),
                "retainedEstimate":nullable(option.retainedEstimate),"rebuildSeconds":nullable(option.rebuildSeconds),
                "suggested":option.suggested,"verdict":"candidate","reasonCodes":codes,
                "evidenceAt":plan.evidenceAt,"scanAt":plan.scanAt,"next":"check"]
    }
}

func agentCLI(_ args: [String]) -> Never {
    let reply = AgentResponse.envelope(epoch()) {
        let (op, request) = try ToolRegistry.parse(args)
        return try StorageService(archive: Archive(create: op == .sessionStart)).perform(op, request)
    }
    do { try FileHandle.standardOutput.write(contentsOf: jsonBytes(reply.object) + Data([10])) }
    catch { exit(5) }
    exit(reply.status)
}
