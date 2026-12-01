// figure: frame=0 themed unstable
//
// Unstable: what is drawn comes from live Vision requests, and the system's
// own models answer with slightly different values from run to run (the same
// cause as the other figures that read a picture through a tracker).
//
// Guide diagram (Chapter 37): the person as pixels. One frame of the film that
// ships with Ollin, the matte the person segmenter made of it (white where the
// person is, drawn here tinted), and the cutout, the frame's own pixels with
// the background gone, drawn over a backdrop the figure made.
import Ollin
import OllinDiagram
import OllinSamplePhotos
import OllinVideo
import OllinVision

final class MatteAndCutout: Sketch {
    override var canvasSize: CanvasSize { .size(880, 550) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var frame: Image?
    var person: Segmentation?

    override func setup() {
        guard frame == nil else { return }          // the dark pass reads the same matte
        let clip = try! VideoPlayer(url: SampleClip.dance.url)
        clip.isMuted = true
        clip.seek(to: 5.0)
        guard let still = clip.snapshot() else { return }
        frame = still
        person = try? waitFor(still) { try await PersonSegmenter.detect(in: $0) }
    }

    override func draw() {
        background(theme.paper)
        let panels = (0 ..< 3).map { Rectangle(x: 45 + Double($0) * 270, y: 105, width: 250, height: 250) }
        let titles = ["the frame", "matte", "cutout"]

        if let frame { drawImage(frame, in: panels[0]) }

        noStroke()
        fill(theme.card)
        drawRect(panels[1])
        if let matte = person?.matte {
            tint(theme.accent)
            drawImage(matte, in: panels[1])
            noTint()
        }

        // A backdrop of the figure's own: stripes, so the cutout plainly sits on something new.
        fill(theme.card)
        drawRect(panels[2])
        withClip(panels[2]) {
            stroke(theme.accent(0.35))
            strokeWeight(9)
            for k in stride(from: -250.0, through: 250, by: 26) {
                drawLine(panels[2].x + k, panels[2].bottomLeft.y, panels[2].x + k + 250, panels[2].y)
            }
        }
        if let cutout = person?.cutout { drawImage(cutout, in: panels[2]) }

        for (panel, title) in zip(panels, titles) {
            diagramFrame(panel, title: title, theme: theme)
        }
        drawText("a white silhouette, tinted", panels[1].center.x, panels[1].bottomLeft.y + 14,
                 size: 17, color: theme.ink(0.6), align: .center, .top)
        drawText("the frame's own pixels", panels[2].center.x, panels[2].bottomLeft.y + 14,
                 size: 17, color: theme.ink(0.6), align: .center, .top)
        diagramCaption("two pictures of one person, both ordinary images", at: 420, theme: theme)
        drawText("drawn into the frame's rectangle, each lands on the person",
                 width / 2, 462, size: 19, color: theme.ink(0.6), align: .center, .top)
    }
}
