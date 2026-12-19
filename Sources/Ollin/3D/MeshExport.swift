import Foundation

/// The file formats a `Mesh` can be written as for fabrication.
///
/// All three carry triangles and nothing else: no uvs, no vertex colors, no
/// material. That is the point. What a printer builds is the surface, and
/// keeping the writers to geometry keeps what comes out of them honest.
public enum MeshFileFormat: Sendable, CaseIterable {

    /// Binary STL. A flat list of triangles with their normals, no shared
    /// vertices, no units. It is the format every slicer reads, and the largest
    /// of the three for the same mesh, since each triangle repeats its corners.
    case stl

    /// Wavefront OBJ. Text, shared vertices, no units. Reads everywhere, and
    /// stays editable by hand.
    case obj

    /// 3MF. A compressed package carrying real units and an explicitly manifold
    /// mesh, so the model arrives at the printer at the size you meant. The one
    /// to reach for when the mesh is going to be built.
    case threeMF

    /// The lowercase file extension this format is written with.
    public var fileExtension: String {
        switch self {
        case .stl: "stl"
        case .obj: "obj"
        case .threeMF: "3mf"
        }
    }

    /// The format a file extension names, or `nil` for one none of them use.
    /// Case-insensitive, and a leading dot is fine.
    public init?(fileExtension: String) {
        let ext = fileExtension.hasPrefix(".")
            ? String(fileExtension.dropFirst()).lowercased()
            : fileExtension.lowercased()
        switch ext {
        case "stl": self = .stl
        case "obj": self = .obj
        case "3mf": self = .threeMF
        default: return nil
        }
    }
}

/// The physical unit one model unit stands for when a mesh is written for
/// fabrication.
///
/// A `Mesh` carries bare numbers; a printer needs a size. The unit says how to
/// read those numbers, so a cube two units across is 2 mm or 2 cm depending on
/// what you declare. Only 3MF records it in the file. STL and OBJ have nowhere
/// to put it, and are read as millimeters by nearly everything, which is why
/// that is the default here.
///
/// Scaling is a separate step, and `normalized(scale:)` is the tool: it
/// recenters the mesh on the origin (where a build platform wants it) and fits
/// its longest side to the size you ask for.
///
/// ```swift
/// sculpture.normalized(scale: 60).write(to: "sculpture.3mf")   // 60 mm across
/// ```
public enum ModelUnit: String, Sendable, CaseIterable {
    case micron, millimeter, centimeter, inch, foot, meter

    /// How many millimeters one of these is, so a check can report a physical
    /// size whatever unit the mesh is declared in.
    public var millimeters: Double {
        switch self {
        case .micron: 0.001
        case .millimeter: 1
        case .centimeter: 10
        case .inch: 25.4
        case .foot: 304.8
        case .meter: 1000
        }
    }
}

/// Which axis points up in the written file.
///
/// Ollin's world is y-up, and fabrication is z-up: a build platform is the xy
/// plane and height is z. So the writers rotate the mesh a quarter turn about x
/// on the way out by default, and a model that stood upright in the sketch
/// stands upright on the platform. `.y` writes the coordinates untouched, for
/// when a mesh is headed back into a graphics tool rather than onto a printer.
public enum UpAxis: Sendable {
    /// Ollin's own orientation, written verbatim.
    case y
    /// The fabrication convention: the mesh is rotated so its y becomes z.
    case z
}

// MARK: - Writing

public extension Mesh {

    /// This mesh encoded in `format`, ready to write or hand on. Returns `nil`
    /// only for a mesh with no triangles left to write.
    ///
    /// The mesh is prepared the same way for every format: coincident vertices
    /// are merged into one connected surface, degenerate triangles are dropped,
    /// the winding is settled against the mesh's own normals, and the whole
    /// thing is turned z-up unless you ask otherwise. See `write(to:)` for what
    /// each of those is for.
    func data(as format: MeshFileFormat, unit: ModelUnit = .millimeter,
              upAxis: UpAxis = .z) -> Data? {
        FabricationMesh(self, upAxis: upAxis)?.data(as: format, unit: unit)
    }

    /// Write this mesh to `url` for fabrication, in the format its extension
    /// names (`.stl`, `.obj`, `.3mf`) or the one you pass.
    ///
    /// Four things happen to the geometry on the way out, each of which a mesh
    /// coming from a sketch needs:
    ///
    /// - **Vertices are merged.** A mesh lays a corner twice at a hard edge or a
    ///   seam, and a faceted solid shares none between its faces. A slicer
    ///   reading that sees a crack along every such edge rather than a solid,
    ///   so the writers merge coincident corners first.
    /// - **Faces of no area are taken out.** A triangle with its corners in a
    ///   line has no side to be on, so the faces around it are joined up across
    ///   it. A triangle with a corner that is missing or is not a number is left
    ///   out.
    /// - **The winding is settled against the mesh's own normals,** one separate
    ///   piece at a time. A surface can be shaded from one side and wound from
    ///   the other, and the writers believe the normals, since that is the side
    ///   you saw when you made it. A piece whose normals say nothing falls back
    ///   to its signed volume: a closed surface enclosing a negative volume is
    ///   inside out.
    /// - **The mesh is turned z-up**, so it stands on the build platform the way
    ///   it stood in the sketch. Pass `upAxis: .y` to leave it alone.
    ///
    /// Size is yours to set, and `normalized(scale:)` is how: it centers the
    /// mesh and fits its longest side, so `normalized(scale: 60)` written as
    /// millimeters prints 60 mm across.
    ///
    /// ```swift
    /// let sculpture = blobs.mesh(resolution: 96)
    /// try sculpture.normalized(scale: 60).write(to: "sculpture.3mf")
    /// ```
    ///
    /// Throws an `unwritable` `FileError` for a format the extension does not
    /// name, a mesh with no triangles, or a file the system would not write.
    /// A mesh a printer will refuse (one with holes, or wound inconsistently)
    /// is still written, with a note on standard error saying so.
    /// `printCheck()` is the same examination if you would rather ask before
    /// writing.
    func write(to url: URL, as format: MeshFileFormat? = nil,
               unit: ModelUnit = .millimeter, upAxis: UpAxis = .z) throws {
        guard let format = format ?? MeshFileFormat(fileExtension: url.pathExtension) else {
            throw FileError.unwritable(url, "no mesh format by that extension; use .stl, .obj, or .3mf, or pass one")
        }
        guard let prepared = FabricationMesh(self, upAxis: upAxis) else {
            throw FileError.unwritable(url, "the mesh has no triangles to write")
        }
        let data = prepared.data(as: format, unit: unit)
        let check = MeshPrintCheck(prepared)
        if !check.isPrintable {
            FileHandle.standardError.write(Data(("Ollin: writing '\(url.lastPathComponent)', which a printer "
                + "may refuse: \(check.problems.joined(separator: "; ")).\n").utf8))
        }
        do {
            try data.write(to: url)
        } catch {
            throw FileError.unwritable(url, error.localizedDescription)
        }
    }

    /// Write this mesh to a file `path`. Sugar over `write(to:)`.
    func write(to path: String, as format: MeshFileFormat? = nil,
               unit: ModelUnit = .millimeter, upAxis: UpAxis = .z) throws {
        try write(to: URL(fileURLWithPath: path), as: format, unit: unit, upAxis: upAxis)
    }
}

public extension Sketch {

    /// Write `mesh` to a file for fabrication, in the format the extension names
    /// (`.stl`, `.obj`, `.3mf`). Sugar over `Mesh.write(to:)`, the writing
    /// counterpart of `loadMesh`.
    ///
    /// ```swift
    /// try saveMesh(sculpture.normalized(scale: 60), to: "sculpture.3mf")
    /// ```
    func saveMesh(_ mesh: Mesh, to path: String, as format: MeshFileFormat? = nil,
                  unit: ModelUnit = .millimeter, upAxis: UpAxis = .z) throws {
        try mesh.write(to: path, as: format, unit: unit, upAxis: upAxis)
    }
}

// MARK: - The prepared mesh

/// A mesh put in the shape a fabrication file wants: welded into one connected
/// surface, faces of no area gone, each piece wound outward, and the whole
/// oriented for the platform.
///
/// All three writers share it, so an STL and a 3MF of the same mesh describe the
/// same solid rather than each format's own idea of it.
struct FabricationMesh {

    /// Distinct vertex positions, already in the written orientation.
    let positions: [Vector3]
    /// Triangle corners as indices into `positions`, three per triangle.
    let indices: [UInt32]
    /// The separate pieces of the surface, as they are written.
    let pieces: [Piece]
    /// How many of the mesh's triangles were no faces: no area, a corner that is
    /// not there, or one that is not a number.
    let faultCount: Int
    /// How many triangles of no area are still among `indices`, since the faces
    /// beside them leave no way to take them out.
    let flatFaceCount: Int

    var triangleCount: Int { indices.count / 3 }

    /// One connected piece of the surface: the triangles that reach each other
    /// across an edge two of them share.
    struct Piece {
        /// The piece's triangles, by their place in the list.
        var triangles: [Int]
        /// Whether the piece closes and its faces agree on which side is out,
        /// so the volume it encloses means something.
        var isSolid: Bool
        /// The volume the piece encloses, below zero when it is wound inward.
        var volume: Double
        /// The piece this one sits inside, by index, or `nil`.
        var inside: Int?
        var bounds: Box3

        /// Whether the piece closes round nothing: a sheet and its own back.
        var isFlat: Bool {
            let d = bounds.size.length
            return isSolid && abs(volume) <= 1e-12 * d * d * d
        }
        /// Whether a printer would find the space around this piece rather than
        /// the piece: wound inward, and not the wall of a hollow in another.
        var isInward: Bool { isSolid && !isFlat && volume < 0 && inside == nil }
    }

    /// Prepare `mesh`, or fail if nothing survives (no triangles, or every one
    /// of them degenerate).
    init?(_ mesh: Mesh, upAxis: UpAxis) {
        // Only what a face stands on counts: a stray vertex far away would
        // otherwise set the size everything is merged and measured by.
        let used = FabricationMesh.standing(mesh)
        let welded = used.welded()
        guard welded.indices.count >= 3 else { return nil }

        // The faces of no area go first: one along an edge would hide that the
        // piece it lies on closes.
        var (whole, faces, faults, left) = FabricationMesh.withoutFlatFaces(welded.indices, positions: welded.positions)
        guard whole.count >= 3 else { return nil }
        FabricationMesh.faceOutward(&whole, faces: faces, of: used, welded: welded)

        let (kept, indices) = FabricationMesh.compacted(whole, of: welded.positions.count)
        var positions = kept.map { welded.positions[$0] }
        if upAxis == .z {
            // A quarter turn about x: y becomes up, z becomes depth. It is a
            // rotation, so winding and normals come through untouched.
            positions = positions.map { Vector3($0.x, -$0.z, $0.y) }
        }

        self.positions = positions
        self.indices = indices
        self.pieces = FabricationMesh.pieces(positions: positions, indices: indices)
        self.faultCount = mesh.indices.count / 3 - welded.indices.count / 3 + max(faults - left, 0)
        self.flatFaceCount = left
    }

    /// The mesh's triangles whose corners are all there, all numbers, and in
    /// three places, over the vertices they use.
    private static func standing(_ mesh: Mesh) -> Mesh {
        let sound = mesh.positions.map { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
        let corners = mesh.wholeIndices
        var kept: [UInt32] = []
        kept.reserveCapacity(corners.count)
        for t in stride(from: 0, to: corners.count, by: 3) {
            let a = Int(corners[t]), b = Int(corners[t + 1]), c = Int(corners[t + 2])
            guard sound[a], sound[b], sound[c], mesh.positions[a] != mesh.positions[b],
                  mesh.positions[b] != mesh.positions[c], mesh.positions[c] != mesh.positions[a] else { continue }
            kept.append(corners[t]); kept.append(corners[t + 1]); kept.append(corners[t + 2])
        }
        let (vertices, indices) = compacted(kept, of: mesh.positions.count)
        let hasNormals = mesh.normals.count == mesh.positions.count
        return Mesh(positions: vertices.map { mesh.positions[$0] },
                    normals: hasNormals ? vertices.map { mesh.normals[$0] } : [], indices: indices)
    }

    /// The vertices, of `count`, that a triangle uses, in their own order, and
    /// the triangles over those alone.
    private static func compacted(_ indices: [UInt32], of count: Int) -> (vertices: [Int], indices: [UInt32]) {
        var place = [UInt32?](repeating: nil, count: count)
        for i in indices { place[Int(i)] = 0 }
        var vertices: [Int] = []
        for i in 0 ..< count where place[i] != nil {
            place[i] = UInt32(vertices.count)
            vertices.append(i)
        }
        return (vertices, indices.map { place[Int($0)]! })
    }

    // MARK: Which way each piece faces

    /// Turn each piece of the surface to face out, on its own evidence.
    ///
    /// A surface can be lit from one side and wound from the other (a part
    /// placed as a mirror image of itself ends up there), and the normals are
    /// the side that was seen, so they win. Agreement is summed over the whole
    /// piece weighted by triangle area, so a few noisy normals cannot outvote
    /// the body of it, and every triangle of a piece flips together or none
    /// does. One vote for the whole mesh would let a large part answer for a
    /// small one beside it that faces the other way.
    ///
    /// A piece whose normals say nothing (there are none, or they cancel, as
    /// one direction filled in for a whole part does) goes by its volume: a
    /// closed piece enclosing a negative one is inside out, which is the only
    /// other unambiguous reading, and whatever sits inside it turns with it, so
    /// a hollow stays one. A closed piece of negative volume inside another is
    /// such a hollow and is left alone, and so is an open piece.
    ///
    /// `faces` says which of the welded triangles each of `indices` lies on,
    /// whose normals speak for it.
    private static func faceOutward(_ indices: inout [UInt32], faces: [Int], of mesh: Mesh, welded: MeshWelding) {
        let pieces = pieces(positions: welded.positions, indices: indices)
        // Whether to turn each, or `nil` where its normals do not say.
        var turned = [Bool?](repeating: nil, count: pieces.count)
        if mesh.normals.count == mesh.positions.count {
            // The weld drops the triangles it collapses and keeps the rest in
            // order, so a walk over the mesh's own corners meets each of them
            // again with the normals it was authored with.
            var said: [Vector3] = []
            said.reserveCapacity(welded.indices.count / 3)
            let corners = mesh.indices
            for t in stride(from: 0, to: corners.count, by: 3) {
                let a = Int(corners[t]), b = Int(corners[t + 1]), c = Int(corners[t + 2])
                let wa = welded.remap[a], wb = welded.remap[b], wc = welded.remap[c]
                if wa == wb || wb == wc || wc == wa { continue }
                said.append(mesh.normals[a] + mesh.normals[b] + mesh.normals[c])
            }
            for (p, piece) in pieces.enumerated() {
                var agreement = 0.0, asked = 0.0
                for t in piece.triangles where said[faces[t]].lengthSquared > 0 {
                    // The face's own cross product is twice its area along its
                    // normal, so the sum is weighted by area as it stands.
                    let face = face(t, positions: welded.positions, indices: indices)
                    agreement += face.dot(said[faces[t]].normalized)
                    asked += face.length
                }
                if abs(agreement) > 1e-6 * asked { turned[p] = agreement < 0 }
            }
        }
        for p in pieces.indices where turned[p] == nil && pieces[p].inside == nil { turned[p] = pieces[p].isInward }
        for p in pieces.indices where turned[p] == nil { turned[p] = pieces[p].inside.flatMap { turned[$0] } ?? false }
        for (p, piece) in pieces.enumerated() where turned[p] == true {
            for t in piece.triangles { indices.swapAt(t * 3 + 1, t * 3 + 2) }
        }
    }

    /// The cross product of triangle `t`'s edges: twice its area, along the side
    /// its winding faces.
    private static func face(_ t: Int, positions: [Vector3], indices: [UInt32]) -> Vector3 {
        let a = positions[Int(indices[t * 3])]
        return (positions[Int(indices[t * 3 + 1])] - a).cross(positions[Int(indices[t * 3 + 2])] - a)
    }

    // MARK: Faces of no area

    /// The triangles with the ones whose corners stand in a line taken out:
    /// which of the triangles given each of them lies on, how many stood in a
    /// line, and how many still do.
    ///
    /// Such a face has no side to be on, and leaving it out alone would open the
    /// surface, since the two faces along its short edges meet the one along its
    /// long edge through it. So the face across the long edge is cut in two at
    /// the corner in the middle, and the two halves meet those neighbors
    /// directly. A face of no area on the rim of an open surface has nothing
    /// across its long edge and is dropped, and so is one that only hangs on an
    /// edge of the surface.
    ///
    /// The longest edge is cut first. Every face of no area left then spans no
    /// more than that edge, so the cut makes only shorter ones and no edge
    /// comes back, which is what ends the work however many of them lie along
    /// one line. A cut that would lay an edge the surface already has is not
    /// made: the two faces stand on both sides of it already.
    ///
    /// Two long runs of such faces lying along each other cross one another
    /// corner by corner, so the cuts are held at a number in proportion to the
    /// mesh, and what is left after them is counted rather than passed over.
    private static func withoutFlatFaces(_ indices: [UInt32], positions: [Vector3])
        -> (indices: [UInt32], faces: [Int], faults: Int, left: Int) {
        var triangles = stride(from: 0, to: indices.count, by: 3).map {
            SIMD3(indices[$0], indices[$0 + 1], indices[$0 + 2])
        }
        /// The triangle turned so its long edge runs from the third corner to
        /// the first, and that edge's squared length, when its corners stand in
        /// a line to the last few digits; `nil` for a real face, however thin.
        func flat(_ t: SIMD3<UInt32>) -> (corners: SIMD3<UInt32>, long: Double)? {
            let p = (positions[Int(t.x)], positions[Int(t.y)], positions[Int(t.z)])
            let xy = (p.1 - p.0).lengthSquared, yz = (p.2 - p.1).lengthSquared, zx = (p.0 - p.2).lengthSquared
            let long = max(xy, max(yz, zx))
            // Twice the area over the long edge is the face's height. Positions
            // carry rounding of their own size, not the edge's.
            let reach = max(p.0.length, max(p.1.length, p.2.length))
            let height = (p.1 - p.0).cross(p.2 - p.0).length / long.squareRoot()
            guard height <= 16 * .ulpOfOne * reach + 1e-12 * long.squareRoot() else { return nil }
            if long == zx { return (t, long) }
            return (long == xy ? SIMD3(t.y, t.z, t.x) : SIMD3(t.z, t.x, t.y), long)
        }
        var pending = EdgeHeap()
        var faults = 0
        for (t, corners) in triangles.enumerated() {
            guard let (_, long) = flat(corners) else { continue }
            pending.push((long, UInt64(t)))
            faults += 1
        }
        guard faults > 0 else { return (indices, Array(triangles.indices), 0, 0) }
        var lies = Array(triangles.indices)
        var cuts = 32 * triangles.count

        var sharing: [MeshEdge: [Int]] = [:]
        func edges(_ c: SIMD3<UInt32>) -> [MeshEdge] {
            [MeshEdge(Int(c.x), Int(c.y)), MeshEdge(Int(c.y), Int(c.z)), MeshEdge(Int(c.z), Int(c.x))]
        }
        for (t, c) in triangles.enumerated() { for edge in edges(c) { sharing[edge, default: []].append(t) } }
        func replace(_ t: Int, with corners: SIMD3<UInt32>?) {
            for edge in edges(triangles[t]) {
                sharing[edge]?.removeAll { $0 == t }
                if sharing[edge]?.isEmpty == true { sharing[edge] = nil }
            }
            guard let corners else { return }
            triangles[t] = corners
            for edge in edges(corners) { sharing[edge, default: []].append(t) }
        }
        var dropped = Set<Int>()
        while cuts > 0, let (length, key) = pending.pop() {
            let t = Int(key)
            // A face cut since it was listed waits under its new edge.
            guard !dropped.contains(t), let (c, long) = flat(triangles[t]), long == length else { continue }
            let users = sharing[MeshEdge(Int(c.z), Int(c.x))]!
            // Nothing across it, or a flap hanging on an edge others share.
            let hangs = users.count > 2 && sharing[MeshEdge(Int(c.x), Int(c.y))]!.count == 1
                && sharing[MeshEdge(Int(c.y), Int(c.z))]!.count == 1
            if users.count == 1 || hangs {
                replace(t, with: nil)
                dropped.insert(t)
                continue
            }
            guard users.count == 2 else { continue }
            let other = users[0] == t ? users[1] : users[0]
            // The neighbor runs the long edge the other way, first corner to
            // third, when the two agree on which side is out.
            let n = triangles[other]
            let tip: UInt32
            if n.x == c.x && n.y == c.z { tip = n.z } else if n.y == c.x && n.z == c.z { tip = n.x }
            else if n.z == c.x && n.x == c.z { tip = n.y } else { continue }
            guard tip != c.y, sharing[MeshEdge(Int(c.y), Int(tip)), default: []].isEmpty else { continue }
            replace(t, with: SIMD3(c.x, c.y, tip))
            replace(other, with: SIMD3(c.y, c.z, tip))
            lies[t] = lies[other]
            cuts -= 1
            for half in [t, other] {
                if let (_, next) = flat(triangles[half]), next < length { pending.push((next, UInt64(half))) }
            }
        }
        let kept = triangles.indices.filter { !dropped.contains($0) }
        return (kept.flatMap { [triangles[$0].x, triangles[$0].y, triangles[$0].z] }, kept.map { lies[$0] },
                faults, kept.count { flat(triangles[$0]) != nil })
    }

    // MARK: The pieces

    /// The separate pieces of a welded surface, in the order their first
    /// triangles come.
    static func pieces(positions: [Vector3], indices: [UInt32]) -> [Piece] {
        let count = indices.count / 3
        // Up to two triangles an edge joins, how many use it at all, and whether
        // the two of them run it opposite ways.
        struct Sides { var first: Int; var second: Int?; var uses = 1; var opposed = false; let up: Bool }
        var edges: [MeshEdge: Sides] = [:]
        edges.reserveCapacity(count * 3 / 2)
        for t in 0 ..< count {
            for c in 0 ..< 3 {
                let a = Int(indices[t * 3 + c]), b = Int(indices[t * 3 + (c + 1) % 3])
                let key = MeshEdge(a, b)
                if var sides = edges[key] {
                    if sides.second == nil { sides.second = t; sides.opposed = sides.up != (a < b) }
                    sides.uses += 1
                    edges[key] = sides
                } else {
                    edges[key] = Sides(first: t, up: a < b)
                }
            }
        }
        // Union by the edges exactly two triangles share. Where more meet, two
        // surfaces touch, and neither is part of the other.
        var parent = Array(0 ..< count)
        func root(_ t: Int) -> Int {
            var r = t
            while parent[r] != r { parent[r] = parent[parent[r]]; r = parent[r] }
            return r
        }
        for t in 0 ..< count {
            for c in 0 ..< 3 {
                let sides = edges[MeshEdge(Int(indices[t * 3 + c]), Int(indices[t * 3 + (c + 1) % 3]))]!
                guard sides.uses == 2, sides.first == t, let other = sides.second else { continue }
                let a = root(t), b = root(other)
                if a != b { parent[max(a, b)] = min(a, b) }
            }
        }
        var place = [Int?](repeating: nil, count: count)
        var pieces: [Piece] = []
        for t in 0 ..< count {
            let r = root(t)
            let p: Int
            if let known = place[r] { p = known } else {
                p = pieces.count
                place[r] = p
                let start = positions[Int(indices[t * 3])]
                pieces.append(Piece(triangles: [], isSolid: true, volume: 0, inside: nil,
                                    bounds: Box3(min: start, max: start)))
            }
            pieces[p].triangles.append(t)
            for c in 0 ..< 3 {
                let corner = positions[Int(indices[t * 3 + c])]
                pieces[p].bounds = pieces[p].bounds.union(Box3(min: corner, max: corner))
                let sides = edges[MeshEdge(Int(indices[t * 3 + c]), Int(indices[t * 3 + (c + 1) % 3]))]!
                if sides.uses != 2 || !sides.opposed { pieces[p].isSolid = false }
            }
        }
        for p in pieces.indices where pieces[p].isSolid {
            // Summed about the piece's own corner, so a small part far from the
            // origin does not lose its volume to rounding.
            let origin = pieces[p].bounds.min
            var total = 0.0
            for t in pieces[p].triangles {
                let a = positions[Int(indices[t * 3])] - origin
                let b = positions[Int(indices[t * 3 + 1])] - origin
                let c = positions[Int(indices[t * 3 + 2])] - origin
                total += a.dot(b.cross(c))
            }
            pieces[p].volume = total / 6
        }
        guard pieces.count > 1 else { return pieces }
        // What sits inside what: a piece whose box lies within another's, and
        // whose corners are inside its surface, the smallest that holds it
        // winning. One that reaches out of the other is no hollow in it but a
        // solid standing across it.
        let solid = pieces.indices.filter { pieces[$0].isSolid }
        let boxes = BoxTree(solid.map { pieces[$0].bounds })
        for p in solid {
            let within = boxes.holding(pieces[p].bounds).map { solid[$0] }.filter {
                $0 != p && abs(pieces[$0].volume) > abs(pieces[p].volume)
            }.sorted { abs(pieces[$0].volume) < abs(pieces[$1].volume) }
            guard !within.isEmpty else { continue }
            let probes = probes(of: pieces[p], positions: positions, indices: indices)
            pieces[p].inside = within.first { q in
                probes.allSatisfy { isInside($0, of: pieces[q], positions: positions, indices: indices) }
            }
        }
        // A piece inside one that is itself inside another belongs to the
        // outermost for the one question asked here: whose turn it takes.
        for p in pieces.indices {
            var outer = pieces[p].inside
            while let o = outer, let further = pieces[o].inside { outer = further }
            pieces[p].inside = outer
        }
        return pieces
    }

    /// The corners a piece is asked about: all of them when there are few, and
    /// otherwise the ones that reach furthest each way along the three axes with
    /// an even choice of the rest.
    private static func probes(of piece: Piece, positions: [Vector3], indices: [UInt32]) -> [Vector3] {
        var met = Set<UInt32>()
        var corners: [Vector3] = []
        for t in piece.triangles {
            for i in indices[t * 3 ..< t * 3 + 3] where met.insert(i).inserted { corners.append(positions[Int(i)]) }
        }
        guard corners.count > 32 else { return corners }
        var far = [Vector3](repeating: corners[0], count: 6)
        for p in corners {
            if p.x < far[0].x { far[0] = p }
            if p.x > far[1].x { far[1] = p }
            if p.y < far[2].y { far[2] = p }
            if p.y > far[3].y { far[3] = p }
            if p.z < far[4].z { far[4] = p }
            if p.z > far[5].z { far[5] = p }
        }
        return far + (0 ..< 26).map { corners[$0 * corners.count / 26] }
    }

    /// Whether `point` is inside a closed piece: the solid angle the piece's
    /// triangles cover as seen from there, which is all of the way round from
    /// inside, nothing from outside, and half from a place on a face.
    private static func isInside(_ point: Vector3, of piece: Piece, positions: [Vector3], indices: [UInt32]) -> Bool {
        var angle = 0.0
        for t in piece.triangles {
            let a = positions[Int(indices[t * 3])] - point
            let b = positions[Int(indices[t * 3 + 1])] - point
            let c = positions[Int(indices[t * 3 + 2])] - point
            let la = a.length, lb = b.length, lc = c.length
            angle += 2 * atan2(a.dot(b.cross(c)),
                               la * lb * lc + a.dot(b) * lc + b.dot(c) * la + c.dot(a) * lb)
        }
        return abs(angle) > 3 * .pi
    }

    /// The signed volume the triangles enclose, by the divergence theorem over
    /// the origin. Positive when the surface is wound outward, and meaningless
    /// unless it is closed.
    static func signedVolume(positions: [Vector3], indices: [UInt32]) -> Double {
        var total = 0.0
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = positions[Int(indices[t])]
            let b = positions[Int(indices[t + 1])]
            let c = positions[Int(indices[t + 2])]
            total += a.dot(b.cross(c))
        }
        return total / 6
    }
}

/// Boxes halved into a tree, so asking which of a great many hold a given one
/// looks at a few.
private struct BoxTree {
    private struct Node { var bounds: Box3; var items: Range<Int>; var children: (Int, Int)? }
    private let boxes: [Box3]
    private var order: [Int]
    private var nodes: [Node] = []

    init(_ boxes: [Box3]) {
        self.boxes = boxes
        order = Array(boxes.indices)
        guard !boxes.isEmpty else { return }
        nodes.append(Node(bounds: boxes[0], items: 0 ..< boxes.count))
        var next = 0
        while next < nodes.count {
            let items = nodes[next].items
            let bounds = order[items].dropFirst().reduce(boxes[order[items.lowerBound]]) { $0.union(boxes[$1]) }
            nodes[next].bounds = bounds
            if items.count > 4 {
                // Halved by count along the longest side, so the tree is as
                // shallow as it can be whatever the boxes are.
                let size = bounds.size
                func middle(_ i: Int) -> Double {
                    let sum = boxes[i].min + boxes[i].max
                    return size.x >= size.y && size.x >= size.z ? sum.x : (size.y >= size.z ? sum.y : sum.z)
                }
                order[items].sort { (middle($0), $0) < (middle($1), $1) }
                let half = items.lowerBound + items.count / 2
                nodes[next].children = (nodes.count, nodes.count + 1)
                nodes.append(Node(bounds: bounds, items: items.lowerBound ..< half))
                nodes.append(Node(bounds: bounds, items: half ..< items.upperBound))
            }
            next += 1
        }
    }

    /// The boxes `box` lies within, itself among them when it is one.
    func holding(_ box: Box3) -> [Int] {
        func holds(_ outer: Box3) -> Bool { outer.contains(box.min) && outer.contains(box.max) }
        var found: [Int] = []
        var waiting = nodes.isEmpty ? [] : [0]
        while let n = waiting.popLast() {
            guard holds(nodes[n].bounds) else { continue }
            if let (a, b) = nodes[n].children {
                waiting.append(a)
                waiting.append(b)
            } else {
                found += order[nodes[n].items].filter { holds(boxes[$0]) }
            }
        }
        return found.sorted()
    }
}

extension FabricationMesh {

    /// The prepared mesh encoded in `format`.
    func data(as format: MeshFileFormat, unit: ModelUnit) -> Data {
        switch format {
        case .stl: stlData()
        case .obj: objData()
        case .threeMF: threeMFData(unit: unit)
        }
    }
}

// MARK: - Binary STL

extension FabricationMesh {

    /// Binary STL: an 80-byte header, the triangle count, then 50 bytes per
    /// triangle holding a normal, three corners, and two spare bytes.
    func stlData() -> Data {
        var data = Data()
        data.reserveCapacity(84 + triangleCount * 50)

        // The header must not begin with "solid": a reader that sees that word
        // at the start of a file takes it for the text form and finds garbage.
        var header = Array("Ollin mesh export".utf8)
        header.append(contentsOf: [UInt8](repeating: 0, count: 80 - header.count))
        data.append(contentsOf: header)
        data.append(littleEndian: UInt32(triangleCount))

        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = positions[Int(indices[t])]
            let b = positions[Int(indices[t + 1])]
            let c = positions[Int(indices[t + 2])]
            let normal = (b - a).cross(c - a).normalized
            for v in [normal, a, b, c] {
                data.append(littleEndian: Float(v.x))
                data.append(littleEndian: Float(v.y))
                data.append(littleEndian: Float(v.z))
            }
            data.append(littleEndian: UInt16(0))   // attribute byte count
        }
        return data
    }
}

// MARK: - Wavefront OBJ

extension FabricationMesh {

    /// OBJ: vertices, then faces indexing them 1-based.
    ///
    /// Geometry only, no normals. Every consumer works them out from the
    /// triangles, and writing them would mean either giving a merged corner one
    /// averaged normal (rounding off the very edges the merge just joined) or
    /// unpicking the shared vertices that make the mesh a solid.
    func objData() -> Data {
        var text = "# Ollin mesh export\n"
        text.reserveCapacity(positions.count * 32 + triangleCount * 24)
        for p in positions {
            text += "v \(number(p.x)) \(number(p.y)) \(number(p.z))\n"
        }
        for t in stride(from: 0, to: indices.count, by: 3) {
            text += "f \(indices[t] + 1) \(indices[t + 1] + 1) \(indices[t + 2] + 1)\n"
        }
        return Data(text.utf8)
    }
}

// MARK: - 3MF

extension FabricationMesh {

    /// 3MF: a package holding the model as XML, plus the two files that say what
    /// the package is.
    ///
    /// The mesh has to be manifold and wound counter-clockwise seen from
    /// outside, which is what the welding and the winding pass upstream leave
    /// it as, and a triangle's three corners have to be distinct, which is what
    /// dropping degenerates leaves true.
    func threeMFData(unit: ModelUnit) -> Data {
        var model = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="\(unit.rawValue)" xml:lang="en-US" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
         <resources>
          <object id="1" type="model">
           <mesh>
            <vertices>

        """
        model.reserveCapacity(positions.count * 48 + triangleCount * 40)
        for p in positions {
            model += "     <vertex x=\"\(number(p.x))\" y=\"\(number(p.y))\" z=\"\(number(p.z))\"/>\n"
        }
        model += "    </vertices>\n    <triangles>\n"
        for t in stride(from: 0, to: indices.count, by: 3) {
            model += "     <triangle v1=\"\(indices[t])\" v2=\"\(indices[t + 1])\" v3=\"\(indices[t + 2])\"/>\n"
        }
        model += """
            </triangles>
           </mesh>
          </object>
         </resources>
         <build>
          <item objectid="1"/>
         </build>
        </model>

        """

        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
         <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
         <Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>
        </Types>

        """

        let rels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
         <Relationship Id="rel0" Target="/3D/3dmodel.model" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
        </Relationships>

        """

        return ZipWriter.package([
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("3D/3dmodel.model", Data(model.utf8)),
        ])
    }
}

// MARK: - Number formatting

/// A coordinate written plainly: no exponent, no trailing zeros, and anything
/// under a ten-thousandth of a unit called zero (a hundred nanometers at
/// millimeter scale, well past anything that can be built).
private func number(_ value: Double) -> String {
    guard value.isFinite, abs(value) >= 1e-4 else { return "0" }
    var text = String(format: "%.6f", value)
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text.isEmpty ? "0" : text
}

// MARK: - Byte helpers

private extension Data {
    mutating func append(littleEndian value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
    mutating func append(littleEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
    mutating func append(littleEndian value: Float) {
        Swift.withUnsafeBytes(of: value.bitPattern.littleEndian) { append(contentsOf: $0) }
    }
}
