import COllinShaders
import CoreGraphics
import Foundation
import Testing
import simd
@testable import Ollin

/// The depth buffer a camera draws into: 1 at the near plane, 0 at the far one, and
/// fine enough that two surfaces close together keep their order wherever they stand.
@MainActor
struct CameraDepthTests {

    private static let measured = CameraIntrinsics(fx: 500, fy: 480, cx: 300, cy: 250, width: 640, height: 480)

    private static let cameras: [(String, Camera3D)] = {
        let eye = Vector3(2, 1, 6)
        var read = Camera3D.perspective(eye: eye, target: .zero, near: 0.2, far: 50)
        read.projection = .intrinsic(measured)
        return [("perspective", .perspective(eye: eye, target: .zero, near: 0.2, far: 50)),
                ("orthographic", .orthographic(eye: eye, target: .zero, height: 5, near: 0.2, far: 50)),
                ("orthographic, around the eye", .orthographic(eye: eye, target: .zero, height: 5, near: -20, far: 50)),
                ("measured lens", read),
                ("an eye of a pair", Camera3D.perspective(eye: eye, target: .zero, near: 0.2, far: 50)
                    .stereoEye(.left, interocular: 0.1, convergence: 6))]
    }()

    /// What the renderer draws through puts every point where the camera's own matrix
    /// does, and turns only its depth around.
    @Test func theDrawnMatrixTurnsOnlyTheDepthAround() {
        for (name, camera) in Self.cameras {
            let own = camera.viewProjectionMatrix(aspect: 1.5), drawn = camera.drawnViewProjection(aspect: 1.5)
            for point in [Vector3.zero, Vector3(1, -0.5, 2), Vector3(-3, 2, -20)] {
                let a = own * SIMD4<Float>(point.simd3, 1), b = drawn * SIMD4<Float>(point.simd3, 1)
                #expect(a.x == b.x && a.y == b.y && a.w == b.w, "\(name): \(a) against \(b)")
                #expect(abs(a.z / a.w + b.z / b.w - 1) < 2e-6, "\(name): \(a.z / a.w) and \(b.z / b.w)")
            }
            let lens = camera.drawnProjection(aspect: 1.5)
            for (distance, depth) in [(camera.near, OLLIN_DEPTH_NEAR), (camera.far, OLLIN_DEPTH_FAR)] {
                let clip = lens * SIMD4<Float>(0, 0, Float(-distance), 1)
                #expect(abs(clip.z / clip.w - depth) < 1e-6, "\(name): \(clip.z / clip.w) at \(distance)")
            }
        }
    }

    /// With no far plane nothing is too far to be drawn, every pixel still looks
    /// somewhere, and what is close keeps its order.
    @Test func aCameraWithNoFarPlaneCutsNothingAndSeesEveryRay() {
        for near in [1e-6, 0.01, 0.1, 50] {
            let camera = Camera3D.perspective(eye: Vector3(3, 2, 6), target: Vector3(0, 0.4, 0), near: near, far: .infinity)
            let lens = camera.drawnProjection(aspect: 1)
            for away in [100.0, 2e6, 1e9] {
                let clip = lens * SIMD4<Float>(0, 0, Float(-away), 1)
                #expect(clip.z > 0 && clip.z <= clip.w, "near \(near), \(away) away: \(clip.z) of \(clip.w)")
            }
            let back = simd_inverse(camera.drawnViewProjection(aspect: 1))
            func place(_ depth: Float) -> SIMD3<Float> {
                let h = back * SIMD4<Float>(0, 0, depth, 1)
                return SIMD3(h.x, h.y, h.z) / h.w
            }
            let ray = simd_normalize(place(OLLIN_DEPTH_FAR) - place(OLLIN_DEPTH_NEAR))
            let forward = simd_normalize((camera.target - camera.eye).simd3)
            #expect(simd_dot(ray, forward) > 0.99999, "near \(near): the middle of the frame looks along \(ray), not \(forward)")
        }
        let flat = Camera3D.orthographic(eye: Vector3(0, 0, 5), target: .zero, height: 4, far: .infinity)
        let lens = flat.drawnProjection(aspect: 1)
        func depth(_ away: Float) -> Float { (lens * SIMD4<Float>(0, 0, -away, 1)).z }
        #expect(depth(5) > depth(5.001) && depth(4000) > 0, "\(depth(5)), \(depth(5.001)), and \(depth(4000))")
    }

    /// A scene in a layer, shaded by what its depth says, or its light hanging in the air.
    private final class Endless: Sketch {
        override var canvasSize: CanvasSize { .square(128) }
        enum Look { case shaded, plain, beams, moving, blurred }
        enum Air { case even, low, flat }
        var look = Look.shaded, far = 100.0, beams = 0.5, air = Air.even
        override func draw() {
            background(Color(white: 0.15)); noStroke()
            if [.beams, .moving, .blurred].contains(look) { scene(); return }
            let layer = makeRenderTarget()
            withTarget(layer) { self.scene() }
            let shown = look == .plain ? layer : layer.combined(with: layer.depth, .ambientOcclusion(radius: 0.8, amount: 2))
            drawImage(shown.image, 0, 0)
        }
        private func scene() {
            let eye = Vector3(3, 3, 5) + Vector3([.moving, .blurred].contains(look) ? Double(frameCount) * 0.4 : 0, 0, 0)
            var view = air == .flat ? Camera3D.orthographic(eye: eye, height: 7, near: 0, far: far)
                                    : .perspective(eye: eye, target: .zero, near: 0.1, far: far)
            if look == .blurred { view.aperture = 0.6; view.focusDistance = 4; depthOfField(maxBlur: 16); motionBlur(shutter: 1) }
            camera(view)
            if look == .beams {
                directionalLight(.white, direction: Vector3(2, -4, 1)); castShadows()
                fog(Color(white: 0.2), density: air == .even ? 0.02 : air == .low ? 0.2 : 0.05, heightFalloff: air == .low ? 0.4 : 0)
                volumetricLight(beams)
            } else { lights() }
            fill(Color(white: 0.85))
            withState { translate(0, -0.6, 0); drawBox(width: 5, height: 0.1, depth: 5) }
            for i in 0 ..< 3 { withState { translate(Double(i) * 1.1 - 1.1, 0, 0); drawBox(size: 1) } }
        }
    }

    private func gray(_ look: Endless.Look, far: Double, beams: Double = 0.5, air: Endless.Air = .even, frame: Int = 0) throws -> [Int] {
        let endless = Endless(); endless.look = look; endless.far = far; endless.beams = beams; endless.air = air
        return try gray(endless, frame: frame)
    }

    private func gray(_ sketch: Sketch, frame: Int = 0) throws -> [Int] {
        let image = try OllinApp.image(of: sketch, frame: frame)
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h)
        let context = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data.map(Int.init)
    }

    private func apart(_ a: [Int], _ b: [Int], past levels: Int = 6) -> Double {
        Double(zip(a, b).filter { abs($0 - $1) > levels }.count) / Double(a.count)
    }

    /// Averages over squares of 8 pixels, which takes the grain of a march away.
    private func blocks(_ picture: [Int]) -> [Int] {
        let side = Int(Double(picture.count).squareRoot()), count = side / 8
        return (0 ..< count * count).map { block in
            var sum = 0
            for y in 0 ..< 8 { for x in 0 ..< 8 { sum += picture[(block / count * 8 + y) * side + block % count * 8 + x] } }
            return sum / 64
        }
    }

    /// With no far plane a layer's depth still says how far things are, so what reads
    /// it (shading where surfaces meet, here) does what it does with a plane.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLayerWithNoFarPlaneKeepsItsDepth() throws {
        let plain = try gray(.plain, far: 100), shaded = try gray(.shaded, far: 100)
        #expect(apart(plain, shaded) > 0.02, "the shading darkens only \(apart(plain, shaded)) of the picture")
        let endless = try gray(.shaded, far: .infinity)
        #expect(apart(shaded, endless) < 0.005, "\(apart(shaded, endless)) of the picture is shaded otherwise")
    }

    /// A layer's depth is the share of the way to the far plane, or with none of a
    /// thousand times the way to the target. Where nothing was drawn it is all the way.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLayersDepthIsAShareOfTheWay() throws {
        final class Wall: Sketch {
            override var canvasSize: CanvasSize { .square(32) }
            var far = 100.0, away = 50.0, target = 1.0
            override func draw() {
                background(.black); noStroke()
                let layer = makeRenderTarget()
                withTarget(layer) {
                    camera(.perspective(eye: .zero, target: Vector3(0, 0, -target), near: 0.1, far: far))
                    fill(.white); withState { translate(0, 0, -away * 1.0005); drawBox(width: away * 0.4, height: away * 0.4, depth: away * 0.001) }
                }
                drawImage(layer.depth.image, 0, 0)
            }
        }
        for (far, target, away, share) in [(100.0, 1.0, 50.0, 0.5), (.infinity, 1, 500, 0.5), (.infinity, 20, 5_000, 0.25),
                                           (1e10, 5, 5e9, 0.5), (1e11, 5, 2.5e10, 0.25), (.infinity, 1e8, 1e9, 0.1)] {
            let wall = Wall(); wall.far = far; wall.target = target; wall.away = away
            let picture = try gray(wall)
            #expect(abs(Double(picture[16 * 32 + 16]) / 255 - share) < 0.01, "to \(far), the target at \(target): \(picture[16 * 32 + 16]) at \(away)")
            #expect(picture[0] == 255, "to \(far), the target at \(target): nothing was drawn at \(picture[0])")
        }
    }

    /// Nor does light in the air change when the air has no end to be marched to: it
    /// is lit as under a camera whose far plane stands where a layer's depth counts
    /// to, in fog as thick everywhere, in fog that lies low, and under a flat camera.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [Endless.Air.even, .low, .flat])
    private func lightInTheAirNeedsNoFarPlane(_ air: Endless.Air) throws {
        let camera = air == .flat ? Camera3D.orthographic(eye: Vector3(3, 3, 5), height: 7, near: 0, far: .infinity)
                                  : .perspective(eye: Vector3(3, 3, 5), target: .zero, near: 0.1, far: .infinity)
        let far = air == .flat ? camera.drawable.far : camera.measuredFar
        #expect(far > 6000 && far < 8000, "\(air): the plane stands at \(far)")
        let near = try blocks(gray(.beams, far: far, air: air)), endless = try blocks(gray(.beams, far: .infinity, air: air))
        let unlit = try blocks(gray(.beams, far: far, beams: 0, air: air))
        // The top of the frame is all air.
        let top = near.count / 8
        #expect(apart(Array(near[..<top]), Array(unlit[..<top]), past: 3) > 0.5, "\(air): no light shows in the open air")
        #expect(apart(near, endless, past: 4) < 0.01, "\(air): \(apart(near, endless, past: 4)) of the picture is lit otherwise")
    }

    /// From high above a fog that lies low, the way down ends in fog and nothing else:
    /// the fog's density at the eye and how it thickens below are each past a float.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [1000, Double.infinity])
    func fogSeenFromHighAboveIsFog(_ far: Double) throws {
        final class High: Sketch {
            override var canvasSize: CanvasSize { .square(32) }
            var far = 1000.0
            override func draw() {
                background(.black)
                camera(.perspective(eye: Vector3(0, 130, 0), target: Vector3(0, 129, -1), near: 1, far: far)); lights()
                fog(Color(white: 0.6), density: 0.05, heightFalloff: 1)
                withState { translate(0, 500, 0); drawBox() }   // out of sight: the air needs a 3D frame
            }
        }
        let high = High(); high.far = far
        let picture = try gray(high)
        #expect(picture.allSatisfy { abs($0 - 153) < 3 }, "to \(far): the fog is drawn at \(Set(picture).sorted())")
    }

    /// A camera asked for no far plane is told from one that asked for a plane as far,
    /// and stays one when it is copied, moved, or given another `near`.
    @Test func aFarPlaneThatWasAskedForIsKept() {
        let endless = Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -5), near: 1.13, far: .infinity)
        #expect(endless.hasNoFarPlane && abs(endless.measuredFar - 5001.13) < 1e-9)
        let asked = Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -5), near: 1.13, far: endless.drawable.far)
        #expect(!asked.hasNoFarPlane && asked.measuredFar == asked.drawable.far)
        #expect(!Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -5), near: 1.13, far: 11_300_000_000).hasNoFarPlane)
        var copy = endless.drawable
        copy.near = 0; copy.eye += Vector3(8_388_608, 0, 0); copy.target += Vector3(8_388_608, 0, 0)
        #expect(copy.hasNoFarPlane && abs(copy.measuredFar - 5000.01) < 1e-6, "\(copy.measuredFar)")
        copy.far = 50
        #expect(!copy.hasNoFarPlane && copy.measuredFar == 50)
        let flat = Camera3D.orthographic(eye: Vector3(0, 0, 5), target: .zero, height: 4, near: .nan, far: .infinity)
        #expect(flat.hasNoFarPlane)
        #expect(!Camera3D.orthographic(eye: Vector3(0, 0, 5), target: .zero, height: 4, near: 0, far: 5000).hasNoFarPlane)
    }

    /// A blur reads distance too, and a picture blurred by a lens and a moving camera
    /// is the same with a far plane and without.
    @Test(.enabled(if: Snapshot.hasMetal))
    func blurNeedsNoFarPlane() throws {
        let sharp = try gray(.moving, far: 1000, frame: 2), near = try gray(.blurred, far: 1000, frame: 2)
        #expect(apart(sharp, near) > 0.05, "only \(apart(sharp, near)) of the picture is blurred")
        let endless = try gray(.blurred, far: .infinity, frame: 2)
        #expect(apart(near, endless) < 0.01, "\(apart(near, endless)) of the picture is blurred otherwise")
    }

    /// A sky turning behind nothing, the camera tipping up a little each frame.
    private final class Turning: Sketch {
        override var canvasSize: CanvasSize { .square(128) }
        var far = 1000.0, blurred = true
        override func draw() {
            let pitch = -0.2 + 0.12 * Double(frameCount)
            camera(.perspective(eye: Vector3(0, 1, 0), target: Vector3(0, 1 + tan(pitch), -1), near: 0.1, far: far))
            environment(.sky())
            if blurred { motionBlur(shutter: 1) }
            withState { translate(0, 1, 5); drawBox(size: 0.1) }
        }
    }

    /// The sky streaks as the camera turns, with a far plane and without: a pixel of
    /// it stands as far off as the blur's numbers can hold, and two of them are as
    /// far off as each other.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aTurningSkyStreaksWithNoFarPlane() throws {
        func picture(_ far: Double, blurred: Bool) throws -> [Int] {
            let turning = Turning(); turning.far = far; turning.blurred = blurred
            return try gray(turning, frame: 2)
        }
        let sharp = try picture(1000, blurred: false), near = try picture(1000, blurred: true)
        #expect(apart(sharp, near) > 0.05, "only \(apart(sharp, near)) of the sky is streaked")
        let endless = try picture(.infinity, blurred: true)
        #expect(apart(near, endless) < 0.01, "\(apart(near, endless)) of the sky is streaked otherwise")
    }

    /// Two sheets a thousandth of their distance apart, tilted so their depths cross
    /// many of the buffer's steps, the red one in front and drawn first. Or a white one
    /// alone, with a red 2D square placed as far in front of it or behind it.
    private final class Sheets: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        var distance = 1.0
        enum Front { case mesh, mark, markBehind }
        var front = Front.mesh
        override func draw() {
            background(.black); noStroke()
            let gap = distance * 1e-3, side = distance * 0.7
            camera(.perspective(eye: Vector3(0, 0, distance), target: .zero, near: 0.01, far: distance * 4))
            let red = Color(red: 1, green: 0, blue: 0)
            func sheet(_ color: Color, _ side: Double, at z: Double, turned angle: Double) {
                fill(color)
                withState { translate(0, 0, z); rotateY(angle); drawBox(width: side, height: side, depth: gap / 100) }
            }
            if front == .mesh {
                sheet(red, side, at: gap, turned: 0.3)
                sheet(.white, side * 1.4, at: 0, turned: 0.3)
            } else {
                sheet(.white, side * 1.4, at: 0, turned: 0)
                depth(at: Vector3(0, 0, front == .mark ? gap : -gap))
                fill(red); drawRect(0, 0, width, height)
                noDepth()
            }
        }
    }

    /// The share of the picture's middle that shows the red one.
    private func red(_ sheets: Sheets) throws -> Double {
        let image = try OllinApp.image(of: sheets, frame: 0)
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var shown = 0, seen = 0
        for y in h * 3 / 8 ..< h * 5 / 8 {
            for x in w * 3 / 8 ..< w * 5 / 8 {
                let i = (y * w + x) * 4
                seen += 1
                if Int(data[i]) > Int(data[i + 1]) + 40 { shown += 1 }
            }
        }
        return Double(shown) / Double(seen)
    }

    /// The near plane stands a hundredth of a unit off and the sheets up to ten
    /// thousand units away: the one in front is the one that shows.
    @Test(.enabled(if: Snapshot.hasMetal))
    func surfacesCloseTogetherKeepTheirOrderFarAway() throws {
        for distance in [1.0, 100, 10_000] {
            let sheets = Sheets()
            sheets.distance = distance
            #expect(try red(sheets) == 1, "two meshes at \(distance)")
            sheets.front = .mark
            #expect(try red(sheets) == 1, "a mark in front at \(distance)")
            sheets.front = .markBehind
            #expect(try red(sheets) == 0, "a mark behind at \(distance)")
        }
    }

    // MARK: The sources

    private static let renderer = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Ollin/Renderer")

    private static func lines(withExtension kind: String) throws -> [(place: String, text: String)] {
        let files = try FileManager.default.contentsOfDirectory(at: renderer, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == kind }
        return try files.flatMap { url in
            try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n").enumerated()
                .map { ("\(url.lastPathComponent):\($0.offset + 1)", $0.element.trimmingCharacters(in: .whitespaces)) }
                .filter { !$0.1.hasPrefix("//") }
        }
    }

    /// Every pass that clears, tests, or resolves a depth does it by `CameraDepth`'s
    /// names. The three lines that do not are a shadow map's: its own clear, the
    /// stand-in's, and its depth state.
    @Test func everyPassGoesByTheCamerasDirection() throws {
        let all = try Self.lines(withExtension: "swift")
        #expect(all.count > 15_000, "the renderer's sources were not found")
        func strays(_ setting: String, allowing: [String]) -> [String] {
            all.filter { line in line.text.contains(setting) && !allowing.contains { line.text.contains($0) } }
                .map { "\($0.place): \($0.text)" }
        }
        let clears = strays(".clearDepth = ", allowing: ["CameraDepth.far"])
        #expect(clears.count == 2 && clears.allSatisfy { $0.contains("MetalRenderer+Targets.swift") }, "\(clears)")
        let states = strays("depthCompareFunction = ", allowing: ["CameraDepth.asNearOrNearer", ".always"])
        #expect(states.count == 1, "\(states)")
        #expect(strays("depthResolveFilter = ", allowing: ["CameraDepth.nearest"]).isEmpty)
        #expect(strays("isDepthReversed = ", allowing: ["true"]).isEmpty)
        #expect(strays("camera.projectionMatrix(", allowing: ["columns.1.y", "let projection = camera"]).isEmpty)
        #expect(strays("camera.viewProjectionMatrix(", allowing: []).isEmpty)
    }

    /// A ray rebuilt from a pixel names the planes it goes between. Written as numbers
    /// it can point backward, and it never reads the buffer, so nothing else says so.
    @Test func everyRayNamesThePlanesItGoesBetween() throws {
        let all = try Self.lines(withExtension: "metal")
        #expect(all.count > 20_000, "the shader segments were not found")
        let numbered = try Regex(#"[iI]n(v|verse)(View)?(VP|Projection) \* float4\([^;]*, [0-9]+\.[0-9]+, 1\.0\)"#)
        let strays = try all.filter { try numbered.firstMatch(in: $0.text) != nil }.map { "\($0.place): \($0.text)" }
        #expect(strays.isEmpty, "\(strays)")
    }
}
