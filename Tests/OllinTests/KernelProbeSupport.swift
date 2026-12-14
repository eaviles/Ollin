import Foundation
import Testing
import simd
@testable import Ollin

/// One kernel over `count` indices, its answers in two buffers of four floats:
/// what a test of the shader library reads, so that nothing depends on an
/// 8-bit picture.
@MainActor
final class KernelProbe: Sketch {
    /// What the kernel wrote for every index.
    struct Readings {
        var a: [SIMD4<Float>]
        var b: [SIMD4<Float>]
    }

    let a: ComputeBuffer<SIMD4<Float>>
    let b: ComputeBuffer<SIMD4<Float>>
    private let kernel: ComputeKernel
    override var canvasSize: CanvasSize { .square(16) }

    /// Runs `body` once for every `id` under `count`, with `helpers` declared
    /// ahead of the kernel, and reads back what it wrote to `a[id]` and `b[id]`.
    static func run(count: Int, helpers: String = "", _ body: String) throws -> Readings {
        let sketch = KernelProbe(count: count, helpers: helpers, body: body)
        _ = try OllinApp.image(of: sketch, frame: 0)
        return Readings(a: try #require(sketch.a.snapshot()), b: try #require(sketch.b.snapshot()))
    }

    init(count: Int, helpers: String, body: String) {
        a = ComputeBuffer<SIMD4<Float>>(count: count)
        b = ComputeBuffer<SIMD4<Float>>(count: count)
        kernel = ComputeKernel(entry: "kernel_probe", """
            \(helpers)
            kernel void kernel_probe(device float4 *a [[buffer(0)]],
                                     device float4 *b [[buffer(1)]],
                                     constant OllinComputeUniforms &u [[buffer(10)]],
                                     uint id [[thread_position_in_grid]]) {
                if (id >= u.particleCount) { return; }
                \(body)
            }
        """)
        super.init()
    }

    required init() { fatalError("made with a count") }

    override func draw() {
        background(.black)
        compute(kernel, reading: a, writing: b)
    }
}
