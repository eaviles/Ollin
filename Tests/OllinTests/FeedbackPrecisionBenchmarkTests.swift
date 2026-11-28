@testable import Ollin
import Foundation
import Metal
import MetalKit
import QuartzCore
import Testing

/// What a loop costs at each precision: the measurement behind a feedback
/// layer's default, and behind a kept canvas keeping its own. One process, one
/// runner, the GPU kept saturated, the variants taking turns, and wall clock
/// per frame, since a frame's own GPU span carries its neighbors' work when
/// three are in flight.
///
/// Each loop variant draws the same loop into `layers` feedback layers, so a
/// layer's cost is the variant's frame time less the floor's, over the count;
/// the encode's own cost is the same at both precisions, so the difference
/// between two precisions is the GPU's. The canvas variants are one canvas
/// each, and are read against the canvas cleared each frame.
///
/// Run it with `Scripts/benchmark.sh loops`. Read on an M2 at 1080 on
/// 2026-11-28: a loop 0.30 ms a layer in half float and 0.37 in single
/// precision (18.4 MB against 36.4 MB a layer); a blur of radius 8 over it
/// 0.17 ms against 0.71; a bloom 0.64 against 1.53; a kept canvas 0.04 ms
/// over a cleared one in half float and 0.20 in single precision, and 45 MB
/// more.
@Suite(.serialized)
@MainActor
struct FeedbackPrecisionBenchmarkTests {

    enum Variant: String, CaseIterable {
        case floor = "no loop"
        case half = "half float"
        case single = "single precision"
        case halfBlurred = "half float, blurred"
        case singleBlurred = "single precision, blurred"
        case halfBloomed = "half float, bloom"
        case singleBloomed = "single precision, bloom"
        case canvasCleared = "canvas cleared each frame"
        case canvasHalf = "canvas kept, half float"
        case canvasSingle = "canvas kept, single precision"

        var precision: LayerPrecision? {
            switch self {
            case .floor, .canvasCleared, .canvasHalf, .canvasSingle: return nil
            case .half, .halfBlurred, .halfBloomed: return .float16
            case .single, .singleBlurred, .singleBloomed: return .float32
            }
        }
        var blurs: Bool { self == .halfBlurred || self == .singleBlurred }
        var blooms: Bool { self == .halfBloomed || self == .singleBloomed }
        var canvas: Bool { self == .canvasCleared || self == .canvasHalf || self == .canvasSingle }
    }

    final class Loops: Sketch {
        var side = 1080
        var layers = 6
        var variant = Variant.floor
        private var last = Variant.floor
        private(set) var draws = 0
        private var half: [Feedback] = []
        private var single: [Feedback] = []

        override var canvasSize: CanvasSize { .square(side) }

        override func setup() {
            half = (0..<layers).map { _ in makeFeedback(precision: .float16) }
            single = (0..<layers).map { _ in makeFeedback(precision: .float32) }
        }

        private func marks(_ t: Double, _ index: Int) {
            noStroke()
            for i in 0..<120 {
                let a = t + Double(i) * 0.37 + Double(index)
                fill(Color(hue: Double(i) / 120, saturation: 0.7, brightness: 0.9, alpha: 0.6))
                drawCircle(Double(side) * (0.5 + 0.42 * cos(a * 0.9)), Double(side) * (0.5 + 0.42 * sin(a * 1.3)), 14)
            }
        }

        override func draw() {
            draws += 1
            let t = Double(draws) * 0.05
            if variant != last {
                switch variant {
                case .canvasHalf: noClear(precision: .float16)
                case .canvasSingle: noClear(precision: .float32)
                default: clearEachFrame()
                }
                last = variant
            }
            if variant.canvas {
                if variant == .canvasCleared { background(.black) }
                noStroke(); fill(Color(white: 0, alpha: 0.02)); drawRect(0, 0, Double(side), Double(side))
                marks(t, 0)
                return
            }
            background(.black)
            guard let precision = variant.precision else { return }
            for (index, loop) in (precision == .float16 ? half : single).enumerated() {
                withFeedback(loop) { previous in
                    tint(Color(white: 1, alpha: 0.98))
                    drawImage(previous, 0, 0)
                    noTint()
                    marks(t, index)
                }
                blendMode(.add)
                tint(Color(white: 1, alpha: 1 / Double(layers)))
                let shown = variant.blurs ? loop.filtered(.gaussianBlur(radius: 8)).image
                    : variant.blooms ? loop.filtered(.bloom()).image : loop.image
                drawImage(shown, 0, 0)
                noTint()
                blendMode(.normal)
            }
        }
    }

    private func environment(_ name: String, default value: Int) -> Int {
        ProcessInfo.processInfo.environment[name].flatMap(Int.init) ?? value
    }

    @Test(.benchmark, .enabled(if: Snapshot.hasMetal))
    func aLoopAtEachPrecision() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let side = environment("OLLIN_BENCH_RES", default: 1080)
        let layers = environment("OLLIN_LOOP_LAYERS", default: 6)
        let frames = environment("OLLIN_LOOP_FRAMES", default: 120)
        let sketch = Loops()
        sketch.side = side; sketch.layers = layers
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: side, height: side), device: device)
        view.drawableSize = CGSize(width: side, height: side)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        sketch.setCanvasSize(width: Double(side), height: Double(side))
        let runner = SketchRunner(sketch: sketch, view: view, device: device)

        func run(_ count: Int) {
            let goal = sketch.draws + count
            while sketch.draws < goal {
                while !runner.canStartFrame { RunLoop.current.run(until: Date().addingTimeInterval(0.0002)) }
                runner.draw(in: view)
            }
        }
        func drain() {
            let deadline = CACurrentMediaTime() + 10
            while !runner.canStartFrame, CACurrentMediaTime() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        var times: [Variant: [Double]] = [:]
        var allocated: [Variant: Int] = [:]
        var before = device.currentAllocatedSize
        for round in 0..<3 {
            for variant in Variant.allCases {
                sketch.variant = variant
                run(20)
                let start = CACurrentMediaTime()
                run(frames)
                times[variant, default: []].append((CACurrentMediaTime() - start) / Double(frames) * 1000)
                if round == 0 {
                    drain()
                    let now = device.currentAllocatedSize
                    allocated[variant] = now - before
                    before = now
                }
            }
        }
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        let floor = median(times[.floor] ?? [0]), cleared = median(times[.canvasCleared] ?? [0])
        print("=== Ollin loop precision benchmark ===")
        print("\(device.name), \(side) x \(side), \(layers) feedback layers, \(frames) frames a round, three rounds")
        for variant in Variant.allCases {
            let all = times[variant] ?? []
            let each = variant.canvas ? median(all) - cleared : (median(all) - floor) / Double(layers)
            print(String(format: "  %@: %.2f ms a frame (rounds %@), %.3f ms %@, %+.1f MB allocated on first use",
                         variant.rawValue, median(all), all.map { String(format: "%.2f", $0) }.joined(separator: " "),
                         each, variant.canvas ? "over the cleared canvas" : "a layer",
                         Double(allocated[variant] ?? 0) / 1_048_576))
        }
        print("  (the memory column is the device's own count after a variant's first round: a pool")
        print("   filled by an earlier variant reads as nothing, and one emptied as a negative)")
        print("=== end ===")
    }
}
