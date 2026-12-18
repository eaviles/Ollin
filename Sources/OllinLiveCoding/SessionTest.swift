import Foundation
import Ollin
import OllinRuntime

/// `swift run OllinLiveCoding --sessiontest`: headless checks of the shared
/// `SketchSession` semantics both live hosts depend on (no window; the swaps
/// exercised here stop at the first mount, which is exactly where the
/// param-carry and supersede logic live). The session runs two-speed, the
/// performance host's default, so every invariant below holds across the
/// plain build landing first and the optimized one replacing it:
///
/// - A two-speed evaluation lands the plain build first, says the optimized
///   one is on its way, and then replaces it with the optimized build.
/// - A recorded (user-dragged) param value is re-applied to the next
///   evaluation's sketch, while an *untouched* param takes the buffer's edited
///   default.
/// - A navigated variation seed carries the same way, so an edit doesn't
///   reshuffle the composition the user was working on.
/// - Two back-to-back evaluations resolve to the newer one (supersede), never
///   the stale one, and an evaluation made while the older one's optimized
///   build is still compiling refuses that build too.
/// - A buffer that fails to compile fails the evaluation once, with nothing
///   optimizing behind it and the sketch on stage untouched.
/// - First-mount bookkeeping: `reloadCount` stays 0 and `lastBuildSeconds`
///   stays nil until a runner exists to reload into.
/// - A framework rebuilt after the host started refuses the evaluation with
///   one sentence, and the sketch on stage keeps drawing.
enum SessionTest {
    @MainActor
    static func run() -> Never {
        Task { @MainActor in
            await check()
        }
        RunLoop.main.run()   // pumped until a check calls exit()
        exit(1)
    }

    @MainActor
    private static func check() async {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("OllinLiveCoding-sessiontest")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let loader = SketchLoader(
            sketchPath: (dir as NSString).appendingPathComponent("Sketch.swift"))

        // The title says which compile the instance came from: "plain" or
        // "optimized". It is no parameter on purpose, since the optimized
        // build takes every parameter as the plain one on stage holds it, and
        // a parameter that said which build it was would be carried over.
        func source(radiusDefault: Double, speedDefault: Double) -> String {
            """
            import Ollin
            final class SessionSketch: Sketch {
                @Param(10...400) var radius = \(radiusDefault)
                @Param(0...9) var speed = \(speedDefault)
                override var title: String { _isDebugAssertConfiguration() ? "plain" : "optimized" }
                override func draw() { background(.white) }
            }
            """
        }

        let session = SketchSession(keepClock: true, landsPlainBuildFirst: true)

        print("OllinLiveCoding sessiontest: first evaluation, in two speeds …")
        // The host hears about the first landing through `onSuccess`, once,
        // which is where the plain build is caught: on a sketch this small
        // the optimized one lands a few tens of milliseconds behind it.
        var landings = 0
        var plain: Sketch?
        var optimizingAtLanding = false
        var statusAtLanding = InspectorStatus.watching
        guard session.isSettled, session.status == .watching else {
            fail("a session nothing was asked of reads \(session.phase), \(session.status)")
        }
        session.evaluate(loader, input: .source(source(radiusDefault: 100, speedDefault: 1))) { sketch in
            landings += 1
            plain = sketch
            optimizingAtLanding = session.isOptimizing
            statusAtLanding = session.status
        }
        guard session.phase == .compiling, !session.isSettled, session.status == .compiling else {
            fail("an evaluation just asked for reads \(session.phase), \(session.status)")
        }
        await settle(session)
        guard case .idle = session.phase, let plain else {
            fail("first evaluation didn't land: \(session.phase)")
        }
        guard landings == 1, optimizingAtLanding, statusAtLanding == .optimizing, build(of: plain) == 1 else {
            fail("the first build to land was not the plain one, told once, with the optimized one behind it "
                + "(landings \(landings), optimizing \(optimizingAtLanding), status \(statusAtLanding), "
                + "build \(build(of: plain)))")
        }
        guard session.status == .watching, session.optimizedBuildFailure == nil else {
            fail("the optimized build landed but the session reads \(session.status)")
        }
        guard let optimized = session.sketch, optimized !== plain, build(session) == 2 else {
            fail("the optimized build did not replace the plain one (build \(build(session)))")
        }
        guard session.reloadCount == 0, session.lastBuildSeconds == nil else {
            fail("first mount miscounted as a reload")
        }
        guard value(of: "radius", session) == 100, value(of: "speed", session) == 1 else {
            fail("first evaluation's params read wrong")
        }

        print("OllinLiveCoding sessiontest: param carry across an evaluation …")
        // The user dragged this parameter: the row writes it, then tells the
        // host. What is carried is what the stage holds when the swap comes.
        session.params.first { $0.name == "radius" }?.param.restore(.number(42))
        session.recordParam("radius", .number(42))
        session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 2)))
        await settle(session)
        guard value(of: "radius", session) == 42 else {
            fail("the dragged parameter snapped back to \(value(of: "radius", session) ?? .nan)")
        }
        guard value(of: "speed", session) == 2 else {
            fail("the untouched param kept a stale default instead of the edited one")
        }
        guard build(session) == 2 else {
            fail("the carry was read off the plain build, not the optimized one that replaced it")
        }

        print("OllinLiveCoding sessiontest: variation carry across an evaluation …")
        session.recordSeed(777)                      // the user navigated the seed space
        session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 2)))
        await settle(session)
        guard session.sketch?.variation == 777 else {
            fail("the navigated variation reshuffled to \(session.sketch?.variation ?? -1)")
        }

        print("OllinLiveCoding sessiontest: supersede (two evaluations back to back) …")
        session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 5)))
        session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 7)))
        await settle(session)
        // Grace for the superseded compiles to finish and be refused.
        try? await Task.sleep(for: .seconds(4))
        guard value(of: "speed", session) == 7, build(session) == 2, !session.isOptimizing else {
            fail("a superseded evaluation landed last (speed = \(value(of: "speed", session) ?? .nan), "
                + "build = \(build(session)))")
        }

        print("OllinLiveCoding sessiontest: supersede against the optimized build of the older one …")
        // The older evaluation's plain build is on stage and its optimized
        // build still on its way when the newer one starts (from the older
        // one's own landing hook, the one moment that is sure to be inside
        // that window): that build must never land, or the stage would fall
        // back to older code.
        var olderBuild = Double.nan
        var newerStartedWhileOptimizing = false
        session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 3))) { sketch in
            olderBuild = build(of: sketch)
            newerStartedWhileOptimizing = session.isOptimizing
            session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 8)))
        }
        await settle(session)
        try? await Task.sleep(for: .seconds(4))
        guard olderBuild == 1, newerStartedWhileOptimizing else {
            fail("the older evaluation's plain build did not land first (build \(olderBuild), optimizing \(newerStartedWhileOptimizing))")
        }
        guard value(of: "speed", session) == 8, build(session) == 2, !session.isOptimizing else {
            fail("the older evaluation's optimized build landed over the newer one (speed = \(value(of: "speed", session) ?? .nan), "
                + "build = \(build(session)))")
        }

        print("OllinLiveCoding sessiontest: a broken buffer fails once and leaves the stage alone …")
        let onStage = session.sketch
        session.evaluate(loader, input: .source("import Ollin\nfinal class SessionSketch: Sketch {\n    override func draw() { wat() }\n}\n"))
        await settle(session)
        guard case .failed = session.phase, !session.isOptimizing, session.sketch === onStage else {
            fail("the broken buffer did not fail cleanly (phase \(session.phase), optimizing \(session.isOptimizing))")
        }
        try? await Task.sleep(for: .seconds(3))   // its optimized compile fails too; refused, not reported twice
        guard case .failed = session.phase, session.sketch === onStage else {
            fail("the broken buffer's second compile changed the outcome")
        }
        session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 8)))
        await settle(session)
        guard case .idle = session.phase, build(session) == 2 else {
            fail("a good evaluation after the broken one did not land: \(session.phase)")
        }

        print("OllinLiveCoding sessiontest: the chip reads one mapping, by what stops the sketch …")
        guard session.status == .watching else {
            fail("a settled stage reads \(session.status), expected watching")
        }
        session.reportShaderError("Shader.metal:3: error: planted")
        guard session.status == .shaderError, session.errorMessage?.contains("planted") == true else {
            fail("a shader error reads \(session.status), \(session.errorMessage ?? "no message")")
        }
        session.evaluate(loader, input: .source("import Ollin\nfinal class SessionSketch: Sketch {\n    override func draw() { wat() }\n}\n"))
        guard session.status == .compiling else {
            fail("a compile under way reads \(session.status), expected compiling over the shader error")
        }
        await settle(session)
        guard session.status == .error, session.shaderError != nil else {
            fail("a failed compile reads \(session.status), and the shader error must stand behind it "
                + "(\(session.shaderError ?? "cleared"))")
        }
        session.evaluate(loader, input: .source(source(radiusDefault: 300, speedDefault: 8)))
        await settle(session)
        guard session.status == .shaderError else {
            fail("a good evaluation cleared the shader error, or reads \(session.status)")
        }
        session.reportShaderError(nil)
        guard session.status == .watching, session.errorMessage == nil else {
            fail("clearing the shader error reads \(session.status), \(session.errorMessage ?? "no message")")
        }

        print("OllinLiveCoding sessiontest: cue carry across an evaluation …")
        let cuesPath = (dir as NSString).appendingPathComponent("Sketch.cues.json")
        try? FileManager.default.removeItem(atPath: cuesPath)
        do { try session.adoptCueFile(cuesPath) } catch { fail("could not adopt the cue file: \(error)") }
        func setRadius(_ v: Double) {
            session.params.first { $0.name == "radius" }?.param.restore(.number(v))
        }
        setRadius(250)
        session.saveCue("wide")
        guard session.cues.map(\.name) == ["wide"], FileManager.default.fileExists(atPath: cuesPath) else {
            fail("saving a cue did not list it and file it")
        }
        setRadius(50)
        session.callCue(.named("wide"), over: 0)
        guard value(of: "radius", session) == 250 else { fail("calling the cue did not bring the radius back") }
        session.evaluate(loader, input: .source(source(radiusDefault: 100, speedDefault: 1)))
        await settle(session)
        guard session.cues.map(\.name) == ["wide"], session.sketch?.cueSheet.cues.count == 1 else {
            fail("the cue did not carry across the evaluation")
        }
        session.callCue(.number(0), over: 0)
        guard value(of: "radius", session) == 250 else { fail("the carried cue did not apply to the new sketch") }
        session.deleteCue("wide")
        guard session.cues.isEmpty, (try? CueSheet.load(from: cuesPath))?.cues.isEmpty == true else {
            fail("deleting the cue did not empty the list and the file")
        }

        print("OllinLiveCoding sessiontest: putting a parameter back …")
        // The last evaluation declared radius 100 and speed 1. Tune the radius,
        // put it back, and the run is untouched: same sketch, no reload, the
        // navigated variation still on it, and the name gone from the tuned set.
        session.recordParam("radius", .number(42))
        setRadius(42)
        guard session.tunedNames == ["radius"], session.tunedParams.map(\.name) == ["radius"] else {
            fail("the tuned set did not carry the turned parameter")
        }
        let tunedSketch = session.sketch
        let reloadsBefore = session.reloadCount
        session.resetParams(["radius"])
        guard value(of: "radius", session) == 100 else {
            fail("the reset did not put the declared value back (\(value(of: "radius", session) ?? .nan))")
        }
        guard session.tunedNames.isEmpty, session.tunedParams.isEmpty else {
            fail("the reset left the parameter in the tuned set")
        }
        guard session.sketch === tunedSketch, session.reloadCount == reloadsBefore,
              session.sketch?.variation == 777 else {
            fail("a reset moved the run")
        }
        // After a reset, a reload takes the file's edited value rather than the
        // old tuned one.
        session.evaluate(loader, input: .source(source(radiusDefault: 150, speedDefault: 1)))
        await settle(session)
        guard value(of: "radius", session) == 150 else {
            fail("after a reset the reload kept the old tuned value (\(value(of: "radius", session) ?? .nan))")
        }
        // Reset all puts every parameter back and empties the set.
        session.recordParam("radius", .number(33))
        setRadius(33)
        session.recordParam("speed", .number(4))
        session.params.first { $0.name == "speed" }?.param.restore(.number(4))
        session.resetParams()
        guard value(of: "radius", session) == 150, value(of: "speed", session) == 1,
              session.tunedNames.isEmpty else {
            fail("reset all did not put every parameter back")
        }

        print("OllinLiveCoding sessiontest: a save made before the optimized build lands …")
        // The plain build is on stage and the optimized build of the same
        // text still on its way when a parameter is turned and saved into the
        // code, and another is moved by something that is no hand (a fader).
        // The optimized build was compiled from the text before the save, and
        // it is the same sketch arriving again: it has to land with the saved
        // value as its own declared one, nothing marked, and the other
        // parameter where it stood.
        var savedOnThePlainBuild = false
        session.evaluate(loader, input: .source(source(radiusDefault: 150, speedDefault: 2))) { sketch in
            guard session.isOptimizing, build(of: sketch) == 1 else { return }
            session.params.first { $0.name == "speed" }?.param.restore(.number(6))
            session.recordParam("speed", .number(6))
            session.params.first { $0.name == "radius" }?.param.restore(.number(260))
            session.saved(session.tunedWrites)
            savedOnThePlainBuild = session.tunedNames.isEmpty
        }
        await settle(session)
        guard savedOnThePlainBuild, build(session) == 2 else {
            fail("the save was not made on the plain build with the optimized one behind it "
                + "(saved \(savedOnThePlainBuild), build \(build(session)))")
        }
        guard value(of: "speed", session) == 6 else {
            fail("the optimized build landed with speed \(value(of: "speed", session) ?? .nan), and the code says 6")
        }
        let speedSpelling = session.params.first { $0.name == "speed" }?.param as? any ParamSourceSpelling
        guard speedSpelling?.declaredStored == .number(6), session.tunedNames.isEmpty else {
            fail("the optimized build should declare the saved value with nothing marked "
                + "(declared \(String(describing: speedSpelling?.declaredStored)), marked \(session.tunedNames))")
        }
        guard value(of: "radius", session) == 260 else {
            fail("a value moved on the plain build was lost when the optimized one landed "
                + "(radius \(value(of: "radius", session) ?? .nan))")
        }
        // The rows the inspector holds are the optimized build's own, not
        // the plain build's left behind under a new title.
        let standing = session.currentSketch?.parameters() ?? []
        guard standing.count == session.params.count, zip(standing, session.params).allSatisfy({
            ObjectIdentifier($0.param) == ObjectIdentifier($1.param)
        }) else {
            fail("the session's parameters are not the ones of the sketch on stage")
        }
        // The same sketch arriving again arrives in the same variation. This
        // session has a navigated one, which would hide it, so a session
        // nobody has navigated is asked: its plain build rolls a variation,
        // and the optimized build behind it has to land in that one.
        let untouched = SketchSession(keepClock: true, landsPlainBuildFirst: true)
        var rolled: Int?
        untouched.evaluate(loader, input: .source(source(radiusDefault: 150, speedDefault: 2))) { sketch in
            if untouched.isOptimizing, build(of: sketch) == 1 { rolled = sketch.variation }
        }
        await settle(untouched)
        guard let rolled, build(untouched) == 2 else {
            fail("the plain build of the second session was not caught on stage")
        }
        guard untouched.currentSketch?.variation == rolled else {
            fail("the optimized build rolled a variation of its own "
                + "(\(untouched.currentSketch?.variation ?? -1), and the plain build had \(rolled))")
        }
        // A build started after the save reads the value from its own text,
        // and nothing is pressed on it: this text says 3.
        session.evaluate(loader, input: .source(source(radiusDefault: 150, speedDefault: 3)))
        await settle(session)
        guard value(of: "speed", session) == 3, value(of: "radius", session) == 150 else {
            fail("a build started after the save did not take its own text's values "
                + "(speed \(value(of: "speed", session) ?? .nan), radius \(value(of: "radius", session) ?? .nan))")
        }

        await checkSupersedeAcrossARunner(loader: loader)
        await checkRefusalAfterARebuild(loader: loader)

        print("OllinLiveCoding sessiontest passed: the two-speed landing, param carry, variation carry, "
            + "edited defaults, supersede against both builds, the clean failure, the cue carry, "
            + "putting a parameter back, a save made before the optimized build lands, supersede "
            + "across a run being carried, and the refusal after a framework rebuild all hold.")
        exit(0)
    }

    /// Supersede with a runner under it, against both kinds of evaluation: one
    /// that carries the run and one that starts it over.
    ///
    /// The three things this pins that nothing without a runner can:
    ///
    /// - A newer evaluation wins whether or not either asked to carry the run,
    ///   so the older one's optimized build never swaps stale code onto a stage
    ///   that is mid-piece.
    /// - Both swaps of a two-speed evaluation carry it, so the silent second
    ///   one does not quietly restart the piece a fraction of a second after
    ///   the first one did not.
    /// - An evaluation that does not ask to carry the run still starts it over,
    ///   which is what every swap did before this and what a declaration edit
    ///   still does.
    @MainActor
    private static func checkSupersedeAcrossARunner(loader: SketchLoader) async {
        print("OllinLiveCoding sessiontest: supersede across a run being carried …")
        guard let view = HeadlessStage.view(side: 256), let device = view.device else {
            fail("no Metal device")
        }
        let session = SketchSession(keepClock: true, landsPlainBuildFirst: true)
        session.evaluate(loader, input: .source(HeadlessStage.pilingProbe(mark: 8)))
        await settle(session)
        guard let mounted = session.sketch else { fail("the probe did not mount") }
        let sink = FrameSink()
        mounted.extend(sink)
        let runner = SketchRunner(sketch: mounted, view: view, device: device)
        session.attach(runner)
        for _ in 0..<5 where !HeadlessStage.step(runner, view, mounted) {
            fail("the runner never drew a frame")
        }
        guard HeadlessStage.saved("frames", of: mounted) == 5 else {
            fail("the probe drew \(HeadlessStage.saved("frames", of: mounted) ?? -1) frames, expected five")
        }

        // Two carrying evaluations back to back. The newer one must be the one
        // on stage when the dust settles, through both of its builds.
        session.evaluate(loader, input: .source(HeadlessStage.pilingProbe(mark: 10)), keepRun: true)
        session.evaluate(loader, input: .source(HeadlessStage.pilingProbe(mark: 14)), keepRun: true)
        await settle(session)
        try? await Task.sleep(for: .seconds(4))   // let the superseded compiles finish and be refused
        guard let onStage = session.currentSketch else { fail("nothing on stage after the supersede") }
        onStage.extend(sink)
        guard mark(of: onStage) == 14 else {
            fail("a superseded evaluation landed last (the bar is \(mark(of: onStage) ?? .nan) wide)")
        }
        guard build(of: onStage) == 2 else {
            fail("the optimized build did not replace the plain one (build \(build(of: onStage)))")
        }
        // The run carried through both swaps: the state kept counting and the
        // pile is still on the canvas.
        guard HeadlessStage.saved("frames", of: onStage) == 5 else {
            fail("the run did not carry through both swaps (frame "
                + "\(HeadlessStage.saved("frames", of: onStage) ?? -1), expected the fifth)")
        }
        guard let frame = HeadlessStage.grab(sink, runner, view, onStage) else {
            fail("no frame came back after the supersede")
        }
        let carriedBars = HeadlessStage.bars(of: frame)
        guard carriedBars == 6 else {
            fail("the carried run shows \(carriedBars) bars after the supersede, expected six")
        }

        // And the other kind: an evaluation that does not ask to carry the run
        // starts it over, runner and all.
        session.evaluate(loader, input: .source(HeadlessStage.pilingProbe(mark: 18)))
        await settle(session)
        guard let restarted = session.currentSketch else { fail("nothing on stage after the restart") }
        restarted.extend(sink)
        guard let restartedFrame = HeadlessStage.grab(sink, runner, view, restarted) else {
            fail("no frame came back from the restarted run")
        }
        guard HeadlessStage.bars(of: restartedFrame) == 1,
              HeadlessStage.saved("frames", of: restarted) == 1 else {
            fail("an evaluation that did not ask to carry the run did not start it over "
                + "(\(HeadlessStage.bars(of: restartedFrame)) bars, frame "
                + "\(HeadlessStage.saved("frames", of: restarted) ?? -1))")
        }

        // A reset under a track, with the run carried: the parameter goes back
        // at once, the frame and the clock stay where they were, and the track
        // wins its parameter again on the next frame.
        print("OllinLiveCoding sessiontest: a reset under a track, with the run carried …")
        session.recordParam("mark", .number(30))
        restarted.parameters().first { $0.name == "mark" }?.param.restore(.number(30))
        restarted.automation = Automation(tracks: [
            Automation.Track(name: "mark", keys: [Automation.Key(at: 0, .number(24))])])
        guard HeadlessStage.step(runner, view, restarted), mark(of: restarted) == 24 else {
            fail("the track did not set its parameter (\(mark(of: restarted) ?? .nan))")
        }
        let frameBefore = restarted.frameCount
        let timeBefore = restarted.time
        session.resetParams(["mark"])
        guard mark(of: restarted) == 18, session.tunedNames.isEmpty else {
            fail("the reset did not put the declared value back at once (\(mark(of: restarted) ?? .nan))")
        }
        guard restarted.frameCount == frameBefore, restarted.time == timeBefore,
              session.currentSketch === restarted else {
            fail("a reset moved the run")
        }
        guard HeadlessStage.step(runner, view, restarted), mark(of: restarted) == 24 else {
            fail("the track did not win its parameter back on the next frame (\(mark(of: restarted) ?? .nan))")
        }

        // The same reset with the clock held: no frame is on its way to show
        // the value going back, so the reset asks for one, and that frame
        // keeps the declared value rather than the track's.
        print("OllinLiveCoding sessiontest: a reset under a held clock …")
        runner.setClockPaused(true)
        runner.draw(in: view)
        session.recordParam("mark", .number(30))
        restarted.parameters().first { $0.name == "mark" }?.param.restore(.number(30))
        runner.draw(in: view)
        guard view.isPaused else {
            fail("the hold did not come back after the frame the hand edit asked for")
        }
        session.resetParams(["mark"])
        guard !view.isPaused else {
            fail("a reset under a held clock asked for no frame, so the picture would go on showing the old value")
        }
        runner.draw(in: view)
        guard mark(of: restarted) == 18 else {
            fail("the frame the reset asked for drew \(mark(of: restarted) ?? .nan), not the declared 18")
        }
        runner.setClockPaused(false)
    }

    /// A framework rebuilt under a running stage: the evaluation is refused
    /// with the sentence, the sketch on stage stays, and the stage goes on
    /// drawing. The rebuild is stood in for by a loader told this process
    /// started before the framework's module files were written, which reads
    /// every module the compile names as newer than the host. The module files
    /// themselves are never touched: a build product with a new timestamp
    /// sends the next build back through everything that depends on it.
    @MainActor
    private static func checkRefusalAfterARebuild(loader: SketchLoader) async {
        print("OllinLiveCoding sessiontest: a framework rebuilt under the stage refuses the evaluation …")
        guard let view = HeadlessStage.view(side: 256), let device = view.device else {
            fail("no Metal device")
        }
        let session = SketchSession(keepClock: true, landsPlainBuildFirst: true)
        session.evaluate(loader, input: .source(HeadlessStage.pilingProbe(mark: 8)))
        await settle(session)
        guard let mounted = session.sketch else { fail("the probe did not mount") }
        let runner = SketchRunner(sketch: mounted, view: view, device: device)
        session.attach(runner)
        for _ in 0..<3 where !HeadlessStage.step(runner, view, mounted) {
            fail("the runner never drew a frame")
        }

        var rebuilt = loader
        rebuilt.launchedAt = .distantPast
        var refusal: SketchLoader.LoadError?
        session.evaluate(rebuilt, input: .source(HeadlessStage.pilingProbe(mark: 20)),
                         onFailure: { refusal = $0 })
        await settle(session)
        guard case .frameworkRebuilt(let module, _)? = refusal, module.hasPrefix("Ollin"),
              case .failed(let sentence) = session.phase,
              sentence.contains("rebuilt since this window opened"), sentence.contains("relaunch") else {
            fail("the evaluation after a rebuild was not refused with the sentence "
                + "(refusal \(refusal.map { "\($0)" } ?? "none"), phase \(session.phase))")
        }
        guard session.currentSketch === mounted, mark(of: mounted) == 8 else {
            fail("the refused evaluation changed the sketch on stage")
        }
        for _ in 0..<3 where !HeadlessStage.step(runner, view, mounted) {
            fail("the stage stopped drawing after the refusal")
        }
        guard HeadlessStage.saved("frames", of: mounted) == 6 else {
            fail("the sketch on stage did not keep running through the refusal "
                + "(frame \(HeadlessStage.saved("frames", of: mounted) ?? -1), expected the sixth)")
        }

        // A host launched after the build (a loader whose process started
        // after the module files were written) loads the same text.
        session.evaluate(loader, input: .source(HeadlessStage.pilingProbe(mark: 20)))
        await settle(session)
        guard case .idle = session.phase, let relaunched = session.currentSketch,
              mark(of: relaunched) == 20 else {
            fail("the same text did not load once the framework predated the host: \(session.phase)")
        }
    }

    /// The bar width the sketch on stage was compiled with, which is what tells
    /// two evaluations of the same probe apart.
    @MainActor
    private static func mark(of sketch: Sketch) -> Double? {
        guard let handle = sketch.parameters().first(where: { $0.name == "mark" }),
              case .number(let v) = handle.param.stored else { return nil }
        return v
    }

    /// Wait for the in-flight evaluation to resolve, its optimized build
    /// included: the engine's own `isSettled`, the one meaning every test
    /// and host waits on.
    @MainActor
    private static func settle(_ session: SketchSession) async {
        await wait("the evaluation settling") { session.isSettled }
    }

    @MainActor
    private static func wait(_ what: String, until done: @MainActor () -> Bool) async {
        for _ in 0..<6000 {   // a compile is seconds; cap at a minute
            if done() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        fail("\(what) never happened")
    }

    /// The build level an instance says in its title: 1 plain, 2 optimized.
    @MainActor
    private static func build(of sketch: Sketch) -> Double {
        switch sketch.title {
        case "plain": 1
        case "optimized": 2
        default: .nan
        }
    }

    /// The build level of the sketch on stage.
    @MainActor
    private static func build(_ session: SketchSession) -> Double {
        session.currentSketch.map(build(of:)) ?? .nan
    }

    @MainActor
    private static func value(of name: String, _ session: SketchSession) -> Double? {
        guard let handle = session.params.first(where: { $0.name == name }),
              case .number(let v) = handle.param.stored else { return nil }
        return v
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("OllinLiveCoding sessiontest FAILED: \(message)\n".utf8))
        exit(1)
    }
}
