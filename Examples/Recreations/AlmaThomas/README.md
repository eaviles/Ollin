#### <sup>[Ollin](../../../README.md) → [Examples](../../README.md) → [Recreations](../README.md) → Alma Thomas</sup>

---

## Alma Thomas

| [![Columns](https://media.ollin.art/examples/Recreations/AlmaThomas/Columns/still-640.jpg?v=8af7f837)](Columns/) | [![GrassyMelodicChant](https://media.ollin.art/examples/Recreations/AlmaThomas/GrassyMelodicChant/still-640.jpg?v=1497deb4)](GrassyMelodicChant/) | [![RedAzaleas](https://media.ollin.art/examples/Recreations/AlmaThomas/RedAzaleas/still-640.jpg?v=5e94d713)](RedAzaleas/) | [![Rings](https://media.ollin.art/examples/Recreations/AlmaThomas/Rings/still-640.jpg?v=4b78273d)](Rings/) |
|---|---|---|---|
| [Columns](Columns/) | [GrassyMelodicChant](GrassyMelodicChant/) | [RedAzaleas](RedAzaleas/) | [Rings](Rings/) |

| Born | Died | Wing |
|---|---|---|
| Columbus, Georgia, 1891 | Washington, 1978 | [Color](../README.md#color) |

### Her life

**Alma Woodsey Thomas** found her painting at seventy-four and made it in the twelve years she had left. Her family moved to Washington in 1907, and she stayed. In 1924 she was the first graduate of Howard University's art department, and from that year until 1960 she taught art at Shaw Junior High School, thirty-five years in one school, painting on the side, taking a master's degree from Columbia in 1934 and classes at American University in the 1950s. She retired in 1960 and painted seriously for the first time. When Howard offered her a retrospective in 1966 she looked for something new to show, and found it in the light through the holly tree outside her window and the flower beds along the streets of her neighborhood: the patches of color the eye takes in when it does not settle on one thing.

### What she made

The mark she arrived at was one stroke of a flat brush, laid down and lifted, then the next one a little way on, the primed canvas left showing between them. She ruled the canvas first, in pencil, into the circles or the columns the strokes would follow, and laid one color down each row. In *Resurrection* (1966) the strokes go around a core in rings, green, blue, violet, red, orange and out into yellow. From 1969 the Apollo flights gave her titles and pictures: *Snoopy Sees Earth Wrapped in Sunset* (1970) fills a disc with columns of red and orange strokes and a seam of yellow, the earth seen from the lunar module, and *The Eclipse* (1970), the last of her Space series, sets a dark core up and to the right of the canvas with the rings running off its edges, after the total solar eclipse she saw over Washington on March 7, 1970. The vertical mosaics followed: *Earth Sermon: Beauty, Love and Peace* (1971), columns of one color after another the height of the canvas; *Red Roses Sonata* (1972), all reds; *Mars Dust* (1972), red strokes on a dark ground; *Starry Night and the Astronauts* (1972), blues with a patch of red, orange and yellow up at one corner. She said the color was the point. "Through color, I have sought to concentrate on beauty and happiness, rather than on man's inhumanity to man." And, of the streaks of color seen from an airplane she had never flown in: "Color is life, and light is the mother of color."

In 1972, at eighty, she was the first Black woman with a solo exhibition at the Whitney Museum of American Art, and the Corcoran Gallery of Art gave her a retrospective the same year. She died in Washington in 1978. In 2014 *Resurrection* entered the White House collection, the first work by an African American woman to do so, and was hung in the Old Family Dining Room in 2015. *Alma W. Thomas: Everything Is Beautiful*, the retrospective organized by the Chrysler Museum of Art and The Columbus Museum, traveled from Norfolk to the Phillips Collection in Washington, the Frist in Nashville, and Columbus, Georgia, in 2021 and 2022.

**"Red Azaleas Singing and Dancing Rock and Roll Music" (1976)** is the largest painting of her career. It is three canvases side by side, a little over thirteen feet across, one red on white. The Smithsonian American Art Museum holds it. Three canvases, the museum says, let her reach that size from a small kitchen studio as her health declined. The ruled columns are gone. The museum's conservators write that after health problems in 1974 her series "evolved to a free interplay of shapes and forms like wedges and curves". She called the irregular shapes her "hieroglyphs". At the left the red marks are packed so close that the white is a net of thin lines. Toward the right they come apart, until single marks stand in open white. Measured on the museum's picture, red covers about six tenths of the left edge, half of the middle, and a quarter of the right edge. A mark stays about the same size all the way across. She said of it: "Do you see that painting? Look at it move. That's energy and I'm the one who put it there."

**"Grassy Melodic Chant" (1976)** is also at the Smithsonian American Art Museum. It is one green laid in pieces like a pavement, with the white of the canvas left as the joints. Melissa Ho, a curator there, says of these late paintings that it is "like there's tiny pieces of tile being placed together". In eight places the pavement turns into a whorl: a small web of spokes and rings, and beside it two or three long curved blades. Going down the canvas, the blades stand to the left of their web, then the right, then the left. Away from the whorls the stones lie every way. Counted on the museum's picture, as many lie across a whorl's circles as along them, so there are no rows. Green covers about four fifths of the canvas, and a joint is about an eighth as wide as a stone.

### Rebuilding her work

The rule of her first years is one mark repeated. `Rings` and `Columns` are built on the brush that repeats a mark along a path. A ring or a column is one path, the stroke is its stamp, and the ground between the strokes is the spacing. The late paintings have no ruled rows, so `RedAzaleas` and `GrassyMelodicChant` start from the ground instead. The canvas is divided first, each mark is given its own piece of it, and the white is what the mark leaves of that piece.

- [**Rings**](Rings/): the concentric paintings, after *Resurrection* and *The Eclipse*.

  A core sits on the canvas, and around it every row of strokes is one circle stroked with a brush whose tip is a block of paint, stamped along the circle at even steps of one length and a gap and turned to follow it, with a thread of ground between one row and the next. The colors go around the spectrum from the core outward, each taking a dealt number of rows, and the last goes on in rings until it fills the corners. The picture is painted stroke by stroke from the core out over two thirds of the cycle, holds, and is taken back the way it came. `look` picks the painting; `dabLength`, `dabWidth`, `gap`, `channel`, `jitter`, `tilt` and `seconds` are the rest of the controls, and the seed deals the core's place, the rows, the tones and the hand. An original Ollin interpretation written from the paintings; there is no code to port, the work is acrylic on canvas.

  ```sh
  swift run Example-Recreations-AlmaThomas-Rings
  ```

  The painting back as the blocks of paint, every stroke its own closed outline centered on its circle:

  ```sh
  swift run Example-Recreations-AlmaThomas-Rings --seed 2 --param look=eclipse --export-svg eclipse.svg --frame 1350
  ```

- [**Columns**](Columns/): the vertical mosaics, after *Snoopy Sees Earth Wrapped in Sunset*, *Earth Sermon*, *Mars Dust* and *Starry Night and the Astronauts*.

  The canvas is ruled into columns, each one line stroked with the same brush down it, every column starting at its own height so the strokes of neighbors never line up. `sunset` fills a disc, red on one side and orange on the other with a seam of yellow between, on a field of orange; `sermon` runs bands of one color after another the height of the canvas; `marsDust` stands red strokes on a dark ground; `starryNight` fills the canvas with blues and a patch of warm strokes up at one corner. Painted column after column from the left, held, and taken back. The controls are the same as the rings', and the seed deals the bands, their colors and tones, each column's start and the hand. An original Ollin interpretation written from the paintings.

  ```sh
  swift run Example-Recreations-AlmaThomas-Columns
  ```

  The bands as blocks, every stroke centered on its column:

  ```sh
  swift run Example-Recreations-AlmaThomas-Columns --seed 2 --param look=sermon --export-svg sermon.svg --frame 1080
  ```

- [**RedAzaleas**](RedAzaleas/): three canvases of red marks that dance in place, after Thomas's *Red Azaleas Singing and Dancing Rock and Roll Music* (1976).

  Marks are scattered with a spacing that grows toward the right, and each owns the ground nearer to it than to any other mark. A mark is a block, a bar, a wedge, or a curved comma of one brush, cut where it would leave its own ground. So packed marks press into the shape of their ground, and loose marks keep the shape the brush gave them. Then every mark dances in place on the beat, and only inside its own ground. The packed marks at the left can only tremble, the loose marks at the right step and turn, and no two marks ever touch. Eight bars make the loop. `loosen` says how far the marks come apart (0 packs all three canvases), and `swing` how far a mark moves (0 is the still painting). `size`, `channel`, and `ragged` are the mark, the white between packed marks, and the brush's edge, and `tempo` is the beats a minute. The seed deals the marks, and a click deals the next painting. An original Ollin interpretation written from the museum's picture of the painting. The share of red from left to right, the size of a mark, and the white between marks were measured there.

  ```sh
  swift run Example-Recreations-AlmaThomas-RedAzaleas
  ```

  One lap of the dance, eight bars:

  ```sh
  swift run Example-Recreations-AlmaThomas-RedAzaleas --export-loop azaleas.mp4
  ```

  The still painting, packed across all three canvases:

  ```sh
  swift run Example-Recreations-AlmaThomas-RedAzaleas --param swing=0 --param loosen=0 --export packed.png
  ```

- [**GrassyMelodicChant**](GrassyMelodicChant/): a green pavement with eight whorls, laid stone by stone, after Thomas's *Grassy Melodic Chant* (1976).

  `whorls` centers are spread over the canvas. Around each one the ground is cut into a small web of wedges and rings, with `blades` long curved bands beside it. The bands stand on the left of one whorl and the right of the next, going down the canvas. The rest of the canvas is divided into patches a few stones across. Each patch is cut in two across its longer way, and each part again, until a part is the size of a `stone`. Every piece is then drawn in from its cut by half of `joint`, which leaves the white. The pavement is laid stone by stone, the whorls coming in one after another from the top like the voices of a round. Then it holds, and is taken up the way it came. `drift` is how far the edges of the patches wander, `ragged` the brush's edge, and `seconds` the lap. The seed deals the whorls and the cuts, and a click deals the next pavement. An original Ollin interpretation read off the museum's picture of the painting. No statement of a rule for it was found.

  ```sh
  swift run Example-Recreations-AlmaThomas-GrassyMelodicChant
  ```

  Twelve whorls and no blades, as the stones' outlines:

  ```sh
  swift run Example-Recreations-AlmaThomas-GrassyMelodicChant --seed 3 --param whorls=12 --param blades=0 --export-svg webs.svg --frame 1000
  ```

### Further reading

- [Alma Thomas at the Smithsonian American Art Museum](https://americanart.si.edu/artist/alma-thomas-4778), the largest holding of her work, with [*The Eclipse*](https://americanart.si.edu/artwork/eclipse-24007) and [*Snoopy Sees Earth Wrapped in Sunset*](https://americanart.si.edu/artwork/snoopy-sees-earth-wrapped-sunset-24020), both gifts of the artist
- [*Starry Night and the Astronauts*](https://www.artic.edu/artworks/129884/starry-night-and-the-astronauts) at the Art Institute of Chicago, with the museum's reading of the strokes and the ground between them
- [*Red Roses Sonata*](https://www.metmuseum.org/art/collection/search/632918) at The Metropolitan Museum of Art
- [*Resurrection* at the White House](https://www.whitehousehistory.org/resurrection-by-alma-thomas), from the White House Historical Association
- [*Alma W. Thomas: Everything Is Beautiful*](https://chrysler.org/exhibition/alma-thomas/), the 2021 to 2022 retrospective, at the Chrysler Museum of Art, and [at the Phillips Collection](https://www.phillipscollection.org/event/2021-10-30-exhibition-alma-thomas)
- [Alma Thomas on Wikipedia](https://en.wikipedia.org/wiki/Alma_Thomas)
- [*Red Azaleas Singing and Dancing Rock and Roll Music*](https://americanart.si.edu/artwork/red-azaleas-singing-and-dancing-rock-and-roll-music-24017) and [*Grassy Melodic Chant*](https://americanart.si.edu/artwork/grassy-melodic-chant-24010) at the Smithsonian American Art Museum, both bequests of the artist
- [Using Science to Uncover Secrets of Alma Thomas](https://americanart.si.edu/blog/alma-thomas-conservation), the museum's conservators on her underdrawings and on how the late work changed
- [Dancing While Designing: A Behind-the-Scenes Look at Alma Thomas's Working Methods](https://americanart.si.edu/blog/alma-thomas-composing-colors), the curator Melissa Ho on the late paintings and music
- [Music and Nature](https://www.denverartmuseum.org/en/composing-color-exhibition-guide-music-nature), the gallery guide to *Composing Color: Paintings by Alma Thomas* at the Denver Art Museum

### About these homages

This is a homage after Alma Thomas, made for learning. It isn't a reproduction of a specific work, and it isn't affiliated with or endorsed by the artist or her estate.
