import Foundation

/// Something that can hand the offline exporters a soundtrack.
///
/// The exporters drive a sketch on a fixed clock with no window and no
/// speakers, so anything that makes sound has to be able to make it again
/// afterwards, all at once, rather than as it goes. A source records what the
/// sketch asked for while the frames were being rendered, and is asked for the
/// result at the end.
///
/// The seam lives here rather than in the audio library because the core cannot
/// depend on a satellite, and the exporters are core. A sketch's sound sources
/// are found the same way its animated values are: by looking at what the
/// sketch is holding.
package protocol ExportAudioSource: AnyObject {
    /// Samples from wherever the last call stopped up to `seconds`, as
    /// interleaved stereo at `sampleRate`.
    ///
    /// Asked for as the frames are written rather than at the end, because a
    /// file being written a track at a time will not let one track run far
    /// ahead of another: the writer stops taking pictures until the sound
    /// catches up. So a source renders forward a little at a time, which it can
    /// do because everything asked for up to that moment has already been.
    func renderExportAudio(upTo seconds: Double, sampleRate: Double) -> [Float]

    /// Whether this source has any sound to hand over. One that has none is
    /// left out, so it does not give an export a silent track of its own. An
    /// instrument always has; something that plays a file's sound has it only
    /// when the file carries any.
    var hasSoundToExport: Bool { get }
}

package extension ExportAudioSource {
    var hasSoundToExport: Bool { true }
}

/// Something that starts notes, which the take transport can hold quiet while
/// it re-simulates frames that should pass unheard: a rewound scrub replaying
/// its way back up to a target, or a jump too long to listen through.
package protocol TransportMutable: AnyObject {
    /// While `true`, requests to start a new note are dropped. Releases and
    /// notes already sounding still apply, so the state a scrub lands on is
    /// the state the run had there.
    var transportMuted: Bool { get set }
}

public extension Sketch {
    /// The live sound makers this sketch is holding, found the way the export
    /// sources below are: by looking through what the sketch holds.
    internal func transportMutables() -> [TransportMutable] {
        heldObjects(of: (any TransportMutable).self)
    }

    /// The sound sources this sketch is holding, for the offline exporters.
    ///
    /// Found by looking through what the sketch holds, the same way eased and
    /// sprung values are found (`heldObjects(of:)`): a stored property, and an
    /// instrument inside a struct, an array, an optional, a dictionary, or an
    /// object of the sketch's own, so an instrument is picked up wherever the
    /// sketch's own structure keeps it, with nothing to declare.
    internal func exportAudioSources() -> [ExportAudioSource] {
        heldObjects(of: (any ExportAudioSource).self).filter(\.hasSoundToExport)
    }

    /// The next stretch of this sketch's soundtrack, mixed, up to `seconds`.
    ///
    /// Each source renders forward from wherever it stopped, so calling this as
    /// the frames go by produces one continuous soundtrack.
    internal func renderSoundtrack(
        upTo seconds: Double, sampleRate: Double, sources: [ExportAudioSource]
    ) -> [Float] {
        var mixed = [Float]()
        for source in sources {
            let samples = source.renderExportAudio(upTo: seconds, sampleRate: sampleRate)
            if mixed.count < samples.count {
                mixed.append(contentsOf: [Float](repeating: 0, count: samples.count - mixed.count))
            }
            for index in samples.indices { mixed[index] += samples[index] }
        }
        // Several instruments at once must not clip where one would not. The
        // whole soundtrack cannot be measured first, because it is being
        // written as it is made, so anything over is bent rather than cut: the
        // curve meets the straight part at the same slope, so there is no
        // corner to hear where it takes over.
        for index in mixed.indices where abs(mixed[index]) > 0.7 {
            let sign: Float = mixed[index] < 0 ? -1 : 1
            let over = (abs(mixed[index]) - 0.7) / 0.3
            mixed[index] = sign * (0.7 + 0.3 * Float(tanh(Double(over))))
        }
        return mixed
    }
}
