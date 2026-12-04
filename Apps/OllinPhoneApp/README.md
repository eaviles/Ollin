# Ollin Capture — iPhone sensor app

Ollin's own iPhone capture app: the phone runs **ARKit body tracking**, **face
tracking**, **rear-LiDAR scene depth**, **person segmentation**, and **scene
reconstruction** on its Neural Engine, plus **hand pose**, **text reading**, and an
**attention map** of where the picture draws the eye
(Vision over the ARKit frames, lifted to 3D through the LiDAR depth), the
**motion field** of how the picture is moving (Vision's optical flow between
consecutive frames), a
**front-camera selfie matte** (Vision over a plain capture session), the
**sounds it hears, named** (SoundAnalysis over the microphone, behind a switch),
and **CoreMotion** device motion, and streams them to a tethered Mac over USB. An Ollin
sketch on the Mac reads the live skeleton, face, hands, text, attention map, motion
field, depth cloud, person matte, room mesh, or motion in `draw()` through the
[`OllinPhone`](../../Sources/OllinPhone) satellite (`PhoneDevice`).

This is the own-app successor to borrowing the Record3D app's RGBD feed
([`OllinRecord3D`](../../Sources/OllinRecord3D)): it streams what ARKit *perceives*, so
a 3D body skeleton, a face mesh with its 52 expression blendshapes, the 21-joint
hand skeletons in view (up to 4, in metric world space on a LiDAR phone), the lines
of readable text in view (their corners lifted the same way), a
world-facing RGBD depth frame (a point cloud, with the camera's 6DoF pose), a person
matte, the reconstructed room as a labeled triangle surface, and the flat planes in
that room.
Each body joint carries a position, an orientation, and a camera-observed flag; the
body also carries its world anchor and the person's estimated scale.
The chain is Ollin's end to end.

Body, World, Segment, Room, Hands, Text, Markers, Wand, Attention, and Flow use the
rear camera; Face
(ARKit, TrueDepth) and Selfie (AVFoundation + Vision, no ARKit) the front camera.
Only one camera session runs at a time. **Touch** runs no camera at all: the
screen is the sensor there. **Sketch** runs none either, and it is the one mode
where the traffic is mostly the other way: the Mac sends the sketch it is running
as HEVC video, the screen shows it full screen, and the fingers on the picture go
back as the sketch's pointer. The app has a **Body / Face / World /
Segment / Selfie / Room / Hands / Text / Markers / Wand / Attention / Flow /
Touch / Sketch** toggle and runs one mode at a
time. Device motion
streams in all of them; the room's light in every mode except Selfie, Touch, and
Sketch, the three with no ARKit session to measure it. **Hear** is a switch under the modes
rather than a
mode: it needs no camera, so it names the sounds around the phone beside whichever
mode is on, and the phone asks for the microphone once. Only the labels and how
sure it is cross the cable, never the audio. **Air** is the second such switch:
the barometer reads the pressure and how far the phone has risen since it started
measuring, and the altimeter asks its own permission once.

**The camera's picture goes to a sketch that reads it.** In every mode that runs the camera
through ARKit, a sketch on the Mac that reads `device.latestCamera?.picture` gets the camera's
own picture as HEVC video, each frame with where the camera stood when it was taken. The phone
compresses only while such a sketch is connected, so a sketch that wants only the tracking
costs it no video and no heat. The **Picture** row on the screen says what is going out: the
size, how many frames were sent, and how many were skipped because the cable had not taken the
ones before.

**The phone as a viewfinder.** A sketch that asks for a camera mode and for the screen
(`device.use(.room)` beside `device.show(self)`) gets both: the mode keeps running under the
sketch's picture, so the Mac draws over what the camera sees and the phone shows the result.
The arrow in the top corner puts the picture away and shows the mode's own controls, with
**Show the sketch** to bring it back; the mode never stops. **Record** sits at the foot of the
picture as well, so a piece drawn live over the camera can be recorded without putting the picture
away. What it records is what every recording holds (the camera's video, every message, where the
camera stood), never the picture the Mac sent back, so the piece can be made again from the
recording at the desk at full quality.

**Record** needs no cable. The button under the modes writes the stream to a folder in the app's own
documents: the camera's video with the microphone's sound, every message the cable would have
carried, and where the camera stood on each frame. It works in every mode that runs the camera
through ARKit, which is all of them but Selfie, Touch, and Sketch. Changing mode closes the
recording, after asking, and so does leaving the app. The folder ends in `.ollinrecording`; the Files app and
Finder both show it, and a sketch on the Mac plays it back through `PhoneRecording`
(see [the Phone reference](../../Docs/3D/Phone.md#a-recording)).

A recording begins on the first frame its video can take, a moment after the press, and holds every
frame from there. The room's light and, in Room mode, the room built so far go in with that first
frame. A frame the phone has to drop is counted on the Record line with its reason, and named in the
recording. When the camera does not start, the mode's line says why, and a recording that gets no
picture ends after five seconds and leaves no folder behind.

## How it fits together

- **The wire format is shared, not duplicated.** [`PhoneWire.swift`](../../Sources/OllinPhone/PhoneWire.swift)
  lives in the `OllinPhone` Mac target and is compiled *verbatim* into this app too
  (see `project.yml`'s `sources`). It imports only Foundation/simd — never Ollin or
  Metal — so the same source builds on both ends and the framing can't drift.
  [`PhonePictureCoding.swift`](../../Sources/OllinPhone/PhonePictureCoding.swift) is
  shared the same way (CoreMedia only): it rebuilds a picture off the wire into the
  sample buffer the display layer decodes, so the Mac's tests run what the phone runs.
  [`PhoneRecordingFormat.swift`](../../Sources/OllinPhone/PhoneRecordingFormat.swift) is
  the third shared file (AVFoundation and Compression only): a recording's folder and
  the writer that fills it, so the Mac's tests write a recording with the phone's writer.
  [`PhonePictureCompressor.swift`](../../Sources/OllinPhone/PhonePictureCompressor.swift)
  is the fourth (the media frameworks only): the compressor both directions use, and
  the phone's half of the camera's video, which decides frame by frame whether the
  cable can take another picture before one is compressed.
- **The readers are shared the other way round.** The code that reads each sensor
  ([`Sources/OllinPhone/Sensors/`](../../Sources/OllinPhone/Sensors): `ARStreamer`,
  `FaceStreamer`, `RoomStreamer`, and the rest, with the helpers they lean on) lives in
  the library and is compiled into this app from there, by the same `project.yml`.
  The library runs the same readers for a sketch that is
  [on the phone itself](../../Docs/3D/Phone.md#the-sketch-on-the-phone-itself), with no
  capture app, so there is one copy of each. They import Apple's frameworks only,
  never Ollin, and each is guarded for iOS. What stays in this folder is the app's
  own: its screen, the listener, the camera's video sender, the recorder, and the
  touch pad.
- **Transport is the standard usbmuxd USB tunnel.** The app opens an `NWListener` on
  TCP `PhoneWire.streamPort` (1338, distinct from Record3D's 1337); the Mac's
  `PhoneDevice` tunnels to it through usbmuxd. No Wi-Fi, no pairing — just the cable.
  A second listener on `PhoneWire.picturePort` (1339) takes a sketch's pictures in
  Sketch mode, so a picture never waits behind a sensor reading; it keeps only its
  newest client, which is how a sketch reloaded on the Mac takes the screen over.
  A third on `PhoneWire.cameraPort` (1340) sends the camera's picture as video to a
  sketch that reads it. A client on that port is the asking, so nothing is compressed
  while nobody is there.
- **Readings push out.** Each ARKit body/face/depth update and motion sample is
  encoded with `PhoneWire` and broadcast to the connected Mac. The device-motion
  payload is the cheap transport smoke-test: it moves the instant the wire is alive,
  before ARKit has found a body, face, or depth. The depth payload is by far the
  heaviest (a 256×192 LiDAR frame + a JPEG color image), so it streams only in World
  mode.
- **Requests come back.** A sketch on the Mac can ask for a mode and declare the
  reference pictures to look for (`PhoneRequest`), framed the same length-prefixed
  way against its own magic word. The app switches as if somebody had tapped the
  chip, and rebuilds the marker library out of what arrives, which replaces the
  Documents folder for as long as that sketch is connected. It answers with
  `PhoneMessage.state`: the mode it is in, whether the device can do it, how many
  references it holds, and the sentences on its own screen, so a picture ARKit
  refuses is heard about on the Mac rather than nowhere.

## Build & deploy

Like [`Apps/OllinCameraApp`](../OllinCameraApp), this builds through xcodegen +
Xcode, not SwiftPM (an iOS app is installed onto a device, not `swift run`).

```sh
cd Apps/OllinPhoneApp
xcodegen generate          # writes OllinPhoneApp.xcodeproj (gitignored)
open OllinPhoneApp.xcodeproj
# select "Edgardo's iPhone 15 Pro Max" as the run destination, then Run (⌘R)
```

Or headless:

```sh
xcodebuild -project OllinPhoneApp.xcodeproj -scheme OllinPhoneApp \
  -destination 'platform=iOS,id=<DEVICE_UDID>' -allowProvisioningUpdates build
```

Requirements:

- **A12+ iPhone** (ARKit body tracking) running iOS 17+. Verified target: iPhone 15
  Pro Max.
- **Automatic signing on team `3ET6D79498`.** The device must be registered in the
  developer account — the first build from the Xcode GUI registers it (the CLI can't
  register a new device without an App Store Connect API key). After that, on first
  launch trust the developer profile under Settings ▸ General ▸ VPN & Device
  Management.

## Run it

1. Build + run on the iPhone. The screen shows **READY** until the Mac connects,
   then **ON AIR**, with the **Body / Face / World / Segment / Selfie / Room /
   Hands / Text / Markers / Wand / Attention / Flow / Touch / Sketch** toggle and
   live status.
2. Connect the cable to the Mac.
3. On the Mac, run a sketch. With the toggle on **Body**:
   `swift run --package-path Examples Example-3D-Phone-PhoneBodyPose`, and the
   orbiting stick figure is driven by the phone's skeleton. On **Face**:
   `swift run --package-path Examples Example-3D-Phone-PhoneFace`, where the face
   mesh orbits and the expression bars move as you smile, blink, and open your
   mouth. On **World** (a LiDAR iPhone):
   `swift run --package-path Examples Example-3D-Phone-PhoneDepthCloud`, then
   point the phone at the room and the rear LiDAR's depth becomes a live point
   cloud. On **Room** (a LiDAR iPhone):
   `swift run --package-path Examples Example-3D-Phone-PhoneRoomMesh`, then walk
   around and the room arrives as a solid surface, painted by what each triangle
   is. The same mode finds the flat surfaces in the room, on any phone:
   `swift run --package-path Examples Example-3D-Phone-PhoneRoomPlanes` draws each
   one as its outline and stands a ball on the biggest. On **Segment** (rear camera)
   or **Selfie** (front camera, mirrored):
   `swift run --package-path Examples Example-3D-Phone-PhoneSegmentation`, and the
   person is lifted onto a drifting backdrop. On **Hands**:
   `swift run --package-path Examples Example-3D-Phone-PhoneHands`, then hold a
   hand in front of the rear camera and it stands in the room as a solid little
   skeleton, a pinch closing into a bead. On **Text**:
   `swift run --package-path Examples Example-3D-Phone-PhoneWorldText`, then aim
   the rear camera at a sign or a page and each line stands in the room as
   wire-frame type on a framed panel. On **Markers**: drop a picture into the app's
   folder first (connect the cable, open the phone in Finder, then Files, then Ollin
   Capture; name it with its printed width, like `poster@30cm.png`), then
   `swift run --package-path Examples Example-3D-Phone-PhoneMarkers` and point the
   rear camera at the print: a city of columns rises off it. On **Wand**:
   `swift run --package-path Examples Example-3D-Phone-PhonePointer`, then point the
   back of the phone at the balls on the Mac's screen and press the pad to pick one
   up, sliding the thumb to push it away. On **Attention**:
   `swift run --package-path Examples Example-3D-Phone-PhoneAttention`, then point
   the rear camera at anything and the heat map glows over the live frame where the
   picture draws the eye, a bead trailing the strongest region. On **Flow**:
   `swift run --package-path Examples Example-3D-Phone-PhoneFlow`, then wave a hand
   in front of the rear camera and the motion field draws over the live frame as
   streaks colored by speed, with dust that scatters and settles. On **Touch**:
   `swift run --package-path Examples Example-3D-Phone-PhoneTouches`, then play the
   pad with both hands and every finger lands on the Mac's canvas, each tap ringing
   out where it fell. For **Sketch** the sketch asks for the mode itself:
   `swift run --package-path Examples Example-3D-Phone-PhoneCanvas`, and the phone's
   screen turns into the Mac's canvas; paint with a finger and tilt the phone to
   pour it. The arrow in the top corner leaves the full screen. For the phone as a
   viewfinder: `swift run --package-path Examples Example-3D-Phone-PhoneViewfinder`
   asks for **Room** mode and the screen together; move the phone slowly until it
   finds a floor or a table, then tap the screen to stand a stack of blocks there.
   With **Hear** switched
   on beside any mode:
   `swift run --package-path Examples Example-3D-Phone-PhoneSounds`, then clap, talk,
   or knock, and each sound the phone names rings out on the Mac's canvas as it
   starts. With **Air** on, lifting the phone off the table moves the gauge in that
   same touch sketch. Before tracking begins, the
   gravity readout proves the USB wire is alive (tilt the phone and it moves), and
   the light row reads the room's brightness and color in every ARKit mode.

## Notes

- ARKit's body skeleton is ~91 joints addressed by string name; `ARStreamer`
  maps a practical subset onto `PhoneJoint`. On the first tracked body it logs the
  device's real joint-name list (visible by running the binary directly, not under
  `open`, since NSLogs are privacy-redacted), so the mapping can be tuned against the
  device if a name doesn't resolve.
- The face stream (`FaceStreamer`) carries the deforming mesh in face-local space,
  the 52 blendshapes positionally in `PhoneBlendShape` order, and the head pose. Face
  tracking needs a TrueDepth front camera (Face ID devices).
- The depth stream (`DepthStreamer`) runs `ARWorldTrackingConfiguration` with scene
  depth (smoothed where supported) and sends the LiDAR depth map, a JPEG color image,
  the intrinsics scaled to the depth grid, per-pixel confidence, and the camera's
  6DoF transform. Scene depth needs a **LiDAR** sensor (Pro-tier iPhones); the World
  segment reports it unsupported otherwise. The Mac decodes it into a core `RGBDFrame`.
- The selfie stream (`SelfieStreamer`) is the app's one non-ARKit sensor: the front
  camera through `AVCaptureSession`, the matte from Vision's person segmentation.
  The capture connection rotates buffers upright (so the wire's turn count is 0) and
  mirrors them like the front-camera preview; the matte is computed from the
  delivered buffer, so it can't misalign with the color.
- The hand stream (`HandStreamer`) runs `ARWorldTrackingConfiguration` with scene
  depth where the device has it, and Vision's hand-pose model over the captured
  frames on its own queue behind a drop-if-busy gate, so a slow pass skips frames
  instead of backing up the camera. The model is handed the device-hold orientation
  (it wants an upright picture) and its points return upright; the 3D lift maps each
  back onto the camera-native depth grid with the shared quarter-turn arithmetic,
  takes a median depth around the joint's pixel, unprojects through the depth-grid
  intrinsics, and stands the joint in the world with the camera pose. Without LiDAR
  the mode still runs and the hands stay 2D.
- The text stream (`TextStreamer`) follows the same pattern over Vision's text
  recognizer: its own queue, the drop-if-busy gate, the upright orientation handed
  to the request, and each line's four corners lifted through the shared depth
  arithmetic. A line lifts all four corners or none. It reads at the accurate
  recognition level, so a few finished readings arrive per second. Without LiDAR
  the lines stay 2D.
- The attention stream (`SaliencyStreamer`) follows the same pattern over Vision's
  attention model: its own queue, the drop-if-busy gate, and the upright
  orientation handed to the request, so the heat map and the region boxes come
  back upright and go onto the wire that way. Each region's *center* is lifted
  through the shared depth arithmetic (a box's corners land on the background, so
  only the center is worth standing in the room). The color frame rides beside the
  heat camera-native, with the turn count that stands it up on the Mac. Without
  LiDAR the mode still runs and the regions stay 2D.
- The marker stream (`MarkerStreamer`) hands ARKit a library of reference pictures
  and scanned objects and reads back the anchors it finds. The library is the app's
  own Documents folder (`UIFileSharingEnabled`, so it appears in Finder and Files),
  read at mode start and on the **Read the folder again** button. A picture needs a
  printed width, which no image file carries, so the file's name states it
  (`poster@30cm.png`, `card-50mm.jpg`, `plate 12in.heic`, `tile_0.4m.png`); the
  parser lives in the shared `PhoneWire` so a Mac test pins it, and a name that says
  nothing takes 15 cm and says so on the screen. Each reference is validated as it
  loads, so a picture with too little detail is named rather than looked for in vain.
  Sending is paced by what is happening: every frame while anything is followed, a
  few times a second while nothing is. A picture is *followed*; a scanned object is
  *found once* and holds its place, which is what an object anchor means.
- The wand stream (`WandStreamer`) is the one that reports the person rather than
  the room. It runs the cheapest ARKit session there is, plain world tracking with
  no plane detection and no scene depth, so any ARKit phone can be a wand, and it
  sends the camera pose once per frame with the thumb beside it. The screen is part
  of this sensor: the pad writes the press and the slide into the streamer, and the
  next camera frame carries them out, which keeps one message per frame rather than
  two streams the Mac would have to line up. The pose goes out **raw**, with the
  hold's quarter-turn count beside it, so the Mac stands the landscape axes upright
  through the shared `PhoneWire.wandFrame` and a wrong convention is fixed there
  rather than by reinstalling the app.
- The touch stream (`TouchStreamer`) is the one sensor here that is not a sensor:
  the glass is. Touch mode starts no session at all, which is what keeps the phone
  cool through a set. The pad is a plain `UIView` with multiple touches turned on,
  since SwiftUI's own gestures follow one finger; all four phases funnel into one
  report of the whole live set, and the streamer reconciles that set rather than
  following phases. Each finger gets a rising number that is never reused, so the
  Mac reads a number it has not seen as a landing and the wire carries no press
  flag. A screen that cannot weigh a press reports a maximum force of zero, which
  goes out as *nothing reported* rather than as zero.
- The air stream (`AirStreamer`) is `CMAltimeter` relative-altitude updates behind
  the **Air** switch, about one a second. CoreMotion's own units are the wire's
  (kilopascals and meters), so there is no conversion to get wrong in two places,
  and the altitude is relative to wherever the phone was when the switch went on.
- The room stream (`RoomStreamer`) runs `ARWorldTrackingConfiguration` with scene
  reconstruction and sends the room one anchor block at a time: vertices, normals,
  triangles, the anchor's placement, and one label per triangle. Two rules shape it.
  Each block's geometry is read **inside** the delegate callback, because ARKit owns
  those Metal buffers and nothing promises they outlive the call. And the **sending**
  is throttled rather than the reading, so a block waits its turn and none is dropped.
  Scene reconstruction needs a **LiDAR** sensor (Pro-tier iPhones).
- The skeleton/face cloud is in **model space** (root or face at the origin) and the
  depth cloud is camera-relative. World mode carries the per-frame camera pose, which
  is what fuses a sweep into one world cloud; the mesh blocks arrive in that same
  fixed world space.
