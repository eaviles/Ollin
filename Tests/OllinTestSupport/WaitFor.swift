import Foundation

/// A probe that never returned a value before its time ran out.
package struct Timeout: Error, CustomStringConvertible {
    /// How long the wait was allowed.
    package var seconds: Double
    /// How many times the probe was asked.
    package var looks: Int
    /// The wall-clock time from the first look to the last, which is longer
    /// than `seconds` by however long the waiter's own actor kept it waiting.
    package var elapsed: Double
    /// What the wait was for, when its caller said: a test with several waits
    /// in a row names each, so a timeout says which one ran out.
    package var subject: String?

    package init(seconds: Double, looks: Int = 0, elapsed: Double = 0, subject: String? = nil) {
        self.seconds = seconds
        self.looks = looks
        self.elapsed = elapsed
        self.subject = subject
    }

    package var description: String {
        let what = subject.map { ", waiting for \($0)" } ?? ""
        guard looks > 0 else { return "nothing arrived in \(seconds) s" + what }
        let wall = (elapsed * 10).rounded() / 10
        return "nothing arrived in \(seconds) s of looking (\(looks) looks over \(wall) s)" + what
    }
}

/// The most one look is charged against a wait's budget, in seconds: ten poll
/// intervals. A look that came later than this was kept waiting by something
/// other than the thing the test is waiting for.
package let waitForSlice = 0.05

/// Polls `probe` every five milliseconds until it returns a value, and throws
/// `Timeout` once the wait has spent `timeout` seconds looking without one.
///
/// The probe comes before the clock is read, and the order is load-bearing. A
/// test body runs on the cooperative pool, and a full run can starve a task
/// past its own deadline without it having looked once; a deadline test placed
/// first then throws over an answer that is already sitting there. Measured on
/// 2026-08-29: thirteen feed tests threw together inside a 3,107-test run,
/// every one of them with the stub's answer in hand. Poll `>=` on a counter
/// rather than `==` for the same reason, since by the first look the counter
/// may have moved past the value the test wanted.
///
/// **The budget is time spent looking, never time spent waiting for a turn.**
/// Each look is charged the time since the look before it, and no more than
/// `waitForSlice`. A main-actor suite shares its actor with every drawing test
/// in its process, and a wait there can sit for minutes between two looks
/// while the thing it waits for sits in the same queue, behind the waiter's
/// own turn: a plain deadline then throws on the first look after the queue
/// moves, with the answer one turn away. That failed a still's save on the
/// runner (2026-12-04, run 47427148002: a ten-second wait inside a test that
/// took 812 s, all but a moment of it in line for the actor). Charged this
/// way, a budget of `timeout` seconds is at least `timeout / waitForSlice`
/// looks, each one after everything queued ahead of it has run, and on a quiet
/// actor it is `timeout` seconds by the clock. A value that never arrives still
/// throws; under a full run it throws later by the clock, and the `Timeout`
/// says how many looks it had and how long they took.
///
/// Three seconds is the budget for a value that arrives over a loopback on a
/// quiet machine. A suite that waits on something slower (a session converging
/// over multicast, a feed under a full run) names its own budget at the call,
/// or in a one-line forwarder that says why.
///
/// The wait runs on the caller's actor (`#isolation`), so a main-actor suite
/// can hand it a probe that reads main-actor state, and nothing crosses an
/// isolation boundary.
///
/// `for:` names what is waited for, and the `Timeout` carries it. A test that
/// waits several times in a row names each: its failure is one caught error at
/// the test's own line, and without the name nothing says which wait it was.
/// The name is read when the wait runs out, so it can carry the state as it
/// stood then.
package func waitFor<T>(timeout: Double = 3.0, for subject: @autoclosure () -> String? = nil,
                        isolation: isolated (any Actor)? = #isolation,
                        _ probe: () -> T?) async throws -> T {
    let began = Date()
    var last = began
    var spent = 0.0
    var looks = 0
    while true {
        if let value = probe() { return value }
        looks += 1
        let now = Date()
        spent += min(max(now.timeIntervalSince(last), 0), waitForSlice)
        last = now
        if spent >= timeout {
            throw Timeout(seconds: timeout, looks: looks, elapsed: now.timeIntervalSince(began), subject: subject())
        }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}
