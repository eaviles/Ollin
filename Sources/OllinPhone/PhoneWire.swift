// PhoneWire — the sensor-stream wire format shared by the Ollin iPhone capture
// app (Apps/OllinPhoneApp) and the Mac satellite (OllinPhone).
//
// LOAD-BEARING: this file is compiled *verbatim into both ends*. The iOS app
// includes it directly in its xcodegen sources, and it must not pull in Ollin or
// Metal — so this file imports only Foundation + simd. Everything Ollin-specific
// (Vector3, PointCloud, the device) lives in the other OllinPhone files, which
// the iOS app never sees. Keep this file dependency-free.
//
// The framing is a usbmuxd-tunnelled stream of tagged messages: a fixed
// little-endian header, then a payload the reader decodes by kind.

import Foundation
import simd

/// The framing + payload codec for the phone sensor stream. A frame is a
/// 12-byte header (`magic`, `version`, `kind`, reserved, `payloadLength`) followed
/// by the payload bytes; the reader parses the header to learn the payload length
/// and kind, reads the payload, and decodes it.
public enum PhoneWire {

    /// Frame marker — "OLN1" as a little-endian `UInt32`. A desynchronized stream
    /// fails this check and the reader drops the connection to resync.
    public static let magic: UInt32 = 0x4F4C_4E31

    /// Wire version. Pre-1.0 both ends are always rebuilt and shipped together (the
    /// app and the satellite share this file), so this is **not** bumped per payload
    /// change — just rebuild both. It becomes a real compatibility contract worth
    /// versioning at Ollin 1.0+, when an installed app might outlive a Mac update.
    public static let version: UInt8 = 1

    /// Header size: magic(4) + version(1) + kind(1) + reserved(2) + payloadLength(4).
    public static let headerByteCount = 12

    /// The TCP port the capture app listens on, tunnelled to the Mac via usbmuxd.
    /// Shared by both ends (this file compiles into the iOS app too), so the port
    /// can't drift between them.
    public static let streamPort: UInt16 = 1338

    /// The TCP port the capture app listens on for pictures of a sketch, in
    /// **Sketch** mode. Pictures use a connection of their own because they are
    /// most of what ever crosses the cable and they arrive sixty times a second:
    /// on the sensor connection a picture would wait behind a sensor read, and a
    /// mode request would wait behind a picture.
    public static let picturePort: UInt16 = 1339

    /// The TCP port the capture app listens on for a sketch that wants the
    /// camera's picture: the phone compresses its camera as video and sends each
    /// frame here with where the camera stood (`PhoneMessageKind.cameraPicture`),
    /// in every mode that runs an ARKit session. A connection of its own, for
    /// two reasons. The connection is the asking: the phone compresses only
    /// while a client is on this port, so a sketch that reads no picture costs
    /// the phone nothing. And a picture that is built on the one before it
    /// cannot be dropped once it is made, so the phone has to know, picture by
    /// picture, whether this cable is keeping up, which it can only know of a
    /// connection that carries nothing else.
    public static let cameraPort: UInt16 = 1340

    /// Defensive upper bound on a single payload, so a garbage header can't steer
    /// a huge read (a body pose is well under a kilobyte; motion is 60 bytes).
    /// Both framings hold to it, so it is also what bounds a picture traveling
    /// down the cable in one reference frame.
    public static let maxPayloadBytes = 1 << 20
}

/// Which sensor a frame carries.
public enum PhoneMessageKind: UInt8, Sendable, CaseIterable {
    /// CoreMotion device motion (attitude, gravity, rates) — the cheap transport
    /// smoke-test: if these numbers move on the Mac, the wire works.
    case deviceMotion = 1
    /// The ARKit bodies in view, bundled per frame (the tracker follows one today;
    /// the wire carries a list so more cost nothing later). Each body is a set of
    /// named joints, each a position and an orientation in model space with a flag
    /// saying whether the camera observed that joint, plus the anchor transform
    /// that stands the whole skeleton in ARKit world space and the person's
    /// estimated size as a scale factor.
    case bodyPose = 2
    /// The ARKit faces in view (up to 3 on TrueDepth) — each a deforming mesh, the
    /// 52 expression blendshapes, and a head pose, bundled per frame. The phone runs
    /// face tracking on its front TrueDepth camera, so it's mutually exclusive with
    /// body pose (which uses the rear camera).
    case face = 3
    /// A world-facing RGBD frame from the rear LiDAR — a metric depth map, a color
    /// image, the depth-grid intrinsics, optional per-pixel confidence, and the 6DoF
    /// camera pose, which unproject into a point cloud. The heaviest payload (hundreds
    /// of KB; depth is raw float32 — LZFSE compression is a later optimization), so it
    /// streams only while the app is in World mode (LiDAR rear camera).
    case depth = 4
    /// A person-segmentation matte computed on the phone: a grayscale alpha matte
    /// (0 = background … 255 = person) of the people in the scene, plus the
    /// matching color frame, which the Mac turns into a tintable silhouette and a
    /// person cutout. Two modes send it, one kind either way: **Segment** (rear
    /// camera, ARKit's on-device segmentation, its own session, so it shares the
    /// rear camera with body/depth) and **Selfie** (front camera, a Vision pass
    /// over a plain capture session, mirrored like the front-camera preview).
    case segmentation = 5
    /// One chunk of the reconstructed room surface from the rear LiDAR: a triangle
    /// mesh the phone builds and keeps improving as you walk around. ARKit divides
    /// the room into blocks and reports each as its own anchor, so this message
    /// carries **one block**, identified by a stable `id`. The Mac keeps a set of
    /// them, replaces a block when a better version arrives, and drops one the
    /// phone retires, which keeps each payload small while the room builds up
    /// piece by piece. Streams only in Room mode (LiDAR rear camera).
    case sceneMesh = 6
    /// One flat surface the phone has found: a floor, a wall, a table top. ARKit
    /// reports each as its own anchor and keeps growing it as you look around, so
    /// this message carries **one plane**, identified by a stable `id`, the same way
    /// a mesh block is. Streams in Room mode, and unlike the mesh it needs no LiDAR.
    case plane = 7
    /// What the room's light is doing: how bright it is and how warm. The phone
    /// measures this from the camera image, so it arrives in **every** mode, a few
    /// times a second. In Face mode it also carries a direction for the strongest
    /// light, which ARKit works out from the face itself.
    case light = 8
    /// The hands in view, bundled per frame: each a 21-joint skeleton the phone
    /// finds on-device (Vision) in the rear camera. Every joint carries an upright
    /// 2D image point; on a LiDAR phone each also carries a metric 3D position in
    /// ARKit world space, lifted through the depth map and the camera pose, so a
    /// hand lands in the same world the depth sweep and the room use.
    case handPose = 9
    /// The lines of text the phone can read in the rear camera, bundled per frame:
    /// each what it says, how sure the reader is, and the four corners of the line
    /// as upright 2D image points. On a LiDAR phone each corner also carries a
    /// metric 3D position in ARKit world space, lifted through the depth map and
    /// the camera pose, so a sign stands where it hangs in the room.
    case recognizedText = 10
    /// The pictures and objects the phone knows, and has found in the room,
    /// bundled per frame. The phone holds a library of reference pictures (any
    /// image file, with its printed width) and reference objects (a scanned
    /// `.arobject`), and reports each one it finds as a named 6DoF placement in
    /// ARKit world space, with the thing's real size in meters. This is what puts
    /// a sketch on a poster, a book cover, or a real object on a table.
    case marker = 11
    /// The phone held as a pointer: where it is and which way it points in ARKit
    /// world space, plus what the thumb is doing on the screen. This is the one
    /// message the person, rather than the room, fills in: a press, a slide, and a
    /// release are sent beside the pose, so a sketch can be pointed at and pressed.
    /// Plain world tracking carries it, so it needs no LiDAR, and the payload is
    /// small enough to send every frame.
    case wand = 12
    /// Where the rear camera's picture draws the eye, computed on the phone: a
    /// coarse heat map of visual attention, the bounding regions it peaks in, and
    /// the matching color frame. On a LiDAR phone each region's center also
    /// carries a metric 3D position in ARKit world space, lifted through the
    /// depth map and the camera pose, so the thing being looked at keeps a place
    /// in the room. Streams in Attention mode (rear camera).
    case saliency = 13
    /// What the phone's microphone is hearing, named: one reading per window of
    /// audio, every label the on-device sound classifier knows with how sure it
    /// is of each, strongest first, on the phone's own audio clock. The phone
    /// sends the whole judgment and the Mac decides what counts as a sound
    /// starting, since the readings run one way and a sketch sets its own
    /// threshold. Needs no camera, so it is sent beside every mode, behind the
    /// app's own Hear switch (the microphone asks its own permission).
    case sound = 14
    /// How the rear camera's picture is moving, everywhere at once: a dense
    /// field of motion vectors between two consecutive frames, measured on the
    /// phone, plus the matching color frame. The map is carried camera-native
    /// at a bounded size (a texture, the first per-pixel payload after the
    /// depth map and the matte) with the turn count that stands it upright, so
    /// the Mac turns the grid and every vector in it by the same quarter turns.
    /// Streams in Flow mode (rear camera); needs no LiDAR.
    case flow = 15
    /// Every finger on the phone's screen, one message each time they change:
    /// where each one sits, how wide it is, how hard it presses where the glass
    /// can tell, and how long it has been down. This is the phone as something
    /// you play rather than something that watches, so **Touch** mode runs no
    /// camera at all: the whole screen is the surface. A finger keeps one id
    /// from landing to leaving, and an id is never reused, which is how the Mac
    /// tells a finger that moved from one that just landed.
    case touch = 16
    /// The air the phone is standing in: how hard it presses, and how far the
    /// phone has risen since it started measuring. The barometer needs no
    /// camera, so it is sent beside whichever mode is running, behind the app's
    /// own Air switch (the altimeter asks its own permission).
    case air = 17
    /// What the phone is doing, and what it made of what the sketch asked for:
    /// the mode it is running, whether the device can do it, how many references
    /// it is looking for, and the sentences its own screen is showing. It is the
    /// answer to the traffic that runs the other way (`PhoneRequest`), so a
    /// sketch that declares a picture learns whether the phone could use it.
    case state = 18
    /// Where the camera stood and what its lens was for one frame of its picture:
    /// the pose in ARKit world space, the lens at the picture's own size, and the
    /// frame's number. It is sent for every frame of every mode that runs an ARKit
    /// session, so a sketch can draw in the room whatever the phone is tracking,
    /// and it is the record a recording keeps beside each frame of its video.
    case camera = 19
    /// One frame of the camera's picture, as compressed video, with the camera
    /// record of that same frame inside it: the picture and where the camera
    /// stood are one message, so they cannot part. Sent on a connection of its
    /// own (`PhoneWire.cameraPort`), and only while a sketch is on it.
    case cameraPicture = 20
}

/// The named joints the stream carries — a practical subset of ARKit's ~91-joint
/// skeleton, enough to draw a recognizable figure. The iOS app maps ARKit's joint
/// names onto these; the Mac side draws bones between them (`PhoneBody.skeleton`).
public enum PhoneJoint: UInt8, CaseIterable, Sendable {
    case root = 0
    case hips
    case spine
    case chest
    case neck
    case head
    case leftShoulder, leftElbow, leftWrist, leftHand
    case rightShoulder, rightElbow, rightWrist, rightHand
    case leftHip, leftKnee, leftAnkle, leftFoot
    case rightHip, rightKnee, rightAnkle, rightFoot
}

/// One CoreMotion sample, in the phone's reference frame. Quaternion is `(x,y,z,w)`;
/// gravity and acceleration are in g, rotation rate in rad/s.
public struct PhoneMotionSample: Sendable, Equatable {
    public var attitude: SIMD4<Float>
    public var gravity: SIMD3<Float>
    public var rotationRate: SIMD3<Float>
    public var userAcceleration: SIMD3<Float>
    public var timestamp: Double

    public init(attitude: SIMD4<Float>, gravity: SIMD3<Float>, rotationRate: SIMD3<Float>,
                userAcceleration: SIMD3<Float>, timestamp: Double) {
        self.attitude = attitude
        self.gravity = gravity
        self.rotationRate = rotationRate
        self.userAcceleration = userAcceleration
        self.timestamp = timestamp
    }
}

/// One joint of a streamed skeleton: where it is and which way it points, both in
/// model space (the pelvis root at the origin), plus whether the camera actually
/// observed it this frame. ARKit's full rig carries joints the model does not see
/// (they interpolate between tracked neighbors so a rigged mesh maps cleanly);
/// `tracked` is false for those.
public struct PhoneJointSample: Sendable, Equatable {
    /// The joint's position in meters, model space.
    public var position: SIMD3<Float>
    /// The joint's orientation as a quaternion `(x, y, z, w)`, model space.
    public var orientation: SIMD4<Float>
    /// Whether the camera observed this joint (vs. the rig filling it in).
    public var isTracked: Bool

    public init(position: SIMD3<Float>, orientation: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 1),
                isTracked: Bool = true) {
        self.position = position
        self.orientation = orientation
        self.isTracked = isTracked
    }
}

/// One ARKit body-pose sample: every reported joint in **meters**, model space
/// (the pelvis root at the origin, x right, y up, z toward the camera, ARKit's
/// convention), the anchor transform that places that model space in ARKit world
/// space, the person's estimated size, and whether ARKit currently has tracking.
public struct PhonePoseSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    /// Model space → ARKit world space (meters, y up, the origin where the
    /// session started). Multiply a model-space joint through this to stand the
    /// skeleton where the person stands.
    public var anchor: simd_float4x4
    /// How the person's size relates to the default rig height (1 = the default
    /// rig; smaller people give smaller factors).
    public var scaleFactor: Float
    public var joints: [PhoneJoint: PhoneJointSample]

    public init(isTracked: Bool, timestamp: Double, anchor: simd_float4x4 = matrix_identity_float4x4,
                scaleFactor: Float = 1, joints: [PhoneJoint: PhoneJointSample]) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.anchor = anchor
        self.scaleFactor = scaleFactor
        self.joints = joints
    }
}

/// The 52 ARKit face blendshapes, in a fixed order so the wire can carry them as a
/// bare positional array (the index *is* the shape) with no keys. The iOS app maps
/// each onto ARKit's `ARFaceAnchor.BlendShapeLocation`; the Mac side reads them by
/// case off `PhoneFace`. A coefficient is `0` (neutral) … `1` (fully expressed).
public enum PhoneBlendShape: UInt8, CaseIterable, Sendable {
    // Eyes — left
    case eyeBlinkLeft = 0, eyeLookDownLeft, eyeLookInLeft, eyeLookOutLeft
    case eyeLookUpLeft, eyeSquintLeft, eyeWideLeft
    // Eyes — right
    case eyeBlinkRight, eyeLookDownRight, eyeLookInRight, eyeLookOutRight
    case eyeLookUpRight, eyeSquintRight, eyeWideRight
    // Jaw
    case jawForward, jawLeft, jawRight, jawOpen
    // Mouth
    case mouthClose, mouthFunnel, mouthPucker, mouthLeft, mouthRight
    case mouthSmileLeft, mouthSmileRight, mouthFrownLeft, mouthFrownRight
    case mouthDimpleLeft, mouthDimpleRight, mouthStretchLeft, mouthStretchRight
    case mouthRollLower, mouthRollUpper, mouthShrugLower, mouthShrugUpper
    case mouthPressLeft, mouthPressRight, mouthLowerDownLeft, mouthLowerDownRight
    case mouthUpperUpLeft, mouthUpperUpRight
    // Brows
    case browDownLeft, browDownRight, browInnerUp, browOuterUpLeft, browOuterUpRight
    // Cheeks
    case cheekPuff, cheekSquintLeft, cheekSquintRight
    // Nose
    case noseSneerLeft, noseSneerRight
    // Tongue
    case tongueOut
}

/// One ARKit face sample: whether ARKit has the face, the capture timestamp, the
/// head's world pose (rotation `(x,y,z,w)` + position in meters), the 52 expression
/// `blendShapes` (positional, in `PhoneBlendShape` order), the deforming
/// `meshVertices` in **face-local** space (centered on the face, meters), the
/// `triangleIndices` (the mesh topology, constant per device, three indices per
/// triangle) so the Mac can draw a real mesh, not just a point cloud, and the
/// per-vertex `textureCoordinates` so that mesh can carry a texture.
///
/// The eyes and the gaze are carried too, all **face-local** (relative to the head):
/// each eye as a rotation `(x,y,z,w)` + position, and `lookAtPoint` as the point the
/// two eyes converge on. Multiply by the head pose to stand them in world space.
public struct PhoneFaceSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var headOrientation: SIMD4<Float>
    public var headPosition: SIMD3<Float>
    public var blendShapes: [Float]
    public var meshVertices: [SIMD3<Float>]
    public var triangleIndices: [UInt16]
    public var textureCoordinates: [SIMD2<Float>]
    public var leftEyeOrientation: SIMD4<Float>
    public var leftEyePosition: SIMD3<Float>
    public var rightEyeOrientation: SIMD4<Float>
    public var rightEyePosition: SIMD3<Float>
    public var lookAtPoint: SIMD3<Float>

    public init(isTracked: Bool, timestamp: Double, headOrientation: SIMD4<Float>,
                headPosition: SIMD3<Float>, blendShapes: [Float], meshVertices: [SIMD3<Float>],
                triangleIndices: [UInt16] = [], textureCoordinates: [SIMD2<Float>] = [],
                leftEyeOrientation: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 1),
                leftEyePosition: SIMD3<Float> = .zero,
                rightEyeOrientation: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 1),
                rightEyePosition: SIMD3<Float> = .zero,
                lookAtPoint: SIMD3<Float> = .zero) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.headOrientation = headOrientation
        self.headPosition = headPosition
        self.blendShapes = blendShapes
        self.meshVertices = meshVertices
        self.triangleIndices = triangleIndices
        self.textureCoordinates = textureCoordinates
        self.leftEyeOrientation = leftEyeOrientation
        self.leftEyePosition = leftEyePosition
        self.rightEyeOrientation = rightEyeOrientation
        self.rightEyePosition = rightEyePosition
        self.lookAtPoint = lookAtPoint
    }
}

/// One world-facing RGBD frame from the phone's rear LiDAR: a metric depth map
/// (`depth`, meters, row-major from the top-left, `depthWidth × depthHeight`), the
/// matching JPEG color image (`colorJPEG`, decoded on the Mac side so this file
/// stays free of ImageIO), the camera intrinsics **already scaled to the depth
/// grid** (`fx`/`fy`/`cx`/`cy`, so the Mac builds a `CameraIntrinsics` straight
/// against `depthWidth × depthHeight`), optional per-pixel `confidence` (`0`/`1`/`2`,
/// matching the depth grid), and the camera's 6DoF pose (`cameraTransform`,
/// camera→world, ARKit's column-major `simd_float4x4`) for the multi-frame world
/// fusion to come.
///
/// Depth is carried **raw** (not compressed) — a 256×192 LiDAR map is ~196 KB,
/// comfortable over USB; LZFSE compression is a documented later optimization. The
/// color JPEG keeps the payload well under `PhoneWire.maxPayloadBytes`.
public struct PhoneDepthSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var depthWidth: Int
    public var depthHeight: Int
    public var fx: Float
    public var fy: Float
    public var cx: Float
    public var cy: Float
    public var cameraTransform: simd_float4x4
    public var colorJPEG: Data
    public var depth: [Float]
    public var confidence: [UInt8]?

    public init(isTracked: Bool, timestamp: Double, depthWidth: Int, depthHeight: Int,
                fx: Float, fy: Float, cx: Float, cy: Float, cameraTransform: simd_float4x4,
                colorJPEG: Data, depth: [Float], confidence: [UInt8]?) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.depthWidth = depthWidth
        self.depthHeight = depthHeight
        self.fx = fx
        self.fy = fy
        self.cx = cx
        self.cy = cy
        self.cameraTransform = cameraTransform
        self.colorJPEG = colorJPEG
        self.depth = depth
        self.confidence = confidence
    }
}

/// One person-segmentation frame from the phone's camera: a grayscale alpha
/// `matte` (`matteWidth × matteHeight`, row-major from the top-left, 0 = background
/// … 255 = person), and the matching JPEG color frame
/// (`colorJPEG`, decoded on the Mac side so this file stays free of ImageIO). The
/// matte is downscaled on the phone to a bounded size: it's a soft mask, and the
/// Mac rescales it onto the color when it builds the cutout, so the payload stays
/// small.
///
/// Both arrive aligned with each other. `orientation` is the number of 90°
/// **clockwise** turns the Mac applies to both to stand them upright for how the
/// phone was held (0…3). Segment mode sends camera-native (sensor-landscape)
/// buffers with the turn count that fixes them; Selfie mode rotates on the phone
/// and always sends 0. Rotating both by the same amount keeps them aligned.
public struct PhoneSegmentationSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var matteWidth: Int
    public var matteHeight: Int
    public var orientation: UInt8
    public var matte: [UInt8]
    public var colorJPEG: Data

    public init(isTracked: Bool, timestamp: Double, matteWidth: Int, matteHeight: Int,
                orientation: UInt8 = 0, matte: [UInt8], colorJPEG: Data) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.matteWidth = matteWidth
        self.matteHeight = matteHeight
        self.orientation = orientation
        self.matte = matte
        self.colorJPEG = colorJPEG
    }
}

/// What the phone thinks a piece of the room is. ARKit labels every triangle of
/// the reconstructed mesh with one of these while it scans, and labels each flat
/// surface it finds the same way, so a sketch can treat the floor differently from
/// a wall, or keep only the tables. A part the phone is unsure about stays
/// `unclassified`, which is most of them early in a scan.
///
/// The raw values are contiguous from `0`, and the iOS app maps ARKit's own
/// labels onto them, so the wire carries one byte per triangle. A test pins the
/// contiguity, the same way the blendshape order is pinned.
public enum PhoneSurface: UInt8, CaseIterable, Sendable {
    case unclassified = 0
    case wall, floor, ceiling, table, seat, window, door
}

/// One block of the reconstructed room surface, in the coordinate space of its own
/// anchor: `vertices` and `normals` are anchor-local meters, and `transform` places
/// the block in ARKit's fixed world (the same world `PhoneDepthSample.cameraTransform`
/// reports). `triangleIndices` is a triangle list, three indices per triangle, and
/// `surfaces` carries one `PhoneSurface` per triangle (empty when the
/// device scans without classification).
///
/// `id` is the block's stable identity: the phone sends the same `id` again with a
/// better mesh as the scan improves, so the Mac replaces that block in place rather
/// than piling up copies. `removed` is the retirement notice, and the payload then
/// carries no geometry, so the Mac drops the block.
///
/// `scan` says which run of the scanner the block belongs to. Starting a scan resets
/// the phone's world origin, so blocks from an earlier run are in a coordinate space
/// that no longer exists. The number changes with every run, and the Mac drops the
/// old room the moment it sees a new one.
///
/// Geometry is carried raw, which makes a block tens of kilobytes. The phone sends
/// only a few blocks per second, and skips a block too big for one payload, so the
/// wire stays quiet while a whole room accumulates.
public struct PhoneSceneMeshSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var id: UUID
    public var scan: UInt32
    public var isRemoved: Bool
    public var transform: simd_float4x4
    public var vertices: [SIMD3<Float>]
    public var normals: [SIMD3<Float>]
    public var triangleIndices: [UInt32]
    public var surfaces: [PhoneSurface]

    public init(isTracked: Bool, timestamp: Double, id: UUID, scan: UInt32 = 0,
                isRemoved: Bool = false, transform: simd_float4x4,
                vertices: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [],
                triangleIndices: [UInt32] = [], surfaces: [PhoneSurface] = []) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.id = id
        self.scan = scan
        self.isRemoved = isRemoved
        self.transform = transform
        self.vertices = vertices
        self.normals = normals
        self.triangleIndices = triangleIndices
        self.surfaces = surfaces
    }
}

/// Which way a found surface faces: flat like a floor or a table top, or upright
/// like a wall. ARKit sorts every plane into one of the two, and a sketch that
/// wants somewhere to stand an object asks for the flat ones.
public enum PhonePlaneAlignment: UInt8, CaseIterable, Sendable {
    case horizontal = 0
    case vertical
}

/// One flat surface the phone has found, in the coordinate space of its own anchor:
/// `center` and `boundary` are anchor-local meters, and `transform` places that
/// origin in ARKit's fixed world (the same world `PhoneDepthSample.cameraTransform`
/// and the room mesh report). The surface always lies in the anchor's own XZ plane,
/// so its normal is the anchor's up axis whichever way it faces.
///
/// `width` and `height` are the size of the smallest upright box around it, turned
/// by `rotationOnYAxis` so a table at an angle still measures as a table rather than
/// as the bigger box holding it. `boundary` is the real outline, a **convex** polygon
/// ARKit fits around everything it has seen of the surface, which is what a sketch
/// draws when a rectangle is too coarse.
///
/// `id`, `scan`, and `removed` work exactly as they do for a mesh block: the same
/// `id` arrives again with a better shape, a new `scan` number means the phone
/// restarted and the old world is gone, and a removal carries no geometry (ARKit
/// retires a plane when it merges it into a bigger one).
public struct PhonePlaneSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var id: UUID
    public var scan: UInt32
    public var isRemoved: Bool
    public var transform: simd_float4x4
    public var center: SIMD3<Float>
    public var width: Float
    public var height: Float
    public var rotationOnYAxis: Float
    public var alignment: PhonePlaneAlignment
    public var surface: PhoneSurface
    public var boundary: [SIMD3<Float>]

    public init(isTracked: Bool, timestamp: Double, id: UUID, scan: UInt32 = 0,
                isRemoved: Bool = false, transform: simd_float4x4,
                center: SIMD3<Float> = .zero, width: Float = 0, height: Float = 0,
                rotationOnYAxis: Float = 0, alignment: PhonePlaneAlignment = .horizontal,
                surface: PhoneSurface = .unclassified, boundary: [SIMD3<Float>] = []) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.id = id
        self.scan = scan
        self.isRemoved = isRemoved
        self.transform = transform
        self.center = center
        self.width = width
        self.height = height
        self.rotationOnYAxis = rotationOnYAxis
        self.alignment = alignment
        self.surface = surface
        self.boundary = boundary
    }
}

/// What the phone measures of the light around it, read off the camera image.
///
/// `ambientIntensity` is in lumens, where **1000 is ordinary indoor light**, and
/// `colorTemperature` is in kelvin, where **6500 is neutral white**. Lower is the
/// warm yellow of a lamp, higher the cool blue of a window or an overcast sky.
///
/// The rest arrives only in Face mode. Watching a face gives ARKit enough to say
/// where the light comes from, so `hasDirection` turns on and brings `direction`
/// (the way the strongest light travels, in world space), `directionalIntensity`
/// (lumens), and the 27 `sphericalHarmonics` coefficients (nine per color channel,
/// the compact description of light arriving from every direction at once). A
/// world-facing session has no face to read, so it sends the two ambient numbers
/// on their own.
public struct PhoneLightSample: Sendable, Equatable {
    public var timestamp: Double
    public var ambientIntensity: Float
    public var colorTemperature: Float
    public var hasDirection: Bool
    public var direction: SIMD3<Float>
    public var directionalIntensity: Float
    public var sphericalHarmonics: [Float]

    public init(timestamp: Double, ambientIntensity: Float, colorTemperature: Float,
                hasDirection: Bool = false, direction: SIMD3<Float> = .zero,
                directionalIntensity: Float = 0, sphericalHarmonics: [Float] = []) {
        self.timestamp = timestamp
        self.ambientIntensity = ambientIntensity
        self.colorTemperature = colorTemperature
        self.hasDirection = hasDirection
        self.direction = direction
        self.directionalIntensity = directionalIntensity
        self.sphericalHarmonics = sphericalHarmonics
    }
}

/// The 21 joints of a streamed hand skeleton: the wrist, then four joints along
/// each finger from base to tip. The raw values are contiguous from `0`, so the
/// wire carries one byte per joint; a test pins the contiguity, the same way the
/// blendshape order is pinned. The iOS app maps Vision's joint names onto these;
/// the Mac side draws bones between them (`PhoneHand.skeleton`).
public enum PhoneHandJoint: UInt8, CaseIterable, Sendable {
    case wrist = 0
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip
}

/// Which hand a skeleton belongs to, from the camera's point of view, or
/// `unknown` when the model can't say.
public enum PhoneHandChirality: UInt8, CaseIterable, Sendable {
    case unknown = 0
    case left
    case right
}

/// One joint of a streamed hand: where it sits in the picture, and (when the
/// phone lifted it) where it sits in the world.
///
/// `point` is an upright normalized image point, `0...1` with the origin at the
/// **lower-left** and y pointing up, already turned for how the phone was held,
/// so it maps straight onto a canvas rectangle whichever way the phone points.
/// `confidence` is the model's own `0...1` trust in the joint. On a LiDAR phone
/// `hasWorldPosition` turns on and `worldPosition` carries the joint in meters,
/// ARKit world space (y up, the origin where the session started).
public struct PhoneHandJointSample: Sendable, Equatable {
    public var point: SIMD2<Float>
    public var confidence: Float
    public var hasWorldPosition: Bool
    public var worldPosition: SIMD3<Float>

    public init(point: SIMD2<Float>, confidence: Float = 1,
                hasWorldPosition: Bool = false, worldPosition: SIMD3<Float> = .zero) {
        self.point = point
        self.confidence = confidence
        self.hasWorldPosition = hasWorldPosition
        self.worldPosition = worldPosition
    }
}

/// One hand the phone found: which hand it is, the model's overall confidence,
/// and the joints it was sure enough about (a joint the model couldn't place is
/// absent). `tracked` reports the ARKit session's own tracking state, which is
/// what says whether the world positions are standing in a steady world.
public struct PhoneHandSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var chirality: PhoneHandChirality
    public var confidence: Float
    public var joints: [PhoneHandJoint: PhoneHandJointSample]

    public init(isTracked: Bool, timestamp: Double, chirality: PhoneHandChirality = .unknown,
                confidence: Float = 1, joints: [PhoneHandJoint: PhoneHandJointSample]) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.chirality = chirality
        self.confidence = confidence
        self.joints = joints
    }
}

/// One line of text the phone read: what it says, the reader's confidence, and
/// where the line sits in the picture. Its four `corners` are upright normalized
/// image points (`0…1`, lower-left origin, y up, already turned for how the phone
/// was held), in perimeter order: top-left, top-right, bottom-right, bottom-left.
///
/// On a LiDAR phone `hasWorldCorners` turns on and `worldCorners` carries the
/// same four corners in meters, ARKit world space (y up, the origin where the
/// session started), lifted through the depth map and the camera pose: all four
/// or none, since three corners are not a quad. `isTracked` reports the ARKit
/// session's own tracking state, which is what says whether the world corners
/// stand in a steady world.
public struct PhoneTextSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var text: String
    public var confidence: Float
    /// Four upright normalized image points, perimeter order (tl, tr, br, bl).
    public var corners: [SIMD2<Float>]
    public var hasWorldCorners: Bool
    /// Four metric world-space corners in the same order, or empty.
    public var worldCorners: [SIMD3<Float>]

    public init(isTracked: Bool, timestamp: Double, text: String, confidence: Float = 1,
                corners: [SIMD2<Float>], hasWorldCorners: Bool = false,
                worldCorners: [SIMD3<Float>] = []) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.text = text
        self.confidence = confidence
        self.corners = corners
        self.hasWorldCorners = hasWorldCorners
        self.worldCorners = worldCorners
    }
}

/// Which kind of thing the phone recognized: a flat picture it knows, or a solid
/// object someone scanned into an `.arobject` file.
public enum PhoneMarkerKind: UInt8, CaseIterable, Sendable {
    case image = 0
    case object = 1
}

/// One picture or object the phone knows and has found in the room: its name (the
/// reference file's own name), where it stands, and how big it really is.
///
/// `transform` is the anchor's own matrix in ARKit world space (meters, y up, the
/// origin where the session started), the same world the depth sweep, the room, and
/// the hands stand in. A picture's anchor sits at the middle of the picture and
/// **lies flat in that frame's x-z plane**, with the anchor's y axis pointing out of
/// the printed face; a solid object's anchor keeps the origin the scan gave it, and
/// `center` is the offset from there to the middle of its box. `size` is the thing
/// itself in meters (a picture's width and height, a zero depth; an object's whole
/// box), and `scaleFactor` is what ARKit makes of the printed size when it is asked
/// to estimate it: 1.1 means the picture in the room is a tenth bigger than the
/// name said.
public struct PhoneMarkerSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    /// The anchor's own id, stable for as long as the phone holds this find.
    public var id: UUID
    /// The reference's name: the picture or object file's own name, without its
    /// extension and without the size the name may state.
    public var name: String
    public var kind: PhoneMarkerKind
    /// Anchor to world, in meters.
    public var transform: simd_float4x4
    /// The thing's real size in meters: width, height, depth (a picture's depth is 0).
    public var size: SIMD3<Float>
    /// The middle of the thing's box, in the anchor's own frame (zero for a picture,
    /// whose anchor already sits at its middle).
    public var center: SIMD3<Float>
    /// What ARKit makes of the stated size, 1 when it has nothing to say.
    public var scaleFactor: Float

    public init(isTracked: Bool, timestamp: Double, id: UUID, name: String,
                kind: PhoneMarkerKind, transform: simd_float4x4,
                size: SIMD3<Float>, center: SIMD3<Float> = .zero,
                scaleFactor: Float = 1) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.id = id
        self.name = name
        self.kind = kind
        self.transform = transform
        self.size = size
        self.center = center
        self.scaleFactor = scaleFactor
    }
}

/// The phone held as a pointer: where it is, which way it points, and what the
/// thumb is doing on the screen.
///
/// `transform` is the camera's own pose in ARKit world space, exactly as ARKit
/// reports it, whose axes are fixed to the **landscape** sensor however the phone
/// is held. `quarterTurnsCW` is what turns those axes upright for the hold, and
/// `PhoneWire.wandFrame(fromCamera:quarterTurnsCW:)` does it, so the correction is
/// arithmetic a Mac test can pin rather than something buried in the app.
///
/// The press is carried two ways on purpose. `isPressed` says whether a finger is
/// down at this instant, which is what a held drag reads; `pressCount` rises by
/// one each time a finger lands and never falls, so a sketch reading at its own
/// rate still sees a quick tap it was not looking at the moment it happened.
public struct PhoneWandSample: Sendable, Equatable {
    /// Whether ARKit is tracking the room normally. False while it is starting up
    /// or has lost its place, when the pose is worth nothing.
    public var isTracked: Bool
    public var timestamp: Double
    /// The camera pose in ARKit world space (meters, y up, the origin where the
    /// session started), landscape axes.
    public var transform: simd_float4x4
    /// Quarter turns clockwise that stand the landscape axes upright for how the
    /// phone is being held. Portrait is 1, the same count the other streams carry.
    public var quarterTurnsCW: UInt8
    /// Whether a finger is on the screen right now.
    public var isPressed: Bool
    /// How many presses have happened since the app started. Rises by one as each
    /// finger lands, and never falls.
    public var pressCount: UInt32
    /// Whether `touch` means anything this frame.
    public var hasTouch: Bool
    /// Where the thumb sits on the screen: -1 to 1 across, -1 to 1 up, the middle
    /// at zero. Zero when nothing is touching.
    public var touch: SIMD2<Float>

    public init(isTracked: Bool, timestamp: Double, transform: simd_float4x4,
                quarterTurnsCW: UInt8 = 1, isPressed: Bool = false, pressCount: UInt32 = 0,
                hasTouch: Bool = false, touch: SIMD2<Float> = .zero) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.transform = transform
        self.quarterTurnsCW = quarterTurnsCW
        self.isPressed = isPressed
        self.pressCount = pressCount
        self.hasTouch = hasTouch
        self.touch = touch
    }
}

/// Where the camera stood, and what its lens was, for one frame of its picture.
///
/// `transform` is the camera's pose in ARKit world space exactly as ARKit reports
/// it, with its axes fixed to the **landscape** sensor however the phone is held,
/// and the lens (`fx`, `fy`, `cx`, `cy`) is measured in pixels of the picture as
/// the sensor delivers it, `imageWidth` by `imageHeight`. `quarterTurnsCW` is the
/// count that stands both upright for the hold; the Mac turns the picture, the
/// lens, and the axes by the same amount, so the three cannot disagree.
///
/// `frameIndex` counts the frames of one run of the camera from zero. In a
/// recording it is the number of the video frame this record belongs to, which
/// is what lets a reader prove that picture `k` and record `k` are one instant.
public struct PhoneCameraSample: Sendable, Equatable {
    /// Whether ARKit is tracking the room normally. False while it is starting up
    /// or has lost its place, when the pose is worth nothing.
    public var isTracked: Bool
    /// The frame's capture time, in seconds on the phone's own clock.
    public var timestamp: Double
    /// The frame's number, counted from zero.
    public var frameIndex: UInt32
    /// The picture's size in pixels as the sensor delivers it (landscape).
    public var imageWidth: Int
    public var imageHeight: Int
    /// The lens, in pixels of that picture: the focal lengths and the point the
    /// lens looks through.
    public var fx: Float
    public var fy: Float
    public var cx: Float
    public var cy: Float
    /// The camera pose in ARKit world space (meters, y up, the origin where the
    /// session started), landscape axes.
    public var transform: simd_float4x4
    /// Quarter turns clockwise that stand the picture upright for how the phone
    /// is held. Portrait is 1, the same count the other streams carry.
    public var quarterTurnsCW: UInt8

    public init(isTracked: Bool, timestamp: Double, frameIndex: UInt32,
                imageWidth: Int, imageHeight: Int,
                fx: Float, fy: Float, cx: Float, cy: Float,
                transform: simd_float4x4, quarterTurnsCW: UInt8 = 1) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.frameIndex = frameIndex
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.fx = fx
        self.fy = fy
        self.cx = cx
        self.cy = cy
        self.transform = transform
        self.quarterTurnsCW = quarterTurnsCW
    }
}

/// One frame of the camera's picture on the cable: the compressed picture, and
/// the camera record of the frame it is a picture of.
///
/// `camera` is the same record the sensor connection carries for this frame
/// (`PhoneMessage.camera`), repeated here so the picture never has to be
/// matched to it by time: a reader that has decoded this picture holds where
/// the camera stood when it was taken.
///
/// `sequence` counts the pictures sent on one connection from zero. The phone
/// skips a frame it cannot send before it compresses it, so the camera's own
/// `frameIndex` has gaps that mean nothing; a gap in `sequence` means a picture
/// was lost after it was made, and every picture built on it is unusable until
/// the next keyframe.
///
/// The three color values say how the picture's numbers are to be read, in the
/// code points video standards share (ITU-T H.273: 1 is BT.709, 6 is the
/// BT.601 matrix a phone's camera uses, 2 is "unspecified"). The compressed
/// stream's own parameter sets do not carry them across, and a picture read
/// with the wrong matrix is off by tens of levels in its strong colors.
public struct PhoneCameraPicture: Sendable, Equatable {
    /// Where the camera stood and what its lens was for this picture.
    public var camera: PhoneCameraSample
    /// This picture's number on its connection, counted from zero.
    public var sequence: UInt32
    /// How the picture's colors are to be read (H.273 code points).
    public var colorPrimaries: UInt8
    public var transferFunction: UInt8
    public var yCbCrMatrix: UInt8
    /// The compressed picture, as the sensor delivered it (not yet upright).
    public var picture: PhonePicture

    /// The code point that says a color value was not given.
    public static let unspecified: UInt8 = 2

    public init(camera: PhoneCameraSample, sequence: UInt32,
                colorPrimaries: UInt8 = PhoneCameraPicture.unspecified,
                transferFunction: UInt8 = PhoneCameraPicture.unspecified,
                yCbCrMatrix: UInt8 = PhoneCameraPicture.unspecified,
                picture: PhonePicture) {
        self.camera = camera
        self.sequence = sequence
        self.colorPrimaries = colorPrimaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
        self.picture = picture
    }
}

public extension PhoneWire {

    /// The lens of a picture after the picture is turned upright: the same
    /// quarter turns clockwise applied to the focal lengths, the point the lens
    /// looks through, and the picture's size.
    ///
    /// A picture turned a quarter clockwise puts its old top edge on its new
    /// right, so a point `(u, v)` lands at `(height - v, u)`: the two focal
    /// lengths trade places and the point the lens looks through moves with the
    /// pixels. Lives here, in the file both ends share, beside the turn of the
    /// axes it has to agree with (`wandFrame(fromCamera:quarterTurnsCW:)`).
    static func uprightLens(fx: Float, fy: Float, cx: Float, cy: Float,
                            width: Int, height: Int, quarterTurnsCW: UInt8)
        -> (fx: Float, fy: Float, cx: Float, cy: Float, width: Int, height: Int) {
        let w = Float(width), h = Float(height)
        switch quarterTurnsCW % 4 {
        case 1:  return (fy, fx, h - cy, cx, height, width)
        case 2:  return (fx, fy, w - cx, h - cy, width, height)
        case 3:  return (fy, fx, cy, w - cx, height, width)
        default: return (fx, fy, cx, cy, width, height)
        }
    }

    /// Turn ARKit's camera pose into the frame of the phone **as it is held**: x
    /// across the screen to the right, y up the screen, z out of the screen toward
    /// the person. The rear camera therefore looks along **-z**, the same way a
    /// camera looks in Ollin's own 3D.
    ///
    /// ARKit fixes the camera's axes to the landscape sensor whatever the hold, so
    /// in portrait its "up" runs across the phone. `quarterTurnsCW` is the count
    /// that stands the picture upright (portrait is 1), and the axes turn by the
    /// same amount about the camera's own z: a picture turned a quarter clockwise
    /// puts its old top at its new right, so the old y axis becomes the new x.
    ///
    /// Only the axes turn. The origin, the scale, and the pointing direction are
    /// untouched, so a wrong count tips the drawing on its side without moving it.
    static func wandFrame(fromCamera transform: simd_float4x4,
                          quarterTurnsCW: UInt8) -> simd_float4x4 {
        let x = transform.columns.0, y = transform.columns.1
        switch quarterTurnsCW % 4 {
        case 1:  return simd_float4x4(y, -x, transform.columns.2, transform.columns.3)
        case 2:  return simd_float4x4(-x, -y, transform.columns.2, transform.columns.3)
        case 3:  return simd_float4x4(-y, x, transform.columns.2, transform.columns.3)
        default: return transform
        }
    }

    /// How wide the picture in a reference file is printed, read from the file's own
    /// name: `poster@30cm.png` is 30 centimeters across, `card-50mm.jpg` is 50
    /// millimeters, `plate 12in.heic` is twelve inches, `tile_0.4m.png` is 0.4
    /// meters. ARKit needs that measurement to place a picture in meters, and the
    /// name is the one place a person can state it with no app of our own to type it
    /// into. A name that says nothing gets `stated: false` and the fallback width,
    /// which the app then reports on its own screen.
    ///
    /// The size must end the name (`poster@30cm`), so a word that merely ends in a
    /// unit (`diagram`, `platinum`) says nothing, and an absurd measurement (under a
    /// centimeter, over five meters) is refused rather than trusted. Lives here, in
    /// the file both ends share, so a Mac test can pin arithmetic the phone runs.
    static func markerWidth(fromName name: String,
                            fallback: Double = 0.15) -> (meters: Double, stated: Bool) {
        // Drop the extension, then read backwards: a unit at the very end, and a
        // number right before it.
        let chars = Array(markerStem(name).lowercased())
        // Longest unit first, so "mm" is never read as "m".
        let units: [(suffix: [Character], toMeters: Double)] = [
            (["m", "m"], 0.001), (["c", "m"], 0.01), (["i", "n"], 0.0254), (["m"], 1),
        ]
        for unit in units {
            let n = unit.suffix.count
            guard chars.count > n, Array(chars.suffix(n)) == unit.suffix else { continue }
            var i = chars.count - n
            var digits: [Character] = []
            var dots = 0
            while i > 0 {
                let c = chars[i - 1]
                if c.isNumber {
                    digits.append(c)
                } else if c == "." && dots == 0 && !digits.isEmpty {
                    dots += 1
                    digits.append(c)
                } else {
                    break
                }
                i -= 1
            }
            guard !digits.isEmpty, let value = Double(String(digits.reversed())) else { continue }
            let meters = value * unit.toMeters
            guard meters >= 0.01, meters <= 5 else { continue }
            return (meters, true)
        }
        return (fallback, false)
    }

    /// The reference's name with any stated size taken off the end, which is what a
    /// sketch matches on: `poster@30cm.png` is the marker named `poster`.
    static func markerName(fromFileName fileName: String) -> String {
        let stem = markerStem(fileName)
        guard markerWidth(fromName: stem).stated else { return stem }
        // Walk back over the unit, the number, and one separator.
        var chars = Array(stem)
        while let last = chars.last, last.isLetter { chars.removeLast() }
        while let last = chars.last, last.isNumber || last == "." { chars.removeLast() }
        while let last = chars.last, last == "@" || last == "-" || last == "_" || last == " " {
            chars.removeLast()
        }
        let trimmed = String(chars)
        return trimmed.isEmpty ? stem : trimmed
    }

    /// The picture files the phone will read as a reference. HEIC is in the list
    /// because that is what the phone's own camera writes.
    static let markerImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "bmp",
    ]

    /// The file a scanned solid object arrives in.
    static let markerObjectExtension = "arobject"

    /// The file name with its extension taken off, and nothing else. Only a known
    /// reference extension counts, so `tile_0.4m.png` loses `png` and keeps the
    /// `0.4m` that states its size, and `my.great.poster` keeps all three words.
    /// Both readers above run through this, so calling either one twice gives the
    /// same answer.
    static func markerStem(_ fileName: String) -> String {
        guard let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex else {
            return fileName
        }
        let tail = String(fileName[fileName.index(after: dot)...]).lowercased()
        guard markerImageExtensions.contains(tail) || tail == markerObjectExtension else {
            return fileName
        }
        return String(fileName[fileName.startIndex..<dot])
    }
}

/// One region the attention model picked out: the bounding box of something that
/// draws the eye, as an upright normalized rectangle (`0…1`, lower-left origin,
/// y up, already turned for how the phone was held), with the model's confidence.
///
/// On a LiDAR phone `hasWorldCenter` turns on and `worldCenter` carries the middle
/// of the region in meters, ARKit world space (y up, the origin where the session
/// started), lifted through the depth map and the camera pose, so the thing being
/// looked at keeps a place in the room.
public struct PhoneSalientRegionSample: Sendable, Equatable {
    /// The region's lower-left corner, upright normalized (`0…1`).
    public var x: Float
    public var y: Float
    /// The region's size, upright normalized (`0…1`).
    public var width: Float
    public var height: Float
    /// The model's confidence in the region, `0…1`.
    public var confidence: Float
    public var hasWorldCenter: Bool
    /// The region's center in ARKit world space (meters), or zero when not lifted.
    public var worldCenter: SIMD3<Float>

    public init(x: Float, y: Float, width: Float, height: Float,
                confidence: Float = 1, hasWorldCenter: Bool = false,
                worldCenter: SIMD3<Float> = .zero) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.confidence = confidence
        self.hasWorldCenter = hasWorldCenter
        self.worldCenter = worldCenter
    }
}

/// One reading of where the picture draws the eye: a coarse heat map of visual
/// attention (`heatWidth × heatHeight`, row-major from the top-left of the
/// upright picture, 0 = passed over … 255 = what the eye goes to first), the
/// regions the heat peaks in, and the matching JPEG color frame (decoded on the
/// Mac side so this file stays free of ImageIO).
///
/// The heat map and the regions are already upright for how the phone was held;
/// `orientation` is the number of 90-degree **clockwise** turns the Mac applies
/// to the color frame alone to stand it beside them (0…3).
public struct PhoneSaliencySample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var heatWidth: Int
    public var heatHeight: Int
    public var orientation: UInt8
    public var heat: [UInt8]
    public var colorJPEG: Data
    public var regions: [PhoneSalientRegionSample]

    public init(isTracked: Bool, timestamp: Double, heatWidth: Int, heatHeight: Int,
                orientation: UInt8 = 0, heat: [UInt8], colorJPEG: Data = Data(),
                regions: [PhoneSalientRegionSample] = []) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.heatWidth = heatWidth
        self.heatHeight = heatHeight
        self.orientation = orientation
        self.heat = heat
        self.colorJPEG = colorJPEG
        self.regions = regions
    }
}

public extension PhoneWire {
    /// Map an upright normalized point (lower-left origin, y up: the convention
    /// every 2D hand joint is carried in) back onto the camera-native buffer's
    /// normalized grid (top-left origin, y down: the space the depth map lives in).
    ///
    /// `quarterTurnsCW` is the number of 90-degree clockwise turns that stand the
    /// camera-native buffer upright for how the phone is held, the same count the
    /// segmentation stream carries (portrait is 1). The phone uses this to read a
    /// joint's depth pixel after the pose model ran on the upright image; a Mac
    /// test can pin the mapping because it is pure arithmetic.
    static func bufferPoint(fromUpright p: SIMD2<Float>, quarterTurnsCW: UInt8) -> SIMD2<Float> {
        switch quarterTurnsCW % 4 {
        case 1:  return SIMD2<Float>(1 - p.y, 1 - p.x)
        case 2:  return SIMD2<Float>(1 - p.x, p.y)
        case 3:  return SIMD2<Float>(p.y, p.x)
        default: return SIMD2<Float>(p.x, 1 - p.y)
        }
    }
}

/// One label the phone's sound classifier reports, and how sure it is of it.
/// The label is the classifier's own spelling: the built-in vocabulary writes
/// lower case with underscores (`"dog_bark"`, `"finger_snapping"`).
public struct PhoneSoundClassification: Sendable, Equatable {
    public var label: String
    public var confidence: Float

    public init(label: String, confidence: Float) {
        self.label = label
        self.confidence = confidence
    }
}

/// What the phone heard in one window of microphone audio: every label its
/// classifier knows, strongest first, each with its confidence.
///
/// `timestamp` is where the window starts, in seconds of audio since the phone
/// began listening (the sample clock, so the same audio gives the same times),
/// and `duration` is how much audio the judgment was made from. The Mac derives
/// the level, the strongest label, and the threshold crossings from these on
/// its own side.
public struct PhoneSoundSample: Sendable, Equatable {
    public var timestamp: Double
    public var duration: Double
    public var classifications: [PhoneSoundClassification]

    public init(timestamp: Double, duration: Double,
                classifications: [PhoneSoundClassification]) {
        self.timestamp = timestamp
        self.duration = duration
        self.classifications = classifications
    }
}

/// How the phone's picture moved between two consecutive camera frames: a
/// dense field of motion vectors (`flowWidth × flowHeight`, row-major from the
/// top-left of the camera-native buffer), each the motion of the picture at
/// that cell in **flow-map pixels**, x to the right and y down the buffer, so a
/// picture sliding right along the sensor reads as +x. `interval` is the time
/// between the two frames the motion was measured across, and `confidence` is
/// the model's trust in the field as a whole.
///
/// The map is bounded on the phone (the wire's cost is the grid's size, and a
/// sketch samples it every few canvas points anyway), and the matching color
/// frame is sent beside it as a JPEG (decoded on the Mac side so this file stays
/// free of ImageIO). Both are camera-native; `orientation` is the number of
/// 90-degree **clockwise** turns the Mac applies to stand them upright for how
/// the phone was held (0…3), turning the grid and every vector in it alike.
public struct PhoneFlowSample: Sendable, Equatable {
    public var isTracked: Bool
    public var timestamp: Double
    public var interval: Double
    public var flowWidth: Int
    public var flowHeight: Int
    public var orientation: UInt8
    public var confidence: Float
    public var flow: [SIMD2<Float>]
    public var colorJPEG: Data

    public init(isTracked: Bool, timestamp: Double, interval: Double,
                flowWidth: Int, flowHeight: Int, orientation: UInt8 = 0,
                confidence: Float = 1, flow: [SIMD2<Float>], colorJPEG: Data = Data()) {
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.interval = interval
        self.flowWidth = flowWidth
        self.flowHeight = flowHeight
        self.orientation = orientation
        self.confidence = confidence
        self.flow = flow
        self.colorJPEG = colorJPEG
    }
}

/// One finger on the phone's screen.
///
/// `id` belongs to this finger from the moment it lands until it leaves, and it
/// is never handed to another one, so the Mac reads a finger it has not seen
/// before as a landing and needs no separate press flag on the wire.
///
/// `position` is where it sits: -1 to 1 across, -1 to 1 up, the middle at zero,
/// the same reading the wand's thumb carries. `radius` is how wide the contact
/// is as a fraction of the screen's width, which every iPhone reports and which
/// is what tells a fingertip from a flat finger. `force` is how hard it presses,
/// 0 to 1, and `hasForce` is false on a screen that cannot tell (most iPhones
/// since the 3D Touch years), so a sketch reads nothing rather than zero.
/// `age` is how long the finger had been down when this reading was sent.
public struct PhoneTouchPoint: Sendable, Equatable {
    public var id: UInt32
    public var position: SIMD2<Float>
    public var hasForce: Bool
    public var force: Float
    public var radius: Float
    public var age: Float

    public init(id: UInt32, position: SIMD2<Float>, hasForce: Bool = false,
                force: Float = 0, radius: Float = 0, age: Float = 0) {
        self.id = id
        self.position = position
        self.hasForce = hasForce
        self.force = force
        self.radius = radius
        self.age = age
    }
}

/// Every finger on the screen at one instant, and when that was on the phone's
/// clock (seconds since it booted, the same clock the camera frames carry).
///
/// The phone sends one of these each time the set changes, which is as often as
/// the screen scans while a finger moves, so an empty list is a real message:
/// it is the last finger leaving.
public struct PhoneTouchSample: Sendable, Equatable {
    public var timestamp: Double
    public var touches: [PhoneTouchPoint]

    public init(timestamp: Double, touches: [PhoneTouchPoint]) {
        self.timestamp = timestamp
        self.touches = touches
    }
}

/// What the phone's barometer reads: `pressure` in kilopascals, and `altitude`
/// in meters above wherever the phone was when it started measuring.
///
/// The altitude is relative on purpose. A barometer knows how the pressure has
/// changed far better than it knows how high it is, so the number starts at zero
/// and answers "how much higher than that" to about a tenth of a meter. It falls
/// below zero going down. `timestamp` is seconds since the phone booted.
public struct PhoneAirSample: Sendable, Equatable {
    public var timestamp: Double
    public var pressure: Float
    public var altitude: Float

    public init(timestamp: Double, pressure: Float, altitude: Float) {
        self.timestamp = timestamp
        self.pressure = pressure
        self.altitude = altitude
    }
}

/// Which sensor the capture app is running. One camera session runs at a time, so
/// the modes are mutually exclusive and the app is in exactly one of them.
///
/// Lives here, in the file both ends share, because the mode now travels both
/// ways: the phone reports which one it is in (`PhoneStateSample`), and a sketch
/// on the Mac can ask for one (`PhoneRequest.mode`). The raw value is the wire
/// byte, so a case keeps its number for ever; `title` is what the phone's own
/// screen shows, kept beside the case rather than spelled again in the app.
public enum PhoneCaptureMode: UInt8, CaseIterable, Sendable, Identifiable {
    /// The rear camera through ARKit, following a person's skeleton.
    case body = 1
    /// The front TrueDepth camera through ARKit: the deforming face mesh and the
    /// 52 expression blendshapes.
    case face = 2
    /// The rear LiDAR: a world-facing RGBD frame, which unprojects into a cloud.
    case world = 3
    /// The rear camera: a person matte for a silhouette or a cutout.
    case segment = 4
    /// The front camera: the same matte, mirrored like the preview, with no ARKit.
    case selfie = 5
    /// The rear LiDAR: the room rebuilt as a labeled surface, block by block, with
    /// the flat planes found beside it.
    case room = 6
    /// The rear camera: the 21-joint hand skeletons in view.
    case hands = 7
    /// The rear camera: the lines of text it can read.
    case text = 8
    /// The rear camera: the pictures and objects it knows, each where it stands.
    case markers = 9
    /// The phone as a pointer rather than an observer.
    case wand = 10
    /// The rear camera: where the picture draws the eye.
    case attention = 11
    /// The rear camera: how the picture is moving, frame to frame.
    case flow = 12
    /// No camera at all: the screen is the sensor.
    case touch = 13
    /// No camera either: the screen shows the sketch a Mac is running, and every
    /// finger on it goes back as that sketch's input.
    case sketch = 14

    public var id: UInt8 { rawValue }

    /// The name the phone's screen shows, and the one a sketch reads back.
    public var title: String {
        switch self {
        case .body: return "Body"
        case .face: return "Face"
        case .world: return "World"
        case .segment: return "Segment"
        case .selfie: return "Selfie"
        case .room: return "Room"
        case .hands: return "Hands"
        case .text: return "Text"
        case .markers: return "Markers"
        case .wand: return "Wand"
        case .attention: return "Attention"
        case .flow: return "Flow"
        case .touch: return "Touch"
        case .sketch: return "Sketch"
        }
    }

    /// Whether the camera's picture in this mode is a mirror image: the two
    /// modes that look through the front camera. Selfie mirrors its picture on
    /// purpose, the way a preview does. A face session arrives from the phone
    /// mirrored whole, the picture and everything measured in it together.
    public var isMirrored: Bool { self == .face || self == .selfie }
}

/// What the phone is doing, and what it made of what the sketch asked for.
///
/// This is the only message that answers the traffic running the other way. A
/// sketch asks for a mode and declares the pictures to look for; the phone says
/// which mode it is in, whether the device can do it at all, how many references
/// it is holding, and the sentences its own screen is showing. Without it the
/// second direction fails in silence: a poster that ARKit finds too plain to
/// recognize would simply never arrive, with nothing on the Mac to say why.
///
/// `notes` is what the phone could not use and what it assumed, one plain
/// sentence each, exactly as its screen reads them.
public struct PhoneStateSample: Sendable, Equatable {
    public var timestamp: Double
    /// The mode the phone is running right now.
    public var mode: PhoneCaptureMode
    /// Whether the device can do that mode. False means the phone switched but the
    /// hardware is not there (no LiDAR for the room, no TrueDepth for the face).
    public var isSupported: Bool
    /// How many reference pictures and objects the phone is looking for.
    public var referenceCount: Int
    /// Whether those references came from a sketch over the wire, rather than from
    /// the files somebody dropped into the app's own folder.
    public var referencesAreDeclared: Bool
    /// The sentence the phone's own screen is showing.
    public var status: String
    /// What the phone could not use and what it assumed, in plain sentences.
    public var notes: [String]
    /// Whether the phone's screen is given over to the sketch's own pictures.
    /// Always true in Sketch mode. In a camera mode it is true while a sketch
    /// is sending its frames and the person holding the phone has not put them
    /// away, which is the phone as a viewfinder; the Mac sends pictures only
    /// while this holds, so the person keeps the last word.
    public var showsSketch: Bool

    public init(timestamp: Double, mode: PhoneCaptureMode, isSupported: Bool = true,
                referenceCount: Int = 0, referencesAreDeclared: Bool = false,
                status: String = "", notes: [String] = [], showsSketch: Bool? = nil) {
        self.timestamp = timestamp
        self.mode = mode
        self.isSupported = isSupported
        self.referenceCount = referenceCount
        self.referencesAreDeclared = referencesAreDeclared
        self.status = status
        self.notes = notes
        self.showsSketch = showsSketch ?? (mode == .sketch)
    }
}

/// A decoded message of any kind, which the unit tests round-trip.
public enum PhoneMessage: Sendable, Equatable {
    case motion(PhoneMotionSample)
    /// Every body ARKit currently tracks, bundled into one frame (the tracker
    /// follows one today). The list is the complete current set, empty when no
    /// body is in view, so the reader swaps it in wholesale and a person leaving
    /// clears themselves.
    case pose([PhonePoseSample])
    /// Every face ARKit currently tracks, bundled into one frame (TrueDepth tracks
    /// up to 3). The list is the complete current set — empty when no face is in
    /// view — so the reader swaps it in wholesale and a face leaving clears itself.
    case face([PhoneFaceSample])
    case depth(PhoneDepthSample)
    case segmentation(PhoneSegmentationSample)
    /// One block of the reconstructed room surface, keyed by its own id. Blocks
    /// arrive one at a time and keep arriving as the scan improves.
    case sceneMesh(PhoneSceneMeshSample)
    /// One flat surface, keyed by its own id, arriving and growing the same way a
    /// mesh block does.
    case plane(PhonePlaneSample)
    /// How bright and how warm the room is, a few times a second.
    case light(PhoneLightSample)
    /// Every hand the phone currently sees, bundled into one frame (up to 4). The
    /// list is the complete current set, empty when no hand is in view, so the
    /// reader swaps it in wholesale and a hand leaving clears itself.
    case hands([PhoneHandSample])
    /// Every line of text the phone can currently read, bundled into one frame.
    /// The list is the complete current set, empty when no text is in view, so
    /// the reader swaps it in wholesale and a sign leaving clears itself.
    case texts([PhoneTextSample])
    /// Every picture and object the phone currently finds, bundled into one frame.
    /// The list is the complete current set, empty when it knows nothing it can
    /// see, so the reader swaps it in wholesale and a picture leaving clears itself.
    case markers([PhoneMarkerSample])
    /// Where the phone is pointing and what the thumb is doing, one reading per
    /// frame. Unlike every other kind, this one carries the person rather than
    /// the room.
    case wand(PhoneWandSample)
    /// Where the rear camera's picture draws the eye: the heat map, the regions
    /// it peaks in, and the matching color frame, one reading per analyzed frame.
    case saliency(PhoneSaliencySample)
    /// What the microphone is hearing, named: every label with its confidence,
    /// one reading per window of audio. Unlike the camera streams it needs no
    /// mode, so it arrives beside whichever one is running.
    case sound(PhoneSoundSample)
    /// How the rear camera's picture is moving: the motion field between two
    /// consecutive frames and the matching color frame, one reading per pair
    /// the phone measured.
    case flow(PhoneFlowSample)
    /// Every finger on the screen at one instant, one message per change.
    /// Like the wand, this one carries the person rather than the room, and
    /// unlike every other kind it runs no camera.
    case touch(PhoneTouchSample)
    /// What the barometer reads: the pressure, and how far the phone has risen
    /// since it started measuring. It needs no camera, so it arrives beside
    /// whichever mode is running.
    case air(PhoneAirSample)
    /// What the phone is doing, and what it made of what the sketch asked for.
    /// The one message that answers the traffic running the other way, sent
    /// whenever any of it changes rather than per frame.
    case state(PhoneStateSample)
    /// Where the camera stood and what its lens was for one frame, in every mode
    /// that runs an ARKit session.
    case camera(PhoneCameraSample)
    /// One frame of the camera's picture with its own camera record, on the
    /// camera connection.
    case cameraPicture(PhoneCameraPicture)

    public var kind: PhoneMessageKind {
        switch self {
        case .motion: return .deviceMotion
        case .pose: return .bodyPose
        case .face: return .face
        case .depth: return .depth
        case .segmentation: return .segmentation
        case .sceneMesh: return .sceneMesh
        case .plane: return .plane
        case .light: return .light
        case .hands: return .handPose
        case .texts: return .recognizedText
        case .markers: return .marker
        case .wand: return .wand
        case .saliency: return .saliency
        case .sound: return .sound
        case .flow: return .flow
        case .touch: return .touch
        case .air: return .air
        case .state: return .state
        case .camera: return .camera
        case .cameraPicture: return .cameraPicture
        }
    }
}

/// The parsed frame header — the kind and the payload length that follows it.
public struct PhoneHeader: Sendable, Equatable {
    public var kind: PhoneMessageKind
    public var payloadLength: Int

    public init(kind: PhoneMessageKind, payloadLength: Int) {
        self.kind = kind
        self.payloadLength = payloadLength
    }

    /// Parse a 12-byte header. Returns `nil` if the buffer is short, the magic or
    /// version mismatch (a desynchronized stream), the kind is unknown, or the
    /// payload length is implausible — any of which means drop and resync.
    public static func parse(_ data: Data) -> PhoneHeader? {
        guard data.count >= PhoneWire.headerByteCount else { return nil }
        let s = data.startIndex
        func u32(_ off: Int) -> UInt32 {
            UInt32(data[s + off]) | (UInt32(data[s + off + 1]) << 8)
                | (UInt32(data[s + off + 2]) << 16) | (UInt32(data[s + off + 3]) << 24)
        }
        guard u32(0) == PhoneWire.magic else { return nil }
        guard data[s + 4] == PhoneWire.version else { return nil }
        guard let kind = PhoneMessageKind(rawValue: data[s + 5]) else { return nil }
        let length = Int(u32(8))
        guard length >= 0, length <= PhoneWire.maxPayloadBytes else { return nil }
        return PhoneHeader(kind: kind, payloadLength: length)
    }
}

// MARK: - Encoding

public extension PhoneWire {

    /// Encode a full frame (header + payload) ready to write to the socket.
    static func encode(_ message: PhoneMessage) -> Data {
        let payload: Data
        switch message {
        case .motion(let m): payload = encodeMotionPayload(m)
        case .pose(let p): payload = encodePosePayload(p)
        case .face(let faces): payload = encodeFacePayload(faces)
        case .depth(let d): payload = encodeDepthPayload(d)
        case .segmentation(let seg): payload = encodeSegmentationPayload(seg)
        case .sceneMesh(let chunk): payload = encodeSceneMeshPayload(chunk)
        case .plane(let plane): payload = encodePlanePayload(plane)
        case .light(let light): payload = encodeLightPayload(light)
        case .hands(let hands): payload = encodeHandsPayload(hands)
        case .texts(let texts): payload = encodeTextsPayload(texts)
        case .markers(let markers): payload = encodeMarkersPayload(markers)
        case .wand(let w): payload = encodeWandPayload(w)
        case .saliency(let s): payload = encodeSaliencyPayload(s)
        case .sound(let s): payload = encodeSoundPayload(s)
        case .flow(let f): payload = encodeFlowPayload(f)
        case .touch(let t): payload = encodeTouchPayload(t)
        case .air(let a): payload = encodeAirPayload(a)
        case .state(let s): payload = encodeStatePayload(s)
        case .camera(let c): payload = encodeCameraPayload(c)
        case .cameraPicture(let c): payload = encodeCameraPicturePayload(c)
        }
        var out = Data()
        appendU32(&out, magic)
        out.append(version)
        out.append(message.kind.rawValue)
        out.append(0); out.append(0)             // reserved
        appendU32(&out, UInt32(payload.count))
        out.append(payload)
        return out
    }

    private static func encodeMotionPayload(_ m: PhoneMotionSample) -> Data {
        var p = Data()
        for v in [m.attitude.x, m.attitude.y, m.attitude.z, m.attitude.w] { appendF32(&p, v) }
        for v in [m.gravity.x, m.gravity.y, m.gravity.z] { appendF32(&p, v) }
        for v in [m.rotationRate.x, m.rotationRate.y, m.rotationRate.z] { appendF32(&p, v) }
        for v in [m.userAcceleration.x, m.userAcceleration.y, m.userAcceleration.z] { appendF32(&p, v) }
        appendF64(&p, m.timestamp)
        return p
    }

    private static func encodePosePayload(_ bodies: [PhonePoseSample]) -> Data {
        var p = Data()
        // A body count, then that many self-contained body records (the count is
        // capped at 255 defensively; ARKit follows one body today).
        p.append(UInt8(min(bodies.count, 255)))
        for body in bodies.prefix(255) { appendPoseRecord(&p, body) }
        return p
    }

    /// One body record: tracked, timestamp, the world anchor, the scale factor,
    /// and the joints. Self-contained so the list decoder reads records back to back.
    private static func appendPoseRecord(_ p: inout Data, _ pose: PhonePoseSample) {
        p.append(pose.isTracked ? 1 : 0)
        appendF64(&p, pose.timestamp)
        appendMatrix(&p, pose.anchor)
        appendF32(&p, pose.scaleFactor)
        appendU16(&p, UInt16(pose.joints.count))
        // Sorted by joint id so the encoding is deterministic (round-trip stable).
        for joint in pose.joints.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let j = pose.joints[joint]!
            p.append(joint.rawValue)
            appendF32(&p, j.position.x); appendF32(&p, j.position.y); appendF32(&p, j.position.z)
            for v in [j.orientation.x, j.orientation.y, j.orientation.z, j.orientation.w] {
                appendF32(&p, v)
            }
            p.append(j.isTracked ? 1 : 0)
        }
    }

    private static func encodeFacePayload(_ faces: [PhoneFaceSample]) -> Data {
        var p = Data()
        // A face count, then that many self-contained face records (ARKit tracks up
        // to 3; the count is capped at 255 defensively).
        p.append(UInt8(min(faces.count, 255)))
        for face in faces.prefix(255) { appendFaceRecord(&p, face) }
        return p
    }

    /// One face record — tracked, timestamp, head pose, the positional blendshapes,
    /// and the face-local mesh. Self-contained so the list decoder reads records back
    /// to back.
    private static func appendFaceRecord(_ p: inout Data, _ face: PhoneFaceSample) {
        p.append(face.isTracked ? 1 : 0)
        appendF64(&p, face.timestamp)
        for v in [face.headOrientation.x, face.headOrientation.y,
                  face.headOrientation.z, face.headOrientation.w] { appendF32(&p, v) }
        for v in [face.headPosition.x, face.headPosition.y, face.headPosition.z] { appendF32(&p, v) }
        // Blendshapes: a count, then that many floats (positional, PhoneBlendShape order).
        p.append(UInt8(min(face.blendShapes.count, 255)))
        for v in face.blendShapes.prefix(255) { appendF32(&p, v) }
        // Mesh: a vertex count, then xyz per vertex (face-local space).
        appendU16(&p, UInt16(min(face.meshVertices.count, Int(UInt16.max))))
        for v in face.meshVertices.prefix(Int(UInt16.max)) {
            appendF32(&p, v.x); appendF32(&p, v.y); appendF32(&p, v.z)
        }
        // Topology: an index count, then three vertex indices per triangle. Constant
        // per device, but small (~7k indices), so it's sent each frame for simplicity.
        appendU32(&p, UInt32(face.triangleIndices.count))
        for i in face.triangleIndices { appendU16(&p, i) }
        // Texture coordinates: a count, then uv per vertex (empty when not carried).
        appendU16(&p, UInt16(min(face.textureCoordinates.count, Int(UInt16.max))))
        for uv in face.textureCoordinates.prefix(Int(UInt16.max)) {
            appendF32(&p, uv.x); appendF32(&p, uv.y)
        }
        // Eyes + gaze, all face-local: each eye a quaternion + position, then the
        // point the two eyes converge on.
        for eye in [(face.leftEyeOrientation, face.leftEyePosition),
                    (face.rightEyeOrientation, face.rightEyePosition)] {
            for v in [eye.0.x, eye.0.y, eye.0.z, eye.0.w] { appendF32(&p, v) }
            for v in [eye.1.x, eye.1.y, eye.1.z] { appendF32(&p, v) }
        }
        for v in [face.lookAtPoint.x, face.lookAtPoint.y, face.lookAtPoint.z] { appendF32(&p, v) }
    }

    private static func encodeDepthPayload(_ d: PhoneDepthSample) -> Data {
        var p = Data()
        p.append(d.isTracked ? 1 : 0)
        appendF64(&p, d.timestamp)
        appendU32(&p, UInt32(max(0, d.depthWidth)))
        appendU32(&p, UInt32(max(0, d.depthHeight)))
        for v in [d.fx, d.fy, d.cx, d.cy] { appendF32(&p, v) }
        appendMatrix(&p, d.cameraTransform)
        // Color: a JPEG byte count, then the JPEG bytes (decoded on the Mac side).
        appendU32(&p, UInt32(d.colorJPEG.count))
        p.append(d.colorJPEG)
        // Depth: a sample count, then raw little-endian float32 meters.
        appendU32(&p, UInt32(d.depth.count))
        for v in d.depth { appendF32(&p, v) }
        // Confidence: a present flag, then (if present) a count + the raw bytes.
        if let conf = d.confidence {
            p.append(1)
            appendU32(&p, UInt32(conf.count))
            p.append(contentsOf: conf)
        } else {
            p.append(0)
        }
        return p
    }

    private static func encodeSegmentationPayload(_ s: PhoneSegmentationSample) -> Data {
        var p = Data()
        p.append(s.isTracked ? 1 : 0)
        appendF64(&p, s.timestamp)
        appendU32(&p, UInt32(max(0, s.matteWidth)))
        appendU32(&p, UInt32(max(0, s.matteHeight)))
        p.append(s.orientation)
        // Color: a JPEG byte count, then the JPEG bytes (decoded on the Mac side).
        appendU32(&p, UInt32(s.colorJPEG.count))
        p.append(s.colorJPEG)
        // Matte: a sample count, then the raw grayscale bytes (one per pixel).
        appendU32(&p, UInt32(s.matte.count))
        p.append(contentsOf: s.matte)
        return p
    }

    private static func encodeSceneMeshPayload(_ c: PhoneSceneMeshSample) -> Data {
        var p = Data()
        p.append(c.isTracked ? 1 : 0)
        appendF64(&p, c.timestamp)
        appendUUID(&p, c.id)
        appendU32(&p, c.scan)
        p.append(c.isRemoved ? 1 : 0)
        appendMatrix(&p, c.transform)
        // A retirement notice carries no geometry, so the counts stop here.
        guard !c.isRemoved else { return p }
        // Vertices and normals: a count each, then xyz per entry (anchor-local).
        appendU32(&p, UInt32(c.vertices.count))
        for v in c.vertices { appendF32(&p, v.x); appendF32(&p, v.y); appendF32(&p, v.z) }
        appendU32(&p, UInt32(c.normals.count))
        for n in c.normals { appendF32(&p, n.x); appendF32(&p, n.y); appendF32(&p, n.z) }
        // Topology: an index count, then a vertex index each (three per triangle).
        appendU32(&p, UInt32(c.triangleIndices.count))
        for i in c.triangleIndices { appendU32(&p, i) }
        // Classification: a count, then one PhoneSurface raw value per triangle.
        appendU32(&p, UInt32(c.surfaces.count))
        p.append(contentsOf: c.surfaces.map(\.rawValue))
        return p
    }

    private static func encodePlanePayload(_ p0: PhonePlaneSample) -> Data {
        var p = Data()
        p.append(p0.isTracked ? 1 : 0)
        appendF64(&p, p0.timestamp)
        appendUUID(&p, p0.id)
        appendU32(&p, p0.scan)
        p.append(p0.isRemoved ? 1 : 0)
        appendMatrix(&p, p0.transform)
        // A retirement notice carries no shape, so the rest stops here.
        guard !p0.isRemoved else { return p }
        for v in [p0.center.x, p0.center.y, p0.center.z] { appendF32(&p, v) }
        for v in [p0.width, p0.height, p0.rotationOnYAxis] { appendF32(&p, v) }
        p.append(p0.alignment.rawValue)
        p.append(p0.surface.rawValue)
        // The outline: a point count, then xyz per point (anchor-local).
        appendU32(&p, UInt32(p0.boundary.count))
        for v in p0.boundary { appendF32(&p, v.x); appendF32(&p, v.y); appendF32(&p, v.z) }
        return p
    }

    private static func encodeLightPayload(_ l: PhoneLightSample) -> Data {
        var p = Data()
        appendF64(&p, l.timestamp)
        appendF32(&p, l.ambientIntensity)
        appendF32(&p, l.colorTemperature)
        p.append(l.hasDirection ? 1 : 0)
        // Only a face session knows a direction, so the rest is there or it is not.
        guard l.hasDirection else { return p }
        for v in [l.direction.x, l.direction.y, l.direction.z] { appendF32(&p, v) }
        appendF32(&p, l.directionalIntensity)
        p.append(UInt8(min(l.sphericalHarmonics.count, 255)))
        for v in l.sphericalHarmonics.prefix(255) { appendF32(&p, v) }
        return p
    }

    private static func encodeHandsPayload(_ hands: [PhoneHandSample]) -> Data {
        var p = Data()
        // A hand count, then that many self-contained hand records (the phone
        // looks for up to 4; the count is capped at 255 defensively).
        p.append(UInt8(min(hands.count, 255)))
        for hand in hands.prefix(255) { appendHandRecord(&p, hand) }
        return p
    }

    /// One hand record: tracked, timestamp, chirality, the model's confidence, and
    /// the joints. Self-contained so the list decoder reads records back to back.
    private static func appendHandRecord(_ p: inout Data, _ hand: PhoneHandSample) {
        p.append(hand.isTracked ? 1 : 0)
        appendF64(&p, hand.timestamp)
        p.append(hand.chirality.rawValue)
        appendF32(&p, hand.confidence)
        p.append(UInt8(min(hand.joints.count, 255)))
        // Sorted by joint id so the encoding is deterministic (round-trip stable).
        for joint in hand.joints.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let j = hand.joints[joint]!
            p.append(joint.rawValue)
            appendF32(&p, j.point.x); appendF32(&p, j.point.y)
            appendF32(&p, j.confidence)
            // The world position is there or it is not (a non-LiDAR phone, or a
            // joint whose depth pixel was a hole).
            if j.hasWorldPosition {
                p.append(1)
                appendF32(&p, j.worldPosition.x)
                appendF32(&p, j.worldPosition.y)
                appendF32(&p, j.worldPosition.z)
            } else {
                p.append(0)
            }
        }
    }

    private static func encodeTextsPayload(_ texts: [PhoneTextSample]) -> Data {
        var p = Data()
        // A line count, then that many self-contained line records (the count is
        // capped at 255 defensively; a frame rarely reads more than a few dozen).
        p.append(UInt8(min(texts.count, 255)))
        for line in texts.prefix(255) { appendTextRecord(&p, line) }
        return p
    }

    /// One text-line record: tracked, timestamp, the UTF-8 string, the reader's
    /// confidence, the four image corners, and (when lifted) the four world
    /// corners. Self-contained so the list decoder reads records back to back.
    private static func appendTextRecord(_ p: inout Data, _ line: PhoneTextSample) {
        p.append(line.isTracked ? 1 : 0)
        appendF64(&p, line.timestamp)
        // The string as UTF-8: a byte count, then the bytes (capped defensively;
        // a recognized line is far under the cap).
        let utf8 = Data(line.text.utf8.prefix(Int(UInt16.max)))
        appendU16(&p, UInt16(utf8.count))
        p.append(utf8)
        appendF32(&p, line.confidence)
        // Exactly four corners, perimeter order; short input pads at the origin
        // so the record's shape never varies.
        for i in 0..<4 {
            let c = i < line.corners.count ? line.corners[i] : .zero
            appendF32(&p, c.x); appendF32(&p, c.y)
        }
        // The world corners are there or they are not (a non-LiDAR phone, or a
        // corner over a hole in the depth map): all four or none.
        if line.hasWorldCorners, line.worldCorners.count == 4 {
            p.append(1)
            for c in line.worldCorners {
                appendF32(&p, c.x); appendF32(&p, c.y); appendF32(&p, c.z)
            }
        } else {
            p.append(0)
        }
    }

    private static func encodeMarkersPayload(_ markers: [PhoneMarkerSample]) -> Data {
        var p = Data()
        // A marker count, then that many self-contained records (capped at 255
        // defensively; a library of that size is far past what ARKit follows).
        p.append(UInt8(min(markers.count, 255)))
        for marker in markers.prefix(255) { appendMarkerRecord(&p, marker) }
        return p
    }

    /// One marker record: tracked, timestamp, the anchor id, the kind, the UTF-8
    /// name, the placement, the real size, the box center, and the estimated scale.
    /// Self-contained so the list decoder reads records back to back.
    private static func appendMarkerRecord(_ p: inout Data, _ m: PhoneMarkerSample) {
        p.append(m.isTracked ? 1 : 0)
        appendF64(&p, m.timestamp)
        appendUUID(&p, m.id)
        p.append(m.kind.rawValue)
        let utf8 = Data(m.name.utf8.prefix(Int(UInt16.max)))
        appendU16(&p, UInt16(utf8.count))
        p.append(utf8)
        appendMatrix(&p, m.transform)
        appendF32(&p, m.size.x); appendF32(&p, m.size.y); appendF32(&p, m.size.z)
        appendF32(&p, m.center.x); appendF32(&p, m.center.y); appendF32(&p, m.center.z)
        appendF32(&p, m.scaleFactor)
    }

    /// One wand reading: tracked, timestamp, the camera pose, the hold's quarter
    /// turns, the button, the running press count, and the thumb point.
    private static func encodeWandPayload(_ w: PhoneWandSample) -> Data {
        var p = Data()
        p.append(w.isTracked ? 1 : 0)
        appendF64(&p, w.timestamp)
        appendMatrix(&p, w.transform)
        p.append(w.quarterTurnsCW)
        p.append(w.isPressed ? 1 : 0)
        appendU32(&p, w.pressCount)
        p.append(w.hasTouch ? 1 : 0)
        appendF32(&p, w.touch.x); appendF32(&p, w.touch.y)
        return p
    }

    private static func encodeCameraPayload(_ c: PhoneCameraSample) -> Data {
        var p = Data()
        p.append(c.isTracked ? 1 : 0)
        appendF64(&p, c.timestamp)
        appendU32(&p, c.frameIndex)
        appendU32(&p, UInt32(clamping: max(0, c.imageWidth)))
        appendU32(&p, UInt32(clamping: max(0, c.imageHeight)))
        for v in [c.fx, c.fy, c.cx, c.cy] { appendF32(&p, v) }
        appendMatrix(&p, c.transform)
        p.append(c.quarterTurnsCW)
        return p
    }

    /// The camera record at its fixed length, then the picture's number, the
    /// three color code points, and the picture itself.
    private static func encodeCameraPicturePayload(_ c: PhoneCameraPicture) -> Data {
        var p = encodeCameraPayload(c.camera)
        appendU32(&p, c.sequence)
        p.append(c.colorPrimaries)
        p.append(c.transferFunction)
        p.append(c.yCbCrMatrix)
        appendPicture(&p, c.picture)
        return p
    }

    private static func encodeSaliencyPayload(_ s: PhoneSaliencySample) -> Data {
        var p = Data()
        p.append(s.isTracked ? 1 : 0)
        appendF64(&p, s.timestamp)
        appendU32(&p, UInt32(max(0, s.heatWidth)))
        appendU32(&p, UInt32(max(0, s.heatHeight)))
        p.append(s.orientation)
        // Color: a JPEG byte count, then the JPEG bytes (decoded on the Mac side).
        appendU32(&p, UInt32(s.colorJPEG.count))
        p.append(s.colorJPEG)
        // Heat: a sample count, then the raw grayscale bytes (one per pixel).
        appendU32(&p, UInt32(s.heat.count))
        p.append(contentsOf: s.heat)
        // Regions: a count, then that many self-contained records (capped
        // defensively; the model reports a handful at most).
        p.append(UInt8(min(s.regions.count, 255)))
        for region in s.regions.prefix(255) { appendSalientRegionRecord(&p, region) }
        return p
    }

    /// One salient-region record: the upright normalized box, the confidence, and
    /// (when lifted) the world center. Self-contained so the decoder reads records
    /// back to back.
    private static func appendSalientRegionRecord(_ p: inout Data, _ r: PhoneSalientRegionSample) {
        appendF32(&p, r.x); appendF32(&p, r.y)
        appendF32(&p, r.width); appendF32(&p, r.height)
        appendF32(&p, r.confidence)
        // The world center is there or it is not (a non-LiDAR phone, or a center
        // over a hole in the depth map).
        if r.hasWorldCenter {
            p.append(1)
            appendF32(&p, r.worldCenter.x); appendF32(&p, r.worldCenter.y)
            appendF32(&p, r.worldCenter.z)
        } else {
            p.append(0)
        }
    }

    private static func encodeSoundPayload(_ s: PhoneSoundSample) -> Data {
        var p = Data()
        appendF64(&p, s.timestamp)
        appendF64(&p, s.duration)
        // A label count, then that many records. The built-in classifier reports
        // three hundred-odd labels a window, so the count is two bytes (capped
        // defensively at what two bytes hold); a record is the UTF-8 label behind
        // its own byte count, then the confidence.
        let labels = s.classifications.prefix(Int(UInt16.max))
        appendU16(&p, UInt16(labels.count))
        for entry in labels {
            let utf8 = Data(entry.label.utf8.prefix(255))
            p.append(UInt8(utf8.count))
            p.append(utf8)
            appendF32(&p, entry.confidence)
        }
        return p
    }

    private static func encodeFlowPayload(_ f: PhoneFlowSample) -> Data {
        var p = Data()
        p.append(f.isTracked ? 1 : 0)
        appendF64(&p, f.timestamp)
        appendF64(&p, f.interval)
        appendU32(&p, UInt32(max(0, f.flowWidth)))
        appendU32(&p, UInt32(max(0, f.flowHeight)))
        p.append(f.orientation)
        appendF32(&p, f.confidence)
        // Color: a JPEG byte count, then the JPEG bytes (decoded on the Mac side).
        appendU32(&p, UInt32(f.colorJPEG.count))
        p.append(f.colorJPEG)
        // The field: a vector count, then that many (dx, dy) float pairs, raw.
        appendU32(&p, UInt32(f.flow.count))
        p.reserveCapacity(p.count + f.flow.count * 8)
        for v in f.flow { appendF32(&p, v.x); appendF32(&p, v.y) }
        return p
    }

    /// Every finger at one instant: the clock, a count, then one record each.
    /// The count is a byte because a screen takes eleven fingers at the very
    /// most; 255 is the defensive cap, not the real one.
    private static func encodeTouchPayload(_ t: PhoneTouchSample) -> Data {
        var p = Data()
        appendF64(&p, t.timestamp)
        p.append(UInt8(min(t.touches.count, 255)))
        for touch in t.touches.prefix(255) {
            appendU32(&p, touch.id)
            appendF32(&p, touch.position.x); appendF32(&p, touch.position.y)
            p.append(touch.hasForce ? 1 : 0)
            appendF32(&p, touch.force)
            appendF32(&p, touch.radius)
            appendF32(&p, touch.age)
        }
        return p
    }

    /// One barometer reading: the clock, the pressure, the relative altitude.
    private static func encodeAirPayload(_ a: PhoneAirSample) -> Data {
        var p = Data()
        appendF64(&p, a.timestamp)
        appendF32(&p, a.pressure)
        appendF32(&p, a.altitude)
        return p
    }

    /// What the phone is doing: the clock, the mode, the support flag, the count
    /// of references and where they came from, then the status sentence and the
    /// notes, each as a length-prefixed UTF-8 string.
    private static func encodeStatePayload(_ st: PhoneStateSample) -> Data {
        var p = Data()
        appendF64(&p, st.timestamp)
        p.append(st.mode.rawValue)
        p.append(st.isSupported ? 1 : 0)
        appendU16(&p, UInt16(min(st.referenceCount, Int(UInt16.max))))
        p.append(st.referencesAreDeclared ? 1 : 0)
        appendString(&p, st.status)
        // A note count, then that many strings (capped defensively; the screen
        // shows a handful).
        p.append(UInt8(min(st.notes.count, 255)))
        for note in st.notes.prefix(255) { appendString(&p, note) }
        // Added after the notes, so a state written before it existed still
        // reads (a recording keeps its state messages).
        p.append(st.showsSketch ? 1 : 0)
        return p
    }

    /// The size the payload for `chunk` will take, so the phone can skip a block
    /// too big for one frame before it pays to encode it.
    static func sceneMeshPayloadSize(vertexCount: Int, indexCount: Int,
                                     surfaceCount: Int) -> Int {
        // tracked(1) + timestamp(8) + id(16) + scan(4) + removed(1) + transform(64),
        // then the four counts, then the positions and normals at 12 bytes each.
        94 + 16 + vertexCount * 24 + indexCount * 4 + surfaceCount
    }
}

// MARK: - Decoding

public extension PhoneWire {

    /// Decode a payload of the given kind into a message. Returns `nil` on a short
    /// or malformed payload (the reader treats that as a skipped frame, not a desync).
    /// Whether a grid of `width` by `height` fits in `count` samples, the
    /// product taken carefully: two counts off the wire multiply past what an
    /// `Int` holds, and every reader of a grid multiplies them, so a grid that
    /// does not fit its samples is a message to drop here, once.
    private static func gridFits(width: Int, height: Int, in count: Int) -> Bool {
        guard width >= 0, height >= 0 else { return false }
        let (cells, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && cells <= count
    }

    static func decode(header: PhoneHeader, payload: Data) -> PhoneMessage? {
        switch header.kind {
        case .deviceMotion: return decodeMotion(payload).map(PhoneMessage.motion)
        case .bodyPose: return decodePose(payload).map(PhoneMessage.pose)
        case .face: return decodeFace(payload).map(PhoneMessage.face)
        case .depth: return decodeDepth(payload).map(PhoneMessage.depth)
        case .segmentation: return decodeSegmentation(payload).map(PhoneMessage.segmentation)
        case .sceneMesh: return decodeSceneMesh(payload).map(PhoneMessage.sceneMesh)
        case .plane: return decodePlane(payload).map(PhoneMessage.plane)
        case .light: return decodeLight(payload).map(PhoneMessage.light)
        case .handPose: return decodeHands(payload).map(PhoneMessage.hands)
        case .recognizedText: return decodeTexts(payload).map(PhoneMessage.texts)
        case .marker: return decodeMarkers(payload).map(PhoneMessage.markers)
        case .wand: return decodeWand(payload).map(PhoneMessage.wand)
        case .saliency: return decodeSaliency(payload).map(PhoneMessage.saliency)
        case .sound: return decodeSound(payload).map(PhoneMessage.sound)
        case .flow: return decodeFlow(payload).map(PhoneMessage.flow)
        case .touch: return decodeTouch(payload).map(PhoneMessage.touch)
        case .air: return decodeAir(payload).map(PhoneMessage.air)
        case .state: return decodeState(payload).map(PhoneMessage.state)
        case .camera: return decodeCamera(payload).map(PhoneMessage.camera)
        case .cameraPicture: return decodeCameraPicture(payload).map(PhoneMessage.cameraPicture)
        }
    }

    private static func decodeMotion(_ data: Data) -> PhoneMotionSample? {
        // 13 floats + 1 double.
        guard data.count >= 13 * 4 + 8 else { return nil }
        let s = data.startIndex
        var o = 0
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let attitude = SIMD4<Float>(f32(), f32(), f32(), f32())
        let gravity = SIMD3<Float>(f32(), f32(), f32())
        let rotationRate = SIMD3<Float>(f32(), f32(), f32())
        let userAcceleration = SIMD3<Float>(f32(), f32(), f32())
        let timestamp = readF64(data, s + o)
        return PhoneMotionSample(attitude: attitude, gravity: gravity, rotationRate: rotationRate,
                                 userAcceleration: userAcceleration, timestamp: timestamp)
    }

    private static func decodePose(_ data: Data) -> [PhonePoseSample]? {
        // A body count, then that many records. An empty set (count 0) is valid;
        // it means no body is in view this frame.
        guard !data.isEmpty else { return nil }
        let count = Int(data[data.startIndex])
        var o = 1
        var bodies = [PhonePoseSample](); bodies.reserveCapacity(count)
        for _ in 0..<count {
            guard let body = readPoseRecord(data, &o) else { return nil }
            bodies.append(body)
        }
        return bodies
    }

    /// Read one body record starting at offset `o` (advanced past the record on
    /// success), or `nil` if the buffer is short.
    private static func readPoseRecord(_ data: Data, _ o: inout Int) -> PhonePoseSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + anchor(64) + scale(4) + jointCount(2).
        guard data.count >= o + 1 + 8 + 64 + 4 + 2 else { return nil }
        let s = data.startIndex
        let tracked = data[s + o] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let anchor = readMatrix(data, s + o); o += 64
        let scaleFactor = readF32(data, s + o); o += 4
        let count = Int(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2
        // Per joint: id(1) + position(12) + orientation(16) + tracked(1).
        guard data.count >= o + count * 30 else { return nil }
        var joints: [PhoneJoint: PhoneJointSample] = [:]
        joints.reserveCapacity(count)
        for _ in 0..<count {
            let raw = data[s + o]; o += 1
            func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
            let position = SIMD3<Float>(f32(), f32(), f32())
            let orientation = SIMD4<Float>(f32(), f32(), f32(), f32())
            let jointTracked = data[s + o] != 0; o += 1
            if let joint = PhoneJoint(rawValue: raw) {
                joints[joint] = PhoneJointSample(position: position, orientation: orientation,
                                                 isTracked: jointTracked)
            }
        }
        return PhonePoseSample(isTracked: tracked, timestamp: timestamp, anchor: anchor,
                               scaleFactor: scaleFactor, joints: joints)
    }

    private static func decodeFace(_ data: Data) -> [PhoneFaceSample]? {
        // A face count, then that many records. An empty set (count 0) is valid —
        // it means no face is in view this frame.
        guard !data.isEmpty else { return nil }
        let count = Int(data[data.startIndex])
        var o = 1
        var faces = [PhoneFaceSample](); faces.reserveCapacity(count)
        for _ in 0..<count {
            guard let face = readFaceRecord(data, &o) else { return nil }
            faces.append(face)
        }
        return faces
    }

    /// Read one face record starting at offset `o` (advanced past the record on
    /// success), or `nil` if the buffer is short.
    private static func readFaceRecord(_ data: Data, _ o: inout Int) -> PhoneFaceSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + headOrientation(16) + headPosition(12) + bsCount(1).
        guard data.count >= o + 1 + 8 + 16 + 12 + 1 else { return nil }
        let s = data.startIndex
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let tracked = data[s + o] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let headOrientation = SIMD4<Float>(f32(), f32(), f32(), f32())
        let headPosition = SIMD3<Float>(f32(), f32(), f32())

        let bsCount = Int(data[s + o]); o += 1
        guard data.count >= o + bsCount * 4 + 2 else { return nil }
        var blendShapes = [Float](); blendShapes.reserveCapacity(bsCount)
        for _ in 0..<bsCount { blendShapes.append(f32()) }

        let vCount = Int(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2
        guard data.count >= o + vCount * 12 + 4 else { return nil }
        var meshVertices = [SIMD3<Float>](); meshVertices.reserveCapacity(vCount)
        for _ in 0..<vCount { meshVertices.append(SIMD3<Float>(f32(), f32(), f32())) }

        // Topology: an index count, then a UInt16 vertex index each.
        let iCount = Int(readU32(data, s + o)); o += 4
        guard data.count >= o + iCount * 2 else { return nil }
        var triangleIndices = [UInt16](); triangleIndices.reserveCapacity(iCount)
        for _ in 0..<iCount {
            triangleIndices.append(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2
        }

        // Texture coordinates: a count, then uv per vertex.
        guard data.count >= o + 2 else { return nil }
        let uvCount = Int(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2
        // Eyes (2 x quat 16 + pos 12) + lookAtPoint (12) follow the UVs.
        guard data.count >= o + uvCount * 8 + 56 + 12 else { return nil }
        var textureCoordinates = [SIMD2<Float>](); textureCoordinates.reserveCapacity(uvCount)
        for _ in 0..<uvCount { textureCoordinates.append(SIMD2<Float>(f32(), f32())) }

        let leftEyeOrientation = SIMD4<Float>(f32(), f32(), f32(), f32())
        let leftEyePosition = SIMD3<Float>(f32(), f32(), f32())
        let rightEyeOrientation = SIMD4<Float>(f32(), f32(), f32(), f32())
        let rightEyePosition = SIMD3<Float>(f32(), f32(), f32())
        let lookAtPoint = SIMD3<Float>(f32(), f32(), f32())

        return PhoneFaceSample(isTracked: tracked, timestamp: timestamp, headOrientation: headOrientation,
                               headPosition: headPosition, blendShapes: blendShapes,
                               meshVertices: meshVertices, triangleIndices: triangleIndices,
                               textureCoordinates: textureCoordinates,
                               leftEyeOrientation: leftEyeOrientation, leftEyePosition: leftEyePosition,
                               rightEyeOrientation: rightEyeOrientation, rightEyePosition: rightEyePosition,
                               lookAtPoint: lookAtPoint)
    }

    private static func decodeDepth(_ data: Data) -> PhoneDepthSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + dims(8) + intrinsics(16) + transform(64) + jpegLen(4).
        let prefix = 1 + 8 + 8 + 16 + 64 + 4
        guard data.count >= prefix else { return nil }
        let s = data.startIndex
        let tracked = data[s] != 0
        var o = 1
        func u32() -> Int { defer { o += 4 }; return Int(readU32(data, s + o)) }
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let timestamp = readF64(data, s + o); o += 8
        let depthWidth = u32()
        let depthHeight = u32()
        let fx = f32(), fy = f32(), cx = f32(), cy = f32()
        let transform = readMatrix(data, s + o); o += 64

        let jpegLen = u32()
        guard jpegLen >= 0, data.count >= o + jpegLen + 4 else { return nil }
        let colorJPEG = Data(data[(s + o)..<(s + o + jpegLen)]); o += jpegLen

        let depthCount = u32()
        guard depthCount >= 0, data.count >= o + depthCount * 4 + 1 else { return nil }
        var depth = [Float](); depth.reserveCapacity(depthCount)
        for _ in 0..<depthCount { depth.append(f32()) }
        guard gridFits(width: depthWidth, height: depthHeight, in: depth.count) else { return nil }

        let hasConfidence = data[s + o] != 0; o += 1
        var confidence: [UInt8]?
        if hasConfidence {
            guard data.count >= o + 4 else { return nil }
            let confCount = u32()
            guard confCount >= 0, data.count >= o + confCount else { return nil }
            confidence = [UInt8](data[(s + o)..<(s + o + confCount)])
        }

        return PhoneDepthSample(isTracked: tracked, timestamp: timestamp,
                                depthWidth: depthWidth, depthHeight: depthHeight,
                                fx: fx, fy: fy, cx: cx, cy: cy, cameraTransform: transform,
                                colorJPEG: colorJPEG, depth: depth, confidence: confidence)
    }

    private static func decodeSegmentation(_ data: Data) -> PhoneSegmentationSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + dims(8) + orientation(1) + jpegLen(4).
        let prefix = 1 + 8 + 8 + 1 + 4
        guard data.count >= prefix else { return nil }
        let s = data.startIndex
        let tracked = data[s] != 0
        var o = 1
        func u32() -> Int { defer { o += 4 }; return Int(readU32(data, s + o)) }
        let timestamp = readF64(data, s + o); o += 8
        let matteWidth = u32()
        let matteHeight = u32()
        let orientation = data[s + o]; o += 1

        let jpegLen = u32()
        guard jpegLen >= 0, data.count >= o + jpegLen + 4 else { return nil }
        let colorJPEG = Data(data[(s + o)..<(s + o + jpegLen)]); o += jpegLen

        let matteCount = u32()
        guard matteCount >= 0, data.count >= o + matteCount else { return nil }
        let matte = [UInt8](data[(s + o)..<(s + o + matteCount)])
        guard gridFits(width: matteWidth, height: matteHeight, in: matte.count) else { return nil }

        return PhoneSegmentationSample(isTracked: tracked, timestamp: timestamp,
                                       matteWidth: matteWidth, matteHeight: matteHeight,
                                       orientation: orientation, matte: matte, colorJPEG: colorJPEG)
    }

    private static func decodeSceneMesh(_ data: Data) -> PhoneSceneMeshSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + id(16) + scan(4) + removed(1) + transform(64).
        let prefix = 1 + 8 + 16 + 4 + 1 + 64
        guard data.count >= prefix else { return nil }
        let s = data.startIndex
        var o = 0
        func u32() -> Int { defer { o += 4 }; return Int(readU32(data, s + o)) }
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }

        let tracked = data[s] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let id = readUUID(data, s + o); o += 16
        let scan = readU32(data, s + o); o += 4
        let removed = data[s + o] != 0; o += 1
        let transform = readMatrix(data, s + o); o += 64

        // A retirement notice ends here, with no geometry to read.
        guard !removed else {
            return PhoneSceneMeshSample(isTracked: tracked, timestamp: timestamp, id: id,
                                        scan: scan, isRemoved: true, transform: transform)
        }

        guard data.count >= o + 4 else { return nil }
        let vertexCount = u32()
        guard vertexCount >= 0, data.count >= o + vertexCount * 12 + 4 else { return nil }
        var vertices = [SIMD3<Float>](); vertices.reserveCapacity(vertexCount)
        for _ in 0..<vertexCount { vertices.append(SIMD3<Float>(f32(), f32(), f32())) }

        let normalCount = u32()
        guard normalCount >= 0, data.count >= o + normalCount * 12 + 4 else { return nil }
        var normals = [SIMD3<Float>](); normals.reserveCapacity(normalCount)
        for _ in 0..<normalCount { normals.append(SIMD3<Float>(f32(), f32(), f32())) }

        let indexCount = u32()
        guard indexCount >= 0, data.count >= o + indexCount * 4 + 4 else { return nil }
        var triangleIndices = [UInt32](); triangleIndices.reserveCapacity(indexCount)
        for _ in 0..<indexCount { triangleIndices.append(UInt32(u32())) }

        let surfaceCount = u32()
        guard surfaceCount >= 0, data.count >= o + surfaceCount else { return nil }
        let surfaces = data[(s + o)..<(s + o + surfaceCount)].map { PhoneSurface(rawValue: $0) ?? .unclassified }

        return PhoneSceneMeshSample(isTracked: tracked, timestamp: timestamp, id: id,
                                    scan: scan, isRemoved: false, transform: transform,
                                    vertices: vertices, normals: normals,
                                    triangleIndices: triangleIndices, surfaces: surfaces)
    }

    private static func decodePlane(_ data: Data) -> PhonePlaneSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + id(16) + scan(4) + removed(1) + transform(64).
        let prefix = 1 + 8 + 16 + 4 + 1 + 64
        guard data.count >= prefix else { return nil }
        let s = data.startIndex
        var o = 0
        func u32() -> Int { defer { o += 4 }; return Int(readU32(data, s + o)) }
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }

        let tracked = data[s] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let id = readUUID(data, s + o); o += 16
        let scan = readU32(data, s + o); o += 4
        let removed = data[s + o] != 0; o += 1
        let transform = readMatrix(data, s + o); o += 64

        // A retirement notice ends here, with no shape to read.
        guard !removed else {
            return PhonePlaneSample(isTracked: tracked, timestamp: timestamp, id: id,
                                    scan: scan, isRemoved: true, transform: transform)
        }

        // center(12) + width/height/rotation(12) + alignment(1) + surface(1) + count(4).
        guard data.count >= o + 12 + 12 + 1 + 1 + 4 else { return nil }
        let center = SIMD3<Float>(f32(), f32(), f32())
        let width = f32(), height = f32(), rotation = f32()
        let alignment = PhonePlaneAlignment(rawValue: data[s + o]) ?? .horizontal; o += 1
        let surface = PhoneSurface(rawValue: data[s + o]) ?? .unclassified; o += 1

        let pointCount = u32()
        guard pointCount >= 0, data.count >= o + pointCount * 12 else { return nil }
        var boundary = [SIMD3<Float>](); boundary.reserveCapacity(pointCount)
        for _ in 0..<pointCount { boundary.append(SIMD3<Float>(f32(), f32(), f32())) }

        return PhonePlaneSample(isTracked: tracked, timestamp: timestamp, id: id, scan: scan,
                                isRemoved: false, transform: transform, center: center,
                                width: width, height: height, rotationOnYAxis: rotation,
                                alignment: alignment, surface: surface, boundary: boundary)
    }

    private static func decodeLight(_ data: Data) -> PhoneLightSample? {
        // Fixed prefix: timestamp(8) + ambient(4) + temperature(4) + hasDirection(1).
        guard data.count >= 8 + 4 + 4 + 1 else { return nil }
        let s = data.startIndex
        var o = 0
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let timestamp = readF64(data, s + o); o += 8
        let ambient = f32()
        let temperature = f32()
        let hasDirection = data[s + o] != 0; o += 1
        guard hasDirection else {
            return PhoneLightSample(timestamp: timestamp, ambientIntensity: ambient,
                                    colorTemperature: temperature)
        }

        // direction(12) + intensity(4) + coefficient count(1).
        guard data.count >= o + 12 + 4 + 1 else { return nil }
        let direction = SIMD3<Float>(f32(), f32(), f32())
        let intensity = f32()
        let shCount = Int(data[s + o]); o += 1
        guard data.count >= o + shCount * 4 else { return nil }
        var harmonics = [Float](); harmonics.reserveCapacity(shCount)
        for _ in 0..<shCount { harmonics.append(f32()) }

        return PhoneLightSample(timestamp: timestamp, ambientIntensity: ambient,
                                colorTemperature: temperature, hasDirection: true,
                                direction: direction, directionalIntensity: intensity,
                                sphericalHarmonics: harmonics)
    }

    private static func decodeHands(_ data: Data) -> [PhoneHandSample]? {
        // A hand count, then that many records. An empty set (count 0) is valid;
        // it means no hand is in view this frame.
        guard !data.isEmpty else { return nil }
        let count = Int(data[data.startIndex])
        var o = 1
        var hands = [PhoneHandSample](); hands.reserveCapacity(count)
        for _ in 0..<count {
            guard let hand = readHandRecord(data, &o) else { return nil }
            hands.append(hand)
        }
        return hands
    }

    /// Read one hand record starting at offset `o` (advanced past the record on
    /// success), or `nil` if the buffer is short.
    private static func readHandRecord(_ data: Data, _ o: inout Int) -> PhoneHandSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + chirality(1) + confidence(4) + jointCount(1).
        guard data.count >= o + 1 + 8 + 1 + 4 + 1 else { return nil }
        let s = data.startIndex
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let tracked = data[s + o] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let chirality = PhoneHandChirality(rawValue: data[s + o]) ?? .unknown; o += 1
        let confidence = f32()
        let count = Int(data[s + o]); o += 1

        var joints: [PhoneHandJoint: PhoneHandJointSample] = [:]
        joints.reserveCapacity(count)
        for _ in 0..<count {
            // Per joint: id(1) + point(8) + confidence(4) + hasWorld(1), then the
            // world position (12) only when the flag is on.
            guard data.count >= o + 1 + 8 + 4 + 1 else { return nil }
            let raw = data[s + o]; o += 1
            let point = SIMD2<Float>(f32(), f32())
            let jointConfidence = f32()
            let hasWorld = data[s + o] != 0; o += 1
            var world = SIMD3<Float>.zero
            if hasWorld {
                guard data.count >= o + 12 else { return nil }
                world = SIMD3<Float>(f32(), f32(), f32())
            }
            if let joint = PhoneHandJoint(rawValue: raw) {
                joints[joint] = PhoneHandJointSample(point: point, confidence: jointConfidence,
                                                     hasWorldPosition: hasWorld, worldPosition: world)
            }
        }
        return PhoneHandSample(isTracked: tracked, timestamp: timestamp, chirality: chirality,
                               confidence: confidence, joints: joints)
    }

    private static func decodeTexts(_ data: Data) -> [PhoneTextSample]? {
        // A line count, then that many records. An empty set (count 0) is valid;
        // it means no readable text is in view this frame.
        guard !data.isEmpty else { return nil }
        let count = Int(data[data.startIndex])
        var o = 1
        var texts = [PhoneTextSample](); texts.reserveCapacity(count)
        for _ in 0..<count {
            guard let line = readTextRecord(data, &o) else { return nil }
            texts.append(line)
        }
        return texts
    }

    /// Read one text-line record starting at offset `o` (advanced past the record
    /// on success), or `nil` if the buffer is short.
    private static func readTextRecord(_ data: Data, _ o: inout Int) -> PhoneTextSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + byteCount(2).
        guard data.count >= o + 1 + 8 + 2 else { return nil }
        let s = data.startIndex
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let tracked = data[s + o] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let byteCount = Int(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2

        // The string bytes, then confidence(4) + four corners(32) + hasWorld(1).
        guard data.count >= o + byteCount + 4 + 32 + 1 else { return nil }
        let text = String(decoding: data[(s + o)..<(s + o + byteCount)], as: UTF8.self)
        o += byteCount
        let confidence = f32()
        var corners = [SIMD2<Float>](); corners.reserveCapacity(4)
        for _ in 0..<4 { corners.append(SIMD2<Float>(f32(), f32())) }

        let hasWorld = data[s + o] != 0; o += 1
        var worldCorners: [SIMD3<Float>] = []
        if hasWorld {
            guard data.count >= o + 4 * 12 else { return nil }
            worldCorners.reserveCapacity(4)
            for _ in 0..<4 { worldCorners.append(SIMD3<Float>(f32(), f32(), f32())) }
        }
        return PhoneTextSample(isTracked: tracked, timestamp: timestamp, text: text,
                               confidence: confidence, corners: corners,
                               hasWorldCorners: hasWorld, worldCorners: worldCorners)
    }

    private static func decodeMarkers(_ data: Data) -> [PhoneMarkerSample]? {
        // A marker count, then that many records. An empty set (count 0) is valid;
        // it means nothing the phone knows is in view this frame.
        guard !data.isEmpty else { return nil }
        let count = Int(data[data.startIndex])
        var o = 1
        var markers = [PhoneMarkerSample](); markers.reserveCapacity(count)
        for _ in 0..<count {
            guard let marker = readMarkerRecord(data, &o) else { return nil }
            markers.append(marker)
        }
        return markers
    }

    /// Read one marker record starting at offset `o` (advanced past the record on
    /// success), or `nil` if the buffer is short.
    private static func readMarkerRecord(_ data: Data, _ o: inout Int) -> PhoneMarkerSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + id(16) + kind(1) + byteCount(2).
        guard data.count >= o + 1 + 8 + 16 + 1 + 2 else { return nil }
        let s = data.startIndex
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let tracked = data[s + o] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let id = readUUID(data, s + o); o += 16
        let kind = PhoneMarkerKind(rawValue: data[s + o]) ?? .image; o += 1
        let byteCount = Int(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2

        // The name bytes, then transform(64) + size(12) + center(12) + scale(4).
        guard data.count >= o + byteCount + 64 + 12 + 12 + 4 else { return nil }
        let name = String(decoding: data[(s + o)..<(s + o + byteCount)], as: UTF8.self)
        o += byteCount
        let transform = readMatrix(data, s + o); o += 64
        let size = SIMD3<Float>(f32(), f32(), f32())
        let center = SIMD3<Float>(f32(), f32(), f32())
        let scaleFactor = f32()
        return PhoneMarkerSample(isTracked: tracked, timestamp: timestamp, id: id, name: name,
                                 kind: kind, transform: transform, size: size,
                                 center: center, scaleFactor: scaleFactor)
    }

    private static func decodeWand(_ data: Data) -> PhoneWandSample? {
        // tracked(1) + timestamp(8) + transform(64) + turns(1) + pressed(1)
        // + pressCount(4) + hasTouch(1) + touch(8).
        guard data.count >= 88 else { return nil }
        let s = data.startIndex
        var o = 0
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let tracked = data[s + o] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let transform = readMatrix(data, s + o); o += 64
        let turns = data[s + o]; o += 1
        let pressed = data[s + o] != 0; o += 1
        let pressCount = readU32(data, s + o); o += 4
        let hasTouch = data[s + o] != 0; o += 1
        let touch = SIMD2<Float>(f32(), f32())
        return PhoneWandSample(isTracked: tracked, timestamp: timestamp, transform: transform,
                               quarterTurnsCW: turns, isPressed: pressed, pressCount: pressCount,
                               hasTouch: hasTouch, touch: touch)
    }

    /// The length of a camera record's payload: tracked(1) + timestamp(8) +
    /// frameIndex(4) + size(8) + lens(16) + transform(64) + turns(1).
    internal static let cameraPayloadByteCount = 102

    private static func decodeCameraPicture(_ data: Data) -> PhoneCameraPicture? {
        // The camera record, then sequence(4) + three color code points(3),
        // then the picture.
        let fixed = cameraPayloadByteCount + 4 + 3
        guard data.count >= fixed else { return nil }
        let s = data.startIndex
        guard let camera = decodeCamera(data.subdata(in: s ..< (s + cameraPayloadByteCount)))
        else { return nil }
        var o = cameraPayloadByteCount
        let sequence = readU32(data, s + o); o += 4
        let primaries = data[s + o], transfer = data[s + o + 1], matrix = data[s + o + 2]
        o += 3
        guard let picture = readPicture(data, &o) else { return nil }
        return PhoneCameraPicture(camera: camera, sequence: sequence, colorPrimaries: primaries,
                                  transferFunction: transfer, yCbCrMatrix: matrix, picture: picture)
    }

    private static func decodeCamera(_ data: Data) -> PhoneCameraSample? {
        guard data.count >= cameraPayloadByteCount else { return nil }
        let s = data.startIndex
        var o = 0
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let tracked = data[s + o] != 0; o += 1
        let timestamp = readF64(data, s + o); o += 8
        let frameIndex = readU32(data, s + o); o += 4
        let width = Int(readU32(data, s + o)); o += 4
        let height = Int(readU32(data, s + o)); o += 4
        let fx = f32(), fy = f32(), cx = f32(), cy = f32()
        let transform = readMatrix(data, s + o); o += 64
        let turns = data[s + o]
        return PhoneCameraSample(isTracked: tracked, timestamp: timestamp, frameIndex: frameIndex,
                                 imageWidth: width, imageHeight: height,
                                 fx: fx, fy: fy, cx: cx, cy: cy,
                                 transform: transform, quarterTurnsCW: turns)
    }

    private static func decodeSaliency(_ data: Data) -> PhoneSaliencySample? {
        // Fixed prefix: tracked(1) + timestamp(8) + dims(8) + orientation(1) + jpegLen(4).
        let prefix = 1 + 8 + 8 + 1 + 4
        guard data.count >= prefix else { return nil }
        let s = data.startIndex
        let tracked = data[s] != 0
        var o = 1
        func u32() -> Int { defer { o += 4 }; return Int(readU32(data, s + o)) }
        let timestamp = readF64(data, s + o); o += 8
        let heatWidth = u32()
        let heatHeight = u32()
        let orientation = data[s + o]; o += 1

        let jpegLen = u32()
        guard jpegLen >= 0, data.count >= o + jpegLen + 4 else { return nil }
        let colorJPEG = Data(data[(s + o)..<(s + o + jpegLen)]); o += jpegLen

        let heatCount = u32()
        guard heatCount >= 0, data.count >= o + heatCount + 1 else { return nil }
        let heat = [UInt8](data[(s + o)..<(s + o + heatCount)]); o += heatCount
        guard gridFits(width: heatWidth, height: heatHeight, in: heat.count) else { return nil }

        let regionCount = Int(data[s + o]); o += 1
        var regions = [PhoneSalientRegionSample](); regions.reserveCapacity(regionCount)
        for _ in 0..<regionCount {
            guard let region = readSalientRegionRecord(data, &o) else { return nil }
            regions.append(region)
        }
        return PhoneSaliencySample(isTracked: tracked, timestamp: timestamp,
                                   heatWidth: heatWidth, heatHeight: heatHeight,
                                   orientation: orientation, heat: heat,
                                   colorJPEG: colorJPEG, regions: regions)
    }

    /// Read one salient-region record starting at offset `o` (advanced past the
    /// record on success), or `nil` if the buffer is short.
    private static func readSalientRegionRecord(_ data: Data, _ o: inout Int) -> PhoneSalientRegionSample? {
        // Five floats, then hasWorld(1).
        guard data.count >= o + 20 + 1 else { return nil }
        let s = data.startIndex
        func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
        let x = f32(), y = f32()
        let width = f32(), height = f32()
        let confidence = f32()
        let hasWorld = data[s + o] != 0; o += 1
        var worldCenter = SIMD3<Float>.zero
        if hasWorld {
            guard data.count >= o + 12 else { return nil }
            worldCenter = SIMD3<Float>(f32(), f32(), f32())
        }
        return PhoneSalientRegionSample(x: x, y: y, width: width, height: height,
                                        confidence: confidence,
                                        hasWorldCenter: hasWorld, worldCenter: worldCenter)
    }
}

// MARK: - The sound payload

private extension PhoneWire {
    static func decodeSound(_ data: Data) -> PhoneSoundSample? {
        // Fixed prefix: timestamp(8) + duration(8) + count(2).
        guard data.count >= 8 + 8 + 2 else { return nil }
        let s = data.startIndex
        var o = 0
        let timestamp = readF64(data, s + o); o += 8
        let duration = readF64(data, s + o); o += 8
        let count = Int(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2
        var labels = [PhoneSoundClassification](); labels.reserveCapacity(count)
        for _ in 0..<count {
            // A record is byteCount(1) + the bytes + confidence(4); a short buffer
            // anywhere in the list drops the whole reading rather than half of it.
            guard data.count >= o + 1 else { return nil }
            let byteCount = Int(data[s + o]); o += 1
            guard data.count >= o + byteCount + 4 else { return nil }
            let label = String(decoding: data[(s + o)..<(s + o + byteCount)], as: UTF8.self)
            o += byteCount
            let confidence = readF32(data, s + o); o += 4
            labels.append(PhoneSoundClassification(label: label, confidence: confidence))
        }
        return PhoneSoundSample(timestamp: timestamp, duration: duration, classifications: labels)
    }
}

// MARK: - The flow payload

private extension PhoneWire {
    static func decodeFlow(_ data: Data) -> PhoneFlowSample? {
        // Fixed prefix: tracked(1) + timestamp(8) + interval(8) + dims(8) +
        // orientation(1) + confidence(4) + jpegLen(4).
        let prefix = 1 + 8 + 8 + 8 + 1 + 4 + 4
        guard data.count >= prefix else { return nil }
        let s = data.startIndex
        let tracked = data[s] != 0
        var o = 1
        func u32() -> Int { defer { o += 4 }; return Int(readU32(data, s + o)) }
        let timestamp = readF64(data, s + o); o += 8
        let interval = readF64(data, s + o); o += 8
        let flowWidth = u32()
        let flowHeight = u32()
        let orientation = data[s + o]; o += 1
        let confidence = readF32(data, s + o); o += 4

        let jpegLen = u32()
        guard jpegLen >= 0, data.count >= o + jpegLen + 4 else { return nil }
        let colorJPEG = Data(data[(s + o)..<(s + o + jpegLen)]); o += jpegLen

        // A short buffer anywhere in the field drops the whole reading rather
        // than half a map.
        let count = u32()
        guard count >= 0, count <= Int(UInt32.max) / 8, data.count >= o + count * 8 else { return nil }
        var flow = [SIMD2<Float>](); flow.reserveCapacity(count)
        for _ in 0..<count {
            let x = readF32(data, s + o); o += 4
            let y = readF32(data, s + o); o += 4
            flow.append(SIMD2<Float>(x, y))
        }
        guard gridFits(width: flowWidth, height: flowHeight, in: flow.count) else { return nil }
        return PhoneFlowSample(isTracked: tracked, timestamp: timestamp, interval: interval,
                               flowWidth: flowWidth, flowHeight: flowHeight,
                               orientation: orientation, confidence: confidence,
                               flow: flow, colorJPEG: colorJPEG)
    }
}

// MARK: - The touch and air payloads

private extension PhoneWire {
    static func decodeTouch(_ data: Data) -> PhoneTouchSample? {
        // Fixed prefix: timestamp(8) + count(1). A count of zero is a real
        // reading: it is the last finger leaving the glass.
        guard data.count >= 8 + 1 else { return nil }
        let s = data.startIndex
        var o = 0
        let timestamp = readF64(data, s + o); o += 8
        let count = Int(data[s + o]); o += 1
        // Per touch: id(4) + position(8) + hasForce(1) + force(4) + radius(4) + age(4).
        guard data.count >= o + count * 25 else { return nil }
        var touches = [PhoneTouchPoint](); touches.reserveCapacity(count)
        for _ in 0..<count {
            func f32() -> Float { defer { o += 4 }; return readF32(data, s + o) }
            let id = readU32(data, s + o); o += 4
            let position = SIMD2<Float>(f32(), f32())
            let hasForce = data[s + o] != 0; o += 1
            let force = f32()
            let radius = f32()
            let age = f32()
            touches.append(PhoneTouchPoint(id: id, position: position, hasForce: hasForce,
                                           force: force, radius: radius, age: age))
        }
        return PhoneTouchSample(timestamp: timestamp, touches: touches)
    }

    static func decodeAir(_ data: Data) -> PhoneAirSample? {
        // timestamp(8) + pressure(4) + altitude(4).
        guard data.count >= 16 else { return nil }
        let s = data.startIndex
        return PhoneAirSample(timestamp: readF64(data, s),
                              pressure: readF32(data, s + 8),
                              altitude: readF32(data, s + 12))
    }

    static func decodeState(_ data: Data) -> PhoneStateSample? {
        // timestamp(8) + mode(1) + supported(1) + referenceCount(2) + declared(1).
        guard data.count >= 13 else { return nil }
        let s = data.startIndex
        var o = 0
        let timestamp = readF64(data, s); o += 8
        guard let mode = PhoneCaptureMode(rawValue: data[s + o]) else { return nil }
        o += 1
        let supported = data[s + o] != 0; o += 1
        let count = Int(UInt16(data[s + o]) | (UInt16(data[s + o + 1]) << 8)); o += 2
        let declared = data[s + o] != 0; o += 1
        guard let status = readString(data, &o) else { return nil }
        guard data.count >= o + 1 else { return nil }
        let noteCount = Int(data[s + o]); o += 1
        var notes = [String](); notes.reserveCapacity(noteCount)
        for _ in 0..<noteCount {
            guard let note = readString(data, &o) else { return nil }
            notes.append(note)
        }
        // A state written before the screen flag existed ends here, and its
        // screen was the sketch's exactly when its mode was Sketch.
        let showsSketch: Bool? = data.count >= o + 1 ? data[s + o] != 0 : nil
        return PhoneStateSample(timestamp: timestamp, mode: mode, isSupported: supported,
                                referenceCount: count, referencesAreDeclared: declared,
                                status: status, notes: notes, showsSketch: showsSketch)
    }
}

// MARK: - Little-endian byte helpers

private extension PhoneWire {
    static func appendU16(_ d: inout Data, _ v: UInt16) {
        var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    static func appendU32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    static func appendF32(_ d: inout Data, _ v: Float) { appendU32(&d, v.bitPattern) }
    static func appendF64(_ d: inout Data, _ v: Double) {
        var le = v.bitPattern.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    /// 16 floats, column-major (`simd` order): columns 0…3, each `(x, y, z, w)`.
    static func appendMatrix(_ d: inout Data, _ m: simd_float4x4) {
        for c in 0..<4 { let col = m[c]; for v in [col.x, col.y, col.z, col.w] { appendF32(&d, v) } }
    }
    static func readMatrix(_ d: Data, _ i: Data.Index) -> simd_float4x4 {
        var cols = [SIMD4<Float>]()
        for c in 0..<4 {
            let base = i + c * 16
            cols.append(SIMD4<Float>(readF32(d, base), readF32(d, base + 4),
                                     readF32(d, base + 8), readF32(d, base + 12)))
        }
        return simd_float4x4(cols[0], cols[1], cols[2], cols[3])
    }
    /// A UUID as its 16 raw bytes, in the order `UUID.uuid` reports them.
    static func appendUUID(_ d: inout Data, _ id: UUID) {
        withUnsafeBytes(of: id.uuid) { d.append(contentsOf: $0) }
    }
    static func readUUID(_ d: Data, _ i: Data.Index) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for k in 0..<16 { bytes[k] = d[i + k] }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3],
                           bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }
    static func readU32(_ d: Data, _ i: Data.Index) -> UInt32 {
        UInt32(d[i]) | (UInt32(d[i + 1]) << 8) | (UInt32(d[i + 2]) << 16) | (UInt32(d[i + 3]) << 24)
    }
    static func readF32(_ d: Data, _ i: Data.Index) -> Float { Float(bitPattern: readU32(d, i)) }
    static func readF64(_ d: Data, _ i: Data.Index) -> Double {
        var bits: UInt64 = 0
        for k in 0..<8 { bits |= UInt64(d[i + k]) << (8 * k) }
        return Double(bitPattern: bits)
    }
    /// A string as UTF-8: a 16-bit byte count, then the bytes. The cap is
    /// defensive; every string on this wire is a name or a short sentence.
    static func appendString(_ d: inout Data, _ text: String) {
        let utf8 = Data(text.utf8.prefix(Int(UInt16.max)))
        appendU16(&d, UInt16(utf8.count))
        d.append(utf8)
    }
    /// Read a length-prefixed UTF-8 string at offset `o`, advancing past it.
    /// Returns `nil` when the buffer is short, so a truncated payload is a
    /// skipped frame rather than a wrong answer.
    static func readString(_ d: Data, _ o: inout Int) -> String? {
        let s = d.startIndex
        guard d.count >= o + 2 else { return nil }
        let count = Int(UInt16(d[s + o]) | (UInt16(d[s + o + 1]) << 8)); o += 2
        guard d.count >= o + count else { return nil }
        let text = String(decoding: d[(s + o)..<(s + o + count)], as: UTF8.self)
        o += count
        return text
    }
}

// MARK: - The second direction: what the Mac asks of the phone

/*
 Everything above runs one way: the phone broadcasts, the Mac reads. What follows
 runs the other way, and it is the first traffic to do so.

 Three decisions, made once here.

 **The framing is the same.** A request is a 12-byte header and a payload, magic
 and version and kind and length in the same places, so one reader shape serves
 both directions and the version byte stays a single number for the whole wire.

 **The tag space is its own.** A request kind is numbered from 1 beside a sensor
 kind numbered from 1, because nothing ever has to tell them apart by their
 bytes: a frame's direction is decided by which end is reading it. Sharing one
 enum would have meant one list where half the cases are illegal for whoever
 holds it.

 **The magic differs.** `requestMagic` is the one place the two framings part,
 and it buys a loud failure for the mistake the shared tag space makes possible:
 a sensor frame written down the cable, or somebody else's tool writing where it
 should be reading, fails at the header instead of decoding as whatever request
 carries that number. It costs four bytes a frame, on a stream that carries a
 handful of frames per connection.
 */

public extension PhoneWire {
    /// Frame marker for the Mac-to-phone direction: "OLNR" (a request) as a
    /// little-endian `UInt32`, deliberately unlike `magic` so a frame written the
    /// wrong way down the cable fails at the header instead of decoding as
    /// whichever request happens to share its kind byte.
    static let requestMagic: UInt32 = 0x4F4C_4E52

    /// How many references one declaration may carry. A library beyond this is
    /// refused whole rather than truncated, since a sketch that asked for 500
    /// pictures has a bug, and staging them would cost the phone its memory.
    static let maxReferences = 32
}

/// What the Mac is asking the phone to do.
public enum PhoneRequestKind: UInt8, Sendable, CaseIterable {
    /// Run this mode. The phone switches as if somebody had tapped it, so the
    /// person keeps the last word: a tap on the phone overrides what arrived.
    case mode = 1
    /// A library of this many references is coming. The phone clears whatever it
    /// was staging and waits for exactly that many `reference` frames. A count of
    /// zero commits an empty library at once, which means "look for nothing".
    case library = 2
    /// One reference of the library now open: a picture to look for, or a scanned
    /// object. The stream is ordered, so the frames need no index.
    case reference = 3
    /// One picture of a sketch the Mac is running, for the phone's screen in
    /// **Sketch** mode: compressed video, on its own connection
    /// (`PhoneWire.picturePort`).
    case picture = 4
}

/// One picture or object a sketch asks the phone to look for: its name, what kind
/// of thing it is, how wide it is printed, and the file's own bytes.
///
/// This is the file that would otherwise have to live in the phone's own folder.
/// Sending it means the `.swift` sketch carries the whole piece: the picture it
/// stands on travels with it, and a phone that has never seen the sketch before
/// learns what to look for the moment the cable goes in.
///
/// `printedWidth` is in meters and belongs to a picture: ARKit places a print by
/// its real width, and no image file carries one. A scanned object already knows
/// its own size, so its width is zero and unread.
public struct PhoneReference: Sendable, Equatable {
    /// What the sketch matches the find on, and what the phone's screen shows.
    public var name: String
    public var kind: PhoneMarkerKind
    /// How wide the picture is printed, in meters. Zero for an object.
    public var printedWidth: Double
    /// The file's own bytes: an image file, or an `.arobject` archive.
    public var contents: Data

    public init(name: String, kind: PhoneMarkerKind, printedWidth: Double, contents: Data) {
        self.name = name
        self.kind = kind
        self.printedWidth = printedWidth
        self.contents = contents
    }
}

/// One picture of a sketch running on the Mac, compressed for the phone's screen.
///
/// The picture is HEVC, so most of them carry only what changed since the one
/// before. A **keyframe** stands alone, and it carries the parameter sets a
/// decoder is built from, which is what lets a phone that joins mid-stream, or a
/// decoder that has just failed, start again at the next keyframe with nothing
/// else to ask for. A picture that is not a keyframe carries no parameter sets.
///
/// `data` is the coded picture as the compressor writes it: every NAL unit behind
/// a four-byte big-endian length. The phone hands those bytes to its decoder
/// unchanged.
public struct PhonePicture: Sendable, Equatable {
    /// The coded size in pixels: the sketch's canvas, fitted under the size the
    /// Mac sends and rounded to even numbers, which the codec needs.
    public var width: Int
    public var height: Int
    /// Whether this picture stands alone.
    public var isKeyframe: Bool
    /// The HEVC parameter sets (video, sequence, picture) in that order; empty
    /// unless this is a keyframe.
    public var parameterSets: [Data]
    /// The coded picture, length-prefixed NAL units.
    public var data: Data

    public init(width: Int, height: Int, isKeyframe: Bool, parameterSets: [Data] = [], data: Data) {
        self.width = width
        self.height = height
        self.isKeyframe = isKeyframe
        self.parameterSets = parameterSets
        self.data = data
    }
}

/// One decoded request, which the unit tests round-trip the way they do a message.
public enum PhoneRequest: Sendable, Equatable {
    case mode(PhoneCaptureMode)
    /// A library of `count` references is coming; zero means look for nothing.
    case library(count: Int)
    case reference(PhoneReference)
    case picture(PhonePicture)

    public var kind: PhoneRequestKind {
        switch self {
        case .mode: return .mode
        case .library: return .library
        case .reference: return .reference
        case .picture: return .picture
        }
    }
}

/// The parsed header of a Mac-to-phone frame: the same 12 bytes as a sensor
/// frame, read against `PhoneWire.requestMagic` and the request tag space.
public struct PhoneRequestHeader: Sendable, Equatable {
    public var kind: PhoneRequestKind
    public var payloadLength: Int

    public init(kind: PhoneRequestKind, payloadLength: Int) {
        self.kind = kind
        self.payloadLength = payloadLength
    }

    /// Parse a 12-byte request header. Returns `nil` for a short buffer, the wrong
    /// magic (which a sensor frame written down the cable trips), a version or kind
    /// this build does not know, or an implausible length. All of them mean drop
    /// the connection rather than guess.
    public static func parse(_ data: Data) -> PhoneRequestHeader? {
        guard data.count >= PhoneWire.headerByteCount else { return nil }
        let s = data.startIndex
        func u32(_ off: Int) -> UInt32 {
            UInt32(data[s + off]) | (UInt32(data[s + off + 1]) << 8)
                | (UInt32(data[s + off + 2]) << 16) | (UInt32(data[s + off + 3]) << 24)
        }
        guard u32(0) == PhoneWire.requestMagic else { return nil }
        guard data[s + 4] == PhoneWire.version else { return nil }
        guard let kind = PhoneRequestKind(rawValue: data[s + 5]) else { return nil }
        let length = Int(u32(8))
        guard length >= 0, length <= PhoneWire.maxPayloadBytes else { return nil }
        return PhoneRequestHeader(kind: kind, payloadLength: length)
    }
}

public extension PhoneWire {

    /// Encode a full request frame (header + payload) ready to write to the socket.
    static func encode(_ request: PhoneRequest) -> Data {
        var payload = Data()
        switch request {
        case .mode(let mode):
            payload.append(mode.rawValue)
        case .library(let count):
            appendU32(&payload, UInt32(max(0, min(count, maxReferences))))
        case .reference(let reference):
            appendString(&payload, reference.name)
            payload.append(reference.kind.rawValue)
            appendF64(&payload, reference.printedWidth)
            appendU32(&payload, UInt32(reference.contents.count))
            payload.append(reference.contents)
        case .picture(let picture):
            appendPicture(&payload, picture)
        }
        var out = Data()
        appendU32(&out, requestMagic)
        out.append(version)
        out.append(request.kind.rawValue)
        out.append(0); out.append(0)             // reserved
        appendU32(&out, UInt32(payload.count))
        out.append(payload)
        return out
    }

    /// Decode a request payload of the given kind. Returns `nil` on a short or
    /// malformed payload, which the phone treats as a frame to skip.
    static func decode(header: PhoneRequestHeader, payload: Data) -> PhoneRequest? {
        let s = payload.startIndex
        switch header.kind {
        case .mode:
            guard payload.count >= 1, let mode = PhoneCaptureMode(rawValue: payload[s]) else {
                return nil
            }
            return .mode(mode)
        case .library:
            guard payload.count >= 4 else { return nil }
            let count = Int(readU32(payload, s))
            guard count <= maxReferences else { return nil }
            return .library(count: count)
        case .reference:
            var o = 0
            guard let name = readString(payload, &o) else { return nil }
            guard payload.count >= o + 1 + 8 + 4 else { return nil }
            guard let kind = PhoneMarkerKind(rawValue: payload[s + o]) else { return nil }
            o += 1
            let width = readF64(payload, s + o); o += 8
            let byteCount = Int(readU32(payload, s + o)); o += 4
            guard payload.count >= o + byteCount else { return nil }
            let contents = payload.subdata(in: (s + o)..<(s + o + byteCount))
            return .reference(PhoneReference(name: name, kind: kind,
                                             printedWidth: width, contents: contents))
        case .picture:
            var o = 0
            return readPicture(payload, &o).map(PhoneRequest.picture)
        }
    }

    /// One compressed picture, the same bytes in both directions: the sketch's
    /// frames going down the cable and the camera's coming up it.
    ///
    /// width(4) + height(4) + flags(1) + parameter-set count(1), each set behind
    /// a 16-bit length (they are tens of bytes), then the coded picture behind a
    /// 32-bit one.
    internal static func appendPicture(_ payload: inout Data, _ picture: PhonePicture) {
        appendU32(&payload, UInt32(clamping: picture.width))
        appendU32(&payload, UInt32(clamping: picture.height))
        payload.append(picture.isKeyframe ? 1 : 0)
        let sets = picture.parameterSets.prefix(Int(UInt8.max))
        payload.append(UInt8(sets.count))
        for set in sets {
            let bytes = set.prefix(Int(UInt16.max))
            appendU16(&payload, UInt16(bytes.count))
            payload.append(bytes)
        }
        appendU32(&payload, UInt32(picture.data.count))
        payload.append(picture.data)
    }

    /// Read one picture starting `o` bytes into `payload`, moving `o` past it.
    /// Returns `nil` on a short or malformed picture.
    internal static func readPicture(_ payload: Data, _ o: inout Int) -> PhonePicture? {
        let s = payload.startIndex
        guard o >= 0, payload.count >= o + 10 else { return nil }
        let width = Int(readU32(payload, s + o)), height = Int(readU32(payload, s + o + 4))
        guard width > 0, height > 0 else { return nil }
        let isKeyframe = payload[s + o + 8] != 0
        let setCount = Int(payload[s + o + 9])
        o += 10
        var sets: [Data] = []
        for _ in 0..<setCount {
            guard payload.count >= o + 2 else { return nil }
            let count = Int(UInt16(payload[s + o]) | (UInt16(payload[s + o + 1]) << 8)); o += 2
            guard payload.count >= o + count else { return nil }
            sets.append(payload.subdata(in: (s + o)..<(s + o + count)))
            o += count
        }
        // A picture with nothing to decode it from is refused here rather than
        // handed to a decoder that has no format yet.
        guard !isKeyframe || !sets.isEmpty else { return nil }
        guard payload.count >= o + 4 else { return nil }
        let byteCount = Int(readU32(payload, s + o)); o += 4
        guard byteCount > 0, payload.count >= o + byteCount else { return nil }
        let data = payload.subdata(in: (s + o)..<(s + o + byteCount))
        o += byteCount
        return PhonePicture(width: width, height: height, isKeyframe: isKeyframe,
                            parameterSets: sets, data: data)
    }
}

public extension PhoneWire {

    /// Pull every whole request out of a growing buffer, leaving the partial tail
    /// behind for the next read.
    ///
    /// TCP promises an ordered stream and nothing about where one read ends, so the
    /// reading end holds a buffer and asks this after every chunk. It lives here, in
    /// the file both ends share, so a Mac test pins the arithmetic the phone runs.
    ///
    /// Returns `nil` when the bytes are not this framing at all (a bad magic, a
    /// version or kind this build does not know), which means drop the connection
    /// rather than hunt for a magic word further along. A frame that is framed
    /// correctly but will not decode is **skipped**, not fatal, the same split the
    /// sensor reader makes: the stream is still in step.
    static func takeRequests(from buffer: inout Data) -> [PhoneRequest]? {
        var requests: [PhoneRequest] = []
        while buffer.count >= headerByteCount {
            guard let header = PhoneRequestHeader.parse(buffer) else { return nil }
            let total = headerByteCount + header.payloadLength
            guard buffer.count >= total else { break }        // the rest is still coming
            let start = buffer.startIndex + headerByteCount
            let payload = buffer.subdata(in: start ..< (buffer.startIndex + total))
            buffer.removeSubrange(buffer.startIndex ..< (buffer.startIndex + total))
            if let request = decode(header: header, payload: payload) {
                requests.append(request)
            }
        }
        return requests
    }
}

/// Assembles a declared library out of the frames that carry it.
///
/// The rule is the whole of the library protocol, so it lives here in the file
/// both ends share and a Mac test pins it, the way the printed-width arithmetic
/// does. A `library` frame opens a declaration of a known size and throws away
/// whatever was half-staged; each `reference` after it is added; the set commits
/// on the frame that completes it. Nothing is keyed by a generation number,
/// because the stream is ordered: a later declaration always arrives after the
/// references of the one before it.
///
/// A half-received library never commits, so a cable pulled mid-declaration
/// leaves the phone looking for what it was looking for before.
public struct PhoneLibraryInbox: Sendable, Equatable {

    /// The references received so far, for the declaration now open.
    public private(set) var staged: [PhoneReference] = []

    /// How many references the open declaration promised, or `nil` when none is.
    public private(set) var expected: Int?

    public init() {}

    /// Whether a declaration is open and still waiting on references.
    public var isReceiving: Bool { expected != nil }

    /// Take one request. Returns the finished library on the frame that completes
    /// a declaration, and `nil` otherwise, including for a `mode` or a `picture`
    /// request, which is not library traffic and leaves a declaration in progress
    /// alone.
    public mutating func apply(_ request: PhoneRequest) -> [PhoneReference]? {
        switch request {
        case .mode, .picture:
            return nil
        case .library(let count):
            guard count >= 0, count <= PhoneWire.maxReferences else { return nil }
            staged.removeAll(keepingCapacity: true)
            guard count > 0 else {
                expected = nil
                return []            // "look for nothing", committed at once
            }
            expected = count
            return nil
        case .reference(let reference):
            guard let expected else { return nil }   // nothing open: a stray frame
            staged.append(reference)
            guard staged.count >= expected else { return nil }
            let library = staged
            staged.removeAll(keepingCapacity: true)
            self.expected = nil
            return library
        }
    }
}
