import Foundation
@testable import OllinRuntime
import Testing

/// The project `ollin phone` writes around a sketch, read as text.
///
/// Every check here is pure: hand the planner a sketch's source and the names
/// of the files beside it, and read the plan and the three files it emits. The
/// proof that the host it writes still compiles for the phone is
/// `PhoneProjectBuildTests`, which drives the real compiler.
@Suite
struct PhoneProjectTests {

    private let sketchPath = "/Users/someone/Sketches/Waves/Sketch.swift"
    private let framework = "/Users/someone/Developer/Ollin"

    private func plan(_ source: String, siblings: [String] = [], path: String? = nil) throws -> PhoneProject {
        try PhoneProject.plan(source: source, sketchPath: path ?? sketchPath, siblings: siblings,
                              frameworkPath: framework, team: "TEAM123456")
    }

    // MARK: Reading the sketch

    @Test func thePlanReadsTheType() throws {
        let plan = try plan("import Ollin\n\nfinal class Waves: Sketch {\n}\n")
        #expect(plan.typeName == "Waves")
        #expect(plan.satellites == ["OllinRemote"])
        #expect(plan.untried.isEmpty)
        #expect(plan.assets.isEmpty)
    }

    @Test func aFileWithNoSketchIsRefused() {
        #expect(throws: PhoneProject.PlanError.noSketch(sketchPath)) {
            try plan("import Ollin\nstruct Nothing {}\n")
        }
    }

    @Test func importsBecomeProductsAndTheRemoteIsAlwaysAmongThem() throws {
        let plan = try plan("import Ollin\nimport OllinPhysics\nimport OllinAudio\nimport OllinAudio\n\nclass Waves: Sketch {}\n")
        #expect(plan.satellites == ["OllinAudio", "OllinPhysics", "OllinRemote"])
        #expect(plan.untried.isEmpty)
    }

    @Test func anUntriedSatelliteIsNamedRatherThanRefused() throws {
        let plan = try plan("import Ollin\nimport OllinLink\n\nclass Waves: Sketch {}\n")
        #expect(plan.satellites.contains("OllinLink"))
        #expect(plan.untried == ["OllinLink"])
    }

    @Test func aDeskOnlySatelliteIsRefusedWithItsReason() {
        let source = "import Ollin\nimport OllinSyphon\n\nclass Waves: Sketch {}\n"
        #expect(throws: PhoneProject.PlanError.deskOnly(["OllinSyphon"])) { try plan(source) }
        let message = "\(PhoneProject.PlanError.deskOnly(["OllinSyphon"]))"
        #expect(message.contains("OllinSyphon"))
        #expect(message.contains("Syphon shares frames"))
    }

    /// On a phone the phone library reads that phone's own sensors, so it is
    /// among the satellites that run there. The library that reads another
    /// app's stream over the cable still is not.
    @Test func thePhoneLibraryRunsOnThePhone() throws {
        let planned = try plan("import Ollin\nimport OllinPhone\n\nclass Room: Sketch {}\n")
        #expect(planned.satellites == ["OllinPhone", "OllinRemote"])
        #expect(planned.untried.isEmpty)
        #expect(planned.projectSpec.contains("product: OllinPhone"))
        #expect(throws: PhoneProject.PlanError.deskOnly(["OllinRecord3D"])) {
            try plan("import Ollin\nimport OllinRecord3D\n\nclass Room: Sketch {}\n")
        }
    }

    @Test func theImportScanIgnoresTheCoreAndCommentedLines() {
        let source = """
        import Ollin
        import OllinMIDI
        // import OllinAudio
        import Foundation
        """
        #expect(PhoneProject.importedSatellites(in: source) == ["OllinMIDI"])
    }

    // MARK: The files beside the sketch

    @Test func assetsRideAlongAndCodeAndHiddenFilesDoNot() throws {
        let folder = (sketchPath as NSString).deletingLastPathComponent
        let siblings = ["photo.JPG", "Other.swift", ".DS_Store", "notes.md", "loop.wav", "shade.metal"]
            .map { (folder as NSString).appendingPathComponent($0) } + [sketchPath]
        let plan = try plan("class Waves: Sketch {}", siblings: siblings)
        #expect(plan.assets.map { ($0 as NSString).lastPathComponent } == ["loop.wav", "photo.JPG", "shade.metal"])
    }

    /// Xcode runs its build rules over the resources phase too, so a `.metal`
    /// put there is compiled into a library the framework never reads (the
    /// shader's source is what it compiles at run time); a copy-files phase
    /// only copies. The generator's own build test proves it on a real iOS
    /// build; this pins the spec the tether writes.
    @Test func aShaderSiblingIsCopiedNeverCompiled() throws {
        let folder = (sketchPath as NSString).deletingLastPathComponent
        let siblings = ["shade.metal", "photo.png"].map { (folder as NSString).appendingPathComponent($0) }
        let spec = try plan("class Waves: Sketch {}", siblings: siblings).projectSpec
        #expect(spec.contains("- path: \"Sketch/shade.metal\"\n        buildPhase:\n          copyFiles:\n            destination: resources"))
        #expect(!spec.contains("shade.metal\"\n        buildPhase: resources"))
        #expect(spec.contains("- path: \"Sketch/photo.png\"\n        buildPhase: resources"))
    }

    // MARK: What gets written

    /// A recording of the phone's stream is a folder, and it goes in as one:
    /// by reference, so its files arrive inside it under its own name. Listed
    /// like a file, its contents would be flattened in beside everything else
    /// and the sketch would not find the recording.
    @Test func aRecordingBesideTheSketchIsBundledAsAFolder() throws {
        let folder = (sketchPath as NSString).deletingLastPathComponent
        let siblings = ["Room.ollinrecording", "photo.png"].map { (folder as NSString).appendingPathComponent($0) }
        let planned = try plan("import OllinPhone\nclass Waves: Sketch {}", siblings: siblings)
        #expect(planned.assets.map { ($0 as NSString).lastPathComponent } == ["Room.ollinrecording", "photo.png"])
        let spec = planned.projectSpec
        #expect(spec.contains(
            "- path: \"Sketch/Room.ollinrecording\"\n        type: folder\n        buildPhase: resources\n"))
        #expect(spec.contains("- path: \"Sketch/photo.png\"\n        buildPhase: resources"))
        #expect(!spec.contains("photo.png\"\n        type: folder"))
    }

    @Test func theSpecNamesEverythingThroughTheTwoLinks() throws {
        let folder = (sketchPath as NSString).deletingLastPathComponent
        let asset = (folder as NSString).appendingPathComponent("photo.png")
        let plan = try plan("import OllinPhysics\nclass Waves: Sketch {}", siblings: [asset])
        let spec = plan.projectSpec
        #expect(plan.sketchReference == "Sketch/Sketch.swift")
        #expect(spec.contains("- path: \"Sketch/Sketch.swift\""))
        #expect(spec.contains("- path: \"Sketch/photo.png\"\n        buildPhase: resources"))
        #expect(spec.contains("  Ollin:\n    path: Ollin"))
        #expect(!spec.contains(sketchPath), "an absolute path is what makes xcodegen loop")
        #expect(!spec.contains(framework))
        #expect(spec.contains("product: OllinPhysics"))
        #expect(spec.contains("product: OllinRemote"))
        #expect(spec.contains("DEVELOPMENT_TEAM: \"TEAM123456\""))
        #expect(spec.contains("PRODUCT_BUNDLE_IDENTIFIER: dev.ollin.OllinPhone"))
        // The app's own code is a module of its own name: the target's name is
        // a library's too, and a sketch may import that library.
        #expect(spec.contains("PRODUCT_NAME: OllinPhone\n        PRODUCT_MODULE_NAME: OllinTetheredSketch\n"))
        #expect(PhoneProject.moduleName != PhoneProject.targetName)
        #expect(!PhoneProject.satellitesOnThePhone.contains(PhoneProject.moduleName))
        // And it is built through a scheme of its own name, for the same reason:
        // the target's name is also the scheme Xcode makes for the library.
        #expect(spec.contains("schemes:\n  OllinTetheredSketch:\n    build:\n      targets:\n        OllinPhone: all\n"))
        #expect(PhoneProject.schemeName != PhoneProject.targetName)
        // The sketch's own file is never also a resource.
        #expect(!spec.contains("\"Sketch/Sketch.swift\"\n        buildPhase"))
    }

    // MARK: A sketch written for the desk

    @Test func aSketchMarkedMainIsCompiledAsTheCopyBesideTheHost() throws {
        let desk = try plan("import Ollin\n\n@main\nfinal class Waves: Sketch {\n}\n")
        #expect(desk.sketchCarriesEntryPoint)
        #expect(desk.sketchReference == "Sources/Sketch.swift")
        // The copy is inside Sources, which the spec names already; the file
        // through the link would be the module's second entry point.
        #expect(!desk.projectSpec.contains("Sketch/Sketch.swift"))
        #expect(desk.projectSpec.contains("- path: Sources\n"))
        // The host keeps the entry point either way.
        #expect(desk.hostSource.contains("@main\nstruct OllinPhoneHost: App"))

        let plain = try plan("final class Waves: Sketch {}")
        #expect(!plain.sketchCarriesEntryPoint)
        // `@main` on another class in the file is not the sketch's.
        let other = try plan("final class Waves: Sketch {}\n@main\nenum Tool { static func main() {} }")
        #expect(!other.sketchCarriesEntryPoint)
    }

    @Test func blankingTheEntryPointKeepsEveryLineAndColumn() {
        let source = """
            /// Not `@main` here, in a comment.
            @main
            final class Waves: Sketch {
                let note = "@main in a string"
            }
            @MainActor @main final class Tides: Sketch {}
            """
        let blanked = PhoneProject.withoutEntryPoint(source)
        #expect(blanked.count == source.count)
        let lines = blanked.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == source.split(separator: "\n", omittingEmptySubsequences: false).count)
        #expect(lines[0] == "/// Not `@main` here, in a comment.")
        #expect(lines[1] == "     ")
        #expect(lines[3] == "    let note = \"@main in a string\"")
        #expect(lines[5] == "@MainActor       final class Tides: Sketch {}")
        // `@MainActor` is a different attribute, and stays.
        #expect(lines[5].hasPrefix("@MainActor "))
    }

    @Test func writingADeskSketchPutsTheCopyDownAndTakesItAwayAfter() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-phone-copy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sketches = folder.appendingPathComponent("Sketches", isDirectory: true)
        let project = folder.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: sketches, withIntermediateDirectories: true)
        let sketch = sketches.appendingPathComponent("Sketch.swift")
        let copy = project.appendingPathComponent("Sources/Sketch.swift")

        try "import Ollin\n\n@main\nfinal class Waves: Sketch {}\n".write(to: sketch, atomically: true, encoding: .utf8)
        try PhoneProject.plan(sketchPath: sketch.path, frameworkPath: framework, team: "TEAM123456").write(to: project)
        let written = try String(contentsOf: copy, encoding: .utf8)
        #expect(written == "import Ollin\n\n     \nfinal class Waves: Sketch {}\n")

        // The sketch stops marking itself, and the copy goes, or the next
        // build would compile the class twice.
        try "import Ollin\n\nfinal class Waves: Sketch {}\n".write(to: sketch, atomically: true, encoding: .utf8)
        try PhoneProject.plan(sketchPath: sketch.path, frameworkPath: framework, team: "TEAM123456").write(to: project)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(FileManager.default.fileExists(atPath: project.appendingPathComponent("Sources/OllinPhoneHost.swift").path))
    }

    @Test func aNameWithASpaceAndAQuoteSurvivesTheSpec() throws {
        let odd = "/Users/someone/Sketches/my \"odd\" sketch.swift"
        let plan = try plan("class Waves: Sketch {}", path: odd)
        #expect(plan.projectSpec.contains(#"- path: "Sketch/my \"odd\" sketch.swift""#))
    }

    @Test func theHostMakesTheTypeAndCarriesItsState() throws {
        let host = try plan("class Waves: Sketch {}").hostSource
        #expect(host.contains("let sketch = Waves()"))
        #expect(host.contains("forgetCheckpoint()"))
        #expect(host.contains("RemoteInspector(port: 9330)"))
        #expect(host.contains(".every(seconds: 1.0)"))
        #expect(host.contains("beginInstallation"))
        #expect(host.contains("static var module: Bundle { .main }"))
        #expect(host.contains("some SwiftUI.Scene"))
    }

    @Test func thePlistShowsTheTypeAsTheAppsName() throws {
        let plist = try plan("class Waves: Sketch {}").infoPlist
        #expect(plist.contains("<key>CFBundleDisplayName</key>\n\t<string>Waves</string>"))
        #expect(plist.contains("UIInterfaceOrientationPortrait"))
    }

    /// The system asks before a sensor opens, and reads its sentence from the
    /// property list; an app without the line is closed, not asked. So the
    /// lines follow the imports: one per key, and none for a sketch that opens
    /// nothing. The list is read back as a property list, so a line put in
    /// the wrong place fails here and not on a phone.
    @Test func theSystemsQuestionsFollowTheImports() throws {
        func keys(_ source: String) throws -> [String: Any] {
            let plist = try plan(source).infoPlist
            let parsed = try PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil)
            return try #require(parsed as? [String: Any])
        }
        func questions(_ list: [String: Any]) -> [String] {
            list.keys.filter { $0.hasSuffix("UsageDescription") }.sorted()
        }
        // Every app can keep what it shows, so Photos is asked of every one,
        // and the app's own files, where a refused capture is kept, are shown.
        let plain = try keys("class Waves: Sketch {}")
        #expect(questions(plain) == ["NSPhotoLibraryAddUsageDescription"])
        #expect(plain["NSPhotoLibraryAddUsageDescription"] as? String
                == "Waves saves the videos and pictures you take of it to Photos.")
        #expect(plain["UIFileSharingEnabled"] as? Bool == true)
        #expect(plain["LSSupportsOpeningDocumentsInPlace"] as? Bool == true)
        #expect(plain["CFBundleDisplayName"] as? String == "Waves")

        let onThePhone = try keys("import OllinPhone\nclass Waves: Sketch {}")
        #expect(onThePhone["NSCameraUsageDescription"] as? String == "Waves draws on what the camera sees.")
        #expect(questions(onThePhone) == ["NSCameraUsageDescription", "NSPhotoLibraryAddUsageDescription"])
        #expect(onThePhone["UIApplicationSceneManifest"] != nil)

        // Two imports that open the camera ask once.
        let both = try plan("import OllinVision\nimport OllinPhone\nclass Waves: Sketch {}").infoPlist
        #expect(both.components(separatedBy: "<key>NSCameraUsageDescription</key>").count == 2)

        let heard = try keys("import OllinAudio\nimport OllinBluetooth\nclass Waves: Sketch {}")
        #expect(heard["NSMicrophoneUsageDescription"] as? String == "Waves listens and draws what it hears.")
        #expect(heard["NSBluetoothAlwaysUsageDescription"] as? String
                == "Waves draws with what a Bluetooth sensor reads.")
        #expect(questions(heard) == ["NSBluetoothAlwaysUsageDescription", "NSMicrophoneUsageDescription",
                                     "NSPhotoLibraryAddUsageDescription"])

        // A take that records the room opens the microphone with no satellite
        // imported to say so; the phone closes an app that asks without the
        // line, so the call itself brings it. Once, beside the import's.
        let room = try keys("class Waves: Sketch {\n  func go() { startRecording(audio: .microphone) }\n}")
        #expect(room["NSMicrophoneUsageDescription"] as? String
                == "Waves records the room's sound with what it shows.")
        let mixed = try plan("import OllinAudio\nclass Waves: Sketch {\n"
            + "  func go() { startRecording(audio: .sketchAndMicrophone) }\n}").infoPlist
        #expect(mixed.components(separatedBy: "<key>NSMicrophoneUsageDescription</key>").count == 2)
        #expect(questions(try keys("class Waves: Sketch {\n  func go() { startRecording() }\n}"))
                == ["NSPhotoLibraryAddUsageDescription"])
    }

    @Test func writingPutsTheFilesAndLinksDownAndWritesOverThem() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-phone-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plan = try plan("class Waves: Sketch {}")
        try plan.write(to: folder)
        try plan.write(to: folder)   // a second run writes over its own files without complaint
        for name in ["project.yml", "Info.plist", "Sources/OllinPhoneHost.swift"] {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path), "\(name)")
        }
        let written = try String(contentsOf: folder.appendingPathComponent("Sources/OllinPhoneHost.swift"), encoding: .utf8)
        #expect(written == plan.hostSource)
        // The two links point where the plan says, and are replaced rather
        // than stacked on a second write.
        let sketchLink = try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("Sketch").path)
        #expect(sketchLink.hasSuffix("/Users/someone/Sketches/Waves"))
        let frameworkLink = try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("Ollin").path)
        #expect(frameworkLink.hasSuffix(framework))
    }
}
