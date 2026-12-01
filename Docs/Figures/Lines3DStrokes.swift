// figure: frame=0
//
// Figure for Docs/3D/Lines.md: a dash, a taper, and a brush on lines through
// the camera. A sphere with a ring round it dashed in world units, whose dashes
// shorten where the ring recedes and are hidden where it passes behind the
// sphere; a spiral on the left tapering to nothing by a width profile; a string
// of beads on the right, a brush under a weight in world units, the far beads
// smaller and behind the near ones; and two dashed lines running back across
// the floor, the left one dashed in canvas points, every dash the same length
// on the picture, the right one in world units, each dash shorter as it recedes.
import Ollin

final class Lines3DStrokes: Sketch {
    override var canvasSize: CanvasSize { .size(880, 400) }

    override func draw() {
        background(Color(hex: 0x0B0C12))
        camera(.perspective(eye: Vector3(0.6, 2.2, 5.4), target: Vector3(0, 0.75, 0), fieldOfView: .pi / 5.2))
        directionalLight(.white, direction: Vector3(-0.4, -0.7, -0.6), intensity: 1.1)
        ambientLight(Color(white: 0.3))

        stroke(Color(hex: 0x323A4C))
        strokeWeight(1)
        drawGrid(size: 14, divisions: 14)

        fill(Color(hex: 0x2C4C80))
        specular(0.35); specularSharpness(40)
        withState { translate(0, 0.9, 0); drawSphere(radius: 0.75, segments: 64, rings: 32) }

        // A tilted ring round the sphere, dashed along its own length in space.
        var ring: [Vector3] = []
        for k in 0 ..< 240 {
            let t = Double(k) / 240 * .tau
            ring.append(Vector3(1.32 * cos(t), 0.9 + 0.98 * sin(t), 0.88 * sin(t)))
        }
        stroke(.white)
        strokeWeight(3)
        strokeDash([0.24, 0.16], in: .world)
        drawPolyline(ring, closed: true)
        noStrokeDash()

        // A spiral rising on the left, its width running down to nothing.
        var spiral: [Vector3] = [], hues: [Color] = []
        for k in 0 ... 300 {
            let t = Double(k) / 300
            let angle = t * 5 * .tau
            let r = 0.55 * (1 - 0.55 * t)
            spiral.append(Vector3(-2.7 + r * cos(angle), 0.05 + 1.9 * t, 0.3 + r * sin(angle)))
            hues.append(Color(hue: 0.08 + 0.1 * t, saturation: 0.75, brightness: 1))
        }
        strokeWeight(11)
        strokeJoin(.round)
        strokeCap(.round)
        strokeProfile { 1 - $0 }
        drawPolyline(spiral, colors: hues)
        noStrokeProfile()

        // A string of beads on the right: a round brush, each bead a fraction
        // of its own size from the last, under a weight in world units.
        var string: [Vector3] = []
        for k in 0 ... 120 {
            let t = Double(k) / 120
            string.append(Vector3(2.15 + 1.5 * t - 0.5 * sin(t * .pi), 0.35 + 2.3 * t, 1.5 - 5.5 * t))
        }
        stroke(Color(hex: 0x63D2A1))
        strokeWeight(0.17, in: .world)
        strokeBrush(Brush(.circle, spacing: 1.6))
        drawPolyline(string)
        noStrokeBrush()

        // Two lines back across the floor: dashed on the picture, and in space.
        stroke(Color(hex: 0xF2B544))
        strokeCap(.butt)
        strokeWeight(4)
        strokeDash([16, 10])
        drawLine(Vector3(-1.5, 0.01, 2.6), Vector3(-1.2, 0.01, -6))
        strokeDash([0.5, 0.32], in: .world)
        drawLine(Vector3(1.2, 0.01, 2.6), Vector3(0.95, 0.01, -6))
    }
}
