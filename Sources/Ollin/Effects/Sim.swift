import Foundation

/// A built-in feedback **simulation**: a field that evolves on the GPU each frame by
/// reading its own neighborhood, the stateful sibling of the stateless `Filter`.
/// Where a `Filter` transforms an image once, a `Sim` runs on a *persistent* layer
/// (a `SimField`) whose state carries from one frame to the next — reaction-diffusion
/// patterns spreading, cellular-automaton cells living and dying.
///
/// You don't write the kernel: pick a `Sim` from the catalog, make a `SimField` with
/// it, and *draw into the field to seed/force it*. The field evolves by the sim and
/// you composite its `image` like any layer (filter or recolor it freely):
///
/// ```swift
/// var rd: SimField!
/// override func setup() { rd = makeSimField(.reactionDiffusion(), scale: 0.5) }
///
/// override func draw() {
///     withField(rd) {                       // draw to seed: marks inject chemical
///         if mouseIsPressed { fill(.white); drawCircle(mouseX, mouseY, 16) }
///     }
///     drawImage(rd.filtered(.gradientMap(.magma)).image, 0, 0)   // evolve + recolor
/// }
/// ```
///
/// The state lives in the field's texels; what a drawn mark means is per-sim (see
/// each factory). Like `Filter`, a `Sim` is a small `Sendable` value descriptor — the
/// renderer reads it and runs the matching GPU passes.
public struct Sim: Sendable {

    /// The concrete simulations the renderer knows how to step. Internal: a sketch
    /// builds a `Sim` through the static factories below.
    enum Kind: Sendable {
        case reactionDiffusion(feed: Double, kill: Double, toFeed: Double, toKill: Double)
        case predatorPrey(halfSaturation: Double, predatorGrowth: Double, predatorDeath: Double,
                          steps: Int)
        case gameOfLife
        case lenia(radius: Int, growthCenter: Double, growthWidth: Double,
                   timeScale: Double, rings: [Double])
        case smoothLife(radius: Int, birth: ClosedRange<Double>, survival: ClosedRange<Double>,
                        intervalSoftness: Double, cellSoftness: Double)
        case ripples(speed: Double, damping: Double)
        case fluid(FluidConfig)
        case multiScaleTuring(scales: [TuringScale], seed: Double)
        case sandpile(pour: Int, topplings: Int)
        case fallingSand(passes: Int, friction: Double)
        case watercolor(WatercolorConfig)
        case cyclic(states: Int, threshold: Int, range: Int,
                    neighborhood: CellNeighborhood, seed: Double)
        case excitable(states: Int, threshold: Int, range: Int,
                       neighborhood: CellNeighborhood)
        case briansBrain
        case forestFire(growth: Double, lightning: Double,
                        neighborhood: CellNeighborhood, seed: Double)
        case hodgepodge(states: Int, k1: Int, k2: Int, g: Int,
                        neighborhood: CellNeighborhood, seed: Double)
        case wireworld
        case schelling(preference: Double, vacancy: Double, mobility: Double,
                       passes: Int, seed: Double)
        case ising(temperature: Double, field: Double, sweeps: Int, seed: Double)
        case selfWarp(SelfWarpConfig)
        /// A datamosh: blocks of the layer refresh or hold, a held block
        /// dragging its last contents along its own motion.
        case datamosh(DatamoshConfig)
        /// A kernel of the sketch's own: `step` runs every substep over the state,
        /// `inject` (or the data inject when nil) lays this frame's marks onto it.
        case shader(step: Shader, inject: Shader?, substeps: Int, rest: SIMD4<Float>)
    }

    let kind: Kind

    /// The fixed configuration a `.fluid` hands the renderer's multi-pass solver. A
    /// fluid is the one multi-field sim: it bypasses the single-texture step hooks
    /// below and runs a dedicated pipeline (`runFluid`) over its own velocity + dye
    /// state, so its parameters travel here rather than in `params`.
    struct FluidConfig: Sendable {
        var curl: Float                 // vorticity-confinement strength (swirl detail)
        var velocityDissipation: Float  // how fast the flow slows
        var densityDissipation: Float   // how fast the dye fades
        var pressureIterations: Int     // Jacobi iterations of the pressure solve
        var buoyancy: Float             // upward lift per unit dye brightness (smoke)
        var dt: Float                   // fixed timestep (deterministic; not frame time)
    }

    /// The fixed configuration a `.selfWarp` hands the renderer's motion-feedback
    /// pipeline. Like the fluid it bypasses the single-texture step hooks and runs a
    /// dedicated pass chain (`runSelfWarp`) over its own source / flow / history
    /// state, so its parameters travel here rather than in `params`.
    struct SelfWarpConfig: Sendable {
        var strength: Float     // how far history follows the measured motion (1 = with it)
        var refresh: Float      // how much of this frame's drawing re-enters (0...1)
        var decay: Float        // per-frame multiplier on the carried history (1 = keep)
        var smoothing: Float    // temporal steadying of the motion field (0...0.98)
    }

    /// The fixed configuration a `.datamosh` hands the renderer. It runs on the
    /// self-warp's state (the last drawing, the motion pair, and the decoded
    /// pair) and its motion fit, then decides and moves blocks of its own.
    struct DatamoshConfig: Sendable {
        var amount: Float       // the share of blocks held at any moment (0...1)
        var blockSize: Int      // a block's side, in pixels
        var motion: Float       // how far a held block follows the measured motion
        var drift: SIMD2<Float> // a push every held block takes, in pixels a frame
        var wander: Float       // a slow seeded push of each block's own, in pixels a frame
        var period: Float       // the mean frames a block keeps its fate
        var seed: Int
    }

    /// Gray-Scott **reaction-diffusion**: two chemicals diffuse and react, and where
    /// they balance, Turing patterns emerge: coral, spots, stripes, dividing cells.
    /// Draw light marks into the field to inject chemical B (it spreads from there).
    /// `feed` and `kill` pick the regime; the defaults grow coral, a maze of winding
    /// ridges. State is chemical A in red, B in green, so the raw `image` reads
    /// reddish; recolor it with `.filtered(.gradientMap(...))` or `.threshold(...)`.
    public static func reactionDiffusion(feed: Double = 0.055, kill: Double = 0.062) -> Sim {
        Sim(kind: .reactionDiffusion(feed: max(0, feed), kill: max(0, kill),
                                     toFeed: max(0, feed), toKill: max(0, kill)))
    }

    /// Gray-Scott reaction-diffusion whose regime **varies across the field**. Attach
    /// a layer to the field's `modulation` and its brightness re-tunes the chemistry
    /// per texel: where the map is black the field runs at `feed`/`kill`, where it is
    /// white at `toFeed`/`toKill`, sliding smoothly between. One continuous field then
    /// shows different patterns in different places (stripes inside a camera matte,
    /// spots outside it), and because it is a single simulation the pattern crosses
    /// the boundary instead of seaming at it. Draw the map layer each frame before
    /// reading the field; a frame with no map falls back to the plain `feed`/`kill`
    /// step. Seeding, state channels, and recoloring work exactly as in
    /// `reactionDiffusion(feed:kill:)`.
    public static func reactionDiffusion(feed: Double = 0.055, kill: Double = 0.062,
                                         toFeed: Double, toKill: Double) -> Sim {
        Sim(kind: .reactionDiffusion(feed: max(0, feed), kill: max(0, kill),
                                     toFeed: max(0, toFeed), toKill: max(0, toKill)))
    }

    /// A **predator-prey** field: two populations spreading over one land and eating
    /// each other, the Lotka-Volterra idea in the form Rosenzweig and MacArthur gave
    /// it. Prey (red) breed toward the land's capacity and predators (green) eat
    /// them at a rate that saturates when prey are plentiful (a full predator eats
    /// no faster), then die off at their own rate. Both wander by diffusion. Where
    /// predators arrive on full prey the two chase each other around a cycle, boom
    /// and crash, and because neighbors run a little behind each other the cycle
    /// becomes waves: an invasion front, then rotating spiral waves in its wake, the
    /// picture of spatial ecology.
    ///
    /// The field rests at prey everywhere and no predators, so **draw green to
    /// release predators**: a mark's red is the prey level it sets and its green the
    /// predator level, both read in linear light like every sim's marks
    /// (`fill(.green)` drops predators onto bare ground, and a black mark clears
    /// both). A few dots are enough; the waves make themselves. The raw
    /// `image` reads prey in red and predators in green, already a picture, and
    /// `.filtered(.gradientMap(...))` on it reads the prey alone.
    ///
    /// The defaults sit past the model's oscillation threshold, the regime that
    /// makes spirals. Raising `halfSaturation` toward the capacity, or the death
    /// rate toward the growth rate, calms the cycle into a steady coexistence and
    /// the waves die out, the model's own paradox of enrichment run backwards.
    ///
    /// - Parameters:
    ///   - halfSaturation: The prey density, as a share of the land's capacity, at
    ///     which a predator eats at half its top speed (0.01...1). Lower is a more
    ///     voracious predator and a wilder cycle.
    ///   - predatorGrowth: How fast a full predator population grows, in units of the
    ///     prey's own growth rate (0.1...8). It must exceed `predatorDeath`, or the
    ///     predators cannot live at any prey density.
    ///   - predatorDeath: How fast predators die off without prey, in the same units
    ///     (0.01...8).
    ///   - steps: Integration steps a frame (1...32), the pace: each advances the
    ///     model by a twentieth of the prey's characteristic growth time.
    public static func predatorPrey(halfSaturation: Double = 0.4, predatorGrowth: Double = 2,
                                    predatorDeath: Double = 0.6, steps: Int = 8) -> Sim {
        Sim(kind: .predatorPrey(halfSaturation: min(1, max(0.01, halfSaturation)),
                                predatorGrowth: min(8, max(0.1, predatorGrowth)),
                                predatorDeath: min(8, max(0.01, predatorDeath)),
                                steps: min(32, max(1, steps))))
    }

    /// The model time one `.predatorPrey` integration step advances, in units of
    /// the prey's characteristic growth time; `steps` of them run each frame.
    static let predatorPreyTimeStep = 0.05

    /// Conway's **Game of Life**: each cell lives or dies by its eight neighbors
    /// (B3/S23). Draw white to make cells alive, black to kill them, then watch the
    /// gliders and oscillators evolve. A cell is read alive where its red channel is
    /// > 0.5, so the `image` is crisp black-and-white. Use a low `scale` on the field
    /// for visible, chunky cells (one texel is one cell).
    public static func gameOfLife() -> Sim { Sim(kind: .gameOfLife) }

    /// **Lenia**: the continuous Game of Life. The state is a smooth 0...1 mass; each
    /// step convolves it with a soft ring kernel, feeds that neighborhood potential
    /// through a bell-curve growth rule (mass near `growthCenter` grows, mass away from
    /// it decays), and integrates a small time step, so cells become glowing blobs that
    /// pulse, split, and swim. Draw gray-to-white marks into the field to add mass (a
    /// few soft blobs are enough; black erases); the defaults are the classic regime
    /// where creatures self-organize.
    ///
    /// The raw `image` is grayscale mass, made to be recolored with
    /// `.filtered(.gradientMap(...))`. The kernel reads `radius` texels around every
    /// texel each step, so field `scale` is the cost lever; around 0.5 is plenty.
    ///
    /// - Parameters:
    ///   - radius: Kernel reach in field texels (clamped 2...32). Bigger sees further
    ///     and makes larger, slower creatures.
    ///   - growthCenter: The neighborhood mass that grows fastest (0...1).
    ///   - growthWidth: How forgiving growth is around that center. Narrow is stricter
    ///     and more lifelike; wide blooms.
    ///   - timeScale: Steps per unit time; the integration step is its inverse. Higher
    ///     is smoother and slower.
    ///   - rings: Peak height of each concentric kernel ring, up to three, each 0...1.
    ///     The default single ring is the classic kernel; extra rings breed different
    ///     species.
    public static func lenia(radius: Int = 13, growthCenter: Double = 0.15,
                             growthWidth: Double = 0.015, timeScale: Double = 10,
                             rings: [Double] = [1]) -> Sim {
        let clamped = rings.isEmpty ? [1] : rings.prefix(3).map { min(1, max(0, $0)) }
        return Sim(kind: .lenia(radius: min(32, max(2, radius)),
                                growthCenter: min(1, max(0, growthCenter)),
                                growthWidth: max(0.0001, growthWidth),
                                timeScale: max(1, timeScale),
                                rings: clamped))
    }

    /// **SmoothLife**: the Game of Life's own rule carried to a continuous field, the
    /// generalization Stephan Rafler found the smooth glider in. A cell is no longer
    /// one texel but a disc, and its neighborhood the ring around that disc, out to
    /// `radius` texels with the ring three times the disc's width. Each step reads
    /// how full the disc is (is the cell alive) and how full the ring is (how many
    /// neighbors), and Life's birth and survival counts become two *intervals* of
    /// ring filling: a dead cell is born when the ring's filling lands in `birth`,
    /// a live one survives when it lands in `survival`, and the step edges are soft
    /// sigmoids rather than cliffs, so the field stays smooth and the rule can run
    /// at any radius. The defaults are the paper's glider regime: blobs that hold
    /// their shape and slide in any direction, rings that pulse, colonies that
    /// split. Draw white to add living matter (a solid disc a little smaller than
    /// `radius` with a notch in one side is the classic glider seed); black erases.
    ///
    /// The raw `image` is grayscale life, made to be recolored with
    /// `.filtered(.gradientMap(...))`. Each step reads every texel within `radius`,
    /// so the field `scale` is the cost lever, and the glider is about two radii
    /// across, so `scale` also sets how big a creature is on the canvas.
    ///
    /// - Parameters:
    ///   - radius: The neighborhood's outer radius in field texels (3...48). The
    ///     paper's is 21; smaller runs faster and breeds smaller creatures.
    ///   - birth: The ring fillings, each 0...1, at which a dead cell comes alive.
    ///   - survival: The ring fillings at which a living cell stays alive (the
    ///     paper's death interval).
    ///   - intervalSoftness: How gradually an interval's edges take effect, the
    ///     width of their sigmoid steps. Near 0 the rule snaps like Life.
    ///   - cellSoftness: How gradually a half-full disc counts as alive rather
    ///     than dead, the same width for the cell's own step.
    public static func smoothLife(radius: Int = 21,
                                  birth: ClosedRange<Double> = 0.278 ... 0.365,
                                  survival: ClosedRange<Double> = 0.267 ... 0.445,
                                  intervalSoftness: Double = 0.028,
                                  cellSoftness: Double = 0.147) -> Sim {
        func unit(_ range: ClosedRange<Double>) -> ClosedRange<Double> {
            let lo = min(1, max(0, range.lowerBound))
            return lo ... min(1, max(lo, range.upperBound))
        }
        return Sim(kind: .smoothLife(radius: min(48, max(3, radius)),
                                     birth: unit(birth), survival: unit(survival),
                                     intervalSoftness: max(0.001, intervalSoftness),
                                     cellSoftness: max(0.001, cellSoftness)))
    }

    /// A water surface: the 2D wave equation on a height field, the classic
    /// interactive **ripple pool**. Draw into the field to drop water: a mark's
    /// brightness is *added* to the surface height (velocity is left alone), the
    /// bump collapses, and rings spread, reflect softly off the borders, and die
    /// away. Soft-edged marks make the cleanest rings: a `drawCircle` under a
    /// radial `Gradient` fading to clear is the ideal drop, where a hard-edged
    /// disc rings at every frequency (a real splash).
    /// Dab marks rather than holding them: an opaque mark held down pours water
    /// every frame.
    ///
    /// The state is height in red, velocity in green, both signed around zero.
    /// The raw `image` is only the debugging view; recolor it, or better, shade
    /// it as a surface with `.filtered(.relight(...))`. `speed` sets how fast
    /// rings run (it is the neighbor-coupling gain) and `damping` (0…1) how long
    /// they last, with a soft absorbing rim at the borders so echoes fade instead
    /// of slapping back hard.
    ///
    /// `speed` is capped at 1 because the step goes unstable at 2: there the
    /// shortest wave the grid can hold (a two-pixel checkerboard) sits on a
    /// repeated root and grows with every step instead of oscillating, so each
    /// drop pumps a grid-scale rattle that damping can only hold at a level
    /// rather than remove. It settles some twenty times stronger than the rings
    /// themselves and shades into glitter. Below 1 that mode behaves like every
    /// other one, and rings still run at a usable pace because the step takes six
    /// substeps a frame.
    public static func ripples(speed: Double = 0.5, damping: Double = 0.995) -> Sim {
        Sim(kind: .ripples(speed: min(max(speed, 0.05), 1), damping: min(max(damping, 0), 1)))
    }

    /// A real-time **fluid**: an incompressible flow that carries color. Draw into the
    /// field to inject dye (the mark's color) and push the fluid with `withField`'s
    /// `force:` (so dragging or an animated force swirls the color). The flow advects,
    /// confines its vorticity (for fine swirling detail), and stays divergence-free via
    /// a Jacobi pressure solve. The raw `image` is the dye, ready to composite or
    /// `.filtered(.bloom)`. `curl` sets the swirliness, the dissipations how fast flow
    /// and dye fade, `pressureIterations` the solve accuracy, and `buoyancy` an optional
    /// upward lift on bright dye (a smoke that rises on its own, even unforced). Use a
    /// `scale` below 1 on the field for a cheaper, softer-featured fluid.
    public static func fluid(curl: Double = 30, velocityDissipation: Double = 0.2,
                             densityDissipation: Double = 1.0, pressureIterations: Int = 20,
                             buoyancy: Double = 0) -> Sim {
        Sim(kind: .fluid(FluidConfig(
            curl: Float(max(0, curl)),
            velocityDissipation: Float(max(0, velocityDissipation)),
            densityDissipation: Float(max(0, densityDissipation)),
            pressureIterations: max(1, min(60, pressureIterations)),
            buoyancy: Float(max(0, buoyancy)),
            dt: 0.016)))
    }

    /// **Self-warp**: the field watches how its own picture moves and drags its history
    /// along with that motion, so everything you draw trails a smeared echo of itself.
    /// Draw the scene into the field each frame (a `background` inside the block keeps
    /// the seed opaque, the usual whole-picture use); the sim measures a dense motion
    /// field between this frame's drawing and the last one, carries the accumulated
    /// history along it, and mixes `refresh` of the fresh drawing back in. Moving
    /// shapes comb into comets, a panning texture liquefies, and a camera or video
    /// frame drawn into the field smears along whatever moves in it. The raw `image`
    /// is the smeared picture, ready to composite or filter like any layer.
    ///
    /// The motion is estimated from the pictures themselves (a coarse-to-fine
    /// least-squares fit over the luminance, the classic Lucas-Kanade scheme), so it
    /// needs no cooperation from the sketch: anything that visibly moves, moves the
    /// history. It reads best on content with some texture or edges; a flat field has
    /// no motion to measure.
    ///
    /// ```swift
    /// var warp: SimField!
    /// override func setup() { warp = makeSimField(.selfWarp()) }
    ///
    /// override func draw() {
    ///     withField(warp) {
    ///         background(.black)
    ///         fill(.orange); drawCircle(bounds.center.x + cos(time) * 300,
    ///                                   bounds.center.y + sin(time) * 300, 60)
    ///     }
    ///     drawImage(warp.image, 0, 0)
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - amount: How far the history follows the measured motion each frame, as a
    ///     multiple of it, and the dial that picks the look. Below 1 the picture
    ///     outruns its history and stretches it into ribbons trailing the motion
    ///     (the default regime); at 1 the carried ghost lands exactly back under the
    ///     mover, which reads as almost nothing; above 1 it overshoots and throws
    ///     glitchy echoes ahead of the motion; negative drags the history against it.
    ///   - refresh: How much of this frame's drawing re-enters per frame (0...1). Low
    ///     values leave long-lived smears; 1 shows only the fresh drawing warped by
    ///     one frame of motion; 0 freezes the first frame and lets later motion push
    ///     it around like wet paint.
    ///   - decay: Per-frame multiplier on the carried history (0...1). 1 never fades,
    ///     so still regions hold; a touch below 1 sinks old trails toward black.
    ///   - smoothing: Temporal steadying of the motion field (0...0.98). Higher reads
    ///     calmer and keeps trails coherent; lower answers faster and twitches more.
    public static func selfWarp(amount: Double = 0.6, refresh: Double = 0.08,
                                decay: Double = 1, smoothing: Double = 0.6) -> Sim {
        Sim(kind: .selfWarp(SelfWarpConfig(
            strength: Float(min(8, max(-8, amount))),
            refresh: Float(min(1, max(0, refresh))),
            decay: Float(min(1, max(0, decay))),
            smoothing: Float(min(0.98, max(0, smoothing))))))
    }

    /// **Datamosh**: the picture as a video stream that lost its key frames.
    /// The field is cut into square blocks, the macroblocks a video codec
    /// works in, and every frame each block either refreshes from this
    /// frame's drawing or holds: a held block re-reads its own last contents
    /// shifted by a motion vector, which is what a decoder does when the
    /// motion keeps arriving after the picture it applies to was dropped. So
    /// held blocks drag yesterday's picture along today's motion, smearing it
    /// into liquid trails, until the block refreshes and the drawing shows
    /// through again. Each block keeps its fate for a while and then re-rolls
    /// it on a clock of its own, so regions clear and melt at different
    /// moments rather than all at once.
    ///
    /// A held block's vector is the drawing's own motion, measured between
    /// this frame and the last (the self-warp's fit, averaged over the block)
    /// and scaled by `motion`, plus a fixed `drift`, plus a slow `wander` of
    /// the block's own, so a still or flat picture melts too, since there is
    /// no motion to measure in it. Draw the scene into the field each frame
    /// (a `background` inside the block keeps it opaque); the raw `image` is
    /// the decoded picture.
    ///
    /// ```swift
    /// var mosh: SimField!
    /// override func setup() { mosh = makeSimField(.datamosh()) }
    ///
    /// override func draw() {
    ///     withField(mosh) { drawImage(photo, 0, 0, width, height) }
    ///     drawImage(mosh.image, 0, 0)
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - amount: The share of blocks held at any moment (0...1). 0 shows
    ///     the drawing untouched; 1 holds every block, so the first frame
    ///     never leaves and only moves.
    ///   - blockSize: A block's side, in pixels (16, a codec's macroblock, by
    ///     default).
    ///   - motion: How far a held block follows the drawing's measured motion
    ///     (1 with it, 0 ignoring it).
    ///   - drift: A push every held block takes, in pixels a frame.
    ///   - wander: The largest slow push of a block's own, in pixels a frame:
    ///     a direction from seeded noise that turns slowly over the frames.
    ///     0 leaves only the measured motion and the drift.
    ///   - period: How many frames a block keeps its fate on average before
    ///     it re-rolls.
    ///   - seed: Picks other blocks, other clocks, and another wander.
    public static func datamosh(amount: Double = 0.6, blockSize: Int = 16, motion: Double = 1,
                                drift: Vector2 = .zero, wander: Double = 1.5, period: Double = 45,
                                seed: Int = 0) -> Sim {
        Sim(kind: .datamosh(DatamoshConfig(
            amount: Float(min(max(amount, 0), 1)),
            blockSize: min(max(blockSize, 2), 256),
            motion: Float(min(max(motion, -8), 8)),
            drift: SIMD2(Float(drift.x), Float(drift.y)),
            wander: Float(max(wander, 0)),
            period: Float(max(period, 1)),
            seed: seed)))
    }

    /// **Multi-scale Turing patterns**: one substance, looked at through several
    /// magnifications at once. Each scale averages the field over a small disc
    /// (the *activator*) and a larger one (the *inhibitor*); where the small
    /// average is the greater, the field brightens a little, otherwise it darkens.
    /// Run at a single scale that rule alone grows the stripes and spots of a
    /// zebra or a whale shark. Run at several, each pixel each step picks the
    /// scale whose two averages *disagree least* and lets only that one act, so
    /// broad forms and fine detail settle in the same picture and the result
    /// looks strikingly like an electron micrograph of a diatom.
    ///
    /// The field starts as noise and organizes itself, so a Turing field needs no
    /// seeding to get going. Drawing into it still works and is how you disturb a
    /// settled pattern: a mark's brightness *replaces* the field where it covers
    /// (white pushes toward the top of the range, black toward the bottom), and
    /// the pattern heals around it over the next few hundred steps. Edges wrap, so
    /// the picture tiles.
    ///
    /// The raw `image` is the field as grayscale, ready to recolor with
    /// `.filtered(.gradientMap(...))` or to shade as relief with
    /// `.filtered(.relight(...))`. That lit-from-above look is an accident of a
    /// flat 2D algorithm, and it reads as depth.
    ///
    /// ```swift
    /// var turing: SimField!
    /// override func setup() { turing = makeSimField(.multiScaleTuring(), scale: 0.5) }
    /// override func draw() { drawImage(turing.filtered(.gradientMap(.magma)).image, 0, 0) }
    /// ```
    ///
    /// - Parameters:
    ///   - scales: The magnifications in play, in any order (up to six; see
    ///     `TuringScale`). The default ladder doubles the radii from 2 to 32
    ///     texels, the classic five-scale arrangement.
    ///   - seed: Picks the starting noise, so the same seed replays the same
    ///     pattern. Pass the sketch's `variation` to tie it to the seed the rest of
    ///     the sketch uses.
    public static func multiScaleTuring(scales: [TuringScale] = TuringScale.ladder,
                                        seed: Double = 1) -> Sim {
        let clamped = scales.isEmpty ? TuringScale.ladder : Array(scales.prefix(TuringScale.maxScales))
        return Sim(kind: .multiScaleTuring(scales: clamped, seed: seed))
    }

    /// The **Abelian sandpile**: grains pile up on a grid, and any cell holding four
    /// or more topples, keeping the rest and sending one grain to each of its four
    /// neighbors. A toppling can tip its neighbors over too, so one grain dropped
    /// on a settled pile can set off an avalanche of any size (the model that named
    /// *self-organized criticality*). All the unstable cells topple together each
    /// pass, as many times as each can, which is safe because topplings commute
    /// (the "abelian" in the name): however the work is ordered or batched, the
    /// pile settles into the same configuration. Grains that topple over the
    /// field's edge fall off and are gone; that slow leak is what lets a fed pile
    /// keep settling instead of saturating.
    ///
    /// Draw into the field to pour sand: a full-white mark adds `pour` grains to
    /// every texel it covers, each frame, scaled by the mark's brightness and
    /// rounded to whole grains. Sand is only ever added (nothing erases; easing off
    /// is how you stop). The classic circular figure with its self-similar lobes
    /// comes from the drop-and-relax protocol: pour one heavy mark on a single
    /// frame (`pour: 1024` under a small disc) and let the mountain collapse. A
    /// mark *held* down is a torrent instead: its middle stays molten, cells at
    /// four grains and above, for as long as you keep pouring, and crystallizes
    /// into lacework when you stop.
    ///
    /// The state is the grain count in quarters: a stable cell reads 0, ¼, ½, or ¾
    /// gray for 0…3 grains, and cells holding more flash brighter. Four flat levels
    /// are made for `.filtered(.gradientMap(...))`: one color per count, the
    /// classic way these piles are pictured. An avalanche front moves one texel per
    /// toppling pass, so `topplings` is the pacing dial: a few passes per frame let
    /// you watch each wave roll across the pile, 128 hurries a collapse.
    public static func sandpile(pour: Int = 64, topplings: Int = 32) -> Sim {
        Sim(kind: .sandpile(pour: max(1, min(1024, pour)),
                            topplings: max(1, min(128, topplings))))
    }

    /// **Falling sand**: the block automaton behind the falling-sand toys, where
    /// every cell is empty, water, sand, or wall, and gravity is a local rule.
    /// Each pass tiles the field into 2x2 blocks and settles every block on its
    /// own: a grain of sand above an empty cell drops into it, a grain above water
    /// sinks through it and lifts the water into its place, a grain that cannot
    /// drop straight down rolls into the empty diagonal below (so sand piles up
    /// into heaps), and water spreads into an empty cell beside it (so water
    /// levels out and fills a basin). Walls never move, and the field's edge is a
    /// closed box. The tiling's origin walks the four corners of a block over four
    /// passes, which is what lets a grain cross from block to block and reach
    /// both diagonals, and is why `passes` is kept a multiple of four: a frame
    /// always runs every tiling the same number of times.
    ///
    /// `friction` is the chance, 0 to 1, that a grain stays put instead of rolling
    /// diagonally. At 0 every heap slumps to the flattest slope the rule allows;
    /// raising it lets heaps stand steeper, and near 1 sand stacks into towers.
    ///
    /// The field starts empty, so **draw to fill it**. A mark's brightness picks
    /// the material it lays down: black erases, dark gray (a third) is water,
    /// light gray (two thirds) is sand, and white is wall; `SandMaterial` names
    /// those levels so a sketch writes `fill(SandMaterial.sand.color)`. A mark
    /// held down is a tap that keeps pouring. The raw `image` reads back the same
    /// four levels, made for `.filtered(.gradientMap(...))` with one color per
    /// material. One texel is one cell, a grain falls one cell every two passes,
    /// and water spreads one cell per pass, so `passes` is the pacing dial: the
    /// default moves a grain eight cells a frame.
    public static func fallingSand(passes: Int = 16, friction: Double = 0) -> Sim {
        // A multiple of four, so a frame runs each of the four block tilings the
        // same number of times: a frame that ended on a partial cycle would fall
        // and roll unevenly, and a tiling run twice in a row slides water back
        // and forth in place.
        let rounded = max(4, min(64, (passes + 3) / 4 * 4))
        return Sim(kind: .fallingSand(passes: rounded, friction: max(0, min(1, friction))))
    }

    /// Griffeath's **cyclic cellular automaton**: every cell holds one of `states`
    /// colors arranged in a circle, and a cell advances to the next color the moment
    /// at least `threshold` of its neighbors already have it, so each color eats
    /// the one before it and is eaten by the one after. From its random start the
    /// field self-organizes through the famous four acts: colored static, then
    /// growing single-color droplets, then the first spiral defects, and finally a
    /// field of turning spiral cores that own everything. The defaults are the
    /// classic rule (14 states, threshold 1, the four edge-sharing neighbors);
    /// raising `threshold` with a wider `range` trades spirals for churning block
    /// turbulence, and a high enough threshold freezes the field into still color
    /// fields.
    ///
    /// The field needs no seeding: it starts from seeded random states (a uniform
    /// field is a fixed point, so noise is the required start, and the same `seed`
    /// replays the same picture). Drawing into it *stamps* states instead: a mark's
    /// brightness picks the state it writes (white the top state, black state
    /// zero), and the rule swallows the disturbance back into the spiral flow.
    ///
    /// The raw `image` is the state as grayscale, one flat level per state, made for
    /// `.filtered(.gradientMap(...))`; a cyclic palette keeps the color wheel's
    /// seam invisible. One texel is one cell, so the field's `scale` sets the cell
    /// size, and edges wrap.
    ///
    /// - Parameters:
    ///   - states: How many colors chase each other (2...64). More states make
    ///     slower, broader spirals; fewer make a faster boil.
    ///   - threshold: How many neighbors of the next color it takes to advance
    ///     (1...16). 1 is the classic spiral regime; higher thresholds want a wider
    ///     `range` to fire at all.
    ///   - range: How far a cell looks, in cells (1...4). The neighborhood is the
    ///     full block within that distance, or the diamond under `.vonNeumann`.
    ///   - neighborhood: Which cells count as neighbors. `.vonNeumann` is the edge
    ///     sharers (the classic); `.moore` adds the corners.
    ///   - seed: Picks the random start, so the same seed replays the same run.
    public static func cyclic(states: Int = 14, threshold: Int = 1, range: Int = 1,
                              neighborhood: CellNeighborhood = .vonNeumann,
                              seed: Double = 1) -> Sim {
        Sim(kind: .cyclic(states: max(2, min(64, states)),
                          threshold: max(1, min(16, threshold)),
                          range: max(1, min(4, range)),
                          neighborhood: neighborhood, seed: seed))
    }

    /// The Greenberg-Hastings model, the classic cellular automaton of **excitable
    /// media** (heart tissue, neurons, a chemical oscillator). A resting cell fires
    /// when at least `threshold` of its neighbors are firing, then climbs alone
    /// through its refractory tail back to rest, and a cell mid-recovery cannot be
    /// re-excited, which is exactly what turns a spark into a traveling wave with a
    /// dead zone behind it. Sparks grow into rings, rings annihilate where they
    /// collide (each runs into the other's refractory wake), and a broken wavefront
    /// curls into a pair of counter-rotating spirals that re-excite the medium
    /// forever.
    ///
    /// The field starts at rest, so **draw to spark it**: a bright mark excites the
    /// cells it covers (a black mark calms them back to rest). Dab single sparks for
    /// expanding rings; drag a line and erase half a ring with black to set a spiral
    /// pair turning.
    ///
    /// The raw `image` is grayscale: rest is black, a firing cell is faint gray
    /// (state 1 of `states`), and the refractory tail climbs toward white. Run it
    /// through `.filtered(.gradientMap(...))` with a dark-to-hot ramp to make the
    /// wavefronts glow. One texel is one cell (`scale` sets the size), and edges
    /// wrap.
    ///
    /// - Parameters:
    ///   - states: The full cycle length: rest, firing, then `states - 2` refractory
    ///     steps (3...64). Longer tails make wider dead zones and broader spirals.
    ///   - threshold: How many firing neighbors it takes to fire (1...16).
    ///   - range: How far a cell looks, in cells (1...4).
    ///   - neighborhood: `.vonNeumann` (the classic four) or `.moore` (eight).
    public static func excitable(states: Int = 3, threshold: Int = 1, range: Int = 1,
                                 neighborhood: CellNeighborhood = .vonNeumann) -> Sim {
        Sim(kind: .excitable(states: max(3, min(64, states)),
                             threshold: max(1, min(16, threshold)),
                             range: max(1, min(4, range)),
                             neighborhood: neighborhood))
    }

    /// Silverman's **Brian's Brain**: the three-state automaton where every cell is
    /// ready, firing, or resting. A ready cell fires when exactly two of its eight
    /// neighbors are firing; every firing cell spends the next step resting (and
    /// can't be re-lit); every resting cell returns to ready. Because nothing
    /// settles (almost every pattern explodes into gliders) the field boils forever
    /// with ships racing along diagonals and orthogonals, an automaton that reads
    /// as pure electricity.
    ///
    /// The field starts empty, so **draw to light it**: a white mark sets cells
    /// firing, a black mark clears them, and the afterglow comes from the rule. A
    /// single small blob is enough to fill the field with traffic.
    ///
    /// The raw `image` is already the classic picture (firing cells white, resting
    /// cells mid-gray, ready cells black), and a `.gradientMap` restyles it. One
    /// texel is one cell; edges wrap.
    public static func briansBrain() -> Sim { Sim(kind: .briansBrain) }

    /// The Drossel-Schwabl **forest fire**, the automaton that made self-organized
    /// criticality visible. Every cell is empty, a tree, or burning. A burning cell
    /// is empty next step. A tree catches from any burning neighbor, and otherwise
    /// catches on its own with probability `lightning`. An empty cell grows a tree
    /// with probability `growth`. Nothing in the rule aims at a density, and yet one
    /// arrives: trees fill in until a stand is connected enough for a strike to run
    /// through it, the fire clears exactly that crowd, and the field hovers there
    /// forever, throwing fires of every size from a single tree to most of the map.
    ///
    /// The field starts empty and grows itself in, so it **needs no seeding**, and
    /// the coin each cell throws is a hash of the cell and the field's own frame
    /// count, so a run replays exactly. Drawing stamps states: white sets cells
    /// burning (a fire you start where you want it), mid-gray plants trees, and
    /// black clears a firebreak the flames cannot cross.
    ///
    /// The raw `image` is grayscale, empty black, trees mid, fire white, made for
    /// `.filtered(.gradientMap(...))` with a ramp that runs dark ground to green to
    /// hot. One texel is one cell (`scale` sets the size), and edges wrap.
    ///
    /// - Parameters:
    ///   - growth: The chance an empty cell grows a tree in a step (0...1). This is
    ///     the pace of the whole system.
    ///   - lightning: The chance a tree catches on its own in a step (0...1). Keep it
    ///     far below `growth`: the ratio between them is what sets how big fires get,
    ///     and a rate near `growth` burns every tree as soon as it grows.
    ///   - neighborhood: `.vonNeumann` (the classic four) or `.moore` (eight, which
    ///     spreads fire through diagonal gaps and reads rounder).
    ///   - seed: Picks the run, so the same seed replays the same fires, and two
    ///     fields side by side burn differently.
    public static func forestFire(growth: Double = 0.015, lightning: Double = 0.000006,
                                  neighborhood: CellNeighborhood = .vonNeumann,
                                  seed: Double = 1) -> Sim {
        Sim(kind: .forestFire(growth: max(0, min(1, growth)),
                              lightning: max(0, min(1, lightning)),
                              neighborhood: neighborhood, seed: seed))
    }

    /// The Gerhardt-Schuster **hodgepodge machine**, the automaton built to mimic an
    /// oscillating chemical reaction (its waves are dead ringers for the
    /// Belousov-Zhabotinsky reaction in a dish). Cells run from healthy (0) through
    /// degrees of infection to ill (`states`): a healthy cell catches infection from
    /// its infected and ill neighbors (`⌊a/k1⌋ + ⌊b/k2⌋`), an infected cell's state
    /// climbs to its neighborhood's average infection plus the constant `g`, and an
    /// ill cell recovers to healthy at once. From a random start the field passes
    /// through churning noise into curling wavefronts and finally locked spiral
    /// cores shedding rings, the tempo set by `g`, the speed of infection.
    ///
    /// The field needs no seeding: it starts from seeded random states (all-healthy
    /// is a fixed point, so the random start is the protocol, and the same `seed`
    /// replays the same run). Drawing stamps states (brightness picks the degree of
    /// infection, black heals), and the waves close back over the wound.
    ///
    /// The raw `image` is the infection degree as grayscale, made for
    /// `.filtered(.gradientMap(...))`; the classic pictures map it across a hot
    /// thermal ramp. One texel is one cell (`scale` sets the size), and edges wrap.
    ///
    /// - Parameters:
    ///   - states: The ill state, the top of the ladder (4...200). The classic runs
    ///     use 100.
    ///   - infectedDivisor: Divides the infected-neighbor count in a healthy cell's
    ///     catch rule (1...9). Higher is harder to catch.
    ///   - illDivisor: Divides the ill-neighbor count in the same rule (1...9).
    ///   - infectionRate: How much sicker an infected cell gets per step (1...100),
    ///     the speed of infection and the behavior dial: low dies out, mid plateaus,
    ///     high locks into the spiral regime.
    ///   - neighborhood: `.moore` (the eight-neighbor classic for these spirals) or
    ///     `.vonNeumann` (the original experiment's four).
    ///   - seed: Picks the random start, so the same seed replays the same run.
    public static func hodgepodge(states: Int = 100, infectedDivisor: Int = 2,
                                  illDivisor: Int = 3,
                                  infectionRate: Int = 25,
                                  neighborhood: CellNeighborhood = .moore,
                                  seed: Double = 1) -> Sim {
        Sim(kind: .hodgepodge(states: max(4, min(200, states)),
                              k1: max(1, min(9, infectedDivisor)),
                              k2: max(1, min(9, illDivisor)),
                              g: max(1, min(100, infectionRate)),
                              neighborhood: neighborhood, seed: seed))
    }

    /// Silverman's **Wireworld**, the automaton that computes: every cell is empty, a
    /// conductor, an electron head, or an electron tail. A head becomes a tail, a tail
    /// becomes conductor, and a conductor becomes a head when exactly one or two of its
    /// eight neighbors are heads. That last clause is the whole machine. One or two
    /// lets a signal run down a wire and split at a fork; three or more stops it, which
    /// is what a diode and a gate are built from. Draw a loop of wire with one
    /// electron on it and it is a clock; tap the loop and it feeds a circuit; join two
    /// wires and the junction is an OR. Everything a computer does has been laid out
    /// in it.
    ///
    /// The field starts empty, so **draw the circuit**. A mark's brightness picks what
    /// it lays down, snapped to the nearest of the four states: black erases, a third
    /// gray is conductor, two thirds a tail, and white an electron head. `WireworldCell`
    /// names those levels, so a sketch writes `fill(WireworldCell.conductor.color)`, and
    /// a circuit drawn cell by cell from a few lines of text is the usual way in. One
    /// texel is one cell (`scale` sets the size; make cells large enough to see), and
    /// edges wrap.
    ///
    /// The raw `image` reads back the same four levels, made for `.gradientMap` with a
    /// color per state; the classic picture is yellow wire with blue heads and red
    /// tails on black.
    public static func wireworld() -> Sim { Sim(kind: .wireworld) }

    /// Schelling's model of **segregation**, the board that showed how a mild
    /// preference sorts a neighborhood. Every cell is empty or holds one of two kinds
    /// of agent. An agent is content when at least `preference` of its occupied
    /// neighbors are its own kind, and one that is not moves to an empty cell nearby,
    /// taking a cell where it would be content when there is one within reach and
    /// stepping toward one otherwise. Nobody wants to live apart, and the board sorts
    /// itself into patches anyway, more sharply than anyone on it asked for. That gap
    /// between what each agent wants and what all of them get is the whole result.
    ///
    /// The field **needs no seeding**: it starts as a seeded random mix of the two kinds
    /// with `vacancy` of the cells empty, because a board that is already sorted is a
    /// fixed point. The same `seed` replays the same run. Drawing stamps states, snapped
    /// to the nearest of the three levels: black empties the cells it covers, mid gray
    /// places the first kind, and white the second (`SchellingCell` names them), and
    /// the board sorts around the mark. The board has edges, as Schelling's did, so an
    /// agent at the edge has fewer neighbors, and an agent with no neighbors at all is
    /// content.
    ///
    /// The raw `image` is grayscale, empty black, the first kind mid, the second white,
    /// made for `.gradientMap` with a color per kind. One texel is one cell (`scale`
    /// sets the size).
    ///
    /// - Parameters:
    ///   - preference: The share of its occupied neighbors an agent wants to be its own
    ///     kind (0...1). At 0 everyone is content where they are and nothing moves; at
    ///     0.3, Schelling's usual demand, the board sorts into patches; at 0.5 and
    ///     above it sorts hard, and near 1 nobody can settle beside a neighbor of the
    ///     other kind.
    ///   - vacancy: The share of cells left empty at the start (0...1). The empties are
    ///     where the movers go, so a board with few of them jams with agents that have
    ///     nowhere to move to.
    ///   - mobility: The chance an unhappy agent moves in a given pass (0...1), the pace
    ///     of the whole run. At 1 every unhappy agent with somewhere to go moves at once
    ///     and the board sorts in a few frames; at the default a board takes a couple of
    ///     seconds, which is the sorting you can watch. At 0 nothing moves.
    ///   - passes: How many moving passes run per frame (1...64). Each pass lets every
    ///     unhappy agent step within an eight-cell block, and the blocks walk across the
    ///     field from one pass to the next, so four passes reach every neighbor.
    ///   - seed: Picks the random start and the coins, so the same seed replays the
    ///     same run.
    public static func schelling(preference: Double = 0.3, vacancy: Double = 0.25,
                                 mobility: Double = 0.02, passes: Int = 4,
                                 seed: Double = 1) -> Sim {
        Sim(kind: .schelling(preference: max(0, min(1, preference)),
                             vacancy: max(0, min(1, vacancy)),
                             mobility: max(0, min(1, mobility)),
                             passes: max(1, min(64, passes)), seed: seed))
    }

    /// The critical temperature of the square-lattice Ising model, in the units
    /// `ising(temperature:)` reads: `2 / ln(1 + sqrt 2)`, about 2.269, the value
    /// Onsager worked out exactly. Below it the field magnetizes, above it the heat
    /// wins, and at it the clusters come in every size.
    public static let isingCriticalTemperature = 2 / log(1 + 2.0.squareRoot())

    /// The **Ising model**, the oldest model of a magnet and the simplest system with
    /// a phase transition. Every cell is a spin, up or down, and each spin wants to
    /// agree with its four neighbors. The field runs Metropolis Monte Carlo: a spin
    /// whose flip would lower the energy (more of its neighbors disagree than agree)
    /// flips, and one whose flip would raise it flips anyway with probability
    /// `exp(-change / temperature)`, so heat shakes the order loose. Cold, the field
    /// magnetizes into domains that coarsen until one wins; hot, it is noise; at the
    /// critical temperature between them (`isingCriticalTemperature`, about 2.27)
    /// clusters appear at every size, the famous picture of a phase transition. One
    /// sweep visits every spin once, as two checkerboard passes: a pass updates the
    /// cells of one color from the other color's spins, so no spin reads a neighbor
    /// that is changing under it. The coins are a hash of the cell, the pass, and the
    /// seed, so **a run replays exactly** under the same seed, and a different seed
    /// is a different run.
    ///
    /// The field **needs no seeding**: it starts as a seeded random mix, which is the
    /// field at infinite temperature, and cooling it is the picture. Drawing stamps
    /// spins, snapped to two levels: white stamps a patch up and black stamps it down
    /// (`IsingSpin` names them), and the field answers the patch. Edges wrap.
    ///
    /// The raw `image` is black for down and white for up, made for `.gradientMap`
    /// with a color per spin. One texel is one spin (`scale` sets the size).
    ///
    /// - Parameters:
    ///   - temperature: The heat, in units of the coupling between neighbors (0 and
    ///     up; the critical value is `isingCriticalTemperature`). At 0 only a flip
    ///     that lowers or keeps the energy happens and the rule is deterministic;
    ///     around 1 the domains are clean and coarsen slowly; at 4 the field is
    ///     nearly noise.
    ///   - field: An outside field pulling every spin one way, in the same units
    ///     (-4...4; 0 is the plain model). Positive favors up, negative down, and at
    ///     4 it overrides any neighborhood.
    ///   - sweeps: How many sweeps run per frame (1...32), each every spin once: the
    ///     pace. One a frame shows the heat working; more settles a cold field
    ///     faster.
    ///   - seed: Picks the random start and the coins, so the same seed replays the
    ///     same run.
    public static func ising(temperature: Double = isingCriticalTemperature, field: Double = 0,
                             sweeps: Int = 1, seed: Double = 1) -> Sim {
        Sim(kind: .ising(temperature: max(0, temperature), field: max(-4, min(4, field)),
                         sweeps: max(1, min(32, sweeps)), seed: seed))
    }

    /// A simulation of your own: a Metal function you write, run over the field every
    /// frame in place of a built-in rule. The kernel is a `Shader` whose `shade(uv, info)`
    /// returns the cell's **next state** from its neighborhood, read through `cell(info)`
    /// (the cell itself) and `cell(info, dx, dy)` (a neighbor, `dy` positive downward like
    /// the canvas), or `sampleRaw(info, p)` at any position; the state is data, so what
    /// you return is stored as it is, with no color conversion either way. `info.texel`
    /// is one cell in `uv` units (and `info.pixel` one canvas pixel, which is
    /// several cells on a field kept finer than the canvas and a share of one on
    /// a coarser field), `info.pass` which of the `substeps` this is, and
    /// `info.age` how many frames the field has run. The field's `edge` decides what a
    /// read past the border returns (a torus by default, walls with `.clamped`), and its
    /// `precision` how exactly a number keeps (`.float32` for a state that counts).
    ///
    /// ```swift
    /// let life = Sim.shader(Shader("""
    /// float4 shade(float2 uv, ShaderInfo info) {
    ///     float n = 0.0;
    ///     for (int dy = -1; dy <= 1; dy++)
    ///         for (int dx = -1; dx <= 1; dx++)
    ///             if (dx != 0 || dy != 0) n += step(0.5, cell(info, dx, dy).r);
    ///     float me = step(0.5, cell(info).r);
    ///     float alive = (n == 3.0 || (me > 0.5 && n == 2.0)) ? 1.0 : 0.0;
    ///     return float4(alive, alive, alive, 1.0);
    /// }
    /// """))
    /// ```
    ///
    /// **How a drawn mark enters the field** is the second kernel. Without one, the
    /// marks a `withField` block draws are laid onto the state by their alpha (a white
    /// disc writes 1 into the cells it covers, black writes 0, and the state's own
    /// alpha is kept), which seeds an automaton or paints a value. With `inject:`, a
    /// shader of yours runs instead, once per frame before the steps, reading the
    /// current state through `cell` and this frame's marks through `mark(info)` (the
    /// mark's color in linear light, as every sim reads its marks, with its coverage
    /// in `.a`): that is how a mark *adds* to a cell rather than replacing it, pushes a
    /// velocity where a brush moved, or means different things by its color. The
    /// region a kernel acts on is whatever the block drew, so a circle, a line, or a
    /// rectangle drawn there is that shape stepped by the inject.
    ///
    /// `substeps` runs the step that many times a frame (a diffusion that wants to
    /// settle faster than one step a frame), `rest` is the state every cell starts at,
    /// and the field's `inputs` are extra layers the kernels read with `input(info, i)`.
    /// A compile error is reported at the file and line you wrote the kernel in, the
    /// field keeps its last state, and a later clean compile picks it up again. See
    /// `Filter.arrows` for reading a two-channel state as arrows, and
    /// `SimField.snapshot()` for reading the numbers back.
    public static func shader(_ step: Shader, inject: Shader? = nil, substeps: Int = 1,
                              rest: SIMD4<Float> = SIMD4(0, 0, 0, 1)) -> Sim {
        Sim(kind: .shader(step: step, inject: inject, substeps: max(1, substeps), rest: rest))
    }

    // MARK: Renderer hooks (internal)

    /// The seeded random start a state automaton needs, or `nil` for sims that rest
    /// at a constant: how many state levels to fill, the seed that picks them, and the
    /// share of cells held at level 0, the rest split evenly over the higher levels
    /// (Schelling's vacancy, which may be 0), or a negative share for an even split
    /// over every level. Handed to the renderer's first-allocation fill, because a
    /// uniform field is a fixed point for these rules and noise is the required start.
    var stateSeedFill: (levels: Int, seed: Double, empty: Double)? {
        switch kind {
        // The seed as the fill's shader takes it (`ShaderSeed`): the renderer
        // and the exported page both read it from here.
        case let .cyclic(states, _, _, _, seed): return (states, ShaderSeed.folded(seed), -1)
        case let .hodgepodge(states, _, _, _, _, seed): return (states + 1, ShaderSeed.folded(seed), -1)
        case let .schelling(_, vacancy, _, _, seed): return (3, ShaderSeed.folded(seed), vacancy)
        case let .ising(_, _, _, seed): return (2, ShaderSeed.folded(seed), -1)
        default: return nil
        }
    }

    /// Whether this sim runs the dedicated multi-field fluid pipeline (`runFluid`)
    /// rather than the single-texture step path. Its parameters live in `fluidConfig`.
    var isFluid: Bool { if case .fluid = kind { return true }; return false }

    /// The fluid configuration, when this is a `.fluid` (else `nil`).
    var fluidConfig: FluidConfig? { if case let .fluid(c) = kind { return c }; return nil }

    /// The self-warp configuration, when this is a `.selfWarp` (else `nil`). Like the
    /// fluid it runs its own multi-pass pipeline (`runSelfWarp`) over its own source,
    /// motion, and history state rather than the single-texture step path.
    var selfWarpConfig: SelfWarpConfig? {
        if case let .selfWarp(c) = kind { return c }; return nil
    }

    /// The datamosh configuration, when this is a `.datamosh` (else `nil`). It
    /// runs on the self-warp's state and motion fit (`runDatamosh`).
    var datamoshConfig: DatamoshConfig? {
        if case let .datamosh(c) = kind { return c }; return nil
    }

    /// Whether this sim keeps the self-warp's state: the last drawing, the
    /// motion pair, and the picture pair it carries.
    var usesWarpState: Bool { selfWarpConfig != nil || datamoshConfig != nil }

    /// The multi-scale Turing configuration, when this is a `.multiScaleTuring`
    /// (else `nil`). Like the fluid it runs its own multi-pass pipeline
    /// (`runMultiScaleTuring`) rather than the single-texture step path, because a
    /// step needs a blur pyramid and a whole-field extent before it can advance.
    var turingConfig: (scales: [TuringScale], seed: Double)? {
        if case let .multiScaleTuring(scales, seed) = kind { return (scales, ShaderSeed.folded(seed)) }
        return nil
    }

    /// How many kernel steps run per frame. Reaction-diffusion takes many small steps
    /// for a lively, stable integration; a cellular automaton is one discrete
    /// generation per frame.
    var substeps: Int {
        switch kind {
        case .reactionDiffusion: return 14
        case let .predatorPrey(_, _, _, steps):
            return steps                    // the pace: each is one fixed kinetic step
        case .gameOfLife:        return 1
        case .lenia:             return 1
        case .smoothLife:        return 1   // one generation per frame, like Life
        case .ripples:           return 6   // rings cross the field at a usable pace:
                                            // wave speed scales as the square root of
                                            // the coupling gain, so a gain held well
                                            // under its stability limit buys its pace
                                            // back in substeps instead
        case .fluid:             return 1   // unused: the fluid runs its own pipeline
        case .multiScaleTuring:  return 1   // unused: Turing runs its own pipeline
        case let .sandpile(_, topplings):
            return topplings                // the pacing dial: an avalanche front
                                            // moves one texel per pass
        case let .fallingSand(passes, _):
            return passes                   // a multiple of four by construction: all
                                            // four block tilings run the same number of times
        case .watercolor:        return 1   // unused: watercolor runs its own pipeline
        case .cyclic:            return 1   // one generation per frame, like Life
        case .excitable:         return 1
        case .briansBrain:       return 1
        case .forestFire:        return 1
        case .hodgepodge:        return 1
        case .wireworld:         return 1
        case let .schelling(_, _, _, passes, _):
            return passes                   // the blocks walk one origin per pass, so
                                            // four passes reach every neighbor once
        case let .ising(_, _, sweeps, _):
            return sweeps * 2               // two checkerboard passes make one sweep
        case .selfWarp:          return 1   // unused: self-warp runs its own pipeline
        case .datamosh:          return 1   // unused: datamosh runs its own pipeline
        case let .shader(_, _, substeps, _): return max(1, substeps)
        }
    }

    /// The state a freshly allocated field starts at (before any seeding): the sim's
    /// rest state. Reaction-diffusion rests at chemical A = 1, B = 0 (an undisturbed
    /// substrate); the automaton rests dead/black.
    var restState: SIMD4<Float> {
        switch kind {
        case .reactionDiffusion: return SIMD4(1, 0, 0, 1)
        case .predatorPrey:      return SIMD4(1, 0, 0, 1)   // prey at capacity, no predators
        case .gameOfLife:        return SIMD4(0, 0, 0, 1)
        case .lenia:             return SIMD4(0, 0, 0, 1)
        case .smoothLife:        return SIMD4(0, 0, 0, 1)
        case .ripples:           return SIMD4(0, 0, 0, 1)   // a still surface
        case .fluid:             return SIMD4(0, 0, 0, 1)   // unused: runFluid clears its own fields
        case .multiScaleTuring:  return SIMD4(0, 0, 0, 1)   // unused: the field starts as noise,
                                                            // not a constant (a flat field is a
                                                            // fixed point of the rule), so the slot
                                                            // fills it with a seeded hash instead
        case .sandpile:          return SIMD4(0, 0, 0, 1)   // an empty table
        case .fallingSand:       return SIMD4(0, 0, 0, 1)   // an empty box
        case .watercolor:        return SIMD4(0, 0, 0, 0)   // unused: runWatercolor clears its own fields
        case .cyclic:            return SIMD4(0, 0, 0, 1)   // unused: starts as seeded
                                                            // random states (stateSeedFill)
        case .excitable:         return SIMD4(0, 0, 0, 1)   // everything at rest
        case .briansBrain:       return SIMD4(0, 0, 0, 1)   // everything ready
        case .forestFire:        return SIMD4(0, 0, 0, 1)   // bare ground, which
                                                            // grows itself in
        case .hodgepodge:        return SIMD4(0, 0, 0, 1)   // unused: starts as seeded
                                                            // random states (stateSeedFill)
        case .wireworld:         return SIMD4(0, 0, 0, 1)   // no wire anywhere
        case .schelling:         return SIMD4(0, 0, 0, 1)   // unused: starts as a seeded
                                                            // random mix (stateSeedFill)
        case .ising:             return SIMD4(0, 0, 0, 1)   // unused: starts as a seeded
                                                            // random mix (stateSeedFill)
        case let .shader(_, _, _, rest): return rest
        case .selfWarp:          return SIMD4(0, 0, 0, 0)   // unused: runSelfWarp clears
                                                            // and primes its own state
        case .datamosh:          return SIMD4(0, 0, 0, 0)   // unused: as the self-warp
        }
    }

    /// The `ollin_sim_*` fragment that advances one step.
    var stepFragment: String {
        switch kind {
        case .reactionDiffusion: return "ollin_sim_reaction_diffusion"
        case .predatorPrey:      return "ollin_sim_predator_prey"
        case .gameOfLife:        return "ollin_sim_life"
        case .lenia:             return "ollin_sim_lenia"
        case .smoothLife:        return "ollin_sim_smooth_life"
        case .ripples:           return "ollin_sim_ripples"
        case .fluid:             return ""   // unused: the fluid dispatches its own fragments
        case .multiScaleTuring:  return ""   // unused: Turing dispatches its own fragments
        case .sandpile:          return "ollin_sim_sandpile"
        case .fallingSand:       return "ollin_sim_falling_sand"
        case .watercolor:        return ""   // unused: watercolor dispatches its own fragments
        case .cyclic:            return "ollin_sim_cyclic"
        case .excitable:         return "ollin_sim_excitable"
        case .briansBrain:       return "ollin_sim_brain"
        case .forestFire:        return "ollin_sim_forest_fire"
        case .hodgepodge:        return "ollin_sim_hodgepodge"
        case .wireworld:         return "ollin_sim_wireworld"
        case .schelling:         return "ollin_sim_schelling"
        case .ising:             return "ollin_sim_ising"
        case .selfWarp:          return ""   // unused: self-warp dispatches its own fragments
        case .datamosh:          return ""   // unused: datamosh dispatches its own fragments
        case .shader:            return ""   // unused: the kernel is the sketch's own Shader
        }
    }

    /// The `ollin_sim_*` step variant that reads a modulation map as a second input
    /// texture, for sims whose parameters can vary across the field (`nil` when the
    /// sim has none). The renderer selects it only when the field's `modulation`
    /// layer was drawn this frame; the plain `stepFragment` path stays byte-identical
    /// for every unmodulated field.
    var modulatedStepFragment: String? {
        switch kind {
        case .reactionDiffusion: return "ollin_sim_reaction_diffusion_modulated"
        default: return nil
        }
    }

    /// The `ollin_sim_*` fragment that composites this frame's drawn seed marks
    /// onto the state before stepping. Most sims *replace* the state's channels
    /// with the mark's color where it covers (the default); ripples instead
    /// *adds* the mark's brightness to the height channel only, since its other
    /// channel is velocity and a mark that overwrote it would pin the surface
    /// (the drop model the wave equation wants).
    var injectFragment: String {
        switch kind {
        case .ripples:          return "ollin_sim_inject_height"
        case .multiScaleTuring: return "ollin_sim_inject_luma"
        case .sandpile:         return "ollin_sim_inject_sand"
        case .fallingSand:      return "ollin_sim_inject_grains"
        case .watercolor:       return ""   // unused: watercolor runs its own two injects
        case .excitable:        return "ollin_sim_inject_excite"
        case .briansBrain:      return "ollin_sim_inject_brain"
        case .wireworld:        return "ollin_sim_inject_wire"     // four levels, snapped
        case .forestFire:       return "ollin_sim_inject_fire"     // three levels, snapped
        case .schelling:        return "ollin_sim_inject_kinds"    // three levels, snapped
        case .ising:            return "ollin_sim_inject_spins"    // two levels, snapped
        case .shader:           return "ollin_sim_inject_data"     // by alpha, the state's own alpha kept
        default:                return "ollin_sim_inject"
        }
    }

    /// The per-step parameter rows bound after the texel size (the renderer passes
    /// them to the step fragment as `params[1]` onward).
    var params: [SIMD4<Float>] {
        switch kind {
        case let .reactionDiffusion(feed, kill, toFeed, toKill):
            // x/y are all the plain step reads, so a uniform sim (toFeed == feed,
            // toKill == kill) binds the same bytes as the plain form; z/w feed the
            // modulated step's per-texel lerp.
            return [SIMD4(Float(feed), Float(kill), Float(toFeed), Float(toKill))]
        case let .predatorPrey(halfSaturation, predatorGrowth, predatorDeath, _):
            return [SIMD4(Float(halfSaturation), Float(predatorGrowth), Float(predatorDeath),
                          Float(Sim.predatorPreyTimeStep))]
        case .gameOfLife:
            return []
        case let .lenia(radius, growthCenter, growthWidth, timeScale, rings):
            var ringRow = SIMD4<Float>(0, 0, 0, Float(rings.count))
            for (i, peak) in rings.prefix(3).enumerated() { ringRow[i] = Float(peak) }
            return [SIMD4(Float(radius), Float(1 / timeScale),
                          Float(growthCenter), Float(growthWidth)),
                    ringRow]
        case let .smoothLife(radius, birth, survival, intervalSoftness, cellSoftness):
            return [SIMD4(Float(radius), Float(birth.lowerBound), Float(birth.upperBound),
                          Float(intervalSoftness)),
                    SIMD4(Float(survival.lowerBound), Float(survival.upperBound),
                          Float(cellSoftness), 0)]
        case let .ripples(speed, damping):
            return [SIMD4(Float(speed), Float(damping), 0, 0)]
        case .fluid:
            return []   // unused: the fluid binds per-pass parameters itself
        case .multiScaleTuring:
            return []   // unused: Turing binds per-pass parameters itself
        case let .sandpile(pour, _):
            return [SIMD4(Float(pour), 0, 0, 0)]   // read by the inject, not the step
        case let .fallingSand(_, friction):
            return [SIMD4(Float(friction), 0, 0, 0)]
        case .watercolor:
            return []   // unused: watercolor binds per-pass parameters itself
        case let .cyclic(states, threshold, range, neighborhood, _):
            return [SIMD4(Float(states), Float(threshold), Float(range),
                          neighborhood == .moore ? 1 : 0)]
        case let .excitable(states, threshold, range, neighborhood):
            // states also read by the inject: a mark excites to state 1 of `states`.
            return [SIMD4(Float(states), Float(threshold), Float(range),
                          neighborhood == .moore ? 1 : 0)]
        case .briansBrain:
            return []
        case let .forestFire(growth, lightning, neighborhood, seed):
            return [SIMD4(Float(growth), Float(lightning),
                          neighborhood == .moore ? 1 : 0, Float(ShaderSeed.folded(seed)))]
        case let .hodgepodge(states, k1, k2, g, neighborhood, _):
            return [SIMD4(Float(states), Float(k1), Float(k2), Float(g)),
                    SIMD4(neighborhood == .moore ? 1 : 0, 0, 0, 0)]
        case .wireworld:
            return []
        case let .schelling(preference, _, mobility, passes, seed):
            // The vacancy is read by the seed fill, not the step.
            return [SIMD4(Float(preference), Float(mobility), Float(ShaderSeed.folded(seed)), Float(passes))]
        case let .ising(temperature, field, sweeps, seed):
            // The sweeps per frame let the step count passes across frames for its coin.
            return [SIMD4(Float(temperature), Float(field), Float(ShaderSeed.folded(seed)), Float(sweeps))]
        case .selfWarp, .datamosh:
            return []   // unused: these bind per-pass parameters themselves
        case .shader:
            return []   // the kernel's own `params` go in the user-shader buffer
        }
    }

    /// The sketch's own kernels, for a `.shader` sim: the step, and the inject when one
    /// was given (nil means the data inject, `ollin_sim_inject_data`).
    var userKernel: (step: Shader, inject: Shader?)? {
        if case let .shader(step, inject, _, _) = kind { return (step, inject) }
        return nil
    }

    /// The rows a step is handed about the field it runs on, after its own: which
    /// axes wrap, for the one rule that depends on it. The Ising checkerboard has
    /// a seam to keep on a wrapping side of odd length, and none on a side that
    /// does not wrap. The renderer and the exported page both bind these.
    func fieldRows(wrapsX: Bool, wrapsY: Bool) -> [SIMD4<Float>] {
        if case .ising = kind { return [SIMD4(wrapsX ? 1 : 0, wrapsY ? 1 : 0, 0, 0)] }
        return []
    }

    /// Whether the field's `edge` decides what this sim reads past the border. True for
    /// every sim that taps its neighbors through the field's sampler; false for the sims
    /// whose physics fix their boundary (ripples absorb at a clamped rim, the sandpile is
    /// open, the falling sand is a closed box, Schelling's board is bounded) and for the
    /// multi-pass pipelines (fluid, Turing, watercolor, self-warp), which bind their own.
    var honorsEdge: Bool {
        switch kind {
        case .reactionDiffusion, .predatorPrey, .gameOfLife, .lenia, .smoothLife,
             .cyclic, .excitable, .briansBrain, .forestFire, .hodgepodge, .wireworld,
             .ising, .shader:
            return true
        case .ripples, .fluid, .multiScaleTuring, .sandpile, .fallingSand, .watercolor,
             .schelling, .selfWarp, .datamosh:
            return false
        }
    }
}

/// Which cells count as a cell's neighbors in the grid automata (`Sim.cyclic`,
/// `Sim.excitable`, `Sim.hodgepodge`, `Sim.forestFire`). With a `range` above 1 the same two shapes
/// scale up: `.moore` is the full block within that distance, `.vonNeumann` the
/// diamond.
public enum CellNeighborhood: Sendable, Equatable, Hashable {
    /// The edge-sharing cells: four at range 1, a diamond further out.
    case vonNeumann
    /// The edge sharers plus the corners: eight at range 1, a full block further out.
    case moore
}

/// What a cell of a `Sim.fallingSand` field holds, and the gray level that lays
/// it down. The field stores one material per texel as a quarter-step gray, so a
/// mark's brightness picks the material: `fill(SandMaterial.sand.color)` before a
/// `drawCircle` drops a disc of sand, and the raw `image` reads back the same
/// levels (empty black, water a third gray, sand two thirds, wall white).
public enum SandMaterial: Int, Sendable, CaseIterable {
    /// Nothing; sand and water fall or flow into it. Drawn as black, it erases.
    case empty = 0
    /// A fluid: it falls, spreads sideways to level out, and lets sand sink through it.
    case water = 1
    /// A grain: it falls, sinks through water, and rolls off a slope into a heap.
    case sand = 2
    /// Fixed: it never moves and nothing passes through it.
    case wall = 3

    /// The gray a mark uses to lay this material down (the level the field stores).
    public var color: Color {
        Color(white: Double(rawValue) / Double(SandMaterial.allCases.count - 1))
    }
}

/// What a cell of a `Sim.wireworld` field holds, and the gray level that lays it
/// down. The field stores one state per texel as a third-step gray, so a mark's
/// brightness picks the state: `fill(WireworldCell.conductor.color)` before a
/// `drawRect` lays wire, `.head` puts an electron on it, and the raw `image` reads
/// back the same levels (empty black, conductor a third gray, tail two thirds,
/// head white).
public enum WireworldCell: Int, Sendable, CaseIterable {
    /// Nothing. Drawn as black, it erases.
    case empty = 0
    /// Wire: it carries an electron, becoming a head when one or two neighbors are heads.
    case conductor = 1
    /// The back of an electron: it is conductor again next step, and cannot be re-lit.
    case tail = 2
    /// The front of an electron: it is a tail next step, and lights the wire ahead.
    case head = 3

    /// The gray a mark uses to lay this state down (the level the field stores).
    public var color: Color {
        Color(white: Double(rawValue) / Double(WireworldCell.allCases.count - 1))
    }
}

/// What a cell of a `Sim.schelling` field holds, and the gray level that stamps it:
/// empty, or an agent of one of the two kinds. `fill(SchellingCell.first.color)`
/// before a mark settles a block of the first kind, black clears one, and the raw
/// `image` reads back the same levels (empty black, the first kind mid gray, the
/// second white).
public enum SchellingCell: Int, Sendable, CaseIterable {
    /// Nobody lives here; a mover can take it.
    case empty = 0
    /// An agent of the first kind.
    case first = 1
    /// An agent of the second kind.
    case second = 2

    /// The gray a mark uses to stamp this state (the level the field stores).
    public var color: Color {
        Color(white: Double(rawValue) / Double(SchellingCell.allCases.count - 1))
    }
}

/// What a cell of a `Sim.ising` field holds, and the gray that stamps it: a spin
/// down or up. `fill(IsingSpin.up.color)` before a mark magnetizes a patch up,
/// black flips one down, and the raw `image` reads back the same two levels (down
/// black, up white).
public enum IsingSpin: Int, Sendable, CaseIterable {
    /// A spin pointing down, the black level.
    case down = 0
    /// A spin pointing up, the white level.
    case up = 1

    /// The gray a mark uses to stamp this spin (the level the field stores).
    public var color: Color {
        Color(white: Double(rawValue))
    }
}

/// One magnification in a `Sim.multiScaleTuring` field: a pair of averaging radii
/// and how hard that scale pushes when it wins the step.
///
/// A scale is a Turing rule in miniature. It averages the field over a disc of
/// `activatorRadius` and again over a larger disc of `inhibitorRadius`; the sign of
/// the difference says which way to move, and `amount` says how far. What makes the
/// picture multi-scale is that every pixel each step runs *all* the scales and only
/// the one whose two averages are closest together gets to act, so a region settles
/// into whichever magnification currently has the least to say about it.
///
/// The radii are in field texels, so they follow the `SimField`'s `scale`: a field at
/// `scale: 0.5` on a 1080 canvas is 540 texels across, and a radius of 32 spans about
/// 6% of it. Keep a clear gap between the scales (the default ladder doubles both
/// radii each rung); scales that overlap closely tend to produce one blurred texture
/// instead of distinct nested structure.
public struct TuringScale: Sendable, Equatable {

    /// How many scales one field can run. Six is a practical ceiling: the step
    /// samples the blur pyramid twice per scale, times the symmetry count.
    public static let maxScales = 6

    /// Radius of the smaller, activating average, in field texels.
    public var activatorRadius: Double
    /// Radius of the larger, inhibiting average, in field texels. Larger than
    /// `activatorRadius`; the ratio between them sets how separated the features are.
    public var inhibitorRadius: Double
    /// How far the field moves in one step when this scale wins, as a fraction of the
    /// field's full range. Small is the point: large amounts race to a coarse
    /// equilibrium and lose the fine structure, and they flicker in an animation.
    public var amount: Double
    /// Multiplies both averages before they are compared, so it scales this rule's say
    /// in the least-variation contest: above 1 the scale wins more often, below 1 less.
    /// A negative weight inverts the rule, which is what makes a scale carve dark
    /// features where it would otherwise raise light ones.
    public var weight: Double
    /// Folds this scale's averages around the field's center with n-fold rotational
    /// symmetry, by averaging each point with its n counterparts around the circle.
    /// 0 or 1 leaves the scale free. Different symmetries on different scales is the
    /// arrangement behind the diatom-like plates in McCabe's later figures.
    public var symmetry: Int

    /// The radius over which this scale's disagreement is averaged before the scales are
    /// compared, in field texels. This is the parameter that decides how large a region a
    /// scale can claim, and it is load-bearing rather than a refinement: read at a single
    /// point, a fine scale's disagreement passes through zero along every contour of its
    /// own structure, and since the *least* disagreement wins, it would take a dense web
    /// of pixels everywhere and bury the coarse scales. Averaging over the scale's own
    /// neighborhood removes those accidental zeros. Defaults to `inhibitorRadius`;
    /// smaller sharpens the boundaries between scale regions, and 0 (single point) gives
    /// the finest, most detailed picture, which is also the least multi-scale one.
    public var variationRadius: Double

    public init(activatorRadius: Double, inhibitorRadius: Double, amount: Double,
                weight: Double = 1, symmetry: Int = 0, variationRadius: Double? = nil) {
        self.activatorRadius = max(0.5, activatorRadius)
        self.inhibitorRadius = max(self.activatorRadius + 0.5, inhibitorRadius)
        self.amount = max(0, amount)
        self.weight = weight
        self.symmetry = max(0, min(24, symmetry))
        self.variationRadius = max(0, variationRadius ?? self.inhibitorRadius)
    }

    /// The classic five-rung ladder: activator radii doubling from 2 to 32 texels, each
    /// rung's inhibitor twice its activator, all pushing equally hard.
    ///
    /// The two choices worth knowing before changing them. **Equal amounts** are what
    /// make the picture nest: whichever rung pushes hardest sets the field's range, and
    /// after every step renormalizes, the rest are squeezed toward mid gray, so an uneven
    /// ladder gives one scale's pattern with the others as a faint wash. **Starting at 2
    /// rather than 1** keeps the finest features a few texels across; a rung at radius 1
    /// works on single texels, and pixel-scale features read as speckle rather than as
    /// detail.
    public static let ladder: [TuringScale] = [
        TuringScale(activatorRadius: 2,  inhibitorRadius: 4,  amount: 0.02),
        TuringScale(activatorRadius: 4,  inhibitorRadius: 8,  amount: 0.02),
        TuringScale(activatorRadius: 8,  inhibitorRadius: 16, amount: 0.02),
        TuringScale(activatorRadius: 16, inhibitorRadius: 32, amount: 0.02),
        TuringScale(activatorRadius: 32, inhibitorRadius: 64, amount: 0.02),
    ]

    /// The ladder folded into n-fold rotational symmetry, the arrangement that gives
    /// the radially symmetric plates. Every scale takes the same fold.
    public static func rosette(_ symmetry: Int) -> [TuringScale] {
        ladder.map {
            TuringScale(activatorRadius: $0.activatorRadius, inhibitorRadius: $0.inhibitorRadius,
                        amount: $0.amount, weight: $0.weight, symmetry: symmetry,
                        variationRadius: $0.variationRadius)
        }
    }

    /// A coarser, sparser ladder: three widely separated scales, so the field settles into
    /// big smooth lobes with just a little structure on top of them.
    public static let broad: [TuringScale] = [
        TuringScale(activatorRadius: 5,  inhibitorRadius: 12, amount: 0.02),
        TuringScale(activatorRadius: 16, inhibitorRadius: 40, amount: 0.02),
        TuringScale(activatorRadius: 48, inhibitorRadius: 110, amount: 0.02),
    ]
}

/// The curated arrangements again on the array itself, so they can be written with
/// leading-dot syntax where a `Sim.multiScaleTuring` expects a list of scales:
/// `.multiScaleTuring(scales: .rosette(9))`.
extension [TuringScale] {
    /// See `TuringScale.ladder`.
    public static var ladder: [TuringScale] { TuringScale.ladder }
    /// See `TuringScale.broad`.
    public static var broad: [TuringScale] { TuringScale.broad }
    /// See `TuringScale.rosette(_:)`.
    public static func rosette(_ symmetry: Int) -> [TuringScale] { TuringScale.rosette(symmetry) }
}
