import Foundation

/// A texture → texture image operation applied to a `RenderTarget` (or to the
/// whole frame via `postProcess`). A filter reads one off-screen layer and
/// produces a new one, entirely on the GPU, so chaining filters never touches
/// the CPU.
///
/// Filters are plain value descriptors: the renderer reads the parameters and
/// runs the matching GPU work (a tuned Metal Performance Shaders kernel where one
/// fits, an Ollin fragment pass otherwise). Build them with the static factories
/// and hand them to `RenderTarget.filtered(_:)` or `postProcess(_:)`:
///
/// ```swift
/// let layer = makeRenderTarget()
/// withTarget(layer) {
///     background(.black)
///     fill(.orange); drawCircle(width / 2, height / 2, 200)
/// }
/// let glow = layer.filtered(.bloom(threshold: 0.6, amount: 1.4, radius: 24))
/// drawImage(glow.image, 0, 0)
/// ```
///
/// Filters chain: `layer.filtered(.colorGrade(saturation: 1.4)).filtered(.bloom())`
/// reads as one expression, and `postProcess(_:)` runs one over the whole frame.
public struct Filter: Sendable {

    /// Which channel of a layer the Fourier transform reads. A transform works
    /// on one signal, and a color layer is three, so the one to transform is
    /// named rather than guessed. `luminance` is the linear-light brightness,
    /// which is what a picture's own structure lives in.
    public enum FourierChannel: Sendable {
        case luminance, red, green, blue, alpha

        /// The shader's channel index (kept in step with `ollin_fft_extract`).
        var rawIndex: Float {
            switch self {
            case .luminance: return 0
            case .red:       return 1
            case .green:     return 2
            case .blue:      return 3
            case .alpha:     return 4
            }
        }
    }

    /// How `pixelate` collapses each block's color: keep it, or read one channel
    /// out as a gray value (which a `tint` can then recolor).
    public enum PixelChannel: Sendable {
        case color, gray, red, green, blue

        /// The shader's mode index (kept in step with `pixelate`'s fragment).
        var rawIndex: Float {
            switch self {
            case .color: return 0
            case .gray:  return 1
            case .red:   return 2
            case .green: return 3
            case .blue:  return 4
            }
        }
    }

    /// How a chromatic-aberration filter pulls the channels apart. The members are
    /// different pictures rather than one look at different strengths: a lens, a
    /// misregistered plate, a fringe that only appears at edges, and a difference in
    /// focus rather than in position. Every one of them hands back the layer unchanged
    /// at `amount: 0`, so the parameter is honest and an A/B costs nothing.
    public enum Dispersion: Sendable, Equatable {
        /// A per-channel scale of the frame about its center: the split grows straight
        /// with the distance from the middle, so straight lines stay straight and the
        /// fringe is exactly radial everywhere. The physically honest form of lateral
        /// color, and the default.
        case magnify
        /// A radial slide whose length you shape: `radius` (0…1, in fractions of the
        /// half-diagonal) is where the fringe starts to show at all, and `falloff` is the
        /// exponent it grows by past there (about 2 reads like glass). Unlike `.magnify`
        /// the slide is no longer proportional to the radius, so a straight line bends a
        /// little, which is what real edge softening looks like. `.lens(radius: 0,
        /// falloff: 1)` is `.magnify` again.
        case lens(radius: Double = 0.25, falloff: Double = 2)
        /// One flat shift for every pixel, at `angle` radians: the middle splits as much
        /// as the corner. This is misregistration rather than optics, the look of a plate
        /// printed a hair off, an anaglyph, or a badly aligned scan.
        case offset(angle: Double = 0)
        /// A fringe only where there is an edge: the split runs along the local
        /// luminance gradient and is scaled by how strong that gradient is, so a flat
        /// region keeps its color. Real color fringing is only visible at high-contrast
        /// edges, so putting it exactly there reads as a lens where a global split reads
        /// as a filter.
        case edges
        /// Longitudinal (axial) color: the channels differ in *focus* rather than in
        /// position, so one end of the spectrum is sharp while the other is soft. A
        /// positive `amount` keeps red sharp, a negative one keeps blue sharp, which is
        /// what turns an out-of-focus highlight green on one side of focus and magenta
        /// on the other. Most of the fast-lens-wide-open look, and it pairs with
        /// `Combine.defocus` rather than replacing it.
        case axial

        /// The shader's mode index (kept in step with `ollin_fx_chromatic`).
        var rawIndex: Float {
            switch self {
            case .lens:    return 0
            case .offset:  return 1
            case .magnify: return 2
            case .edges:   return 3
            case .axial:   return 4
            }
        }

        /// The first shape scalar: a lens's `radius`, an offset's `angle`, else unused.
        var shapeA: Float {
            switch self {
            case .lens(let radius, _): return Float(min(max(radius, 0), 0.999))
            case .offset(let angle):   return Float(angle)
            default:                   return 0
            }
        }

        /// The second shape scalar: a lens's `falloff`, else unused.
        var shapeB: Float {
            if case .lens(_, let falloff) = self { return Float(max(0, falloff)) }
            return 0
        }
    }

    /// Which value in a layer a measured distance field cuts at its threshold: the
    /// coverage a shape was drawn with, its brightness, or one color channel.
    public enum FieldSource: Sendable {
        case alpha, luminance, red, green, blue

        /// The shader's mode index (kept in step with `ollin_field_value`).
        var rawIndex: Float {
            switch self {
            case .alpha:     return 0
            case .luminance: return 1
            case .red:       return 2
            case .green:     return 3
            case .blue:      return 4
            }
        }
    }

    /// The cross-section a `bevel` raises its band into: `rounded` climbs as a
    /// quarter sine, steepest at the edge and meeting the flat top level, the soft
    /// pillowed edge; `chiseled` climbs as one straight ramp, the cut edge, with a
    /// crease where the ramp meets the top.
    public enum BevelProfile: Sendable, CaseIterable {
        case rounded, chiseled

        /// The shader's profile index (kept in step with `ollin_fx_bevel`).
        var rawIndex: Float {
            switch self {
            case .rounded:  return 0
            case .chiseled: return 1
            }
        }
    }

    /// The concrete operations the renderer knows how to run. Internal: a sketch
    /// builds a `Filter` through the static factories below, never this directly.
    enum Kind: Sendable {
        /// A user-supplied `Shader` run as a one-input filter (reads the layer with
        /// `sample(info, uv)`).
        case shader(Shader)
        /// Separable Gaussian blur of the given pixel radius (≈ the kernel sigma).
        case gaussianBlur(radius: Double)
        /// Bloom: keep the part of the image above `threshold` brightness, blur it by
        /// `radius`, and add it back at `intensity`, a self-contained glowing copy.
        case bloom(threshold: Double, intensity: Double, radius: Double)
        /// Halation: the part of the image above `threshold`, blurred by `radius`
        /// and colored by `tint`, added back at `amount` only where the emulsion
        /// still has room, so a highlight keeps its core and gains a fringe.
        /// `tint` is the light the halo takes, and its fourth number how bright that light is.
        case halation(threshold: Double, radius: Double, tint: SIMD4<Float>, amount: Double)

        // Color & tone -------------------------------------------------------
        /// Brightness offset, contrast around mid-gray, saturation, hue rotation (turns).
        case colorGrade(brightness: Double, contrast: Double, saturation: Double, hue: Double)
        /// Mix toward the photographic negative by `amount` (1 = full invert).
        case invert(amount: Double)
        /// Quantize each channel to `levels` steps (≥ 2).
        case posterize(levels: Double)
        /// Two-tone cut at `value` brightness, with a `softness`-wide ramp.
        case threshold(value: Double, softness: Double)
        /// Blend toward a warm sepia tone by `amount`.
        case sepia(amount: Double)
        /// Rewrite each channel so the number a map reads from it is the value
        /// the layer stored: a stored 0.5 becomes the gray written as 0.5. What
        /// `generate(map:)` runs over a generator's layer.
        case valueMap
        /// Show the layer as somebody with the given color vision sees it.
        case colorVision(ColorVision)
        /// A four-by-five matrix over straight linear RGBA: four rows of input
        /// weights, one per output channel, and a fifth row of offsets.
        case channelMixer(rows: [SIMD4<Float>])
        /// Map luminance between two colors, blended over the original by `amount`.
        case duotone(dark: SIMD4<Float>, light: SIMD4<Float>, amount: Double)
        /// Map luminance through a baked 256-step color ramp (linear, straight alpha),
        /// blended over the original by `amount`.
        case gradientMap(lut: [SIMD4<Float>], amount: Double)
        /// A two-channel field drawn as arrows: one per `spacing` pixels, the vector
        /// (red across, green down) times `scale` in pixels, `width` pixels wide.
        case arrows(spacing: Double, scale: Double, color: SIMD4<Float>, width: Double)
        /// Show the layer as a printing condition reproduces it, read from a lattice
        /// baked once per condition (`nil` when its profiles could not be read, which
        /// leaves the layer alone). `warning`, when present, replaces every color the
        /// destination cannot hold.
        case softProof(lut: ProofLUT?, warning: SIMD4<Float>?, amount: Double)
        /// Move every color through a lookup table (a `.cube` look), blended
        /// over the original by `amount`.
        case lut(ColorLUT, amount: Double)
        /// Invert the tones above `value` (with a `softness`-wide fold) — the
        /// part-positive, part-negative darkroom solarization.
        case solarize(value: Double, softness: Double)
        /// White balance: `amount` warms (>0) or cools (<0); `tint` shifts toward
        /// magenta (>0) or green (<0).
        case temperature(amount: Double, tint: Double)
        /// Smart saturation: raise the muted colors most, the already-vivid ones least.
        case vibrance(amount: Double)
        /// Multiply linear-light color by `gain` (an exposure stop is `2^stops`).
        case exposure(gain: Double)
        /// Print accumulated light: scale by `exposure`, roll off through the
        /// Reinhard curve, then add `ground` as a display color and write the
        /// result as the display value itself.
        case develop(exposure: Double, ground: SIMD4<Float>)
        /// Remap tones: lift `blackPoint` to 0 and `whitePoint` to 1, then apply `gamma`.
        case levels(blackPoint: Double, whitePoint: Double, gamma: Double)
        /// The hue wheel laid `cycles` times along the brightness range (rainbow banding).
        case colorama(cycles: Double, shift: Double)
        /// Set alpha from a luminance band (`low`…`high`), optionally inverted — a luma key.
        case lumaKey(low: Double, high: Double, inverted: Bool)

        // Blur ---------------------------------------------------------------
        /// Directional (motion) blur: a streak along `angle`, `distance` of the layer's height long.
        case motionBlur(angle: Double, distance: Double)
        /// Zoom (radial) blur: average taps along the ray from center, strength `amount`.
        case radialBlur(amount: Double)
        /// Edge-preserving smoothing: a spatial+range Gaussian (bilateral) of pixel `radius`.
        case bilateral(radius: Double, sigma: Double)

        // Stylize & optical --------------------------------------------------
        /// Soften the stair-stepped edges of a layer a fragment shader wrote per
        /// pixel. `threshold` is the contrast an edge needs before the pass touches
        /// it, `quality` how far it may look along one, and `amount` how much of the
        /// result to keep (0 hands the layer back unchanged).
        case antialias(amount: Double, threshold: Double, quality: RenderQuality)
        /// The layer's frequency spectrum: one channel of it transformed, with the
        /// lowest frequency in the middle. The output is complex (red the real part,
        /// green the imaginary one) rather than a picture.
        case fourier(FourierChannel)
        /// A spectrum turned back into a picture, the exact opposite of `fourier`.
        case inverseFourier
        /// A spectrum as something to look at: its magnitude, compressed so the
        /// high frequencies are visible beside the low ones.
        case spectrum(gain: Double)
        /// Sobel edge magnitude, scaled by `intensity`.
        case edges(intensity: Double)
        /// Unsharp mask: add back `amount` of the high-frequency detail.
        case sharpen(amount: Double)
        /// Darken toward the corners; `radius` sets where it starts, `softness` the falloff.
        case vignette(amount: Double, radius: Double, softness: Double)
        /// Pull the channels apart by `amount`, the way `mode` describes (lens fringing,
        /// misregistration, an edge-only fringe, a difference in focus). `spectral` trades
        /// the three hard ghosts for a continuous smear taken over a `quality`-sized set of
        /// wavelength taps.
        case chromaticAberration(amount: Double, mode: Dispersion, spectral: Bool,
                                 quality: RenderQuality)
        /// Dot screen: cells `scale` across, rotated by `angle` (radians).
        case halftone(scale: Double, angle: Double)
        /// Ordered (Bayer) dithering down to `levels` steps per channel, the cells
        /// `pixelSize` pixels across.
        case dither(levels: Double, pixelSize: Double)
        /// Two-tone ordered dithering: the Bayer pattern mapped onto two chosen
        /// colors, cut by tone with a `bias` shift.
        case ditherDuo(dark: SIMD4<Float>, light: SIMD4<Float>, bias: Double, pixelSize: Double)
        /// Read the layer as a height map and light it with a curated material
        /// finish (the cheap 2D cousin of the 3D materials).
        case relight(finish: RelightFinish, angle: Double, elevation: Double,
                     height: Double, intensity: Double, color: SIMD4<Float>?)
        /// Add per-pixel noise at `amount`; `seed` shifts the noise (animate it per frame).
        case grain(amount: Double, seed: Double)
        /// Film grain: tone-weighted clumps `size` pixels across, `amount` the
        /// grain's spread at mid-gray, a fresh pattern per `seed`.
        case filmGrain(amount: Double, size: Double, seed: Double)
        /// Mosaic into blocks `size` canvas-pixels across; `channel` and `tint`
        /// optionally read one channel out as gray and recolor it.
        case pixelate(size: Double, channel: PixelChannel, tint: SIMD4<Float>?)
        /// Brightness → bar-width line screen: cells `scale` across, rotated by
        /// `angle` (radians), `softness`-wide edges, painted `foreground` over `background`.
        case lineScreen(scale: Double, softness: Double, angle: Double,
                        foreground: SIMD4<Float>, background: SIMD4<Float>)
        /// Directional relief: the luminance slope along `angle` lit as gray, scaled by `amount`.
        case emboss(amount: Double, angle: Double)
        /// Kuwahara region filter: replace each pixel with its lowest-variance quadrant
        /// mean, flattening detail into oil-paint patches. `radius` is the quadrant size (px).
        case oilPaint(radius: Double)
        /// Pencil cross-hatching: stack rotated line screens at brightness thresholds,
        /// painted `foreground` over `background`. `scale` sets the hatch density.
        case crosshatch(scale: Double, foreground: SIMD4<Float>, background: SIMD4<Float>)
        /// Cel shading: quantize luminance into `levels` bands and ink `edges` (Sobel) over them.
        case toon(levels: Double, edges: Double)
        /// The flow-based extended difference of Gaussians: the picture as ink lines
        /// and fills over paper. `radius` is the line scale (the smaller Gaussian's
        /// sigma, px), `sharpening` how far the edge term is pushed over the tone,
        /// `threshold` the perceptual brightness the cut sits at, `softness` the width
        /// of the ramp under it (0 = a hard step), `flow` how far along an edge the
        /// response is gathered (px), painted `foreground` over `background`.
        case xdog(radius: Double, sharpening: Double, threshold: Double, softness: Double,
                  flow: Double, foreground: SIMD4<Float>, background: SIMD4<Float>)
        /// The anisotropic Kuwahara filter: paint patches drawn out along the picture's
        /// own flow. `radius` is the brush size (px), `stretch` the most a patch is drawn
        /// out along an edge (an aspect ratio; 1 keeps every patch round), `sharpness`
        /// how decisively the flattest patch wins (the exponent on its spread).
        case brushwork(radius: Double, stretch: Double, sharpness: Double)
        /// Coherence-enhancing filtering: the picture flattened into regions with
        /// crisp edges that follow its own flow. Each of `iterations` rounds smooths
        /// the layer along the direction of least change (a line integral convolution
        /// of `flow` px, adapted to the local anisotropy) and sharpens it across that
        /// direction with a shock filter reaching `radius` px, whose sign is read
        /// from the brightness blurred by `smoothing` px and ignored under `threshold`.
        case shock(iterations: Int, flow: Double, radius: Double, smoothing: Double,
                   threshold: Double)
        /// Pen hatching that follows the picture: strokes `spacing` px apart and
        /// `length` px long laid along the picture's own flow, inked `foreground`
        /// over `background`, as many of them as the tone is dark, with
        /// `directions` layers stacking as it darkens (1 one way, 2 crossed).
        case hatching(spacing: Double, length: Double, directions: Int,
                      foreground: SIMD4<Float>, background: SIMD4<Float>)
        /// 3×3 median: replace each pixel with the per-channel median of its neighborhood
        /// (removes speckle while keeping edges).
        case median
        /// Iso-luminance contour lines: dark lines where brightness crosses each of `levels`
        /// steps, drawn over the image at `intensity` (the topographic look).
        case contour(levels: Double, intensity: Double)
        /// CMYK halftone: four rotated dot screens (cyan/magenta/yellow/black at the classic
        /// print angles), dot size tracking each channel — the color-process look.
        case cmykHalftone(scale: Double)
        /// Height-field normal map: encode the luminance gradient as an RGB surface normal
        /// (feeds `displace` or lighting). `strength` exaggerates the slope.
        case normalMap(strength: Double)
        /// Thin-film rainbow sheen (soap film / oil slick) washed over the content:
        /// `amount` blends it in, `scale` sets the swirl frequency, `bands` how many
        /// color cycles the film runs through, `shift` slides the colors (animate it).
        case iridescence(amount: Double, scale: Double, bands: Double, shift: Double)
        /// Twinkling sparkle flecks over the content: `density` fleck cells across,
        /// `amount` brightness, `size` fleck size, `saturation` 0 white … 1 colored,
        /// `phase` animates the twinkle.
        case glitter(density: Double, amount: Double, size: Double, saturation: Double,
                     phase: Double)
        /// A measured thin film washed over the content: interference worked out per
        /// wavelength for a film `thickness` nanometers deep (swirled by `variation`),
        /// index `ior`, so the colors follow the real film color order.
        case thinFilm(amount: Double, thickness: Double, variation: Double, ior: Double,
                      scale: Double, shift: Double, quality: RenderQuality)
        /// Diffraction grating: bright content repeats into rainbow-split orders along
        /// `angle`, each order's offset growing with wavelength (the grating equation).
        case diffraction(amount: Double, angle: Double, orders: Double, falloff: Double,
                         quality: RenderQuality)
        /// Scanlines: darken alternating horizontal lines (`count` across the height) by `intensity`.
        case scanlines(count: Double, intensity: Double)
        /// Glitch: shove random blocks of rows sideways and split their channels; `seed` reshuffles.
        case glitch(amount: Double, seed: Double)
        /// CRT display: barrel curvature + scanlines + edge vignette + a touch of aberration.
        case crt(curvature: Double, scanline: Double, aberration: Double)

        // Distortion (uv warps) ----------------------------------------------
        /// Mirror the image into `segments` reflected wedges around the center, rotated by `angle`.
        case kaleidoscope(segments: Double, angle: Double)
        /// Twirl: rotate around `center` by `angle`, strongest at the center, fading by `radius`.
        case swirl(angle: Double, radius: Double, center: Vector2)
        /// Bulge (>0, fisheye) / pinch (<0) within `radius` of `center`, magnitude `amount`.
        case bulge(amount: Double, radius: Double, center: Vector2)
        /// Sinusoidal displacement: `amplitude` (fraction), `frequency` cycles, `phase`, `vertical` axis.
        case wave(amplitude: Double, frequency: Double, phase: Double, vertical: Bool)
        /// Concentric ripples from `center`: `amplitude`, `frequency` rings, `phase`.
        case ripple(amplitude: Double, frequency: Double, phase: Double, center: Vector2)
        /// The picture inside itself without end: the ring between `inner` and the layer's
        /// edge repeated at every scale, `twist` copies stepped per turn, slid by `zoom`.
        case droste(inner: Double, twist: Double, zoom: Double, center: Vector2, rotation: Double)
        /// Reflect one half of the image onto the other; `vertical` axis, `flipped` chooses the source half.
        case mirror(vertical: Bool, flipped: Bool)
        /// Cartesian↔polar warp, blended by `amount` (a tunnel / fold of the image around the center).
        case polar(amount: Double)
        /// Repeat the image in a `count`×`count` grid, optionally mirror-tiled.
        case tile(count: Double, mirrored: Bool)
        /// Self-displace by internal fbm noise: organic warp of `amount`, noise `scale`, `phase`.
        case perturb(amount: Double, scale: Double, phase: Double)
        /// The radial distortion of a lens about `center`: `amount` on the square of the
        /// distance and `quartic` on its fourth power; `fillsFrame` scales the read so
        /// no empty border shows.
        case lensDistortion(amount: Double, quartic: Double, center: Vector2, fillsFrame: Bool)
        /// The layer laid onto four points, in fractions of the layer, clockwise from the top left.
        case cornerPin(topLeft: Vector2, topRight: Vector2, bottomRight: Vector2, bottomLeft: Vector2)

        // Design filters ------------------------------------------------------
        /// Ribbed architectural glass: per-flute refraction with boundary
        /// highlights, per-flute shadow ramps, and an optional frost blur.
        case flutedGlass(flutes: Double, shape: FluteShape, profile: FluteProfile,
                         distortion: Double, shift: Double, stretch: Double, blur: Double,
                         edges: Double, highlights: Double, shadows: Double,
                         margins: Insets, angle: Double)
        /// Shallow rippling water over the image: wave + caustic refraction with
        /// bright caustic filaments.
        case water(scale: Double, waves: Double, refraction: Double, layering: Double,
                   edges: Double, highlights: Double, highlight: SIMD4<Float>, phase: Double)
        /// A sheet of paper the image is laid onto: tooth, crumples, fold
        /// creases, and speckles lit as emboss relief.
        case paperTexture(paper: SIMD4<Float>, shading: SIMD4<Float>, contrast: Double,
                          roughness: Double, fiber: Double, crumples: Double,
                          folds: Double, drops: Double, seed: Double)
        /// Liquid chrome over the layer's alpha shape: flowing reflectance bands
        /// that wrap the silhouette, with chromatic fringing.
        case liquidMetal(repetition: Double, softness: Double, dispersion: Double,
                         distortion: Double, contour: Double, angle: Double,
                         tint: SIMD4<Float>, phase: Double)
        /// Crumpled holographic foil over the layer's alpha shape: a sheet of
        /// facets, a stepped rainbow that breaks at every crease, creases lit
        /// by a light, and glints where facets face it hardest.
        case holographicFoil(facets: FacetField?, spacing: Double, crinkle: Double, seed: Int,
                             bands: Ramp, bandWidth: Double, bandAngle: Double,
                             bandShift: Double, lightAngle: Double, lightElevation: Double,
                             relief: Double, creases: Double, glints: Double,
                             amount: Double, phase: Double)
        /// A sheet of bubble wrap over the layer: a hex lattice of lenses,
        /// each magnifying what lies under it, with a shadow ring, two opposed
        /// meniscus arcs, and a highlight under a light.
        case bubbleWrap(radius: Double, gap: Double, magnification: Double, lightAngle: Double,
                        highlight: Double, amount: Double)
        /// Airbrushed lettering chrome over the layer's alpha shape: a sky
        /// above a warped horizon, a dark core band under it, a floor below,
        /// and a razor break with a bright wire beside it.
        case chrome(horizon: Double, warp: Double, waves: Double, sky: Ramp, floor: Ramp,
                    core: SIMD4<Float>, coreWidth: Double, breakWidth: Double,
                    wire: SIMD4<Float>, amount: Double, phase: Double)

        // Optical looks -------------------------------------------------------
        /// A red-and-cyan anaglyph of the layer at one parallax: the red
        /// channel read from a copy shifted one way and the green and blue
        /// from a copy shifted the other, so a dark mark prints as a cyan and
        /// a red copy that meet in a fused dark.
        case anaglyph(separation: Double, amount: Double)
        /// A heat mirage: every row above the horizon shifted sideways by a
        /// wavering amount that grows toward the horizon, stepped at faults,
        /// and below the horizon the picture inverted and shifted by waves
        /// that grow with the distance down.
        case mirage(horizon: Double, faults: Double, amount: Double, phase: Double)
        /// Schlieren: the knife-edge shading of the layer read as a density
        /// field, the gradient of its luminance along the knife's direction
        /// mapped to brightness about a mid-gray.
        case schlieren(angle: Double, amount: Double)

        // Tape and lens looks --------------------------------------------------
        /// A worn videotape: the picture read through warped coordinates (line
        /// jitter, a wobble in bursts, a crease, the head-switch band) with its
        /// chroma smeared along the line behind a sharper luma, under a beat.
        case vhs(smear: Double, jitter: Double, damage: Double, amount: Double, phase: Double)
        /// Baseline JPEG's block transform: every 8 by 8 block's cosine
        /// transform quantized by the standard tables at `quality`, the chroma
        /// at half resolution when `subsamplesChroma`.
        case jpeg(quality: Int, subsamplesChroma: Bool)
        /// A band in focus around a line, the blur growing away from it.
        case tiltShift(focus: Double, angle: Double, band: Double, falloff: Double, radius: Double)
        /// A blur whose radius grows along a direction, from none to `radius`.
        case progressiveBlur(angle: Double, start: Double, end: Double, radius: Double)
        /// Light leaking in from an anchor, screened over the layer as emitted
        /// light through a fringe-to-hot ramp.
        case lightLeak(anchor: Vector2, spread: Double, streaks: Double, colors: [SIMD4<Float>],
                       flicker: Double, intensity: Double, phase: Double, seed: Int)
        /// The layer as a sheet curling up from a corner around a cylinder.
        case pagePeel(corner: Vector2, amount: Double, radius: Double, shading: Double,
                      sheen: Double, shadow: Double, back: SIMD4<Float>)
        /// Reveal the layer pixel by pixel in `order` as `progress` passes each
        /// pixel's place in it, across a front `feather` of the order wide.
        case wipe(WipeOrder, progress: Double, feather: Double)
        /// Copies of the layer laid out by `layout`, each one the last turned,
        /// scaled, faded, and hue-shifted by the per-copy steps.
        case repeated(layout: CopyLayout, count: Int, scale: Double, rotation: Double,
                      opacity: Double, hueShift: Double, jitter: Double, seed: Int)
        /// A slit scan over the layer's own past: the layer is appended to
        /// `history`, a ring the renderer keeps across frames, and every pixel
        /// of the output is read from the frame held that `delay` names there.
        case slitScan(history: LayerHistory, delay: SlitScanDelay)
        /// Thermal-camera rendering of the layer's alpha shape: heat blooming
        /// inside, a halo radiating outside, mapped through a palette.
        case heatmap(colors: [SIMD4<Float>], contour: Double, innerGlow: Double,
                     outerGlow: Double, angle: Double, noise: Double, phase: Double)
        /// Swirling smoke trapped inside (and leaking out of) the layer's alpha
        /// shape, over a glassy body fill.
        case gemSmoke(colors: [SIMD4<Float>], body: SIMD4<Float>, innerSwirl: Double,
                      outerSwirl: Double, innerGlow: Double, outerGlow: Double,
                      offset: Double, scale: Double, angle: Double, phase: Double)
        /// Luminance melt: the layer liquified by a warped noise field and
        /// poured through a four-stop palette, its brightness steering the
        /// field back.
        case melt(colors: [SIMD4<Float>], scale: Double, warp: Double,
                  liquify: Double, blend: Double, phase: Double)
        /// Every drawn pixel held as a color source, and the color let out into
        /// the empty space between them until it settles.
        case diffuse(threshold: Double, sharpness: Double)

        // Measured fields -----------------------------------------------------
        /// Measure how far every pixel is from the nearest place the layer crosses
        /// `threshold`, and which way that place lies. Beyond `maxDistance` the
        /// measurement stops (and the ladder gets shorter); nil measures the whole layer.
        case distanceField(source: FieldSource, threshold: Double, maxDistance: Double?)
        /// Read a measured field back as a picture: signed distance mapped through a
        /// 256-step ramp over `from`…`to` pixels, wrapped rather than clamped when
        /// `repeating` (which draws the field as contour bands).
        case fieldMap(lut: [SIMD4<Float>], from: Double, to: Double, repeating: Bool)
        /// Average every pixel with the square of the given radius around it, over a
        /// summed-area table, so the cost does not grow with the radius.
        case boxBlur(radius: Double)
        /// Cut each pixel against the average of the `window`-wide square around it
        /// rather than against one number for the whole layer (nil sizes the window at
        /// an eighth of the layer). A pixel goes dark where it sits `bias` below that
        /// local average.
        case adaptiveThreshold(window: Double?, bias: Double, inverted: Bool)

        // Layer styles --------------------------------------------------------
        /// A band of paint `width` pixels wide along the layer's edge, placed by
        /// `align`; the paint is linear rgb with its opacity.
        case outline(width: Double, color: SIMD4<Float>, align: StrokeAlign)
        /// The layer's alpha blurred by `radius`, moved by `offset`, and painted
        /// under the layer, or (`inside`) read inverted and held inside it.
        case shadow(offset: Vector2, radius: Double, color: SIMD4<Float>, inside: Bool)
        /// Paint fading over `radius` pixels from the layer's edge, outward and
        /// under it, or (`inside`) inward over it.
        case glow(radius: Double, color: SIMD4<Float>, inside: Bool)
        /// A band of light on the layer's edge with colored spots racing around it.
        case edgeGlow(width: Double, colors: [SIMD4<Float>], spots: Int, spotSize: Double,
                      pulse: Double, bloom: Double, center: Vector2, phase: Double)
        /// The band `width` pixels in from the edge raised into a lit slope.
        case bevel(width: Double, depth: Double, profile: BevelProfile, angle: Double,
                   elevation: Double, highlight: SIMD4<Float>, shadow: SIMD4<Float>)
    }

    let kind: Kind

    /// The name and pixel radius of a filter that spreads light over a radius,
    /// `nil` for the rest.
    var spread: (name: String, radius: Double)? {
        switch kind {
        case let .gaussianBlur(radius): return ("gaussianBlur", radius)
        case let .bloom(_, _, radius): return ("bloom", radius)
        case let .halation(_, radius, _, _): return ("halation", radius)
        default: return nil
        }
    }

    /// A user-supplied `Shader` as a one-input filter: it reads this layer with
    /// `sample(info, uv)` and returns a new color. Use with `filtered(_:)` /
    /// `postProcess(_:)`.
    public static func shader(_ shader: Shader) -> Filter { Filter(kind: .shader(shader)) }

    // MARK: Blur & glow

    /// A size, a cut, or a strength as a filter holds it: never below 0, and a number
    /// whatever arithmetic made it (the top is the most light a layer can hold). A
    /// radius divided by a count that was still 0 is no reason to end a frame.
    static func held(_ value: Double, to most: Double = 65_504) -> Double {
        value > 0 ? min(value, most) : 0
    }

    /// An angle or a place as a filter holds it: a number the GPU can hold too, and
    /// 0 when the arithmetic behind it made none.
    static func number(_ value: Double) -> Double {
        value.isFinite ? min(max(value, -65_504), 65_504) : 0
    }

    /// A Gaussian blur. `radius` is the blur extent in pixels (the kernel sigma);
    /// larger is softer. Backed by a hardware Gaussian kernel. The border is read as
    /// running on past the layer, so a picture blurred to its edge keeps its tone there.
    public static func gaussianBlur(radius: Double) -> Filter {
        Filter(kind: .gaussianBlur(radius: held(radius)))
    }

    /// Bloom (glow). Pixels brighter than `threshold` bleed light into their
    /// surroundings: the bright parts are extracted, blurred by `radius` pixels, and
    /// added back at `amount`. The result is the original image *plus* its glow, ready
    /// to composite (often additively). Brightness is the max color channel (so a
    /// vivid full-brightness mark blooms whatever its hue); `threshold` runs 0…1
    /// over the linear-light frame, so values above 1 (HDR highlights) bloom hardest.
    ///
    /// On a dark ground set `threshold` just above the ground. The cut is made pixel by
    /// pixel, and a light a pixel or two across dims pixel by pixel as it slides between
    /// them, so under a high threshold its glow comes and goes; the nearer the cut is to
    /// the ground, the steadier it holds. What lies past the canvas counts as dark: a
    /// light that leaves takes its glow with it, and a bright ground that fills the
    /// canvas glows less along its sides.
    public static func bloom(threshold: Double = 0.6,
                             amount: Double = 1,
                             radius: Double = 16) -> Filter {
        Filter(kind: .bloom(threshold: held(threshold),
                            intensity: held(amount),
                            radius: held(radius)))
    }

    /// Halation, the fringe film shows around its brightest highlights. Light that
    /// passes through the emulsion reflects off the base and exposes the layers
    /// again around the point it entered, reddest because the red-sensitive
    /// layer sits deepest. The pixels above `threshold` (the max channel, as
    /// `.bloom` reads it, over the linear-light frame) are blurred by `radius` pixels,
    /// colored by `tint`, and added back at `amount`. Unlike a glow, the halo only
    /// lands where the emulsion still has room: each channel takes it in
    /// proportion to how far it sits below white, so a white core stays white and
    /// gains a warm ring, and a frame with nothing above the threshold comes
    /// back byte for byte. The halo is the blurred highlight times the tint, so
    /// `.white` keeps each highlight's own color in its fringe. The tint's alpha is the
    /// halo's strength, so a clear tint leaves the layer as it was.
    public static func halation(threshold: Double = 0.8,
                                amount: Double = 1,
                                radius: Double = 24,
                                tint: Color = Color(red: 1, green: 0.35, blue: 0.1)) -> Filter {
        // The light the tint lets through, and beside it how bright that is, which is
        // the share of the halo that covers what the layer is drawn over.
        let straight = tint.linearRGBA
        func share(_ value: Float) -> Float { value > 0 ? min(value, 1) : 0 }
        func channel(_ value: Float) -> Float { value.isFinite ? value : 0 }
        let strength = share(straight.w)
        let light = SIMD3(channel(straight.x), channel(straight.y), channel(straight.z)) * strength
        let brightest = share(max(light.x, light.y, light.z))
        return Filter(kind: .halation(threshold: held(threshold),
                                      radius: held(radius),
                                      tint: SIMD4(light.x, light.y, light.z, brightest),
                                      amount: held(amount)))
    }

    // MARK: Color & tone

    /// A color grade: an additive `brightness` offset, `contrast` pivoting around
    /// mid-gray (1 = unchanged), `saturation` toward or past gray (0 = grayscale,
    /// 1 = unchanged, >1 = punchier), and a `hue` rotation in turns (0…1 wraps the
    /// wheel). All default to no-op, so pass only what you want.
    ///
    /// Contrast works on grays as a sketch writes them: at 0 every pixel is
    /// `Color(white: 0.5)`, and at 2 `Color(white: 0.4)` becomes `Color(white: 0.3)`
    /// while `Color(white: 0.6)` becomes `Color(white: 0.7)`. The other three work
    /// on light, so `brightness` adds light and `saturation` keeps a color's
    /// luminance.
    public static func colorGrade(brightness: Double = 0, contrast: Double = 1,
                                  saturation: Double = 1, hue: Double = 0) -> Filter {
        Filter(kind: .colorGrade(brightness: brightness, contrast: max(0, contrast),
                                 saturation: max(0, saturation), hue: hue))
    }

    /// Invert toward the photographic negative. `amount` 1 is a full invert; lower
    /// values cross-fade with the original. The negative is of the color as
    /// written: `Color(white: 0.25)` comes back `Color(white: 0.75)`.
    public static func invert(amount: Double = 1) -> Filter {
        Filter(kind: .invert(amount: min(max(amount, 0), 1)))
    }

    /// Posterize: quantize each channel to `levels` flat steps for a banded,
    /// screen-printed look. `levels` is clamped to at least 2. The steps are evenly
    /// spaced as written, so three levels are black, `Color(white: 0.5)`, and white.
    public static func posterize(levels: Double = 4) -> Filter {
        Filter(kind: .posterize(levels: max(2, levels)))
    }

    /// Threshold to two tones at `value` brightness (0…1). `softness` widens the
    /// transition into a smooth ramp; 0 is a hard cut. The value is a gray as a
    /// sketch writes it: `threshold(0.5)` cuts at `Color(white: 0.5)`, and a color
    /// falls on the side of the gray that is as bright as it is.
    public static func threshold(_ value: Double = 0.5, softness: Double = 0) -> Filter {
        Filter(kind: .threshold(value: value, softness: max(0, softness)))
    }

    /// A warm sepia tone, blended over the original by `amount` (1 = full sepia).
    public static func sepia(amount: Double = 1) -> Filter {
        Filter(kind: .sepia(amount: min(max(amount, 0), 1)))
    }

    /// The layer as somebody with the given color vision sees it.
    ///
    /// Put it on the whole frame with `postProcess(.colorVision(.deuteranopia))`
    /// to check that a piece still reads. The matrix belongs in linear light,
    /// which is what a layer already holds, so nothing is encoded on the way in
    /// or out.
    ///
    /// ```swift
    /// postProcess(.colorVision(.deuteranopia))
    /// ```
    public static func colorVision(_ vision: ColorVision) -> Filter {
        Filter(kind: .colorVision(vision))
    }

    /// A channel mixer: every channel of the result is a weighted sum of the
    /// input's red, green, blue, and alpha plus an offset, read off a
    /// `ColorMatrix`. `.gray` mixes the display's gray, `.gray(red:green:blue:)`
    /// a gray to a recipe, `.swapping(_:_:)` trades two channels, and a matrix
    /// built row by row does anything else a mixer can. The multiply runs in
    /// linear light on the straight color, so a half-transparent layer keeps
    /// its edges, and the identity matrix changes no byte.
    ///
    /// ```swift
    /// layer.filtered(.channelMixer(.swapping(.red, .blue)))
    /// layer.filtered(.channelMixer(ColorMatrix(red: [1, 0, 0, 0, 0.1])))
    /// ```
    public static func channelMixer(_ matrix: ColorMatrix) -> Filter {
        Filter(kind: .channelMixer(rows: matrix.shaderRows))
    }

    /// Duotone: remap the image's luminance between two colors (shadows toward
    /// `dark`, highlights toward `light`), blended over the original by `amount`.
    public static func duotone(dark: Color, light: Color, amount: Double = 1) -> Filter {
        Filter(kind: .duotone(dark: dark.linearRGBA, light: light.linearRGBA,
                              amount: min(max(amount, 0), 1)))
    }

    /// Gradient map: read the image's luminance and look its color up along `ramp`
    /// (shadows at 0, highlights at 1), blended over the original by `amount`. A
    /// fast way to recolor a grayscale field or restyle a scene through a palette.
    public static func gradientMap(_ ramp: Ramp, amount: Double = 1) -> Filter {
        Filter(kind: .gradientMap(lut: bakeLUT { ramp.color(at: $0) },
                                  amount: min(max(amount, 0), 1)))
    }

    /// Gradient map through a `Colormap` (viridis, magma, turbo, …).
    /// A two-channel layer drawn as arrows: the picture of a wind, a gradient, a
    /// velocity, or any field whose red is an x and green a y. One arrow per cell of
    /// `spacing` pixels reads the vector at the cell's center, in the field's own units
    /// (a `Sim.shader` state stores whatever its kernel wrote; a `.gradient` or
    /// `.distanceField` layer its direction), times `scale` into pixels, and draws it
    /// from that center as a shaft with two barbs, `width` pixels wide, in `color`.
    /// A vector longer than the spacing is cut to it, so the arrows say direction and
    /// `scale` says how much of the magnitude is shown; one shorter than half a pixel
    /// draws nothing. The result is ink over transparency, so it composites over the
    /// field it reads or over anything else, and a stack of two filters (`.gradientMap`
    /// under `.arrows`) is the usual picture of a two-channel simulation.
    ///
    /// ```swift
    /// drawImage(wind.filtered(.arrows(spacing: 24, scale: 40)).image, 0, 0)
    /// ```
    public static func arrows(spacing: Double = 24, scale: Double = 1, color: Color = .white,
                              width: Double = 1.5) -> Filter {
        Filter(kind: .arrows(spacing: max(2, spacing), scale: scale, color: color.linearRGBA,
                             width: max(0.5, width)))
    }

    public static func gradientMap(_ colormap: Colormap, amount: Double = 1) -> Filter {
        Filter(kind: .gradientMap(lut: bakeLUT { colormap.color(at: $0) },
                                  amount: min(max(amount, 0), 1)))
    }

    /// A look from a lookup table: move every color through a `ColorLUT`, the
    /// table a grading tool exports as a `.cube` file (a film emulation, a
    /// grade, a print look) or one built in code, blended over the original by
    /// `amount`. The table is read on the encoded picture, as it was authored,
    /// and a cube by tetrahedral interpolation. Read the file once, in
    /// `setup()`.
    ///
    /// ```swift
    /// postProcess(.lut(.warmPrint))                 // the bundled look
    /// layer.filtered(.lut(look, amount: 0.5))       // half way toward it
    /// ```
    public static func lut(_ table: ColorLUT, amount: Double = 1) -> Filter {
        Filter(kind: .lut(table, amount: min(max(amount, 0), 1)))
    }

    /// Soft proof: show the layer as a printing condition will reproduce it. The
    /// colors ink cannot reach come in, the blacks lift to what ink can actually
    /// do, and with `simulatesPaper` the stock's own color arrives too.
    ///
    /// ```swift
    /// let press = SoftProof(.genericCMYK)
    /// postProcess(.softProof(press))                                // proofed
    /// postProcess(.softProof(press, warning: .magenta))             // and what will not survive
    /// postProcess(.softProof(press, warning: .magenta, amount: 0))  // flag only, colors untouched
    /// ```
    ///
    /// The profile round trip is baked into a lattice once per printing
    /// condition (about 4 ms) and sampled per pixel after that, so proofing
    /// live costs one pass. `warning`, when given, paints every color the
    /// destination cannot hold in that color instead. See
    /// `Docs/Output/PrintColor.md`.
    public static func softProof(_ proof: SoftProof, warning: Color? = nil,
                                 amount: Double = 1) -> Filter {
        Filter(kind: .softProof(lut: ProofLUTCache.lut(for: proof),
                                warning: warning?.linearRGBA,
                                amount: min(max(amount, 0), 1)))
    }

    /// Soft proof against a printer profile, from an sRGB canvas: the short
    /// form of `softProof(SoftProof(...))`.
    public static func softProof(_ profile: ICCProfile, intent: RenderingIntent = .relative,
                                 simulatesPaper: Bool = false, warning: Color? = nil,
                                 amount: Double = 1) -> Filter {
        softProof(SoftProof(profile, intent: intent, simulatesPaper: simulatesPaper),
                  warning: warning, amount: amount)
    }

    // MARK: Stylize & optical

    /// Smooth the stair-stepped edges in a layer that a fragment shader wrote pixel
    /// by pixel: a `generate(_:)` pattern, a raymarched field, an imported shader, or
    /// a finished chain. Those have no coverage of their own, and none of the
    /// renderer's other anti-aliasing reaches them, so a hard edge inside one comes
    /// out as a staircase. This pass works from the finished image alone: it finds
    /// each edge by brightness, follows it to both ends, and reads the layer back a
    /// fraction of a pixel across it, which turns the steps into a ramp.
    ///
    /// `threshold` is the contrast an edge needs before the pass touches it at all
    /// (lower reaches fainter edges and costs more), `quality` how far it may follow
    /// one (a long, nearly flat edge needs the longer look), and `amount` how much of
    /// the result to keep, so `amount: 0` hands the layer back unchanged.
    ///
    /// It reads pixels, not shapes, so it cannot tell a stair-step from detail that
    /// is genuinely one pixel wide, and it softens both. That is why it is a filter
    /// you place rather than something every layer gets.
    public static func antialias(amount: Double = 1, threshold: Double = 0.125,
                                 quality: RenderQuality = .default) -> Filter {
        Filter(kind: .antialias(amount: min(max(amount, 0), 1),
                                threshold: min(max(threshold, 0.01), 1), quality: quality))
    }

    /// The layer's frequency spectrum: what it is made of, wave by wave, instead
    /// of pixel by pixel. Slow, smooth gradients sit near the middle of the
    /// result and fine detail out at the edges, so the picture becomes a map of
    /// its own scales.
    ///
    /// ```swift
    /// let plate = makeRenderTarget(width: 512, height: 512)
    /// withTarget(plate) { background(.black); fill(.white); drawCircle(256, 256, 90) }
    /// drawImage(plate.filtered(.fourier()).filtered(.spectrum()).image, 0, 0)
    /// ```
    ///
    /// Three things are worth knowing. The layer has to be square and its side a
    /// power of two (512, 1024), which is what the transform works on; a layer
    /// that is not comes back untouched with a note. The result is not a picture
    /// but a pair of numbers per texel (red the real part, green the imaginary
    /// one), so look at it through `.spectrum()` and turn it back into a picture
    /// with `.inverseFourier()`. And it transforms one channel, the linear
    /// luminance unless you name another.
    ///
    /// Between the two, a layer drawn over the spectrum multiplies it, which is
    /// filtering by scale: keep the middle and the picture comes back soft, keep
    /// the outside and only its edges come back.
    public static func fourier(of channel: FourierChannel = .luminance) -> Filter {
        Filter(kind: .fourier(channel))
    }

    /// A spectrum turned back into a picture: the exact opposite of `fourier`,
    /// so the two with nothing in between hand back the channel that went in.
    /// The result is gray (one channel went in, one comes out).
    public static func inverseFourier() -> Filter {
        Filter(kind: .inverseFourier)
    }

    /// A spectrum as something to look at: the strength of each wave as gray.
    /// The lowest frequencies of an ordinary picture are tens of thousands of
    /// times the highest, so the scale is compressed by a logarithm and `gain`
    /// decides how hard. The useful range is wide (a few thousand to a few
    /// million): raise it until the faint high frequencies come up out of the
    /// black, and drop it if the middle floods.
    public static func spectrum(gain: Double = 12_000) -> Filter {
        Filter(kind: .spectrum(gain: max(1, gain)))
    }

    /// Sobel edge detection: bright edges on black, scaled by `intensity`. A quick
    /// outline / comic-ink pass.
    public static func edges(amount: Double = 1) -> Filter {
        Filter(kind: .edges(intensity: max(0, amount)))
    }

    /// Unsharp sharpen: emphasize local detail by `amount` (0 = unchanged).
    public static func sharpen(amount: Double = 1) -> Filter {
        Filter(kind: .sharpen(amount: max(0, amount)))
    }

    /// Vignette: darken toward the corners. `radius` (0…1) sets where the darkening
    /// begins from center, `softness` how gradually it falls off, `amount` how dark.
    public static func vignette(amount: Double = 0.5, radius: Double = 0.75,
                                softness: Double = 0.45) -> Filter {
        Filter(kind: .vignette(amount: min(max(amount, 0), 1),
                               radius: max(0, radius), softness: max(0.001, softness)))
    }

    /// Chromatic aberration: pull the color channels apart, the way cheap glass, a
    /// misprinted plate, or a lens wide open does. `amount` is the split in fractions
    /// of the canvas, and `mode` chooses which of those pictures you get (see
    /// `Dispersion`; the default scales each channel about the center).
    ///
    /// ```swift
    /// layer.filtered(.chromaticAberration(amount: 0.012))                     // a lens
    /// layer.filtered(.chromaticAberration(amount: 0.01, mode: .offset(angle: .pi / 4)))
    /// layer.filtered(.chromaticAberration(amount: 0.02, mode: .edges))        // edges only
    /// ```
    ///
    /// `spectral: true` takes a whole set of wavelength taps along the split instead of
    /// three, which turns three hard ghosts into a continuous rainbow smear; it is the
    /// single largest jump in quality here, and it costs a tap count the `quality` tier
    /// sets. `amount: 0` always hands the layer back unchanged.
    ///
    /// Every tap is unpremultiplied before its channel is read, so a layer with soft
    /// edges of its own keeps them instead of growing a dark rim. Past the frame edge
    /// the sampler clamps, so a flat `.offset` smears its border strip inward, the way
    /// a misregistered plate does.
    ///
    /// See `Combine.disperse(amount:mode:spectral:quality:)` to drive the amount from a
    /// second layer.
    public static func chromaticAberration(amount: Double = 0.005,
                                           mode: Dispersion = .magnify,
                                           spectral: Bool = false,
                                           quality: RenderQuality = .default) -> Filter {
        Filter(kind: .chromaticAberration(amount: amount, mode: mode,
                                          spectral: spectral, quality: quality))
    }

    /// Halftone dot screen: render the image as a grid of dots whose size tracks
    /// brightness, `scale` cells across, the grid rotated by `angle` (radians).
    public static func halftone(scale: Double = 60, angle: Double = .pi / 5) -> Filter {
        Filter(kind: .halftone(scale: max(1, scale), angle: angle))
    }

    /// Ordered (Bayer 4×4) dithering: quantize to `levels` steps per channel with a
    /// patterned threshold, the retro look that fakes more shades than it has.
    /// The levels are even steps of the gray as you write it, the shades
    /// `posterize(levels:)` gives: four levels are `Color(white:)` 0, 1/3, 2/3,
    /// and 1. The pattern mixes the two levels around a tone so their average
    /// light is the tone's, and a flat field comes back as bright as it went in.
    /// `pixelSize` sizes the dither cells in pixels; raise it for chunky blocks (it
    /// also keeps the pattern visible when the layer is later drawn smaller, since a
    /// 1-pixel pattern averages away under minification).
    public static func dither(levels: Double = 2, pixelSize: Double = 1) -> Filter {
        Filter(kind: .dither(levels: max(2, levels), pixelSize: max(1, pixelSize)))
    }

    /// Two-tone ordered dither: screen the image's tone into the Bayer pattern in
    /// exactly two colors, `light` where it's bright and `dark` where it isn't, the
    /// 1-bit / newsprint look in any palette. `bias` shifts the cut (positive
    /// lightens, negative darkens), and `pixelSize` sizes the pattern cells in
    /// pixels. Either color may be transparent, so the dark half can drop out.
    public static func dither(dark: Color, light: Color, bias: Double = 0,
                              pixelSize: Double = 1) -> Filter {
        Filter(kind: .ditherDuo(dark: dark.linearRGBA, light: light.linearRGBA,
                                bias: min(max(bias, -1), 1), pixelSize: max(1, pixelSize)))
    }

    /// Per-pixel noise at `amount`, the same at every tone. `seed` picks the
    /// pattern; feed it `time` or `frameCount` for noise that moves, and it stays
    /// noise however large the number gets. It clamps at black, so a black field
    /// comes up as a scatter of specks; for the grain of a film stock, which
    /// leaves black black, see `filmGrain`.
    public static func grain(amount: Double = 0.08, seed: Double = 0) -> Filter {
        Filter(kind: .grain(amount: max(0, amount), seed: seed))
    }

    /// Where in its noise `grain` reads for a seed: an offset in pixels, under
    /// 8,300 across and 12,500 down, laid out from one of 4,093 numbers the
    /// seed's bits pick. The noise is a hash of the pixel's position, and a
    /// float keeps a position's fraction only while the position is small, so
    /// the seed is turned into a nearby place here, where the arithmetic is
    /// exact, rather than added to the position at whatever size it came in.
    /// A seed of 0 reads at 0.
    static func grainPlace(of seed: Double) -> (x: Double, y: Double) {
        let pattern = Int(grainBits(of: seed) % 4093)
        return (Double(pattern % 64) * 131, Double(pattern / 64) * 197)
    }

    /// Film grain, the way a stock carries it. A developed frame is a scatter of
    /// grains, so its noise follows the tone: none where nothing developed and
    /// none where every grain did, most in the middle. Each channel is perturbed by
    /// `amount` times the square root of its own tone times what is left to white,
    /// on the displayed picture rather than in linear light, so `amount` is the
    /// grain's spread at mid-gray as a fraction of the way to white (0.05 is about
    /// twelve levels of a display byte). The grains are clumps `size` pixels
    /// across, and a flat region keeps its mean as displayed, so grain never
    /// lifts or darkens the picture you see. (In light the same flat rises a
    /// little, 1.3% over mid-gray at the default and a fifth at 0.2, since the
    /// lighter half of the grain adds more light than the darker half takes away.)
    /// Relative to the tone the spread is largest in the darkest
    /// shades, so a near-black area shows the speckle first while a true black
    /// stays clean. `seed` picks the pattern; feed it `frameCount` for the
    /// fresh grain every frame of a film has.
    public static func filmGrain(amount: Double = 0.05, size: Double = 2, seed: Double = 0) -> Filter {
        Filter(kind: .filmGrain(amount: max(0, amount), size: max(0.5, size), seed: seed))
    }

    /// The whole number a film-grain `seed` reaches the shader as: a hash of
    /// the seed's bits kept to 24 of them, so a seed, fractional or a frame
    /// count in the millions, picks one of 16,777,216 patterns, and the value
    /// stays exact in a float on either side of the web door.
    static func grainPattern(of seed: Double) -> Int {
        Int(grainBits(of: seed) >> 40)
    }

    /// A seed's bits, mixed: what both grains pick their pattern from, so a
    /// fractional seed and a whole one a hair away are unrelated patterns.
    static func grainBits(of seed: Double) -> UInt64 {
        var h = seed.bitPattern
        h ^= h >> 33; h = h &* 0xFF51_AFD7_ED55_8CCD; h ^= h >> 33
        h = h &* 0xC4CE_B9FE_1A85_EC53; h ^= h >> 33
        return h
    }

    /// Pixelate (mosaic): collapse the image into square blocks `size` canvas-pixels
    /// across. `channel` keeps the full color (default) or reads one channel out as a
    /// gray value; an optional `tint` recolors that gray.
    public static func pixelate(size: Double = 16, channel: PixelChannel = .color,
                                tint: Color? = nil) -> Filter {
        Filter(kind: .pixelate(size: max(1, size), channel: channel, tint: tint?.linearRGBA))
    }

    /// Line screen: the brightness-driven bar effect, each cell painting a centered
    /// bar whose width tracks its brightness, `scale` cells across, rotated by `angle`
    /// (radians), with `softness`-wide bar edges, in `foreground` over `background`.
    public static func lineScreen(scale: Double = 80, softness: Double = 0.5,
                                  angle: Double = 0,
                                  foreground: Color = .black,
                                  background: Color = .white) -> Filter {
        Filter(kind: .lineScreen(scale: max(1, scale), softness: max(0, softness),
                                 angle: angle, foreground: foreground.linearRGBA,
                                 background: background.linearRGBA))
    }

    // MARK: Color & tone (continued)

    /// Solarize (Sabattier): invert the tones above `value` while leaving the shadows,
    /// the part-positive, part-negative darkroom look. `softness` blurs the fold.
    /// The value and the negative are of the color as written, channel by channel.
    public static func solarize(_ value: Double = 0.5, softness: Double = 0.05) -> Filter {
        Filter(kind: .solarize(value: min(max(value, 0), 1), softness: max(0, softness)))
    }

    /// White balance. `amount` warms (>0, toward orange) or cools (<0, toward blue);
    /// `tint` pushes toward magenta (>0) or green (<0). Both clamp to ±1.
    public static func temperature(amount: Double = 0.3, tint: Double = 0) -> Filter {
        Filter(kind: .temperature(amount: min(max(amount, -1), 1), tint: min(max(tint, -1), 1)))
    }

    /// Vibrance: a smart saturation that lifts the muted colors most and the already-vivid
    /// ones least (so it punches up a flat image without blowing skin tones). Negative dulls.
    public static func vibrance(amount: Double = 0.5) -> Filter {
        Filter(kind: .vibrance(amount: min(max(amount, -1), 2)))
    }

    /// Print a layer of accumulated light as a picture. The layer's linear values
    /// (an `Accumulator`'s mean, a `noClear` pile) are scaled by `exposure`, rolled
    /// off through the Reinhard curve `x / (1 + x)` so nothing ever clips, and laid
    /// on `ground`, which is added *after* the curve as a display color and never
    /// touched by it: the paper the light is printed on. The sum is written as the
    /// display value itself rather than re-encoded, which is what gives a
    /// sandpainting its deep midtones. Alpha comes out 1. For a picture rather
    /// than a pile of light, `.exposure` plus the frame's `toneMap` is the ordinary
    /// route.
    public static func develop(exposure: Double = 1, ground: Color = .black) -> Filter {
        Filter(kind: .develop(exposure: max(0, exposure),
                              ground: SIMD4<Float>(Float(ground.red), Float(ground.green),
                                                   Float(ground.blue), 1)))
    }

    /// Exposure in `stops` (linear-light): +1 doubles the light, −1 halves it.
    public static func exposure(stops: Double = 0) -> Filter {
        Filter(kind: .exposure(gain: pow(2, stops)))
    }

    /// Levels: pull `blackPoint` down to black and `whitePoint` up to white (both 0…1),
    /// then bend the midtones by `gamma` (>1 darkens, <1 lifts). The photo-tool staple.
    /// Both points are grays as a sketch writes them, so `blackPoint: 0.25` sends
    /// `Color(white: 0.25)` to black. A channel above the white point is white, and
    /// light that was already past white stays as bright as it was.
    public static func levels(blackPoint: Double = 0, whitePoint: Double = 1,
                              gamma: Double = 1) -> Filter {
        Filter(kind: .levels(blackPoint: min(max(blackPoint, 0), 1),
                             whitePoint: min(max(whitePoint, 0), 1), gamma: max(0.01, gamma)))
    }

    /// Colorama: the hue wheel laid `cycles` times along the image's brightness, turning a
    /// gradient into rainbow bands. Each pixel takes the wheel's color for its own
    /// brightness and keeps its brightness, so black stays black, a gray takes a color,
    /// and white is the wheel's color where its turns end. The bands sit evenly along a
    /// ramp of grays as a sketch writes them. `shift` rotates the whole wheel (animate it
    /// to spin).
    public static func colorama(cycles: Double = 1, shift: Double = 0) -> Filter {
        Filter(kind: .colorama(cycles: cycles, shift: shift))
    }

    /// Luma key: make the image transparent outside the `low`…`high` brightness band (so a
    /// dark or light backdrop drops out). `inverted` keeps the band and cuts the rest instead.
    /// The band's ends are grays as a sketch writes them: `low: 0.5` drops what is
    /// darker than `Color(white: 0.5)`.
    public static func lumaKey(low: Double = 0.1, high: Double = 1, inverted: Bool = false) -> Filter {
        Filter(kind: .lumaKey(low: min(max(low, 0), 1), high: min(max(high, 0), 1), inverted: inverted))
    }

    // MARK: Blur (continued)

    /// Directional (motion) blur: smear along `angle` (radians) over `distance`, a
    /// fraction of the layer's height, the streak of a moving subject. The smear
    /// is one length whichever way it runs, on a layer of any shape, and a thin
    /// mark comes out as one streak however long the smear is.
    public static func motionBlur(angle: Double = 0, distance: Double = 0.04) -> Filter {
        Filter(kind: .motionBlur(angle: angle, distance: max(0, distance)))
    }

    /// How a motion blur lays its taps over a smear `length` texels long. The
    /// smear is a row of taps a texel apart or closer, and it is taken in two
    /// rows: `fine` taps close together that cover one stride, then `coarse`
    /// taps a stride apart over that result. Tap for tap the two rows are the
    /// one long row of `fine * coarse` taps (a tap of the second row lands the
    /// first row's taps exactly where the long row's next `fine` taps sit), for
    /// about twice the square root of its taps. A smear of no length is one
    /// tap in each row, which hands the texel back as it is.
    struct MotionBlurTaps: Equatable {
        /// Taps in the first row, and the texels from one to the next.
        var fine: Int
        var fineStep: Double
        /// Taps in the second row, and the texels from one to the next.
        var coarse: Int
        var coarseStep: Double
    }

    static func motionBlurTaps(length: Double) -> MotionBlurTaps {
        // Each row holds 64 taps at most (the fragment's own limit), which
        // covers a smear of 4,096 texels with no tap over a texel from the
        // next. Past that the taps spread, and past 65,536 the length is held.
        let length = length.isFinite ? min(max(0, length), 65536) : 0
        let coarse = min(64, max(1, Int(length.squareRoot().rounded(.up))))
        let stride = length / Double(coarse)
        let fine = min(64, max(1, Int(stride.rounded(.up))))
        return MotionBlurTaps(fine: fine, fineStep: stride / Double(fine), coarse: coarse, coarseStep: stride)
    }

    /// Zoom (radial) blur: smear every pixel toward the center by `amount` of its
    /// own distance from it (0 to 1), the rushing-toward-you streak. The streak
    /// is longest at the corners and nothing at the middle; its taps sit a pixel
    /// apart or closer, so a thin mark comes out as one streak.
    public static func radialBlur(amount: Double = 0.1) -> Filter {
        Filter(kind: .radialBlur(amount: max(0, amount)))
    }

    /// Bilateral blur: smooth flat areas while keeping edges sharp (the cartoon/denoise
    /// base). `radius` is the blur extent in pixels, `sigma` how different a neighbor's
    /// color may be before it stops blending (smaller = more edges preserved).
    public static func bilateral(radius: Double = 4, sigma: Double = 0.2) -> Filter {
        Filter(kind: .bilateral(radius: max(1, radius), sigma: max(0.001, sigma)))
    }

    // MARK: Stylize & optical (continued)

    /// Emboss: light the luminance slope along `angle` as a gray relief, like stamped metal.
    /// `amount` scales the relief; flat areas sit at mid-gray.
    public static func emboss(amount: Double = 1, angle: Double = 0) -> Filter {
        Filter(kind: .emboss(amount: amount, angle: angle))
    }

    /// Oil paint (Kuwahara): flatten detail into paint-like patches while keeping edges
    /// crisp. `radius` is the brush size in pixels (bigger = broader strokes, and costlier —
    /// it samples ~4·(radius+1)² texels, so keep it small).
    public static func oilPaint(radius: Double = 4) -> Filter {
        Filter(kind: .oilPaint(radius: min(max(radius, 1), 8)))
    }

    /// Cross-hatch: shade the image with layered diagonal pen strokes that thicken as it
    /// darkens, in `foreground` over `background`. `scale` sets the hatch density.
    public static func crosshatch(scale: Double = 80, foreground: Color = .black,
                                  background: Color = .white) -> Filter {
        Filter(kind: .crosshatch(scale: max(1, scale), foreground: foreground.linearRGBA,
                                 background: background.linearRGBA))
    }

    /// Cel / toon shading: flatten the image into `levels` brightness bands and ink the
    /// edges over them (`edges` scales the outline strength), the cartoon look.
    public static func toon(levels: Double = 4, edges: Double = 1) -> Filter {
        Filter(kind: .toon(levels: max(2, levels), edges: max(0, edges)))
    }

    /// Median: replace each pixel with the median of its 3×3 neighborhood, knocking out
    /// speckle and stray pixels while leaving edges sharp.
    /// XDoG: the picture as a pen-and-ink drawing. A line goes where the picture has
    /// an edge, solid ink where it is dark, and the rest is left as paper, in
    /// `foreground` over `background`. Underneath, two blurs of the brightness are
    /// subtracted (the smaller one `radius` pixels wide, the other 1.6 times that),
    /// the difference is pushed over the tone by `sharpening`, and the result is cut
    /// at `threshold`: paper above it, ink below, through a ramp `softness` wide (0 is
    /// a hard step). The blur is taken across each edge and its response gathered
    /// `flow` pixels along it, following the edge's own direction, which is what
    /// makes the lines run continuous rather than break into speckle; `flow: 0`
    /// leaves that out.
    ///
    /// The picture is read as its perceptual brightness over the paper, so an edge in
    /// a shadow counts as much as one in the light, `threshold` is quoted on the
    /// 0…1 scale a display shows, and empty space on a transparent layer reads as
    /// paper rather than as ink (a transparent `background` counts as white paper for
    /// that reading and stays transparent in the result). Bigger `radius` draws
    /// bolder lines at a cost that grows with it; it is capped at 12.
    public static func xdog(radius: Double = 2, sharpening: Double = 20,
                            threshold: Double = 0.3, softness: Double = 0.2,
                            flow: Double = 3,
                            foreground: Color = .black, background: Color = .white) -> Filter {
        Filter(kind: .xdog(radius: min(max(radius, 0.5), 12), sharpening: max(0, sharpening),
                           threshold: threshold, softness: max(0, softness),
                           flow: min(max(flow, 0), 16),
                           foreground: foreground.linearRGBA, background: background.linearRGBA))
    }

    /// Brushwork: the picture as paint laid on in patches that follow its own flow.
    /// Each pixel becomes the average of the flattest of eight overlapping sectors of
    /// a brush around it, so detail flattens into patches while edges stay crisp. The
    /// brush is an ellipse drawn out along whatever edge runs through the pixel, so
    /// the patches read as strokes along the picture's contours rather than square
    /// dabs (`.oilPaint` is the plain, square-quadrant ancestor). `radius` is the
    /// brush size in pixels. `stretch` is the most the brush is elongated along an
    /// edge, as an aspect ratio: 1 keeps it round, and the default of 4 is the
    /// technique's own tuning. `sharpness` is how decisively the flattest sector wins
    /// over the others: higher is flatter and more poster-like, and 0 blends every
    /// sector alike, which is only a soft blur. The picture is read as the colors a
    /// display shows over white paper, so empty space on a transparent layer counts
    /// as paper, and the result keeps the layer's own alpha. The cost grows with the
    /// square of `radius`, which is capped at 12.
    public static func brushwork(radius: Double = 6, stretch: Double = 4,
                                 sharpness: Double = 8) -> Filter {
        Filter(kind: .brushwork(radius: min(max(radius, 1), 12),
                                stretch: min(max(stretch, 1), 16),
                                sharpness: min(max(sharpness, 0), 16)))
    }

    /// Shock: the picture flattened into regions with crisp edges, the
    /// coherence-enhancing filter. Each round smooths the layer along its own flow
    /// (the direction of least change at every pixel, read from the structure
    /// tensor) and sharpens it across that flow: where the brightness across an edge
    /// bends toward bright, a pixel takes the brightest pixel within reach; where it
    /// bends toward dark, the darkest. A soft transition snaps to a step, and
    /// everything along an edge is drawn out into one coherent stroke. `iterations`
    /// is how many rounds, and so the level of abstraction: 2 is a light clean-up,
    /// 10 a poster. `flow` is how far along the flow each round smooths, in pixels,
    /// adapted to how clear the direction is (a clear straight edge gets the whole
    /// reach, a flat or curved neighborhood a quarter of it). `radius` is how far
    /// across an edge the shock reaches, in pixels, which sets the edge scale.
    /// `smoothing` blurs the brightness the shock reads its sign from, so texture
    /// finer than it stops making edges and flattens into regions, and `threshold`
    /// is the curvature under which nothing is sharpened, which keeps nearly flat
    /// regions from breaking into shocks. No color is invented: every pixel is a
    /// blend, along its own contour, of colors the layer holds. The picture is read
    /// as the colors a display shows over white paper, so empty space on a
    /// transparent layer counts as paper, and the result keeps the layer's alpha.
    /// The cost grows with `iterations` times `flow`; `iterations` is capped at 12.
    public static func shock(iterations: Int = 3, flow: Double = 6, radius: Double = 2,
                             smoothing: Double = 0, threshold: Double = 0.005) -> Filter {
        Filter(kind: .shock(iterations: min(max(iterations, 1), 12),
                            flow: min(max(flow, 1), 16),
                            radius: min(max(radius, 1), 6),
                            smoothing: min(max(smoothing, 0), 8),
                            threshold: max(threshold, 0)))
    }

    /// Hatching: the picture as pen work, its strokes running along its own flow.
    /// The direction at every pixel is read from the structure tensor, the same
    /// flow `brushwork` and `shock` follow, so the strokes bend around a face or a
    /// fold instead of running across it the way the fixed screen of `crosshatch`
    /// does. How many go down is the picture's own tone: the ink covers about as
    /// much of the paper as the picture is dark, so the drawing holds its light
    /// and shade with nothing but line. `spacing` is the distance between strokes
    /// in pixels, and so how fine the pen is; `length` is how far one runs before
    /// it ends, in pixels, with a short length making a stipple of dashes and a
    /// long one a comb. `directions` is how many layers stack as the tone darkens:
    /// 1 hatches one way only and cannot reach the deepest tones, 2 crosses the
    /// first layer with a second at right angles once the first has done what it
    /// can, and 3 lays a third between them. The picture is read as the colors a
    /// display shows over white paper, so empty space on a transparent layer
    /// counts as paper and is left bare; `background: .clear` keeps it that way in
    /// the result. The cost grows with `directions` times `length`.
    public static func hatching(spacing: Double = 6, length: Double = 14,
                                directions: Int = 2, foreground: Color = .black,
                                background: Color = .white) -> Filter {
        Filter(kind: .hatching(spacing: min(max(spacing, 1.5), 48),
                               length: min(max(length, 2), 96),
                               directions: min(max(directions, 1), 3),
                               foreground: foreground.linearRGBA,
                               background: background.linearRGBA))
    }

    public static func median() -> Filter { Filter(kind: .median) }

    /// Contour: draw dark iso-brightness lines (a contour every `1/levels` of the range)
    /// over the image at `intensity`, turning tone into a topographic map.
    public static func contour(levels: Double = 10, amount: Double = 1) -> Filter {
        Filter(kind: .contour(levels: max(1, levels), intensity: min(max(amount, 0), 1)))
    }

    /// CMYK halftone: separate the image into cyan/magenta/yellow/black and screen each as
    /// rotated dots at the classic print angles. `scale` sets the dot frequency.
    public static func cmykHalftone(scale: Double = 70) -> Filter {
        Filter(kind: .cmykHalftone(scale: max(1, scale)))
    }

    /// Normal map: read the image as a height field and output its surface normal as an RGB
    /// vector (the bluish bump-map look), ready to feed `displace` or the `.vector` field of
    /// `lineIntegralConvolution`. `amount` exaggerates the slope. A flat area is written as
    /// `Color(red: 0.5, green: 0.5, blue: 1)`, the color those two read as no direction.
    public static func normalMap(amount: Double = 1) -> Filter {
        Filter(kind: .normalMap(strength: max(0, amount)))
    }

    /// The curated material a `relight` shades the height field with: `matte`
    /// clay, `metal` (reflections tinted by the surface color), wet `glass`
    /// (a sharp glint plus a bright edge rim), grainy `sand` (a roughened
    /// surface with tiny glints), or `liquid` (a smooth wet sheen that also
    /// refracts the image beneath).
    public enum RelightFinish: Sendable {
        case matte, metal, glass, sand, liquid

        /// The shader's finish index (kept in step with `ollin_fx_relight`).
        var rawIndex: Float {
            switch self {
            case .matte:  return 0
            case .metal:  return 1
            case .glass:  return 2
            case .sand:   return 3
            case .liquid: return 4
            }
        }
    }

    /// Relight: read the layer as a height map (bright = raised), turn its
    /// slopes into a surface, and light that surface with a curated material
    /// `finish`, so a noise field or a simulation reads as embossed physical
    /// matter. `angle` (radians) sets where the light comes from, `elevation`
    /// (0 grazing … π/2 overhead) how low it rakes, `height` exaggerates the
    /// relief, `intensity` scales the light, and `color` overrides the material
    /// color (by default the layer keeps its own). The cheap 2D cousin of the
    /// 3D materials.
    public static func relight(_ finish: RelightFinish = .matte,
                               angle: Double = -.pi * 0.75, elevation: Double = 0.9,
                               height: Double = 2, intensity: Double = 1,
                               color: Color? = nil) -> Filter {
        Filter(kind: .relight(finish: finish, angle: angle,
                              elevation: min(max(elevation, 0.05), .pi / 2),
                              height: max(0, height), intensity: max(0, intensity),
                              color: color?.linearRGBA))
    }

    /// Iridescence: wash the content with the shifting rainbow sheen of a soap film or
    /// oil slick. The colors come from thin-film interference (each channel cycling at
    /// its own wavelength, so the bands run through the film color order), swirled by a
    /// noise field and following the content's own shading. `amount` (0…1) blends the
    /// sheen over the original, `scale` sets how fine the swirl is, `bands` how many
    /// color cycles the film runs through (more = busier rainbow), and `shift` slides
    /// the colors: feed it your `time` for a sheen that flows.
    public static func iridescence(amount: Double = 0.7, scale: Double = 2.5,
                                   bands: Double = 2.5, shift: Double = 0) -> Filter {
        Filter(kind: .iridescence(amount: min(max(amount, 0), 1), scale: max(0.001, scale),
                                  bands: max(0, bands), shift: shift))
    }

    /// Glitter: scatter twinkling sparkle flecks across the content, a dense dust of
    /// small glints plus occasional bright cross-flare flashes, landing only where
    /// something is drawn. `density` is the fleck grid resolution (cells across the
    /// layer), `amount` the sparkle brightness (flashes run past 1.0 in linear light,
    /// so a following `.bloom` makes them glow), `size` scales the flecks, and
    /// `saturation` tints them from white (0) toward each fleck's own color (1).
    /// `phase` drives the twinkle: feed it your `time` so the glitter sparkles.
    public static func glitter(density: Double = 90, amount: Double = 1,
                               size: Double = 1, saturation: Double = 0.3,
                               phase: Double = 0) -> Filter {
        Filter(kind: .glitter(density: max(4, density), amount: max(0, amount),
                              size: min(max(size, 0.25), 3), saturation: min(max(saturation, 0), 1),
                              phase: phase))
    }

    /// Thin film, measured: wash the content with the colors a real film shows,
    /// worked out per wavelength (a `quality`-sized set of taps) instead of a styled
    /// rainbow, so the bands follow the film color order a soap bubble drains
    /// through. `thickness` is the film's mean depth in nanometers (about 100 for
    /// the near-clear film, 300 to 600 for the strong colors, toward 1500 for the
    /// pale crowded bands), `variation` how many nanometers the swirl adds and
    /// removes, `ior` the film's refractive index (1.35 soap, 1.45 oil), `scale` how
    /// fine the swirl is, and `shift` slides the swirl: feed it your `time` for a
    /// draining film. The stylized sibling is `iridescence`; this one buys the real
    /// interference spectrum, including the pale washed-out look of a thick film.
    public static func thinFilm(amount: Double = 0.7, thickness: Double = 420,
                                variation: Double = 280, ior: Double = 1.35,
                                scale: Double = 2.5, shift: Double = 0,
                                quality: RenderQuality = .default) -> Filter {
        Filter(kind: .thinFilm(amount: min(max(amount, 0), 1),
                               thickness: min(max(thickness, 20), 2000),
                               variation: min(max(variation, 0), 1200),
                               ior: min(max(ior, 1.05), 2.5),
                               scale: max(0.001, scale), shift: shift, quality: quality))
    }

    /// Diffraction grating: split the content into rainbow orders along `angle`, the
    /// way a bright light streaks across a groove pattern. Each side of the image
    /// repeats `orders` times, every repeat offset by wavelength (red reaching
    /// farther than blue, the grating equation), so bright marks stretch into
    /// spectral streaks while the image itself stays put. `amount` is the first
    /// order's reach (a fraction of the layer), `falloff` how much dimmer each
    /// further order is, and `quality` the wavelength tap count (more taps, smoother
    /// rainbow). Run it on bright-on-dark content and follow with `.bloom` for the
    /// full lens-flare sparkle.
    public static func diffraction(amount: Double = 0.05, angle: Double = 0,
                                   orders: Int = 2, falloff: Double = 0.55,
                                   quality: RenderQuality = .default) -> Filter {
        Filter(kind: .diffraction(amount: max(0, amount), angle: angle,
                                  orders: Double(min(max(orders, 1), 3)),
                                  falloff: min(max(falloff, 0), 1), quality: quality))
    }

    // MARK: Retro / optical

    /// Scanlines: darken alternating horizontal lines, the CRT look. `count` is how many
    /// lines span the height, `intensity` (0…1) how dark the gaps go.
    public static func scanlines(count: Double = 240, amount: Double = 0.4) -> Filter {
        Filter(kind: .scanlines(count: max(1, count), intensity: min(max(amount, 0), 1)))
    }

    /// Glitch: tear random blocks of rows sideways and split their channels, the corrupted-
    /// signal look. `amount` is the max jump (fraction of width); feed `seed` `time`/`frameCount`
    /// so it flickers.
    public static func glitch(amount: Double = 0.1, seed: Double = 0) -> Filter {
        Filter(kind: .glitch(amount: max(0, amount), seed: seed))
    }

    /// CRT: the full old-monitor look in one pass — `curvature` bows the screen, `scanline`
    /// (0…1) darkens the lines, the corners vignette, and `aberration` fringes the edges.
    public static func crt(curvature: Double = 0.15, scanline: Double = 0.3,
                           aberration: Double = 0.004) -> Filter {
        Filter(kind: .crt(curvature: max(0, curvature), scanline: min(max(scanline, 0), 1),
                          aberration: max(0, aberration)))
    }

    // MARK: Distortion

    /// Kaleidoscope: fold the image into `segments` mirrored wedges around the center, the
    /// wheel rotated by `angle` (radians). Coordinates outside the layer mirror-repeat in.
    public static func kaleidoscope(segments: Double = 6, angle: Double = 0) -> Filter {
        Filter(kind: .kaleidoscope(segments: max(1, segments), angle: angle))
    }

    /// Swirl (twirl): wind the image into a vortex, rotating by `angle` (radians) strongest at
    /// `center`, easing to none at `radius` (in fractions of the layer). `center` is also in
    /// fractions of the layer (top-left origin, the middle by default), so a cursor-driven
    /// vortex is `center: Vector2(mouseX / width, mouseY / height)`.
    public static func swirl(angle: Double = 3, radius: Double = 0.5,
                             center: Vector2 = Vector2(0.5, 0.5)) -> Filter {
        Filter(kind: .swirl(angle: angle, radius: max(0.001, radius), center: center))
    }

    /// Droste: the picture inside itself, without end. The ring between `inner` and the layer's
    /// edge is repeated at every scale, so a copy of the picture sits in the middle of the
    /// picture, with a copy in the middle of that one, and so on.
    ///
    /// - Parameters:
    ///   - inner: The radius of the hole in the middle, as a fraction of the layer's shorter
    ///     side. It is also how much smaller each copy is than the one around it.
    ///   - twist: How many copies one turn around the middle steps down. `0` leaves the copies
    ///     as plain concentric rings; `1` winds them into the single spiral of the Escher
    ///     construction, and a negative value winds it the other way. Whole numbers close on
    ///     themselves; anything between leaves a visible seam.
    ///   - zoom: How far the picture has fallen into itself, in copies. Add `1` and the picture
    ///     is exactly back where it started, so `zoom: time * 0.2` is an endless fall that
    ///     loops every five seconds.
    ///   - center: Where the middle sits, in fractions of the layer (top-left origin).
    ///   - angle: Turn the whole thing, in radians.
    public static func droste(inner: Double = 0.35, twist: Double = 1, zoom: Double = 0,
                              center: Vector2 = Vector2(0.5, 0.5),
                              angle: Double = 0) -> Filter {
        Filter(kind: .droste(inner: min(max(inner, 0.001), 0.99), twist: twist,
                             zoom: zoom, center: center, rotation: angle))
    }

    /// Bulge / pinch: a radial lens within `radius` of `center`. `amount` > 0 bulges (fisheye
    /// magnifying the center), < 0 pinches (sucks toward it); the warp eases back to the image
    /// at `radius`. `center` is in fractions of the layer (top-left origin, the middle by
    /// default), so a cursor-driven lens is `center: Vector2(mouseX / width, mouseY / height)`.
    public static func bulge(amount: Double = 0.5, radius: Double = 0.5,
                             center: Vector2 = Vector2(0.5, 0.5)) -> Filter {
        Filter(kind: .bulge(amount: max(-0.95, min(amount, 4)), radius: max(0.001, radius),
                            center: center))
    }

    /// Wave: ripple the image sinusoidally. `vertical` false ripples rows side to side, true
    /// ripples columns up and down. `amplitude` is the shift as a fraction of the
    /// layer's height, whichever way it runs, so the same number moves a row as
    /// far as it moves a column on a layer of any shape. `frequency` is the
    /// cycles across the layer, `phase` slides the wave (animate it).
    public static func wave(amplitude: Double = 0.02, frequency: Double = 8,
                            phase: Double = 0, vertical: Bool = false) -> Filter {
        Filter(kind: .wave(amplitude: max(0, amplitude), frequency: frequency,
                           phase: phase, vertical: vertical))
    }

    /// Ripple: concentric waves spreading from `center`, like a drop in water.
    /// `amplitude` is the shift (fraction of the layer), `frequency` the number of rings,
    /// `phase` moves them outward (animate it). `center` is in fractions of the layer
    /// (top-left origin, the middle by default), so the drop can land where the cursor is.
    public static func ripple(amplitude: Double = 0.02, frequency: Double = 12,
                              phase: Double = 0,
                              center: Vector2 = Vector2(0.5, 0.5)) -> Filter {
        Filter(kind: .ripple(amplitude: max(0, amplitude), frequency: frequency, phase: phase,
                             center: center))
    }

    /// Mirror: reflect one half of the image onto the other. `vertical` false mirrors left↔
    /// right, true mirrors top↔bottom; `flipped` chooses which half is the source.
    public static func mirror(vertical: Bool = false, flipped: Bool = false) -> Filter {
        Filter(kind: .mirror(vertical: vertical, flipped: flipped))
    }

    /// Polar warp: bend the image around the center by remapping between Cartesian and polar
    /// coordinates, blended by `amount` (1 = full warp), a tunnel / fold effect.
    public static func polar(amount: Double = 1) -> Filter {
        Filter(kind: .polar(amount: min(max(amount, 0), 1)))
    }

    /// Tile: repeat the image in a `count`×`count` grid. `mirrored` flips alternate cells so
    /// the tiling is seamless (a mirror-repeat) instead of hard-edged.
    public static func tile(count: Double = 3, mirrored: Bool = false) -> Filter {
        Filter(kind: .tile(count: max(1, count), mirrored: mirrored))
    }

    /// Perturb: warp the image by its own internal fbm noise (no map needed), for a
    /// smoky / heat-haze ripple. `amount` is the displacement as a fraction of the
    /// layer's height, the same distance across as down. `scale` is the noise
    /// frequency, `phase` animates it.
    public static func perturb(amount: Double = 0.03, scale: Double = 4, phase: Double = 0) -> Filter {
        Filter(kind: .perturb(amount: max(0, amount), scale: max(0.001, scale), phase: phase))
    }

    /// Lens distortion: the radial distortion of a real lens. A point at a distance
    /// `r` from `center`, with `r` a fraction of the distance to the farthest corner,
    /// reads the layer at `r * (1 + amount * r² + quartic * r⁴)`, the Brown-Conrady
    /// radial model. Above zero, `amount` is a barrel: straight lines bow outward,
    /// the corners read past the layer's edge, and what read past it is transparent.
    /// Below zero it is a pincushion: lines bow inward and the corners pull in from
    /// the edge. `quartic` bends the corners while leaving the middle alone. With
    /// `fillsFrame` the read is scaled so no empty border shows, at the cost of the
    /// outermost picture. Zero coefficients change no byte.
    ///
    /// ```swift
    /// layer.filtered(.lensDistortion(amount: 0.3))                    // a barrel
    /// layer.filtered(.lensDistortion(amount: -0.2, fillsFrame: true)) // a pincushion, full frame
    /// ```
    public static func lensDistortion(amount: Double = 0.2, quartic: Double = 0,
                                      center: Vector2 = Vector2(0.5, 0.5),
                                      fillsFrame: Bool = false) -> Filter {
        Filter(kind: .lensDistortion(amount: amount, quartic: quartic, center: center,
                                     fillsFrame: fillsFrame))
    }

    /// Corner pin: lay the layer onto four points, its corners landing on them and
    /// every point between following, so straight lines stay straight while parallel
    /// edges may meet, as a picture thrown onto a wall from an angle does. The points
    /// are in fractions of the layer (top-left origin), clockwise from the top left,
    /// and each defaults to its own corner, so moving one corner is one argument.
    /// Outside the four points the result is transparent. Four points with no area
    /// between them (three in a line, two on top of each other, a bow tie) show
    /// nothing; the unit square pinned to itself changes no byte.
    ///
    /// ```swift
    /// layer.filtered(.cornerPin(topRight: Vector2(0.9, 0.15), bottomRight: Vector2(0.85, 0.8)))
    /// ```
    public static func cornerPin(topLeft: Vector2 = Vector2(0, 0), topRight: Vector2 = Vector2(1, 0),
                                 bottomRight: Vector2 = Vector2(1, 1),
                                 bottomLeft: Vector2 = Vector2(0, 1)) -> Filter {
        Filter(kind: .cornerPin(topLeft: topLeft, topRight: topRight,
                                bottomRight: bottomRight, bottomLeft: bottomLeft))
    }

    // MARK: Design filters

    /// The flute layout `flutedGlass` slices the image into: straight `lines`,
    /// unevenly-spaced `irregular` lines, a sinuous `wave`, a `zigzag`, or a 2D
    /// `eggCrate` cell pattern.
    public enum FluteShape: Sendable {
        case lines, irregular, wave, zigzag, eggCrate

        /// The shader's shape index (kept in step with `ollin_fx_fluted_glass`).
        var rawIndex: Float {
            switch self {
            case .lines: return 0
            case .irregular: return 1
            case .wave: return 2
            case .zigzag: return 3
            case .eggCrate: return 4
            }
        }
    }

    /// The refraction profile within each flute of `flutedGlass`: a `prism`
    /// wedge, a rounded `lens`, a flat-centered `contour`, a sawtooth `cascade`,
    /// or a nearly-`flat` pane.
    public enum FluteProfile: Sendable {
        case prism, lens, contour, cascade, flat

        /// The shader's profile index (kept in step with `ollin_fx_fluted_glass`).
        var rawIndex: Float {
            switch self {
            case .prism: return 0
            case .lens: return 1
            case .contour: return 2
            case .cascade: return 3
            case .flat: return 4
            }
        }
    }

    /// Fluted (reeded) glass: the image seen through ribbed architectural glass.
    /// Each of the `flutes` refracts its slice of the image through `profile`,
    /// with bright hairlines and shadow ramps at the flute boundaries. `shape`
    /// bends the flute layout, `distortion` scales the refraction, `shift` slides
    /// it, `stretch` streaks the image along the flutes near their borders,
    /// `blur` frosts the glass, `edges` softens samples pushed off the layer,
    /// `margins` (canvas pixels) leaves a plain undistorted frame around the
    /// glass, and `angle` (radians) rotates the whole assembly.
    public static func flutedGlass(flutes: Double = 80, shape: FluteShape = .lines,
                                   profile: FluteProfile = .prism,
                                   distortion: Double = 0.5, shift: Double = 0,
                                   stretch: Double = 0, blur: Double = 0,
                                   edges: Double = 0.25, highlights: Double = 0.1,
                                   shadows: Double = 0.25, margins: Insets = .zero,
                                   angle: Double = 0) -> Filter {
        Filter(kind: .flutedGlass(flutes: min(max(flutes, 3), 300), shape: shape,
                                  profile: profile, distortion: min(max(distortion, 0), 1),
                                  shift: min(max(shift, -1), 1), stretch: min(max(stretch, 0), 1),
                                  blur: min(max(blur, 0), 1), edges: min(max(edges, 0), 1),
                                  highlights: min(max(highlights, 0), 1),
                                  shadows: min(max(shadows, 0), 1), margins: margins,
                                  angle: angle))
    }

    /// Water: the image seen through shallow rippling water. Broad `waves`
    /// wobble it, fine caustic `refraction` shimmers it (`layering` adds a
    /// second finer caustic octave), and bright caustic
    /// filaments wash over it in `highlight`. `scale` sizes the ripple field,
    /// `edges` (0…1) lets the distortion reach the layer's borders, and `phase`
    /// animates the water: feed it your `time`.
    public static func water(scale: Double = 1, waves: Double = 0.3,
                             refraction: Double = 0.1, layering: Double = 0.5,
                             edges: Double = 0.8,
                             highlightAmount: Double = 0.07, highlightColor: Color = .white,
                             phase: Double = 0) -> Filter {
        Filter(kind: .water(scale: min(max(scale, 0.05), 7), waves: min(max(waves, 0), 1),
                            refraction: min(max(refraction, 0), 1),
                            layering: min(max(layering, 0), 1), edges: min(max(edges, 0), 1),
                            highlights: min(max(highlightAmount, 0), 1),
                            highlight: highlightColor.linearRGBA, phase: phase))
    }

    /// Paper: lay the image onto a synthesized sheet of paper, embossed by its
    /// relief. The height field mixes tooth (`roughness`), curly `fiber`
    /// filaments, `crumples` facets, long fold creases (`folds`), and ink-drop
    /// speckles (`drops`); `contrast` steepens the lighting, `seed` re-rolls the
    /// creases and speckles. `paper` is the sheet color where the layer is
    /// transparent, `shading` the relief tint. Static by design.
    public static func paperTexture(paper: Color = .white,
                                    shading: Color = Color(hex: 0x9FADBC),
                                    contrast: Double = 0.3, roughness: Double = 0.4,
                                    fiber: Double = 0.3, crumples: Double = 0.3,
                                    folds: Double = 0.65, drops: Double = 0.2,
                                    seed: Double = 5.8) -> Filter {
        Filter(kind: .paperTexture(paper: paper.linearRGBA, shading: shading.linearRGBA,
                                   contrast: min(max(contrast, 0), 1),
                                   roughness: min(max(roughness, 0), 1),
                                   fiber: min(max(fiber, 0), 1),
                                   crumples: min(max(crumples, 0), 1),
                                   folds: min(max(folds, 0), 1),
                                   drops: min(max(drops, 0), 1), seed: seed))
    }

    /// Liquid metal: render the layer's alpha shape as flowing chrome. Diagonal
    /// reflectance bands compress and wrap along the silhouette as if the shape
    /// were inflated, with chromatic fringing on the band edges. `repetition`
    /// sets the band count, `softness` blurs them, `dispersion` splits the
    /// channels, `distortion` wobbles the flow, `contour` strengthens the
    /// silhouette wrap, `angle` (radians) turns the bands, `tint` color-burns
    /// the chrome, and `phase` flows it: feed it your `time`. Draw a shape into
    /// a layer, then filter it. The bands and their highlights are one
    /// composition laid over the layer's own box, so on a layer that is not
    /// square they run corner to corner and a turn is a turn of that box. The
    /// wrap along the silhouette and the wobble of `distortion` are measured in
    /// pixels, the same across as down.
    public static func liquidMetal(repetition: Double = 2, softness: Double = 0.1,
                                   dispersion: Double = 0.3, distortion: Double = 0.07,
                                   contour: Double = 0.4, angle: Double = 1.2217,
                                   tint: Color = .white, phase: Double = 0) -> Filter {
        Filter(kind: .liquidMetal(repetition: min(max(repetition, 1), 10),
                                  softness: min(max(softness, 0), 1),
                                  dispersion: min(max(dispersion, -1), 1),
                                  distortion: min(max(distortion, 0), 1),
                                  contour: min(max(contour, 0), 1), angle: angle,
                                  tint: tint.linearRGBA, phase: phase))
    }

    /// Holographic foil: render the layer's alpha shape as a crumpled sheet of
    /// holographic foil. The sheet is a `FacetField`, `facets` when handed one
    /// (in canvas pixels, so a sheet built over the canvas lands where it was
    /// built, on a layer kept at any scale), otherwise `FacetField.crumpled` over the layer at `spacing`
    /// pixels and `crinkle` depth from `seed`, which a sketch can build for
    /// itself to draw the same creases. A stepped rainbow of `bands` (the
    /// `Ramp`; `.holographic` by default) runs across the sheet at `bandAngle`
    /// in stripes `bandWidth` pixels wide, and every facet moves the stripes by
    /// `bandShift` pixels times its tilt, which is what breaks the rainbow at
    /// each crease. A light at `lightAngle` in the canvas plane and
    /// `lightElevation` above it shades the facets, lights or darkens the
    /// creases (`creases` scales their width, 0 draws none), and puts a cross
    /// glint on the corners of the facets that face it hardest (`glints` scales
    /// them, and they pass 1.0 so a `.bloom` after carries them). `relief` is
    /// how many pixels of height one unit of the layer's own luminance adds at
    /// a facet's corners, so a mark drawn into the layer presses into the foil
    /// as creases; 0 reads the layer only as a silhouette and a tint. `amount`
    /// mixes the foil over the layer, 0 leaving it untouched, and `phase`
    /// sweeps the bands one cycle per `2π`: feed it your `time`, and turn
    /// `lightAngle` with it to make the sheet move.
    public static func holographicFoil(facets: FacetField? = nil, spacing: Double = 56,
                                       crinkle: Double = 0.6, seed: Int = 1,
                                       bands: Ramp = .holographic, bandWidth: Double = 36,
                                       bandAngle: Double = -0.6, bandShift: Double = 90,
                                       lightAngle: Double = -2.2, lightElevation: Double = 0.9,
                                       relief: Double = 0, creases: Double = 1,
                                       glints: Double = 1, amount: Double = 1,
                                       phase: Double = 0) -> Filter {
        Filter(kind: .holographicFoil(facets: facets, spacing: max(spacing, 4),
                                      crinkle: min(max(crinkle, 0), 4), seed: seed,
                                      bands: bands,
                                      bandWidth: max(bandWidth, 1), bandAngle: bandAngle,
                                      bandShift: bandShift, lightAngle: lightAngle,
                                      lightElevation: min(max(lightElevation, 0), .pi / 2),
                                      relief: max(relief, 0), creases: min(max(creases, 0), 4),
                                      glints: min(max(glints, 0), 4), amount: min(max(amount, 0), 1),
                                      phase: phase))
    }

    /// Bubble wrap: a sheet of bubble wrap laid over the layer, over whatever
    /// is already drawn. The bubbles sit on a hex lattice, each a lens
    /// `radius` canvas pixels across with `gap` pixels of flat film between
    /// them, and each magnifies what lies under it by `magnification`, bending
    /// the picture more toward its rim as a dome does. A light at
    /// `lightAngle` in the canvas plane puts a bright meniscus arc on the
    /// side of each bubble toward it and a dark arc on the side away, a
    /// shadow ring around the rim, and a `highlight` spot on the dome. The
    /// film between the bubbles is left as the layer is. `amount` mixes the
    /// sheet over the layer, and a `radius` of 0 (or an `amount` of 0) leaves
    /// every byte as it was.
    public static func bubbleWrap(radius: Double = 26, gap: Double = 6, magnification: Double = 1.4,
                                  lightAngle: Double = -2.2, highlight: Double = 0.7,
                                  amount: Double = 1) -> Filter {
        Filter(kind: .bubbleWrap(radius: max(radius, 0), gap: max(gap, 0),
                                 magnification: min(max(magnification, 1), 4), lightAngle: lightAngle,
                                 highlight: min(max(highlight, 0), 2), amount: min(max(amount, 0), 1)))
    }

    /// Chrome: render the layer's alpha shape as airbrushed lettering chrome,
    /// the logo convention rather than a reflection. A horizon crosses the
    /// shape at `horizon` of the layer's height (0 the top, 1 the bottom), bent
    /// by `warp` pixels in `waves` across the width (a sine, and a cosine at a
    /// second frequency, so the bend never repeats). Above it the `sky` ramp
    /// runs from the top of the layer to the horizon, and below it the `floor`
    /// ramp runs from the horizon to the bottom. At the horizon sit a razor
    /// break of black `breakWidth` pixels tall, a `wire` of the same height
    /// just above it in the sky, and under it the dark `core` band that fades
    /// into the floor over `coreWidth` pixels. The layer's own color tints the
    /// chrome, so a white shape is the classic and a colored one is tinted.
    /// `amount` mixes the chrome over the layer, 0 leaving it untouched, and
    /// `phase` drifts the bend along: feed it your `time`. Draw a word into a
    /// layer, then filter it. The warped horizon and the hard bands are what
    /// read as lettering chrome; `.liquidMetal` is the inflated kind.
    public static func chrome(horizon: Double = 0.5, warp: Double = 8, waves: Double = 1.5,
                              sky: Ramp = .chromeSky, floor: Ramp = .chromeFloor,
                              core: Color = Color(hex: 0x24110A), coreWidth: Double = 14,
                              breakWidth: Double = 2, wire: Color = .white,
                              amount: Double = 1, phase: Double = 0) -> Filter {
        Filter(kind: .chrome(horizon: min(max(horizon, 0), 1), warp: max(warp, 0),
                             waves: max(waves, 0), sky: sky, floor: floor,
                             core: core.linearRGBA, coreWidth: max(coreWidth, 0),
                             breakWidth: max(breakWidth, 0), wire: wire.linearRGBA,
                             amount: min(max(amount, 0), 1), phase: phase))
    }

    // MARK: Optical looks

    /// Anaglyph: the layer as a red-and-cyan stereo print at one parallax.
    /// The red channel is read from a copy of the layer shifted left by half
    /// of `separation` (canvas pixels) and the green and blue channels from a
    /// copy shifted right by the same, the way the two eyes' pictures are
    /// printed over each other for red-and-cyan glasses. A dark mark on a
    /// light ground comes out as a cyan copy and a red copy that overlap in a
    /// fused dark, which is what reads as solid through the glasses, and a
    /// photograph comes out as the classic doubled print. A transparent
    /// pixel counts as white paper, so a drawing over nothing prints as it
    /// would on a white sheet. `amount` mixes the print over the layer, and a
    /// `separation` of 0 leaves every byte as it was. Every pixel shifts by
    /// the same amount here; to shift by depth, hand a depth map to the
    /// `Combine.anaglyph(separation:focus:amount:)` form.
    public static func anaglyph(separation: Double = 8, amount: Double = 1) -> Filter {
        Filter(kind: .anaglyph(separation: max(separation, 0), amount: min(max(amount, 0), 1)))
    }

    /// Mirage: the shimmer over a hot road. Above the `horizon` (a fraction of
    /// the layer's height, 0 the top and 1 the bottom) every row is shifted
    /// sideways by a wavering amount, up to `amount` canvas pixels at the
    /// horizon and fading to nothing at the top, since the hot air sits on
    /// the ground. The waver is two slow waves down the rows and a stepped
    /// jump at every fault, a band of rows that share one offset, `faults`
    /// setting how hard the steps are (0 none, 1 as wide as the waver).
    /// Below the horizon the picture is inverted, the sky mirrored onto the
    /// ground as a mirage is, and shifted by waves that grow with the
    /// distance down, fading back to the ground under that band. `phase`
    /// drifts the waver and the faults: feed it your `time`. An `amount` of 0
    /// leaves the rows where they were, and the inversion with them.
    /// `Filter.mirageShift(y:horizon:faults:amount:phase:)` is the row shift
    /// the filter reads, for a sketch that draws where a row went.
    public static func mirage(horizon: Double = 0.62, faults: Double = 0.5, amount: Double = 14,
                              phase: Double = 0) -> Filter {
        Filter(kind: .mirage(horizon: min(max(horizon, 0.02), 0.98), faults: min(max(faults, 0), 1),
                             amount: max(amount, 0), phase: phase))
    }

    /// The sideways shift, in canvas pixels, that `.mirage` gives the row at
    /// `y` (a fraction of the layer's height, 0 the top) above its horizon:
    /// the two slow waves and the stepped faults, scaled by how near the row
    /// is to the horizon. Rows at or below the horizon carry the inverted
    /// copy's wave instead and answer 0 here. The same numbers the shader
    /// reads, so a sketch can draw a mark where a row has moved to.
    public static func mirageShift(y: Double, horizon: Double = 0.62, faults: Double = 0.5,
                                   amount: Double = 14, phase: Double = 0) -> Double {
        let h = min(max(horizon, 0.02), 0.98)
        guard y < h, amount > 0 else { return 0 }
        let near = y / h
        let strength = near * near
        let wander = 0.6 * sin(y * 31 + phase * 2.1) + 0.4 * sin(y * 73 - phase * 3.3)
        let band = floor(y * 9 + phase * 0.5)
        let fault = (mirageHash(band + 0.5) * 2 - 1) * min(max(faults, 0), 1)
        return max(amount, 0) * strength * (wander + fault)
    }

    /// The float hash the mirage's faults draw from, written in single
    /// precision here so it lands on the shader's value.
    static func mirageHash(_ p: Double) -> Double {
        var v = Float(p)
        v = v * 0.1031
        v -= v.rounded(.down)
        v *= v + 33.33
        v *= v + v
        v -= v.rounded(.down)
        return Double(v)
    }

    /// Schlieren: the knife-edge shading of a density field. The layer's
    /// luminance is read as the density of a gas, and the gradient of that
    /// density along the knife's `angle` (radians, 0 a knife that reads
    /// changes left to right) is mapped to brightness about a mid-gray:
    /// light where the density climbs along the knife and dark where it
    /// falls, so every spine in the layer reads as a lit side and a shaded
    /// side with a razor flip between them, the look of a schlieren
    /// photograph of heat or a shock. `amount` is the gain on the gradient
    /// (1 maps a full change over ten pixels to full light), and a
    /// flat layer comes out mid-gray. The layer's alpha is kept.
    public static func schlieren(angle: Double = 0, amount: Double = 1) -> Filter {
        Filter(kind: .schlieren(angle: angle, amount: max(amount, 0)))
    }

    // MARK: Tape and lens looks

    /// A worn videotape. The picture is read through the tape's warped
    /// coordinates: each of the tape's lines shifted sideways by its own
    /// jitter, re-rolled every frame; a slow wobble that comes and goes in
    /// bursts; a crease, a band of torn lines rolling down the frame while a
    /// burst lasts; and the head-switch band at the bottom, where the last
    /// lines tear sideways. The color is split the way a video signal carries
    /// it, into luma and chroma: the luma is read at the warped point and
    /// stays sharp, while the chroma is averaged over a trail of taps behind
    /// it, so color bleeds past the edges the detail keeps. A slow bar of
    /// brightness rolls up the frame over the result.
    ///
    /// Pass `time` as `phase` to play the tape; the same phase gives the same
    /// picture.
    ///
    /// - Parameters:
    ///   - smear: How far the color trails, in pixels. Positive trails it to
    ///     the right, as a tape does; negative to the left.
    ///   - jitter: The largest sideways step a line takes, in pixels.
    ///   - damage: How bad the tape is: the bursts of wobble, the crease, and
    ///     the head-switch tear (0 none, 1 a worn tape, more a ruined one).
    ///   - amount: The whole look, scaling every part of it. 0 returns the
    ///     layer untouched.
    ///   - phase: The tape's clock, in seconds.
    public static func vhs(smear: Double = 6, jitter: Double = 1, damage: Double = 1,
                           amount: Double = 1, phase: Double = 0) -> Filter {
        Filter(kind: .vhs(smear: smear, jitter: max(jitter, 0), damage: max(damage, 0),
                          amount: max(amount, 0), phase: phase))
    }

    /// The loss of a JPEG file, without writing one. The layer is cut into 8
    /// by 8 blocks from its top-left corner, and each block goes through the
    /// format's own transform: converted to luma and two chroma channels,
    /// taken apart into its 64 cosine coefficients, each coefficient divided
    /// by its step in the quantization table and rounded, then put back
    /// together. The tables are the standard's (the luma and chroma tables of
    /// its Annex K) scaled to `quality` the way the common encoder library
    /// scales them, and the color is stored at half resolution the way most
    /// encoders store it, so a quality reads as it does in an image editor's
    /// export dialog. Toward 10 the fine coefficients round away, the blocks
    /// flatten into tiles with ringing at their edges, and the color falls to
    /// one tint across each 16 by 16 macroblock. The layer's alpha is kept.
    ///
    /// - Parameters:
    ///   - quality: 1 (the most loss) to 100 (the least).
    ///   - subsamplesChroma: Whether the color is averaged over 2 by 2
    ///     pixels before its transform, as most files store it (the color
    ///     then bleeds a little across a sharp colored edge even at 100).
    ///     Off, the color keeps full resolution, and at 100 the picture comes
    ///     back within a level.
    public static func jpeg(quality: Int = 25, subsamplesChroma: Bool = true) -> Filter {
        Filter(kind: .jpeg(quality: min(max(quality, 1), 100), subsamplesChroma: subsamplesChroma))
    }

    /// A tilt-shift lens: a band of the layer kept sharp around a focus line,
    /// with the blur growing smoothly away from it on both sides, so a wide
    /// view reads as a miniature. The band is untouched byte for byte; past
    /// it the blur eases in over `falloff` and reaches a Gaussian of
    /// `radius`, the same as `gaussianBlur(radius:)`.
    ///
    /// - Parameters:
    ///   - focus: Where the focus line crosses the layer's middle column, as a
    ///     fraction of its height (0 the top, 1 the bottom).
    ///   - angle: The focus line's angle, in radians (0 level).
    ///   - band: Half the height of the sharp band, as a fraction of the
    ///     layer's height.
    ///   - falloff: How far past the band the blur takes to reach full, as a
    ///     fraction of the height.
    ///   - radius: The full blur, in pixels, 80 at most.
    public static func tiltShift(focus: Double = 0.55, angle: Double = 0, band: Double = 0.06,
                                 falloff: Double = 0.3, radius: Double = 14) -> Filter {
        Filter(kind: .tiltShift(focus: number(focus), angle: number(angle), band: held(band),
                                falloff: max(held(falloff), 0.001), radius: held(radius, to: 80)))
    }

    /// A blur that fades in across the layer: none before `start`, growing
    /// steadily to a Gaussian of `radius` at `end`, and full past it, where
    /// it is the same as `gaussianBlur(radius:)`. The default runs from the
    /// middle of the layer to its bottom edge, the way a panel blurs what
    /// scrolls under it.
    ///
    /// - Parameters:
    ///   - angle: The direction the blur grows in, in radians (π/2 down).
    ///   - start: Where it begins, as a fraction of the layer's extent along
    ///     that direction.
    ///   - end: Where it reaches full.
    ///   - radius: The full blur, in pixels, 80 at most.
    public static func progressiveBlur(angle: Double = .pi / 2, start: Double = 0.5,
                                       end: Double = 1, radius: Double = 16) -> Filter {
        Filter(kind: .progressiveBlur(angle: number(angle), start: number(start),
                                      end: max(number(end), number(start) + 0.001),
                                      radius: held(radius, to: 80)))
    }

    /// A light leak: light bleeding into the frame from `anchor`, the way it
    /// fogs film past a camera's worn seal. A hot bloom at the anchor,
    /// stretched along the beam toward the middle of the frame, sits in a
    /// broad shoulder with streak bands running parallel to the beam and
    /// fading with the distance in. The beam's heading and the light's
    /// strength drift slowly with `phase`. The field runs through `colors`
    /// (the fringe, the body, and the hot core, then white where it
    /// overexposes) and is screened over the layer as emitted light: it adds
    /// where the layer is dark, raises the alpha over a transparent layer,
    /// and never darkens a pixel.
    ///
    /// - Parameters:
    ///   - anchor: Where the light comes in, in fractions of the layer (the
    ///     default sits on the right edge).
    ///   - spread: How far the light reaches into the frame, as a fraction of
    ///     the height.
    ///   - streaks: The strength of the bands along the beam (0...1).
    ///   - colors: The ramp from the fringe to the hot core, three stops.
    ///   - flicker: How much the light breathes as `phase` runs (0...1).
    ///   - intensity: The light's strength; 1 overexposes the core.
    ///   - phase: The leak's clock, in seconds.
    ///   - seed: Picks another drift and other bands.
    public static func lightLeak(anchor: Vector2 = Vector2(0.95, 0.4), spread: Double = 0.55,
                                 streaks: Double = 0.6,
                                 colors: [Color] = [Color(hex: 0xA63D8F), Color(hex: 0xFF7A2F),
                                                    Color(hex: 0xFFF3C4)],
                                 flicker: Double = 0.35, intensity: Double = 0.4,
                                 phase: Double = 0, seed: Int = 0) -> Filter {
        var stops = colors.prefix(3).map(\.simd4)
        while stops.count < 3 { stops.append(stops.last ?? SIMD4(1, 1, 1, 1)) }
        return Filter(kind: .lightLeak(anchor: anchor, spread: max(spread, 0.01),
                                       streaks: min(max(streaks, 0), 1), colors: stops,
                                       flicker: min(max(flicker, 0), 1), intensity: max(intensity, 0),
                                       phase: phase, seed: seed))
    }

    /// The layer as a sheet of paper peeling up from a corner. Past a fold
    /// line the sheet wraps around a cylinder and, beyond half a turn, lies
    /// flat on top heading back, so the curl shows its underside (the front,
    /// darkening into the crook), its top (the sheet's back, lit from above
    /// with a sheen along it), and the flipped flap. The flat sheet darkens
    /// under the crease and beside the flap, the ground the sheet lifted off
    /// takes a soft shadow just past the curl, and beyond that it is
    /// transparent, so whatever is drawn under the layer shows through.
    ///
    /// - Parameters:
    ///   - amount: How far the peel has gone (0 flat and untouched, 1 peeled
    ///     to the far side).
    ///   - corner: Where it peels from, in fractions of the layer: a corner
    ///     (the default is the bottom right), or a point on an edge to peel
    ///     from that edge.
    ///   - radius: The curl's radius, as a fraction of the layer's diagonal.
    ///   - shading: How much the curl darkens away from the light (0...1).
    ///   - sheen: The highlight along the top of the curl.
    ///   - shadow: The strength of the shadows the curl casts (0...1).
    ///   - back: The color of the sheet's back.
    public static func pagePeel(amount: Double = 0.3, corner: Vector2 = Vector2(1, 1),
                                radius: Double = 0.06, shading: Double = 0.55, sheen: Double = 0.4,
                                shadow: Double = 0.8, back: Color = Color(white: 0.95)) -> Filter {
        Filter(kind: .pagePeel(corner: corner, amount: min(max(amount, 0), 1),
                               radius: min(max(radius, 0.001), 0.5),
                               shading: min(max(shading, 0), 1), sheen: max(sheen, 0),
                               shadow: min(max(shadow, 0), 1), back: back.linearRGBA))
    }

    /// The standard's luma and chroma quantization tables (its Annex K), each
    /// 64 steps in row-major order, scaled to `quality` (1...100) as the
    /// common encoder library scales them: a factor of 5000 / quality below
    /// 50 and 200 - 2 quality above, each step rounded and held between 1 and
    /// 255. The steps are in levels of the eight-bit range.
    static func jpegTables(quality: Int) -> (luma: [Double], chroma: [Double]) {
        let luma: [Double] = [16, 11, 10, 16, 24, 40, 51, 61,
                              12, 12, 14, 19, 26, 58, 60, 55,
                              14, 13, 16, 24, 40, 57, 69, 56,
                              14, 17, 22, 29, 51, 87, 80, 62,
                              18, 22, 37, 56, 68, 109, 103, 77,
                              24, 35, 55, 64, 81, 104, 113, 92,
                              49, 64, 78, 87, 103, 121, 120, 101,
                              72, 92, 95, 98, 112, 100, 103, 99]
        let chroma: [Double] = [17, 18, 24, 47, 99, 99, 99, 99,
                                18, 21, 26, 66, 99, 99, 99, 99,
                                24, 26, 56, 99, 99, 99, 99, 99,
                                47, 66, 99, 99, 99, 99, 99, 99,
                                99, 99, 99, 99, 99, 99, 99, 99,
                                99, 99, 99, 99, 99, 99, 99, 99,
                                99, 99, 99, 99, 99, 99, 99, 99,
                                99, 99, 99, 99, 99, 99, 99, 99]
        let q = min(max(quality, 1), 100)
        let scale = q < 50 ? 5000 / q : 200 - 2 * q
        func scaled(_ table: [Double]) -> [Double] {
            table.map { min(max((Int($0) * scale + 50) / 100, 1), 255) }.map(Double.init)
        }
        return (scaled(luma), scaled(chroma))
    }

    /// Heatmap: render the layer's alpha shape as thermal imaging. Heat blooms
    /// inside the shape and a halo radiates outside, pulsing in slow traveling
    /// waves, mapped through `colors` cold-to-hot (the first stop fades to
    /// transparent). `contour` glows the inner edge, `innerGlow`/`outerGlow`
    /// scale the two fields, `angle` (radians) steers the traveling waves,
    /// `noise` adds thermal grain, and `phase` drives the waves: feed it your
    /// `time`.
    public static func heatmap(colors: [Color] = [Color(hex: 0x0B1026), Color(hex: 0x1E3A8A),
                                                  Color(hex: 0x0EA5E9), Color(hex: 0x67E8F9),
                                                  Color(hex: 0xFDE047), Color(hex: 0xF97316),
                                                  Color(hex: 0xDC2626)],
                               contour: Double = 0.5, innerGlow: Double = 0.5,
                               outerGlow: Double = 0.5, angle: Double = 0,
                               noise: Double = 0, phase: Double = 0) -> Filter {
        let capped = colors.isEmpty ? [Color.white] : Array(colors.prefix(8))
        return Filter(kind: .heatmap(colors: capped.map(\.linearRGBA),
                                     contour: min(max(contour, 0), 1),
                                     innerGlow: min(max(innerGlow, 0), 1),
                                     outerGlow: min(max(outerGlow, 0), 1), angle: angle,
                                     noise: min(max(noise, 0), 1), phase: phase))
    }

    /// Gem smoke: coil swirling smoke inside (and leaking out of) the layer's
    /// alpha shape, over a glassy `body` fill, colored through `colors`. The
    /// inner and outer plumes warp by `innerSwirl`/`outerSwirl` and scale by
    /// `innerGlow`/`outerGlow`; `offset` slides the trapped smoke vertically,
    /// `scale` sizes the plume, `angle` (radians) tilts it, and `phase` coils
    /// it: feed it your `time`. Draw a shape into a layer, then filter it.
    public static func gemSmoke(colors: [Color] = [Color(hex: 0x333333), Color(hex: 0xE7E6DF)],
                                body: Color = Color(hex: 0xFAFAF5),
                                innerSwirl: Double = 0.8, outerSwirl: Double = 0.6,
                                innerGlow: Double = 1, outerGlow: Double = 0.55,
                                offset: Double = 0, scale: Double = 0.8,
                                angle: Double = 0, phase: Double = 0) -> Filter {
        let capped = colors.isEmpty ? [Color.white] : Array(colors.prefix(6))
        return Filter(kind: .gemSmoke(colors: capped.map(\.linearRGBA), body: body.linearRGBA,
                                      innerSwirl: min(max(innerSwirl, 0), 1),
                                      outerSwirl: min(max(outerSwirl, 0), 1),
                                      innerGlow: min(max(innerGlow, 0), 1),
                                      outerGlow: min(max(outerGlow, 0), 1),
                                      offset: min(max(offset, -1), 1),
                                      scale: min(max(scale, 0), 1), angle: angle, phase: phase))
    }

    /// Luminance melt: the layer liquified by a warped noise field and poured
    /// through a four-stop palette. One displacement does double duty: it
    /// warps the field's own domain and shifts where the layer is sampled, so
    /// the picture smears along the field's currents while its brightness
    /// steers the field back. `liquify` is the smear amount, `blend` how much
    /// the image leads the field (`1` reads the liquified photo straight
    /// through the palette), `warp` the field's turbulence, `scale` its zoom.
    /// `colors` is the ramp dark to light; `phase` animates the churn: feed
    /// it your `time`.
    public static func melt(colors: [Color] = [Color(hex: 0x0A0A1A), Color(hex: 0x3A1F7A),
                                               Color(hex: 0xC84FE0), Color(hex: 0xFFE1F5)],
                            scale: Double = 1.5, warp: Double = 4.5,
                            liquify: Double = 0.8, blend: Double = 0.6,
                            phase: Double = 0) -> Filter {
        var stops = colors.isEmpty ? [Color(hex: 0x0A0A1A)] : Array(colors.prefix(4))
        while stops.count < 4 { stops.append(stops[stops.count - 1]) }
        return Filter(kind: .melt(colors: stops.map(\.linearRGBA),
                                  scale: min(max(scale, 0.05), 7),
                                  warp: min(max(warp, 0), 10),
                                  liquify: min(max(liquify, 0), 2),
                                  blend: min(max(blend, 0), 1),
                                  phase: phase))
    }

    // MARK: Diffusion

    /// **Diffusion curves**: hold every pixel you drew as a color source, and let
    /// the color out into the empty space between them until it settles. What
    /// comes back is a smooth field that no gradient can make, because its shape
    /// is decided by where the marks are rather than by a direction and two ends.
    ///
    /// The rule the solve obeys is the one a soap film obeys: away from the
    /// marks, every pixel ends up the average of its four neighbors. That single
    /// sentence is why the result looks the way it does. Nothing overshoots, no
    /// color appears that was not put there, and a mark's influence falls away
    /// smoothly in every direction at once. In the math it is a Laplace solve,
    /// the fill also called harmonic, membrane, or Poisson interpolation. It is
    /// not `poissonDisk`, which scatters points.
    ///
    /// A pixel counts as a source when its alpha is at least `threshold`, so
    /// draw the marks into a layer of their own and filter that:
    ///
    /// ```swift
    /// let marks = makeRenderTarget()
    /// withTarget(marks) {
    ///     strokeWeight(6); stroke(Color(hex: 0xE2544C))
    ///     drawLine(120, 200, 900, 340)
    ///     fill(Color(hex: 0x2B6C8C)); noStroke()
    ///     drawCircle(540, 800, 40)
    /// }
    /// drawImage(marks.filtered(.diffuse()).image, 0, 0)
    /// ```
    ///
    /// `drawDiffusionCurve(_:left:right:)` lays a curve with a different color on
    /// each side, which is the form the technique is named for: the field jumps
    /// across the curve and is smooth everywhere else.
    ///
    /// `sharpness` (0…1) decides how far the solve is pushed, from three rounds
    /// at 0 to six at 1. Each round takes about half of the error left in the
    /// far field, so three leave a few percent and six leave nothing a level
    /// can measure, and they cost in proportion.
    public static func diffuse(threshold: Double = 0.35, sharpness: Double = 0.7) -> Filter {
        Filter(kind: .diffuse(threshold: min(max(threshold, 0.01), 1),
                              sharpness: min(max(sharpness, 0), 1)))
    }

    // MARK: Measured fields

    /// Measure a distance field back out of what the layer already holds: for every
    /// pixel, how far it lies from the nearest edge of the drawn shape, and which way
    /// that edge is. The counterpart of `SDF`, which is the field a sketch *writes*;
    /// this is the one it *reads*.
    ///
    /// The result is a layer like any other, and it chains like one, but its channels
    /// carry measurements rather than a picture:
    ///
    /// - **red**: the distance in pixels, negative *inside* the shape, positive outside
    /// - **green, blue**: the unit direction from this pixel toward that nearest edge
    /// - **alpha**: 1
    ///
    /// so `pixel + direction * abs(distance)` is the edge point itself. That is what a
    /// user `Shader` reads to look up whatever was drawn there (a Voronoi keyed to a
    /// picture), or to push things apart along the direction they are crowded from.
    ///
    /// ```swift
    /// let marks = makeRenderTarget()
    /// withTarget(marks) { fill(.white); drawCircle(540, 540, 200) }
    /// let field = marks.filtered(.distanceField())
    /// drawImage(field.filtered(.fieldMap(.viridis, from: -200, to: 200)).image, 0, 0)
    /// ```
    ///
    /// `from` picks the value the threshold cuts: `.alpha`, the coverage a shape was
    /// drawn with, is the usual one; brightness or a single channel suit a layer with no
    /// transparency in it. Brightness and a channel are read as written, so a
    /// threshold of 0.5 falls on `Color(white: 0.5)`, the gray `threshold(0.5)` cuts
    /// at. The edge is found *between* pixels rather than at their centers, so an
    /// antialiased shape measures to a fraction of a pixel.
    ///
    /// `maxDistance` stops the measurement early. It is both an answer ("I only care
    /// about the first 64 pixels") and the speed parameter, since the flood costs one pass per
    /// doubling of the distance it has to carry. Past it the field reads flat, with a
    /// zero direction, which says "nothing within reach" rather than pointing nowhere.
    public static func distanceField(from source: FieldSource = .alpha,
                                     threshold: Double = 0.5,
                                     maxDistance: Double? = nil) -> Filter {
        Filter(kind: .distanceField(source: source,
                                    threshold: max(0, threshold),
                                    maxDistance: maxDistance.map { max(1, $0) }))
    }

    /// Read a measured `distanceField` back as a picture: its signed distance mapped
    /// through `ramp` across the `from`…`to` window in pixels, where 0 is the edge and
    /// negative is inside. This is what makes a field visible, and it is also how a
    /// field does its work: a ramp that turns over at one distance dilates or erodes the
    /// shape, a narrow dark band draws an outline at a chosen offset, and `repeating`
    /// wraps the ramp instead of clamping it, which draws the field as contour bands.
    public static func fieldMap(_ ramp: Ramp, from: Double = -32, to: Double = 32,
                                repeating: Bool = false) -> Filter {
        Filter(kind: .fieldMap(lut: bakeLUT { ramp.color(at: $0) },
                               from: from, to: to, repeating: repeating))
    }

    /// `fieldMap` through a `Colormap` (viridis, magma, turbo, …).
    public static func fieldMap(_ colormap: Colormap, from: Double = -32, to: Double = 32,
                                repeating: Bool = false) -> Filter {
        Filter(kind: .fieldMap(lut: bakeLUT { colormap.color(at: $0) },
                               from: from, to: to, repeating: repeating))
    }

    /// Average every pixel with the square of `radius` pixels around it.
    ///
    /// The blur itself is the plainest one there is, and the reason to reach for it is
    /// the price rather than the look: it runs over a summed-area table, where the
    /// average of any rectangle is four lookups, so **a radius of 400 costs what a radius
    /// of 4 costs**. A Gaussian is the better-looking blur and the cheaper one while the
    /// radius stays small, so prefer `gaussianBlur` there and come here when the reach is
    /// large or when the radius has to change while a sketch runs.
    ///
    /// ```swift
    /// let layer = makeRenderTarget()
    /// withTarget(layer) { background(.black); fill(.orange); drawCircle(540, 540, 120) }
    /// drawImage(layer.filtered(.boxBlur(radius: 300)).image, 0, 0)
    /// ```
    ///
    /// Three of them in a row come close to a Gaussian, within about two hundredths of
    /// white away from the border, and that is still three filters rather than a kernel
    /// that grows.
    /// A window that hangs over the border averages what is really there, so the edges
    /// keep their brightness instead of fading.
    ///
    /// Two costs are worth knowing, and neither depends on the radius. Building the table
    /// is about twenty passes over the layer, measured at 6 ms of GPU time for a 1080
    /// square, so one of these in a frame is comfortable and a dozen are not. And a
    /// running total spends most of a float's mantissa on itself, which leaves an error
    /// that is *absolute*: divided by the window, it falls away as the window grows. On a
    /// 1080 square that is about 7/255 in the worst corner of a 3-pixel window and under
    /// 1.5/255 from 37 pixels up. Both point the same way: this is the blur for a wide
    /// reach, and `gaussianBlur` is the one for a narrow one.
    public static func boxBlur(radius: Double = 16) -> Filter {
        Filter(kind: .boxBlur(radius: held(radius)))
    }

    /// Cut the layer to two tones, pixel by pixel, against the average of the
    /// neighborhood around each one rather than against a single number for the whole
    /// picture (Bradley & Roth 2007).
    ///
    /// This is what reads lettering off a photograph lit from one side. A global
    /// `threshold` has to pick one value, so it loses the shadowed corner or floods the
    /// lit one; comparing each pixel against its own surroundings keeps hard contrast and
    /// ignores a slow change in illumination, so both corners come out.
    ///
    /// ```swift
    /// let page = makeRenderTarget()
    /// withTarget(page) { drawImage(photo, 0, 0) }
    /// drawImage(page.filtered(.adaptiveThreshold()).image, 0, 0)
    /// ```
    ///
    /// `window` is how wide that neighborhood is, in canvas pixels, and it is
    /// bounded on both sides. It wants to be wider than the marks, so every window
    /// holds both ink and paper: too small and the middle of a thick stroke reads as
    /// its own background and hollows out. And it wants to be narrower than the
    /// lighting it should see past: a window wider than a shadow band averages the
    /// lit paper around the band, and the band comes out solid ink. On a page of text
    /// a window of one or two line heights sits between the two. Left `nil` it is an
    /// eighth of the layer, the published default, which suits a page lit unevenly
    /// across its whole width rather than one crossed by shadows. `bias` is the
    /// *fraction* below the local average a pixel must fall before it goes dark, which
    /// keeps flat paper from breaking up into noise. A fraction rather than a distance
    /// is what makes the cut survive uneven light, since light falling on a page
    /// multiplies what comes back off it. The window costs the same at any width.
    public static func adaptiveThreshold(window: Double? = nil, bias: Double = 0.15,
                                         inverted: Bool = false) -> Filter {
        Filter(kind: .adaptiveThreshold(window: window.map { max(1, $0) },
                                        bias: bias, inverted: inverted))
    }
}

// MARK: - Layer styles

extension Filter {

    /// Draw a band of `color` along the layer's edge, `width` pixels wide: outside
    /// the shape by default, or inside it, or centered on it (`align`), the way a
    /// shape's stroke can sit.
    ///
    /// ```swift
    /// let title = makeRenderTarget()
    /// withTarget(title) { fill(.white); textSize(220); drawText("Ollin", 120, 620) }
    /// drawImage(title.filtered(.outline(width: 8, color: .black)).image, 0, 0)
    /// ```
    ///
    /// The edge is the layer's own, read from its alpha: the band is measured off the
    /// distance field of where the alpha crosses one half, so it follows whatever was
    /// drawn, letters and photographs as well as shapes, and its width is exact to a
    /// fraction of a pixel. Outside, the band is laid under the layer; inside, it
    /// paints over the layer within its coverage; so the layer's own antialiased edge
    /// is composited once and no seam opens between the two. The color's alpha is the
    /// band's opacity, and a band narrower than a pixel fades with its width, so a
    /// width of 0 or a clear color leaves the layer exactly as it was.
    ///
    /// Outside corners come out rounded (a distance field's offset of a corner is an
    /// arc), and anything thinner than the band inside the shape fills solid.
    public static func outline(width: Double = 4, color: Color = .black,
                               align: StrokeAlign = .outside) -> Filter {
        Filter(kind: .outline(width: max(0, width), color: color.linearRGBA, align: align))
    }

    /// A shadow's offset as a filter holds it: each side a number (`held` for a length
    /// that has a direction).
    private static func heldOffset(_ offset: Vector2) -> Vector2 {
        func side(_ value: Double) -> Double { value < 0 ? -held(-value) : held(value) }
        return Vector2(side(offset.x), side(offset.y))
    }

    /// Lay a shadow under the layer: its alpha blurred by `radius` pixels (the same
    /// Gaussian `gaussianBlur` runs), moved by `offset` pixels, and painted in
    /// `color`, whose alpha is the shadow's opacity.
    ///
    /// ```swift
    /// let card = makeRenderTarget()
    /// withTarget(card) { fill(.white); drawRect(center: Vector2(540, 540), width: 520, height: 320) }
    /// drawImage(card.filtered(.dropShadow(offset: Vector2(0, 18), radius: 24)).image, 0, 0)
    /// ```
    ///
    /// The offset is in the canvas's own directions, so a positive `y` drops the
    /// shadow down the page. The shadow shows only where the layer is not opaque, so a
    /// shadow of a translucent layer shows through it as it would under glass, and
    /// the part moved past the canvas's edge is gone rather than smeared along it.
    /// A clear `color` leaves the layer exactly as it was.
    public static func dropShadow(offset: Vector2 = Vector2(8, 8), radius: Double = 12,
                                  color: Color = Color(white: 0, alpha: 0.5)) -> Filter {
        Filter(kind: .shadow(offset: heldOffset(offset), radius: held(radius),
                             color: color.linearRGBA, inside: false))
    }

    /// Shade the layer from inside its own edge, as if it were cut into the page and
    /// lit from the other side: what the layer does *not* cover, blurred by `radius`
    /// pixels and moved by `offset`, painted in `color` within the layer's coverage.
    ///
    /// The shadow falls along the edges the offset points away from, so the
    /// default, down and to the right, darkens the top and left of the shape the way
    /// a light from the upper left would. Past the canvas's edge counts as empty, so
    /// a shape cut off by the edge takes a shadow along that edge too. A clear
    /// `color` leaves the layer exactly as it was.
    public static func innerShadow(offset: Vector2 = Vector2(6, 6), radius: Double = 8,
                                   color: Color = Color(white: 0, alpha: 0.6)) -> Filter {
        Filter(kind: .shadow(offset: heldOffset(offset), radius: held(radius),
                             color: color.linearRGBA, inside: true))
    }

    /// Give the layer a halo: `color` laid under it at full strength on its edge,
    /// fading to nothing `radius` pixels out.
    ///
    /// ```swift
    /// drawImage(sign.filtered(.outerGlow(radius: 40, color: Color(hex: 0xFF4FD8))).image, 0, 0)
    /// ```
    ///
    /// The glow follows the measured distance from the layer's edge rather than a blur
    /// of it, so it keeps its strength right up to the edge of a thin line or a small
    /// letter, where a blurred glow is thin and faint, and it reaches exactly `radius`
    /// whatever the shape. It falls off as the square of the share of the radius left
    /// to cross, which starts steep and ends without a visible rim. The color's alpha
    /// is its strength, and a clear color or a radius of 0 leaves the layer exactly as
    /// it was. For a glow added in light rather than laid under, `bloom` is the filter.
    public static func outerGlow(radius: Double = 24, color: Color = .white) -> Filter {
        Filter(kind: .glow(radius: max(0, radius), color: color.linearRGBA, inside: false))
    }

    /// Light the layer from inside its edge: `color` painted over the layer at full
    /// strength on its edge, fading to nothing `radius` pixels in.
    ///
    /// It falls off as `outerGlow` does, measured inward, and stays within the
    /// layer's coverage, so the edge keeps its antialiasing. A clear color or a radius
    /// of 0 leaves the layer exactly as it was.
    public static func innerGlow(radius: Double = 16, color: Color = .white) -> Filter {
        Filter(kind: .glow(radius: max(0, radius), color: color.linearRGBA, inside: true))
    }

    /// Lay a band of light along the layer's edge, `width` pixels out from it, with
    /// spots of each color racing around the shape.
    ///
    /// ```swift
    /// drawImage(logo.filtered(.edgeGlow(width: 18, colors: [Color(hex: 0x7B2FF7), Color(hex: 0x00E0FF)],
    ///                                   phase: time)).image, 0, 0)
    /// ```
    ///
    /// The band follows the measured distance from the edge, as `outerGlow` does, so
    /// it hugs letters, photographs, and shapes alike: brightest on the edge, fading
    /// over `width` outside and over a third of that inside. Each color sends `spots`
    /// spots around the shape, placed by their angle around `center` (fractions of
    /// the layer, the middle by default) and `spotSize` of a turn long; the first
    /// color runs clockwise, the next counterclockwise, and so on, each a little
    /// faster than the one before, so where two colors cross they add up rather
    /// than mix to mud. The light is folded together one color at a time in linear
    /// light; `bloom` turns what piles past full brightness toward white, the hot
    /// core of a lamp; and the sum is laid over the layer as emitted light, which
    /// raises the alpha over transparency and never darkens a pixel.
    ///
    /// `phase` moves the spots a quarter of the way around a second when given
    /// `time`. `pulse` from 0 to 1 sets how strongly the band and the spots beat
    /// together, a double beat once a unit of phase. A `width` of 0 or no colors
    /// leaves the layer exactly as it was.
    public static func edgeGlow(width: Double = 16, colors: [Color] = [.magenta, .cyan],
                                spots: Int = 3, spotSize: Double = 0.06, pulse: Double = 0,
                                bloom: Double = 0.5, center: Vector2 = Vector2(0.5, 0.5),
                                phase: Double = 0) -> Filter {
        Filter(kind: .edgeGlow(width: max(0, width), colors: colors.prefix(8).map(\.linearRGBA),
                               spots: min(max(spots, 0), 16), spotSize: max(spotSize, 0.001),
                               pulse: min(max(pulse, 0), 1), bloom: min(max(bloom, 0), 1),
                               center: center, phase: phase))
    }

    /// Raise the layer's edge into a lit slope: the band `width` pixels in from the
    /// edge climbs to the flat top, and a light from `angle` at `elevation` brightens
    /// the slopes that face it toward `highlight` and darkens the ones that turn away
    /// toward `shadow`.
    ///
    /// ```swift
    /// drawImage(badge.filtered(.bevel(width: 14, profile: .chiseled)).image, 0, 0)
    /// ```
    ///
    /// The slope is built from the distance field measured off the layer's alpha, so
    /// it follows letters and photographs as well as shapes, and a part of the shape
    /// narrower than twice the width rises to a ridge rather than a flat top. `depth`
    /// is how high the slope climbs for its width: 1 is a 45° ramp for `.chiseled`,
    /// and `.rounded` starts a little steeper and eases into the top. `angle` is where
    /// the light comes from, in radians in the canvas's directions (the default is the
    /// upper left), and `elevation` how far above the layer it stands (0 grazing,
    /// π/2 straight overhead), the conventions `relight` uses. The flat top and
    /// everything outside the band are left as they were, and each color's alpha is
    /// that side's strength, so a clear pair, a width of 0, or a depth of 0 leaves
    /// the whole layer exactly as it was.
    public static func bevel(width: Double = 10, depth: Double = 1,
                             profile: BevelProfile = .rounded,
                             angle: Double = -.pi * 0.75, elevation: Double = .pi / 5,
                             highlight: Color = Color(white: 1, alpha: 0.75),
                             shadow: Color = Color(white: 0, alpha: 0.6)) -> Filter {
        Filter(kind: .bevel(width: max(0, width), depth: max(0, depth), profile: profile,
                            angle: angle, elevation: min(max(elevation, 0), .pi / 2),
                            highlight: highlight.linearRGBA, shadow: shadow.linearRGBA))
    }
}

/// Bake a 256-step LUT of linear, straight-alpha samples from a `0…1 → Color`
/// ramp, the form `gradientMap` uploads as a small lookup texture.
func bakeLUT(_ color: (Double) -> Color) -> [SIMD4<Float>] {
    (0..<256).map { i in color(Double(i) / 255).linearRGBA }
}
