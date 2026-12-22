// Drawer, the image half: drawImage and the textured-quad batch emission,
// tint state application, and the image vertex layout.

import Foundation
import simd
import COllinShaders

extension Drawer {
    // MARK: Images

    /// Draw `image` into `rect` (sketch space), stretched to fit. The image follows
    /// the transform stack like everything else, so `translate`/`rotate`/`scale`
    /// move and warp it. Recorded as one textured quad in a batch it shares with
    /// the draws of the same picture right before it, so it composites in draw
    /// order with the shapes around it. A zero-area rect or a
    /// non-uploadable image draws nothing.
    ///
    /// `source` names the part of the image to read, in `0...1` of its own width
    /// and height, measured from the top-left however the image is stored: the
    /// vertical flip a texture may carry is applied after the crop, so a caller
    /// works in picture coordinates and never in texture ones. The default reads
    /// all of it, and a negative width or height reads the part from its other
    /// side, which draws it mirrored. A crop is how `.cover` shows a rectangle's worth of a picture
    /// without a clip pass, and it costs nothing: the quad is the same quad.
    ///
    /// `keepsToSource` holds every read inside `source` (see
    /// `GeometryBatch.imageHold`): what a sprite on a sheet wants, where the
    /// texels past the crop belong to another picture. A crop of one picture
    /// leaves it off, since there the picture simply continues.
    func drawImage(_ image: Image, in rect: Rectangle,
                   source: Rectangle = Rectangle(x: 0, y: 0, width: 1, height: 1),
                   keepsToSource: Bool = false) {
        guard rect.width > 0, rect.height > 0, image.width > 0, image.height > 0 else { return }
        if let recorder = svgRecorder {
            // A layer's picture is the drawing the frame made into it, which a
            // vector file can hold; any other picture is raster and has no
            // place in one.
            if !recordVectorLayer(image, in: rect, source: source) { recorder.skippedImages += 1 }
            return
        }
        let x0 = Float(rect.x), y0 = Float(rect.y)
        let x1 = Float(rect.x + rect.width), y1 = Float(rect.y + rect.height)
        // The four corners with their UVs: (0,0) top-left … (1,1) bottom-right.
        // A CPU-decoded texture's origin is top-left and sketch space is y-down, so
        // uv.y and screen y run the same way — no flip. A vertically-flipped image
        // (a GL/Syphon-origin texture) swaps the top and bottom V so it lands upright.
        let uLeft = Float(source.x), uRight = Float(source.x + source.width)
        let top = Float(source.y), bottom = Float(source.y + source.height)
        let (vTop, vBot): (Float, Float) = image.flipsVertically ? (1 - top, 1 - bottom)
                                                                : (top, bottom)
        let tint = tintColor?.simd4 ?? SIMD4<Float>(1, 1, 1, 1)   // nil tint = the image unchanged
        let tl = imageVertex(x0, y0, uLeft, vTop, tint)
        let tr = imageVertex(x1, y0, uRight, vTop, tint)
        let br = imageVertex(x1, y1, uRight, vBot, tint)
        let bl = imageVertex(x0, y1, uLeft, vBot, tint)
        // The order is the run's contract: six vertices a quad, the first and
        // the third its opposite corners (see `heldPart(of:)`).
        let quad = [tl, tr, br, tl, br, bl]
        beginImageBatch(image, part: keepsToSource ? Drawer.heldPart(of: quad[...]) : nil,
                        nearest: imageSamplingMode == .nearest,
                        texelRate: Drawer.texelRate(of: quad[...], width: image.width, height: image.height))
        // Symmetry replicas extend this same batch (one texture, many quads).
        let first = imageVertices.count
        replicated { imageVertices.append(contentsOf: quad) }
        // A fold is the turn carried through the transform in force, so under
        // a transform that stretches one way a copy can be squeezed more than
        // the quad it copies: each copy is measured for itself.
        var copy = first + 6
        while copy + 6 <= imageVertices.count {
            let rate = Drawer.texelRate(of: imageVertices[copy ..< copy + 6], width: image.width, height: image.height)
            if rate > batches[batches.count - 1].imageTexelRate { batches[batches.count - 1].imageTexelRate = rate }
            copy += 6
        }
    }

    /// The part of the texture one quad of an image run reads, as
    /// `minU, minV, maxU, maxV`: the box of its first and third vertices, which
    /// are opposite corners of the quad. The vertex stage works out the same box
    /// for a run whose quads each read a part of their own
    /// (`ollin_image_run_vertex`), and the page's recorder calls this one.
    static func heldPart(of quad: ArraySlice<OllinImageVertex>) -> SIMD4<Float> {
        let a = quad[quad.startIndex].uv, b = quad[quad.startIndex + 2].uv
        return SIMD4(min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y))
    }

    /// The most texels of a `width` by `height` picture one quad of an image
    /// run lands on a canvas unit, along the direction it is most squeezed in.
    ///
    /// The quad's corners are already in canvas units and its uvs say what part
    /// of the picture it reads, so the two give the map from a step on the
    /// canvas to a step in texels. A step can be taken in any direction, and the
    /// most texels any of them crosses is the larger of the map's two
    /// stretches (its larger singular value): the picture is read small
    /// wherever that is more than one texel to a pixel. A quad squeezed along
    /// one side only, or sheared flat, is read small along that direction
    /// however large it is along the other, and the measure does not change
    /// when the quad is turned or mirrored. A quad with no area draws nothing
    /// and asks for nothing.
    static func texelRate(of quad: ArraySlice<OllinImageVertex>, width: Int, height: Int) -> Float {
        let tl = quad[quad.startIndex], tr = quad[quad.startIndex + 1], bl = quad[quad.startIndex + 5]
        // The canvas vectors the picture's two sides lie along, and the texels
        // each of them spans.
        let a = tr.position - tl.position, b = bl.position - tl.position
        let across = abs(tr.uv.x - tl.uv.x) * Float(width)
        let down = abs(bl.uv.y - tl.uv.y) * Float(height)
        let area = a.x * b.y - a.y * b.x
        guard abs(area) > 1e-12, across.isFinite, down.isFinite else { return 0 }
        // Texels per canvas unit: the texel spans times the inverse of [a b].
        let m00 = across * b.y / area, m01 = -across * b.x / area
        let m10 = -down * a.y / area, m11 = down * a.x / area
        let sum = m00 * m00 + m01 * m01 + m10 * m10 + m11 * m11
        let det = m00 * m11 - m01 * m10
        let rate = ((sum + max(0, sum * sum - 4 * det * det).squareRoot()) / 2).squareRoot()
        return rate.isFinite ? rate : .infinity
    }

    /// The layer whose own drawing stands for `target`'s picture in a vector
    /// file, and whether it is that picture exactly: a drawn layer is itself; a
    /// filter's or a combine's result is the layer it was made from, without
    /// what the pass did to it; a generated pattern, a simulation, or a
    /// carrier has no drawing behind it.
    private func vectorSource(of target: RenderTarget) -> (layer: RenderTarget, isExact: Bool)? {
        var layer = target
        var isExact = true
        // A chain of passes is as long as the sketch wrote it; walk it flat.
        while true {
            if layer.isCarrier { return nil }
            switch layer.origin {
            case .geometry, .feedback: return (layer, isExact)
            case let .filter(input, _): layer = input; isExact = false
            case let .combine(base, _, _): layer = base; isExact = false
            case .generator, .simField, .ocean, .accumulate: return nil
            }
        }
    }

    /// Record a layer drawn onto the surface a vector export is recording:
    /// where its own coordinates land, the rectangle it shows through, its
    /// opacity, and its blend. The layer's drawing is filled in when the frame
    /// has ended (`resolvedLayers`), so it holds everything the frame draws
    /// into the layer, as the picture on the canvas does. `false` when the
    /// image is no layer with a drawing behind it.
    private func recordVectorLayer(_ image: Image, in rect: Rectangle, source: Rectangle) -> Bool {
        guard let recorder = svgRecorder, let made = image.layerTarget,
              let (layer, isExact) = vectorSource(of: made),
              source.width != 0, source.height != 0 else { return false }
        if !isExact {
            noteOnce("a filter or a combine over a layer is raster; a vector export writes the layer's own drawing in its place.")
        }
        if case .feedback = layer.origin {
            noteOnce("a feedback layer keeps earlier frames, which are raster; a vector export writes what this frame drew into it.")
        }
        let w = Double(layer.width), h = Double(layer.height)
        let sx = rect.width / (source.width * w), sy = rect.height / (source.height * h)
        let place = simd_float3x3(columns: (SIMD3<Float>(Float(sx), 0, 0), SIMD3<Float>(0, Float(sy), 0),
                                            SIMD3<Float>(Float(rect.x - source.x * w * sx),
                                                         Float(rect.y - source.y * h * sy), 1)))
        var opacity = 1.0
        if let tint = tintColor {
            opacity = min(max(tint.alpha, 0), 1)
            if tint.red < 1 || tint.green < 1 || tint.blue < 1 {
                noteOnce("tint(_:) on a layer drawn back is raster; a vector export keeps its opacity and leaves its color out.")
            }
        }
        // The layer shows through the rectangle it was drawn into. Drawn whole
        // at its own size onto a surface of that size, the rectangle is the
        // surface and cuts nothing.
        let surface = currentTarget.map { Vector2(Double($0.width), Double($0.height)) } ?? vectorPageSize
        let isWholeSurface = transformIsIdentity && rect.x == 0 && rect.y == 0 && rect.width == w && rect.height == h
            && source.x == 0 && source.y == 0 && source.width == 1 && source.height == 1
            && surface == Vector2(w, h)
        let frame = Shape(contours: [Contour([Vector2(rect.x, rect.y), Vector2(rect.x + rect.width, rect.y),
                                              Vector2(rect.x + rect.width, rect.y + rect.height),
                                              Vector2(rect.x, rect.y + rect.height)], closed: true)],
                          winding: .nonZero)
        for fold in symmetryFolds ?? [matrix_identity_float3x3] {
            recorder.commands.append(.layer(VectorLayerDraw(
                layer: ObjectIdentifier(layer), placement: fold * transform * place,
                window: isWholeSurface ? nil : (frame, fold * transform),
                opacity: opacity, blend: currentBlend)))
        }
        return true
    }

    /// Draw a depth scene into `rect`: `color` is the backdrop and `depth` is a
    /// gray depth map (white = nearest by default) sampled per pixel and written to
    /// the depth buffer. After it, 2D placed at a normalized `depth(_:)` is occluded
    /// by the scene — the way a sprite is hidden by a nearer subject. Allocates the
    /// depth buffer (like a camera) with no 3D camera needed; raster only.
    func drawDepthScene(color: Image, depth: Image, in rect: Rectangle, whiteIsNear: Bool) {
        // A depth scene primes the frame's depth buffer; that's a per-frame pass,
        // not replayable geometry.
        if isRecordingBatch {
            noteBatchRecording("drawDepthScene inside makeBatch { } is not recorded; draw depth scenes where the batch is drawn.")
            return
        }
        guard rect.width > 0, rect.height > 0,
              color.width > 0, color.height > 0, depth.width > 0, depth.height > 0 else { return }
        if svgRecorder != nil { return }   // a depth scene has no vector form
        hasDepthScene = true
        currentTarget?.needsDepth = true   // depth scene in a target → that pass carries depth
        let x0 = Float(rect.x), y0 = Float(rect.y)
        let x1 = Float(rect.x + rect.width), y1 = Float(rect.y + rect.height)
        let (vTop, vBot): (Float, Float) = color.flipsVertically ? (1, 0) : (0, 1)
        // The whiteIsNear flag is stored in tint.r (the fragment reads it; the backdrop
        // color is drawn untinted), so no new per-batch field is needed.
        // tint.g says what the map's texture holds: a picture's numbers, or the
        // light of whatever the GPU holds.
        let flag = SIMD4<Float>(whiteIsNear ? 1 : 0, depth.hasCPUPixels ? 1 : 0, 0, 0)
        let tl = imageVertex(x0, y0, 0, vTop, flag)
        let tr = imageVertex(x1, y0, 1, vTop, flag)
        let br = imageVertex(x1, y1, 1, vBot, flag)
        let bl = imageVertex(x0, y1, 0, vBot, flag)
        beginDepthSceneBatch(color: color, depth: depth, metricDepth: nil)
        imageVertices.append(contentsOf: [tl, tr, br, tl, br, bl])
    }

    /// Draw a *metric* depth scene from an `RGBDFrame`: `frame.color` is the backdrop
    /// and `frame.depth` (meters) is written into the depth buffer as true clip-space
    /// depth against the active camera's near/far — so 3D geometry placed at real
    /// world coordinates (`drawPointCloud`, `depth(at:)`) occludes and is occluded by
    /// the feed in one metric space. Needs an active camera (`Camera3D.intrinsic(_:)`
    /// is the matching one); a no-op without one, or for SVG (no vector form). The
    /// backdrop is **letterboxed** into `rect` by the feed's aspect (no stretch),
    /// matching the metric camera's own letterbox so backdrop and placed geometry
    /// align. Raster only.
    func drawDepthScene(metricFrame frame: RGBDFrame, in rect: Rectangle) {
        if isRecordingBatch {
            noteBatchRecording("drawDepthScene inside makeBatch { } is not recorded; draw depth scenes where the batch is drawn.")
            return
        }
        guard rect.width > 0, rect.height > 0,
              frame.color.width > 0, frame.color.height > 0,
              frame.depthWidth > 0, frame.depthHeight > 0,
              frame.depth.count >= frame.depthWidth * frame.depthHeight else { return }
        guard let camera = camera3D else { return }   // metric depth needs near/far
        if svgRecorder != nil { return }
        hasDepthScene = true
        currentTarget?.needsDepth = true   // depth scene in a target → that pass carries depth
        // Map metric depth d → the depth buffer's value as z = P − Q/d, where
        // P = −near/(far−near), Q = −far·near/(far−near) (the perspective depth curve,
        // 1 at the near plane and 0 at the far one, `Camera3D.drawnProjection`).
        // These are carried in the quad's vertex tint so the fragment needs no extra buffer.
        let denom = camera.far - camera.near
        let p = denom != 0 ? -camera.near / denom : 0
        let q = denom != 0 ? -camera.far * camera.near / denom : 0
        // Letterbox the feed into `rect` by the intrinsics' aspect — the same fit the
        // metric camera applies in clip space, so the backdrop and the projected 3D
        // geometry land on the same pixels.
        let k = frame.intrinsics
        let fit = Rectangle(fitting: Vector2(Double(k.width), Double(k.height)), in: rect)
        let x0 = Float(fit.x), y0 = Float(fit.y)
        let x1 = Float(fit.x + fit.width), y1 = Float(fit.y + fit.height)
        let (vTop, vBot): (Float, Float) = frame.color.flipsVertically ? (1, 0) : (0, 1)
        // tint.a = 1 selects the metric branch (the normalized path leaves it 0);
        // tint.r/.g carry P/Q.
        let flag = SIMD4<Float>(Float(p), Float(q), 0, 1)
        let tl = imageVertex(x0, y0, 0, vTop, flag)
        let tr = imageVertex(x1, y0, 1, vTop, flag)
        let br = imageVertex(x1, y1, 1, vBot, flag)
        let bl = imageVertex(x0, y1, 0, vBot, flag)
        let carrier = MetricDepthMap(depth: frame.depth,
                                     width: frame.depthWidth, height: frame.depthHeight)
        beginDepthSceneBatch(color: frame.color, depth: nil, metricDepth: carrier)
        imageVertices.append(contentsOf: [tl, tr, br, tl, br, bl])
    }

    /// Open a fresh `.depthScene` batch carrying the color backdrop and either a
    /// normalized gray `depth` map or a `metricDepth` map (meters). Always appends;
    /// resets `currentKind`.
    private func beginDepthSceneBatch(color: Image, depth: Image?, metricDepth: MetricDepthMap?) {
        if color.isLayer || depth?.isLayer == true { noteLayerPictureRead() }
        noteDrawn(color)
        noteDrawn(depth)
        currentKind = .depthScene
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        batches.append(GeometryBatch(kind: .depthScene, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, image: color,
                                     depthImage: depth, metricDepth: metricDepth,
                                     target: currentTarget))
    }

    /// Build one textured-quad vertex, transforming its position by the current
    /// CTM (mirrors `emit` for the triangle path).
    func imageVertex(_ x: Float, _ y: Float, _ u: Float, _ v: Float,
                             _ tint: SIMD4<Float>) -> OllinImageVertex {
        var position = SIMD2<Float>(x, y)
        if !transformIsIdentity {
            let p = transform * SIMD3<Float>(x, y, 1)
            position = SIMD2<Float>(p.x, p.y)
        }
        return OllinImageVertex(position: position, uv: SIMD2<Float>(u, v), tint: tint)
    }
}

extension Drawer {
    /// Draw the part of `image` inside `source`, measured in the image's own
    /// pixels from its top-left, into `rect`: one cell of a sprite sheet, a tile
    /// of a tile set, a frame of a film strip. Reads only inside `source`, so a
    /// cell drawn larger than it is never picks up its neighbor's border; drawn
    /// at its own size or larger, it reads exactly as the same cell cropped out
    /// first would. The part of `source` that runs off the picture draws
    /// nothing, as if the picture were surrounded by empty space: the rest
    /// lands where it would have, in the matching part of `rect`. A negative
    /// width or height names the same part measured from its far side, and
    /// draws it mirrored along that axis.
    func drawImage(_ image: Image, in rect: Rectangle, sourcePixels source: Rectangle) {
        guard let x = Drawer.sourceSpan(from: source.x, size: source.width, of: Double(image.width),
                                        to: rect.x, rect.width),
              let y = Drawer.sourceSpan(from: source.y, size: source.height, of: Double(image.height),
                                        to: rect.y, rect.height) else { return }
        drawImage(image, in: Rectangle(x: x.at, y: y.at, width: x.length, height: y.length),
                  source: Rectangle(x: x.source, y: y.source, width: x.sourceLength, height: y.sourceLength),
                  keepsToSource: true)
    }

    /// One axis of a part of a picture: the span of `size` pixels from `start`,
    /// cut to the `count` pixels the picture has along it, as shares of the
    /// picture, and the matching piece of the destination that runs `length`
    /// from `place`. A negative `size` is the same span read backward, so the
    /// source comes back running from its far end and the cut falls on the
    /// other end of the destination. `nil` when none of it is on the picture.
    private static func sourceSpan(from start: Double, size: Double, of count: Double,
                                   to place: Double, _ length: Double)
        -> (at: Double, length: Double, source: Double, sourceLength: Double)? {
        let first = min(start, start + size), span = abs(size)
        guard count > 0, span > 0 else { return nil }
        let low = min(max(first, 0), count), high = min(max(first + span, 0), count)
        guard high > low else { return nil }
        if size > 0 {
            let at = place + (low - first) / span * length
            return (at, place + (high - first) / span * length - at, low / count, (high - low) / count)
        }
        let at = place + (first + span - high) / span * length
        return (at, place + (first + span - low) / span * length - at, high / count, (low - high) / count)
    }

    /// Draw `image` into `rect` under an ``ImageFit``. `.contain` shrinks the
    /// destination to the picture's own aspect ratio and reads all of it;
    /// `.cover` keeps the destination and reads a centered crop instead, which
    /// is why a covered picture needs no clip pass and stays one quad.
    func drawImage(_ image: Image, in rect: Rectangle, fit: ImageFit) {
        guard image.width > 0, image.height > 0 else { return }
        let size = Vector2(Double(image.width), Double(image.height))
        switch fit {
        case .stretch:
            drawImage(image, in: rect)
        case .contain:
            drawImage(image, in: Rectangle(fitting: size, in: rect))
        case .cover:
            drawImage(image, in: rect, source: Drawer.coveringCrop(of: size, in: rect))
        }
    }

    /// The centered part of a picture of `size` that has `container`'s aspect
    /// ratio, in `0...1` of the picture. The wider of the two loses width and
    /// the taller loses height, so the survivor always spans its whole axis.
    static func coveringCrop(of size: Vector2, in container: Rectangle) -> Rectangle {
        let full = Rectangle(x: 0, y: 0, width: 1, height: 1)
        guard size.x > 0, size.y > 0, container.width > 0, container.height > 0 else { return full }
        let picture = size.x / size.y, box = container.width / container.height
        if picture > box {                       // wider than the box: trim the sides
            let width = box / picture
            return Rectangle(x: (1 - width) / 2, y: 0, width: width, height: 1)
        } else if picture < box {                // taller than the box: trim top and bottom
            let height = picture / box
            return Rectangle(x: 0, y: (1 - height) / 2, width: 1, height: height)
        }
        return full
    }
}
