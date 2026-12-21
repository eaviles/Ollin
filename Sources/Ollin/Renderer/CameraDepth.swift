import COllinShaders
import Metal

/// Which way a camera's depth buffer runs, in the words a pass needs: what it is
/// cleared to, which of two depths is in front, and which of a pixel's samples a
/// resolve keeps. The buffer holds 1 at the near plane and 0 at the far one
/// (`Camera3D.drawnProjection`). A shadow map is a light's depth, runs the other way,
/// and takes none of these.
enum CameraDepth {
    /// The far plane's depth, and the one a pixel nothing 3D drew to keeps.
    static let far = Double(OLLIN_DEPTH_FAR)
    /// Passes a fragment that is as near as what the buffer holds, or nearer.
    static let asNearOrNearer = MTLCompareFunction.greaterEqual
    /// Keeps the nearest of a pixel's samples, the front-most surface.
    static let nearest = MTLMultisampleDepthResolveFilter.max
}
