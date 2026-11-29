#### <sup>[Ollin](../../../README.md) → [Examples](../../README.md) → [Recreations](../README.md) → Nasreen Mohamedi</sup>

---

## Nasreen Mohamedi

| [![Diagonals](https://media.ollin.art/examples/Recreations/NasreenMohamedi/Diagonals/still-640.jpg?v=4bb7716e)](Diagonals/) | [![Reflection](https://media.ollin.art/examples/Recreations/NasreenMohamedi/Reflection/still-640.jpg?v=a30a9036)](Reflection/) | [![Registers](https://media.ollin.art/examples/Recreations/NasreenMohamedi/Registers/still-640.jpg?v=3767a131)](Registers/) | [![Strands](https://media.ollin.art/examples/Recreations/NasreenMohamedi/Strands/still-640.jpg?v=a74bb884)](Strands/) |
|---|---|---|---|
| [Diagonals](Diagonals/) | [Reflection](Reflection/) | [Registers](Registers/) | [Strands](Strands/) |

| Born | Died | Wing |
|---|---|---|
| Karachi, 1937 | Kihim, 1990 | [Line](../README.md#line) |

### Her life

**Nasreen Mohamedi** is the artist India's abstraction is measured against. Her family moved to Bombay in 1944, and her father ran a photographic equipment shop in Bahrain, which is where the camera came from. She studied at St Martin's School of Art in London from 1954 to 1957 and at a printmaking atelier in Paris from 1961 to 1963, then came home to a Bombay where V. S. Gaitonde and Tyeb Mehta were the painters she looked to. In 1972 she settled in Baroda and taught at the Faculty of Fine Arts of the Maharaja Sayajirao University until she died. She traveled, to Kuwait, Turkey, Iran and Japan, and kept diaries, mostly in English, and photographed what she saw: the desert, the sea, weaving, the courtyards of Fatehpur Sikri and the concrete of Chandigarh, each picture pared to light and dark.

### What she made

Her drawings are small, and they are made with the tools of an architect's office: a ruling pen and a fine technical pen for the ink, the ink often watered down to a gray, a hard pencil for the graphite, a drafting table she sat cross-legged in front of on a low stool. Through the 1970s the sheets are square, seven and a half inches or eighteen and three quarters, and ruled from edge to edge with horizontals. What changes across a sheet is the interval between the lines and their weight. The lines gather toward one line, drawn heavy, and open away from it, so a field of parallels reads as planes seen edge on. Some sheets double the horizontals in one quadrant, some send verticals up through them, some let diagonals cross. Faint pencil verticals rule the whole sheet underneath. Late in the decade the grid loosened, and the drawings of her last ten years are wide sheets left mostly empty, with one figure floating: a chevron drawn heavy in ink, a wake of hairlines laid off one of its arms, a fan of lines leaning toward a point past the edge of the paper. Huntington's disease was taking her hands through that decade. The drawings only got more exact. She wrote in her diary of getting "the maximum of the minimum".

Every work is untitled. She showed little in her lifetime, and the recognition came after: the Drawing Center in New York in 2005, documenta 12 in 2007 beside Agnes Martin, the Kiran Nadar Museum of Art in 2013, Tate Liverpool in 2014, the Reina Sofía in 2015, and in 2016 the Met Breuer opened with her retrospective, the first in the United States.

**Untitled (ca. 1970s)** is a sheet seven and a half inches square, listed by Talwar Gallery as TG 1640. It shows what else a ruled sheet could carry. Its horizontals stand at one even pitch, about 120 of them, and bars of ink and graphite cut them into registers. The pencil verticals under them are not evenly spaced. They gather on one line: the first stands one unit from it, the next two units farther, the next three. Across each register run thin ink strands that bend at every vertical they cross. A strand falls one ruled line, then two, then three, so each corner sits on a crossing, and the pen left a dot there. Above the middle the strands fall, below it they rise, and in the middle register they meet as a row of arrowheads. Holland Cotter, reviewing the show it hung in, wrote of "band patterns threaded through with intricate networks of diagonal lines".

**Untitled (ca. 1980s)** is a sheet of her last decade, eleven inches by fourteen, listed as TG 3812. One figure hovers at the middle of the paper, about half as wide as the sheet. It is a triangle with its point down, nineteen times wider than it is deep. Its two lower edges are heavy ink that thins toward the tips, and level hairlines fill it. A second triangle stands upright on its top edge, two hairlines and nothing more. Below, much paler, the whole figure comes again upside down. Each pale line lies about as far below the middle of the sheet as its twin lies above it. A sheet shown at the Drawing Center in 2005 says the same with less. Its upright triangle is smaller and floats free, and two lines that cross at the point stand for the reflection. Holland Cotter wrote in 2016: "Her last drawings, which must have demanded superhuman control, are of tiny spaceshiplike chevrons shooting into deep space."

### Rebuilding her work

Her sheets are what a plotter wants to draw. A line, an interval, a weight, and a rule for how they change: the whole of a drawing is in a few numbers and a progression. The four sketches here keep it that way and export as the lines they are. Two deal sheets of a period from its vocabulary, and two are measured off a single sheet each.

- [**Registers**](Registers/): the ruled sheets of the 1970s.

  The field is cut into registers by heavy lines, and each register holds a run of fine lines whose intervals are a geometric progression, so the lines gather against one heavy line and open toward the other; the weight of a line follows its interval. In the upper half every line is doubled on the right, a few verticals rise from the bottom edge in graphite, and pencil guides stand under everything. The sheet breathes: over one cycle each register's ratio drifts about the value it was dealt, so the lines tighten and relax while the heavy lines hold still. `registers`, `breathing`, `seconds`, `doubled`, `risers` and `guides` are the controls, and the seed is the sheet. An original Ollin interpretation written from the drawings; there is no code to port, the work is a ruling pen on paper.

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Registers
  ```

  The sheet back as lines for a pen, every horizontal at one angle and every interval in its progression:

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Registers --seed 3 --export-svg sheet.svg
  ```

- [**Diagonals**](Diagonals/): the floating figures of about 1980.

  One axis crosses a wide sheet at a slant, and along it stand one to four chevrons, nested or strung out, each one stroke whose width is full at the corner and thins to the tip of each arm. A chevron may carry a wake, hairlines parallel to its long arm laid along the short one at intervals that grow by a ratio, and a fan, hairlines from stations along the short arm toward one point well off the sheet. Over one cycle the figure slides a little along its axis and back, the fans sweep and the wakes breathe. `chevrons`, `drift`, `seconds`, `wakes` and `fans` are the controls, and the seed is the sheet. An original Ollin interpretation written from the drawings.

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Diagonals
  ```

  The figure back for a pen, every hairline a line and each chevron the outline of the region its stroke covers, so the thinning survives on paper:

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Diagonals --seed 5 --export-svg figure.svg
  ```

- [**Strands**](Strands/): the bent strands of one ruled sheet of the 1970s.

  The sheet is ruled at one even pitch and cut into registers by heavy bars. Its pencil guides gather on one vertical: the first stands one unit from it, the next two units farther, the next three. A strand starts where a guide crosses a ruled line and takes three steps. Each step crosses to the next guide, and the steps move one ruled line, then two, then three. So every corner sits on a crossing, where the pen leaves a dot. The strand lands on the heavy line of its register that faces the middle, and in the middle register the strands meet as arrowheads. Over one lap the line the guides gather on walks across the sheet and back, `travel` of its width, and every strand follows it. `steps` is how many steps a strand takes, and `unit` how far apart the guides start. `lines` is how many ruled lines the sheet holds, `mirrored` turns it left to right, and `guides` shows or hides the pencil. The seed deals the registers. An original Ollin interpretation. The rule was read off the gallery's picture of one sheet by measuring it. Of the 209 steps it predicts there, 199 can be found in the picture.

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Strands
  ```

  The sheet back as lines for a pen, every strand one bent stroke with its corners on the crossings:

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Strands --seed 3 --export-svg strands.svg
  ```

  Longer strands on wider guides:

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Strands --param steps=4 --param unit=3
  ```

- [**Reflection**](Reflection/): the floating triangle of the 1980s and its reflection.

  One figure stands at the middle of a wide, empty sheet. A flat triangle points down. Its two lower edges are one heavy stroke, full at the point and a quarter of that at the tips. Level hairlines divide its depth evenly, and a roof of two hairlines stands on its top edge. The whole figure comes again in pale graphite, each line as far below the middle of the sheet as its twin stands above. The proportions are measured from the gallery's picture, and nothing is dealt, so every seed draws the same sheet. A lap opens on the finished drawing, clears it, and rules it again line by line, the figure first and then its reflection. `hatching`, `roof`, `lift`, `gap` and `whole` carry most of the differences between this sheet and the one shown in 2005, and `seconds` is the lap. An original Ollin interpretation written from the drawings; the order the lines are ruled in is the sketch's own guess.

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Reflection
  ```

  The sheet shown at the Drawing Center in 2005, with nine hairlines, a smaller roof that floats, and only the heavy edges reflected:

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Reflection --param hatching=9 --param roof=0.096 --param lift=0.065 --param gap=0 --param whole=false
  ```

  For a pen, the hairlines as lines and the heavy edges as the outline of their stroke:

  ```sh
  swift run Example-Recreations-NasreenMohamedi-Reflection --export-svg reflection.svg
  ```

### Further reading

- [Nasreen Mohamedi on Wikipedia](https://en.wikipedia.org/wiki/Nasreen_Mohamedi)
- [Nasreen Mohamedi at Talwar Gallery](https://www.talwargallery.com/artists/nasreen-mohamedi), the gallery that has shown her since 2003, with the drawings and photographs this folder was read from
- [*Nasreen Mohamedi*](https://www.metmuseum.org/exhibitions/listings/2016/nasreen-mohamedi), the 2016 retrospective at the Met Breuer, and [*Of Calligraphic Lines and Radiant Light*](https://metmuseum.org/articles/nasreen-mohamedi), the museum's essay on her sources
- [*Nasreen Mohamedi: Waiting Is a Part of Intense Living*](https://www.museoreinasofia.es/en/exhibitions/nasreen-mohamedi), the Reina Sofía's 2015 exhibition
- [*Nasreen Mohamedi*](https://www.tate.org.uk/whats-on/tate-liverpool/nasreen-mohamedi) at Tate Liverpool, 2014
- [Nasreen Mohamedi at the Met Breuer](https://brooklynrail.org/2016/05/artseen/nasreen-mohamedi/), a review in the Brooklyn Rail that reads the 1970s sheets closely
- [*the grid, unplugged*](https://www.talwargallery.com/exhibitions/nasreen-mohamedi6), Talwar Gallery's exhibition of the 1970s sheets in 2008 and 2009, with the drawing `Strands` was measured from
- [*Lines among Lines*](https://www.talwargallery.com/exhibitions/nasreen-mohamedi4), the Drawing Center's exhibition of 2005, on the gallery's site, with four sheets of the 1980s eleven inches by fourteen
- [Holland Cotter on *the grid, unplugged*](https://www.talwargallery.com/news/the-new-york-times15), his review in the New York Times of October 30, 2008, as the gallery reprints it
- [*A Question Still Hanging at the Met Breuer: Why?*](https://www.talwargallery.com/news/the-new-york-times25), Holland Cotter's review in the New York Times of March 2, 2016, as the gallery reprints it, with the sentence on her last drawings
- [Joshua Mack's review of the retrospective](https://artreview.com/september-2016-review-nasreen-mohamedi/) in ArtReview, September 2016

### About these homages

This is a homage after Nasreen Mohamedi, made for learning. It isn't a reproduction of a specific work, and it isn't affiliated with or endorsed by the artist or her estate.
