// figure: frame=0 themed
//
// Guide diagram (Chapter 18): a canvas pixel. One shader that writes its sizes
// in pixels (a ring 70 in radius, dots every 25), run three ways: on a
// full-size layer, on a layer kept at a quarter while it measures by the
// layer's own texels, and on the same quarter layer while it measures by
// `info.pixel`. The middle panel is the same numbers drawn four times as large,
// so the ring falls outside it; the right one is the left one, softer.
import Ollin
import OllinDiagram

final class CanvasPixel: Sketch {
    override var canvasSize: CanvasSize { .size(880, 400) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    var paper: Color { theme.paper }
    var ink: Color { theme.ink }
    var soft: Color { theme.ink(0.12) }

    let side = 250

    /// A ring and a grid of dots, every size in pixels, with a pixel's place
    /// worked out as `place` says. The edge is one texel soft either way.
    func marks(_ place: String) -> Shader {
        Shader("""
        float4 shade(float2 uv, ShaderInfo info) {
            float2 p = \(place);
            float ring = abs(length(p - float2(125.0)) - 70.0) - 5.0;
            float dots = length((fract(p / 25.0) - 0.5) * 25.0) - 4.0;
            float d = min(ring, dots);
            float a = clamp(0.5 - d / max(fwidth(p.x), 1e-4), 0.0, 1.0);
            return float4(param(info, 0), param(info, 1), param(info, 2), a);
        }
        """, params: [Float(ink.red), Float(ink.green), Float(ink.blue)])
    }

    override func draw() {
        background(paper)

        let panels: [(title: String, scale: Double, place: String)] = [
            ("full size", 1, "uv / info.pixel"),
            ("a quarter, by its texels", 0.25, "uv * info.resolution"),
            ("a quarter, by info.pixel", 0.25, "uv / info.pixel"),
        ]
        for (i, panel) in panels.enumerated() {
            let x = 40 + Double(i) * 275
            let layer = generate(marks(panel.place), width: side, height: side, scale: panel.scale)
            drawImage(layer.image, x, 62)
            frame(Rectangle(x: x, y: 62, width: Double(side), height: Double(side)), title: panel.title)
        }

        noStroke()
        fill(ink)
        textSize(21)
        textAlign(.center, .top)
        drawText("sizes written in canvas pixels hold when the layer is kept smaller",
                 width / 2, 346)
    }

    func frame(_ r: Rectangle, title: String) {
        noFill()
        stroke(soft)
        strokeWeight(2)
        drawRect(r)
        noStroke()
        fill(ink)
        textSize(17)
        textAlign(.left, .middle)
        drawText(title, r.x, r.y - 20)
    }
}
