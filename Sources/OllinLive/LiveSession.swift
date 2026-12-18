import Foundation
import Observation
import Ollin
import OllinRuntime

/// Host-owned state for the live session: it owns the watcher, reacts to file
/// changes, and drives hot-swaps through the shared `SketchSession` engine
/// (which carries the compile scheduling, param persistence, and error-channel
/// invariants for every live host).
///
/// The initial content is intentionally lightweight: the detail pane shows a
/// "Compiling…" placeholder, *not* a Metal view, until the first sketch
/// compiles. Mounting an `MTKView` at launch kept the window from coming to the
/// front (a plain SwiftUI launch, like the examples gallery, foregrounds fine).
/// The first compile (kicked off here, off the main actor) sets `sketch`, which
/// mounts the `SketchView`; later edits swap inside the existing runner via
/// `reload`. A compile error is surfaced (in the inspector, and the detail pane
/// before the first success) and the running sketch is left untouched; a typo
/// never closes the window.
@MainActor
@Observable
final class LiveSession {
    /// The path argument as the user typed it, shown in the inspector.
    let displayName: String

    /// The shared hot-swap engine: compile scheduling, param carry across
    /// reloads, and the two error channels. This session adds the file-watch
    /// trigger and the OllinLive presentation on top.
    @ObservationIgnored let core: SketchSession

    /// The parameter timeline behind the Timeline panel and the parameter rows'
    /// diamonds. Its edits land on the running sketch and are held by the
    /// engine, so the tracks survive every reload swap.
    @ObservationIgnored let timeline = TimelineModel()

    private(set) var title = "OllinLive"

    /// The sketch to host, from the engine. `nil` until the first compile
    /// lands; later reloads swap inside the runner, not through this.
    var sketch: Sketch? { core.sketch }
    var reloadCount: Int { core.reloadCount }
    /// Wall-clock seconds of the last successful hot reload (compile + load),
    /// shown in the "Reloaded" toast. `nil` until the first reload.
    var lastBuildSeconds: Double? { core.lastBuildSeconds }
    /// Live performance numbers of the running sketch, refreshed a few times a
    /// second by the runner. Shared with the on-canvas overlay (one source of
    /// truth), so the inspector and overlay never disagree.
    var stats: FrameStats { core.stats }
    /// The running sketch's `@Param` parameters, surfaced as sliders in the inspector.
    var params: [ParamHandle] { core.params }
    var cues: [Cue] { core.cues }
    var currentCue: String? { core.currentCue }
    func saveCue(_ name: String) { core.saveCue(name) }
    func deleteCue(_ name: String) { core.deleteCue(name) }
    func callCue(_ request: CueRequest, over seconds: Double) { core.callCue(request, over: seconds) }
    /// A user shader's compile error (`nil` when every shader compiles).
    /// Distinct from the engine's `phase`, which tracks the Swift hot-reload,
    /// so a shader error and a sketch-compile error don't clear each other.
    var shaderError: String? { core.shaderError }

    /// The error shown in the overlay: the Swift compile error first (the sketch
    /// isn't even running), otherwise a user-shader compile error.
    var errorMessage: String? { core.errorMessage }

    /// The engine's lifecycle on the shared inspector chip: the engine's own
    /// mapping (`SketchSession.status`), the one the performance host reads
    /// too, so a user-shader error, a `setup()` that threw, and the two-speed
    /// states read the same in both windows.
    var inspectorStatus: InspectorStatus { core.status }

    /// The source file's name (`Sketch.swift`) for the monitor card header.
    var fileName: String { (sketchPath as NSString).lastPathComponent }

    /// The watched file itself, which is also the file a dragged shape is
    /// written back into (see `ShapeDragHost` below).
    var sourcePath: String { sketchPath }

    /// The sketch running right now. Unlike `sketch`, which mounts the view,
    /// this follows every hot swap, so a host surface that acts on the live
    /// instance reads it fresh each time.
    var currentSketch: Sketch? { core.currentSketch }

    /// The source file's folder, home-abbreviated (`~/Live/Parameters`).
    var folder: String {
        ((sketchPath as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
    }

    @ObservationIgnored private let loader: SketchLoader
    @ObservationIgnored private let sketchPath: String
    /// The sketch on screen as text, `nil` until a compile lands: the text it
    /// was compiled from, and that text with the values this host's saves
    /// have written into it since. What a drag and a save are checked against
    /// before they rewrite anything.
    @ObservationIgnored private var staged: StagedSource?
    /// The stage's text with what a save wrote while a rebuild was already
    /// on its way, or the file had changed under the sketch: the declarations
    /// the sketch on screen is known to hold values for, though the reload
    /// that will say so has not landed. It is the stage's own text with those
    /// values written in and never the file's, since the file may hold a line
    /// somebody edited that no build has read, and a second save must not
    /// take that line for known. `nil` once the reload lands.
    @ObservationIgnored private var pendingStage: StagedSource?
    /// The file as this host's last save left it, when that save wrote
    /// nothing the sketch on screen does not already hold. The watcher's word
    /// of it is then an echo, and is not a reason to rebuild.
    @ObservationIgnored private var ownWrite: FileStamp?
    /// Whether the file a drag last read opened with a byte-order mark, which
    /// its write puts back.
    @ObservationIgnored private var readWithByteOrderMark = false
    /// The framework's shader source directory, watched for live shader reload,
    /// set only when running from the Ollin repo (where `Sources/Ollin/Renderer`
    /// exists). Its `Shader*.metal` segments are concatenated on each reload.
    @ObservationIgnored private let shaderDir: String?
    @ObservationIgnored private var watcher: FileWatcher?
    /// The folders the watcher covers for the sketch (the shader folder apart).
    @ObservationIgnored private var watchedFolders: [String] = []
    @ObservationIgnored private var didStart = false
    /// Whether this session has already said that a declared installation does
    /// not apply here; it is said once, on the first compile that carries one.
    @ObservationIgnored private var saidInstallationIsIgnored = false

    /// Asset extensions whose change re-runs `setup()` (where assets load).
    private static let assetExtensions = ["png", "jpg", "jpeg", "gif", "heic", "bmp", "tiff"]

    /// Whether `--record` asked for the run to be recorded from the first
    /// frame; consumed when the runner attaches.
    @ObservationIgnored private var recordOnLaunch: Bool

    /// Where `--record-take` asked the run's input-and-parameter take to be
    /// written, and the take `--replay` asked to play back. Both consumed when
    /// the runner attaches; a later reload ends either (an edited sketch is a
    /// different run, so the take is written out and the replay stops).
    @ObservationIgnored private var takeRecordOnLaunch: URL?
    @ObservationIgnored private var replayOnLaunch: Take?

    init(loader: SketchLoader, sketchPath: String, displayName: String, keepClock: Bool,
         recordOnLaunch: Bool = false, takeRecordOnLaunch: URL? = nil,
         replayOnLaunch: Take? = nil,
         automation: Automation? = nil, automationURL: URL? = nil) {
        self.loader = loader
        self.sketchPath = sketchPath
        self.displayName = displayName
        self.recordOnLaunch = recordOnLaunch
        self.takeRecordOnLaunch = takeRecordOnLaunch
        self.replayOnLaunch = replayOnLaunch
        self.core = SketchSession(keepClock: keepClock)

        let dir = (FileManager.default.currentDirectoryPath as NSString)
            .appendingPathComponent("Sources/Ollin/Renderer")
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue
        self.shaderDir = exists ? dir : nil

        // The launch automation (the flag's file, or the sketch's own sibling
        // `.automation.json`) is held by the engine so every swap re-installs it;
        // the panel's edits replace it through the same seam and write back
        // to the same file.
        core.automation = automation
        // The cues are held by the engine the same way, from the sketch's own sibling
        // `.cues.json`; one that does not exist yet is where the first save lands.
        let cuesPath = ((sketchPath as NSString).deletingPathExtension as NSString)
            .appendingPathExtension("cues.json") ?? sketchPath + ".cues.json"
        do {
            try core.adoptCueFile(cuesPath)
        } catch {
            print("OllinLive: could not read the cues at \(cuesPath): \(error)")
        }
        timeline.setFile(automationURL)
        timeline.automationChanged = { [weak self] automation in
            self?.core.automation = automation
        }
    }

    /// Called once from the root view's `.task`, after the window has appeared;
    /// starting the watcher and kicking off the initial compile here (rather than
    /// in `init`) keeps launch minimal so the window comes to the front cleanly.
    func start() {
        guard !didStart else { return }
        didStart = true
        startWatching([(sketchPath as NSString).deletingLastPathComponent])
        print("OllinLive: compiling \(displayName) …")
        compileAndApply()
        refreshWatch()
    }

    /// Watch every folder the loader compiles from. A sketch in a target has
    /// files above it and in folders beside it that compile with it, and the
    /// targets it depends on have folders of their own, so the watch covers
    /// the target's folder and theirs. Asked off the main thread, since it
    /// can read the manifest, and again after each evaluation, since an edit
    /// to `Package.swift` can add a target to the list.
    private func refreshWatch() {
        let loader = self.loader
        Task.detached { [weak self] in
            let folders = loader.watchFolders()
            await self?.watch(folders)
        }
    }

    private func watch(_ folders: [String]) {
        guard Set(folders) != Set(watchedFolders.map(SketchTarget.resolved)) else { return }
        watcher?.stop()
        startWatching(folders)
    }

    /// Called by the detail view once the renderer's `SketchRunner` exists (after
    /// the first successful compile makes `sketch` non-nil and the view mounts).
    /// `stats` is wired into the runner by the `SketchView` (it's passed in as
    /// the shared instance); the engine wires the user-shader error channel.
    func attach(_ runner: SketchRunner) {
        core.attach(runner)
        timeline.runner = runner
        // `--record` starts the take the moment the run is on screen. The
        // recording then stays with the runner across reloads, so saves mid-take
        // keep filming; closing the window finishes the file.
        if recordOnLaunch {
            recordOnLaunch = false
            core.currentSketch?.startRecording()
        }
        // The take flags apply once the first compile is on screen: replay
        // hands the run to the recording, and a take recording restarts the
        // run so its frame 0 is the take's frame 0.
        if let take = replayOnLaunch {
            replayOnLaunch = nil
            print("OllinLive: replaying \(take.frameCount) frames (space pauses, arrows step, Home/End jump)")
            runner.replay(take)
        } else if let url = takeRecordOnLaunch {
            takeRecordOnLaunch = nil
            runner.beginTake(writingTo: url)
        }
    }

    /// Start or stop recording the run (the Sketch ▸ Record menu, ⌘⇧R).
    func toggleRecording() {
        guard let sketch = core.currentSketch else { return }
        if sketch.isRecording {
            sketch.stopRecording()
        } else {
            sketch.startRecording()
        }
    }

    /// Record a parameter the user changed, so it survives the next reload.
    func recordParam(_ name: String, _ value: ParamStored) {
        core.recordParam(name, value)
    }

    /// Record a variation seed the user navigated to, so it survives the next
    /// reload the way tuned parameters do.
    func recordSeed(_ seed: Int) {
        core.recordSeed(seed)
    }

    /// The inspector's save action: put the parameters the user turned into the
    /// watched file. Built fresh on each read so the button always names the
    /// file this session watches.
    var saveAction: ParamSaveAction {
        ParamSaveAction(title: "Save parameters to \(fileName)") { [weak self] in
            self?.saveParams()
        }
    }

    /// The inspector's reset action: the names turned in this run, for the
    /// marks, and the call that puts parameters back. Read fresh on each
    /// render, so the marks follow the tuned set.
    var resetAction: ParamResetAction {
        ParamResetAction(tuned: core.tunedNames) { [weak self] names in
            self?.core.resetParams(names)
        }
    }

    /// Write the tuned parameter values into the `@Param` lines they came
    /// from, and say in one line what happened.
    ///
    /// The picture does not move when a save lands, because the piece does
    /// not start over: the sketch on screen already holds every value that
    /// was written, so there is nothing to rebuild. The file changes, the
    /// running parameters take the saved values as their declared ones (so a
    /// reset goes where the file says), and the watcher's word of the write
    /// is known for an echo. That holds when the file was the text the sketch
    /// stands for and nothing was on its way; a save made over a file that
    /// has changed since, or while a rebuild is in flight, is followed by the
    /// reload it always was.
    private func saveParams() -> String {
        let values = core.tunedWrites
        guard !values.isEmpty else {
            return "No parameter has changed yet, so \(fileName) already says what the sketch draws."
        }
        guard var contents = try? SourceFile.read(sketchPath) else {
            return "Could not read \(fileName)."
        }
        let text = contents.text
        // Against the text the sketch stands for, with whatever an earlier
        // save wrote while its reload is still on the way.
        let result = ParamWrite.writing(text, values: values,
                                        built: (pendingStage ?? staged)?.equivalent)
        let written = values.filter { result.written.contains($0.name) }
        if !result.text.utf8.elementsEqual(text.utf8) {
            // Nothing to rebuild when the file was the sketch's own text and
            // no build is on its way: what is written is what is running.
            let settled = core.phase == .idle && pendingStage == nil
                && staged?.stands(for: text) == true
            do {
                contents.text = result.text
                try SourceFile.write(contents, to: sketchPath)
            } catch {
                return "Could not write \(fileName): \(error.localizedDescription)."
            }
            if settled {
                staged?.saved(written)
                ownWrite = FileStamp(of: sketchPath)
            } else {
                var pending = pendingStage ?? staged
                pending?.saved(written)
                pendingStage = pending
            }
        }
        // The values stand in the file now: the running parameters declare
        // them, and the tuned set steps aside. Kept, it would keep winning,
        // and a later hand edit of one of those defaults would look ignored.
        core.saved(written)
        let summary = ParamWrite.summary(of: result, in: fileName)
        print("OllinLive: \(summary)")
        return summary
    }

    private func startWatching(_ folders: [String]) {
        let first = watcher == nil
        watchedFolders = folders
        var dirs = folders
        // A sketch opened through a symbolic link lives in another folder,
        // and that is where a save lands, so it is watched too.
        let home = (SourceFile.resolved(sketchPath) as NSString).deletingLastPathComponent
        if !dirs.map(SketchTarget.resolved).contains(home) { dirs.append(home) }
        if let shaderDir {                    // also watch the shader folder
            dirs.append(shaderDir)
        }
        watcher = FileWatcher(paths: dirs) { [weak self] changed in
            // Called on the watcher's background queue; hop to the main actor.
            Task { @MainActor in self?.handle(changed) }
        }
        watcher?.start()
        guard first else {
            // Said only when the sketch's own folder is not the whole of it.
            if folders.count > 1 {
                let names = folders.dropFirst().map { ($0 as NSString).lastPathComponent }
                print("OllinLive: also watching \(names.joined(separator: ", ")), which the sketch depends on.")
            }
            return
        }
        print("OllinLive: watching \(displayName); edit and save to hot-reload.")
        if shaderDir != nil { print("OllinLive: also live-reloading the framework shaders.") }
    }

    /// Dispatch a coalesced batch of changed paths by file type.
    private func handle(_ paths: [String]) {
        // A batch that is nothing but this host's own save of parameters
        // coming back is no reason to rebuild; whatever else it holds (a
        // shader or a picture saved in the same moment) is still acted on.
        if paths.contains(where: { $0.hasSuffix(".swift") }), !isEchoOfOwnSave(paths) {
            compileAndApply()
            return
        }
        let metal = paths.filter { $0.hasSuffix(".metal") }
        if !metal.isEmpty {
            // A framework segment (under the repo's shader dir) reloads the built-in
            // library; a `.metal` beside the sketch is a user shader, recompiled by
            // dropping its cache so the renderer re-reads the file.
            if let shaderDir, metal.contains(where: { $0.hasPrefix(shaderDir) }) {
                reloadShaders()
            }
            if metal.contains(where: { path in
                guard let shaderDir else { return true }   // no framework dir: it's a user shader
                return !path.hasPrefix(shaderDir)
            }) {
                reloadUserShaders()
            }
            return
        }
        if paths.contains(where: { Self.assetExtensions.contains(($0 as NSString).pathExtension.lowercased()) }) {
            core.runner?.rerunSetup()
            print("OllinLive: asset changed, re-running setup() ✓")
        }
    }

    /// Whether a batch of changed Swift files is nothing but this host's own
    /// save of parameters coming back from the watcher. The file is known by
    /// what the save left of it on disk (which file, how long, written when),
    /// so a save made again from an editor is a new write however alike its
    /// text, and rebuilds as it always did. Anything on its way, or any other
    /// file in the batch, rebuilds too.
    private func isEchoOfOwnSave(_ paths: [String]) -> Bool {
        guard let ownWrite, core.phase == .idle else { return false }
        let home = SourceFile.resolved(sketchPath)
        let sources = paths.filter { $0.hasSuffix(".swift") }
        guard sources.allSatisfy({ SourceFile.resolved($0) == home }) else { return false }
        return FileStamp(of: sketchPath) == ownWrite
    }

    /// A user's own `.metal` shader file changed: drop the compiled-shader cache so the
    /// renderer re-reads and recompiles it on the next frame. The error channel is
    /// left to that frame, which reports the shader's state whether or not it
    /// changed: a shader saved with the same mistake stays red, a fixed one clears.
    /// A host that clears the channel itself shows a clean stage over a shader
    /// still broken, since the runner alone knows what the next frame compiled.
    private func reloadUserShaders() {
        core.runner?.invalidateUserShaders()
        print("OllinLive: reloaded user shader ✓")
    }

    /// Evaluate the watched file through the shared engine; the OllinLive
    /// presentation (prints, the window title) is handled in the callbacks.
    private func compileAndApply() {
        // The text this compile reads, kept as the text on stage once it
        // lands. Read a moment before the compiler reads the file: a save that
        // falls between the two leaves this the older text, which refuses a
        // drag until the watcher's next compile settles it, the safe way round.
        let compiling = try? SourceFile.read(sketchPath).text
        ownWrite = nil
        core.evaluate(loader) { [weak self] newSketch in
            guard let self else { return }
            self.staged = compiling.map { StagedSource(built: $0) }
            self.pendingStage = nil
            if self.core.reloadCount > 0 {
                print("OllinLive: reloaded \(type(of: newSketch)) ✓")
            } else {
                print("OllinLive: running \(type(of: newSketch)).")
            }
            self.noteDeclaredInstallation(newSketch)
            // The live host names its window "OllinLive - <Sketch>" (the
            // sketch's own `title` is "Ollin - <Sketch>", which the
            // standalone/gallery windows keep).
            let sketchTitle = newSketch.title
            self.title = sketchTitle.hasPrefix("Ollin")
                ? "OllinLive" + sketchTitle.dropFirst("Ollin".count)
                : sketchTitle
            self.refreshWatch()
        } onFailure: { [weak self] error in
            FileHandle.standardError.write(
                Data("OllinLive: reload skipped (kept running): \(error)\n".utf8))
            self?.refreshWatch()
        }
    }

    /// Say, once a session, that a sketch which declares an installation is not
    /// getting one here. The declaration is read where the sketch owns its
    /// window, and this host owns it instead, so the piece runs in an ordinary
    /// live window and the reason is invisible. Said on the first successful
    /// compile rather than on every save, because a reload a second is not a
    /// place to put an explanation.
    private func noteDeclaredInstallation(_ sketch: Sketch) {
        guard !saidInstallationIsIgnored, sketch.installation.runsUnattended else { return }
        saidInstallationIsIgnored = true
        FileHandle.standardError.write(Data("""
            OllinLive: this sketch declares an installation, which is read where the sketch owns \
            its own window; this host owns the window, so the piece runs here as an ordinary live \
            sketch. Put it up with `ollin \(displayName) --installation` (see \
            Docs/Output/Installation.md).

            """.utf8))
    }

    private func reloadShaders() {
        guard let shaderDir else { return }
        do {
            try core.runner?.reloadShaderLibrary(fromDirectory: shaderDir)
            core.reportShaderError(nil)
            print("OllinLive: reloaded framework shaders ✓")
        } catch {
            // Surface the Metal compiler's diagnostics in the same overlay user
            // shaders use, instead of only the terminal.
            core.reportShaderError("\(error)")
            FileHandle.standardError.write(
                Data("OllinLive: shader reload skipped (kept running)\n\(error)\n".utf8))
        }
    }
}

// MARK: - Dragging a shape

/// The file is the source: a drag reads it as it stands and writes it back,
/// and the watcher reloads the sketch like any other save.
extension LiveSession: ShapeDragHost {
    var sourceName: String { fileName }

    /// The file, when it is the text the sketch on screen stands for: the
    /// text it was built from, with whatever this host's saves have written
    /// into it since. A shape's place is a line and a column of the built
    /// text, so an edit is only honest against that: a file saved since,
    /// whether it is still compiling or does not compile at all, has other
    /// things on those lines, and a drag would rewrite their numbers.
    func readSource() throws -> String {
        let contents = try SourceFile.read(sourcePath)
        guard let staged, staged.stands(for: contents.text) else {
            switch core.phase {
            case .compiling, .optimizing:
                throw ShapeDragRefusal(
                    "\(fileName) is being rebuilt from its last change. Drag again when it lands.")
            case .failed:
                throw ShapeDragRefusal(
                    "\(fileName) has changed since the sketch on screen was built from it, "
                    + "and it does not compile yet. Fix it, then drag.")
            case .idle:
                throw ShapeDragRefusal(
                    "\(fileName) has changed since the sketch on screen was built from it. "
                    + "Drag again once it has reloaded.")
            }
        }
        readWithByteOrderMark = contents.hasByteOrderMark
        return contents.text
    }

    /// A place in the built text, where it stands in the file now: the same
    /// place until a save has written values above it or beside it.
    func place(line: Int, column: Int) -> (line: Int, column: Int)? {
        staged?.place(line: line, column: column)
    }

    /// The edit is the host's own change to the picture, so the reload it
    /// causes keeps the variation the shape was being placed in.
    func writeSource(_ text: String) throws {
        try SourceFile.write(SourceFile.Contents(text: text, hasByteOrderMark: readWithByteOrderMark),
                             to: sourcePath)
        core.carryVariationOnce()
    }
}

/// What a file is on disk at one moment: which file, how long, and when it
/// was last written. Two reads that agree are the same write.
private struct FileStamp: Equatable {
    let file: UInt64
    let size: Int64
    let seconds: Int
    let nanoseconds: Int

    /// The file `path` leads to, links followed; `nil` when there is none.
    init?(of path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        file = UInt64(info.st_ino)
        size = Int64(info.st_size)
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}
