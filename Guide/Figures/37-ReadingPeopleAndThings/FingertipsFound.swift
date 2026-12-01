// figure: frame=0 themed unstable
//
// Unstable: what is drawn comes from live Vision requests, and the system's
// own models answer with slightly different values from run to run (the same
// cause as the other figures that read a picture through a tracker).
//
// Guide diagram (Chapter 37): hands as joints. Left: a bundled photograph of
// two open palms, with the 21 joints the hand tracker found on each, wired
// finger by finger, the five tips marked larger. Right: a frame of the film
// that ships with Ollin, where the same tracker finds a dancer's hands from
// across the room.
import Ollin
import OllinDiagram
import OllinSamplePhotos
import OllinVideo
import OllinVision

final class FingertipsFound: Sketch {
    override var canvasSize: CanvasSize { .size(880, 550) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var pictures: [Image] = []
    var found: [[Hand]] = []

    override func setup() {
        guard pictures.isEmpty else { return }      // the dark pass reads the same hands
        let palms = SamplePhoto.hands.load().cropped(toAspect: 1)
        let clip = try! VideoPlayer(url: SampleClip.dance.url)
        clip.isMuted = true
        clip.seek(to: 21.0)
        for picture in [palms, clip.snapshot()].compactMap({ $0 }) {
            pictures.append(picture)
            found.append((try? waitFor(picture) { try await HandTracker.detect(in: $0) }) ?? [])
        }
    }

    override func draw() {
        background(theme.paper)
        let captions = ["two palms, up close", "a dancer's hands, across the room"]
        for (i, picture) in pictures.enumerated() {
            let panel = Rectangle(x: 60 + Double(i) * 400, y: 100, width: 360, height: 360)
            drawImage(picture, in: panel)
            for hand in found[i] {
                stroke(theme.accent)
                strokeWeight(i == 0 ? 3 : 2)
                for (a, b) in hand.bones(in: panel) { drawLine(a, b) }
                strokeWeight(1.5)
                fill(.white)
                for (joint, p) in hand.points(in: panel) {
                    let isTip = HandJoint.tips.contains(joint)
                    drawCircle(p.x, p.y, i == 0 ? (isTip ? 7 : 3.5) : (isTip ? 3.5 : 0))
                }
            }
            diagramFrame(panel, theme: theme)
            drawText(captions[i], panel.center.x, 472,
                     size: 19, color: theme.ink, align: .center, .top)
        }
        drawText("21 joints a hand, and the five tips are the ones a sketch asks for most",
                 width / 2, 512, size: 19, color: theme.ink(0.6), align: .center, .top)
    }
}
