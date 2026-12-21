// swift-tools-version: 6.0
import PackageDescription

// The build floor, stated where it fails fast. An older compiler gets one line
// naming the requirement instead of building the vendored C targets for
// minutes and then failing with misleading type-checker errors deep in the
// framework.
#if compiler(<6.3)
#error("Building Ollin needs Swift 6.3 or newer (Xcode 26); running a sketch needs macOS 26 or newer. Select a newer toolchain and build again.")
#endif

// Ollin: a motion-first creative coding framework for Swift + Metal.
//
// One product: the `Ollin` library you `import Ollin` in your sketches.
// Runnable sketches are a package of their own, in `Examples/`. Run one with
// `cd Examples && swift run Example-Basic-HelloCircle`, or from here with
// `swift run --package-path Examples Example-Basic-HelloCircle`. The note
// beside the test targets below says why they are not declared here.
//
// The `.metal` shader in Sources/Ollin/Renderer is declared as a resource (see
// the Ollin target below) so SwiftPM copies it into the target's resource
// bundle and synthesizes `Bundle.module`. MetalRenderer.loadLibrary reads that
// source from `Bundle.module` and compiles it at runtime.

// The satellite libraries a sketch can link beside the core. Typed (not raw
// strings) so a call site can't misspell one, and so the dev hosts can link
// the whole set via `Satellite.allCases` instead of a hand-kept list.
enum Satellite: String, CaseIterable {
    case audio = "OllinAudio"
    case osc = "OllinOSC"
    case dmx = "OllinDMX"
    case laser = "OllinLaser"
    case midi = "OllinMIDI"
    case link = "OllinLink"
    case serial = "OllinSerial"
    case mqtt = "OllinMQTT"
    case remote = "OllinRemote"
    case room = "OllinRoom"
    case physics = "OllinPhysics"
    case vision = "OllinVision"
    case video = "OllinVideo"
    case syphon = "OllinSyphon"
    case camera = "OllinCamera"
    case record3D = "OllinRecord3D"
    case phone = "OllinPhone"
    case screen = "OllinScreen"
    case controller = "OllinController"
    case haptics = "OllinHaptics"
    case bluetooth = "OllinBluetooth"
    case samplePhotos = "OllinSamplePhotos"
    case sampleModels = "OllinSampleModels"

    var dependency: Target.Dependency { .byName(name: rawValue) }
}

let package = Package(
    name: "Ollin",
    platforms: [
        .macOS("26.0"),
        .iOS("26.0")
    ],
    products: [
        .library(name: "Ollin", targets: ["Ollin"]),
        // Audio as a satellite library: `import OllinAudio` for microphone, file,
        // and oscillator sources analyzed into values a sketch reads in `draw()`.
        // Kept out of `Ollin` so the drawing core stays free of AVFoundation.
        .library(name: "OllinAudio", targets: ["OllinAudio"]),
        // OSC (Open Sound Control) as a satellite library: `import OllinOSC` to
        // send and receive networked control messages to and from the other tools
        // in a performance rig (TouchOSC, Max/MSP, TouchDesigner, …). Built on
        // Network.framework (UDP); the OSC wire format is implemented from the
        // spec. Kept out of `Ollin` so the drawing core stays free of networking.
        .library(name: "OllinOSC", targets: ["OllinOSC"]),
        // DMX lighting as a satellite library: `import OllinDMX` to drive stage
        // lights and dimmers from `draw()` over Art-Net or sACN (ANSI E1.31),
        // and to let a lighting console drive a sketch. Both wire formats are
        // implemented from their published specs over Network.framework (UDP).
        // Kept out of `Ollin` so the drawing core stays free of networking.
        .library(name: "OllinDMX", targets: ["OllinDMX"]),
        // Laser projection as a satellite library: `import OllinLaser` to send
        // a sketch's line work to a show laser, as an optimized point stream
        // over a network DAC or as an ILDA file. The wire and the file format
        // are both implemented from their published specs. Kept out of `Ollin`
        // so the drawing core stays free of networking.
        .library(name: "OllinLaser", targets: ["OllinLaser"]),
        // MIDI as a satellite library: `import OllinMIDI` to receive from and send
        // to MIDI gear (control surfaces, keyboards, sequencers) over Core MIDI.
        // Kept out of `Ollin` so the drawing core stays free of Core MIDI.
        .library(name: "OllinMIDI", targets: ["OllinMIDI"]),
        // Tempo sync over the network as a satellite library: `import OllinLink`
        // to join the local network's shared tempo-and-phase session (the Link
        // protocol most music apps speak), so a sketch moves on the same beat as
        // the whole rig with no cabling or setup. The wire protocol and the
        // clock-sync math are implemented independently from published protocol
        // documentation (no vendored SDK). Kept out of `Ollin` so the drawing
        // core stays free of networking.
        .library(name: "OllinLink", targets: ["OllinLink"]),
        // MQTT as a satellite library: `import OllinMQTT` to join the message bus
        // a building speaks, so a sketch reads the sensors around it and drives
        // the lamps and machines on the same bus. The 3.1.1 wire format is
        // implemented from the published specification over Network.framework
        // (TCP). Kept out of `Ollin` so the drawing core stays free of networking.
        .library(name: "OllinMQTT", targets: ["OllinMQTT"]),
        // Haptics as a satellite library: `import OllinHaptics` to send a felt
        // pattern out beside the frame, on a trackpad that knocks or on a full
        // haptic engine. Kept out of `Ollin` so the drawing core stays free of
        // Core Haptics and of the device registry.
        .library(name: "OllinHaptics", targets: ["OllinHaptics"]),
        // Serial as a satellite library: `import OllinSerial` to read and drive
        // USB microcontrollers (sensors in, servos and LEDs out) over the
        // classic physical-computing loop: IOKit discovery, POSIX termios I/O,
        // text lines and raw bytes in `draw()`. Kept out of `Ollin` so the
        // drawing core stays free of IOKit.
        .library(name: "OllinSerial", targets: ["OllinSerial"]),
        // Bluetooth as a satellite library: `import OllinBluetooth` to read a
        // Bluetooth Low Energy sensor (a heart rate strap, a weather sensor, a
        // maker's own board) as values in `draw()`, and to write back to it.
        // Built on CoreBluetooth. Kept out of `Ollin` so the drawing core stays
        // free of it, and free of the permission it asks for.
        .library(name: "OllinBluetooth", targets: ["OllinBluetooth"]),
        // Remote as a satellite library: `import OllinRemote` to serve the
        // sketch's `@Param` parameters to a phone or a second machine on the local
        // network, for tuning an installation from in front of it. Kept out of
        // `Ollin` so the drawing core stays free of Network.framework.
        .library(name: "OllinRemote", targets: ["OllinRemote"]),
        // Room as a satellite library: `import OllinRoom` to let several machines
        // on one network draw one piece, sharing values, parameters, and a clock with
        // no server between them. Kept out of `Ollin` so the drawing core stays
        // free of MultipeerConnectivity.
        .library(name: "OllinRoom", targets: ["OllinRoom"]),
        // Physics as a satellite library: `import OllinPhysics` for a small
        // Verlet world (particles, springs, and disk collisions) that a sketch
        // steps each frame so motion comes from simulation, not hand-tuned values.
        // A satellite (like the others) to keep it opt-in; it needs no framework
        // beyond Ollin's own geometry types.
        .library(name: "OllinPhysics", targets: ["OllinPhysics"]),
        // Computer vision as a satellite library: `import OllinVision` for the
        // Mac's camera (built-in, Continuity, or external) plus Apple Vision /
        // Core ML perception (face/hand/body tracking, segmentation, contours,
        // and more) surfaced as typed values a sketch reads in `draw()`. Kept out
        // of `Ollin` so the drawing core stays free of AVFoundation / Vision.
        .library(name: "OllinVision", targets: ["OllinVision"]),
        // Video playback as a satellite library: `import OllinVideo` to play a
        // video file into a sketch as a live image: each decoded frame arrives
        // as a GPU texture drawn through `drawImage`. Kept out of `Ollin` so the
        // drawing core stays free of AVFoundation playback (the input-side
        // companion to the core's offline video export).
        .library(name: "OllinVideo", targets: ["OllinVideo"]),
        // Syphon as a satellite library: `import OllinSyphon` to share live
        // visuals with the other Syphon-capable apps on a Mac: publish the
        // sketch's rendered frames as a Syphon source and consume an external
        // Syphon texture as an input.
        // Built on the vendored Syphon Framework (Metal subset, BSD 2-Clause);
        // kept out of `Ollin` so the drawing core stays free of that dependency.
        .library(name: "OllinSyphon", targets: ["OllinSyphon"]),
        // The virtual-camera publish client: `import OllinCamera` to feed a
        // sketch's rendered frames to the Ollin Camera system virtual camera,
        // so every app that takes a webcam (including browsers, which Syphon
        // can't reach) reads the sketch as a live camera. The camera device is
        // installed once by the Ollin Camera app (Apps/OllinCameraApp); this
        // library connects to it from any sketch process.
        .library(name: "OllinCamera", targets: ["OllinCamera"]),
        // Record3D RGBD recordings as a satellite library: `import OllinRecord3D`
        // to open a `.r3d` clip captured by the Record3D iOS app and turn its
        // color-plus-depth frames into 3D point clouds drawn through `Camera3D`.
        // The device-free first slice of the iPhone-as-a-sensor-array work; pure
        // Apple-native decode (ZIP + LZFSE + ImageIO), kept out of `Ollin`.
        .library(name: "OllinRecord3D", targets: ["OllinRecord3D"]),
        // The Ollin iPhone capture app's Mac client: `import OllinPhone` to read a
        // tethered phone's live on-device ARKit sensor stream (body pose, device
        // motion) over USB. The own-app sibling of OllinRecord3D's borrowed RGBD
        // feed; the wire format (PhoneWire) is shared verbatim with the iOS app.
        .library(name: "OllinPhone", targets: ["OllinPhone"]),
        // Screen and window capture as a satellite library: `import OllinScreen`
        // to take any window or display on the Mac as a live texture-backed
        // frame source, drawn with `drawImage` and analyzed by the vision
        // trackers like a camera. Built on ScreenCaptureKit; kept out of `Ollin`
        // so the drawing core stays free of it, and so the screen-recording
        // permission is something a sketch opts into rather than inherits.
        .library(name: "OllinScreen", targets: ["OllinScreen"]),
        // Game controllers as a satellite library: `import OllinController` to
        // read sticks, triggers, buttons, motion and a touchpad in `draw()`.
        // Built on GameController; a satellite rather than core input because
        // a controller arrives from a system service rather than through the
        // view, so unlike the mouse and keyboard it needs no AppKit/UIKit
        // seam, and the core stays free of the framework.
        .library(name: "OllinController", targets: ["OllinController"]),
        // The sample photographs the examples and the Guide's figures read (a
        // portrait, a profile, a face in a scarf, a wall of marigolds), each with
        // its credit. A product of its own so an app that never imports it ships
        // none of them; the framework itself bundles no photograph.
        .library(name: "OllinSamplePhotos", targets: ["OllinSamplePhotos"]),
        .library(name: "OllinSampleModels", targets: ["OllinSampleModels"]),
        // The shared CPU/GPU struct header as an importable module. A sketch
        // driving the raw `SpatialHash` builds `OllinParticle` buffers itself and
        // needs the declarations, which is why the compute examples `import
        // COllinShaders`; a product is what lets a sketch outside this package
        // (the Examples package among them) reach it at all.
        .library(name: "COllinShaders", targets: ["COllinShaders"]),
    ],
    targets: [
        // Shared, runtime-side dev machinery used by the live host and the
        // examples gallery: `SketchLoader` compiles a `Sketch.swift` into a
        // dylib and loads it. Kept in its own library (not in shipping `Ollin`)
        // so the framework stays free of dev-only tooling, but reusable by more
        // than one executable.
        .target(
            name: "OllinRuntime",
            dependencies: ["Ollin", "COllinSourceKit"]
        ),
        // Ollin's own C declarations of the toolchain's SourceKit interface: the
        // handles, the one struct that crosses by value, and a typedef per entry
        // point. Nothing links against the service; `CodeCompleter` opens the
        // framework beside `swiftc` at runtime and binds each name with `dlsym`,
        // which is why a header of our own is enough (the toolchain ships none).
        .target(
            name: "COllinSourceKit",
            path: "Sources/COllinSourceKit",
            publicHeadersPath: "include"
        ),
        // The Guide's diagram-support library: the shared figure theme (the
        // GitHub-matching palette both variants render against) and the panel,
        // caption, and catalog helpers the diagram figures share. A library the
        // figure sketches import, deliberately outside the shipping `Ollin`
        // framework: it is book chrome, not a sketch capability. Listings and
        // payoff figures never import it (see Guide/AUTHORING.md).
        .target(
            name: "OllinDiagram",
            dependencies: ["Ollin"]
        ),
        // The live-reload host. `swift run OllinLive <path/to/Sketch.swift>`
        // opens a window, then recompiles + hot-swaps that sketch on save:
        // edit, save, see it update in place, without the window closing.
        .executableTarget(
            name: "OllinLive",
            // Every satellite library is linked (not used by the host) so a
            // hot-swapped sketch that `import`s one resolves its symbols
            // against this process at load, the same way it resolves Ollin's.
            dependencies: ["Ollin", "OllinRuntime"] + Satellite.allCases.map(\.dependency),
            path: "Sources/OllinLive",
            // Export the host's symbols so a hot-swapped sketch `.dylib`
            // (compiled with `-undefined dynamic_lookup`) resolves its Ollin
            // symbols against *this* process at load. That keeps a single copy
            // of `Sketch` et al., so the loaded sketch casts as `Ollin.Sketch`.
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-export_dynamic"])
            ]
        ),
        // The host that gives one loose `.swift` file its own window.
        // `swift run OllinRun <path/to/Sketch.swift> --installation` compiles
        // the file once and hands the sketch to `OllinApp.run`, the same call a
        // packaged `@main` sketch makes. That is the path where a sketch owns
        // its window, so it is the only path where what a sketch declares in
        // its `Installation` is read: a loose file goes on a wall through this
        // host and nowhere else. It reloads nothing, by design. Needs
        // -export_dynamic and the satellite links for the same reasons
        // OllinLive does.
        .executableTarget(
            name: "OllinRun",
            dependencies: ["Ollin", "OllinRuntime"] + Satellite.allCases.map(\.dependency),
            path: "Sources/OllinRun",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-export_dynamic"])
            ]
        ),
        // `ollin phone <Sketch.swift>`: the edit loop against a paired iPhone or
        // iPad. A phone loads no pushed dylib, so the loop is a rebuild and a
        // reinstall through devicectl on every save, with the app's checkpoint
        // carrying the clock and the parameters across each relaunch, and the
        // phone's parameter surface proxied to the Mac over the cable. It draws
        // nothing itself, so it needs neither -export_dynamic nor the satellites.
        .executableTarget(
            name: "OllinTether",
            dependencies: ["OllinRuntime", "OllinUSBMux"],
            path: "Sources/OllinTether"
        ),
        // The examples gallery: a sidebar list of every Examples/ sketch; click
        // one and it compiles + renders in the detail pane. Reuses OllinRuntime's
        // loader and Ollin's SketchView. Needs -export_dynamic for the same
        // reason OllinLive does.
        .executableTarget(
            name: "OllinExamples",
            // Links every satellite library so gallery sketches that `import`
            // them resolve at load (same reason as OllinLive above).
            dependencies: ["Ollin", "OllinRuntime"] + Satellite.allCases.map(\.dependency),
            path: "Sources/OllinExamples",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-export_dynamic"])
            ]
        ),
        // The live-coding performance host: one window where the running sketch
        // fills the stage and the code rides over it; ⌘↩ recompiles the editor
        // buffer and hot-swaps the sketch mid-motion. Reuses OllinRuntime's
        // loader + session engine. Needs -export_dynamic and the satellite
        // links for the same reasons OllinLive does.
        .executableTarget(
            name: "OllinLiveCoding",
            dependencies: ["Ollin", "OllinRuntime"] + Satellite.allCases.map(\.dependency),
            path: "Sources/OllinLiveCoding",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-export_dynamic"])
            ]
        ),
        // The Guide's figure runner: `swift run OllinGuideFigures` compiles every
        // Guide/Figures sketch through OllinRuntime's loader and renders its
        // committed image into Guide/Images (see Guide/AUTHORING.md). Exits
        // nonzero when any figure fails, so a stale Guide listing breaks here
        // instead of in front of a reader. Needs -export_dynamic + the satellite
        // links for the same reasons OllinLive does (figures load as dylibs).
        // The Guide's code gate: `swift run OllinGuideSnippets` typechecks every
        // Swift block a reader could type, wrapping a fragment in whatever its
        // shape needs and compiling it against the framework. The navigation
        // gates never open a code block, which is how a chapter shipped with a
        // radius wrong by a factor of a thousand. Needs the satellite links so a
        // chapter that imports one still compiles.
        .executableTarget(
            name: "OllinGuideSnippets",
            dependencies: ["Ollin", "OllinRuntime"] + Satellite.allCases.map(\.dependency),
            path: "Sources/OllinGuideSnippets",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-export_dynamic"])
            ]
        ),
        .executableTarget(
            name: "OllinGuideFigures",
            // The generator's own targets ride along so a figure can show what it
            // produces: the shader and scene import figures both run the real
            // thing and draw its output, rather than a result pasted in by hand.
            dependencies: ["Ollin", "OllinRuntime", "OllinDiagram", "OllinProjects", "OllinSceneImport"]
                + Satellite.allCases.map(\.dependency),
            path: "Sources/OllinGuideFigures",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-export_dynamic"])
            ]
        ),
        // Shader source handled as text: the lexer and the function scan that
        // the GLSL import (GLSL in, Metal out) and the web export's rewriter
        // (Metal in, GLSL out) share, and the rewriter itself with the GLSL
        // helpers it splices. Pure text, no Metal, so it builds in a blink and
        // its tests run without a GPU; the one gate that needs more is the
        // headless-browser compile in its test target.
        .target(
            name: "OllinShaderText"
        ),
        // Every flag a person types at the `ollin` command or after a sketch,
        // with its one line. A table and nothing else, with no dependencies,
        // so the framework prints a sketch's `--help` from it and the reference
        // tools complete from it without either linking the other.
        .target(
            name: "OllinCommandFlags"
        ),
        // The project generator's model: the kinds of project it can make, the
        // ready-made templates, the capabilities each one wires in, and the files
        // they turn into. Depends on nothing but the shader lexer above, never on
        // Ollin, because it only ever produces text; that keeps it quick to build
        // and quick to test, and lets both faces of the generator share one
        // implementation.
        .target(
            name: "OllinProjects",
            dependencies: ["OllinShaderText"]
        ),
        // Reads a 3D scene file into the generator's plain description. It is its
        // own target because it needs both the framework (for the loader) and
        // OllinProjects (for the description), and OllinProjects must keep
        // depending on nothing but the shader lexer. Both faces of the generator
        // share it.
        .target(
            name: "OllinSceneImport",
            dependencies: ["Ollin", "OllinProjects"]
        ),
        // The generator's command line, behind `ollin new`. Making a project is
        // one command, and `--list` says what can be made.
        .executableTarget(
            name: "OllinNew",
            dependencies: ["OllinProjects", "OllinSceneImport"]
        ),
        // The written reference and the examples set, read as text: which pages
        // exist and what each is for, markdown dressed for a terminal, and the
        // search that answers a question a page name cannot. It depends on
        // OllinProjects for the example walker rather than keeping a second
        // one, and on nothing else, so it stays a text target.
        .target(
            name: "OllinReference",
            dependencies: ["OllinProjects", "OllinCommandFlags"]
        ),
        // `ollin docs` and `ollin examples`: the reference in the terminal, out
        // of this checkout, for anybody with no network or no wish to open a
        // browser. It links no framework, so the first run is a second or two.
        .executableTarget(
            name: "OllinDocs",
            dependencies: ["OllinReference", "OllinCommandFlags"]
        ),
        // `ollin doctor`: ask this machine what it can run. It links the framework
        // because the report is the framework's own (Core/Doctor.swift), which is
        // what lets the tests read exactly what the command prints, and because the
        // shader check is a real compile on the real device.
        .executableTarget(
            name: "OllinDoctor",
            dependencies: ["Ollin"]
        ),
        // `ollin check`: compile a shader file on the real device and report what it
        // found. It links the framework because the point is to compile the shader
        // exactly the way a running sketch would, through the same compose path, so a
        // shader that passes here cannot fail in a window.
        .executableTarget(
            name: "OllinCheck",
            dependencies: ["Ollin"]
        ),
        // The generator's window. Shows each starting point by *running* it, so
        // what you pick is what you get; it compiles a template through the same
        // loader the gallery uses, hence the satellite links and -export_dynamic
        // that every sketch-loading host needs.
        .executableTarget(
            name: "OllinProjectGenerator",
            dependencies: ["Ollin", "OllinRuntime", "OllinProjects"] + Satellite.allCases.map(\.dependency),
            path: "Sources/OllinProjectGenerator",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-export_dynamic"])
            ]
        ),
        // Vendored libtess2 (GLU-tessellator lineage), the polygon triangulator
        // behind concave/holed `Shape` fills. Bundled third-party C source under
        // its own SGI-B license; see External/CLibtess2/README.md and the
        // repo-root THIRD-PARTY-NOTICES.md. Wrapped behind Ollin's own API; the
        // C symbols are not part of Ollin's public surface. The upstream
        // Source/ + Include/ split is preserved so its relative includes resolve;
        // `publicHeadersPath: Include` exposes only tesselator.h. Its asserts are
        // off in every configuration (NDEBUG, as the web page's build of the same
        // source has always had it): they check the sweep's own ordering against
        // a sketch's input, and a folded ring that put it out of order took a
        // live window down rather than drawing a poor fill.
        .target(
            name: "CLibtess2",
            path: "External/CLibtess2",
            exclude: ["LICENSE.txt", "README.md"],
            publicHeadersPath: "Include",
            cSettings: [.define("NDEBUG")]
        ),
        // The stroke and fill expander the renderer and the web page share: the
        // fringe expander's geometry, the convex fan, the tessellator's glue,
        // and the record a stroke or a fill travels in on the page. Plain Swift
        // over the C tessellator with nothing from Foundation, because the same
        // files compile to WebAssembly as the page's player part
        // (Scripts/build-web-expander.sh), which is what lets a stroke cross as
        // its points and still land where the Mac put it.
        .target(
            name: "OllinExpander",
            dependencies: ["CLibtess2"]
        ),
        // Vendored Hosek-Wilkie analytic sky model (RGB path): Lukas Hosek and
        // Alexander Wilkie's coefficient dataset + configuration code, the model
        // behind the procedural-sky environment (`Environment.sky`). Bundled
        // third-party C source under its own 3-clause BSD license. See
        // External/CHosekWilkie/README.md and the repo-root THIRD-PARTY-NOTICES.md.
        // Wrapped behind Ollin's own API (the `arhosek_*` symbols stay off Ollin's
        // public surface); the upstream model + private headers live in Source/,
        // and `publicHeadersPath: Include` exposes only the thin Ollin-authored
        // ollin_hosek_bridge.h.
        .target(
            name: "CHosekWilkie",
            path: "External/CHosekWilkie",
            exclude: ["LICENSE", "README.md"],
            publicHeadersPath: "Include"
        ),
        // Vendored MikkTSpace (Morten S. Mikkelsen's tangent-space generator),
        // the standard the glTF 2.0 spec names for computing vertex tangents
        // when a normal-mapped model authors none, and the basis normal-map
        // bakers target, so generated tangents match baked textures. Bundled
        // third-party C source under its zlib-style per-file notice; see
        // External/CMikkTSpace/README.md and the repo-root
        // THIRD-PARTY-NOTICES.md. Wrapped behind Ollin's own API; the C symbols
        // are not part of Ollin's public surface.
        .target(
            name: "CMikkTSpace",
            path: "External/CMikkTSpace",
            exclude: ["LICENSE.txt", "README.md"],
            publicHeadersPath: "Include"
        ),
        // Vendored spectral color data: the three BT.709 reflectance basis
        // spectra from Mallett & Yuksel's "Spectral Primary Decomposition for
        // Rendering with sRGB Reflectance" (EGSR 2019) reference implementation,
        // plus the CIE 1931 observer and D65 illuminant tables it ships, all at
        // 380-780 nm in 5 nm steps. Bundled third-party data under its MIT
        // license; see External/CSpectralData/README.md and the repo-root
        // THIRD-PARTY-NOTICES.md. Wrapped behind Ollin's own API (`Spectrum`,
        // paint mixing, the spectral filters); the C symbols stay off Ollin's
        // public surface.
        .target(
            name: "CSpectralData",
            path: "External/CSpectralData",
            exclude: ["LICENSE", "README.md"],
            publicHeadersPath: "Include"
        ),
        // Vendored Clipper2 (Angus Johnson's polygon clipping + offsetting
        // library, C++), the engine behind `Shape`'s booleans (union/
        // intersection/subtracting/symmetricDifference) and `offset(by:join:)`.
        // Bundled third-party C++ source under its own Boost Software License;
        // see External/CClipper2/README.md and the repo-root
        // THIRD-PARTY-NOTICES.md. Wrapped behind Ollin's own API; Swift imports
        // only the thin C shim in include/ (no C++ interop), so the
        // `Clipper2Lib` symbols stay off Ollin's public surface. The upstream
        // include/ + src/ layout is preserved under Clipper2Lib/ so its
        // `#include "clipper2/…"` directives resolve.
        .target(
            name: "CClipper2",
            path: "External/CClipper2",
            exclude: ["LICENSE", "README.md"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("Clipper2Lib/include")
            ],
            linkerSettings: [
                .linkedLibrary("c++")
            ]
        ),
        // Vendored Box2D (Erin Catto's 2D rigid-body engine, v3, pure C),
        // the solver behind OllinPhysics' rigid-body `World`/`Body`. Bundled
        // third-party C source under its own MIT license; see
        // External/CBox2D/README.md and the repo-root THIRD-PARTY-NOTICES.md.
        // Wrapped behind Ollin's own API; the `b2*` symbols are not part of
        // Ollin's public surface. The upstream src/ + include/ split is
        // preserved so its `#include "box2d/…"` directives resolve;
        // `include/module.modulemap` exposes the `box2d/box2d.h` umbrella, and
        // the upstream CMakeLists/natvis are excluded from the build.
        .target(
            name: "CBox2D",
            path: "External/CBox2D",
            exclude: ["LICENSE", "README.md", "src/CMakeLists.txt", "src/box2d.natvis"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include")
            ]
        ),
        // Vendored Jolt Physics (Jorrit Rouwe's multi-core 3D rigid-body
        // engine, C++17), the solver behind OllinPhysics' 3D `World3D`/`Body3D`
        // API. Bundled third-party C++ source under its own MIT license; see
        // External/CJolt/README.md and the repo-root THIRD-PARTY-NOTICES.md.
        // Wrapped behind Ollin's own API: Swift imports only the C bridge in
        // include/ (no C++ interop), so the `JPH` symbols stay off Ollin's
        // public surface. The upstream Jolt/ subtree is preserved so its
        // `#include <Jolt/...>` directives resolve via the `.` header search
        // path; the GPU compute backends, HLSL shaders, and debug renderer are
        // present on disk but excluded from the build (their `JPH_USE_*` and
        // `JPH_DEBUG_RENDERER` gates stay off).
        .target(
            name: "CJolt",
            path: "External/CJolt",
            exclude: [
                "LICENSE", "README.md",
                "Jolt/Jolt.cmake", "Jolt/Jolt.natvis",
                "Jolt/Physics/Collision/Shape/TaperedCapsuleShape.gliffy",
                "Jolt/Shaders", "Jolt/Renderer",
                "Jolt/Compute/MTL", "Jolt/Compute/DX12", "Jolt/Compute/VK",
                "Jolt/Compute/CPU",
            ],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("."),
                // The library's own debug checks are on unless this (or NDEBUG) is
                // defined, and its asserts compile to a trap: a full contact buffer, a
                // condition it reports and recovers from, stopped the process. The
                // shim reads the step's error flags instead (`World3D.lastError`).
                .define("JPH_NO_DEBUG")
            ],
            linkerSettings: [
                .linkedLibrary("c++")
            ]
        ),
        // Vendored Syphon Framework (Metal subset): the IOSurface-backed GPU
        // frame-sharing engine behind `OllinSyphon`. Bundled third-party
        // Objective-C source under its own BSD 2-Clause license; see
        // External/CSyphon/README.md and the repo-root THIRD-PARTY-NOTICES.md.
        // Wrapped behind Ollin's own API; the `Syphon*` symbols are not part of
        // Ollin's public surface. `include/` holds a curated umbrella +
        // module.modulemap exposing only the Metal server/client + directory;
        // the implementation headers sit in the target root (found via the `.`
        // header search path). The upstream `Syphon_Prefix.pch` is excluded from
        // the source set: a prefix header can only be forced into every file
        // with `-include`, which is an unsafe flag, and a target carrying one
        // cannot be reached through a package depended on by version, so
        // `import OllinSyphon` failed to resolve for anybody outside this
        // checkout. Each `.m` imports `OllinSyphonPrefix.h` instead, which is
        // ours and does what the prefix did. Syphon is ARC, so no
        // `-fno-objc-arc`.
        .target(
            name: "CSyphon",
            path: "External/CSyphon",
            exclude: ["License.txt", "README.md", "Syphon_Prefix.pch"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("include")
            ],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOKit"),
                .linkedFramework("Cocoa")
            ]
        ),
        // Audio: amplitude + FFT analysis (Accelerate/vDSP) of microphone, file,
        // and oscillator sources over AVAudioEngine, plus modest tone generation.
        // A satellite library (like OllinRuntime) so the drawing core stays free
        // of AVFoundation; sketches opt in with `import OllinAudio`.
        .target(
            name: "OllinAudio",
            dependencies: ["Ollin"],
            // The small sampled instrument, generated by
            // Scripts/make-sample-instrument.swift rather than sourced, so the
            // framework carries no third-party audio. Copied rather than
            // processed: the loader opens the .sfz and the .wav files beside
            // it by name, exactly as it opens a library a sketch points at.
            resources: [.copy("Resources/Struck")]
        ),
        // OSC: send/receive OSC messages over UDP via Network.framework, with the
        // OSC 1.0 wire format implemented from the spec (no vendored library). A
        // satellite library (like OllinAudio) so the drawing core stays free of
        // networking; sketches opt in with `import OllinOSC`. Depends on Ollin
        // only to bind an incoming address onto a `@Param` parameter.
        .target(
            name: "OllinOSC",
            dependencies: ["Ollin"]
        ),
        // DMX: drive lighting rigs over Art-Net and sACN (ANSI E1.31), both
        // wire formats written from their published specs (no vendored
        // library), via Network.framework UDP. A satellite (like OllinOSC) so
        // the drawing core stays free of networking; sketches opt in with
        // `import OllinDMX`. Depends on Ollin for `Color` and to bind an
        // incoming channel onto a `@Param` parameter.
        .target(
            name: "OllinDMX",
            dependencies: ["Ollin"]
        ),
        // Laser: drive a show laser from `draw()`. The point optimizer (spacing,
        // corner and blanking dwell, path order, the point budget) and the
        // safety rules are the substance; the two sinks are a network DAC's
        // wire protocol and the ILDA file format, both written from their
        // published specs (no vendored library). A satellite (like OllinOSC) so
        // the drawing core stays free of networking; sketches opt in with
        // `import OllinLaser`. Depends on Ollin for the geometry and color
        // types, and for the greedy path tour the plotter path already walks.
        .target(
            name: "OllinLaser",
            dependencies: ["Ollin"]
        ),
        // MIDI: receive from and send to MIDI gear over Core MIDI, with the MIDI
        // 1.0 message format parsed/encoded from the spec (no vendored library). A
        // satellite library (like OllinOSC) so the drawing core stays free of Core
        // MIDI; sketches opt in with `import OllinMIDI`. Depends on Ollin only to
        // bind an incoming control onto a `@Param` parameter.
        .target(
            name: "OllinMIDI",
            dependencies: ["Ollin"]
        ),
        // Link: join the local network's shared tempo-and-phase session, the
        // de-facto standard most music apps speak, so a sketch and the rig move
        // on one beat. Peer discovery (UDP multicast), the ping/pong clock-offset
        // measurement, and the session timeline consensus are all implemented
        // independently from published protocol documentation (no vendored SDK),
        // over BSD sockets because the protocol needs precise per-interface
        // multicast control (a shared well-known port, per-interface membership
        // and loopback). A satellite (like OllinOSC) so the drawing core stays
        // free of networking; sketches opt in with `import OllinLink`. Depends
        // on nothing beyond Foundation.
        .target(
            name: "OllinLink"
        ),
        // MQTT: publish to and subscribe on a broker over TCP, with the MQTT
        // 3.1.1 wire format written from its published specification (no vendored
        // library). A satellite (like OllinOSC) so the drawing core stays free of
        // networking; sketches opt in with `import OllinMQTT`. Depends on Ollin
        // only to bind an incoming topic onto a `@Param` parameter.
        .target(
            name: "OllinMQTT",
            dependencies: ["Ollin"]
        ),
        // Haptics: a designed pattern of taps and hums played beside the frame,
        // so touch joins pixels and sound as an output. Two back ends behind one
        // seam: the window system's trackpad performer (three feelings, one
        // strength, so a pattern is planned into knocks first) and Core Haptics
        // where a full engine exists. A satellite (like OllinOSC) so the drawing
        // core stays free of both. Depends on Ollin for the `Sketch` calls.
        .target(
            name: "OllinHaptics",
            dependencies: ["Ollin"]
        ),
        // Serial: the classic physical-computing loop over a USB serial device,
        // discovered through IOKit and driven through POSIX termios (no vendored
        // library). Framing stays at text lines and raw bytes; higher protocols
        // are sketch or extension territory. A satellite (like OllinOSC) so the
        // drawing core stays free of IOKit; sketches opt in with `import
        // OllinSerial`. Depends on Ollin only to bind the incoming stream onto
        // a `@Param` parameter.
        .target(
            name: "OllinSerial",
            dependencies: ["Ollin"]
        ),
        // Remote: the sketch's `@Param` inspector served over the local network
        // as a touch surface: one small HTTP + WebSocket listener, the page a
        // bundled resource, values riding the same `ParamStored` payloads the
        // hosts persist. A satellite (like OllinOSC) so the drawing core stays
        // free of Network.framework; sketches opt in with `import OllinRemote`.
        .target(
            name: "OllinRemote",
            dependencies: ["Ollin"],
            resources: [.copy("Resources/surface.html")]
        ),
        // Room: several machines on one local network drawing one piece, over
        // MultipeerConnectivity, so there is no server and no address to type.
        // Values, shared `@Param` parameters, and one agreed clock travel between
        // them. A satellite (like OllinOSC) so the drawing core stays free of
        // MultipeerConnectivity; sketches opt in with `import OllinRoom`.
        .target(
            name: "OllinRoom",
            dependencies: ["Ollin"]
        ),
        // Physics: a small Verlet world (particles, springs, and disk collisions)
        // stepped each frame so motion can come from simulation. A satellite
        // library (like OllinAudio) so it stays opt-in; it depends on Ollin only
        // for the `Vector2`/`Rectangle` geometry types, no other framework.
        .target(
            name: "OllinPhysics",
            dependencies: ["Ollin", "CBox2D", "CJolt"]
        ),
        // Computer vision: the Mac's camera over AVFoundation plus Apple Vision /
        // Core ML perception, wrapped behind Ollin's own typed trackers and result
        // values (the Vision substrate stays private and swappable). A satellite
        // (like OllinAudio) so the drawing core stays free of AVFoundation/Vision;
        // sketches opt in with `import OllinVision`. Depends on Ollin for the
        // `Image`/`Vector2`/`Rectangle` types results map onto.
        .target(
            name: "OllinVision",
            dependencies: ["Ollin", "COllinHeapWalk"]
        ),
        // The walk that finds the pixel buffers the 3D body pose request leaves
        // behind. Kept in C because it runs with the allocator locked and must
        // not take or return memory, which generic Swift in a debug build does.
        .target(
            name: "COllinHeapWalk",
            path: "Sources/COllinHeapWalk",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreVideo"),
            ]
        ),
        // Syphon: publish/consume live GPU frames to/from other Mac apps over the
        // vendored Syphon Framework, wrapped behind Ollin's own SyphonServer /
        // SyphonClient. A satellite (like OllinOSC) so the drawing core stays free
        // of the dependency; depends on Ollin for the extension seam + `Image`.
        .target(
            name: "OllinSyphon",
            dependencies: ["Ollin", "CSyphon"]
        ),
        // Virtual camera: publish the sketch's rendered frames to the Ollin
        // Camera system extension over its CMIO sink stream (IOSurface-backed,
        // no CPU round-trip), so webcam apps and browsers read the sketch as a
        // camera. A satellite so the drawing core stays free of CoreMediaIO;
        // depends on Ollin for the rendered-texture extension seam.
        .target(
            name: "OllinCamera",
            dependencies: ["Ollin"]
        ),
        // Video playback: a `VideoPlayer` over AVPlayer that surfaces each decoded
        // frame as a texture-backed `Image` (CVMetalTextureCache, no CPU round-trip)
        // a sketch draws with `drawImage`. A satellite (like OllinAudio) so the
        // drawing core stays free of AVFoundation playback; sketches opt in with
        // `import OllinVideo`.
        .target(
            name: "OllinVideo",
            dependencies: ["Ollin"]
        ),
        // Record3D RGBD recordings: a `Record3DRecording` that opens a `.r3d` clip
        // (a ZIP of a metadata JSON + per-frame JPEG color, LZFSE float32 depth, and
        // confidence) and unprojects each frame into a `PointCloud`. Native decode
        // only (Foundation/Compression/ImageIO); the `.r3d` format is read clean-room
        // from its public structure. A satellite (like OllinVideo) so the core stays
        // lean; sketches opt in with `import OllinRecord3D`.
        .target(
            name: "OllinRecord3D",
            dependencies: ["Ollin", "OllinUSBMux"]
        ),
        // Shared usbmuxd transport: the publicly-documented protocol that tunnels a
        // TCP connection to a USB-tethered iPhone (the plumbing Xcode and
        // libimobiledevice use). Extracted from OllinRecord3D so OllinPhone shares
        // it; `package`-level surface, no library product: it's transport plumbing,
        // not public API. No dependencies (pure Foundation/Darwin).
        .target(
            name: "OllinUSBMux"
        ),
        // The Ollin iPhone capture app's Mac client: reads a tethered phone's live
        // on-device ARKit sensor stream (body pose, device motion) over the usbmuxd
        // tunnel. A satellite (like OllinRecord3D) so the drawing core stays lean.
        // PhoneWire.swift is shared verbatim with the iOS app (Apps/OllinPhoneApp),
        // so it imports only Foundation/simd, never Ollin.
        .target(
            name: "OllinPhone",
            dependencies: ["Ollin", "OllinUSBMux"]
        ),
        // Screen and window capture: a `ScreenCapture` over ScreenCaptureKit that
        // surfaces any window or display as a texture-backed `Image` (IOSurface
        // straight into a Metal texture, no CPU round-trip) and as a `FrameSource`
        // the vision trackers read. A satellite (like OllinVideo) so the drawing
        // core stays free of ScreenCaptureKit, and so the screen-recording consent
        // belongs to sketches that ask for it.
        .target(
            name: "OllinScreen",
            dependencies: ["Ollin"]
        ),
        // Game controllers: sticks, triggers, buttons, motion and a touchpad,
        // polled once a frame and read as plain values in `draw()`. A
        // satellite (like OllinScreen) so the drawing core stays free of
        // GameController, and because a controller reaches the process from a
        // system service rather than through the view, so it needs none of the
        // AppKit/UIKit plumbing the mouse and keyboard do.
        .target(
            name: "OllinController",
            dependencies: ["Ollin"]
        ),
        // Bluetooth Low Energy: a sensor in the room read as values in
        // `draw()`, over CoreBluetooth. A satellite (like OllinSerial) so the
        // drawing core stays free of CoreBluetooth. The radio itself sits
        // behind a small internal seam, which is what lets the whole reading
        // path be tested with no radio and no second device in the room.
        .target(
            name: "OllinBluetooth",
            dependencies: ["Ollin"]
        ),
        // The bundled sample photographs, as `SamplePhoto` values that load
        // through the library's own bundle. The JPEGs are `.process`ed so they
        // land flat in the bundle root, within reach of `url(forResource:)`.
        // Their credits and terms are in THIRD-PARTY-NOTICES.md.
        .target(
            name: "OllinSamplePhotos",
            dependencies: ["Ollin"],
            resources: [.process("Resources")]
        ),
        // The bundled sample 3D models, as `SampleModel` values that load
        // through the library's own bundle: one `.glb` per model, its textures
        // packed inside. Their credits and terms are in THIRD-PARTY-NOTICES.md.
        .target(
            name: "OllinSampleModels",
            dependencies: ["Ollin"],
            resources: [.process("Resources")]
        ),
        // The structs shared between Swift and the Metal shaders (`OllinVertex`,
        // `Uniforms`, `SDFInstance`) are defined once in a C header so their
        // memory layout can't drift between the two sides. This thin C module
        // makes that header importable from Swift; its umbrella header
        // re-includes the canonical file, which lives beside the shader segments
        // (see Sources/Ollin/Renderer/OllinShaderTypes.h).
        .target(
            name: "COllinShaders",
            path: "Sources/COllinShaders",
            publicHeadersPath: "include"
        ),
        .target(
            name: "Ollin",
            dependencies: ["CLibtess2", "CClipper2", "COllinShaders", "CHosekWilkie", "CMikkTSpace",
                           "CSpectralData",
                           // The web export cuts the page's shaders from the framework's
                           // own Metal text through the Metal-to-GLSL rewriter.
                           "OllinShaderText",
                           // The stroke and fill expander, shared with the web page.
                           "OllinExpander",
                           // The flag table a sketch's `--help` prints.
                           "OllinCommandFlags"],
            // Declaring the `.metal` files as resources makes SwiftPM copy them
            // into the target's resource bundle and synthesize `Bundle.module`,
            // which MetalRenderer.loadLibrary reads and concatenates (ShaderCore
            // first, then the rest) into one library it compiles at runtime. Use
            // `.copy` so the *raw source* ships: on current toolchains `.process`
            // instead precompiles a single `default.metallib`, which can't carry
            // the device-conditional `OLLIN_RT_SHADOWS` define (ray-traced point
            // shadows on a capable GPU). Runtime compilation is what makes that
            // variant, the hot-reload seam, and user shaders possible.
            //
            // `OllinShaderTypes.h` ships beside them: the runtime shader compiler
            // has no include path, so MetalRenderer splices this header into the
            // concatenated source in place of its `#include` directive.
            resources: [
                .copy("Renderer/OllinShaderLib.metal"),
                .copy("Renderer/ShaderCore.metal"),
                .copy("Renderer/ShaderShapes.metal"),
                .copy("Renderer/ShaderCombinator.metal"),
                .copy("Renderer/Shader3D.metal"),
                .copy("Renderer/ShaderRaymarch.metal"),
                .copy("Renderer/ShaderStrands.metal"),
                .copy("Renderer/ShaderStrokes.metal"),
                .copy("Renderer/ShaderFills.metal"),
                .copy("Renderer/ShaderFourier.metal"),
                .copy("Renderer/ShaderOcean.metal"),
                .copy("Renderer/ShaderEffects.metal"),
                .copy("Renderer/ShaderCombine.metal"),
                .copy("Renderer/ShaderFlare.metal"),
                .copy("Renderer/ShaderGI.metal"),
                .copy("Renderer/ShaderCaustics.metal"),
                .copy("Renderer/ShaderSim.metal"),
                .copy("Renderer/ShaderPatterns.metal"),
                .copy("Renderer/ShaderRadiance.metal"),
                .copy("Renderer/ShaderIBL.metal"),
                .copy("Renderer/ShaderPathTrace.metal"),
                .copy("Renderer/ShaderVolume.metal"),
                .copy("Renderer/OllinShaderTypes.h"),
                // Cozette (MIT): the bundled default bitmap font, loaded at
                // runtime by BitmapFont.builtin via the BDF parser. License kept
                // beside it; see THIRD-PARTY-NOTICES.md.
                .copy("Resources/cozette.bdf"),
                .copy("Resources/Cozette-LICENSE.txt"),
                // Hershey Sans (futural): the bundled default stroke font, loaded
                // at runtime by StrokeFont.builtin via the .jhf parser. Public
                // domain; provenance recorded beside it and in THIRD-PARTY-NOTICES.
                .copy("Resources/futural.jhf"),
                .copy("Resources/Hershey-NOTICE.txt"),
                // Built-in matcap (material-capture) sphere textures, loaded at
                // runtime by Matcap.chrome/clay/jade/… The whole directory is copied
                // (a Matcaps/ subdirectory in the bundle), CC0 license kept beside
                // them; derived from Blender's CC0 matcaps, see THIRD-PARTY-NOTICES.md.
                .copy("Resources/Matcaps"),
                // Built-in HDRI environment maps for image-based lighting, loaded at
                // runtime by Environment.studio/sunset/… (equirectangular EXR, half-float
                // PIZ so ImageIO decodes them). CC0; per-file provenance + credits in the
                // resource LICENSE file and THIRD-PARTY-NOTICES.md.
                .copy("Resources/Environments"),
                .copy("Resources/LTC"),
                // The bundled color look (`ColorLUT.warmPrint`), a `.cube` file
                // written by Ollin itself; the rules it was made from are in
                // its header.
                .copy("Resources/Looks"),
                // The stroke and fill expander compiled to WebAssembly, the
                // player part a web page carries when its strokes and fills
                // travel as points, with the manifest naming the toolchain and
                // the sources it was built from (Scripts/build-web-expander.sh).
                .copy("Resources/WebExpander.wasm"),
                .copy("Resources/WebExpander.json")
            ]
        ),
        // The runnable example sketches are their own package, in Examples/.
        // SwiftPM builds every target of the root package and offers no way to
        // scope a build to the tests and their dependencies, so declaring them
        // here links 350 sketch executables no test depends on into every
        // `swift test` (measured cold: 7m23s and 13 GB with them, 1m30s and
        // 1.7 GB without).
        // Nothing reaches an example through its target: the gallery and the live
        // hosts all compile a sketch from its source file. See Examples/Package.swift.
        // Render-correctness snapshot tests: render small deterministic sketches
        // off-screen (the `--export` path) and diff them against committed
        // reference PNGs in `References/`. Regenerate the references with
        // `OLLIN_RECORD_SNAPSHOTS=1 swift test`. Skips when no Metal device.
        .testTarget(
            name: "OllinTests",
            dependencies: ["Ollin", "COllinShaders", "OllinProjects", "OllinSceneImport",
                           "OllinShaderText", "OllinWebGate", "OllinExpander", "OllinTestSupport"],
            resources: [.copy("References")]
        ),
        // DSP correctness for the audio analyzer: feed synthesized signals and
        // check amplitude and the spectrum peak bin. GPU-independent, so it runs
        // in CI alongside the rest of the GPU-free tests.
        .testTarget(
            name: "OllinAudioTests",
            dependencies: ["Ollin", "OllinAudio", "OllinTestSupport"]
        ),
        // OSC correctness: wire-format encode/decode round-trips (every arg type,
        // padding edges, malformed input rejected without trapping) plus an
        // in-process UDP loopback. GPU-independent, so it runs in CI too.
        .testTarget(
            name: "OllinOSCTests",
            dependencies: ["OllinOSC", "OllinTestSupport"]
        ),
        // DMX correctness: golden-byte encodes against the published packet
        // layouts, decode round-trips, malformed input rejected without
        // trapping, the pure send cadence (change detection, repeats,
        // keep-alives), receiver priority/sequence/terminate rules over
        // crafted datagrams, plus an in-process UDP loopback. GPU-independent
        // (so it runs in CI) except the LED map's one end-to-end frame pin,
        // which is Metal-gated. Ollin is named for the geometry types the LED
        // map speaks (`Vector2`, `Rectangle`, `Color`).
        .testTarget(
            name: "OllinDMXTests",
            dependencies: ["Ollin", "OllinDMX", "OllinTestSupport"]
        ),
        // Laser correctness: the optimizer's rules measured on the stream it
        // produces (spacing, corners kept, dwell counts, travel ordering, the
        // budget), the safety rules verified red by sabotage, golden bytes for
        // the DAC commands and the ILDA records against both published specs,
        // an ILDA file read back through an in-test parser, and an end-to-end
        // loopback against a fake DAC that speaks the protocol on localhost.
        // GPU-independent, so it runs in CI.
        .testTarget(
            name: "OllinLaserTests",
            dependencies: ["Ollin", "OllinLaser", "OllinTestSupport"]
        ),
        // MIDI correctness: MIDI 1.0 / UMP parse+encode round-trips (every message
        // kind, malformed/non-1.0 words rejected without trapping); Core MIDI-free,
        // so it runs in CI. The loopback self-test needs the Core MIDI server and
        // skips when it's unavailable.
        .testTarget(
            name: "OllinMIDITests",
            dependencies: ["OllinMIDI", "OllinTestSupport"]
        ),
        // Link correctness: wire round-trips pinned against a real captured
        // packet, the pure timing math (phase encoding, timeline continuity),
        // the session state machine (timeline priority, transport last-writer,
        // arbitration, continuity reset) driven with synthetic clocks, and a
        // two-instance loopback convergence test over real UDP multicast.
        // GPU-independent, so it runs in CI too.
        .testTarget(
            name: "OllinLinkTests",
            dependencies: ["OllinLink", "OllinTestSupport"]
        ),
        // MQTT correctness: wire round-trips for every packet kind against the
        // published layouts, the remaining-length field at its boundaries, the
        // topic-filter matching table from the specification, payload readings,
        // and a full session (connect, subscribe, both service levels, the will
        // on a dropped socket, keep-alive, reconnection and resend) against an
        // in-process broker on the loopback. GPU-independent, so it runs in CI.
        .testTarget(
            name: "OllinMQTTTests",
            dependencies: ["Ollin", "OllinMQTT", "OllinTestSupport"]
        ),
        // Haptics correctness, hardware-free on purpose: the pattern algebra
        // (composing, moving, scaling, reversing), the trackpad plan as a pure
        // function (rate coding, fades thinning the train, the silence floor,
        // the spacing rule), the Core Haptics translation read back off the
        // built system pattern, and the hub's scheduling and spacing against a
        // fake performer and a fake clock. Runs in CI.
        .testTarget(
            name: "OllinHapticsTests",
            dependencies: ["Ollin", "OllinHaptics"]
        ),
        // Serial correctness: line reassembly over every line-ending convention
        // and chunking (pure, runs everywhere), device matching, value parsing,
        // plus an end-to-end loopback over a pty pair: the replica side opens as
        // a real SerialPort, so open/read/drain/bind/write and the EOF
        // disconnect all run against a live descriptor with no hardware.
        .testTarget(
            name: "OllinSerialTests",
            dependencies: ["Ollin", "OllinSerial", "OllinTestSupport"]
        ),
        // Remote correctness, socket-free on purpose: the HTTP head parse, the
        // WebSocket accept key and frame codec (pure functions), the descriptor
        // snapshot built from a real sketch's parameters, and a queued set
        // applied through beforeDraw. The wire pieces never open a port here.
        .testTarget(
            name: "OllinRemoteTests",
            dependencies: ["Ollin", "OllinRemote", "OllinTestSupport"]
        ),
        // Room correctness, network-free on purpose: the frame codec and its
        // refusals (pure functions over bytes), the service name rules, the clock
        // arithmetic, and two whole rooms talking to each other over a transport
        // that lives in memory. No socket is opened here.
        .testTarget(
            name: "OllinRoomTests",
            dependencies: ["Ollin", "OllinRoom"]
        ),
        // Physics correctness: Verlet integration (a body falls the expected
        // distance under gravity), spring rest-length restoration, pinned bodies
        // staying put, disk collisions separating overlap, and wall bounce. No
        // GPU, so it runs in CI.
        .testTarget(
            name: "OllinPhysicsTests",
            dependencies: ["OllinPhysics", "CBox2D", "CJolt"]
        ),
        // Vision correctness: the normalized↔canvas coordinate mapping (pure, runs
        // everywhere) plus a soft-skipping still-image face detection (renders a
        // simple synthetic image and tolerates a no-detection result, so it never
        // fails CI but verifies the path end-to-end when the model is present).
        // OllinVideo is here for the frame-source seam's end-to-end test: a
        // tracker running over a playing VideoPlayer.
        .testTarget(
            name: "OllinVisionTests",
            dependencies: ["Ollin", "OllinVision", "OllinVideo", "OllinSamplePhotos", "OllinTestSupport"],
            resources: [.copy("Recordings")]
        ),
        // Syphon correctness: a directory smoke test (always on) plus a
        // Metal-gated in-process publish→discover→receive loopback that
        // soft-skips if the announcement doesn't surface (Mach-restricted
        // sandbox). Uses the vendored CSyphon to stand up the publisher.
        .testTarget(
            name: "OllinSyphonTests",
            dependencies: ["Ollin", "OllinSyphon", "CSyphon", "OllinTestSupport"]
        ),
        // Virtual-camera publish client: the connect failure path (always on),
        // the GPU letterbox pass (Metal-gated), and a soft-gated end-to-end
        // push that runs for real where the Ollin Camera extension is installed.
        .testTarget(
            name: "OllinCameraTests",
            dependencies: ["Ollin", "OllinCamera"]
        ),
        // Video correctness: writes a tiny clip with AVAssetWriter, then checks
        // metadata loading and CPU frame snapshots; the GPU texture path is
        // Metal-gated. Soft-skips where the headless environment can't encode
        // or decode, so it never fails CI for environmental reasons.
        .testTarget(
            name: "OllinVideoTests",
            dependencies: ["Ollin", "OllinVideo", "OllinTestSupport"]
        ),
        // Screen capture: the source-matching rules (pure, and the part a sketch
        // actually writes) plus the permission surface, then an end-to-end
        // capture that soft-skips where the screen-recording permission is off,
        // so it never fails CI for a consent the machine can't grant itself.
        .testTarget(
            name: "OllinScreenTests",
            dependencies: ["Ollin", "OllinScreen", "OllinTestSupport"]
        ),
        // Controller reading correctness. A synthetic `GCController` is a real
        // controller object the system never lists, so the tests inject one
        // through the hub's source seam and drive the shipped read path with
        // no hardware attached.
        .testTarget(
            name: "OllinControllerTests",
            dependencies: ["Ollin", "OllinController"]
        ),
        // Bluetooth reading correctness, radio-free on purpose: a stand-in
        // backend plays the part of the radio, so discovery, matching,
        // connecting, subscribing, the value cache, the drain, the parameter
        // binding, polling, and the reconnect all run exactly as shipped with
        // nothing switched on. The value formats are checked against the
        // standard's own byte layouts.
        .testTarget(
            name: "OllinBluetoothTests",
            dependencies: ["Ollin", "OllinBluetooth"]
        ),
        // Record3D decode correctness: synthesizes a tiny `.r3d` in memory (a ZIP
        // of metadata + one JPEG + one LZFSE depth/confidence buffer) and checks
        // the ZIP read, metadata/intrinsics parse, depth round-trip, depth-grid
        // derivation, and the unprojection into a point cloud. GPU-free, so it
        // runs in CI with no committed binary asset.
        .testTarget(
            name: "OllinRecord3DTests",
            dependencies: ["Ollin", "OllinRecord3D", "OllinUSBMux", "OllinTestSupport"]
        ),
        // Phone sensor-stream wire format: encode/decode round-trips for the motion
        // and body-pose messages (GPU-free, CI-safe), plus a live-gated test that
        // pulls a frame off a connected phone running the capture app and soft-skips
        // without one (the Record3D pattern).
        .testTarget(
            name: "OllinPhoneTests",
            dependencies: ["Ollin", "OllinPhone", "OllinUSBMux"]
        ),
        // The project generator: what each kind and template emits, and that the
        // emitted thing actually builds. The build check is the load-bearing one,
        // since a generated sketch that does not compile is worse than none, and
        // it runs headlessly with no GPU.
        .testTarget(
            name: "OllinProjectsTests",
            dependencies: ["OllinProjects"]
        ),
        // The sample photographs: every one decodes from the bundle at its
        // declared size, and every credit names a photographer and a source.
        .testTarget(
            name: "OllinSamplePhotosTests",
            dependencies: ["OllinSamplePhotos"]
        ),
        // The sample models: every one loads with triangles and a textured
        // material, stays under its size budget, and carries a complete credit.
        .testTarget(
            name: "OllinSampleModelsTests",
            dependencies: ["Ollin", "OllinSampleModels"]
        ),
        // The headless-browser gate the web tests share: a browser as a GLSL
        // compiler and as a page renderer. A regular target kept under `Tests/`
        // (a test target may depend on a library target, never on another test
        // target) with nothing but Foundation in it, so it builds in a second.
        .target(
            name: "OllinWebGate",
            path: "Tests/OllinWebGate"
        ),
        // What more than one test target shares, and a test target cannot
        // import another test target: the poll that probes before it reads
        // the clock (`waitFor`, with its `Timeout`), and the bytes of a
        // synthetic RGBD stream frame that both the decoder's suite and the
        // mutation harness build. A regular target under `Tests/` for the
        // same reason as the gate above, with nothing of Ollin's in it, so it
        // builds in a second and no suite's dependency graph grows.
        .target(
            name: "OllinTestSupport",
            path: "Tests/OllinTestSupport"
        ),
        // The seeded mutation harness the byte decoders run under: truncations,
        // bit flips, splices, and length fields pushed to their extremes, a seed
        // log written before every case so a trap names the input that caused
        // it. A regular target under `Tests/` for the same reason as the gate
        // above, with nothing but Foundation in it.
        .target(
            name: "OllinMutation",
            dependencies: ["COllinAllocationWatch"],
            path: "Tests/OllinMutation"
        ),
        // The harness's allocation watch: the allocator's logging hook, kept in
        // C because it runs inside the allocator and must not allocate, which
        // generic Swift in a debug build does.
        .target(
            name: "COllinAllocationWatch",
            path: "Tests/COllinAllocationWatch"
        ),
        // Bytes off a wire, and bytes in a file, never trap: every decoder that
        // reads a network or a cable (OSC and TUIO, MQTT, Link, the phone wire
        // both ways and the picture framing, the room, the HTTP head and the
        // WebSocket frames, OSCQuery's request and message routes, MIDI and
        // the timecode walk, Art-Net and sACN, the RGBD USB stream, the usbmux
        // reply, Firmata and the serial lines, the Bluetooth formats) and every
        // reader of a file a sketch is handed (looks, palettes, profiles,
        // timelines, music, light profiles, drawings, models and scenes,
        // recordings, sounds, instruments, shader text, tables, snapshots) run
        // under the harness. The one thing asserted is that every call comes
        // back: a value, a `nil`, or a throw. A trap is the failure; for a file,
        // so is setting aside memory a count declares before checking it, and
        // recursing into what it nests past a measured limit. The harness's own
        // self-tests prove each is caught. GPU-free, runs in CI.
        .testTarget(
            name: "OllinMutationTests",
            dependencies: ["OllinMutation", "Ollin", "OllinOSC", "OllinMQTT", "OllinLink", "OllinPhone",
                           "OllinRoom", "OllinRemote", "OllinMIDI", "OllinDMX", "OllinRecord3D",
                           "OllinUSBMux", "OllinSerial", "OllinBluetooth", "OllinAudio", "OllinPhysics",
                           "OllinProjects", "OllinShaderText", "OllinTestSupport"]
        ),
        // The Metal-to-GLSL rewriter: each rule pinned on a small source, and the
        // shader helper library translated whole and compiled in a headless
        // browser, since a rewrite that merely looks right is worth nothing.
        // The browser tests skip themselves where no browser is installed.
        .testTarget(
            name: "OllinShaderTextTests",
            dependencies: ["OllinShaderText", "OllinWebGate"]
        ),
        // The reference in the terminal: the page catalog, the markdown
        // renderer, the lookup, the search, and the example listing. Text in,
        // text out, and it reads the repository's own Docs and Examples
        // folders, so a page that stops rendering is caught here. The browser
        // gate plays the site's front-page ring, and skips itself where no
        // browser gives WebGL2.
        .testTarget(
            name: "OllinReferenceTests",
            dependencies: ["OllinReference", "OllinCommandFlags", "OllinWebGate"]
        ),
        // Editing a sketch's own source from the window it runs in: the scanner
        // that finds one draw call's numbers and writes the new ones. Text in,
        // text out, with no GPU and no compile, so it runs in a second.
        .testTarget(
            name: "OllinRuntimeTests",
            dependencies: ["Ollin", "OllinRuntime"]
        ),
    ],
    // The whole package builds in the Swift 6 language mode, so data-race safety
    // is enforced as errors everywhere: framework, hosts, and example sketches.
    swiftLanguageModes: [.v6],
    // Vendored Clipper2 (External/CClipper2) is C++17; this only affects how
    // C++ sources compile, nothing about the Swift side.
    cxxLanguageStandard: .cxx17
)
