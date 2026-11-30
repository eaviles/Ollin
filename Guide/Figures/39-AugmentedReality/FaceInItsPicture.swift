// figure: frame=0
//
// Guide figure (Chapter 39): four frames of one Face recording, each with the
// same paint and the same glasses drawn on the head it shows. The paint is one
// flat drawing laid by the face mesh's own texture coordinates, so it stays on
// its skin as the head turns and the mouth opens. The glasses are placed from
// the eyes, and the head, drawn as depth alone, hides the arm that passes
// behind it.
//
// The recording is the one that ships with the PhoneFacePaint example: a
// mannequin's head in a small room, drawn on the Mac and written with the
// writer the phone runs, so the figure renders with no phone. Each panel reads
// its frame by number.
import Ollin
import OllinPhone

final class FaceInItsPicture: Sketch {
    override var canvasSize: CanvasSize { .size(880, 280) }

    let recording = try! PhoneRecording(path: "Examples/3D/Phone/PhoneFacePaint/Face.ollinrecording")
    let frames = [6, 30, 90, 100]
    /// Each panel is a square window onto the picture, enlarged and centered
    /// on the head.
    static let panelSize = Vector2(560, 560)
    static let zoom = 1.75
    var panels: [RenderTarget] = []
    var paint: RenderTarget!

    static let inks = [Color(hex: 0xF25C3B), Color(hex: 0xF2B63B), Color(hex: 0x3BC6C2), Color(hex: 0xF4EFE6)]

    override func setup() {
        panels = frames.map { _ in makeRenderTarget(width: Int(Self.panelSize.x), height: Int(Self.panelSize.y)) }
        paint = makeRenderTarget(width: 1024, height: 1024)
    }

    override func draw() {
        background(Color(hex: 0x0D1017))
        drawPaint()

        for (panel, frame) in zip(panels, frames) {
            guard let view = try? recording.camera(at: frame),
                  let face = try? recording.faces(at: frame).first else { continue }
            withTarget(panel) {
                // `drawPhonePicture` and `camera(_:)` cover the canvas. A panel
                // shows a part of the picture enlarged, so it places the
                // picture by hand and moves the lens the same way: every
                // length in the lens times the zoom, less where the window starts.
                background(.black)
                let size = view.pictureSize, lens = view.intrinsics, zoom = Self.zoom
                let head = view.canvasPoint(of: face.headPosition + Vector3(0, 0.012, 0), covering: size)
                    ?? size / 2
                let corner = head * zoom - Self.panelSize / 2
                if let picture = view.picture {
                    drawImage(picture, in: Rectangle(x: -corner.x, y: -corner.y,
                                                     width: size.x * zoom, height: size.y * zoom))
                }
                camera(Camera3D(eye: view.position, target: view.position + view.forward, up: view.up,
                                near: 0.01, far: 100,
                                projection: .intrinsic(CameraIntrinsics(
                                    fx: lens.fx * zoom, fy: lens.fy * zoom,
                                    cx: lens.cx * zoom - corner.x, cy: lens.cy * zoom - corner.y,
                                    width: Int(Self.panelSize.x), height: Int(Self.panelSize.y)))))
                withFace(face) {
                    occluding { drawMesh(face.occluder()) }
                    noStroke()
                    fill(.white)
                    painted(with: paint.image) { drawMesh(face.mesh()) }
                    drawGlasses(on: face)
                }
            }
        }

        let panelWidth = 198.0, panelHeight = 198.0, gap = 18.0
        let left = (width - 4 * panelWidth - 3 * gap) / 2
        textFont(OutlineFont.system)
        textSize(16)
        textAlign(.center)
        for (index, panel) in panels.enumerated() {
            let x = left + Double(index) * (panelWidth + gap)
            drawImage(panel.image, in: Rectangle(x: x, y: 22, width: panelWidth, height: panelHeight))
            fill(Color(white: 0.62))
            drawText("frame \(frames[index] + 1) of \(recording.frameCount)",
                     at: Vector2(x + panelWidth / 2, 22 + panelHeight + 28))
        }
    }

    /// The paint, in the face's own map: across it is across the face, down it
    /// is from the forehead to the chin.
    private func drawPaint() {
        let side = Double(paint.width)
        withTarget(paint) {
            background(Color(white: 0, alpha: 0))
            strokeCap(.round)
            for cheek in [-1.0, 1.0] {
                for stripe in 0..<3 {
                    let down = 0.56 + Double(stripe) * 0.045
                    let across = 0.5 + cheek * (0.2 + Double(stripe) * 0.012)
                    stroke(Self.inks[stripe])
                    strokeWeight(0.017 * side)
                    drawLine(Vector2(across - cheek * 0.07, down) * side,
                             Vector2(across + cheek * 0.07, down + 0.012) * side)
                }
            }
            stroke(Self.inks[3])
            strokeWeight(0.012 * side)
            drawLine(Vector2(0.5, 0.36) * side, Vector2(0.5, 0.5) * side)
            noStroke()
            for dot in 0..<7 {
                let across = 0.5 + (Double(dot) - 3) * 0.062
                fill(Self.inks[dot % 2 == 0 ? 1 : 2])
                drawEllipse(across * side, (0.13 + 0.012 * abs(Double(dot) - 3)) * side, 0.026 * side, 0.021 * side)
            }
        }
    }

    /// Round glasses placed from the two eyes: each ring reaches out to a hinge
    /// beside the temple, and an arm runs straight back from it.
    private func drawGlasses(on face: PhoneFace) {
        let left = face.eyePosition(.left), right = face.eyePosition(.right)
        guard left.distance(to: right) > 0.02 else { return }
        let rim = 0.024
        let wide = face.meshPoints.map { abs($0.x) }.max() ?? 0.07
        ambientLight(Color(white: 0.55))
        directionalLight(.white, direction: Vector3(-0.45, -1, -0.55))
        material(.metal(roughness: 0.35))
        fill(Color(hex: 0x1F2630))
        var centers: [Vector3] = []
        for eye in [left, right] {
            let center = eye + Vector3(0, 0, 0.032)
            centers.append(center)
            withState {
                translate(center)
                rotateX(.pi / 2)
                drawTorus(radius: rim, tube: 0.0018, segments: 48, sides: 12)
            }
        }
        let across = (centers[0] - centers[1]).normalized
        drawCapsule(from: centers[1] + across * rim, to: centers[0] - across * rim, radius: 0.0016)
        for (center, side) in [(centers[0], 1.0), (centers[1], -1.0)] {
            let hinge = Vector3(side * (wide + 0.01), center.y, center.z - 0.004)
            drawCapsule(from: center + across * (side * rim), to: hinge, radius: 0.0016)
            drawCapsule(from: hinge, to: hinge + Vector3(0, -0.004, -0.12), radius: 0.0016)
        }
        noLights()
    }
}
