@testable import Ollin
import Testing
import CoreGraphics

/// Behavioral probes for the caustics chain (`caustics()`): the invariants a mean-diff
/// snapshot can't pin. The opt-in must be *inert without a casting material* (byte-equal
/// to the same frame without the call), a glass lens must land real light inside its own
/// shadow, and a tinted lens must land light of its own color. All ray-tracing-gated:
/// on a non-tracing device `caustics()` is a documented no-op and there is nothing to
/// probe. The comparisons are on/off pairs of one fixed frame, so the per-pixel
/// difference isolates exactly what the photons added.
@Suite
@MainActor
struct CausticRenderProbes {

    /// Mean of one channel over a fractional region (top-left origin).
    private func mean(_ data: [UInt8], width: Int, height: Int, channel: Int,
                      x: ClosedRange<Double>, y: ClosedRange<Double>) -> Double {
        var sum = 0, count = 0
        for py in Int(Double(height) * y.lowerBound)..<Int(Double(height) * y.upperBound) {
            for px in Int(Double(width) * x.lowerBound)..<Int(Double(width) * x.upperBound) {
                sum += Int(data[(py * width + px) * 4 + channel]); count += 1
            }
        }
        return Double(sum) / Double(max(count, 1))
    }

    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing))
    func inertWithoutACastingMaterial() throws {
        // caustics() with only matte surfaces in the frame must not encode anything:
        // the frame renders byte-identical to the same frame without the call (the
        // whole chain is gated on a transmitting or mirror-polished material existing).
        let with = try OllinApp.image(of: CausticProbe.make(kind: .matteOn), frame: 1)
        let without = try OllinApp.image(of: CausticProbe.make(kind: .matteOff), frame: 1)
        #expect(pixels(of: with) == pixels(of: without))
    }

    /// An exported caustic is the same pixels every time. The trace used to
    /// append its photons through an atomic counter, so they reached the
    /// additive splat in a different order each run and rounded to a level or
    /// two apart in the half-float layer (85 pixels of the example at the
    /// eighth second); every trace thread now writes its own slot.
    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing))
    func anExportedCausticRepeats() throws {
        let first = pixels(of: try OllinApp.image(of: CausticProbe.make(kind: .lensOn), frame: 1))
        for _ in 0 ..< 3 {
            let again = pixels(of: try OllinApp.image(of: CausticProbe.make(kind: .lensOn), frame: 1))
            #expect(again == first, "the caustic drew differently")
        }
    }

    /// An export traces the same photons at every frame, so a caustic holds
    /// still across an exported sequence of a still scene instead of re-rolling
    /// its sparks each frame (the jitter was keyed to the frame index, and an
    /// export keeps no history to average the rolls). The scene without caustics
    /// is the control: it has to match across the two frames as well, or the
    /// comparison would prove nothing.
    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing))
    func anExportedCausticHoldsStillFromFrameToFrame() throws {
        let offEarly = pixels(of: try OllinApp.image(of: CausticProbe.make(kind: .lensOff), frame: 1))
        let offLate = pixels(of: try OllinApp.image(of: CausticProbe.make(kind: .lensOff), frame: 7))
        #expect(offLate == offEarly, "the scene itself changed between the two frames")
        let early = pixels(of: try OllinApp.image(of: CausticProbe.make(kind: .lensOn), frame: 1))
        let late = pixels(of: try OllinApp.image(of: CausticProbe.make(kind: .lensOn), frame: 7))
        let moved = zip(early, late).filter { $0 != $1 }.count
        #expect(moved == 0, "the caustic drew \(moved) channel values differently at frame 7")
    }

    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing))
    func aLensLandsLightInsideItsOwnShadow() throws {
        // A hovering glass sphere with castShadows() on: direct light cannot reach
        // the floor under it, so with caustics off the patch is plain shadow. The
        // photons refracted through the lens must brighten that patch, and must not
        // touch a far corner the lens never focuses onto.
        let on = try OllinApp.image(of: CausticProbe.make(kind: .lensOn), frame: 1)
        let off = try OllinApp.image(of: CausticProbe.make(kind: .lensOff), frame: 1)
        let dOn = pixels(of: on), dOff = pixels(of: off)
        func luma(_ d: [UInt8], x: ClosedRange<Double>, y: ClosedRange<Double>) -> Double {
            mean(d, width: on.width, height: on.height, channel: 1, x: x, y: y)
        }
        let spotOn = luma(dOn, x: 0.40...0.60, y: 0.55...0.75)
        let spotOff = luma(dOff, x: 0.40...0.60, y: 0.55...0.75)
        #expect(spotOn - spotOff > 10,
                "expected the focus patch brighter with caustics: on \(spotOn), off \(spotOff)")
        let cornerOn = luma(dOn, x: 0.02...0.12, y: 0.02...0.12)
        let cornerOff = luma(dOff, x: 0.02...0.12, y: 0.02...0.12)
        #expect(abs(cornerOn - cornerOff) < 3,
                "expected the far corner untouched: on \(cornerOn), off \(cornerOff)")
    }

    /// A caustic lies on the surface the light reached. A panel standing in front of it
    /// hides it, and is not lit by it, even where the near plane is so close to the eye
    /// that the two stand at nearly one depth.
    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing), arguments: [1, 0.0004, 0])
    func aPanelInFrontHidesTheCaustic(near: Double) throws {
        func added(panel: Bool) throws -> Double {
            func frame(_ kind: CausticProbe.Kind) throws -> CGImage {
                let probe = CausticProbe.make(kind: kind)
                probe.near = near
                // At 0 the camera is flat, with a range so long that the panel and the
                // floor stand at nearly one depth.
                probe.isFlat = near == 0
                probe.hasPanel = panel
                return try OllinApp.image(of: probe, frame: 1)
            }
            let on = try frame(.lensOn), off = try frame(.lensOff)
            func patch(_ image: CGImage) -> Double {
                mean(pixels(of: image), width: image.width, height: image.height, channel: 1, x: 0.40...0.60, y: 0.50...0.75)
            }
            return patch(on) - patch(off)
        }
        let open = try added(panel: false), hidden = try added(panel: true)
        #expect(open > 8, "the lens lights the floor by \(open)")
        #expect(abs(hidden) < 0.5, "the panel in front took \(hidden) of it")
    }

    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing))
    func aTintedLensLandsLightOfItsOwnColor() throws {
        // The same lens in absorbing green glass: what the photons add to the focus
        // patch must lean green (the Beer-Lambert tint rides the photon), where the
        // clear lens's addition is neutral.
        let green = try OllinApp.image(of: CausticProbe.make(kind: .greenLensOn), frame: 1)
        let off = try OllinApp.image(of: CausticProbe.make(kind: .greenLensOff), frame: 1)
        let dG = pixels(of: green), dOff = pixels(of: off)
        func channelMean(_ d: [UInt8], _ c: Int) -> Double {
            mean(d, width: green.width, height: green.height, channel: c,
                 x: 0.40...0.60, y: 0.55...0.75)
        }
        let addedGreen = channelMean(dG, 1) - mean(dOff, width: off.width, height: off.height,
                                                   channel: 1, x: 0.40...0.60, y: 0.55...0.75)
        let addedRed = channelMean(dG, 0) - mean(dOff, width: off.width, height: off.height,
                                                 channel: 0, x: 0.40...0.60, y: 0.55...0.75)
        // At physical brightness the green addition is about 5 levels over a red
        // one under half a level (2026-10-07); the floor was 6 while the caustic
        // shaded a physically based floor at pi times its light.
        #expect(addedGreen > 3, "expected a green caustic: added green \(addedGreen)")
        #expect(addedGreen - addedRed > 3,
                "expected the addition to lean green: green \(addedGreen), red \(addedRed)")
    }
}

/// The probe scene, one variant per case: a fixed steep camera over a matte floor,
/// a sun almost straight down, and a hovering ball lens whose focal point lands on
/// the floor near the frame's lower center.
private final class CausticProbe: Sketch {
    enum Kind {
        case matteOn, matteOff            // no casting material: must match exactly
        case lensOn, lensOff
        case greenLensOn, greenLensOff
    }
    var kind: Kind = .lensOn
    var near = 1.0
    var isFlat = false
    /// A matte panel between the eye and the place the lens focuses on.
    var hasPanel = false

    static func make(kind: Kind) -> CausticProbe {
        let probe = CausticProbe()
        probe.kind = kind
        return probe
    }

    override var canvasSize: CanvasSize { .square(192) }

    override func draw() {
        background(Color(white: 0.05))
        let eye = Vector3(0, 5.2, 3.4), target = Vector3(0, 0, 0.3)
        if isFlat {
            ortho(eye: eye, target: target, height: 6, near: 0, far: 100_000)
        } else {
            perspective(eye: eye, target: target, fieldOfView: .pi / 3.4, near: near, far: 30)
        }
        directionalLight(.white, direction: Vector3(-0.05, -1, -0.02), intensity: 2)
        castShadows()
        switch kind {
        case .matteOn, .matteOff:
            if kind == .matteOn { caustics() }
            withState {
                material(.dielectric(roughness: 0.7))
                fill(Color(white: 0.6))
                translate(0, 1.4, 0.3)
                drawSphere(radius: 1.0)
            }
        case .lensOn, .lensOff:
            if kind == .lensOn { caustics() }
            lens(clear: true)
        case .greenLensOn, .greenLensOff:
            if kind == .greenLensOn { caustics() }
            lens(clear: false)
        }
        withState {
            material(.dielectric(roughness: 0.85))
            fill(Color(white: 0.55))
            translate(0, -0.5, 0)
            drawBox(width: 18, height: 1.0, depth: 14)
        }
        if hasPanel {
            withState {
                material(.dielectric(roughness: 0.85))
                fill(Color(white: 0.55))
                // Square to the eye's line to the floor, so the light reaches its face.
                // A flat camera does not enlarge it, and looks at the place from higher up.
                if isFlat { translate(0, 3, 2.95) } else { translate(0, 3.4, 2.3) }
                rotateX(-1.03)
                drawBox(width: 1.6, height: isFlat ? 1.9 : 1.3, depth: 0.02)
            }
        }
    }

    private func lens(clear: Bool) {
        withState {
            if clear {
                material(.glass(thickness: 2.0))
            } else {
                material(.glass(thickness: 2.0,
                                attenuationColor: Color(hex: 0x2e8f5b),
                                attenuationDistance: 1.2))
            }
            fill(.white)
            translate(0, 1.45, 0.3)
            drawSphere(radius: 1.0)
        }
    }
}
