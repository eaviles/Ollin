import Foundation
import Testing
@testable import OllinProjects

/// An app for the phone is installed, never run, so the generator writes an
/// Xcode project spec rather than a package, and the quiet failures live in
/// that spec: a `.metal` under a source group is compiled into a library the
/// framework never reads, a satellite an example imports has to be linked as
/// a product, and a capability that wraps a Mac service would fail somewhere
/// inside the build rather than here. The sketch itself keeps its entry point,
/// as on the desk: the framework carries the app `@main` starts on a phone.
@Suite("iPhone and iPad app projects")
struct IOSAppProjectTests {

    // MARK: - The plan

    @Test("The kind is offered, and asks for no more than a team")
    func theKindIsOpen() {
        #expect(ProjectKind.iOSApp.isAvailable)
        #expect(ProjectKind.iOSApp.carriesEntryPoint)
        #expect(ProjectKind.iOSApp.fillsTheDisplay)
        #expect(ProjectKind.available.contains(.iOSApp))
    }

    @Test("The project carries the sketch, the bundle line, the spec, and the app's name tag")
    func theLayoutIsWhatAnAppNeeds() throws {
        let project = try plan(named: "Rings")
        let paths = project.files.map(\.path)

        #expect(paths.contains("Sources/Rings/Sketch.swift"))
        #expect(paths.contains("Sources/Rings/Bundle+Module.swift"))
        // No host of its own: `@main` on the sketch starts the framework's app.
        #expect(!paths.contains("Sources/Rings/RingsApp.swift"))
        #expect(paths.contains("project.yml"))
        #expect(paths.contains("Info.plist"))
        #expect(paths.contains("README.md"))
        #expect(paths.contains(".gitignore"))
        // No manifest and no script: the spec is the whole project.
        #expect(!paths.contains("Package.swift"))
        #expect(!paths.contains("build.sh"))
    }

    @Test("The sketch keeps its entry point and takes the whole screen")
    func theSketchSuitsAPhone() throws {
        let project = try plan(named: "Rings")
        let sketch = try #require(project.files.first { $0.path == "Sources/Rings/Sketch.swift" }).contents

        // `@main` on the sketch starts the app, as it opens the window on the
        // desk, so the file is the same one the desk runs.
        #expect(sketch.contains("@main\nfinal class Rings: Sketch"))
        // The screen is the canvas, so `width` and `height` are its.
        #expect(sketch.contains("override var windowMode: WindowMode { .resizable }"))
        #expect(sketch.contains("final class Rings: Sketch"))
    }

    @Test("The one file beside the sketch makes the app the module, and declares no entry point")
    func theBundleLineIsAllBesideTheSketch() throws {
        let project = try plan(named: "Rings")
        let bundle = try #require(project.files.first { $0.path == "Sources/Rings/Bundle+Module.swift" }).contents

        // A resource beside the sketch is found through `in: .module`, which
        // an Xcode target never synthesizes, so the file says what it is.
        #expect(bundle.contains("static var module: Bundle { .main }"))
        // The sketch's `@main` is the app's one entry point.
        #expect(!bundle.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "@main" })
        #expect(!bundle.contains(": App"))
    }

    // MARK: - The spec

    @Test("The spec names the framework by path, the phone floor, and both device families")
    func theSpecTiesTheAppToTheFramework() throws {
        let project = try plan(named: "Rings")
        let spec = try #require(project.files.first { $0.path == "project.yml" }).contents

        #expect(spec.contains("name: Rings"))
        #expect(spec.contains("path: \"/tmp/ollin-framework\""))
        #expect(spec.contains("iOS: \"26.0\""))
        #expect(spec.contains("platform: iOS"))
        #expect(spec.contains("TARGETED_DEVICE_FAMILY: \"1,2\""))
        #expect(spec.contains("PRODUCT_BUNDLE_IDENTIFIER: com.example.rings"))
        #expect(spec.contains("INFOPLIST_FILE: Info.plist"))
        #expect(spec.contains("- path: Sources/Rings\n"))
        #expect(spec.contains("product: Ollin\n"))
    }

    @Test("The team is written when given, and its place is marked when not")
    func theTeamIsTheOneQuestion() throws {
        let without = try #require(try plan(named: "Rings").files.first { $0.path == "project.yml" }).contents
        #expect(!without.contains("DEVELOPMENT_TEAM: \""))
        // Marked, so someone opening the spec sees where the team goes and
        // why Xcode's own answer does not stick.
        #expect(without.contains("# DEVELOPMENT_TEAM: ABCDE12345"))
        #expect(without.contains("Signing & Capabilities"))

        var wanted = request(named: "Rings")
        wanted.team = "ZYX987WVU6"
        let with = try #require(try ProjectGenerator.plan(wanted).files.first { $0.path == "project.yml" }).contents
        #expect(with.contains("DEVELOPMENT_TEAM: \"ZYX987WVU6\""))
        #expect(!with.contains("# DEVELOPMENT_TEAM"))
    }

    @Test("A shipped framework is pinned to its minor, the way the manifest pins it")
    func theRemoteFormPinsTheMinor() throws {
        var wanted = request(named: "Rings")
        wanted.framework = .remote(url: "https://github.com/eaviles/Ollin.git", version: "0.1.0")
        let spec = try #require(try ProjectGenerator.plan(wanted).files.first { $0.path == "project.yml" }).contents

        #expect(spec.contains("url: https://github.com/eaviles/Ollin.git"))
        #expect(spec.contains("minorVersion: \"0.1.0\""))
        #expect(!spec.contains("  Ollin:\n    path:"))
    }

    @Test("A shader rides as a resource by name, kept out of the source group")
    func aShaderStaysAFile() throws {
        var wanted = request(named: "Rings")
        wanted.capabilities = [.shaders]
        let project = try ProjectGenerator.plan(wanted)
        let spec = try #require(project.files.first { $0.path == "project.yml" }).contents

        #expect(project.files.contains { $0.path == "Sources/Rings/effect.metal" })
        // Under the source group, and in the resources phase too, Xcode would
        // compile it into a library; the framework reads a shader's source at
        // run time, and a copy-files phase only copies.
        #expect(spec.contains("excludes:\n          - \"effect.metal\""))
        #expect(spec.contains("- path: \"Sources/Rings/effect.metal\"\n        buildPhase:\n          copyFiles:\n            destination: resources"))
        #expect(!spec.contains("effect.metal\"\n        buildPhase: resources"))
    }

    @Test("An asset folder rides whole, so its files land flat in the bundle")
    func aFolderRidesAsResources() throws {
        var wanted = request(named: "Rings")
        wanted.capabilities = [.images]
        let project = try ProjectGenerator.plan(wanted)
        let spec = try #require(project.files.first { $0.path == "project.yml" }).contents

        #expect(project.files.contains { $0.path == "Sources/Rings/Images/Images.md" })
        #expect(spec.contains("- \"Images\""))
        #expect(spec.contains("- path: \"Sources/Rings/Images\"\n        buildPhase: resources"))
        // Named before the group: named after it, the folder adds nothing.
        let folder = try #require(spec.range(of: "- path: \"Sources/Rings/Images\""))
        let group = try #require(spec.range(of: "- path: Sources/Rings\n"))
        #expect(folder.lowerBound < group.lowerBound)
    }

    @Test("Every library the sketch links is a product, an example's untried one included")
    func satellitesAreLinkedAsProducts() throws {
        var wanted = request(named: "Rings")
        wanted.capabilities = [.audio, .physics]
        wanted.example = ExampleSource.Example(
            path: "Sound/Pulse", directory: URL(fileURLWithPath: "/tmp/example"),
            modules: ["OllinAudio", "OllinNewThing"], resources: []
        )
        let spec = try #require(try ProjectGenerator.plan(wanted).files.first { $0.path == "project.yml" }).contents

        for product in ["Ollin", "OllinAudio", "OllinPhysics", "OllinNewThing"] {
            #expect(spec.contains("product: \(product)\n"), "\(product) is not linked")
        }
        // Once each, whichever list named it.
        #expect(spec.components(separatedBy: "product: OllinAudio\n").count == 2)
    }

    @Test("A capability that wraps a Mac service is refused with its reason")
    func deskCapabilitiesAreRefused() throws {
        for capability in [Capability.syphon, .screen, .virtualCamera, .record3D] {
            var wanted = request(named: "Rings")
            wanted.capabilities = [capability]
            #expect(throws: ProjectGeneratorError.staysOnTheDesk(capability, .iOSApp)) {
                _ = try ProjectGenerator.plan(wanted)
            }
        }
        // The message names the reason, so the refusal reads as a fact about
        // the platform rather than a failure of the build.
        let error = ProjectGeneratorError.staysOnTheDesk(.syphon, .iOSApp)
        #expect(error.description.contains("Syphon shares frames between Mac apps"))
        #expect(error.description.contains("bound for a device (iPhone and iPad app)"))

        // The ones that reach a phone still go through. The phone's sensors
        // are among them: in an app on a phone, the device is that phone's own.
        #expect(Capability.phone.staysOnTheDesk == nil)
        for capability in [Capability.audio, .vision, .physics, .midi, .osc, .bluetooth, .controller, .phone] {
            var wanted = request(named: "Rings")
            wanted.capabilities = [capability]
            #expect(throws: Never.self) { _ = try ProjectGenerator.plan(wanted) }
        }
    }

    @Test("An example that imports a Mac-only library is refused the same way")
    func deskExamplesAreRefused() throws {
        var wanted = request(named: "Rings")
        wanted.example = ExampleSource.Example(
            path: "Integration/SyphonOut", directory: URL(fileURLWithPath: "/tmp/example"),
            modules: ["OllinSyphon"], resources: []
        )
        #expect(throws: ProjectGeneratorError.staysOnTheDesk(.syphon, .iOSApp)) {
            _ = try ProjectGenerator.plan(wanted)
        }
    }

    // MARK: - The property list

    @Test("The name tag fills the screen, allows the phone's orientations, and asks for Metal")
    func thePlistDescribesAPhoneApp() throws {
        let project = try plan(named: "Rings")
        let plist = try #require(project.files.first { $0.path == "Info.plist" }).contents

        #expect(plist.contains("<key>CFBundleDisplayName</key>\n\t<string>Rings</string>"))
        #expect(plist.contains("<key>UIRequiresFullScreen</key>\n\t<true/>"))
        #expect(plist.contains("UIInterfaceOrientationLandscapeLeft"))
        #expect(plist.contains("<key>UIRequiredDeviceCapabilities</key>"))
        #expect(plist.contains("<string>metal</string>"))
        #expect(!plist.contains("NSCameraUsageDescription"))
        #expect(!plist.contains("NSMicrophoneUsageDescription"))

        // Every piece can keep what it shows: Photos is asked with the
        // add-only line, and the app's own files, where a capture Photos
        // refused is kept, are shown in the Files app. Read back as a
        // property list, so a line in the wrong place fails here.
        let parsed = try PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil)
        let keys = try #require(parsed as? [String: Any])
        #expect(keys["NSPhotoLibraryAddUsageDescription"] as? String
                == "Rings saves the videos and pictures you take of it to Photos.")
        #expect(keys["NSPhotoLibraryUsageDescription"] == nil)
        #expect(keys["UIFileSharingEnabled"] as? Bool == true)
        #expect(keys["LSSupportsOpeningDocumentsInPlace"] as? Bool == true)
    }

    @Test("Camera, microphone, and Bluetooth usage lines ride the wired capabilities")
    func usageLinesRideTheCapabilities() throws {
        var wanted = request(named: "Rings")
        wanted.capabilities = [.vision, .audio, .bluetooth]
        let plist = try #require(try ProjectGenerator.plan(wanted).files.first { $0.path == "Info.plist" }).contents

        #expect(plist.contains("NSCameraUsageDescription"))
        #expect(plist.contains("NSMicrophoneUsageDescription"))
        #expect(plist.contains("NSBluetoothAlwaysUsageDescription"))

        // The phone's own sensors open the camera, so the phone library asks
        // too, once, whether it is wired alone or beside the vision library.
        for wired in [[Capability.phone], [.phone, .vision]] {
            var onThePhone = request(named: "Rings")
            onThePhone.capabilities = wired
            let asked = try #require(try ProjectGenerator.plan(onThePhone).files.first { $0.path == "Info.plist" })
                .contents
            #expect(asked.components(separatedBy: "<key>NSCameraUsageDescription</key>").count == 2)
            #expect(!asked.contains("NSMicrophoneUsageDescription"))
        }
    }

    /// An example that plays a recording of the phone's stream keeps it as the
    /// folder it is. A folder of pictures is listed so its files land flat in
    /// the app, where a lookup by name finds them; a recording is opened by
    /// its own name and holds three files that mean nothing apart.
    @Test("A recording beside an example goes in as a folder, and its camera line with it")
    func aRecordingBesideAnExampleGoesInWhole() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-ios-recording-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recording = folder.appendingPathComponent("Room.ollinrecording", isDirectory: true)
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        for name in ["camera.mov", "stream.bin", "recording.json"] {
            try Data("x".utf8).write(to: recording.appendingPathComponent(name))
        }
        try "import Ollin\nimport OllinPhone\n@main\nfinal class Viewfinder: Sketch {}\n"
            .write(to: folder.appendingPathComponent("Sketch.swift"), atomically: true, encoding: .utf8)

        var wanted = request(named: "Viewfinder")
        wanted.example = ExampleSource.Example(
            path: "3D/Phone/PhoneViewfinder", directory: folder,
            modules: ["OllinPhone"], resources: ["Room.ollinrecording"]
        )
        let project = try ProjectGenerator.plan(wanted)
        let spec = try #require(project.files.first { $0.path == "project.yml" }).contents
        #expect(spec.contains("Room.ollinrecording\"\n        type: folder\n        buildPhase: resources\n"))
        #expect(spec.contains("product: OllinPhone"))
        let plist = try #require(project.files.first { $0.path == "Info.plist" }).contents
        #expect(plist.contains("NSCameraUsageDescription"))
    }

    // MARK: - What it says

    @Test("The next steps say how to write the project and where the team goes")
    func theNextStepsAreTheWholeLoop() throws {
        let project = try plan(named: "Rings")
        let steps = project.nextSteps.joined(separator: "\n")

        #expect(steps.contains("xcodegen generate"))
        #expect(steps.contains("Rings.xcodeproj"))
        #expect(steps.contains("Signing & Capabilities"))
        #expect(steps.contains("ollin phone"))
        #expect(project.runCommand.contains("xcodegen generate && open Rings.xcodeproj"))

        var wanted = request(named: "Rings")
        wanted.team = "ZYX987WVU6"
        let withTeam = try ProjectGenerator.plan(wanted).nextSteps.joined(separator: "\n")
        #expect(!withTeam.contains("Signing & Capabilities"))
    }

    @Test("The README says what the simulator cannot do and what to change before handing it out")
    func theReadmeCarriesTheTwoWarnings() throws {
        let project = try plan(named: "Rings")
        let readme = try #require(project.files.first { $0.path == "README.md" }).contents

        #expect(readme.contains("simulator"))
        #expect(readme.contains("PRODUCT_BUNDLE_IDENTIFIER"))
        #expect(readme.contains("ollin phone Sources/Rings/Sketch.swift"))
        #expect(readme.contains("copyFiles"))
    }

    @Test("Every template fits the phone")
    func everyTemplateFits() {
        for template in ProjectTemplate.all {
            #expect(template.fits(.iOSApp), "\(template.id) does not fit the phone")
        }
    }

    // MARK: - Helpers

    private func request(named name: String) -> ProjectRequest {
        ProjectRequest(
            name: name,
            kind: .iOSApp,
            template: .blank,
            destination: URL(fileURLWithPath: "/tmp/ollin-generated"),
            framework: .localPath(URL(fileURLWithPath: "/tmp/ollin-framework"))
        )
    }

    private func plan(named name: String) throws -> GeneratedProject {
        try ProjectGenerator.plan(request(named: name))
    }
}
