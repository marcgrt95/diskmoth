import Foundation

// Build together with Sources/StackDialogFocus.swift. No windows or files are touched.
@main struct StackDialogFocusTests {
    enum Scenario: CaseIterable { case front, switched, closed, stoppedBeforeCheck, expired, declined }

    static func main() {
        for scenario in Scenario.allCases {
            var front = scenario == .front || scenario == .declined
            var checks = 0, dialogs = 0, missed = 0
            let focus = StackDialogFocus {
                checks += 1
                return front
            }
            if scenario == .stoppedBeforeCheck { focus.cancel() }
            let done = DispatchSemaphore(value:0)
            DispatchQueue.global().async {
                let approved = focus.ask(timeout:.now() + (scenario == .expired ? 0.1 : 3),
                                         unseen:{ missed += 1 }) {
                    precondition(front && Thread.isMainThread)
                    dialogs += 1
                    return scenario != .declined
                }
                precondition(approved == (scenario == .front || scenario == .switched))
                done.signal()
            }
            let end = Date().addingTimeInterval(5)
            while done.wait(timeout:.now()) != .success {
                precondition(Date() < end)
                RunLoop.main.run(until:Date().addingTimeInterval(0.01))
                if scenario == .closed && checks == 1 { focus.cancel() }
                if scenario == .switched {
                    if checks == 1 { focus.resume() } // transient focus, already gone before presentation
                    if checks == 2 { front = true; focus.resume() }
                }
            }
            focus.resume()
            precondition(dialogs == ([.front,.switched,.declined].contains(scenario) ? 1 : 0))
            precondition(missed == (scenario == .expired ? 1 : 0))
        }
        print("Dialog waits for focus, asks once, respects cancellation and expiry")
    }
}
