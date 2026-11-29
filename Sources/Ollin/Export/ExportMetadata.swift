import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Reproducibility metadata: every export carries the recipe to regenerate
// itself (the seeds, the current @Param values, the git commit of the working
// directory, and the frame/fps that produced it) as one compact JSON line.
// PNGs carry it in their text chunks (Software + Description), SVGs as a
// comment after the opening tag, PDFs in the document's Subject field, and
// videos as a QuickTime/MP4 description metadata item. GIF is the one format
// left out (it has no writable comment slot on this path).

/// The reproduction recipe captured from a sketch at export time. Assembled
/// after the sketch has run (so `setup()`-applied seeds and tuned parameter
/// values are in), serialized by `recipe`.
struct ExportMetadata {
    var randomSeed: Int?
    var noiseSeed: Int?
    var params: [(name: String, value: ParamStored)]
    var gitHash: String?
    /// The framework commit this binary was built from, with `-dirty` when it
    /// was built with changes no commit holds (`FrameworkCommit`); `nil` where
    /// it cannot be read.
    var frameworkHash: String? = nil
    /// The commit the framework's checkout stood at when the export ran, when
    /// that is another answer: the checkout moved on, or changed, after this
    /// binary was built. `nil` when the two agree, which is every run of a
    /// binary built from the checkout as it stands.
    var frameworkCheckout: String? = nil
    var frame: Int?
    var fps: Double?
    /// The ink names of a print-separation export, in print order; `nil`
    /// everywhere else.
    var inks: [String]? = nil
    /// The printing condition of a process-color plate export: the destination
    /// profile and the intent it was separated under, which are as much a part
    /// of reproducing those files as the seed is. `nil` everywhere else.
    var printingCondition: String? = nil
    /// The commit `--capture-source` wrote the uncommitted working tree into,
    /// so a `-dirty` run stays recoverable. `nil` when the flag was absent or
    /// the tree was already clean (`gitHash` is then the whole answer).
    var captureCommit: String? = nil
    /// The slow motion an export was written under. `nil` when the file plays
    /// at the rate the sketch ran, which is every other export. `fps` stays the
    /// rate the *clock* ran at either way, so a still re-renders from the
    /// recipe unchanged; the file itself plays at `fps / factor` under the
    /// drawn form, and at `fps` under the made one.
    var slowMotion: SlowMotion? = nil

    /// Draws per written frame with the clock held (`OllinApp.exportSettle`),
    /// read at capture time so every export path records it; 1 is the ordinary
    /// single draw and is left out of the recipe.
    var settle: Int = 1

    /// Moments averaged per written frame (`OllinApp.exportSubframes`) and the
    /// shutter they were spread across, read at capture time; 1 is the ordinary
    /// single draw and leaves both out of the recipe.
    var subframes: Int = 1
    var shutter: Double? = nil

    /// What the frame's path trace reported about itself, set by the exports a
    /// trace can reach (the still, the sequence, the video, the EXR) after their
    /// render; `nil` for a frame that was not traced, which leaves the recipe as
    /// it was. The settings reproduce the frame; the count reached is the
    /// frame's own account of what adaptive sampling spent.
    var pathTracing: PathTraceReport? = nil

    /// Capture the recipe from `sketch` as it stands: the last seeds applied,
    /// every `@Param`'s current value, and the working tree's git commit.
    @MainActor
    static func capture(from sketch: Sketch, frame: Int? = nil, fps: Double? = nil) -> ExportMetadata {
        ExportMetadata(randomSeed: sketch.recordedRandomSeed,
                       noiseSeed: sketch.recordedNoiseSeed,
                       params: sketch.parameters().map { ($0.name, $0.param.stored) },
                       gitHash: ExportMetadata.workingTreeHash,
                       frameworkHash: ExportMetadata.framework?.built,
                       frameworkCheckout: ExportMetadata.framework?.checkout,
                       frame: frame, fps: fps,
                       captureCommit: ExportMetadata.capturedCommit,
                       settle: OllinApp.exportSettle,
                       subframes: OllinApp.exportSubframes,
                       shutter: OllinApp.exportSubframes > 1 ? OllinApp.lastSubframeShutter : nil)
    }

    /// The recipe as one compact JSON line, e.g.
    /// `{"tool":"Ollin","seed":42,"params":{"radius":120},"git":"8167de3","frame":0,"fps":60}`.
    /// A single `seed` field appears when both generators share one (the
    /// `seed(_:)` path); separately-set seeds appear as `randomSeed`/`noiseSeed`.
    /// Field order is fixed so the same state always serializes identically.
    var recipe: String {
        var fields: [String] = ["\"tool\":\"Ollin\""]
        if let randomSeed, randomSeed == noiseSeed {
            fields.append("\"seed\":\(randomSeed)")
        } else {
            if let randomSeed { fields.append("\"randomSeed\":\(randomSeed)") }
            if let noiseSeed { fields.append("\"noiseSeed\":\(noiseSeed)") }
        }
        if !params.isEmpty {
            let entries = params.map { "\(jsonString($0.name)):\(jsonValue($0.value))" }
            fields.append("\"params\":{\(entries.joined(separator: ","))}")
        }
        if let inks, !inks.isEmpty {
            fields.append("\"inks\":[\(inks.map(jsonString).joined(separator: ","))]")
        }
        if let printingCondition {
            fields.append("\"printingCondition\":\(jsonString(printingCondition))")
        }
        if let gitHash { fields.append("\"git\":\(jsonString(gitHash))") }
        if let frameworkHash { fields.append("\"ollin\":\(jsonString(frameworkHash))") }
        if let frameworkCheckout { fields.append("\"ollinCheckout\":\(jsonString(frameworkCheckout))") }
        if let captureCommit { fields.append("\"capture\":\(jsonString(captureCommit))") }
        if let frame { fields.append("\"frame\":\(frame)") }
        if let fps { fields.append("\"fps\":\(jsonNumber(fps))") }
        if let slowMotion, slowMotion.isActive {
            fields.append("\"slowMotion\":\(jsonNumber(slowMotion.factor))")
            // Said only when it is true: every other export writes drawn frames,
            // and a file that holds pictures the sketch never drew has to say so
            // where the rest of its recipe is.
            if slowMotion.source == .made { fields.append("\"madeFrames\":true") }
        }
        // Said only when it changes the picture: a frame drawn several times with
        // the clock held is not the frame a single draw would give.
        if settle > 1 { fields.append("\"settle\":\(settle)") }
        // The same for a frame averaged over moments across its shutter: the
        // count and the shutter they spread over are both part of the picture.
        if subframes > 1 {
            fields.append("\"subframes\":\(subframes)")
            if let shutter { fields.append("\"shutter\":\(jsonNumber(shutter))") }
        }
        // A traced frame names what it was traced with, in the flags' own terms:
        // the sample count (the cap under adaptive sampling or a time budget), the
        // depth, the filter when it ran, and under adaptive sampling the noise it
        // stopped at, the minimum every pixel took, and the mean count the pixels
        // reached, to a tenth.
        if let pathTracing {
            let s = pathTracing.settings
            var traced = ["\"samples\":\(s.samplesPerPixel)", "\"depth\":\(s.maxDepth)"]
            if s.denoises { traced.append("\"denoised\":true") }
            if s.isAdaptive {
                traced.append("\"noise\":\(jsonNumber(s.noiseThreshold))")
                traced.append("\"minSamples\":\(pathTracing.minSamplesPerPixel)")
                if let mean = pathTracing.meanSamplesPerPixel {
                    traced.append("\"meanSamples\":\(jsonNumber((mean * 10).rounded() / 10))")
                }
            }
            // The bound on a bounce's light, and the share of the frame's light it
            // took, to a hundredth of a percent: the bias the flag accepts, written
            // down where the frame can be read against it.
            if s.isBounded {
                traced.append("\"clamp\":\(jsonNumber(s.maxBounceLight))")
                if let dropped = pathTracing.lightDropped {
                    traced.append("\"clampDropped\":\(jsonNumber((dropped * 10000).rounded() / 10000))")
                }
            }
            // The frames reused, and the mean count a pixel held once they were
            // carried in, to a tenth: a frame of a reusing sequence is a function of
            // the frames before it, and the recipe says so.
            if s.isReusing {
                traced.append("\"reuse\":\(s.reusedFrames)")
                if let carried = pathTracing.carriedSamplesPerPixel {
                    traced.append("\"carriedSamples\":\(jsonNumber((carried * 10).rounded() / 10))")
                }
            }
            // The time budget, and the count the clock let the frame reach: a
            // budgeted frame is a fixed render of that count, so it reproduces with
            // `--path-traced <reachedSamples>` in place of the budget.
            if s.isBudgeted {
                traced.append("\"seconds\":\(jsonNumber(s.secondsPerFrame))")
                if let reached = pathTracing.reachedSamplesPerPixel {
                    traced.append("\"reachedSamples\":\(reached)")
                }
            }
            fields.append("\"pathTraced\":{\(traced.joined(separator: ","))}")
        }
        return "{\(fields.joined(separator: ","))}"
    }

    /// The recipe for a contact sheet, which reproduces from its seed list
    /// rather than a single sketch state: any tile re-renders at full
    /// resolution with `--export --seed N` at the recorded frame.
    @MainActor
    static func sheetRecipe(seeds: [Int], frame: Int, fps: Double) -> String {
        var fields: [String] = ["\"tool\":\"Ollin\""]
        fields.append("\"seeds\":[\(seeds.map(String.init).joined(separator: ","))]")
        if let hash = workingTreeHash { fields.append("\"git\":\(jsonString(hash))") }
        fields += frameworkFields
        if let capture = capturedCommit { fields.append("\"capture\":\(jsonString(capture))") }
        fields.append("\"frame\":\(frame)")
        fields.append("\"fps\":\(jsonNumber(fps))")
        return "{\(fields.joined(separator: ","))}"
    }

    /// The recipe for a parameter sweep: the swept `@Param`'s name, its
    /// values, and the seed every tile was pinned to, so any tile re-renders
    /// at full resolution by setting that parameter at that seed.
    @MainActor
    static func sheetRecipe(sweep name: String, values: [Double], seed: Int,
                            frame: Int, fps: Double) -> String {
        var fields: [String] = ["\"tool\":\"Ollin\""]
        fields.append("\"sweep\":\(jsonString(name))")
        fields.append("\"values\":[\(values.map { jsonNumber($0) }.joined(separator: ","))]")
        fields.append("\"seed\":\(seed)")
        if let hash = workingTreeHash { fields.append("\"git\":\(jsonString(hash))") }
        fields += frameworkFields
        if let capture = capturedCommit { fields.append("\"capture\":\(jsonString(capture))") }
        fields.append("\"frame\":\(frame)")
        fields.append("\"fps\":\(jsonNumber(fps))")
        return "{\(fields.joined(separator: ","))}"
    }

    /// The short git commit of the process's working directory, with a
    /// `-dirty` suffix when the tree has uncommitted changes; `nil` outside a
    /// repository (or without git). Looked up once per process, so a sequence
    /// or video export reuses the answer for every frame.
    /// A phone or a tablet runs no other program, so there is nothing to ask
    /// and the field stays out of the metadata.
    static let workingTreeHash: String? = gitState(in: nil)

    /// The framework commit this binary was built from, read out of the
    /// directory this source file was compiled from: the checkout a sketch
    /// depends on by path, or the package checkout SwiftPM made for a
    /// dependency by URL, which sits at the tag's commit. A sketch that depends
    /// on the framework by path can change its frame with no change of its own,
    /// so its own commit alone does not reproduce a frame. The checkout may
    /// have moved on since the binary was linked, so this is not simply where
    /// the checkout stands (`FrameworkCommit` says how the two are told
    /// apart); `nil` when that directory is gone (a binary built elsewhere) or
    /// is not a repository. Looked up once per process.
    static let framework: FrameworkCommit? = {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
        guard FileManager.default.fileExists(atPath: directory),
              let linked = FrameworkCommit.linkDate else { return nil }
        return FrameworkCommit.read(in: directory, linked: linked)
    }()

    /// The framework's fields of a recipe: the commit the binary was built
    /// from, and the checkout's own beside it when that is another answer.
    private static var frameworkFields: [String] {
        guard let framework else { return [] }
        var fields = ["\"ollin\":\(jsonString(framework.built))"]
        if let checkout = framework.checkout { fields.append("\"ollinCheckout\":\(jsonString(checkout))") }
        return fields
    }

    /// The short git commit of `directory` (the process's working directory when
    /// nil), with a `-dirty` suffix when the tree has uncommitted changes; `nil`
    /// outside a repository (or without git). Looked up once per process, so a
    /// sequence or video export reuses the answer for every frame. A phone or a
    /// tablet runs no other program, so there is nothing to ask and the field
    /// stays out of the metadata.
    private static func gitState(in directory: String?) -> String? {
        #if os(macOS)
        guard let hash = FrameworkCommit.git(["rev-parse", "--short", "HEAD"], in: directory),
              !hash.isEmpty else { return nil }
        let dirty = FrameworkCommit.git(["status", "--porcelain"], in: directory).map { !$0.isEmpty } ?? false
        return dirty ? hash + "-dirty" : hash
        #else
        _ = directory
        return nil
        #endif
    }

    /// The commit `--capture-source` wrote the uncommitted working tree into,
    /// which turns the `-dirty` marker above from a dead end into something a
    /// reader can check out. `nil` when the flag was absent, when the run was
    /// outside a repository, or when the tree was already clean, since the
    /// commit is then `gitHash` itself.
    @MainActor
    static var capturedCommit: String? {
        guard let source = CaptureSource.current, source.isCapture else { return nil }
        return source.id
    }
}

// MARK: - Compact JSON encoding

/// A parameter value as a compact JSON value: numbers bare, composites as
/// arrays in their natural component order. A palette or ramp is an array of
/// those, one `[position, red, green, blue, alpha]` per color; the space a ramp
/// blends through is not part of the recipe. A curve is one `[x, y]` per point,
/// and a list of numbers the numbers themselves.
private func jsonValue(_ stored: ParamStored) -> String {
    switch stored {
    case .number(let v): return jsonNumber(v)
    case .boolean(let v): return v ? "true" : "false"
    case .option(let name): return jsonString(name)
    case .text(let text): return jsonString(text)
    case let .color(r, g, b, a): return jsonArray([r, g, b, a])
    case let .vector(x, y): return jsonArray([x, y])
    case let .vector3(x, y, z): return jsonArray([x, y, z])
    case let .rectangle(x, y, w, h): return jsonArray([x, y, w, h])
    case let .insets(top, right, bottom, left): return jsonArray([top, right, bottom, left])
    case let .range(lower, upper): return jsonArray([lower, upper])
    case let .colors(stops, _):
        let each = stops.map { jsonArray([$0.position, $0.red, $0.green, $0.blue, $0.alpha]) }
        return "[" + each.joined(separator: ",") + "]"
    case .curve(let points):
        return "[" + points.map { jsonArray([$0.x, $0.y]) }.joined(separator: ",") + "]"
    case .numbers(let values):
        return jsonArray(values)
    }
}

private func jsonArray(_ values: [Double]) -> String {
    "[" + values.map(jsonNumber).joined(separator: ",") + "]"
}

/// A whole number prints bare (`120`, not `120.0`); anything else uses Swift's
/// shortest round-trip form, so the recipe reads back exactly.
private func jsonNumber(_ value: Double) -> String {
    if value.isFinite, value.rounded() == value, abs(value) < 1e15 {
        return String(Int64(value))
    }
    return "\(value)"
}

private func jsonString(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case let c where c.value < 0x20: out += String(format: "\\u%04x", c.value)
        default: out.unicodeScalars.append(scalar)
        }
    }
    return out + "\""
}

// MARK: - PNG writing

extension OllinApp {
    /// Encode `image` as a PNG carrying the recipe in its text chunks (the
    /// `Software` and `Description` keywords) and write it to `path`. Returns
    /// `false` when encoding or writing fails.
    ///
    /// A float frame (a `.wide` or `.extended` sketch's) is written at sixteen
    /// bits a component in Display P3, clipped at white (`FrameBytes`); an
    /// 8-bit one goes in as it stands.
    static func writePNG(_ image: CGImage, to path: String, recipe: String?) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        var png: [CFString: Any] = [kCGImagePropertyPNGSoftware: "Ollin"]
        if let recipe { png[kCGImagePropertyPNGDescription] = recipe }
        let properties = [kCGImagePropertyPNGDictionary: png] as CFDictionary
        let written = image.bitmapInfo.contains(.floatComponents)
            ? FrameBytes.sixteenBit(image) ?? sixteenBitDisplayP3(image) ?? image : image
        CGImageDestinationAddImage(destination, written, properties)
        return CGImageDestinationFinalize(destination)
    }

    /// `image` at sixteen bits a component in Display P3, through Core
    /// Graphics: the form for a float image a caller built in some other
    /// layout than the renderer's. Handed a float image as it stands, the PNG
    /// encoder writes eight bits under a linear profile, which leaves the dark
    /// end a handful of codes. A see-through image keeps its coverage, which
    /// the encoder writes out as straight alpha.
    private static func sixteenBitDisplayP3(_ image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let alpha: CGImageAlphaInfo = image.carriesAlpha ? .premultipliedLast : .noneSkipLast
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 16, bytesPerRow: 0, space: space,
                                      bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.clear(rect)
        context.draw(image, in: rect)
        return context.makeImage()
    }
}
