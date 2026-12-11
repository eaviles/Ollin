// figure: frame=0 themed unstable
//
// Unstable: what is drawn comes from live Vision requests, and the system's
// own models answer with slightly different values from run to run (the same
// cause as the other figures that read a picture through a tracker).
//
// Guide diagram (Chapter 37): a pose as a skeleton. Three frames of the film
// that ships with Ollin, each with the body the tracker found drawn over it:
// the bones in the accent color, a dot on every joint it could see. Under
// each frame is the confidence that came back with the body.
import Ollin
import OllinDiagram
import OllinSamplePhotos
import OllinVideo
import OllinVision

final class PoseOnTheFilm: Sketch {
    override var canvasSize: CanvasSize { .size(880, 550) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var frames: [Image] = []
    var bodies: [DetectedBody?] = []

    override func setup() {
        guard frames.isEmpty else { return }       // the dark pass reads the same poses
        let clip = try! VideoPlayer(url: SampleClip.dance.url)
        clip.isMuted = true
        for moment in [1.5, 5.0, 13.0] {
            clip.seek(to: moment)
            guard let frame = clip.snapshot() else { continue }
            frames.append(frame)
            bodies.append((try? waitFor(frame) { try await BodyTracker.detect(in: $0) })?.first)
        }
    }

    override func draw() {
        background(theme.paper)
        for (i, frame) in frames.enumerated() {
            let panel = Rectangle(x: 45 + Double(i) * 270, y: 105, width: 250, height: 250)
            drawImage(frame, in: panel)
            if let body = bodies[i] {
                stroke(theme.accent)
                strokeWeight(3)
                for (a, b) in body.bones(in: panel) { drawLine(a, b) }
                stroke(theme.accent)
                strokeWeight(1.5)
                fill(.white)
                for (_, p) in body.points(in: panel) { drawCircle(p.x, p.y, 3.5) }
                drawText("confidence \(String(format: "%.2f", body.confidence))",
                         panel.center.x, panel.bottomLeft.y + 14,
                         size: 17, color: theme.ink(0.6), align: .center, .top)
            }
            diagramFrame(panel, theme: theme)
        }
        diagramCaption("one body, 19 joints, found again in every frame", at: 420, theme: theme)
        drawText("a joint the camera cannot see is left out, so the skeleton is what was seen",
                 width / 2, 462, size: 19, color: theme.ink(0.6), align: .center, .top)
    }
}
