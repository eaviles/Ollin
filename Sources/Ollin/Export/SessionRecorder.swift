import AVFoundation
import os

/// Records a live run as it happens: the frames as they are rendered, the
/// sound as it is played, written straight into a movie file in real time.
/// It also keeps a single frame as a still.
///
/// The offline exporters re-render on a fixed clock, which is exactly wrong
/// for an improvised run: the input, the parameters, and the sound happen once, in
/// real time. This records that once. Start it and stop it from the sketch
/// (`startRecording()` / `stopRecording()`), from a host's record control, or
/// hold the recorder yourself and drive it directly. `saveFrame()` keeps the
/// next frame shown the same way.
///
/// It is a `SketchExtension`: while recording it asks for each rendered frame
/// (paying the off-screen grab only then) and stamps it with the wall clock,
/// so a slow frame simply lasts longer in the file instead of stretching time.
/// A writer that falls behind drops frames, and counts them, rather than
/// holding them, and the window never waits on it.
/// The movie takes the size of the first frame it is handed, which is the
/// canvas, or on a phone the screen's own pixels when the canvas follows the
/// screen. Sound is found the way the offline exporters find it, by looking at
/// what the sketch is holding, and each source's output is placed on the same
/// wall clock, so sound and picture stay together even when a device hiccups.
///
/// With no destination, a take or a still goes where the platform keeps such
/// things: on a Mac a folder under Movies or Pictures, and on a phone or a
/// tablet the photo library, so it is ready to share from the Photos app.
///
/// In the live hosts a recording survives an evaluation: the runner carries
/// the recorder across the swap and it picks up the new sketch's instruments.
/// The one thing it cannot survive is the canvas changing size mid-file; it
/// finishes the file cleanly and says so.
@MainActor
public final class SessionRecorder: SketchExtension {

    /// What the recording listens to.
    public enum Audio: Sendable {
        /// The sound the sketch itself plays. No permission needed.
        case sketch
        /// The room, through the default input device. Asks for microphone
        /// permission the first time.
        case microphone
        /// Both at once, mixed.
        case sketchAndMicrophone
        /// Picture only.
        case none
    }

    /// Where a take or a still was kept.
    public enum Destination: Equatable, Sendable {
        /// The photo library, where a phone or a tablet keeps its videos and
        /// pictures. Never the answer on a Mac.
        case photos
        /// A file, at this path.
        case file(String)
    }

    /// What the recording listens to. Settable between recordings.
    public var audio: Audio
    /// The codec frames are encoded with. Settable between recordings.
    public var codec: VideoCodec

    /// Where the recorder is in a take. One value, moved in one place each,
    /// so that a take started while the last file is still being finished is
    /// its own take and never mistaken for the one on its way out.
    enum Phase: Equatable, Sendable {
        /// Nothing is recording, and the last file, if any, is finished.
        case idle
        /// Frames are being written.
        case recording
        /// `stop()` was called and the file is being finished on the writer's
        /// queue; a new take may start meanwhile.
        case finishing
        /// The last take could not be finished; `lastError` says why.
        case failed
    }
    private(set) var phase: Phase = .idle

    /// Whether a recording is running right now.
    public var isRecording: Bool { phase == .recording }
    /// Why the last take or still did not go as asked, in a sentence worth
    /// drawing, or `nil`: a file that could not be finished, a picture that
    /// could not be made, Photos refused (the capture is then kept in the app's
    /// own files, and this says where), or a take that went without the room's
    /// sound. Cleared when one goes as asked.
    public private(set) var lastError: String?
    /// Where the current (or last) recording is being written. On a phone
    /// whose take goes to Photos, this is the file it is written to first.
    public private(set) var url: URL?
    /// Seconds since the recording started.
    public var elapsed: Double { isRecording ? hostNow() - (take?.startSeconds ?? 0) : 0 }
    /// The last take kept: the frames its file holds, and the frames it went
    /// without. Every frame the window handed over is in one or the other.
    private(set) var lastTakeFrames: (written: Int, dropped: Int)?

    public init(audio: Audio = .sketch, codec: VideoCodec = .h264) {
        self.audio = audio
        self.codec = codec
    }

    // MARK: Starting and stopping

    /// Starts recording. With no destination, the file lands in
    /// `~/Movies/Ollin/` on a Mac, named after the sketch and the moment, and
    /// in the photo library on a phone or a tablet once the take stops. A path
    /// that is not absolute is taken from the working directory on a Mac and
    /// from the app's own Documents folder on a phone, which the Files app
    /// shows under the app's name.
    ///
    /// The recorder has to know its sketch first: reach it through
    /// `startRecording()` on the sketch, or `extend(_:)` it and start after
    /// `setup()` has run.
    public func start(to path: String? = nil) {
        start(to: path.map(CaptureKeeping.resolved))
    }

    func start(to destination: URL?) {
        // A take may begin while the last one's file is still being finished:
        // each take holds its own writer, so the one finishing is left alone.
        guard phase != .recording else { return }
        guard !OllinApp.isRenderingHeadless else {
            refuse("a live recording needs the live window; use --export-video for an offline render")
            return
        }
        guard let sketch else {
            refuse("the recorder has no sketch yet; call startRecording() on the sketch, or extend(_:) it first")
            return
        }
        guard sketch.colorOutput != .extended else {
            refuse("a live recording writes standard or wide color; use --export-video for HDR")
            return
        }
        let target = destination.map { CaptureKeeping.Target(url: $0, home: .file) }
            ?? CaptureKeeping.defaultTarget(for: sketch, kind: .video)
        try? FileManager.default.createDirectory(at: target.url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // The movie itself is opened on the first frame, at that frame's size:
        // the size a frame is handed over at is the runner's to decide (the
        // canvas, or the screen's pixels when the canvas follows the screen),
        // and a movie sized from anything else ended on its first frame.
        let take = RecordingTake(target: target, startSeconds: hostNow(), codec: codec,
                                 output: sketch.colorOutput, withSound: audio != .none)
        self.url = target.url
        self.take = take
        self.rescanCountdown = 0
        phase = .recording
        if audio == .sketch || audio == .sketchAndMicrophone { rescanAudioSources(of: sketch) }
        if audio == .microphone || audio == .sketchAndMicrophone { startMicrophone() }
        catchStops()
        switch target.home {
        case .file: print("Ollin: recording to \(target.url.path)")
        case .photos: print("Ollin: recording, for Photos once it stops")
        }
    }

    /// Stops recording and finishes the file. The completion runs on the main
    /// thread once the take has been kept, with where it went (Photos, or the
    /// file's path), or `nil` when nothing could be kept; `lastError` then says
    /// why. With nothing recording, it runs at once with `nil`.
    public func stop(completion: (@MainActor (Destination?) -> Void)? = nil) {
        guard phase == .recording, let take else {
            completion?(nil)
            return
        }
        phase = .finishing
        endAudioCapture()
        let finishedAt = hostNow()
        guard let writer = take.writer else {
            // No frame ever arrived (a stopped sketch that drew none, a window
            // that never showed): there is no movie to finish.
            self.take = nil
            phase = .failed
            lastError = "the recording ended before a frame was drawn, so there was nothing to keep"
            print("Ollin: \(lastError!)")
            completion?(nil)
            return
        }
        writerQueue.async { [weak self] in
            writer.finish(at: finishedAt) { outcome in
                Task { @MainActor in
                    guard let self else { return }
                    self.finished(take, outcome, at: finishedAt, completion: completion)
                }
            }
        }
    }

    /// The file of `take` is closed. The report is the take's own; the
    /// recorder's state moves only when the take is still the current one,
    /// since a take started while this one was finishing has taken its place.
    /// A file meant for Photos is handed over from here.
    private func finished(_ take: RecordingTake, _ outcome: RecorderWriter.Outcome,
                          at finishedAt: Double, completion: (@MainActor (Destination?) -> Void)?) {
        let well = outcome.finished
        let failure = outcome.failure
        if well {
            // Dropped on the main thread with the writer behind, and on the
            // writer's queue with the encoder not ready: every frame the
            // window drew during the take is in the file or in this count.
            let dropped = take.droppedFrames + outcome.dropped
            lastTakeFrames = (outcome.written, dropped)
            var line = String(format: "Ollin: recorded %.1fs (%d frames", finishedAt - take.startSeconds,
                              outcome.written)
            line += dropped > 0 ? ", \(dropped) dropped)" : ")"
            print(line)
        } else {
            print("Ollin: the recording could not be finished" + (failure.map { ": \($0)" } ?? ""))
        }
        if self.take === take {
            self.take = nil
            phase = well ? .idle : .failed
        }
        guard well else {
            lastError = failure ?? "the recording could not be finished"
            completion?(nil)
            return
        }
        CaptureKeeping.keep(movie: take.target) { [weak self] kept, problem in
            let problems = take.problems + (problem.map { [$0] } ?? [])
            self?.lastError = problems.isEmpty ? nil : problems.joined(separator: "; ")
            if let kept { CaptureKeeping.announce(kept, what: "the recording") }
            completion?(kept)
        }
    }

    /// Stops and blocks until the file is finished, bounded. For the ways a
    /// process ends that cannot wait for a callback: quitting the app,
    /// Control-C in the terminal. A take meant for Photos is left where it was
    /// written, since the process is ending.
    public func stopAndWait() {
        guard phase == .recording, let take else { return }
        phase = .finishing
        endAudioCapture()
        self.take = nil
        phase = .idle
        guard let writer = take.writer else { return }
        let finishedAt = hostNow()
        let done = DispatchSemaphore(value: 0)
        writerQueue.async {
            writer.finish(at: finishedAt) { _ in done.signal() }
        }
        _ = done.wait(timeout: .now() + 10)
        print("Ollin: recording saved to \(take.target.url.path)")
    }

    // MARK: A still

    /// Keeps the next frame shown as a picture. With no destination it goes
    /// to `~/Pictures/Ollin/` on a Mac, named after the sketch and the moment,
    /// and to the photo library on a phone or a tablet. A path picks the
    /// format by its extension (`.png`, `.jpg`, `.heic`, or `.tiff`; a path
    /// with none is a PNG's, and any other is refused), and one that is not
    /// absolute is placed as `start(to:)` places a movie's. The completion
    /// runs on the main thread once the picture has been kept, with where it
    /// went, or `nil` when it could not be; then `lastError` says why.
    ///
    /// The frame is read through the same frame grab a recording uses, so a
    /// still costs one more pass on that frame and no second render, and it
    /// can be taken in the middle of a take. A sketch that has stopped looping
    /// draws one frame for it, as `redraw()` would. In an export there is no
    /// window, and the call keeps nothing.
    public func saveFrame(to path: String? = nil, completion: (@MainActor (Destination?) -> Void)? = nil) {
        guard !OllinApp.isRenderingHeadless else {
            refuse("saveFrame() keeps a frame of the live window; use --export for an offline render")
            completion?(nil)
            return
        }
        let destination = path.map { CaptureKeeping.picturePath(CaptureKeeping.resolved($0)) }
        if let destination, let reason = CaptureKeeping.unwritable(destination) {
            refuse(reason)
            completion?(nil)
            return
        }
        guard let sketch, sketch.host != nil else {
            refuse("there is no window yet; call saveFrame() once the sketch is running")
            completion?(nil)
            return
        }
        stills.append(PendingStill(destination: destination, completion: completion))
        sketch.redraw()
    }

    /// Keep `image` as each still asked for, off the main thread, then hand
    /// back where each went.
    private func keepStills(_ image: CGImage, for sketch: Sketch, _ pending: [PendingStill]) {
        for still in pending {
            let target = still.destination.map { CaptureKeeping.Target(url: $0, home: .file) }
                ?? CaptureKeeping.defaultTarget(for: sketch, kind: .picture)
            let completion = still.completion
            CaptureKeeping.keep(picture: image, as: target) { [weak self] kept, problem in
                self?.lastError = problem
                if let kept { CaptureKeeping.announce(kept, what: "the frame") }
                completion?(kept)
            }
        }
    }

    /// A take or a still that cannot begin: said in the console, and kept in
    /// `lastError` for a sketch or a control to show.
    private func refuse(_ reason: String) {
        lastError = reason
        print("Ollin: \(reason)")
    }

    // MARK: The extension hooks

    public func setup(_ sketch: Sketch) {
        self.sketch = sketch
        // Claim the sketch's recorder slot, so `isRecording` and the runner's
        // reload carry see this recorder however it was attached.
        if sketch.sessionRecorder == nil { sketch.sessionRecorder = self }
        // A recorder attached ahead of its first take has the encoder built
        // now, in the background, so that take opens as quickly as a later one.
        if !OllinApp.isRenderingHeadless { RecorderWriter.readyEncoder() }
        guard isRecording else { return }
        // A swapped-in sketch drawing at another size finishes the file at its
        // first frame (see `frameRendered`); its instruments join from here.
        if audio == .sketch || audio == .sketchAndMicrophone { rescanAudioSources(of: sketch) }
    }

    public var wantsRenderedFrame: Bool { isRecording || !stills.isEmpty }

    public func frameRendered(_ sketch: Sketch, image: CGImage) {
        if !stills.isEmpty {
            let pending = stills
            stills.removeAll()
            keepStills(image, for: sketch, pending)
        }
        guard isRecording, let take else { return }
        let seconds = hostNow() - take.startSeconds
        guard let writer = take.writer else {
            // The first frame sizes the movie and is its first frame. The
            // movie is opened on the writer's queue and never here: the first
            // encoder a process builds takes long enough (a fifth of a second
            // in the iOS simulator) to stop the window and leave a hole in the
            // take right after this frame. The frames after it wait their turn
            // on the queue while it opens.
            guard let writer = RecorderWriter(url: take.target.url, width: image.width, height: image.height,
                                              codec: take.codec, output: take.output,
                                              withSound: take.withSound, startSeconds: take.startSeconds) else {
                lastError = "a movie could not be opened at \(take.target.url.path)"
                print("Ollin: \(lastError!)")
                self.take = nil
                phase = .failed
                endAudioCapture()
                return
            }
            take.writer = writer
            _ = writer.admit()
            let sinks = take.sinks
            let grab = FrameGrab(image: image, seconds: seconds)
            let failed: @Sendable (String) -> Void = { [weak self] reason in
                Task { @MainActor in self?.writerFailed(take, reason) }
            }
            writerQueue.async { [writerQueue] in
                writer.begin(on: writerQueue, failed: failed)
                writer.sinks = sinks
                writer.append(grab)
                writer.release()
            }
            return
        }
        guard image.width == writer.width, image.height == writer.height else {
            print("Ollin: the canvas changed size, so the recording was finished")
            stop()
            return
        }
        // Instruments can be made mid-run, so look again now and then.
        rescanCountdown -= 1
        if rescanCountdown <= 0 {
            rescanCountdown = 60
            if audio == .sketch || audio == .sketchAndMicrophone { rescanAudioSources(of: sketch) }
        }
        // Real time cannot wait for the writer. A frame waits on its queue
        // only while the frames there fit in `waitingBudget`, since each holds
        // a copy of the whole picture; past that, the file goes without it.
        // The main thread never asks the encoder anything, so it never waits
        // on it.
        guard writer.admit() else {
            take.droppedFrames += 1
            return
        }
        let grab = FrameGrab(image: image, seconds: seconds)
        writerQueue.async {
            writer.append(grab)
            writer.release()
        }
    }

    /// The writer's queue could not open the movie. A take still recording
    /// ends here, with the reason; one already stopping hears it when it
    /// finishes.
    private func writerFailed(_ take: RecordingTake, _ reason: String) {
        guard self.take === take, phase == .recording else { return }
        lastError = reason
        self.take = nil
        phase = .failed
        endAudioCapture()
    }

    // MARK: Finding the sketch's sound

    /// Matches the recorder's lanes to the sound sources the sketch is holding
    /// right now: new sources get a lane, departed ones lose theirs.
    private func rescanAudioSources(of sketch: Sketch) {
        guard let take else { return }
        let found = sketch.captureAudioSources()
        let foundIDs = Set(found.map { ObjectIdentifier($0) })
        for (id, source, _) in lanes where !foundIDs.contains(id) {
            source.endAudioCapture()
        }
        lanes.removeAll { !foundIDs.contains($0.id) }
        let known = Set(lanes.map(\.id))
        for source in found where !known.contains(ObjectIdentifier(source)) {
            let sink = AudioCaptureSink(sampleRate: RecorderWriter.audioSampleRate,
                                        startHostSeconds: take.startSeconds)
            source.beginAudioCapture(into: sink)
            lanes.append((ObjectIdentifier(source), source, sink))
        }
        updateSinks()
    }

    /// Hands the take's lanes to its movie, or keeps them for the movie the
    /// first frame opens.
    private func updateSinks() {
        guard let take else { return }
        let sinks = lanes.map(\.sink) + (microphoneSink.map { [$0] } ?? [])
        take.sinks = sinks
        if let writer = take.writer { writerQueue.async { writer.sinks = sinks } }
    }

    private func endAudioCapture() {
        for (_, source, _) in lanes { source.endAudioCapture() }
        lanes.removeAll()
        stopMicrophone()
    }

    // MARK: The microphone

    private func startMicrophone() {
        #if !os(macOS)
        // A phone closes an app that asks for the microphone with no line in
        // its property list saying why, so that is checked before asking.
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            noteRoomSoundMissing("this app's Info.plist has no NSMicrophoneUsageDescription, so the microphone could not be asked")
            return
        }
        #endif
        // Touching the input device before permission is granted is what trips
        // the system, so it waits for the grant; until then the recording
        // simply carries no room sound.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startMicrophoneEngine()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    guard self.isRecording else { return }
                    if granted {
                        self.startMicrophoneEngine()
                    } else {
                        self.noteRoomSoundMissing("the microphone was not allowed")
                    }
                }
            }
        default:
            noteRoomSoundMissing("the microphone is not allowed for this app")
        }
    }

    /// A take that goes on without the room's sound says so, in the console
    /// and in `lastError` once it is kept.
    private func noteRoomSoundMissing(_ reason: String) {
        let sentence = "\(reason), so the recording carries no room sound"
        print("Ollin: \(sentence)")
        take?.problems.append(sentence)
    }

    private func startMicrophoneEngine() {
        guard microphoneEngine == nil, let take else { return }
        #if !os(macOS)
        // A phone's sound is shared out by a session, and the one an app starts
        // with plays and does not listen: its input has no channels until the
        // session says it records too. The sketch's own sound keeps playing
        // through the speaker rather than moving to the earpiece.
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord && session.category != .record {
            try? session.setCategory(.playAndRecord, mode: .default,
                                     options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
        }
        try? session.setActive(true)
        #endif
        let engine = AVAudioEngine()
        // An input with no channels (no microphone at all, or a session that
        // does not record) cannot carry a tap, and asking it to traps.
        let input = engine.inputNode.outputFormat(forBus: 0)
        guard input.channelCount > 0, input.sampleRate > 0 else {
            noteRoomSoundMissing("no microphone input is available")
            return
        }
        let sink = AudioCaptureSink(sampleRate: RecorderWriter.audioSampleRate,
                                    startHostSeconds: take.startSeconds)
        installCaptureTap(on: engine.inputNode, sink: sink)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            noteRoomSoundMissing("the microphone could not be started (\(error.localizedDescription))")
            return
        }
        microphoneEngine = engine
        microphoneSink = sink
        updateSinks()
    }

    private func stopMicrophone() {
        guard let engine = microphoneEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        microphoneEngine = nil
        microphoneSink = nil
    }

    // MARK: Ending with the process

    /// A recording stopped by Control-C or a kill must still be a playable
    /// file: an unfinished movie is an unreadable one. The default action dies
    /// before anything can be written down, so it is replaced once, kept for
    /// the life of the process, and finishes whatever is recording on the way
    /// out.
    private func catchStops() {
        guard SessionRecorder.signalSources.isEmpty else { return }
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.stopAndWait()
                    exit(number == SIGINT ? 130 : 143)
                }
            }
            source.resume()
            SessionRecorder.signalSources.append(source)
        }
    }

    // MARK: Plumbing

    private weak var sketch: Sketch?
    /// The take being recorded or finished, or `nil`.
    private var take: RecordingTake?
    /// The stills asked for and not yet handed a frame, in the order asked.
    private var stills: [PendingStill] = []
    private var rescanCountdown = 0
    private var lanes: [(id: ObjectIdentifier, source: CaptureAudioSource, sink: AudioCaptureSink)] = []
    private var microphoneEngine: AVAudioEngine?
    private var microphoneSink: AudioCaptureSink?
    /// The queue every file is written on. Internal so a test can hold it
    /// still and see what the main thread does while the writer is behind.
    let writerQueue = DispatchQueue(label: "ollin.session-recorder")
    private static var signalSources: [DispatchSourceSignal] = []
}

/// A still asked for: where it goes, if the sketch said, and who to tell.
private struct PendingStill {
    let destination: URL?
    let completion: (@MainActor (SessionRecorder.Destination?) -> Void)?
}

/// One take: its writer, where it goes, and when it began. Each take holds its
/// own, so the completion of a file being finished reads the take it belongs
/// to and never the recorder's current one. The writer is made on the first
/// frame (`writer` is `nil` until then) and its movie opened on the writer's
/// queue; the main actor reads only the writer's size and its count of waiting
/// frames, and everything else here only on the main actor.
private final class RecordingTake: @unchecked Sendable {
    let target: CaptureKeeping.Target
    let startSeconds: Double
    let codec: VideoCodec
    let output: ColorOutput
    let withSound: Bool
    var writer: RecorderWriter?
    /// The sound lanes, kept here until the movie is open to take them.
    var sinks: [AudioCaptureSink] = []
    var droppedFrames = 0
    /// What went wrong without stopping the take, said once it is kept.
    var problems: [String] = []

    init(target: CaptureKeeping.Target, startSeconds: Double, codec: VideoCodec,
         output: ColorOutput, withSound: Bool) {
        self.target = target
        self.startSeconds = startSeconds
        self.codec = codec
        self.output = output
        self.withSound = withSound
    }
}

/// The host clock in seconds, the one timeline sound and picture share.
private func hostNow() -> Double {
    AVAudioTime.seconds(forHostTime: mach_absolute_time())
}

/// A rendered frame on its way to the encoder. The image is immutable, so
/// carrying it across to the writer queue is safe; the annotation says so.
struct FrameGrab: @unchecked Sendable {
    let image: CGImage
    let seconds: Double
}

/// The microphone tap. A free function on purpose: the closure runs on the
/// audio thread, and one formed inside a main-actor method would carry an
/// executor assertion that traps the moment that thread invokes it.
private func installCaptureTap(on node: AVAudioNode, sink: AudioCaptureSink) {
    node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, time in
        sink.take(buffer, at: time)
    }
}

// MARK: - The writer

/// Everything that touches the file. Made on the main thread, where only its
/// size and its count of waiting frames are ever read; everything else is
/// confined to the recorder's writer queue, and the annotation states that
/// discipline rather than a free-for-all.
final class RecorderWriter: @unchecked Sendable {
    static let audioSampleRate = 48_000.0
    /// How far the sound mix stays behind the clock, so a buffer still in
    /// flight on some audio thread makes it into its slot before the slot is
    /// written down.
    static let mixDelay = 0.15
    /// The most memory the frames waiting on the writer's queue may hold
    /// together. Each holds a copy of the whole picture (12.6 MB on a phone's
    /// full screen, so ten of them), and a writer that falls behind further
    /// costs frames, counted as dropped, never memory. Three frames were too
    /// few: the queue's work on one frame ran 27 to 87 ms at the 90th
    /// percentile in the iOS simulator, and up to 135 ms (2026-12-04).
    static let waitingBudget = 128 << 20

    /// How a finished file came out.
    struct Outcome: Sendable {
        /// Whether the file was closed cleanly.
        let finished: Bool
        /// The frames it holds.
        let written: Int
        /// The frames that reached the writer's queue and found the encoder
        /// not ready for them.
        let dropped: Int
        /// Why it failed, if it did.
        let failure: String?
    }

    let url: URL
    let width: Int
    let height: Int
    let startSeconds: Double
    /// How many frames may wait on the writer's queue at once: as many as fit
    /// in `waitingBudget` at this movie's size, and never fewer than the
    /// renderer keeps in flight, so a burst handed over together still fits.
    let maxWaitingFrames: Int
    var sinks: [AudioCaptureSink] = []
    var failureReason: String?

    private let kind: AVFileType
    private let codec: VideoCodec
    private let output: ColorOutput
    private let withSound: Bool
    private var encoder: Encoder?
    private var audioFormat: CMAudioFormatDescription?
    private var audioCursor: Int64 = 0
    private var mixScratch: [Float] = []
    private var drainTimer: DispatchSourceTimer?
    private var framesWritten = 0
    private var framesDropped = 0
    private var started = false
    /// Frames handed to the writer's queue and not yet written or dropped
    /// there. Claimed on the main thread, given back on the queue.
    private let waiting = OSAllocatedUnfairLock(initialState: 0)

    /// Nothing is built here but the plan: the encoder is built by `begin`,
    /// on the writer's queue. The one refusal knowable now is a codec the
    /// container cannot hold.
    init?(url: URL, width: Int, height: Int, codec: VideoCodec, output: ColorOutput,
          withSound: Bool, startSeconds: Double) {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v":
            guard !codec.requiresQuickTime else {
                print("Ollin: \(codec.rawValue) needs a QuickTime container; use a .mov path")
                return nil
            }
            kind = .mp4
        default:
            kind = .mov
        }
        self.url = url
        self.width = width
        self.height = height
        // A wide frame arrives as half floats, eight bytes a pixel.
        let frameBytes = max(1, width * height * (output == .wide ? 8 : 4))
        maxWaitingFrames = max(MetalRenderer.maxFramesInFlight, RecorderWriter.waitingBudget / frameBytes)
        self.codec = codec
        self.output = output
        self.withSound = withSound
        self.startSeconds = startSeconds
    }

    /// Builds an encoder once, in the background, and lets it go, so the
    /// first take a process records opens as quickly as the next. The first
    /// build loads the system's encoders, which took a fifth of a second in
    /// the iOS simulator (198.7 ms, against 1.0 ms for a second take in the
    /// same launch, 2026-12-04), and a take that waits on it drops the frames
    /// it cannot hold meanwhile. Nothing is written: the encoder never starts.
    static func readyEncoder() {
        DispatchQueue.global(qos: .utility).async { _ = RecorderWriter.readied }
    }

    private static let readied: Bool = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-ready-\(UUID().uuidString).mov")
        return (try? Encoder(url: url, kind: .mov, width: 1080, height: 1080, codec: .h264,
                             output: .standard, withSound: true)) != nil
    }()

    /// Claims a place on the writer's queue for one frame, on the main
    /// thread: `false` when as many frames as may wait are already waiting.
    func admit() -> Bool {
        let limit = maxWaitingFrames
        return waiting.withLock { count in
            guard count < limit else { return false }
            count += 1
            return true
        }
    }

    /// Gives a frame's place back, on the writer's queue once it is written
    /// or dropped.
    func release() {
        waiting.withLock { $0 = max(0, $0 - 1) }
    }

    /// Whether the encoder would take a frame now. On the writer queue.
    var isReadyForFrame: Bool { encoder?.videoInput.isReadyForMoreMediaData ?? false }

    /// Builds the encoder and opens the session. First thing on the writer
    /// queue, which is also the queue everything after it runs on: the sound
    /// beat has to share the video appends' queue, or the two would race the
    /// writer. `failed` hears why, when the movie cannot be opened.
    func begin(on queue: DispatchQueue, failed: (@Sendable (String) -> Void)? = nil) {
        try? FileManager.default.removeItem(at: url)
        let encoder: Encoder
        do {
            encoder = try Encoder(url: url, kind: kind, width: width, height: height, codec: codec,
                                  output: output, withSound: withSound)
        } catch {
            let reason = "a movie could not be opened at \(url.path) (\(error.localizedDescription))"
            failureReason = reason
            print("Ollin: \(reason)")
            failed?(reason)
            return
        }
        guard encoder.writer.startWriting() else {
            let reason = encoder.writer.error?.localizedDescription ?? "the writer refused to start"
            failureReason = reason
            print("Ollin: the recording could not start: \(reason)")
            failed?("the recording could not start: \(reason)")
            return
        }
        self.encoder = encoder
        encoder.writer.startSession(atSourceTime: .zero)
        started = true
        guard encoder.audioInput != nil else { return }
        var description = AudioStreamBasicDescription(
            mSampleRate: RecorderWriter.audioSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &audioFormat)
        // Sound is written on a slow beat rather than per buffer: the lanes
        // absorb the audio threads' arrivals, and every so often the region
        // every lane has had time to fill is mixed and written down.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        drainTimer = timer
        timer.setEventHandler { [weak self] in self?.drainAudio() }
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.resume()
    }

    /// Encodes one grabbed frame. On the writer queue. A frame the encoder is
    /// not ready for is dropped and counted: real time never waits.
    func append(_ grab: FrameGrab) {
        guard started, let encoder, encoder.writer.status == .writing else { return }
        var pixelBuffer: CVPixelBuffer?
        if encoder.videoInput.isReadyForMoreMediaData, let pool = encoder.adaptor.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        }
        guard let buffer = pixelBuffer else {
            framesDropped += 1
            return
        }
        // A wide-gamut frame arrives as half floats in linear Display P3 and is
        // quantized into the buffer with the 8-bit present's dither, so a slow
        // gradient stays smooth and the colors it named outside sRGB survive.
        // Any other frame is drawn into the buffer, an 8-bit one copied.
        let space = output == .wide
            ? CGColorSpace(name: CGColorSpace.displayP3)! : CGColorSpace(name: CGColorSpace.sRGB)!
        CVPixelBufferLockBaseAddress(buffer, [])
        let filled = output == .wide && grab.image.width == width && grab.image.height == height
            && CVPixelBufferGetBaseAddress(buffer).map {
                FrameBytes.fillEightBit($0, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), from: grab.image)
            } == true
        if !filled, let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                   width: width, height: height,
                                   bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                   space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                       | CGBitmapInfo.byteOrder32Little.rawValue) {
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            if grab.image.carriesAlpha { context.clear(rect) }
            context.draw(grab.image, in: rect)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if grab.image.carriesAlpha { buffer.markPremultipliedAlpha() }
        let time = CMTime(value: Int64((grab.seconds * 1_000_000).rounded()), timescale: 1_000_000)
        if encoder.adaptor.append(buffer, withPresentationTime: time) {
            framesWritten += 1
        } else {
            failureReason = encoder.writer.error?.localizedDescription
        }
    }

    /// Mixes and writes the sound every lane has had time to deliver.
    /// Returns whether it advanced, so the final drain can loop to the end.
    @discardableResult
    private func drainAudio(upTo limitSeconds: Double? = nil) -> Bool {
        guard started, let encoder, encoder.writer.status == .writing, let input = encoder.audioInput,
              let format = audioFormat else { return false }
        let now = limitSeconds ?? (AVAudioTime.seconds(forHostTime: mach_absolute_time())
                                   - startSeconds - RecorderWriter.mixDelay)
        let target = Int64(now * RecorderWriter.audioSampleRate)
        var frames = Int(target - audioCursor)
        guard frames > 0 else { return false }
        // A stalled queue must not build an unbounded block; catch up in slices.
        frames = min(frames, Int(RecorderWriter.audioSampleRate) * 2)
        if mixScratch.count < frames * 2 { mixScratch = [Float](repeating: 0, count: frames * 2) }
        for i in 0..<(frames * 2) { mixScratch[i] = 0 }
        for sink in sinks { sink.mix(into: &mixScratch, from: audioCursor, frames: frames) }
        // Several instruments at once must not clip where one would not; over
        // the knee the sum is bent rather than cut, meeting the straight part
        // at the same slope. The same rule the offline mix uses.
        for i in 0..<(frames * 2) where abs(mixScratch[i]) > 0.7 {
            let sign: Float = mixScratch[i] < 0 ? -1 : 1
            let over = (abs(mixScratch[i]) - 0.7) / 0.3
            mixScratch[i] = sign * (0.7 + 0.3 * Float(tanh(Double(over))))
        }
        guard input.isReadyForMoreMediaData else { return false }

        let bytes = frames * 8
        guard let block = malloc(bytes) else { return false }
        mixScratch.withUnsafeBufferPointer { source in
            block.copyMemory(from: source.baseAddress!, byteCount: bytes)
        }
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: block, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else {
            free(block)
            return false
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(RecorderWriter.audioSampleRate)),
            presentationTimeStamp: CMTime(value: audioCursor,
                                          timescale: CMTimeScale(RecorderWriter.audioSampleRate)),
            decodeTimeStamp: .invalid)
        var sampleSize = 8
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return false }
        guard input.append(sampleBuffer) else { return false }
        audioCursor += Int64(frames)
        return true
    }

    /// Final drain, close both tracks, finish the file. On the writer queue.
    func finish(at endHostSeconds: Double, completion: @escaping @Sendable (Outcome) -> Void) {
        drainTimer?.cancel()
        drainTimer = nil
        guard started, let encoder, encoder.writer.status == .writing else {
            completion(Outcome(finished: false, written: framesWritten, dropped: framesDropped,
                               failure: failureReason))
            return
        }
        // Written in slices, so the last one is looped to the actual end.
        while drainAudio(upTo: endHostSeconds - startSeconds) {}
        encoder.videoInput.markAsFinished()
        encoder.audioInput?.markAsFinished()
        let written = framesWritten
        let dropped = framesDropped
        let handoff = WriterHandoff(encoder.writer)
        encoder.writer.finishWriting {
            let writer = handoff.value
            completion(Outcome(finished: writer.status == .completed, written: written, dropped: dropped,
                               failure: writer.error?.localizedDescription))
        }
    }
}

/// What a movie is written through. Built on the writer queue when a take
/// begins, never on the main thread (see `RecorderWriter.readyEncoder()`).
private struct Encoder {
    let writer: AVAssetWriter
    let videoInput: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let audioInput: AVAssetWriterInput?

    init(url: URL, kind: AVFileType, width: Int, height: Int, codec: VideoCodec,
         output: ColorOutput, withSound: Bool) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: kind)

        // The same track tagging the offline exporter writes: sRGB frames are
        // tagged as the video convention for those bytes, wide ones as P3-D65.
        let colorProperties: [String: Any] = output == .wide
            ? [AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
               AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
               AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
            : [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
               AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
               AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        var settings: [String: Any] = [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProperties,
        ]
        if !codec.requiresQuickTime {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoExpectedSourceFrameRateKey: 60]
        }
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(videoInput)

        if withSound {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: RecorderWriter.audioSampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            audioInput = input
        } else {
            audioInput = nil
        }

        let software = AVMutableMetadataItem()
        software.identifier = .commonIdentifierSoftware
        software.value = "Ollin" as NSString
        writer.metadata = [software]
    }
}

/// Carries the writer into its own completion handler, where reading its final
/// status is the documented thing to do; the checker just cannot see that.
private struct WriterHandoff: @unchecked Sendable {
    let value: AVAssetWriter
    init(_ value: AVAssetWriter) { self.value = value }
}

// MARK: - The sketch's side

public extension Sketch {
    /// Starts recording this run: the frames as rendered, the sound as played,
    /// written in real time. With no destination the file lands in
    /// `~/Movies/Ollin/` on a Mac, named after the sketch and the moment, and in
    /// the photo library on a phone or a tablet once the take stops.
    ///
    /// The offline exporters (`--export-video`) are the way to a reproducible,
    /// fixed-clock render; this is the way to keep an improvised one.
    func startRecording(to path: String? = nil, audio: SessionRecorder.Audio = .sketch) {
        let recorder = captureRecorder(audio: audio)
        guard !recorder.isRecording else { return }
        recorder.audio = audio
        recorder.start(to: path)
    }

    /// Stops the recording and keeps it. Safe to call when nothing is
    /// recording. The completion runs on the main thread once the take has
    /// been kept, with where it went (Photos, or the file's path), or `nil`
    /// when nothing was kept; `sessionRecorder?.lastError` then says why.
    func stopRecording(completion: (@MainActor (SessionRecorder.Destination?) -> Void)? = nil) {
        guard let recorder = sessionRecorder else {
            completion?(nil)
            return
        }
        recorder.stop(completion: completion)
    }

    /// Keeps the next frame shown as a picture. With no destination it goes to
    /// `~/Pictures/Ollin/` on a Mac and to the photo library on a phone or a
    /// tablet; a path picks the format by its extension (`.png`, `.jpg`,
    /// `.heic`, `.tiff`). The completion runs on the main thread with where it
    /// went, or `nil` when it could not be kept; `sessionRecorder?.lastError`
    /// then says why.
    ///
    /// ```swift
    /// override func keyPressed() {
    ///     if key == "s" { saveFrame() }
    /// }
    /// ```
    ///
    /// It reads the frame a recording reads, at the same size, and works in
    /// the middle of a take. A sketch that has stopped looping draws one frame
    /// for it, as ``redraw()`` would. In an export there is no window, and the
    /// call keeps nothing.
    func saveFrame(to path: String? = nil, completion: (@MainActor (SessionRecorder.Destination?) -> Void)? = nil) {
        captureRecorder().saveFrame(to: path, completion: completion)
    }

    /// Whether a live recording is running right now.
    var isRecording: Bool { sessionRecorder?.isRecording ?? false }

    /// Seconds since the live recording started, for a host's elapsed readout.
    var recordingElapsed: Double { sessionRecorder?.elapsed ?? 0 }
}

extension Sketch {
    /// The sketch's recorder, made and attached the first time a take or a
    /// still is asked for.
    func captureRecorder(audio: SessionRecorder.Audio = .sketch) -> SessionRecorder {
        if let recorder = sessionRecorder { return recorder }
        let recorder = SessionRecorder(audio: audio)
        extend(recorder)
        // The lazy extension pass may not have run yet, and starting needs
        // the recorder to know its sketch now.
        recorder.setup(self)
        return recorder
    }

    /// The sound sources this sketch is holding, for the live recorder. Found
    /// by looking at the sketch's own stored properties, the same way the
    /// offline exporters find theirs.
    func captureAudioSources() -> [CaptureAudioSource] {
        var found: [CaptureAudioSource] = []
        var mirror: Mirror? = Mirror(reflecting: self)
        while let current = mirror {
            for child in current.children {
                if let source = child.value as? CaptureAudioSource { found.append(source) }
            }
            mirror = current.superclassMirror
        }
        return found
    }
}
