import CoreGraphics
import Foundation
import Metal
import MetalKit
import Testing
@testable import Ollin

/// The canvas depth of field, `depthOfField()`: the finished 3D frame blurred by
/// its own depth through the camera's thin lens.
///
/// What a sketch is promised: a point at distance d spreads over a disc of radius
/// R·F·|1/s − 1/d| pixels (R the aperture, F the focal length in pixels, s the
/// focus), keeping its light; a highlight opens into an even disc rather than a
/// sharp core in a halo; a subject in focus keeps its edge against a blurred
/// background; a defocused foreground turns into a veil over the subject behind
/// it; what a blurred foreground hides is read from a second layer of the scene
/// rather than guessed from what shows beside it, and that layer is drawn only
/// when something stands in the near field and only where it stands; the band
/// `focusRange` holds stays sharp and `maxBlur` caps the rest; the pass runs
/// beside temporal anti-aliasing and motion blur; a pinhole or an orthographic
/// camera leaves the frame alone; and an export repeats itself.
@Suite
@MainActor
struct DepthOfFieldTests {

    // A 512 px canvas, a 45 degree field of view, the eye at z = 6 looking at the
    // origin, a lens of radius 0.3 focused 6 units out.
    static let size = 512
    static let fov = Double.pi / 4
    static let F = Double(size) / 2 / tan(fov / 2)
    static let R = 0.3
    static let s = 6.0
    static func coc(_ d: Double, focus: Double = s) -> Double { R * F * abs(1 / focus - 1 / d) }

    final class Lens: Sketch {
        enum Content {
            case bars([Double]), highlight(Double), subject(bar: Bool), ball(Double)
            /// A flat white disc facing the eye, 100 px across at its distance.
            case disc(Double)
            /// The hidden-surface scene: a white ball in front of the focus over a red floor
            /// that runs away behind it, the floor a closed box, an open plane seen from its
            /// back, or a raymarched slab. Or the ball and a red panel behind it as one
            /// raymarched field.
            case ballOverFloor(Floor)
            /// A small highlight behind the focus with a sharp dark bar in front of
            /// its right half, at the focus.
            case highlightBehindBar(Double)
            /// A bar in front of the focus, 40 px across at the middle of the frame,
            /// over a flat wall that fills the frame at the given distance.
            case nearBarOverWall(Double)
            /// A white bar in front of the focus over a wall of the same white, with a
            /// red bar half as wide between them, hidden whole behind the white one.
            case redBarHiddenBehindWhite
        }
        enum Floor { case box, planeFromBehind, marched, marchedWithTheBall }
        var content = Content.bars([3, 6.1, 11])
        var aperture = DepthOfFieldTests.R
        var orthographic = false
        var blurs = true
        var focusRange = 0.0
        var maxBlur = 64.0
        var quality = RenderQuality.default
        var highlightRadius = 2.5
        var temporal = false
        var blades = 0
        var focus = DepthOfFieldTests.s
        /// A clear canvas in place of the black one, so the frame holds coverage.
        var clearBackground = false
        /// Drawn after the content, under the same camera and lens.
        var also: (Lens) -> Void = { _ in }
        override var canvasSize: CanvasSize { .square(DepthOfFieldTests.size) }

        /// A point `px`, `py` pixels off the center (y up) at distance `d`.
        func at(_ px: Double, _ py: Double, _ d: Double) -> Vector3 {
            Vector3(px * d / DepthOfFieldTests.F, py * d / DepthOfFieldTests.F, 6 - d)
        }

        override func draw() {
            defer { also(self) }
            background(clearBackground ? .clear : .black)
            if orthographic {
                ortho(eye: Vector3(0, 0, 6), target: .zero, height: 8, near: 1, far: 20)
            } else {
                var lens = Camera3D.perspective(eye: Vector3(0, 0, 6), target: .zero,
                                                fieldOfView: DepthOfFieldTests.fov, near: 1, far: 20)
                lens.aperture = aperture
                lens.apertureBlades = blades
                lens.focusDistance = focus
                camera(lens)
            }
            if temporal { temporalAntialiasing(); motionBlur() }
            if blurs { depthOfField(focusRange: focusRange, maxBlur: maxBlur, quality: quality) }
            noLights()
            fill(.white)
            switch content {
            case .bars(let depths):
                // Thin glowing bars, 1.2 px wide and 150 tall, side by side.
                for (i, d) in depths.enumerated() {
                    let p = at(-180 + Double(i) * 180, 0, d)
                    let w = 1.2 * d / DepthOfFieldTests.F, h = 150 * d / DepthOfFieldTests.F
                    withState { translate(p.x, p.y, p.z); drawMesh(Mesh.box(width: w, height: h, depth: w).glowing(4)) }
                }
            case .highlight(let d):
                let p = at(0, 0, d)
                withState { translate(p.x, p.y, p.z); drawMesh(Mesh.sphere(radius: highlightRadius * d / DepthOfFieldTests.F).glowing(40)) }
            case .nearBarOverWall(let d):
                let wall = at(0, 0, d), side = 700 * d / DepthOfFieldTests.F
                fill(Color(red: 0.9, green: 0.35, blue: 0.2))
                withState { translate(wall.x, wall.y, wall.z); drawMesh(Mesh.box(width: side, height: side, depth: 0.01).glowing(1)) }
                let b = at(0, 0, 3)
                fill(Color(red: 0.2, green: 0.45, blue: 1.0))
                withState {
                    translate(b.x, b.y, b.z)
                    drawMesh(Mesh.box(width: 40 * 3 / DepthOfFieldTests.F,
                                      height: 400 * 3 / DepthOfFieldTests.F, depth: 0.05).glowing(1))
                }
            case .redBarHiddenBehindWhite:
                let wall = at(0, 0, 11), side = 700 * 11 / DepthOfFieldTests.F
                withState { translate(wall.x, wall.y, wall.z); drawMesh(Mesh.box(width: side, height: side, depth: 0.01).glowing(1)) }
                let red = at(0, 0, 8)
                fill(Color(red: 1, green: 0, blue: 0))
                withState {
                    translate(red.x, red.y, red.z)
                    drawMesh(Mesh.box(width: 20 * 8 / DepthOfFieldTests.F,
                                      height: 300 * 8 / DepthOfFieldTests.F, depth: 0.05).glowing(1))
                }
                let b = at(0, 0, 3)
                fill(.white)
                withState {
                    translate(b.x, b.y, b.z)
                    drawMesh(Mesh.box(width: 40 * 3 / DepthOfFieldTests.F,
                                      height: 400 * 3 / DepthOfFieldTests.F, depth: 0.05).glowing(1))
                }
            case .highlightBehindBar(let d):
                let p = at(0, 0, d)
                withState { translate(p.x, p.y, p.z); drawMesh(Mesh.sphere(radius: 2.5 * d / DepthOfFieldTests.F).glowing(40)) }
                // The bar: 8 px wide at the focus, its left edge 4 px right of the
                // highlight's center, so it stands over the disc's right half.
                let s = DepthOfFieldTests.s
                let b = at(8, 0, s)
                fill(Color(white: 0.2))
                withState {
                    translate(b.x, b.y, b.z)
                    drawMesh(Mesh.box(width: 8 * s / DepthOfFieldTests.F, height: 150 * s / DepthOfFieldTests.F,
                                      depth: 0.02))
                }
            case .ball(let d):
                // A white ball in front of the focus, its middle `d` from the eye.
                let p = at(0, 0, d)
                withState { translate(p.x, p.y, p.z); drawMesh(Mesh.sphere(radius: 0.5, segments: 96, rings: 48).glowing(1)) }
            case .disc(let d):
                // A flat disc facing the eye, 100 px across at `d`: a cylinder a hair
                // thick, turned to stand on the view axis.
                let p = at(0, 0, d)
                let r = 100 * d / DepthOfFieldTests.F
                withState {
                    translate(p.x, p.y, p.z); rotateX(.pi / 2)
                    drawMesh(Mesh.cylinder(radius: r, height: 0.002, segments: 256).glowing(1))
                }
            case .ballOverFloor(let floor):
                // The hidden-surface case: a white ball in front of the focus, its
                // top a few pixels above the far edge of a red floor that runs away
                // behind it, so in the pinhole view the backdrop stands above the
                // ball's top and the floor is hidden behind it. A lens looking past
                // the ball's top sees that hidden floor.
                let p = at(0, 0, 3.5)
                if floor != .marchedWithTheBall {
                    withState { translate(p.x, p.y - 0.45, p.z); drawMesh(Mesh.sphere(radius: 0.5, segments: 96, rings: 48).glowing(1)) }
                }
                fill(Color(red: 1, green: 0, blue: 0))   // unlit, so every floor is the same red
                switch floor {
                case .box:
                    withState {
                        translate(0, -0.3, 6 - 12.25)
                        drawMesh(Mesh.box(width: 12, height: 0.02, depth: 15.5))
                    }
                case .planeFromBehind:
                    // The same floor as a one-sided plane turned to face away from
                    // the eye: a surface the lens sees from its back.
                    withState {
                        translate(0, -0.3, 6 - 12.25)
                        rotateX(.pi)
                        drawMesh(Mesh.plane(width: 12, depth: 15.5))
                    }
                case .marched:
                    // The same floor as a raymarched slab.
                    union {
                        withState {
                            translate(0, -0.3, 6 - 12.25)
                            drawBox(width: 12, height: 0.02, depth: 15.5)
                        }
                    }
                case .marchedWithTheBall:
                    union {
                        fill(.white)
                        withState { translate(p.x, p.y - 0.45, p.z); drawSphere(radius: 0.5) }
                        // A panel nine units off, hidden whole behind the ball.
                        let panel = at(0, -40, 9), pixel = 9 / DepthOfFieldTests.F
                        fill(Color(red: 1, green: 0, blue: 0))
                        withState {
                            translate(panel.x, panel.y, panel.z)
                            drawBox(width: 70 * pixel, height: 72 * pixel, depth: 0.05)
                        }
                    }
                }
            case .subject(let bar):
                // A checker far behind, a ball in focus, and a bar near the eye.
                let tile = 32.0, d = 16.0
                for gy in -8 ..< 8 {
                    for gx in -8 ..< 8 where (gx + gy) & 1 == 0 {
                        let p = at((Double(gx) + 0.5) * tile, (Double(gy) + 0.5) * tile, d)
                        let w = tile * d / DepthOfFieldTests.F
                        withState { translate(p.x, p.y, p.z); drawMesh(Mesh.box(width: w, height: w, depth: 0.01).glowing(1)) }
                    }
                }
                fill(Color(red: 0.9, green: 0.35, blue: 0.2))
                drawMesh(Mesh.sphere(radius: 0.9, segments: 96, rings: 48).glowing(1))
                if bar {
                    let b = at(-60, 0, 3)
                    fill(Color(red: 0.2, green: 0.45, blue: 1.0))
                    withState {
                        translate(b.x, b.y, b.z)
                        drawMesh(Mesh.box(width: 40 * 3 / DepthOfFieldTests.F,
                                          height: 400 * 3 / DepthOfFieldTests.F, depth: 0.05).glowing(1))
                    }
                }
            }
        }
    }

    /// The frame in linear light, one luminance per pixel, row 0 at the top.
    struct Frame {
        let size: Int
        let rgb: [SIMD3<Float>]
        /// Each pixel's coverage: 1 everywhere over an opaque canvas.
        let alpha: [Float]
        func lum(_ x: Int, _ y: Int) -> Double {
            let c = rgb[y * size + x]
            return Double(0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z)
        }
        func red(_ x: Int, _ y: Int) -> Double { Double(rgb[y * size + x].x) }
    }

    private func render(_ sketch: Sketch, frame: Int = 0, sprites: Bool = true) throws -> Frame {
        try renderKeepingRenderer(sketch, frame: frame, sprites: sprites).frame
    }

    /// The frame, and the renderer that drew it (for what it reports of the pass).
    private func renderKeepingRenderer(_ sketch: Sketch, frame: Int = 0, sprites: Bool = true,
                                       pathTracing: PathTracing? = nil,
                                       on kept: MetalRenderer? = nil) throws -> (frame: Frame, renderer: MetalRenderer) {
        let renderer = try kept ?? OllinApp.headlessRenderer(for: sketch)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        renderer.capturesLinearFrame = true
        renderer.lensSpritesEnabled = sprites
        renderer.pathTracing = pathTracing
        _ = try OllinApp.renderImage(of: sketch, frame: frame, fps: 60, renderer: renderer)
        let linear = try #require(renderer.lastLinearFrame)
        let n = linear.width * linear.height
        let halfs = linear.color.contents().bindMemory(to: Float16.self, capacity: n * 4)
        var rgb = [SIMD3<Float>](repeating: .zero, count: n)
        var alpha = [Float](repeating: 0, count: n)
        for i in 0 ..< n {
            rgb[i] = SIMD3(Float(halfs[i * 4]), Float(halfs[i * 4 + 1]), Float(halfs[i * 4 + 2]))
            alpha[i] = Float(halfs[i * 4 + 3])
        }
        return (Frame(size: linear.width, rgb: rgb, alpha: alpha), renderer)
    }

    /// How many small highlights the renderer's last frame drew as discs of their
    /// own: the lit slots of its list (a slot is twelve floats, the third its blur).
    private func litSprites(_ renderer: MetalRenderer) -> Int {
        guard let sprites = renderer.lastLensSprites, sprites.list.storageMode == .shared else { return 0 }
        let floats = sprites.list.contents().bindMemory(to: Float.self, capacity: sprites.slots * 12)
        return (0 ..< sprites.slots).reduce(0) { $0 + (floats[$1 * 12 + 2] > 0 ? 1 : 0) }
    }

    private func lens(_ configure: (Lens) -> Void = { _ in }) -> Lens {
        let sketch = Lens()
        configure(sketch)
        return sketch
    }

    // MARK: Measures

    /// The horizontal profile of the bar centered at `cx`, averaged over its middle rows.
    private func profile(_ f: Frame, _ cx: Int) -> [Double] {
        (cx - 60 ... cx + 60).map { x in (206 ... 306).reduce(0.0) { $0 + max(f.lum(x, $1), 0) } / 101 }
    }

    /// The radius of the disc that spreads a line into `p`, from the profile's
    /// second moment (a disc of radius r spreads a line to a moment of r²/4),
    /// less the sharp line's own.
    private func radius(_ p: [Double], sharp: [Double]) -> Double {
        func moment(_ p: [Double]) -> Double {
            let total = p.reduce(0, +)
            let mean = p.enumerated().reduce(0.0) { $0 + Double($1.offset) * $1.element } / total
            return p.enumerated().reduce(0.0) { $0 + pow(Double($1.offset) - mean, 2) * $1.element } / total
        }
        return 2 * sqrt(max(moment(p) - moment(sharp), 0))
    }

    private func barCenter(_ i: Int) -> Int { 256 - 180 + i * 180 }

    // MARK: The lens

    @Test(.enabled(if: Snapshot.hasMetal))
    func barsSpreadByTheThinLensAndKeepTheirLight() throws {
        // One in front of the focus, one a hair behind it (a blur under half a
        // pixel), one well behind. The middle one stands against the backdrop,
        // which blurs as the far plane: a sharp line keeps its light only while
        // that blur is held back from reaching across it.
        let depths = [3.0, 6.1, 11.0]
        let sharp = try render(lens { $0.content = .bars(depths); $0.blurs = false })
        let blurred = try render(lens { $0.content = .bars(depths) })
        for (i, d) in depths.enumerated() {
            let p = profile(blurred, barCenter(i)), q = profile(sharp, barCenter(i))
            let r = radius(p, sharp: q)
            #expect(abs(r - Self.coc(d)) < 1, "bar at \(d): radius \(r) against the lens's \(Self.coc(d))")
            let light = p.reduce(0, +) / q.reduce(0, +)
            #expect(light > 0.95 && light < 1.03, "bar at \(d) kept \(light) of its light")
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aHighlightOpensIntoAnEvenDisc() throws {
        let d = 9.0
        let sharp = try render(lens { $0.content = .highlight(d); $0.blurs = false })
        let blurred = try render(lens { $0.content = .highlight(d) })
        var total = 0.0, sharpTotal = 0.0, moment = 0.0, peak = 0.0
        for y in 196 ... 316 {
            for x in 196 ... 316 {
                let v = max(blurred.lum(x, y), 0)
                total += v
                sharpTotal += max(sharp.lum(x, y), 0)
                moment += v * Double((x - 256) * (x - 256) + (y - 256) * (y - 256))
                peak = max(peak, v)
            }
        }
        let r = sqrt(2 * moment / total)   // a disc of radius r has a mean squared radius of r²/2
        #expect(abs(r - Self.coc(d)) < 1, "radius \(r) against the lens's \(Self.coc(d))")
        #expect(total / sharpTotal > 0.9 && total / sharpTotal < 1.05, "kept \(total / sharpTotal) of its light")
        // An even disc's mean over its own area: a sharp core left in a halo peaks far above it.
        let mean = total / (Double.pi * r * r)
        #expect(peak / mean < 2, "peak \(peak) against a mean of \(mean)")
    }

    /// At the lowest tier the taps are few, and a small highlight drawn as a disc of
    /// its own keeps its light and its evenness all the same.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSmallHighlightIsEvenAtTheLowestTier() throws {
        let d = 9.0
        let sharp = try render(lens { $0.content = .highlight(d); $0.blurs = false })
        let blurred = try render(lens { $0.content = .highlight(d); $0.quality = .performance })
        var total = 0.0, sharpTotal = 0.0, moment = 0.0, peak = 0.0
        var inside = [Double]()
        let coc = Self.coc(d)
        for y in 196 ... 316 {
            for x in 196 ... 316 {
                let v = max(blurred.lum(x, y), 0)
                total += v
                sharpTotal += max(sharp.lum(x, y), 0)
                let r2 = Double((x - 256) * (x - 256) + (y - 256) * (y - 256))
                moment += v * r2
                peak = max(peak, v)
                if r2 < (coc - 2) * (coc - 2) { inside.append(v) }
            }
        }
        let r = sqrt(2 * moment / total)
        #expect(abs(r - coc) < 1, "radius \(r) against the lens's \(coc)")
        #expect(total / sharpTotal > 0.95 && total / sharpTotal < 1.05, "kept \(total / sharpTotal) of its light")
        let mean = total / (Double.pi * r * r)
        #expect(peak / mean < 1.3, "peak \(peak) against a mean of \(mean)")
        // Inside the disc the light is even: no pixel more than a quarter from the mean.
        let insideMean = inside.reduce(0, +) / Double(inside.count)
        let spread = inside.map { abs($0 - insideMean) }.max() ?? 0
        #expect(spread / insideMean < 0.25, "the disc's interior strays \(spread / insideMean) of its mean")
    }

    /// Over a clear canvas a small highlight's disc carries the highlight's coverage
    /// with its light, so the file is see-through around the disc and holds the disc
    /// itself: the coverage in the blurred frame adds up to what the sharp frame
    /// held, and no pixel of the disc is lit with nothing covering it (a present
    /// pass that keeps the alpha drops light that has none). A highlight a pixel
    /// across, which the gather alone all but misses.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSmallHighlightKeepsItsCoverageOverAClearCanvas() throws {
        let d = 9.0
        func small(_ blurs: Bool) -> Lens {
            lens { $0.content = .highlight(d); $0.highlightRadius = 0.6; $0.blurs = blurs; $0.clearBackground = true }
        }
        let sharp = try render(small(false)), blurred = try render(small(true))
        let held = sharp.alpha.reduce(0) { $0 + Double($1) }
        let kept = blurred.alpha.reduce(0) { $0 + Double($1) }
        #expect(held > 0.5, "the sharp highlight covers \(held) of a pixel, too little to read")
        #expect(kept / held > 0.95 && kept / held < 1.05, "the disc kept \(kept / held) of the highlight's coverage")
        // And it is a disc: the light is all there, on about as many pixels as the
        // lens spreads it over.
        var light = 0.0, lit = 0.0, covered = 0
        for y in 0 ..< Self.size {
            for x in 0 ..< Self.size {
                light += sharp.lum(x, y); lit += blurred.lum(x, y)
                if blurred.alpha[y * Self.size + x] > 0 { covered += 1 }
            }
        }
        #expect(lit / light > 0.9 && lit / light < 1.1, "the disc kept \(lit / light) of the highlight's light")
        let area = Double.pi * Self.coc(d) * Self.coc(d)
        #expect(Double(covered) > 0.7 * area, "\(covered) pixels are covered where the lens spreads the light over \(area)")
        var bare = 0
        for y in 0 ..< Self.size {
            for x in 0 ..< Self.size where blurred.lum(x, y) > 1e-5 && blurred.alpha[y * Self.size + x] <= 0 { bare += 1 }
        }
        #expect(bare == 0, "\(bare) pixels are lit with no coverage")
    }

    /// A sharp bar in focus in front of a far highlight cuts its disc at the bar's
    /// own edge: the disc shows on one side and not over the bar.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSharpBarCutsTheDiscOfAHighlightBehindIt() throws {
        let f = try render(lens { $0.content = .highlightBehindBar(11) })
        let overBar = f.lum(266, 256), beside = f.lum(246, 256)
        #expect(beside > 0.5, "the disc's uncovered side reads \(beside)")
        #expect(overBar < 0.15, "the disc reads \(overBar) over the bar in front of it")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aSubjectInFocusKeepsItsEdge() throws {
        let f = try render(lens { $0.content = .subject(bar: false) })
        // The ball's right edge, 0.9 units at distance 6, against the blurred checker behind it.
        let edge = Int(256 + 0.9 * Self.F / 6)
        var rim = 0.0, middle = 0.0
        for y in 240 ..< 272 {
            for x in edge - 8 ..< edge - 2 { rim += f.lum(x, y) / 6 }
            for x in 290 ..< 310 { middle += f.lum(x, y) / 20 }
        }
        #expect(abs(rim / middle - 1) < 0.01, "the ball's edge reads \(rim / middle) of its middle")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aNearBarIsAVeilOverTheSubject() throws {
        let sharp = try render(lens { $0.content = .subject(bar: true); $0.blurs = false })
        let veiled = try render(lens { $0.content = .subject(bar: true) })
        // How much of the ball the bar covers across it, from the red channel (the
        // ball is red, the bar blue): a 40 px bar under a disc of the lens's radius
        // covers 0.76 of a pixel at its middle, half at its edges, 0.30 ten pixels
        // out and nothing past the disc.
        let r = Self.coc(3)
        func expected(_ x: Double) -> Double {
            // The share of a disc centered x pixels from the bar's middle inside |x| < 20.
            func below(_ a: Double) -> Double {
                let t = max(-1, min(1, a / r))
                return 0.5 + (asin(t) + t * sqrt(1 - t * t)) / .pi
            }
            return below(20 - x) - below(-20 - x)
        }
        let ball = (250 ... 262).reduce(0.0) { $0 + sharp.red(300, $1) } / 13
        let bar = (250 ... 262).reduce(0.0) { $0 + sharp.red(196, $1) } / 13
        for x in [196, 216, 226, 250] {
            let seen = (250 ... 262).reduce(0.0) { $0 + veiled.red(x, $1) } / 13
            let cover = (ball - seen) / (ball - bar)
            #expect(abs(cover - expected(Double(x - 196))) < 0.08,
                    "at \(x): the bar covers \(cover), the lens \(expected(Double(x - 196)))")
        }
    }

    /// A flat disc in front of the focus over the backdrop comes out as the lens shows
    /// it: whole from one blur inside its silhouette, half at the silhouette, gone
    /// one blur outside, the overlap of two circles in between (`lensDiscCover`).
    /// The radial mean over every angle, against the disc's own inside level.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDiscFollowsTheLensAtEveryRadius() throws {
        let d = 3.5
        let profile = try LinearLuminanceFrame(of: lens { $0.content = .disc(d) })
            .radialProfile(center: (256, 256), maxRadius: 160)
        let inside = (20 ... 40).reduce(0.0) { $0 + profile[$1] } / 21
        let r = Self.coc(d)
        for x in stride(from: 20, through: 160, by: 4) {
            let expected = lensDiscCover(subject: 100, kernel: r, at: Double(x))
            #expect(abs(profile[x] / inside - expected) < 0.015,
                    "\(x) px out: \(profile[x] / inside) against the lens's \(expected)")
        }
    }

    /// A ball in front of the focus comes out as the lens shows it. The reference is
    /// the thin lens's own geometry, with nothing of the gather in it: at each radius
    /// from the ball's center, the share of lens points whose ray through that
    /// pixel's point on the focal plane meets the sphere, the integral the
    /// accumulation lens renders. Spread by its own blur alone, the rim (nearer than
    /// the center, so blurred wider than the lens blurs the silhouette) read a
    /// thirtieth too opaque outside and a twentieth too transparent inside; the
    /// Jacobian of the blur's slope in each tap's weight, and the surface's share read
    /// as that density, close it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aBlurredBallsEdgeFollowsTheLens() throws {
        let d = 3.5, ball = 0.5
        let profile = try LinearLuminanceFrame(of: lens { $0.content = .ball(d) })
            .radialProfile(center: (256, 256), maxRadius: 150)
        let inside = (20 ... 40).reduce(0.0) { $0 + profile[$1] } / 21
        let silhouette = Self.F * ball / (d * d - ball * ball).squareRoot()
        var worst = 0.0
        for x in stride(from: Int(silhouette - 30), through: Int(silhouette + Self.coc(d) + 4), by: 2) {
            let expected = Self.thinLensSphereCover(pixelRadius: Double(x), sphereDistance: d, sphereRadius: ball)
            let error = abs(profile[x] / inside - expected)
            worst = max(worst, error)
            #expect(error < 0.02, "\(x) px out: \(profile[x] / inside) against the lens's \(expected)")
        }
        // Measured 0.017 at its worst, 15 to 20 px inside the rim; 0.072 on the old
        // gather, outside the rim.
        #expect(worst < 0.02, "the ball's edge sits \(worst) from the lens at its worst")
    }

    /// The thin lens's own cover of a sphere on the view axis, at a pixel
    /// `pixelRadius` from its center: the share of points on the lens (radius `R`,
    /// at the eye) whose ray through the pixel's point on the focal plane (the plane
    /// `s` from the eye, held still as the lens point moves, which is what keeps the
    /// focus sharp) passes within the sphere's radius of its center. 4096 lens points
    /// on a Vogel disc.
    static func thinLensSphereCover(pixelRadius x: Double, sphereDistance d: Double, sphereRadius: Double) -> Double {
        let focal = SIMD3<Double>(x * s / F, 0, -s)          // the pixel's point on the focal plane
        let center = SIMD3<Double>(0, 0, -d)
        let n = 4096
        var hits = 0
        for i in 0 ..< n {
            let rr = R * ((Double(i) + 0.5) / Double(n)).squareRoot()
            let a = Double(i) * 2.399963229728653
            let p = SIMD3<Double>(rr * cos(a), rr * sin(a), 0)
            let dir = simd_normalize(focal - p)
            let toCenter = center - p
            let along = simd_dot(toCenter, dir)
            let miss = simd_length(toCenter - along * dir)
            if miss < sphereRadius { hits += 1 }
        }
        return Double(hits) / Double(n)
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aBlurredBallHasNoOutline() throws {
        // Across the edge of a ball in front of the focus, its cover falls smoothly:
        // no pixel to the next steps by more than a disc of the ball's blur allows
        // (a blur of radius r spreads an edge over 2r, its steepest slope about
        // 2 / (pi r) a pixel). A surface whose nearer half counted twice inside its
        // edge drew a step there, an outline.
        let d = 3.5
        let f = try render(lens { $0.content = .ball(d) })
        let row = (250 ... 262).map { y in (256 ... 400).map { f.lum($0, y) } }
        let profile = (0 ..< row[0].count).map { x in row.reduce(0.0) { $0 + $1[x] } / Double(row.count) }
        let inside = profile[0]
        var steepest = 0.0
        for x in 1 ..< profile.count { steepest = max(steepest, abs(profile[x] - profile[x - 1]) / inside) }
        let r = Self.coc(d)
        #expect(steepest < 2.5 * 2 / (.pi * r), "the cover steps by \(steepest) a pixel; a blur of \(r) px falls by at most \(2 / (.pi * r))")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aBlurredBallShowsTheFloorHiddenBehindIt() throws {
        // The ball's top band stands over the backdrop in the pinhole view, with
        // the red floor hidden behind it. Read from the frame alone, what shows
        // through the ball there is the backdrop; read from the hidden layer, it is
        // the floor, and the band carries red the ball (white) and the backdrop
        // (black) cannot give. The floor's far edge projects 9 px below the center
        // and the ball's top 9 px above it.
        let sharp = try render(lens { $0.content = .ballOverFloor(.box); $0.blurs = false })
        let (f, renderer) = try renderKeepingRenderer(lens { $0.content = .ballOverFloor(.box) })
        #expect(renderer.hiddenLayerDrawnLastFrame, "the frame has a near-field ball and drew no hidden layer")
        // The pinhole band is the white ball alone (no red beyond white's own).
        #expect(abs(redness(sharp)) < 0.01, "the pinhole band reads \(redness(sharp)) red over green")
        let seen = redness(f)
        #expect(seen > 0.02, "the floor hidden behind the ball's top shows \(seen) red over green through it")
        // What the lens shows above the ball is still the backdrop and the ball's
        // own veil, never the floor: the hidden layer joins only under the near field.
        var above = 0.0, m = 0.0
        for y in 180 ... 200 { for x in 216 ... 296 { let c = f.rgb[y * f.size + x]; above += Double(c.x - c.y); m += 1 } }
        #expect(abs(above / m) < 0.01, "above the ball reads \(above / m) red over green")
    }

    /// The band through the ball's top, red over green, averaged (the floor is red,
    /// the ball white, the backdrop black).
    private func redness(_ frame: Frame) -> Double {
        var sum = 0.0, n = 0.0
        for y in 247 ... 265 {
            for x in 216 ... 296 {
                let c = frame.rgb[y * frame.size + x]
                sum += Double(c.x - c.y); n += 1
            }
        }
        return sum / n
    }

    /// What a blurred foreground hides shows through it whatever colors stand around
    /// it. Here the foreground bar and the wall behind it are one white, so every
    /// pixel the eye sees is that white, and a red bar stands hidden behind the white
    /// one. Sharp, the frame has no red in it. Through the lens the white bar is a
    /// veil (narrower than its own blur, it covers three quarters of its middle), and
    /// the red shows through it. A frame of one visible color is not a frame with
    /// nothing to blur.
    @Test(.enabled(if: Snapshot.hasMetal))
    func whatAForegroundHidesShowsThroughItEvenInAFrameOfOneColor() throws {
        func red(_ f: Frame) -> Double {
            var sum = 0.0
            for y in 236 ..< 276 { for x in 246 ..< 266 { let c = f.rgb[y * f.size + x]; sum += Double(c.x - c.y) } }
            return sum / 800
        }
        let sharp = try render(lens { $0.content = .redBarHiddenBehindWhite; $0.blurs = false })
        let (veiled, renderer) = try renderKeepingRenderer(lens { $0.content = .redBarHiddenBehindWhite })
        #expect(renderer.hiddenLayerDrawnLastFrame)
        // The premise: what the eye sees is one color to the bit, so the color alone
        // gives the blur nothing to do.
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for c in sharp.rgb { low = pointwiseMin(low, c); high = pointwiseMax(high, c) }
        #expect((high - low).max() == 0, "sharp, the frame's colors differ by \((high - low).max())")
        #expect(red(sharp) < 0.001, "sharp, the frame shows \(red(sharp)) of red")
        #expect(red(veiled) > 0.03, "through the lens the hidden bar shows \(red(veiled)) of red")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func anOpenSurfaceSeenFromItsBackJoinsTheHiddenLayer() throws {
        // The floor as a plane facing away from the eye: a closed shape's back
        // face is its inside and stays out of the layer, but an open surface's
        // back face is the surface, and the lens sees it behind the ball.
        let f = try render(lens { $0.content = .ballOverFloor(.planeFromBehind) })
        let seen = redness(f)
        #expect(seen > 0.02, "the plane hidden behind the ball's top shows \(seen) red over green through it")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aRaymarchedFieldBehindTheBallJoinsTheHiddenLayer() throws {
        // The floor as a raymarched slab: the march starts behind the first layer,
        // so under the ball it finds the slab.
        let f = try render(lens { $0.content = .ballOverFloor(.marched) })
        let seen = redness(f)
        #expect(seen > 0.02, "the marched floor hidden behind the ball's top shows \(seen) red over green through it")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aFieldsOwnHiddenPartJoinsTheHiddenLayer() throws {
        // The ball and a panel behind it as one field: the first thing the march meets is
        // the ball, so it has to start again from behind it.
        let sharp = try render(lens { $0.content = .ballOverFloor(.marchedWithTheBall); $0.blurs = false })
        #expect(redness(sharp) == 0, "the panel is meant to stand hidden whole")
        let f = try render(lens { $0.content = .ballOverFloor(.marchedWithTheBall) })
        let seen = redness(f)
        #expect(seen > 0.02, "the panel hidden behind the field's own ball shows \(seen) red over green through it")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func theHiddenLayerIsDrawnOnlyWhenAndWhereTheNearFieldIs() throws {
        // Nothing in front of the focus: no second pass at all.
        let (_, far) = try renderKeepingRenderer(lens { $0.content = .bars([6.1, 11]) })
        #expect(!far.hiddenLayerDrawnLastFrame, "a frame with nothing in the near field drew the hidden layer")
        // A ball in front of the focus: the pass, over the ball's own pixels and a
        // margin, not the whole frame (the ball is 88 px across at its distance).
        let (_, near) = try renderKeepingRenderer(lens { $0.content = .ball(3.5) })
        #expect(near.hiddenLayerDrawnLastFrame, "a frame with a near-field ball drew no hidden layer")
        let extent = near.hiddenLayerExtentLastFrame
        #expect(extent.width < Self.size / 2 && extent.height < Self.size / 2,
                "the layer covered \(extent.width) by \(extent.height) of \(Self.size)")
        #expect(extent.x <= 256 - 88 && extent.x + extent.width >= 256 + 88,
                "the layer's columns \(extent.x) to \(extent.x + extent.width) miss the ball")
        // The pinhole camera draws none either (the pass belongs to the lens).
        let (_, pinhole) = try renderKeepingRenderer(lens { $0.content = .ball(3.5); $0.aperture = 0 })
        #expect(!pinhole.hiddenLayerDrawnLastFrame)
    }

    // MARK: The settings

    @Test(.enabled(if: Snapshot.hasMetal))
    func focusRangeHoldsABandSharpAndMaxBlurCapsTheRest() throws {
        let depths = [6.4, 8.0]
        let sharp = try render(lens { $0.content = .bars(depths); $0.blurs = false })
        let banded = try render(lens { $0.content = .bars(depths); $0.focusRange = 0.5 })
        let held = radius(profile(banded, barCenter(0)), sharp: profile(sharp, barCenter(0)))
        #expect(held < 0.5, "a bar inside the band spread \(held) px")
        // Past the band the blur grows from its edge.
        let past = radius(profile(banded, barCenter(1)), sharp: profile(sharp, barCenter(1)))
        let fromEdge = Self.coc(8, focus: 6.5)
        #expect(abs(past - fromEdge) < 1, "radius \(past) against \(fromEdge) from the band's edge")

        let near = [2.5]
        let nearSharp = try render(lens { $0.content = .bars(near); $0.blurs = false })
        let capped = try render(lens { $0.content = .bars(near); $0.maxBlur = 12 })
        let r = radius(profile(capped, barCenter(0)), sharp: profile(nearSharp, barCenter(0)))
        #expect(abs(r - 12) < 1, "capped at 12 points, spread \(r) (the lens alone: \(Self.coc(2.5)))")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func itRunsBesideTemporalAntialiasingAndMotionBlur() throws {
        let depths = [3.0, 11.0]
        let sharp = try render(lens { $0.content = .bars(depths); $0.temporal = true; $0.blurs = false }, frame: 3)
        let blurred = try render(lens { $0.content = .bars(depths); $0.temporal = true }, frame: 3)
        for (i, d) in depths.enumerated() {
            let r = radius(profile(blurred, barCenter(i)), sharp: profile(sharp, barCenter(i)))
            #expect(abs(r - Self.coc(d)) < 1, "bar at \(d) under both: radius \(r) against \(Self.coc(d))")
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func theWindowShowsWhatTheExportWrites() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        // An export lifts `.default` to `.detail`; the window takes the same tier
        // here so the two run the same taps.
        renderer.automaticQuality = .detail
        let side = Self.size
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: side, height: side), device: device)
        view.colorPixelFormat = ollinColorPixelFormat
        view.framebufferOnly = false
        view.drawableSize = CGSize(width: side, height: side)
        view.isPaused = true
        view.enableSetNeedsDisplay = true

        final class Delivery { var image: CGImage? }
        /// One refresh of the window, and the frame it showed.
        func live(_ sketch: Lens) throws -> [UInt8]? {
            sketch.setCanvasSize(width: Double(side), height: Double(side))
            try sketch.setup()
            sketch.performDraw()
            let delivery = Delivery()
            let request = MetalRenderer.FrameGrabRequest(width: side, height: side, wantsImage: true,
                                                         wantsTexture: false) { image, _ in delivery.image = image }
            renderer.render(sketch.drawer, viewport: SIMD2<Float>(Float(side), Float(side)),
                            in: view, grab: request)
            let deadline = Date().addingTimeInterval(20)
            while delivery.image == nil {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                if Date() > deadline { break }
            }
            return delivery.image.map(bytes)
        }
        let window = try #require(try live(lens()))
        let sharpWindow = try #require(try live(lens { $0.blurs = false }))
        let export = bytes(try OllinApp.image(of: lens(), frame: 0))
        func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
            Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
        }
        let blurred = difference(window, sharpWindow)
        #expect(blurred > 0.5, "the window's frame barely moved under the lens: \(blurred)")
        #expect(window == export, "the window and the export differ by \(difference(window, export)) a byte")
    }

    private func bytes(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aPinholeOrAnOrthographicCameraLeavesTheFrameAlone() throws {
        let plain = try render(lens { $0.blurs = false })
        let pinhole = lens { $0.aperture = 0 }
        let pinholeFrame = try render(pinhole)
        #expect(pinholeFrame.rgb == plain.rgb)
        #expect(pinhole.drawer.drawerNotes.contains { $0.contains("aperture is 0") })

        let flatPlain = try render(lens { $0.orthographic = true; $0.blurs = false })
        let flat = lens { $0.orthographic = true }
        let flatFrame = try render(flat)
        #expect(flatFrame.rgb == flatPlain.rgb)
        #expect(flat.drawer.drawerNotes.contains { $0.contains("orthographic") })
    }

    /// A sketch that asks for the blur and sets no camera is told why nothing blurs.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSketchWithNoCameraIsToldWhyNothingBlurs() throws {
        final class Flat: Sketch {
            override var canvasSize: CanvasSize { .square(64) }
            override func draw() {
                background(.black)
                depthOfField()
                fill(.white)
                drawCircle(32, 32, 12)
            }
        }
        let flat = Flat()
        _ = try render(flat)
        #expect(flat.drawer.drawerNotes.contains { $0.contains("no camera") },
                "the notes were \(flat.drawer.drawerNotes)")
    }

    /// An opening or a focus that is not a size a lens can have leaves the frame
    /// alone and says which it was, in words of its own: an aperture below 0 is
    /// not a pinhole.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLensThatCannotBeIsNamedAndLeavesTheFrameAlone() throws {
        let plain = try render(lens { $0.blurs = false })
        for aperture in [-1.0, .nan, .infinity] {
            let sketch = lens { $0.aperture = aperture }
            let frame = try render(sketch)
            #expect(frame.rgb == plain.rgb, "an aperture of \(aperture) moved the frame")
            #expect(sketch.drawer.drawerNotes.contains { $0.contains("aperture") && $0.contains("not a size") },
                    "an aperture of \(aperture) got \(sketch.drawer.drawerNotes)")
            #expect(!sketch.drawer.drawerNotes.contains { $0.contains("aperture is 0") },
                    "an aperture of \(aperture) was called a pinhole")
        }
        let unfocused = lens { $0.focus = .nan }
        let frame = try render(unfocused)
        #expect(frame.rgb == plain.rgb, "a focus that is not a number moved the frame")
        #expect(unfocused.drawer.drawerNotes.contains { $0.contains("focusDistance") },
                "a focus that is not a number got \(unfocused.drawer.drawerNotes)")
    }

    /// A focus at infinity is a setting a lens has, and a picture: everything
    /// blurs by its distance alone, as it does focused a very long way off.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aFocusAtInfinityIsAPicture() throws {
        let plain = try render(lens { $0.blurs = false })
        let far = try render(lens { $0.focus = 200_000 })   // ten thousand far planes
        let sketch = lens { $0.focus = .infinity }
        let frame = try render(sketch)
        #expect(frame.rgb == far.rgb, "a focus at infinity is not the focus a very long way off")
        #expect(frame.rgb != plain.rgb, "a focus at infinity left the frame sharp")
        #expect(frame.rgb.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        #expect(sketch.drawer.drawerNotes.isEmpty, "a focus at infinity got \(sketch.drawer.drawerNotes)")
    }

    /// A focus nearer than the near plane is held at it, as the traced lens holds
    /// it, so a focus of 0 is a picture and the same one, with a note that says so.
    /// The opening is small enough that no bar reaches the cap, so each bar's blur
    /// says where the focus stands.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aFocusInsideTheNearPlaneIsHeldAtIt() throws {
        let opening = 0.05, nearest = 1.001   // the near plane is at 1
        let sharp = try render(lens { $0.blurs = false })
        let held = try render(lens { $0.aperture = opening; $0.focus = nearest })
        for (i, d) in [3.0, 6.1, 11.0].enumerated() {
            let r = radius(profile(held, barCenter(i)), sharp: profile(sharp, barCenter(i)))
            let lensRadius = opening * Self.F * abs(1 / nearest - 1 / d)
            #expect(abs(r - lensRadius) < 1.5, "bar at \(d): radius \(r) against the lens's \(lensRadius)")
        }
        for focus in [0.0, -3, 0.5, -.infinity] {
            let sketch = lens { $0.aperture = opening; $0.focus = focus }
            let frame = try render(sketch)
            #expect(frame.rgb == held.rgb, "a focus of \(focus) is not the focus at the near plane")
            #expect(sketch.drawer.drawerNotes.contains { $0.contains("near plane") },
                    "a focus of \(focus) got \(sketch.drawer.drawerNotes)")
        }
    }

    /// The focus both lenses read: the target's distance when none is set, a hair
    /// past the near plane at the nearest, ten thousand far planes at the farthest,
    /// and nothing at all when it is not a number.
    @Test
    func theLensFocusIsHeldToWhereALensCanFocus() {
        var view = Camera3D.perspective(eye: Vector3(0, 0, 6), target: .zero, fieldOfView: Self.fov, near: 1, far: 20)
        #expect(view.lensFocus == 6)
        for inside in [0.5, 0, -3, -Double.infinity] {
            view.focusDistance = inside
            #expect(view.lensFocus == 1.001, "a focus of \(inside) read \(String(describing: view.lensFocus))")
        }
        view.focusDistance = 150_000
        #expect(view.lensFocus == 150_000)
        for beyond in [Double.infinity, 1e9, .greatestFiniteMagnitude] {
            view.focusDistance = beyond
            #expect(view.lensFocus == 200_000, "a focus of \(beyond) read \(String(describing: view.lensFocus))")
        }
        view.focusDistance = .nan
        #expect(view.lensFocus == nil)
        // An orthographic camera's near plane can stand behind the eye; a lens cannot focus there.
        view.focusDistance = 0; view.near = -1
        #expect(view.lensFocus == 0.001)
    }

    /// A cap past the frame is the frame: no blur is wider than the picture it
    /// blurs. The numbers no pass could size its tiles by (infinity, a cap a long
    /// way past any frame) are checked where the cap is held, without a GPU; the
    /// frames below use caps a shader can walk whether the cap is held or not.
    @Test
    func aBlurCapIsHeldToItsPass() {
        #expect(MetalRenderer.heldBlurCap(Float(48), width: 1080, height: 1920) == 48)
        #expect(MetalRenderer.heldBlurCap(Float.infinity, width: 1080, height: 1920) == 1920)
        #expect(MetalRenderer.heldBlurCap(Float(1e12), width: 1080, height: 1920) == 1920)
        #expect(MetalRenderer.heldBlurCap(Float.greatestFiniteMagnitude, width: 512, height: 512) == 512)
        #expect(MetalRenderer.heldBlurCap(Double.infinity, width: 600, height: 300) == 600)
        #expect(MetalRenderer.heldBlurCap(Double.nan, width: 600, height: 300) == 0)
        #expect(MetalRenderer.heldBlurCap(Float.nan, width: 600, height: 300) == 0)
    }

    /// No fragment of the tile passes walks more than one side of a tile. A tile is
    /// as wide as the blur cap, and the cap can be the picture's side, so a tile
    /// walked whole by one fragment is the whole picture read by a single pixel,
    /// which the GPU takes for a pass that never ends (one frame of the cap tests
    /// below came back as a GPU hang that way). Read from the shader source, so
    /// nothing is drawn.
    @Test
    func noTileFragmentWalksMoreThanOneSideOfATile() throws {
        let problem = try lensTileWalkProblem()
        #expect(problem == nil, "\(problem ?? "")")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aCapPastTheFrameIsTheFrame() throws {
        // These frames set the tiles as wide as the frame. Nothing is drawn through
        // tile fragments that would walk such a tile whole.
        let problem = try lensTileWalkProblem()
        try #require(problem == nil, "not drawn: \(problem ?? "")")
        // Wide open, every bar's blur is thousands of pixels and the cap decides the
        // picture: a cap of twice the frame's side draws what a cap of the side does.
        let side = Double(Self.size)
        let wideAtTheSide = try render(lens { $0.aperture = 30; $0.maxBlur = side })
        let wideAtHalf = try render(lens { $0.aperture = 30; $0.maxBlur = side / 2 })
        let widePast = try render(lens { $0.aperture = 30; $0.maxBlur = side * 2 })
        #expect(wideAtHalf.rgb != wideAtTheSide.rgb, "the cap decided nothing in this scene, so it pins nothing")
        #expect(widePast.rgb == wideAtTheSide.rgb, "a cap of twice the frame's side is not the cap at its side")
        // No cap at all is the same hold, and it is a frame (unheld, the tile size
        // was a number nothing could hold, and the sketch stopped there).
        let whole = try render(lens { $0.maxBlur = side })
        let none = try render(lens { $0.maxBlur = .infinity })
        #expect(none.rgb == whole.rgb, "a cap of infinity is not the cap at the frame's side")
        // The tiles the gather plans by are as wide as the cap, so a cap this far past
        // every blur in the frame lays its samples out another way than the usual one
        // does. The picture is the lens's all the same: each bar spreads by the thin
        // lens and keeps its light.
        let sharp = try render(lens { $0.blurs = false })
        for (i, d) in [3.0, 6.1, 11.0].enumerated() {
            let p = profile(whole, barCenter(i)), q = profile(sharp, barCenter(i))
            let r = radius(p, sharp: q)
            #expect(abs(r - Self.coc(d)) < 1.5, "bar at \(d): radius \(r) against the lens's \(Self.coc(d))")
            let light = p.reduce(0, +) / q.reduce(0, +)
            #expect(light > 0.9 && light < 1.05, "bar at \(d) kept \(light) of its light")
        }
    }

    /// The hidden layer's extent comes from each near thing's box, and a box can
    /// project anywhere: a slab a hair in front of the eye lands farther off screen
    /// than a whole number holds, and a box placed by a number that is not one lands
    /// nowhere. Either covers the whole pass, since the pass cannot know better.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aBoxThatProjectsNowhereCoversTheWholePass() throws {
        let slab = lens {
            $0.content = .bars([6.1, 11])
            $0.also = { s in
                s.withState { s.translate(0, 0, 6 - 0.01); s.drawMesh(Mesh.box(width: 1e17, height: 1, depth: 0.001)) }
            }
        }
        let unplaced = lens {
            $0.content = .bars([6.1, 11])
            $0.also = { s in
                s.withState { s.translate(.nan, 0, 3); s.drawMesh(Mesh.box(width: 1, height: 1, depth: 1)) }
            }
        }
        for (name, sketch) in [("a slab at the eye", slab), ("a box placed nowhere", unplaced)] {
            let (_, renderer) = try renderKeepingRenderer(sketch)
            #expect(renderer.hiddenLayerDrawnLastFrame, "\(name) drew no hidden layer")
            let extent = renderer.hiddenLayerExtentLastFrame
            #expect(extent.x == 0 && extent.y == 0 && extent.width == Self.size && extent.height == Self.size,
                    "\(name) covered \(extent.width) by \(extent.height) from \(extent.x), \(extent.y)")
        }
    }

    /// A path-traced export blurs through its own lens, so the frame draws no
    /// hidden layer for a gather that never runs. One renderer draws both frames,
    /// so the traced one also has to take down what the raster one left standing.
    @Test(.enabled(if: Snapshot.hasRaytracing))
    func aTracedExportDrawsNoHiddenLayer() throws {
        let (_, renderer) = try renderKeepingRenderer(lens { $0.content = .ball(3.5) })
        #expect(renderer.hiddenLayerDrawnLastFrame)
        _ = try renderKeepingRenderer(lens { $0.content = .ball(3.5) },
                                      pathTracing: PathTracing(samplesPerPixel: 2, denoises: false), on: renderer)
        #expect(renderer.lastPathTraceReport != nil, "the frame was not traced, so this says nothing")
        #expect(!renderer.hiddenLayerDrawnLastFrame, "a traced frame drew the hidden layer")
    }

    // MARK: The iris

    /// How far a three-bladed highlight at the center leans to the right: the light
    /// in a strip toward its right corner less the light in the same strip on the
    /// left, over their sum. A triangle pointing right reads near 1 and one pointing
    /// left near -1 (the far side of a triangle is a flat edge half as far out as
    /// its corner, so the strip there is empty).
    private func lean(_ f: Frame, blur: Double) -> Double {
        let corner = blur * (Double.pi / (3 * sin(.pi / 3) * cos(.pi / 3))).squareRoot()
        var left = 0.0, right = 0.0
        for y in Int(256 - 0.2 * corner) ... Int(256 + 0.2 * corner) {
            for dx in Int(0.65 * corner) ... Int(0.95 * corner) {
                right += max(f.lum(256 + dx, y), 0)
                left += max(f.lum(255 - dx, y), 0)
            }
        }
        return (right - left) / max(right + left, 1e-9)
    }

    /// A small highlight is drawn as a disc of its own and a larger one by the
    /// gather, and an iris with an odd blade count points one way through both:
    /// a corner to the right behind the focus.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anOddBladedHighlightPointsOneWayHoweverItIsDrawn() throws {
        let d = 9.0
        let (own, drew) = try renderKeepingRenderer(lens { $0.content = .highlight(d); $0.blades = 3 })
        let (gathered, gatherOnly) = try renderKeepingRenderer(lens { $0.content = .highlight(d); $0.blades = 3 },
                                                              sprites: false)
        #expect(litSprites(drew) > 0, "the highlight was not drawn as a disc of its own, so the first reading is the gather's")
        #expect(litSprites(gatherOnly) == 0)
        let a = lean(own, blur: Self.coc(d)), b = lean(gathered, blur: Self.coc(d))
        #expect(a > 0.5, "drawn as its own disc the highlight leans \(a)")
        #expect(b > 0.5, "gathered the highlight leans \(b)")
    }

    /// In front of the focus the light has not crossed yet, so a highlight there is
    /// the one behind the focus turned half around: a real lens's near and far
    /// highlights point opposite ways, and so does the traced one's.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aHighlightInFrontOfTheFocusIsTheFarOneTurnedAround() throws {
        let d = 4.0
        let (own, drew) = try renderKeepingRenderer(lens { $0.content = .highlight(d); $0.blades = 3 })
        let (gathered, gatherOnly) = try renderKeepingRenderer(lens { $0.content = .highlight(d); $0.blades = 3 },
                                                              sprites: false)
        #expect(litSprites(drew) > 0, "the highlight was not drawn as a disc of its own, so the first reading is the gather's")
        #expect(litSprites(gatherOnly) == 0)
        let a = lean(own, blur: Self.coc(d)), b = lean(gathered, blur: Self.coc(d))
        #expect(a < -0.5, "drawn as its own disc the near highlight leans \(a)")
        #expect(b < -0.5, "gathered the near highlight leans \(b)")
    }

    /// A bar in front of the focus is a veil the shape of the opening, and with
    /// three blades the veil is lopsided: every point of the bar opens into a
    /// triangle whose corner points left, so the veil reaches a corner's length past
    /// the bar's left edge and only a flat's length, half as far, past its right.
    /// The share of a pixel the bar covers is the share of a triangle pointing right,
    /// centered on that pixel, that lies inside the bar. That holds inside the bar's
    /// silhouette and out of it, over a wall in focus and over one blurred behind
    /// it: the bar's light and the wall's each take the opening on their own side
    /// of the focus, wherever the pixel that gathers them stands. (Measured through
    /// the bar's side alone, the blurred wall's share 15 px inside each edge was
    /// off by 0.09 and 0.08; as it stands every reading is within 0.05.)
    @Test(.enabled(if: Snapshot.hasMetal))
    func anOddBladedVeilIsTheOpeningsOwnOnBothSidesOfItsEdge() throws {
        let corner = Self.coc(3) * (Double.pi / (3 * sin(.pi / 3) * cos(.pi / 3))).squareRoot()
        /// The share of a triangle pointing right, centered at 0, that lies left of `a`.
        func below(_ a: Double) -> Double {
            let u = max(0, min(1, (a + corner / 2) / (1.5 * corner)))
            return 1 - (1 - u) * (1 - u)
        }
        func expected(_ dx: Double) -> Double { below(20 - dx) - below(-20 - dx) }
        for wallDistance in [6.0, 11] {
            let sharp = try render(lens { $0.content = .nearBarOverWall(wallDistance); $0.blurs = false })
            let veiled = try render(lens { $0.content = .nearBarOverWall(wallDistance); $0.blades = 3 })
            func red(_ f: Frame, _ x: Int) -> Double { (250 ... 262).reduce(0.0) { $0 + f.red(x, $1) } / 13 }
            let wall = red(sharp, 120), bar = red(sharp, 256)
            for dx in [-44, -36, -28, -15, 0, 15, 28, 36, 44] {
                let cover = (wall - red(veiled, 256 + dx)) / (wall - bar)
                #expect(abs(cover - expected(Double(dx))) < 0.06,
                        "wall at \(wallDistance), \(dx) px from the bar's middle: the bar covers \(cover), the lens \(expected(Double(dx)))")
            }
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func anExportRepeatsItself() throws {
        func export() throws -> [UInt8] {
            bytes(try OllinApp.image(of: lens { $0.content = .subject(bar: true) }, frame: 0))
        }
        #expect(try export() == export())
    }
}
