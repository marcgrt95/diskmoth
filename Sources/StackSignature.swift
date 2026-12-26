import CryptoKit
import Foundation

/// Checks a program inside an archive against its own signature, without unpacking it to the disk.
/// This is about damage, not about trust: every page has to be the one that was signed.
enum StackSignature {
    private static func big(_ b: UnsafeRawBufferPointer,_ at: Int) -> Int? {
        at >= 0 && at+4 <= b.count ? (0..<4).reduce(0) { $0<<8 | Int(b[at+$1]) }:nil
    }
    private static func little(_ b: UnsafeRawBufferPointer,_ at: Int) -> Int? {
        at >= 0 && at+4 <= b.count ? (0..<4).reduce(0) { $0 | Int(b[at+$1])<<(8*$1) }:nil
    }
    private static func sum(_ kind: UInt8,_ part: UnsafeRawBufferPointer) -> [UInt8]? {
        switch kind {
        case 1: return Array(Insecure.SHA1.hash(data:part))
        case 2: return Array(SHA256.hash(data:part))
        case 3: return Array(SHA256.hash(data:part).prefix(20))
        case 4: return Array(SHA384.hash(data:part))
        default: return nil
        }
    }

    /// Every processor of the program. `info` and `resources` are the files of its bundle that the signature names.
    static func holds(_ data: Data,info: Data? = nil,resources: Data? = nil) -> Bool {
        data.withUnsafeBytes { all in
            guard let magic = big(all,0) else { return false }
            guard magic == 0xcafebabe || magic == 0xcafebabf else { return slice(all,info,resources) }
            guard let count = big(all,4), count > 0, count < 20 else { return false }
            for i in 0..<count {
                let at = 8+i*(magic == 0xcafebabe ? 20:32)
                let from, size: Int
                if magic == 0xcafebabe {
                    guard let a = big(all,at+8), let b = big(all,at+12) else { return false }
                    (from,size) = (a,b)
                } else {
                    guard big(all,at+8) == 0, let a = big(all,at+12), big(all,at+16) == 0, let b = big(all,at+20) else { return false }
                    (from,size) = (a,b)
                }
                guard from > 0, size > 0, from+size <= all.count,
                      slice(UnsafeRawBufferPointer(rebasing:all[from..<(from+size)]),info,resources) else { return false }
            }
            return true
        }
    }

    private static func slice(_ b: UnsafeRawBufferPointer,_ info: Data?,_ resources: Data?) -> Bool {
        guard let magic = little(b,0), magic == 0xfeedfacf || magic == 0xfeedface, let count = little(b,16), count < 10_000 else { return false }
        var at = magic == 0xfeedfacf ? 32:28, place: (from: Int,size: Int)?
        for _ in 0..<count {
            guard let kind = little(b,at), let step = little(b,at+4), step >= 8 else { return false }
            if kind == 0x1d {
                guard place == nil, let from = little(b,at+8), let size = little(b,at+12) else { return false }
                place = (from,size)
            }
            at += step
        }
        guard let (from,size) = place, size > 12, from+size <= b.count else { return false }
        let seal = UnsafeRawBufferPointer(rebasing:b[from..<(from+size)])
        guard big(seal,0) == 0xfade0cc0, let blobs = big(seal,8), blobs > 0, blobs < 64 else { return false }
        var parts = [Int:UnsafeRawBufferPointer]()
        for i in 0..<blobs {
            guard let kind = big(seal,12+i*8), let start = big(seal,16+i*8), let length = big(seal,start+4), length >= 8, start+length <= seal.count,
                  parts.updateValue(UnsafeRawBufferPointer(rebasing:seal[start..<(start+length)]),forKey:kind) == nil else { return false }
        }
        let lists = parts.filter { $0.key == 0 || (0x1000...0x1005).contains($0.key) }.map(\.value)
        return parts[0] != nil && lists.allSatisfy { directory($0,b,from,parts,info,resources) }
    }

    private static func directory(_ d: UnsafeRawBufferPointer,_ code: UnsafeRawBufferPointer,_ end: Int,
                                  _ parts: [Int:UnsafeRawBufferPointer],_ info: Data?,_ resources: Data?) -> Bool {
        guard d.count >= 44, big(d,0) == 0xfade0c02, let first = big(d,16), let special = big(d,24), let pages = big(d,28), let limit = big(d,32) else { return false }
        let length = Int(d[36]), kind = d[37], shift = Int(d[39])
        // The signature has to cover everything up to itself.
        guard limit == end, special < 64, shift < 25, length > 0, first >= special*length, first+pages*length <= d.count else { return false }
        func entry(_ i: Int) -> [UInt8] { Array(d[(first+i*length)..<(first+(i+1)*length)]) }
        func right(_ i: Int,_ part: UnsafeRawBufferPointer) -> Bool { sum(kind,part).map { $0.count == length && $0 == entry(i) } ?? false }
        let page = shift == 0 ? limit:1<<shift
        guard page > 0, pages == (limit+page-1)/page else { return false }
        for i in 0..<pages {
            guard right(i,UnsafeRawBufferPointer(rebasing:code[(i*page)..<min(limit,(i+1)*page)])) else { return false }
        }
        for (slot,file) in [(1,info),(3,resources)] {
            guard let file else { continue }
            guard special >= slot, file.withUnsafeBytes({ right(-slot,$0) }) else { return false }
        }
        // Requirements and entitlements lie inside the signature itself.
        for slot in [2,5,7] {
            if let part = parts[slot] { guard special >= slot, right(-slot,part) else { return false } }
            else if special >= slot, entry(-slot).contains(where:{ $0 != 0 }) { return false }
        }
        return true
    }
}
