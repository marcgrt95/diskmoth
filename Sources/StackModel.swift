import Foundation

/// A place where new packages keep arriving while older ones are never touched again.
/// The behaviour decides, not a list of known folder names.
struct Stack: Codable, Equatable {
    struct Member: Codable, Equatable {
        let path: String
        let bytes: Int64
        let files: Int
        /// Arrival in the folder and the last change anywhere inside.
        let born, changed: Int
        let folder: Bool
    }
    /// pile: arrivals over time. product: builds of one app in several places.
    /// simulator: test apps that only simctl may remove. checkpoint: file states a client left in git.
    enum Sign: String, Codable { case pile, product, simulator, checkpoint }

    let id: String
    let sign: Sign
    var title: String
    let place: String
    var product: String?
    /// Newest first. `count` and `bytes` also cover members beyond the stored list.
    let members: [Member]
    let count: Int
    let bytes: Int64
    /// Members that never changed again after a later one had arrived.
    let restingBytes: Int64
    let restingCount: Int
    /// Orders the list. The states in git have no members that could rest, so their whole size counts.
    var weight: Int64 { sign == .checkpoint ? bytes:restingBytes }
    /// Arrivals per day over all members, oldest first. `day` is the local start of the day.
    struct Day: Codable, Equatable {
        let day, count: Int
        let bytes: Int64
    }
    let days: [Day]
    /// From the scan history: bytes seven days ago, and when the folder first grew by the alarm limit.
    var weekAgo: Int64?
    var alarmAt: Int?
    var alarmBytes: Int64?
}

/// Why one unit may go. Every unit carries exactly one proof, checked live before the dialog and again after it.
enum StackProof: String, Codable {
    /// Every byte also exists in a unit that stays.
    case copy
    /// Every file, right and link is contained in an archive that stays beside it.
    case archived
    /// An older build. Its seal is valid, every path has a counterpart in a build that stays, and no document
    /// or medium differs. Newer builds of the same product stay. It cannot be restored afterwards.
    case superseded
    /// A leftover in a folder that macOS defines as temporary. Newer ones of the same form stay.
    case temporary
    /// No proof. The person picked this package in the app.
    case chosen
}

/// The smallest thing a package removes: one app bundle, one archive or one whole member.
struct StackUnit: Codable, Equatable {
    let path: String
    let proof: StackProof
    /// The unit that stays and backs the proof.
    let witness: String?
    let product: String?
    let bytes: Int64
    let files: Int
    let born, changed: Int
    /// Frozen content of the folder or file. See StackSeal.
    let seal: String
    /// The same for the witness. An approval ends when the witness changes.
    let witnessSeal: String?
}

/// A file as it was when its content was compared.
struct StackTwin: Codable, Equatable {
    let path, look: String
    init(path: String,look: String) { self.path = path; self.look = look }
    init(_ path: String) { self.init(path:path,look:Self.look(path)) }
    var holds: Bool { !look.isEmpty && Self.look(path) == look }
    static func look(_ path: String) -> String {
        var st = stat()
        guard lstat(path,&st) == 0 else { return "" }
        return [Int64(st.st_ino),st.st_size,Int64(st.st_mtimespec.tv_sec),Int64(st.st_mtimespec.tv_nsec),Int64(st.st_ctimespec.tv_sec),Int64(st.st_ctimespec.tv_nsec)]
            .map(String.init).joined(separator:".")
    }
}

/// A frozen list. The dialog shows exactly this, and nothing is added later.
struct StackPackage {
    struct Held: Codable, Equatable {
        var count = 0
        var bytes: Int64 = 0
        var until: Int?
        /// Projects whose work has to finish first, at most five.
        var projects: [String] = []
    }
    let stack: Stack
    let units: [StackUnit]
    /// Measured lower bound: blocks that only one file uses.
    let gain: Int64
    /// Blocks shared by files of this package. A changed copy elsewhere may still hold them, so this is
    /// never part of `gain`. APFS does not tell: such a copy has its own clone ID and a count of one.
    let possible: Int64
    /// Reason code to amount, for units that have a proof but have to wait or stay.
    let held: [String:Held]
    /// Newest builds and packages that stay by rule.
    let kept: [String]
    /// Files that exist only in an older package. They are never part of a package.
    let unique: [String]
    let uniqueCount: Int
    let keep: Int
    let at, revision: Int
    /// Only for a package a person picked: how clearly the dialog has to warn. Not part of the identity.
    var worth: StackWorth?
    /// Files that stay and that the dialog names as the other copy, per picked package. A change of one ends the promise.
    var twins = [String:[StackTwin]]()

    /// A witness never leaves. Otherwise a chain of proofs could remove the last copy.
    var sound: Bool { Self.sound(units) }
    static func sound(_ units: [StackUnit]) -> Bool {
        func parents(_ path: String) -> [String] {
            path.indices.dropFirst().filter { path[$0] == "/" }.map { String(path[..<$0]) }
        }
        let gone = units.map { folded($0.path) }, leaving = Set(gone)
        guard leaving.count == gone.count, !gone.contains(where:{ parents($0).contains(where:leaving.contains) }) else { return false }
        let above = Set(gone.flatMap(parents))
        return units.allSatisfy { u in
            guard (u.witness == nil) == (u.proof == .temporary || u.proof == .chosen),
                  (u.witness == nil) == (u.witnessSeal == nil) else { return false }
            guard let witness = u.witness.map(folded) else { return true }
            return !leaving.contains(witness) && !above.contains(witness) && !parents(witness).contains(where:leaving.contains)
        }
    }

    /// Bound to every unit, its content, its proof and its witness.
    var id: String { Self.identifier(stackID:stack.id,keep:keep,revision:revision,units:units) }
    static func identifier(stackID: String,keep: Int,revision: Int,units: [StackUnit]) -> String {
        var fields = ["stack-1",stackID,String(keep),String(revision)]
        for u in units { fields += [u.path,u.proof.rawValue,u.seal,u.witness ?? "",u.witnessSeal ?? ""] }
        return "s_"+digest(fields)
    }
    var isEmpty: Bool { units.isEmpty }
}
