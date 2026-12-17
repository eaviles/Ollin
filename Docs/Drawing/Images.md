#### <sup>[Ollin](../../README.md) → [Reference](../README.md) → [Drawing](./README.md) → `Images`</sup>

---

## Images

Load a raster image and draw it onto the canvas. An image decodes once on the CPU, then uploads to the GPU the first time it is drawn. Ollin reads the formats Apple reads through ImageIO, including PNG, JPEG, HEIC, TIFF, and GIF. After the upload the image is a textured quad like any other shape. It follows the [transform stack](../Drawing/Drawing.md#translate) and composites in draw order with the rest of your drawing.

The usual pattern is to load the image in `setup()`, keep the result in a property, and draw it in `draw()`. Do it that way because decoding a file every frame is wasteful. The image keeps its GPU texture for as long as you hold it, so one load is enough.

```swift
final class Photo: Sketch {
    var photo: Image?

    override func setup() {
        photo = try? loadImage("/path/to/photo.jpg")
    }

    override func draw() {
        background(.black)
        if let photo {
            drawImage(photo, 0, 0, width, height)   // fill the canvas
        }
    }
}
```

### Contents

- [loadImage](#loadimage) - load from a path or URL, whole or smaller than the file
- [What a file becomes](#file) - which picture, its colors, its orientation, its size
- [drawImage](#drawimage) - draw at native size, scaled, or into a rectangle, by a corner or the center
- [Fitting a picture to a box](#fit) - `.stretch`, `.contain`, `.cover`
- [Part of a picture](#part) - one cell of a sprite sheet, a tile, or a frame of a strip
- [tint](#tint) - recolor and fade images as you draw them
- [imageSampling](#imagesampling) - hard square pixels when a small picture is drawn big
- [Image](#image) - the type, loading from data or a bundle, `resized`, and `cropped`
- [Pixels](#pixels) - author or sample an image pixel by pixel

<a name="loadimage"></a>

### loadImage

```swift
loadImage(_ path: String) throws -> Image
loadImage(_ url: URL) throws -> Image
loadImage(_ path: String, maxSide: Int) throws -> Image
loadImage(_ url: URL, maxSide: Int) throws -> Image
```

Decode an image file. The call throws a [`FileError`](../Core/Sketch.md#fileerror) when the file is not there (`missing`) or is not a picture (`unreadable`). Call it in `setup()` with a bare `try`: `setup()` may throw, so the sketch stops there naming the file and the reason, or write `try?` to carry on with `nil`.

```swift
photo = try? loadImage("/Users/me/Pictures/leaf.png")
```

**A picture smaller than its file.** `maxSide` loads a picture whose longer side is at most that many pixels, in the file's own proportions. The smaller picture is the one [`resized`](#image) makes of the whole file. Each of its pixels holds the light of the file's pixels under it. It is what is kept. An 8,000 by 6,000 photograph loaded at `maxSide: 2048` is 2,048 by 1,536, a fifteenth as many pixels. The whole file is decoded for a moment to make it, then let go. Use it for any photograph much larger than the canvas it is drawn on. A file already that small loads as it is, and nothing is ever enlarged. A `maxSide` under 1 is 1.

```swift
photo = try loadImage("/Users/me/Pictures/harbor.heic", maxSide: 2048)
```

`loadImage` is a shorthand for [`Image(contentsOf:maxSide:for:)`](#image), with the sketch's own [`colorOutput`](ColorOutput.md#pictures) as the `for:`. Use the initializer directly when you have raw `Data` or a bundled resource.

<a name="file"></a>

### What a file becomes

Five things are decided when a file is decoded.

- **Which picture.** A file that holds several pictures (an animated GIF, a TIFF with pages) gives its first.
- **Which way up.** The picture stands the way a viewer shows it. A camera stores a photograph the way its sensor lay, and writes beside it how to turn it. That turn or mirror is applied here. So `width` and `height` are the upright ones, and so are the subscript, the `cgImage`, and everything made from them.
- **Its colors.** They are converted to sRGB from whatever color space the file names. A photograph in Display P3, which most phones write, keeps its colors outside sRGB when the sketch [declares a canvas that shows them](ColorOutput.md#pictures). In an ordinary sketch each is the nearest sRGB color.
- **Its depth.** An 8-bit file is kept at eight bits a channel. A file with more (a 16-bit PNG or TIFF, a 10-bit HEIC, an OpenEXR) is kept in 16-bit floating point, at twice the memory. Its steps survive in a dark ramp, in a tone you stretch, and in what the subscript reads.
- **Its size.** A picture keeps the file's `width` and `height` unless you pass `maxSide`. One larger than `Image.maxSide` on a side is [drawn through a smaller copy](#image).

The transforms that hand back a new picture of marks or plates ([`dithered`](Color.md#dithering), [`pixelSorted`](PixelSorting.md), the [seam carves](SeamCarving.md), the [print separations](../Output/PrintSeparations.md)) work at eight bits in sRGB, whatever the picture holds. `resized` and `cropped` keep what it holds.

A whole picture's pixels are decoded the first time something needs them, which is the first draw or the first read through the subscript. So the first frame that shows a large photograph can take longer than the ones after it. A load that makes a smaller picture, or turns one upright, decodes when it is called.

<a name="drawimage"></a>

### drawImage

```swift
drawImage(_ image: Image, _ x: Double, _ y: Double)
drawImage(_ image: Image, corner: Vector2)
drawImage(_ image: Image, center: Vector2)
drawImage(_ image: Image, _ x: Double, _ y: Double, _ width: Double, _ height: Double)
drawImage(_ image: Image, corner: Vector2, width: Double, height: Double)
drawImage(_ image: Image, center: Vector2, width: Double, height: Double)
drawImage(_ image: Image, in rect: Rectangle)
```

Draw `image` with its top-left corner at `(x, y)`. You can also pass a `Vector2` you already hold, as `corner:` or as `center:`, the same anchor labels `drawRect` uses. The first three forms draw the image at its native pixel size. The box forms stretch it to fill a `width`×`height` box, and the [`Rectangle`](../Drawing/Geometry.md#rectangle) form does the same with a value you can pass around.

```swift
drawImage(logo, 40, 40)                       // native size, top-left at (40, 40)
drawImage(logo, 40, 40, 200, 200)             // scaled into a 200×200 box
drawImage(sprite, center: position)           // native size, its middle on the point
drawImage(logo, center: c, width: 200, height: 200)
```

The image follows the transform stack, so `translate` / `rotate` / `scale` move and warp it. The pivot is wherever you have set the origin, so a picture drawn by its center turns about its own middle:

```swift
withState {
    translate(width / 2, height / 2)
    rotate(time * 0.2)
    drawImage(logo, center: .zero, width: 300, height: 300)
}
```

**At its own size, on whole pixels.** Draw a picture at its native size, with no transform set and its corner on a whole number. On the canvas, or on a layer kept at full scale, each of its pixels then lands on one pixel and shows what it holds. At a fractional position, or under a turn or a scale, each pixel blends the picture's pixels around it, or takes the nearest one under [`imageSampling(.nearest)`](#imagesampling). A picture with an odd side drawn by its `center:` on a whole number sits half a pixel off along that side. Add a half to the center on that axis only, or draw the picture by its corner. A picture [larger than a texture](#image) is drawn through a smaller copy, so it never shows its own pixels one for one.

**The edge of a turned picture.** A picture drawn turned, or at a fractional position, has its outline softened in a few steps. Two pictures that share an edge meet with no line between them, so a picture cut into tiles can be turned as one. For a finer edge on a picture that stands alone, leave one clear pixel all the way around it. Under the default sampling, the blend into that clear pixel then draws the edge, in as many steps as it takes.

The image is recorded in call order with everything else. So a shape drawn after `drawImage` paints over it, and one drawn before sits behind it.

**Many draws of one picture.** Draws of the same image one after another reach the GPU as a single draw call. A field of ten thousand sprites cut from one sheet is one call, where ten thousand pictures of their own are ten thousand. The run ends when something else is drawn or the image changes. A change of blend mode, [`imageSampling`](#imagesampling), or `depth` ends it too, and so does a layer, clip, or overlay block opening or closing. A draw that names [a source rectangle](#part-of-a-picture) and one that does not are separate runs: cells join cells, and whole pictures join whole pictures. A tint and a transform ride with each draw and end nothing. So draw the sprites of one sheet together, and keep the things drawn between them for before or after.

**Drawn smaller than its own size.** A loaded image keeps a set of smaller copies of itself, called a mip chain. When you draw the image smaller than its own size, Ollin samples those copies. So a photograph drawn at a quarter of its size still shows the whole photograph, not one pixel in four picked out of the original. Each texel of a copy is the mean of the area it covers on the copy above, averaged in linear light. So the tone holds at every size, an odd one included. One-pixel stripes of black and white read as the gray they add up to. When you draw the image at its own size or larger, nothing changes. A picture the sketch wrote itself, through [`image[x, y]`](#pixels) or from bytes, is uploaded without the copies. Most such pictures are drawn at their own size. It gets them the first time a draw lands it smaller than it is. After each write it gets them again, for as long as it is drawn small. The details are under [textures](../3D/3D.md#texture-filtering).

<a name="fit"></a>

### Fitting a picture to a box

```swift
drawImage(_ image: Image, in rect: Rectangle, fit: ImageFit)
drawImage(_ image: Image, _ x: Double, _ y: Double, _ width: Double, _ height: Double, fit: ImageFit)
```

A picture and the box you draw it into are rarely the same shape. `fit` says what to do about the difference:

| `ImageFit` | What it does | What it costs |
|---|---|---|
| `.stretch` | squashes the picture to the box | the picture's proportions |
| `.contain` | puts the whole picture inside, centered | part of the box, showing along two edges |
| `.cover` | fills the box completely, centered | the picture's own edges, cropped away |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/09-Pictures/PictureFit-dark.jpg">
  <img src="../../Guide/Images/09-Pictures/PictureFit.jpg" alt="The same 3:2 photograph of a city street drawn into three 2:3 boxes: stretched, where the round dome of a church goes narrow; contained, where the whole picture sits in a band with the box showing above and below; and covered, where the box is full and only the middle of the width is left" width="680">
</picture>

```swift
drawImage(photo, in: panel, fit: .cover)      // fills the panel, edges lost
drawImage(photo, in: panel, fit: .contain)    // all of it, the panel showing above and below
```

`.stretch` is what the plain `drawImage(_:in:)` has always done, so it is the default. Code that does not pass `fit` draws as before.

A round shape in the picture is the quickest way to tell the three apart. `.stretch` turns it into an ellipse, and the other two leave it round.

`.cover` costs nothing extra to draw. The quad reads a smaller part of the picture instead of being clipped, so a covered picture is still one quad and one texture read.

`Rectangle` offers the same arithmetic when you want the box rather than the drawing. Call [`Rectangle(fitting:in:)`](Geometry.md#rectangle) for the box `.contain` uses, and `Rectangle(covering:in:)` for the box `.cover` uses. Both keep the picture's proportions and both stay centered, but the first sits inside the container and the second runs past it.

Worked example: [`Images/Fit`](../../Examples/Images/Fit/Sketch.swift).

<a name="part"></a>

### Part of a picture

```swift
drawImage(_ image: Image, _ x: Double, _ y: Double, _ width: Double, _ height: Double,
          _ sourceX: Double, _ sourceY: Double, _ sourceWidth: Double, _ sourceHeight: Double)
drawImage(_ image: Image, in rect: Rectangle, source: Rectangle)
```

A sprite sheet keeps many pictures in one image: the frames of an animation in a row, the tiles of a map in a grid. The last four numbers, or the `source` rectangle, name the part to draw, in the image's own pixels measured from its top-left. That part is drawn into the box the first numbers give, at whatever size the box is, and nothing is cropped first.

```swift
let frame = frameCount / 4 % 8                       // eight 64-pixel frames in a row
drawImage(walk, 100, 100, 128, 128, Double(frame) * 64, 0, 64, 64)

let tile = Rectangle(x: Double(column) * 16, y: Double(row) * 16, width: 16, height: 16)
drawImage(tiles, in: Rectangle(x: x, y: y, width: 48, height: 48), source: tile)
```

**The draw reads only inside the part.** Drawing a picture larger than itself blends neighboring pixels to fill the space between them. At the edge of a cell, the neighbor belongs to the next frame, so a magnified sprite would pick up a thin line of the cell beside it. The source rectangle holds the read half a pixel inside its own edges, the way a picture's own edge is held, so a cell drawn at its own size or larger never shows its neighbors, and looks like the same cell cropped out with [`cropped(x:y:width:height:)`](#image) and drawn whole. Drawn smaller than itself, a picture reads its [smaller copies](#drawimage), and those average across the edges between cells. Space around each cell keeps those cleaner, for about as many halvings as the space allows: two pixels for half size, four for a quarter.

**Mirrored.** A negative source width reads the part from right to left, so the sprite faces the other way. A negative source height draws it upside down. The part starts at the edge you name and runs back from there, and the box it lands in stays where it is:

```swift
drawImage(walk, 100, 100, 128, 128, Double(frame + 1) * 64, 0, -64, 64)   // the same frame, walking left
```

The part of the rectangle that runs off the picture draws nothing, as if the picture were surrounded by empty space. The part that is on it lands where it would have. A source rectangle half past the right edge fills the left half of the box, or the right half when its width is negative.

`cropped` makes a new image on the CPU. A source rectangle costs nothing extra: the same quad reads a smaller part of the texture. So a sheet of a hundred frames is one texture however many of them you draw. Cells drawn one after another are [one draw call](#drawimage). Any `Image` works as the sheet, a layer's `image` included. A [web page](../Output/Web.md) of the sketch holds each read inside its part the same way.

`.cover` above reads a part of the picture too, but there the picture simply continues past the part it shows, so it blends across that edge as a photograph should.

Worked example: [`Images/SpriteSheet`](../../Examples/Images/SpriteSheet/Sketch.swift).

<a name="tint"></a>

### tint

```swift
tint(_ color: Color)
noTint()
```

`tint` multiplies each texel of every following `drawImage` by `color`. The RGB recolors the image, and the alpha fades it. The default is white at full alpha, which leaves the image unchanged. `noTint()` returns to that default, so images draw as they are.

```swift
tint(Color(red: 1, green: 0.7, blue: 0.3))        // warm wash
drawImage(photo, 0, 0)

tint(Color(white: 1, alpha: 0.4))                 // 40% opacity, no color shift
drawImage(photo, 0, 0)

noTint()                                          // back to unchanged
```

Tint is drawing state like `fill` and `stroke`, so [`withState { }`](../Drawing/Drawing.md#withstate) saves and restores it. That lets you tint one image without the color carrying over to the next. The tint multiplies only as the image is drawn and never edits the image's stored pixels, so [reading them back](#pixels) always returns the original colors.

```swift
withState {
    tint(Color(red: 0.6, green: 0.8, blue: 1.0, alpha: 0.8))
    drawImage(photo, 0, 0, width, height)
}
```

<a name="imagesampling"></a>

### imageSampling

```swift
imageSampling(_ mode: ImageSampling)   // .linear (the default) or .nearest
```

How the pictures that follow are read when they are drawn larger than they are. A picture drawn bigger than its own pixels has to say what lies between two of them. `.linear`, the default, blends neighbors, so a photograph enlarged a little stays smooth. `.nearest` keeps every pixel a hard square, which is what pixel art, a low-resolution canvas, or a photo dithered to two levels want when drawn at several canvas pixels a cell: the cells read as cells. No enlarged copy is made on the CPU. The GPU reads the same small picture and takes the nearest pixel. A 270 by 270 picture drawn at four times its size costs about what one quad costs.

```swift
var cells: Image!

override func setup() throws {
    let photo = try loadImage("portrait.jpg").resized(width: 270, height: 270)
    cells = photo.dithered(.atkinson, levels: 2)     // black and white, once
}

override func draw() {
    imageSampling(.nearest)
    drawImage(cells, 0, 0, 1080, 1080)             // each cell a 4 by 4 square
}
```

Two things to know. A picture drawn *smaller* than its pixels is still blended under `.nearest`, since reading one pixel of many aliases into sparkle. So the choice applies only where the picture is enlarged. A picture drawn at its own size on whole pixels reads the same either way. And a scale that is not a whole number gives cells of uneven width, since each canvas pixel takes whichever source pixel it lands on. Draw at a whole multiple when the grid should be regular.

Each pixel of the picture covers the canvas pixels a rectangle drawn in its place would. A canvas pixel whose center falls exactly between two of them takes the one to its right, or the one below. So a sprite reads the same wherever its cell sits on the sheet, and a mirrored or a turned one keeps the rule. A [part](#part) that begins halfway through a pixel shows half of that pixel.

The choice holds for an image laid on [four points of space](../3D/Surfaces.md#an-image-on-four-points) or [painted on a mesh](../3D/Surfaces.md#the-picture-as-paint) too. It is drawing state beside `tint`, so `withState { }` saves and restores it. A web page made with `--export-web` reads the picture the same way. The `Images/PixelArt` example draws one dithered photograph both ways with the split under the pointer.

<a name="image"></a>

### Image

```swift
Image(contentsOf url: URL) throws
Image(data: Data) throws
Image(resource name: String, withExtension ext: String?, in bundle: Bundle) throws
Image(contentsOf url: URL, maxSide: Int) throws
Image(data: Data, maxSide: Int) throws
Image(resource name: String, withExtension ext: String?, in bundle: Bundle, maxSide: Int) throws
Image(contentsOf url: URL, maxSide: Int? = nil, for output: ColorOutput) throws
Image(data: Data, maxSide: Int? = nil, for output: ColorOutput) throws
Image(resource name: String, withExtension ext: String?, in bundle: Bundle, maxSide: Int? = nil, for output: ColorOutput) throws
Image(cgImage: CGImage)
Image(cgImage: CGImage, for output: ColorOutput)
Image(width: Int, height: Int, color: Color = .clear)
Image(width: Int, height: Int, color: Color = .clear, for output: ColorOutput)
Image(width: Int, height: Int, straightRGBA: [UInt8]) throws
Image(width: Int, height: Int, premultipliedRGBA: [UInt8]) throws
```

`Image` is the type `drawImage` takes. It is a class that owns its pixels and a GPU texture, so two variables can name one picture, and an edit made through either shows through both. The three loading initializers throw a `FileError`: `missing` when the file or resource is not there, `unreadable` when the bytes are not a decodable image. Each has a twin that takes [`maxSide`](#loadimage) for a smaller picture, and one that takes a [`ColorOutput`](ColorOutput.md#pictures) for a picture that keeps its wide colors and highlights. [What a file becomes](#file) holds for all of them. Every image reports its pixel `width` / `height` as `Int`s, and its `size` as the same pair in a `Vector2`. The `Vector2` form works with the geometry helpers, so `Rectangle(fitting: image.size, in: bounds)` letterboxes the image.

`Image(width:height:color:)` makes a blank `width`×`height` image filled with `color`, which is transparent by default. You can then [author it from scratch](#pixels) pixel by pixel instead of loading a file. The image is the size you ask for while it has no more pixels than the largest texture the GPU holds, which is `Image.maxSide` on a side, 16,384 by 16,384. Past that many pixels it keeps its shape and is smaller, its longer side 16,384, and Ollin says so once on standard error. A side of zero or less is one pixel. `resized` holds the size it is asked for the same way.

A picture can be longer than 16,384 pixels on one side: a blank one of 40,000 by 2, a wide file, or bytes you hand over whole. It keeps its own `width` and `height`, and reads through the subscript at full size. The GPU draws it through a copy that fits a texture, so a box and a part of the picture mean what they always did, and Ollin says so once on standard error. The copy is the one `resized` makes, so it keeps the picture's tone. It is a little softer than the picture where it is drawn near its full size, so a part of it is no longer exact to the pixel.

`Image(width:height:straightRGBA:)` wraps pixels you have already produced in bulk: `width × height × 4` RGBA bytes, rows top to bottom. Each pixel is its color followed by its alpha, with neither multiplied into the other. That is what a PNG stores and what the [subscript](#pixels) reads and writes. The buffer becomes the image's own pixels with no decode or conversion, which makes it the fast path for images you generate every frame. It throws an `unreadable` `FileError` when the bytes are not a picture of that size. For a count that does not match, the sentence names the count the size needs and the count it was given. Write `try!` where the two match by construction.

`Image(width:height:premultipliedRGBA:)` takes bytes whose color is already multiplied by the alpha, which is how a Core Graphics bitmap context holds them. The bytes are kept as you hand them over, so a picture made this way every frame and only drawn costs nothing extra. The alpha is divided back out the first time a pixel is read, since the picture keeps color and alpha apart. Eight premultiplied bits name a color coarsely where alpha is low. They are good to a step or two of `1/255` at half alpha, and to several at a tenth. When your bytes are not multiplied, hand them to `straightRGBA:`, which loses nothing.

Load a bundled asset with the `resource:` initializer. `in:` has no default on purpose, because a default argument would resolve to *Ollin's* bundle and never yours. So pass `.module` from the target that bundles the file:

```swift
let texture = try? Image(resource: "paper", withExtension: "png", in: .module)
```

`currentCGImage()` is the pixels as they stand now, edits through the `[x, y]` subscript included, where `cgImage` is always the original decode. It is what interop that must see the live pixels (Vision, Core Image) should ask for. `Image(cgImage:)` goes the other way and wraps a `CGImage` you already have in memory. It can be one you rendered yourself, decoded elsewhere, or built procedurally, so anything that produces a `CGImage` becomes drawable.

`resized(width:height:)` hands back a copy at another pixel size. It is the call to make before handing a large picture to something that reads every pixel, such as a stipple, a dither, a mosaic, or a string-art winding, which want a copy of a few hundred pixels a side. In a smaller copy, each pixel holds the light of the pixels under it. That is their mean by area, taken in linear light and weighted by coverage. Fine detail keeps its tone: one-pixel stripes of black and white come out 188, the gray they add up to. A clear pixel's hidden color counts for nothing. That is the tone the picture has when it is drawn that small on the canvas. A copy of one pixel is the picture's mean color. A larger copy reads between the picture's pixel centers, as the picture drawn that large does. Neither one sharpens, so a copy has no edge and no tone the picture did not have. A copy at the same size is the same pixels. It reads the CPU pixels, so it applies to a picture decoded from a file or authored pixel by pixel. A picture the GPU holds (a layer's `image`, a compute texture, a live feed) has none, so it comes back as a blank, and Ollin says so once on standard error. Read a layer first through its [`snapshot()`](Effects.md#snapshot), which is a picture with pixels. The same holds for `cropped`. Setup-time work, so keep the result.

```swift
let small = SamplePhoto.scarf.load().resized(width: 300, height: 300)
```

`cropped(x:y:width:height:)` changes what is in the picture rather than how big it is: it hands back a copy of the given rectangle, measured from the top-left corner. What comes back is the part of the rectangle that is on the picture. A crop that runs off an edge is smaller rather than empty, and one that misses the picture altogether is a single clear pixel. `cropped(toAspect:)` is the common case spelled once, the largest centered piece of a given shape, where the number is width over height. Nothing is scaled either way, so the copy keeps the original's own pixels.

```swift
let wide = SamplePhoto.city.load().cropped(toAspect: 3.0 / 2)   // a 3:2 slice of a square
let corner = photo.cropped(x: 0, y: 0, width: 512, height: 512)
```

For a picture to try any of this on, `import OllinSamplePhotos` bundles [twenty pictures](./SamplePhotos.md) with their credits.

**Transparency works.** Ollin honors a PNG's alpha channel, so transparent regions show what is behind them. A soft edge or a half-clear region leaves the light its color would leave as a shape at that alpha, under every [blend mode](Drawing.md#blendMode). White at half alpha over black is the middle of the light, 188 on screen, and a soft white edge over white does not show. The same holds for a picture you paint through the subscript or hand over as bytes. A picture keeps that light and its alpha at eight bits each, where a shape's are exact. The difference is under half a level in most pictures. It can reach a few levels where a result is very dark, as under `.subtract`, or at an alpha near zero. A layer or a live texture can also hold light where its alpha is zero. An ordinary draw adds that light to what is behind it. Where the draw can hide things, under [`depth`](../3D/DepthCompositing.md) or on points of space in a 3D scene, a clear part draws nothing and hides nothing.

<a name="numbers"></a>

**A picture read as numbers.** Some calls read a picture as a map of values and do not draw it. The [surface maps](../3D/3D.md#surface-maps) of a mesh are maps, its height map too. So are a depth map for `drawDepthScene`, a slit scan's delay map, and a seam carve's mask. A map is read as the numbers its file stores:

- **No color conversion.** A value of 128 is 128, whatever color profile the file carries, linear gray included. The numbers around a pixel stay as they are when you write that pixel.
- **The file's own depth.** A 16-bit map is read at 16 bits. A height map from such a file is a slope, where eight bits make a flight of steps.
- **Each channel apart.** A surface map's fourth channel is never multiplied into the other three. A file that packs four maps is read as four.
- **A level takes the alpha in.** A delay map and a mask are read for their brightness, and a depth map for its red channel. Each is multiplied by the alpha, so a clear pixel is zero.

An opaque gray picture is the map to make, and it reads as its gray everywhere. The maps the [Vision](../Vision/Vision.md) trackers publish are numbers too, with the value in the alpha as well. They read as their values wherever a map is read. They draw as they always have: one half is the middle gray, at half alpha. `resized` and `maxSide` average a picture's light, which shifts a map's values a little where it has fine detail. Load a map at the size it will be used.

<a name="pixels"></a>

### Pixels

The subscript reads or writes a single pixel. `(0, 0)` is the top-left corner, and coordinates run to `(width - 1, height - 1)`.

```swift
let c = image[x, y]          // read a pixel's Color (a get)
image[x, y] = .red           // write one (a set)
```

An out-of-range access does not crash, so a stray index cannot break a loop. Reading off the edge returns `.clear`, and writing off the edge does nothing.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/09-Pictures/PixelSampling-dark.jpg">
  <img src="../../Guide/Images/09-Pictures/PixelSampling.jpg" alt="Left, a small sunset image; right, the same image redrawn as a grid of dots, each dot taking its pixel's color and sized by its brightness" width="680">
</picture>

Pair the subscript write with the blank initializer to author an image from scratch. Make a transparent image, paint it pixel by pixel, then draw it:

```swift
final class PixelArt: Sketch {
    var sprite: Image?

    override func setup() {
        let image = Image(width: 64, height: 64)
        for y in 0..<64 {
            for x in 0..<64 {
                let t = Double(x) / 63
                image[x, y] = Colormap.turbo.color(at: t)
            }
        }
        sprite = image
    }

    override func draw() {
        background(.black)
        if let sprite { drawImage(sprite, 0, 0, width, height) }
    }
}
```

**A draw keeps the pixels it was given.** A write shows in the draws you make after it. A draw made earlier in the same frame still shows the picture as it was. So you can draw a picture, paint on it, and draw it again, and the canvas holds both:

```swift
let sprite = Image(width: 64, height: 64, color: .white)
drawImage(sprite, 0, 0)             // all white
sprite[8, 8] = .red
drawImage(sprite, 100, 0)           // with the red pixel
```

The same holds for a picture on a mesh, on points of space, or in a layer. A picture inside a [`Batch`](Batches.md#what-records) is the exception. Each frame that draws the batch shows the picture as it is at the end of `draw()`. The first write after a draw copies the picture once, for the draw to keep. Write first and draw after, and nothing is copied.

The GPU texture rebuilds from the edited pixels at the next draw. That rebuild is why you should author in `setup()` when you can, rather than rewriting the whole image every frame. Reading is cheap once the first access has decoded the pixels.

A picture holds each color beside its alpha at eight bits a channel. A color you write reads back as written at every alpha, to the nearest step of `1/255`. An sRGB file's translucent pixels read back as the file stores them, and a file in another color space is converted to sRGB first. A pixel with no alpha has no color: it reads `.clear` whatever was written there. Reading ignores [`tint`](#tint), so a get returns the stored color, never the tinted one.

Only a picture held in memory has pixels to read. An image the GPU fills, such as a layer's `image` or a compute texture's, reads `.clear` at every point. A write to one is ignored, because what gets drawn is its texture.

The **PixelField** example authors a field with `set`, samples it back with `get`, and animates a `tint` on top of it.
