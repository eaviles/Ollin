import Foundation
@testable import Ollin
import Testing

/// The files a launch names (`Sketch.launchFiles`): which words of a command
/// line are files, and which are flags or the words flags take.
struct LaunchFilesTests {

    @Test func aBareWordIsAFile() {
        #expect(OllinApp.launchFiles(in: ["song.m4a"]) == ["song.m4a"])
        #expect(OllinApp.launchFiles(in: []).isEmpty)
        #expect(OllinApp.launchFiles(in: ["a.png", "b.png"]) == ["a.png", "b.png"])
    }

    /// A flag's value is not a file, wherever the file sits beside it.
    @Test func aFlagsValueIsNotAFile() {
        #expect(OllinApp.launchFiles(in: ["--export", "out.png", "song.m4a"]) == ["song.m4a"])
        #expect(OllinApp.launchFiles(in: ["song.m4a", "--export", "out.png"]) == ["song.m4a"])
        #expect(OllinApp.launchFiles(in: ["--seed", "7", "song.m4a", "--param", "speed=2"]) == ["song.m4a"])
        #expect(OllinApp.launchFiles(in: ["--export-video", "out.mp4", "--seconds", "4"]).isEmpty)
    }

    /// Every flag in the table that takes a word takes exactly one, so a new
    /// flag is read right the day it joins the table.
    @Test func everyFlagThatTakesAWordTakesOne() {
        #expect(LaunchFlags.sorted.word.count > 40)
        for flag in LaunchFlags.sorted.word {
            #expect(OllinApp.launchFiles(in: [flag, "value", "clip.mov"]) == ["clip.mov"], "\(flag)")
        }
    }

    /// A flag that takes nothing leaves the next word a file.
    @Test func aFlagThatTakesNothingLeavesTheNextWordAFile() {
        #expect(LaunchFlags.sorted.nothing.contains("--denoise"))
        for flag in LaunchFlags.sorted.nothing {
            #expect(OllinApp.launchFiles(in: [flag, "clip.mov"]) == ["clip.mov"], "\(flag)")
        }
    }

    /// `--bench` and its kind take the next word only when it is a count.
    @Test func anOptionalCountIsTakenOnlyWhenItIsOne() {
        #expect(LaunchFlags.sorted.wholeNumber.contains("--bench"))
        for flag in LaunchFlags.sorted.wholeNumber {
            #expect(OllinApp.launchFiles(in: [flag, "600", "clip.mov"]) == ["clip.mov"], "\(flag)")
            #expect(OllinApp.launchFiles(in: [flag, "clip.mov"]) == ["clip.mov"], "\(flag)")
            #expect(OllinApp.launchFiles(in: ["clip.mov", flag]) == ["clip.mov"], "\(flag)")
        }
    }

    /// A flag of the sketch's own takes nothing, and one that carries its
    /// value in the same word is one word.
    @Test func aFlagOfTheSketchsOwnTakesNothing() {
        #expect(OllinApp.launchFiles(in: ["--mic", "song.m4a"]) == ["song.m4a"])
        #expect(OllinApp.launchFiles(in: ["--speed=2", "song.m4a"]) == ["song.m4a"])
        #expect(OllinApp.launchFiles(in: ["--export=out.png", "song.m4a"]) == ["song.m4a"])
    }

    /// The system's own launch arguments come as a one-dash name and a value.
    @Test func aOneDashNameTakesItsValue() {
        #expect(OllinApp.launchFiles(in: ["-NSDocumentRevisionsDebugMode", "YES", "song.m4a"]) == ["song.m4a"])
        #expect(OllinApp.launchFiles(in: ["-AppleLanguages", "(es)"]).isEmpty)
        #expect(OllinApp.launchFiles(in: ["-h", "song.m4a"]) == ["song.m4a"])
    }

    @Test func afterABareDoubleDashEveryWordIsAFile() {
        #expect(OllinApp.launchFiles(in: ["--seed", "7", "--", "--odd-name.png", "-x"]) == ["--odd-name.png", "-x"])
    }

    /// A path is returned as typed, whether or not anything is there: a
    /// mistyped name has to reach the loader, which is what says so.
    @Test func aPathThatIsNotThereIsStillNamed() {
        let missing = "/nowhere/\(UUID().uuidString).m4a"
        #expect(!FileManager.default.fileExists(atPath: missing))
        #expect(OllinApp.launchFiles(in: [missing]) == [missing])
    }

    /// A host's declaration is what the sketch reads, and a process that loads
    /// sketch files without one hands its sketches nothing. The declaration is
    /// process-wide, so the test puts back what it found before it returns.
    @Test @MainActor func aHostSaysWhichWordsAreTheSketchs() {
        let before = OllinApp.hostedArguments.withLock { $0 }
        defer { OllinApp.hostedArguments.withLock { $0 = before } }

        OllinApp.hostedArguments.withLock { $0 = nil }
        OllinApp.claimCommandLineForHost()
        #expect(OllinApp.launchFiles.isEmpty)

        OllinApp.declareSketchArguments(["song.m4a", "--export", "out.png"])
        OllinApp.claimCommandLineForHost()          // a later load does not undo it
        #expect(OllinApp.launchFiles == ["song.m4a"])
        #expect(Sketch().launchFiles == ["song.m4a"])
    }
}
