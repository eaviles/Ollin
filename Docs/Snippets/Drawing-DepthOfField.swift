// The names the depth-of-field page's prose establishes around its fragments.
// See Guide/AUTHORING.md, "The code in the prose".

import COllinShaders
import Foundation
import Ollin

// The two ends of the line the `SprayLine` listing builds, and its light.
let a = Vector3.zero
let b = Vector3(1, 0, 0)
let radiance = SIMD3<Double>(repeating: 1)

// The spray the page's listings set a lens and a scene on, the layer one of
// them draws an iris into, and the particle buffer the light style draws.
@MainActor var spray: LineSpray!
@MainActor var iris: RenderTarget!
@MainActor var samples: ComputeBuffer<OllinParticle>!
