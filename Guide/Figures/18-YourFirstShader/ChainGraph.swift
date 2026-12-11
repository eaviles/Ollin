// figure: frame=0 themed
//
// Guide diagram (Chapter 18): a Visual chain as a graph. Each thumbnail is
// the real chain up to that step: the oscillator source, folded by the
// kaleidoscope, then displaced by a noise driver patched in from the side.
import Ollin
import OllinDiagram

final class ChainGraph: Sketch {
    override var canvasSize: CanvasSize { .size(880, 550) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var paper: Color { theme.paper }
    var ink: Color { theme.ink }
    var faint: Color { theme.ink(0.45) }
    var accent: Color { theme.accent }

    override func draw() {
        background(paper)

        let source: Visual = .oscillator(frequency: 24, colorShift: 0.12)
        let folded = source.kaleidoscope(segments: 6)
        let driver: Visual = .noise(scale: 3)
        let final = folded.displaced(by: driver, amount: 0.12)

        let w = 210.0, h = 210.0
        let y = 100.0
        thumb(source, 40, y, w, h, ".oscillator(frequency: 24)")
        thumb(folded, 335, y, w, h, ".kaleidoscope(segments: 6)")
        thumb(final, 630, y, w, h, ".displaced(by: noise)")
        // The driver sits below and left of the step it feeds, high enough that
        // its caption clears the line at the bottom, and its arrow lands on that
        // panel's corner rather than on the panel's caption.
        let dx = 455.0, dy = 355.0
        thumb(driver.brightness(0.5), dx, dy, w * 0.55, h * 0.55, "the noise driver")

        arrow(from: Vector2(40 + w + 10, y + h / 2), to: Vector2(335 - 10, y + h / 2))
        arrow(from: Vector2(335 + w + 10, y + h / 2), to: Vector2(630 - 10, y + h / 2))
        arrow(from: Vector2(dx + w * 0.55 + 10, dy + h * 0.27),
              to: Vector2(630 - 5, y + h + 5))

        noStroke()
        fill(ink)
        textSize(21)
        textAlign(.center, .top)
        drawText("a chain reads left to right; a driver patches into any step", width / 2, 505)
    }

    func thumb(_ chain: Visual, _ x: Double, _ y: Double,
               _ w: Double, _ h: Double, _ caption: String) {
        let panel = Rectangle(x: x, y: y, width: w, height: h)
        drawImage(generate(visual: chain, width: Int(w), height: Int(h)).image, in: panel)
        noFill()
        stroke(faint)
        strokeWeight(1.5)
        drawRect(panel)
        noStroke()
        fill(faint)
        textSize(15)
        textAlign(.center, .top)
        drawText(caption, panel.center.x, y + h + 8)
    }

    func arrow(from a: Vector2, to b: Vector2) {
        let dir = (b - a).normalized
        stroke(accent)
        strokeWeight(3)
        drawLine(a, b - dir * 12)
        noStroke()
        fill(accent)
        drawPolygon([b, b - dir * 15 + dir.perpendicular * 6,
                        b - dir * 15 - dir.perpendicular * 6])
    }
}
