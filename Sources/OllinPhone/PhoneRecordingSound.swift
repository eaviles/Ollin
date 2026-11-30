import AVFoundation
import Foundation
import os
import Ollin

// A recording's own sound: the microphone's track in the recording's video
// file, decoded once and read out in step with the recording's place.
//
// Four pieces, each small:
//
//   PhoneSoundTrack     the decoded samples, sample 0 at the first frame
//   PhoneSoundVoice     reads the track out: at its own rate, moved by a
//                       crossfade when it has to jump, stretched a little when
//                       it has only drifted. No clock, no device: samples out
//                       for a place in, which is what the tests hold it to.
//   PhoneSoundRenderer  the voice on the audio thread, placed by each block's
//                       own time against what the sketch last said
//   PhoneRecordingSound the recording's half on the main thread: the engine
//                       for a live sketch, the written-down places for an
//                       export
//
// The satellite decodes and plays the track itself, since one satellite
// cannot lean on another.

// MARK: - The decoded track

/// A recording's sound, decoded: one channel of 16-bit samples at one rate,
/// with sample 0 at the recording's first frame.
///
/// The video file places its sound on the frames' own clock (the microphone
/// starts a fraction of a second after the camera, and the file says so), and
/// the reader honors that, so a sample's index here is its time from the first
/// frame and nothing else has to be added.
///
/// `@unchecked Sendable`: the samples are written once, before the track is
/// handed to anyone, and only read afterwards.
final class PhoneSoundTrack: @unchecked Sendable {

    let sampleRate: Double
    let count: Int
    private let samples: UnsafeMutablePointer<Int16>

    /// The longest sound a track holds, in seconds. A length out of a file is
    /// bounded before memory is set aside for it; a recording longer than this
    /// plays its sound up to here.
    static let maxSeconds = 3600.0

    init(sampleRate: Double, count: Int) {
        self.sampleRate = sampleRate
        self.count = max(0, count)
        samples = .allocate(capacity: max(1, self.count))
        samples.initialize(repeating: 0, count: max(1, self.count))
    }

    /// A track of known samples, for a test.
    convenience init(sampleRate: Double, samples values: [Float]) {
        self.init(sampleRate: sampleRate, count: values.count)
        for index in values.indices {
            samples[index] = Int16(max(-32767, min(32767, (values[index] * 32767).rounded())))
        }
    }

    deinit { samples.deallocate() }

    /// The sample at `index`, or silence outside the track.
    @inline(__always)
    func sample(_ index: Int) -> Float {
        index >= 0 && index < count ? Float(samples[index]) * (1 / 32767) : 0
    }

    enum DecodeError: Error, CustomStringConvertible {
        case noTrack
        case unreadable(String)

        var description: String {
            switch self {
            case .noTrack: return "the video file holds no sound track."
            case .unreadable(let why): return why
            }
        }
    }

    /// Decode the sound of the video at `url`, at `sampleRate`, keeping
    /// `length` seconds from the first frame.
    ///
    /// The rate asked for is the rate it will be played at (the output's own
    /// for a live sketch, the file's for an export), so the conversion is the
    /// system's and is done once, and playing is a copy. `firstPictureTime` is
    /// when the video's first frame is shown on the file's own timeline.
    static func decode(url: URL, sampleRate: Double, firstPictureTime: Double,
                       length: Double) async throws -> PhoneSoundTrack {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw DecodeError.noTrack
        }
        let seconds = min(max(0, length.isFinite ? length : 0), maxSeconds)
        guard sampleRate.isFinite, sampleRate >= 8000, sampleRate <= 384_000,
              let count = (seconds * sampleRate).int(rounded: .up) else {
            throw DecodeError.unreadable("no sound can be decoded at \(sampleRate) Hz.")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw DecodeError.unreadable("the sound track would not open for reading.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw DecodeError.unreadable(reader.error?.localizedDescription ?? "the sound track would not start reading.")
        }
        let made = PhoneSoundTrack(sampleRate: sampleRate, count: count)
        let bytesPerSample = MemoryLayout<Int16>.size
        while let buffer = output.copyNextSampleBuffer() {
            let frames = CMSampleBufferGetNumSamples(buffer)
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard frames > 0, time.isValid, let block = CMSampleBufferGetDataBuffer(buffer),
                  let start = ((time.seconds - firstPictureTime) * sampleRate).int(rounded: .toNearestOrAwayFromZero)
            else { continue }
            if start >= count { break }
            // Each buffer is placed by its own time, so a gap in the track is
            // silence of the gap's length and never a shift of what follows.
            let from = max(0, -start)
            let to = min(frames, count - start, CMBlockBufferGetDataLength(block) / bytesPerSample)
            guard from < to else { continue }
            CMBlockBufferCopyDataBytes(block, atOffset: from * bytesPerSample,
                                       dataLength: (to - from) * bytesPerSample,
                                       destination: made.samples + start + from)
        }
        if reader.status == .failed {
            throw DecodeError.unreadable(reader.error?.localizedDescription ?? "the sound track stopped decoding.")
        }
        return made
    }

    /// `decode`, waited for. An export asks for its sound in the middle of a
    /// frame and cannot go on without it, so its thread (the main one) waits
    /// while a detached task reads the file.
    nonisolated static func decodeBlocking(url: URL, sampleRate: Double, firstPictureTime: Double,
                                           length: Double) -> Result<PhoneSoundTrack, Error> {
        let done = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Result<PhoneSoundTrack, Error>?>(uncheckedState: nil)
        Task.detached {
            let result: Result<PhoneSoundTrack, Error>
            do {
                result = .success(try await decode(url: url, sampleRate: sampleRate,
                                                   firstPictureTime: firstPictureTime, length: length))
            } catch {
                result = .failure(error)
            }
            box.withLockUnchecked { $0 = result }
            done.signal()
        }
        done.wait()
        return box.withLockUnchecked { $0 } ?? .failure(DecodeError.unreadable("the sound track did not decode."))
    }
}

/// The first whole sample at or after `position`. A position within a
/// millionth of a whole sample is that sample: a frame's time multiplied by a
/// rate lands a hair to either side of the whole number it stands for, and
/// rounding the hair up would put a boundary a sample late.
private func firstSample(atOrAfter position: Double) -> Int? {
    let nearest = position.rounded()
    return (abs(position - nearest) < 1e-6 ? nearest : position.rounded(.up)).int()
}

// MARK: - Reading the track out

/// The coefficients that read a track between two of its samples: a windowed
/// sinc of 32 taps, at 128 places between one sample and the next, with the
/// row past the last so two neighboring rows can always be blended.
///
/// Reading between samples is only ever done while a drift is being taken up,
/// at a rate within a thousandth of 1. Measured there, a tone read through
/// these comes out at least 91 dB clean up to 18 kHz at 48 kHz; a cubic
/// through four samples is 21 dB at 12 kHz, which is heard.
final class PhoneSoundInterpolator: @unchecked Sendable {
    static let taps = 32
    static let phases = 128
    let table: UnsafeMutablePointer<Float>

    init() {
        let taps = Self.taps, phases = Self.phases, half = taps / 2
        table = .allocate(capacity: (phases + 1) * taps)
        let beta = 9.0
        func bessel(_ x: Double) -> Double {
            // The zeroth modified Bessel function, by its series.
            var sum = 1.0, term = 1.0
            for k in 1...40 {
                term *= (x / (2 * Double(k))) * (x / (2 * Double(k)))
                sum += term
            }
            return sum
        }
        for phase in 0...phases {
            let fraction = Double(phase) / Double(phases)
            for tap in 0..<taps {
                // Tap `tap` reads the sample this far from the place asked for.
                let x = Double(tap - (half - 1)) - fraction
                let inside = max(0, 1 - (x / Double(half)) * (x / Double(half)))
                let window = bessel(beta * inside.squareRoot()) / bessel(beta)
                let sinc = abs(x) < 1e-12 ? 1 : sin(Double.pi * x) / (Double.pi * x)
                table[phase * taps + tap] = Float(sinc * window)
            }
        }
    }

    deinit { table.deallocate() }
}

/// Reads a track out as sound, given where the recording stands.
///
/// Told the place the next sample belongs to, it does one of four things. It
/// **carries on** when it is already there. It **starts** there, fading in,
/// when it was silent. It **jumps** there through a crossfade when it is far
/// off (the recording was moved, or started over at its end). And when it has
/// only drifted a little, as two clocks do, it **stretches**: it reads a
/// thousandth faster or slower until the drift is gone, which nobody hears as
/// a change of pitch (1.7 cents), where a jump would be heard as a skip.
///
/// Carrying on is a copy of the track, sample for sample. Only a stretch reads
/// between samples.
///
/// It keeps no clock and touches no device, so everything above is tested as
/// samples out for places in. Nothing here allocates; the audio thread runs it.
struct PhoneSoundVoice {

    /// How far off the voice may be, in samples, before it jumps.
    var jumpPast: Double
    /// How far off it may be before it starts to stretch.
    var stretchPast: Double

    /// The rate a stretch reads at, as its distance from 1.
    static let stretchRate = 0.001
    /// How long a fade lasts, in seconds: in, out, and across a jump. Measured
    /// on a 100 Hz tone cut at full level, 10 ms leaves 48 dB less outside the
    /// tone than the tone itself, where 5 ms leaves 36.
    static let fadeSeconds = 0.010

    /// How many times it has jumped, and how many stretches it has begun.
    private(set) var jumpCount = 0
    private(set) var stretchCount = 0

    private let track: PhoneSoundTrack
    private let interpolator: PhoneSoundInterpolator?
    private let rate: Double
    private let fade: Int

    // The place being read: a whole sample and, during a stretch, a part of one.
    private var cursor = 0
    private var fraction = 0.0
    private var step = 1.0
    private var isStretching = false
    private var endsStretch = false
    private var stretchSign = 0.0

    private var isSounding = false
    /// How many samples of the fade in are done.
    private var fadedIn = 0
    // What was sounding before a jump or a hold, fading out.
    private var tailCursor = 0
    private var tailLeft = 0
    private var tailLevel: Float = 0
    private var gain: Float = 0
    private var hasGain = false

    /// A voice for a live sketch: it stretches past `stretchPast` seconds and
    /// jumps past `jumpPast`.
    init(track: PhoneSoundTrack, interpolator: PhoneSoundInterpolator,
         stretchPast: Double, jumpPast: Double) {
        self.track = track
        self.interpolator = interpolator
        rate = track.sampleRate
        fade = max(1, Int((Self.fadeSeconds * track.sampleRate).rounded()))
        self.stretchPast = stretchPast * track.sampleRate
        self.jumpPast = jumpPast * track.sampleRate
    }

    /// A voice for an export: it is told every place exactly, so anything past
    /// one sample off is a jump and nothing is ever stretched.
    init(exact track: PhoneSoundTrack) {
        self.track = track
        interpolator = nil
        rate = track.sampleRate
        fade = max(1, Int((Self.fadeSeconds * track.sampleRate).rounded()))
        stretchPast = .infinity
        jumpPast = 1
    }

    /// Whether anything is sounding or still fading out.
    var isSilent: Bool { !isSounding && tailLeft == 0 }

    /// How far the voice is from `place`, in seconds, ahead of it when positive.
    func distance(from place: Double) -> Double {
        (Double(cursor) + fraction) / rate - place
    }

    /// The next `count` samples, the first of which belongs at `place` seconds
    /// of the recording. `nil` holds: what was sounding fades out and silence
    /// follows.
    ///
    /// `length` is how long the recording runs before it starts over or ends.
    /// A place past it wraps when the recording `loops` and is silence when it
    /// does not, and the samples are split on the exact one where that
    /// happens. `mustJump` moves the voice to the place even when it is close.
    mutating func render(into out: UnsafeMutablePointer<Float>, count: Int, place: Double?,
                         length: Double, loops: Bool, gain target: Float, mustJump: Bool = false) {
        var done = 0
        var place = place
        var mustJump = mustJump
        while done < count {
            guard var at = place, at.isFinite, length > 0 else {
                hold(into: out + done, count: count - done, gain: target)
                return
            }
            // A place within a millionth of a sample of the end is the end:
            // sample counts added up as seconds land a hair short of it.
            if loops {
                at = at.truncatingRemainder(dividingBy: length)
                if at < 0 { at += length }
                if (length - at) * rate < 1e-6 { at = 0 }
            } else if (length - at) * rate < 1e-6 {
                hold(into: out + done, count: count - done, gain: target)
                return
            }
            // The samples whose place is before the recording's end.
            let untilEnd = max(1, firstSample(atOrAfter: (length - at) * rate) ?? 1)
            let run = min(count - done, untilEnd)
            align(to: at * rate, mustJump: mustJump)
            play(into: out + done, count: run, gain: target)
            done += run
            place = at + Double(run) / rate
            // Anything left is on the far side of the recording's end: a loop
            // starts over there, whatever the distance.
            mustJump = loops
        }
    }

    // MARK: Deciding

    private mutating func align(to target: Double, mustJump: Bool) {
        guard isSounding else {
            start(at: target)
            return
        }
        let error = Double(cursor) + fraction - target
        if mustJump || abs(error) > jumpPast {
            // What is sounding goes on from where it is, fading out, under
            // the new place fading in.
            tailCursor = cursor
            tailLeft = fade
            tailLevel = level(atFadeIn: fadedIn)
            jumpCount += 1
            start(at: target)
            return
        }
        if isStretching {
            // Done once the drift is gone or has crossed to the other side.
            // The read carries on to the next whole sample and locks there.
            if abs(error) < 0.5 || (error > 0) != (stretchSign > 0) { endsStretch = true }
        } else if abs(error) > stretchPast, interpolator != nil {
            isStretching = true
            endsStretch = false
            stretchSign = error > 0 ? 1 : -1
            // Ahead of the place: read a little slower. Behind: a little faster.
            step = 1 - stretchSign * Self.stretchRate
            stretchCount += 1
        }
    }

    private mutating func start(at target: Double) {
        cursor = target.int(rounded: .toNearestOrAwayFromZero) ?? 0
        fraction = 0
        step = 1
        isStretching = false
        endsStretch = false
        isSounding = true
        fadedIn = 0
    }

    private func level(atFadeIn done: Int) -> Float {
        guard done < fade else { return 1 }
        let u = Float(done) / Float(fade)
        return u * u * (3 - 2 * u)
    }

    // MARK: Sounding

    private mutating func play(into out: UnsafeMutablePointer<Float>, count: Int, gain target: Float) {
        if !hasGain {
            gain = target
            hasGain = true
        }
        let gainStep = 1 / Float(fade)
        for index in 0..<count {
            var value: Float
            if isStretching {
                value = interpolated()
                fraction += step
                let whole = fraction.rounded(.down)
                cursor += Int(whole)
                fraction -= whole
                // Within half a step of a whole sample: lock onto it, and the
                // read is a copy again.
                let near = Self.stretchRate / 2
                if endsStretch, fraction < near || fraction > 1 - near {
                    if fraction > 0.5 { cursor += 1 }
                    fraction = 0
                    step = 1
                    isStretching = false
                    endsStretch = false
                }
            } else {
                value = track.sample(cursor)
                cursor += 1
            }
            if fadedIn < fade {
                value *= level(atFadeIn: fadedIn)
                fadedIn += 1
            }
            if tailLeft > 0 { value += tail() }
            if gain != target {
                gain = gain < target ? min(target, gain + gainStep) : max(target, gain - gainStep)
            }
            out[index] = value * gain
        }
    }

    /// Silence, under whatever was sounding as it fades out.
    private mutating func hold(into out: UnsafeMutablePointer<Float>, count: Int, gain target: Float) {
        if isSounding {
            tailCursor = cursor
            tailLeft = fade
            tailLevel = level(atFadeIn: fadedIn)
            isSounding = false
            isStretching = false
            fraction = 0
            step = 1
        }
        if !hasGain {
            gain = target
            hasGain = true
        }
        let gainStep = 1 / Float(fade)
        for index in 0..<count {
            if gain != target {
                gain = gain < target ? min(target, gain + gainStep) : max(target, gain - gainStep)
            }
            out[index] = tailLeft > 0 ? tail() * gain : 0
        }
    }

    /// The next sample of what is fading out.
    private mutating func tail() -> Float {
        let u = Float(tailLeft) / Float(fade)
        let value = track.sample(tailCursor) * tailLevel * (u * u * (3 - 2 * u))
        tailCursor += 1
        tailLeft -= 1
        return value
    }

    /// The track read between two samples, at the place the voice stands on.
    private func interpolated() -> Float {
        guard let table = interpolator?.table else { return track.sample(cursor) }
        let taps = PhoneSoundInterpolator.taps
        let at = fraction * Double(PhoneSoundInterpolator.phases)
        let row = min(PhoneSoundInterpolator.phases - 1, Int(at))
        let blend = Float(at - Double(row))
        let low = table + row * taps, high = low + taps
        let first = cursor - (taps / 2 - 1)
        var sum: Float = 0
        for tap in 0..<taps {
            sum += track.sample(first + tap) * (low[tap] + (high[tap] - low[tap]) * blend)
        }
        return sum
    }
}

// MARK: - On the audio thread

/// What the sketch last said about where the recording stands, as the audio
/// thread reads it.
struct PhoneSoundTarget: Sendable, Equatable {
    /// Host time minus the recording's place, in seconds: the recording
    /// stands at `hostTime - offset` while it plays.
    var offset = 0.0
    /// When the sketch last drew a frame, in host seconds. Sound stops when
    /// this goes stale, which is how it holds when the sketch is held.
    var seen = -Double.infinity
    /// How long after `seen` the sound carries on with no new frame.
    var holdAfter = 0.1
    /// How much sooner a sample has to be written than the frame it belongs
    /// to is drawn: the output's own delay, less the picture's.
    var lead = 0.0
    var plays = false
    var loops = true
    var gain: Float = 1
    /// The recording's length, its last frame's share of time included.
    var length = 0.0
    /// Changes when the recording was moved by hand, so the sound moves with
    /// it however small the move.
    var serial: UInt64 = 0
}

/// Works out the offset between host time and the recording's place from what
/// each frame reports.
///
/// The sketch's clock is real time, read at the top of a frame, and the device
/// hears about it a little later in that frame, by an amount that varies. So
/// each frame's reading of the offset is the true one plus that delay, and the
/// smallest reading is the best. A reading that is far from the one held (the
/// clock was paused, a frame took longer than the clock allows itself, the
/// transport moved it) starts over from that frame.
struct PhoneSoundClock {
    /// How far a frame's reading may be from the one held and still be the
    /// same run of play, in seconds.
    static let sameRunWithin = 0.005

    private(set) var offset: Double?
    private(set) var serial: UInt64 = 0
    /// The usual time between two frames, smoothed.
    private(set) var frameStep = 1.0 / 60
    private var lastClock: Double?

    /// The recording was moved by hand: forget the offset and say so.
    mutating func restart() {
        offset = nil
        serial &+= 1
    }

    /// One frame's report: the recording stands at `place` (not wrapped at a
    /// loop's end) on the sketch's `clock`, and the host's clock reads `host`.
    mutating func note(place: Double, clock: Double, host: Double) {
        if let lastClock {
            let step = clock - lastClock
            if step > 1.0 / 250, step < 0.1 { frameStep += (step - frameStep) * 0.05 }
        }
        lastClock = clock
        let reading = host - place
        if let held = offset, abs(reading - held) <= Self.sameRunWithin {
            offset = min(held, reading)
        } else {
            offset = reading
        }
    }

    /// How long the sound carries on with no new frame before it holds: three
    /// frames, and never under a tenth of a second.
    var holdAfter: Double { max(0.1, 3 * frameStep) }
}

/// The voice on the audio thread.
///
/// The sketch says where the recording stands a frame at a time; the audio
/// thread is asked for a block of samples a hundred times a second, each with
/// the time it will be heard. So the place a block belongs to is worked out
/// from the block's own time, never from how many samples were asked for
/// before it: that count is not a clock (measured under an output at 48 kHz,
/// a source at 44.1 kHz was asked for frames at a pace that put a counted
/// place 57 ms off in 45 seconds).
///
/// `@unchecked Sendable`: `target` crosses under the lock, and everything else
/// is touched only by the audio thread once the engine runs. The audio thread
/// only ever tries the lock, so it never waits on the sketch.
final class PhoneSoundRenderer: @unchecked Sendable {

    /// A sound early by more than 45 ms begins to be noticed against its
    /// picture, and one late by more than 125 (ITU-R BT.1359). Under that, a
    /// drift is taken up by a stretch nobody hears; past it, a stretch would
    /// leave the sound off for most of a minute, so it jumps.
    static let jumpPast = 0.040
    /// Under this a drift is left alone, so the read stays a copy.
    static let stretchPast = 0.002

    /// What the audio thread last did, for whoever wants to look: how many
    /// blocks it has made, and how far the last one began from its place.
    struct Report: Sendable, Equatable {
        var blocks = 0
        var jumps = 0
        var stretches = 0
        /// Seconds the voice was ahead of the recording's place at the start
        /// of the last block, or `nil` while it holds.
        var distance: Double?
        var isSilent = true
    }

    private let lock = OSAllocatedUnfairLock(initialState: PhoneSoundTarget())
    private let reported = OSAllocatedUnfairLock(initialState: Report())
    private var voice: PhoneSoundVoice
    private var current = PhoneSoundTarget()
    private var lastSerial: UInt64 = 0
    private var blocks = 0

    init(track: PhoneSoundTrack) {
        voice = PhoneSoundVoice(track: track, interpolator: PhoneSoundInterpolator(),
                                stretchPast: Self.stretchPast, jumpPast: Self.jumpPast)
    }

    /// Say where the recording stands. Called by the sketch's thread.
    func set(_ target: PhoneSoundTarget) {
        lock.withLock { $0 = target }
    }

    /// How many times the voice has jumped and begun a stretch, for a test
    /// that calls `render` itself.
    var counts: (jumps: Int, stretches: Int) { (voice.jumpCount, voice.stretchCount) }

    /// What the audio thread last did. Safe from any thread.
    var report: Report { reported.withLock { $0 } }

    /// The next `count` samples, the first of which will be heard at
    /// `hostTime`. Returns whether they are all silence.
    func render(into out: UnsafeMutablePointer<Float>, count: Int, hostTime: Double) -> Bool {
        if let fresh = lock.withLockIfAvailable({ $0 }) { current = fresh }
        let target = current
        let isLive = target.plays && hostTime - target.seen < target.holdAfter
        let moved = target.serial != lastSerial
        lastSerial = target.serial
        let place = isLive ? hostTime + target.lead - target.offset : nil
        // Where the voice stands against its place, read before it is moved.
        var distance: Double?
        if let place, !voice.isSilent, target.length > 0 {
            var off = voice.distance(from: target.loops
                ? place.truncatingRemainder(dividingBy: target.length) : place)
            if target.loops {
                off = off.truncatingRemainder(dividingBy: target.length)
                if off > target.length / 2 { off -= target.length }
                if off < -target.length / 2 { off += target.length }
            }
            distance = off
        }
        voice.render(into: out, count: count, place: place,
                     length: target.length, loops: target.loops, gain: target.gain,
                     mustJump: moved && isLive)
        blocks += 1
        let report = Report(blocks: blocks, jumps: voice.jumpCount, stretches: voice.stretchCount,
                            distance: distance, isSilent: voice.isSilent)
        _ = reported.withLockIfAvailable { $0 = report }
        return voice.isSilent
    }

    /// Host ticks to seconds.
    static let secondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    /// The host's clock now, in seconds, on the scale a block's time is on.
    static func hostNow() -> Double { Double(mach_absolute_time()) * secondsPerTick }

    /// The node the engine pulls sound from. Built here, outside any actor, so
    /// the audio thread carries no executor assertion into the block, and
    /// everything the block touches was made before the first sample.
    static func makeNode(_ renderer: PhoneSoundRenderer, format: AVAudioFormat) -> AVAudioSourceNode {
        let secondsPerTick = Self.secondsPerTick
        return AVAudioSourceNode(format: format) { isSilence, timestamp, frameCount, data in
            let buffers = UnsafeMutableAudioBufferListPointer(data)
            guard buffers.count > 0, let raw = buffers[0].mData else { return noErr }
            let size = MemoryLayout<Float>.size
            let count = min(Int(frameCount), Int(buffers[0].mDataByteSize) / size)
            let stamp = timestamp.pointee
            let ticks = stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : mach_absolute_time()
            let silent = renderer.render(into: raw.assumingMemoryBound(to: Float.self), count: count,
                                         hostTime: Double(ticks) * secondsPerTick)
            for index in 1..<max(1, buffers.count) {
                if let other = buffers[index].mData {
                    memcpy(other, raw, min(count * size, Int(buffers[index].mDataByteSize)))
                }
            }
            isSilence.pointee = ObjCBool(silent)
            return noErr
        }
    }
}

// MARK: - Written down for an export

/// Where the recording stood, as an export's frames went by: enough to make
/// its sound again afterwards, on the export's clock.
///
/// A stretch of steady play is one entry however long it lasts, since the
/// place at any moment of it is the entry's place plus the time since. A new
/// entry is written only when that stops being true: the recording was moved,
/// paused, started, or its level changed.
struct PhoneSoundMap {
    struct Entry: Equatable {
        /// The sketch's clock when this began.
        var clock: Double
        /// Where the recording stood then, not wrapped at a loop's end.
        var place: Double
        var plays: Bool
        var loops: Bool
        var gain: Float
    }

    private(set) var entries: [Entry] = []

    /// How far a place may be from where steady play would have put it and
    /// still be steady play, in seconds: far under a sample.
    static let steadyWithin = 1e-6

    mutating func note(clock: Double, place: Double, plays: Bool, loops: Bool, gain: Float) {
        // A clock that ran backward is a sketch that started over: what was
        // written for the time ahead of it no longer happened.
        while let last = entries.last, last.clock >= clock { entries.removeLast() }
        if let last = entries.last, last.plays == plays, last.loops == loops, last.gain == gain {
            if !plays { return }
            if abs(last.place + (clock - last.clock) - place) <= Self.steadyWithin { return }
        }
        entries.append(Entry(clock: clock, place: place, plays: plays, loops: loops, gain: gain))
    }

    /// The entry in force at `clock`, and when the one after it begins.
    func entry(at clock: Double) -> (entry: Entry?, next: Double?) {
        var found: Entry?
        for entry in entries {
            if entry.clock > clock { return (found, entry.clock) }
            found = entry
        }
        return (found, nil)
    }
}

// MARK: - The recording's half

/// A recording's sound for the recording that owns it: played through an
/// engine of its own while a sketch runs in a window, and written down and
/// made again when the sketch is exported.
@MainActor
final class PhoneRecordingSound {

    private let url: URL
    private let firstPictureTime: Double
    private let length: Double

    /// The last thing that went wrong with the sound, as a sentence, or `nil`.
    private(set) var lastError: String?

    init(url: URL, firstPictureTime: Double, length: Double) {
        self.url = url
        self.firstPictureTime = firstPictureTime
        self.length = length
    }

    /// How much of the track is decoded: the recording's length, and what a
    /// fade out past its end reads.
    private var decodedLength: Double { length + 2 * PhoneSoundVoice.fadeSeconds }

    // MARK: Live

    private var clock = PhoneSoundClock()
    private var target = PhoneSoundTarget()
    private var output: Output?
    private var opening: AVAudioEngine?
    private var track: PhoneSoundTrack?
    private var decodeFailed = false
    private var retryAfter = -Double.infinity
    private var outputLatency = 0.0

    /// The engine with what it plays, stopped when the recording lets go.
    private final class Output: @unchecked Sendable {
        let engine: AVAudioEngine
        let renderer: PhoneSoundRenderer
        private let observer: NSObjectProtocol

        init(engine: AVAudioEngine, renderer: PhoneSoundRenderer, onChange: @escaping @Sendable () -> Void) {
            self.engine = engine
            self.renderer = renderer
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { _ in onChange() }
        }

        deinit {
            NotificationCenter.default.removeObserver(observer)
            engine.stop()
        }
    }

    /// Whether the sound output is open or being opened.
    var hasOutput: Bool { output != nil || opening != nil }

    /// What the audio thread last did, or `nil` while no output is open.
    var report: PhoneSoundRenderer.Report? { output?.renderer.report }

    /// The recording was moved by hand.
    func restart() { clock.restart() }

    /// One frame of a live sketch: the recording stands at `place` (not
    /// wrapped) on the sketch's `clock`.
    func follow(place: Double, clock time: Double, plays: Bool, loops: Bool, gain: Float) {
        let now = PhoneSoundRenderer.hostNow()
        clock.note(place: place, clock: time, host: now)
        target.offset = clock.offset ?? now - place
        target.seen = now
        target.holdAfter = clock.holdAfter
        // A frame drawn now is on the screen a frame later, and a sample
        // written for a moment is heard the output's own delay after it.
        target.lead = outputLatency - clock.frameStep
        target.plays = plays
        target.loops = loops
        target.gain = gain
        target.length = length
        target.serial = clock.serial
        output?.renderer.set(target)
        // The engine is opened the first time there is something to hear, so
        // a muted recording never takes the output.
        if plays, gain > 0, output == nil, opening == nil, !decodeFailed, now >= retryAfter { open() }
    }

    /// Stop sounding now, without waiting for the frames to stop.
    func quiet() {
        target.plays = false
        output?.renderer.set(target)
    }

    private func open() {
        let engine = AVAudioEngine()
        let format = engine.outputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            lastError = "There is no sound output to play the recording's sound through."
            retryAfter = PhoneSoundRenderer.hostNow() + 3
            return
        }
        opening = engine
        if let track, track.sampleRate == format.sampleRate {
            finishOpening(.success(track))
            return
        }
        let url = url, first = firstPictureTime, length = decodedLength, rate = format.sampleRate
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<PhoneSoundTrack, Error>
            do {
                result = .success(try await PhoneSoundTrack.decode(url: url, sampleRate: rate,
                                                                   firstPictureTime: first, length: length))
            } catch {
                result = .failure(error)
            }
            await self?.finishOpening(result)
        }
    }

    private func finishOpening(_ result: Result<PhoneSoundTrack, Error>) {
        guard let engine = opening else { return }
        opening = nil
        switch result {
        case .failure(let error):
            // The file will not read differently next time.
            decodeFailed = true
            lastError = "The recording's sound does not decode: \(error)"
        case .success(let track):
            self.track = track
            guard let format = AVAudioFormat(standardFormatWithSampleRate: track.sampleRate, channels: 1) else {
                decodeFailed = true
                lastError = "The recording's sound cannot be played at \(track.sampleRate) Hz."
                return
            }
            let renderer = PhoneSoundRenderer(track: track)
            let node = PhoneSoundRenderer.makeNode(renderer, format: format)
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            do {
                try engine.start()
            } catch {
                lastError = "The recording's sound has no output to play through: \(error.localizedDescription)"
                retryAfter = PhoneSoundRenderer.hostNow() + 3
                return
            }
            outputLatency = max(0, engine.outputNode.presentationLatency)
            renderer.set(target)
            output = Output(engine: engine, renderer: renderer) { [weak self] in
                Task { @MainActor in self?.outputChanged() }
            }
            lastError = nil
        }
    }

    /// The output changed under the engine (headphones in, another device):
    /// let it go, and the next frame opens one for what is there now.
    private func outputChanged() {
        output = nil
    }

    // MARK: Export

    private var map = PhoneSoundMap()
    private var exportVoice: PhoneSoundVoice?
    private var exportRate = 0.0
    private var exported = 0

    /// The track decoded at `sampleRate`, waited for.
    func decoded(at sampleRate: Double) -> Result<PhoneSoundTrack, Error> {
        PhoneSoundTrack.decodeBlocking(url: url, sampleRate: sampleRate,
                                       firstPictureTime: firstPictureTime, length: decodedLength)
    }

    /// One frame of an export: written down, to be made into sound afterwards.
    func note(place: Double, clock: Double, plays: Bool, loops: Bool, gain: Float) {
        map.note(clock: clock, place: place, plays: plays, loops: loops, gain: gain)
    }

    /// The sound from wherever the last call stopped up to `seconds` of the
    /// sketch's clock, as interleaved stereo at `sampleRate`: the one channel
    /// the microphone recorded, in both.
    func render(upTo seconds: Double, sampleRate: Double) -> [Float] {
        guard sampleRate > 0, let goal = (seconds * sampleRate).int(rounded: .toNearestOrAwayFromZero),
              goal > exported else { return [] }
        if exportRate != sampleRate {
            exportRate = sampleRate
            exportVoice = nil
            switch decoded(at: sampleRate) {
            case .success(let track):
                exportVoice = PhoneSoundVoice(exact: track)
            case .failure(let error):
                decodeFailed = true
                lastError = "The recording's sound does not decode: \(error)"
            }
        }
        let count = goal - exported
        var mono = [Float](repeating: 0, count: count)
        if var voice = exportVoice {
            mono.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                var sample = exported
                while sample < goal {
                    let clock = Double(sample) / sampleRate
                    let (entry, next) = map.entry(at: clock)
                    var end = goal
                    if let next, let first = firstSample(atOrAfter: next * sampleRate) {
                        end = min(goal, max(sample + 1, first))
                    }
                    voice.render(into: base + (sample - exported), count: end - sample,
                                 place: entry.flatMap { $0.plays ? $0.place + (clock - $0.clock) : nil },
                                 length: length, loops: entry?.loops ?? true, gain: entry?.gain ?? 0)
                    sample = end
                }
            }
            exportVoice = voice
        }
        exported = goal
        var stereo = [Float](repeating: 0, count: count * 2)
        for index in 0..<count {
            stereo[2 * index] = mono[index]
            stereo[2 * index + 1] = mono[index]
        }
        return stereo
    }
}
