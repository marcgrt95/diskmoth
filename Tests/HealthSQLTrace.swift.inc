
private final class HealthCounter {
    var count = 0
}

extension AgentStore {
    func traced(_ body: () throws -> Void) throws -> Int {
        let counter = HealthCounter()
        let context = Unmanaged.passUnretained(counter).toOpaque()
        let status = sqlite3_trace_v2(db,UInt32(SQLITE_TRACE_STMT),{ _,pointer,_,_ in
            if let pointer { Unmanaged<HealthCounter>.fromOpaque(pointer).takeUnretainedValue().count += 1 }
            return 0
        },context)
        guard status == SQLITE_OK else { throw AgentError.store }
        defer {
            sqlite3_trace_v2(db,0,nil,nil)
            withExtendedLifetime(counter) {}
        }
        try body()
        return counter.count
    }
}
