// The names Chapter 40's prose establishes around its fragments.
// See Guide/AUTHORING.md, "The code in the prose".
import OllinPhone

// The recording's device, the camera of the frame it stands on, and the wall
// the phone found.
@MainActor let device = PhoneDevice()
@MainActor let view = device.latestCamera!
@MainActor let wall = device.planes.largest(of: .wall)!

// Four places pinned on the wall, for the layer laid on them.
var pins: [Vector3] = []
