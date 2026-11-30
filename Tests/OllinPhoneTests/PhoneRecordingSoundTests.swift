import AVFoundation
import Foundation
import Testing
import Ollin
@testable import OllinPhone

/// The player of a recording's sound, on its own: samples out for places in.
///
/// No file, no clock, and no sound output is touched here. A track of known
/// samples is read out by the voice the audio thread runs, with the places
/// and the times a sketch and a sound device would have given it, and the
/// samples say what it did.
@Suite struct PhoneSoundPlayerTests {

    static let rate = 48_000.0
    static let fade = Int((PhoneSoundVoice.fadeSeconds * rate).rounded())

    /// A second of samples that never repeat, from a fixed sequence.
    static func noise(seconds: Double = 1) -> [Float] {
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        return (0..<Int(seconds * rate)).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(state >> 40) - (1 << 23)) / Float(1 << 24)
        }
    }

    /// A track whose every sample says where it is: it climbs steadily from
    /// nothing to full level over its length.
    static func ramp(seconds: Double) -> PhoneSoundTrack {
        let count = Int(seconds * rate)
        return PhoneSoundTrack(sampleRate: rate, samples: (0..<count).map { Float($0) / Float(count) })
    }

    /// The place a sample of `ramp` came from, in seconds.
    static func place(ofRamp value: Float, seconds: Double) -> Double { Double(value) * seconds }

    static func render(_ voice: inout PhoneSoundVoice, count: Int, place: Double?, length: Double,
                       loops: Bool, gain: Float = 1, mustJump: Bool = false) -> [Float] {
        var out = [Float](repeating: .nan, count: count)
        out.withUnsafeMutableBufferPointer {
            voice.render(into: $0.baseAddress!, count: count, place: place, length: length,
                         loops: loops, gain: gain, mustJump: mustJump)
        }
        return out
    }

    // MARK: The voice

    /// Carrying on is a copy: once it has faded in, what comes out is the
    /// track, sample for sample, with nothing read between samples.
    @Test func steadyPlayIsACopyOfTheTrack() {
        let samples = Self.noise()
        let track = PhoneSoundTrack(sampleRate: Self.rate, samples: samples)
        for isLive in [false, true] {
            var voice = isLive
                ? PhoneSoundVoice(track: track, interpolator: PhoneSoundInterpolator(),
                                  stretchPast: 0.002, jumpPast: 0.040)
                : PhoneSoundVoice(exact: track)
            var out: [Float] = []
            var at = 0
            for block in [512, 471, 1, 2048, 700] {
                out += Self.render(&voice, count: block, place: Double(at) / Self.rate, length: 1, loops: false)
                at += block
            }
            for index in Self.fade..<out.count {
                #expect(out[index] == track.sample(index), "sample \(index) is not the track's")
                if out[index] != track.sample(index) { break }
            }
            // Fading in, it never passes the track's own level.
            for index in 0..<Self.fade { #expect(abs(out[index]) <= abs(track.sample(index))) }
            #expect(voice.jumpCount == 0)
            #expect(voice.stretchCount == 0)
        }
    }

    /// A loop starts over on the exact sample the recording ends on, and a
    /// recording that does not loop goes silent there.
    @Test func aLoopStartsOverOnItsExactSample() {
        // The click sits past the fade in, so every lap sounds it whole.
        var samples = [Float](repeating: 0, count: Int(Self.rate))
        samples[1000] = 1
        let track = PhoneSoundTrack(sampleRate: Self.rate, samples: samples)
        func clicks(in out: [Float]) -> [Int] { out.indices.filter { out[$0] > 0.5 } }

        // A length that is a whole number of samples: 12,000.
        var voice = PhoneSoundVoice(exact: track)
        var out: [Float] = []
        while out.count < 30_000 {
            out += Self.render(&voice, count: 512, place: Double(out.count) / Self.rate, length: 0.25, loops: true)
        }
        #expect(clicks(in: out) == [1000, 13_000, 25_000])
        #expect(voice.jumpCount == 2)

        // A length that ends between two samples: the lap is 12,000.5 samples,
        // so each start is on the nearest whole sample to its own place.
        voice = PhoneSoundVoice(exact: track)
        out = []
        let length = 12_000.5 / Self.rate
        while out.count < 40_000 {
            out += Self.render(&voice, count: 512, place: Double(out.count) / Self.rate, length: length, loops: true)
        }
        let found = clicks(in: out)
        #expect(found.count == 4, "found \(found)")
        for (lap, index) in found.enumerated() {
            #expect(abs(Double(index) - (1000 + Double(lap) * 12_000.5)) <= 1, "lap \(lap) started at \(index)")
        }

        // Not looping: the one click, and nothing at all once the end has faded.
        voice = PhoneSoundVoice(exact: track)
        out = []
        while out.count < 30_000 {
            out += Self.render(&voice, count: 512, place: Double(out.count) / Self.rate, length: 0.25, loops: false)
        }
        #expect(clicks(in: out) == [1000])
        #expect(out[(12_000 + Self.fade)...].allSatisfy { $0 == 0 })
    }

    /// A move is a crossfade and never a cut: on a track of one steady level
    /// the level holds straight through a jump, and a hold and a start are
    /// smooth ramps to and from silence.
    @Test func aJumpIsACrossfade() {
        let track = PhoneSoundTrack(sampleRate: Self.rate, samples: [Float](repeating: 0.5, count: Int(Self.rate)))
        let level = track.sample(0)
        var voice = PhoneSoundVoice(exact: track)
        var out = Self.render(&voice, count: 2000, place: 0, length: 1, loops: false)
        out += Self.render(&voice, count: 2000, place: 0.5, length: 1, loops: false)
        #expect(voice.jumpCount == 1)
        for index in Self.fade..<4000 {
            #expect(abs(out[index] - level) < 1e-4, "the level dipped to \(out[index]) at \(index)")
            if abs(out[index] - level) >= 1e-4 { break }
        }
        // Held: down to nothing without a step, and nothing after.
        let held = Self.render(&voice, count: 2000, place: nil, length: 1, loops: false)
        #expect(held[0] > level * 0.99)
        for index in 1..<Self.fade { #expect(held[index] <= held[index - 1]) }
        #expect(held[Self.fade...].allSatisfy { $0 == 0 })
        #expect(voice.isSilent)
        // Started again: up from nothing without a step.
        let again = Self.render(&voice, count: 2000, place: 0.2, length: 1, loops: false)
        #expect(again[0] == 0)
        for index in 1..<Self.fade {
            #expect(again[index] >= again[index - 1])
            #expect(again[index] - again[index - 1] < 0.01)
        }
        #expect(abs(again[Self.fade] - level) < 1e-6)
    }

    /// Two clocks that disagree by a few parts in ten thousand pull the sound
    /// off its picture by a millisecond every few seconds. The voice takes
    /// that up by stretching and never by a jump, and stays within three
    /// milliseconds for as long as it goes on.
    @Test func aDriftIsStretchedAwayAndNeverJumped() {
        let track = PhoneSoundTrack(sampleRate: Self.rate, samples: Self.noise(seconds: 0.5))
        var voice = PhoneSoundVoice(track: track, interpolator: PhoneSoundInterpolator(),
                                    stretchPast: 0.002, jumpPast: 0.040)
        // A sound device running 300 parts in a million fast: each block of
        // 512 samples is asked for a little sooner than 512 samples of time.
        let blockSeconds = 512 / (Self.rate * 1.0003)
        var worst = 0.0
        var out = [Float](repeating: 0, count: 512)
        for block in 0..<5600 {
            let place = Double(block) * blockSeconds
            if block > 0 { worst = max(worst, abs(voice.distance(from: place))) }
            out.withUnsafeMutableBufferPointer {
                voice.render(into: $0.baseAddress!, count: 512, place: place, length: 1000, loops: false, gain: 1)
            }
        }
        #expect(voice.jumpCount == 0)
        #expect(voice.stretchCount >= 3, "a minute at 300 parts in a million is several stretches")
        #expect(worst < 0.003, "the sound was \(worst * 1000) ms off its place")

        // Far off at once is a jump, and it lands on the place.
        let place = 5600 * blockSeconds + 0.1
        out.withUnsafeMutableBufferPointer {
            voice.render(into: $0.baseAddress!, count: 512, place: place, length: 1000, loops: false, gain: 1)
        }
        #expect(voice.jumpCount == 1)
        #expect(abs(voice.distance(from: place + 512 / Self.rate)) < 1.0 / Self.rate)
    }

    /// A stretch reads between samples, and what it reads is the sound that
    /// was there: a tone read a thousandth slow comes out as that tone, at
    /// least 75 dB clean.
    @Test func aStretchReadsATonePure() {
        let frequency = 3000.0, level = 0.5
        let count = Int(2 * Self.rate)
        let track = PhoneSoundTrack(sampleRate: Self.rate, samples: (0..<count).map {
            Float(level * sin(2 * Double.pi * frequency * Double($0) / Self.rate))
        })
        var voice = PhoneSoundVoice(track: track, interpolator: PhoneSoundInterpolator(),
                                    stretchPast: 0.002, jumpPast: 0.040)
        _ = Self.render(&voice, count: 512, place: 0, length: 2, loops: false)
        // From here the voice is told it is five milliseconds ahead, so it
        // reads at 0.999 from the first sample of the next block on.
        var out: [Float] = []
        var at = 512
        while out.count < 24_000 {
            out += Self.render(&voice, count: 512, place: Double(at) / Self.rate - 0.005, length: 2, loops: false)
            at += 512
        }
        #expect(voice.stretchCount == 1)
        #expect(voice.jumpCount == 0)
        var error = 0.0
        for index in out.indices {
            let position = 512 + Double(index) * (1 - PhoneSoundVoice.stretchRate)
            let ideal = level * sin(2 * Double.pi * frequency * position / Self.rate)
            error += (Double(out[index]) - ideal) * (Double(out[index]) - ideal)
        }
        let decibels = 10 * log10(error / Double(out.count) / (level * level / 2))
        #expect(decibels < -75, "the stretched tone is only \(decibels) dB clean")
    }

    /// A change of level is a ramp, and a level set before the first sample is
    /// simply the level.
    @Test func aLevelMovesWithoutAStep() {
        let track = PhoneSoundTrack(sampleRate: Self.rate, samples: [Float](repeating: 0.5, count: Int(Self.rate)))
        let level = track.sample(0)
        var voice = PhoneSoundVoice(exact: track)
        var out = Self.render(&voice, count: 1000, place: 0, length: 1, loops: false, gain: 0.5)
        #expect(abs(out[999] - level * 0.5) < 1e-6)
        out = Self.render(&voice, count: 1000, place: 1000 / Self.rate, length: 1, loops: false, gain: 0)
        #expect(abs(out[0] - level * 0.5) < 0.002, "the level fell at once to \(out[0])")
        for index in 1..<1000 {
            #expect(out[index] <= out[index - 1])
            #expect(out[index - 1] - out[index] < 0.002)
        }
        #expect(out[999] == 0)
    }

    // MARK: The clock

    /// A frame hears about the clock a little late, by an amount that varies,
    /// so the smallest reading of a run is the one kept. A reading far from it
    /// is a new run, and a move by hand says so.
    @Test func theOffsetIsTheSmallestReadingOfARun() {
        var clock = PhoneSoundClock()
        let late = [0.0003, 0.0001, 0.0004, 0.00005, 0.0002]
        for (frame, delay) in late.enumerated() {
            let time = Double(frame) / 60
            clock.note(place: time, clock: time, host: 100 + time + delay)
        }
        #expect(abs((clock.offset ?? 0) - 100.00005) < 1e-9)
        #expect(abs(clock.frameStep - 1.0 / 60) < 1e-9)
        #expect(clock.holdAfter == 0.1)

        // The clock stood still for a third of a second: the place did not
        // move and the host's time did.
        clock.note(place: 5.0 / 60, clock: 5.0 / 60, host: 100 + 5.0 / 60 + 0.3)
        #expect(abs((clock.offset ?? 0) - 100.3) < 1e-9)

        let serial = clock.serial
        clock.restart()
        #expect(clock.offset == nil)
        #expect(clock.serial == serial + 1)

        // A sketch at five frames a second is given three of its own frames
        // before the sound holds.
        var slow = PhoneSoundClock()
        for frame in 0..<200 { slow.note(place: Double(frame) * 0.05, clock: Double(frame) * 0.05, host: 7) }
        #expect(abs(slow.holdAfter - 0.15) < 0.001)
    }

    // MARK: On the audio thread, with made-up times

    /// What a sketch at sixty frames a second says, for the block heard at
    /// `time`: the newest frame at or before it.
    static func target(heardAt time: Double, offset: Double, length: Double, serial: UInt64 = 0) -> PhoneSoundTarget {
        var target = PhoneSoundTarget()
        target.offset = offset
        target.seen = (time * 60).rounded(.down) / 60
        target.plays = true
        target.loops = false
        target.length = length
        target.serial = serial
        return target
    }

    /// The sound stops when the frames stop and carries on from the
    /// recording's place when they come back: held when the sketch is held.
    @Test func theSoundHoldsWhenTheFramesStop() {
        let seconds = 2.0
        let renderer = PhoneSoundRenderer(track: Self.ramp(seconds: seconds))
        let block = 480
        var out = [Float](repeating: 0, count: block)
        func run(from start: Double, to end: Double, offset: Double?, _ each: (Double, [Float]) -> Void) {
            var time = start
            while time < end - 1e-9 {
                if let offset { renderer.set(Self.target(heardAt: time, offset: offset, length: seconds)) }
                out.withUnsafeMutableBufferPointer { _ = renderer.render(into: $0.baseAddress!, count: block, hostTime: time) }
                each(time, out)
                time += Double(block) / Self.rate
            }
        }
        // Half a second of frames: each block is the recording at its time.
        run(from: 100, to: 100.5, offset: 100) { time, out in
            guard time > 100.02 else { return }
            #expect(abs(Self.place(ofRamp: out[0], seconds: seconds) - (time - 100)) < 0.0005)
        }
        // Then no frames for half a second: silence within the hold and a fade.
        run(from: 100.5, to: 101, offset: nil) { time, out in
            if time > 100.5 + 0.1 + 0.03 { #expect(out.allSatisfy { $0 == 0 }, "sound at \(time) with no frame") }
        }
        // The frames come back. The sketch's clock stood still meanwhile, so
        // the recording is where it was, and so is the sound.
        run(from: 101, to: 101.3, offset: 100.5) { time, out in
            guard time > 101.02 else { return }
            #expect(abs(Self.place(ofRamp: out[0], seconds: seconds) - (time - 100.5)) < 0.0005)
        }
        #expect(renderer.counts.jumps == 0)
        #expect(renderer.counts.stretches == 0)
    }

    /// A recording moved by hand takes its sound with it however small the
    /// move, where the same distance arrived at by drifting is stretched.
    @Test func aMoveByHandIsAJumpHoweverSmall() {
        let seconds = 2.0
        for byHand in [true, false] {
            let renderer = PhoneSoundRenderer(track: Self.ramp(seconds: seconds))
            let block = 480
            var out = [Float](repeating: 0, count: block)
            var time = 100.0
            for index in 0..<60 {
                // Twenty blocks in, the recording is ten milliseconds further on.
                let moved = index >= 20
                renderer.set(Self.target(heardAt: time, offset: moved ? 99.99 : 100, length: seconds,
                                         serial: moved && byHand ? 1 : 0))
                out.withUnsafeMutableBufferPointer { _ = renderer.render(into: $0.baseAddress!, count: block, hostTime: time) }
                if index == 25 {
                    let place = Self.place(ofRamp: out[0], seconds: seconds)
                    // Moved by hand it is there; drifting, it is still on its way.
                    #expect(abs(place - (time - (byHand ? 99.99 : 100))) < 0.0006)
                }
                time += Double(block) / Self.rate
            }
            #expect(renderer.counts.jumps == (byHand ? 1 : 0))
            #expect(renderer.counts.stretches == (byHand ? 0 : 1))
        }
    }

    // MARK: Written down for an export

    /// Steady play is one entry however long it lasts; a move, a pause, and a
    /// change of level each write one; and a clock that runs backward forgets
    /// what was written for the time ahead of it.
    @Test func steadyPlayIsOneEntry() {
        var map = PhoneSoundMap()
        func note(_ frame: Int, place: Double, plays: Bool = true, gain: Float = 1) {
            map.note(clock: Double(frame) / 60, place: place, plays: plays, loops: true, gain: gain)
        }
        for frame in 0..<600 { note(frame, place: 0.3 + Double(frame) / 60) }
        #expect(map.entries.count == 1)
        note(600, place: 1.0)                                   // moved
        for frame in 601..<700 { note(frame, place: 1.0 + Double(frame - 600) / 60) }
        #expect(map.entries.count == 2)
        for frame in 700..<760 { note(frame, place: 9, plays: false) }   // paused; the place is not read
        #expect(map.entries.count == 3)
        note(760, place: 2.5)                                   // playing again
        note(761, place: 2.5 + 1.0 / 60, gain: 0.5)             // quieter
        #expect(map.entries.count == 5)

        #expect(map.entry(at: 5).entry?.place == 0.3)
        #expect(map.entry(at: 5).next == 10)
        #expect(map.entry(at: 10).entry?.place == 1.0)
        #expect(map.entry(at: 12).entry?.plays == false)
        #expect(map.entry(at: 100).next == nil)

        // The sketch started over.
        note(0, place: 0)
        #expect(map.entries.count == 1)
        #expect(map.entries[0].place == 0)
    }
}

/// A recording's own sound: decoded where it was recorded, and carried into
/// an export at the place the recording stood on every frame.
///
/// The recordings are written here by the writer the phone runs, with clicks
/// at known times, and read back from the files an export writes. Nothing is
/// played: an export makes no sound, and the one test that drives a device
/// outside an export mutes it first, which is what keeps the sound output
/// shut.
extension PhoneMediaTests {
@MainActor
@Suite struct PhoneRecordingSoundTests {

    /// Plays a recording and does what a test asks on each frame.
    final class Player: Sketch {
        var device: PhoneDevice?
        var onFrame: ((Player) -> Void)?
        override var canvasSize: CanvasSize { .square(32) }
        override func setup() { device?.start() }
        override func draw() {
            background(.black)
            onFrame?(self)
        }
    }

    static func player(_ folder: URL) throws -> Player {
        let player = Player()
        player.device = PhoneDevice(playing: try PhoneRecording(folder: folder))
        return player
    }

    static func scratch(_ name: String) -> String {
        let folder = NSTemporaryDirectory() + "ollin-recording-sound-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder + "/" + name
    }

    /// The left channel of a sound file an export wrote.
    static func samples(of path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format,
                                                   frameCapacity: AVAudioFrameCount(max(file.length, 1))))
        try file.read(into: buffer)
        let data = try #require(buffer.floatChannelData)
        let count = Int(buffer.frameLength)
        if format.isInterleaved {
            let channels = Int(format.channelCount)
            return (0..<count).map { data[0][$0 * channels] }
        }
        return Array(UnsafeBufferPointer(start: data[0], count: count))
    }

    /// Where the clicks are: every place louder than `level`, one index for
    /// each run of loud samples (its loudest).
    static func clicks(in samples: [Float], above level: Float = 0.25) -> [Int] {
        var found: [Int] = []
        var index = 0
        while index < samples.count {
            guard abs(samples[index]) > level else { index += 1; continue }
            var best = index
            var end = index
            while end < samples.count, end - index < 200 {
                if abs(samples[end]) > abs(samples[best]) { best = end }
                end += 1
            }
            found.append(best)
            index = end
        }
        return found
    }

    static let rate = 44_100.0

    static func expectClicks(_ found: [Int], at times: [Double], within samples: Double = 1,
                             rate: Double = PhoneRecordingSoundTests.rate) {
        #expect(found.count == times.count, "found clicks at \(found.map { Double($0) / rate }), wanted \(times)")
        for (index, time) in zip(found, times) {
            #expect(abs(Double(index) - time * rate) <= samples,
                    "a click at \(Double(index) / rate) s, wanted at \(time) s")
        }
    }

    // MARK: Decoded

    /// The microphone starts a fifth of a second after the camera, as a
    /// phone's does. A click is decoded at the time it was recorded at: to the
    /// sample at the track's own rate, and within a quarter of a millisecond
    /// at another (the system's rate converter hands its output over nine
    /// samples early at 48 kHz, a fifth of a millisecond, measured here).
    @Test func aClickIsDecodedWhereItWasRecorded() async throws {
        let folder = try await SoundedRecording.write(
            named: "decoded", seconds: 2,
            sound: .clicks(at: [0.5, 1.25], length: 2, start: 0.2))
        defer { try? FileManager.default.removeItem(at: folder) }
        let recording = try PhoneRecording(folder: folder)
        #expect(recording.hasSound)
        let sound = try #require(recording.sound)
        for (rate, within) in [(44_100.0, 1.0), (48_000.0, 12.0)] {
            let track = try sound.decoded(at: rate).get()
            #expect(track.sampleRate == rate)
            let decoded = (0..<track.count).map { track.sample($0) }
            Self.expectClicks(Self.clicks(in: decoded), at: [0.5, 1.25], within: within, rate: rate)
            // Before the microphone started there is nothing.
            #expect(decoded[..<Int(0.19 * rate)].allSatisfy { abs($0) < 0.001 })
        }
    }

    // MARK: Exported

    /// The sound in an export is the recording's, at the recording's place:
    /// each click where it was recorded, and again a lap later, the loop
    /// started over on its sample with no click of its own at the seam.
    @Test func anExportCarriesTheSoundAtItsPlace() async throws {
        let folder = try await SoundedRecording.write(
            named: "export", seconds: 2, sound: .clicks(at: [0.5, 1.25], length: 2, start: 0.2))
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = Self.scratch("export.wav")
        let player = try Self.player(folder)
        try OllinApp.exportAudio(player, to: path, frames: 180, fps: 60)
        let samples = try Self.samples(of: path)
        #expect(samples.count == 3 * Int(Self.rate))
        // Sixty frames at thirty a second run two seconds with the last
        // frame's share, so the second lap's first click is at 2.5 s.
        Self.expectClicks(Self.clicks(in: samples), at: [0.5, 1.25, 2.5])
        // Around the seam there is the quiet tone and nothing louder.
        let seam = Int(2 * Self.rate)
        #expect(samples[(seam - 2000)..<(seam + 2000)].allSatisfy { abs($0) < 0.05 })
        #expect(player.device?.recording?.lastError == nil)
    }

    /// A seek moves the sound, a pause silences it, and play carries on from
    /// where the recording stood, each on the frame after the call, which is
    /// the frame the picture follows it on.
    @Test func aSeekAndAPauseAreHeardWhereTheyHappen() async throws {
        let folder = try await SoundedRecording.write(
            named: "moved", seconds: 2, sound: .clicks(at: [0.5, 1.25], length: 2))
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = Self.scratch("moved.wav")
        let player = try Self.player(folder)
        player.onFrame = { sketch in
            let recording = sketch.device?.recording
            switch sketch.frameCount - 1 {
            case 60: recording?.seek(to: 0.4)
            case 120: recording?.pause()
            case 150: recording?.play()
            default: break
            }
        }
        try OllinApp.exportAudio(player, to: path, frames: 240, fps: 60)
        let samples = try Self.samples(of: path)
        // Frame 61 is where the seek lands: the recording stands at 0.4 s
        // when the clock reads 61/60, so its clicks are 0.1 and 0.85 s later.
        let landed = 61.0 / 60
        // Paused on frame 120, it stood at 0.4 + (120 - 61)/60; playing again
        // from frame 151, it reaches its end and comes round to the first
        // click.
        let stood = 0.4 + 59.0 / 60
        let resumed = 151.0 / 60
        Self.expectClicks(Self.clicks(in: samples),
                          at: [0.5, landed + 0.1, landed + 0.85, resumed + (2 - stood) + 0.5])
        // Silent while paused, from the frame it was paused on, once the
        // fade is through.
        let quiet = Int((2 + 0.011) * Self.rate)..<Int(resumed * Self.rate)
        #expect(samples[quiet].allSatisfy { $0 == 0 })
    }

    /// The volume scales what the export carries, and a muted recording
    /// carries silence.
    @Test func volumeAndMuteReachTheExport() async throws {
        let folder = try await SoundedRecording.write(
            named: "level", seconds: 1, sound: .clicks(at: [0.5], length: 1))
        defer { try? FileManager.default.removeItem(at: folder) }
        func peak(_ configure: (PhoneRecording) -> Void) throws -> Float {
            let path = Self.scratch("level.wav")
            let player = try Self.player(folder)
            if let recording = player.device?.recording { configure(recording) }
            try OllinApp.exportAudio(player, to: path, frames: 60, fps: 60)
            return try Self.samples(of: path).map(abs).max() ?? 0
        }
        let full = try peak { _ in }
        let half = try peak { $0.volume = 0.5 }
        let muted = try peak { $0.isMuted = true }
        #expect(full > 0.4)
        #expect(abs(half - full / 2) < 0.01)
        #expect(muted == 0)

        // A level out of range is held inside it.
        let recording = try PhoneRecording(folder: folder)
        recording.volume = 3
        #expect(recording.volume == 1)
        recording.volume = -.infinity
        #expect(recording.volume == 0)
        recording.volume = .nan
        #expect(recording.volume == 1)
    }

    /// The sound goes into an exported video beside the picture, on its place.
    @Test func anExportedVideoCarriesTheSound() async throws {
        let folder = try await SoundedRecording.write(
            named: "video", seconds: 2, sound: .clicks(at: [0.5, 1.25], length: 2, start: 0.2))
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = Self.scratch("export.mp4")
        try OllinApp.exportVideo(try Self.player(folder), to: path, frames: 60, fps: 30)

        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first,
                                 "the exported video has no sound track")
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            AVNumberOfChannelsKey: 1, AVSampleRateKey: Self.rate,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var samples = [Float](repeating: 0, count: Int(2.2 * Self.rate))
        while let buffer = output.copyNextSampleBuffer() {
            let frames = CMSampleBufferGetNumSamples(buffer)
            guard frames > 0, let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let start = Int((CMSampleBufferGetPresentationTimeStamp(buffer).seconds * Self.rate).rounded())
            guard start >= 0, start + frames <= samples.count else { continue }
            samples.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: frames * 4,
                                               destination: raw.baseAddress! + start * 4)
            }
        }
        // Through one more encoding a click is still within a millisecond.
        Self.expectClicks(Self.clicks(in: samples), at: [0.5, 1.25], within: 0.001 * Self.rate)
    }

    // MARK: Nothing to carry

    /// A recording made without the microphone plays silent and gives an
    /// export no track of its own: the audio export refuses the sketch, and
    /// its video is written with a picture and nothing else.
    @Test func aRecordingWithNoSoundGivesAnExportNoTrack() async throws {
        let folder = try await SoundedRecording.write(named: "silent", seconds: 1, sound: nil)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recording = try PhoneRecording(folder: folder)
        #expect(!recording.hasSound)
        #expect(recording.sound == nil)

        let wav = Self.scratch("silent.wav")
        #expect(throws: ExportError.self) {
            try OllinApp.exportAudio(try Self.player(folder), to: wav, frames: 30, fps: 60)
        }
        #expect(!FileManager.default.fileExists(atPath: wav))

        let video = Self.scratch("silent.mp4")
        try OllinApp.exportVideo(try Self.player(folder), to: video, frames: 12, fps: 30)
        let asset = AVURLAsset(url: URL(fileURLWithPath: video))
        #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
    }

    /// A recording that says it has sound and holds none says so in a
    /// sentence, and the export is written silent rather than not at all.
    @Test func aRecordingWhoseSoundIsMissingSaysSo() async throws {
        let folder = try await SoundedRecording.write(named: "missing", seconds: 1, sound: nil)
        defer { try? FileManager.default.removeItem(at: folder) }
        let descriptionURL = folder.appendingPathComponent(PhoneRecordingFile.descriptionName)
        var description = try PhoneRecordingDescription.read(from: descriptionURL)
        description.hasSound = true
        try description.write(to: descriptionURL)

        let path = Self.scratch("missing.wav")
        let player = try Self.player(folder)
        #expect(player.device?.recording?.lastError == nil)
        try OllinApp.exportAudio(player, to: path, frames: 30, fps: 60)
        let samples = try Self.samples(of: path)
        #expect(samples.count == Int(Self.rate) / 2)
        #expect(samples.allSatisfy { $0 == 0 })
        let said = try #require(player.device?.recording?.lastError)
        #expect(said.contains("sound"))
    }

    /// A recording muted from the start never opens the sound output, and a
    /// device that was stopped says nothing more to it.
    @Test func aMutedRecordingOpensNoOutput() async throws {
        let folder = try await SoundedRecording.write(
            named: "muted", seconds: 1, sound: .clicks(at: [0.5], length: 1))
        defer { try? FileManager.default.removeItem(at: folder) }
        let recording = try PhoneRecording(folder: folder)
        recording.isMuted = true
        let device = PhoneDevice(playing: recording)
        device.start()
        for frame in 0..<30 { device.advance(to: Double(frame) / 60) }
        #expect(try #require(recording.sound).hasOutput == false)
        #expect(abs(recording.currentTime - 29.0 / 60) < 1e-9)
        device.stop()
        #expect(recording.lastError == nil)
    }

    // MARK: The output itself

    /// The Mac's own sound output, opened and followed for real, at a level
    /// nobody hears (80 dB down): the output opens within a second, the sound
    /// stays within five milliseconds of the recording's place through two
    /// laps, it is silent a moment after a pause and after the frames stop,
    /// and it is back on its place after a seek.
    ///
    /// Not part of the suite: it takes the sound output, which a test run on a
    /// shared machine should not. Run it by hand with `OLLIN_SOUND_LIVE` set.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OLLIN_SOUND_LIVE"] != nil,
                   "opens the Mac's sound output; run it by hand with OLLIN_SOUND_LIVE set"))
    func theOutputFollowsTheRecording() async throws {
        let folder = try await SoundedRecording.write(
            named: "live", seconds: 2, sound: .clicks(at: [0.5, 1.25], length: 2))
        defer { try? FileManager.default.removeItem(at: folder) }
        let recording = try PhoneRecording(folder: folder)
        recording.volume = 0.0001
        let device = PhoneDevice(playing: recording)
        device.start()
        let sound = try #require(recording.sound)
        let start = PhoneSoundRenderer.hostNow()
        func clock() -> Double { PhoneSoundRenderer.hostNow() - start }
        /// Frames at about sixty a second on the real clock, as a window's are.
        func frames(for seconds: Double, _ each: (Double) -> Void = { _ in }) async throws {
            let end = clock() + seconds
            while clock() < end {
                device.advance(to: clock())
                each(clock())
                try await Task.sleep(nanoseconds: 16_000_000)
            }
        }

        var opened: Double?
        var worst = 0.0, heard = 0
        try await frames(for: 5) { now in
            guard let report = sound.report else { return }
            if opened == nil { opened = now }
            if let distance = report.distance, let opened, now - opened > 0.3 {
                worst = max(worst, abs(distance))
                heard += 1
            }
        }
        let played = try #require(sound.report)
        print("the output opened \(opened ?? -1) s in; \(played.blocks) blocks; worst distance "
              + "\(worst * 1000) ms over \(heard) frames; \(played.jumps) jumps, \(played.stretches) stretches")
        #expect(recording.lastError == nil)
        #expect((opened ?? 9) < 1)
        #expect(heard > 150)
        #expect(worst < 0.005)
        // Two laps' ends were crossed, and nothing else moved it.
        #expect(played.jumps == 2)

        recording.pause()
        try await frames(for: 0.15)
        #expect(sound.report?.isSilent == true)

        recording.seek(to: 0.3)
        recording.play()
        var after = 0.0
        try await frames(for: 0.6) { now in
            if let distance = sound.report?.distance { after = abs(distance) }
        }
        #expect(sound.report?.isSilent == false)
        #expect(after < 0.005)

        // The frames stop, as when the sketch is held.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(sound.report?.isSilent == true)
    }
}
}
