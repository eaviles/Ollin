@testable import Ollin
import COllinShaders
import CoreGraphics
import Foundation
import Metal
import simd
import Testing

/// CPU checks on instanced mesh drawing (`drawMesh(_:instances:)`): what a draw
/// records, how a placement's matrix composes, and the recording gates. The
/// rendered result is pinned by the `instanced-mesh` snapshot; the pixel
/// equivalence of the instanced path with a loop of plain `drawMesh` calls gets
/// its own Metal-gated test at the bottom.
@Suite
@MainActor
struct MeshInstanceTests {

    private let box = Mesh.box(width: 2, height: 2, depth: 2)

    // MARK: Recording

    @Test func instancedDrawRecordsLocalVerticesAndOneBatch() throws {
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        drawer.drawMeshInstanced(box, instances: [
            MeshInstance(position: Vector3(1, 0, 0)),
            MeshInstance(position: Vector3(-1, 0, 0)),
        ])
        // One batch, explicit runs: the base mesh expanded once, two placements.
        #expect(drawer.batches.map(\.kind) == [.meshInstanced])
        let batch = drawer.batches[0]
        #expect(batch.instancedVertexCount == box.indices.count)
        #expect(batch.meshInstanceCount == 2)
        #expect(drawer.meshVertices.isEmpty)   // nothing on the per-frame mesh path
        // Base vertices stay LOCAL: the box's own corners, not the placements'.
        let xs = Set(drawer.instancedMeshVertices.map { $0.position.x })
        #expect(xs == [-1, 1])
    }

    @Test func placementsComposeWithTheTransformStack() throws {
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        drawer.translate(5, 0, 0)
        drawer.drawMeshInstanced(box, instances: [MeshInstance(position: Vector3(1, 2, 3))])
        // CTM times the instance's own matrix: the translation lands at (6, 2, 3).
        let m = drawer.meshInstances[0].model
        #expect(m.columns.3.x == 6 && m.columns.3.y == 2 && m.columns.3.z == 3)
    }

    @Test func placementMatrixMatchesTheEquivalentCallSequence() throws {
        // The documented contract: translate, then rotateX/rotateY/rotateZ, then
        // scale, exactly as the sketch calls would compose the model matrix.
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.translate(1, 2, 3)
        drawer.rotateX(0.3)
        drawer.rotateY(0.2)
        drawer.rotateZ(0.1)
        drawer.scale(2, 1, 0.5)
        let inst = MeshInstance(position: Vector3(1, 2, 3), rotation: .euler(x: 0.3, y: 0.2, z: 0.1),
                                scale: Vector3(2, 1, 0.5))
        // Three angles compose into one turn and back out as one matrix, so
        // the match is to float rounding rather than to the bit.
        for c in 0 ..< 4 {
            for r in 0 ..< 4 {
                #expect(abs(inst.matrix[c][r] - drawer.modelMatrix[c][r]) < 1e-6,
                        "column \(c) row \(r)")
            }
        }
    }

    /// A placement turned by any rotation composes to the bit what
    /// `translate`, `rotate(_:)`, and `scale` leave the stack at, since the
    /// instance builds its turn through the same axis-angle helper.
    @Test func placementMatrixMatchesRotateByAnyAxisExactly() throws {
        let turn = Rotation3D(angle: 1.1, axis: Vector3(0.3, -0.8, 0.5))
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.translate(-2, 0.5, 3)
        drawer.rotate(turn.angle, axis: turn.axis)
        drawer.scale(0.5, 2, 1.5)
        let inst = MeshInstance(position: Vector3(-2, 0.5, 3), rotation: turn,
                                scale: Vector3(0.5, 2, 1.5))
        #expect(inst.matrix == drawer.modelMatrix)
        // No turn at all leaves the stack untouched, to the bit as well.
        let still = MeshInstance(position: Vector3(-2, 0.5, 3), scale: Vector3(0.5, 2, 1.5))
        let plain = Drawer()
        plain.beginFrame()
        plain.translate(-2, 0.5, 3)
        plain.scale(0.5, 2, 1.5)
        #expect(still.matrix == plain.modelMatrix)
    }

    @Test func tintDefaultsToWhiteAndCarriesWhenSet() throws {
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        drawer.drawMeshInstanced(box, instances: [
            MeshInstance(),
            MeshInstance(color: Color(red: 1, green: 0.5, blue: 0, alpha: 0.5)),
        ])
        #expect(drawer.meshInstances[0].color == SIMD4<Float>(1, 1, 1, 1))
        #expect(drawer.meshInstances[1].color == SIMD4<Float>(1, 0.5, 0, 0.5))
    }

    // MARK: Gates

    @Test func needsACameraAndInstances() throws {
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.drawMeshInstanced(box, instances: [MeshInstance()])   // no camera
        #expect(drawer.batches.isEmpty)
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        drawer.drawMeshInstanced(box, instances: [])                 // no placements
        #expect(drawer.batches.isEmpty)
    }

    @Test func refusedInsideABatchRecording() throws {
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        _ = drawer.makeBatch {
            drawer.drawMeshInstanced(box, instances: [MeshInstance()])
        }
        #expect(drawer.instancedMeshVertices.isEmpty)
        #expect(drawer.meshInstances.isEmpty)
    }

    @Test func gpuResidentPlacementsRideTheBatchBuffer() throws {
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        let buffer = ComputeBuffer<OllinMeshInstance>(count: 32)
        drawer.drawMeshInstanced(box, instanceBuffer: buffer, count: 32)
        let batch = drawer.batches[0]
        #expect(batch.kind == .meshInstanced)
        #expect(batch.particleBuffer === buffer)
        #expect(batch.particleCount == 32)
        #expect(batch.meshInstanceCount == 0)
        #expect(batch.instancedVertexCount == box.indices.count)
    }
}

/// GPU equivalence: the instanced path renders the same picture as a loop of
/// plain `drawMesh` calls over the same placements, lit, tinted, non-uniformly
/// scaled, and casting into the directional shadow map. The two paths compute
/// world positions and normals in a different order (CPU bake vs per-vertex GPU
/// placement, inverse-transpose vs adjugate normals), so the comparison carries
/// a small tolerance rather than demanding equal bytes.
@Suite(.serialized)
@MainActor
struct MeshInstanceRenderTests {

    @Test(.enabled(if: Snapshot.hasMetal))
    func instancedFieldMatchesThePerMeshLoop() throws {
        let instanced = try OllinApp.image(of: InstancedABSketch(instanced: true))
        let looped = try OllinApp.image(of: InstancedABSketch(instanced: false))
        let diff = try #require(imageDifference(instanced, looped))
        #expect(diff.mean < 0.5,
                "instanced vs per-mesh mean difference \(diff.mean) (max \(diff.max))")
        #expect(diff.max <= 32,
                "instanced vs per-mesh max difference \(diff.max) (mean \(diff.mean))")
    }

    /// A ball and its mirror image are one ball, so a mirrored draw, a mirrored
    /// copy, and a copy under a mirrored transform are lit as the plain one is.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aMirroredCopyIsLitLikeTheOneBesideIt() throws {
        let plain = try OllinApp.image(of: MirroredBallSketch(way: .plain))
        // The ball is there, and lit from above: its top is bright.
        #expect(Pixels(plain).gray(64, 40) > 120)
        for way in [MirroredBallSketch.Way.draw, .copy, .copyUnderMirror] {
            let mirrored = try OllinApp.image(of: MirroredBallSketch(way: way))
            let diff = try #require(imageDifference(plain, mirrored))
            #expect(diff.mean < 0.5, "\(way): mean difference \(diff.mean) (max \(diff.max))")
        }
    }

    /// A lopsided solid drawn under a mirror is the picture of its own mirror
    /// image drawn plainly, ink line and all: the line is the faces that look
    /// away from the eye, so it needs them on the right side.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aMirroredSolidKeepsItsInkLine() throws {
        let mirrored = try OllinApp.image(of: MirroredInkSketch(mirrorsTheDraw: true))
        let image = try OllinApp.image(of: MirroredInkSketch(mirrorsTheDraw: false))
        let diff = try #require(imageDifference(mirrored, image))
        #expect(diff.mean < 0.5, "mean difference \(diff.mean) (max \(diff.max))")
        // White paper, a gray solid, and black ink round it.
        let tones = Pixels(mirrored)
        let grays = (0..<(128 * 128)).map { tones.gray($0 % 128, $0 / 128) }
        #expect(grays.count { $0 < 20 } > 150 && grays.count { $0 > 60 && $0 < 220 } > 500)
    }

    /// A tint past 1 is a highlight past white (the `Color` page's rule), so a
    /// copy tinted 1.05 draws a little brighter than one tinted 1, lit or not,
    /// with temporal antialiasing or without, and never vanishes. (Copies were
    /// once seen to vanish at 1.05 in a live window; no drive here reproduces
    /// it, and this holds the rule where it can be measured.)
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [(false, false), (true, false), (false, true), (true, true)])
    func aTintPastWhiteBrightensACopy(lit: Bool, temporal: Bool) throws {
        let plain = Pixels(try OllinApp.image(of: TintedCopySketch(tint: 1, lit: lit, temporal: temporal), frame: 4))
        let bright = Pixels(try OllinApp.image(of: TintedCopySketch(tint: 1.05, lit: lit, temporal: temporal), frame: 4))
        let mid = plain.width / 2
        #expect(plain.gray(mid, mid) > 100, "the copy at tint 1 reads \(plain.gray(mid, mid))")
        #expect(bright.gray(mid, mid) >= plain.gray(mid, mid),
                "tint 1.05 reads \(bright.gray(mid, mid)) against \(plain.gray(mid, mid)) at 1")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func instancedShadowPipelinesBuild() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        // The cube (point) leg only runs on a device without ray tracing, so on
        // an RT machine nothing else would ever compile these; building them
        // here keeps a shader break from hiding until it reaches such a device.
        _ = try renderer.pipeline(.meshInstancedShadow)
        _ = try renderer.pipeline(.meshInstancedPointShadowMin)
        _ = try renderer.pipeline(.meshInstancedPointShadowMax)
        _ = try renderer.pipeline(.meshInstanced(.normal, depth: .depth32Float))
    }
}

/// The cost story, measured (`Scripts/benchmark.sh`, OLLIN_BENCH=1): a
/// 12,000-pillar field recorded per frame, instanced vs one `drawMesh` per
/// copy, CPU record time and GPU frame time side by side.
@Suite(.serialized)
@MainActor
struct MeshInstanceBenchmarkTests {

    @Test(.benchmark)
    func fieldCostInstancedVsLooped() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        let res = 1080
        let viewport = SIMD2<Float>(Float(res), Float(res))
        let frames = 30

        func measure(instanced: Bool) -> (cpuMs: Double, gpuMs: Double, copies: Int) {
            let sketch = InstancedBenchScene(instanced: instanced)
            sketch.setCanvasSize(width: Double(res), height: Double(res))
            sketch.setup()
            var t = 1.0
            sketch.advance(time: t, deltaTime: 1 / 60, frameRate: 60)
            sketch.performDraw()   // warm the arrays
            let start = ContinuousClock.now
            for _ in 0 ..< frames {
                t += 1 / 60
                sketch.advance(time: t, deltaTime: 1 / 60, frameRate: 60)
                sketch.performDraw()
            }
            let cpu = Double((ContinuousClock.now - start) / .milliseconds(1)) / Double(frames)
            let gpu = renderer.benchmarkGPUMilliseconds(sketch.drawer, viewport: viewport,
                                                        width: res, height: res,
                                                        iterations: frames)
            return (cpu, gpu, sketch.copies)
        }

        let inst = measure(instanced: true)
        let loop = measure(instanced: false)
        print("\n=== Ollin instanced-mesh benchmark (\(inst.copies) copies, \(res)² px, lit + shadows) ===")
        print(String(format: "instanced: CPU record %6.2f ms/frame · GPU %6.2f ms", inst.cpuMs, inst.gpuMs))
        print(String(format: "per-mesh:  CPU record %6.2f ms/frame · GPU %6.2f ms", loop.cpuMs, loop.gpuMs))
        print(String(format: "CPU record win: %.0fx", loop.cpuMs / max(inst.cpuMs, 0.0001)))
        print("=== end ===\n")
    }
}

/// The benchmark's field: the example's 12,000-pillar wave at 1080², rebuilt
/// per frame on both paths, so the numbers measure exactly what the example's
/// parameter toggles.
@MainActor
private final class InstancedBenchScene: Sketch {
    private let instanced: Bool
    private(set) var copies = 0
    private var seats: [(x: Double, z: Double, r: Double, a: Double)] = []

    init(instanced: Bool) {
        self.instanced = instanced
        super.init()
    }

    required init() {
        self.instanced = true
        super.init()
    }

    override func setup() {
        seed(90_210)
        var r = 1.4
        while r < 10.5 {
            let count = Int(r * 50)
            for i in 0 ..< count {
                let a = Double(i) / Double(count) * .tau + random(-0.02, 0.02)
                let rr = r + random(-0.06, 0.06)
                seats.append((cos(a) * rr, sin(a) * rr, rr, a))
            }
            r += 0.22
        }
        copies = seats.count
    }

    override func draw() {
        background(Color(hex: 0x0E1016))
        camera(Camera3D(eye: Vector3(10, 9, 12), target: Vector3(0, 0.9, 0)))
        ambientLight(Color(white: 0.14))
        directionalLight(Color(white: 1), direction: Vector3(-0.5, -0.85, -0.35), intensity: 1)
        castShadows()
        withState {
            fill(Color(white: 0.78))
            drawPlane(width: 26, depth: 26)
        }
        specular(0.25)
        specularSharpness(36)
        fill(Color(white: 0.8))
        let pillar = Mesh.box(width: 0.11, height: 1, depth: 0.11)
        func height(_ s: (x: Double, z: Double, r: Double, a: Double)) -> Double {
            0.25 + (sin(s.r * 1.15 - time * 1.6) * 0.5 + 0.5) * 2
        }
        if instanced {
            var placements: [MeshInstance] = []
            placements.reserveCapacity(seats.count)
            for s in seats {
                let h = height(s)
                placements.append(MeshInstance(position: Vector3(s.x, h / 2, s.z),
                                               scale: Vector3(1, h, 1)))
            }
            drawMesh(pillar, instances: placements)
        } else {
            for s in seats {
                let h = height(s)
                withState {
                    translate(s.x, h / 2, s.z)
                    scale(1, h, 1)
                    drawMesh(pillar)
                }
            }
        }
    }
}

/// One ball under one light, drawn plainly or mirrored three ways.
@MainActor
private final class MirroredBallSketch: Sketch {
    enum Way { case plain, draw, copy, copyUnderMirror }
    override var canvasSize: CanvasSize { .square(128) }
    private let way: Way

    init(way: Way) {
        self.way = way
        super.init()
    }

    required init() {
        self.way = .plain
        super.init()
    }

    override func draw() {
        background(.black)
        camera(Camera3D(eye: Vector3(0, 0, 4), target: .zero))
        ambientLight(Color(white: 0.1))
        // From above and in front: a mirror across x changes nothing of it.
        directionalLight(.white, direction: Vector3(0, -0.6, -0.8), intensity: 1)
        fill(.white)
        let ball = Mesh.sphere(radius: 1, segments: 48, rings: 24), mirror = Vector3(-1, 1, 1)
        switch way {
        case .plain: drawMesh(ball)
        case .draw: withState { scale(-1, 1, 1); drawMesh(ball) }
        case .copy: drawMesh(ball, instances: [MeshInstance(scale: mirror)])
        case .copyUnderMirror: withState { scale(-1, 1, 1); drawMesh(ball, instances: [MeshInstance()]) }
        }
    }
}

/// A leaning solid with an ink line round it, mirrored by the transform it is
/// drawn under or in the mesh itself.
@MainActor
private final class MirroredInkSketch: Sketch {
    override var canvasSize: CanvasSize { .square(128) }
    private let mirrorsTheDraw: Bool

    init(mirrorsTheDraw: Bool) {
        self.mirrorsTheDraw = mirrorsTheDraw
        super.init()
    }

    required init() {
        self.mirrorsTheDraw = false
        super.init()
    }

    override func draw() {
        background(.white)
        camera(Camera3D(eye: Vector3(0, 0, 4), target: .zero))
        ambientLight(Color(white: 0.3))
        directionalLight(.white, direction: Vector3(0.4, -0.6, -0.8), intensity: 0.6)
        fill(Color(white: 0.6))
        outline(width: 3, color: .black)
        let solid = Mesh.sphere(radius: 0.8, segments: 48, rings: 24)
            .placed(MeshInstance(position: Vector3(0.3, 0.1, 0), rotation: .aboutZ(0.6), scale: Vector3(1, 0.5, 0.8)))
        if mirrorsTheDraw {
            withState { scale(-1, 1, 1); drawMesh(solid) }
        } else {
            drawMesh(solid.placed(MeshInstance(scale: Vector3(-1, 1, 1))))
        }
    }
}

/// One fixture, two paths: a small pillar field with rotations, non-uniform
/// scales, and per-copy tints, over a floor, lit and shadowed, drawn either as
/// one instanced call or as one `drawMesh` per copy.
@MainActor
private final class InstancedABSketch: Sketch {
    override var canvasSize: CanvasSize { .square(256) }
    private let instanced: Bool

    init(instanced: Bool) {
        self.instanced = instanced
        super.init()
    }

    required init() {
        self.instanced = true
        super.init()
    }

    override func draw() {
        background(Color(hex: 0x101218))
        camera(Camera3D(eye: Vector3(6, 6, 9), target: Vector3(0, 0.8, 0)))
        ambientLight(Color(white: 0.15))
        directionalLight(Color(white: 1), direction: Vector3(-0.5, -0.85, -0.35), intensity: 1)
        castShadows()

        withState {
            fill(Color(white: 0.8))
            drawPlane(width: 14, depth: 14)
        }

        specular(0.3)
        specularSharpness(32)
        fill(Color(hex: 0xB8C4E8))

        let pillar = Mesh.box(width: 0.5, height: 1, depth: 0.5)
        var placements: [MeshInstance] = []
        for i in 0 ..< 40 {
            let a = Double(i) / 40 * .tau
            let r = 1.4 + Double(i % 5) * 0.55
            let h = 0.6 + Double((i * 7) % 11) * 0.22
            placements.append(MeshInstance(
                position: Vector3(cos(a) * r, h / 2, sin(a) * r),
                rotation: .aboutY(a),
                scale: Vector3(1, h, 0.7),
                color: Color(red: 0.6 + 0.4 * cos(a), green: 0.7, blue: 1, alpha: 1)))
        }

        if instanced {
            drawMesh(pillar, instances: placements)
        } else {
            // The per-copy tint multiplies the surface color on the instanced
            // path; the loop reproduces that by baking the product into `fill`.
            let base = Color(hex: 0xB8C4E8)
            for p in placements {
                withState {
                    translate(p.position.x, p.position.y, p.position.z)
                    rotate(p.rotation)
                    scale(p.scale.x, p.scale.y, p.scale.z)
                    if let c = p.color {
                        fill(Color(red: base.red * c.red, green: base.green * c.green,
                                   blue: base.blue * c.blue, alpha: base.alpha * c.alpha))
                    }
                    drawMesh(pillar)
                }
            }
        }
    }
}

/// One box filling the middle of a small canvas, drawn as a single instanced
/// copy with a gray tint, under a light or without one, and with temporal
/// antialiasing or without it.
@MainActor
private final class TintedCopySketch: Sketch {
    override var canvasSize: CanvasSize { .square(64) }
    private let tint: Double
    private let lit: Bool
    private let temporal: Bool

    init(tint: Double, lit: Bool, temporal: Bool) {
        self.tint = tint
        self.lit = lit
        self.temporal = temporal
        super.init()
    }

    required init() {
        self.tint = 1
        self.lit = false
        self.temporal = false
        super.init()
    }

    override func draw() {
        background(.black)
        if temporal { temporalAntialiasing() }
        camera(Camera3D(eye: Vector3(0, 0, 4), target: .zero))
        if lit {
            ambientLight(Color(white: 0.2))
            directionalLight(Color(white: 1), direction: Vector3(0, 0, -1), intensity: 0.6)
        }
        fill(Color(white: 0.6))
        drawMesh(Mesh.box(width: 2, height: 2, depth: 2),
                 instances: [MeshInstance(color: Color(white: tint))])
    }
}
