#### <sup>[Ollin](../../../README.md) → [Examples](../../README.md) → [Recreations](../README.md) → Sol LeWitt</sup>

---

## Sol LeWitt

| [![ArcsCirclesGrids](https://media.ollin.art/examples/Recreations/SolLeWitt/ArcsCirclesGrids/still-640.jpg?v=2133da44)](ArcsCirclesGrids/) | [![FiftyPoints](https://media.ollin.art/examples/Recreations/SolLeWitt/FiftyPoints/still-640.jpg?v=878f8441)](FiftyPoints/) | [![LinesToPointsOnAGrid](https://media.ollin.art/examples/Recreations/SolLeWitt/LinesToPointsOnAGrid/still-640.jpg?v=15870840)](LinesToPointsOnAGrid/) | [![LocationOfATrapezoid](https://media.ollin.art/examples/Recreations/SolLeWitt/LocationOfATrapezoid/still-640.jpg?v=a560bf26)](LocationOfATrapezoid/) |
|---|---|---|---|
| [ArcsCirclesGrids](ArcsCirclesGrids/) | [FiftyPoints](FiftyPoints/) | [LinesToPointsOnAGrid](LinesToPointsOnAGrid/) | [LocationOfATrapezoid](LocationOfATrapezoid/) |

| Born | Died | Wing |
|---|---|---|
| Hartford, Connecticut, 1928 | New York, 2007 | [Instructions](../README.md#instructions) |

### His life

**Sol LeWitt** is the artist who separated the idea of a drawing from the hand that draws it. He took a fine arts degree at Syracuse University in 1949, worked as a graphic designer in I. M. Pei's office, and from 1960 sat at the night desk of the Museum of Modern Art, where Robert Ryman and Dan Flavin were also on the staff. In "Paragraphs on Conceptual Art" (*Artforum*, 1967) he wrote the sentence that names the whole practice: "The idea becomes a machine that makes the art." The first wall drawing followed in 1968, at the opening show of the Paula Cooper Gallery in New York. Between then and his death he wrote more than 1,270 of them.

### What he made

A wall drawing is a set of instructions, sometimes with a diagram, and a certificate. LeWitt did not draw them. Drafters do, on whatever wall the owner has, and the drawing is painted over when the show ends. The same work drawn on a new wall is a different drawing, and LeWitt compared the instructions to a musical score, played fresh each time. Where an instruction leaves a choice, the drafter makes it. "The number of lines and their length are determined by the draftsman," reads the note on *Wall Drawing 273*.

The instructions are short. *Wall Drawing 118* (1971) is three sentences: fifty points at random, evenly distributed, all connected by straight lines. In 1972 he drew the combinations of a compass alphabet for a book published by the Kunsthalle Bern: arcs from the four corners and the four sides of a square, circles, and grids. It runs to 195 drawings in four chapters. Many of them went onto walls. *Wall Drawing 138* is circles and arcs from the midpoints of four sides. *Wall Drawing 146* at the Guggenheim is every two-part combination of arcs and lines, in blue crayon. A retrospective of 105 wall drawings opened at MASS MoCA in 2008 and stays up for twenty-five years.

**"Wall Drawing 273" (1975)** is seven walls. A six-inch pencil grid covers each one, and crayon lines run from fixed points on the wall to points on the grid. Red lines start at the midpoints of the four sides, blue at the four corners, yellow at the center. The first three walls take one color each, the next three take the pairs, and the seventh takes all three. That is every way to choose among three things. How many lines there are is left to the drafters, as long as every wall gets the same number. LeWitt and ten others first drew it at the Israel Museum in Jerusalem, and it now belongs to the Fisher Collection at SFMOMA.

**"Wall Drawing 237: The location of a trapezoid" (1974)** is one of the Location drawings, in which a paragraph places a figure on the wall. The paragraph names nothing but the wall's corners, the midpoints of its sides, its center, and points halfway between them. Here it is one sentence of 229 words. The drafter works it out in pencil, draws the trapezoid in black crayon, and writes the sentence on the wall beside it in capital letters. Every measure comes from the wall, so the same sentence gives a different trapezoid on a wall of another shape. In 1975 he printed the sentence again under a square, as one of the six etchings of *The Location of Six Geometric Figures*.

### Rebuilding his work

An instruction anyone can carry out, and that comes out different every time, is what a sketch is. His wall drawings are programs written for people. The four here are the same kind of program written for a machine, and the machine is one more drafter. Three of them leave choices to the drafter. The fourth leaves none, and still changes with the wall.

- [**FiftyPoints**](FiftyPoints/): *Wall Drawing 118*, carried out over and over.

  The sketch is the drafter. It places the fifty points, keeping the farthest of a handful of throws for each, so that "at random" and "evenly distributed" both hold. Then it connects them one line at a time at a drafter's pace, holds the finished wall, paints it over, and starts the next one. `points` is the number in the instruction, `pace` how many lines a second get drawn, and `hold` how long a finished wall stays up. `firstWall` picks which drawing comes first, and a press moves on to the next wall. An original Ollin interpretation written from the published instruction. There is no code to port, since the work is the instruction.

  ```sh
  swift run Example-Recreations-SolLeWitt-FiftyPoints
  ```

  All 1,225 lines back as strokes, from a frame after the drafter has finished:

  ```sh
  swift run Example-Recreations-SolLeWitt-FiftyPoints --export-svg wall.svg --frame 1200
  ```

- [**ArcsCirclesGrids**](ArcsCirclesGrids/): the forty-five two-part combinations of the compass alphabet, one square each, nine across and five down.

  Each element is evenly spaced lines from one fixed point, cut where they leave the square, and the moire where two families cross is the picture. The spacing is the one thing the instruction leaves to the drafter, so it is the one thing that moves. `lines` is how many cross a square, and `breath` lets that drift over `period` seconds, which is also the length of one exact loop. `lineWeight` is the pen. An original Ollin interpretation written from the vocabulary in the book's title.

  ```sh
  swift run Example-Recreations-SolLeWitt-ArcsCirclesGrids
  ```

  The compass drawing back, as strokes cut at their squares:

  ```sh
  swift run Example-Recreations-SolLeWitt-ArcsCirclesGrids --export-svg sheet.svg
  ```

- [**LinesToPointsOnAGrid**](LinesToPointsOnAGrid/): the seven walls of *Wall Drawing 273* (1975), drawn one after another.

  A pencil grid covers the wall, and each crayon line runs from its starting point out to a point on the grid. Red starts at the midpoints of the sides, blue at the corners, yellow at the center. The sketch draws a wall, holds it, clears it, and goes on to the next, and after the seventh the lap starts again. `lines` is the number on every wall, and `reach` is how far across the wall a line may run. Those are the two things the instruction hands to the drafter. `grid` is how many six-inch squares cross the wall. `room` picks seven other walls, and so does a press. An original Ollin interpretation written from the published instruction. The habits the instruction leaves open, such as how evenly the lines spread around a point, were counted off SFMOMA's photograph of the seventh wall.

  ```sh
  swift run Example-Recreations-SolLeWitt-LinesToPointsOnAGrid
  ```

  The seventh wall back as strokes, a hundred crayon lines over the grid:

  ```sh
  swift run Example-Recreations-SolLeWitt-LinesToPointsOnAGrid --export-svg wall.svg --frame 1620
  ```

  One whole lap of the seven walls, which loops exactly:

  ```sh
  swift run Example-Recreations-SolLeWitt-LinesToPointsOnAGrid --export-loop room.mp4
  ```

- [**LocationOfATrapezoid**](LocationOfATrapezoid/): *Wall Drawing 237* (1974), a trapezoid found by following one long sentence, with the sentence written on the wall beside it.

  The sketch writes the sentence in pencil capitals, and each point and line appears when the words that name it have been written. The faint lines are the measuring: each one joins the two places a point lies halfway between. Then the trapezoid goes on in black crayon, the wall is held, and it is painted over. `proportion` is the wall's width over its height: the sentence stays the same and the trapezoid changes. A press walks on to a wall of another shape. `lettering` is how tall the capitals may stand. An original Ollin interpretation written from the sentence as LeWitt published it. The corners it finds on a square wall were checked against his 1975 etching.

  ```sh
  swift run Example-Recreations-SolLeWitt-LocationOfATrapezoid
  ```

  The same sentence on a wall of sixteen to nine:

  ```sh
  swift run Example-Recreations-SolLeWitt-LocationOfATrapezoid --param proportion=1.78
  ```

  The finished wall as strokes for a pen, lettering included:

  ```sh
  swift run Example-Recreations-SolLeWitt-LocationOfATrapezoid --export-svg trapezoid.svg --at 25
  ```

### Further reading

- [Sol LeWitt on Wikipedia](https://en.wikipedia.org/wiki/Sol_LeWitt)
- [*Wall Drawing #118* at the Art Institute of Chicago](https://www.artic.edu/artworks/196148/wall-drawing-118-50-randomly-placed-points-connected-by-straight-lines), with the instruction in full
- [*Wall Drawing #146* at the Guggenheim](https://www.guggenheim.org/artwork/2472) and [*Wall Drawing 138* at MASS MoCA](https://massmoca.org/event/walldrawing138/), two of the drawings made from the compass alphabet
- [*Arcs, Circles & Grids* at the Stedelijk Museum](https://www.stedelijk.nl/en/collection/9579-sol-lewitt-arcs-circles-and-grids), the 1972 book
- [SFMOMA, "Recreate Sol LeWitt's *Wall Drawing 273*"](https://www.sfmoma.org/read/drawing-with-instructions/), an invitation to draw one yourself
- [*Sol LeWitt: A Wall Drawing Retrospective* at MASS MoCA](https://massmoca.org/sol-lewitt/)
- [*Wall Drawing 273* at SFMOMA](https://www.sfmoma.org/artwork/FC.512), and [the museum's gallery notes](https://fisher.access.sfmoma.org/518/), which name the first drafters and describe each of the seven walls
- [*Wall Drawing 237* at MASS MoCA](https://massmoca.org/event/walldrawing237/), on the sentence as part of the drawing and why the drafters write it in capitals
- [*The Location of Six Geometric Figures* at Tate](https://www.tate.org.uk/art/artworks/lewitt-the-location-of-six-geometric-figures-65206), the six etchings of 1975, each with its paragraph printed under the square

### About these homages

This is a homage after Sol LeWitt, made for learning. It isn't a reproduction of a specific work, and it isn't affiliated with or endorsed by the artist or his estate.
