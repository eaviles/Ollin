// figure: frame=3
//
// Guide figure (Chapter 39): what a recording of the phone's stream holds. Left,
// three of its 180 frames, the camera's own picture. Right, the room from
// above, drawn from nothing but the recording: the wall and the table top the
// phone found, and where the camera stood on every frame, with the three frames
// marked and a short line for the way each one looked. The pictures are the
// film, and the path is what makes the film a place a sketch can draw in.
//
// The recording is the one that ships with the PhoneWallTiles example: a small
// room drawn on the Mac and written with the writer the phone runs, so the
// figure renders with no phone. Reading where the camera stood decodes no
// picture, so the whole path costs nothing.
import Ollin
import OllinPhone

final class RecordingAsPath: Sketch {
    override var canvasSize: CanvasSize { .size(880, 440) }

    let device = PhoneDevice(playing: try! PhoneRecording(
        path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording"))
    let frames = [0, 45, 135]

    static let accent = Color(hex: 0xFFB05C)
    static let ink = Color(white: 0.78)
    static let quiet = Color(white: 0.5)

    override func setup() { device.start() }

    override func draw() {
        background(Color(hex: 0x0D1017))
        guard let recording = device.recording else { return }
        textFont(OutlineFont.system)

        // The film: three frames, numbered.
        let thumb = Vector2(150, 200), gap = 14.0, left = 32.0, top = 92.0
        for (index, frame) in frames.enumerated() {
            guard let picture = try? recording.picture(at: frame) else { continue }
            let x = left + Double(index) * (thumb.x + gap)
            drawImage(picture, in: Rectangle(x: x, y: top, width: thumb.x, height: thumb.y))
            badge(index + 1, at: Vector2(x + 18, top + 18))
            noStroke()
            fill(Self.quiet)
            textSize(15)
            textAlign(.center)
            drawText("frame \(frame + 1)", at: Vector2(x + thumb.x / 2, top + thumb.y + 24))
        }
        fill(Self.ink)
        textSize(17)
        textAlign(.center)
        drawText("the camera's picture", at: Vector2(left + (3 * thumb.x + 2 * gap) / 2, top - 22))

        // The room from above: x to the right, the wall at the top.
        let scale = 76.0                                  // pixels to the meter
        let origin = Vector2(690, 232)                    // where the room's (0, 0, 0) falls
        func plan(_ p: Vector3) -> Vector2 { origin + Vector2(p.x, p.z) * scale }

        fill(Self.ink)
        textSize(17)
        drawText("where the camera stood", at: Vector2(origin.x, top - 22))

        // The surfaces the phone found, seen edge on and from above.
        if let wall = device.planes.largest(of: .wall) {
            let along = wall.plane.right * 2.15
            stroke(Self.ink)
            strokeWeight(5)
            drawLine(plan(wall.center - along), plan(wall.center + along))
            noStroke()
            fill(Self.quiet)
            textSize(15)
            textAlign(.center)
            drawText("the wall", at: plan(wall.center) + Vector2(0, -12))
        }
        if let table = device.planes.largest(of: .table) {
            noFill()
            stroke(Self.quiet)
            strokeWeight(1.5)
            drawPolygon(table.outline.map(plan))
            noStroke()
            fill(Self.quiet)
            textSize(14)
            textAlign(.center)
            drawText("a table top", at: plan(table.center) + Vector2(0, 46))
        }

        // Every frame's place, read without decoding a picture.
        var path: [Vector2] = []
        for frame in 0..<recording.frameCount {
            if let view = try? recording.camera(at: frame) { path.append(plan(view.position)) }
        }
        noFill()
        stroke(Self.accent.withAlpha(0.8))
        strokeWeight(2)
        drawPolyline(path)

        for (index, frame) in frames.enumerated() {
            guard let view = try? recording.camera(at: frame) else { continue }
            let at = plan(view.position)
            let looking = Vector2(view.forward.x, view.forward.z).normalized
            stroke(Self.accent)
            strokeWeight(2)
            drawLine(at, at + looking * 0.62 * scale)
            badge(index + 1, at: at)
        }

        // A meter, for scale.
        let bar = Vector2(origin.x + 1.15 * scale, origin.y + 1.42 * scale)
        stroke(Self.quiet)
        strokeWeight(2)
        drawLine(bar, bar + Vector2(scale, 0))
        drawLine(bar + Vector2(0, -4), bar + Vector2(0, 4))
        drawLine(bar + Vector2(scale, -4), bar + Vector2(scale, 4))
        noStroke()
        fill(Self.quiet)
        textSize(14)
        textAlign(.center)
        drawText("1 m", at: bar + Vector2(scale / 2, -8))

        fill(Self.quiet)
        textSize(15)
        drawText("180 frames in six seconds, each with its place and its lens",
                 at: Vector2(width / 2, 404))
    }

    /// A numbered disc, the same on a picture and on the plan.
    private func badge(_ number: Int, at center: Vector2) {
        noStroke()
        fill(Self.accent)
        drawCircle(center: center, radius: 11)
        fill(Color(hex: 0x0D1017))
        textSize(15)
        textAlign(.center)
        drawText("\(number)", at: center + Vector2(0, 5.5))
    }
}
