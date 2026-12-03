// swift-tools-version: 6.0
import PackageDescription

// The example sketches, as a package of their own.
//
// Run one from this directory:
//
//     cd Examples
//     swift run Example-Basic-HelloCircle
//
// or from anywhere with `--package-path`:
//
//     swift run --package-path Examples Example-Basic-HelloCircle
//
// They live here rather than in the root manifest because SwiftPM builds every
// target of the root package, with no way to scope a build to the tests and
// their dependencies (`--target` and `--product` are both refused alongside
// `--build-tests`). With these 350 executables in the root package, running the
// tests also builds 350 sketch binaries that no test target depends on: a cold
// `swift test` measures 7m23s and 13 GB that way, against 1m30s and 1.7 GB with
// them declared here instead.
//
// Splitting them costs nothing at the seams, because nothing reaches an example
// through its *target*. The gallery, OllinLive, OllinLiveCoding and the figure
// runner all compile a sketch from its source file, finding the modules from
// their own binary's location and resolving `Bundle.module` to the sketch's own
// folder. These targets serve exactly two callers: `swift run Example-X`, and
// the build that checks every sketch still compiles against the current API.

// The satellite libraries a sketch can link beside the core. Typed (not raw
// strings) so a call site can't misspell one.
enum Satellite: String, CaseIterable {
    case audio = "OllinAudio"
    case osc = "OllinOSC"
    case dmx = "OllinDMX"
    case laser = "OllinLaser"
    case midi = "OllinMIDI"
    case link = "OllinLink"
    case serial = "OllinSerial"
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
    case mqtt = "OllinMQTT"
    case samplePhotos = "OllinSamplePhotos"
    case sampleModels = "OllinSampleModels"

    var dependency: Target.Dependency { .product(name: rawValue, package: "Ollin") }
}

// One example sketch = one line in the targets list. The target name is derived
// from the folder path ("Basic/HelloCircle" -> Example-Basic-HelloCircle), so
// name and path can't drift apart; satellite libraries go in the second argument
// and co-located assets in `resources:`.
func example(
    _ folder: String,
    _ satellites: [Satellite] = [],
    resources: [Resource]? = nil,
    exclude: [String] = [],
    dependencies extra: [Target.Dependency] = []
) -> Target {
    .executableTarget(
        name: "Example-" + folder.split(separator: "/").joined(separator: "-"),
        dependencies: [.product(name: "Ollin", package: "Ollin")]
            + satellites.map(\.dependency) + extra,
        path: folder,
        exclude: exclude,
        resources: resources
    )
}

let package = Package(
    name: "Examples",
    platforms: [
        .macOS("26.0")
    ],
    dependencies: [
        .package(path: "..")
    ],
    targets: [
        example("Basic/HelloCircle"),
        example("Basic/NormalizedCoordinates"),
        example("Basic/Guides"),
        example("Basic/Describing"),
        example("Export/Capture"),
        example("Export/Record", [.audio]),
        example("Export/VectorExport"),
        example("Export/Hatching"),
        example("Export/Toolpath"),
        example("Export/Embroidery"),
        example("Export/Drafting"),
        example("Export/LineDrawing"),
        example("Export/Cutout"),
        example("Export/LinearFrame"),
        example("Installation/Unattended"),
        example("Installation/Watched"),
        example("Installation/Hours"),
        example("Installation/Fitted"),
        example("Installation/ManyWindows"),
        example("Installation/ManyDisplays"),
        example("Installation/OverDesktop"),
        example("Installation/SecondView"),
        example("Effects/Layers"),
        example("Shapes/Combinators"),
        example("Shapes/CombinatorsGradient"),
        example("Shapes/CombinatorsStretch"),
        example("Shapes/CombinatorsJoinery"),
        example("Shapes/CombinatorsDetailing"),
        example("3D/Raymarching/RaymarchedReceiveShadow"),
        example("3D/Raymarching/RaymarchedStretch"),
        example("3D/Raymarching/RaymarchedEnvironment"),
        example("3D/Raymarching/RaymarchedBlocks"),
        example("3D/Raymarching/StandingField"),
        example("Effects/Feedback"),
        example("Effects/ScannedByItself"),
        example("Effects/Fourier", [.samplePhotos]),
        example("Effects/Aside"),
        example("Effects/FlowStreaks"),
        example("Effects/Defocus"),
        example("Rendering/Accumulation"),
        example("Effects/FilterCatalog", [.samplePhotos]),
        example("Effects/FilmLook"),
        example("Effects/InkDrawing", [.samplePhotos]),
        example("Effects/Brushwork", [.samplePhotos]),
        example("Effects/Coherence", [.samplePhotos]),
        example("Effects/Hatching"),
        example("Effects/Antialias"),
        example("Effects/Relight"),
        example("Effects/Glitter"),
        example("Effects/SoapFilm"),
        example("Effects/CrumpledFoil"),
        example("Effects/ChromeLettering"),
        example("Effects/Textures"),
        example("Effects/Phenomena"),
        example("Effects/TapeAndLens", [.samplePhotos]),
        example("Effects/WipesAndCopies", [.samplePhotos]),
        example("Effects/MeshGradient"),
        example("Effects/DistanceField"),
        example("Effects/LayerStyles"),
        example("Effects/Light"),
        example("Effects/Dispersion"),
        example("Simulation/GrayScott"),
        example("Simulation/PredatorPrey"),
        example("Simulation/Automata"),
        example("Simulation/Kuramoto"),
        example("Simulation/Crowd"),
        example("Simulation/LifeQuilt"),
        example("Simulation/MultiScaleTuring"),
        example("Simulation/Fluid"),
        example("Simulation/SelfWarp"),
        example("Simulation/Ripples"),
        example("Simulation/Watercolor"),
        example("Simulation/Wind"),
        example("Simulation/Attractor"),
        example("Simulation/Breeding"),
        example("Simulation/Evolution"),
        example("Simulation/Swarm"),
        example("Simulation/ParticleLife"),
        example("Simulation/ParticleLenia"),
        example("Simulation/SwarmChemistry"),
        example("Simulation/PrimordialParticles"),
        example("Simulation/Physarum"),
        example("Simulation/ParticleFluid"),
        example("Simulation/SoftBodies"),
        example("Effects/EscapeTime"),
        example("Effects/NewtonBasins"),
        example("Effects/Droste"),
        example("Effects/DomainColoring"),
        example("Effects/DiffusionCurves"),
        example("Effects/SeamlessClone", [.samplePhotos]),
        example("Effects/SummedArea"),
        example("Effects/GeneratorCatalog"),
        example("Effects/Cellular"),
        example("Effects/GaborNoise"),
        // Two washes combined twice: linear light beside pigment mixing, where
        // yellow over blue goes green rather than gray.
        example("Effects/PigmentMix"),
        example("Shaders/HelloShader", resources: [.copy("ripple.metal")]),
        example("Shaders/ShaderFilter"),
        example("Shaders/ShaderBlend"),
        example("Shaders/ShaderPaint"),
        example("Shaders/VisualSynth"),
        // The Visual chain's catalog: sources, warps, color, combines, and
        // modulations, a family at a time.
        example("Shaders/VisualCatalog"),
        example("Shaders/DomainWarp"),
        // Complex arithmetic on both sides of the GPU: a shader colors a ratio of
        // two moving points, and draw() lays the circles it is made of over it.
        example("Shaders/ComplexPlane"),
        // The imaginary part of a logarithm as a picture (the branch cut as a
        // seam), and a ratio of two cubics built from moving roots.
        example("Shaders/ImaginaryLog"),
        example("Shaders/Meromorphic"),
        // Light bent round a black hole: the camera and the sky in one shader
        // file, the light paths and the disk's physics in the file it includes.
        example("Shaders/BlackHole",
                resources: [.copy("blackhole.metal"), .copy("physics.metal")]),
        example("Rendering/ToneMapping"),
        example("Rendering/ColorOutput"),
        example("Rendering/DepthOfField"),
        example("Rendering/LineSpray"),
        example("Rendering/RetainedBatch"),
        example("Rendering/ViewBoxes"),
        example("Rendering/InstancedMesh"),
        example("Rendering/MeshField"),
        example("Rendering/Grassland"),
        example("Compute/CurlField"),
        // The kernels live in their own .metal file (highlighted, editor-checked);
        // .copy ships the source for Ollin's runtime compiler to read + splice.
        example("Compute/ReactionDiffusion", resources: [.copy("Kernels.metal")]),
        // Drives the raw SpatialHash, so it constructs OllinParticle buffers directly
        // and needs the shared-struct module (which the typed sims hide).
        example("Compute/NeighborSearch", dependencies: [.product(name: "COllinShaders", package: "Ollin")]),
        example("Compute/SteeredByAPicture"),
        example("3D/Geometry/PointCloud"),
        example("3D/Geometry/GestureMarks3D"),
        example("3D/Geometry/StrangeAttractor"),
        example("3D/Geometry/Transforms"),
        example("3D/Geometry/Carved"),
        example("3D/Geometry/CutAndJoin"),
        example("3D/Geometry/Solids"),
        example("3D/Geometry/SolidType"),
        example("3D/Geometry/HopfFibration"),
        example("3D/Geometry/SweptKnot"),
        example("3D/Geometry/LoftedVessels"),
        example("3D/Geometry/FieldLines"),
        example("3D/Geometry/Orrery"),
        example("3D/Geometry/HiddenLines"),
        example("3D/Geometry/Ocean"),
        // The maps are baked by compute kernels in their own .metal file, and the
        // star field by a fragment shader in another; both ship as flat copies.
        example("3D/Geometry/Planet",
                resources: [.copy("planet.metal"), .copy("stars.metal"), .copy("air.metal")]),
        // 3D rigid bodies (Jolt-backed World3D): a crate pyramid under cannon
        // fire, a mixed-solid pile you can drag, a wrecking-ball chain, and a
        // motor-driven windmill with spring-shut gates.
        example("3D/Physics/Stack", [.physics]),
        example("3D/Physics/Tumble", [.physics]),
        example("3D/Physics/Chain", [.physics]),
        example("3D/Physics/Windmill", [.physics]),
        example("3D/Physics/Raft", [.physics]),
        example("3D/Physics/Rigging", [.physics]),
        example("3D/Physics/Tensegrity", [.physics]),
        example("3D/Physics/Rockslide", [.physics]),
        example("3D/Physics/Burst", [.physics]),
        example("3D/Physics/Stroll", [.physics]),
        example("3D/Physics/Trigger", [.physics]),
        example("3D/Physics/Joyride", [.physics]),
        example("3D/Physics/Crawler", [.physics]),
        example("3D/Physics/Ragdoll", [.physics], resources: [.copy("figure.gltf")]),
        example("3D/Physics/Cape", [.physics], resources: [.copy("figure.gltf")]),
        example("3D/Physics/Drape", [.physics]),
        example("3D/Physics/Flotsam", [.physics]),
        example("3D/Physics/Sightlines", [.physics]),
        example("3D/Physics/Sieve", [.physics]),
        example("3D/Physics/Bagatelle", [.physics]),
        example("3D/Physics/Contraption", [.physics]),
        example("3D/Physics/Yard", [.physics], resources: [.copy("figure.gltf")]),
        example("3D/Physics/Imported", [.physics], resources: [.copy("yard.usda")]),
        example("3D/Raymarching/RaymarchedSDF"),
        example("3D/Raymarching/RaymarchedShapes"),
        example("3D/Raymarching/RaymarchedSculpt"),
        example("3D/Raymarching/RaymarchedJoinery"),
        example("3D/Raymarching/RaymarchedDistort"),
        example("3D/Raymarching/RaymarchedDetailing"),
        example("3D/Raymarching/RaymarchedClay"),
        example("3D/Raymarching/RaymarchedDomain"),
        example("3D/Raymarching/RaymarchedRadial"),
        example("3D/Raymarching/RaymarchedFractals"),
        example("3D/Raymarching/RaymarchedPlane"),
        example("3D/Raymarching/RaymarchedCastShadow"),
        example("3D/Raymarching/RaymarchedGradient"),
        example("3D/Raymarching/RaymarchedShadow"),
        example("3D/Effects/SceneDefocus"),
        example("3D/Effects/AmbientOcclusion"),
        example("3D/Effects/ScreenSpaceReflections"),
        example("3D/Effects/Atmosphere"),
        example("3D/Effects/Volumes", resources: [.copy("Plume.metal")]),
        example("3D/Effects/ContactShadows"),
        example("3D/Effects/MotionBlur"),
        example("3D/Effects/LensFlare"),
        example("3D/Effects/SpecularAntialias"),
        example("3D/Effects/TemporalAA"),
        example("3D/Effects/Upscaling"),
        example("3D/Effects/FrameInterpolation"),
        example("3D/Effects/RayTracedReflections"),
        example("3D/Effects/PathTraced"),
        example("3D/Geometry/TexturedMesh"),
        example("3D/Geometry/Wireframe"),
        example("3D/Geometry/LoadedMesh", [.sampleModels], resources: [.copy("model.gltf"), .copy("model.obj")]),
        example("3D/Geometry/LoadedScene", resources: [.copy("scene.gltf"), .copy("stage.usda")]),
        example("3D/Geometry/SceneExplorer", resources: [.copy("scene.gltf"), .copy("stage.usda")]),
        example("3D/Geometry/AnimatedScene", resources: [.copy("scene.gltf"), .copy("stage.usda")]),
        example("3D/Geometry/SkinnedScene", resources: [.copy("scene.gltf"), .copy("stage.usda")]),
        example("3D/Geometry/ShapeFactory"),
        example("3D/Geometry/Terrain"),
        example("3D/Geometry/Metaballs"),
        // A block with a hole bored through it, meshed so the corners stay:
        // isosurface with method: .dualContouring beside marching cubes.
        example("3D/Geometry/SharpFields"),
        example("3D/Geometry/ShadowArt"),
        example("3D/Geometry/SubdivisionSurfaces"),
        example("3D/Geometry/MeshGrowth"),
        example("3D/Geometry/SurfaceFromPoints"),
        example("3D/Geometry/SurfaceScatter"),
        example("3D/Geometry/Fabrication"),
        example("3D/Geometry/SpatialExport"),
        example("3D/Geometry/SpatialVideo"),
        example("3D/Camera/CameraControl"),
        example("3D/Camera/CameraMoves"),
        example("3D/Camera/SceneViews"),
        example("3D/Lighting/Lighting"),
        example("3D/Lighting/AreaLights"),
        example("3D/Lighting/GlobalIllumination"),
        example("3D/Lighting/Caustics"),
        example("3D/Lighting/LightShaping",
                resources: [.copy("downlight.ies"), .copy("batwing.ies"), .copy("wallwash.ies")]),
        example("3D/Lighting/VolumetricLight"),
        example("3D/Lighting/LightingPresets"),
        example("3D/Lighting/LightSets"),
        example("3D/Lighting/ManyLights"),
        example("3D/Materials/Materials"),
        example("3D/Materials/Inked"),
        example("3D/Materials/Explorer"),
        example("3D/Materials/NormalMaps"),
        example("3D/Materials/Parallax", [.samplePhotos]),
        example("3D/Materials/SurfaceMaps"),
        example("3D/Materials/Triplanar", [.samplePhotos]),
        example("3D/Materials/Detail"),
        example("3D/Materials/Decals"),
        example("3D/Materials/Hologram"),
        example("3D/Materials/PhysicalMaterials"),
        example("3D/Materials/CoatAndCloth"),
        example("3D/Materials/BrushedMetal"),
        example("3D/Materials/Glass"),
        example("3D/Materials/SeeThrough"),
        example("3D/Materials/LiveSurface", [.vision, .samplePhotos]),
        example("3D/Materials/ThinFilm"),
        example("3D/Materials/Subsurface"),
        example("3D/Environments/ImageBasedLighting"),
        example("3D/Environments/EnvironmentGallery"),
        example("3D/Environments/ProceduralSky"),
        example("3D/Environments/Cloudscape"),
        example("3D/Environments/RemoteEnvironment"),
        example("3D/Environments/LiveEnvironment", [.vision, .samplePhotos]),
        example("3D/Materials/Matcap"),
        example("3D/Lighting/Shadows"),
        example("3D/Lighting/SpotShadow"),
        example("3D/Lighting/ManyCasters"),
        example("3D/Lighting/PointShadow"),
        example("3D/Depth/DepthCompositing"),
        example("3D/Depth/DepthCloud", [.vision, .samplePhotos]),
        example("3D/Depth/DepthOcclusion", [.vision, .record3D]),
        example("3D/Depth/Record3DCloud", [.record3D]),
        example("3D/Depth/DepthLiftedPose", [.vision, .record3D]),
        // A made-up hall walked all the way around, scanned side by side; C cycles
        // the right half between the reported pose, lined-up frames, and the
        // closed loop.
        example("3D/Depth/ClosedLoopScan"),
        // The Ollin iPhone capture app's live body pose drawn as an orbiting 3D
        // stick figure, the own-app sibling of Record3DCloud's live stream.
        example("3D/Phone/PhoneBodyPose", [.phone]),
        // A solid mannequin posed by the stream's richer half: the world anchor
        // stands it where the person stands, joint orientations turn its parts.
        example("3D/Phone/PhoneBodyFigure", [.phone]),
        // A costume worn by the live skeleton: ribbon trails that only exist in
        // motion, or plumage whose twist follows the joint rotations.
        example("3D/Phone/PhoneCostume", [.phone]),
        // The Ollin capture app's live face mesh + blendshapes, orbited as a point
        // cloud with expression bars — the front-camera sibling of PhoneBodyPose.
        example("3D/Phone/PhoneFace", [.phone]),
        // The eyes and the gaze from that same Face mode: eyeballs at the streamed
        // eye poses, beams converging on the look-at point, a bead where they meet.
        example("3D/Phone/PhoneGaze", [.phone]),
        // The Ollin capture app's live rear-LiDAR RGBD cloud — the depth sibling of
        // PhoneBodyPose and PhoneFace.
        example("3D/Phone/PhoneDepthCloud", [.phone]),
        // Sweep the phone around a room and fuse every depth frame, by its camera
        // pose, into one accumulated world cloud — the fusion sibling of PhoneDepthCloud.
        example("3D/Phone/PhoneWorldScan", [.phone]),
        // The phone's on-device person segmentation lifted onto a live backdrop —
        // the rear-camera Segment-mode sibling of the depth/pose/face examples.
        example("3D/Phone/PhoneSegmentation", [.phone]),
        // The room the phone reconstructs as a solid surface, block by block, painted
        // by what each triangle is. The Room-mode sibling of PhoneWorldScan.
        example("3D/Phone/PhoneRoomMesh", [.phone]),
        // The flat surfaces in that same room, each as its real outline, with a ball
        // standing on the biggest one and the scene lit by the room's own light.
        example("3D/Phone/PhoneRoomPlanes", [.phone]),
        // The hands the phone sees as solid little skeletons in the room, lifted to
        // metric 3D through the LiDAR depth, with a pinch closing into a bead.
        example("3D/Phone/PhoneHands", [.phone]),
        // The words the phone can read, standing in the room where they really are:
        // each line a framed panel of glowing wire type, facing the way it faces.
        example("3D/Phone/PhoneWorldText", [.phone]),
        // The pictures and objects the phone knows, found in the room: a city of
        // columns rises off every print it recognizes, framed by the print's edge.
        example("3D/Phone/PhoneMarkers", [.phone, .samplePhotos]),
        // The phone held as a pointer: a beam out of the back of it lands on a ball,
        // a press picks it up, the thumb pushes it away. The one mode that carries
        // the person rather than the room.
        example("3D/Phone/PhonePointer", [.phone]),
        // Where the phone's picture draws the eye: the attention heat map as a warm
        // glow over the live frame, a frame around each region the model picked out,
        // and an eased bead trailing where the attention has been.
        example("3D/Phone/PhoneAttention", [.phone]),
        // What the phone hears, named: every sound its classifier notices rings out
        // in its own place as it starts, and a few familiar ones run as levels.
        example("3D/Phone/PhoneSounds", [.phone]),
        // How the phone's picture is moving: the motion field as a grid of streaks
        // colored by speed over the live frame, and dust carried along by it.
        example("3D/Phone/PhoneFlow", [.phone]),
        // The phone played rather than watching: every finger on its screen lands
        // on the canvas, each tap rings out, and lifting the phone warms it.
        example("3D/Phone/PhoneTouches", [.phone]),
        example("3D/Phone/PhoneCanvas", [.phone]),
        // A recording the capture app made, played back with no phone: the camera's
        // picture fills the canvas and a few pins hold their places in the room.
        example("3D/Phone/PhoneRecordingPins", [.phone], resources: [.copy("Room.ollinrecording")]),
        // Drawing on a wall a recording shows: the wall's own tiles pushed out of
        // it by a beat the sketch plays, each block carrying the picture's pixels.
        example("3D/Phone/PhoneWallTiles", [.phone, .audio], resources: [.copy("Wall.ollinrecording")]),
        example("3D/Phone/PhoneFacePaint", [.phone], resources: [.copy("Face.ollinrecording")]),
        // A layer laid on a poster's four pinned corners, and drawn balls that
        // pass through the real wall and are hidden behind it.
        example("3D/Phone/PhonePoster", [.phone], resources: [.copy("Wall.ollinrecording")]),
        // The phone as the viewfinder of a sketch on the Mac: the camera's picture
        // up the cable, things stood in the room over it, the result back on the
        // phone's screen. Plays a recording when no phone is attached.
        example("3D/Phone/PhoneViewfinder", [.phone], resources: [.copy("Room.ollinrecording")]),
        example("Motion/SineSweep"),
        example("Motion/Easing"),
        example("Motion/EasingGallery"),
        example("Motion/DerivedCurves"),
        example("Motion/Smoothing"),
        example("Motion/Timeline"),
        example("Motion/Orbits"),
        example("Motion/Petals"),
        example("Live/DragToEdit"),
        example("Live/Parameters"),
        example("Live/Cues", resources: [.copy("Sketch.cues.json")]),
        example("Motion/Trail"),
        example("Motion/Steering"),
        example("Motion/PerfectLoop"),
        example("Motion/Epicycles", resources: [.copy("whale.svg")]),
        example("Motion/Morphing"),
        example("Motion/Lissajous"),
        example("Motion/Harmonograph"),
        example("Motion/Springs"),
        example("Motion/InverseKinematics"),
        example("Motion/DoublePendulum"),
        example("Motion/NBody"),
        example("Data/Readings", resources: [.copy("readings.csv")]),
        example("Data/Places", resources: [.copy("places.json")]),
        example("Data/Quakes"),
        example("Data/Edits"),
        example("Data/Outside"),
        example("Color/ColorVision", [.samplePhotos]),
        example("Color/ColorWaves"),
        example("Color/HSBWheel"),
        example("Color/Mixing"),
        example("Color/Gradients"),
        example("Color/Harmonies"),
        example("Color/Swatchbook"),
        example("Color/PaletteFile", resources: [.copy("palettes.csv"), .copy("sunset.hex")]),
        example("Color/PaletteFromImage", [.samplePhotos]),
        example("Color/Dithering", [.samplePhotos]),
        example("Color/PrintSeparation"),
        example("Color/SoftProof"),
        example("Color/Look", [.samplePhotos]),
        example("Color/Colormaps"),
        example("Color/Shades", [.samplePhotos]),
        example("Color/PearlStrokes"),
        example("Motion/FlowField"),
        example("Motion/ContourWalkers"),
        example("Motion/EllipseField"),
        example("Motion/Attractor"),
        example("Motion/Myriad"),
        example("Motion/Spokes"),
        example("Shapes/Star"),
        example("Shapes/Polygons"),
        example("Motion/ArcModes"),
        example("Motion/Automation"),
        example("Motion/Formula"),
        example("Motion/FormulaParts"),
        example("Motion/Beats"),
        example("Motion/Sway"),
        example("Randomness/Gaussian"),
        example("Randomness/Ring"),
        example("Randomness/Walk"),
        example("Randomness/Variations"),
        example("Patterns/ChaoticMaps"),
        example("Patterns/Bifurcation"),
        example("Patterns/Grid"),
        example("Patterns/Phyllotaxis"),
        example("Input/RepelGrid"),
        example("Input/Keys"),
        example("Input/Pen"),
        // Press, drag, release: the per-frame delta on screen, and a fling
        // carrying the speed of the last few frames.
        example("Input/Drag"),
        example("Input/PanAndZoom"),
        // Two fingers on the trackpad: the frame's pinch and turn, and a dial
        // the turn hook clicks through.
        example("Input/PinchAndTurn"),
        example("Input/TypedText"),
        example("Patterns/WarpGrid"),
        example("Randomness/NoiseField"),
        // The CPU noise family side by side over one set of coordinates.
        example("Randomness/NoiseKinds"),
        example("Randomness/TilingNoise"),
        example("Randomness/RandomBand"),
        example("Randomness/NoiseWave"),
        example("Shapes/Triangles"),
        example("Shapes/Markers"),
        example("Shapes/Superellipse"),
        example("Shapes/Supershape"),
        example("Shapes/Primitives"),
        // Arrows: a field of them, plus the translucent overlap that shows the
        // shaft stopping at the head.
        example("Shapes/Arrows"),
        example("Shapes/Booleans"),
        example("Shapes/Clipping"),
        example("Shapes/InkPen"),
        example("Shapes/InkRibbon"),
        example("Shapes/Hulls"),
        example("Shapes/MedialAxis"),
        example("Shapes/Neighbors"),
        example("Shapes/Scattered"),
        example("Shapes/StraightSkeleton"),
        example("Shapes/ColoringBook"),
        example("Shapes/CornerCutting"),
        example("Shapes/Crossings"),
        example("Shapes/OverUnder"),
        example("Shapes/WavyLettering"),
        example("Shapes/WavingBanner"),
        example("Shapes/TraceToCurves"),
        example("Shapes/Watercolor"),
        example("Shapes/SVGImport", resources: [.copy("rocket.svg")]),
        example("Patterns/Topography"),
        example("Patterns/ContourMap"),
        example("Patterns/RidgeLines"),
        example("Patterns/Voronoi"),
        // The triangulation half of the same tessellation: Delaunay triangles,
        // with one site's neighbors lit.
        example("Patterns/Delaunay"),
        example("Patterns/BlueNoise"),
        example("Patterns/LowDiscrepancy"),
        example("Patterns/Stippling"),
        example("Patterns/LevyFlight"),
        example("Patterns/SelfAvoidingWalk"),
        example("Patterns/Kaleidoscope"),
        example("Patterns/TenPrint"),
        example("Patterns/UlamSpiral"),
        example("Patterns/Spirolateral"),
        example("Patterns/FordCircles"),
        example("Patterns/PowerDiagram"),
        example("Patterns/Pentominoes"),
        example("Patterns/DeBruijn"),
        example("Patterns/Caustic"),
        example("Patterns/Wavefront"),
        example("Patterns/Truchet"),
        example("Patterns/Hitomezashi"),
        example("Patterns/ParquetDeformation"),
        example("Patterns/Kolam"),
        example("Patterns/Knotwork"),
        example("Patterns/Pursuit"),
        example("Patterns/CreasePattern"),
        example("Patterns/Anamorphosis"),
        example("Patterns/Rivers"),
        example("Patterns/Billiards"),
        example("Patterns/ShapeGrammar"),
        example("Patterns/Penrose"),
        example("Patterns/WangTiles"),
        example("Patterns/Girih"),
        example("Patterns/Spectre"),
        example("Patterns/HyperbolicTiling"),
        example("Patterns/CirclePacking"),
        example("Patterns/LSystem"),
        example("Patterns/TurtleWalk"),
        example("Patterns/ParametricLSystem"),
        example("Patterns/DifferentialGrowth"),
        example("Patterns/Meander"),
        example("Patterns/WaveFunctionCollapse"),
        example("Patterns/TextureSynthesis"),
        example("Patterns/MarkovGrid"),
        example("Patterns/ElementaryCA"),
        example("Patterns/Turmites"),
        example("Patterns/ShapePacking"),
        example("Patterns/PackedPhotos", [.samplePhotos]),
        example("Patterns/Streamlines"),
        example("Patterns/Spirograph"),
        example("Patterns/Guilloche"),
        example("Patterns/Roses"),
        example("Patterns/Flocking"),
        example("Patterns/GatherIntoLetters"),
        example("Patterns/ForceGraph"),
        example("Patterns/Venation"),
        example("Patterns/LineTextures"),
        example("Patterns/Dendrite"),
        example("Patterns/Lichtenberg"),
        example("Patterns/AntColony"),
        example("Patterns/HexGrid"),
        example("Patterns/TriangleGrid"),
        example("Patterns/Subdivision"),
        example("Patterns/Maze"),
        example("Patterns/Apollonian"),
        example("Patterns/IteratedFunctions"),
        example("Patterns/FractalFlame"),
        example("Patterns/Buddhabrot"),
        example("Patterns/Percolation"),
        example("Patterns/InversionFractal"),
        example("Patterns/Kleinian"),
        example("Patterns/Schottky"),
        example("Patterns/Marbling"),
        example("Patterns/Chladni"),
        example("Patterns/Cracks"),
        example("Patterns/Clothoid"),
        example("Patterns/GestureMarks"),
        example("Shapes/HollowShapes"),
        example("Shapes/StrokeAlignment"),
        example("Shapes/StrokeJoinsAndCaps"),
        example("Shapes/Brushes"),
        example("Shapes/StrokeProfiles"),
        example("Shapes/DashedStrokes"),
        example("Shapes/HobbySpline"),
        example("Shapes/Brushwork"),
        example("Shapes/PaintedFills"),
        example("Shapes/ShadedStrokes"),
        example("Motion/Mandala"),
        example("Text/HelloText"),
        example("Text/TextVolume"),
        // The font lives beside the sketch (the per-example asset convention)
        // and loads at runtime through the Playdate `.fnt` loader.
        example("Text/PlaydateFont", resources: [.copy("MarbleMadness.fnt")]),
        example("Text/TypeAsGeometry"),
        example("Text/GlyphWave"),
        example("Text/TextOnPath"),
        example("Text/TextBox"),
        example("Text/VariableFont"),
        example("Text/StrokeText"),
        example("Text/TextMetrics"),
        example("Text/GlyphContours"),
        example("Text/Scripts"),
        example("Text/Columns"),
        example("Text/MongolianColumns"),
        example("Text/HangingStops"),
        example("Images/Dropped"),
        example("Images/GlyphMosaic", [.samplePhotos]),
        example("Images/PhotoMosaic", [.samplePhotos]),
        example("Images/PixelArt", [.samplePhotos]),
        example("Images/Autostereogram"),
        example("Images/Fit", [.samplePhotos]),
        example("Images/Halftone", [.samplePhotos]),
        example("Images/HilbertLine", [.samplePhotos]),
        example("Images/LuminanceMelt", [.samplePhotos]),
        example("Images/PixelField"),
        example("Images/PixelSort", [.samplePhotos]),
        example("Images/SeamCarve", [.samplePhotos]),
        example("Images/SingleLine", [.samplePhotos]),
        example("Images/SlitScan"),
        example("Images/SpriteSheet"),
        example("Images/SpanningTree", [.samplePhotos]),
        example("Images/StringArt", [.samplePhotos]),
        example("Audio/Synth", [.audio]),
        example("Audio/Generative", [.audio]),
        example("Audio/Strings", [.audio]),
        example("Audio/StruckShapes", [.audio]),
        example("Audio/SoundInAnExport", [.audio]),
        example("Audio/Spatial", [.audio]),
        example("Audio/Sonification", [.audio]),
        example("Audio/Bowing", [.audio]),
        example("Audio/Changes", [.audio]),
        example("Audio/Patching", [.audio]),
        example("Audio/Shaping", [.audio]),
        example("Audio/Loop", [.audio]),
        example("Audio/Drive", [.audio]),
        example("Audio/Rooms", [.audio]),
        example("Audio/Movement", [.audio]),
        example("Audio/Levels", [.audio]),
        example("Audio/Spectral", [.audio]),
        // A note under the finger: each held note bent, pressed, and slid on
        // its own, drawn on a surface the mouse plays through a virtual MIDI
        // source, or a polyphonic-expression controller plays for real.
        example("Audio/Expression", [.audio, .midi]),
        example("Audio/Sampler", [.audio]),
        example("Audio/Wavetable", [.audio]),
        example("Audio/Grains", [.audio]),
        example("Audio/Spectrum", [.audio]),
        // Plays along with the room: mic onsets give a tempo, and the sketch
        // joins in once it is following steadily.
        example("Audio/PlayAlong", [.audio]),
        // One melody through several tunings, each sounding pitch labeled with
        // its cents away from equal temperament.
        example("Audio/Tunings", [.audio]),
        // A progression written as chord names rather than scale degrees.
        example("Audio/ChordSymbols", [.audio]),
        // A drum machine's grid with swing, chance, and ratchets, and an
        // arpeggiator climbing the chord of the bar under it.
        example("Audio/Sequencer", [.audio]),
        example("Audio/MIDIFiles", [.audio]),
        // An instrument of our own: a hand-written .sfz over three recordings
        // the folder's own script generates.
        example("Audio/OwnSampler", [.audio], resources: [.copy("Hum.sfz"), .copy("hum-c3.wav"), .copy("hum-c4.wav"), .copy("hum-g4.wav")], exclude: ["make-samples.py"]),
        example("Audio/Listening", [.audio]),
        example("Audio/ChladniResonance", [.audio]),
        // The bundled clip the sketch loads via Bundle.module (a launch path
        // overrides it). CC BY-SA, provenance in THIRD-PARTY-NOTICES.md.
        example("Audio/FilePlayer", [.audio], resources: [.copy("fandanguito.m4a")]),
        // The same clip, followed for its pitch and its twelve classes.
        example("Audio/Tuner", [.audio], resources: [.copy("fandanguito.m4a")]),
        // Six strings and a needle; a pretend guitar until the microphone is allowed.
        example("Audio/GuitarTuner", [.audio]),
        // Integration tier — OSC, and (later) MIDI/Syphon. Self-contained: the
        // sketch sends OSC to itself on loopback and visualizes what it receives,
        // so it needs no external app to run.
        example("Integration/OSCLoopback", [.osc]),
        // Listens for OSC and prints/draws every message — point a phone or any
        // OSC source at this Mac to discover what its controls send.
        example("Integration/OSCMonitor", [.osc]),
        // The sketch's parameters published as an OSCQuery namespace, so a
        // control app on the network builds its own controls for them.
        example("Integration/OSCQuery", [.osc]),
        example("Integration/TUIOSurface", [.osc]),
        // Self-contained: a DMX sender drives a drawn rig of pars over sACN on
        // loopback and the receiver lights them from what arrives, so the stage
        // you see is the round trip (like OSCLoopback). Point it at a real
        // node's IP and the same universe drives real lights.
        example("Integration/DMXLoopback", [.dmx]),
        example("Integration/LEDMapping", [.dmx]),
        // The optimizer made visible: the beam's own path across a drawing,
        // with the parameters that decide what it costs. Runs with no hardware; the
        // header says the two lines that point it at a real projector.
        example("Integration/LaserPreview", [.laser]),
        // Self-contained: a virtual-source output sends animated MIDI to itself and
        // the input draws it back, so it runs with no hardware (like OSCLoopback).
        example("Integration/MIDILoopback", [.midi]),
        // Listens to every MIDI source and prints/draws what arrives — connect a
        // controller and discover what each knob/pad sends just by touching it.
        example("Integration/MIDIMonitor", [.midi]),
        // Visuals locked to a beat from either source, switched by a parameter:
        // a self-contained MIDI clock (an internal timer sends clock to itself;
        // real gear pointed at the Mac drives the same sketch) or the local
        // network's shared tempo session (alone it free-runs at its own tempo).
        example("Integration/Tempo", [.midi, .link]),
        // A sketch that chases a timeline: an internal deck sends MIDI Time Code
        // to itself through a virtual source and a TimecodeClock follows it.
        example("Integration/Timecode", [.midi]),
        // Self-contained: a fake device on the manager side of a pty pair prints
        // a sensor value and a SerialPort reads the other side, so the classic
        // physical-computing loop runs with no hardware (like OSCLoopback);
        // clicking writes a line back and the wave flips.
        example("Integration/SerialLoopback", [.serial]),
        example("Integration/Firmata", [.serial]),
        // Lists every serial device live and scrolls whatever the open one
        // prints: plug a microcontroller in and its lines (and a numeric
        // value bar) appear; keys pick a device and send a line back.
        example("Integration/SerialMonitor", [.serial]),
        // Serves its own @Param parameters to a phone on the same network: open the
        // address the canvas shows and every slider, toggle, menu, color, pad,
        // and stepper appears as a touch control, live both ways.
        example("Integration/RemoteSurface", [.remote]),
        // One piece across several machines: open it on two Macs on the same
        // network and they find each other by the room's name, sharing a clock,
        // a seat each, and every parameter. It runs alone as one seat of one.
        example("Integration/RoomCanvas", [.room]),
        // Self-contained: two rooms inside one sketch trade values over a
        // transport that never leaves the process (like OSCLoopback), so the
        // whole loop is on one screen and the space bar cuts the wire.
        example("Integration/RoomLoopback", [.room]),
        // Self-contained: publishes its own frames as a Syphon source and
        // subscribes to them, so the feedback inset is the round-trip (like
        // OSCLoopback). Open Syphon's Simple Client to see it cross-app.
        example("Integration/SyphonLoopback", [.syphon]),
        // Subscribes to any external Syphon source (openFrameworks, Resolume, …)
        // and draws it letterboxed — the "see what's out there" viewer.
        example("Integration/SyphonViewer", [.syphon]),
        // Publishes its frames to the Ollin Camera virtual camera, so any
        // webcam app (Photo Booth, Zoom, a browser) reads the sketch as a live
        // camera; the canvas shows the connection state. Needs the Ollin
        // Camera extension installed (Apps/OllinCameraApp).
        example("Integration/VirtualCamera", [.camera]),
        // Takes the Mac's own screen as material: the whole display, one app, or
        // a single window, drawn and filtered like any image. `tunnel` leaves the
        // sketch's own window in the capture, so the picture recedes into itself.
        example("Integration/ScreenCapture", [.screen]),
        // A game controller as a drawing instrument: sticks steer the pen,
        // triggers set its weight, and a pad that reports motion tips the page.
        example("Integration/ControllerInput", [.controller]),
        example("Integration/HapticRidges", [.haptics]),
        // Every Bluetooth device around the Mac, drawn as a room: each one
        // sits at the distance its signal suggests, so a phone in a pocket
        // moves a dot. Needs no gear of your own, since a room is already
        // full of devices announcing themselves.
        example("Integration/BluetoothRoom", [.bluetooth]),
        // One Bluetooth device, connected and read: type part of a name into
        // the parameter and every value it offers appears as it arrives, with a
        // heart rate driving the disc.
        example("Integration/BluetoothSensor", [.bluetooth]),
        // A building's message bus drawn as a wall of dials: every topic the
        // sketch hears becomes a dial, and it publishes a wave of its own so
        // the round trip shows with no sensor in the house. Needs a broker.
        example("Integration/MQTTRoom", [.mqtt]),
        // Physics — a Verlet world stepped each frame. Packing is a field of
        // colliding discs; Blobs are soft bodies made from outlines that squish.
        example("Physics/Packing", [.physics]),
        example("Physics/Blobs", [.physics]),
        // A jelly cube on a plank whose friction is a parameter, rigid balls
        // dropped onto a slab of jelly, and a rope that folds onto itself.
        example("Physics/SoftBodiesMeet", [.physics]),
        example("Physics/RigidBodies", [.physics]),
        example("Physics/Burst", [.physics]),
        // All four joint kinds side by side, each a small rig you can poke.
        example("Physics/Joints", [.physics]),
        // Force, impulse, and torque made visible, with a kinematic sweeper
        // and a pinned spring lattice reading its own strain.
        example("Physics/Forces", [.physics]),
        example("Physics/Chain", [.physics]),
        // Video — plays a bundled clip (or a path passed on launch) as a live
        // image. The clip is the example's own asset (CC BY-SA, provenance in
        // THIRD-PARTY-NOTICES.md), per the per-example asset convention.
        example("Video/VideoPlayback", [.video], resources: [.copy("voladores.mp4")]),
        // The video's soundtrack analyzed live: a Soundtrack taps the playing
        // clip's audio (the core AudioTapSource seam) and the sketch draws its
        // bands and beats over the footage. Its clip pairs the voladores
        // footage with the fandanguito violin recording as the soundtrack
        // (both CC BY-SA; provenance in THIRD-PARTY-NOTICES.md).
        example("Video/SoundReactive", [.video, .audio], resources: [.copy("voladores-fandanguito.mp4")]),
        // Vision — the Mac's camera plus Apple Vision perception. WebcamFeed draws
        // the live feed; FaceTracking overlays detected faces and landmarks. Both
        // need a camera and grant camera permission on first run.
        example("Vision/WebcamFeed", [.vision, .samplePhotos]),
        example("Vision/FaceTracking", [.vision, .samplePhotos]),
        // The camera transformed so the face stays locked level and centered —
        // the room moves, not the head.
        example("Vision/FaceAlign", [.vision, .samplePhotos]),
        // Traces the feed's edges into vector contours (Shapes): the camera by
        // default, or a clip path passed on launch through a VideoPlayer (the
        // frame-source seam).
        example("Vision/ContourTrace", [.vision, .video, .samplePhotos]),
        // Hand skeletons (21 joints, up to two hands) drawn over the live feed.
        example("Vision/HandTracking", [.vision, .samplePhotos]),
        // A person's 2D pose drawn as a stick figure over the live feed.
        example("Vision/BodyPose", [.vision, .samplePhotos]),
        // The 3D pose: the skeleton in meters, overlaid on the feed and re-drawn
        // from the side — a view no camera is at.
        example("Vision/BodyPose3D", [.vision, .samplePhotos]),
        // Lifted off the background, two ways (a parameter switches): people over a
        // drawn gradient with the matte as drop shadow, or the salient subject
        // in a spotlight over the dimmed feed.
        example("Vision/Lift", [.vision, .samplePhotos]),
        // The person matte as a reaction-diffusion regime map: maze chemistry on
        // your silhouette, spots everywhere else, one continuous field.
        example("Vision/TuringMirror", [.vision, .samplePhotos]),
        // Click a thing and it lifts out: point-prompted segmentation over the
        // feed, shift-click trims, C clears (fetched model).
        example("Vision/PointLift", [.vision, .samplePhotos]),
        // Rectangular shapes (paper, screens, cards) highlighted as quads.
        example("Vision/RectangleScan", [.vision, .samplePhotos]),
        // Barcodes / QR codes outlined and their payload printed.
        example("Vision/BarcodeReader", [.vision]),
        // OCR — text read from the feed, each line boxed and printed.
        example("Vision/TextScan", [.vision, .samplePhotos]),
        // Object tracking — click to lock onto a patch and follow it across frames.
        example("Vision/ObjectTracking", [.vision, .video, .samplePhotos]),
        // Optical flow — the camera's motion as a field of arrows, with dust
        // particles carried by it.
        example("Vision/OpticalFlow", [.vision, .video, .samplePhotos]),
        // Image classification — what the camera sees, named live as animated
        // label bars.
        example("Vision/SceneLabels", [.vision, .samplePhotos]),
        // Saliency — where the eye goes, as a warm heat-map glow over the feed
        // with the salient regions boxed and a marker gliding to the hottest spot.
        example("Vision/EyeCatcher", [.vision, .samplePhotos]),
        // A custom Core ML model (monocular depth) over the live feed — the
        // depth map sampled into a relief of disks. The model weights download
        // via Scripts/fetch-models.sh (never committed).
        example("Vision/DepthRelief", [.vision, .samplePhotos]),
        // Depth that holds still: contour lines of depth from a video depth
        // model that reads each frame against the ones before it, with the
        // single-image model one toggle away for comparison. Both models come
        // from Scripts/fetch-models.sh (never committed).
        example("Vision/DepthContours", [.vision, .samplePhotos]),
        example("Vision/FootageDepth", [.vision, .video], resources: [.copy("voladores.mp4")]),
        // Object detection (YOLOv3-tiny) — labeled boxes over the live feed.
        // The model weights download via Scripts/fetch-models.sh (never
        // committed).
        example("Vision/ObjectDetection", [.vision, .samplePhotos]),
        // Semantic segmentation (DeepLabV3) — every pixel painted by class.
        // The model weights download via Scripts/fetch-models.sh (never
        // committed).
        example("Vision/PaintByClass", [.vision, .samplePhotos]),
        // A model reading the sketch's own pixels — draw a digit with the
        // mouse, MNIST classifies it; no camera at all. The model weights
        // download via Scripts/fetch-models.sh (never committed).
        example("Vision/DigitReader", [.vision]),
        // The camera through a Create ML style-transfer model you train
        // yourself (no download — the model is the user's own work).
        example("Vision/StyleMirror", [.vision, .samplePhotos]),
        // Typed phrases as live parameters (ConceptTracker): two phrases pull on
        // one rope by how well each matches the frame. The model weights
        // download via Scripts/fetch-models.sh (never committed).
        example("Vision/TugOfWords", [.vision, .samplePhotos]),
        // Trajectory detection — ballistic arcs found in a synthetic feed (a
        // custom FrameSource the example conforms itself).
        example("Vision/TrajectoryTracking", [.vision]),
        // Web: sketches made for a web page.
        example("Web/BreathingRing"),
        // Recreations: homages to artists, namespaced by artist (see
        // Examples/Recreations/README.md).
        example("Recreations/VeraMolnar/Interruptions"),
        example("Recreations/VeraMolnar/DesOrdres"),
        // Vera Molnar, a second visit. LettresDeMaMere writes her wordless letters: each line
        // calm at its start and restless at its end, more so in each later letter. HommageADurer
        // joins the sixteen numbers of the magic square in Melencolia I with one line.
        example("Recreations/VeraMolnar/LettresDeMaMere"),
        example("Recreations/VeraMolnar/HommageADurer"),
        example("Recreations/GeorgNees/Schotter"),
        example("Recreations/FriederNake/HommageAPaulKlee"),
        example("Recreations/FriederNake/WalkThroughRaster"),
        example("Recreations/FriederNake/RandomPolygon"),
        example("Recreations/BridgetRiley/Fragment3"),
        example("Recreations/BridgetRiley/Current"),
        // Bridget Riley, a second visit. MovementInSquares is a checkerboard whose
        // columns narrow to a fold (1961). Cataract3 is wavy bands of paired colors
        // that pass from gray into red and turquoise (1967).
        example("Recreations/BridgetRiley/MovementInSquares"),
        example("Recreations/BridgetRiley/Cataract3"),
        example("Recreations/OsamuSato/Totem"),
        example("Recreations/OsamuSato/Alphabet"),
        example("Recreations/OsamuSato/StraightLines"),
        example("Recreations/OsamuSato/TotemBuilder"),
        // A raffia suit that conceals its dancer and rustles when the body moves,
        // after Nick Cave's Soundsuits; the tethered phone can wear it live.
        example("Recreations/NickCave/Soundsuit", [.audio, .phone]),
        example("Recreations/JaredTarbell/Substrate"),
        // A ring of nodes that step toward their friends and away from the
        // rest, the friendships laid as sand, after Jared Tarbell's "Happy
        // Place".
        example("Recreations/JaredTarbell/HappyPlace"),
        // Travelers thrown out from the middle, each chasing another, with
        // sand laid between chaser and chased, after Jared Tarbell's "Sand
        // Traveler".
        example("Recreations/JaredTarbell/SandTraveler"),
        // A machine that composes in an artist's own language and weighs the
        // result, after Manuel Felguerez's "La maquina estetica".
        example("Recreations/ManuelFelguerez/MaquinaEstetica"),
        // One form-idea cut from the circle, the triangle and the square, taken
        // from the painting to the relief to the standing piece and back; and
        // a design the machine accepted, raised into a lacquered relief under a
        // raking light, after Manuel Felguérez.
        example("Recreations/ManuelFelguerez/EspacioMultiple"),
        example("Recreations/ManuelFelguerez/RelieveLacado"),
        // A folded mirror turning at the bottom of a painted well, each
        // reflection worked out as geometry; and one red iron piece rebuilt from
        // its catalog photograph and seen on a walk past, after Manuel Felguerez.
        example("Recreations/ManuelFelguerez/ImagenRitmicaPorRotacion"),
        example("Recreations/ManuelFelguerez/InteraccionLineal"),
        // The cube as an instrument: its twelve lines as an alphabet, and the
        // diagonal paths of its four-dimensional relative, after Manfred Mohr.
        example("Recreations/ManfredMohr/CubicLimit"),
        example("Recreations/ManfredMohr/DiagonalPath"),
        // The same square placed by the same rule, and only the colors change,
        // after Josef Albers's "Homage to the Square".
        example("Recreations/JosefAlbers/Homage"),
        example("Recreations/JohnWhitney/Permutations"),
        // A ring of numbered points all moving right, each at its number's
        // rate, stopping at whole-number fractions of the cycle to turn over;
        // and squares at whole-number rates on a path that is never drawn.
        example("Recreations/JohnWhitney/Arabesque"),
        example("Recreations/JohnWhitney/Matrix"),
        // A wall drawing is a written instruction that somebody else draws, after
        // Sol LeWitt: fifty points all connected, and the compass alphabet's
        // two-part combinations.
        example("Recreations/SolLeWitt/FiftyPoints"),
        example("Recreations/SolLeWitt/ArcsCirclesGrids"),
        // Sol LeWitt, a second visit: Wall Drawing 273 (seven walls of red, blue, and yellow
        // lines from the sides, corners, and center to points on a pencil grid) and Wall
        // Drawing 237 (a trapezoid placed by one long sentence, written beside it).
        example("Recreations/SolLeWitt/LinesToPointsOnAGrid"),
        example("Recreations/SolLeWitt/LocationOfATrapezoid"),
        // A written instruction, elements given behaviors, and the surface
        // left to record what they did to each other, after Casey Reas.
        example("Recreations/CaseyReas/Touching"),
        example("Recreations/CaseyReas/Planes"),
        // The letter T painted only as the shadow it casts, panel after panel,
        // rain falling across a square, signs cut from the circle, the triangle
        // and the square, and a stepped pyramid the lava runs down, after
        // Vicente Rojo.
        example("Recreations/VicenteRojo/Negaciones"),
        example("Recreations/VicenteRojo/MexicoBajoLaLluvia"),
        example("Recreations/VicenteRojo/Senales"),
        example("Recreations/VicenteRojo/PiramidesYVolcanes"),
        // Fields of black and white squares that a coin or a die decided, painted
        // from a drawn corner area after area, and runs whose lengths are the sums
        // of two dice, after Ryszard Winiarski.
        example("Recreations/RyszardWiniarski/Obszar"),
        example("Recreations/RyszardWiniarski/LosowanieDwiemaKostkami"),
        // A hundred turned squares thrown one to a cell and cut by it, and his
        // game of chance for two played by the machine, after Ryszard
        // Winiarski's "Sto zdarzen" and "Gra nr 1".
        example("Recreations/RyszardWiniarski/StoZdarzen"),
        example("Recreations/RyszardWiniarski/GraNr1"),
        // One table of numbers drawn as dots, as lines, and as squares with the
        // lines inside, picked on a draft paper hung beside it; and sheets of
        // angular lines through numbered crossings, one painted large on a red
        // canvas, after Hassan Sharif.
        example("Recreations/HassanSharif/DotsLinesForms"),
        example("Recreations/HassanSharif/AngularLines"),
        // A table of numbers cut by a wavy line, the numbers on its left
        // summed digit by digit and ruled as bands of straight and wavy lines
        // on the sheet and on the wall; and a body laid on a grid of
        // twenty-five squares so its head, hands and feet land where the
        // picked numbers say, the squares it covers filled in on the record.
        example("Recreations/HassanSharif/OctoberLines"),
        example("Recreations/HassanSharif/BodyAndSquares"),
        // The table of fractions woven and counted along its diagonals, and
        // the diagonal argument built out of a list of colored digits, after
        // two pages of one Owen Schuh notebook spread.
        example("Recreations/OwenSchuh/CountingTheRationals"),
        example("Recreations/OwenSchuh/DiagonalArgument"),
        // A family of mirror reliefs cut from the circle, triangle to decagon,
        // set piece by piece and lit by a moving lamp; maze panels painted on
        // the back of the glass and turned over; a sheet ruled with a grid of
        // triangles, nested hexagons hatched into a tunnel and triangles filled
        // with felt-tip; and a polygon's kites rehung on the wall in every
        // arrangement they allow, after Monir Shahroudy Farmanfarmaian.
        example("Recreations/MonirFarmanfarmaian/MirrorFamily"),
        example("Recreations/MonirFarmanfarmaian/BehindGlass"),
        example("Recreations/MonirFarmanfarmaian/Geometric"),
        example("Recreations/MonirFarmanfarmaian/Convertible"),
        // A net of wire tied by hand, hung from the ceiling and drooping into
        // the room; a drawing without paper, a bent wire lattice hanging a
        // little way off the wall whose shadow is the drawing; a print cut
        // into strips and woven with foil, weft over warp; and a fall of rods
        // hooked end to end, hung from one point and let down to the floor,
        // after Gego.
        example("Recreations/Gego/Reticularea", [.physics]),
        example("Recreations/Gego/DrawingWithoutPaper"),
        example("Recreations/Gego/Tejedura"),
        example("Recreations/Gego/Chorro", [.physics]),
        // A square of lamps lit a pattern at a time by a walk through the
        // Galois field of 2^32 elements; a frieze of eighteen lamp panels
        // across a store front, stepping through all 262,143 nonzero states
        // of an 18-bit field and sending them to a real wall over DMX; a
        // relief of colored glass lit and sounded by three field generators;
        // and a panel of sixty-three bulbs left to chance beside the same
        // bulbs driven by the field, after Vladimir Bonačić.
        example("Recreations/VladimirBonacic/DynamicObject"),
        example("Recreations/VladimirBonacic/NamaFrieze", [.dmx]),
        example("Recreations/VladimirBonacic/GFE164", [.audio]),
        example("Recreations/VladimirBonacic/Random63", [.dmx]),
        // The ruled sheets of the 1970s, registers of horizontals whose
        // intervals gather and open, and the floating chevrons and fans of
        // about 1980, after Nasreen Mohamedi.
        example("Recreations/NasreenMohamedi/Registers"),
        example("Recreations/NasreenMohamedi/Diagonals"),
        // The bent strands of one ruled sheet of the 1970s, every corner on a
        // crossing of line and guide, and the floating triangle of the 1980s
        // with its pale reflection, after Nasreen Mohamedi.
        example("Recreations/NasreenMohamedi/Strands"),
        example("Recreations/NasreenMohamedi/Reflection"),
        // The hard-edge wave of the 1970s, a ribbon of bands that enters
        // straight and breaks into the wave, and the wave standing up as a
        // flame; the ribbon parting over a sun of rings, and a mountain of
        // bands that climbs straight and comes down as the wave under four
        // skies and their suns, after Mohamed Melehi.
        example("Recreations/MohamedMelehi/Waves"),
        example("Recreations/MohamedMelehi/Flamme"),
        example("Recreations/MohamedMelehi/Soleil"),
        example("Recreations/MohamedMelehi/Volcanique"),
        // The concentric paintings of 1966 to 1970 and the vertical mosaics
        // of 1970 to 1972, short strokes of a flat brush laid in rings and in
        // columns with the ground showing between them, after Alma Thomas.
        example("Recreations/AlmaThomas/Rings"),
        example("Recreations/AlmaThomas/Columns"),
        // Two late paintings of 1976: red marks on three canvases that come
        // apart from left to right and dance in place, and a green pavement
        // cut into stones around eight whorls, after Alma Thomas.
        example("Recreations/AlmaThomas/RedAzaleas"),
        example("Recreations/AlmaThomas/GrassyMelodicChant"),
        // The modular sculptures: a block cut by a rule into verses that are
        // lifted apart and set back, and a block cut once into two parts that
        // slide apart and lock, after Saloua Raouda Choucair.
        example("Recreations/SalouaRaoudaChoucair/Poem"),
        example("Recreations/SalouaRaoudaChoucair/Duals"),
        // A second visit to Saloua Raouda Choucair: GreenModule is a painting of colored
        // bars locked together by half circles, and TrajectoryOfArches is straight thread
        // laced between a mast and slanted bars until arches appear.
        example("Recreations/SalouaRaoudaChoucair/GreenModule"),
        example("Recreations/SalouaRaoudaChoucair/TrajectoryOfArches"),
        // A photograph read to seven levels and printed as struck characters,
        // then derived three times, each degree its own sheet, after Waldemar
        // Cordeiro and Giorgio Moscati.
        example("Recreations/WaldemarCordeiro/Derivadas", [.samplePhotos]),
        // A crowd printed on continuous-form paper at four degrees of
        // contrast, hung side by side, after Waldemar Cordeiro.
        example("Recreations/WaldemarCordeiro/Gente", [.samplePhotos]),
        // Cordeiro's Concrete painting. EspiralDeArquimedes: the 1952 optical development
        // of the spiral of Archimedes, ruled circles, a red spiral, a traveling disk.
        // IdeiaVisivel: Ideia visivel of 1956, 21 lines, each stopped by one before it.
        example("Recreations/WaldemarCordeiro/EspiralDeArquimedes"),
        example("Recreations/WaldemarCordeiro/IdeiaVisivel"),
        // The Ondulaciones of 1975 and 1976, a ribbon of hard-edge bands that
        // wraps disc after disc in concentric arcs, and the fields cut by
        // circles of 1973, after Kazuya Sakai.
        example("Recreations/KazuyaSakai/Ondulaciones"),
        example("Recreations/KazuyaSakai/RightOff"),
        // A second visit to Kazuya Sakai. PinturaNo9 is the straight-edged canvas of 1969,
        // painted in coats with tape over the black and white. Integrales is the canvas on
        // its corner of 1979: rippling ribbons and rings, cut straight and slid apart.
        example("Recreations/KazuyaSakai/PinturaNo9"),
        example("Recreations/KazuyaSakai/Integrales"),
        // The Markov-chain designs of 1964, a grid of five gouaches decided
        // cell by cell from the two before, and the Artificial Mondrian
        // series of 1969, lines of chance lengths closing into colored
        // regions, after Hiroshi Kawano.
        example("Recreations/HiroshiKawano/Design"),
        example("Recreations/HiroshiKawano/ArtificialMondrian"),
        // The frieze of 1969, a chain reading the four cells already decided
        // around each place, its counts taken off three data pictures, and
        // the black and white strip of 40 by 200 cells, from the data
        // pictures through the counts and the printout to the hand's drawing.
        example("Recreations/HiroshiKawano/SimulatedColorMosaic"),
        example("Recreations/HiroshiKawano/Flow"),
        // The Structures of 1964 on, half-discs placed by a computer under
        // rules of color and shape continuing across a side, and the Lines
        // of 1973 on, chains of tangents and arcs whose every number was
        // drawn from chance, after Zdeněk Sýkora.
        example("Recreations/ZdenekSykora/Structure"),
        example("Recreations/ZdenekSykora/Lines"),
        // Zdenek Sykora, a second visit: GrayStructure is his first Structure of
        // 1962 to 1963, placed by hand under one rule about neighbors. Macrostructure
        // is a slanted piece of a Structure, enlarged until its borders read as lines.
        example("Recreations/ZdenekSykora/GrayStructure"),
        example("Recreations/ZdenekSykora/Macrostructure"),
        // The letter meem reduced to a disc and a line and written right to
        // left, and the Roots of 1977 on, a flower above the ground and its
        // roots below as words in Urdu script cut at the cloth's edge, after
        // Anwar Jalal Shemza.
        example("Recreations/AnwarJalalShemza/Meem"),
        example("Recreations/AnwarJalalShemza/Roots"),
        // Four rows of chessmen stacked from the square and the circle, each row a
        // tier taller than the last, and a net written with the letters B and D
        // with windows left in it for red words, after Anwar Jalal Shemza.
        example("Recreations/AnwarJalalShemza/ChessmenOne"),
        example("Recreations/AnwarJalalShemza/LoveLetterOne"),
        // Families of circles whose centers walk a ring or a straight path by
        // one constant step, after Eduardo Mac Entyre, and families of straight
        // lines slid a step to rule a face or turned an angle about a point of
        // light, after Miguel Ángel Vidal, the two who named Arte Generativo in
        // Buenos Aires in 1959.
        example("Recreations/MacEntyreVidal/Circunferencias"),
        example("Recreations/MacEntyreVidal/Focos"),
        // Mac Entyre and Vidal, a second visit. Trama: one family of circles woven
        // with two rectangles of ruled lines whose gap changes by a constant amount.
        // CajaGenerativa: a box of tinted acrylic and bent aluminum mirroring a room.
        example("Recreations/MacEntyreVidal/Trama"),
        example("Recreations/MacEntyreVidal/CajaGenerativa"),
        // A grid of 10 by 10 units on a surface of 4:5 and eight parts on it,
        // the warm ones displaced a unit a step along the border and the cold
        // ones along the diagonal, ruled in thin lines with a few cells painted
        // in full, and one of those cells enlarged until its lines are bands of
        // flat color; four frames cut into five equal panels and hung apart;
        // and congruent sheets laid across one bent surface, each the one
        // below it moved by a step, their overlaps mixed as paint, after Dóra
        // Maurer.
        example("Recreations/DoraMaurer/Displacements"),
        example("Recreations/DoraMaurer/QuasiImage"),
        example("Recreations/DoraMaurer/FiveOutOfFour"),
        example("Recreations/DoraMaurer/Overlappings"),
        // One gesture cast from random control points, laid down once as a
        // brush stroke and again and again as fine pen strokes behind it, and
        // one curve repeated along a larger copy of itself until the close
        // lines fold into a flower, after Roman Verostko.
        example("Recreations/RomanVerostko/Pathway"),
        example("Recreations/RomanVerostko/Cyberflower"),
        // Wires hung in front of a striped ground that shimmer and come apart
        // as you move, and a room of hanging tubes with a yellow orb in them
        // that you walk through, after Jesús Rafael Soto.
        example("Recreations/JesusRafaelSoto/Vibracion"),
        example("Recreations/JesusRafaelSoto/Penetrable"),
        // Squares standing off fine lines, their black edges lost over the
        // black lines as you move, and a floor field of painted rods whose
        // pale aisles follow you, after Jesus Rafael Soto.
        example("Recreations/JesusRafaelSoto/CuadradosOlivaYNegro"),
        example("Recreations/JesusRafaelSoto/Extension"),
        // Blades standing over strips of color, so the picture is made where
        // you stand, and three rooms of colored light the eye adapts to as
        // you walk between them, after Carlos Cruz-Diez.
        example("Recreations/CarlosCruzDiez/Physichromie"),
        example("Recreations/CarlosCruzDiez/Chromosaturation"),
        // A panel of blue, black, and white lines built to bring out a yellow
        // that is not on it, and a sheet of black lines that a motor slides over
        // fine colored lines, after Carlos Cruz-Diez.
        example("Recreations/CarlosCruzDiez/InductionChromatique"),
        example("Recreations/CarlosCruzDiez/Chromointerference"),
        // One structure of a square, two circles, and six lines, laid as a
        // tabla of wool yarn whose strands follow the nearest edge of their
        // field, and a sheet of drawings that each change its lines or the
        // spaces between them, after Eduardo Terrazas.
        example("Recreations/EduardoTerrazas/Cosmos"),
        example("Recreations/EduardoTerrazas/Posibilidades"),
        // Bands of yarn along a square's two diagonals, crossing four ways,
        // and upright bars a whole number of units long over fields of close
        // tones, after two more subseries of Eduardo Terrazas's structure.
        example("Recreations/EduardoTerrazas/Diagonales"),
        example("Recreations/EduardoTerrazas/CodigoDeBarras"),
        // Olive sheets laid one over another, each casting its shadow on the
        // ones under it while the light drifts, and a hot wall over bricks
        // with lines ruled in a cool plane, each with its halo, after
        // Gunther Gerzso.
        example("Recreations/GuntherGerzso/MansionDelAgua"),
        example("Recreations/GuntherGerzso/Simbiosis"),
        // Gunther Gerzso, a second visit: LaCiudadPerdida is a city of small lit blocks
        // that sinks into its ground and is found again (1948); RojoAzulAmarillo is a
        // gold board ruled line by line with a drafting machine (1970).
        example("Recreations/GuntherGerzso/LaCiudadPerdida"),
        example("Recreations/GuntherGerzso/RojoAzulAmarillo"),
        // Five wedges of painted concrete on a traffic island, seen from a
        // passing car, and a square of gilded metal punched in rows and lit
        // by candles, after Mathias Goeritz.
        example("Recreations/MathiasGoeritz/TorresDeSatelite"),
        example("Recreations/MathiasGoeritz/Mensaje"),
        // Mathias Goeritz, a second visit: the two works he made for the patio of El Eco in 1953.
        // LaSerpiente is one line of black steel broken at sharp angles, walked through in light 3D.
        // PoemaPlastico writes an unreadable poem of iron signs on a yellow wall, with the sun crossing.
        example("Recreations/MathiasGoeritz/LaSerpiente"),
        example("Recreations/MathiasGoeritz/PoemaPlastico"),
        // A black woodblock with white lines cut into it, some of them turning
        // a right angle, and columns of gold thread in a dark room, lit as a
        // viewer walks round them, after Lygia Pape.
        example("Recreations/LygiaPape/Tecelar"),
        example("Recreations/LygiaPape/Tteia"),
    ]
)
