import Foundation
import simd

/// What a sketch asked to read off a layer this frame. The renderer fills the
/// request inside the frame's own command buffer and hands the bytes back once
/// the GPU is done, so a read never waits on the GPU: what a call returns is
/// the frame before's answer to the same call.
struct LayerReadbackRequest {
    /// What is read: the layer's pixels, or the average tone of each cell of a
    /// grid over it (the glyph mosaic's reduction).
    enum Kind: Hashable {
        case pixels
        case cells(columns: Int, rows: Int)

        /// The call a web export names when it stops on this read.
        var callName: String {
            switch self {
            case .pixels: return "RenderTarget.snapshot() (a layer read back to the CPU)"
            case .cells: return "glyphMosaic of a layer (a layer read back to the CPU)"
            }
        }
    }

    let target: RenderTarget
    let kind: Kind
    /// Who asked, twice over: the layer itself, and the call it was asked by.
    /// The answer is kept for both.
    let askers: [LayerReadbackAsker]
}

/// Where in a sketch a read was asked for: the file, the line, and the column
/// of the call, which a sketch's `snapshot()` hands over without writing them.
struct LayerReadbackSite: Hashable {
    let file: String
    let line: UInt
    let column: UInt

    /// The glyph mosaic's own read of a layer, which every mosaic shares: its
    /// reads are told apart by their turn in the frame.
    static let mosaic = LayerReadbackSite(file: "glyph mosaic", line: 0, column: 0)
}

/// Who asked for a read, so the answer finds the same asker a frame later.
///
/// There are two, and every read is both. A layer is itself across frames when
/// the sketch keeps it, so it can be answered as itself: by its own serial,
/// never by an address another layer may take. A layer made anew every frame
/// is a new object each time, and nothing of it lasts to the next frame but the
/// place in the sketch that reads it: the same call, on the same turn.
enum LayerReadbackAsker: Hashable {
    /// This layer, this kind of read, and which of the layer's reads of that
    /// kind in the frame, from zero.
    case layer(serial: UInt64, kind: LayerReadbackRequest.Kind, call: Int)
    /// This call in the sketch, on this turn of it in the frame (from zero),
    /// for this kind of read.
    case call(site: LayerReadbackSite, turn: Int, kind: LayerReadbackRequest.Kind)
}

/// What the drawer keeps for one asker that has asked on every frame since
/// some frame: when that began, and the latest answer the GPU has handed back
/// with the frame that asked for it.
struct LayerReadbackRecord {
    var since: Int
    /// For a call: whether the layer that asked there last was made before the
    /// frame it asked in, which is a layer the sketch keeps. What such a layer
    /// asked is its own, and a layer made anew does not take it over.
    var askedByAKeptLayer = false
    var answer: (result: LayerReadbackResult, frame: Int)?
}

/// One answer, as it came back from the frame before: the pixels as an `Image`
/// for `.pixels`, the cell averages for `.cells`, each the premultiplied color
/// as the present pass stores it (tone-mapped, sRGB-encoded) with its coverage
/// beside it.
struct LayerReadbackResult {
    let kind: LayerReadbackRequest.Kind
    let pixelWidth: Int
    let pixelHeight: Int
    let image: Image?
    let cells: [SIMD4<Float>]?
}

extension Drawer {

    /// Ask for `kind` off `target` this frame and return what the same asker got
    /// the frame before, at the same pixel size.
    ///
    /// A layer made in an earlier frame is answered by its own earlier asks and
    /// nothing else. A layer made this frame is answered by the same call of
    /// the frame before (`site`, on the same turn), when that call's layer was
    /// made in its own frame too. `nil` when there is no answer from inside the
    /// unbroken run of asks: the first frame, the frame after one that did not
    /// ask, a layer the frame before did not fill, a run started over.
    func requestLayerReadback(of target: RenderTarget, _ kind: LayerReadbackRequest.Kind,
                              site: LayerReadbackSite) -> LayerReadbackResult? {
        var layerCall = 0, turn = 0
        for earlier in layerReadbacks where earlier.kind == kind {
            for asker in earlier.askers {
                switch asker {
                case let .layer(serial, _, _): if serial == target.serial { layerCall += 1 }
                case let .call(asked, _, _): if asked == site { turn += 1 }
                }
            }
        }
        let own = LayerReadbackAsker.layer(serial: target.serial, kind: kind, call: layerCall)
        let call = LayerReadbackAsker.call(site: site, turn: turn, kind: kind)
        layerReadbacks.append(LayerReadbackRequest(target: target, kind: kind, askers: [own, call]))

        // What is kept under each name, as the frame before left it.
        let ownBefore = layerReadbackRecords[own]
        let callBefore = layerReadbackRecords[call]
        let madeNow = target.madeInFrame == frameSerial
        layerReadbackRecords[own] = ownBefore ?? LayerReadbackRecord(since: frameSerial)
        var callRecord = callBefore ?? LayerReadbackRecord(since: frameSerial)
        callRecord.askedByAKeptLayer = !madeNow
        layerReadbackRecords[call] = callRecord

        // A layer that asked the frame before is answered as itself. One made
        // this frame has no earlier ask of its own, and takes the call's, unless
        // a layer the sketch keeps asked there last: that answer is that layer's.
        let record: LayerReadbackRecord?
        if let ownBefore {
            record = ownBefore
        } else if madeNow, let callBefore, !callBefore.askedByAKeptLayer {
            record = callBefore
        } else {
            record = nil
        }
        guard let record, let answer = record.answer, answer.frame >= record.since,
              answer.result.pixelWidth == target.pixelWidth, answer.result.pixelHeight == target.pixelHeight
        else { return nil }
        return answer.result
    }

    /// One read come back from the GPU: `result` is what `asker` asked for in
    /// `frame`, or nil when the frame filled nothing to read. Kept when the
    /// asker has gone on asking since; a read that came back empty takes away
    /// the older answer it replaces. A read the run before asked lands on a
    /// frame count from before this run's first ask, and is turned away by it.
    func deliverLayerReadback(_ result: LayerReadbackResult?, to asker: LayerReadbackAsker,
                              askedIn frame: Int) {
        guard var record = layerReadbackRecords[asker], frame >= record.since else { return }
        // Reads land in the order their frames were drawn; one that does not
        // is older than what is kept, and stays out.
        if let kept = record.answer, kept.frame > frame { return }
        record.answer = result.map { ($0, frame) }
        layerReadbackRecords[asker] = record
    }

    /// The frame is over. A read answers from the frame before, so an asker
    /// this frame did not hear from ends its run of asks, and what is kept for
    /// it is let go: an answer two frames old is no answer.
    func closeLayerReadbacks() {
        guard !layerReadbackRecords.isEmpty else { return }
        var asked = Set<LayerReadbackAsker>()
        for request in layerReadbacks { asked.formUnion(request.askers) }
        layerReadbackRecords = layerReadbackRecords.filter { asked.contains($0.key) }
    }

    /// Whether the sketch asked to read any layer back this frame. A headless
    /// drive then renders every frame rather than only the one it keeps, since
    /// a read answers from the frame before.
    var readsLayersBack: Bool { !layerReadbacks.isEmpty }

    /// Whether this frame's picture builds on a frame before it on the GPU: a
    /// canvas that is kept, a layer that keeps its picture, a read that answers
    /// from the frame before. A drive that writes only some of the frames it
    /// draws renders every one of them when this is so, and asks nothing else.
    var buildsOnTheFrameBefore: Bool { accumulates || usesFeedback || readsLayersBack }
}

public extension RenderTarget {

    /// The layer's pixels on the CPU, as drawn the frame before: an `Image` with
    /// CPU pixels, so everything that reads a picture (`SlitScan.append`, a
    /// dither, a stipple, `image[x, y]`) can read what the sketch draws.
    ///
    /// Calling it asks for this frame's pixels and returns the frame before's.
    /// The read is a copy of the layer into a shared buffer inside the frame's
    /// own command buffer, handed over once the GPU has finished that frame, so
    /// the render loop never waits for it. In the window the answer is one
    /// frame old, or older when the GPU is behind. In an export every frame is
    /// rendered and read in turn, so the answer is exactly the frame before.
    /// `nil` on the first frame, and for a layer nothing was drawn into.
    ///
    /// The pixels are the layer as it would be shown: tone-mapped, sRGB-encoded,
    /// with the layer's coverage as alpha. The answer is the same layer's. A
    /// layer the sketch keeps is answered as itself, by its own earlier calls.
    /// A layer made anew every frame is a new object each time, so it is
    /// answered by the same call of the frame before: the same line of the
    /// sketch, on the same turn there (a call in a loop is answered by its turn
    /// in the loop). `file`, `line`, and `column` say where the call is
    /// written, and are never passed by hand. A frame that does not call it, or
    /// draws nothing into the layer, breaks the chain: the call after it
    /// returns `nil` again.
    ///
    /// ```swift
    /// let scene = makeRenderTarget()
    /// withTarget(scene) { drawMovingShapes() }
    /// if let picture = scene.snapshot() {     // last frame's pixels
    ///     history.append(picture)              // a CPU slit scan of the sketch's own drawing
    /// }
    /// ```
    ///
    /// A web page export stops at a sketch that reads a layer back, and names
    /// the call.
    func snapshot(file: StaticString = #fileID, line: UInt = #line, column: UInt = #column) -> Image? {
        drawer?.requestLayerReadback(of: self, .pixels,
                                     site: LayerReadbackSite(file: "\(file)", line: line, column: column))?.image
    }
}
