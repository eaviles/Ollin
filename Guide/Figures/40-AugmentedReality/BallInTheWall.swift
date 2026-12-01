// figure: frame=168
//
// Guide figure (Chapter 40): the chapter's finished sketch. A recording of a
// tiled wall plays back, and a ball dives through the wall and comes out again.
// Each time it crosses, the wall's own tiles lift in a ring that spreads from
// the place, and the real wall hides the half of the ball that is behind it.
//
// The recording is the one that ships with the PhoneWallTiles example: a small
// room drawn on the Mac and written with the writer the phone runs, so the
// figure renders with no phone. The path is relative to the repository's root,
// which is where the figure runner and a reader's `swift run` both stand.
import Ollin
import OllinPhone

final class BallInTheWall: Sketch {
    // The camera's own proportion, held upright: three across, four down.
    override var canvasSize: CanvasSize { .size(1080, 1440) }
    // One lap of the recording, so an export loops.
    override var loopDuration: Double? { 6 }

    // The recording, played through the object the cable feeds.
    let device = PhoneDevice(playing: try! PhoneRecording(
        path: "Examples/3D/Phone/PhoneWallTiles/Wall.ollinrecording"))

    let tile = 0.25        // the side of one real tile, in meters
    let thin = 0.004       // how thick a tile is while it lies in the wall

    override func setup() {
        device.start()
    }

    override func draw() {
        background(.black)
        guard let view = device.latestCamera,
              let wall = device.planes.largest(of: .wall) else { return }

        drawPhonePicture(view)             // the camera's picture, covering the canvas
        camera(view)                       // the camera that took it

        // Lit the way the room was lit.
        ambientLight(device.latestLight?.ambient ?? Color(white: 0.4))
        directionalLight(.white, direction: Vector3(-0.45, -1, -0.55))
        noStroke()

        // The real wall, as depth alone: it hides what goes behind it.
        occluding { drawMesh(wall.mesh) }

        withPlane(wall) {                  // x along the wall, y up it, z out of it
            // The tiles a ring has reached, each pushed out of the wall.
            for row in -1 ..< 6 {          // from just above the furniture to the top
                for column in -7 ..< 7 {
                    let middle = Vector2((Double(column) + 0.5) * tile, (Double(row) + 0.5) * tile)
                    let out = 0.3 * ripple(at: middle)
                    if out > 0.004 { drawTile(at: middle, out: out, view: view) }
                }
            }

            // The ball, where it is now.
            let place = path(at: time)
            material(.dielectric(roughness: 0.35))
            fill(Color(hex: 0xF2B63B))
            translate(place.x, place.y, depth(at: time))
            drawSphere(radius: 0.16)
        }
    }

    // Where the ball is over the wall, in the wall's meters: a figure of
    // eight, once around in a lap.
    func path(at t: Double) -> Vector2 {
        let turn = t / 6 * .tau
        return Vector2(0.9 * sin(turn), 0.3 + 0.4 * sin(2 * turn))
    }

    // How far out of the wall the ball is. It crosses the wall's face every
    // second and a half, in and then out.
    func depth(at t: Double) -> Double {
        0.42 * cos(t / 3 * .tau)
    }

    // How far a tile is pushed out, 0 to 1: a ring spreads from each place
    // the ball crossed the wall, and dies away as it goes.
    func ripple(at tileMiddle: Vector2) -> Double {
        var push = 0.0
        for crossing in 0 ..< 4 {                               // the lap's four crossings
            let crossed = 0.75 + Double(crossing) * 1.5         // when, in seconds
            var age = (time - crossed).truncatingRemainder(dividingBy: 6)
            if age < 0 { age += 6 }                             // one from the lap before
            if age > 2 { continue }                             // it has died away
            let crest = 0.5 + age * 0.8                         // how far the ring has spread
            let toCrest = abs(tileMiddle.distance(to: path(at: crossed)) - crest)
            push = max(push, sin(age / 2 * .pi) * max(0, 1 - toCrest / 0.25))
        }
        return push
    }

    // One tile of the wall, pushed `out` meters. Everything before `painted`
    // lays a thin slab on the tile, where it takes its pixels. Everything
    // inside moves it.
    func drawTile(at middle: Vector2, out: Double, view: PhoneCamera) {
        let side = tile * 0.92                                   // the grout stays on the wall
        withState {
            translate(middle.x, middle.y, 0)
            painted(with: view) {
                withState {                                      // the sides: the tile's edges, drawn out
                    translate(0, 0, out / 2)
                    scale(1, 1, out / thin)
                    fill(Color(white: 0.55))
                    drawBox(width: side, height: side, depth: thin)
                }
                translate(0, 0, out)                             // the face: the tile itself
                fill(.white)
                drawBox(width: side, height: side, depth: thin)
            }
        }
    }
}
