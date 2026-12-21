import COllinShaders
import CoreGraphics
import Metal
import Testing
import simd
@testable import Ollin

/// What reads the camera's depth after it is drawn, where no picture test looks: the
/// resolves that run only in a window, handed textures made here so the number each
/// must give is known, and the marks placed by depth over a frame that wrote its own.
@MainActor
struct DepthReaderTests {

    // MARK: A fragment over textures made here

    /// A pass over a field 48 by 12 whose picture is a slope in x, `slope` a pixel. The
    /// previous frame stood eight pixels to the left, so a pixel carried by the
    /// camera's motion finds its own value there, and one that is not finds another.
    @MainActor
    private final class Bench {
        static let width = 48, height = 12, shift = 8
        static let slope: Float = 0.02
        let renderer: MetalRenderer
        let device: MTLDevice

        init?() throws {
            guard let device = MTLCreateSystemDefaultDevice() else { return nil }
            self.device = device
            renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        }

        static func value(_ x: Int) -> Float { slope * Float(x) }

        func texture(_ format: MTLPixelFormat, _ value: (Int) -> [Float]) throws -> MTLTexture {
            let row = (0 ..< Self.width).flatMap(value)
            let data = (0 ..< Self.height).flatMap { _ in row }
            let description = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: Self.width, height: Self.height, mipmapped: false)
            description.usage = [.shaderRead]
            description.storageMode = .private
            let made = try #require(device.makeTexture(descriptor: description))
            let bytes = try #require(device.makeBuffer(bytes: data, length: data.count * 4, options: .storageModeShared))
            let buffer = try #require(renderer.commandQueue.makeCommandBuffer())
            let blit = try #require(buffer.makeBlitCommandEncoder())
            let stride = data.count * 4 / Self.height
            blit.copy(from: bytes, sourceOffset: 0, sourceBytesPerRow: stride, sourceBytesPerImage: stride * Self.height,
                      sourceSize: MTLSize(width: Self.width, height: Self.height, depth: 1),
                      to: made, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            return made
        }

        func picture(_ value: (Int) -> Float) throws -> MTLTexture {
            try texture(.rgba32Float) { x in [value(x), value(x), value(x), 1] }
        }

        /// A surface on the left of `edge`, nothing on the right of it.
        func depth(surfaceLeftOf edge: Int) throws -> MTLTexture {
            try texture(.depth32Float) { x in [x < edge ? 0.5 : OLLIN_DEPTH_FAR] }
        }

        /// The middle row of what a fragment writes.
        func run(_ fragment: String, _ inputs: [MTLTexture], _ params: [SIMD4<Float>]) throws -> [Float] {
            let output = try #require(renderer.makeFilterTexture(width: Self.width, height: Self.height))
            let buffer = try #require(renderer.commandQueue.makeCommandBuffer())
            renderer.encodeEffectFragment(fragment, inputs: inputs, output: output, params: params, into: buffer)
            let all = try DepthReaderTests.read(output, with: buffer, on: device)
            return (0 ..< Self.width).map { all[Self.height / 2 * Self.width + $0].x }
        }

        /// The two matrices a resolve carries a pixel through: a place is its own
        /// canvas position now, and stood `shift` pixels to the right then.
        static var matrices: [SIMD4<Float>] {
            var previous = matrix_identity_float4x4
            previous.columns.3.x = 2 * Float(shift) / Float(width)
            let now = matrix_identity_float4x4
            return [now.columns.0, now.columns.1, now.columns.2, now.columns.3,
                    previous.columns.0, previous.columns.1, previous.columns.2, previous.columns.3]
        }
        /// A resolve's first parameter: the size of a pixel, and two numbers of its own.
        static func texel(_ third: Float, _ fourth: Float) -> SIMD4<Float> {
            SIMD4(1 / Float(width), 1 / Float(height), third, fourth)
        }
    }

    /// Commits `buffer` and reads a half-float texture back.
    private static func read(_ texture: MTLTexture, with buffer: MTLCommandBuffer, on device: MTLDevice) throws -> [SIMD4<Float>] {
        let width = texture.width, height = texture.height
        #expect(texture.pixelFormat == .rgba16Float)
        let bytes = try #require(device.makeBuffer(length: width * height * 8, options: .storageModeShared))
        let blit = try #require(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: bytes, destinationOffset: 0, destinationBytesPerRow: width * 8, destinationBytesPerImage: width * 8 * height)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        let halves = bytes.contents().bindMemory(to: SIMD4<Float16>.self, capacity: width * height)
        return (0 ..< width * height).map { SIMD4<Float>(halves[$0]) }
    }

    /// The window's antialiasing carries a surface by the camera's motion, and the one
    /// pixel past its edge with it. The bare backdrop beyond holds still.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theRunningAntialiasingFollowsTheNearestSurface() throws {
        guard let bench = try Bench() else { return }
        let edge = 24
        let now = try bench.picture(Bench.value)
        let out = try bench.run("ollin_fx_taa_resolve",
                                [now, try bench.depth(surfaceLeftOf: edge),
                                 try bench.picture { Bench.value($0 - Bench.shift) }, now],
                                [Bench.texel(1, 0), .zero, .zero, .zero] + Bench.matrices + [.zero, .zero])
        for x in [14, 20, edge - 1, edge] {
            #expect(abs(out[x] - Bench.value(x)) < 0.003, "pixel \(x) reads \(out[x]), not \(Bench.value(x))")
        }
        for x in [edge + 2, edge + 6] {
            #expect(Bench.value(x) - out[x] > 0.02, "the backdrop at \(x) was carried: \(out[x]) of \(Bench.value(x))")
        }
    }

    /// A surface is drawn half a pixel off and read back where it belongs, and the pixel
    /// past its edge with it. What no surface reaches was never moved, and keeps its own.
    @Test(.enabled(if: Snapshot.hasMetal))
    func onlyASurfaceIsReadBackFromItsJitter() throws {
        guard let bench = try Bench() else { return }
        let now = try bench.picture(Bench.value)
        let out = try bench.run("ollin_fx_taa_resolve", [now, try bench.depth(surfaceLeftOf: 24), now, now],
                                [Bench.texel(0, 0), SIMD4(0.5, 0, 0, 0), .zero, .zero] + Bench.matrices + [.zero, .zero])
        for x in [14, 20, 24] {
            let moved = (out[x] - Bench.value(x)) / Bench.slope
            #expect(abs(moved - 0.492) < 0.05, "the surface at \(x) was read \(moved) pixels over")
        }
        for x in [27, 34] {
            #expect(abs(out[x] - Bench.value(x)) < 0.001, "the backdrop at \(x) reads \(out[x]), not \(Bench.value(x))")
        }
    }

    /// A reflection's history is read for a surface, where that surface stood, and
    /// never for the backdrop. The history here is a little brighter than the frame.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aReflectionsHistoryBelongsToASurface() throws {
        guard let bench = try Bench() else { return }
        let brighter: Float = 0.015, kept: Float = 0.8
        let out = try bench.run("ollin_rt_reflect_temporal",
                                [try bench.picture(Bench.value), try bench.depth(surfaceLeftOf: 24),
                                 try bench.picture { Bench.value($0 - Bench.shift) + brighter }],
                                [Bench.texel(kept, 1), .zero, .zero, .zero] + Bench.matrices)
        for x in [14, 20] {
            let share = (out[x] - Bench.value(x)) / brighter
            #expect(abs(share - kept) < 0.1, "the surface at \(x) kept \(share) of its history")
        }
        for x in [27, 34] {
            #expect(abs(out[x] - Bench.value(x)) < 0.001, "the backdrop at \(x) reads \(out[x]), not \(Bench.value(x))")
        }
    }

    // MARK: The front surface of a pixel two share

    /// A tilted box in front of one that faces the eye, its right edge a quarter of the
    /// way into a pixel, at one unit a pixel. Or the same through a perspective whose
    /// near plane is so close that little depth is left for where the boxes stand.
    private final class TwoBoxes: Sketch {
        override var canvasSize: CanvasSize { .square(128) }
        var layer: RenderTarget?
        var fromAfar = false
        override func draw() {
            background(.black); noStroke()
            if fromAfar {
                camera(.perspective(eye: Vector3(0, 0, 10_000), target: .zero,
                                    fieldOfView: 2 * atan(64 / 10_000.0), near: 0.01, far: 20_000))
            } else {
                ortho(eye: Vector3(0, 0, 100), target: .zero, height: 128, near: 1, far: 200)
            }
            let target = makeRenderTarget()
            withTarget(target) {
                drawBox(width: 100, height: 100, depth: 2)
                withState { translate(0, 0, 40); rotateX(0.6); drawBox(width: 50.5, height: 40, depth: 2) }
            }
            layer = target
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal), arguments: [false, true])
    func aPixelTwoSurfacesShareTakesTheNearOnesNormal(fromAfar: Bool) throws {
        guard let bench = try Bench() else { return }
        let sketch = TwoBoxes(), renderer = bench.renderer
        sketch.fromAfar = fromAfar
        sketch.performDraw()
        let drawer = sketch.drawer, layer = try #require(sketch.layer)
        let mesh = try #require(renderer.exportMeshBuffer(for: renderer.tracedMeshVertexCount(drawer)))
        drawer.meshVertices.withUnsafeBytes { mesh.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        let buffer = try #require(renderer.commandQueue.makeCommandBuffer())
        let normals = try #require(renderer.encodeMeshNormals(drawer, for: layer, into: buffer, meshBuffer: mesh,
                                                              width: 128, height: 128, pooled: false))
        let all = try Self.read(normals, with: buffer, on: bench.device)
        func tilt(_ x: Int) -> Float {
            let n = all[64 * 128 + x]
            return abs(n.y) / max(simd_length(SIMD3(n.x, n.y, n.z)), 1e-6)
        }
        #expect(abs(tilt(64) - sin(0.6)) < 0.01, "the near box's middle leans \(tilt(64))")
        #expect(tilt(100) < 0.01, "the far box leans \(tilt(100))")
        #expect(abs(tilt(64 + 25) - sin(0.6)) < 0.01, "the shared pixel leans \(tilt(64 + 25)), not as the near box does")
    }

    // MARK: A mark over a frame that wrote its own depth

    /// The red channel against the green at a pixel of a sketch's frame.
    private func redness(_ sketch: Sketch, _ places: [(Int, Int)]) throws -> [Int] {
        let image = try OllinApp.image(of: sketch, frame: 0)
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return places.map { x, y in Int(data[(y * w + x) * 4]) - Int(data[(y * w + x) * 4 + 1]) }
    }

    /// A depth picture a meter away on the right, with nothing measured on the left, and
    /// a red mark over all of it, a meter and a half away or half a meter.
    private final class Hole: Sketch {
        override var canvasSize: CanvasSize { .square(64) }
        var mark = 1.5
        override func draw() {
            let n = 32, lens = CameraIntrinsics(fx: 30, fy: 30, cx: 16, cy: 16, width: n, height: n)
            background(.black); noStroke()
            camera(.intrinsic(lens, near: 0.1, far: 10))
            drawDepthScene(RGBDFrame(color: Image(width: n, height: n, color: Color(white: 0.5)),
                                     depth: (0 ..< n * n).map { $0 % n < n / 2 ? 0 : 1 }, confidence: nil,
                                     depthWidth: n, depthHeight: n, intrinsics: lens))
            depth(at: Vector3(0, 0, -mark))
            fill(Color(red: 1, green: 0, blue: 0)); drawRect(0, 0, width, height)
            noDepth()
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aHoleInAMeasuredDepthHidesNothing() throws {
        let seen = try redness(Hole(), [(14, 32), (50, 32)])
        #expect(seen[0] > 200, "the mark is hidden where nothing was measured: \(seen[0])")
        #expect(abs(seen[1]) < 10, "the mark shows through what stands before it: \(seen[1])")
        let near = Hole()
        near.mark = 0.5
        let over = try redness(near, [(14, 32), (50, 32)])
        #expect(over.allSatisfy { $0 > 200 }, "what stands behind the mark hides it: \(over)")
    }

    /// A box on the left of a frame, and a red mark behind it over all of the frame, or
    /// in front of it.
    private final class MarkAndABox: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        var mark = -1.0
        override func draw() {
            background(.black); noStroke()
            camera(.perspective(eye: Vector3(0, 0, 5), target: .zero, near: 0.5, far: 50))
            directionalLight(.white, direction: Vector3(0, 0, -1))
            fill(.white)
            withState { translate(-1, 0, 0); drawBox(size: 1.5) }
            depth(at: Vector3(0, 0, mark))
            fill(Color(red: 1, green: 0, blue: 0)); drawRect(0, 0, width, height)
            noDepth()
        }
    }

    /// The path tracer writes a depth of its own, nothing where a ray met nothing.
    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing))
    func aMarkShowsOverATracedFramesBackdrop() throws {
        OllinApp.pathTracedExport = PathTracing(samplesPerPixel: 4, denoises: false)
        defer { OllinApp.pathTracedExport = nil }
        let seen = try redness(MarkAndABox(), [(31, 48), (80, 48)])
        #expect(abs(seen[0]) < 10, "the mark shows through the box: \(seen[0])")
        #expect(seen[1] > 200, "the mark is hidden where the trace met nothing: \(seen[1])")
        // In front it hides every pixel, also those on the box's edge, where the ray
        // through the middle met nothing and others beside it met the box.
        let front = MarkAndABox()
        front.mark = 2
        let least = try redness(front, (0 ..< 96 * 96).map { ($0 % 96, $0 / 96) }).min() ?? 0
        #expect(least > 200, "a mark in front of the box shows \(least) at its weakest pixel")
    }

    // MARK: A solid's own edges past the eye

    /// A bar to the right of the eye that runs from in front of it to behind it, its
    /// edges drawn.
    private final class BarPastTheEye: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        override func draw() {
            background(.black)
            camera(.perspective(eye: Vector3(0, 0, 5), target: .zero, near: 1, far: 100))
            noLights()
            fill(.black); stroke(Color(red: 1, green: 0, blue: 0)); strokeWeight(2)
            featureEdges()
            withState { translate(1.5, 0, 7.5); drawBox(width: 1, height: 1, depth: 25) }
        }
    }

    /// An edge is cut at the near plane. Carried on behind the eye it turns over, and
    /// crosses the side of the frame the bar never stands on.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anEdgeThatPassesTheEyeIsCutAtTheNearPlane() throws {
        let side = 96
        let all = try redness(BarPastTheEye(), (0 ..< side * side).map { ($0 % side, $0 / side) })
        let left = all.indices.filter { $0 % side < side / 2 - 2 && all[$0] > 40 }.count
        let right = all.indices.filter { $0 % side > side - 8 && all[$0] > 40 }.count
        #expect(left == 0, "\(left) pixels of edge on the side the bar is not on")
        #expect(right > 8, "the edges stop short of the frame: \(right)")
    }
}
