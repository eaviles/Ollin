@testable import Ollin
import Foundation
import Testing

/// Where a picture lands for each way of naming its place: by the numbers of
/// its top-left corner, by a corner held as a value, by its center, and by a
/// box. Each `Vector2` form covers the same canvas its scalar or `Rectangle`
/// twin does.
@Suite
@MainActor
struct ImageAnchorTests {

    /// The box the one picture drawn covers, read off its quad. No quad, or
    /// more than one, is no box, and equals nothing.
    private func box(_ draw: (Sketch) -> Void) -> Rectangle? {
        let sketch = Sketch()
        sketch.drawer.beginFrame()
        draw(sketch)
        let quad = sketch.drawer.imageVertices
        guard quad.count == 6 else {
            Issue.record("the draw made \(quad.count) vertices, not one quad of six")
            return nil
        }
        let xs = quad.map { Double($0.position.x) }, ys = quad.map { Double($0.position.y) }
        guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return nil }
        return Rectangle(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    private let picture = Image(width: 40, height: 20, color: .white)

    @Test func aCenterPutsThePicturesMiddleThere() {
        let native = box { $0.drawImage(picture, center: Vector2(300, 200)) }
        #expect(native == Rectangle(x: 280, y: 190, width: 40, height: 20))
        let sized = box { $0.drawImage(picture, center: Vector2(300, 200), width: 100, height: 60) }
        #expect(sized == Rectangle(x: 250, y: 170, width: 100, height: 60))
    }

    @Test func eachValueFormCoversWhatItsTwinCovers() throws {
        let scalar = try #require(box { $0.drawImage(picture, 30, 50, 120, 80) })
        #expect(scalar == Rectangle(x: 30, y: 50, width: 120, height: 80))
        #expect(box { $0.drawImage(picture, corner: Vector2(30, 50), width: 120, height: 80) } == scalar)
        #expect(box { $0.drawImage(picture, in: Rectangle(x: 30, y: 50, width: 120, height: 80)) } == scalar)
        #expect(box { $0.drawImage(picture, center: Vector2(90, 90), width: 120, height: 80) } == scalar)
        let native = try #require(box { $0.drawImage(picture, 30, 50) })
        #expect(native == Rectangle(x: 30, y: 50, width: 40, height: 20))
        #expect(box { $0.drawImage(picture, corner: Vector2(30, 50)) } == native)
        #expect(box { $0.drawImage(picture, center: Vector2(50, 60)) } == native)
    }

    /// A centered picture turns about its own middle once the origin is moved
    /// to where it goes: each corner lands where the turn puts it.
    @Test func aCenteredPictureTurnsAboutItsMiddle() throws {
        let sketch = Sketch()
        sketch.drawer.beginFrame()
        sketch.translate(400, 300)
        sketch.rotate(0.7)
        sketch.drawImage(picture, center: .zero)
        let quad = sketch.drawer.imageVertices
        try #require(quad.count == 6)
        let turned = [(-20.0, -10.0), (20, -10), (20, 10), (-20, 10)].map { corner in
            (400 + corner.0 * cos(0.7) - corner.1 * sin(0.7), 300 + corner.0 * sin(0.7) + corner.1 * cos(0.7))
        }
        for corner in turned {
            #expect(quad.contains { abs(Double($0.position.x) - corner.0) < 1e-3 && abs(Double($0.position.y) - corner.1) < 1e-3 },
                    "no vertex at \(corner)")
        }
        for vertex in quad {
            #expect(turned.contains { abs(Double(vertex.position.x) - $0.0) < 1e-3 && abs(Double(vertex.position.y) - $0.1) < 1e-3 })
        }
    }
}
