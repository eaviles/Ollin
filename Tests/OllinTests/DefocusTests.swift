import CoreGraphics
import Ollin
import Testing

/// Behavioral probes for the `.defocus` depth-of-field combine, rendered headless and
/// read back. The pixel snapshots pin the *look* of a whole defocused scene but average
/// away the defects that show up while a focal plane racks, so these pin the gather's
/// rules directly: a near spread invents no color, a sharp subject rejects the blurred
/// backdrop behind it, a lightly defocused midground keeps its silhouette against a
/// heavily defocused backdrop, and a layer with transparency blurs its coverage along
/// with its color. Metal-gated.
@Suite
@MainActor
struct DefocusTests {

    /// Blurring white with white must give white. The near (foreground) field is a
    /// running average, and seeding it with black rather than the center texel left it
    /// converging *from* black, so a partly covered foreground composited a dark ring
    /// over the background: this scene came back with a ~12% dip at the edge of the
    /// near spread.
    @Test(.enabled(if: Snapshot.hasMetal))
    func nearSpreadInventsNoColor() throws {
        let image = try OllinApp.image(of: NearSpreadProbe(), frame: 1)
        let px = Pixels(image)
        var darkest = 255
        for i in stride(from: 0, to: px.bytes.count, by: 4) {
            darkest = min(darkest, Int(px.bytes[i]))
        }
        // Only the present pass's output dither may move it off pure white.
        #expect(darkest >= 250)
    }

    /// A subject sitting on the focal plane stays exactly itself, however blurred the
    /// backdrop behind it is: a farther tap is hidden by this pixel and may not spill
    /// onto it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func sharpSubjectRejectsTheBackdrop() throws {
        let image = try OllinApp.image(of: MidgroundProbe.make(depth: 0.30), frame: 1)
        // 20px inside the silhouette, the square is its own color and nothing else.
        #expect(redRun(of: image, y: 300, from: 170, to: 280).min ?? 0 >= 250)
    }

    /// A barely defocused midground must not lose its edge to a heavily defocused
    /// backdrop. Without the occlusion clamp (a tap behind this pixel reaches no further
    /// than twice this pixel's own blur) the backdrop poured in for the full `maxBlur`
    /// however sharp the midground was, which is what made a rack read as a pop rather
    /// than a rack.
    @Test(.enabled(if: Snapshot.hasMetal))
    func midgroundKeepsItsEdgeAgainstAFarBackdrop() throws {
        let image = try OllinApp.image(of: MidgroundProbe.make(depth: 0.52), frame: 1)
        // Depth 0.52 gives the square a 4.8px circle of confusion against the backdrop's
        // 48px, so it must be back to its own color within a few px of its edge.
        // (Measured: 5px with the clamp, 30px without.)
        let recovery = try #require(firstX(inImage: image, y: 300, from: 150, to: 260,
                                           reaching: 250))
        #expect(recovery - 150 <= 12)
    }

    /// A defocused foreground has to soften on *both* sides of its silhouette. Its
    /// outward spread is the easy half; the inward half needs the background field to be
    /// allowed to gather from under the near blur, and the foreground's coverage to be
    /// an area fraction of that blur rather than of the whole gather disc. Without both,
    /// a near object blurred by 60px kept a razor edge on the inside and stepped 40% of
    /// the way to the background in a single pixel.
    @Test(.enabled(if: Snapshot.hasMetal))
    func nearEdgeSoftensOnBothSides() throws {
        let image = try OllinApp.image(of: NearEdgeProbe(), frame: 1)
        // The disc's silhouette is at x = 390 and its blur is 60px, so the walk covers
        // the whole ramp it should occupy.
        let run = redRun(of: image, y: 300, from: 318, to: 462).values
        let steps = stride(from: 6, to: run.count, by: 6).map { abs(run[$0] - run[$0 - 6]) }
        // No 6px stretch may carry more than a fifth of the whole transition.
        #expect((steps.max() ?? 255) < 50)
        // And 30px inside the silhouette it is genuinely mid-ramp, not still solid.
        #expect(run[360 - 318] > 40)
    }

    /// The layers are premultiplied, so the gather has to carry alpha with the color.
    /// Blurring only rgb left a hard alpha edge around a soft color edge: the shape
    /// stopped being premultiplied, and its silhouette stayed razor sharp no matter how
    /// much blur was asked for.
    @Test(.enabled(if: Snapshot.hasMetal))
    func transparentLayerBlursItsCoverageToo() throws {
        let image = try OllinApp.image(of: TransparentEdgeProbe(), frame: 1)
        // Walk across the disc's edge over white, reading green (the red channel is 255
        // for both the red disc and the white page). A blurred coverage gives a wide,
        // graded ramp; a hard alpha edge gives a jump inside a pixel or two.
        let run = channelRun(of: image, channel: 1, y: 300, from: 150, to: 260)
        let graded = run.values.filter { $0 > 80 && $0 < 235 }.count
        #expect(graded >= 20)
    }

    /// A flat disc in front of the focus over a far backdrop comes out as a lens shows
    /// it: every point of it spread into a disc of its own blur, so its brightness at
    /// each radius is the share of that blur disc lying on it, whole from one blur
    /// inside the silhouette, half at the silhouette, gone one blur outside. Read at
    /// the map's near end, where the disc blurs as much as the backdrop, and in
    /// between, where it blurs less, since the composite sorts the two apart. The
    /// profile is the mean over every angle, so a flaw has to be radial to show, which
    /// an outline, a swelling, or a lost share of the light all are.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDiscFollowsTheLensAtEveryRadius() throws {
        for depth in [0.0, 0.2] {
            let probe = DiscProbe.make(depth: depth)
            let lo = probe.focus - probe.range
            let blur = probe.maxBlur * min(1, (lo - depth) / lo)
            let profile = try LinearLuminanceFrame(of: probe).radialProfile(center: (300, 300), maxRadius: 200)
            for r in stride(from: 20, through: 200, by: 4) {
                let expected = lensDiscCover(subject: probe.radius, kernel: blur, at: Double(r))
                #expect(abs(profile[r] - expected) < 0.015,
                        "depth \(depth), \(r) px out: \(profile[r]) against the lens's \(expected)")
            }
        }
    }

    /// A light a pixel across keeps its light and opens into an even disc at every
    /// tier. The gather's taps are spaced wider than such a light at any tier, so
    /// one pixel finds it and its neighbor misses it; it is taken out of the
    /// gather's input and drawn as a disc of its own.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLightOnePixelAcrossOpensIntoAnEvenDisc() throws {
        let blur = 30.0
        let sharp = try LinearLuminanceFrame(of: SmallLightProbe.make(maxBlur: 0, quality: .default))
        #expect(sharp.total > 0.9, "the probe drew no light to blur: \(sharp.total)")
        for quality in RenderQuality.allCases {
            let frame = try LinearLuminanceFrame(of: SmallLightProbe.make(maxBlur: blur, quality: quality))
            var total = 0.0, moment = 0.0, peak = 0.0
            var inside = [Double]()
            for y in 0 ..< frame.height {
                for x in 0 ..< frame.width {
                    let v = max(frame.at(x, y), 0)
                    let dx = Double(x) + 0.5 - 300.5, dy = Double(y) + 0.5 - 300.5
                    let r2 = dx * dx + dy * dy
                    total += v
                    moment += v * r2
                    peak = max(peak, v)
                    if r2 < (blur - 2) * (blur - 2) { inside.append(v) }
                }
            }
            let kept = total / sharp.total
            #expect(kept > 0.95 && kept < 1.05, "\(quality): kept \(kept) of its light")
            // A disc of radius r has a mean squared radius of r²/2.
            let r = total > 0 ? sqrt(2 * moment / total) : 0
            #expect(abs(r - blur) < 1, "\(quality): radius \(r) against a blur of \(blur)")
            let mean = inside.reduce(0, +) / Double(inside.count)
            let strays = inside.map { abs($0 - mean) }.max() ?? 0
            #expect(mean > 0 && strays / mean < 0.25,
                    "\(quality): the disc's interior strays \(mean > 0 ? strays / mean : .infinity) of its mean")
        }
    }

    /// A small light on a see-through layer carries its coverage into its disc with
    /// its light: over a clear canvas the frame holds one pixel's worth of each,
    /// and no pixel of the disc is lit with nothing covering it (a present pass
    /// that keeps the alpha drops light that has none).
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSmallLightOnAClearLayerKeepsItsCoverage() throws {
        let frame = try LinearLuminanceFrame(of: SmallLightProbe.make(maxBlur: 14, quality: .default, overClear: true))
        let light = frame.total, coverage = frame.alpha.reduce(0, +)
        #expect(light > 0.95 && light < 1.05, "the disc holds \(light) of the pixel's light")
        #expect(coverage > 0.95 && coverage < 1.05, "the disc holds \(coverage) of the pixel's coverage")
        let bare = zip(frame.lum, frame.alpha).filter { $0 > 1e-5 && $1 <= 0 }.count
        #expect(bare == 0, "\(bare) pixels are lit with no coverage")
        // And the coverage is the disc's: spread as wide as the blur, where a light
        // passed through sharp would hold all of it in one pixel.
        var moment = 0.0
        for y in 0 ..< frame.height {
            for x in 0 ..< frame.width {
                let dx = Double(x) + 0.5 - 300.5, dy = Double(y) + 0.5 - 300.5
                moment += frame.alpha[y * frame.width + x] * (dx * dx + dy * dy)
            }
        }
        let r = coverage > 0 ? sqrt(2 * moment / coverage) : 0
        #expect(abs(r - 14) < 1.5, "the coverage is spread \(r) px wide against a blur of 14")
    }

    /// Coverage is whole at one, however much light lands. A lamp of four pixels
    /// at the least blur a disc is drawn for, under a barrel that clips the opening
    /// to a sliver near the layer's corner, puts its light on fewer pixels than it
    /// came from: the light may pile up there, the coverage may not.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPinchedHighlightIsNeverCoveredMoreThanWhole() throws {
        let frame = try LinearLuminanceFrame(of: PinchedLightProbe())
        #expect(frame.total > 1, "the probe drew no disc, so this says nothing: \(frame.total)")
        let most = frame.alpha.max() ?? 0
        #expect(most <= 1.001, "a pixel of the disc is covered \(most) times over")
        #expect(most > 0.5, "the disc's coverage peaks at \(most), so the clip did not narrow it")
    }

    /// A disc's coverage joins what is under it the way a second coat joins a
    /// first: over a layer nine tenths covered, a disc that brings a fifth covers
    /// a fifth of the tenth still open, and the two never add up past whole.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDiscsCoverageJoinsWhatIsUnderIt() throws {
        let probe = PinchedLightProbe()
        probe.ground = 0.9
        let frame = try LinearLuminanceFrame(of: probe)
        let most = frame.alpha.max() ?? 0
        #expect(most > 0.91, "the disc added nothing to the layer's 0.9: \(most)")
        #expect(most <= 1.001, "the disc's coverage was added to the layer's, to \(most)")
    }

    /// `maxBlur` 0 is a pass-through, so the op is free to leave in a sketch.
    @Test(.enabled(if: Snapshot.hasMetal))
    func zeroBlurPassesThrough() throws {
        let blurred = try OllinApp.image(of: MidgroundProbe.make(depth: 0.55, maxBlur: 0), frame: 1)
        let run = redRun(of: blurred, y: 300, from: 140, to: 160)
        // The silhouette is where the sketch drew it, with no ramp either side.
        #expect(run.values.filter { $0 > 20 && $0 < 235 }.count <= 2)
    }

    /// A cap past the layer is the layer: no blur is wider than the picture it
    /// blurs, so a cap of twice the layer's side, and no cap at all, render what a
    /// cap of the side does. (The numbers no pass could size its tiles by are
    /// checked without a GPU, in `aBlurCapIsHeldToItsPass`.)
    @Test(.enabled(if: Snapshot.hasMetal))
    func aCapPastTheLayerIsTheLayer() throws {
        // These frames set the tiles as wide as the layer. Nothing is drawn through
        // tile fragments that would walk such a tile whole.
        let problem = try lensTileWalkProblem()
        try #require(problem == nil, "not drawn: \(problem ?? "")")
        func rows(_ maxBlur: Double) throws -> [[Int]] {
            let image = try OllinApp.image(of: MidgroundProbe.make(depth: 0.55, maxBlur: maxBlur), frame: 1)
            return [150, 300, 450].map { redRun(of: image, y: $0, from: 0, to: 599).values }
        }
        let whole = try rows(600)
        #expect(try rows(300) != whole, "the cap decided nothing in this scene, so it pins nothing")
        #expect(try rows(1200) == whole, "a cap of twice the layer's side is not the cap at its side")
        #expect(try rows(.infinity) == whole, "a cap of infinity is not the cap at the layer's side")
    }

    // MARK: Readback helpers

    /// One channel along one scanline, plus its minimum.
    private func channelRun(of image: CGImage, channel: Int, y: Int, from x0: Int, to x1: Int)
        -> (values: [Int], min: Int?) {
        let px = Pixels(image)
        var out: [Int] = []
        for x in x0 ... min(x1, px.width - 1) {
            out.append(Int(px.bytes[(y * px.width + x) * 4 + channel]))
        }
        return (out, out.min())
    }

    private func redRun(of image: CGImage, y: Int, from x0: Int, to x1: Int)
        -> (values: [Int], min: Int?) {
        channelRun(of: image, channel: 0, y: y, from: x0, to: x1)
    }

    /// The first x at or past which the red channel stays at least `level`.
    private func firstX(inImage image: CGImage, y: Int, from x0: Int, to x1: Int,
                        reaching level: Int) -> Int? {
        let run = redRun(of: image, y: y, from: x0, to: x1).values
        for (i, v) in run.enumerated() where v >= level {
            if run[i...].allSatisfy({ $0 >= level }) { return x0 + i }
        }
        return nil
    }
}

// MARK: Probe sketches

/// A uniformly white layer defocused by a depth map whose only feature is a *near* disc:
/// the near field spreads, but there is no second color anywhere for it to spread.
private final class NearSpreadProbe: Sketch {
    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        compose {
            layer { background(.white) }
                .defocused(by: aside {
                    background(Color(white: 0.5))          // the backdrop sits at focus
                    noStroke(); fill(Color(white: 0.0))    // a near disc
                    drawCircle(300, 300, 90)
                }, focus: 0.5, range: 0.05, maxBlur: 60)
        }
    }
}

/// A red square at `depth` over a far backdrop, with the depth map's square drawn 10px
/// proud of the color square so its anti-aliased rim sits away from the color edge
/// (that rim is its own, separate artifact and would muddy the reading here).
/// focus 0.30, range 0.20, maxBlur 48, so depth 0.30 is sharp and 0.55 blurs by 12px
/// while the backdrop blurs by the full 48.
private final class MidgroundProbe: Sketch {
    var depth = 0.55
    var maxBlur = 48.0

    /// `Sketch` requires `init()`, so the parameters are set on the instance.
    static func make(depth: Double, maxBlur: Double = 48) -> MidgroundProbe {
        let probe = MidgroundProbe()
        probe.depth = depth; probe.maxBlur = maxBlur
        return probe
    }

    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        compose {
            layer {
                background(Color(white: 0.02))
                noStroke(); fill(Color(hex: 0xFF3B30))
                drawRect(150, 150, 300, 300)
            }
            .defocused(by: aside {
                background(Color(white: 1.0))
                noStroke(); fill(Color(white: depth))
                drawRect(140, 140, 320, 320)
            }, focus: 0.30, range: 0.20, maxBlur: maxBlur)
        }
    }
}

/// A near, heavily defocused disc in front of a sharp background that sits just *behind*
/// the focal plane (0.55 against focus 0.5, range 0.05: still inside the sharp band, but
/// unambiguously on the far side of it, so the near/far sort has no tie to break).
private final class NearEdgeProbe: Sketch {
    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        compose {
            layer {
                background(.white)
                noStroke(); fill(Color(hex: 0x00A8E8))
                drawCircle(300, 300, 90)
            }
            .defocused(by: aside {
                background(Color(white: 0.55))
                noStroke(); fill(Color(white: 0.0))       // near
                drawCircle(300, 300, 90)
            }, focus: 0.5, range: 0.05, maxBlur: 60)
        }
    }
}

/// A white disc of radius 100 at `depth` in the map over black at the far end, focus
/// 0.5, range 0.05, maxBlur 48: at depth 0 the disc blurs by the full 48, at 0.2 by
/// 26.7, and the backdrop by 48 either way.
private final class DiscProbe: Sketch {
    var depth = 0.0
    let focus = 0.5, range = 0.05, maxBlur = 48.0, radius = 100.0

    static func make(depth: Double) -> DiscProbe {
        let probe = DiscProbe()
        probe.depth = depth
        return probe
    }

    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        compose {
            layer {
                background(.black)
                noStroke(); fill(.white)
                drawCircle(300, 300, radius)
            }
            .defocused(by: aside {
                background(.white)
                noStroke(); fill(Color(white: depth))
                drawCircle(300, 300, radius)
            }, focus: focus, range: range, maxBlur: maxBlur)
        }
    }
}

/// One white pixel on black, the whole layer at the map's far end, so the pixel
/// blurs by the whole of `maxBlur`. The pixel is a polygon on whole pixels, so it
/// carries no soft rim and all of its light is in the one pixel.
private final class SmallLightProbe: Sketch {
    var maxBlur = 30.0
    var quality = RenderQuality.default
    /// The pixel on a see-through layer over a clear canvas, in place of the layer
    /// filled with black.
    var overClear = false

    static func make(maxBlur: Double, quality: RenderQuality, overClear: Bool = false) -> SmallLightProbe {
        let probe = SmallLightProbe()
        probe.maxBlur = maxBlur; probe.quality = quality; probe.overClear = overClear
        return probe
    }

    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        if overClear { background(.clear) }
        compose {
            layer {
                if !overClear { background(.black) }
                noStroke(); fill(.white)
                drawPolygon([Vector2(300, 300), Vector2(301, 300), Vector2(301, 301), Vector2(300, 301)])
            }
            .defocused(by: aside { background(.white) }, focus: 0, range: 0.05,
                       maxBlur: maxBlur, quality: quality)
        }
    }
}

/// A lamp of four white pixels in the corner of a see-through layer over a clear
/// canvas, blurred by 3.5 pixels under the whole of the barrel's clip.
private final class PinchedLightProbe: Sketch {
    /// How covered the layer is around the lamp: nothing, or black at this alpha.
    var ground = 0.0
    override var canvasSize: CanvasSize { .square(200) }
    override func draw() {
        noLoop()
        background(.clear)
        compose {
            layer {
                if ground > 0 { background(Color(white: 0, alpha: ground)) }
                noStroke(); fill(.white)
                drawPolygon([Vector2(2, 2), Vector2(4, 2), Vector2(4, 4), Vector2(2, 4)])
            }
            .defocused(by: aside { background(.white) }, focus: 0, range: 0.05, maxBlur: 3.5, catsEye: 1)
        }
    }
}

/// A red disc on an otherwise *transparent* layer, defocused, composited over white:
/// the coverage has to blur with the color or the silhouette stays hard.
private final class TransparentEdgeProbe: Sketch {
    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        background(.white)
        compose {
            layer {                                        // no background: transparent
                noStroke(); fill(Color(hex: 0xFF3B30))
                drawCircle(300, 300, 100)
            }
            .defocused(by: aside {
                background(Color(white: 1.0))              // far, so the disc blurs
                noStroke(); fill(Color(white: 1.0))
                drawCircle(300, 300, 100)
            }, focus: 0.0, range: 0.05, maxBlur: 40)
        }
    }
}
