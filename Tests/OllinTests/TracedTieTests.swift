@testable import Ollin
import CoreGraphics
import Foundation
import Testing

/// Two faces met at one distance come out one way.
///
/// A ray through the edge where a solid's side meets its top, a ray leaving one
/// piece of a cut solid and entering the next, a ray that reaches two surfaces
/// laid in one place: each meets two triangles at exactly one distance. A
/// traversal left to itself commits whichever it reaches first, and that
/// follows the acceleration structure the driver built for the process, so the
/// same sketch under the same seed drew another picture in the next process:
/// one pixel on a reflected outline, thousands through a glass block cut into
/// touching pieces. The walks share one closest-hit query, and it settles a tie
/// by a fixed order: the back face, then the surface drawn later, which is the
/// one the rasterized view shows where two surfaces share a depth.
///
/// Whether two processes agree is `Scripts/check-determinism.sh`'s to say (its
/// self-test draws the glass block and the doubled boxes twice each). What is
/// held here is the rule itself, which one process can read: which of two
/// solids in one place a mirror shows, and that no walk in the shader sources
/// keeps a traversal of its own.
@Suite(.serialized)
@MainActor
struct TracedTieTests {

    /// Twelve places around a mirror floor, each holding two boxes: the one
    /// drawn first in `first`, the one drawn second in `second`.
    final class Doubled: Sketch {
        var first = Color.red, second = Color.blue
        override var canvasSize: CanvasSize { .square(360) }
        override func draw() {
            background(Color(white: 0.03))
            camera(.orbiting(target: Vector3(0, 1, 0), radius: 9, azimuth: 0.5, elevation: 0.3,
                             fieldOfView: .pi / 3.2, near: 0.5, far: 60))
            environment(.sky(turbidity: 3, sunElevation: 0.5))
            directionalLight(.white, direction: Vector3(-0.5, -0.85, -0.35), intensity: 0.9)
            rayTracedReflections()
            withState {
                fill(Color(white: 0.85)); material(.metal(roughness: 0.02))
                translate(0, -0.09, 0); drawBox(width: 15, height: 0.18, depth: 15)
            }
            for i in 0..<12 {
                let a = Double(i) / 12 * .tau
                for color in [first, second] {
                    withState {
                        fill(color)
                        translate(cos(a) * 3.2, 0.8, sin(a) * 3.2)
                        rotate(a, axis: .unitY)
                        drawBox(width: 0.9, height: 1.4, depth: 0.9)
                    }
                }
            }
        }
    }

    /// How many pixels of the picture are plainly red, and how many plainly blue.
    private func redAndBlue(_ sketch: Sketch) throws -> (red: Int, blue: Int) {
        let image = try OllinApp.image(of: sketch, frame: 1)
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let context = try #require(CGContext(
            data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var red = 0, blue = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            let r = Int(data[i]), g = Int(data[i + 1]), b = Int(data[i + 2])
            if r > 60, r > 2 * b, r > 2 * g { red += 1 }
            if b > 60, b > 2 * r, b > 2 * g { blue += 1 }
        }
        return (red, blue)
    }

    /// Of two solids in one place, the mirror shows the one the eye sees
    /// directly, on every face of all twelve: the one drawn later, since the
    /// rasterized view's depth test passes on equal and the tie goes to the
    /// later surface. So the whole picture holds one of the two colors, the
    /// boxes and their reflections alike. Left to the traversal, each pair's
    /// reflection came out as either, and six runs drew six pictures; under an
    /// order that took the earlier surface, the mirror showed the box the
    /// direct view hides. The colors are swapped for the second reading, so
    /// what is read is the order they were drawn in and never the paint.
    @Test(.enabled(if: Snapshot.hasMetal && Snapshot.hasRaytracing))
    func ofTwoSolidsInOnePlaceAMirrorShowsTheOneTheEyeSees() throws {
        let asDrawn = try redAndBlue(Doubled())
        #expect(asDrawn.blue > 4000, "the blue boxes and their reflections are \(asDrawn.blue) pixels")
        #expect(asDrawn.red == 0, "\(asDrawn.red) pixels show the box drawn first")

        let swapped = Doubled()
        swapped.first = .blue
        swapped.second = .red
        let turned = try redAndBlue(swapped)
        #expect(turned.red > 4000, "the red boxes and their reflections are \(turned.red) pixels")
        #expect(turned.blue == 0, "\(turned.blue) pixels show the box drawn first")
    }

    /// The functions of the shader sources that hold a traversal loop, each with
    /// why it may: the one query, and the two walks whose answer a tie cannot
    /// change. A new walk that loops for itself is the way a tie comes back, so
    /// it fails here until it goes through the query or is listed with its
    /// reason. This reads the sources, so it runs anywhere and draws nothing.
    @Test func everyClosestHitWalkSharesTheOneQuery() throws {
        let allowed = [
            "static inline bool ollin_rt_query(": "the rule",
            "static inline float traceShadowRay(": "asks only whether anything is in the way",
            "static inline float meshRTThicknessOne(": "reads the distance alone, which is what two faces at one distance share",
        ]
        var loops: [String: Int] = [:]
        for name in MetalRenderer.shaderSourceNames {
            let url = try #require(OllinResources.bundle.url(forResource: name, withExtension: "metal"))
            let source = try String(contentsOf: url, encoding: .utf8)
            var function = ""
            for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                // A function's signature starts in the first column; its body is indented.
                if let first = line.first, first != " ", first != "\t", first != "/", first != "#",
                   first != "}", line.contains("(") {
                    function = String(line)
                }
                let text = line.trimmingCharacters(in: .whitespaces)
                guard !text.hasPrefix("//"), text.contains(".next()") else { continue }
                loops[function, default: 0] += 1
                #expect(allowed.keys.contains { function.hasPrefix($0) },
                        "\(name).metal:\(index + 1) walks the structure in a loop of its own (\(function.prefix(70))): trace through ollin_rt_query, which settles a tie, or list it here with why a tie cannot change its answer")
            }
        }
        for signature in allowed.keys {
            #expect(loops.keys.contains { $0.hasPrefix(signature) },
                    "\(signature) holds no traversal loop any more, so its line here allows nothing")
        }
    }
}
