// figure: frame=0 probe
//
// Figure for Docs/3D/3D.md: which way round a picture sits on each solid. One
// lettered picture of colored stripes is worn by twelve of them, seen from a
// little above and to the right, so that a turned or a mirrored one would show.
import Ollin

final class PictureOnSolids: Sketch {
    override var canvasSize: CanvasSize { .size(1000, 790) }

    var picture: RenderTarget!
    var solids: [(name: String, mesh: Mesh)] = []

    override func setup() {
        picture = makeRenderTarget(width: 512, height: 512)
        let goblet = [Vector2(0, -0.72), Vector2(0.45, -0.72), Vector2(0.1, -0.5), Vector2(0.1, 0),
                      Vector2(0.52, 0.3), Vector2(0.46, 0.72)]
        let bend = Curve3D(curveThrough: [Vector3(-0.75, -0.35, -0.2), Vector3(-0.2, 0.3, 0),
                                          Vector3(0.3, -0.2, 0.1), Vector3(0.6, 0.15, 0.6)]).points
        solids = [
            ("box", .box(size: 1.05)),
            ("pyramid", .pyramid(width: 1.2, depth: 1.2, height: 1.2)),
            ("cylinder", .cylinder(radius: 0.55, height: 1.2)),
            ("cone", .cone(radius: 0.65, height: 1.3)),
            ("capsule", .capsule(radius: 0.4, height: 0.65)),
            ("lathe", .lathe(goblet)),
            ("torus", .torus(radius: 0.52, tube: 0.24)),
            ("dodecahedron", .dodecahedron(radius: 0.78)),
            ("helix", .helix(radius: 0.5, tube: 0.17, turns: 2, height: 0.95, segments: 140, sides: 24)),
            ("tube", .tube(along: bend, radius: 0.24, sides: 32)),
            ("extrusion", .extrude(Profile.star(points: 5, outerRadius: 0.8, innerRadius: 0.4), depth: 0.35)),
            ("text", .text("Ollin", size: 0.8, depth: 0.22)),
        ]
    }

    private func drawPicture() {
        withTarget(picture) {
            background(.white)
            noStroke()
            for k in 0..<8 {
                fill(Color(hue: Double(k) / 8, saturation: 0.45, brightness: 0.97))
                drawRect(Double(k) * 64, 0, 64, 512)
            }
            fill(Color(hex: 0x1B2230))
            textAlign(.center, .middle)
            textSize(130)
            drawText("TOP", 256, 100)
            drawText("L", 52, 262)
            drawText("R", 460, 262)
            drawText("abc", 256, 410)
            noFill()
            stroke(Color(hex: 0x1B2230))
            strokeWeight(8)
            drawRect(4, 4, 504, 504)
        }
    }

    override func draw() {
        drawPicture()
        background(Color(hex: 0x0B0C12))

        let unit = 125.0                              // pixels to one world unit
        let across = 4, cell = Vector2(240, 250)
        ortho(eye: Vector3(0, 0, 10), target: .zero, up: .unitY, height: height / unit)
        directionalLight(.white, direction: Vector3(-0.35, -0.5, -1), intensity: 0.55)
        ambientLight(Color(white: 0.68))

        for (k, solid) in solids.enumerated() {
            let x = 140 + Double(k % across) * cell.x, y = 118 + Double(k / across) * cell.y
            withState {
                translate((x - width / 2) / unit, -(y - height / 2) / unit, 0)
                rotateX(0.42)
                rotateY(-0.42)
                fill(.white)
                drawMesh(solid.mesh.textured(picture.image))
            }
            textAlign(.center, .middle)
            textSize(19)
            fill(Color(white: 0.8))
            drawText(solid.name, x, y + 122)
        }
    }
}
