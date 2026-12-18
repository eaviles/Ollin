import Testing
import Foundation
import CoreGraphics
import OllinWebGate
@testable import Ollin

/// The shader door of the web page: layers, generators, filters, combines,
/// user shaders, chains, feedback, simulations, and whole-frame filters
/// recorded as a pass graph and played back with the framework's own
/// fragments carried to GLSL. The recorder is checked on its own (what the
/// graph holds, what stays live, what refuses), then each kind of pass is
/// played in the browser at a chosen frame and diffed against the same frame
/// from `OllinApp.image(of:frame:)` under the snapshot tolerance. The browser
/// checks skip, with the reason in the log, where no browser gives WebGL2.
@Suite @MainActor struct WebEffectsTests {

    // MARK: Fixtures

    /// A pattern filled from math alone, its phase on the clock.
    final class Generated: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(.black)
            drawImage(generate(.cellular(scale: 5, jitter: 0.8, style: .cells,
                                         foreground: Color(hex: 0xF2E8DC), background: Color(hex: 0x101820),
                                         phase: time * 2)).image, 0, 0)
        }
    }

    /// Shapes drawn into a layer, then two filters in a chain.
    final class Filtered: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(Color(hex: 0x0E1116))
            let layer = makeRenderTarget()
            withTarget(layer) {
                background(Color(hex: 0x0E1116))
                noStroke()
                let colors: [UInt32] = [0xFF5D73, 0xFFC857, 0x55D6BE, 0x8E7DBE]
                for r in 0 ..< 4 {
                    for c in 0 ..< 4 {
                        fill(Color(hex: colors[(r + c) % colors.count]))
                        drawCircle((Double(c) + 0.5) * 40, (Double(r) + 0.5) * 40, 14)
                    }
                }
            }
            drawImage(layer.filtered(.swirl(angle: 1.5 + sin(time) * 0.5, radius: 0.9))
                          .filtered(.colorGrade(contrast: 1.2, saturation: 1.4)).image, 0, 0)
        }
    }

    /// A layer through a three-curve table, the strip form of a look.
    final class Curved: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        let curves = try! ColorLUT(text: "LUT_1D_SIZE 3\n0 0 1\n0.6 0.5 0.5\n1 1 0\n")
        override func draw() {
            background(.black)
            drawImage(generate(.noise(scale: 3, sharpness: 0.2)).filtered(.lut(curves, amount: 0.8)).image, 0, 0)
        }
    }

    /// A layer through a cube look, which the page does not carry.
    final class Cubed: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(.black)
            drawImage(generate(.noise(scale: 3, sharpness: 0.2)).filtered(.lut(.warmPrint)).image, 0, 0)
        }
    }

    /// A generator recolored through a lookup strip.
    final class Mapped: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(.black)
            drawImage(generate(.noise(scale: 3, sharpness: 0.2)).filtered(.gradientMap(.viridis)).image, 0, 0)
        }
    }

    /// Two layers, mixed, then masked by a third.
    final class Combined: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(.white)
            let warm = makeRenderTarget()
            withTarget(warm) { background(Color(hex: 0xFF8C42)); noStroke(); fill(.white); drawCircle(60, 60, 30) }
            let cool = makeRenderTarget()
            withTarget(cool) { background(Color(hex: 0x4CC9F0)); noStroke(); fill(.black); drawRect(20, 20, 50, 80) }
            let mask = makeRenderTarget()
            withTarget(mask) { noStroke(); fill(.white); drawCircle(60 + sin(time) * 20, 60, 45) }
            drawImage(warm.combined(with: cool, .mix(amount: 0.5)).combined(with: mask, .mask()).image, 0, 0)
        }
    }

    /// The smallest user shader, run as a generator.
    final class UserGenerator: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        private let plasma = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float2 p = (uv * 2.0 - 1.0) * 6.0;
            float fx = cos(p.x) * cos(p.y);
            float fy = sin(p.x) * sin(p.y);
            float v = unipolar(sin((fx * fx + fy * fy) * 6.28318 + info.time));
            float3 col = palette(v, float3(0.5), float3(0.5), float3(1.0), float3(0.0, 0.33, 0.67));
            return float4(col, 1.0);
        }
        """)
        override func draw() {
            background(.black)
            drawImage(generate(plasma).image, 0, 0)
        }
    }

    /// A user shader through the library's `complex` module, cut to that
    /// section (which pulls in `color` for the wheel): the ratio of two
    /// moving points painted by its phase and both rulings.
    final class Argued: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        private let ratio = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float2 z = complexPlane(uv, info.resolution, float2(0.0), 3.0);
            float2 p = cpolar(0.8, info.time), q = cpolar(0.8, info.time + 2.3);
            float2 f = cdiv(z - p, z - q);
            return float4(domainColor(f, 2, 0.7), 1.0);
        }
        """, using: [.complex])
        override func draw() {
            background(.black)
            drawImage(generate(ratio).image, 0, 0)
        }
    }

    /// A user shader run as a filter, reading the layer with `sample`.
    final class UserFilter: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        private let wave = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            uv.x += sin(uv.y * 24.0 + info.time) * 0.02;
            float4 c = sample(info, uv);
            c.rgb = floor(c.rgb * 6.0) / 6.0;
            return c;
        }
        """)
        override func draw() {
            let layer = makeRenderTarget()
            withTarget(layer) {
                background(Color(hex: 0x0E1116))
                noStroke()
                let colors: [UInt32] = [0xFF5D73, 0xFFC857, 0x55D6BE, 0x8E7DBE, 0x3A86FF]
                for r in 0 ..< 4 {
                    for c in 0 ..< 4 {
                        fill(Color(hex: colors[(r + c) % colors.count]))
                        drawCircle((Double(c) + 0.5) * 30, (Double(r) + 0.5) * 30, 10)
                    }
                }
            }
            drawImage(layer.filtered(.shader(wave)).image, 0, 0)
        }
    }

    /// A user shader run as a combine over two layers, with parameters.
    final class UserCombine: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        private let blend = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float4 a = sample(info, uv);
            float4 b = sampleAux(info, uv);
            float edge = uv.x + uv.y - 1.0 + sin(uv.y * 18.0 + info.time) * param(info, 0);
            float m = smoothstep(-0.05, 0.05, edge);
            return mix(a, b, m);
        }
        """, params: [0.06])
        override func draw() {
            let warm = makeRenderTarget()
            withTarget(warm) {
                background(Color(hex: 0x2B1B12))
                noFill(); strokeWeight(6)
                for i in 0 ..< 6 { stroke(Color(hex: i % 2 == 0 ? 0xFF8C42 : 0xFFD166)); drawCircle(60, 60, Double(i) * 10 + 5) }
            }
            let cool = makeRenderTarget()
            withTarget(cool) {
                background(Color(hex: 0x0E1B2A))
                noStroke(); fill(Color(hex: 0x4CC9F0))
                for i in 0 ..< 5 { drawRect(Double(i) * 24 + 4, 10, 8, 100) }
            }
            drawImage(warm.combined(with: cool, .shader(blend)).image, 0, 0)
        }
    }

    /// Two shaders that measure in canvas pixels on layers kept at half: a
    /// generator's rings every 20 pixels, and a filter that lays the picture
    /// (15, 9) pixels over and hands its light back through the extended
    /// encode. A page that told its shaders another pixel would space the rings
    /// twice as far apart and lay the picture somewhere else.
    final class ScaledUser: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        private let rings = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float2 p = uv / info.pixel;
            float d = abs(fract(length(p - float2(60.0)) / 20.0) - 0.5) * 20.0 - 3.0;
            float a = clamp(0.5 - d / max(fwidth(p.x), 1e-4), 0.0, 1.0);
            return float4(0.95, 0.75, 0.3, a);
        }
        """)
        private let laid = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float4 s = sampleRaw(info, uv - float2(15.0, 9.0) * info.pixel);
            float3 light = s.rgb / max(s.a, 1e-4) * 1.5;
            return float4(linearToExtendedSrgb(light), s.a);
        }
        """)
        override func draw() {
            background(Color(hex: 0x0E1116))
            drawImage(generate(rings, scale: 0.5).filtered(.shader(laid)).image, 0, 0)
        }
    }

    /// A chain compiled into one pass.
    final class Chained: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            drawVisual(
                .oscillator(frequency: 12, speed: 1.2, colorShift: 0.35)
                    .kaleidoscope(segments: 6)
                    .rotated(time * 0.05)
                    .saturation(1.3)
            )
        }
    }

    /// Layers in an order of their own: a layer opened first that draws one
    /// opened after it, a feedback layer that draws its last frame back
    /// blurred (the frame before in a layer, that layer filtered, the result
    /// in the feedback's block), and a kept layer left alone on odd frames,
    /// where it is empty.
    final class Ordered: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        var trail: Feedback!
        var kept: RenderTarget!
        override func setup() {
            trail = makeFeedback()
            kept = makeRenderTarget()
        }
        override func draw() {
            background(Color(hex: 0x15171C))
            let card = makeRenderTarget(), stamp = makeRenderTarget(), last = makeRenderTarget()
            withTarget(card) {
                background(Color(hex: 0x24304A))
                drawImage(stamp.image, 0, 0)
            }
            withTarget(stamp) {
                noStroke(); fill(Color(hex: 0xE8B04A))
                drawCircle(24 + Double(frameCount % 4) * 22, 30, 12)
            }
            withTarget(last) { drawImage(trail.previous, 0, 0) }
            withFeedback(trail) { _ in
                tint(Color(white: 1, alpha: 0.9))
                drawImage(last.filtered(.gaussianBlur(radius: 2)).image, 0, 0)
                noTint()
                noStroke(); fill(Color(hex: 0x5AC8C8))
                drawCircle(60 + cos(Double(frameCount)) * 30, 90, 6)
            }
            if frameCount % 2 == 0 {
                withTarget(kept) { noStroke(); fill(.white); drawRect(90, 50, 20, 20) }
            }
            drawImage(card.image, 0, 0, 60, 60)
            drawImage(trail.image, 0, 0)
            drawImage(kept.image, 0, 0)
        }
    }

    /// The declarative stack: a half-size layer with a filter, a layer added
    /// as light, a layer screened.
    final class Composed: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(Color(white: 0.03))
            compose {
                layer {
                    noStroke()
                    for i in 0 ..< 4 {
                        let t = time * 0.2 + Double(i) * .tau / 4
                        fill(Color(hue: Double(i) / 4, saturation: 0.7, brightness: 0.6))
                        drawCircle(80 + cos(t) * 40, 80 + sin(t * 1.3) * 40, 36)
                    }
                }
                .post(.posterize(levels: 4))
                .scaled(0.5)

                layer {
                    noStroke()
                    for i in 0 ..< 12 {
                        let a = Double(i) / 12 * .tau + time * 0.4
                        fill(Color(hue: Double(i) / 12, saturation: 0.85, brightness: 1))
                        drawCircle(80 + cos(a) * 50, 80 + sin(a) * 50, 5)
                    }
                }
                .blended(.add)

                layer {
                    noStroke()
                    fill(Color(white: 0.3))
                    drawRect(20, 70, 120, 20)
                }
                .blended(.screen)
            }
        }
    }

    /// A layer that remembers itself: last frame spun and faded, a new mark on top.
    final class Remembering: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        var trail: Feedback!
        override func setup() { trail = makeFeedback() }
        override func draw() {
            background(Color(white: 0.02))
            withFeedback(trail) { prev in
                withState {
                    translate(center)
                    rotate(0.1)
                    scale(0.96)
                    translate(-width / 2, -height / 2)
                    tint(Color(white: 1, alpha: 0.9))
                    drawImage(prev, 0, 0)
                }
                noStroke()
                fill(Color(hue: (time * 0.2).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 1))
                drawCircle(60 + sin(time * 2) * 30, 60 + cos(time * 3) * 30, 8)
            }
            drawImage(trail.image, 0, 0)
        }
    }

    /// A field that evolves: reaction-diffusion seeded once, recolored.
    final class Living: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        var field: SimField!
        override func setup() { field = makeSimField(.reactionDiffusion(feed: 0.037, kill: 0.06), scale: 0.5) }
        override func draw() {
            background(.black)
            withField(field) {
                noStroke(); fill(.white)
                if frameCount < 3 { drawCircle(48, 48, 8) }
            }
            drawImage(field.filtered(.gradientMap(.magma)).image, 0, 0)
        }
    }

    /// A Wireworld circuit typed as text, stamped on frame 1, two pixels a cell:
    /// a ring clock tapped down a wire.
    final class Wired: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        var field: SimField!
        let circuit = ["#tH######...................",
                       "#.......#...................",
                       "#.......####################",
                       "#.......#...................",
                       "#########..................."]
        let levels: [Character: WireworldCell] = [".": .empty, "#": .conductor, "t": .tail, "H": .head]
        override func setup() { field = makeSimField(.wireworld(), scale: 0.5) }
        override func draw() {
            background(.black)
            withField(field) {
                noStroke()
                if frameCount == 1 {
                    for (y, row) in circuit.enumerated() {
                        for (x, ch) in row.enumerated() where ch != "." {
                            fill(levels[ch]!.color)
                            drawRect(Double(x + 8) * 2, Double(y + 20) * 2, 2, 2)
                        }
                    }
                }
            }
            let wire = Ramp(stops: [(0.0, .black), (1.0 / 3.0, Color(hex: 0xE8B923)),
                                    (2.0 / 3.0, Color(hex: 0xE0432E)), (1.0, Color(hex: 0x2E7BFF))])
            drawImage(field.filtered(.gradientMap(wire)).image, 0, 0)
        }
    }

    /// The Ising model at a temperature of 0 from a stamped start (so the page
    /// and the Mac share it exactly), where no coin is thrown and the quench is
    /// deterministic.
    final class Quenched: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        var field: SimField!
        override func setup() {
            field = makeSimField(.ising(temperature: 0, sweeps: 1), scale: 0.5)
        }
        override func draw() {
            background(.black)
            withField(field) {
                noStroke()
                if frameCount == 1 {
                    var state: UInt64 = 77
                    for y in 0 ..< 48 {
                        for x in 0 ..< 48 {
                            state = state &* 6364136223846793005 &+ 1442695040888963407
                            let spin: IsingSpin = (state >> 33) % 2 == 0 ? .down : .up
                            fill(spin.color)
                            drawRect(Double(x) * 2, Double(y) * 2, 2, 2)
                        }
                    }
                }
            }
            let spins = Ramp(stops: [(0.0, Color(hex: 0x1B2A4A)), (1.0, Color(hex: 0xF4E9D3))])
            drawImage(field.filtered(.gradientMap(spins)).image, 0, 0)
        }
    }

    /// Schelling's board from a stamped start (so the page and the Mac share it
    /// exactly) at full mobility, sorting itself.
    final class Sorted: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        var field: SimField!
        override func setup() {
            field = makeSimField(.schelling(preference: 0.3, mobility: 1, passes: 2), scale: 0.5)
        }
        override func draw() {
            background(.black)
            withField(field) {
                noStroke()
                if frameCount == 1 {
                    var state: UInt64 = 91
                    for y in 0 ..< 48 {
                        for x in 0 ..< 48 {
                            state = state &* 6364136223846793005 &+ 1442695040888963407
                            let r = Int((state >> 33) % 100)
                            let cell: SchellingCell = r < 25 ? .empty : (r < 62 ? .first : .second)
                            fill(cell.color)
                            drawRect(Double(x) * 2, Double(y) * 2, 2, 2)
                        }
                    }
                }
            }
            let kinds = Ramp(stops: [(0.0, Color(hex: 0x14161C)), (0.5, Color(hex: 0xE4572E)),
                                     (1.0, Color(hex: 0x17BEBB))])
            drawImage(field.filtered(.gradientMap(kinds)).image, 0, 0)
        }
    }

    /// Whole-frame filters after the canvas.
    final class Posted: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(.white)
            noStroke()
            fill(Color(hex: 0x102030))
            drawCircle(40 + Double(frameCount) * 2, 60, 24)
            postProcess(.invert(amount: 1))
            postProcess(.vignette(amount: 0.8, radius: 0.5, softness: 0.5))
        }
    }

    /// Four flat quadrants through the blue-yellow dichromat's sight: pure green
    /// and pure blue leave the display range there and come back in toward their
    /// own gray, and the red lands on the other half of that kind's surface, so a
    /// page that took the wrong half or skipped the fit moves a whole quadrant.
    final class Simulated: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(.black)
            let layer = makeRenderTarget()
            withTarget(layer) {
                noStroke()
                let colors: [UInt32] = [0x00FF00, 0x0000FF, 0xC8321E, 0xFFD020]
                for (i, hex) in colors.enumerated() {
                    fill(Color(hex: hex))
                    drawRect(Double(i % 2) * 60, Double(i / 2) * 60, 60, 60)
                }
            }
            drawImage(layer.filtered(.colorVision(.tritanopia)).image, 0, 0)
        }
    }

    /// A lamp on a gray ground through halation, the third pass the page
    /// owns, then through film grain, a single pass whose pattern moves with
    /// the frame.
    final class Filmed: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(white: 0.05))
            let lamp = makeRenderTarget()
            withTarget(lamp) {
                background(Color(white: 0.35))
                noStroke()
                fill(Color(red: 0.5, green: 0.42, blue: 0.3)); drawRect(0, 80, 120, 40)
                fill(.white); drawCircle(60, 50, 14 + sin(time) * 2)
            }
            drawImage(lamp.filtered(.halation(threshold: 0.8, radius: 8))
                          .filtered(.filmGrain(amount: 0.06, size: 2, seed: Double(frameCount))).image, 0, 0)
        }
    }

    /// Colored discs in a half-transparent layer through a channel mixer that
    /// trades red for green and lifts blue: five rows of matrix.
    final class Mixed: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x14161C))
            let layer = makeRenderTarget()
            withTarget(layer) {
                noStroke()
                fill(Color(hex: 0xE84A5F)); drawCircle(40, 40, 24)
                fill(Color(hex: 0x2A9D8F, alpha: 0.6)); drawCircle(80, 70, 28 + sin(time) * 4)
                fill(Color(hex: 0xF4A261)); drawCircle(40, 88, 16)
            }
            let mix = ColorMatrix(red: [0, 1, 0], green: [1, 0, 0], blue: [0, 0, 1, 0, 0.05])
            drawImage(layer.filtered(.channelMixer(mix)).image, 0, 0)
        }
    }

    /// A grid through a lens distortion that breathes between a barrel and a
    /// pincushion, filled on the way in, so the page runs both the model and
    /// the CPU's scale.
    final class Distorted: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x14161C))
            let layer = makeRenderTarget()
            withTarget(layer) {
                background(Color(hex: 0xEDE6D6))
                stroke(Color(hex: 0x2B2D42)); strokeWeight(3); noFill()
                for i in 1 ..< 6 {
                    let g = Double(i) * 20
                    drawLine(g, 0, g, 120); drawLine(0, g, 120, g)
                }
            }
            let amount = 0.35 * sin(time * 1.3)
            drawImage(layer.filtered(.lensDistortion(amount: amount, quartic: 0.1,
                                                     fillsFrame: amount < 0)).image, 0, 0)
        }
    }

    /// A striped layer pinned onto four points, one of them on the move.
    final class Pinned: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x14161C))
            let layer = makeRenderTarget()
            withTarget(layer) {
                background(Color(hex: 0xF6C453))
                noStroke(); fill(Color(hex: 0x1D3557))
                for i in 0 ..< 4 { drawRect(0, Double(i) * 30 + 8, 120, 12) }
                fill(Color(hex: 0xE63946)); drawCircle(30, 30, 10)
            }
            drawImage(layer.filtered(.cornerPin(topLeft: Vector2(0.15, 0.1),
                                                topRight: Vector2(0.9, 0.2 + 0.1 * sin(time)),
                                                bottomRight: Vector2(0.8, 0.85),
                                                bottomLeft: Vector2(0.1, 0.9))).image, 0, 0)
        }
    }

    /// A disc of crumpled holographic foil, its bands sweeping and its light
    /// turning, over a sheet a sketch built itself: the facet strip and the
    /// spectrum strip travel as two tables.
    final class Foiled: Sketch {
        let sheet = FacetField.crumpled(in: Rectangle(x: 0, y: 0, width: 120, height: 120),
                                        spacing: 22, crinkle: 0.7, seed: 3)
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x14161C))
            let layer = makeRenderTarget()
            withTarget(layer) {
                noStroke(); fill(.white); drawCircle(60, 60, 50)
            }
            drawImage(layer.filtered(.holographicFoil(facets: sheet, bandWidth: 14,
                                                      lightAngle: -2 + time * 0.4,
                                                      phase: time * 1.5)).image, 0, 0)
        }
    }

    /// A heart in airbrushed chrome, its horizon's bend drifting: the sky and
    /// floor ramps travel as two tables.
    final class Chromed: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x14161C))
            let layer = makeRenderTarget()
            withTarget(layer) {
                noStroke(); fill(.white); drawHeart(60, 62, 100)
            }
            drawImage(layer.filtered(.chrome(warp: 5, waves: 1.2, coreWidth: 8,
                                             phase: time * 1.3)).image, 0, 0)
        }
    }

    /// A rust bloom over blooms a sketch scattered itself, its light turning:
    /// the scatter travels as a lookup strip read by a generator.
    final class Rusted: Sketch {
        let blooms = Patina.scatter(in: Rectangle(x: 0, y: 0, width: 120, height: 120),
                                    count: 6, radius: 18 ... 40, seed: 4)
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x14161C))
            drawImage(generate(.rust(blobs: blooms, lightAngle: -2 + time * 0.5)).image, 0, 0)
        }
    }

    /// A terrazzo floor laid chip by chip, the chips a strip the page reads.
    final class Floored: Sketch {
        let floor = Terrazzo.scatter(in: Rectangle(x: 0, y: 0, width: 120, height: 120),
                                     chipRadius: 14, density: 0.5, seed: 4)
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x14161C))
            let laid = min(floor.chips.count, Int(time * 60))
            drawImage(generate(.terrazzo(chips: Terrazzo(chips: Array(floor.chips.prefix(laid)), gap: floor.gap))).image, 0, 0)
        }
    }

    /// Bubble wrap over two discs, the light turning.
    final class Bubbled: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0xEFEAE0))
            noStroke()
            fill(Color(hex: 0x2B6C8C)); drawCircle(40, 50, 26)
            fill(Color(hex: 0xE4572E)); drawCircle(80, 70, 22)
            postProcess(.bubbleWrap(radius: 11, gap: 3, lightAngle: -2 + time * 0.6))
        }
    }

    /// The three optical filters and the depth-driven anaglyph, each one
    /// translated pass, over discs that move.
    final class Looked: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0xEFEAE0))
            let scene = makeRenderTarget()
            withTarget(scene) {
                background(.white)
                noStroke()
                fill(Color(hex: 0x2B6C8C)); drawCircle(30 + time * 8, 30, 16)
                fill(Color(hex: 0x1A1B1E)); drawCircle(80, 70, 14)
            }
            let depth = makeRenderTarget()
            withTarget(depth) {
                noStroke()
                fill(Color(white: 0.2)); drawRect(0, 0, 60, 120)
                fill(Color(white: 0.85)); drawRect(60, 0, 60, 120)
            }
            drawImage(scene.combined(with: depth, .anaglyph(separation: 10)).image, 0, 0)
            drawImage(scene.filtered(.anaglyph(separation: 6)).image, 60, 0)
            drawImage(scene.filtered(.mirage(horizon: 0.6, amount: 6, phase: time)).image, 0, 60)
            drawImage(scene.filtered(.gaussianBlur(radius: 4)).filtered(.schlieren(angle: 0.4)).image, 60, 60)
        }
    }

    /// The tape and lens looks that cross, a quarter each over discs that
    /// move: the videotape, a JPEG at a quality whose blocks do not fill the
    /// quarter (the coefficients' scratch is padded to whole blocks), the
    /// tilt-shift's two passes, and the light leak.
    final class Taped: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        func scene() {
            background(Color(hex: 0xD8CFC0))
            noStroke()
            fill(Color(hex: 0x2B6C8C)); drawCircle(20 + time * 8, 22, 12)
            fill(Color(hex: 0xC2452D)); drawCircle(40, 40, 10)
            fill(Color(hex: 0x3D7A4A)); drawRect(8, 44, 44, 6)
        }
        override func draw() {
            background(Color(hex: 0x1A1B1E))
            let scene = makeRenderTarget(width: 60, height: 60)
            withTarget(scene) { self.scene() }
            drawImage(scene.filtered(.vhs(smear: 8, damage: 1, phase: time)).image, 0, 0)
            drawImage(scene.filtered(.jpeg(quality: 15)).image, 60, 0)
            drawImage(scene.filtered(.tiltShift(focus: 0.5, band: 0.1, radius: 5)).image, 0, 60)
            drawImage(scene.filtered(.lightLeak(anchor: Vector2(1, 0.3), phase: time, seed: 2)).image, 60, 60)
        }
    }

    /// The filters whose arithmetic was corrected together: a long motion blur
    /// at an angle (two rows of taps through a scratch, its length changing
    /// from frame to frame), a mirrored tiling under a colorama, a
    /// kaleidoscope under a dither, grain at a frame count in the hundred
    /// thousands, and a see-through grid over all four.
    final class Corrected: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        func scene() {
            background(Color(hex: 0xD8CFC0))
            noStroke()
            fill(Color(hex: 0x2B6C8C)); drawCircle(18 + time * 6, 20, 10)
            fill(Color(hex: 0xC2452D)); drawCircle(42, 40, 9)
            fill(Color(hex: 0x3D7A4A)); drawRect(8, 46, 40, 5)
            fill(.white); drawRect(30, 4, 1, 30)
        }
        override func draw() {
            background(Color(hex: 0x1A1B1E))
            let scene = makeRenderTarget(width: 60, height: 60)
            withTarget(scene) { self.scene() }
            drawImage(scene.filtered(.motionBlur(angle: 0.5, distance: 0.6 + 0.05 * time)).image, 0, 0)
            drawImage(scene.filtered(.tile(count: 2, mirrored: true)).filtered(.colorama(cycles: 2, shift: time)).image, 60, 0)
            drawImage(scene.filtered(.kaleidoscope(segments: 5, angle: 0.2)).filtered(.dither(levels: 3)).image, 0, 60)
            drawImage(scene.filtered(.grain(amount: 0.3, seed: 200_000 + Double(frameCount))).image, 60, 60)
            drawImage(generate(.gridLines(scale: 6, weight: 0.12, foreground: Color(white: 1, alpha: 0.5),
                                          background: .clear)).image, 0, 0)
        }
    }

    /// The page peeling over the canvas, a progressive blur, and the scratches
    /// generator over it.
    final class Peeled: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x3A3F47))
            let page = makeRenderTarget(width: 60, height: 120)
            withTarget(page) {
                background(Color(hex: 0xF2EAD8))
                noStroke(); fill(Color(hex: 0x2B6C8C)); drawCircle(30, 40, 18)
            }
            drawImage(page.filtered(.pagePeel(amount: 0.2 + 0.02 * time, radius: 0.08)).image, 0, 0)
            let side = makeRenderTarget(width: 60, height: 120)
            withTarget(side) {
                background(.white)
                noStroke(); fill(Color(hex: 0xC2452D))
                for i in 0 ..< 6 { drawRect(4 + Double(i) * 10, 0, 4, 120) }
            }
            drawImage(side.filtered(.progressiveBlur(start: 0.2, end: 0.9, radius: 4)).image, 60, 0)
            drawImage(generate(.scratches(count: 8, thickness: 1.5, flicker: 0.4, phase: time, seed: 1)).image, 0, 0)
        }
    }

    /// A wipe between two layers along shuffled bands, a layer revealed in a
    /// checker of diamonds, copies around a ring with their hues turning, and
    /// a glowing edge with its spots moving.
    final class Wiped: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(hex: 0x1A1B1E))
            let a = makeRenderTarget(width: 60, height: 60), b = makeRenderTarget(width: 60, height: 60)
            withTarget(a) { background(Color(hex: 0xD8CFC0)); noStroke(); fill(Color(hex: 0xC2452D)); drawCircle(30, 30, 18) }
            withTarget(b) { background(Color(hex: 0x2B6C8C)); noStroke(); fill(Color(hex: 0xF2EAD8)); drawRect(10, 20, 40, 20) }
            let t = 0.3 + 0.05 * time
            drawImage(a.combined(with: b, .wipe(.directional(angle: 0.4).bands(6).shuffled(seed: 3), progress: t)).image, 0, 0)
            drawImage(b.filtered(.wipe(.cells(columns: 5, rows: 5).checker().diamond(), progress: t + 0.2)).image, 60, 0)
            let mark = makeRenderTarget(width: 60, height: 60)
            withTarget(mark) { noStroke(); fill(Color(hex: 0xE8A24A)); drawRect(center: Vector2(30, 30), width: 12, height: 8) }
            drawImage(mark.filtered(.repeated(.ring(radius: 0.32, facesOut: true), count: 7, scale: 0.92,
                                              rotation: 0.2, hueShift: 0.4, jitter: 0.3, seed: 2)).image, 0, 60)
            let disc = makeRenderTarget(width: 60, height: 60)
            withTarget(disc) { noStroke(); fill(Color(white: 0.4)); drawCircle(30, 30, 16) }
            drawImage(disc.filtered(.edgeGlow(width: 6, colors: [.magenta, .cyan], spots: 2, pulse: 0.5, phase: time)).image, 60, 60)
        }
    }

    /// A blurred layer under a bloomed one, the two passes the page owns.
    final class Blurred: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(Color(white: 0.05))
            let soft = makeRenderTarget()
            withTarget(soft) { noStroke(); fill(Color(hex: 0x3A86FF)); drawCircle(50, 60, 24) }
            drawImage(soft.filtered(.gaussianBlur(radius: 6 + sin(time) * 2)).image, 0, 0)
            let bright = makeRenderTarget()
            withTarget(bright) { noStroke(); fill(Color(hex: 0xFFC857)); drawStar(center: Vector2(80, 60), outerRadius: 22, innerRadius: 10, points: 5) }
            withState {
                blendMode(.add)
                drawImage(bright.filtered(.bloom(threshold: 0.4, amount: 1.6, radius: 10)).image, 0, 0)
            }
        }
    }

    /// Shapes in a layer, the layer's distance field read back through a ramp.
    final class Measured: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(.black)
            let marks = makeRenderTarget()
            withTarget(marks) {
                noStroke(); fill(.white)
                drawCircle(56, 70, 30 + sin(time) * 6)
                drawRect(center: Vector2(108, 92), width: 44, height: 64)
            }
            drawImage(marks.filtered(.distanceField(maxDistance: 48))
                          .filtered(.fieldMap(.viridis, from: -24, to: 48, repeating: true)).image, 0, 0)
        }
    }

    /// The layer the style probes draw into: a disc, a box, and a star, so a
    /// style meets a curve, a corner, and a thin point.
    @MainActor static func styledShapes(_ sketch: Sketch, phase: Double) -> RenderTarget {
        let layer = sketch.makeRenderTarget()
        sketch.withTarget(layer) {
            sketch.noStroke()
            sketch.fill(Color(hex: 0x3D7EDB)); sketch.drawRect(center: Vector2(62, 64), width: 70, height: 54)
            sketch.fill(Color(hex: 0xF2B134)); sketch.drawCircle(98 + sin(phase) * 6, 92, 30)
            sketch.fill(Color(hex: 0xE8E2D6))
            sketch.drawStar(center: Vector2(48, 118), outerRadius: 22, innerRadius: 9, points: 5)
        }
        return layer
    }

    final class Outlined: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(Color(hex: 0xC9CED6))
            let layer = WebEffectsTests.styledShapes(self, phase: time)
            drawImage(layer.filtered(.outline(width: 3, color: Color(hex: 0x7A1F2B), align: .inside))
                          .filtered(.outline(width: 4, color: .black)).image, 0, 0)
        }
    }

    final class Shadowed: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(Color(hex: 0xC9CED6))
            let layer = WebEffectsTests.styledShapes(self, phase: time)
            drawImage(layer.filtered(.innerShadow(offset: Vector2(3, 4), radius: 4))
                          .filtered(.dropShadow(offset: Vector2(6, 7.5), radius: 6)).image, 0, 0)
        }
    }

    final class Glowing: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(Color(hex: 0x14161C))
            let layer = WebEffectsTests.styledShapes(self, phase: time)
            drawImage(layer.filtered(.innerGlow(radius: 10, color: Color(hex: 0xFFF2C0)))
                          .filtered(.outerGlow(radius: 18, color: Color(hex: 0xFF4FD8))).image, 0, 0)
        }
    }

    final class Beveled: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(Color(hex: 0xC9CED6))
            let layer = WebEffectsTests.styledShapes(self, phase: time)
            drawImage(layer.filtered(.bevel(width: 8, angle: -2.2 + sin(time) * 0.4)).image, 0, 0)
        }
    }

    final class Chiseled: Sketch {
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(Color(hex: 0xC9CED6))
            let layer = WebEffectsTests.styledShapes(self, phase: time)
            drawImage(layer.filtered(.bevel(width: 6, depth: 1.5, profile: .chiseled)).image, 0, 0)
        }
    }

    final class Diffused: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(.white)
            let layer = makeRenderTarget()
            withTarget(layer) { noStroke(); fill(.black); drawCircle(60, 60, 20) }
            drawImage(layer.filtered(.diffuse()).image, 0, 0)
        }
    }

    final class Flowing: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        var fluid: SimField!
        override func setup() { fluid = makeSimField(.fluid(curl: 30), scale: 0.5) }
        override func draw() {
            withField(fluid, force: Vector2(2, 0)) { noStroke(); fill(.orange); drawCircle(60, 60, 10) }
            drawImage(fluid.image, 0, 0)
        }
    }

    // MARK: The recorder

    @Test func aGeneratorIsOnePassAndItsPhaseMoves() throws {
        let recording = try OllinApp.recordWebFrames(of: Generated(), frames: 8, fps: 30)
        let frame = recording.frames[2]
        #expect(frame.graph.layers.count == 1)
        guard case let .generator(node) = frame.graph.layers[0].kind else { Issue.record("not a generator"); return }
        #expect(node.fragment == "ollin_gen_cellular")
        #expect(node.paramRows == 4)
        #expect(node.inputs.isEmpty)
        // The canvas composites the layer as one quad; no shapes.
        #expect(frame.graph.canvas == [.image(source: .layer(0), quad: 0, count: 1, blend: 0)])
        #expect(frame.graph.instanceCount == 0 && frame.graph.quadCount == 1)
        #expect(frame.vector.count == WebQuad.floats + 16)
        // The phase (params[0].w, the fourth float of the rows) is the one thing
        // that moves, so the cast is stable and that column samples.
        let track = WebTrack(recording)
        #expect(track.stable)
        #expect(WebTrack.ints(track.varying) == [UInt32(WebQuad.floats + 3)])
        #expect(track.meta.contains("\"graph\":{"))
        #expect(track.meta.contains("\"f\":\"ollin_gen_cellular\""))
        #expect(track.passCount == 1)
    }

    @Test func aTwoPassFilterIsAPairThroughAScratch() throws {
        let recording = try OllinApp.recordWebFrames(of: Taped(), frames: 2, fps: 30)
        let graph = recording.frames[1].graph
        let pairs = graph.layers.compactMap { layer -> WebPassNode? in
            if case let .filter(_, node) = layer.kind, node.pairParts != nil { return node }
            return nil
        }
        #expect(pairs.count == 2, "the JPEG and the tilt-shift")
        let jpeg = try #require(pairs.first { $0.pairParts?.first == "ollin_fx_jpeg_forward" })
        #expect(jpeg.pairParts?.second == "ollin_fx_jpeg_inverse")
        #expect(jpeg.pairParts?.rows == 34, "the size, the two tables, and the subsampling")
        #expect(jpeg.paramRows == 1 + 34 + 2)
        let blur = try #require(pairs.first { $0.pairParts?.first == "ollin_fx_varblur" })
        #expect(blur.pairParts?.second == "ollin_fx_varblur" && blur.paramRows == 1 + 3 + 3)
        #expect(graph.fragmentRows["ollin_fx_jpeg_forward"] == 34)
        #expect(graph.fragmentRows["ollin_fx_jpeg_inverse"] == 2)
        #expect(graph.fragmentRows["ollin_fx_varblur"] == 3)
    }

    @Test func aFilterChainReadsItsInputsInOrder() throws {
        let recording = try OllinApp.recordWebFrames(of: Filtered(), frames: 3, fps: 30)
        let g = recording.frames[0].graph
        #expect(g.layers.count == 3)
        guard case let .geometry(clear, items) = g.layers[0].kind else { Issue.record("layer 0 is not drawn"); return }
        #expect(clear.count == 4 && clear[3] == 1)
        #expect(items == [.shapes(start: 0, count: 16, blend: 0)])
        guard case let .filter(input1, swirl) = g.layers[1].kind else { Issue.record("layer 1 is not a filter"); return }
        #expect(input1 == 0 && swirl.fragment == "ollin_fx_swirl" && swirl.paramRows == 2)
        guard case let .filter(input2, grade) = g.layers[2].kind else { Issue.record("layer 2 is not a filter"); return }
        #expect(input2 == 1 && grade.fragment == "ollin_fx_color_grade")
        #expect(g.canvas == [.image(source: .layer(2), quad: 0, count: 1, blend: 0)])
        // Only the swirl's angle moves.
        let track = WebTrack(recording)
        #expect(track.stable)
        #expect(track.sampledColumns == 1)
    }

    @Test func aLookupTableTravelsOnce() throws {
        let recording = try OllinApp.recordWebFrames(of: Mapped(), frames: 2, fps: 30)
        #expect(recording.tables.count == 1)
        #expect(recording.tables[0].count == 256)
        guard case let .filter(_, node) = recording.frames[0].graph.layers[1].kind else { Issue.record("no filter"); return }
        #expect(node.inputs == [.layer(0), .table(0)])
        let track = WebTrack(recording)
        #expect(track.uniqueFrames == 1)
    }

    @Test func curvesCrossAsAStripAndACubeIsRefused() throws {
        let recording = try OllinApp.recordWebFrames(of: Curved(), frames: 2, fps: 30)
        #expect(recording.tables.count == 1)
        #expect(recording.tables[0].count == 3)
        guard case let .filter(_, node) = recording.frames[0].graph.layers[1].kind else { Issue.record("no filter"); return }
        #expect(node.fragment == "ollin_fx_lut1d")
        #expect(node.inputs == [.layer(0), .table(0)])
        #expect(node.paramRows == 3)
        do {
            _ = try OllinApp.recordWebFrames(of: Cubed(), frames: 2, fps: 30)
            Issue.record("a cube look crossed")
        } catch let refusal as WebExportRefusal {
            #expect(refusal.call == "the lut filter")
        }
    }

    @Test func aCombineNamesItsBaseAndAux() throws {
        let recording = try OllinApp.recordWebFrames(of: Combined(), frames: 2, fps: 30)
        let g = recording.frames[0].graph
        #expect(g.layers.count == 5)
        guard case let .combine(base, aux, mix) = g.layers[3].kind else { Issue.record("layer 3 is not a combine"); return }
        #expect(base == 0 && aux == 1 && mix.fragment == "ollin_fx_mix")
        guard case let .combine(base2, aux2, mask) = g.layers[4].kind else { Issue.record("layer 4 is not a combine"); return }
        #expect(base2 == 3 && aux2 == 2 && mask.fragment == "ollin_fx_mask")
    }

    @Test func aUserShaderTravelsOnceWithItsRows() throws {
        let recording = try OllinApp.recordWebFrames(of: UserCombine(), frames: 3, fps: 30)
        #expect(recording.shaders.count == 1)
        #expect(recording.shaders[0].variant == 2)
        #expect(recording.shaders[0].source.contains("sampleAux(info, uv)"))
        guard case let .user(shader, inputs, _, rows) = recording.frames[0].graph.layers[2].kind else {
            Issue.record("layer 2 is not a user shader"); return
        }
        #expect(shader == 0 && inputs == [0, 1] && rows == 1)
        // The page compiles it as GLSL with the readers over the two layers.
        let glsl = try WebUserShaderGLSL.make(recording.shaders[0])
        #expect(glsl.contains("uniform sampler2D ollin_src1;"))
        #expect(glsl.contains("vec4 sampleAux(ShaderInfo info, vec2 p)"))
        #expect(glsl.contains("vec4 shade(vec2 uv, ShaderInfo info)"))
        #expect(glsl.contains("sample_(info, uv)"))
        #expect(!glsl.contains("float4"))
        // A chain compiles to a user shader too.
        let chained = try OllinApp.recordWebFrames(of: Chained(), frames: 2, fps: 30)
        #expect(chained.shaders.count == 1 && chained.shaders[0].variant == 0)
    }

    @Test func aUserShadersCanvasPixelTravels() throws {
        let recording = try OllinApp.recordWebFrames(of: ScaledUser(), frames: 2, fps: 30)
        let layers = recording.frames[0].graph.layers
        #expect(layers.count == 2)
        // Both layers keep 60 texels across a canvas of 120, so a canvas pixel
        // is one part in 120 of each: the measure the Mac's passes step by.
        for layer in layers {
            #expect(layer.pixelWidth == 60 && layer.pixelHeight == 60)
            #expect(layer.pixel == SIMD2(Float(0.5) / 60, Float(0.5) / 60))
        }
        let sources = try recording.shaders.map { try WebUserShaderGLSL.make($0) }
        for glsl in sources {
            #expect(glsl.contains("uniform vec2 ollin_pixel;"))
            #expect(glsl.contains("info.pixel = ollin_pixel;"))
            // The encode past white is given to every shader of the sketch's own.
            #expect(glsl.contains("vec3 linearToExtendedSrgb(vec3 c)"))
        }
        // The page writes the value on a user shader's layer, and on no other:
        // a page with no shader of its own weighs what it weighed.
        let page = try OllinApp.webPage(of: recording, form: .inline)
        #expect(page.contains("\"px\":["))
        let plain = try OllinApp.webPage(of: try OllinApp.recordWebFrames(of: Filtered(), frames: 2, fps: 30), form: .inline)
        #expect(!plain.contains("\"px\":[") && !plain.contains("linearToExtendedSrgb"))
    }

    @Test func feedbackAndFieldsAreStateful() throws {
        let remembering = try OllinApp.recordWebFrames(of: Remembering(), frames: 4, fps: 30)
        #expect(remembering.isStateful)
        let g = remembering.frames[1].graph
        guard case let .feedback(_, items) = g.layers[0].kind else { Issue.record("layer 0 is not feedback"); return }
        #expect(g.layers[0].key == 0)
        #expect(items.count == 2)
        #expect(items[0] == .image(source: .previous(0), quad: 0, count: 1, blend: 0))
        if case .shapes = items[1] {} else { Issue.record("the new mark is missing") }
        #expect(WebTrack(remembering).meta.contains("\"stateful\":true"))

        let living = try OllinApp.recordWebFrames(of: Living(), frames: 4, fps: 30)
        guard case let .sim(sim, _, seeds) = living.frames[0].graph.layers[0].kind else { Issue.record("layer 0 is not a field"); return }
        #expect(sim.inject == "ollin_sim_inject" && sim.step == "ollin_sim_reaction_diffusion" && sim.substeps == 14)
        #expect(sim.rest == [1, 0, 0, 1] && sim.paramRows == 1)
        #expect(seeds.count == 1)
        // The seed stops after the third frame, so the cast changes.
        if case .sim(_, _, let later) = living.frames[3].graph.layers[0].kind { #expect(later.isEmpty) }
        #expect(living.frames[0].graph.layers[0].pixelWidth == 48)
    }

    @Test func wholeFrameFiltersFollowTheCanvas() throws {
        let recording = try OllinApp.recordWebFrames(of: Posted(), frames: 2, fps: 30)
        let g = recording.frames[0].graph
        #expect(g.layers.isEmpty)
        #expect(g.frameFilters.map(\.fragment) == ["ollin_fx_invert", "ollin_fx_vignette"])
        #expect(g.canvas == [.shapes(start: 0, count: 1, blend: 0)])
        #expect(g.paramFloats == 8)
    }

    @Test func aDistanceFieldAndTheLayerStylesAreThePagesOwn() throws {
        func filterNodes(_ sketch: Sketch) throws -> [WebPassNode] {
            let recording = try OllinApp.recordWebFrames(of: sketch, frames: 2, fps: 30)
            return recording.frames[0].graph.layers.compactMap { layer -> WebPassNode? in
                if case let .filter(_, node) = layer.kind { return node }
                return nil
            }
        }
        // The field is the page's ladder, the map behind it one translated pass.
        let measured = try OllinApp.recordWebFrames(of: Measured(), frames: 2, fps: 30)
        let measuredKinds = measured.frames[0].graph.layers.compactMap { layer -> String? in
            if case let .filter(_, node) = layer.kind { return node.fragment }
            return nil
        }
        #expect(measuredKinds == [WebPassNode.field, "ollin_fx_field_map"])
        #expect(measured.frames[0].graph.fragmentRows
                == ["ollin_field_seed": 1, "ollin_field_flood": 1, "ollin_field_resolve": 1, "ollin_fx_field_map": 1])
        // A style is its preparation then its own fragment, which binds the rows
        // after the preparation's one.
        let outlined = try filterNodes(Outlined())
        #expect(outlined.map(\.fragment) == [WebPassNode.styled(WebPassNode.field, then: "ollin_fx_outline"),
                                             WebPassNode.styled(WebPassNode.field, then: "ollin_fx_outline")])
        #expect(outlined.allSatisfy { $0.paramRows == 3 })
        let shadowed = try filterNodes(Shadowed())
        #expect(shadowed.map(\.fragment) == [WebPassNode.styled(WebPassNode.blur, then: "ollin_fx_shadow"),
                                             WebPassNode.styled(WebPassNode.blur, then: "ollin_fx_shadow")])
        let rows = try OllinApp.recordWebFrames(of: Beveled(), frames: 2, fps: 30).frames[0].graph.fragmentRows
        #expect(rows == ["ollin_field_seed": 1, "ollin_field_flood": 1, "ollin_field_resolve": 1, "ollin_fx_bevel": 4])
    }

    @Test func refusesWhatThePageCannotRunAndNamesIt() throws {
        func refusal(_ sketch: Sketch, frames: Int = 2) -> WebExportRefusal? {
            do { _ = try OllinApp.recordWebFrames(of: sketch, frames: frames, fps: 30); return nil }
            catch let refusal as WebExportRefusal { return refusal }
            catch { return nil }
        }
        let diffused = try #require(refusal(Diffused()))
        #expect(diffused.call == "the diffuse filter")
        // A blur and a bloom are the page's own passes, so they cross.
        let blurred = try OllinApp.recordWebFrames(of: Blurred(), frames: 2, fps: 30)
        let kinds = blurred.frames[0].graph.layers.compactMap { layer -> String? in
            if case let .filter(_, node) = layer.kind { return node.fragment }
            return nil
        }
        #expect(kinds == [WebPassNode.blur, WebPassNode.bloom])
        #expect(Set(blurred.frames[0].graph.fragmentRows.keys) == Set(WebPassNode.bloomFragments))
        // The halation is the page's too, and its add-back binds two rows;
        // the film grain behind it is one translated pass.
        let filmed = try OllinApp.recordWebFrames(of: Filmed(), frames: 2, fps: 30)
        let filmedKinds = filmed.frames[0].graph.layers.compactMap { layer -> String? in
            if case let .filter(_, node) = layer.kind { return node.fragment }
            return nil
        }
        #expect(filmedKinds == [WebPassNode.halation, "ollin_fx_film_grain"])
        let filmedRows = filmed.frames[0].graph.fragmentRows
        #expect(filmedRows == ["ollin_fx_brightpass": 1, "ollin_fx_halation_combine": 2, "ollin_fx_film_grain": 1])
        let flowing = try #require(refusal(Flowing()))
        #expect(flowing.call == "the fluid simulation")
        // A skip cannot stand in for the frames a state would have stepped.
        #expect(throws: WebExportRefusal.self) {
            try OllinApp.recordWebFrames(of: Remembering(), frames: 2, fps: 30, skipSeconds: 1)
        }
    }

    /// The Game of Life with a blinker laid across the right edge, two pixels a
    /// cell: on the torus the Mac runs it oscillates forever, and the page must wrap
    /// its steps the same way or the three cells die at the seam.
    final class Wrapped: Sketch {
        override var canvasSize: CanvasSize { .square(96) }
        var field: SimField!
        override func setup() { field = makeSimField(.gameOfLife(), scale: 0.5) }
        override func draw() {
            background(.black)
            withField(field) {
                noStroke(); fill(.white)
                if frameCount == 1 {
                    for x in [47, 0, 1] { drawRect(Double(x) * 2, 24 * 2, 2, 2) }
                    for y in [47, 0, 1] { drawRect(30 * 2, Double(y) * 2, 2, 2) }
                }
            }
            drawImage(field.image, 0, 0)
        }
    }

    // MARK: The browser

    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func everyKindOfPassPlaysWhatTheMacDrew() async throws {
        let cases: [(name: String, make: () -> Sketch, frames: Int, probe: Int)] = [
            ("Generated", { Generated() }, 8, 5),
            ("Filtered", { Filtered() }, 6, 3),
            ("Mapped", { Mapped() }, 2, 1),
            ("Curved", { Curved() }, 2, 1),
            ("Combined", { Combined() }, 6, 4),
            ("UserGenerator", { UserGenerator() }, 4, 2),
            ("Argued", { Argued() }, 4, 2),
            ("UserFilter", { UserFilter() }, 4, 3),
            ("UserCombine", { UserCombine() }, 4, 1),
            ("ScaledUser", { ScaledUser() }, 4, 2),
            ("Chained", { Chained() }, 4, 2),
            ("Composed", { Composed() }, 6, 4),
            ("Ordered", { Ordered() }, 6, 5),
            ("Remembering", { Remembering() }, 12, 11),
            ("Living", { Living() }, 16, 15),
            ("Wired", { Wired() }, 30, 28),
            ("Sorted", { Sorted() }, 8, 6),
            ("Quenched", { Quenched() }, 8, 6),
            ("Wrapped", { Wrapped() }, 8, 5),
            ("Posted", { Posted() }, 4, 2),
            ("Simulated", { Simulated() }, 2, 1),
            ("Blurred and bloomed", { Blurred() }, 4, 2),
            ("Filmed", { Filmed() }, 4, 2),
            ("Mixed", { Mixed() }, 4, 2),
            ("Distorted", { Distorted() }, 6, 4),
            ("Pinned", { Pinned() }, 4, 2),
            ("Foiled", { Foiled() }, 4, 2),
            ("Chromed", { Chromed() }, 4, 2),
            ("Rusted", { Rusted() }, 4, 2),
            ("Floored", { Floored() }, 4, 2),
            ("Bubbled", { Bubbled() }, 4, 2),
            ("Looked", { Looked() }, 4, 2),
            ("Taped", { Taped() }, 4, 2),
            ("Peeled", { Peeled() }, 4, 2),
            ("Corrected", { Corrected() }, 4, 3),
            ("Wiped, copied, and glowing", { Wiped() }, 4, 2),
            ("Measured", { Measured() }, 4, 2),
            ("Outlined", { Outlined() }, 4, 2),
            ("Shadowed", { Shadowed() }, 4, 2),
            ("Glowing", { Glowing() }, 4, 2),
            ("Beveled", { Beveled() }, 4, 2),
            ("Chiseled", { Chiseled() }, 4, 2),
        ]
        var worst: [String] = []
        let pages = try cases.map { c in
            let recording = try OllinApp.recordWebFrames(of: c.make(), frames: c.frames, fps: 30)
            return WebExportTests.PageProbe(page: try OllinApp.webPage(of: recording, form: .inline), frame: c.probe)
        }
        for (c, played) in zip(cases, try await WebExportTests.pagePixels(pages)) {
            let reference = try OllinApp.image(of: c.make(), frame: c.probe, fps: 30)
            let difference = try WebExportTests.meanDifference(played, reference)
            print("web page against the Mac: \(c.name) frame \(c.probe), mean difference \(String(format: "%.3f", difference))")
            if difference >= Snapshot.tolerance { worst.append("\(c.name) frame \(c.probe): \(difference)") }
        }
        #expect(worst.isEmpty, Comment(rawValue: worst.joined(separator: "\n")))
    }

    /// Marks on the edge of a layer, each under an effect that blurs: a glow, a
    /// shadow moved in from the edge and one moved half a pixel, and a variable
    /// blur at a slant.
    final class Edged: Sketch {
        override var canvasSize: CanvasSize { .square(240) }
        override func draw() {
            background(Color(white: 0.2))
            func panel(_ x: Double, _ y: Double, _ filter: Filter, _ marks: () -> Void) {
                let layer = makeRenderTarget(width: 120, height: 120)
                withTarget(layer) { noStroke(); fill(.white); marks() }
                drawImage(layer.filtered(filter).image, x, y)
            }
            panel(0, 0, .bloom(threshold: 0.3, radius: 9)) { drawCircle(112, 60, 7); drawCircle(40, 8, 7) }
            panel(120, 0, .dropShadow(offset: Vector2(-30, 26), radius: 6, color: .red)) {
                drawRect(90, 2, 29, 40); drawRect(10, 70, 30, 49)
            }
            panel(0, 120, .innerShadow(offset: Vector2(8, 11.5), radius: 5, color: .blue)) { drawRect(0, 0, 90, 90) }
            panel(120, 120, .progressiveBlur(angle: 0.6, start: 0.2, end: 0.6, radius: 8)) {
                for i in 0..<6 { drawRect(Double(i) * 20, 0, 10, 120) }
            }
        }
    }

    /// What a page makes of a layer's edge is what the Mac does, block by block: a
    /// mean over the whole picture hides a border.
    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func aPageReadsALayersEdgeAsTheMacDoes() async throws {
        let recording = try OllinApp.recordWebFrames(of: Edged(), frames: 2, fps: 30)
        let played = try await WebExportTests.pagePixels(try OllinApp.webPage(of: recording, form: .inline), frame: 1)
        let reference = try OllinApp.image(of: Edged(), frame: 1, fps: 30)
        try #require(played.width == reference.width && played.height == reference.height)
        let a = pixels(of: played), b = pixels(of: reference)
        let side = played.width, block = 8
        var worst = (by: 0.0, x: 0, y: 0)
        for by in 0..<(side / block) { for bx in 0..<(side / block) {
            for c in 0..<3 {
                var sum = 0
                for y in 0..<block { for x in 0..<block {
                    let i = ((by * block + y) * side + bx * block + x) * 4 + c
                    sum += abs(Int(a[i]) - Int(b[i]))
                } }
                let off = Double(sum) / Double(block * block)
                if off > worst.by { worst = (off, bx * block, by * block) }
            }
        } }
        print("web page against the Mac at a layer's edge: worst block \(worst)")
        #expect(worst.by < 2.5, "\(worst.by) levels at (\(worst.x), \(worst.y))")
    }

    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func theGateSeesAMissingPass() async throws {
        // A gate that cannot fail proves nothing: the filtered page against
        // the Mac's unfiltered layer must read as different.
        final class Plain: Sketch {
            override var canvasSize: CanvasSize { .square(160) }
            override func draw() {
                background(Color(hex: 0x0E1116))
                noStroke()
                let colors: [UInt32] = [0xFF5D73, 0xFFC857, 0x55D6BE, 0x8E7DBE]
                for r in 0 ..< 4 {
                    for c in 0 ..< 4 {
                        fill(Color(hex: colors[(r + c) % colors.count]))
                        drawCircle((Double(c) + 0.5) * 40, (Double(r) + 0.5) * 40, 14)
                    }
                }
            }
        }
        let recording = try OllinApp.recordWebFrames(of: Filtered(), frames: 4, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        let played = try await WebExportTests.pagePixels(page, frame: 3)
        let unfiltered = try OllinApp.image(of: Plain(), frame: 3, fps: 30)
        let difference = try WebExportTests.meanDifference(played, unfiltered)
        #expect(difference > Snapshot.tolerance, "mean difference \(difference)")
    }
}
