// figure: frame=0
//
// Guide figure (Chapter 40): three frames of one recording, each with the same
// three pins drawn into it through the camera that took the frame. The pins are
// places in the room, in meters, and nothing about them changes from panel to
// panel. Only the camera does, and each pin stays on its thing.
//
// The recording is the one that ships with the PhoneWallTiles example: a small
// room drawn on the Mac and written with the writer the phone runs, so the
// figure renders with no phone. Each panel reads its frame by number, which
// decodes that frame's picture and nothing else.
import Ollin
import OllinPhone

final class PinsHold: Sketch {
    override var canvasSize: CanvasSize { .size(880, 440) }

    let recording = try! PhoneRecording(path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording")
    let frames = [0, 40, 60]
    static let panelSize = Vector2(540, 720)
    var panels: [RenderTarget] = []

    /// Three places in the bundled room: the top of the column, the top of the
    /// post, and the poster's top left corner.
    static let pins: [(point: Vector3, color: Color)] = [
        (Vector3(1.1, 1.0, -0.9), Color(hex: 0xFFD166)),
        (Vector3(-0.9, 1.2, -1.2), Color(hex: 0xFF7A59)),
        (Vector3(0.2, 2.225, -1.54), Color(hex: 0x7DE0A6)),
    ]

    override func setup() {
        panels = frames.map { _ in makeRenderTarget(width: Int(Self.panelSize.x), height: Int(Self.panelSize.y)) }
    }

    override func draw() {
        background(Color(hex: 0x0D1017))

        for (panel, frame) in zip(panels, frames) {
            guard let view = try? recording.camera(at: frame) else { continue }
            withTarget(panel) {
                // `drawPhonePicture` and `camera(_:)` cover the canvas. A panel is a
                // layer of its own size, so it asks for the same two things by size.
                background(.black)
                if let picture = view.picture {
                    drawImage(picture, in: view.pictureRectangle(covering: Self.panelSize))
                }
                camera(view.camera3D(covering: Self.panelSize))
                ambientLight(Color(white: 0.9))
                directionalLight(.white, direction: Vector3(-0.45, -1, -0.55))
                noStroke()
                for pin in Self.pins { draw(pin.point, pin.color) }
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

    /// A pin: a ball over its spot, on a short post, with a ring on the spot.
    private func draw(_ point: Vector3, _ color: Color) {
        let top = point + Vector3(0, 0.3, 0)
        withoutLights {
            fill(color)
            drawTube([point, top], radius: 0.008, sides: 6)
            withState {
                translate(point)
                drawSphere(radius: 0.03)
            }
        }
        withState {
            material(.dielectric(roughness: 0.35))
            fill(color)
            translate(top)
            drawSphere(radius: 0.085)
        }
    }
}
