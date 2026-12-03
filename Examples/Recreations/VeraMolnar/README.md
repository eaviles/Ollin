#### <sup>[Ollin](../../../README.md) → [Examples](../../README.md) → [Recreations](../README.md) → Vera Molnár</sup>

---

## Vera Molnár

| [![DesOrdres](https://media.ollin.art/examples/Recreations/VeraMolnar/DesOrdres/still-640.jpg?v=18751e3f)](DesOrdres/) | [![HommageADurer](https://media.ollin.art/examples/Recreations/VeraMolnar/HommageADurer/still-640.jpg?v=b5da0f2d)](HommageADurer/) | [![Interruptions](https://media.ollin.art/examples/Recreations/VeraMolnar/Interruptions/still-640.jpg?v=ecf815ff)](Interruptions/) | [![LettresDeMaMere](https://media.ollin.art/examples/Recreations/VeraMolnar/LettresDeMaMere/still-640.jpg?v=ef59f5dd)](LettresDeMaMere/) |
|---|---|---|---|
| [DesOrdres](DesOrdres/) | [HommageADurer](HommageADurer/) | [Interruptions](Interruptions/) | [LettresDeMaMere](LettresDeMaMere/) |

| Born | Died | Wing |
|---|---|---|
| Budapest, 1924 | Paris, 2023 | [Chance](../README.md#chance) |

### Her life

**Vera Molnár** was a Hungarian-French artist and a pioneer of generative computer art. She was among the first women to use computers in a fine-art practice.

She was born in Budapest. As a girl she drew the same sunset over Lake Balaton every evening, with a box of pastels an uncle had given her. She gave herself a rule, always take the next pastel to the right, so each picture looked like the last and was still different. She later said that rule was already a program. From 1942 to 1947 she studied painting, art history, and aesthetics at the Budapest College of Fine Arts, where she met François Molnár. They moved to Paris in 1947 and married the next year, and she lived there until she died at ninety-nine.

In Paris she painted with a few plain shapes and changed one small thing at a time. From about 1959 she worked with what she called her *machine imaginaire*: she imagined she had a computer, wrote a program for it, and carried out the steps by hand. In 1968, by her own account, she knocked at the door of the university computing center at Orsay and explained that she wanted to try to make art with a computer. She took a course in Fortran and learned to punch cards. From the late 1960s she wrote programs in Fortran and BASIC and drew the results with plotters.

Recognition came late. Her first solo show was in London in 1976, and she began to sell her work only after her husband died in 1993. In 2022, at ninety-eight, she was the oldest living artist shown at the Venice Biennale. The Centre Pompidou's retrospective opened in February 2024, less than three months after her death.

### What she made

Her programs explored simple geometric forms (squares, lines, rule-based compositions) and, above all, the tension between **order and controlled disorder**. She introduced small, deliberate amounts of randomness into rigorous grids, which she called her "1% disorder", the phrase she is best known for. "I love order but I can't stand it," she told the curator Hans Ulrich Obrist. Her way to live with both was to build an ordered structure and put in "1% of chaos".

She never left the chance to itself. She set how far a pen could stray, and of everything a program could draw she accepted, in her words, "only a very small percentage". "The computer helps," she said, "but it does not 'do', does not 'design' or 'invent' anything."

**"Lettres de ma mère" (1981 to 1990)** are pages that look like handwriting and hold no words. Her mother wrote to her from Hungary every week until she died in 1971. Molnár described the hand as part gothic, the style taught to well-educated ladies of the Habsburg monarchy, and part hysteric. Each line began "regular, severe, gothic" on the left and ended "more nervous, restless, almost hysteric". As the years passed the whole page went the same way, until "only the disorder remained". Ten years after the last letter she took them up again. "So I went on to write letters of hers to myself, on the computer of course, simulating the transition between gothic and hysteric," she wrote. She programmed them in BASIC and a plotter drew them with a pen. The Musée de Grenoble holds ten on one roll of paper four meters long, each more restless than the one before. The Victoria and Albert Museum holds a screenprint of two.

**"Hommage à Dürer" (from 1948)** starts from the magic square in Albrecht Dürer's engraving *Melencolia I* (1514). The square holds the numbers 1 to 16 in four rows of four, and every row, column, and diagonal adds up to 34. She had bought a book of Dürer's work at fifteen or sixteen, from an antiquarian in Budapest. In 1948 she joined the sixteen numbers in counting order with one line, in ink on a card eight and a half centimeters square. She kept coming back to that figure. From 1982 she made whole sheets of variations, 81, 100, 225, or 400 to a sheet. Each variation is the same sixteen points joined by one line, in an order drawn by chance. In the sheets she titled "direction chaos" the points are pushed off their places as well. In those titled "disparition" each row of figures keeps fewer segments than the row above. She also made the figure in thread, sewn through acrylic glass and strung between nails.

### Rebuilding her work

Her method is an order with a measured amount of chance let into it. A sketch can state that exactly: one rule for where every mark goes, and random numbers for what the rule leaves open. In *Interruptions* and *(Dés)Ordres* chance decides how far a mark turns and whether it is drawn at all. In the letters it decides how far each stroke runs past its line. In the homage to Dürer it decides the order in which sixteen fixed points are joined. The seed fixes the random numbers, so any variation can be drawn again.

- [**Interruptions**](Interruptions/), a field of 56 by 56 short lines, each turned about its middle and leaning toward the vertical, with patches of them left out.

  The grid is the order, and the turns and gaps are the disorder. Its numbers were measured off one plate of the series, the plotter drawing the Victoria and Albert Museum holds as E.269-2011: how many lines, how long each is, how far they lean, how many are missing, and how large the patches are. How the patches are made is the sketch's own reading of that plate. It is after Molnár, in the spirit of her *Interruptions* (1968 to 1969). **Click to recreate** a new variation.

  ```sh
  swift run Example-Recreations-VeraMolnar-Interruptions
  ```

- [**(Dés)Ordres**](DesOrdres/), after Molnár's [*(Dés)Ordres*](https://dam.org/museum/artists_ui/artists/molnar-vera/des-ordres/) (1974).

  It draws a grid of concentric squares, and each square is drawn only ~95% of the time, so the orderly nesting breaks down into disorder. The title is a pun: *désordres* (disorders) versus *des ordres* (some orders), which points to the logic within the apparent disarray. `mouseX` seeds the randomness, so moving the mouse scrubs back and forth through the patterns.

  ```sh
  swift run Example-Recreations-VeraMolnar-DesOrdres
  ```

- [**Lettres de ma mère**](LettresDeMaMere/), pages of a wordless handwriting, each line calm where it starts and restless where it ends, after Molnár's series of 1981 to 1990.

  A letter is 25 lines, and each line is one zigzag drawn across the sheet. Chance makes each stroke taller and longer than its neighbors, more toward the end of a line and more in a later letter. One lap writes three letters as a pen would, line by line, each one later in the years than the one before. `years` is how far along the last letter stands. At 0 a page is calm from end to end, and at 1 only the disorder is left. `letters` is how many a lap writes. `countered` turns the rule around: restless where a line starts, calm where it ends. The second letter in the Victoria and Albert Museum's print is like that. A click rolls the next `seed`. An original Ollin interpretation, written from her own description of the letters, which the museum's record quotes, and from pictures of the drawings. The counts of lines and strokes were measured off the museum's photograph of its print. How the restlessness is made is the sketch's own reading of those pictures.

  ```sh
  swift run Example-Recreations-VeraMolnar-LettresDeMaMere
  ```

  One letter from the middle of the years, as lines for a pen:

  ```sh
  swift run Example-Recreations-VeraMolnar-LettresDeMaMere --param letters=1 --param years=0.4 --export-svg letter.svg
  ```

  One whole lap, which loops exactly:

  ```sh
  swift run Example-Recreations-VeraMolnar-LettresDeMaMere --export-loop letters.mp4
  ```

- [**Hommage à Dürer**](HommageADurer/), a sheet of small figures, each one line through the same sixteen points in another order, after Molnár's line of 1948 and her sheets of variations of 1990.

  The sixteen points are the numbers of the magic square in Dürer's *Melencolia I*. A lap opens on a finished sheet of variations, where each figure joins the points in an order drawn by chance. The lines are taken up again, and every figure draws Dürer's own order, 1 to 16, which is her line of 1948. Then the variations are drawn once more, all at the same time. `side` is how many figures stand along a side of the sheet. At 9, 10, 15, and 20 it gives her sheets of 81, 100, 225, and 400. `chaos` pushes every point off its place, as in the sheets she titled "direction chaos". `fading` shortens the lines row by row, as in those titled "disparition". A click rolls the next `seed`. An original Ollin interpretation. The rule for the line of 1948 is the Digital Art Museum's statement of it. It was checked against the picture of that drawing in the artist's own catalog. What a variation is was read off pictures of the sheets and their titles.

  ```sh
  swift run Example-Recreations-VeraMolnar-HommageADurer
  ```

  The sheet of 400 variations, as lines for a pen:

  ```sh
  swift run Example-Recreations-VeraMolnar-HommageADurer --param side=20 --export-svg variations.svg
  ```

  Her line of 1948 alone, twelve seconds into the lap:

  ```sh
  swift run Example-Recreations-VeraMolnar-HommageADurer --param side=1 --at 12 --export-svg line.svg
  ```

### Further reading

- [Vera Molnár on Wikipedia](https://en.wikipedia.org/wiki/Vera_Moln%C3%A1r)
- Notable works and series: *Interruptions* (1968 to 1969), *(Dés)Ordres*, *Transformations*, and her studies of concentric squares.
- [*Vera Molnár: Speak to the Eye*](https://www.centrepompidou.fr/en/program/calendar/event/PA7jRZ5), the Centre Pompidou's 2024 retrospective, with a short biography
- ["Vera Molnár, aux sources du code"](https://www.centrepompidou.fr/fr/pompidou-plus/magazine/article/vera-molnar-aux-sources-du-code), the Pompidou's long portrait, in French, with the sunsets over Lake Balaton in her own words
- [Her conversation with Hans Ulrich Obrist](https://vintage.hu/wp-content/uploads/2019/03/Molnar-Vera-HUO-interview.pdf), where she tells of the rule for the pastels, the door at Orsay, and the "1% of chaos"
- [Vera Molnár at the Digital Art Museum](https://dam.org/museum/artists_ui/artists/molnar-vera/), with her own statement on the *machine imaginaire* and on method, and a page for each series
- [Her entry in the compArt database](http://dada.compart-bremen.de/item/agent/14), a chronology year by year
- [An interview at Right Click Save](https://www.rightclicksave.com/article/an-interview-with-vera-molnar) (2022), on learning Fortran and on choosing among the results
- [*Interruptions* at the Victoria and Albert Museum](https://collections.vam.ac.uk/item/O1193775/interruptions-drawing-molnar-vera/), the plate the sketch was measured from
- [The New York Times obituary](https://ropac.net/news/1609-vera-molnar-pioneer-of-computer-art-dies-at-experimenting-with-algorithms-she-began-to-employ-the/), as her gallery reprints it
- [*Letters from my Mother* at the Victoria and Albert Museum](https://collections.vam.ac.uk/item/O216188/letters-from-my-mother-print-molnar-vera/), a screenprint of two of the letters, with her own account of her mother's hand
- [*Lettres de ma mère* at the Digital Art Museum](https://dam.org/museum/artists_ui/artists/molnar-vera/lettres-a-ma-mere/), a plotter drawing of 1988 and five sheets of 1990 drawn over by hand
- [*Letter from my Mother (Study)* at the Museum of Fine Arts, Budapest](https://mfab.hu/artworks/23372), the same hand drawn with a pen in blue ink, 1988
- [*Letters of My Mother* in the SIGGRAPH art show archive](https://history.siggraph.org/artwork/vera-molnar-letters-of-my-mother/), a photograph of the roll shown in 1990
- [*Hommage à Dürer* at the Digital Art Museum](https://dam.org/museum/artists_ui/artists/molnar-vera/works_vera_molnar/hommage-a-durer/), the sheets of 400 and of 225 variations
- ["Vera Molnar, entre rigueur et transgression"](https://galerie-ba.com/en/_files/ugd/a597c1_5a6fd7c29a30430aab130387771da48b.pdf), Stéphanie Pioda's portrait of 2019, in French, as her gallery reprints it, which tells of 1948, when she first joined the numbers

### About these homages

These sketches are homages after Vera Molnár, made for learning. They are not reproductions of specific works. They are not affiliated with or endorsed by the artist or her estate.
