#### <sup>[Ollin](../../../README.md) → [Examples](../../README.md) → [Recreations](../README.md) → Waldemar Cordeiro</sup>

---

## Waldemar Cordeiro

| [![Derivadas](https://media.ollin.art/examples/Recreations/WaldemarCordeiro/Derivadas/still-640.jpg?v=f5a0cbe2)](Derivadas/) | [![EspiralDeArquimedes](https://media.ollin.art/examples/Recreations/WaldemarCordeiro/EspiralDeArquimedes/still-640.jpg?v=06198d99)](EspiralDeArquimedes/) | [![Gente](https://media.ollin.art/examples/Recreations/WaldemarCordeiro/Gente/still-640.jpg?v=f842578c)](Gente/) | [![IdeiaVisivel](https://media.ollin.art/examples/Recreations/WaldemarCordeiro/IdeiaVisivel/still-640.jpg?v=1f14b483)](IdeiaVisivel/) |
|---|---|---|---|
| [Derivadas](Derivadas/) | [EspiralDeArquimedes](EspiralDeArquimedes/) | [Gente](Gente/) | [IdeiaVisivel](IdeiaVisivel/) |

| Born | Died | Wing |
|---|---|---|
| Rome, 1925 | São Paulo, 1973 | [Signs and letters](../README.md#signs-and-letters) |

### His life

**Waldemar Cordeiro** made the first computer art in Brazil, and came to it from the front of a movement that had already treated art as a matter of numbers. He was born in Rome to a Brazilian father and an Italian mother, studied at the Accademia di Belle Arti there, and settled in São Paulo in 1948. In 1952 he handed out the manifesto of the Ruptura group at its first exhibition: art was to be made from its own elements, ordered by rule, and not copied from nature. That was Brazilian Concrete art, and he was its theorist and its polemicist. From 1950 until his death he also worked as a landscape architect, on more than 150 gardens, parks and plans.

### What he made

**"Desenvolvimento óptico da espiral de Arquimedes" (1952)** hung in the first Ruptura exhibition, at the Museu de Arte Moderna de São Paulo. It is enamel on plywood, 71 by 60.5 centimeters, and is in a private collection. A spiral of Archimedes is the curve a point draws when it turns about a center and moves away from it at one steady pace. Cordeiro painted a part of that curve as a red band and left the drawing that finds it on the panel around it. In 2022 the museum went back to the exhibition, with Heloisa Espada and Yuri Quevedo as curators. Espada describes circles and half circles "drawn with very thin lines, made with a compass and a ruling pen". A yellow disk sits at the foot of the circles. Quevedo reads the spiral as that disk's path, "the trajectory described by this central point that navigates from the inside to the outside". The painting, he writes, makes evident "the stages of its development".

**"Idéia visível" (1956)** carries a title he gave to several works from 1956 on, paintings and a work engraved in clear acrylic among them. In 1959 he wrote that all art holds an idea, and that only Concrete art makes the idea visible "in a clear and rational manner". The one in the Adolpho Leirner Collection at the Museum of Fine Arts, Houston, is black lines on white. It is industrial latex paint on a plywood panel a meter square. The museum calls it "a visual ideogram featuring the progressive repetition of vanishing lines that play with the viewer's perception". There are twenty-one lines. Each starts on the edge of the panel and stops on a line that was already there. So the picture keeps the order it was drawn in.

In the 1960s he let the world back in. The Popcretos of 1964 joined the order of Concrete painting to things taken from everyday life. In 1968 the physicist and critic Mário Schenberg introduced him to Giorgio Moscati, a physicist at the University of São Paulo, and Cordeiro told him at once what he wanted: to use the computer to make art. They began by trading books and papers and visiting laboratories, and only then wrote a program. The first was *Beabá*, a generator of six-letter words that sound like Portuguese. The second was *Derivadas de uma imagem* (1969). Cordeiro insisted, Moscati remembered, on a picture with strong human content for "a cold, calculating machine" to transform. He chose a Valentine's Day poster of a young couple and read it by hand into 10,976 numbers from 0 to 6. Moscati asked which transformation a scientist uses most and answered himself: the derivative. The IBM 360/44 of the Physics Department printed the picture as characters on its line printer, then its derivative, then the derivative of that, and the third. The critic Jonathan Benthall saw the sheets in 1970 and wrote that they seemed interested in the line between legibility and illegibility.

He called the field *arteônica*, electronic art, and in 1971 organized an international exhibition of it at the Fundação Armando Alvares Penteado in São Paulo. He argued that electronic means could carry art to a country of vast distances before the roads did. At the Universidade Estadual de Campinas he set up a center for processing images, and there, with Raul Fernando Dada and J. Soares Sobrinho, he made *Gente* (1972-1973), a crowd in the Praça da Sé printed on continuous-form paper at several degrees of contrast. *A mulher que não é B.B.* (1971) set a photograph of a Vietnamese girl, a victim of the war, against the name of Brigitte Bardot, whose visit had been a sensation in Brazil, and printed it with the machine choosing a share of the points at random. He died in São Paulo in June 1973, at 48. His daughter Analivia Cordeiro carried the work on: her *M3x3* of 1973 is one of the first dances choreographed with a computer.

### Rebuilding his work

His procedures are exact and still open, the painter's as much as the programmer's. The two paintings can be made again with a compass and a ruler. One is a spiral that moves out one step for each twelfth of a turn. The other is a set of lines that each run until they meet one already there. The two computer pieces are a line or two of arithmetic on a photograph read into a grid of levels. One takes the difference between neighbors, and the other multiplies each level and holds it at the darkest. Each turns a photograph into something between a picture and a text.

- [**EspiralDeArquimedes**](EspiralDeArquimedes/): a spiral and the ruled circles that find it, after Cordeiro's *Desenvolvimento óptico da espiral de Arquimedes* (1952).

  One lap opens on the finished painting, clears the ground, and rules the thin circles again. Then a yellow disk sets out along the ends of the green arcs, and the red band is its track. `divisions` is how many parts a turn is cut into, twelve in the painting, and the spiral moves out one step for each. `turns` is how long the journey is. `construction` fades the thin circles, and at 0 only the band and the disk are left. An original Ollin interpretation written from the estate's picture of the painting and the curators' accounts of it. Every measure was read off that picture.

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-EspiralDeArquimedes
  ```

  The whole drawing as strokes, every circle and the band:

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-EspiralDeArquimedes --frame 0 --export-svg espiral.svg
  ```

  One whole lap, which loops exactly:

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-EspiralDeArquimedes --export-loop espiral.mp4
  ```

- [**IdeiaVisivel**](IdeiaVisivel/): twenty-one straight lines, each stopped by one drawn before it, after Cordeiro's *Idéia visível* (1956).

  A level line goes across the middle first. Then pairs of lines come in from the two sides, each pair steeper than the last. Every line runs until it meets one already drawn, and the lower half is the upper half turned half a turn. `pairs` is how many pairs each half holds, five in the painting. `turn` is how much steeper each pair is than the one before, and `axisStep` how far apart the pairs cross the middle. Turn `stopsAtLines` off and every line runs from edge to edge, which shows what the stopping does. An original Ollin interpretation. The stopping rule and the measures were read off the museum's picture. The painting's own lines were ruled by hand, and their ends sit a median of 1.5 percent of the side from this regular figure.

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-IdeiaVisivel
  ```

  The twenty-one lines for a pen:

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-IdeiaVisivel --frame 0 --export-svg ideia.svg
  ```

  Every line run from edge to edge, the figure the stopping cuts:

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-IdeiaVisivel --param stopsAtLines=false
  ```

- [**Derivadas**](Derivadas/): after *Derivadas de uma imagem* (1969, with Giorgio Moscati).

  A bundled photograph is cut into 98 by 112 blocks, each block's mean tone becomes a level from 0 to 6, and the levels are printed as characters whose ink rises with the level, the darkest struck two and three times on one place. The derivative is taken point by point, the larger of the differences from the left and from above, and taken again: four sheets, degree zero to three, printed a line at a time and fed out of the printer one after another. The cells keep the printer's proportion, so the picture stretches as theirs did. `picture`, `sheets`, `linesPerSecond` and `hold` are the controls. An original Ollin interpretation written from the sheets and from Moscati's description; the 1969 program is known here only through that description.

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-Derivadas
  ```

  One sheet back as the glyphs the printer struck, one outline per strike:

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-Derivadas --param sheets=one --frame 420 --export-svg grau-um.svg
  ```

- [**Gente**](Gente/): after *Gente* (1972-1973).

  A crowd before a wrestler at an arena in Querétaro, read into 100 by 160 levels and printed four times on continuous-form paper, sprocket holes down the edges and a colophon typed under it, at degrees of contrast 1, 2, 4 and 6: every level multiplied by the degree and held at the darkest, so the lightest points stay white and the rest sinks into struck black. The view steps in toward one place until the characters read, and back out until the picture does, one sheet at a time. `picture`, `seconds`, `closest`, `focusX` and `focusY` are the controls. An original Ollin interpretation written from the sheets.

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-Gente
  ```

  The four sheets back as outlines, taken while the view is out:

  ```sh
  swift run Example-Recreations-WaldemarCordeiro-Gente --frame 30 --export-svg gente.svg
  ```

### Further reading

- [Waldemar Cordeiro on Wikipedia](https://en.wikipedia.org/wiki/Waldemar_Cordeiro)
- [*A Arteônica de Waldemar Cordeiro*](https://www.visgraf.impa.br/Gallery/waldemar/), the online edition of the 1993 exhibition in Recife, with the sheets of *Derivadas*, *Gente*, *Retrato de Fabiana* and *Pirambu*, and Cordeiro's own texts
- [Giorgio Moscati's account of *Derivadas de uma imagem*](https://www.visgraf.impa.br/Gallery/waldemar/moscati/derivad_.htm), the grid, the seven levels, the overprinted lines, and the derivative, from the man who wrote the program (in Portuguese)
- [*Derivadas de uma Imagem: Transformação em Grau 1*](https://collections.vam.ac.uk/item/O1426285/derivadas-de-uma-imagem-transformacao-print-waldemar-cordeiro/) at the V&A
- [Waldemar Cordeiro's pioneering computer art at Luciana Brito Galeria](https://www.newcitybrazil.com/2025/11/28/waldemar-cordeiros-pioneering-computer-art-at-luciana-brito-galeria/), Newcity Brazil on the 2025 exhibition, with *Gente Grau 2* reproduced
- [Pioneers of Brazilian computer art](https://www.acervosdigitais.fau.usp.br/pioneiros-na-arte-computacional-brasileira/), FAU-USP's page on Waldemar and Analivia Cordeiro (in Portuguese)
- [*Ruptura and the group: abstraction and concrete art, 70 years*](https://mam.org.br/wp-content/uploads/2022/11/ruptura-catalogo-ingles-2022-07-26.pdf), the catalog of the 2022 exhibition at the Museu de Arte Moderna de São Paulo, with Heloisa Espada and Yuri Quevedo on the spiral painting and its place in the 1952 show (a PDF)
- [Concrete Art on the estate's site](https://www.waldemarcordeiro.com/concrete), pictures of the paintings of 1949 to 1958 and his 1959 text on Concrete art, in Portuguese and English
- [*Idéia visível* (1956) on Google Arts & Culture](https://artsandculture.google.com/asset/id%C3%A9ia-vis%C3%ADvel/hwGyJT6nWJvR9w), the record and a large picture from the Adolpho Leirner Collection at the Museum of Fine Arts, Houston

### About these homages

The two computer pieces do not use the photographs Cordeiro used. They read the bundled sample photographs instead, and the credit for each is in [`OllinSamplePhotos`](../../../Docs/Drawing/SamplePhotos.md). The two paintings are drawn from their rules and read no picture.

These are homages after Waldemar Cordeiro, made for learning. They aren't reproductions of specific works, and they aren't affiliated with or endorsed by the artist's estate or by Giorgio Moscati.
