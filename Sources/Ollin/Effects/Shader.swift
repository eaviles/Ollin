import Foundation
import COllinShaders

/// A fragment shader you write yourself, run through Ollin's effect graph. You
/// supply a small Metal function and Ollin wraps it into a full GPU pass:
///
/// ```metal
/// float4 shade(float2 uv, ShaderInfo info) {
///     float2 p = uv * 8.0;
///     float v = 0.5 + 0.5 * sin((cos(p.x) * cos(p.y) + info.time) * 3.0);
///     return palette(v, float3(0.5), float3(0.5),
///                    float3(1.0), float3(0.0, 0.33, 0.67));   // from Ollin's shader library
/// }
/// ```
///
/// `uv` runs 0…1 across the layer (top-left origin), and `info` carries `time`,
/// `deltaTime`, `frame`, `resolution`, `pixel`, `mouse`, and your own `params`
/// (read with `param(info, i)`). Return a straight (non-premultiplied) sRGB color.
///
/// `resolution` is the layer's size in its own texels, and `pixel` is one canvas
/// pixel in `uv`. A layer kept at a `scale` other than 1 has fewer or more
/// texels than the canvas has pixels, so a size meant in pixels is measured by
/// `pixel` (`uv / info.pixel` is the place in canvas pixels, and
/// `uv + float2(12.0, 0.0) * info.pixel` is 12 of them to the right) and holds
/// at any scale. On a full-size layer the two agree.
///
/// A component past 1 in what `shade` returns is light past white, and it is
/// kept. A shader that works in light encodes with `linearToExtendedSrgb`, the
/// curve of `linearToSrgb` with nothing cut off.
///
/// How many input layers the shader reads decides what it is: none makes it a
/// *generator* (`generate(.shader(s))`), one makes it a *filter*
/// (`layer.filtered(.shader(s))`, read with `sample(info, uv)`), two make it a
/// *combine* (`a.combined(with: b, .shader(s))`, read with `sample` + `sampleAux`).
///
/// The same value is also *paint*: `fill(shader)` and `stroke(shader)` run it at
/// every pixel a shape covers, with `uv` running 0...1 across the shape's own
/// bounding box (so it turns with the shape under a transform) and three more
/// fields in `info`: `position`, the pixel in canvas points; `distance`, the
/// signed distance to the shape's edge in the shape's own units (negative
/// inside); and `along`, the 0...1 fraction along a stroke. `pixel` is there a
/// canvas pixel as a share of the surface the shape is drawn into, so
/// `info.position * info.pixel` is the place on that surface from 0 to 1. Coverage is applied
/// after `shade` returns, so a shader-painted edge is as sharp as a flat one. A
/// mesh under `fill(shader)` draws with the shader as its surface texture, read
/// at the mesh's uvs. Everything below applies to the paint form too: the
/// library is spliced in, `params` travel, and a compile error names your line.
///
/// Those two return straight sRGB, the space the shader works in. `sampleRaw(info, uv)`
/// and `sampleAuxRaw(info, uv)` return the layer's stored values untouched, which is
/// what a layer holding *data* needs: a measured `.distanceField` keeps a distance in
/// pixels and a direction in its channels, and neither survives being read as a color.
///
/// The body can be an inline Swift string (it hot-reloads with the sketch in
/// OllinLive) or a `.metal` resource file. Ollin's shader library (palettes,
/// noise, hashes, OKLab, `smin`, domain operators) is available inside it; a
/// compile error is reported at the file and line you wrote the shader in (the
/// sketch's own `.swift` for an inline string, the `.metal` file for a resource),
/// so the reported `file:line` is clickable in an IDE.
public struct Shader: Hashable, Sendable {

    /// Which sections of Ollin's shader library to splice into the shader before
    /// it compiles. Every helper is dead-code-eliminated if unused, so on the GPU
    /// the choice costs nothing; it only trims *compile* time, which matters when
    /// many shaders compile or hot-reload at once. The default splices everything.
    public struct Modules: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// Cosine palette and the OKLab / OKLCH perceptual color conversions.
        public static let color  = Modules(rawValue: 1 << 0)
        /// `hash12` / `hash22` / `hash33`.
        public static let hash   = Modules(rawValue: 1 << 1)
        /// Value noise, FBM, and gradient noise (depends on `hash`).
        public static let noise  = Modules(rawValue: 1 << 2)
        /// `smin` and the 2D signed-distance helpers.
        public static let sdf    = Modules(rawValue: 1 << 3)
        /// Domain operators: repeat, mirror, polar fold.
        public static let domain = Modules(rawValue: 1 << 4)
        /// The per-pixel sources and transforms behind `Visual` chains (oscillator,
        /// cellular, shape, HSV adjustments, blends), callable from any shader.
        public static let visual = Modules(rawValue: 1 << 5)
        /// Complex arithmetic on a `float2` (`cmul`, `cdiv`, `cexp`, `clog`,
        /// `cpow`, the trigonometric set), the `complexPlane` framing, and
        /// `domainColor` (depends on `color`).
        public static let complex = Modules(rawValue: 1 << 6)
        /// Every section (the default).
        public static let all: Modules = [.color, .hash, .noise, .sdf, .domain, .visual, .complex]
    }

    /// The MSL source for an inline shader (the body that defines `shade`); empty for
    /// a `.metal` resource, whose source the renderer reads from `resourcePath` (and
    /// caches), re-reading when the file changes so editing a `.metal` hot-reloads.
    let source: String
    /// Absolute path of a `.metal` resource shader, resolved through the bundle at
    /// construction (so the descriptor stays `Sendable`: it carries the path, not a
    /// `Bundle`, and the content read is deferred to the renderer); empty for inline.
    let resourcePath: String
    let params: [Float]
    let modules: Modules
    /// Where the shader was constructed in Swift source (captured from the call
    /// site), so a compile error can point at the file the user is editing.
    let sourceFile: String
    let sourceLine: Int

    /// A shader from inline Metal source: a string defining `float4 shade(float2 uv,
    /// ShaderInfo info)`. `params` are floats your shader reads with `param(info, i)`.
    public init(_ source: String, params: [Float] = [], using modules: Modules = .all,
                file: String = #filePath, line: Int = #line) {
        self.source = source
        self.resourcePath = ""
        self.params = params
        self.modules = modules
        self.sourceFile = file
        self.sourceLine = line
    }

    /// A shader from a `.metal` resource file. `in:` is required (it can't default to
    /// Ollin's own bundle). The path is resolved through the bundle now; the renderer
    /// reads and caches the file's contents on first use and re-reads when the file
    /// changes, so editing the `.metal` hot-reloads under OllinLive.
    public init(resource name: String, in bundle: Bundle,
                params: [Float] = [], using modules: Modules = .all,
                file: String = #filePath, line: Int = #line) {
        let url = bundle.url(forResource: name, withExtension: "metal")
            ?? bundle.url(forResource: name, withExtension: nil)
        self.source = ""
        self.resourcePath = url?.path ?? ""
        self.params = params
        self.modules = modules
        self.sourceFile = file
        self.sourceLine = line
    }

    /// The file a compile diagnostic should name: the `.metal` file itself for a
    /// resource shader, else the Swift file the inline string lives in. Both are
    /// absolute paths, so a reported `file:line` is IDE-clickable.
    var diagnosticSourceName: String {
        resourcePath.isEmpty ? sourceFile : resourcePath
    }

    /// The file line the shader's first source line sits on. A `.metal` resource is
    /// its own file (line 1). An inline multiline literal's content starts the line
    /// after the opening `"""` on the `Shader(` call line, so it's `line + 1`; a
    /// string with no newline is taken to sit on the call line itself. (Two shapes
    /// are ambiguous and read one line off: a multiline literal holding a single
    /// content line, and an opening `"""` on the line after `Shader(`. Both leave
    /// the error within a line of a shader small enough to scan.)
    var diagnosticStartLine: Int {
        if !resourcePath.isEmpty { return 1 }
        return source.contains("\n") ? sourceLine + 1 : sourceLine
    }

    /// The user `params` packed into the fixed-width `float4` rows the shader buffer
    /// expects, padded with zeros and truncated to the cap.
    var paddedParams: [SIMD4<Float>] {
        var rows = [SIMD4<Float>](repeating: .zero, count: Int(OLLIN_SHADER_PARAM_ROWS))
        for (i, v) in params.prefix(Int(OLLIN_SHADER_PARAM_COUNT)).enumerated() {
            rows[i / 4][i % 4] = v
        }
        return rows
    }
}

/// A user shader that failed to compile. `message` is the cleaned, friendly
/// diagnostic pointing at the file and line you wrote the shader in; `raw` is
/// the compiler's full output, kept for when you need it.
public struct ShaderCompileError: Error, Sendable, CustomStringConvertible {
    public let message: String
    public let raw: String
    public var description: String { message }
}
