// figure: frame=3
//
// Guide figure (Chapter 39): the picture as paint, and the one rule about where
// a mesh takes its pixels. One frame of a recording, three times. Left, a slab
// painted where it lies in the wall: it shows the pixels the picture already
// has there, so nothing changes, and only the outline says where it is. Middle,
// the same slab moved out of the wall inside the `painted` block: it carries
// its pixels along. Right, the slab moved out before the block opens: it takes
// the pixels of the place it now stands in, and disappears into the picture.
//
// The recording is the one that ships with the PhoneWallTiles example: a small
// room drawn on the Mac and written with the writer the phone runs, so the
// figure renders with no phone.
import Ollin
import OllinPhone

final class LiftedTile: Sketch {
    override var canvasSize: CanvasSize { .size(880, 440) }
    static let panelSize = Vector2(540, 720)

    let device = PhoneDevice(playing: try! PhoneRecording(
        path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording"))
    let frame = 44
    var panels: [RenderTarget] = []

    /// The slab: half a meter square, over the poster's top left corner.
    let place = Vector2(0.25, 0.5)
    let side = 0.5
    let lift = 0.45

    override func setup() {
        device.start()
        panels = (0..<3).map { _ in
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
                noStroke()
                withPlane(wall) {
                    translate(place.x, place.y, 0)
                    switch index {
                    case 0:
                        painted(with: view) { drawSlab() }
                        drawOutline(at: 0, bright: true)
                    case 1:
                        painted(with: view) {
                            translate(0, 0, lift)
                            drawSlab()
                        }
                        drawOutline(at: 0, bright: false)
                        drawOutline(at: lift, bright: true)
                    default:
                        withState {
                            translate(0, 0, lift)
                            painted(with: view) { drawSlab() }
                        }
                        drawOutline(at: 0, bright: false)
                        drawOutline(at: lift, bright: true)
                    }
                }
            }
        }

        let captions = [
            "painted where it lies",
            "moved inside the block",
            "moved before the block",
        ]
        let notes = [
            "nothing changes",
            "it carries its pixels",
            "it takes the pixels there",
        ]
        let panelWidth = 258.0, panelHeight = 344.0, gap = 22.0
        let left = (width - 3 * panelWidth - 2 * gap) / 2
        textFont(OutlineFont.system)
        textAlign(.center)
        for (index, panel) in panels.enumerated() {
            let x = left + Double(index) * (panelWidth + gap)
            drawImage(panel.image, in: Rectangle(x: x, y: 20, width: panelWidth, height: panelHeight))
            fill(Color(white: 0.78))
            textSize(17)
            drawText(captions[index], at: Vector2(x + panelWidth / 2, 20 + panelHeight + 28))
            fill(Color(white: 0.5))
            textSize(15)
            drawText(notes[index], at: Vector2(x + panelWidth / 2, 20 + panelHeight + 50))
        }
    }

    private func drawSlab() {
        fill(.white)
        drawBox(width: side, height: side, depth: 0.02)
    }

    /// The slab's outline at a distance out of the wall, and the four lines
    /// back to the wall when it has left it.
    private func drawOutline(at out: Double, bright: Bool) {
        let h = side / 2
        let corners = [Vector3(-h, -h, out), Vector3(h, -h, out), Vector3(h, h, out), Vector3(-h, h, out)]
        withoutLights {
            fill(Color(hex: 0xFFD166).withAlpha(bright ? 1 : 0.45))
            drawTube(corners, radius: bright ? 0.008 : 0.005, sides: 6, closed: true)
            if out > 0 {
                fill(Color(hex: 0xFFD166).withAlpha(0.45))
                for corner in corners {
                    drawTube([Vector3(corner.x, corner.y, 0), corner], radius: 0.004, sides: 5)
                }
            }
        }
    }
}
