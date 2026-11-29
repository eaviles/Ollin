import Foundation
import os
internal import OllinCommandFlags

// MARK: - The files a launch names

public extension Sketch {
    /// The files named on the command line when the sketch was started, as
    /// `String` paths in the order they were typed.
    ///
    /// ```swift
    /// override func setup() throws {
    ///     if let path = launchFiles.first {
    ///         player = try AudioPlayer(path: path)
    ///     } else {
    ///         player = try AudioPlayer(resource: "song", withExtension: "m4a", in: .module)
    ///     }
    /// }
    /// ```
    ///
    /// `swift run MySketch song.m4a --export frame.png` gives `["song.m4a"]`:
    /// a flag is not a file, and neither is the word a flag takes, which is
    /// known for every flag the framework reads. Run through a host that
    /// compiles the sketch's file, the file itself is the host's word and is
    /// left out, so the same command line reads the same either way.
    ///
    /// A path comes back as typed. Nothing here asks whether it exists, so a
    /// mistyped name fails in the loader that opens it, where `setup()` can
    /// throw it, and never falls back in silence. The list is the same for the
    /// whole run. See ``OllinApp/launchFiles(in:)`` for the reading itself.
    nonisolated var launchFiles: [String] { OllinApp.launchFiles }
}

public extension OllinApp {

    /// The files this launch names: ``launchFiles(in:)`` over the sketch's
    /// share of the command line. In a program that is the sketch, that is
    /// every word after the program's name; under a host that runs a sketch
    /// file, it is what the host says is left once its own words are out.
    nonisolated static var launchFiles: [String] {
        launchFiles(in: hostedArguments.withLock { $0 } ?? Array(CommandLine.arguments.dropFirst()))
    }

    /// The files a list of command-line words names, in order, as typed.
    ///
    /// A word is a file unless it is a flag or the word a flag takes:
    ///
    /// - A flag the framework reads takes what its entry in the flag table
    ///   says: `--export out.png` and `--seed 7` take the next word, `--denoise`
    ///   takes none, and `--bench` takes the next word when it is a whole
    ///   number.
    /// - A flag of the sketch's own (two dashes, unknown here) takes nothing,
    ///   so `--mic song.m4a` names `song.m4a`. One that takes a value is
    ///   written as a single word, `--speed=2`, or is taken out of the list
    ///   before it is handed here.
    /// - A word with one dash (other than `-h`) takes the next word, the way
    ///   the system's own launch arguments are written (`-AppleLanguages
    ///   "(es)"`).
    /// - After a bare `--`, every word is a file.
    ///
    /// Nothing is checked against the disk: a path that is not there is still
    /// a path this launch named, and the loader that opens it says so.
    ///
    /// - Parameter arguments: the words after the program's name.
    nonisolated static func launchFiles(in arguments: [String]) -> [String] {
        var files: [String] = []
        var index = 0
        var restAreFiles = false
        while index < arguments.count {
            let word = arguments[index]
            index += 1
            if restAreFiles {
                files.append(word)
                continue
            }
            if word == "--" {
                restAreFiles = true
                continue
            }
            guard word.hasPrefix("-") else {
                if !word.isEmpty { files.append(word) }
                continue
            }
            // A flag written with its value in one word takes nothing more.
            if word.contains("=") { continue }
            guard word.hasPrefix("--") else {
                if word != "-h", word != "-" { index += 1 }
                continue
            }
            switch LaunchFlags.takes[word] {
            case .file, .directory, .value:
                index += 1
            case .optionalValue:
                if index < arguments.count, Int(arguments[index]) != nil { index += 1 }
            case .nothing, nil:
                break
            }
        }
        return files
    }
}

extension OllinApp {

    /// The sketch's share of the command line, as a host that runs a sketch
    /// file has declared it. `nil` in a program that is the sketch itself,
    /// whose whole command line is its own.
    package nonisolated static let hostedArguments = OSAllocatedUnfairLock<[String]?>(initialState: nil)

    /// A host says which words of its command line are the sketch's: the
    /// words it was started with, less the ones that are its own (the sketch
    /// file it compiles). Called before the sketch is loaded.
    package nonisolated static func declareSketchArguments(_ arguments: [String]) {
        hostedArguments.withLock { $0 = arguments }
    }

    /// A process that compiles a sketch file is a host, and its command line
    /// is its own: unless it has declared which words are the sketch's, none
    /// are. The loader calls this, so a host that reads no files for its
    /// sketches (a gallery, a figure renderer) needs to say nothing.
    package nonisolated static func claimCommandLineForHost() {
        hostedArguments.withLock { if $0 == nil { $0 = [] } }
    }
}

/// What each flag a sketch's command line can carry takes, from the shared
/// table: the flags typed after a sketch and the ones a host or a harness
/// spells.
enum LaunchFlags {
    fileprivate static let takes: [String: CommandFlag.Takes] = Dictionary(
        CommandFlag.all
            .filter { $0.scope == .run || $0.scope == .internalUse }
            .map { ($0.name, $0.takes) },
        uniquingKeysWith: { first, _ in first })

    /// The table by what follows a flag, as plain names: the flags that always
    /// take the next word, the ones that take it when it is a whole number,
    /// and the ones that take nothing. For the tests, which walk every flag.
    static let sorted: (word: [String], wholeNumber: [String], nothing: [String]) = {
        var word: [String] = [], wholeNumber: [String] = [], nothing: [String] = []
        for (name, takes) in takes.sorted(by: { $0.key < $1.key }) where name.hasPrefix("--") {
            switch takes {
            case .file, .directory, .value: word.append(name)
            case .optionalValue: wholeNumber.append(name)
            case .nothing: nothing.append(name)
            }
        }
        return (word, wholeNumber, nothing)
    }()
}
