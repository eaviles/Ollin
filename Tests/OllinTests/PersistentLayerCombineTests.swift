@testable import Ollin
import Testing
import CoreGraphics
import Foundation

/// The persistent layers as the base of a combine: `Feedback`, `Accumulator`, and
/// `SimField` each forward `combined(with:_:)` to the layer they show, beside
/// `filtered(_:)`. Before the forwarders a sketch reached a combine through a filter
/// that changed nothing (`.exposure(stops: 0)`), so each check draws both ways and
/// asks for the same pixels, and the planted case asks that the base actually
/// matters (a combine that ignored it would match its twin trivially).
///
/// The same three as a combine's second input, under a plain layer and under
/// each other: handed over as it is, a persistent layer gives a combine the
/// picture a do-nothing filter over it gives, and the picture a plain layer
/// that draws its image holds.
@Suite
@MainActor
struct PersistentLayerCombineTests {

    @Test(.enabled(if: Snapshot.hasMetal))
    func eachCombineEqualsTheHopItReplaces() throws {
        for kind in CombineProbe.Kind.allCases {
            let direct = try OllinApp.image(of: CombineProbe(kind, hop: false), frame: 4)
            let hopped = try OllinApp.image(of: CombineProbe(kind, hop: true), frame: 4)
            let (differing, worst) = ImageSourceTests.compare(direct, hopped)
            #expect(differing == 0, "\(kind): \(differing) pixels differ, by up to \(worst) levels")
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func theBaseIsWhatTheCombineMasks() throws {
        for kind in CombineProbe.Kind.allCases {
            let shown = try OllinApp.image(of: CombineProbe(kind, hop: false), frame: 4)
            let blank = try OllinApp.image(of: CombineProbe(kind, hop: false, blankBase: true), frame: 4)
            let (differing, _) = ImageSourceTests.compare(shown, blank)
            #expect(differing > 1000, "\(kind): the masked base changed only \(differing) pixels")
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal), arguments: SecondInputProbe.Base.allCases)
    func aPersistentLayerIsASecondInput(under base: SecondInputProbe.Base) throws {
        for second in SecondInputProbe.Second.allCases {
            let direct = try OllinApp.image(of: SecondInputProbe(base, second, .direct), frame: 4)
            let hopped = try OllinApp.image(of: SecondInputProbe(base, second, .hop), frame: 4)
            let (differing, worst) = ImageSourceTests.compare(direct, hopped)
            #expect(differing == 0, "\(second) under \(base): \(differing) pixels differ from the filter route, by up to \(worst) levels")
            // The second input has to matter, or the two routes agree for nothing.
            let blank = try OllinApp.image(of: SecondInputProbe(base, second, .direct, blankSecond: true), frame: 4)
            let (changed, _) = ImageSourceTests.compare(direct, blank)
            #expect(changed > 1000, "\(second) under \(base): the second input changed only \(changed) pixels")
        }
    }

    /// The other way through: a plain layer that draws the persistent layer's
    /// image is filled after it, and holds the picture the combine reads.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: SecondInputProbe.Second.allCases)
    func aSecondInputIsThePictureAPlainLayerWouldDraw(_ second: SecondInputProbe.Second) throws {
        let direct = try OllinApp.image(of: SecondInputProbe(.layer, second, .direct), frame: 4)
        let copied = try OllinApp.image(of: SecondInputProbe(.layer, second, .copy), frame: 4)
        let (differing, worst) = ImageSourceTests.compare(direct, copied)
        #expect(differing == 0, "\(second): \(differing) pixels differ from the plain-layer route, by up to \(worst) levels")
    }

    /// A frame that opens no block on a feedback layer reads what its last
    /// block drew, as the layer's `image` does.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aRestingFeedbackLayerIsStillASecondInput() throws {
        let direct = try OllinApp.image(of: SecondInputProbe(.layer, .feedback, .direct, restsAfter: 3), frame: 5)
        let copied = try OllinApp.image(of: SecondInputProbe(.layer, .feedback, .copy, restsAfter: 3), frame: 5)
        let (differing, worst) = ImageSourceTests.compare(direct, copied)
        #expect(differing == 0, "\(differing) pixels differ from the plain-layer route, by up to \(worst) levels")
        let blank = try OllinApp.image(of: SecondInputProbe(.layer, .feedback, .direct, blankSecond: true, restsAfter: 3), frame: 5)
        let (changed, _) = ImageSourceTests.compare(direct, blank)
        #expect(changed > 1000, "the resting layer changed only \(changed) pixels")
    }

    /// A field that organizes itself is drawn into by no block, so reading it
    /// is what keeps it stepping. Read only as a combine's second input, it
    /// steps as it does under the filter that reads it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aFieldReadOnlyAsASecondInputKeepsStepping() throws {
        let direct = try OllinApp.image(of: UnseededFieldProbe(hop: false), frame: 4)
        let hopped = try OllinApp.image(of: UnseededFieldProbe(hop: true), frame: 4)
        let (differing, worst) = ImageSourceTests.compare(direct, hopped)
        #expect(differing == 0, "\(differing) pixels differ from the filter route, by up to \(worst) levels")
        let still = try OllinApp.image(of: UnseededFieldProbe(hop: false), frame: 1)
        let (moved, _) = ImageSourceTests.compare(direct, still)
        #expect(moved > 1000, "four frames on, the field changed only \(moved) pixels")
    }
}

/// A flat ground mixed with a self-organizing field that nothing draws into
/// and nothing else reads.
private final class UnseededFieldProbe: Sketch {
    var hop = false
    var field: SimField!
    convenience init(hop: Bool) { self.init(); self.hop = hop }
    override var canvasSize: CanvasSize { .square(160) }
    override func setup() { field = makeSimField(.multiScaleTuring(), scale: 0.5) }
    override func draw() {
        background(.black)
        let layer = makeRenderTarget()
        withTarget(layer) { background(Color(red: 0.2, green: 0.3, blue: 0.6)) }
        let op = Combine.mix(amount: 0.5)
        let result = hop ? layer.combined(with: field.filtered(.exposure(stops: 0)), op)
                         : layer.combined(with: field, op)
        drawImage(result.image, 0, 0)
    }
}

/// A base (a plain layer or a persistent one) mixed half and half with a
/// persistent layer of moving marks as the second input: handed over as it is,
/// through the do-nothing filter, or through a plain layer that draws its image.
final class SecondInputProbe: Sketch {
    enum Base: CaseIterable { case layer, feedback, accumulator, simField }
    enum Second: CaseIterable { case feedback, accumulator, simField }
    enum Route { case direct, hop, copy }
    var base: Base = .layer
    var second: Second = .feedback
    var route: Route = .direct
    var blankSecond = false
    /// The second input's block is opened on frames up to this one, and never after.
    var restsAfter = Int.max
    var baseTrails: Feedback!, baseLight: Accumulator!, baseField: SimField!
    var trails: Feedback!, light: Accumulator!, field: SimField!

    convenience init(_ base: Base, _ second: Second, _ route: Route, blankSecond: Bool = false,
                     restsAfter: Int = .max) {
        self.init()
        self.base = base
        self.second = second
        self.route = route
        self.blankSecond = blankSecond
        self.restsAfter = restsAfter
    }

    override var canvasSize: CanvasSize { .square(160) }

    override func setup() {
        baseTrails = makeFeedback(); baseLight = makeAccumulator(); baseField = makeSimField(.selfWarp())
        trails = makeFeedback(); light = makeAccumulator(); field = makeSimField(.selfWarp())
    }

    override func draw() {
        background(.black)
        let op = Combine.mix(amount: 0.5)

        // The second input: a mark that moves, on a layer left clear around it.
        if frameCount <= restsAfter {
            switch second {
            case .feedback: withFeedback(trails) { previous in drawImage(previous, 0, 0); mark() }
            case .accumulator: withAccumulator(light) { mark() }
            case .simField: withField(field) { mark() }
            }
        }
        func joined(_ combine: (RenderTarget) -> RenderTarget,
                    _ direct: () -> RenderTarget) -> RenderTarget {
            switch route {
            case .direct:
                return direct()
            case .hop:
                switch second {
                case .feedback: return combine(trails.filtered(.exposure(stops: 0)))
                case .accumulator: return combine(light.filtered(.exposure(stops: 0)))
                case .simField: return combine(field.filtered(.exposure(stops: 0)))
                }
            case .copy:
                let copy = makeRenderTarget(precision: .float32)
                withTarget(copy) {
                    switch second {
                    case .feedback: drawImage(trails.image, 0, 0)
                    case .accumulator: drawImage(light.image, 0, 0)
                    case .simField: drawImage(field.image, 0, 0)
                    }
                }
                return combine(copy)
            }
        }

        let result: RenderTarget
        switch base {
        case .layer:
            let layer = makeRenderTarget()
            withTarget(layer) { ground() }
            result = joined({ layer.combined(with: $0, op) }) {
                switch second {
                case .feedback: return layer.combined(with: trails, op)
                case .accumulator: return layer.combined(with: light, op)
                case .simField: return layer.combined(with: field, op)
                }
            }
        case .feedback:
            withFeedback(baseTrails) { _ in ground() }
            result = joined({ baseTrails.combined(with: $0, op) }) {
                switch second {
                case .feedback: return baseTrails.combined(with: trails, op)
                case .accumulator: return baseTrails.combined(with: light, op)
                case .simField: return baseTrails.combined(with: field, op)
                }
            }
        case .accumulator:
            withAccumulator(baseLight) { ground() }
            result = joined({ baseLight.combined(with: $0, op) }) {
                switch second {
                case .feedback: return baseLight.combined(with: trails, op)
                case .accumulator: return baseLight.combined(with: light, op)
                case .simField: return baseLight.combined(with: field, op)
                }
            }
        case .simField:
            withField(baseField) { ground() }
            result = joined({ baseField.combined(with: $0, op) }) {
                switch second {
                case .feedback: return baseField.combined(with: trails, op)
                case .accumulator: return baseField.combined(with: light, op)
                case .simField: return baseField.combined(with: field, op)
                }
            }
        }
        drawImage(result.image, 0, 0)
    }

    /// The base's picture: a ground and a bar that moves.
    private func ground() {
        background(Color(red: 0.2, green: 0.3, blue: 0.6))
        noStroke()
        fill(.orange)
        drawRect(20 + Double(frameCount) * 6, 30, 50, 90)
    }

    /// The second input's picture: a disc that moves, or nothing for the blank one.
    private func mark() {
        guard !blankSecond else { return }
        noStroke()
        fill(Color(red: 0.9, green: 0.2, blue: 0.5))
        drawCircle(50 + Double(frameCount) * 7, 96, 36)
    }
}

/// A persistent layer of moving marks, masked by a disc in a second layer, through
/// the forwarder or through the do-nothing filter that stood in for it.
private final class CombineProbe: Sketch {
    enum Kind: CaseIterable { case feedback, accumulator, simField }
    var kind: Kind = .feedback
    var hop = false
    var blankBase = false
    var trails: Feedback!
    var light: Accumulator!
    var field: SimField!

    convenience init(_ kind: Kind, hop: Bool, blankBase: Bool = false) {
        self.init()
        self.kind = kind
        self.hop = hop
        self.blankBase = blankBase
    }

    override var canvasSize: CanvasSize { .square(160) }

    override func setup() {
        trails = makeFeedback()
        light = makeAccumulator()
        field = makeSimField(.selfWarp())
    }

    override func draw() {
        background(.black)
        let mask = makeRenderTarget()
        withTarget(mask) {
            background(.clear)
            noStroke()
            fill(.white)
            drawCircle(80, 80, 50)
        }
        let combine = Combine.mask(channel: .alpha)
        let result: RenderTarget
        switch kind {
        case .feedback:
            withFeedback(trails) { previous in
                drawImage(previous, 0, 0)
                marks()
            }
            result = hop ? trails.filtered(.exposure(stops: 0)).combined(with: mask, combine)
                         : trails.combined(with: mask, combine)
        case .accumulator:
            withAccumulator(light) { marks() }
            result = hop ? light.filtered(.exposure(stops: 0)).combined(with: mask, combine)
                         : light.combined(with: mask, combine)
        case .simField:
            withField(field) { marks() }
            result = hop ? field.filtered(.exposure(stops: 0)).combined(with: mask, combine)
                         : field.combined(with: mask, combine)
        }
        drawImage(result.image, 0, 0)
    }

    /// A ground and a mark that moves a little each frame, or nothing at all for
    /// the blank base.
    private func marks() {
        guard !blankBase else { return }
        background(Color(red: 0.2, green: 0.3, blue: 0.6))
        noStroke()
        fill(.orange)
        drawRect(20 + Double(frameCount) * 6, 30, 50, 90)
    }
}
