import AVFoundation
import CoreGraphics
import Foundation
import VideoToolbox

/// The codec a video export encodes with.
///
/// `h264` is the share-anywhere default: every player, browser, and chat app
/// decodes it. `hevc` is noticeably better quality per byte (a good first
/// switch when a file needs to be smaller) at a small compatibility cost on
/// old players. The two ProRes profiles are mastering codecs — visually
/// lossless and an order of magnitude larger, meant for an edit timeline or a
/// later re-encode, not for posting — and they require a `.mov` container.
public enum VideoCodec: String, CaseIterable, Sendable {
    case h264
    case hevc
    /// HEVC with an alpha channel beside the picture: the codec that keeps a
    /// see-through canvas (`background(.clear)`) see-through in a file a
    /// compositing or VJ program layers over something else. Plays where HEVC
    /// plays; a player that ignores the alpha shows the picture over black.
    case hevcWithAlpha
    case proRes422
    /// ProRes 4444 carries alpha too, losslessly: the mastering choice for a
    /// transparent clip bound for an edit timeline.
    case proRes4444

    /// The CLI spelling is matched case-insensitively, so `--codec prores422`
    /// and `--codec ProRes422` both land here.
    public init?(flag: String) {
        let lowered = flag.lowercased()
        guard let match = VideoCodec.allCases.first(where: { $0.rawValue.lowercased() == lowered }) else {
            return nil
        }
        self = match
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .h264: .h264
        case .hevc: .hevc
        case .hevcWithAlpha: .hevcWithAlpha
        case .proRes422: .proRes422
        case .proRes4444: .proRes4444
        }
    }

    /// ProRes only fits the QuickTime container; H.264/HEVC fit `.mp4` too.
    var requiresQuickTime: Bool {
        switch self {
        case .proRes422, .proRes4444: true
        case .h264, .hevc, .hevcWithAlpha: false
        }
    }

    /// Whether the file keeps an alpha channel. A transparent canvas exported
    /// through any other codec is composited over black, which is what the
    /// window shows for it too.
    public var carriesAlpha: Bool {
        switch self {
        case .hevcWithAlpha, .proRes4444: true
        case .h264, .hevc, .proRes422: false
        }
    }
}

extension CVPixelBuffer {
    /// Say the buffer's color is premultiplied by its alpha, which is how the
    /// frames are drawn, so an encoder that keeps alpha writes that into the
    /// file and a player composites the clip as the canvas composited it.
    func markPremultipliedAlpha() {
        CVBufferSetAttachment(self, kCVImageBufferAlphaChannelModeKey,
                              kCVImageBufferAlphaChannelMode_PremultipliedAlpha, .shouldPropagate)
    }
}

extension CGImage {
    /// Whether the image's alpha is real coverage (a transparent canvas) rather
    /// than a skipped byte. A frame with alpha is drawn into a cleared buffer,
    /// since a pooled pixel buffer still holds the frame it carried last.
    var carriesAlpha: Bool {
        switch alphaInfo {
        case .premultipliedFirst, .premultipliedLast, .first, .last: true
        case .none, .noneSkipFirst, .noneSkipLast, .alphaOnly: false
        @unknown default: false
        }
    }
}

public extension OllinApp {

    /// Render `sketch` headlessly and encode it straight to a video file — one
    /// command from an animated sketch to something you can post. Same
    /// deterministic fixed-timestep drive as `exportSequence` (a slow render
    /// still plays back smooth at `fps`), with the encoding folded in so no
    /// external tool is needed.
    ///
    /// The container comes from the path's extension (`.mp4`/`.m4v` or `.mov`).
    /// `bitsPerSecond` sets the average bitrate — the file-size dial: a 1080²
    /// clip looks clean around 10–15 Mbps in `h264` and ~60% of that in `hevc`;
    /// omit it for the encoder's own (generous) default. `encodeQuality` (0…1) is
    /// constant-quality rate control instead of a bitrate — supported by the
    /// Apple-silicon hardware encoder only, so on an Intel Mac use
    /// `bitsPerSecond`. ProRes takes neither (it's effectively a fixed,
    /// very high rate).
    ///
    /// `skipSeconds` runs the sketch that long before capture starts, so a
    /// stateful sketch settles into motion first. For a *reproducible* clip,
    /// seed the sketch (`seed(…)` in `setup()`).
    ///
    /// Throws `ExportError` when the clip cannot be made: a path or codec the
    /// writer does not take, a frame that does not draw, or an encoder that
    /// refuses a frame or cannot finish the file. A file stopped partway is
    /// removed, so what is left at `path` is always a whole clip.
    static func exportVideo(_ sketch: Sketch, to path: String,
                            frames: Int, fps: FrameRate = 60,
                            codec: VideoCodec = .h264,
                            bitsPerSecond: Int? = nil,
                            encodeQuality: Double? = nil,
                            renderQuality: RenderQuality = .detail,
                            skipSeconds: Double = 0,
                            slowMotion: SlowMotion? = nil) throws {
        guard frames > 0 else {
            throw ExportError(.unsupported, path: path,
                              problem: "asks for \(frames) frames, and a clip needs at least one")
        }
        let rate = fps
        let fps = rate.framesPerSecond
        // `frames` is what the file holds either way. Under slow motion the
        // sketch's own clock is a different rate, and the recipe carries that
        // one, so a still re-renders from it unchanged.
        let motion = (slowMotion?.isActive ?? false) ? slowMotion : nil
        let clock = motion?.clockRate(playingAt: fps) ?? fps

        let fileType: AVFileType
        switch (path as NSString).pathExtension.lowercased() {
        case "mov": fileType = .mov
        case "mp4", "m4v":
            guard !codec.requiresQuickTime else {
                throw ExportError(.unsupported, path: path,
                                  problem: "\(codec.rawValue) needs a QuickTime container; use a .mov path")
            }
            fileType = .mp4
        case let ext:
            throw ExportError(.unsupported, path: path,
                              problem: "'.\(ext)' is not a video extension; use .mp4, .m4v, or .mov")
        }

        var quality = encodeQuality
        if quality != nil {
            #if arch(arm64)
            if bitsPerSecond != nil {
                print("Ollin: quality and bitrate are alternative rate controls; using quality")
            }
            #else
            throw ExportError(.unsupported, path: path,
                              problem: "constant-quality encoding needs the Apple-silicon video encoder; set a bitrate instead on this Mac")
            #endif
        }
        if codec.requiresQuickTime, bitsPerSecond != nil || quality != nil {
            print("Ollin: ProRes sets its own rate; ignoring bitrate/quality")
            quality = nil
        }

        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        } catch {
            throw ExportError(.unwritable, path: path, problem: "the video writer could not be made: \(error.localizedDescription)")
        }

        // What the sketch asked to carry out decides how the track is tagged and
        // what the encoder is handed. An `extended` sketch is written as HDR10:
        // Rec. 2020 primaries, PQ transfer, ten bits per component, with the
        // frames PQ-encoded on the GPU rather than converted here.
        let output = sketch.colorOutput
        var codec = codec
        if output == .extended, codec == .h264 {
            print("Ollin: HDR needs ten bits per component, which h264 here does not carry; using hevc")
            codec = .hevc
        }
        if output == .extended, codec == .hevcWithAlpha {
            print("Ollin: an HDR clip carries no alpha channel; using hevc")
            codec = .hevc
        }
        let colorProperties: [String: Any]
        switch output {
        case .standard:
            // The canvas is sRGB-encoded; tag the track Rec. 709 (the video
            // convention for those bytes) so players show it as rendered.
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        case .wide:
            // Wider primaries, same standard-range curve: the P3-D65 tagging
            // every wide-gamut SDR clip uses.
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        case .extended:
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        }

        let size = sketch.canvasSizeForRun()
        var settings: [String: Any] = [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: colorProperties,
        ]
        if !codec.requiresQuickTime {
            var compression: [String: Any] = [AVVideoExpectedSourceFrameRateKey: fps]
            if let quality {
                compression[AVVideoQualityKey] = quality
            } else if let bitsPerSecond {
                compression[AVVideoAverageBitRateKey] = bitsPerSecond
            }
            if output == .extended, codec == .hevc {
                // Ten-bit HEVC, and let the encoder work out the mastering
                // display and content light level the file declares from the
                // frames it is given.
                compression[kVTCompressionPropertyKey_ProfileLevel as String] =
                    kVTProfileLevel_HEVC_Main10_AutoLevel
                compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] =
                    kVTHDRMetadataInsertionMode_Auto
            }
            settings[AVVideoCompressionPropertiesKey] = compression
        }

        // An exact integer clock at any rate: frame k presents at k·tick/timescale,
        // on the fraction the rate is (k·1001/30000 for NTSC, k·1000/60000 for 60).
        let (timescale, tick) = rate.mediaClock
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        // The track keeps the rate's own clock; left to the writer it picks a
        // default the fractional rates do not sit on, and NTSC's 1001/30000
        // lands on 1/30.
        input.mediaTimeScale = timescale
        // HDR frames arrive as half-float PQ codes straight from the present
        // pass, so they are handed over as they are; everything else goes
        // through Core Graphics into an 8-bit buffer.
        let sourceFormat = output == .extended
            ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: sourceFormat,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
        ])
        writer.add(input)

        print("Ollin: exporting \(frames) frames at \(Int(fps)) fps → \(path) (\(size.width)×\(size.height), \(codec.rawValue))")
        if let motion { print(motion.note(written: frames, fps: fps)) }
        // Anything that stops the export from here on takes the half-written
        // file with it, and any sound it had started, so the next export
        // starts clean and `path` never holds a clip that ends early.
        var isComplete = false
        defer { if !isComplete { abandon(writer, at: url) } }
        let elapsed = try renderFrames(sketch, frames: frames, fps: fps, skipSeconds: skipSeconds,
                                   quality: renderQuality,
                                   encoding: output == .extended ? .pqRec2020 : nil,
                                   slowMotion: motion, for: path) { frame, index in
            if index == 0 {
                // Writing starts on the first frame, after the sketch has run
                // `setup()`, so the reproduction recipe can carry the seed it
                // applied there (writer metadata must be set before writing).
                var meta = ExportMetadata.capture(from: sketch, fps: clock)
                meta.slowMotion = motion
                // The file has one recipe, written before its second frame exists,
                // so it carries the trace's settings and not a count reached, which
                // is one frame's figure and not the file's.
                meta.pathTracing = frame.pathTrace
                meta.pathTracing?.meanSamplesPerPixel = nil
                meta.pathTracing?.reachedSamplesPerPixel = nil
                meta.pathTracing?.secondsTraced = nil
                let recipe = meta.recipe
                let description = AVMutableMetadataItem()
                description.identifier = .commonIdentifierDescription
                description.value = recipe as NSString
                let software = AVMutableMetadataItem()
                software.identifier = .commonIdentifierSoftware
                software.value = "Ollin" as NSString
                writer.metadata = [description, software]
                // Declared before writing starts, and after `setup()` has run,
                // so an instrument made there is found.
                prepareSoundtrack(for: sketch, writer: writer, skipSeconds: skipSeconds,
                                  clock: motion?.clockRate(playingAt: fps) ?? fps)
                guard writer.startWriting() else {
                    throw ExportError(.unwritable, path: path, frame: 0, problem: "the video writer would not start: "
                                      + (writer.error?.localizedDescription ?? "no reason given"))
                }
                writer.startSession(atSourceTime: .zero)
            }
            // Bounded, because a wedged writer never says so: it simply never
            // becomes ready again, and an export that hangs is worse than one
            // that says what went wrong.
            var videoWait = 0
            // The sound that goes with this frame, written before the picture
            // so the audio track never lags the video track. It cannot go any
            // further ahead than this: the notes for the next frame have not
            // been asked for yet.
            pumpSoundtrack(for: sketch, frame: index)
            while !input.isReadyForMoreMediaData {
                usleep(1000)
                videoWait += 1
                guard videoWait < 30_000 else {
                    throw ExportError(.unwritable, path: path, frame: index,
                                      problem: "the video writer stopped taking frames at frame \(index): "
                                          + (writer.error?.localizedDescription ?? "no reason given"))
                }
            }
            guard let pool = adaptor.pixelBufferPool else {
                throw ExportError(.unwritable, path: path, frame: index,
                                  problem: "the video encoder refused the settings: "
                                      + (writer.error?.localizedDescription ?? "no reason given"))
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard let buffer = pixelBuffer else {
                throw ExportError(.unwritable, path: path, frame: index,
                                  problem: "no buffer could be made for frame \(index)")
            }
            if output == .extended {
                // Already PQ-encoded Rec. 2020 half-floats: say so on the buffer
                // and copy them in row by row (the pool's stride is its own).
                CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                                      kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                                      kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                                      kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    let destinationStride = CVPixelBufferGetBytesPerRow(buffer)
                    let rowBytes = min(frame.bytesPerRow, destinationStride)
                    for y in 0..<size.height {
                        base.advanced(by: y * destinationStride)
                            .copyMemory(from: frame.pixels.advanced(by: y * frame.bytesPerRow),
                                        byteCount: rowBytes)
                    }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
            } else if output == .wide {
                if index == 0, frame.transparent, !codec.carriesAlpha {
                    print("Ollin: the canvas is see-through and \(codec.rawValue) keeps no alpha channel; the file shows it over black (--codec hevcWithAlpha or proRes4444 keeps it)")
                }
                // A wide-gamut frame is half floats in linear Display P3, so the
                // colors it named outside sRGB are still in it; it is quantized
                // into the buffer here, with the 8-bit present's dither, rather
                // than by a color conversion that rounds a gradient into bands.
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    FrameBytes.fillEightBit(base, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                            fromHalf: frame.pixels, sourceBytesPerRow: frame.bytesPerRow,
                                            width: size.width, height: size.height, hasAlpha: frame.transparent)
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                if frame.transparent { buffer.markPremultipliedAlpha() }
            } else {
                guard let cgImage = frame.image else {
                    throw ExportError(.unrendered, path: path, frame: index,
                                      problem: "frame \(index) did not read back from the GPU")
                }
                if index == 0, frame.transparent, !codec.carriesAlpha {
                    print("Ollin: the canvas is see-through and \(codec.rawValue) keeps no alpha channel; the file shows it over black (--codec hevcWithAlpha or proRes4444 keeps it)")
                }
                // A standard frame takes the sRGB path it always did. Its bytes
                // are already dithered 8-bit, so drawing them copies them.
                let space = CGColorSpace(name: CGColorSpace.sRGB)!
                CVPixelBufferLockBaseAddress(buffer, [])
                if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                           width: size.width, height: size.height,
                                           bitsPerComponent: 8,
                                           bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                           space: space,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                               | CGBitmapInfo.byteOrder32Little.rawValue) {
                    let rect = CGRect(x: 0, y: 0, width: size.width, height: size.height)
                    if cgImage.carriesAlpha { context.clear(rect) }
                    context.draw(cgImage, in: rect)
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                if cgImage.carriesAlpha { buffer.markPremultipliedAlpha() }
            }
            let time = CMTime(value: Int64(index) * tick, timescale: timescale)
            // A planted refusal is not appended at all, which is how a refused
            // frame looks from here: the writer said no.
            if index == plantedVideoRefusal || !adaptor.append(buffer, withPresentationTime: time) {
                throw ExportError(.unwritable, path: path, frame: index,
                                  problem: "the encoder refused frame \(index): "
                                      + (writer.error?.localizedDescription ?? "no reason given"))
            }
        }

        input.markAsFinished()
        // The sound the sketch made while those frames were being drawn. A
        // sketch that holds nothing that makes sound declared no track, so
        // it writes exactly the file it wrote before.
        finishSoundtrack(for: sketch, frames: frames)
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else {
            throw ExportError(.unwritable, path: path, problem: "the file could not be finished: "
                              + (writer.error?.localizedDescription ?? "no reason given"))
        }
        isComplete = true
        print(String(format: "Ollin: exported %d frames in %.1fs → %@ (%.1f MB)",
                     frames, elapsed, path, fileSizeMB(of: path)))
    }

    /// Render `sketch` headlessly and write an animated GIF that loops forever.
    /// The right framing is short loops at modest sizes: GIF is palette-limited
    /// (256 colors) and heavy per second next to video, so for anything long or
    /// subtle, `exportVideo` is the better tool. `width` downscales the output
    /// (height follows the canvas aspect); the canvas size is used as-is when
    /// omitted. Frames go into the file as they are drawn (`GIFWriter`), so the
    /// memory of a run does not move with its length; `palette` picks one table
    /// shared by every frame or one chosen per frame.
    ///
    /// GIF stores each frame's delay in whole centiseconds, so the achievable
    /// rates are 50, 33.3, 25, 20, … fps. The requested `fps` is quantized to
    /// the closest achievable rate and the sketch's fixed timestep runs at
    /// *that* rate, so motion plays back at true speed and the clip keeps its
    /// requested duration (the frame count is rescaled to match).
    ///
    /// Throws `ExportError` when the file cannot be made or a frame does not
    /// draw; a file stopped partway is removed.
    static func exportGIF(_ sketch: Sketch, to path: String,
                          frames: Int, fps: FrameRate = 25,
                          width targetWidth: Int? = nil,
                          skipSeconds: Double = 0,
                          renderQuality: RenderQuality = .detail,
                          slowMotion: SlowMotion? = nil,
                          palette: GIFWriter.Palette = .shared) throws {
        guard frames > 0 else {
            throw ExportError(.unsupported, path: path,
                              problem: "asks for \(frames) frames, and a GIF needs at least one")
        }
        let fps = fps.framesPerSecond
        let motion = (slowMotion?.isActive ?? false) ? slowMotion : nil

        let delay = Double(max(2, Int((100 / fps).rounded()))) / 100   // decoders clamp delays under 2cs
        let effectiveFPS = 1 / delay
        let effectiveFrames = max(1, Int((Double(frames) / fps * effectiveFPS).rounded()))
        if abs(effectiveFPS - fps) > 0.01 {
            print(String(format: "Ollin: GIF delays are whole centiseconds, so this renders at %.3g fps (closest to %g)",
                         effectiveFPS, fps))
        }

        let size = sketch.canvasSizeForRun()
        let outWidth = targetWidth ?? size.width
        let outHeight = max(1, Int((Double(size.height) * Double(outWidth) / Double(size.width)).rounded()))

        let writer: GIFWriter
        do {
            writer = try GIFWriter(path: path, width: outWidth, height: outHeight, palette: palette)
        } catch {
            throw ExportError(.unwritable, path: path, problem: "the GIF writer could not be made: \(error)")
        }
        var isComplete = false
        defer { if !isComplete { try? FileManager.default.removeItem(atPath: path) } }

        print("Ollin: exporting \(effectiveFrames) frames at \(Int(effectiveFPS.rounded())) fps → \(path) (\(outWidth)×\(outHeight), gif)")
        if let motion { print(motion.note(written: effectiveFrames, fps: effectiveFPS)) }
        let elapsed = try renderFrames(sketch, frames: effectiveFrames, fps: effectiveFPS,
                                       skipSeconds: skipSeconds, quality: renderQuality,
                                       slowMotion: motion, for: path) { rendered, index in
            guard let cgImage = rendered.image else {
                throw ExportError(.unrendered, path: path, frame: index,
                                  problem: "frame \(index) did not read back from the GPU")
            }
            // The writer draws the frame into its own size, so `--gif-width`
            // is the same call as the canvas size.
            do {
                try writer.append(cgImage, delay: delay)
            } catch {
                throw ExportError(.unwritable, path: path, frame: index,
                                  problem: "frame \(index) could not be written: \(error)")
            }
        }
        do {
            try writer.finish()
        } catch {
            throw ExportError(.unwritable, path: path, problem: "the file could not be finished: \(error)")
        }
        isComplete = true
        print(String(format: "Ollin: exported %d frames in %.1fs → %@ (%.1f MB)",
                     effectiveFrames, elapsed, path, fileSizeMB(of: path)))
    }

    /// Stops a video writer that will not be finished and removes what it
    /// wrote, with the sound it had started, so a failed export leaves no
    /// partial clip behind and the next export begins with nothing pending.
    internal static func abandon(_ writer: AVAssetWriter, at url: URL) {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
        abandonSoundtrack()
    }

    private static func fileSizeMB(of path: String) -> Double {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return Double(attributes?[.size] as? Int ?? 0) / 1_000_000
    }
}

// MARK: - Sound

extension OllinApp {
    /// Makes room in the file for the sketch's own sound.
    ///
    /// Called once the sketch has run `setup()` and before the writer starts,
    /// because a track has to be declared before anything is written and an
    /// instrument may have been made in `setup()`. Whether there is anything to
    /// play is not known yet: that is decided while the frames are drawn.
    ///
    /// `skipSeconds` of the sketch's own clock run before the first written
    /// frame, and `clock` is the rate that clock steps at (finer than the file's
    /// under slow motion). The notes are written down against that clock, so
    /// the track is pumped in it: the skipped stretch is rendered and dropped
    /// before the first frame's sound, and under slow motion the track follows
    /// the sketch's time rather than the file's, since a slowed sound would
    /// need a stretch the exporter does not do.
    static func prepareSoundtrack(for sketch: Sketch, writer: AVAssetWriter,
                                  skipSeconds: Double, clock: Double) {
        pendingSoundtrack = nil
        soundtrackSources = sketch.exportAudioSources()
        soundtrackWritten = 0
        soundtrackSkip = max(0, skipSeconds)
        soundtrackClock = clock
        soundtrackDroppedSkip = false
        guard !soundtrackSources.isEmpty else { return }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: soundtrackSampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .audio) else {
            print("Ollin: this container cannot carry the sketch's sound; writing it silent")
            return
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        // Realtime, deliberately, and not because the data is. A file-paced
        // input is interleaved in chunks of about a second, and the writer
        // holds every other track until the lagging one has delivered its
        // chunk. The sound cannot run a second ahead of the picture, because
        // the notes for those frames have not been asked for yet, so the
        // writer would hold the picture forever, about a second in. A realtime
        // input is exempt from that gating: the writer takes what arrives when
        // it arrives, at the cost of a less tidily interleaved file.
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        pendingSoundtrack = input
    }

    /// Writes the sound the sketch has made so far, up to `seconds`.
    ///
    /// Called after each frame rather than at the end, because a writer will
    /// not let one track run far ahead of another: it stops taking pictures
    /// until the sound catches up, and an export that looks like a hang is what
    /// that turns into. Everything the sketch asked for up to this moment has
    /// already been asked for, so there is always something to render.
    static func pumpSoundtrack(for sketch: Sketch, frame index: Int) {
        pumpSoundtrack(for: sketch, upTo: soundtrackSkip + Double(index + 1) / soundtrackClock)
    }

    /// Writes the sound up to `seconds` of the sketch's clock. The skipped
    /// stretch goes first and is dropped.
    static func pumpSoundtrack(for sketch: Sketch, upTo seconds: Double) {
        guard let input = pendingSoundtrack else { return }
        if !soundtrackDroppedSkip {
            soundtrackDroppedSkip = true
            if soundtrackSkip > 0 {
                _ = sketch.renderSoundtrack(upTo: soundtrackSkip, sampleRate: soundtrackSampleRate,
                                            sources: soundtrackSources)
            }
        }
        let samples = sketch.renderSoundtrack(upTo: seconds, sampleRate: soundtrackSampleRate,
                                              sources: soundtrackSources)
        guard !samples.isEmpty else { return }
        append(samples, to: input)
    }

    /// Lets go of a track that will never be finished.
    static func abandonSoundtrack() {
        pendingSoundtrack = nil
        soundtrackSources = []
        soundtrackWritten = 0
    }

    /// Finishes the track once the last frame is in.
    static func finishSoundtrack(for sketch: Sketch, frames: Int) {
        guard let input = pendingSoundtrack else { return }
        pumpSoundtrack(for: sketch, upTo: soundtrackSkip + Double(frames) / soundtrackClock)
        input.markAsFinished()
        pendingSoundtrack = nil
        soundtrackSources = []
    }

    private static func append(_ samples: [Float], to input: AVAssetWriterInput) {
        let sampleRate = soundtrackSampleRate
        // Float pairs, one per frame, exactly as the mixer left them. The
        // encoder is handed uncompressed samples and does the compressing.
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        ) == noErr, let format else {
            print("Ollin: could not describe the sketch's sound; writing it silent")
            return
        }

        let framesPerBlock = 4096
        let totalFrames = samples.count / 2
        var written = 0
        while written < totalFrames {
            // Bounded, because a writer that has stopped accepting data never
            // says so: it simply never becomes ready again, and an export that
            // hangs is worse than one that says what went wrong.
            var waited = 0
            while !input.isReadyForMoreMediaData, waited < 5000 {
                usleep(1000)
                waited += 1
            }
            guard input.isReadyForMoreMediaData else {
                print("Ollin: the writer stopped taking sound; the picture is unaffected")
                return
            }

            let count = min(framesPerBlock, totalFrames - written)
            let bytes = count * 8
            guard let block = malloc(bytes) else { return }
            samples.withUnsafeBufferPointer { source in
                block.copyMemory(from: source.baseAddress! + written * 2, byteCount: bytes)
            }

            var blockBuffer: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: block, blockLength: bytes,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &blockBuffer
            ) == noErr, let blockBuffer else {
                free(block)
                return
            }

            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                presentationTimeStamp: CMTime(value: Int64(soundtrackWritten + written),
                                              timescale: CMTimeScale(sampleRate)),
                decodeTimeStamp: .invalid
            )
            var sampleSize = 8
            var sampleBuffer: CMSampleBuffer?
            guard CMSampleBufferCreate(
                allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            ) == noErr, let sampleBuffer else { return }

            guard input.append(sampleBuffer) else {
                print("Ollin: the encoder refused the sketch's sound; the picture is unaffected")
                return
            }
            written += count
        }
        soundtrackWritten += totalFrames
    }

    static let soundtrackSampleRate = 44100.0

    /// The written frame the video export treats as refused by the encoder,
    /// when a test plants one: the failure a hardware encoder can hand an
    /// export at any frame, made to happen on the frame the test names.
    /// Nothing is planted in a normal run.
    package nonisolated(unsafe) static var plantedVideoRefusal: Int?

    /// The audio track being filled as the frames go in, what is filling it,
    /// and how far it has got.
    nonisolated(unsafe) private static var pendingSoundtrack: AVAssetWriterInput?
    nonisolated(unsafe) private static var soundtrackSources: [ExportAudioSource] = []
    nonisolated(unsafe) private static var soundtrackWritten = 0
    nonisolated(unsafe) private static var soundtrackSkip = 0.0
    nonisolated(unsafe) private static var soundtrackClock = 60.0
    nonisolated(unsafe) private static var soundtrackDroppedSkip = false
}
