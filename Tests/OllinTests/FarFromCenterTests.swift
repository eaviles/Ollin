import COllinShaders
import CoreGraphics
import Foundation
import Metal
import Testing
import simd
@testable import Ollin

/// A scene drawn far from the world's center, camera and all, is the picture it is at
/// the center (`Drawer.worldOrigin`).
@MainActor
struct FarFromCenterTests {

    /// What the scene under test is made of. Each is a way a place reaches the GPU.
    enum Part: String, CaseIterable, Sendable {
        case placed, corners, placedMesh, copies, copiesOfFar, copiesOfFarMesh, gpuCopies, field, points, gpuPoints, keptPoints
        case lines, edges, edgesOfFarMesh, imagePlane, marks, group, volume
        case pointShadow, spotShadow, heightFog, shafts, decal, flakes, film, stone
        case layer, scene, painted, blocks, grass, sea, grid, reflections, bounce
        var isTraced: Bool { self == .reflections || self == .bounce }
        /// Filled by the sketch into a buffer of single-precision places.
        var isOnGPU: Bool { self == .gpuCopies || self == .gpuPoints || self == .reflections }
        /// A pattern of the world itself, which is another one somewhere else.
        var isLaidInTheWorld: Bool { self == .flakes || self == .film || self == .stone }
        /// Something under test that a control scene leaves out: what the light does,
        /// the copies, or the edges drawn over them.
        var hasEffect: Bool {
            [.pointShadow, .spotShadow, .gpuCopies, .shafts, .decal, .heightFog, .reflections, .bounce,
             .corners, .placedMesh, .copiesOfFarMesh, .copies, .copiesOfFar, .edges, .edgesOfFarMesh].contains(self)
        }
    }

    /// One small scene, moved whole by `away`.
    private final class World: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        var part = Part.placed
        var away = Vector3.zero
        /// Draw the scene without what `Part.hasEffect` names.
        var effectOff = false

        private let box = Mesh.box(size: 1.1)
        private let grain: Image = FarFromCenterTests.grain()
        private lazy var gpuCopies: ComputeBuffer<OllinMeshInstance> = {
            ComputeBuffer(FarFromCenterTests.spots.map { spot in
                var one = OllinMeshInstance()
                one.model = MeshInstance(position: away + spot).matrix
                one.color = SIMD4<Float>(1, 1, 1, 1)
                return one
            })
        }()
        private lazy var gpuPoints: ComputeBuffer<OllinPoint> = {
            ComputeBuffer(FarFromCenterTests.spots.map { spot in
                var one = OllinPoint()
                one.position = SIMD4<Float>((away + spot).simd3, 1)
                one.color = SIMD4<Float>(1, 0.6, 0.2, 1)
                one.size = 0.7
                return one
            })
        }()
        private lazy var field: MeshField = {
            let field = MeshField()
            field.place(box, at: FarFromCenterTests.spots.map { MeshInstance(position: $0) })
            return field
        }()
        private lazy var kept: Batch = makeBatch {
            drawPointCloud(PointCloud(positions: FarFromCenterTests.spots.map { away + $0 }, color: .orange, size: 0.7))
        }

        private var view: Camera3D {
            .perspective(eye: away + Vector3(2.2, 3, 5), target: away, near: 0.1, far: 100)
        }

        private func floor(_ color: Color = Color(white: 0.8)) {
            fill(color)
            withState { translate(away.x, away.y - 0.6, away.z); drawBox(width: 6, height: 0.1, depth: 6) }
        }
        private func at(_ spot: Vector3, _ body: () -> Void) {
            withState { translate(away.x + spot.x, away.y + spot.y, away.z + spot.z); body() }
        }
        private func boxes() {
            fill(.orange)
            for spot in FarFromCenterTests.spots { at(spot) { rotateY(0.4); drawBox(size: 1.1) } }
        }

        override func draw() {
            background(Color(white: 0.1)); noStroke()
            if part == .keptPoints { _ = kept }
            camera(view)
            switch part {
            case .pointShadow, .volume:
                pointLight(.white, at: away + Vector3(1.5, 4, 1), intensity: 1); if !effectOff { castShadows() }
            case .gpuCopies:
                directionalLight(.white, direction: Vector3(-0.8, -1, -0.5), castsShadow: !effectOff)
                if !effectOff { castShadows() }
            case .spotShadow:
                spotLight(.white, at: away + Vector3(1.5, 4, 1), direction: Vector3(-1.5, -4, -1), coneAngle: 1)
                if !effectOff { castShadows() }
            case .shafts:
                // A spot, since a point light lights no air.
                spotLight(.white, at: away + Vector3(-2, 4, -1), direction: Vector3(2, -4, 1), coneAngle: 0.8); castShadows()
                if !effectOff { fog(Color(white: 0.7), density: 0, heightFalloff: 0.6); volumetricLight(6) }
            default:
                lights()
            }
            switch part {
            case .placed:
                floor(); boxes()
            case .corners:
                floor(); fill(.orange)
                if !effectOff {
                    for spot in FarFromCenterTests.spots { drawMesh(box.transformed(by: MeshInstance(position: away + spot))) }
                }
            case .placedMesh:
                floor(); fill(.orange)
                if !effectOff { for spot in FarFromCenterTests.spots { drawMesh(box.placed(MeshInstance(position: away + spot))) } }
            case .copiesOfFarMesh:
                // A mesh whose own points stand far out, placed by a copy that moves nothing.
                floor(); fill(.orange)
                if !effectOff {
                    for spot in FarFromCenterTests.spots {
                        drawMesh(box.transformed(by: MeshInstance(position: away + spot)), instances: [MeshInstance()])
                    }
                }
            case .copies:
                floor(); fill(.orange)
                if !effectOff { at(.zero) { drawMesh(box, instances: FarFromCenterTests.spots.map { MeshInstance(position: $0) }) } }
            case .copiesOfFar:
                floor(); fill(.orange)
                if !effectOff { drawMesh(box, instances: FarFromCenterTests.spots.map { MeshInstance(position: away + $0) }) }
            case .gpuCopies:
                floor(); fill(.orange)
                stroke(.black); strokeWeight(2); featureEdges()
                drawMesh(box, instances: gpuCopies)
            case .field:
                castShadows(); floor(); fill(.orange); at(.zero) { drawMeshField(field) }
            case .points:
                floor(); at(.zero) { drawPointCloud(PointCloud(positions: FarFromCenterTests.spots, color: .orange, size: 0.7)) }
            case .gpuPoints:
                floor(); drawer.recordPointCloud(gpuPoints, count: gpuPoints.count)
            case .keptPoints:
                floor(); drawBatch(kept)
            case .lines:
                floor(); stroke(.orange); strokeWeight(6)
                for spot in FarFromCenterTests.spots { drawLine(away, away + spot * 1.5) }
            case .edges:
                floor(); fill(.orange); if !effectOff { stroke(.black); strokeWeight(3); featureEdges() }
                for spot in FarFromCenterTests.spots { at(spot) { drawBox(size: 1.1) } }
            case .edgesOfFarMesh:
                floor(); fill(.orange); if !effectOff { stroke(.black); strokeWeight(3); featureEdges() }
                for spot in FarFromCenterTests.spots { drawMesh(box.transformed(by: MeshInstance(position: away + spot))) }
                drawMesh(box.transformed(by: MeshInstance(position: away + Vector3(1.5, 0, 1.5))),
                         instances: [MeshInstance(), MeshInstance(position: Vector3(-3, 0, 0))])
            case .imagePlane:
                floor(); at(.zero) {
                    drawImage(grain, topLeft: Vector3(-1, 1.5, 0), topRight: Vector3(1, 1.5, 0),
                              bottomRight: Vector3(1, -0.5, 0), bottomLeft: Vector3(-1, -0.5, 0))
                }
            case .marks:
                boxes()
                for spot in FarFromCenterTests.spots {
                    let place = away + spot * 1.4
                    if let mark = project(place) {
                        depth(at: place); fill(.white); drawCircle(center: mark, radius: 14); noDepth()
                    }
                }
            case .group:
                fill(.orange)
                at(.zero) { drawSDF3D(.sphere(radius: 0.7).smoothUnion(.box(size: 1).at(0.6, 0.2, 0), k: 0.3)) }
            case .volume:
                floor(); at(.zero) { drawVolume(Volume.noise(width: 16, height: 16, depth: 16, seed: 3), size: 2.4) }
            case .pointShadow, .spotShadow, .shafts:
                floor(); boxes()
            case .heightFog:
                if !effectOff { fog(Color(white: 0.7), density: 0.3, heightFalloff: 0.8) }
                floor(); boxes()
            case .decal:
                if !effectOff, let decal = Decal(grain) { drawDecal(decal, at: away, width: 2, depth: 4) }
                floor(); boxes()
            case .flakes:
                var paint = Material.metal(roughness: 0.4); paint.sparkle = 1; paint.sparkleSize = 12
                material(paint); floor(); boxes()
            case .film:
                var soap = Material(); soap.iridescence = 1; soap.iridescenceFlow = 1
                material(soap); floor(); boxes()
            case .stone:
                let stone = box.triplanarTextured(grain, scale: 1.3)
                floor(); for spot in FarFromCenterTests.spots { at(spot) { drawMesh(stone) } }
            case .layer:
                let layer = makeRenderTarget()
                withTarget(layer) {
                    camera(.perspective(eye: away + Vector3(-4, 2, 3), target: away, near: 0.1, far: 100))
                    lights(); floor(); boxes()
                    fill(.white); at(Vector3(0, 1.4, 0)) { drawMeshField(field) }
                }
                drawImage(layer.image, 0, 0)
            case .scene:
                floor(); fill(.orange)
                let tree = SceneNode(position: FarFromCenterTests.spots[0], children: [
                    SceneNode(mesh: box), SceneNode(mesh: box, position: Vector3(1.6, 0.4, 0.2))])
                at(.zero) { drawScene(Scene(nodes: [tree])) }
            case .painted:
                // Thrown by a projector that stands beside the scene.
                // The picture is laid where the meshes stand when the block opens.
                let projector = Camera3D.perspective(eye: away + Vector3(-2.3, 4.1, 3.7), target: away, near: 0.1, far: 50)
                at(.zero) {
                    painted(with: grain, from: projector) {
                        fill(Color(white: 0.8))
                        withState { translate(0, -0.6, 0); drawBox(width: 6, height: 0.1, depth: 6) }
                        for spot in FarFromCenterTests.spots {
                            withState { translate(spot.x, spot.y, spot.z); rotateY(0.4); drawBox(size: 1.1) }
                        }
                    }
                }
            case .blocks:
                fill(.orange)
                at(.zero) { smoothUnion(k: 0.4) { for spot in FarFromCenterTests.spots { withState { translate(spot.x, spot.y, spot.z); drawBox(size: 0.9) } } } }
            case .grass:
                floor(); fill(.green); at(Vector3(0, -0.5, 0)) { drawStrands(StrandField(width: 5, depth: 5, count: 6000)) }
            case .sea:
                let sea = makeOceanField(Ocean(waveHeight: 0.6, patchSize: 20, seed: 6), at: 2, resolution: 64)
                at(.zero) { drawOcean(sea, segments: 64) }
            case .grid:
                // The live window's own grid, drawn around the camera's target, its fade
                // close enough to the eye to show where the eye is taken to stand.
                drawer.drawGroundGrid(OllinGridParams(
                    cameraPos: SIMD4(view.eye.simd3, 0), lineColor: SIMD4(0.5, 0.5, 0.5, 1),
                    majorColor: SIMD4(0.8, 0.8, 0.8, 1), xAxisColor: SIMD4(0.5, 0.5, 0.5, 1),
                    zAxisColor: SIMD4(0.5, 0.5, 0.5, 1), cellSize: 0.375, lineWidthPixels: 1,
                    fadeStart: 6, fadeEnd: 12, worldOrigin: .zero, originCells: .zero, originPart: .zero),
                    eye: view.eye, center: away, halfExtent: 30)
            case .reflections:
                environment(.night); if !effectOff { rayTracedReflections() }
                material(.metal(roughness: 0.05)); floor()
                material(.dielectric(roughness: 0.5)); fill(.orange); drawMesh(box, instances: gpuCopies)
            case .bounce:
                if !effectOff { globalIllumination() }
                floor(.orange); boxes()
            }
        }
    }

    /// On eighths, which a single-precision number a million units out still holds.
    fileprivate static let spots = [Vector3(-0.875, 0, 0), Vector3(0.875, 0.125, 0.25), Vector3(0.125, 0.25, -1.375)]

    fileprivate static func grain() -> Image {
        let side = 32
        var bytes: [UInt8] = []
        for y in 0 ..< side {
            for x in 0 ..< side {
                bytes += (x / 4 + y / 4) % 2 == 0 ? [255, 60, 30, 255] : [UInt8](repeating: UInt8(x * 8), count: 3) + [255]
            }
        }
        return try! Image(width: side, height: side, straightRGBA: bytes)
    }

    private func bytes(_ part: Part, away: Vector3, effectOff: Bool = false) throws -> [UInt8] {
        let world = World()
        world.part = part
        world.away = away
        world.effectOff = effectOff
        // A traced part is drawn twice with the clock held, so the second render has
        // the structure the first one built to trace.
        if part.isTraced { OllinApp.exportSettle = 2 }
        defer { OllinApp.exportSettle = 1 }
        return try Self.bytes(of: OllinApp.image(of: world, frame: 0))
    }

    private static func bytes(of image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }

    /// The share of pixels that differ by more than `levels`.
    private func moved(_ a: [UInt8], _ b: [UInt8], past levels: Int = 8) -> Double {
        var count = 0
        for i in stride(from: 0, to: a.count, by: 4)
        where (0 ..< 3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > levels }) { count += 1 }
        return Double(count) / Double(a.count / 4)
    }

    // MARK: The picture

    /// A million units out and more, every way of placing a thing draws what it draws
    /// at the center. The steps are whole ones of the origin's own grid, so the numbers
    /// the GPU reads are the same numbers.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: Part.allCases.filter { !$0.isLaidInTheWorld })
    func aSceneFarAwayIsTheSceneAtTheCenter(_ part: Part) throws {
        if part.isTraced, !Snapshot.hasRaytracing { return }
        if part == .grass, !Snapshot.hasMeshShaders { return }
        // The ground's two axes cross the center, so its picture there is taken off them,
        // and both of its places are on its coarsest lines (3,750 units apart).
        let center = part == .grid ? Vector3(15_000, 0, -30_000) : .zero
        let here = try bytes(part, away: center)
        #expect(moved(here, [UInt8](repeating: here[0], count: here.count)) > 0.05, "\(part) draws next to nothing")
        if part.hasEffect {
            let plain = try bytes(part, away: center, effectOff: true)
            #expect(moved(here, plain) > 0.005, "\(part): what is under test draws \(moved(here, plain)) of the picture")
        }
        // Two things belong to the world itself: how high a fog stands, and the ground,
        // whose lines are on the world's own tens, out where a single-precision number
        // misses the camera by units. And a buffer the sketch filled holds
        // single-precision places, which a million units out still hold an eighth.
        let up: Double = [.heightFog, .shafts].contains(part) ? 0 : 4_194_304
        let away = part == .grid ? Vector3(122_880_000, 0, -245_760_000)
                 : part.isOnGPU ? Vector3(1_048_576, 524_288, -262_144) : Vector3(8_388_608, up, -2_097_152)
        let there = try bytes(part, away: away)
        #expect(moved(here, there, past: 4) < 0.002, "\(part): \(moved(here, there, past: 4)) of the picture moved")
    }

    /// The same at places that are nobody's whole step, where the numbers round.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [1e3, 1e5, 1e7])
    func anyDistanceWillDo(_ away: Double) throws {
        for part in [Part.placed, .corners, .copiesOfFar, .pointShadow, .spotShadow] {
            let here = try bytes(part, away: .zero)
            let there = try bytes(part, away: Vector3(away * 1.37, away * 0.71, -away))
            #expect(moved(here, there) < 0.004, "\(part) at \(away): \(moved(here, there))")
        }
    }

    /// Fog that thins with height is a thing of the world, so a scene higher up stands
    /// in thinner air, and the origin taken off the heights must not change how thin.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [Part.heightFog, .shafts])
    func heightFogKeepsItsHeight(_ part: Part) throws {
        // The scene 3,000 up, under a fog whose falloff is too slow to have thinned
        // away: with an origin, and with the same fog named at the scene's own height.
        final class High: Sketch {
            override var canvasSize: CanvasSize { .square(128) }
            var up = 0.0, shafts = false, clear = false
            override func draw() {
                background(.black); noStroke()
                let falloff = 1e-3, o = Vector3(0, up, 0)
                camera(.perspective(eye: o + Vector3(0, 2, 6), target: o, near: 0.1, far: 60))
                if shafts {
                    spotLight(.white, at: o + Vector3(-2, 4, -1), direction: Vector3(2, -4, 1), coneAngle: 0.8); castShadows()
                    if !clear { fog(.white, density: 0, heightFalloff: falloff); volumetricLight(6 * (up == 0 ? exp(-3) : 1)) }
                } else {
                    lights()
                    if !clear { fog(.white, density: 0.2 * (up == 0 ? exp(-3) : 1), heightFalloff: falloff) }
                }
                fill(Color(white: 0.3)); withState { translate(0, up, 0); drawBox(size: 2) }
            }
        }
        func picture(up: Double, clear: Bool = false) throws -> [UInt8] {
            let high = High(); high.up = up; high.shafts = part == .shafts; high.clear = clear
            return try Self.bytes(of: OllinApp.image(of: high, frame: 0))
        }
        let low = try picture(up: 0), high = try picture(up: 3000)
        let air = moved(low, try picture(up: 0, clear: true))
        #expect(air > 0.05, "there is nothing in the air to see: \(air) of the picture")
        // A beam's own absorption differs between the two, so it is held to less.
        let allowed = part == .shafts ? 12 : 3
        #expect(moved(low, high, past: allowed) < 0.01, "\(moved(low, high, past: allowed)) of the picture moved")
    }

    /// A pattern laid in the world stays on the thing it is on while the camera walks
    /// over the place where the origin takes its next step, near the center and eight
    /// million units out, drawn and traced.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [Part.flakes, .film, .stone], [false, true])
    func aPatternStaysPutWhereTheOriginSteps(_ part: Part, far: Bool) throws {
        try walk(part, far: far, traced: false)
    }

    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing), arguments: [Part.flakes, .film, .stone])
    func aTracedPatternStaysPutWhereTheOriginSteps(_ part: Part) throws {
        OllinApp.pathTracedExport = PathTracing(samplesPerPixel: 4, denoises: false)
        defer { OllinApp.pathTracedExport = nil }
        try walk(part, far: true, traced: true)
    }

    private func walk(_ part: Part, far: Bool, traced: Bool) throws {
        // The two cameras stand a hair to each side of the step, over one still scene.
        final class Walk: Sketch {
            override var canvasSize: CanvasSize { .square(160) }
            var part = Part.flakes, side = 0.0, x = 2048.0, plain = false
            let stone = Mesh.box(width: 4, height: 0.2, depth: 4).triplanarTextured(FarFromCenterTests.grain(), scale: 1.3)
            override func draw() {
                background(.black); noStroke()
                let target = Vector3(x, 0, 0), eye = target + Vector3(side, 4, 4)
                camera(.perspective(eye: eye, target: target, near: 0.1, far: 60)); lights()
                FarFromCenterTests.paint(part, plain: plain, on: self)
                withState {
                    translate(x, 0, 0)
                    if part == .stone, !plain { drawMesh(stone) } else { drawBox(width: 4, height: 0.2, depth: 4) }
                }
            }
        }
        func picture(_ side: Double, plain: Bool = false) throws -> ([UInt8], Vector3) {
            let walk = Walk(); walk.part = part; walk.side = side; walk.plain = plain
            walk.x = !far ? 2048 : part == .flakes ? Self.whereTheFlakesStartOver() : 8_390_656
            OllinApp.lastPathTraceReport = nil
            let bytes = try Self.bytes(of: OllinApp.image(of: walk, frame: 0))
            if traced { #expect(OllinApp.lastPathTraceReport != nil, "the frame was not traced") }
            return (bytes, walk.drawer.worldOrigin)
        }
        let before = try picture(-1e-3), after = try picture(1e-3)
        #expect(before.1 != after.1, "both cameras stand on one side of the step: \(before.1)")
        let pattern = moved(before.0, try picture(-1e-3, plain: true).0, past: 16)
        #expect(pattern > 0.02, "\(part) lays next to nothing: \(pattern) of the picture")
        #expect(moved(before.0, after.0, past: 16) < 0.01, "\(part) at \(far ? "8e6" : "2048")\(traced ? ", traced" : ""): \(moved(before.0, after.0, past: 16)) of the picture moved")
    }

    /// The finish of a pattern under test, or a plain one in its place.
    fileprivate static func paint(_ part: Part, plain: Bool, on sketch: Sketch) {
        var paint = Material.metal(roughness: 0.4)
        if part == .flakes, !plain { paint.sparkle = 1; paint.sparkleSize = 30 }
        if part == .film { paint = Material(); if !plain { paint.iridescence = 1; paint.iridescenceFlow = 1 } }
        if part == .stone { paint = Material() }
        sketch.material(paint); sketch.fill(Color(white: 0.6))
    }

    /// A camera that pans without moving closer frames as closely on either side of a
    /// step, whatever its eye and its target round to: the pattern is sized by how
    /// far apart the two stand, worked out before either is measured.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [Part.flakes, .film])
    func aPatternStaysPutUnderAPanAcrossAStep(_ part: Part) throws {
        final class Pan: Sketch {
            override var canvasSize: CanvasSize { .square(160) }
            var part = Part.flakes, side = 0.0, plain = false
            let x = 8_390_656.0
            override func draw() {
                background(.black); noStroke()
                camera(.perspective(eye: Vector3(x + side, 4, 4), target: Vector3(x - 3.1 + side, 0, 0), near: 0.1, far: 60))
                lights()
                FarFromCenterTests.paint(part, plain: plain, on: self)
                withState { translate(x - 3.1, 0, 0); drawBox(width: 4, height: 0.2, depth: 4) }
            }
        }
        func picture(_ side: Double, plain: Bool = false) throws -> ([UInt8], Vector3) {
            let pan = Pan(); pan.part = part; pan.side = side; pan.plain = plain
            return (try Self.bytes(of: OllinApp.image(of: pan, frame: 0)), pan.drawer.worldOrigin)
        }
        let before = try picture(-1e-6), after = try picture(1e-6)
        #expect(before.1 != after.1, "both cameras stand on one side of the step: \(before.1)")
        let pattern = moved(before.0, try picture(-1e-6, plain: true).0, past: 16)
        #expect(pattern > 0.02, "\(part) lays next to nothing: \(pattern) of the picture")
        #expect(moved(before.0, after.0, past: 16) < 0.01, "\(part): \(moved(before.0, after.0, past: 16)) of the picture moved")
    }

    /// A pattern is sized by the camera its picture is drawn through, which is the
    /// last one the frame set, whichever was in force when its mesh was drawn.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [Part.flakes, .film])
    func aPatternGoesByTheCameraThatDrawsIt(_ part: Part) throws {
        final class Late: Sketch {
            override var canvasSize: CanvasSize { .square(160) }
            var part = Part.flakes, late = false, plain = false
            override func draw() {
                background(.black); noStroke()
                let drawn = Camera3D.perspective(eye: Vector3(3.1, 4, 4), target: .zero, near: 0.1, far: 60)
                camera(late ? .perspective(eye: Vector3(6.2, 8, 8), target: .zero, near: 0.1, far: 60) : drawn)
                lights()
                FarFromCenterTests.paint(part, plain: plain, on: self)
                drawBox(width: 4, height: 0.2, depth: 4)
                if late { camera(drawn) }
            }
        }
        func picture(late: Bool, plain: Bool = false) throws -> [UInt8] {
            let sketch = Late(); sketch.part = part; sketch.late = late; sketch.plain = plain
            return try Self.bytes(of: OllinApp.image(of: sketch, frame: 0))
        }
        let early = try picture(late: false)
        let pattern = moved(early, try picture(late: false, plain: true), past: 16)
        #expect(pattern > 0.02, "\(part) lays next to nothing: \(pattern) of the picture")
        #expect(moved(try picture(late: false, plain: true), try picture(late: true, plain: true)) == 0,
                "the two frames differ in more than the pattern")
        let late = try picture(late: true)
        #expect(moved(early, late) < 0.001, "\(part): \(moved(early, late)) of the picture moved")
    }

    /// A pattern drawn in a layer is sized by the layer's own camera, whatever camera
    /// the canvas sets after it or another layer set before it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPatternInALayerGoesByTheLayersCamera() throws {
        final class Layered: Sketch {
            override var canvasSize: CanvasSize { .square(160) }
            var canvasEye = Vector3.zero, firstEye = Vector3(3.1, 4, 4), plain = false
            override func draw() {
                background(.black); noStroke()
                // A layer set up first, with a camera of its own, and never shown.
                withTarget(makeRenderTarget()) {
                    camera(.perspective(eye: firstEye, target: .zero, near: 0.1, far: 60))
                    lights(); drawBox(size: 1)
                }
                let layer = makeRenderTarget()
                withTarget(layer) {
                    background(.black); noStroke()
                    camera(.perspective(eye: Vector3(3.1, 4, 4), target: .zero, near: 0.1, far: 60))
                    lights()
                    FarFromCenterTests.paint(.flakes, plain: plain, on: self)
                    drawBox(width: 4, height: 0.2, depth: 4)
                }
                drawImage(layer.image, 0, 0)
                camera(.perspective(eye: canvasEye, target: .zero, near: 0.1, far: 60))
            }
        }
        func picture(canvasEye: Vector3, firstEye: Vector3 = Vector3(3.1, 4, 4), plain: Bool = false) throws -> [UInt8] {
            let sketch = Layered(); sketch.canvasEye = canvasEye; sketch.firstEye = firstEye; sketch.plain = plain
            return try Self.bytes(of: OllinApp.image(of: sketch, frame: 0))
        }
        let same = Vector3(3.1, 4, 4), farther = Vector3(6.2, 8, 8)
        let flakes = try picture(canvasEye: same)
        let pattern = moved(flakes, try picture(canvasEye: same, plain: true), past: 16)
        #expect(pattern > 0.02, "the layer lays next to nothing: \(pattern) of the picture")
        #expect(moved(try picture(canvasEye: same, plain: true), try picture(canvasEye: farther, plain: true)) == 0,
                "the canvas's camera changes more than the pattern")
        let other = try picture(canvasEye: farther)
        #expect(moved(flakes, other) < 0.001, "\(moved(flakes, other)) of the picture moved")
        // Nor by the camera of a layer drawn before it.
        let afterAnother = try picture(canvasEye: same, firstEye: farther)
        #expect(moved(flakes, afterAnother) < 0.001, "\(moved(flakes, afterAnother)) moved under another layer's camera")
    }

    /// A fog that thins with height is as thick just over a step of the origin's height
    /// as just under it, where the density at the origin's own height is past what a
    /// single-precision number holds (e^-164).
    @Test(.enabled(if: Snapshot.hasMetal))
    func fogStaysWhereTheOriginStepsUp() throws {
        final class Down: Sketch {
            override var canvasSize: CanvasSize { .square(128) }
            var high = 2047.0, clear = false
            override func draw() {
                background(.black); noStroke()
                camera(.perspective(eye: Vector3(0, high, 3), target: Vector3(0, high - 5, 0), near: 0.5, far: 6000))
                lights()
                if !clear { fog(.white, density: 0.04, heightFalloff: 0.04) }
                fill(Color(white: 0.25))
                withState { translate(0, -0.1, 0); drawBox(width: 40_000, height: 0.2, depth: 40_000) }
            }
        }
        func picture(_ high: Double, clear: Bool = false) throws -> ([UInt8], Vector3) {
            let down = Down(); down.high = high; down.clear = clear
            return (try Self.bytes(of: OllinApp.image(of: down, frame: 0)), down.drawer.worldOrigin)
        }
        let under = try picture(2047), over = try picture(2049)
        #expect(under.1.y == 0 && over.1.y == 4096, "the origin stands at \(under.1) and \(over.1)")
        let air = moved(under.0, try picture(2047, clear: true).0)
        #expect(air > 0.5, "the fog covers \(air) of the picture")
        #expect(moved(under.0, over.0, past: 4) < 0.01, "\(moved(under.0, over.0, past: 4)) of the picture moved")
    }

    /// Fog stays where it belongs on a long ray that falls steeply through thin air
    /// (its height changes a lot though its slope in the fog's own terms is small),
    /// and a camera far under the fog's base, where the density is past a float,
    /// sees it opaque, as a camera in fog that thick at the center does.
    @Test(.enabled(if: Snapshot.hasMetal))
    func fogHoldsOnALongRayAndUnderItsOwnBase() throws {
        final class Steep: Sketch {
            override var canvasSize: CanvasSize { .square(96) }
            var high = 2_097_152.0, thin = true, clear = false, beams = false
            override func draw() {
                background(.black); noStroke()
                let span = thin ? 3e6 : 50
                camera(.perspective(eye: Vector3(0, high, 0), target: Vector3(0, high - 4, 0.4), near: 0.5, far: span))
                lights()
                if beams {
                    // Air with no fog in it scatters beams at a strength of its own, and
                    // nothing on the way to this one dims them.
                    directionalLight(.white, direction: Vector3(0.3, -1, 0.2))
                    fog(.white, density: 0, heightFalloff: 0.6); volumetricLight(6)
                }
                if !clear && !beams {
                    if thin { fog(.white, density: 1.0 / 16384, heightFalloff: 1.0 / 16384) }
                    else { fog(.white, density: high == 0 ? 1000 : 0.04, heightFalloff: 0.04) }
                }
                fill(Color(white: 0.25))
                let ground = thin ? 0.0 : high - 5
                withState { translate(0, ground - 0.1, 0); drawBox(width: 8e6, height: 0.2, depth: 8e6) }
            }
        }
        func picture(_ high: Double, thin: Bool, clear: Bool = false, beams: Bool = false) throws -> [UInt8] {
            let steep = Steep(); steep.high = high; steep.thin = thin; steep.clear = clear; steep.beams = beams
            return try Self.bytes(of: OllinApp.image(of: steep, frame: 0))
        }
        // Two million units of air at a 16,384th each: about 63% fog over the ground.
        let long = try picture(2_097_152, thin: true)
        let air = moved(long, try picture(2_097_152, thin: true, clear: true))
        #expect(air > 0.5, "the fog covers \(air) of the picture")
        // 4,096 under its base, fog with a falloff of 0.04 is e^164 times as thick.
        let under = try picture(-4096, thin: false), opaque = try picture(0, thin: false)
        #expect(moved(opaque, try picture(0, thin: false, clear: true)) > 0.5, "the thick fog at the center shows nothing")
        #expect(moved(under, opaque, past: 4) < 0.01, "\(moved(under, opaque, past: 4)) of the picture differs from opaque fog")
        // Beams marched through air that thick stay numbers: a pixel that is not one
        // comes out black.
        let lit = try picture(-4096, thin: false, beams: true)
        let dark = stride(from: 0, to: lit.count, by: 4).filter { max(lit[$0], lit[$0 + 1], lit[$0 + 2]) < 16 }.count
        #expect(Double(dark) / Double(lit.count / 4) < 0.01, "\(dark) pixels came out black under the beams")
    }

    /// A recording is measured from a point of its own, and drawn through a frame
    /// measured from another, where a live draw of the same points would be.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aRecordingDrawsWhereItWasMade() throws {
        final class Replay: Sketch {
            override var canvasSize: CanvasSize { .square(160) }
            var replays = true
            // Its first point rounds to 8,388,608; the camera's eye to 8,392,704.
            let at = Vector3(8_390_655, 0, 0)
            lazy var cloud = PointCloud(positions: FarFromCenterTests.spots.map { at + $0 }, color: .orange, size: 0.7)
            lazy var kept: Batch = makeBatch { drawPointCloud(cloud) }
            override func draw() {
                background(Color(white: 0.1)); noStroke()
                if replays { _ = kept }
                camera(.perspective(eye: at + Vector3(2.2, 3, 5), target: at, near: 0.1, far: 100))
                if replays { drawBatch(kept) } else { drawPointCloud(cloud) }
            }
        }
        let live = Replay(); live.replays = false
        let replay = Replay()
        let drawn = try Self.bytes(of: OllinApp.image(of: live, frame: 0))
        let replayed = try Self.bytes(of: OllinApp.image(of: replay, frame: 0))
        #expect(replay.kept.anchor != replay.drawer.worldOrigin, "the recording is measured from the frame's origin")
        #expect(moved(drawn, [UInt8](repeating: drawn[0], count: drawn.count)) > 0.02, "the points draw next to nothing")
        #expect(moved(drawn, replayed, past: 4) < 0.002, "\(moved(drawn, replayed, past: 4)) of the picture moved")
    }

    /// The place, about eight million units out, where the walk's origin steps over the
    /// place the flakes' count starts over (every 2^20 cells): the walk's camera frames
    /// from √32 units, so its cells are √32 x 0.0022 x 30 units, and its origin steps
    /// every 4,096 units, half a step either side of the walk's place.
    static func whereTheFlakesStartOver() -> Double {
        let cell = Double(Float(32.0.squareRoot()) * 0.0022 * 30)
        for k in 20... {
            let wrap = Double(k) * 1_048_576 * cell, low = (wrap / 4096).rounded(.down) * 4096
            // a start-over well inside the step, so no rounding moves it out
            if wrap - low > 1024, wrap - low < 3072 { return low + 2048 }
        }
        return 0
    }

    /// The same with the frame traced.
    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing), arguments: [Part.placed])
    func aTracedSceneFarAwayIsTheOneAtTheCenter(_ part: Part) throws {
        OllinApp.pathTracedExport = PathTracing(samplesPerPixel: 4, denoises: false)
        defer { OllinApp.pathTracedExport = nil }
        func traced(_ away: Vector3) throws -> [UInt8] {
            OllinApp.lastPathTraceReport = nil
            let picture = try bytes(part, away: away)
            #expect(OllinApp.lastPathTraceReport != nil, "the frame at \(away) was not traced")
            return picture
        }
        let here = try traced(.zero), there = try traced(Vector3(8_388_608, 4_194_304, -2_097_152))
        #expect(moved(here, [UInt8](repeating: here[0], count: here.count)) > 0.05, "\(part) draws next to nothing")
        #expect(moved(here, there) < 0.01, "\(part): \(moved(here, there)) of the picture moved")
    }

    /// A scene written to a file holds the places the sketch gave, and the hidden lines
    /// of one are those of the same scene at the center.
    @Test func whatLeavesTheRendererIsInTheSketchsOwnWorld() throws {
        let world = World(), away = Vector3(1_048_576, 0, 0)
        world.away = away
        let scene = try OllinApp.spatialScene(of: world)
        let places = scene.nodes.map { Double($0.localTransform.columns.3.x) }
        #expect(places.contains { abs($0 - (away.x + Self.spots[0].x)) < 0.1 }, "the boxes were written at \(places)")
        #expect(scene.cameras.first?.eye.x == away.x + 2.2)

        func lines(_ away: Vector3) -> [Vector2] {
            let sketch = World(); sketch.width = 160; sketch.height = 160; sketch.drawer.beginFrame()
            sketch.camera(.perspective(eye: away + Vector3(2.2, 3, 5), target: away))
            sketch.translate(away.x, away.y, away.z)
            return sketch.lineDrawing(of: Mesh.box(size: 2)).paths.flatMap(\.points)
        }
        let here = lines(.zero), there = lines(Vector3(1e7, 3e6, 0))
        #expect(here.count == there.count && !here.isEmpty)
        for (a, b) in zip(here, there) { #expect(a.distance(to: b) < 0.01, "\(a) and \(b)") }

        // A mesh whose own points stand far out draws the same lines, at a place with
        // a fraction in it (a whole number that far out is one a float holds).
        let sketch = World(); sketch.width = 160; sketch.height = 160; sketch.drawer.beginFrame()
        let out = Vector3(10_000_000.3, 3_000_000.7, 0.4)
        sketch.camera(.perspective(eye: out + Vector3(2.2, 3, 5), target: out))
        let far = sketch.lineDrawing(of: Mesh.box(size: 2).transformed(by: MeshInstance(position: out))).paths.flatMap(\.points)
        #expect(far.count == here.count)
        for (a, b) in zip(here, far) { #expect(a.distance(to: b) < 0.01, "\(a) and \(b)") }

        // A transform whose single-precision copy rounds to nothing still moves the
        // lines: measured, a scale of 1 + 2^-25 a long way out is a third of a unit.
        let flat = World(); flat.width = 160; flat.height = 160; flat.drawer.beginFrame()
        let e = Vector3(8_388_608, 0, 0)
        flat.camera(.orthographic(eye: e, target: e + Vector3(1, 0, 1), height: 4, far: 3e7))
        flat.translate(e.x, e.y, e.z); flat.scale(1 + 0x1p-25, 1, 1)
        let p = Vector3(16_777_216, 0, 16_777_216)
        let corner = try #require(flat.project(p))
        let drawn = flat.lineDrawing(of: Mesh(positions: [p, p + Vector3(0, 1, 0), p + Vector3(0, 0, 1)], indices: [0, 1, 2]))
            .paths.flatMap(\.points)
        #expect(drawn.contains { $0.distance(to: corner) < 0.5 }, "the corner falls at \(corner), the lines at \(drawn)")
    }

    /// The eyes of a stereo pair are named in the sketch's world, and the renderer
    /// draws through them measured like everything else.
    @Test func anEyeFarAwayStandsHalfASeparationOff() throws {
        let world = World(); world.away = Vector3(5e6, 0, 0)
        world.drawer.beginFrame(); world.draw()
        let center = try #require(world.drawer.sketchCamera)
        let pair = center.stereoPair(StereoGeometry(interocular: 0.1), aspect: 1)
        world.drawer.aimStereoEye(pair.left, previous: nil)
        let left = try #require(world.drawer.camera3D).eye
        world.drawer.aimStereoEye(pair.right, previous: nil)
        let right = try #require(world.drawer.camera3D).eye
        #expect(abs(left.distance(to: right) - 0.1) < 1e-6)
        #expect(left.length < 5000, "the eye is handed over at \(left)")
    }

    // MARK: The origin

    /// Close to the center nothing is moved; farther out what is left over is small
    /// beside what the camera frames, however large or small that is.
    @Test func theOriginGoesByHowCloselyTheCameraFrames() {
        func origin(_ eye: Vector3, _ target: Vector3) -> Vector3 {
            Drawer.worldOrigin(for: .perspective(eye: eye, target: target))
        }
        #expect(origin(Vector3(0, 2, 5), .zero) == .zero)
        #expect(origin(Vector3(1500, 0, 0), Vector3(1495, 0, 0)) == .zero)
        for scale in [1e-3, 0.4, 5, 900, 1e6] {
            for away in [1e2, 1e5, 1e9] {
                let eye = Vector3(away * scale, -away * scale * 0.3, 7 * scale), target = eye + Vector3(0, 0, -scale)
                let o = origin(eye, target)
                let left = eye - o
                for v in [left.x, left.y, left.z] { #expect(abs(v) <= 512 * scale * 1.0001, "\(v) is left at \(away) of \(scale)") }
                for v in [o.x, o.y, o.z] where v != 0 {
                    #expect(Double(Float(v)) == v, "\(v) is not a number the GPU can hold")
                }
            }
        }
        // A flat camera looking at the center from a long way back is at the center,
        // when its far plane reaches it.
        #expect(Drawer.worldOrigin(for: .orthographic(eye: Vector3(0, 0, 1e6), target: .zero, height: 4, far: 2e6)) == .zero)
        #expect(Drawer.worldOrigin(for: .orthographic(eye: Vector3(1e6, 0, 10), target: Vector3(1e6, 0, 0), height: 4)).x == 1e6.rounded(to: 2048))
        // A flat camera at the center aimed at a place far out, with the center out of
        // its frame, is measured from that place.
        let x = 16_777_216.0
        let aimed = Drawer.worldOrigin(for: .orthographic(eye: .zero, target: Vector3(x, 0, x), height: 4, far: 5e7))
        #expect(aimed.distance(to: Vector3(x, 0, x)) <= 2048 * 1.5, "measured from \(aimed)")
        // A camera aimed at its own place frames as closely as its near plane.
        // (128 past a 4,096 step, which a framing a few units across would round away.)
        let own = Drawer.worldOrigin(for: .perspective(eye: Vector3(x + 128, 0, 5), target: Vector3(x + 128, 0, 5)))
        #expect(abs(own.x - (x + 128)) <= 32, "measured from \(own)")
        for odd in [Camera3D.perspective(eye: Vector3(1e300, 0, 0), target: .zero),
                    .perspective(eye: Vector3(.nan, 0, 0), target: .zero),
                    .perspective(eye: Vector3(0, .infinity, 5), target: .zero),
                    .perspective(eye: Vector3(0, 0, 5), target: Vector3(.nan, 0, 0)),
                    .orthographic(eye: Vector3(0, 0, .infinity), target: .zero, height: 4)] {
            let o = Drawer.worldOrigin(for: odd)
            #expect(o.x.isFinite && o.y.isFinite && o.z.isFinite)
            // Through the sketch's own call, the camera is repaired first.
            let sketch = World(); sketch.width = 160; sketch.height = 160; sketch.drawer.beginFrame()
            sketch.camera(odd)
            let drawn = sketch.drawer.worldOrigin, camera = sketch.drawer.camera3D
            #expect(drawn.x.isFinite && drawn.y.isFinite && drawn.z.isFinite, "\(odd.eye) is measured from \(drawn)")
            #expect([camera?.eye.x, camera?.eye.y, camera?.eye.z, camera?.target.x, camera?.target.y, camera?.target.z]
                        .allSatisfy { $0?.isFinite == true }, "\(odd.eye) is drawn as \(String(describing: camera))")
        }
    }

    /// The live grid counts the origin in whole cells exactly, as far out as a double
    /// goes: every level of lines, read the way its shader reads the count, falls
    /// where the place's own count puts it.
    @Test func theGridCountsItsCellsExactlyAnywhere() {
        func phase(_ v: Double, base: Double, level: Int) -> Double {
            let c = Drawer.gridCells(of: v, base: base)
            let lower = (Double(c.low) + Double(c.part)) * 1e-9
            if level <= 9 {
                let d = pow(10, Double(level))
                return (Double(c.low).truncatingRemainder(dividingBy: d) + Double(c.part)) / d
            }
            if level <= 18 {
                let d = pow(10, Double(level - 9))
                return (Double(c.high).truncatingRemainder(dividingBy: d) + lower) / d
            }
            let s = pow(10, Double(level - 18)), r = Double(c.top) / s + (Double(c.high) + lower) / (s * 1e9)
            return r - r.rounded(.down)
        }
        // How far apart two phases are, a line at 0 being the line at 1.
        func apart(_ a: Double, _ b: Double) -> Double { let d = abs(a - b); return min(d, 1 - d) }
        for n in [Int64(1) << 60, -(Int64(1) << 60), Int64(3) << 58, Int64(1) << 59, 123_456_789_012, -5] {
            for level in [1, 3, 9, 12, 18] {
                let d = Int64(pow(10, Double(level)).rounded())
                let expected = Double(((n % d) + d) % d) / Double(d)
                #expect(apart(phase(Double(n), base: 1, level: level), expected) < 1e-6, "\(n) at level \(level)")
            }
            // 10^19 cells, past a 64-bit integer's own tens.
            let wide = Double(n) / 1e19
            #expect(apart(phase(Double(n), base: 1, level: 19), wide - wide.rounded(.down)) < 1e-6, "\(n) at level 19")
        }
        let c = Drawer.gridCells(of: 1e6, base: 0.375)
        #expect(c.low == 2_666_666 && c.high == 0 && c.top == 0 && abs(Double(c.part) - 2.0 / 3) < 1e-6)
    }

    /// The sketch is answered in its own world, whatever the GPU is handed.
    @Test func theSketchNeverSeesTheOrigin() throws {
        let world = World(), away = Vector3(3e6, 1e6, -2e6)
        world.part = .marks; world.away = away
        let near = World(); near.part = .marks
        for sketch in [world, near] { sketch.width = 160; sketch.height = 160; sketch.drawer.beginFrame(); sketch.draw() }
        #expect(world.drawer.worldOrigin != .zero)
        #expect(world.activeCamera?.eye == away + Vector3(2.2, 3, 5))
        for spot in Self.spots {
            let there = try #require(world.project(away + spot)), here = try #require(near.project(spot))
            #expect(there.distance(to: here) < 1e-5, "\(there) and \(here)")
        }
        let ray = try #require(world.cameraRay(through: Vector2(80, 80)))
        #expect(ray.origin.distance(to: away + Vector3(2.2, 3, 5)) < 0.2, "the ray starts at \(ray.origin)")
        world.drawer.beginFrame()
        #expect(world.drawer.worldOrigin == .zero && world.drawer.modelIsIdentity)
    }

    /// Small steps over a long way add up: a transform keeps its digits until the frame
    /// is measured.
    @Test func aTransformKeepsItsDigits() {
        let sketch = World(); sketch.drawer.beginFrame()
        sketch.camera(.perspective(eye: Vector3(1e7, 0, 5), target: Vector3(1e7, 0, 0)))
        sketch.translate(1e7, 0, 0)
        for _ in 0 ..< 100 { sketch.translate(0.01, 0, 0) }
        let place = Double(sketch.drawer.modelMatrix.columns.3.x) + sketch.drawer.worldOrigin.x
        #expect(abs(place - (1e7 + 1)) < 1e-3, "a hundred steps of 0.01 came to \(place - 1e7)")
    }

    // MARK: From one frame to the next

    /// A block that moves says by how much wherever it stands, and so does a run of
    /// copies, over a frame where the origin steps too.
    @Test func aMoverFarAwayMovesByWhatItMoved() throws {
        final class Walker: Sketch {
            var at = Vector3.zero
            override func draw() {
                camera(.perspective(eye: at + Vector3(0, 0, 5), target: at)); temporalAntialiasing()
                withMotion("one") { withState { translate(at.x, at.y, at.z); drawBox() } }
                withMotion("many") { drawMesh(.box(), instances: [MeshInstance(position: at + Vector3(2, 0, 0))]) }
            }
        }
        // 2,048 units either side of a step of the origin's grid.
        for start in [Vector3(0, 0, 0), Vector3(1e6, 0, 0), Vector3(1_050_623.9, 0, 0)] {
            let walker = Walker()
            walker.at = start
            walker.performDraw()
            walker.at = start + Vector3(0.25, 0, 0)
            walker.performDraw()
            let drawer = walker.drawer
            let range = try #require(drawer.moverRanges.first)
            let stands = (walker.at - drawer.worldOrigin).simd3
            let stood = range.previousOfCurrent * SIMD4<Float>(stands, 1)
            #expect(abs(stands.x - stood.x - 0.25) < 1e-3, "at \(start.x) the box moved by \(stands.x - stood.x)")
            let before = try #require(drawer.moverPreviousInstances.first), now = try #require(drawer.meshInstances.first)
            #expect(abs(now.model.columns.3.x - before.columns.3.x - 0.25) < 1e-3,
                    "at \(start.x) the copy moved by \(now.model.columns.3.x - before.columns.3.x)")
            let previous = try #require(drawer.previousCamera3D), camera = try #require(drawer.camera3D)
            #expect(abs(camera.eye.x - previous.eye.x - 0.25) < 1e-6)
        }
    }

    /// A mesh drawn as copies is kept from a point one of its faces uses, rounded
    /// to about its own size far out, and from the center near it.
    @Test func aMeshIsKeptFromAPlaceItUses() {
        let stray = Mesh(positions: [Vector3(16_777_216, 0, 0), .zero, Vector3(0.25, 0, 0), Vector3(0, 1, 0)],
                         indices: [1, 2, 3])
        #expect(Drawer.anchor(of: stray) == .zero, "a point no face uses chose \(Drawer.anchor(of: stray))")
        // A mesh far smaller than 4,096 units, far out, keeps its width as kept.
        let tiny = Mesh.box(size: 0.00002).transformed(by: MeshInstance(position: Vector3(8_389_632, 0, 0)))
        let anchor = Drawer.anchor(of: tiny)
        let xs = tiny.positions.map { Float($0.x - anchor.x) }
        let width = Double(xs.max()! - xs.min()!)
        #expect(abs(width - 0.00002) < 0.00002 * 0.01, "kept \(width) wide from \(anchor.x)")
        #expect(Drawer.anchor(of: Mesh.box(size: 1).transformed(by: MeshInstance(position: Vector3(2000, -2000, 0)))) == .zero)
    }

    /// A mesh whose anchor changes from one frame to the next (its first point crossed
    /// a step) has not moved for that: last frame's copy, taken from the new anchor,
    /// stands where this frame's does.
    @Test func aMeshWhoseAnchorChangesHasNotMoved() throws {
        final class Turner: Sketch {
            var rotated = false
            override func draw() {
                camera(.perspective(eye: Vector3(2048, 0.5, 5), target: Vector3(2048, 0.5, 0))); temporalAntialiasing()
                let corners = [Vector3(2047, 0, 0), Vector3(2049, 0, 0), Vector3(2048, 1, 0)]
                // The same triangle, its corners named from another one.
                let mesh = Mesh(positions: corners, indices: rotated ? [1, 2, 0] : [0, 1, 2])
                withMotion("copies") { drawMesh(mesh, instances: [MeshInstance()]) }
            }
        }
        let turner = Turner()
        turner.performDraw()
        turner.rotated = true
        turner.performDraw()
        let drawer = turner.drawer
        let before = try #require(drawer.moverPreviousInstances.first), now = try #require(drawer.meshInstances.first)
        #expect(now.model.columns.3.x != 0 || drawer.worldOrigin.x != 0, "the anchor never changed")
        let moved = now.model.columns.3 - before.columns.3
        #expect(simd_length(SIMD3<Float>(moved.x, moved.y, moved.z)) < 1e-3, "the copy moved by \(moved)")
    }

    /// A history no pass used while frames were measured from far away comes back
    /// with every digit it had.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anIdleHistoryComesBackWithItsDigits() throws {
        let renderer = try makeRenderer()
        let far = World(); far.away = Vector3(16_777_216, 0, 0); far.performDraw()
        renderer.beginStatefulEncode(far.drawer)
        let texture = try #require(renderer.makeFloatResolve(width: 4, height: 4))
        let slot = MetalRenderer.SSRHistorySlot(a: texture, b: texture, w: 4, h: 4)
        let eye = SIMD3<Float>(0.25, 3, 5)
        slot.previousEye = eye
        slot.previousViewProjection = Camera3D.perspective(eye: Vector3(0.25, 3, 5), target: Vector3(0.25, 0, 0))
            .drawnViewProjection(aspect: 1)
        let kept = slot.previousViewProjection
        renderer.taaHistory = slot
        let probes = MetalRenderer.GIProbeState(irrA: texture, irrB: texture, depA: texture, depB: texture,
                                                offA: texture, offB: texture)
        probes.origin = SIMD3<Float>(0.25, -1.5, 2)
        renderer.giState = probes
        // A frame at the center, which does not use them.
        let center = World(); center.performDraw()
        #expect(center.drawer.worldOrigin == .zero)
        renderer.beginStatefulEncode(center.drawer)
        far.performDraw()
        renderer.beginStatefulEncode(far.drawer)
        #expect(slot.previousEye == eye, "the eye came back at \(slot.previousEye)")
        #expect(slot.previousViewProjection == kept)
        #expect(probes.origin == SIMD3<Float>(0.25, -1.5, 2), "the probes came back at \(probes.origin)")
    }

    /// A move, a turn about one axis, and a scale compose onto a placement as the
    /// full products do.
    @Test func aStepComposesAsTheFullProduct() {
        let m = Drawer.translation3(Vector3(8_388_608.5, -3, 2)) * Drawer.rotation3(0.7, axis: Vector3(1, 2, 3).normalized)
            * simd_double4x4(diagonal: SIMD4<Double>(2, 0.5, 3, 1))
        func near(_ a: simd_double4x4, _ b: simd_double4x4) -> Bool {
            (0..<4).allSatisfy { simd_length(a[$0] - b[$0]) <= 1e-15 * max(1, simd_length(b[$0])) }
        }
        #expect(near(m.translated(by: Vector3(1.25, -2, 7)), m * Drawer.translation3(Vector3(1.25, -2, 7))))
        for (n, axis) in [(0, Vector3.unitX), (1, .unitY), (2, .unitZ)] {
            #expect(near(m.turned(1.3, about: n), m * Drawer.rotation3(1.3, axis: axis)), "about axis \(n)")
        }
        #expect(near(m.scaled(2, -1, 0.25), m * simd_double4x4(diagonal: SIMD4<Double>(2, -1, 0.25, 1))))
    }

    /// A state saved before the frame's camera comes back measured from the point
    /// that camera chose.
    @Test func aStateSavedBeforeTheCameraComesBackMeasured() {
        let world = World(); world.drawer.beginFrame()
        world.translate(8_388_608, 0, 2.5)
        world.pushState()
        world.camera(.perspective(eye: Vector3(8_388_608, 3, 9), target: Vector3(8_388_608, 0, 0)))
        world.popState()
        let drawer = world.drawer
        #expect(drawer.worldOrigin != .zero)
        #expect(drawer.modelMatrix == simd_float4x4(drawer.worldModel.measured(from: drawer.worldOrigin)),
                "the model stands at \(drawer.modelMatrix.columns.3)")
    }

    private func makeRenderer() throws -> MetalRenderer {
        let device = try #require(MTLCreateSystemDefaultDevice())
        return try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                 sampleCount: ollinPreferredSampleCount(device))
    }

    /// What the renderer kept from the frame before is measured from this frame's
    /// origin: the same place lands on the same spot of the older picture.
    @Test(.enabled(if: Snapshot.hasMetal))
    func whatAFrameLeavesBehindMovesWithTheOrigin() throws {
        let renderer = try makeRenderer()
        // Two frames of one sketch, whose cameras stand either side of a step of
        // the origin's grid. One sketch, since what the renderer keeps is one
        // run's: a frame of another sketch would start it over.
        let world = World()
        func frame(_ eye: Vector3) -> Vector3 {
            world.away = eye - Vector3(2.2, 3, 5); world.performDraw()
            return world.drawer.worldOrigin
        }
        let first = frame(Vector3(2040, 3, 5))
        let camera = Camera3D.perspective(eye: Vector3(2040, 3, 5), target: Vector3(2040, 0, 0))
        let place = Vector3(2040.5, 0.25, -1)
        renderer.beginStatefulEncode(world.drawer)
        let texture = try #require(renderer.makeFloatResolve(width: 4, height: 4))
        func slot() -> MetalRenderer.SSRHistorySlot {
            let slot = MetalRenderer.SSRHistorySlot(a: texture, b: texture, w: 4, h: 4)
            slot.previousViewProjection = camera.measured(from: first).drawnViewProjection(aspect: 1)
            slot.previousEye = (camera.eye - first).simd3
            return slot
        }
        let kept = [slot(), slot(), slot(), slot()]
        renderer.taaHistory = kept[0]; renderer.rtReflectHistory = kept[1]; renderer.causticsHistory = kept[2]
        renderer.ssrHistorySlots[.init(source: "here", occurrence: 0)] = kept[3]
        let probes = MetalRenderer.GIProbeState(irrA: texture, irrB: texture, depA: texture, depB: texture,
                                                offA: texture, offB: texture)
        probes.origin = (place - first).simd3
        probes.cascades = [.init(origin: (place - first).simd3, spacing: 1, counts: SIMD3(2, 2, 2), scrolls: .one)]
        renderer.giState = probes
        func landed(_ slot: MetalRenderer.SSRHistorySlot, _ origin: Vector3) -> SIMD2<Float> {
            let clip = slot.previousViewProjection * SIMD4<Float>((place - origin).simd3, 1)
            return SIMD2(clip.x, clip.y) / clip.w
        }
        let before = landed(kept[0], first)
        let second = frame(Vector3(2060, 3, 5))
        #expect(first != second)
        renderer.beginStatefulEncode(world.drawer)
        for slot in kept {
            #expect(simd_distance(landed(slot, second), before) < 1e-3, "\(before) became \(landed(slot, second))")
            #expect(simd_distance(slot.previousEye, (camera.eye - second).simd3) < 1e-2)
        }
        #expect(simd_distance(probes.origin, (place - second).simd3) < 1e-2)
        #expect(simd_distance(probes.cascades[0].origin, (place - second).simd3) < 1e-2)
    }

    /// A frame with no camera leaves what earlier frames kept where it was: taken to
    /// the world's center and back, a place sixteen million units out would come back
    /// a quarter of a unit off.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aFrameWithNoCameraKeepsWhatWasKept() throws {
        final class Flat: Sketch { override func draw() { background(.black) } }
        let renderer = try makeRenderer()
        let world = World(); world.away = Vector3(16_777_216, 0, 0); world.performDraw()
        #expect(world.drawer.worldOrigin != .zero)
        renderer.beginStatefulEncode(world.drawer)
        let texture = try #require(renderer.makeFloatResolve(width: 4, height: 4))
        let slot = MetalRenderer.SSRHistorySlot(a: texture, b: texture, w: 4, h: 4)
        let eye = SIMD3<Float>(0.25, 3, 5)
        slot.previousEye = eye
        slot.previousViewProjection = Camera3D.perspective(eye: Vector3(0.25, 3, 5), target: Vector3(0.25, 0, 0))
            .drawnViewProjection(aspect: 1)
        let kept = slot.previousViewProjection
        renderer.taaHistory = slot
        let flat = Flat(); flat.performDraw()
        renderer.beginStatefulEncode(flat.drawer)
        world.performDraw()
        renderer.beginStatefulEncode(world.drawer)
        #expect(slot.previousEye == eye, "the eye came back at \(slot.previousEye)")
        #expect(slot.previousViewProjection == kept)
    }

    /// A copy the GPU placed stands in front of a mover there as it does here: the
    /// motion buffer keeps no motion where the mover is hidden.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aGPUPlacedCopyHidesAMoverFarAway() throws {
        final class Hidden: Sketch {
            override var canvasSize: CanvasSize { .square(64) }
            var away = Vector3.zero, step = 0.0
            lazy var front: ComputeBuffer<OllinMeshInstance> = {
                var one = OllinMeshInstance()
                one.model = MeshInstance(position: away + Vector3(0, 0, 4)).matrix
                one.color = SIMD4<Float>(1, 1, 1, 1)
                return ComputeBuffer([one])
            }()
            override func draw() {
                ortho(eye: away + Vector3(0, 0, 10), target: away, height: 8, near: 1, far: 40)
                temporalAntialiasing()
                drawMesh(.box(size: 3), instances: front)
                withMotion("behind") { withState { translate(away.x + step, away.y, away.z); drawBox(size: 5) } }
            }
        }
        let renderer = try makeRenderer()
        for away in [Vector3.zero, Vector3(4_194_304, 0, 0)] {
            let hidden = Hidden(); hidden.away = away
            hidden.performDraw()
            let previous = try #require(hidden.drawer.camera3D).drawnViewProjection(aspect: 1)
            hidden.step = 0.5
            hidden.performDraw()
            let field = try #require(renderer.debugVelocityReadback(hidden.drawer, width: 64, height: 64,
                                                                    previousViewProjection: previous))
            let middle = field[32 * 64 + 32], side = field[32 * 64 + 50]
            #expect(middle.x <= 0.5 * OLLIN_VELOCITY_NONE, "at \(away.x) the copy in front hides nothing: \(middle)")
            #expect(abs(side.x + 4) < 0.2, "at \(away.x) the mover in the open moved \(side)")
        }
    }
}

private extension Double {
    func rounded(to step: Double) -> Double { (self / step).rounded() * step }
}
