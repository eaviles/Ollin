import Foundation
import simd

/// One fullscreen fragment pass of the effect graph, as data: the fragment it
/// runs, the `float4` rows it binds at buffer 0, and what it reads at texture 0
/// onward. The renderer encodes one; the web recorder writes one down, so the
/// two never disagree about how a filter packs its numbers. A filter or combine
/// that takes more than one pass (a blur, a solve, a ladder, a lookup the page
/// cannot carry) has no single description and answers `nil`, so its
/// orchestration stays with the renderer.
struct EffectPass: Equatable {
    var fragment: String
    var inputs: [EffectInput]
    var params: [SIMD4<Float>]
}

/// What a pass binds at one texture index.
enum EffectInput: Equatable {
    /// The op's own layer: 0 is a filter's input or a combine's base, 1 a
    /// combine's aux. A filter may bind its input twice where a shader expects a
    /// second texture it will not read.
    case layer(Int)
    /// A lookup strip read beside the layer, one texel per sample, in linear
    /// float.
    case table([SIMD4<Float>])
}

/// The tap and step counts a quality tier resolves to. The renderer reads
/// `.default` as the device's automatic tier and an export reads it as
/// `.detail`; the tables themselves are the same either way.
enum EffectQuality {
    static func dispersionTaps(_ resolved: RenderQuality) -> Int {
        switch resolved {
        case .performance: return 7
        case .default:     return 15
        case .detail:      return 31
        }
    }

    static func antialiasSteps(_ resolved: RenderQuality) -> Int {
        switch resolved {
        case .performance: return 4
        case .default:     return 8
        case .detail:      return 12
        }
    }
}

/// How a layer's texels stand to the canvas's pixels: the one place a pass
/// turns a size a sketch wrote into what its fragment needs. A layer keeps
/// `scale` texels to a canvas pixel (`RenderTarget.scale`); the canvas itself,
/// and so every whole-frame filter, keeps one. At a scale of 1 every value
/// here is the number it was handed, so a full-size layer's passes are the
/// same bytes with or without it.
struct LayerMeasure {
    /// The layer's size in texels.
    var width: Int
    var height: Int
    /// Texels to a canvas pixel.
    var scale: Double

    init(width: Int, height: Int, scale: Double) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.scale = scale > 0 && scale.isFinite ? scale : 1
    }

    /// One canvas pixel in the layer's own 0 to 1 coordinates: the step a
    /// kernel takes, so its reach is a canvas pixel however finely the layer
    /// is kept. The third slot is how wide a texel is in canvas pixels, and
    /// never under one: the ramp a fragment that draws its own edges
    /// antialiases over, so a mark drawn on a coarse layer keeps an edge one
    /// texel soft where a canvas pixel would leave it stepped.
    var pixel: SIMD4<Float> {
        SIMD4(Float(scale) / Float(width), Float(scale) / Float(height), Float(max(1, 1 / scale)), 0)
    }

    /// The layer's size in canvas pixels, for a fragment that turns a
    /// coordinate into pixels itself and measures there.
    var canvas: (width: Double, height: Double) {
        (Double(width) / scale, Double(height) / scale)
    }

    /// The same size as whole pixels, for a table laid out over the canvas.
    var canvasWidth: Int { max(1, Int(canvas.width.rounded())) }
    var canvasHeight: Int { max(1, Int(canvas.height.rounded())) }

    /// A size in canvas pixels as the layer's texels, for a fragment that
    /// addresses texels (a blur's taps, a style's field, a dither's cells).
    func inTexels(_ pixels: Double) -> Double { pixels * scale }

    /// A blur's radius as the sigma it runs at, in texels. Past twice the layer's
    /// longer side a wider one is the same flat field, so it stops there.
    func sigma(_ pixels: Double) -> Double {
        min(max(0.1, inTexels(pixels)), 2 * Double(max(width, height)))
    }
}

extension Filter {
    /// The single fragment pass this filter is, at a layer of `width` by
    /// `height` texels that keeps `scale` texels to a canvas pixel, or `nil`
    /// for one that takes several. `resolve` turns a `.default` quality into
    /// the tier it means here.
    ///
    /// Everything a filter measures is in canvas pixels, so a layer's scale
    /// changes how finely the result is kept and never its sizes. Three
    /// values carry that into a pass, and each fragment takes the one that
    /// suits how it works: `pixel` is one canvas pixel in the layer's own
    /// coordinates, what a kernel steps by; `canvas` is the layer's size in
    /// canvas pixels, for a fragment that turns a coordinate into pixels
    /// itself; and `inTexels` turns a size into the layer's texels, for a
    /// fragment that addresses them. A filter that is about the layer's own
    /// texels (`antialias`, `grain`, `jpeg`) is handed none of the three, and
    /// neither is `relight`, which measures against the layer's whole width.
    func singlePass(width: Int, height: Int, scale: Double = 1,
                    resolve: (RenderQuality) -> RenderQuality) -> EffectPass? {
        let measure = LayerMeasure(width: width, height: height, scale: scale)
        let texel = SIMD4<Float>(1 / Float(width), 1 / Float(height), 0, 0)
        let pixel = measure.pixel
        let canvas = measure.canvas
        let inTexels = measure.inTexels
        let aspect = Float(width) / Float(max(1, height))
        let f = { (a: Double, b: Double, c: Double, d: Double) in
            SIMD4<Float>(Float(a), Float(b), Float(c), Float(d)) }
        func pass(_ fragment: String, _ params: [SIMD4<Float>],
                  inputs: [EffectInput] = [.layer(0)]) -> EffectPass {
            EffectPass(fragment: fragment, inputs: inputs, params: params)
        }

        switch kind {
        case let .colorGrade(brightness, contrast, saturation, hue):
            return pass("ollin_fx_color_grade", [f(brightness, contrast, saturation, hue)])
        case .invert(let amount):
            return pass("ollin_fx_invert", [f(amount, 0, 0, 0)])
        case .posterize(let levels):
            return pass("ollin_fx_posterize", [f(levels, 0, 0, 0)])
        case let .threshold(value, softness):
            return pass("ollin_fx_threshold", [f(value, softness, 0, 0)])
        case .sepia(let amount):
            return pass("ollin_fx_sepia", [f(amount, 0, 0, 0)])
        case .valueMap:
            return pass("ollin_fx_value_map", [f(0, 0, 0, 0)])
        case .colorVision(let vision):
            let (first, second, separator) = vision.transforms
            let rows = { (m: simd_double3x3) in
                (0..<3).map { r in f(m[0][r], m[1][r], m[2][r], 0) } }
            return pass("ollin_fx_color_vision",
                        rows(first) + rows(second) + [f(separator.x, separator.y, separator.z, 0)])
        case .channelMixer(let rows):
            return pass("ollin_fx_channel_mixer", rows)
        case let .duotone(dark, light, amount):
            return pass("ollin_fx_duotone", [f(amount, 0, 0, 0), dark, light])
        case let .gradientMap(lut, amount):
            return pass("ollin_fx_gradient_map", [f(amount, 0, 0, 0)],
                        inputs: [.layer(0), .table(lut)])
        case let .arrows(spacing, scale, color, width):
            return pass("ollin_fx_arrows", [pixel, f(spacing, scale, width, 0), color])
        case let .lut(table, amount):
            // The curves form is a strip, the same kind of table a gradient
            // map reads; a cube is a 3D texture the renderer keeps by contents.
            guard table.form == .curves else { return nil }
            return pass("ollin_fx_lut1d", [f(amount, 0, 0, 0), table.domainScale, table.domainOffset],
                        inputs: [.layer(0), .table(table.samples)])

        case let .antialias(amount, threshold, quality):
            // The floor under the relative test is half of it. A ratio alone finds
            // "edges" in near-black, where a step of a few thousandths is a large
            // fraction of nothing, so one parameter sets both and they stay in step.
            return pass("ollin_fx_antialias",
                        [SIMD4(texel.x, texel.y, Float(threshold), Float(threshold) * 0.5),
                         SIMD4(Float(amount), Float(EffectQuality.antialiasSteps(resolve(quality))), 0, 0)])
        case .edges(let intensity):
            return pass("ollin_fx_edges", [SIMD4(pixel.x, pixel.y, Float(intensity), 0)])
        case .sharpen(let amount):
            return pass("ollin_fx_sharpen", [SIMD4(pixel.x, pixel.y, Float(amount), 0)])
        case let .vignette(amount, radius, softness):
            return pass("ollin_fx_vignette", [SIMD4(Float(amount), Float(radius), Float(softness), aspect)])
        case let .chromaticAberration(amount, mode, spectral, quality):
            // Texture 1 is the per-pixel drive, unused here (the driven flag is 0), so the
            // input stands in for it and the binding stays valid.
            let taps = spectral ? Float(EffectQuality.dispersionTaps(resolve(quality))) : 3
            return pass("ollin_fx_chromatic",
                        [SIMD4(Float(amount), mode.rawIndex, mode.shapeA, mode.shapeB),
                         SIMD4(aspect, taps, 0, 0), SIMD4(pixel.x, pixel.y, 0, 0)],
                        inputs: [.layer(0), .layer(0)])
        case let .halftone(scale, angle):
            return pass("ollin_fx_halftone", [SIMD4(Float(scale), Float(angle), aspect, 0)])
        case let .dither(levels, pixelSize):
            return pass("ollin_fx_dither", [f(levels, inTexels(pixelSize), 0, 0)])
        case let .ditherDuo(dark, light, bias, pixelSize):
            return pass("ollin_fx_dither_duo", [f(bias, inTexels(pixelSize), 0, 0), dark, light])
        case let .grain(amount, seed):
            // The seed reaches the shader as a place in the noise, a few thousand
            // pixels off at most, so the hash keeps the position's fraction
            // whatever the seed was (`Filter.grainPlace`).
            let place = Filter.grainPlace(of: seed)
            return pass("ollin_fx_grain", [f(amount, place.x, place.y, 0)])
        case let .filmGrain(amount, size, seed):
            // The seed reaches the shader as a small integer picked from its
            // bits, so a fractional seed is its own pattern, a frame count past
            // a few hours is not a float's rounding of one, and the page plays
            // the same value the Mac drew.
            return pass("ollin_fx_film_grain",
                        [f(amount, inTexels(size), Double(Filter.grainPattern(of: seed)), 0)])
        case let .pixelate(size, channel, tint):
            let cols = max(1, (canvas.width / size).rounded())
            return pass("ollin_fx_pixelate",
                        [SIMD4(Float(cols), aspect, channel.rawIndex, tint == nil ? 0 : 1),
                         tint ?? SIMD4<Float>(repeating: 0)])
        case let .lineScreen(scale, softness, angle, foreground, background):
            return pass("ollin_fx_linescreen",
                        [SIMD4(Float(scale), Float(softness), Float(angle), aspect), foreground, background])

        // Color & tone (continued)
        case let .solarize(value, softness):
            return pass("ollin_fx_solarize", [f(value, softness, 0, 0)])
        case let .temperature(amount, tint):
            return pass("ollin_fx_temperature", [f(amount, tint, 0, 0)])
        case .vibrance(let amount):
            return pass("ollin_fx_vibrance", [f(amount, 0, 0, 0)])
        case .exposure(let gain):
            return pass("ollin_fx_exposure", [f(gain, 0, 0, 0)])
        case let .develop(exposure, ground):
            return pass("ollin_fx_develop", [f(exposure, 0, 0, 0), ground])
        case let .levels(blackPoint, whitePoint, gamma):
            return pass("ollin_fx_levels", [f(blackPoint, whitePoint, gamma, 0)])
        case let .colorama(cycles, shift):
            return pass("ollin_fx_colorama", [f(cycles, shift, 0, 0)])
        case let .lumaKey(low, high, invert):
            return pass("ollin_fx_lumakey", [f(low, high, invert ? 1 : 0, 0)])

        // Blur
        case let .bilateral(radius, sigma):
            return pass("ollin_fx_bilateral", [SIMD4(pixel.x, pixel.y, Float(radius), Float(sigma))])

        // Stylize & optical (continued)
        case let .emboss(amount, angle):
            return pass("ollin_fx_emboss", [SIMD4(pixel.x, pixel.y, Float(amount), Float(angle))])
        case .oilPaint(let radius):
            return pass("ollin_fx_oilpaint", [SIMD4(pixel.x, pixel.y, Float(radius), 0)])
        case let .crosshatch(scale, foreground, background):
            return pass("ollin_fx_crosshatch",
                        [SIMD4(Float(scale), aspect, 0, 0), foreground, background])
        case let .toon(levels, edges):
            return pass("ollin_fx_toon", [SIMD4(Float(levels), Float(edges), pixel.x, pixel.y)])
        case .median:
            return pass("ollin_fx_median", [SIMD4(pixel.x, pixel.y, 0, 0)])
        case let .contour(levels, intensity):
            return pass("ollin_fx_contour", [f(levels, intensity, 0, 0)])
        case .cmykHalftone(let scale):
            return pass("ollin_fx_cmyk_halftone", [SIMD4(Float(scale), aspect, 0, 0)])
        case .normalMap(let strength):
            return pass("ollin_fx_normal_map", [SIMD4(pixel.x, pixel.y, Float(strength), 0)])
        case let .relight(finish, angle, elevation, height, intensity, color):
            return pass("ollin_fx_relight",
                        // Relight keeps the layer's own texel: its fragment divides
                        // the slope by the layer's width and widens its stencil with
                        // the texel count, so the relief never followed the layer's
                        // scale, and its taps must not fall under a texel.
                        [SIMD4(texel.x, texel.y, Float(height), finish.rawIndex),
                         SIMD4(Float(angle), Float(elevation), Float(intensity),
                               color == nil ? 0 : 1),
                         color ?? SIMD4<Float>(repeating: 0)])
        case let .iridescence(amount, scale, bands, shift):
            return pass("ollin_fx_iridescence",
                        [f(amount, scale, bands, shift), SIMD4(aspect, 0, 0, 0)])
        case let .glitter(density, amount, size, saturation, phase):
            return pass("ollin_fx_glitter",
                        [SIMD4(Float(density), Float(amount), Float(phase), aspect),
                         f(saturation, size, 0, 0)])
        case let .thinFilm(amount, thickness, variation, ior, scale, shift, quality):
            return pass("ollin_fx_thin_film",
                        [f(amount, thickness, variation, ior),
                         SIMD4(Float(scale), Float(shift), aspect, 0)]
                        + SpectralTaps.block(EffectQuality.dispersionTaps(resolve(quality))))
        case let .diffraction(amount, angle, orders, falloff, quality):
            return pass("ollin_fx_diffraction",
                        [f(amount, angle, orders, falloff),
                         SIMD4(aspect, 0, 0, 0)]
                        + SpectralTaps.block(EffectQuality.dispersionTaps(resolve(quality))))

        // Retro / optical
        case let .scanlines(count, intensity):
            return pass("ollin_fx_scanlines", [f(count, intensity, 0, 0)])
        case let .glitch(amount, seed):
            return pass("ollin_fx_glitch", [f(amount, ShaderSeed.folded(seed), 0, 0)])
        case let .crt(curvature, scanline, aberration):
            return pass("ollin_fx_crt", [f(curvature, scanline, aberration, 0)])

        // Distortion
        case let .kaleidoscope(segments, angle):
            return pass("ollin_fx_kaleidoscope", [SIMD4(Float(segments), Float(angle), aspect, 0)])
        case let .swirl(angle, radius, center):
            return pass("ollin_fx_swirl",
                        [SIMD4(Float(angle), Float(radius), aspect, 0),
                         SIMD4(Float(center.x), Float(center.y), 0, 0)])
        case let .droste(inner, twist, zoom, center, rotation):
            return pass("ollin_fx_droste",
                        [SIMD4(Float(inner), Float(twist), aspect, Float(zoom)),
                         SIMD4(Float(center.x), Float(center.y), Float(rotation), 0)])
        case let .bulge(amount, radius, center):
            return pass("ollin_fx_bulge",
                        [SIMD4(Float(amount), Float(radius), aspect, 0),
                         SIMD4(Float(center.x), Float(center.y), 0, 0)])
        case let .wave(amplitude, frequency, phase, vertical):
            // The amplitude is a fraction of the layer's height whichever way
            // the wave runs: a row moves sideways, in the layer's widths.
            let shift = vertical ? Float(amplitude) : Float(amplitude) / aspect
            return pass("ollin_fx_wave",
                        [SIMD4(shift, Float(frequency), Float(phase), vertical ? 1 : 0)])
        case let .ripple(amplitude, frequency, phase, center):
            return pass("ollin_fx_ripple",
                        [SIMD4(Float(amplitude), Float(frequency), Float(phase), aspect),
                         SIMD4(Float(center.x), Float(center.y), 0, 0)])
        case let .mirror(vertical, flip):
            return pass("ollin_fx_mirror", [SIMD4(vertical ? 1 : 0, flip ? 1 : 0, 0, 0)])
        case .polar(let amount):
            return pass("ollin_fx_polar", [SIMD4(Float(amount), aspect, 0, 0)])
        case let .tile(count, mirror):
            return pass("ollin_fx_tile", [SIMD4(Float(count), mirror ? 1 : 0, 0, 0)])
        case let .perturb(amount, scale, phase):
            return pass("ollin_fx_perturb",
                        [SIMD4(Float(amount), Float(scale), Float(phase), aspect)])
        case let .lensDistortion(amount, quartic, center, fillsFrame):
            // Distances are measured in a space where the layer is `aspect` wide
            // and 1 tall, so the distortion stays round, and as a fraction of
            // the distance from the center to the farthest corner, so `amount`
            // reads as that corner's displacement whatever the layer's shape.
            let stretched = { (p: Vector2) in Vector2((p.x - center.x) * Double(aspect), p.y - center.y) }
            let corners = [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)]
            let far = max(corners.map { stretched($0).length }.max() ?? 1, 1e-6)
            let near = max(0, min(center.x * Double(aspect), (1 - center.x) * Double(aspect),
                                  center.y, 1 - center.y)) / far
            // The frame stays full when every point of the output's edge reads
            // at or inside the layer's edge: the read lies on the ray from the
            // center at `factor` times the way out, so the scale is one over
            // the largest factor anywhere on the boundary. The factor is a
            // quadratic in the squared distance, whose range over the boundary
            // is `near²…1`, so the largest is at an end of that range or at the
            // quadratic's own top when it has one inside the range.
            var scale = 1.0
            if fillsFrame {
                let g = { (t: Double) in 1 + amount * t + quartic * t * t }
                var candidates = [near * near, 1]
                if quartic < 0 {
                    let top = -amount / (2 * quartic)
                    if top > near * near && top < 1 { candidates.append(top) }
                }
                if let largest = candidates.map(g).max(), largest > 1e-6 { scale = 1 / largest }
            }
            return pass("ollin_fx_lens_distortion",
                        [SIMD4(Float(amount), Float(quartic), aspect, Float(scale)),
                         SIMD4(Float(center.x), Float(center.y), Float(far), 0)])
        case let .cornerPin(topLeft, topRight, bottomRight, bottomLeft):
            // The fragment starts from where it is on the output and asks which
            // point of the layer belongs there, so it carries the map read
            // backwards; a pin with no area has no such map and arrives as
            // zeros, which the fragment reads as nothing to draw.
            let m = Homography(unitSquareTo: topLeft, topRight, bottomRight, bottomLeft)?
                .shaderInverse ?? simd_float3x3(0)
            return pass("ollin_fx_corner_pin",
                        [SIMD4(m.columns.0, 0), SIMD4(m.columns.1, 0), SIMD4(m.columns.2, 0)])

        // Design filters that read the layer alone.
        case let .flutedGlass(flutes, shape, profile, distortion, shift, stretch,
                              blur, edges, highlights, shadows, margins, angle):
            return pass("ollin_fx_fluted_glass",
                        [SIMD4(Float(flutes), aspect, shape.rawIndex, profile.rawIndex),
                         SIMD4(Float(distortion), Float(shift), Float(stretch), Float(blur)),
                         SIMD4(Float(edges), Float(highlights), Float(shadows), Float(angle)),
                         SIMD4(Float(margins.left / canvas.width),
                               Float(margins.right / canvas.width),
                               Float(margins.top / canvas.height),
                               Float(margins.bottom / canvas.height)),
                         SIMD4<Float>(1, 1, 1, 1), SIMD4<Float>(0, 0, 0, 1),
                         SIMD4(Float(canvas.height), 0, 0, 0)])
        case let .water(scale, waves, refraction, layering, edges, highlights, highlight, phase):
            return pass("ollin_fx_water",
                        [SIMD4(Float(scale), Float(waves), Float(refraction), Float(edges)),
                         SIMD4(Float(highlights), Float(phase), aspect, Float(layering)), highlight])
        case let .paperTexture(paper, shading, contrast, roughness, fiber, crumples,
                               folds, drops, seed):
            return pass("ollin_fx_paper_texture",
                        [SIMD4(Float(contrast), Float(roughness), Float(fiber), Float(crumples)),
                         SIMD4(Float(folds), Float(drops), Float(ShaderSeed.folded(seed)), aspect),
                         paper, shading])
        case let .melt(colors, scale, warp, liquify, blend, phase):
            return pass("ollin_fx_melt",
                        [SIMD4(Float(scale), Float(liquify), Float(blend), aspect),
                         SIMD4(Float(warp), Float(phase), 0, 0)] + colors)
        case let .fieldMap(lut, from, to, repeating):
            return pass("ollin_fx_field_map", [f(from, to, repeating ? 1 : 0, 0)],
                        inputs: [.layer(0), .table(lut)])
        case let .holographicFoil(facets, spacing, crinkle, seed, bands, bandWidth, bandAngle,
                                  bandShift, lightAngle, lightElevation, relief, creases,
                                  glints, amount, phase):
            // The sheet travels as a lookup strip in canvas pixels (FoilTable):
            // the one handed in, packed, or the default crumple over this layer.
            let strip = facets.map(FoilTable.pack)
                ?? FoilTable.defaultStrip(width: measure.canvasWidth, height: measure.canvasHeight,
                                          spacing: spacing, crinkle: crinkle, seed: seed)
            let spectrum = FoilTable.bandStrip(bands)
            return pass("ollin_fx_holographic_foil",
                        [f(bandWidth, bandAngle, bandShift, phase),
                         f(lightAngle, lightElevation, relief, creases),
                         f(glints, amount, Double(spectrum.count), canvas.width),
                         f(canvas.height, Double(max(bands.stops.count, 1)), 0, 0)],
                        inputs: [.layer(0), .table(strip), .table(spectrum)])
        case let .bubbleWrap(radius, gap, magnification, lightAngle, highlight, amount):
            return pass("ollin_fx_bubble_wrap",
                        [f(radius, gap, magnification, lightAngle),
                         f(highlight, amount, canvas.width, canvas.height)])
        case let .anaglyph(separation, amount):
            // One parallax for every pixel: the depth flag is 0, so the second
            // texture is never read and the input stands in for it.
            return pass("ollin_fx_anaglyph",
                        [f(separation, 0, 0.5, amount), f(canvas.width, canvas.height, 0, 0)],
                        inputs: [.layer(0), .layer(0)])
        case let .mirage(horizon, faults, amount, phase):
            return pass("ollin_fx_mirage",
                        [f(horizon, faults, amount, phase), f(canvas.width, canvas.height, 0, 0)])
        case let .schlieren(angle, amount):
            return pass("ollin_fx_schlieren", [SIMD4(pixel.x, pixel.y, Float(angle), Float(amount))])
        case let .vhs(smear, jitter, damage, amount, phase):
            return pass("ollin_fx_vhs",
                        [f(smear, jitter, damage, amount), f(phase, canvas.width, canvas.height, 0)])
        case let .lightLeak(anchor, spread, streaks, colors, flicker, intensity, phase, seed):
            return pass("ollin_fx_light_leak",
                        [f(anchor.x, anchor.y, spread, intensity),
                         f(streaks, flicker, phase, ShaderSeed.folded(seed)),
                         f(Double(aspect), Double(width), Double(height), 0)] + colors)
        case let .pagePeel(corner, amount, radius, shading, sheen, shadow, back):
            return pass("ollin_fx_page_peel",
                        [f(corner.x, corner.y, amount, radius),
                         f(shading, sheen, shadow, Double(width)),
                         f(Double(height), 0, 0, 0), back])
        case let .wipe(order, progress, feather):
            return pass("ollin_fx_wipe",
                        order.rows(aspect: aspect) + [f(progress, feather, 0, 0)],
                        inputs: [.layer(0), .table(order.permutation)])
        case let .repeated(layout, count, scale, rotation, opacity, hueShift, jitter, seed):
            let strip = Filter.copyStrip(layout: layout, count: count, scale: scale,
                                         rotation: rotation, opacity: opacity, hueShift: hueShift,
                                         jitter: jitter, seed: seed, aspect: Double(aspect))
            return pass("ollin_fx_repeated", [f(Double(count), Double(aspect), 0, 0)],
                        inputs: [.layer(0), .table(strip)])
        case let .chrome(horizon, warp, waves, sky, floor, core, coreWidth, breakWidth,
                         wire, amount, phase):
            // The two ramps travel as 256-texel strips, read with a lerp between
            // texels so a web page needs no float filtering.
            return pass("ollin_fx_chrome",
                        [f(horizon, warp, waves, phase),
                         f(coreWidth, breakWidth, amount, canvas.width),
                         f(canvas.height, 0, 0, 0),
                         core, wire],
                        inputs: [.layer(0), .table(FoilTable.bandStrip(sky)),
                                 .table(FoilTable.bandStrip(floor))])

        // Every pass that is more than one fragment, or reads what a page cannot
        // hold, stays with the renderer.
        case .shader, .gaussianBlur, .bloom, .halation, .softProof, .fourier, .inverseFourier, .spectrum,
             .liquidMetal, .heatmap, .gemSmoke, .diffuse, .distanceField, .boxBlur,
             .adaptiveThreshold, .xdog, .brushwork, .shock, .hatching,
             .outline, .shadow, .glow, .edgeGlow, .bevel, .jpeg, .tiltShift, .progressiveBlur,
             .slitScan, .motionBlur, .radialBlur:
            return nil
        }
    }

    /// The two fragment passes this filter is, at a layer of `width` by
    /// `height` texels that keeps `scale` texels to a canvas pixel, or `nil`
    /// for any other. The first reads the layer and writes a scratch texture
    /// of the pair's scratch size; the second writes the result, reading the
    /// layer as `.layer(0)` and the scratch as `.layer(1)`. The renderer and
    /// the web recorder both run it from this one description. The variable
    /// blur walks the layer's own texels, so its radius arrives in them; the
    /// block transform is about the layer's texels and takes no scale; and the
    /// motion blur's length is a fraction of the layer, which no scale changes.
    func pairPass(width: Int, height: Int, scale: Double = 1) -> EffectPair? {
        let inTexels = LayerMeasure(width: width, height: height, scale: scale).inTexels
        let f = { (a: Double, b: Double, c: Double, d: Double) in
            SIMD4<Float>(Float(a), Float(b), Float(c), Float(d)) }
        switch kind {
        case let .jpeg(quality, subsamplesChroma):
            let whole = subsamplesChroma ? 16 : 8
            let pw = (width + whole - 1) / whole * whole, ph = (height + whole - 1) / whole * whole
            let size = f(Double(width), Double(height), Double(pw), Double(ph))
            let tables = Filter.jpegTables(quality: quality)
            func rows(_ table: [Double]) -> [SIMD4<Float>] {
                stride(from: 0, to: 64, by: 4).map { f(table[$0], table[$0 + 1], table[$0 + 2], table[$0 + 3]) }
            }
            let flag = f(subsamplesChroma ? 1 : 0, 0, 0, 0)
            return EffectPair(first: EffectPass(fragment: "ollin_fx_jpeg_forward", inputs: [.layer(0)],
                                                params: [size] + rows(tables.luma) + rows(tables.chroma) + [flag]),
                              second: EffectPass(fragment: "ollin_fx_jpeg_inverse",
                                                 inputs: [.layer(0), .layer(1)], params: [size, flag]),
                              scratchWidth: pw, scratchHeight: ph)
        case let .tiltShift(focus, angle, band, falloff, radius):
            return Self.varblur(head: f(0, inTexels(radius), Double(width), Double(height)),
                                shape: f(focus, angle, band, falloff), width: width, height: height)
        case let .progressiveBlur(angle, start, end, radius):
            return Self.varblur(head: f(1, inTexels(radius), Double(width), Double(height)),
                                shape: f(angle, start, end, 0), width: width, height: height)
        case let .motionBlur(angle, distance):
            // The smear in two rows of taps: a short row of close ones into the
            // scratch, then a row one short row apart over it. `distance` is a
            // fraction of the layer's height, so the length in texels is the
            // same whatever the layer's shape or scale.
            let taps = Filter.motionBlurTaps(length: distance * Double(height))
            return EffectPair(first: Filter.motionBlurRow(angle: angle, step: taps.fineStep, count: taps.fine,
                                                          width: width, height: height, input: .layer(0)),
                              second: Filter.motionBlurRow(angle: angle, step: taps.coarseStep, count: taps.coarse,
                                                           width: width, height: height, input: .layer(1)),
                              scratchWidth: width, scratchHeight: height)
        case .radialBlur(let amount):
            return Filter.radialBlurPair(amount: amount, width: width, height: height)
        default:
            return nil
        }
    }

    /// A radial blur as two rows of taps. The streak at a pixel runs toward the
    /// middle for `amount` of the pixel's own distance from it, so the longest
    /// one is at the layer's corner, and the taps are laid a texel apart or
    /// closer there. Sizes multiply, so the taps are even steps of the size's
    /// logarithm: a short row of close ones into the scratch, then a row one
    /// short row apart over it. An `amount` of 1 would reach the middle itself,
    /// which is infinitely many sizes away, so the reach stops a texel short.
    static func radialBlurPair(amount: Double, width: Int, height: Int) -> EffectPair {
        let far = 0.5 * (Double(width) * Double(width) + Double(height) * Double(height)).squareRoot()
        let amount = amount.isFinite ? min(max(0, amount), 1) : 0
        let smallest = max(1 - amount, 1 / max(far, 1))
        let taps = Filter.motionBlurTaps(length: -log(smallest) * far)
        func row(step: Double, count: Int, input: EffectInput) -> EffectPass {
            EffectPass(fragment: "ollin_fx_radial_blur", inputs: [input],
                       params: [SIMD4(Float(step / max(far, 1)), Float(count), 0, 0)])
        }
        return EffectPair(first: row(step: taps.fineStep, count: taps.fine, input: .layer(0)),
                          second: row(step: taps.coarseStep, count: taps.coarse, input: .layer(1)),
                          scratchWidth: width, scratchHeight: height)
    }

    /// One row of a motion blur's taps: `count` of them, `step` texels apart
    /// along `angle`, read from `input`. The step is turned into the layer's own
    /// coordinates one axis at a time, so a texel along the angle is a texel on
    /// a layer of any shape.
    static func motionBlurRow(angle: Double, step: Double, count: Int,
                              width: Int, height: Int, input: EffectInput) -> EffectPass {
        EffectPass(fragment: "ollin_fx_motion_blur", inputs: [input],
                   params: [SIMD4(Float(cos(angle) * step / Double(max(1, width))),
                                  Float(sin(angle) * step / Double(max(1, height))),
                                  Float(count), 0)])
    }

    /// The variable blur as its two passes: along the way the blur grows, then
    /// along the lines it is constant on, square to that. In this order every row
    /// the second pass gathers was blurred by the width it uses itself, so where
    /// the blur is full it is the plain Gaussian from the first full row.
    private static func varblur(head: SIMD4<Float>, shape: SIMD4<Float>,
                                width: Int, height: Int) -> EffectPair {
        EffectPair(first: EffectPass(fragment: "ollin_fx_varblur", inputs: [.layer(0)],
                                     params: [head, shape, SIMD4(0, 0, 0, 0)]),
                   second: EffectPass(fragment: "ollin_fx_varblur", inputs: [.layer(1)],
                                      params: [head, shape, SIMD4(1, 0, 0, 0)]),
                   scratchWidth: width, scratchHeight: height)
    }
}

/// A filter that is two fragment passes through one scratch texture: the
/// first over the layer into the scratch, the second into the result, where
/// `.layer(0)` is the filter's input and `.layer(1)` the scratch.
struct EffectPair: Equatable {
    var first: EffectPass
    var second: EffectPass
    var scratchWidth: Int
    var scratchHeight: Int
}

/// A distance field measured out of a layer, as data: the value cut (the
/// threshold and which channel it reads), and how far the measurement carries.
/// The renderer runs it as a seed pass, a flood per rung of the ladder, and a
/// resolve; the page runs the same three fragments through the same ladder.
struct MeasuredField: Equatable {
    var source: Filter.FieldSource
    var threshold: Double
    /// The farthest distance measured, in the layer's texels: the caller's
    /// cap, or the layer's diagonal when it set none.
    var reach: Double
    /// How many texels the layer keeps to a canvas pixel. The ladder works
    /// in texels and the resolve divides by this, so the field a sketch
    /// reads is in canvas pixels whatever the layer's scale.
    var scale: Double

    /// A field over a layer of `width` by `height` texels. `maxDistance` is
    /// in canvas pixels, as the distances the field reports are; a layer
    /// style, which works in texels throughout, leaves `scale` at 1.
    init(source: Filter.FieldSource, threshold: Double, maxDistance: Double?, width: Int, height: Int,
         scale: Double = 1) {
        let diagonal = (Double(width) * Double(width) + Double(height) * Double(height)).squareRoot()
        let texels = LayerMeasure(width: width, height: height, scale: scale)
        self.source = source
        self.threshold = threshold
        self.scale = texels.scale
        self.reach = maxDistance.map { min(texels.inTexels($0), diagonal) } ?? diagonal
    }

    /// The row the seed and resolve passes bind: the cut, the reach in texels,
    /// and the canvas pixels one texel is.
    var row: SIMD4<Float> { SIMD4(Float(threshold), source.rawIndex, Float(reach), Float(1 / scale)) }

    /// The flood's step sizes: one step-1 pass, then the smallest power of two
    /// whose ladder reaches `reach` (a rung of `k` followed by every halving of it
    /// carries a seed `2k - 1` texels), halving down to 1.
    var steps: [Int] {
        var rung = 1
        while Double(2 * rung - 1) < reach { rung *= 2 }
        var steps = [1]
        while rung >= 1 { steps.append(rung); rung /= 2 }
        return steps
    }
}

/// A layer style as data: what it prepares from the layer, and the one pass
/// that composites the style over the layer, reading the layer at texture 0 and
/// the prepared texture at texture 1.
struct StyledPass: Equatable {
    enum Preparation: Equatable {
        /// The distance field of the layer's alpha.
        case field(MeasuredField)
        /// The layer moved by so many texels and then blurred by a Gaussian of this
        /// sigma, in texels. Blurred where it lands, what spreads past an edge of the
        /// layer is kept when the move brings it back in. The prepared texture may
        /// have room past the layer on the side it moves toward.
        case blur(sigma: Double, movedBy: Vector2)
    }
    var preparation: Preparation
    var pass: EffectPass
}

extension Filter {
    /// The preparation and composite this filter is when it is a layer style, at
    /// a layer of `width` by `height` texels that keeps `scale` texels to a
    /// canvas pixel, or `nil` for every other filter. A style composites texel
    /// by texel against a field measured in texels, which is what keeps its
    /// edges one texel soft, so its widths, radius, and offset arrive in
    /// texels.
    func styledPass(width: Int, height: Int, scale: Double = 1) -> StyledPass? {
        let inTexels = LayerMeasure(width: width, height: height, scale: scale).inTexels
        // The field is measured only as far as the style reads it, plus room for
        // the antialiasing ramp, which keeps a thin outline's ladder short.
        func field(reaching distance: Double) -> StyledPass.Preparation {
            .field(MeasuredField(source: .alpha, threshold: 0.5, maxDistance: max(1, distance + 2),
                                 width: width, height: height))
        }
        func pass(_ fragment: String, _ params: [SIMD4<Float>]) -> EffectPass {
            EffectPass(fragment: fragment, inputs: [.layer(0), .layer(1)], params: params)
        }
        switch kind {
        case let .outline(canvasWidth, color, align):
            let width = inTexels(canvasWidth)
            let code: Float = align == .center ? 0 : (align == .inside ? 1 : 2)
            return StyledPass(preparation: field(reaching: align == .center ? width / 2 : width),
                              pass: pass("ollin_fx_outline", [SIMD4(Float(width), code, 0, 0), color]))
        case let .glow(canvasRadius, color, inside):
            let radius = inTexels(canvasRadius)
            return StyledPass(preparation: field(reaching: radius),
                              pass: pass("ollin_fx_glow", [SIMD4(Float(radius), inside ? 1 : 0, 0, 0), color]))
        case let .edgeGlow(canvasWidth, colors, spots, spotSize, pulse, bloom, center, phase):
            // The spots spill past the band, to two and a half widths out.
            let glowWidth = inTexels(canvasWidth)
            let aspect = Float(width) / Float(max(1, height))
            return StyledPass(preparation: field(reaching: glowWidth * 2.5),
                              pass: pass("ollin_fx_edge_glow",
                                         [SIMD4(Float(glowWidth), Float(colors.count), Float(spots), Float(spotSize)),
                                          SIMD4(Float(pulse), Float(bloom), Float(phase), aspect),
                                          SIMD4(Float(center.x), Float(center.y), 0, 0)]
                                         + colors))
        case let .bevel(canvasWidth, depth, profile, angle, elevation, highlight, shadow):
            // The slope's stencil reads two texels past the band. The depth is
            // a rise over a run, so it has no size to convert.
            let width = inTexels(canvasWidth)
            return StyledPass(preparation: field(reaching: width + 3),
                              pass: pass("ollin_fx_bevel",
                                         [SIMD4(Float(width), Float(depth), profile.rawIndex, 0),
                                          SIMD4(Float(angle), Float(elevation), 0, 0),
                                          highlight, shadow]))
        case let .shadow(offset, radius, color, inside):
            let sigma = LayerMeasure(width: width, height: height, scale: scale).sigma(radius)
            let move = Vector2(inTexels(offset.x), inTexels(offset.y))
            return StyledPass(preparation: .blur(sigma: sigma, movedBy: move),
                              pass: pass("ollin_fx_shadow",
                                         [SIMD4(Float(move.x), Float(move.y), inside ? 1 : 0, 0), color]))
        default:
            return nil
        }
    }
}

extension Combine {
    /// The single fragment pass this combine is over its base and aux, at a
    /// base of `width` by `height` texels that keeps `scale` texels to a
    /// canvas pixel, or `nil` for one that takes several. Sizes are canvas
    /// pixels, as a filter's are (`Filter.singlePass`).
    func singlePass(width: Int, height: Int, scale: Double = 1,
                    resolve: (RenderQuality) -> RenderQuality) -> EffectPass? {
        let measure = LayerMeasure(width: width, height: height, scale: scale)
        func pass(_ fragment: String, _ params: [SIMD4<Float>]) -> EffectPass {
            EffectPass(fragment: fragment, inputs: [.layer(0), .layer(1)], params: params)
        }
        switch kind {
        case let .mask(channel, invert):
            return pass("ollin_fx_mask", [SIMD4(channel.rawIndex, invert ? 1 : 0, 0, 0)])
        case let .displace(amount):
            return pass("ollin_fx_displace",
                        [SIMD4(Float(amount), Float(width) / Float(max(1, height)), 0, 0)])
        case let .lineIntegralConvolution(length, field):
            // Half the streak each way, in texels of the base, walked one texel a
            // step up to a fixed cap; past the cap the step grows so a long streak
            // still spans its length at the same cost.
            let half = Float(length) * 0.5 * Float(max(width, height))
            let steps = min(128, max(0, Int(half.rounded())))
            let stepTexels = steps == 0 ? 0 : half / Float(steps)
            return pass("ollin_fx_lic", [SIMD4(1 / Float(width), 1 / Float(height),
                                               Float(steps), stepTexels),
                                         field.row])
        case let .disperse(amount, mode, spectral, quality):
            let taps = spectral ? Float(EffectQuality.dispersionTaps(resolve(quality))) : 3
            let aspect = Float(width) / Float(max(1, height))
            return pass("ollin_fx_chromatic",
                        [SIMD4(Float(amount), mode.rawIndex, mode.shapeA, mode.shapeB),
                         SIMD4(aspect, taps, 1, 0),
                         SIMD4(measure.pixel.x, measure.pixel.y, 0, 0)])
        case let .mix(amount):
            return pass("ollin_fx_mix", [SIMD4(Float(amount), 0, 0, 0)])
        case let .wipe(order, progress, feather):
            let aspect = Float(width) / Float(max(1, height))
            return EffectPass(fragment: "ollin_fx_wipe_combine",
                              inputs: [.layer(0), .layer(1), .table(order.permutation)],
                              params: order.rows(aspect: aspect)
                                + [SIMD4(Float(progress), Float(feather), 0, 0)])
        case let .anaglyph(separation, focus, amount):
            // The depth flag is 1: the aux is read as the depth map.
            return pass("ollin_fx_anaglyph",
                        [SIMD4(Float(separation), 1, Float(focus), Float(amount)),
                         SIMD4(Float(measure.canvas.width), Float(measure.canvas.height), 0, 0)])
        case let .paintMix(amount, quality):
            return pass("ollin_fx_paint_mix",
                        [SIMD4(Float(amount), 0, 0, 0)]
                        + SpectralTaps.block(EffectQuality.dispersionTaps(resolve(quality))))
        case .shader, .seamlessClone, .defocus, .ambientOcclusion, .light, .screenSpaceReflections:
            return nil
        }
    }
}

extension Generator {
    /// The fragment pass that fills a layer of `width` by `height` texels,
    /// kept at `scale` texels to a canvas pixel, with this pattern; `nil` for
    /// a user shader, which the renderer compiles itself. A pattern's sizes
    /// are canvas pixels, as a filter's are (`Filter.singlePass`).
    func pass(width: Int, height: Int, scale: Double = 1) -> EffectPass? {
        let measure = LayerMeasure(width: width, height: height, scale: scale)
        let canvas = measure.canvas
        let aspect = Float(width) / Float(max(1, height))
        let f = { (a: Double, b: Double, c: Double, d: Double) in
            SIMD4<Float>(Float(a), Float(b), Float(c), Float(d)) }
        func pass(_ fragment: String, _ params: [SIMD4<Float>],
                  inputs: [EffectInput] = []) -> EffectPass {
            EffectPass(fragment: fragment, inputs: inputs, params: params)
        }
        switch kind {
        case .shader:
            return nil

        // Material textures. The scatter travels as a lookup strip in canvas
        // pixels (TextureTable): the one handed in, packed, or the default
        // over this layer.
        case let .patina(blobs, count, radius, seed, tones, background, lightAngle, lip, blisters, tide,
                         drips, crust, grain):
            let strip = blobs.map(TextureTable.pack)
                ?? TextureTable.defaultPatinaStrip(width: measure.canvasWidth, height: measure.canvasHeight,
                                                   count: count, radius: radius, seed: seed)
            return pass("ollin_gen_patina",
                        [f(canvas.width, canvas.height, lightAngle, lip),
                         f(blisters, tide, grain, Double(seed % 1024)),
                         background] + tones + [f(drips, crust, 0, 0)],
                        inputs: [.table(strip)])
        case let .terrazzo(chips, chipRadius, density, gap, seed, tones, background, hatching, grain):
            let strip = chips.map(TextureTable.pack)
                ?? TextureTable.defaultTerrazzoStrip(width: measure.canvasWidth, height: measure.canvasHeight,
                                                     chipRadius: chipRadius, density: density, gap: gap,
                                                     tones: tones.count, seed: seed)
            return pass("ollin_gen_terrazzo",
                        [f(canvas.width, canvas.height, hatching, grain),
                         f(Double(tones.count), Double(seed % 1024), 0, 0),
                         background] + tones,
                        inputs: [.table(strip)])
        case let .checkers(scale, fg, bg):
            return pass("ollin_gen_checkers", [SIMD4(Float(scale), aspect, 0, 0), fg, bg])
        case let .gridLines(scale, weight, fg, bg):
            return pass("ollin_gen_grid", [SIMD4(Float(scale), Float(weight), aspect, 0), fg, bg])
        case let .bars(scale, vertical, fg, bg):
            return pass("ollin_gen_bars", [SIMD4(Float(scale), vertical ? 1 : 0, aspect, 0), fg, bg])
        case let .noise(scale, sharpness, warp, fg, bg):
            return pass("ollin_gen_noise",
                        [SIMD4(Float(scale), Float(sharpness), aspect, Float(warp)), fg, bg])
        case let .cellular(scale, jitter, style, fg, bg, phase):
            return pass("ollin_gen_cellular",
                        [SIMD4(Float(scale), Float(jitter), aspect, Float(phase)),
                         SIMD4(style.rawIndex, 0, 0, 0), fg, bg])
        case let .gaborNoise(wavelength, bandwidth, angle, spread, impulses, phase, seed, fg, bg):
            // Measured in canvas pixels, so the wavelength scales with the
            // layer and the CPU form reads the same field at the same point.
            // The kernels are filtered to a texel's footprint, so this one
            // works in texels. The seed is passed as a plain integer in a
            // float (24 bits is every seed a sketch hands out).
            return pass("ollin_gen_gabor",
                        [SIMD4(Float(measure.inTexels(wavelength)), Float(bandwidth), Float(angle), Float(spread)),
                         SIMD4(Float(impulses), Float(phase), Float(GaborNoise.seedBits(seed)), 0),
                         SIMD4(Float(width), Float(height), 0, 0), fg, bg])

        // Design patterns. Each packs its scalars into leading rows and appends
        // the palette as trailing color rows the fragment indexes past them.
        case let .meshGradient(colors, distortion, swirl, mixing, grain, phase):
            // The blend parameter maps to the inverse-distance power piecewise so the
            // 0.5 default is *exactly* the classic 3.5 (snapshot-pinned): 0 is a
            // hard near-Voronoi 16, 1 a buttery 1.
            let power = mixing <= 0.5 ? 16.0 - (16.0 - 3.5) * (mixing * 2)
                                      : 3.5 - 2.5 * ((mixing - 0.5) * 2)
            return pass("ollin_gen_mesh_gradient",
                        [SIMD4(Float(colors.count), aspect, Float(distortion), Float(swirl)),
                         SIMD4(Float(grain), Float(phase), Float(power), 0)] + colors)
        case let .filaments(color, highlight, background, scale, brightness, contrast, phase):
            return pass("ollin_gen_filaments",
                        [SIMD4(Float(scale), aspect, Float(brightness), Float(contrast)),
                         SIMD4(Float(phase), 0, 0, 0),
                         color, highlight, background])
        case let .smokeRing(colors, background, radius, thickness, fill, scale, detail, phase):
            return pass("ollin_gen_smoke_ring",
                        [SIMD4(Float(colors.count), aspect, Float(radius), Float(thickness)),
                         SIMD4(Float(fill), Float(scale), Float(detail), Float(phase)),
                         background] + colors)
        case let .colorPanels(colors, background, density, length, skew, blur,
                              fadeIn, fadeOut, gradient, phase):
            // Panels tile the palette an even number of times (at least 12 panes) so
            // the two mirrored half-phase sets stay color-aligned across the wrap.
            var panels = 12
            while panels % colors.count != 0 || (panels / colors.count) % 2 != 0 { panels += 1 }
            return pass("ollin_gen_color_panels",
                        [SIMD4(Float(colors.count), aspect, Float(density), Float(length)),
                         SIMD4(Float(skew), Float(blur), Float(gradient), Float(phase)),
                         SIMD4(Float(fadeIn), Float(fadeOut), Float(panels),
                               Float(panels) / 12),
                         background] + colors)
        case let .spiral(foreground, background, density, distortion, strokeWidth,
                         taper, cap, noise, noiseScale, softness, scale, phase):
            return pass("ollin_gen_spiral",
                        [SIMD4(aspect, Float(density), Float(distortion), Float(strokeWidth)),
                         SIMD4(Float(taper), Float(cap), Float(noise), Float(noiseScale)),
                         SIMD4(Float(softness), Float(scale), Float(phase), 0),
                         foreground, background])
        case let .waves(foreground, background, shape, frequency, amplitude,
                        spacing, proportion, softness, scale, phase):
            return pass("ollin_gen_waves",
                        [SIMD4(aspect, Float(shape), Float(frequency), Float(amplitude)),
                         SIMD4(Float(spacing), Float(proportion), Float(softness), Float(scale)),
                         SIMD4(Float(phase), 0, 0, 0),
                         foreground, background])
        case let .dotOrbit(colors, background, scale, size, sizeVariation, spread, steps, phase):
            return pass("ollin_gen_dot_orbit",
                        [SIMD4(Float(colors.count), aspect, Float(scale), Float(size)),
                         SIMD4(Float(sizeVariation), Float(spread), Float(steps), Float(phase)),
                         background] + colors)
        case let .grainGradient(colors, background, shape, softness, intensity, noise, phase):
            return pass("ollin_gen_grain_gradient",
                        [SIMD4(Float(colors.count), aspect, shape.rawIndex, Float(softness)),
                         SIMD4(Float(intensity), Float(noise), Float(phase),
                               Float(canvas.height)),
                         background] + colors)
        case let .pulsingBorder(colors, background, roundness, thickness, softness, intensity,
                                bloom, spots, spotSize, pulse, smoke, smokeScale, margins, phase):
            // Margins arrive in canvas pixels; the border lives in centered
            // square units, so convert per side.
            let unit = Double(min(aspect, 1))
            let mL = margins.left / canvas.width * Double(aspect) / unit
            let mR = margins.right / canvas.width * Double(aspect) / unit
            let mT = margins.top / canvas.height / unit
            let mB = margins.bottom / canvas.height / unit
            return pass("ollin_gen_pulsing_border",
                        [SIMD4(Float(colors.count), aspect, Float(roundness), Float(thickness)),
                         SIMD4(Float(softness), Float(intensity), Float(bloom), Float(spots)),
                         SIMD4(Float(spotSize), Float(pulse), Float(smoke), Float(smokeScale)),
                         SIMD4(Float(phase), Float(mL), Float(mR), Float(mT)),
                         SIMD4(Float(mB), 0, 0, 0),
                         background] + colors)
        case let .godRays(colors, background, x, y, density, breakup, coreSize,
                          coreIntensity, intensity, bloom, bloomTint, phase):
            return pass("ollin_gen_god_rays",
                        [SIMD4(Float(colors.count), aspect, Float(x), Float(y)),
                         SIMD4(Float(density), Float(breakup), Float(coreSize),
                               Float(coreIntensity)),
                         SIMD4(Float(intensity), Float(bloom), Float(phase), 0),
                         bloomTint, background] + colors)
        case let .scratches(count, thickness, length, angle, wobble, flicker, color, phase, seed):
            return pass("ollin_gen_scratches",
                        [f(Double(count), thickness, length, angle),
                         f(wobble, flicker, phase, Double(ShaderSeed.whole(seed))),
                         f(canvas.width, canvas.height, 0, 0), color])

        // Pattern fields: scalars in the leading rows, background at params[2],
        // the palette (where one applies) as trailing rows.
        case let .quasicrystal(colors, background, symmetry, scale, contrast, phase):
            return pass("ollin_gen_quasicrystal",
                        [SIMD4(Float(colors.count), aspect, Float(symmetry), Float(scale)),
                         SIMD4(Float(contrast), Float(phase), 0, 0),
                         background] + colors)
        case let .moire(foreground, background, sources, frequency, scale, phase):
            return pass("ollin_gen_moire",
                        [SIMD4(aspect, Float(sources), Float(frequency), Float(scale)),
                         SIMD4(Float(phase), 0, 0, 0),
                         foreground, background])
        case let .gyroid(foreground, background, scale, thickness, phase):
            return pass("ollin_gen_gyroid",
                        [SIMD4(aspect, Float(scale), Float(thickness), Float(phase)),
                         foreground, background])
        case let .phyllotaxis(colors, background, count, dotSize, phase):
            return pass("ollin_gen_phyllotaxis",
                        [SIMD4(Float(colors.count), aspect, Float(count), Float(dotSize)),
                         SIMD4(Float(phase), 0, 0, 0),
                         background] + colors)
        case let .hexPulse(colors, background, scale, gap, phase):
            return pass("ollin_gen_hexpulse",
                        [SIMD4(Float(colors.count), aspect, Float(scale), Float(gap)),
                         SIMD4(Float(phase), 0, 0, 0),
                         background] + colors)
        case let .chladni(m, n, style, weight, grain, foreground, background, scale, phase):
            return pass("ollin_gen_chladni",
                        [SIMD4(aspect, Float(m), Float(n), Float(scale)),
                         SIMD4(style.rawIndex, Float(weight), Float(grain), Float(phase)),
                         foreground, background])
        case let .escapeTime(colors, interior, mode, c, center, zoom, iterations, cycles, phase):
            return pass("ollin_gen_escape",
                        [SIMD4(Float(colors.count), aspect, Float(mode), Float(iterations)),
                         SIMD4(Float(center.x), Float(center.y), Float(zoom), Float(cycles)),
                         SIMD4(Float(c.x), Float(c.y), Float(phase), 0),
                         interior] + colors)
        case let .orbitTrap(colors, trap, mode, c, center, zoom, iterations, glow, angle):
            return pass("ollin_gen_orbittrap",
                        [SIMD4(Float(colors.count), aspect, Float(mode), Float(iterations)),
                         SIMD4(Float(center.x), Float(center.y), Float(zoom), Float(glow)),
                         SIMD4(Float(c.x), Float(c.y), trap.rawIndex, Float(angle)),
                         SIMD4(Float(trap.trapCenter.x), Float(trap.trapCenter.y),
                               Float(trap.trapRadius), 0)] + colors)
        case let .domainColoring(colors, mode, exponent, zeros, poles, shading,
                                 strength, center, zoom, phase):
            return pass("ollin_gen_domain",
                        [SIMD4(Float(colors.count), aspect, Float(mode), shading.rawIndex),
                         SIMD4(Float(center.x), Float(center.y), Float(zoom), Float(phase)),
                         SIMD4(Float(strength), Float(exponent),
                               Float(zeros.count), Float(poles.count))]
                        + EffectPass.pointPairRows(zeros) + EffectPass.pointPairRows(poles) + colors)
        case let .newton(colors, trapped, roots, shading, relaxation, center, zoom,
                         iterations, phase):
            return pass("ollin_gen_newton",
                        [SIMD4(Float(colors.count), aspect, Float(roots.count), Float(iterations)),
                         SIMD4(Float(center.x), Float(center.y), Float(zoom), Float(phase)),
                         SIMD4(Float(shading), Float(relaxation), 0, 0),
                         trapped] + EffectPass.pointPairRows(roots, capacity: 8) + colors)
        }
    }
}

extension EffectPass {
    /// Up to `capacity` points packed two to a row, zero where fewer were given.
    static func pointPairRows(_ points: [Vector2], capacity: Int = 4) -> [SIMD4<Float>] {
        stride(from: 0, to: capacity, by: 2).map { i in
            let a = i < points.count ? points[i] : Vector2.zero
            let b = i + 1 < points.count ? points[i + 1] : Vector2.zero
            return SIMD4(Float(a.x), Float(a.y), Float(b.x), Float(b.y))
        }
    }
}
