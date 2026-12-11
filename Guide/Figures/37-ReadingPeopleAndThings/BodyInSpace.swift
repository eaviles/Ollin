// figure: frame=0 themed unstable
//
// Unstable: what is drawn comes from live Vision requests, and the system's
// own models answer with slightly different values from run to run (the same
// cause as the other figures that read a picture through a tracker).
//
// Guide diagram (Chapter 37): a body in space. One frame of the film that
// ships with Ollin with the 17 joints the 3D body tracker placed, drawn three
// ways: over the frame, as filmed; from the side, plotting how far forward
// each joint is against its height; and from above. The second and third are
// views no camera stood at. The grid lines are half a meter apart.
import Ollin
import OllinDiagram
import OllinSamplePhotos
import OllinVideo
import OllinVision

final class BodyInSpace: Sketch {
    override var canvasSize: CanvasSize { .size(880, 550) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var frame: Image?
    var body: DetectedBody3D?

    override func setup() {
        guard frame == nil else { return }          // the dark pass reads the same pose
        let clip = try! VideoPlayer(url: SampleClip.dance.url)
        clip.isMuted = true
        clip.seek(to: 5.0)
        guard let still = clip.snapshot() else { return }
        frame = still
        body = try? waitFor(still) { try await BodyTracker3D.detect(in: $0) }
    }

    override func draw() {
        background(theme.paper)
        let panels = (0 ..< 3).map { Rectangle(x: 45 + Double($0) * 270, y: 105, width: 250, height: 250) }
        let titles = ["as filmed", "from the side", "from above"]
        let perMeter = 125.0

        if let frame { drawImage(frame, in: panels[0]) }
        for panel in panels.dropFirst() {
            noStroke()
            fill(theme.card)
            drawRect(panel)
            stroke(theme.ink(0.12))
            strokeWeight(1)
            for k in stride(from: -1.0, through: 1, by: 0.5) {
                drawLine(panel.center.x + k * perMeter, panel.y, panel.center.x + k * perMeter, panel.bottomLeft.y)
                drawLine(panel.x, panel.center.y + k * perMeter, panel.bottomRight.x, panel.center.y + k * perMeter)
            }
        }

        if let body {
            stroke(theme.accent)
            strokeWeight(3)
            for (a, b) in body.bones(in: panels[0]) { drawLine(a, b) }
            // Meters with the pelvis at the origin: y is up, z is toward the camera.
            let side = panels[1].center + Vector2(0, 5)
            let above = panels[2].center
            for (a, b) in body.bones() {
                drawLine(side + Vector2(a.z, -a.y) * perMeter, side + Vector2(b.z, -b.y) * perMeter)
                drawLine(above + Vector2(a.x, -a.z) * perMeter, above + Vector2(b.x, -b.z) * perMeter)
            }
            noStroke()
            fill(theme.accent)
            for (_, p) in body.positions {
                drawCircle(side.x + p.z * perMeter, side.y - p.y * perMeter, 3.5)
                drawCircle(above.x + p.x * perMeter, above.y - p.z * perMeter, 3.5)
            }
        }

        for (panel, title) in zip(panels, titles) {
            diagramFrame(panel, title: title, theme: theme)
        }
        diagramCaption("one pose, in meters, seen from two places no camera stood", at: 388, theme: theme)
        drawText("the grid lines are half a meter apart, and the pelvis is the origin",
                 width / 2, 430, size: 19, color: theme.ink(0.6), align: .center, .top)
    }
}
