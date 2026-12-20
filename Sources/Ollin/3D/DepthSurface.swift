import Foundation
import simd

/// A flat surface found in a depth map: a wall, a floor, a table top, the face
/// of a box, fitted from the distances a depth camera measured.
///
/// A depth map is a distance for every sample of a grid. Where the scene is
/// flat those samples lie on one plane, and the plane can be worked out from
/// them: start at a sample on the surface, fit a plane to its neighbors, take in
/// every sample around them that lies on that plane, fit again, and carry on
/// until nothing more joins. The answer is the plane the samples agree on, with
/// the outline of the patch they covered.
///
/// ```swift
/// if let frame = try? clip.frame(at: 0),
///    let wall = frame.surface(atColumn: 128, row: 96) {
///     withPlane(wall.plane) { drawBox(size: 0.2) }
/// }
/// ```
///
/// What the fit can and cannot say. It is one frame's reading, so the surface
/// is as steady as that frame's depth: thousands of samples on a wall settle the
/// plane to millimeters, a few dozen on a small face do not. The patch is what
/// the camera saw of the surface from where it stood, cut where something stood
/// in front, and its outline is drawn around all of it (a convex polygon). And
/// a gently curved surface reads as flat for as far as it stays inside the
/// tolerance.
public struct DepthSurface: Sendable {

    /// The surface. Its origin is the middle of the patch and it faces the
    /// camera that measured it. On an upright surface `x` runs to the right
    /// of someone facing it and `y` climbs it, as `Plane3` reads the room's up.
    public let plane: Plane3

    /// The patch's outline, in order around its edge: a convex polygon lying
    /// on the surface, counter-clockwise for someone facing its front.
    public let boundary: [Vector3]

    /// The size of the smallest box around the outline that is square to the
    /// surface's own `x` and `y`, in meters.
    public let width: Double
    public let height: Double

    /// How many samples of the depth map lie on the surface.
    public let sampleCount: Int

    /// How far those samples stand off the surface, as a root mean square, in
    /// meters: the depth's own noise when the surface is flat, and more when
    /// the fit is straining over something that is not.
    public let spread: Double
}

public extension RGBDFrame {

    /// The flat surface the scene shows at a sample of the depth map, grown
    /// from that sample over every neighbor that lies on the same plane.
    ///
    /// `column` and `row` count the depth map's own samples from its top left,
    /// and a place between two whole numbers is inside the sample before it.
    /// `pose` is where the camera stood, as a camera-to-world matrix, and the
    /// surface comes back in that world; left out, it comes back in the
    /// camera's own space (x right, y up, looking along -z). `tolerance` is how
    /// far a sample may stand off the surface and still count as on it, in
    /// meters, for a sample up to two meters away; it widens in proportion
    /// past that, as a depth camera's noise does. Samples under
    /// `minConfidence` take no part, when the frame carries confidence.
    ///
    /// Returns `nil` when the sample has no reading, or what surrounds it is
    /// not flat (an edge, a corner, foliage).
    func surface(atColumn column: Double, row: Double,
                 pose: simd_float4x4 = matrix_identity_float4x4,
                 tolerance: Double = 0.02,
                 minConfidence: DepthConfidence = .medium) -> DepthSurface? {
        DepthSurface.grown(depth: depth, confidence: confidence, width: depthWidth, height: depthHeight,
                           intrinsics: intrinsics, column: column, row: row, pose: pose,
                           tolerance: tolerance, minConfidence: minConfidence)
    }
}

extension DepthSurface {

    /// The fewest samples a surface is believed on.
    static let minSampleCount = 16

    /// How far a sample at `depth` meters may stand off the surface.
    private static func allowed(_ tolerance: Double, at depth: Double) -> Double {
        tolerance * max(1, depth / 2)
    }

    /// The surface at a sample of a depth map (see `RGBDFrame.surface`), from
    /// the map's own arrays, for a caller that holds no color picture.
    package static func grown(depth: [Float], confidence: [UInt8]?, width: Int, height: Int,
                              intrinsics: CameraIntrinsics, column: Double, row: Double,
                              pose: simd_float4x4, tolerance: Double,
                              minConfidence: DepthConfidence) -> DepthSurface? {
        guard width > 0, height > 0, tolerance > 0, tolerance.isFinite,
              column.isFinite, row.isFinite,
              intrinsics.fx != 0, intrinsics.fy != 0 else { return nil }
        let (cells, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, depth.count >= cells else { return nil }
        let floor = minConfidence.rawValue
        let confidence = confidence?.count == depth.count ? confidence : nil

        func isReading(_ index: Int) -> Bool {
            let d = depth[index]
            guard d > 0, d.isFinite else { return false }
            if let confidence, Int(confidence[index]) < floor { return false }
            return true
        }
        func point(_ index: Int) -> Vector3 {
            intrinsics.unproject(col: Double(index % width) + 0.5, row: Double(index / width) + 0.5,
                                 depth: Double(depth[index]))
        }

        // The sample named, or the nearest one around it with a reading.
        guard column >= -1, column <= Double(width), row >= -1, row <= Double(height) else { return nil }
        let c0 = min(width - 1, max(0, Int(column.rounded(.down))))
        let r0 = min(height - 1, max(0, Int(row.rounded(.down))))
        var seed: Int?
        search: for reach in 0...3 {
            var best = Int.max
            for dr in -reach...reach {
                for dc in -reach...reach where max(abs(dr), abs(dc)) == reach {
                    let c = c0 + dc, r = r0 + dr
                    guard c >= 0, c < width, r >= 0, r < height, isReading(r * width + c) else { continue }
                    let far = dr * dr + dc * dc
                    if far < best { best = far; seed = r * width + c }
                }
            }
            if seed != nil { break search }
        }
        guard let seed else { return nil }
        let seedPoint = point(seed)
        let seedColumn = seed % width, seedRow = seed / width

        // The samples around the seed, and the plane most of them agree on.
        // Every candidate passes through the seed and two of its neighbors, in
        // a fixed order, so the same map gives the same surface every time.
        let reach = 4
        var around: [Int] = []
        for dr in -reach...reach {
            for dc in -reach...reach {
                let c = seedColumn + dc, r = seedRow + dr
                guard c >= 0, c < width, r >= 0, r < height, isReading(r * width + c) else { continue }
                around.append(r * width + c)
            }
        }
        let aroundPoints = around.map(point)
        let near = allowed(tolerance, at: Double(depth[seed])) / 2
        var bestNormal: Vector3?
        var bestCount = 0
        let ring = aroundPoints.indices.filter { index in
            let dc = abs(around[index] % width - seedColumn), dr = abs(around[index] / width - seedRow)
            return max(dc, dr) == 2 || max(dc, dr) == reach
        }
        for first in ring.indices {
            for second in ring.indices where second > first {
                let normal = (aroundPoints[ring[first]] - seedPoint)
                    .cross(aroundPoints[ring[second]] - seedPoint)
                guard normal.lengthSquared > 1e-18 else { continue }
                let unit = normal.normalized
                var count = 0
                for candidate in aroundPoints where abs((candidate - seedPoint).dot(unit)) <= near { count += 1 }
                if count > bestCount { bestCount = count; bestNormal = unit }
            }
        }
        // Two fifths of what surrounds the seed has to agree: at an edge the
        // larger side carries it, and where three surfaces meet, or nothing
        // is flat, none does. The bar is also what keeps out the plane seen
        // edge-on, which holds every sample along one line of the map
        // whatever its depth (their lines of sight all lie in it): a line is
        // nine samples of the eighty-one.
        guard var normal = bestNormal, bestCount >= max(12, around.count * 2 / 5) else { return nil }
        var offset = seedPoint.dot(normal)

        // Grow. A sample joins when it lies on the plane as it stands, and the
        // plane is fitted again each time the patch is half as big again, so
        // the first few samples' noise does not steer the whole surface.
        var isMember = [Bool](repeating: false, count: cells)
        var members: [Int] = []
        var sums = Sums()
        var waiting: [Int] = []
        func join(_ index: Int, _ place: Vector3) {
            isMember[index] = true
            members.append(index)
            sums.add(place)
            waiting.append(index)
        }
        for (index, place) in zip(around, aroundPoints) where abs(place.dot(normal) - offset) <= near {
            join(index, place)
        }
        guard !members.isEmpty else { return nil }
        if let fitted = sums.plane(facing: normal) { (normal, offset) = fitted }
        var refitAt = members.count * 3 / 2 + 1
        var next = 0
        while next < waiting.count {
            let index = waiting[next]
            next += 1
            let c = index % width, r = index / width
            for (dc, dr) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let nc = c + dc, nr = r + dr
                guard nc >= 0, nc < width, nr >= 0, nr < height else { continue }
                let neighbor = nr * width + nc
                guard !isMember[neighbor], isReading(neighbor) else { continue }
                let place = point(neighbor)
                guard abs(place.dot(normal) - offset) <= allowed(tolerance, at: Double(depth[neighbor]))
                else { continue }
                join(neighbor, place)
                if members.count >= refitAt {
                    if let fitted = sums.plane(facing: normal) { (normal, offset) = fitted }
                    refitAt = members.count * 3 / 2 + 1
                }
            }
        }
        guard let last = sums.plane(facing: normal) else { return nil }
        (normal, offset) = last

        // The samples that lie on the plane the whole patch settled on.
        var kept: [Vector3] = []
        kept.reserveCapacity(members.count)
        var edge: [Vector3] = []
        var squares = 0.0
        for index in members {
            let place = point(index)
            let off = place.dot(normal) - offset
            guard abs(off) <= allowed(tolerance, at: Double(depth[index])) else {
                isMember[index] = false
                continue
            }
            kept.append(place)
            squares += off * off
        }
        guard kept.count >= minSampleCount else { return nil }
        // Only a sample on the patch's rim can be a corner of its outline.
        for index in members where isMember[index] {
            let c = index % width, r = index / width
            let inside = c > 0 && c < width - 1 && r > 0 && r < height - 1
                && isMember[index - 1] && isMember[index + 1]
                && isMember[index - width] && isMember[index + width]
            if !inside { edge.append(point(index)) }
        }

        // Into the world, facing the camera, with the room's up read off it.
        let world = simd_double4x4(
            SIMD4<Double>(pose.columns.0), SIMD4<Double>(pose.columns.1),
            SIMD4<Double>(pose.columns.2), SIMD4<Double>(pose.columns.3))
        func placed(_ p: Vector3) -> Vector3 {
            let v = world * SIMD4<Double>(p.x, p.y, p.z, 1)
            return Vector3(v.x, v.y, v.z)
        }
        func turned(_ d: Vector3) -> Vector3 {
            let v = world * SIMD4<Double>(d.x, d.y, d.z, 0)
            return Vector3(v.x, v.y, v.z)
        }
        var facing = turned(normal)
        guard facing.lengthSquared > 1e-18 else { return nil }
        facing = facing.normalized
        let middle = placed(sums.middle)
        let eye = placed(.zero)
        if (eye - middle).dot(facing) < 0 { facing = -facing }
        let rough = Plane3(origin: middle, normal: facing)

        // The outline, and the box around it in the surface's own directions.
        let flat = edge.map { rough.coordinates(of: placed($0)) }
        let hull = convexHull(of: flat)
        guard hull.count >= 3 else { return nil }
        var low = hull[0], high = hull[0]
        for corner in hull {
            low = Vector2(min(low.x, corner.x), min(low.y, corner.y))
            high = Vector2(max(high.x, corner.x), max(high.y, corner.y))
        }
        let plane = rough.moved(by: (low + high) / 2)
        // Counter-clockwise for someone facing the front.
        var area = 0.0
        for i in hull.indices {
            let a = hull[i], b = hull[(i + 1) % hull.count]
            area += a.x * b.y - b.x * a.y
        }
        let ordered = area < 0 ? Array(hull.reversed()) : hull
        return DepthSurface(plane: plane, boundary: ordered.map { rough.point(at: $0) },
                            width: high.x - low.x, height: high.y - low.y,
                            sampleCount: kept.count,
                            spread: (squares / Double(kept.count)).squareRoot())
    }

    /// The running sums a plane is fitted from, so a patch that grows is
    /// fitted again without visiting its samples again.
    private struct Sums {
        var count = 0.0
        var x = 0.0, y = 0.0, z = 0.0
        var xx = 0.0, xy = 0.0, xz = 0.0, yy = 0.0, yz = 0.0, zz = 0.0

        mutating func add(_ p: Vector3) {
            count += 1
            x += p.x; y += p.y; z += p.z
            xx += p.x * p.x; xy += p.x * p.y; xz += p.x * p.z
            yy += p.y * p.y; yz += p.y * p.z; zz += p.z * p.z
        }

        var middle: Vector3 { Vector3(x / count, y / count, z / count) }

        /// The plane nearest the samples added so far, as a unit normal on the
        /// side `facing` is on and its distance from the origin along it, or
        /// `nil` while the samples do not spread in two directions.
        func plane(facing: Vector3) -> (normal: Vector3, offset: Double)? {
            guard count >= 3 else { return nil }
            let m = middle
            let sxx = xx / count - m.x * m.x, sxy = xy / count - m.x * m.y, sxz = xz / count - m.x * m.z
            let syy = yy / count - m.y * m.y, syz = yz / count - m.y * m.z, szz = zz / count - m.z * m.z
            let scale = sxx + syy + szz
            guard scale > 1e-18,
                  var normal = Plane3.thinnestDirection(sxx / scale, sxy / scale, sxz / scale,
                                                        syy / scale, syz / scale, szz / scale)
            else { return nil }
            if normal.dot(facing) < 0 { normal = -normal }
            return (normal, m.dot(normal))
        }
    }
}
