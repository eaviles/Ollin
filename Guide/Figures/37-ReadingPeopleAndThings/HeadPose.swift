// figure: frame=0 themed unstable
//
// Unstable: what is drawn comes from live Vision requests, and the system's
// own models answer with slightly different values from run to run (the same
// cause as the other figures that read a picture through a tracker).
//
// Guide diagram (Chapter 37): a face and which way it is turned. Two bundled
// portraits, each with the regions the face tracker found (the contour, the
// brows, the eyes, the nose, the lips) and, under it, the head's three angles
// as they came back, turned into degrees for reading.
import Ollin
import OllinDiagram
import OllinSamplePhotos
import OllinVideo
import OllinVision

final class HeadPose: Sketch {
    override var canvasSize: CanvasSize { .size(880, 550) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var pictures: [Image] = []
    var faces: [Face?] = []

    override func setup() {
        guard pictures.isEmpty else { return }      // the dark pass reads the same faces
        for photo in [SamplePhoto.portrait, SamplePhoto.profile] {
            let picture = photo.load().cropped(toAspect: 1)
            pictures.append(picture)
            faces.append((try? waitFor(picture) { try await FaceTracker.detect(in: $0) })?.first)
        }
    }

    override func draw() {
        background(theme.paper)
        let regions: [FaceLandmark] = [.faceContour, .leftEyebrow, .rightEyebrow, .nose, .noseCrest]
        let loops: [FaceLandmark] = [.leftEye, .rightEye, .outerLips]
        for (i, picture) in pictures.enumerated() {
            let panel = Rectangle(x: 60 + Double(i) * 400, y: 100, width: 360, height: 360)
            drawImage(picture, in: panel)
            if let face = faces[i] {
                noFill()
                stroke(theme.accent)
                strokeWeight(2.5)
                for region in regions { drawPolyline(face.landmarks(region, in: panel)) }
                for region in loops {
                    var points = face.landmarks(region, in: panel)
                    if let first = points.first { points.append(first) }
                    drawPolyline(points)
                }
                stroke(.white)
                strokeWeight(1.5)
                drawRect(face.bounds(in: panel))
                let degrees = [face.roll, face.yaw, face.pitch].map { Int(($0 * 180 / .pi).rounded()) }
                drawText("roll \(degrees[0])°   yaw \(degrees[1])°   pitch \(degrees[2])°",
                         panel.center.x, 472, size: 19, color: theme.ink, align: .center, .top)
            }
            diagramFrame(panel, theme: theme)
        }
        drawText("roll tips the head toward a shoulder, yaw turns it, pitch nods it",
                 width / 2, 512, size: 19, color: theme.ink(0.6), align: .center, .top)
    }
}
