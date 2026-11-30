// figure: frame=3
//
// Guide figure (Chapter 39): a real wall hiding a drawn thing. One frame of a
// recording, twice, with a ring that passes through the wall. Left, the ring is
// drawn over the picture, and all of it shows, the half behind the wall
// included. Right, the wall's own surface is drawn first inside `occluding { }`,
// as depth and no color, and the wall then hides the half that is behind it.
//
// The recording is the one that ships with the PhoneWallTiles example: a small
// room drawn on the Mac and written with the writer the phone runs, so the
// figure renders with no phone.
import Ollin
import OllinPhone

final class BehindTheWall: Sketch {
    override var canvasSize: CanvasSize { .size(880, 470) }
    static let panelSize = Vector2(540, 720)

    let device = PhoneDevice(playing: try! PhoneRecording(
        path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording"))
    let frame = 44
    var panels: [RenderTarget] = []

    override func setup() {
        device.start()
        panels = (0..<2).map { _ in
            makeRenderTarget(width: Int(Self.panelSize.x), height: Int(Self.panelSize.y))
        }
    }

    override func draw() {
        background(Color(hex: 0x0D1017))
        guard let recording = device.recording,
              let wall = device.planes.largest(of: .wall),
              let view = try? recording.camera(at: frame) else { return }

        for (index, panel) in panels.enumerated() {
            withTarget(panel) {
                background(.black)
                if let picture = view.picture {
                    drawImage(picture, in: view.pictureRectangle(covering: Self.panelSize))
                }
                camera(view.camera3D(covering: Self.panelSize))
                ambientLight(Color(white: 0.75))
                directionalLight(.white, direction: Vector3(-0.45, -1, -0.55))
                noStroke()

                if index == 1 {
                    occluding { drawMesh(wall.mesh) }
                }

                withPlane(wall) {
                    // A ring standing square to the wall, half of it behind.
                    material(.dielectric(roughness: 0.35))
                    fill(Color(hex: 0xF25C3B))
                    let ring = (0..<64).map { step -> Vector3 in
                        let a = Double(step) / 64 * .tau
                        return Vector3(-0.55, 0.45 + 0.5 * cos(a), 0.5 * sin(a))
                    }
                    drawTube(ring, radius: 0.055, sides: 14, closed: true)
                }
            }
        }

        let captions = ["drawn over the picture", "after occluding { } with the wall"]
        let notes = ["all of the ring shows", "the wall hides the half behind it"]
        let panelWidth = 285.0, panelHeight = 380.0, gap = 60.0
        let left = (width - 2 * panelWidth - gap) / 2
        textFont(OutlineFont.system)
        textAlign(.center)
        for (index, panel) in panels.enumerated() {
            let x = left + Double(index) * (panelWidth + gap)
            drawImage(panel.image, in: Rectangle(x: x, y: 18, width: panelWidth, height: panelHeight))
            fill(Color(white: 0.78))
            textSize(17)
            drawText(captions[index], at: Vector2(x + panelWidth / 2, 18 + panelHeight + 28))
            fill(Color(white: 0.5))
            textSize(15)
            drawText(notes[index], at: Vector2(x + panelWidth / 2, 18 + panelHeight + 50))
        }
    }
}
