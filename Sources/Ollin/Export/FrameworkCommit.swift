import Foundation

// Which commit of the framework a binary was built from.
//
// A recipe names the framework's commit so a frame can be drawn again. Asking
// the checkout for its commit when the process starts answers another
// question, where the checkout stands now, and the two part ways when a binary
// built at one commit runs after the checkout has moved on: a gallery left
// open across a pull, an example's product from last week, a runner kept to
// compare against. Nothing in the binary says what it was built from, and no
// clock names the commit either: a commit is usually made after the build it
// describes, and one pulled from elsewhere can be older than a build it was
// never part of. So this reads the two things that do know. The build system
// goes by which source files were written after the binary was linked, and the
// checkout's own log says where it stood at that moment.

/// The framework commit a recipe names.
struct FrameworkCommit: Equatable {
    /// The commit the binary was built from, with `-dirty` when it was built
    /// with changes no commit holds.
    var built: String
    /// The checkout's commit as the process found it, written the same way,
    /// when that is another answer; `nil` when the two agree.
    var checkout: String?

    /// The parts of a checkout that reach a binary built from it. A change to
    /// anything else (a page, a test, an example) leaves the binary what it
    /// was, so it neither marks a commit `-dirty` nor counts as a change the
    /// binary missed.
    static let sources = ["Sources", "External", "Package.swift"]

    /// Reads the commit a binary linked at `linked` was built from, out of the
    /// checkout that holds `directory`; `nil` outside a repository, or where
    /// there is no git to ask.
    ///
    /// When no source was written after the link, the binary is the checkout
    /// as it stands, and the answer is the checkout's commit. When some were,
    /// the answer is the commit the checkout's log places it at when the
    /// binary was linked, provided everything that differs between that commit
    /// and the files as they are was written since. Where the log does not
    /// reach back that far, or the binary was built with changes that were
    /// committed afterwards, the answer is the last commit before the ones the
    /// binary never saw: walking back from the checkout's commit, those are
    /// the commits that touched only files written since the link. That walk
    /// names too old a commit when the commits just before the build touched
    /// only files that changed again after it, which is why the log is asked
    /// first.
    static func read(in directory: String, linked: Date) -> FrameworkCommit? {
        #if os(macOS)
        guard let top = git(["rev-parse", "--show-toplevel"], in: directory), !top.isEmpty,
              let head = git(["rev-parse", "--short", "HEAD"], in: top), !head.isEmpty
        else { return nil }

        func paths(_ arguments: [String]) -> [String] {
            (git(arguments + ["--"] + sources, in: top, trimmed: false) ?? "")
                .split(separator: "\0").map(String.init)
        }
        // Whether a file was written after the binary was linked. One that is
        // gone was removed at some point, and the folder it left says when.
        var asked: [String: Bool] = [:]
        func writtenSince(_ path: String) -> Bool {
            if let known = asked[path] { return known }
            var url = URL(fileURLWithPath: top).appendingPathComponent(path)
            while !FileManager.default.fileExists(atPath: url.path), url.path.count > top.count {
                url.deleteLastPathComponent()
            }
            let written = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            let answer = written.map { $0 > linked } ?? true
            asked[path] = answer
            return answer
        }

        // What the checkout holds that no commit does.
        let changed = paths(["diff", "--name-only", "-z", "--no-renames", "HEAD"])
        let untracked = paths(["ls-files", "-z", "--others", "--exclude-standard"])
        let uncommitted = changed + untracked
        let checkout = uncommitted.isEmpty ? head : head + "-dirty"

        // A file removed since the link is in no list any more, and the
        // folder it left carries the date, so the folders are asked too. One
        // that changed for another reason only costs the questions below.
        let tracked = paths(["ls-files", "-z", "--cached"])
        let folders = Set(tracked.map { ($0 as NSString).deletingLastPathComponent }).filter { !$0.isEmpty }
        guard (tracked + uncommitted + folders).contains(where: writtenSince) else {
            return FrameworkCommit(built: checkout, checkout: nil)
        }
        func named(_ built: String) -> FrameworkCommit {
            FrameworkCommit(built: built, checkout: built == checkout ? nil : checkout)
        }

        // Where the checkout stood when the binary was linked, by its own log:
        // the newest entry no later than the link.
        var stoodAt: String?
        let moves = git(["log", "-g", "--format=%h %gd", "--date=unix", "-n", "4000", "HEAD"], in: top) ?? ""
        for line in moves.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 1)
            guard fields.count == 2, let open = fields[1].firstIndex(of: "{"),
                  let close = fields[1].lastIndex(of: "}"),
                  let moved = TimeInterval(fields[1][fields[1].index(after: open) ..< close])
            else { continue }
            if Date(timeIntervalSince1970: moved) <= linked {
                stoodAt = String(fields[0])
                break
            }
        }
        if let stoodAt {
            let differs = paths(["diff", "--name-only", "-z", "--no-renames", stoodAt])
            if (differs + untracked).allSatisfy(writtenSince) { return named(stoodAt) }
        }

        // Built with changes no commit holds: the commit under them is where
        // the checkout stood, as far as anything says.
        if uncommitted.contains(where: { !writtenSince($0) }) {
            return named((stoodAt ?? head) + "-dirty")
        }

        // The commits that touched the sources, newest first, each with what it
        // touched. The binary never saw the ones whose files were all written
        // since the link, and it was built from the commit before the oldest
        // of those.
        let history = git(["-c", "core.quotePath=false", "log", "--first-parent", "-n", "400",
                           "--format=%x01%h", "--name-only", "--no-renames", "HEAD", "--"] + sources,
                          in: top) ?? ""
        var oldestMissed: String?
        for entry in history.split(separator: "\u{01}") {
            let lines = entry.split(separator: "\n").map(String.init)
            guard let commit = lines.first else { continue }
            guard lines.dropFirst().allSatisfy(writtenSince) else { break }
            oldestMissed = commit
        }
        if let oldestMissed, let before = git(["rev-parse", "--short", oldestMissed + "^"], in: top),
           !before.isEmpty {
            return named(before)
        }
        return named(head)
        #else
        _ = (directory, linked)
        return nil
        #endif
    }

    /// When the binary this code is running from was linked: the date on the
    /// image the framework was linked into, which is the executable for a
    /// sketch and for every host. `nil` where that file cannot be read.
    static var linkDate: Date? {
        var image = Dl_info()
        guard dladdr(#dsohandle, &image) != 0, let name = image.dli_fname else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: String(cString: name))
        return attributes?[.modificationDate] as? Date
    }

    #if os(macOS)
    /// What git prints for `arguments` in `directory`; `nil` when it fails or
    /// is not there to run.
    static func git(_ arguments: [String], in directory: String?, trimmed: Bool = true) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()   // a directory outside a repository stays quiet
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        return trimmed ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
    #endif
}
