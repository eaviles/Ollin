#### <sup>[Ollin](../../../README.md) → [Examples](../../README.md) → [Recreations](../README.md) → Jesús Rafael Soto</sup>

---

## Jesús Rafael Soto

| [![CuadradosOlivaYNegro](https://media.ollin.art/examples/Recreations/JesusRafaelSoto/CuadradosOlivaYNegro/still-640.jpg?v=5f9921f0)](CuadradosOlivaYNegro/) | [![Extension](https://media.ollin.art/examples/Recreations/JesusRafaelSoto/Extension/still-640.jpg?v=be678d2b)](Extension/) | [![Penetrable](https://media.ollin.art/examples/Recreations/JesusRafaelSoto/Penetrable/still-640.jpg?v=5e601edd)](Penetrable/) | [![Vibracion](https://media.ollin.art/examples/Recreations/JesusRafaelSoto/Vibracion/still-640.jpg?v=b0f8bd13)](Vibracion/) |
|---|---|---|---|
| [CuadradosOlivaYNegro](CuadradosOlivaYNegro/) | [Extension](Extension/) | [Penetrable](Penetrable/) | [Vibracion](Vibracion/) |

| Born | Died | Wing |
|---|---|---|
| Ciudad Bolívar, Venezuela, 1923 | Paris, 2005 | [Perception](../README.md#perception) |

### His life

**Jesús Rafael Soto** studied at the school of fine and applied arts in Caracas from 1942 to 1947, and in 1950 a government grant took him to Paris, where he lived for the rest of his life. He was in *Le Mouvement* at the Galerie Denise René in 1955, the show that helped launch kinetic art, though his own works hardly move. What moves is the person looking at them.

### What he made

From the late 1950s he painted grounds of fine black and white stripes and hung things a hand's width in front of them: wires, and from 1963 painted rods, on nylon threads. A dark wire over a black stripe disappears, and over a white one it shows, so as you walk past, the wire breaks into dashes that run along it, flickers, and seems to dissolve. These are the *Vibraciones*. In 1962 he began the *Escrituras*, the writings, in which the wire is bent into curves and loops like a hand writing across the stripes. "The vibration is purely optical," he told the critic Guy Brett, "without physical substance." His London retrospective of 1965 at Signals was called *15 Years of Vibrations*.

In 1967 he showed the *Muro panorámico vibrante* at the Galerie Denise René, a first version of the idea built into a wall, and in 1969 he made the first *Penetrable* proper: a room of hanging threads or tubes, close enough to read as a solid from across the room, that you walk into. He made twenty to twenty-five of them. "When you enter a penetrable," he said, "you have the sensation of being in a light swirl, a total plenitude of vibrations." In 1973 the Museo de Arte Moderno Jesús Soto opened in Ciudad Bolívar, in a building by Carlos Raúl Villanueva. The largest Penetrable, designed for the Museum of Fine Arts, Houston, in 2004, was finished by the Atelier Soto after his death and first shown in 2014: 24,000 PVC tubes, 28 feet long, over 2,600 square feet, painted so that at rest they make a yellow orb floating in the room.

**"Cuadrados oliva y negro" (1966)** belongs to a family the Centre Pompidou's catalogue calls his vibrating pictures. It began in 1958 with *Premier carré vibrant*, the first time he set a plain square in front of the striped ground. From 1962 he kept to a few forms he could control, squares, rectangles, straight lines, and a few curves, and worked them in families. This one is a black panel, 106 centimeters square and 16 deep, carrying two boards of fine vertical lines. Sixteen metal squares stand off them on posts hidden behind each square: two rows of black above two rows of olive green. Jean Clay described what such squares do: their mass is eaten away by the lines behind them as soon as you move, even slightly. Ariel Jiménez adds that here the effect is strongest among the black squares, where the contrast with the white lines is greatest. Among the green ones it drops.

**"Extension" (1989)** is the same idea laid on the floor. Ariel Jiménez puts it simply. When the rods hang from above, the work is a *Penetrable*. When they are set in a level plane on the floor, it is an *Extension*. The one in the Centre Pompidou is a white Formica base, four meters by three, with thin painted metal rods standing in it. It is 50 centimeters high in all. In the museum's photographs the rods are white at the foot, then red, then black. A few rods, Jiménez writes, are only so many separate things. Over several square meters they become one field of color, in which floating masses seem to follow your body as you move. The name says what he meant: painting carried past its usual limits and spread out on the floor. Both works entered the museum in 2011, accepted by the French state in place of tax.

### Rebuilding his work

His work is about what changes when the viewer moves, which is the part of a picture a screen can let you take hold of. Three of the sketches here give the pointer the viewer's place, in front of a wall piece or beside a floor piece. The fourth gives the camera a body and walks it through a room.

He is the folder's second artist from Venezuela, after [Gego](../Gego/).

- [**Vibracion**](Vibracion/): the *Vibraciones* and the *Escrituras*.

  Move the pointer and you move where you stand. A ground of black and white stripes is drawn at a declared pitch, a whole number of them across the panel, and every wire hangs a measured distance in front of it, so seen from where you stand it lands on the stripes by its parallax, near wires sliding farther than far ones. The shadows a lamp throws on the ground stay where they are while the wires move over them. `work` picks the panel: the 1961 *Vibration*, a row of straight wires hung like pendulums with a tangle of bent wire and one heavy rod in front of them; *Vibration jaune*, yellow rods tied on one thread over level stripes under a yellow field; or *Grande écriture*, a long panel striped between two white bands with wire bent into semicircles, curves, and strokes hanging over it and down past it. The 1961 row is itself a grating, its wires `rowSpacing` stripes apart, so the two beat: a group of wires shows, the next group is gone, and a step sideways moves that beat about twenty-five times as far as it moves the wires, the other way. While the pointer rests you drift on your own and the wires swing a little on their threads. `stripePitch`, `depth`, `distance`, `standX`, `standY`, `sway`, `swing`, `rowWires`, `rowSpacing`, `tangle`, `rods`, `lean`, `strokes`, and `shadow` are the measures. An original Ollin interpretation written from the works and the museums' descriptions; he bent the wires by hand, so there is no code to port.

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-Vibracion
  ```

  The panel as a file: the stripes as rectangles at the declared pitch, and every wire and its shadow as a line, so the pitch, the counts, the parallax, and the beat can be read back from it:

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-Vibracion --param sway=0 --param swing=0 --export-svg vibracion.svg
  ```

- [**Penetrable**](Penetrable/): *The Houston Penetrable*, at the record's measurements.

  200 tubes across 19.99 meters and 120 deep across 12.12, one every ten centimeters, each 8.48 meters from the frame to just above the floor, and each painted yellow along the stretch of it that passes through an orb hanging in the middle of the room. From outside, those stretches line up into one floating form; from inside, it comes apart into strands overhead. A visitor walks a long loop in through the front, under the orb, out the back, and round again. Their body pushes aside every tube it meets at the hip, each tube swings back from the frame as a pendulum does and settles, and the paint goes with it. `view` is the visitor's own eyes, where a drag looks around, or the gallery, turned `around` the room. `pace`, `reach`, `air`, and `haze` are the walk, the body, the room's air, and how much the clear tubes show. The orb's size and height are this sketch's reading; the record does not give them.

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-Penetrable
  ```

  Every tube as a line through the gallery's eye, the clear lengths gray and the painted ones yellow, and the visitor as a line with a ring at the hip:

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-Penetrable --param view=gallery --frame 1500 --export-svg penetrable.svg
  ```

- [**CuadradosOlivaYNegro**](CuadradosOlivaYNegro/): sixteen squares standing off a ground of fine lines, after Jesús Rafael Soto's *Cuadrados oliva y negro* (1966).

  Move the pointer and you move where you stand. The panel is drawn at measurements read off the museum's front view. There are two boards of black and white lines, a whole number of them across. Sixteen squares stand on a 25 centimeter lattice, two rows black and two olive. Each square stands `depth` centimeters in front of the lines, so seen from where you stand it slides over them by its parallax. Its shadow and its post stay behind on the ground. The sketch paints the black squares the same black as the lines. So while a black square's edge crosses a black line nothing in the picture changes, and the edge is only there over the white ones. An olive edge shows over both. While the pointer rests you walk slowly from side to side, `sway` centimeters each way, and your head is never quite still. `depth` is how far the squares stand in front of the lines, and `distance` how far back you stand. `blackRows` sets how many rows are black, and `accent` is the second color. `handSeed` sets how each hand-set square sits a little off true. An original Ollin interpretation written from the museum's record, two published accounts, and the museum's two photographs. The work is painted wood and metal, so there is no code to port.

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-CuadradosOlivaYNegro
  ```

  The panel as a file. Each line of the ground, each shadow, each post, and each square is a polygon, so the pitch and the slide can be read back:

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-CuadradosOlivaYNegro --param tolerance=0 --export-svg cuadrados.svg
  ```

- [**Extension**](Extension/): a floor field of 19,200 painted rods, after Jesús Rafael Soto's *Extension* (1989).

  Move the pointer across to choose your place around the field, and up or down to raise or lower your eyes. The base is the record's four meters by three, and the piece is 50 centimeters high in all. The rest is read off the museum's photographs: a rod every 2.5 centimeters, 120 by 160 of them, each white at the foot, red above, and black to the tip. Nothing in the sketch draws the pale aisles you see. Wherever your line of sight runs along a row of the grid, the rods line up one behind another. The white base shows between them. So each aisle runs to the spot you stand on, and moves when you do. Crouch and the black tips close into one plane. While the pointer rests you stroll past the field and back, `stroll` degrees each way. `distance` is how far out from the field you walk, and `eyeHeight` how high your eyes are. `foot` and `band` set how high the white and the red reach up a rod, and `bandColor` and `tipColor` are the paints. `handSeed` sets how each rod leans a little off plumb. An original Ollin interpretation written from the museum's record, Ariel Jiménez's account, and the museum's two photographs. The count of rods and the heights of the paint are this sketch's reading; the record does not give them.

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-Extension
  ```

  From above and close, where the aisles open widest:

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-Extension --param eyeHeight=2.6 --param distance=1.6
  ```

  Every rod as three lines through the camera, one for each paint (a large file, about nine megabytes):

  ```sh
  swift run Example-Recreations-JesusRafaelSoto-Extension --export-svg extension.svg
  ```

### Further reading

- [*Vibration*](https://sammlung.staedelmuseum.de/en/work/vibration) (1961) at the Städel Museum, Frankfurt, a row of pendulum wires and a tangle of bent wire over a finely striped panel
- [*Vibration jaune*](https://www.centrepompidou.fr/en/ressources/oeuvre/UJEzYfg) (1965) at the Centre Pompidou, Paris, yellow rods hung level on nylon threads over a field of stripes, with the museum's essay and his words to Guy Brett, and the [*Cube pénétrable*](https://www.centrepompidou.fr/en/ressources/oeuvre/cBAK8xR) (1996) beside it
- [*Grande écriture*](https://sammlung.kunstpalast.de/en/objects/41888/grande-ecriture) (1972) at the Kunstpalast, Düsseldorf, semicircles, curves, and straight lines of wire across a three-meter panel
- [*The Houston Penetrable*](https://emuseum.mfah.org/objects/107105) at the Museum of Fine Arts, Houston, and the museum's [exhibition page](https://mfah.org/exhibitions/jesus-rafael-soto) for it
- [*Cuadrados oliva y negro (Carrés olive et noir)*](https://www.centrepompidou.fr/en/ressources/oeuvre/ca9d7b) (1966) at the Centre Pompidou, Paris, sixteen squares standing off two boards of fine lines, with Ariel Jiménez's essay on the squares (in French)
- [*Premier carré vibrant*](https://www.centrepompidou.fr/en/ressources/oeuvre/l40fA0L) (1958) at the Centre Pompidou, the first square he set in front of the lines, with Jean Clay's account of the system (in French)
- [*Extension*](https://www.centrepompidou.fr/en/ressources/oeuvre/MZDquYU) (1989) at the Centre Pompidou, painted metal rods standing in a white base four meters by three, with Ariel Jiménez's essay on where the name comes from (in French)

### About these homages

These are homages after Jesús Rafael Soto, made for learning. They are not reproductions of specific works, and they are not affiliated with or endorsed by the artist, his estate, the Atelier Soto, or the museums that hold the works.
