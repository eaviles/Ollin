#if os(iOS) && !targetEnvironment(macCatalyst)

import Foundation
import ARKit
import simd

extension PhoneCameraSample {

    /// The camera's record for one ARKit frame: where the camera stood, what
    /// its lens was, whether the phone knew its place, and the turn that stands
    /// the picture upright for how the phone is held.
    ///
    /// `index` counts the camera's frames since whoever is counting began. The
    /// record is built here and nowhere else, so the cable, a recording, and a
    /// sketch running on the phone itself read one lens and one pose from a
    /// frame and cannot come to disagree about it.
    init(_ frame: ARFrame, index: UInt32, quarterTurnsCW: UInt8) {
        let camera = frame.camera
        let lens = camera.intrinsics
        let size = camera.imageResolution
        let tracked: Bool = if case .normal = camera.trackingState { true } else { false }
        self.init(isTracked: tracked, timestamp: frame.timestamp, frameIndex: index,
                  imageWidth: Int(size.width), imageHeight: Int(size.height),
                  fx: lens.columns.0.x, fy: lens.columns.1.y, cx: lens.columns.2.x, cy: lens.columns.2.y,
                  transform: camera.transform, quarterTurnsCW: quarterTurnsCW)
    }
}

#endif
