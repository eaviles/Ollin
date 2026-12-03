#### <sup>[Ollin](../../../README.md) → [Examples](../../README.md) → [Recreations](../README.md) → Bridget Riley</sup>

---

## Bridget Riley

| [![Cataract3](https://media.ollin.art/examples/Recreations/BridgetRiley/Cataract3/still-640.jpg?v=c525262a)](Cataract3/) | [![Current](https://media.ollin.art/examples/Recreations/BridgetRiley/Current/still-640.jpg?v=cd24d5a9)](Current/) | [![Fragment3](https://media.ollin.art/examples/Recreations/BridgetRiley/Fragment3/still-640.jpg?v=bf51efdf)](Fragment3/) | [![MovementInSquares](https://media.ollin.art/examples/Recreations/BridgetRiley/MovementInSquares/still-640.jpg?v=d6339179)](MovementInSquares/) |
|---|---|---|---|
| [Cataract3](Cataract3/) | [Current](Current/) | [Fragment3](Fragment3/) | [MovementInSquares](MovementInSquares/) |

| Born | Lives in | Wing |
|---|---|---|
| London, 1931 | London | [Perception](../README.md#perception) |

### Her life

**Bridget Riley** is a British painter and a central figure of **Op art**, a label she has always resisted. She was born in Norwood, London. During the war she lived in Cornwall with her mother and sister. School was patchy, and her mother encouraged her to look closely at water, plants, and rocks. She studied at Goldsmiths College from 1949 to 1952 and at the Royal College of Art from 1952 to 1955. Then she taught children, taught in art schools, and worked for an advertising agency.

In 1959 she copied Georges Seurat's *Bridge at Courbevoie* from a reproduction, following his thinking more than his method. She has called that copy pivotal in her change from figurative painting to abstract painting. *Movement in Squares* came in 1961. She drew it without a pause, she wrote later, and then painted every other space black. Her first solo show was at Gallery One in London in the spring of 1962.

She is best known for her black-and-white work of the 1960s, in which precise geometry produces vivid optical movement and shimmer. In 1965 her work was shown in MoMA's landmark exhibition *The Responsive Eye*, which brought Op art to international attention. A detail of *Current* was on the cover of the catalog. Her paintings were also copied onto fabrics that filled shop windows in New York, and that distressed her.

Color came by steps: grays first, colored grays from 1965, and color in its own right from 1967. In 1968 she represented Great Britain at the Venice Biennale and won its International Prize for Painting. After a trip to Egypt around 1980 she began a series of stripe paintings in colors she had seen in the tombs there. Wall paintings followed, and *Messengers* (2019) is painted straight onto a wall of the National Gallery in London.

### What she made

She works each painting out in studies first: pencil and gouache on paper, bands of painted paper cut and moved around, and then a cartoon at full size. Assistants paint the final canvas, as they have since 1961. She compares the diagrams they follow to a musical score. That is not a wish for a machine's finish. "I want my works to be perceived as made things," she has said.

The **"Fragments" (1965)** are a series of seven black-and-white screenprints on **Plexiglas**, printed at Kelpra Studio, London, and published by the Robert Fraser Gallery. She chose them from images that had turned up while she prepared paintings and had stayed, in her words, "fragments of a theme". *Fragment 3* is a field of bands bent into chevrons, and it is the one recreated here. **"Current" (1964)** is one of her best-known black-and-white paintings. The whole board is filled with closely spaced lines that run from top to bottom and undulate. The waves tighten in a band just above the middle, so the surface seems to ripple.

**"Movement in Squares" (1961)** is a checkerboard of black and white, twelve rows high. The Arts Council Collection, which holds it, says she sees it as the beginning of her breakthrough into abstraction. Every square keeps its height, and only the widths change. The first columns from the left are whole squares. Then each column is a little narrower than the last, down to two slivers a sixteenth of a square wide. They sit about two thirds of the way across. Past them the columns widen again, and the board ends before they are whole. The flat surface seems to fold along the slivers. The Arts Council acquired the painting in 1962 from her first solo show.

**"Cataract 3" (1967)** is from the year color arrived in its own right. Wavy bands cross the canvas from side to side, about 87 of them. Each band is two stripes on white, a warm one over a cool one. Every edge is the same wave, and each band is slipped a little to the right of the one above. So the stripes swell and pinch, and the pinches line up into diagonals. At the top and bottom the two stripes are grays. Toward a zone below the middle they turn, a step at a time, into a red and a turquoise. "When colours are twisted along the rise and fall of a curve, their juxtapositions change continually," she has said. The painting was shown at the Venice Biennale in 1968 and belongs to the British Council Collection.

### Rebuilding her work

Each of these works is one unit repeated across the surface with a small change from one to the next. The unit is a band bent at a new angle, a wave whose length tightens, a square that narrows, or a pair of grays that takes on color. A sketch states that as a rule for the unit and a rule for the change. Then it can let the surface move, slowly, which the originals only seem to do.

- [**Fragment 3**](Fragment3/): a field of black-and-white chevron stripes (horizontal bands bent into a zigzag), after Riley's *Fragment 3* (1965).

  ```sh
  swift run Example-Recreations-BridgetRiley-Fragment3
  ```

- [**Current**](Current/): a board of black lines that run from top to bottom and undulate, after Riley's *Current* (1964).

  The whole picture is one curve, repeated across the canvas at a constant step, with every other gap filled black. The curve swings the same distance all the way down, and only its waves change length. They travel down the lines, slowly through the band where they are tight. `tightening` is how many times shorter the waves are in the band, and `band` is where the band sits. `onset` and `release` are how quickly the waves shorten above it and lengthen below it. This is an original interpretation. The step, the swing, the four waves, and the place of the band were measured from two pictures of the painting. A formula stands in for the curve she drew by hand. Tate's technical study found the same method in *Fall*, painted the year before: one curve, cut as a template and traced again and again.

  ```sh
  swift run Example-Recreations-BridgetRiley-Current
  swift run Example-Recreations-BridgetRiley-Current --param tightening=1
  swift run Example-Recreations-BridgetRiley-Current --export-svg current.svg
  ```

- [**Movement in Squares**](MovementInSquares/): a checkerboard whose columns narrow to a fold and widen again, after Riley's *Movement in Squares* (1961).

  Twelve rows of squares keep their height while thirty-one columns change their width. The squares travel from left to right. They come in whole, are pressed thin at the fold, and open again on the far side, and the fold stays where it is. `squeeze` goes from a plain checkerboard at 0 to the painting's widths at 1. `fold` moves the fold across the board, and `rows` sets how many rows share the height. This is an original interpretation, written from her own account of drawing the squares and from the Arts Council Collection's picture of the painting. The widths are measured from that picture, in sixteenths of a square.

  ```sh
  swift run Example-Recreations-BridgetRiley-MovementInSquares
  swift run Example-Recreations-BridgetRiley-MovementInSquares --param squeeze=0.5
  swift run Example-Recreations-BridgetRiley-MovementInSquares --export-svg squares.svg
  ```

- [**Cataract 3**](Cataract3/): wavy bands of paired colors that pass from gray into red and turquoise, after Riley's *Cataract 3* (1967).

  Every edge is one wave, copied down the canvas and slipped a little sideways each time, which makes the stripes swell and pinch. The bands climb a scale of eighteen pairs of colors in clusters of three, from two grays to a red and a turquoise. The waves stay still and the color travels down through them, out at the bottom and back in at the top. `color` at 0 leaves only the grays, `slip` at 0 takes the pinch away, and `swing` is the height of the wave. This is an original interpretation, written from her own words on the series and from the picture in the Yale catalog. The wave, the pairs of colors, and their order are measured from that picture.

  ```sh
  swift run Example-Recreations-BridgetRiley-Cataract3
  swift run Example-Recreations-BridgetRiley-Cataract3 --param color=0
  swift run Example-Recreations-BridgetRiley-Cataract3 --export-loop cataract.mp4
  ```

### Further reading

- [Bridget Riley on Wikipedia](https://en.wikipedia.org/wiki/Bridget_Riley)
- [*Untitled (Fragment 3)* from *Fragments*, 1965 (MoMA)](https://www.moma.org/collection/works/459901), the print recreated here
- [The whole *Fragments* series, 1965 (MoMA)](https://www.moma.org/collection/works/series/467447)
- [*Current*, 1964 (MoMA)](https://www.moma.org/collection/works/79998)
- [Bridget Riley at Tate](https://www.tate.org.uk/art/artists/bridget-riley-1845), a short biography and the seven *Fragments*
- [*Bridget Riley: Perceptual Abstraction*](https://bridget-riley.publications.britishart.yale.edu/), the Yale Center for British Art's 2022 catalog, free to read, with an entry on [*Current*](https://bridget-riley.publications.britishart.yale.edu/catalogue/10/) and a note on how the paintings are made
- [Yale's essay on her prints](https://britishart.yale.edu/printmaking-precision), on the *Fragments*, Kelpra Studio, and printing on Plexiglas, with her own note on the series
- [Tate Papers no. 39](https://www.tate.org.uk/research/tate-papers/39/a-technical-study-into-bridget-rileys-paintings-fall-and-hesitate), a technical study of two early paintings: the materials, the assistants, the first show, and the steps from gray to color
- ["At the End of My Pencil"](https://www.lrb.co.uk/the-paper/v31/n19/bridget-riley/at-the-end-of-my-pencil), her own essay on drawing (London Review of Books, 2009)
- [A conversation with Paul Moorhouse](https://christchurchartgallery.org.nz/bulletin/188/in-the-studio) (Christchurch Art Gallery, 2017), on the copy after Seurat
- [Bridget Riley at David Zwirner](https://www.davidzwirner.com/artists/bridget-riley), with her schools, the Venice prize, and her honors
- [An interview in the Financial Times](https://maxhetzler.com/application/files/1717/6253/3578/BR_FT_71125.pdf) (November 2025), on Cornwall and on the diagrams her assistants follow
- [Art Fund's note on *Winter Palace*](https://artfund.org/our-purpose/art-funded-by-you/winter-palace), one of the stripe paintings that followed the trip to Egypt
- [*Messengers*](https://www.nationalgallery.org.uk/paintings/bridget-riley-messengers) at the National Gallery, London
- [*Movement in Squares*, 1961 (Arts Council Collection)](https://artscouncilcollection.org.uk/artwork/movement-squares), the record, with a note on how the squares change
- [A conservator's view of *Movement in Squares*](https://artscouncilcollection.org.uk/explore/blog/conservators-view-movement-squares-bridget-riley) (Arts Council Collection, 2019), on cleaning the painting and on what is not known about its paint
- [*Movement in Squares* at the Hayward Gallery](https://artsandculture.google.com/asset/movement-in-squares-bridget-riley/5gGo7raKbm-NtQ), a larger picture of the painting
- [*Cataract 3*, 1967](https://bridget-riley.publications.britishart.yale.edu/catalogue/32/) in the Yale catalog, with her own words on color along a curve, and a [scale study for the series](https://bridget-riley.publications.britishart.yale.edu/catalogue/33/)
- [*Cataract 3* at David Zwirner](https://www.davidzwirner.com/artworks/bridget-riley-cataract-3-15d1d), a second picture of the painting

### About these homages

These are homages after Bridget Riley, made for learning. They aren't reproductions of specific works, and they aren't affiliated with or endorsed by the artist.
