import Foundation
import Testing
@testable import Ollin

/// What a shader of the sketch's own is told about the layer it runs on, and
/// what it can hand back.
///
/// `info.pixel` is one canvas pixel in the shader's own `uv`, so a size written
/// in pixels is that size on a layer kept at any `scale`: the same statement
/// the built-in filters and patterns hold (`EffectInvariantTests`, *Sizes at
/// any layer scale*), read here for a generator, a filter, a combine, a
/// simulation kernel, and a paint. `info.resolution` stays the layer's size in
/// its own texels, and the control in each test is the same shader reading
/// that, which must draw a different picture or the test proves nothing.
///
/// `linearToExtendedSrgb` is the encode that runs past white and below black,
/// the inverse of `srgbToLinear` everywhere, so a shader that works in light
/// returns more than white without writing the curve itself.
///
/// Every reading is the frame in linear light (see `EffectInvariantTests`).
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct ShaderCanvasPixelTests {
    typealias Frame = EffectInvariantTests.Frame
    typealias Probe = EffectInvariantTests.Probe

    nonisolated static let scales: [Double] = [0.25, 0.5, 1.0, 2.0]

    /// Channel `c` summed over the frame, and where its weight sits, with a
    /// pixel's place taken at its center.
    static func weigh(_ f: Frame, _ c: Int) -> (sum: Double, x: Double, y: Double) {
        var sum = 0.0, mx = 0.0, my = 0.0
        for y in 0..<f.height { for x in 0..<f.width {
            let v = f.value(x, y, c)
            sum += v; mx += v * (Double(x) + 0.5); my += v * (Double(y) + 0.5)
        } }
        return (sum, mx / sum, my / sum)
    }

    /// A white disc 20 pixels in radius about (48.3, 47.8), its edge one texel
    /// soft, with the place of a pixel read as `place` says.
    static func disc(reading place: String) -> Shader {
        Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float2 p = \(place);
            float d = length(p - float2(48.3, 47.8)) - 20.0;
            float a = clamp(0.5 - d / max(fwidth(d), 1e-4), 0.0, 1.0);
            return float4(1.0, 1.0, 1.0, a);
        }
        """)
    }

    static func generated(_ shader: Shader, layerScale: Double) throws -> Frame {
        try EffectInvariantTests.render { s in
            s.background(.clear)
            s.drawImage(s.generate(shader, scale: layerScale).image, 0, 0, 96, 96)
        }
    }

    // MARK: A canvas pixel

    /// A generator that measures in canvas pixels draws the same disc on a
    /// layer kept at any scale: as large, in the same place, and nearer the
    /// full-size picture than the same shader reading texels.
    @Test(arguments: scales)
    func aGeneratorsSizesAreCanvasPixelsAtAnyLayerScale(layerScale: Double) throws {
        let full = try Self.generated(Self.disc(reading: "uv / info.pixel"), layerScale: 1)
        let got = try Self.generated(Self.disc(reading: "uv / info.pixel"), layerScale: layerScale)
        let texels = try Self.generated(Self.disc(reading: "uv * info.resolution"), layerScale: layerScale)
        let w = Self.weigh(got, 3)
        let radius = (w.sum / .pi).squareRoot()
        #expect(abs(radius - 20) < 0.3, "on a layer at \(layerScale) a disc of 20 canvas pixels has a radius of \(radius)")
        #expect(abs(w.x - 48.3) < 0.3 && abs(w.y - 47.8) < 0.3,
                "on a layer at \(layerScale) a disc placed at (48.3, 47.8) sits at (\(w.x), \(w.y))")
        if layerScale == 1 {
            // Where a texel is a canvas pixel the two readings are one picture.
            let worst = got.worst(against: texels)
            #expect(worst.by < 2e-3, "at a scale of 1 the two readings differ by \(worst.by) at (\(worst.x), \(worst.y))")
        } else {
            let off = got.mean(against: full), gap = texels.mean(against: full)
            #expect(gap > 0.02, "the same disc read in texels is only \(gap) from the full-size one, which proves nothing")
            #expect(off < 0.25 * gap, "on a layer at \(layerScale) the disc is \(off) from the full-size one; read in texels it is \(gap) from it")
        }
    }

    /// A filter that steps by canvas pixels moves the picture that far on a
    /// layer kept at any scale, and loses none of it.
    @Test(arguments: scales)
    func aFilterStepsByCanvasPixelsAtAnyLayerScale(layerScale: Double) throws {
        func moved(by step: String?) throws -> (sum: Double, x: Double, y: Double) {
            let shader = step.map { step in
                Shader("""
                float4 shade(float2 uv, ShaderInfo info) {
                    return sample(info, uv - float2(10.0, 6.0) * \(step));
                }
                """)
            }
            let frame = try EffectInvariantTests.render { s in
                s.background(.clear)
                let layer = layerScale == 1 ? s.makeRenderTarget() : s.makeRenderTarget(scale: layerScale)
                s.withTarget(layer) { s.noStroke(); s.fill(.white); s.drawCircle(40.3, 41.8, 12) }
                s.drawImage((shader.map { layer.filtered(.shader($0)) } ?? layer).image, 0, 0, 96, 96)
            }
            return Self.weigh(frame, 3)
        }
        let before = try moved(by: nil), after = try moved(by: "info.pixel")
        let dx = after.x - before.x, dy = after.y - before.y
        #expect(abs(dx - 10) < 0.2 && abs(dy - 6) < 0.2,
                "on a layer at \(layerScale) a step of (10, 6) canvas pixels moved the disc by (\(dx), \(dy))")
        #expect(abs(after.sum / before.sum - 1) < 0.02,
                "on a layer at \(layerScale) the moved disc holds \(after.sum) where it held \(before.sum)")
        if layerScale != 1 {
            let texels = try moved(by: "(1.0 / info.resolution)")
            #expect(abs((texels.x - before.x) - 10) > 2,
                    "the same step taken in texels moved the disc by \(texels.x - before.x), which proves nothing")
        }
    }

    /// A combine's canvas pixel is its base layer's, whatever scale the second
    /// layer is kept at: the second picture laid 14 pixels down lands 14 below
    /// where it lands laid nowhere.
    @Test(arguments: scales)
    func aCombineStepsByCanvasPixelsOfItsBaseLayer(layerScale: Double) throws {
        func second(laid down: Double, by step: String) throws -> (sum: Double, x: Double, y: Double) {
            let offset = Shader("""
            float4 shade(float2 uv, ShaderInfo info) {
                float4 a = sample(info, uv);
                float4 b = sampleAux(info, uv - float2(0.0, param(info, 0)) * \(step));
                return float4(b.a, 0.0, a.a, max(a.a, b.a));
            }
            """, params: [Float(down)])
            let frame = try EffectInvariantTests.render { s in
                s.background(.clear)
                let base = layerScale == 1 ? s.makeRenderTarget() : s.makeRenderTarget(scale: layerScale)
                let other = s.makeRenderTarget()
                for layer in [base, other] {
                    s.withTarget(layer) { s.noStroke(); s.fill(.white); s.drawCircle(48.3, 36.8, 12) }
                }
                s.drawImage(base.combined(with: other, .shader(offset)).image, 0, 0, 96, 96)
            }
            return Self.weigh(frame, 0)
        }
        let rest = try second(laid: 0, by: "info.pixel"), laid = try second(laid: 14, by: "info.pixel")
        #expect(abs((laid.y - rest.y) - 14) < 0.15 && abs(laid.x - rest.x) < 0.15,
                "on a base at \(layerScale) the second picture, laid 14 canvas pixels down, moved by (\(laid.x - rest.x), \(laid.y - rest.y))")
        if layerScale != 1 {
            let texels = try second(laid: 14, by: "(1.0 / info.resolution)")
            #expect(abs((texels.y - rest.y) - 14) > 2,
                    "the same step taken in texels moved the second picture by \(texels.y - rest.y), which proves nothing")
        }
    }

    /// The value itself: a canvas pixel times the layer's size in texels is
    /// how many texels the layer keeps to a canvas pixel, its `scale`.
    static func told(_ layerScale: Double) -> Shader {
        Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float2 k = info.pixel * info.resolution;
            float want = param(info, 0);
            float ok = (abs(k.x - want) < 1e-4 && abs(k.y - want) < 1e-4) ? 1.0 : 0.0;
            return float4(ok, ok, ok, 1.0);
        }
        """, params: [Float(layerScale)])
    }

    @Test(arguments: scales)
    func everyKindOfShaderIsToldTheSameCanvasPixel(layerScale: Double) throws {
        func center(_ f: Frame) -> SIMD4<Double> { f.at(f.width / 2, f.height / 2) }
        let generator = try EffectInvariantTests.render(wide: 144) { s in
            s.background(.clear)
            s.drawImage(s.generate(Self.told(layerScale), scale: layerScale).image, 0, 0, 144, 96)
        }
        #expect(center(generator).x > 0.99, "a generator on a layer at \(layerScale) is told another scale")
        let filter = try EffectInvariantTests.render(wide: 144) { s in
            s.background(.clear)
            let layer = s.makeRenderTarget(scale: layerScale)
            s.withTarget(layer) { s.background(.gray) }
            s.drawImage(layer.filtered(.shader(Self.told(layerScale))).image, 0, 0, 144, 96)
        }
        #expect(center(filter).x > 0.99, "a filter on a layer at \(layerScale) is told another scale")
        let combine = try EffectInvariantTests.render(wide: 144) { s in
            s.background(.clear)
            let layer = s.makeRenderTarget(scale: layerScale), other = s.makeRenderTarget()
            for each in [layer, other] { s.withTarget(each) { s.background(.gray) } }
            s.drawImage(layer.combined(with: other, .shader(Self.told(layerScale))).image, 0, 0, 144, 96)
        }
        #expect(center(combine).x > 0.99, "a combine on a base at \(layerScale) is told another scale")

        let probe = Probe()
        probe.wide = 144
        probe.holds = false
        probe.prepare = { $0.field = $0.makeSimField(.shader(Self.told(layerScale)), scale: layerScale) }
        probe.body = { s in
            s.background(.clear)
            if let field = s.field { s.drawImage(field.image, 0, 0, 144, 96) }
        }
        let kernel = try EffectInvariantTests.render(probe, frame: 2)
        #expect(center(kernel).x > 0.99, "a simulation kernel on a field at \(layerScale) is told another scale")
    }

    /// A whole-frame shader's layer is the frame, and a window's frame is as
    /// large as its drawable: it is told how many of those texels make a canvas
    /// pixel, in a window the canvas's size and in larger ones.
    @Test(arguments: [128, 192, 256])
    func aWholeFrameShaderIsToldTheWindowsCanvasPixel(drawable: Int) throws {
        let frame = try EffectInvariantTests.window(side: 128, drawable: drawable) { s in
            s.background(.black)
            s.postProcess(.shader(Self.told(Double(drawable) / 128)))
        }
        #expect(frame.value(64, 64, 0) > 0.99,
                "in a window \(drawable) pixels across showing a canvas of 128, a whole-frame shader is told another scale")
    }

    /// Under a paint, `uv` runs across the shape, so the pixel is a share of
    /// the surface the shape is drawn into: `info.position * info.pixel` is the
    /// place on that surface from 0 to 1, on the canvas, on a canvas drawn at
    /// twice the size for an export, and inside a layer kept at half.
    @Test(arguments: ["the canvas", "the canvas drawn twice as large", "a layer kept at half"])
    func aPaintFindsItsPlaceOnTheSurfaceThroughThePixel(surface: String) throws {
        let place = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            return float4(info.position * info.pixel, 0.0, 1.0);
        }
        """)
        let frame = try EffectInvariantTests.render(wide: 144, scale: surface == "the canvas drawn twice as large" ? 2 : 1) { s in
            s.background(.clear)
            if surface == "a layer kept at half" {
                let layer = s.makeRenderTarget(scale: 0.5)
                s.withTarget(layer) { s.noStroke(); s.fill(place); s.drawRect(0, 0, 144, 96) }
                s.drawImage(layer.image, 0, 0, 144, 96)
            } else {
                s.noStroke(); s.fill(place); s.drawRect(0, 0, 144, 96)
            }
        }
        var worst = 0.0
        for y in stride(from: 6, to: 90, by: 7) { for x in stride(from: 6, to: 138, by: 7) {
            let want = SIMD2(Color.srgbToLinear((Double(x) + 0.5) / 144), Color.srgbToLinear((Double(y) + 0.5) / 96))
            worst = max(worst, abs(frame.value(x, y, 0) - want.x), abs(frame.value(x, y, 1) - want.y))
        } }
        #expect(worst < 0.01, "on \(surface) a paint's place is off by \(worst)")
    }

    // MARK: Light past white

    /// A flat generator's color at the middle of the frame.
    static func flat(_ body: String) throws -> SIMD4<Double> {
        let shader = Shader("float4 shade(float2 uv, ShaderInfo info) {\n\(body)\n}")
        let frame = try EffectInvariantTests.render(side: 32) { s in
            s.background(.clear)
            s.drawImage(s.generate(shader).image, 0, 0)
        }
        return frame.at(16, 16)
    }

    /// A shader that returns light past white through the extended encode
    /// stores that light; through `linearToSrgb` it stores white.
    @Test func aShaderHandsBackLightPastWhite() throws {
        let kept = try Self.flat("    return float4(linearToExtendedSrgb(float3(4.0, 1.0, 0.25)), 1.0);")
        #expect(abs(kept.x - 4) < 0.01 && abs(kept.y - 1) < 0.002 && abs(kept.z - 0.25) < 0.001,
                "a returned light of (4, 1, 0.25) is stored as (\(kept.x), \(kept.y), \(kept.z))")
        let cut = try Self.flat("    return float4(linearToSrgb(float3(4.0, 1.0, 0.25)), 1.0);")
        #expect(abs(cut.x - 1) < 0.002 && abs(cut.z - 0.25) < 0.001,
                "the encode that stops at white stored (\(cut.x), \(cut.y), \(cut.z))")
    }

    /// The extended encode is the inverse of `srgbToLinear` from below black to
    /// past white, and is `linearToSrgb` between them.
    @Test func theExtendedEncodeIsTheInverseOfTheDecode() throws {
        let shader = Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float3 c = float3(mix(-2.0, 8.0, uv.x), mix(-0.01, 0.01, uv.x), uv.x);
            float3 back = srgbToLinear(linearToExtendedSrgb(c));
            bool inverse = all(abs(back - c) < 2e-5 * max(float3(1.0), abs(c)));
            bool same = abs(linearToExtendedSrgb(c).z - linearToSrgb(c).z) < 1e-6;
            bool white = linearToExtendedSrgb(float3(1.0)).x == 1.0;
            return float4(inverse ? 1.0 : 0.0, same ? 1.0 : 0.0, white ? 1.0 : 0.0, 1.0);
        }
        """)
        let frame = try EffectInvariantTests.render(side: 64) { s in
            s.background(.clear)
            s.drawImage(s.generate(shader).image, 0, 0)
        }
        var inverse = 1.0, same = 1.0, white = 1.0
        for x in 0..<64 {
            inverse = min(inverse, frame.value(x, 32, 0))
            same = min(same, frame.value(x, 32, 1))
            white = min(white, frame.value(x, 32, 2))
        }
        #expect(inverse > 0.99, "srgbToLinear(linearToExtendedSrgb(c)) is not c somewhere between -2 and 8")
        #expect(same > 0.99, "between 0 and 1 the extended encode is not linearToSrgb")
        #expect(white > 0.99, "the extended encode of 1 is not exactly 1")
    }

    /// A filter that works in light: the layer read as stored, doubled, and
    /// handed back through the extended encode, holds twice the light, past
    /// white included.
    @Test func aFilterInLinearLightKeepsWhatItMakes() throws {
        func doubled(through encode: String) throws -> SIMD4<Double> {
            let shader = Shader("""
            float4 shade(float2 uv, ShaderInfo info) {
                float4 s = sampleRaw(info, uv);
                return float4(\(encode)(s.rgb * 2.0), s.a);
            }
            """)
            let frame = try EffectInvariantTests.render(side: 32) { s in
                s.background(.clear)
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { s.background(Color(linear: 3.0, green: 1.6, blue: 0.2)) }
                s.drawImage(layer.filtered(.shader(shader)).image, 0, 0)
            }
            return frame.at(16, 16)
        }
        let kept = try doubled(through: "linearToExtendedSrgb")
        #expect(abs(kept.x - 6) < 0.02 && abs(kept.y - 3.2) < 0.01 && abs(kept.z - 0.4) < 0.002,
                "a light of (3, 1.6, 0.2) doubled is stored as (\(kept.x), \(kept.y), \(kept.z))")
        let cut = try doubled(through: "linearToSrgb")
        #expect(cut.x < 1.01 && cut.y < 1.01, "the encode that stops at white stored (\(cut.x), \(cut.y), \(cut.z))")
    }
}
