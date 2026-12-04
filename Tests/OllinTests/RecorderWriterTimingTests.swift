import AVFoundation
import CoreGraphics
import Testing
@testable import Ollin

/// The live recorder's writer, held to what it was handed.
///
/// A take is written in real time, so nothing here can be re-rendered to
/// check it afterwards: what the file holds is what the writer was given, or
/// it is wrong. These tests hand the writer frames at chosen stamps and a
/// click at a chosen moment, then read the movie back sample by sample: every
/// frame is there, in its own place, at the time it was stamped, and the click
/// is heard where it was played. No audio device and no window are touched,
/// so the timing is the writer's alone.
@Suite
struct RecorderWriterTimingTests {

    private static let rate = 48_000.0

    /// The host clock in seconds, the one timeline sound and picture share.
    private static func hostNow() -> Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time())
    }

    /// A frame whose stripes spell its index: eight columns, each white for a
    /// set bit and black for a clear one, which the encoder keeps whatever its
    /// color matrix (a color code did not survive the trip through YUV).
    private static func frame(_ index: Int, size: Int = 64) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)!
        let column = size / 8
        for bit in 0..<8 {
            let on = (index >> bit) & 1 == 1
            context.setFillColor(CGColor(gray: on ? 1 : 0, alpha: 1))
            context.fill(CGRect(x: bit * column, y: 0, width: column, height: size))
        }
        return context.makeImage()!
    }

    /// The index a decoded frame's stripes spell, read across its middle row.
    private static func index(row: UnsafePointer<UInt8>, width: Int) -> Int {
        let column = width / 8
        var value = 0
        for bit in 0..<8 where row[4 * (bit * column + column / 2) + 1] > 128 { value |= 1 << bit }
        return value
    }

    /// A short click: a 3 kHz sine under a Hann window, 2 ms long, so it has a
    /// shape the encoder keeps and a correlation can place to the sample.
    private static func click(frames: Int = 96) -> [Float] {
        var samples = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(frames - 1))
            let value = Float(0.5 * window * sin(2 * Double.pi * 3_000 * Double(i) / rate))
            samples[i * 2] = value
            samples[i * 2 + 1] = value
        }
        return samples
    }

    private static func scratch(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-writer-\(name)-\(UInt32.random(in: 0..<UInt32.max)).mov")
    }

    /// Runs `work` on the writer's queue and hands back what it returns,
    /// without parking a worker thread on the queue.
    private static func onQueue<T: Sendable>(_ queue: DispatchQueue,
                                             _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: work()) }
        }
    }

    /// What the movie holds: each video sample's time and the index its color
    /// names, and the sound as interleaved stereo with the time of its first
    /// sample.
    private struct ReadBack {
        var frames: [(microseconds: Int64, index: Int)] = []
        var sound: [Float] = []
        var soundStart: Double = .nan
    }

    private static func readBack(_ url: URL) async throws -> ReadBack {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(videoOut)
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let audioOut = audio.map {
            AVAssetReaderTrackOutput(track: $0, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: rate,
            ])
        }
        if let audioOut { reader.add(audioOut) }
        try #require(reader.startReading())

        var result = ReadBack()
        while let sample = videoOut.copyNextSampleBuffer() {
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(pixels)
            // The middle row, each stripe read at its own middle, away from the
            // edges the encoder softens.
            let middle = base + row * (CVPixelBufferGetHeight(pixels) / 2)
            let found = index(row: middle, width: CVPixelBufferGetWidth(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            let microseconds = CMTimeConvertScale(time, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
            result.frames.append((microseconds, found))
        }
        if let audioOut {
            while let sample = audioOut.copyNextSampleBuffer() {
                if result.soundStart.isNaN {
                    result.soundStart = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                }
                guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                var floats = [Float](repeating: 0, count: length / 4)
                floats.withUnsafeMutableBytes { raw in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length,
                                                   destination: raw.baseAddress!)
                }
                result.sound += floats
            }
        }
        return result
    }

    /// The lag, in samples, at which `template` best matches the left channel
    /// of `sound`, searched around `expected`.
    private static func placement(of template: [Float], in sound: [Float],
                                  near expected: Int, within reach: Int) -> Int {
        let length = template.count / 2
        var best = (lag: Int.min, score: -Double.infinity)
        for lag in (expected - reach)...(expected + reach) where lag >= 0 && (lag + length) * 2 <= sound.count {
            var score = 0.0
            for i in 0..<length { score += Double(sound[(lag + i) * 2]) * Double(template[i * 2]) }
            if score > best.score { best = (lag, score) }
        }
        return best.lag
    }

    /// Every frame handed over is in the file once, in its place, at the time
    /// it was stamped (read back to the microsecond, through the movie's own
    /// time base, which rounds finer differences away); a stretch with no
    /// frames stays empty rather than closing up; and a click played half a
    /// second in is heard half a second in, to the sample.
    @Test func framesKeepTheirStampsAndTheSoundKeepsItsPlace() async throws {
        let url = Self.scratch("timing")
        defer { try? FileManager.default.removeItem(at: url) }
        let start = Self.hostNow()
        let writer = try #require(RecorderWriter(url: url, width: 64, height: 64, codec: .h264,
                                                 output: .standard, withSound: true, startSeconds: start))
        let queue = DispatchQueue(label: "ollin.test.recorder-writer")
        let sink = AudioCaptureSink(sampleRate: Self.rate, startHostSeconds: start)
        let click = Self.click()
        // Played half a second into the take, as an instrument's tap would
        // hand it over: stamped with the host time it was played at.
        sink.ingest(click, frames: click.count / 2, atHostSeconds: start + 0.5)
        await Self.onQueue(queue) {
            writer.begin(on: queue)
            writer.sinks = [sink]
        }

        // Ninety frames a sixtieth of a second apart, five of them never sent:
        // the window that drew them stalled, and the file must not slide the
        // rest earlier to fill the hole.
        let missing = 40..<45
        let sent = (0..<90).filter { !missing.contains($0) }
        for index in sent {
            let grab = FrameGrab(image: Self.frame(index), seconds: Double(index) / 60)
            // Real time never waits for the encoder, so a frame it cannot take
            // is a dropped frame; the test waits instead, since what it checks
            // is the placement of the frames that do arrive.
            while await !Self.onQueue(queue, {
                guard writer.isReadyForFrame else { return false }
                writer.append(grab)
                return true
            }) {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        // The writer mixes the sound on the host clock as it goes, so the take
        // ends now, as a stop does, at least 1.6 s in.
        while Self.hostNow() < start + 1.6 { try await Task.sleep(for: .milliseconds(10)) }
        let end = Self.hostNow()
        let outcome = await withCheckedContinuation {
            (done: CheckedContinuation<RecorderWriter.Outcome, Never>) in
            queue.async { writer.finish(at: end) { done.resume(returning: $0) } }
        }
        try #require(outcome.finished, "the take could not be finished: \(outcome.failure ?? "no reason")")
        #expect(outcome.written == sent.count)
        #expect(outcome.dropped == 0)

        let file = try await Self.readBack(url)
        #expect(file.frames.count == sent.count, "frames in the file")
        let byTime = file.frames.sorted { $0.microseconds < $1.microseconds }
        #expect(byTime.map(\.index) == sent, "each frame in its own place")
        let stamps = sent.map { Int64((Double($0) / 60 * 1_000_000).rounded()) }
        let wrong = zip(byTime, stamps).filter { $0.0.microseconds != $0.1 }
        #expect(wrong.isEmpty, "frames off their stamps: \(wrong.prefix(5).map { "\($0.0.microseconds) for \($0.1)" })")

        #expect(abs(file.soundStart) < 1e-9, "the sound starts at \(file.soundStart) s")
        let heard = Self.placement(of: click, in: file.sound, near: 24_000, within: 4_000)
        #expect(heard == 24_000, "the click is heard \(heard - 24_000) samples from where it was played")
        let seconds = Double(file.sound.count / 2) / Self.rate
        #expect(abs(seconds - (end - start)) < 0.03,
                "the sound runs \(seconds) s of the take's \(end - start)")
    }
}
