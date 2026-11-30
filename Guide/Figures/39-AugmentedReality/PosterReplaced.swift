// figure: frame=3
//
// Guide figure (Chapter 39): a flat drawing laid on a real wall. The poster in
// the recording is covered by a layer the sketch draws in 2D, laid on the
// poster's four corners with `drawImage(_:topLeft:topRight:bottomRight:bottomLeft:)`.
// The corners are four points of the room, so the layer stays on them in every
// frame, however the wall is turned to the camera.
//
// The recording is the one that ships with the PhoneWallTiles example: a small
// room drawn on the Mac and written with the writer the phone runs, so the
// figure renders with no phone.
import Ollin
import OllinPhone

final class PosterReplaced: Sketch {
    override var canvasSize: CanvasSize { .size(880, 440) }
    static let panelSize = Vector2(540, 720)

    let recording = try! PhoneRecording(path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording")
    let frames = [0, 40, 60]
    var panels: [RenderTarget] = []
    var sheet: RenderTarget!

    /// The poster's corners in the room, in meters, a centimeter proud of the
    /// wall: top left, top right, bottom right, bottom left.
    static let corners = [
        Vector3(0.2, 2.225, -1.54), Vector3(0.9, 2.225, -1.54),
        Vector3(0.9, 1.275, -1.54), Vector3(0.2, 1.275, -1.54),
    ]

    override func setup() {
        panels = frames.map { _ in
            makeRenderTarget(width: Int(Self.panelSize.x), height: Int(Self.panelSize.y))
        }
        sheet = makeRenderTarget(width: 700, height: 950)
    }

    override func draw() {
        background(Color(hex: 0x0D1017))

        // The new poster: ordinary 2D drawing, into a layer.
        withTarget(sheet) {
            background(Color(hex: 0x14161B))
            noFill()
            strokeWeight(16)
            for ring in 0..<7 {
                stroke(Color.mix(Color(hex: 0xF2B63B), Color(hex: 0xF25C3B), Double(ring) / 6))
                drawCircle(350, 430, 40 + Double(ring) * 42)
            }
            noStroke()
            fill(Color(hex: 0xECE7DC))
            drawRect(60, 800, 580, 22)
            drawRect(60, 846, 360, 22)
        }

        for (panel, frame) in zip(panels, frames) {
            guard let view = try? recording.camera(at: frame) else { continue }
            withTarget(panel) {
                background(.black)
                if let picture = view.picture {
                    drawImage(picture, in: view.pictureRectangle(covering: Self.panelSize))
                }
                camera(view.camera3D(covering: Self.panelSize))
                let c = Self.corners
                drawImage(sheet.image, topLeft: c[0], topRight: c[1], bottomRight: c[2], bottomLeft: c[3])
            }
        }

        let panelWidth = 258.0, panelHeight = 344.0, gap = 22.0
        let left = (width - 3 * panelWidth - 2 * gap) / 2
        textFont(OutlineFont.system)
        textSize(17)
        textAlign(.center)
        noStroke()
        for (index, panel) in panels.enumerated() {
            let x = left + Double(index) * (panelWidth + gap)
            drawImage(panel.image, in: Rectangle(x: x, y: 26, width: panelWidth, height: panelHeight))
            fill(Color(white: 0.62))
            drawText("frame \(frames[index] + 1) of \(recording.frameCount)",
                     at: Vector2(x + panelWidth / 2, 26 + panelHeight + 30))
        }
    }
}
