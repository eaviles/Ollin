import AppKit
import Observation
import UniformTypeIdentifiers
import Ollin
import OllinRuntime

/// The performance host's state: the shared `SketchSession` hot-swap engine
/// plus the document side (the file, the buffer's dirty state, autosave and
/// crash recovery) and the evaluate loop. Evaluation compiles the *editor
/// buffer* (never an implicit save; the `.swift` file on disk stays the
/// artifact, written only by ⌘S), with `keepClock` on by default so motion
/// phase carries across a swap mid-set.
@MainActor
@Observable
final class PerformanceSession {
    /// The shared hot-swap engine (compile scheduling, param carry across
    /// swaps, the two error channels).
    @ObservationIgnored let core = SketchSession(keepClock: true)
    @ObservationIgnored let editor = EditorController()
    /// The host's own performance surface on MIDI and OSC: evaluate, hide the
    /// code, the backdrop and size, record. A host preference, never the
    /// sketch's; see `PerformanceControls`.
    @ObservationIgnored private(set) lazy var controls = PerformanceControls(handlers: controlHandlers)

    /// The open document; `nil` is an untitled buffer.
    private(set) var fileURL: URL?
    /// How many documents this window has opened, a new buffer included. A
    /// surface that keeps something by a parameter's name (the inspector's
    /// undo steps) reads it to tell one document from the next, since two
    /// can carry the same file name.
    private(set) var documentCount = 0
    /// Where a file that could not be opened at launch is reported, in place
    /// of the alert a window shows; a headless gate listens here.
    @ObservationIgnored var onOpeningProblem: ((String) -> Void)?
    /// Whether the document on disk opened with a byte-order mark, which a
    /// save to the same file puts back.
    @ObservationIgnored private var openedWithByteOrderMark = false
    private(set) var isDirty = false
    /// Structured compiler errors for the strip + editor line tints, from the
    /// last failed evaluation. Empty while the buffer last compiled clean.
    private(set) var diagnostics: [CompileDiagnostic] = []
    /// Bumped per successful evaluation; drives the editor flash + toast.
    private(set) var evaluateCount = 0
    /// What the last evaluation did to the run: which block moved, or that the
    /// swap started the piece over. The toast reads it, so the performer can
    /// tell a continued run from a restarted one without watching for the
    /// canvas to clear.
    private(set) var lastChange: SourceRegions.SourceChange?
    /// The block the caret stood in when the last evaluation was sent, named
    /// for the toast (the editor lights the same one).
    private(set) var lastBlock: String?
    /// Stage geometry, updated per successful evaluation: the canvas aspect the
    /// letterbox preserves, or fill-the-window for `.resizable` sketches.
    private(set) var stageAspect: Double = 1
    private(set) var stageFillsWindow = false
    /// The canvas the stage shows, in the sketch's own points, which is what
    /// a shape's outline over the stage is measured in.
    private(set) var stageCanvas = CGSize(width: 1080, height: 1080)
    private(set) var title = "OllinLiveCoding"
    /// Recovered buffer text offered after a crash (`nil` when none pending).
    /// An offer stands until it is restored or discarded, or until another
    /// document is opened over it (a new buffer included), which withdraws
    /// it: it was made for the document that was open, and restoring it into
    /// another would pour one sketch's text into the other.
    private(set) var recoveryAvailable: String?
    /// Whether the stage is being recorded; the chip and the menu read this.
    private(set) var isRecording = false
    /// The just-finished recording's file name, briefly shown as a toast.
    private(set) var recordingSaved: String?
    /// The wait that takes the name down again.
    @ObservationIgnored private var recordingSavedClearing: Task<Void, Never>?

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var autosaveTimer: Timer?
    /// The sketch on stage as text, `nil` until this document has been
    /// evaluated: the text it was built from, and that text with the values a
    /// save has since written into it, which the sketch holds already. A
    /// shape's site names a line of the first; a save writes only into a
    /// declaration that reads as it does in the second; and an evaluation is
    /// read against the second, so values saved into the code are not an edit
    /// that starts the run over.
    @ObservationIgnored private var staged: StagedSource?
    /// What has happened to saves into the code since the evaluation on its
    /// way was sent: one made, one undone, one redone, in order. The build
    /// that lands was compiled from the buffer as it stood when it was sent,
    /// so the stage it becomes goes through the same steps to stand for the
    /// buffer as it is now.
    @ObservationIgnored private var savesSinceEvaluation: [SaveEvent] = []
    /// Bumped when a save into the code is undone or redone, which takes the
    /// sentence under the save button away: it describes a save that no
    /// longer stands as it says.
    private var saveRevision = 0
    /// Whether the next landing is the first of a document just opened.
    @ObservationIgnored private var awaitsFirstLanding = false
    /// The other files of the sketch's target as the stage was built from
    /// them (each path, then its text), empty for a sketch in no target. The
    /// buffer is one file of the compile; these are the rest, read from disk.
    @ObservationIgnored private var siblingsOnStage: String?
    /// Where the crash net lives; the real support folder unless a headless
    /// test hands over a scratch one.
    @ObservationIgnored private let supportDirectory: URL

    var displayName: String { fileURL?.lastPathComponent ?? "Untitled" }

    /// The folder line for the monitor card: the document's home, or a hint
    /// that the buffer hasn't been saved yet.
    var folderDisplay: String {
        guard let fileURL else { return "unsaved buffer" }
        return (fileURL.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
    }

    /// What the last evaluation did, in the few words the toast has room for:
    /// the block that ran when the run carried on, or that it started over.
    /// `nil` before anything has been evaluated against a text on stage.
    var evaluationSummary: String? {
        guard let lastChange else { return nil }
        switch lastChange {
        case .restarts: return "restarted"
        case .nothing: return lastBlock ?? "no change"
        case .bodies(let names):
            // The block the caret was in, when the edit actually touched it,
            // reads better than a list: it is the one the editor just lit.
            if let lastBlock, names.contains(lastBlock) { return lastBlock }
            return lastChange.shortDescription
        }
    }

    /// The engine's lifecycle on the shared status chip: the engine's own
    /// mapping (`SketchSession.status`), the one OllinLive reads too. An
    /// optimized build still on its way behind the plain one on stage keeps
    /// the chip up, muted, until it lands, and a plain build kept for good
    /// keeps it up for the rest of the set.
    var chipStatus: InspectorStatus { core.status }

    /// The path the loader compiles *as*: the document's, or a stand-in under
    /// the support folder for an untitled buffer (the loader needs a path for
    /// the class regex, the asset `Bundle`, and the diagnostic file name).
    private var effectivePath: String {
        fileURL?.path ?? supportDirectory.appendingPathComponent("Untitled.swift").path
    }

    /// How the buffer compiles; see `SketchLoader.Optimization`.
    @ObservationIgnored private let optimization: SketchLoader.Optimization

    /// `landsPlainBuildFirst` is the two-speed evaluation the host performs
    /// by default (`SketchSession.landsPlainBuildFirst`): a plain build on
    /// stage the moment it compiles, the optimized one behind it; the
    /// `--single-build` flag turns it off.
    init(fileURL: URL?, optimization: SketchLoader.Optimization = .speed,
         landsPlainBuildFirst: Bool = true,
         supportDirectory: URL = PerformanceSession.defaultSupportDirectory) {
        self.fileURL = fileURL
        self.optimization = optimization
        self.supportDirectory = supportDirectory
        core.landsPlainBuildFirst = landsPlainBuildFirst
    }

    /// Called once from the root view's `.task`: load the document (or the
    /// starter template), offer crash recovery if a newer autosave exists, and
    /// evaluate so the window opens with motion.
    func start() {
        guard !didStart else { return }
        didStart = true

        var text = SketchTemplate.source
        // The document this launch was asked for, kept apart from `fileURL`:
        // a file that cannot be read stops being the document's file below,
        // and is still the one a recovery belongs to.
        let launchedOn = fileURL?.path
        if let url = fileURL {
            if let fromDisk = try? SourceFile.read(url.path) {
                text = fromDisk.text
                openedWithByteOrderMark = fromDisk.hasByteOrderMark
            } else if FileManager.default.fileExists(atPath: url.path) {
                // A file that is there and cannot be read as text (one byte
                // that is not UTF-8 is enough) must not stay this document's
                // file: the buffer would hold the starter sketch under the
                // file's name, and the first Command-S would write the starter
                // over it. The buffer goes untitled, and the reason is said.
                fileURL = nil
                let message = "Couldn't read \(url.lastPathComponent) as UTF-8 text, so it was left alone "
                    + "and an untitled sketch was started in its place."
                FileHandle.standardError.write(Data("OllinLiveCoding: \(message)\n".utf8))
                if let onOpeningProblem {
                    onOpeningProblem(message)
                } else {
                    // After the window is up, since this runs as it opens.
                    Task { @MainActor [weak self] in self?.presentError(message) }
                }
            }
        }
        editor.setText(text)
        editor.onTextChange = { [weak self] in self?.markDirty() }
        // Completion compiles the buffer as the document, with the modules a
        // compile sees, so every framework name completes wherever the file
        // lives; the path follows an open or a save.
        editor.completion.request = { [weak self] in
            guard let self else { return nil }
            let path = self.effectivePath
            let loader = SketchLoader(sketchPath: path, optimization: self.optimization, scope: .target)
            return (path, loader.completionArguments(sourceFile: path))
        }
        refreshTitle()

        // Offer recovery only for *this* document: an untitled buffer's crash
        // net must not overwrite a file the next launch opened (a real early
        // miss: restoring replaced an opened sketch with old untitled work).
        if let recovered = try? String(contentsOf: recoveryFile, encoding: .utf8),
           recovered != text,
           recoveryOrigin() == launchedOn {
            recoveryAvailable = recovered
        }

        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isDirty else { return }
                self.autosave()
            }
        }

        evaluate()
        controls.start()
        editor.completion.warmUp()
    }

    /// What a control does when it reaches the host. The view settings live
    /// in the defaults the views already read, so a fader moving the backdrop
    /// moves the menu's picker with it.
    private var controlHandlers: PerformanceControls.Handlers {
        let defaults = UserDefaults.standard
        return PerformanceControls.Handlers(
            evaluate: { [weak self] fresh in self?.evaluate(fresh: fresh) },
            setCodeHidden: { wanted in
                let key = LiveCodingRootView.codeHiddenKey
                defaults.set(wanted ?? !defaults.bool(forKey: key), forKey: key)
            },
            setBackdrop: { defaults.set($0, forKey: LiveCodingRootView.backdropKey) },
            setCodeSize: { defaults.set($0.rounded(), forKey: LiveCodingRootView.fontSizeKey) },
            setRecording: { [weak self] wanted in
                guard let self else { return }
                if let wanted, wanted == self.isRecording { return }
                self.toggleRecording()
            },
            cue: { [weak self] request in
                self?.core.callCue(request, over: CuesCardView.fade())
            },
            cueOver: { [weak self] request, fade in
                self?.core.callCue(request, over: fade)
            }
        )
    }

    // MARK: - Evaluate

    /// Compile the buffer and hot-swap. `fresh` restarts the clock (⌘⇧↩);
    /// the default carries `time`/`frameCount` so motion doesn't jump.
    ///
    /// It also reads what the edit *was*, against the text the stage was built
    /// from: when nothing but method bodies moved, and nothing `setup()` runs
    /// was among them, the run underneath carries on through the swap instead
    /// of starting over, so a long exposure keeps its ink and a piece mid-set
    /// does not go back to its first frame. Anything else is the swap this host
    /// has always done. ⌘⇧↩ is the way to ask for that on purpose.
    func evaluate(fresh: Bool = false) {
        let text = editor.text()
        autosave(text)
        // The classification is made here, against the text on stage, because
        // this is the only place both texts exist. A first evaluation and a
        // deliberate fresh one have no run to carry.
        // Against the text the stage stands for: the one it was built from
        // with the values saved into the code since, which the sketch holds
        // already and which are therefore no change to it.
        var change: SourceRegions.SourceChange? = fresh
            ? nil : staged.map { SourceRegions.change(from: $0.equivalent, to: text) }
        // The reading of what changed covers the buffer only. A sketch in a
        // target compiles with the target's other files from disk and with
        // the targets it depends on, and an edit to any of those is a change
        // the reading never saw, so the run carries on only when they stand
        // as the stage was built from them. Recorded as the change itself, so
        // the toast says the run restarted.
        let siblings = siblingText()
        if let reading = change, reading.keepsTheRun, siblings != siblingsOnStage {
            change = .restarts("another file the sketch compiles with changed since the stage was built")
        }
        let keepRun = change?.keepsTheRun ?? false
        let block = editor.evaluatedRegion()?.name
        // This build is compiled from the buffer as it stands, so it holds
        // every save made so far; one made from here on it will not.
        savesSinceEvaluation.removeAll()
        let loader = SketchLoader(sketchPath: effectivePath, optimization: optimization, scope: .target)
        core.evaluate(loader, input: .source(text), keepClock: fresh ? false : nil,
                      keepRun: keepRun) { [weak self] sketch in
            guard let self else { return }
            // The stage is this text, with whatever was saved into the code
            // while it compiled: the session gave the build those values as
            // its own, and the buffer already reads them.
            var stage = StagedSource(built: text)
            for event in self.savesSinceEvaluation { self.apply(event, to: &stage) }
            self.staged = stage
            if self.awaitsFirstLanding {
                // The new document is on stage: anything the inspector wrote
                // down while the old sketch was still showing was about the
                // old sketch.
                self.awaitsFirstLanding = false
                self.documentCount += 1
            }
            self.siblingsOnStage = siblings
            self.lastChange = change
            self.lastBlock = block
            self.diagnostics = []
            self.editor.setDiagnostics([])
            self.evaluateCount += 1
            self.editor.flashEvaluate()
            // A `.metal` beside the sketch may have changed since the last
            // evaluation; there is no file watcher here, so refresh on ⌘↩.
            self.core.runner?.invalidateUserShaders()
            self.updateStage(for: sketch)
        } onFailure: { [weak self] error in
            guard let self else { return }
            if case .compileFailed(let log) = error {
                let file = (self.effectivePath as NSString).lastPathComponent
                self.diagnostics = CompileDiagnostic.parse(log).filter { $0.fileName == file }
            } else {
                self.diagnostics = []
            }
            self.editor.setDiagnostics(self.diagnostics.filter { $0.severity == .error })
        }
    }

    /// The other files the document compiles with, each path then its text,
    /// read as they stand: the rest of its target and the files of the
    /// targets it depends on. Empty for an untitled buffer or a file in no
    /// target.
    private func siblingText() -> String {
        guard let path = fileURL?.path else { return "" }
        return SketchLoader(sketchPath: path, scope: .target).companionSources().map { file in
            file + "\n" + ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "")
        }.joined(separator: "\n")
    }

    // MARK: - Recording

    /// Start or stop recording the performance (⌘⇧R). The recording stays with the
    /// runner across evaluations, so a swap mid-take never cuts the film; the
    /// file lands in `~/Movies/Ollin/` and its name is shown when it is done.
    func toggleRecording() {
        guard let sketch = core.currentSketch else { return }
        if sketch.isRecording {
            sketch.stopRecording { [weak self] kept in
                guard let self, case .file(let path)? = kept else { return }
                self.recordingSaved = (path as NSString).lastPathComponent
                // One wait at a time: a take saved while a name is still up
                // would otherwise have its own name cleared by the first wait.
                self.recordingSavedClearing?.cancel()
                self.recordingSavedClearing = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    self.recordingSaved = nil
                }
            }
            isRecording = false
        } else {
            sketch.startRecording()
            isRecording = sketch.isRecording
        }
    }

    private func updateStage(for sketch: Sketch) {
        stageCanvas = sketch.canvasSize.cgSize
        if case .resizable = sketch.windowMode {
            stageFillsWindow = true
            stageAspect = 1
        } else {
            stageFillsWindow = false
            let size = sketch.canvasSize
            stageAspect = size.height > 0 ? Double(size.width) / Double(size.height) : 1
        }
    }

    // MARK: - Document

    func newBuffer() {
        confirmDiscardIfNeeded {
            self.staged = nil          // another document: nothing to carry from
            self.core.forgetDocument() // and what was turned belongs to the old one
            self.savesSinceEvaluation.removeAll()
            self.documentCount += 1
            self.awaitsFirstLanding = true
            self.recoveryAvailable = nil   // and the offer was the old one's
            self.fileURL = nil
            self.openedWithByteOrderMark = false
            self.editor.setText(SketchTemplate.source)
            self.clearDirty()
            self.refreshTitle()
            self.evaluate(fresh: true)
        }
    }

    func openDocument() {
        confirmDiscardIfNeeded {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.swiftSource]
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            self.open(url)
        }
    }

    func open(_ url: URL) {
        guard let contents = try? SourceFile.read(url.path) else {
            presentError("Couldn't read \(url.lastPathComponent).")
            return
        }
        let text = contents.text
        openedWithByteOrderMark = contents.hasByteOrderMark
        staged = nil               // another document: nothing to carry from
        core.forgetDocument()      // and what was turned belongs to the old one
        savesSinceEvaluation.removeAll()
        documentCount += 1
        awaitsFirstLanding = true
        recoveryAvailable = nil    // and the offer was the old one's
        fileURL = url
        adoptCueFile(beside: url)
        editor.setText(text)
        clearDirty()
        refreshTitle()
        evaluate(fresh: true)
    }

    /// The cues live in `Sketch.cues.json` beside the open document, so a set
    /// rehearsed in the live host is on the stage too. An untitled buffer
    /// keeps its cues for the session only, until it is saved somewhere.
    private func adoptCueFile(beside url: URL) {
        let path = url.deletingPathExtension().appendingPathExtension("cues.json").path
        do {
            try core.adoptCueFile(path)
        } catch {
            presentError("Couldn't read the cues beside \(url.lastPathComponent): \(error)")
        }
    }

    func saveDocument() {
        guard let fileURL else {
            saveDocumentAs()
            return
        }
        write(to: fileURL)
    }

    // MARK: - Parameters back into the code

    /// The inspector's save action. Here it writes the *buffer*, not the file:
    /// the buffer is what the audience is reading and what ⌘↩ evaluates, and ⌘S
    /// stays the only thing that touches the disk.
    var saveAction: ParamSaveAction {
        ParamSaveAction(title: "Save parameters to the code", revision: saveRevision) { [weak self] in
            self?.saveParamsIntoBuffer()
        }
    }

    /// The inspector's reset action: the names turned in this run, for the
    /// marks, and the call that puts parameters back in place, with the run
    /// and its clock carried on.
    var resetAction: ParamResetAction {
        ParamResetAction(tuned: core.tunedNames) { [weak self] names in
            self?.core.resetParams(names)
        }
    }

    /// Put the parameters the performer turned into the `@Param` lines on screen, so
    /// the code the audience reads is the code that draws what they see. The
    /// running sketch is left alone: the values are already in it, and rewriting
    /// the text is not an evaluation. Its parameters take the saved values as
    /// their declared ones, so a reset goes where the code says, and the next
    /// evaluation reads the saved lines as the sketch's own.
    ///
    /// The whole of it is one step on the editor's undo list. Command-Z takes
    /// the text back and, with it, what the save did to the stage: a
    /// parameter that still holds the saved value holds one the code no
    /// longer says, and is turned again. That is tied to the step itself and
    /// never read off the text, since typing a new default through the old
    /// one (7, then 3, then 35) reads for a moment exactly as an undo would.
    private func saveParamsIntoBuffer() -> String {
        let values = core.tunedWrites
        guard !values.isEmpty else {
            return "No parameter has changed yet, so the code already says what the sketch draws."
        }
        guard let stage = staged else {
            // Opened, or started new, and not yet on stage: the parameters
            // showing are another document's.
            return "Nothing from this document is on stage yet. Evaluate it (Command-Return), then save."
        }
        let text = editor.text()
        let result = ParamWrite.writing(text, values: values, built: stage.equivalent)
        let written = values.filter { result.written.contains($0.name) }
        var refusedByTheEditor = false
        if result.text.utf8.elementsEqual(text.utf8) {
            // The code already says every value that could be written, so
            // there is no edit and nothing for Command-Z to take back: the
            // marks go, and the last thing on the undo list stays the last.
            core.saved(written)
        } else {
            editor.asOneUndoStep {
                editor.replaceBuffer(with: result.text)
                // The editor may turn an edit down, and then nothing was
                // saved: the values stay turned, and the stage's text stays.
                guard editor.text().utf8.elementsEqual(result.text.utf8) else {
                    refusedByTheEditor = true
                    return
                }
                // What was just written is what the stage holds: the text
                // the stage stands for takes the same values, so a second
                // save, a drag, and the next evaluation all read these lines
                // as known.
                let step = SaveStep(values: written, records: staged?.saved(written) ?? [])
                // The code carries them now, so the tuned set steps aside
                // and the running parameters declare them.
                core.saved(written)
                savesSinceEvaluation.append(.saved(step))
                editor.whenUndone { [weak self] in self?.takeBack(step) }
            }
        }
        if refusedByTheEditor {
            return "The editor would not take the change, so nothing was saved into the code."
        }
        // What landed is the summary's first line, and the reminder belongs
        // with it rather than after the last refusal.
        var lines = ParamWrite.summary(of: result, in: "the code")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if !result.written.isEmpty, fileURL != nil, !lines.isEmpty {
            lines[0] += " Press Command-S to keep them."
        }
        return lines.joined(separator: "\n")
    }

    /// One save into the code: the values it wrote, and each declaration it
    /// changed as it read before and after. An object, so the undo list's
    /// step is one thing however many times it goes back and forth.
    private final class SaveStep {
        let values: [ParamWrite.Value]
        let records: [StagedSource.Save]

        init(values: [ParamWrite.Value], records: [StagedSource.Save]) {
            self.values = values
            self.records = records
        }
    }

    /// What happened to a save into the code.
    private enum SaveEvent {
        case saved(SaveStep), takenBack(SaveStep), broughtBack(SaveStep)
    }

    /// The save's step was undone: the editor is putting its text back, and
    /// the stage follows, latest value first. The redo is its mirror.
    private func takeBack(_ step: SaveStep) {
        if var stage = staged {
            apply(.takenBack(step), to: &stage)
            staged = stage
        }
        savesSinceEvaluation.append(.takenBack(step))
        saveRevision += 1
        editor.whenUndone { [weak self] in self?.bringBack(step) }
    }

    private func bringBack(_ step: SaveStep) {
        if var stage = staged {
            apply(.broughtBack(step), to: &stage)
            staged = stage
        }
        savesSinceEvaluation.append(.broughtBack(step))
        saveRevision += 1
        editor.whenUndone { [weak self] in self?.takeBack(step) }
    }

    /// Carry one of those out on `stage` and on the sketch it stands for. The
    /// text decides: a declaration goes back, or comes forward, only where
    /// the stage's text reads as the save's own record of it says, and the
    /// running parameter follows only when its line did (a declaration
    /// somebody has retyped since, and evaluated, is nobody's to move). It is
    /// run when the step happens, on the stage as it is, and again on the
    /// stage a build becomes when the step happened while it compiled.
    private func apply(_ event: SaveEvent, to stage: inout StagedSource) {
        switch event {
        case .saved(let step):
            stage.saved(step.values)
        case .takenBack(let step):
            for record in step.records.reversed() where stage.takeBack(record) {
                core.unsaved(record.value)
            }
        case .broughtBack(let step):
            for record in step.records where stage.bringBack(record) {
                core.resaved(record.value)
            }
        }
    }

    func saveDocumentAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.swiftSource]
        panel.nameFieldStringValue = displayName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        fileURL = url
        write(to: url)
        refreshTitle()
    }

    private func write(to url: URL) {
        if fileURL == nil || core.cueFile == nil { adoptCueFile(beside: url) }
        do {
            // Through the same door a save from the inspector takes under
            // the live host: a symbolic link's own file is the one written,
            // its permissions and attributes stay, and a byte-order mark the
            // document opened with goes back on.
            let marked = url == fileURL && openedWithByteOrderMark
            try SourceFile.write(SourceFile.Contents(text: editor.text(), hasByteOrderMark: marked),
                                 to: url.path)
            clearDirty()
            clearRecovery()
        } catch {
            presentError("Couldn't save: \(error.localizedDescription)")
        }
    }

    /// Ask before discarding unsaved changes (new/open over a dirty buffer).
    private func confirmDiscardIfNeeded(_ proceed: @escaping @MainActor () -> Void) {
        guard isDirty else {
            proceed()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Discard unsaved changes?"
        alert.informativeText = "\(displayName) has changes that haven't been saved."
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { proceed() }
    }

    private func presentError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }

    private func markDirty() {
        isDirty = true
        window?.isDocumentEdited = true
    }

    private func clearDirty() {
        isDirty = false
        window?.isDocumentEdited = false
    }

    private func refreshTitle() {
        title = "OllinLiveCoding - \(displayName)"
        window?.representedURL = fileURL
    }

    // MARK: - Autosave & recovery

    /// The crash net: the live buffer, written on every evaluation and every
    /// 15 s while dirty, removed by a clean save. Restore is offered on the
    /// next launch when its content differs from what the launch loaded.
    ///
    /// While an offer stands and the buffer is clean, nothing is written: the
    /// file on disk already holds the buffer, so the write would only destroy
    /// the one copy of the recovered text before anyone answered the offer
    /// (the launch's own evaluation is the first write, so without this an
    /// offer left open survives only until the window closes). The first edit
    /// makes the buffer dirty, and the net protects it again.
    private func autosave(_ text: String? = nil) {
        if recoveryAvailable != nil, !isDirty { return }
        let content = text ?? editor.text()
        try? FileManager.default.createDirectory(
            at: supportDirectory, withIntermediateDirectories: true)
        try? content.write(to: recoveryFile, atomically: true, encoding: .utf8)
        // Which document the net belongs to ("" = untitled), so the next
        // launch offers it only to the same one.
        try? (fileURL?.path ?? "").write(to: recoveryOriginFile, atomically: true, encoding: .utf8)
    }

    /// The document the recovery buffer belonged to (`nil` path spelled "").
    private func recoveryOrigin() -> String? {
        guard let origin = try? String(contentsOf: recoveryOriginFile, encoding: .utf8) else {
            return nil
        }
        return origin.isEmpty ? nil : origin
    }

    func restoreRecovery() {
        guard let recovered = recoveryAvailable else { return }
        editor.setText(recovered)
        markDirty()
        recoveryAvailable = nil
        evaluate()
    }

    func discardRecovery() {
        recoveryAvailable = nil
        clearRecovery()
    }

    private func clearRecovery() {
        try? FileManager.default.removeItem(at: recoveryFile)
        try? FileManager.default.removeItem(at: recoveryOriginFile)
    }

    static var defaultSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OllinLiveCoding")
    }

    private var recoveryFile: URL {
        supportDirectory.appendingPathComponent("recovery.swift")
    }

    private var recoveryOriginFile: URL {
        supportDirectory.appendingPathComponent("recovery-origin.txt")
    }
}

// MARK: - Dragging a shape on the stage

/// The buffer is the source: a Command-drag on the stage rewrites the code
/// the room is reading and evaluates it, the way ⌘↩ would. ⌘S is still the
/// only thing that writes the file, and the editor's own undo takes a drag
/// back.
extension PerformanceSession: ShapeDragHost {
    var currentSketch: Sketch? { core.currentSketch }

    var sourceName: String { (effectivePath as NSString).lastPathComponent }

    /// The buffer, when it is the text the stage stands for: the text it was
    /// built from, with whatever has been saved into the code since. A
    /// shape's site names a line of the built text, so an edit is only honest
    /// against that: typing above the line would have moved the site, and a
    /// drag while the last one is still compiling would add to numbers the
    /// stage has not shown yet.
    func readSource() throws -> String {
        let text = editor.text()
        guard let staged, staged.stands(for: text) else {
            if core.phase == .compiling {
                throw ShapeDragRefusal(
                    "The stage is still being built from the last change. Drag again when it lands.")
            }
            if staged == nil {
                // Opened, or started new, and not yet on stage: the sketch
                // the stage shows was built from another document.
                throw ShapeDragRefusal(
                    "Nothing from this document is on stage yet. "
                    + "Evaluate it (Command-Return), then drag.")
            }
            throw ShapeDragRefusal(
                "The code has changed since the stage was built from it. "
                + "Evaluate it (Command-Return), then drag.")
        }
        return text
    }

    /// A place in the built text, where it stands in the buffer now: the
    /// same place until values have been saved into the code above it.
    func place(line: Int, column: Int) -> (line: Int, column: Int)? {
        staged?.place(line: line, column: column)
    }

    /// The edit goes into the buffer as an ordinary edit, so it marks the
    /// document and one undo step takes it back, and then the buffer is
    /// evaluated, which is what puts the shape where the drag left it.
    func writeSource(_ text: String) throws {
        editor.replaceBuffer(with: text)
        // Should the evaluation start the run over, it starts it in the
        // variation the shape was being placed in.
        core.carryVariationOnce()
        evaluate()
    }

    func recordParam(_ name: String, _ value: ParamStored) {
        core.recordParam(name, value)
    }
}
