// figure: frame=432 unstable
//
// Unstable: the poses, the silhouette, and the fingertips come from live
// Vision requests, and the system's own models answer with slightly
// different values from run to run (the same cause as the other figures that
// read a picture through a tracker).
//
// Guide payoff (Chapter 37): a chronophotograph. A dancer's poses laid over
// one another on one dark plate. Twice a second the plate takes an exposure:
// the person's silhouette in a color that turns with time, and the skeleton
// over it. Between exposures every fingertip leaves a spark, so the hands
// draw paths of light. The plate slides under all of it, so each exposure
// lands to the right of the one before. The dancer is the film that ships
// with Ollin, and an export reads it a frame at a time.
import Ollin
import OllinSamplePhotos
import OllinVideo
import OllinVision

final class Chronophotograph: Sketch {
    override var canvasSize: CanvasSize { .size(1620, 1080) }

    let film = try! VideoPlayer(url: SampleClip.dance.url)
    lazy var bodies = BodyTracker(film)
    lazy var people = PersonSegmenter(film, quality: .accurate)
    lazy var hands = HandTracker(film)

    let plate = Color(hex: 0x07080C)

    override func setup() {
        film.loops = true
        film.play()
        noClear()
        background(plate)
    }

    override func draw() {
        // A faint veil each frame, so old exposures sink into the plate.
        blendMode(.normal)
        noStroke()
        fill(plate.withAlpha(0.009))
        drawRect(0, 0, width, height)

        // The plate slides: one pass from left to right takes eight seconds.
        let pass = (time / 8).truncatingRemainder(dividingBy: 1)
        let side = height * 0.92
        let frame = Rectangle(x: lerp(-side * 0.22, width - side * 0.78, pass),
                              y: (height - side) / 2, width: side, height: side)

        blendMode(.add)             // light adds up on a plate

        // Every frame, a spark at each fingertip: the hands leave paths of light.
        fill(Color(hex: 0xFFE2A8, alpha: 0.6))
        for hand in hands.hands {
            for tip in HandJoint.tips {
                if let p = hand.point(tip, in: frame) { drawCircle(p.x, p.y, 2 * scale) }
            }
        }

        // Twice a second, one exposure of the whole figure.
        guard frameCount % 30 == 0 else { return }

        if let matte = people.matte {
            tint(Color(hue: 0.55 + pass * 0.4, saturation: 0.75, brightness: 1).withAlpha(0.32))
            drawImage(matte, in: frame)
            noTint()
        }

        noFill()
        stroke(Color(white: 1, alpha: 0.7))
        strokeWeight(1.8 * scale)
        if let body = bodies.bodies.first {
            for (a, b) in body.bones(in: frame) { drawLine(a, b) }
        }
    }
}
