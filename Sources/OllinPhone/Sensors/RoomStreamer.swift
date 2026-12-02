#if os(iOS) && !targetEnvironment(macCatalyst)

import Foundation
import ARKit
import simd

/// Runs ARKit world tracking over the rear camera and reports the room two ways at
/// once: the **surface** it reconstructs with the LiDAR, block by block, and the
/// **flat planes** it finds, one by one.
///
/// The two belong in one session because they must agree about where things are.
/// They share a world origin, a scan number, and a walk around the room, so a sketch
/// can draw the reconstructed floor and stand something on the floor plane and have
/// both land in the same place.
///
/// They differ in what they need. Reconstruction needs a LiDAR sensor (Pro-tier
/// iPhones); plane detection needs nothing but the camera. So the session starts
/// either way and adds reconstruction when the device has it, which is why this mode
/// is useful on a phone with no LiDAR at all.
///
/// ARKit does not hand over one mesh of the room. It divides the space into blocks,
/// reports each as its own anchor, and keeps improving a block as you look at it
/// again, so this streamer sends one block per message and the Mac keeps the newest
/// of each. Planes work the same way: one anchor each, growing as you look. A block
/// or a plane the session retires is sent as a removal notice.
///
/// Two rules shape the code. The mesh geometry is read **inside** the delegate
/// callback, because ARKit gives it as Metal buffers owned by the session and nothing
/// promises they outlive the call. And the **sending** is throttled rather than the
/// reading: a block changes far more often than it needs to travel, so each block
/// waits its turn in a queue and none is dropped.
///
/// `@unchecked Sendable`: every member is touched on the main thread only. ARKit
/// delivers its delegate callbacks there, and the flush timer runs on the main run
/// loop, which is what the annotation is asserting.
final class RoomStreamer: NSObject, ARSessionDelegate, LightReporting, @unchecked Sendable {

    /// Fired (on the main thread) for each block that goes out, including removals.
    var onChunk: ((PhoneSceneMeshSample) -> Void)?

    /// Fired (on the main thread) for each flat surface that goes out, including
    /// removals.
    var onPlane: ((PhonePlaneSample) -> Void)?

    /// Fired when a block is too big to carry in one payload, so the app can say so
    /// rather than dropping it in silence. Carries the running count.
    var onOversized: ((Int) -> Void)?

    let lightSampler = LightSampler()

    /// Whether this device can reconstruct the room surface. Plane detection runs
    /// without it, so the mode itself is always available.
    var canReconstruct: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
            || ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    /// How often the queues are emptied a little, and how many of each go out each
    /// time. Together they cap the wire at 15 blocks and 20 surfaces a second, which
    /// keeps up with a walking scan without flooding the Mac.
    private let flushInterval = 0.2
    private let chunksPerFlush = 3
    private let planesPerFlush = 4

    private let session = ARSession()

    /// Blocks read but not yet sent: the newest reading of each, plus the order they
    /// became due, so a block that stops changing still gets its turn.
    private var pending: [UUID: PhoneSceneMeshSample] = [:]
    private var queue: [UUID] = []

    /// The same, for the flat surfaces. They are far smaller than a block, but a
    /// growing plane is reported again on almost every frame, so it is worth the
    /// same treatment.
    private var pendingPlanes: [UUID: PhonePlaneSample] = [:]
    private var planeQueue: [UUID] = []

    private var flushTimer: Timer?

    /// The latest frame's clock and tracking state, kept so a block carries the same
    /// timestamp the other payloads do. An anchor has no clock of its own.
    private var frameTime: TimeInterval = 0
    private var tracking = false
    private var oversized = 0

    /// Which run of the scanner these blocks and surfaces belong to. Starting the
    /// session resets the world origin, so a fresh number is what tells the Mac to
    /// drop the room it was holding instead of mixing two coordinate spaces.
    private var scan: UInt32 = 0

    func start() {
        scan = UInt32.random(in: 1 ... .max)
        session.delegate = self
        let config = ARWorldTrackingConfiguration()
        // Flat surfaces cost nothing extra and work on any device.
        config.planeDetection = [.horizontal, .vertical]
        // Classification is the point of the reconstruction (a floor a sketch can
        // find), so take it when the device offers it and fall back to bare geometry.
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        session.run(config, options: [.resetTracking, .removeExistingAnchors])

        flushTimer?.invalidate()
        let timer = Timer(timeInterval: flushInterval, repeats: true) { [weak self] _ in
            self?.flush()
        }
        RunLoop.main.add(timer, forMode: .common)
        flushTimer = timer
    }

    func stop() {
        session.pause()
        flushTimer?.invalidate()
        flushTimer = nil
        pending.removeAll()
        queue.removeAll()
        pendingPlanes.removeAll()
        planeQueue.removeAll()
        oversized = 0
    }

    /// Report the whole room again: every block and every surface the session
    /// holds now goes back in line. A recording asks for this when it starts,
    /// since the room built before it began is not in its file otherwise.
    func resend() {
        guard let anchors = session.currentFrame?.anchors else { return }
        read(anchors)
    }

    // MARK: ARSessionDelegate

    /// A session that fails stops delivering frames and says so only here.
    func session(_ session: ARSession, didFailWithError error: Error) {
        lightSampler.failed(error)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        frameTime = frame.timestamp
        if case .normal = frame.camera.trackingState { tracking = true } else { tracking = false }
        lightSampler.report(frame)
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { read(anchors) }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { read(anchors) }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        for anchor in anchors {
            // A retirement is a few bytes, so it goes straight out, and it drops any
            // reading of the same thing still waiting in the queue.
            if let mesh = anchor as? ARMeshAnchor {
                pending.removeValue(forKey: mesh.identifier)
                queue.removeAll { $0 == mesh.identifier }
                onChunk?(PhoneSceneMeshSample(isTracked: tracking, timestamp: frameTime,
                                              id: mesh.identifier, scan: scan,
                                              isRemoved: true, transform: mesh.transform))
            } else if let plane = anchor as? ARPlaneAnchor {
                pendingPlanes.removeValue(forKey: plane.identifier)
                planeQueue.removeAll { $0 == plane.identifier }
                onPlane?(PhonePlaneSample(isTracked: tracking, timestamp: frameTime,
                                          id: plane.identifier, scan: scan,
                                          isRemoved: true, transform: plane.transform))
            }
        }
    }

    // MARK: Reading and sending

    /// Read every mesh block and flat surface in `anchors` now, while ARKit's buffers
    /// are certainly alive, and put each reading in its queue.
    private func read(_ anchors: [ARAnchor]) {
        for anchor in anchors {
            if let mesh = anchor as? ARMeshAnchor {
                guard let sample = sample(from: mesh) else { continue }
                // A block already waiting keeps its place in line and takes the newer
                // reading, so a busy block cannot push a quiet one down the queue.
                if pending.updateValue(sample, forKey: mesh.identifier) == nil {
                    queue.append(mesh.identifier)
                }
            } else if let plane = anchor as? ARPlaneAnchor {
                let sample = self.sample(from: plane)
                if pendingPlanes.updateValue(sample, forKey: plane.identifier) == nil {
                    planeQueue.append(plane.identifier)
                }
            }
        }
    }

    /// Send the next few blocks and surfaces in turn.
    private func flush() {
        var sent = 0
        while sent < chunksPerFlush, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let sample = pending.removeValue(forKey: id) else { continue }
            onChunk?(sample)
            sent += 1
        }
        var planesSent = 0
        while planesSent < planesPerFlush, !planeQueue.isEmpty {
            let id = planeQueue.removeFirst()
            guard let sample = pendingPlanes.removeValue(forKey: id) else { continue }
            onPlane?(sample)
            planesSent += 1
        }
    }

    /// One anchor read into a wire sample, or `nil` when it holds no triangles or is
    /// too big to carry.
    private func sample(from anchor: ARMeshAnchor) -> PhoneSceneMeshSample? {
        let geometry = anchor.geometry
        let vertices = Self.vectors(geometry.vertices)
        let normals = Self.vectors(geometry.normals)
        let indices = Self.indices(geometry.faces)
        let surfaces = Self.surfaces(geometry.classification)
        guard !vertices.isEmpty, indices.count >= 3 else { return nil }

        let size = PhoneWire.sceneMeshPayloadSize(vertexCount: vertices.count,
                                                  indexCount: indices.count,
                                                  surfaceCount: surfaces.count)
        guard size <= PhoneWire.maxPayloadBytes else {
            oversized += 1
            onOversized?(oversized)
            NSLog("Ollin capture: skipped a %d-vertex mesh block, %d bytes is over the payload limit",
                  vertices.count, size)
            return nil
        }

        return PhoneSceneMeshSample(isTracked: tracking, timestamp: frameTime,
                                    id: anchor.identifier, scan: scan, isRemoved: false,
                                    transform: anchor.transform, vertices: vertices,
                                    normals: normals, triangleIndices: indices,
                                    surfaces: surfaces)
    }

    /// One flat surface read into a wire sample: where it sits, how big it is, what
    /// ARKit thinks it is, and its outline.
    private func sample(from anchor: ARPlaneAnchor) -> PhonePlaneSample {
        let extent = anchor.planeExtent
        let boundary = anchor.geometry.boundaryVertices.map { SIMD3<Float>($0.x, $0.y, $0.z) }
        return PhonePlaneSample(isTracked: tracking, timestamp: frameTime,
                                id: anchor.identifier, scan: scan, isRemoved: false,
                                transform: anchor.transform, center: anchor.center,
                                width: extent.width, height: extent.height,
                                rotationOnYAxis: extent.rotationOnYAxis,
                                alignment: Self.alignment(anchor.alignment),
                                surface: Self.surface(anchor.classification),
                                boundary: boundary)
    }

    // MARK: Reading ARKit's buffers

    /// The three-float entries of a geometry source. Each entry is read as three
    /// separate floats and stepped by the source's own `stride`, because the buffer
    /// packs twelve bytes per entry while a `SIMD3<Float>` occupies sixteen, and
    /// reading it as one would run past the last entry.
    private static func vectors(_ source: ARGeometrySource) -> [SIMD3<Float>] {
        guard source.format == .float3, source.count > 0 else { return [] }
        let base = source.buffer.contents().advanced(by: source.offset)
        var out = [SIMD3<Float>](); out.reserveCapacity(source.count)
        for i in 0..<source.count {
            let entry = base.advanced(by: i * source.stride).assumingMemoryBound(to: Float.self)
            out.append(SIMD3<Float>(entry[0], entry[1], entry[2]))
        }
        return out
    }

    /// A triangle list from a geometry element, widened to the 32-bit indices the
    /// wire and the Mac's mesh both use.
    private static func indices(_ element: ARGeometryElement) -> [UInt32] {
        guard element.primitiveType == .triangle, element.indexCountPerPrimitive == 3,
              element.count > 0 else { return [] }
        let total = element.count * 3
        var out = [UInt32](); out.reserveCapacity(total)
        switch element.bytesPerIndex {
        case 4:
            let p = element.buffer.contents().assumingMemoryBound(to: UInt32.self)
            for i in 0..<total { out.append(p[i]) }
        case 2:
            let p = element.buffer.contents().assumingMemoryBound(to: UInt16.self)
            for i in 0..<total { out.append(UInt32(p[i])) }
        default:
            return []
        }
        return out
    }

    /// One label per triangle, mapped onto the wire's own names. A session running
    /// without classification has none, and the Mac then treats every triangle as
    /// unclassified.
    private static func surfaces(_ source: ARGeometrySource?) -> [PhoneSurface] {
        guard let source, source.format == .uchar, source.count > 0 else { return [] }
        let base = source.buffer.contents().advanced(by: source.offset)
        var out = [PhoneSurface](); out.reserveCapacity(source.count)
        for i in 0..<source.count {
            let raw = base.advanced(by: i * source.stride)
                .assumingMemoryBound(to: UInt8.self).pointee
            let label = ARMeshClassification(rawValue: Int(raw)) ?? ARMeshClassification.none
            out.append(surface(label))
        }
        return out
    }

    /// ARKit's label for a triangle, as the wire's own case. Mapped one by one rather
    /// than by raw value, so a change on either side is a compile error and not a
    /// silently wrong label.
    private static func surface(_ label: ARMeshClassification) -> PhoneSurface {
        switch label {
        case .none:    return .unclassified
        case .wall:    return .wall
        case .floor:   return .floor
        case .ceiling: return .ceiling
        case .table:   return .table
        case .seat:    return .seat
        case .window:  return .window
        case .door:    return .door
        @unknown default: return .unclassified
        }
    }

    /// ARKit's label for a whole flat surface, mapped case by case for the same
    /// reason. A surface it has not decided about carries a status saying why, which
    /// the Mac does not need: it reads as unclassified either way.
    private static func surface(_ label: ARPlaneAnchor.Classification) -> PhoneSurface {
        switch label {
        case .none:    return .unclassified
        case .wall:    return .wall
        case .floor:   return .floor
        case .ceiling: return .ceiling
        case .table:   return .table
        case .seat:    return .seat
        case .window:  return .window
        case .door:    return .door
        @unknown default: return .unclassified
        }
    }

    /// Which way a surface faces, mapped case by case for the same reason.
    private static func alignment(_ alignment: ARPlaneAnchor.Alignment) -> PhonePlaneAlignment {
        switch alignment {
        case .horizontal: return .horizontal
        case .vertical:   return .vertical
        @unknown default: return .horizontal
        }
    }
}

#endif
