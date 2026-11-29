import Foundation
import Testing
@testable import Ollin
@testable import OllinAudio

/// An export has no speakers and no clock, so an instrument writes its notes
/// down instead and renders them at the end. What is checked here is that the
/// sound lands where the picture asked for it, that it comes out the same way
/// twice, and that an instrument that made no sound renders silence.
@Suite(.serialized) struct SoundExportTests {

    static let sampleRate = 44100.0

    /// Runs a body with the sketch pretending to be exported, the way the
    /// offline drivers do.
    @MainActor
    private func exporting(_ body: () -> Void) {
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        body()
    }

    /// Plays notes on an instrument at given times, as an export would.
    @MainActor
    private func record(
        _ synth: Synth, notes: [(at: Double, pitch: Double, length: Double)],
        seconds: Double, fps: Double = 60
    ) -> [Float] {
        exporting {
            var pending = notes.sorted { $0.at < $1.at }
            let frame = 1 / fps
            var elapsed = 0.0
            while elapsed < seconds {
                while let next = pending.first, next.at <= elapsed {
                    synth.play(Pitch(next.pitch), velocity: 0.9, for: next.length)
                    pending.removeFirst()
                }
                synth.advance(by: frame)
                elapsed += frame
            }
        }
        return synth.renderExportAudio(upTo: seconds, sampleRate: Self.sampleRate)
    }

    private func rms(_ samples: ArraySlice<Float>) -> Double {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
            .squareRoot()
    }

    // MARK: - What it produces

    @MainActor
    @Test func aSketchThatPlayedNothingExportsNothing() {
        let synth = Synth(.pluck)
        // Nothing was asked for during the frames, so the instrument has no
        // notes written down, and what it renders into the soundtrack is
        // silence. (The exporter declares a track for every instrument a
        // sketch holds, played or not, since a track has to exist before the
        // first frame is written; what this instrument puts on it is nothing.)
        #expect(!synth.hasExportAudio)
        let samples = record(synth, notes: [], seconds: 1)
        #expect(samples.allSatisfy { $0 == 0 }, "an instrument that played nothing rendered sound")
    }

    @MainActor
    @Test func theSoundtrackIsExactlyAsLongAsThePicture() {
        let synth = Synth(.bell)
        let samples = record(synth, notes: [(at: 0.1, pitch: 60, length: 0.4)], seconds: 2)
        #expect(synth.hasExportAudio)
        // Interleaved stereo, so two numbers a frame.
        #expect(samples.count == Int(2 * Self.sampleRate)  * 2)
        #expect(samples.contains { abs($0) > 0.02 })
    }

    /// A note asked for during a frame has to land where that frame is. The
    /// twin is the same note asked for later.
    @MainActor
    @Test func aNoteLandsWhereTheFrameThatAskedForItDoes() {
        let early = record(Synth(.stab), notes: [(at: 0.1, pitch: 72, length: 0.2)], seconds: 1.5)
        let late = record(Synth(.stab), notes: [(at: 1.0, pitch: 72, length: 0.2)], seconds: 1.5)

        func loudness(_ samples: [Float], from: Double, to: Double) -> Double {
            let start = Int(from * Self.sampleRate) * 2
            let end = min(samples.count, Int(to * Self.sampleRate) * 2)
            guard end > start else { return 0 }
            return rms(samples[start..<end])
        }

        // Each is loud in its own window and quiet in the other's.
        #expect(loudness(early, from: 0.12, to: 0.3) > 20 * loudness(early, from: 1.02, to: 1.2))
        #expect(loudness(late, from: 1.02, to: 1.2) > 20 * loudness(late, from: 0.12, to: 0.3))
        // And nothing is heard before either was asked for.
        #expect(loudness(early, from: 0, to: 0.09) < 0.002)
        #expect(loudness(late, from: 0, to: 0.9) < 0.002)
    }

    /// The whole point of the renderer having no clock: the same sketch renders
    /// the same soundtrack, so an exported file can be exported again.
    @MainActor
    @Test func thesameNotesRenderToTheSameSoundtrackEveryTime() {
        let notes: [(at: Double, pitch: Double, length: Double)] = [
            (0.05, 60, 0.3), (0.4, 64, 0.3), (0.75, 67, 0.5), (0.75, 71, 0.5),
        ]
        let once = record(Synth(.pluck), notes: notes, seconds: 1.6)
        let again = record(Synth(.pluck), notes: notes, seconds: 1.6)
        #expect(once == again)
        #expect(once.contains { abs($0) > 0.02 })
    }

    /// The rate the file is written at is not the rate the hardware happens to
    /// be running at, so a note's length has to survive the change.
    @MainActor
    @Test func aNotesLengthSurvivesADifferentSampleRate() {
        let synth = Synth(.stab)
        _ = record(synth, notes: [(at: 0.05, pitch: 60, length: 0.5)], seconds: 1.2)

        for rate in [22050.0, 44100.0, 48000.0] {
            let fresh = Synth(.stab)
            fresh.recorded = synth.recorded
            let samples = fresh.renderExportAudio(upTo: 1.2, sampleRate: rate)
            #expect(samples.count == Int(1.2 * rate) * 2, "at \(rate)")
            // Sounding in the middle of the note and gone well after its end.
            let inside = rms(samples[(Int(0.3 * rate) * 2)..<(Int(0.45 * rate) * 2)])
            let after = rms(samples[(Int(1.0 * rate) * 2)..<(Int(1.15 * rate) * 2)])
            #expect(inside > 20 * after, "at \(rate): \(inside) then \(after)")
        }
    }

    /// Nothing is written down when a sketch is simply running, so the live
    /// path is untouched.
    @MainActor
    @Test func nothingIsWrittenDownWhenTheSketchIsJustRunning() {
        let synth = Synth(.pluck)
        synth.advance(by: 1)          // outside an export, this does nothing
        #expect(synth.exportClock == 0)
        // Playing outside an export would start the engine, which a test
        // should not do, so only the clock is checked here.
        #expect(!synth.isRecordingForExport)
    }

    // MARK: - The sketch's side

    @MainActor
    @Test func aSketchFindsTheInstrumentsItIsHolding() {
        let sketch = TwoInstruments()
        #expect(sketch.exportAudioSources().count == 2)
        // Nothing played, so the track it renders is silence rather than music.
        let quiet = sketch.renderSoundtrack(upTo: 0.2, sampleRate: Self.sampleRate,
                                            sources: sketch.exportAudioSources())
        #expect(quiet.allSatisfy { abs($0) < 1e-6 })
    }

    /// Two instruments at once are mixed, and the mix is brought down rather
    /// than reshaped if it would clip.
    @MainActor
    @Test func severalInstrumentsAreMixedWithoutClipping() {
        let sketch = TwoInstruments()
        exporting {
            for _ in 0..<60 {
                sketch.bass.advance(by: 1.0 / 60)
                sketch.lead.advance(by: 1.0 / 60)
            }
            sketch.bass.play(36, velocity: 1, for: 1)
            sketch.lead.play(72, velocity: 1, for: 1)
        }
        let mixed = sketch.renderSoundtrack(upTo: 2, sampleRate: Self.sampleRate,
                                            sources: sketch.exportAudioSources())
        #expect(mixed.count == Int(2 * Self.sampleRate) * 2)
        #expect(mixed.allSatisfy { abs($0) <= 1.0 })
        #expect(mixed.contains { abs($0) > 0.05 })
    }

    @MainActor
    final class TwoInstruments: Sketch {
        let bass = Synth(.bass)
        let lead = Synth(.bell)
    }

    // MARK: - A grain cloud

    @MainActor
    @Test func aCloudReachesTheExportInTwoChannels() throws {
        let synth = Synth(Voice(granular: GrainCloud(size: 0.05, density: 60,
                                                     position: 0.4, positionJitter: 0.05,
                                                     speed: 0, panSpread: 1),
                                envelope: .sustained, gain: 0.9))
        synth.grainSource = try #require(GrainSource.builtIn)
        let samples = record(synth, notes: [(at: 0.1, pitch: 60, length: 1.2)], seconds: 1.6)
        #expect(samples.contains { abs($0) > 0.02 }, "the cloud is in the file")

        // The two channels are not one stream: grains thrown to the sides land
        // on the sides, all the way through an export.
        let left = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
        let right = stride(from: 1, to: samples.count, by: 2).map { samples[$0] }
        #expect(left != right)
        var gap = [Float]()
        for index in left.indices { gap.append(left[index] - right[index]) }
        #expect(rms(gap[...]) > 0.2 * rms(left[...]), "and audibly so")
    }

    @MainActor
    @Test func aDragMadeWhileTheFramesWentByIsInTheFile() throws {
        // A scrub is a control rather than a note, so it has to be written
        // down as the frames go by or an exported drag comes out frozen.
        let bar = try #require(GrainSource.builtIn)
        func exported(dragging: Bool) -> [Float] {
            let synth = Synth(Voice(granular: GrainCloud(size: 0.05, density: 70,
                                                         positionJitter: 0.004, speed: 0),
                                    envelope: .sustained, gain: 0.9))
            synth.grainSource = bar
            exporting {
                synth.play(60, velocity: 0.9, for: 1.4)
                for frame in 0..<90 {
                    if dragging { synth.grainScrub = Double(frame) / 90 * 0.7 }
                    synth.advance(by: 1.0 / 60)
                }
            }
            return synth.renderExportAudio(upTo: 1.5, sampleRate: Self.sampleRate)
        }
        let still = exported(dragging: false)
        let dragged = exported(dragging: true)
        #expect(still.count == dragged.count)
        #expect(still != dragged, "the drag is in the file")
        #expect(dragged.contains { abs($0) > 0.02 })
    }

    // MARK: - A control moved while the frames went by

    /// One bowed note held for the whole file, with whatever is done to the
    /// instrument before the export begins and on each frame of it.
    @MainActor
    private func bowed(before: (Synth) -> Void = { _ in },
                       eachFrame: (Synth, Int) -> Void = { _, _ in }) -> [Float] {
        let synth = Synth(.violin)
        before(synth)
        exporting {
            synth.play(55, velocity: 0.9, for: 1.4)
            for frame in 0..<90 {
                eachFrame(synth, frame)
                synth.advance(by: 1.0 / 60)
            }
        }
        return synth.renderExportAudio(upTo: 1.5, sampleRate: Self.sampleRate)
    }

    /// The samples of an interleaved file between two times.
    private func span(_ samples: [Float], _ from: Double, _ to: Double) -> ArraySlice<Float> {
        samples[(Int(from * Self.sampleRate) * 2) ..< (Int(to * Self.sampleRate) * 2)]
    }

    @MainActor
    @Test func aBowEasedOffWhileTheFramesWentByIsInTheFile() {
        // The pressure is a control rather than a note: the live renderer reads
        // it once a block from a word the sketch writes, so unless each move is
        // written down the export plays the whole note at one pressure.
        let held = bowed()
        let eased = bowed(eachFrame: { synth, frame in synth.pressure = frame < 45 ? 1 : 0.25 })
        #expect(held.count == eased.count)
        // Up to the frame that eased it (0.75 s) the two are one performance.
        #expect(span(held, 0, 0.7) == span(eased, 0, 0.7), "the bow moved before the sketch moved it")
        // After it the lighter bow is the quieter one.
        let after = rms(span(eased, 1.0, 1.3)), full = rms(span(held, 1.0, 1.3))
        #expect(full > 0.01)
        #expect(after < 0.8 * full, "the eased bow reads \(after) against \(full) held")
    }

    @MainActor
    @Test func thePressureAnExportBeginsWithIsTheOneItPlaysAt() {
        // Set once before the export and never moved: no move was written
        // down, so the export's own renderer has to be handed it.
        let full = bowed()
        let light = bowed(before: { $0.pressure = 0.25 })
        #expect(rms(span(light, 0.5, 1.3)) < 0.8 * rms(span(full, 0.5, 1.3)),
                "a bow set light before the export played at full pressure")
        // And it is the same file as setting it on the first frame.
        let lightFromTheFirstFrame = bowed(eachFrame: { synth, frame in if frame == 0 { synth.pressure = 0.25 } })
        #expect(light == lightFromTheFirstFrame)
        // Moved later, the export opens at the pressure it began with.
        let late = bowed(before: { $0.pressure = 0.25 },
                         eachFrame: { synth, frame in if frame == 60 { synth.pressure = 1 } })
        #expect(span(late, 0, 0.9) == span(light, 0, 0.9), "the opening took the later pressure")
        #expect(rms(span(late, 1.15, 1.35)) > 1.2 * rms(span(light, 1.15, 1.35)))
    }

    @MainActor
    @Test func aFadeMadeWhileTheFramesWentByIsInTheFile() {
        // The level is the same kind of control. Faded frame by frame, the
        // file starts near the full level and ends near silence; rendered at
        // one level, whichever the instrument held when its soundtrack was
        // asked for, it would be quiet from its first sample.
        let level = bowed()
        let faded = bowed(eachFrame: { synth, frame in synth.gain = 0.7 * (1 - Double(frame) / 90) })
        let head = rms(span(faded, 0.2, 0.4)) / rms(span(level, 0.2, 0.4))
        let tail = rms(span(faded, 1.15, 1.35)) / rms(span(level, 1.15, 1.35))
        #expect(head > 0.6, "the head of the fade reads \(head) of the level file")
        #expect(tail < 0.35, "the tail of the fade reads \(tail) of the level file")
    }

    @MainActor
    @Test func aChainSettingMovedWhileTheFramesWentByIsInTheFile() {
        // An effect's setting is the third control of the kind. The export's
        // own chain is built once, from the list as it stands when the
        // soundtrack is asked for, so a setting moved at a frame has to be
        // written down to land at that frame.
        func exported(deepening: Bool) -> [Float] {
            let synth = Synth(.violin)
            synth.effects = [.tremolo(Tremolo(rate: 9, depth: 0))]
            exporting {
                synth.play(55, velocity: 0.9, for: 1.4)
                for frame in 0..<90 {
                    if deepening, frame == 45 { synth.effects = [.tremolo(Tremolo(rate: 9, depth: 1))] }
                    synth.advance(by: 1.0 / 60)
                }
            }
            return synth.renderExportAudio(upTo: 1.5, sampleRate: Self.sampleRate)
        }
        let steady = exported(deepening: false)
        let deepened = exported(deepening: true)
        #expect(steady.contains { abs($0) > 0.02 })
        #expect(span(steady, 0, 0.7) == span(deepened, 0, 0.7), "the tremolo deepened before the sketch deepened it")
        #expect(span(steady, 0.9, 1.3) != span(deepened, 0.9, 1.3), "the deeper tremolo never reached the file")
    }
}
