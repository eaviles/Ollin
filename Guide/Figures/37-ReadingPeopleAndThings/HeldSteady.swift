// figure: frame=0 themed unstable
//
// Unstable: what is drawn comes from live Vision requests, and the system's
// own models answer with slightly different values from run to run (the same
// cause as the other figures that read a picture through a tracker).
//
// Guide diagram (Chapter 37): found things held steady. A bundled photograph
// of a desk is staged as a noisy camera would film it: each frame sits a
// fraction of a pixel off its place with sensor noise added, and nothing in
// the picture moves. The rectangle detector reads 48 such frames, a thirtieth
// of a second apart, and a steadier is handed what each one found. The top row
// is six of those frames with their rectangles as found. The bottom row is the
// same six with what the steadier is showing.
import CoreGraphics
import Ollin
import OllinDiagram
import OllinSamplePhotos
import OllinVideo
import OllinVision

final class HeldSteady: Sketch {
    override var canvasSize: CanvasSize { .size(880, 550) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var shown: [Image] = []
    var asFound: [[DetectedRectangle]] = []
    var steadied: [[Steady<DetectedRectangle>]] = []

    override func setup() {
        guard shown.isEmpty else { return }         // the dark pass reads the same run
        let desk = SamplePhoto.desk.load().cropped(toAspect: 1)
        var camera = NoisyCamera(desk, side: 640)
        var steadier = Steadier<DetectedRectangle>()
        for index in 0 ..< 48 {
            let frame = camera.frame()
            let found = (try? waitFor(frame) { try await RectangleDetector.detect(in: $0) }) ?? []
            let things = steadier.steady(found, deltaTime: 1.0 / 30)
            if index >= 12, index % 6 == 0, shown.count < 6 {
                shown.append(frame)
                asFound.append(found)
                steadied.append(things)
            }
        }
    }

    override func draw() {
        background(theme.paper)
        let size = 128.0
        for (i, frame) in shown.enumerated() {
            let x = 36 + Double(i) * (size + 8)
            let top = Rectangle(x: x, y: 80, width: size, height: size)
            let bottom = Rectangle(x: x, y: 270, width: size, height: size)
            drawImage(frame, in: top)
            drawImage(frame, in: bottom)
            noFill()
            stroke(theme.accent)
            strokeWeight(2)
            for rectangle in asFound[i] { drawPolygon(rectangle.corners(in: top)) }
            for thing in steadied[i] { drawPolygon(thing.value.corners(in: bottom)) }
            diagramFrame(top, theme: theme)
            diagramFrame(bottom, theme: theme)
        }
        drawText("as found: six frames, a fifth of a second apart", 36, 60,
                 size: 17, color: theme.ink, align: .left, .middle)
        drawText("the same six frames, steadied", 36, 250,
                 size: 17, color: theme.ink, align: .left, .middle)
        diagramCaption(counted(), at: 424, theme: theme)
        drawText("nothing on the desk moved: the changes in the top row are the detector's",
                 width / 2, 466, size: 19, color: theme.ink(0.6), align: .center, .top)
    }

    /// The caption, written from what came back.
    func counted() -> String {
        let found = asFound.map(\.count), held = steadied.map(\.count)
        guard let low = found.min(), let high = found.max(), let kept = held.max() else { return "" }
        let range = low == high ? "\(low)" : "\(low) to \(high)"
        return "\(range) rectangles a frame as found, \(held.min() == kept ? "\(kept)" : "\(held.min() ?? 0) to \(kept)") held steady"
    }
}

/// A still picture as a noisy camera would film it: each frame a fraction of a
/// pixel off its place, with sensor noise added to every pixel. The numbers
/// are seeded, so every run stages the same frames.
struct NoisyCamera {
    let photo: CGImage
    let side: Int
    private var state: UInt64 = 0x2026_1130

    init(_ picture: Image, side: Int) {
        photo = picture.cgImage
        self.side = side
    }

    /// The next number of a small seeded generator, from 0 up to 1.
    private mutating func unit() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state >> 11) / Double(1 << 53)
    }

    /// Roughly bell-shaped around 0, one unit wide: four numbers averaged.
    private mutating func bell() -> Double {
        ((unit() + unit() + unit() + unit()) - 2) * 1.73
    }

    mutating func frame() -> Image {
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .high
        let shift = CGPoint(x: bell() * 0.3, y: bell() * 0.3)
        context.draw(photo, in: CGRect(x: shift.x, y: shift.y, width: Double(side), height: Double(side)))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        for i in 0 ..< side * side * 4 where i % 4 != 3 {
            bytes[i] = UInt8(max(0, min(255, Double(bytes[i]) + bell() * 8)))
        }
        return Image(cgImage: context.makeImage()!)
    }
}
