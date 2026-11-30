import Foundation
import ARKit
import AVFoundation
import CoreMedia
import UIKit

/// Writes what the phone senses to a recording in the app's own Documents
/// folder, with no cable: the camera's video, the microphone's sound, and
/// every message the cable would have carried, frame for frame.
///
/// The files are written by `PhoneRecordingWriter`, in the file this app shares
/// with the Mac, so the format has one writer and the Mac's tests run it. This
/// class is the phone's half: where the folder goes, the microphone, and the
/// clock a message is stamped with.
///
/// A message is stamped with the time of the newest camera frame at the moment
/// it is handed over. That is the frame a sketch on the cable would first have
/// seen it on, so a recording plays back with the delays the phone really had.
///
/// A recording that gets no frame says so after a second and gives up after
/// five, leaving nothing behind: a camera that never started has nothing to
/// record, and a Record row that sits on "starting…" says nothing about why.
///
/// Main-actor bound, like the ARKit callbacks that feed it. The microphone
/// delivers on a queue of its own, and what it delivers goes straight to the
/// writer, which is safe to call from any thread.
@MainActor
final class Recorder {

    /// Whether a recording is being written.
    private(set) var isRecording = false

    /// What the screen shows about the recording, or about the last one.
    private(set) var info = ""

    /// Fired (on the main thread) when `info` or `isRecording` changes.
    var onChange: (() -> Void)?

    private var writer: PhoneRecordingWriter?
    private var sound: SoundCapture?
    private var name = ""
    private var startedAt: TimeInterval = 0
    /// The newest camera frame's time, which stamps every other message.
    private var frameTime: TimeInterval = 0
    private var lastReport: TimeInterval = 0
    /// Looks, twice a second, whether a recording that has just started has
    /// its first frame yet.
    private var watch: Timer?
    /// The newest reading of the room's light, kept while nothing is being
    /// recorded. A reading goes out five times a second, so without it a
    /// recording's first frames would have none.
    private var latestLight: PhoneMessage?

    init() {
        // A recording the app was stopped in before its first frame left an
        // empty folder. Nothing is being written at launch, so they can go.
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        PhoneRecordingFile.removeEmptyRecordings(in: documents)
    }

    /// Start a recording of `mode`, held the way the phone is held now.
    func start(mode: PhoneCaptureMode, quarterTurnsCW: UInt8) {
        guard !isRecording else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        name = "\(mode.title) \(formatter.string(from: Date()))"
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = documents.appendingPathComponent(name)
            .appendingPathExtension(PhoneRecordingFile.folderExtension)

        // The microphone is asked for once; a recording made without it is a
        // recording without sound, said on the screen.
        let granted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        do {
            let writer = try PhoneRecordingWriter(
                folder: folder, mode: mode, quarterTurnsCW: quarterTurnsCW,
                device: UIDevice.current.model, framesPerSecond: 60, wantsSound: granted)
            self.writer = writer
            if granted {
                let capture = SoundCapture { [writer] buffer in writer.append(sound: buffer) }
                capture.start()
                sound = capture
            } else {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }
            isRecording = true
            frameTime = 0
            lastReport = 0
            startedAt = ProcessInfo.processInfo.systemUptime
            info = granted ? "starting…" : "starting… (no microphone: recording without sound)"
            // The light as it stands goes in with the first frame.
            if let latestLight { writer.append(latestLight, at: 0) }
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.lookForTheFirstFrame() }
            }
            RunLoop.main.add(timer, forMode: .common)
            watch = timer
        } catch {
            info = "\(error)"
        }
        onChange?()
    }

    /// A recording that has no frame yet: say so after a second, and give up
    /// after five. The watch ends with the first frame.
    private func lookForTheFirstFrame() {
        guard isRecording, let writer, writer.frameCount == 0 else {
            watch?.invalidate()
            watch = nil
            return
        }
        let waited = ProcessInfo.processInfo.systemUptime - startedAt
        if waited >= PhoneRecordingFile.givesUpAfter {
            stop(because: "the camera delivered no picture in \(Int(PhoneRecordingFile.givesUpAfter)) seconds. "
                 + "Switch to another mode and back, then record again.")
        } else if waited >= PhoneRecordingFile.saysNoFrameAfter {
            info = "no picture from the camera yet…"
            onChange?()
        }
    }

    /// The camera's session said it failed. A recording being written ends
    /// here, with the reason on the screen.
    func cameraFailed(_ reason: String) {
        guard isRecording else { return }
        stop(because: reason)
    }

    /// Forget the light kept for the next recording. A mode change calls it:
    /// the next mode's session reads the light its own way.
    func forgetLight() { latestLight = nil }

    /// One frame of the camera: its picture and where the camera stood.
    func record(picture: CVPixelBuffer, camera: PhoneCameraSample) {
        guard isRecording, let writer else { return }
        frameTime = camera.timestamp
        writer.append(picture: picture, camera: camera)
        // The screen is told a few times a second, not sixty.
        if camera.timestamp - lastReport >= 0.25 {
            lastReport = camera.timestamp
            let seconds = Int(ProcessInfo.processInfo.systemUptime - startedAt)
            let dropped = writer.droppedFrames
            info = String(format: "%d:%02d · %d frames", seconds / 60, seconds % 60, writer.frameCount)
                + (dropped > 0 ? " · \(dropped) dropped" : "")
            onChange?()
        }
    }

    /// Any other message the cable would have carried. Before the recording's
    /// first frame the writer keeps only what still stands when it begins (the
    /// light, the state, the room's surfaces and blocks).
    func record(_ message: PhoneMessage) {
        if case .light = message { latestLight = message }
        guard isRecording, let writer else { return }
        writer.append(message, at: frameTime)
    }

    /// Close the recording. The files are finished off the main thread and the
    /// screen says so when they are. `reason` is why it ended, when it was not
    /// the Record button: it is said on the screen beside what was saved, or in
    /// place of it when nothing was.
    func stop(because reason: String? = nil) {
        guard isRecording, let writer else { return }
        isRecording = false
        watch?.invalidate()
        watch = nil
        sound?.stop()
        sound = nil
        self.writer = nil
        info = "saving…"
        onChange?()
        let name = name
        let lost = Self.said(writer.droppedFramesByReason)
        Task { @MainActor [weak self] in
            do {
                let saved = try await writer.finish()
                self?.info = "saved \(name) · \(saved.frameCount) frames"
                    + (saved.droppedFrames > 0 ? " · \(saved.droppedFrames) dropped\(lost)" : "")
                    + (reason.map { " · the recording ended: \($0)" } ?? "")
            } catch PhoneRecordingWriteError.noFrames {
                self?.info = reason.map { "Nothing was recorded: \($0)" }
                    ?? "\(PhoneRecordingWriteError.noFrames)"
            } catch {
                self?.info = "\(error)"
            }
            self?.onChange?()
        }
    }

    /// Why the dropped frames were dropped, for the saved line: " (44 the
    /// recorder was behind, 4 the video was not ready for it)".
    private static func said(_ reasons: [PhoneRecordingDropReason: Int]) -> String {
        guard !reasons.isEmpty else { return "" }
        let parts = reasons.sorted { $0.value > $1.value }.map { "\($0.value) \($0.key.said)" }
        return " (" + parts.joined(separator: ", ") + ")"
    }
}

/// The microphone, for a recording: an audio-only capture session whose
/// buffers are restamped onto the clock the camera's frames are stamped on.
///
/// The session's own clock is the microphone's, and a camera frame is stamped
/// with the time since the phone started, so each buffer's time is converted
/// from the one to the other before the writer sees it. Without that the sound
/// would sit wherever the two clocks happened to disagree.
///
/// `@unchecked Sendable`: the session is started and stopped on its own queue,
/// and the delegate method runs on the output's queue and touches only what was
/// set at `init`.
private final class SoundCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate,
                                  @unchecked Sendable {

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "dev.ollin.recording.sound")
    private let onBuffer: @Sendable (CMSampleBuffer) -> Void

    init(onBuffer: @escaping @Sendable (CMSampleBuffer) -> Void) {
        self.onBuffer = onBuffer
    }

    func start() {
        queue.async { [self] in
            guard let microphone = AVCaptureDevice.default(for: .audio),
                  let input = try? AVCaptureDeviceInput(device: microphone),
                  session.canAddInput(input), session.canAddOutput(output) else { return }
            session.addInput(input)
            session.addOutput(output)
            output.setSampleBufferDelegate(self, queue: queue)
            session.startRunning()
        }
    }

    func stop() {
        queue.async { [self] in
            output.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let clock = session.synchronizationClock ?? CMClockGetHostTimeClock()
        guard let restamped = PhoneRecordingWriter.restamped(
            sampleBuffer, from: clock, to: CMClockGetHostTimeClock()) else { return }
        onBuffer(restamped)
    }
}
