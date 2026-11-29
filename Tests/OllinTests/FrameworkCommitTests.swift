import Foundation
import Testing
@testable import Ollin

/// Which commit a binary was built from, read out of a checkout whose commits,
/// file dates, and log all carry times the test chose. Every case builds its
/// own repository in a temporary folder and never touches this one. No GPU.
@Suite struct FrameworkCommitTests {

    /// A scratch checkout on a clock of its own: seconds counted from one
    /// morning in 2023, so every date here is in the past of any real file.
    final class Checkout {
        let root: URL
        private let dawn: TimeInterval = 1_700_000_000

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ollin-commit-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try git(["init", "-q", "."])
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: dawn + seconds) }

        /// Writes `text` to `path` as if at `seconds`. A file that was not
        /// there before changes the folders it lands in, at that moment too.
        func write(_ path: String, _ text: String, at seconds: TimeInterval) throws {
            let file = root.appendingPathComponent(path)
            let isNew = !FileManager.default.fileExists(atPath: file.path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try text.write(to: file, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: date(seconds)], ofItemAtPath: file.path)
            guard isNew else { return }
            var folder = file.deletingLastPathComponent()
            while folder.path.count > root.path.count {
                try FileManager.default.setAttributes([.modificationDate: date(seconds)], ofItemAtPath: folder.path)
                folder.deleteLastPathComponent()
            }
        }

        /// Commits everything as if at `seconds`, and returns the commit.
        @discardableResult
        func commit(_ message: String, at seconds: TimeInterval) throws -> String {
            try git(["add", "-A"])
            try git(["commit", "-q", "-m", message], at: seconds)
            return try git(["rev-parse", "--short", "HEAD"])
        }

        @discardableResult
        func git(_ arguments: [String], at seconds: TimeInterval? = nil) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            // The machine's own settings stay out of it: no signing, no hooks,
            // and a name to commit under where the runner has none.
            process.arguments = ["git", "-c", "user.name=Ollin", "-c", "user.email=ollin@example.com",
                                 "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                                 "-c", "init.defaultBranch=main"] + arguments
            process.currentDirectoryURL = root
            var environment = ProcessInfo.processInfo.environment
            if let seconds {
                let stamp = "@\(Int(dawn + seconds)) +0000"
                environment["GIT_COMMITTER_DATE"] = stamp
                environment["GIT_AUTHOR_DATE"] = stamp
            }
            process.environment = environment
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let complaint = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure(text: "git \(arguments.joined(separator: " ")): "
                              + (String(data: complaint, encoding: .utf8) ?? ""))
            }
            return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// What a binary linked at `seconds` reads from this checkout.
        func read(linkedAt seconds: TimeInterval) -> FrameworkCommit? {
            FrameworkCommit.read(in: root.appendingPathComponent("Sources").path, linked: date(seconds))
        }

        struct Failure: Error, CustomStringConvertible {
            var text: String
            var description: String { text }
        }
    }

    /// A checkout with one commit: three sources and a page. Nothing below
    /// writes the arc again, so the first commit always holds a file the
    /// binary saw.
    private func checkout() throws -> (Checkout, first: String) {
        let checkout = try Checkout()
        try checkout.write("Sources/Ollin/Arc.swift", "arc 1\n", at: 0)
        try checkout.write("Sources/Ollin/Circle.swift", "circle 1\n", at: 0)
        try checkout.write("Sources/Ollin/Line.swift", "line 1\n", at: 0)
        try checkout.write("README.md", "read me\n", at: 0)
        return (checkout, try checkout.commit("first", at: 10))
    }

    @Test func aBinaryBuiltFromTheCheckoutAsItStandsNamesItsCommit() throws {
        let (checkout, first) = try checkout()
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: nil))
    }

    /// The case the reader exists for: built at one commit, run after the
    /// checkout moved on. The recipe names the commit it was built from, and
    /// the commit the checkout stood at beside it.
    @Test func aBinaryRunAfterTheCheckoutMovedNamesTheCommitItWasBuiltFrom() throws {
        let (checkout, first) = try checkout()
        try checkout.write("Sources/Ollin/Circle.swift", "circle 2\n", at: 30)
        let second = try checkout.commit("second", at: 40)
        #expect(first != second)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: second))
        // And several commits on: still the one it was built from.
        try checkout.write("Sources/Ollin/Line.swift", "line 2\n", at: 50)
        let third = try checkout.commit("third", at: 60)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: third))
        // Built after the second commit, it names the second.
        #expect(checkout.read(linkedAt: 45) == FrameworkCommit(built: second, checkout: third))
    }

    /// Build, check, commit: the commit was made after the build it describes,
    /// and it is the right name for it all the same.
    @Test func aBuildCommittedAfterwardsNamesThatCommit() throws {
        let (checkout, first) = try checkout()
        try checkout.write("Sources/Ollin/Circle.swift", "circle 2\n", at: 15)
        // Before the commit the binary is the first commit with changes on it.
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first + "-dirty", checkout: nil))
        let second = try checkout.commit("second", at: 30)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: second, checkout: nil))
        // And it stays that commit when the checkout moves on from there.
        try checkout.write("Sources/Ollin/Line.swift", "line 2\n", at: 40)
        let third = try checkout.commit("third", at: 50)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: second, checkout: third))
    }

    @Test func changesMadeAfterTheBuildDoNotMarkItDirty() throws {
        let (checkout, first) = try checkout()
        try checkout.write("Sources/Ollin/Circle.swift", "circle 2\n", at: 30)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: first + "-dirty"))
        // A new file nobody committed is a change the same way.
        try checkout.write("Sources/Ollin/Square.swift", "square\n", at: 35)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: first + "-dirty"))
        // One written before the build went into it.
        #expect(checkout.read(linkedAt: 32) == FrameworkCommit(built: first + "-dirty", checkout: nil))
    }

    /// A commit made elsewhere before the build and pulled after it: its date
    /// says the binary could hold it, and the checkout's log says it does not.
    @Test func aCommitPulledAfterTheBuildIsNotTheOneItWasBuiltFrom() throws {
        let (checkout, first) = try checkout()
        try checkout.write("Sources/Ollin/Circle.swift", "circle from elsewhere\n", at: 30)
        try checkout.git(["add", "-A"])
        let tree = try checkout.git(["write-tree"])
        let pulled = try checkout.git(["commit-tree", tree, "-p", first, "-m", "made elsewhere"], at: 5)
        try checkout.git(["reset", "-q", "--hard", pulled], at: 30)
        let arrived = try checkout.git(["rev-parse", "--short", "HEAD"])
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: arrived))
    }

    /// Two commits in a row on one file, the binary built between them. The
    /// files' dates cannot tell the first from the commit before it, and the
    /// checkout's log can.
    @Test func twoCommitsOnOneFileAreToldApartByTheLog() throws {
        let (checkout, _) = try checkout()
        try checkout.write("Sources/Ollin/Circle.swift", "circle 2\n", at: 15)
        let second = try checkout.commit("second", at: 20)
        try checkout.write("Sources/Ollin/Circle.swift", "circle 3\n", at: 30)
        let third = try checkout.commit("third", at: 40)
        #expect(checkout.read(linkedAt: 25) == FrameworkCommit(built: second, checkout: third))
    }

    /// With no log to ask, the files' dates alone: the commit before the
    /// oldest one whose files were all written since the link.
    @Test func withoutALogTheFilesDatesNameTheLastCommitTheBinarySaw() throws {
        let (checkout, first) = try checkout()
        try checkout.write("Sources/Ollin/Circle.swift", "circle 2\n", at: 30)
        try checkout.commit("second", at: 40)
        try checkout.write("Sources/Ollin/Line.swift", "line 2\n", at: 50)
        let third = try checkout.commit("third", at: 60)
        try FileManager.default.removeItem(at: checkout.root.appendingPathComponent(".git/logs"))
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: third))
    }

    /// A checkout taken back to an older commit after the build: the binary
    /// still holds the later one.
    @Test func aCheckoutMovedBackNamesTheLaterCommit() throws {
        let (checkout, first) = try checkout()
        try checkout.write("Sources/Ollin/Circle.swift", "circle 2\n", at: 15)
        let second = try checkout.commit("second", at: 20)
        try checkout.git(["reset", "-q", "--hard", first], at: 40)
        #expect(checkout.read(linkedAt: 25) == FrameworkCommit(built: second, checkout: first))
    }

    /// A file removed after the build is a change the binary missed, like any
    /// other: the folder it left carries the date.
    @Test func aFileRemovedAfterTheBuildIsAChangeItMissed() throws {
        let (checkout, first) = try checkout()
        try FileManager.default.removeItem(at: checkout.root.appendingPathComponent("Sources/Ollin/Line.swift"))
        try FileManager.default.setAttributes(
            [.modificationDate: checkout.date(30)],
            ofItemAtPath: checkout.root.appendingPathComponent("Sources/Ollin").path)
        let second = try checkout.commit("second", at: 40)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: second))
    }

    /// A page, a test, an example: none of it reaches the binary, so none of
    /// it is a change the binary missed, and none of it marks a commit dirty.
    @Test func aChangeOutsideTheSourcesIsNoChangeToTheBinary() throws {
        let (checkout, first) = try checkout()
        try checkout.write("README.md", "read me again\n", at: 30)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: first, checkout: nil))
        let second = try checkout.commit("second", at: 40)
        #expect(checkout.read(linkedAt: 20) == FrameworkCommit(built: second, checkout: nil))
    }

    @Test func outsideARepositoryThereIsNothingToName() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-no-repository-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(FrameworkCommit.read(in: folder.path, linked: Date()) == nil)
    }

    /// The binary this test runs from has a link date, and it is in the past.
    @Test func theRunningBinarySaysWhenItWasLinked() throws {
        let linked = try #require(FrameworkCommit.linkDate)
        #expect(linked <= Date())
        #expect(linked > Date(timeIntervalSince1970: 1_700_000_000))
    }
}
