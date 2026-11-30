// figure: frame=0 themed
//
// Guide diagram (Chapter 39): the loop a viewfinder sketch runs down one cable.
// The phone films the room and sends each picture up with where the camera
// stood for it, and the surfaces it found beside them. The sketch on the Mac
// draws the picture, looks through the matching camera, and stands something
// in the room. What it drew goes back down to the phone's screen, so the phone
// in the hand shows the room with the drawing in it. A tap on that screen is a
// press on the canvas.
//
// Both screens are one render of the probe through OllinApp.image(of:), since
// the phone shows the Mac's picture. The probe reads one frame of the recording
// that ships with the PhoneWallTiles example, in place of a phone on the cable.
//
// ViewfinderLoop is declared first on purpose: the loader compiles the first
// `class …: Sketch` it finds, so the probe comes after it.
import Ollin
import OllinDiagram
import OllinPhone

final class ViewfinderLoop: Sketch {
    override var canvasSize: CanvasSize { .size(880, 500) }

    @Param var darkTheme = false
    var theme: DiagramTheme { DiagramTheme(dark: darkTheme) }

    /// The picture both screens show, made once and kept for the themed pass.
    private var picture: Image?

    override func setup() { noLoop() }

    override func draw() {
        background(theme.paper)
        textFont(.system)
        if picture == nil, let exported = try? OllinApp.image(of: RoomProbe(), frame: 0) {
            picture = Image(cgImage: exported)
        }
        let screen = picture ?? Image(width: 1, height: 1)

        // The phone, in the hand, showing the sketch's picture.
        let phone = Rectangle(x: 44, y: 70, width: 150, height: 270)
        noStroke()
        drawText("the phone", phone.center.x, 38, size: 16, color: theme.ink, align: .center, .middle)
        fill(Color(hex: 0x111318))
        stroke(theme.border)
        strokeWeight(2)
        drawRect(phone, cornerRadius: 18)
        let glass = Rectangle(x: phone.x + 7, y: phone.y + 7, width: phone.width - 14, height: phone.height - 14)
        drawImage(screen, in: glass)
        noStroke()
        fill(Color(hex: 0x111318))
        drawRect(phone.center.x - 22, phone.y + 10, 44, 9, cornerRadius: 4.5)
        // A tap, on the thing it stood there.
        let tap = Vector2(glass.x + glass.width * RoomProbe.tap.x, glass.y + glass.height * RoomProbe.tap.y)
        fill(Color(white: 1, alpha: 0.25))
        stroke(Color(white: 1, alpha: 0.8))
        strokeWeight(1.5)
        drawCircle(center: tap, radius: 11)
        noStroke()
        drawText("its camera films the room,", phone.center.x, phone.y + phone.height + 14, size: 12,
                 color: theme.muted, align: .center, .top)
        drawText("its screen shows the sketch", phone.center.x, phone.y + phone.height + 30, size: 12,
                 color: theme.muted, align: .center, .top)

        // The cable, with its three connections.
        let cable = Rectangle(x: 222, y: 62, width: 250, height: 286)
        fill(theme.card)
        stroke(theme.border)
        strokeWeight(1)
        drawRect(cable, cornerRadius: 10)
        noStroke()
        drawText("the cable", cable.center.x, cable.y + cable.height + 14, size: 12, color: theme.muted,
                 align: .center, .top)

        let rows: [(y: Double, title: String, note: String, up: Bool)] = [
            (112, "the camera's picture", "each with where the camera stood", true),
            (204, "surfaces, light, and taps", "the readings of the mode", true),
            (296, "the sketch's frame", "sent only while the screen shows it", false),
        ]
        for row in rows {
            let a = Vector2(cable.x + 14, row.y + 18), b = Vector2(cable.x + cable.width - 14, row.y + 18)
            if row.up { arrow(from: a, to: b) } else { arrow(from: b, to: a) }
            drawText(row.title, cable.center.x, row.y - 14, size: 13, color: theme.ink, align: .center, .middle)
            drawText(row.note, cable.center.x, row.y + 2, size: 11, color: theme.muted, align: .center, .middle)
        }

        // The Mac: the sketch, and the live window.
        let code = Rectangle(x: 500, y: 76, width: 204, height: 122)
        box(code, title: "draw(), on the Mac",
            lines: ["drawPhonePicture(view)", "camera(view)", "occluding { the surfaces }", "then your drawing, in meters"])
        let pointer = Rectangle(x: 500, y: 232, width: 204, height: 74)
        box(pointer, title: "a tap is a press",
            lines: ["mousePressed(), and the line of", "sight through it into the room"])

        let window = Rectangle(x: 724, y: 70, width: 124, height: 270)
        noStroke()
        drawText("on the Mac", (code.x + window.x + window.width) / 2, 38, size: 16, color: theme.ink,
                 align: .center, .middle)
        fill(theme.card)
        stroke(theme.border)
        strokeWeight(1.5)
        drawRect(window, cornerRadius: 8)
        noStroke()
        for i in 0..<3 {
            fill(theme.ink(0.25))
            drawCircle(window.x + 12 + Double(i) * 10, window.y + 11, 3)
        }
        let canvas = Rectangle(x: window.x + 8, y: window.y + 22, width: window.width - 16,
                               height: (window.width - 16) * 4 / 3)
        drawImage(screen, in: canvas)
        drawText("the live window", window.center.x, window.y + window.height + 14, size: 12, color: theme.muted,
                 align: .center, .top)
        drawText("save, and the phone", window.center.x, canvas.y + canvas.height + 22, size: 11,
                 color: theme.muted, align: .center, .middle)
        drawText("shows the edit", window.center.x, canvas.y + canvas.height + 37, size: 11,
                 color: theme.muted, align: .center, .middle)

        diagramCaption("the picture goes up, and the drawing comes back down", at: 412, theme: theme)
        drawText("the sketch runs on the Mac the whole time; nothing is built for the phone", width / 2, 450,
                 size: 13, color: theme.muted, align: .center, .top)
    }

    private func box(_ r: Rectangle, title: String, lines: [String]) {
        fill(theme.dark ? Color(hex: 0x1C232C) : .white)
        stroke(theme.border)
        strokeWeight(1.5)
        drawRect(r, cornerRadius: 8)
        noStroke()
        drawText(title, r.x + 12, r.y + 17, size: 13, color: theme.ink, align: .left, .middle)
        for (i, line) in lines.enumerated() {
            drawText(line, r.x + 12, r.y + 39 + Double(i) * 17, size: 11.5, color: theme.muted, align: .left, .middle)
        }
    }

    private func arrow(from a: Vector2, to b: Vector2) {
        let dir = (b - a).normalized
        stroke(theme.accent)
        strokeWeight(2)
        drawLine(a, b - dir * 9)
        noStroke()
        fill(theme.accent)
        drawPolygon([b, b - dir * 11 + dir.perpendicular * 4.5, b - dir * 11 - dir.perpendicular * 4.5])
    }
}

/// The probe: one frame of a recorded room with a small stack of blocks stood
/// on the column in it, the way the PhoneViewfinder example stands one where
/// the screen is tapped.
final class RoomProbe: Sketch {
    override var canvasSize: CanvasSize { .size(540, 720) }

    /// Where the stack is on the picture, as a fraction of it: the tap.
    static let tap = Vector2(0.87, 0.57)

    let recording = try! PhoneRecording(path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording")

    override func draw() {
        background(.black)
        guard let view = try? recording.camera(at: 40) else { return }
        drawPhonePicture(view)
        camera(view)
        ambientLight(Color(white: 0.8))
        directionalLight(.white, direction: Vector3(-0.45, -1, -0.55))
        noStroke()
        material(.dielectric(roughness: 0.4))
        // Three blocks on the top of the column, each smaller than the one under it.
        let inks = [Color(hex: 0xF25C3B), Color(hex: 0xF2B63B), Color(hex: 0x7DE0A6)]
        var base = 1.0
        for (level, ink) in inks.enumerated() {
            let side = 0.3 - Double(level) * 0.07, tall = 0.13
            withState {
                fill(ink)
                translate(1.1, base + tall / 2, -0.9)
                rotateY(Double(level) * 0.5)
                drawBox(width: side, height: tall, depth: side)
            }
            base += tall
        }
    }
}
