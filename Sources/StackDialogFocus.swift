import Foundation

/// Only the stack worker waits. All state, including the final foreground check
/// and presentation, belongs to the main queue. A wakeup is never an approval.
final class StackDialogFocus {
    private let ready: () -> Bool
    private var waiting: DispatchSemaphore?
    private var cancelled = false

    init(ready: @escaping () -> Bool) { self.ready = ready }

    func resume() {
        dispatchPrecondition(condition: .onQueue(.main))
        waiting?.signal()
        waiting = nil
    }

    func cancel() {
        cancelled = true
        resume()
    }

    func ask(timeout: DispatchTime = .now() + 300, unseen: () -> Void,
             present: () -> Bool) -> Bool {
        dispatchPrecondition(condition: .notOnQueue(.main))
        while true {
            let wake = DispatchSemaphore(value: 0)
            let answer: Bool? = DispatchQueue.main.sync {
                guard !cancelled else { return false }
                guard DispatchTime.now() < timeout else { unseen(); return false }
                if ready() { return present() }
                waiting = wake
                return nil
            }
            if let answer { return answer }
            if wake.wait(timeout: timeout) == .timedOut {
                DispatchQueue.main.sync {
                    if waiting === wake { waiting = nil }
                    if !cancelled { unseen() }
                }
                return false
            }
        }
    }
}
