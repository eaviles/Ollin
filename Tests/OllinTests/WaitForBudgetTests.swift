import Foundation
import Testing
import OllinTestSupport

/// What the shared poll charges against its budget: the time it spent looking,
/// and never the time it spent in line for its own actor.
@Suite
@MainActor
struct WaitForBudgetTests {

    /// Main-thread state the probe reads.
    private final class Arrival {
        var value: Int?
    }

    /// The actor is held for longer than the wait's whole budget, and the
    /// value is queued while the hold is on, behind the waiter's own turn. A
    /// plain deadline throws on the look that follows the hold, with the value
    /// one turn away; a budget of looking is charged one slice for it.
    @Test func timeInLineForTheActorIsNotCharged() async throws {
        let arrival = Arrival()
        let hold = 0.5
        let budget = 0.3
        // Queued now, so it runs at the waiter's first suspension. Sleeping the
        // main thread parks no concurrency worker, and it is the point: it is
        // what a long drawing test ahead in the queue does to a wait.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                Thread.sleep(forTimeInterval: hold)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { arrival.value = 7 }
                }
            }
        }
        let began = Date()
        let value = try await waitFor(timeout: budget) { arrival.value }
        #expect(value == 7)
        #expect(Date().timeIntervalSince(began) >= hold, "the wait outlasted its budget by the clock, and held")
    }

    /// A value that never arrives still ends the wait, after at least the
    /// budget by the clock and at least the looks the budget stands for.
    @Test func aValueThatNeverArrivesStillThrows() async {
        let began = Date()
        do {
            _ = try await waitFor(timeout: 0.1) { nil as Int? }
            Issue.record("a wait with nothing to find returned")
        } catch let timeout as Timeout {
            #expect(timeout.seconds == 0.1)
            // The first look is free, and each one after it is charged a slice
            // at most.
            #expect(timeout.looks >= Int(0.1 / waitForSlice) + 1)
            #expect(timeout.elapsed >= 0.1)
            #expect(Date().timeIntervalSince(began) >= 0.1)
            #expect(timeout.description.contains("of looking"))
        } catch {
            Issue.record("a wait threw \(error) where it throws a Timeout")
        }
    }

    /// The sentence a failed wait leaves names the budget, and the looks and
    /// the wall-clock time when it has them.
    @Test func theTimeoutSaysWhatItSpent() {
        #expect(Timeout(seconds: 3, looks: 61, elapsed: 3.02, subject: "the port").description
                    == "nothing arrived in 3.0 s of looking (61 looks over 3.0 s), waiting for the port")
        #expect(Timeout(seconds: 10).description == "nothing arrived in 10.0 s")
        #expect(Timeout(seconds: 10, looks: 212, elapsed: 43.07).description
                    == "nothing arrived in 10.0 s of looking (212 looks over 43.1 s)")
    }
}
