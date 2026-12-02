#if os(iOS) && !targetEnvironment(macCatalyst)

import Foundation
import ARKit
import simd

/// Reads the room's light off an ARKit frame and turns it into a `PhoneLightSample`.
///
/// Every mode that runs an ARKit session gets one of these (all of them but Selfie,
/// Touch, and Sketch, which run none), because every ARKit session estimates the
/// light and a sketch wants it whatever the phone is pointed at. A camera frame arrives sixty
/// times a second and the light in a room does not change nearly that fast, so this
/// sends a few times a second instead.
///
/// A world-facing session reports brightness and warmth. A face session reports an
/// `ARDirectionalLightEstimate` as well, which adds where the light comes from and
/// the spherical-harmonic description of it, because a face is a shape ARKit knows
/// well enough to read the shading on.
final class LightSampler {

    /// Fired (on the main thread) each time a reading is due.
    var onLight: ((PhoneLightSample) -> Void)?

    /// Fired (on the main thread) for every frame, before the light is judged.
    /// Every mode that runs an ARKit session reports each of its frames here
    /// before anything else, so this is also the one place a frame of any mode
    /// passes through: the camera's record is read from it, and a recording
    /// takes its picture from it.
    var onFrame: ((ARFrame) -> Void)?

    /// Fired (on the main thread) when the session says it failed, with why as
    /// a sentence. Every mode's session reports here for the same reason its
    /// frames do: this is the one object they all have.
    var onFailure: ((String) -> Void)?

    /// How often a reading goes out, in seconds.
    private let interval: TimeInterval = 0.2

    private var lastSent: TimeInterval = -.greatestFiniteMagnitude

    /// Report this frame's light, if one is due.
    func report(_ frame: ARFrame) {
        onFrame?(frame)
        guard let estimate = frame.lightEstimate else { return }
        guard frame.timestamp - lastSent >= interval else { return }
        lastSent = frame.timestamp

        var sample = PhoneLightSample(timestamp: frame.timestamp,
                                      ambientIntensity: Float(estimate.ambientIntensity),
                                      colorTemperature: Float(estimate.ambientColorTemperature))

        if let directional = estimate as? ARDirectionalLightEstimate {
            let d = directional.primaryLightDirection
            sample.hasDirection = true
            sample.direction = SIMD3<Float>(d.x, d.y, d.z)
            sample.directionalIntensity = Float(directional.primaryLightIntensity)
            sample.sphericalHarmonics = Self.floats(directional.sphericalHarmonicsCoefficients)
        }

        onLight?(sample)
    }

    /// The session failed. A session that fails delivers no more frames, so
    /// without this the screen would show a mode that looks alive and is not.
    func failed(_ error: Error) {
        onFailure?(Self.sentence(for: error))
    }

    /// Why a session failed, as a sentence someone holding the phone can act
    /// on. The cases ARKit names that have something to do about them are
    /// written out; any other is ARKit's own description.
    static func sentence(for error: Error) -> String {
        guard let failure = error as? ARError else { return error.localizedDescription }
        switch failure.code {
        case .cameraUnauthorized:
            return "Ollin Capture is not allowed to use the camera. "
                + "Allow it in Settings, under Privacy & Security, Camera."
        case .sensorUnavailable:
            return "The camera is not available. Another app may be using it."
        case .sensorFailed:
            return "The camera failed. Switch to another mode and back."
        case .unsupportedConfiguration:
            return "This phone cannot run this mode."
        case .worldTrackingFailed:
            return "Tracking failed. Switch to another mode and back."
        default:
            return failure.localizedDescription
        }
    }

    /// ARKit hands the coefficients over as raw bytes (27 floats, nine per color
    /// channel), so they are read back out as floats.
    private static func floats(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        out.withUnsafeMutableBytes { raw in
            _ = data.copyBytes(to: raw, count: count * MemoryLayout<Float>.size)
        }
        return out
    }
}

/// A streamer that reads the room's light beside whatever else it is capturing. The
/// app wires them all to the same handler, so the light keeps arriving through a
/// mode switch.
protocol LightReporting: AnyObject {
    var lightSampler: LightSampler { get }
}

#endif
