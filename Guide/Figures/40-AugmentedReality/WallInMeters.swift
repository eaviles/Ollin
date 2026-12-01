// figure: frame=3
//
// Guide figure (Chapter 40): a wall the phone found, drawn on in its own
// coordinates. Inside `withPlane(wall)` the wall's middle is the origin, x runs
// along the wall, y climbs it, and z comes out of it, all in meters. The three
// arrows are one meter, one meter, and half a meter long, and the slab is half
// a meter square: two of the wall's real tiles each way. The three panels are
// three frames of one recording, and the drawing code never changes.
//
// The recording is the one that ships with the PhoneWallTiles example: a small
// room drawn on the Mac and written with the writer the phone runs, so the
// figure renders with no phone.
import Ollin
import OllinPhone

final class WallInMeters: Sketch {
    override var canvasSize: CanvasSize { .size(880, 440) }
    static let panelSize = Vector2(540, 720)

    let device = PhoneDevice(playing: try! PhoneRecording(
        path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording"))
    let frames = [0, 40, 60]
    var panels: [RenderTarget] = []

    override func setup() {
        device.start()
        panels = frames.map { _ in
            makeRenderTarget(width: Int(Self.panelSize.x), height: Int(Self.panelSize.y))
        }
    }

    override func draw() {
        background(Color(hex: 0x0D1017))
        guard let recording = device.recording,
              let wall = device.planes.largest(of: .wall) else { return }

        for (panel, frame) in zip(panels, frames) {
            guard let view = try? recording.camera(at: frame) else { continue }
            withTarget(panel) {
                // A panel is a layer of its own size, so it asks for the picture's
                // rectangle and the camera by that size.
                background(.black)
                if let picture = view.picture {
                    drawImage(picture, in: view.pictureRectangle(covering: Self.panelSize))
                }
                camera(view.camera3D(covering: Self.panelSize))
                ambientLight(Color(white: 0.9))
                directionalLight(.white, direction: Vector3(-0.45, -1, -0.55))
                noStroke()
                withPlane(wall) { drawOnTheWall() }
            }
        }

        let panelWidth = 258.0, panelHeight = 344.0, gap = 22.0
        let left = (width - 3 * panelWidth - 2 * gap) / 2
        textFont(OutlineFont.system)
        textSize(17)
        textAlign(.center)
        for (index, panel) in panels.enumerated() {
            let x = left + Double(index) * (panelWidth + gap)
            drawImage(panel.image, in: Rectangle(x: x, y: 26, width: panelWidth, height: panelHeight))
            fill(Color(white: 0.62))
            drawText("frame \(frames[index] + 1) of \(recording.frameCount)",
                     at: Vector2(x + panelWidth / 2, 26 + panelHeight + 30))
        }
    }

    /// Everything here is in the wall's own meters.
    private func drawOnTheWall() {
        let axes: [(end: Vector3, name: String, color: Color)] = [
            (Vector3(1, 0, 0), "x", Color(hex: 0xFF7A59)),
            (Vector3(0, 1, 0), "y", Color(hex: 0x7DE0A6)),
            (Vector3(0, 0, 0.5), "z", Color(hex: 0x8FB3FF)),
        ]
        withoutLights {
            for axis in axes {
                fill(axis.color)
                drawTube([.zero, axis.end], radius: 0.014, sides: 8)
                withState {
                    translate(axis.end)
                    drawSphere(radius: 0.04)
                }
                drawText(axis.name, at: axis.end * 1.16 + Vector3(0, 0.02, 0.02), size: 34,
                         color: axis.color, align: .center, .middle)
            }
            fill(.white)
            drawSphere(radius: 0.035)
        }

        // A slab half a meter square, three quarters of a meter left of the wall's middle.
        withState {
            material(.dielectric(roughness: 0.4))
            fill(Color(hex: 0xF2B63B))
            translate(-0.75, 0.25, 0)
            drawBox(width: 0.5, height: 0.5, depth: 0.05)
        }
    }
}
