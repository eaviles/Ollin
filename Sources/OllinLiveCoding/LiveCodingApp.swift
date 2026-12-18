import SwiftUI
import Ollin
import OllinRuntime

// OllinLiveCoding: the live-coding performance host.
//
//   swift run OllinLiveCoding [path/to/Sketch.swift]
//
// One window: the running sketch fills the stage and the code is drawn over it
// as translucent text. ⌘↩ recompiles the editor buffer and hot-swaps the
// sketch while the old one keeps drawing; the clock carries across the swap
// so motion never jumps mid-set (⌘⇧↩ evaluates fresh). Evaluation never
// saves; the .swift file stays the artifact, written only by ⌘S.
@main
struct LiveCodingApp: App {
    @NSApplicationDelegateAdaptor(LiveCodingAppDelegate.self) private var delegate
    @State private var session: PerformanceSession

    init() {
        // Stop AppKit from reading a sketch-path argument as a file-open
        // request, which suppresses the automatic initial window for a
        // bundleless host launched with an argument. Registered in `init` so
        // it lands before AppKit parses the arguments.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])

        setvbuf(stdout, nil, _IONBF, 0)   // unbuffered: status lines show immediately

        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--selftest") { SelfTest.run() }        // headless; exits
        if arguments.contains("--sessiontest") { SessionTest.run() }  // headless; exits
        if arguments.contains("--dragtest") { DragTest.run() }        // headless; exits
        if arguments.contains("--savetest") { SaveTest.run() }        // headless; exits
        if arguments.contains("--controltest") { ControlTest.run() }  // headless; exits

        // A path argument opens that sketch, and a package's folder the
        // sketch target in it (`--target` picks one of several); none starts
        // an untitled buffer from the template.
        var fileURL: URL?
        let named = SketchChoice.arguments(arguments)
        OllinApp.declareSketchArguments(SketchChoice.sketchArguments(arguments))
        if let pathArg = named.path {
            do {
                let choice = try SketchChoice.resolve(pathArg, target: named.target)
                if let note = choice.note { print("OllinLiveCoding: \(note)") }
                fileURL = URL(fileURLWithPath: choice.sketchPath)
            } catch {
                FileHandle.standardError.write(Data("OllinLiveCoding: \(error)\n".utf8))
                exit(2)
            }
        }

        // `--no-optimize` compiles the buffer plain (asserts fire, backtraces
        // keep every frame); the default is the release-speed compile, landed
        // in two speeds: a plain build the moment it compiles, the optimized
        // one behind it. `--single-build` waits for the optimized build alone,
        // for a sketch that accumulates state and should not start over twice.
        let session = PerformanceSession(
            fileURL: fileURL,
            optimization: arguments.contains("--no-optimize") ? .none : .speed,
            landsPlainBuildFirst: !arguments.contains("--single-build"))
        _session = State(initialValue: session)
        ActivePerformance.session = session
    }

    var body: some SwiftUI.Scene {
        // A `Window` (not `WindowGroup`): one performance, one window. Unlike
        // the sibling hosts there is no `.windowResizability(.contentSize)`;
        // the stage flexes with the window (and fullscreen), and the letterbox
        // keeps the canvas true.
        Window("OllinLiveCoding", id: "main") {
            LiveCodingRootView(session: session)
        }
        .defaultSize(width: OllinApp.defaultWindowSize.width,
                     height: OllinApp.defaultWindowSize.height)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            PerformanceFileCommands()
            SketchCommands()
            PerformanceViewCommands()
            OllinCameraCommands()
        }
    }
}

/// The one running session, reachable from menu `Commands` structs (which
/// can't be handed instance state). Weak: the `App`'s `@State` owns it.
@MainActor
enum ActivePerformance {
    static weak var session: PerformanceSession?
}

/// Activation + lifecycle for the bundleless `swift run` executable.
final class LiveCodingAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // A recording that outlives its process is an unreadable file; quit
        // waits the moment it takes to finish the movie.
        ActivePerformance.session?.core.currentSketch?.sessionRecorder?.stopAndWait()
    }
}

/// Sketch ▸ Evaluate (⌘↩) / Evaluate Fresh (⌘⇧↩), the instrument's action.
private struct SketchCommands: Commands {
    var body: some Commands {
        CommandMenu("Sketch") {
            Button("Evaluate") {
                ActivePerformance.session?.evaluate()
            }
            .keyboardShortcut(.return, modifiers: .command)

            Button("Evaluate Fresh") {
                ActivePerformance.session?.evaluate(fresh: true)
            }
            .keyboardShortcut(.return, modifiers: [.command, .shift])

            Divider()

            // Escape does the same in the editor; the menu carries the
            // discoverable spelling.
            Button("Complete Name") {
                ActivePerformance.session?.editor.toggleCompletion()
            }
            .keyboardShortcut(.escape, modifiers: .option)

            Divider()

            Button(ActivePerformance.session?.isRecording == true
                   ? "Stop Recording" : "Start Recording") {
                ActivePerformance.session?.toggleRecording()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
        }
    }
}

/// File ▸ New / Open… / Save / Save As…, replacing the defaults (there is no
/// document architecture behind this window; the session is it).
private struct PerformanceFileCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New") {
                ActivePerformance.session?.newBuffer()
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("Open…") {
                ActivePerformance.session?.openDocument()
            }
            .keyboardShortcut("o", modifiers: .command)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") {
                ActivePerformance.session?.saveDocument()
            }
            .keyboardShortcut("s", modifiers: .command)

            Button("Save As…") {
                ActivePerformance.session?.saveDocumentAs()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
        }
    }
}

/// View ▸ inspector / code visibility / code size / backdrop strength. ⌘0–⌘8
/// stay clear: they belong to the Camera menu.
private struct PerformanceViewCommands: Commands {
    @AppStorage(LiveCodingRootView.sidebarShownKey) private var sidebarShown = false
    @AppStorage(LiveCodingRootView.codeHiddenKey) private var codeHidden = false
    @AppStorage(LiveCodingRootView.fontSizeKey) private var fontSize = 15.0
    @AppStorage(LiveCodingRootView.backdropKey) private var backdrop = 0.55
    @AppStorage(LiveCodingRootView.completesAsYouTypeKey) private var completesAsYouType = true

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Toggle("Show Inspector", isOn: $sidebarShown)
                .keyboardShortcut("/", modifiers: .command)
            Toggle("Hide Code", isOn: $codeHidden)
                .keyboardShortcut("h", modifiers: [.control, .shift])
            Toggle("Complete as You Type", isOn: $completesAsYouType)
            Divider()
            Button("Bigger Code") { fontSize = min(fontSize + 1, 32) }
                .keyboardShortcut("=", modifiers: .command)
            Button("Smaller Code") { fontSize = max(fontSize - 1, 9) }
                .keyboardShortcut("-", modifiers: .command)
            Divider()
            Picker("Code Backdrop", selection: $backdrop) {
                Text("Subtle").tag(0.3)
                Text("Medium").tag(0.55)
                Text("Strong").tag(0.8)
            }
        }
    }
}
