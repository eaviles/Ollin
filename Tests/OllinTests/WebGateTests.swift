import Foundation
import OllinWebGate
import Testing

/// The browser gate's own budget. A test names what its page costs at a desk,
/// which is the only number it can honestly know; the machine reading it is
/// measured instead, by the probe the gate already runs before any test does.
@Suite
struct WebGateTests {

    /// A machine with a GPU launches the browser in about a second, and its
    /// pages keep the budget they were written with.
    @Test
    func aFastMachineKeepsTheBudgetTheTestNamed() {
        #expect(HeadlessBrowser.budget(90, launch: 0.9) == 90)
        #expect(HeadlessBrowser.budget(90, launch: 2.3) == 90)
    }

    /// A machine with no GPU rasterizes every WebGL pixel on the CPU, so the
    /// launch it measures is the warning that its pages will be slow too.
    @Test
    func aSlowMachineRaisesIt() {
        #expect(HeadlessBrowser.budget(90, launch: 30) == 240)
        #expect(HeadlessBrowser.budget(90, launch: 60) == 480)
    }

    /// The ceiling is what keeps the timeout doing its job, which is to fail a
    /// hang rather than park a test for as long as the machine is strange.
    @Test
    func theCeilingHolds() {
        #expect(HeadlessBrowser.budget(90, launch: 500) == 600)
        #expect(HeadlessBrowser.budget(90, launch: 10_000) == 600)
    }

    /// A stand-in for the browser: a script that writes nothing, and leaves
    /// the way `ending` says when it is told to stop.
    private func standIn(_ body: String) throws -> String {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-stand-in-browser-\(UUID().uuidString).sh")
        try ("#!/bin/sh\n" + body + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    private func failure(of browser: String, timeout: TimeInterval) async -> HeadlessBrowser.Failure? {
        defer { try? FileManager.default.removeItem(atPath: browser) }
        do {
            _ = try await HeadlessBrowser.dom(of: "<p>nothing</p>", flags: [], timeout: timeout, browser: browser)
            return nil
        } catch {
            return error as? HeadlessBrowser.Failure
        }
    }

    /// A browser whose time ran out is tried again at a longer budget, and
    /// what says its time ran out is the clock that stopped it. A browser told
    /// to stop may catch the signal and leave with a status of its own, which
    /// reads as an ordinary exit: read that way, six pages on a runner ran out
    /// their first ninety seconds together and none got its second try.
    @Test
    func aBrowserStoppedByTheClockRanOutOfTimeHoweverItLeft() async throws {
        // Neither stand-in ever leaves by itself. On a starved runner the
        // clock that stops them fired more than twenty seconds late, and a
        // stand-in that slept for twenty had gone home with a status of 0.
        // It catches the signal and exits with a status.
        let polite = try #require(await failure(
            of: standIn("trap 'kill $child; exit 15' TERM\nsleep 86400 &\nchild=$!\nwait $child"), timeout: 0.5))
        #expect(polite.ranOutOfTime, "a browser that exits when told to stop was not read as out of time: \(polite)")
        // It dies of the signal.
        let killed = try #require(await failure(of: standIn("exec sleep 86400"), timeout: 0.5))
        #expect(killed.ranOutOfTime, "a browser that died of the signal was not read as out of time: \(killed)")
    }

    /// A browser that leaves by itself having written nothing did not run out
    /// of time, and a second try would say the same thing.
    @Test
    func aBrowserThatLeavesByItselfDidNot() async throws {
        let quick = try #require(await failure(of: standIn("exit 3"), timeout: 20))
        #expect(!quick.ranOutOfTime)
    }

    /// A page that already asks for longer than the floor keeps its own ask.
    @Test
    func aLongerAskWins() {
        #expect(HeadlessBrowser.budget(300, launch: 0.9) == 300)
        #expect(HeadlessBrowser.budget(300, launch: 50) == 400)
    }
}
