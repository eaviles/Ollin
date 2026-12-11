@testable import Ollin
import Testing
import CoreGraphics
import Foundation

/// Render checks that a gray handed to an effect means the number the sketch
/// wrote: `Color(white: 0.5)` is half. Three readers are measured here. A
/// dispersion's drive layer scales the split by its gray under its coverage, a
/// distance field over brightness or a channel cuts at the written value, and
/// `generate(map:)` fills a layer whose gray is the pattern's own value.
///
/// The split of a dispersion is measured as a distance. The scene is black on the
/// left and white on the right, the split is a flat shift along x, and the red
/// channel reads the scene that far to the right, so each row's summed red grows
/// by the shift in pixels. The sum is taken in light, where the sampler's blend of
/// the two sides is linear.
@Suite
@MainActor
struct GrayAsWrittenTests {

    /// sRGB byte to linear light.
    private static let toLinear: [Double] = (0 ..< 256).map { i in
        let c = Double(i) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// The mean summed red of the rows in `rows`, in pixels of white.
    private func redWidth(_ image: CGImage, rows: Range<Int>) -> Double {
        let data = pixels(of: image)
        var sum = 0.0
        for y in rows {
            for x in 0 ..< image.width {
                sum += Self.toLinear[Int(data[(y * image.width + x) * 4])]
            }
        }
        return sum / Double(rows.count)
    }

    /// How far the drive moved the red channel on the given rows, in pixels.
    private func shift(_ drive: DisperseProbe.Drive, rows: Range<Int> = 96 ..< 160) throws -> Double {
        let driven = try OllinApp.image(of: DisperseProbe.make(drive), frame: 0)
        let bare = try OllinApp.image(of: DisperseProbe.make(nil), frame: 0)
        return redWidth(driven, rows: rows) - redWidth(bare, rows: rows)
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aMidGrayDriveAsksForHalfTheSplit() throws {
        let full = try shift(.white)
        let half = try shift(.gray)
        // The probe asks for 0.05 of a 256-pixel layer.
        #expect(abs(full - 12.8) < 0.5, "a white drive splits by the whole amount, got \(full) px")
        #expect(abs(half / full - 0.5) < 0.04,
                "Color(white: 0.5) asks for half the amount, got \(half / full) of it")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aDrivesCoverageScalesTheSplit() throws {
        let full = try shift(.white)
        let halfCovered = try shift(.whiteAtHalfAlpha)
        #expect(abs(halfCovered / full - 0.5) < 0.04,
                "white at half coverage asks for half the amount, got \(halfCovered / full) of it")
        let untouched = try shift(.clear)
        #expect(abs(untouched) < 0.05, "a drive nothing was drawn into moves nothing, got \(untouched) px")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aSoftMarkOnAClearDriveEndsInARamp() throws {
        // White fading in down the layer, from clear at the top to opaque at the
        // bottom: the split follows the fade instead of jumping to the whole
        // amount at the first covered row.
        let full = try shift(.white)
        let upper = try shift(.fadingIn, rows: 56 ..< 72) / full
        let middle = try shift(.fadingIn, rows: 120 ..< 136) / full
        let lower = try shift(.fadingIn, rows: 184 ..< 200) / full
        #expect(upper < middle && middle < lower,
                "the split grows with the coverage: \(upper), \(middle), \(lower)")
        #expect(upper > 0.1 && upper < 0.4, "a quarter of the way in, got \(upper)")
        #expect(middle > 0.35 && middle < 0.65, "half way in, got \(middle)")
        #expect(lower > 0.6 && lower < 0.9, "three quarters of the way in, got \(lower)")
    }

    /// How many pixels of the middle row the field calls inside, over a layer whose
    /// column `x` is the gray written `x / 255`.
    private func insideCount(_ source: Filter.FieldSource) throws -> Int {
        let image = try OllinApp.image(of: RampField.make(source), frame: 0)
        let data = pixels(of: image)
        let y = image.height / 2
        return (0 ..< image.width).reduce(0) { $0 + (data[(y * image.width + $1) * 4] > 127 ? 1 : 0) }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aBrightnessFieldCutsAtTheGrayAsWritten() throws {
        // Columns 128 to 255 are written at 0.5 or above.
        for source in [Filter.FieldSource.luminance, .red, .green, .blue] {
            let inside = try insideCount(source)
            #expect(abs(inside - 128) <= 2,
                    "a threshold of 0.5 over \(source) falls at Color(white: 0.5): \(inside) columns inside")
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aGeneratorsMapHoldsItsValueAsAGray() throws {
        let plain = try OllinApp.image(of: NoiseLayer.make(.plain), frame: 0)
        let map = try OllinApp.image(of: NoiseLayer.make(.map), frame: 0)
        let a = pixels(of: plain), b = pixels(of: map)
        var worst = 0.0, lighter = 0, total = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            // The value the plain layer stores is the number the map is written as.
            let value = Self.toLinear[Int(a[i])]
            worst = max(worst, abs(Double(b[i]) / 255 - value))
            total += 1
            if a[i] > b[i] { lighter += 1 }
        }
        #expect(worst < 0.03, "the map's gray is the pattern's stored value, off by \(worst) at worst")
        #expect(Double(lighter) / Double(total) > 0.8,
                "the pattern as a picture is the lighter of the two almost everywhere")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aShaderGeneratorIsAMapAsItStands() throws {
        let plain = try OllinApp.image(of: NoiseLayer.make(.shader), frame: 0)
        let map = try OllinApp.image(of: NoiseLayer.make(.shaderMap), frame: 0)
        let a = pixels(of: plain), b = pixels(of: map)
        #expect(a == b, "a shader returns its colors as written, so its map is the same layer")
        #expect(abs(Int(a[0]) - 128) <= 1, "a shader's 0.5 is the gray written 0.5, got \(a[0])")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func theBareNoiseIsThePatternGeneratorsStillCloud() throws {
        // `generate(.noise(scale:))` with no label is the pattern generator: the
        // same layer the spelled-out type draws, and the same at any time. The
        // chain's noise, under `generate(visual:)`, moves.
        let bare = pixels(of: try OllinApp.image(of: NoiseLayer.make(.bare), frame: 0))
        let spelled = pixels(of: try OllinApp.image(of: NoiseLayer.make(.plain), frame: 0))
        #expect(bare == spelled)
        let later = pixels(of: try OllinApp.image(of: NoiseLayer.make(.bare), frame: 90))
        #expect(bare == later, "the pattern generator's noise holds still")
        let chain = pixels(of: try OllinApp.image(of: NoiseLayer.make(.chain), frame: 0))
        let chainLater = pixels(of: try OllinApp.image(of: NoiseLayer.make(.chain), frame: 90))
        #expect(chain != bare, "the chain's noise is a different field")
        #expect(chain != chainLater, "and it moves with time")
    }
}

/// A scene black on the left and white on the right, dispersed by a flat shift
/// along x under one of several drive layers.
private final class DisperseProbe: Sketch {
    enum Drive { case white, gray, whiteAtHalfAlpha, clear, fadingIn }
    var drive: Drive?

    static func make(_ drive: Drive?) -> DisperseProbe {
        let probe = DisperseProbe()
        probe.drive = drive
        return probe
    }

    override var canvasSize: CanvasSize { .square(256) }

    override func draw() {
        background(.black)
        let scene = makeRenderTarget()
        withTarget(scene) {
            background(.black)
            noStroke(); fill(.white)
            drawRect(128, 0, 128, 256)
        }
        guard let drive else { drawImage(scene.image, 0, 0); return }
        let aux = makeRenderTarget()
        withTarget(aux) {
            noStroke()
            switch drive {
            case .white: background(.white)
            case .gray: background(Color(white: 0.5))
            case .whiteAtHalfAlpha:
                fill(Color(white: 1, alpha: 0.5))
                drawRect(0, 0, 256, 256)
            case .clear: break
            case .fadingIn:
                fill(.linear(from: Vector2(0, 0), to: Vector2(0, 256),
                             Ramp([Color(white: 1, alpha: 0), .white])))
                drawRect(0, 0, 256, 256)
            }
        }
        drawImage(scene.combined(with: aux, .disperse(amount: 0.05, mode: .offset(angle: 0))).image, 0, 0)
    }
}

/// A layer whose column `x` is the gray written `x / 255`, measured over the given
/// source at a threshold of 0.5 and drawn white where the field is inside.
private final class RampField: Sketch {
    var source: Filter.FieldSource = .luminance

    static func make(_ source: Filter.FieldSource) -> RampField {
        let probe = RampField()
        probe.source = source
        return probe
    }

    override var canvasSize: CanvasSize { .square(256) }

    override func draw() {
        background(.black)
        let ramp = makeRenderTarget()
        withTarget(ramp) {
            noStroke()
            for x in 0 ..< 256 {
                fill(Color(white: Double(x) / 255))
                drawRect(Double(x), 0, 1, 256)
            }
        }
        let field = ramp.filtered(.distanceField(from: source, threshold: 0.5))
        drawImage(field.filtered(.fieldMap(Ramp([.white, .black]), from: 0, to: 0.001)).image, 0, 0)
    }
}

/// One generated layer, drawn as it is.
private final class NoiseLayer: Sketch {
    enum Form { case bare, plain, map, chain, shader, shaderMap }
    var form: Form = .bare

    static func make(_ form: Form) -> NoiseLayer {
        let probe = NoiseLayer()
        probe.form = form
        return probe
    }

    override var canvasSize: CanvasSize { .square(128) }

    private static let half = Shader("""
    float4 shade(float2 uv, ShaderInfo info) { return float4(0.5, 0.5, 0.5, 1.0); }
    """)

    override func draw() {
        background(.black)
        let layer: RenderTarget
        switch form {
        case .bare: layer = generate(.noise(scale: 3))
        case .plain: layer = generate(Generator.noise(scale: 3))
        case .map: layer = generate(map: .noise(scale: 3))
        case .chain: layer = generate(visual: .noise(scale: 3))
        case .shader: layer = generate(.shader(NoiseLayer.half))
        case .shaderMap: layer = generate(map: .shader(NoiseLayer.half))
        }
        drawImage(layer.image, 0, 0)
    }
}
