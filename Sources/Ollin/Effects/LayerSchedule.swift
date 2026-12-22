import Foundation

/// The order a frame's layers are filled in.
///
/// A layer is filled after every layer it reads: a drawn layer after the layers
/// whose pictures its block draws, a filter after its input, a combine after
/// both of its layers. The order a sketch opened its blocks in decides nothing
/// but ties, so a layer opened first can draw the image of one opened after it
/// and show this frame's picture.
///
/// Among layers free to go, the order is by kind (generated patterns, ocean
/// fields, plain layers, feedback layers, accumulators, simulation fields,
/// then filters and combines) and, within a kind, the order the frame recorded
/// them in. A frame in which no layer reads a later one is filled in exactly
/// that order.
///
/// Layers that read each other have no order that satisfies both. The one of
/// them that comes first by the rule above is then filled before what it
/// reads is ready (`early`), and shows that layer as the frame before left
/// it: a frame late for a layer the sketch keeps and drew that frame, empty
/// for one made this frame or left alone the frame before. The layer that
/// goes early is always one of the circle. A layer that only reads the
/// circle waits for it like any other reader, and shows this frame's
/// picture. A loop is what `Feedback.previous` is for, and reading it waits
/// on nothing.
///
/// A plain layer that draws its own picture, or its own depth, inside its own
/// block is a circle of one (`selfReading`): there is nothing to wait for,
/// and it reads itself as the frame before left it. A feedback layer, an
/// accumulator, and a field that draw their own picture read storage they
/// keep from frame to frame, which is theirs to read.
///
/// A compute step that reads a layer runs after the layers. A layer that draws
/// the points such a step writes (a spray's points into its accumulator, a
/// particle system drawn into a layer) would then draw them as the step before
/// left them, so it is filled after the layers the step reads and the step runs
/// just ahead of it (`computeAhead`). The steps that run ahead are the ones the
/// draw depends on and no others: the last step recorded before the draw that
/// binds the points' buffer, and every waiting step before that one that binds
/// something one of them binds. A step recorded after the draw still follows
/// the layers, and so does a step that shares nothing with them, which keeps
/// the place it always had. Where the steps have no order (one reads the very
/// layer its points are drawn into, a trail the particles follow), or one
/// reads a picture no layer of this frame fills (a feedback layer's last
/// frame), they stay after the layers and the layer draws the points a step
/// behind. A plain layer a step reads and no block opened is filled empty, as
/// for any other reader.
struct LayerSchedule {
    /// Every layer the renderer fills this frame, each after the layers it reads.
    var order: [RenderTarget] = []
    /// The layers filled before a layer they read was ready, in fill order.
    var early: [RenderTarget] = []
    /// The plain layers that draw their own picture, or their own depth,
    /// inside their own block: each is a circle of one, and shows itself as
    /// the frame before left it.
    var selfReading: [RenderTarget] = []
    /// Whether a layer filled early reads a plain layer the sketch keeps: the
    /// one early read that shows, on this frame, a picture of the frame
    /// before in a plain layer's handle. A layer made this frame has no frame
    /// before and reads as empty, and a layer that keeps its own picture (a
    /// feedback layer) is carried by its own storage. What a page cannot
    /// replay is asked here, frame by frame; whether the frames before a
    /// still must render is asked of every circle (`Drawer.carriedPicture`),
    /// since a layer kept from its first use is made in the frame that first
    /// fills it.
    var readsAKeptLayerEarly = false
    /// Whether a plain layer the sketch keeps reads itself.
    var aKeptLayerReadsItself = false
    /// Whether a layer filled early reads a simulation field: the field's
    /// state as the frame before left it, which the field's own storage
    /// carries.
    var readsAFieldEarly = false
    /// The plain layers the frame reads and never opened a block on. They are in
    /// `order` too, and are filled empty: a layer holds what this frame drew
    /// into it, and this frame drew nothing.
    var unopened: [RenderTarget] = []
    /// The layers the frame reads that only the renderer fills (a filter's or a
    /// combine's result, a generated pattern) and that this frame did not ask
    /// for: kept from an earlier frame. They are in no order and hold nothing.
    var unmade: [RenderTarget] = []
    /// For a layer that draws points a layer-reading step writes: the frame's
    /// dispatches, by index and in the order recorded, that run just before
    /// the layer is filled. Every layer those dispatches read comes before it
    /// in `order`.
    var computeAhead: [ObjectIdentifier: [Int]] = [:]

    var isEmpty: Bool { order.isEmpty }

    /// One sentence for the sketch's author about the first result drawn on a
    /// frame that did not make it.
    var unmadeNote: String? {
        guard let first = unmade.first else { return nil }
        return "The frame draws \(first.fillDescription) kept from an earlier frame, and it draws nothing: the renderer makes a result for the frame that asks for it. Ask for it again each frame, or keep the picture in a feedback layer: withFeedback(kept) { _ in drawImage(result.image, 0, 0) }."
    }

    /// One sentence for the sketch's author about the first layer that draws
    /// its own picture.
    var selfNote: String? {
        guard let first = selfReading.first else { return nil }
        return "A layer draws its own picture inside its own block: \(first.fillDescription) shows itself as the frame before left it, and nothing when the frame before did not draw it. To carry a picture from one frame to the next on purpose, use a feedback layer: let trail = makeFeedback(), then withFeedback(trail) { previous in drawImage(previous, 0, 0) }."
    }

    /// One sentence for the sketch's author about the first layer filled early.
    var earlyNote: String? {
        guard let first = early.first else { return nil }
        return "Two layers draw each other's picture in one frame, so one of them is drawn before the other is ready: \(first.fillDescription) is drawn first here, and shows the other as the frame before left it (a frame late for a layer the sketch keeps and drew that frame, empty for one made this frame or left alone the frame before). To carry a picture from one frame to the next on purpose, read a feedback layer's `previous`."
    }
}

extension RenderTarget {
    /// Where this layer's kind falls among layers that are free to be filled.
    var fillRank: Int {
        switch origin {
        case .generator: return 0
        case .ocean: return 1
        case .geometry: return 2
        case .feedback: return 3
        case .accumulate: return 4
        case .simField: return 5
        case .filter, .combine: return 6
        }
    }

    /// What a note calls this layer.
    var fillDescription: String {
        let size = "\(width) by \(height)"
        switch origin {
        case .generator: return "a generated pattern (\(size))"
        case .ocean: return "an ocean field"
        case .geometry: return "a plain layer (\(size))"
        case .feedback: return "a feedback layer (\(size))"
        case .accumulate: return "an accumulator (\(size))"
        case .simField: return "a simulation field (\(size))"
        case .filter: return "a filter's result (\(size))"
        case .combine: return "a combine's result (\(size))"
        }
    }
}

extension MeshMaterial {
    /// Adds the layers this material reads as maps to `found`.
    func appendLayerPictures(to found: inout [RenderTarget]) {
        if let layer = texture?.layerTarget { found.append(layer) }
        if let layer = normalTexture?.layerTarget { found.append(layer) }
        if let layer = metallicRoughnessTexture?.layerTarget { found.append(layer) }
        if let layer = occlusionTexture?.layerTarget { found.append(layer) }
        if let layer = emissiveTexture?.layerTarget { found.append(layer) }
        if let layer = heightTexture?.layerTarget { found.append(layer) }
        if let layer = detailTexture?.layerTarget { found.append(layer) }
        if let layer = detailNormalTexture?.layerTarget { found.append(layer) }
    }

    /// Whether any of this material's maps is a layer's picture.
    var readsLayerPictures: Bool {
        var found: [RenderTarget] = []
        appendLayerPictures(to: &found)
        return !found.isEmpty
    }
}

extension GeometryBatch {
    /// The layers this run reads as pictures: the image it draws, the depth it
    /// is placed by, a mesh's picture, matcap, and maps, and for the replay of
    /// a kept batch, what the batch's own runs read.
    var layerPictures: [RenderTarget] {
        var found: [RenderTarget] = retained?.layerPictures ?? []
        if let layer = image?.layerTarget { found.append(layer) }
        if let layer = depthImage?.layerTarget { found.append(layer) }
        if let layer = matcap?.layerTarget { found.append(layer) }
        if let layer = picture?.layerTarget { found.append(layer) }
        material?.appendLayerPictures(to: &found)
        return found
    }
}

extension Drawer {
    /// Whether the frame has any layer to fill or to read, which is what there
    /// has to be before a fill order means anything. False for a frame that
    /// only draws on the canvas, which then never walks its runs.
    var hasLayerWork: Bool {
        !renderTargets.isEmpty || !filterOps.isEmpty || readsLayerPictures || environmentLayer != nil
            || firstLayerReadingDispatch < dispatches.endIndex
            || frameFilters.contains { !$0.layersRead.isEmpty }
    }

    /// The order this frame's layers are filled in (see `LayerSchedule`).
    ///
    /// Worked out once for a frame that has been drawn (`endFrame`), however
    /// many ask: the renderer asks as the frame opens and again where it fills
    /// the layers, and an export asks whether the frame carries a picture
    /// (`carriedPicture`). A frame that has been drawn is not recorded into
    /// again by any drive. A test that does add to one is worked out again
    /// when one of the frame's lists grew, which is all the key can tell: a
    /// change that leaves every list its size (the fed layer named again, a
    /// field's inputs replaced) is only seen while the frame is open.
    func layerSchedule() -> LayerSchedule {
        guard hasLayerWork else { return LayerSchedule() }
        guard !isFrameOpen else { return buildLayerSchedule() }
        let size = [frameSerial, batches.count, batchRebuilds, renderTargets.count, filterOps.count,
                    dispatches.count, frameFilters.count, environmentLayer == nil ? 0 : 1]
        if let kept = keptSchedule, kept.size == size { return kept.schedule }
        let schedule = buildLayerSchedule()
        keptSchedule = (size, schedule)
        return schedule
    }

    private func buildLayerSchedule() -> LayerSchedule {
        scheduleBuilds += 1
        var nodes = renderTargets + filterOps
        var index: [ObjectIdentifier: Int] = [:]
        for (i, node) in nodes.enumerated() { index[ObjectIdentifier(node)] = i }

        // What each surface's runs read. A run handed to no surface by a wipe
        // reads nothing; the canvas's runs matter only for the layers they read
        // that the frame never opened. Every read is also kept in the order the
        // frame recorded it, which is the order unopened layers join in: a
        // dictionary's own order changes from one run of the program to the next.
        var pictures: [ObjectIdentifier: [RenderTarget]] = [:]
        var readsAsRecorded: [RenderTarget] = []
        for batch in batches where batch.target !== wipedRuns {
            let read = batch.layerPictures
            guard !read.isEmpty else { continue }
            readsAsRecorded.append(contentsOf: read)
            if let target = batch.target {
                pictures[ObjectIdentifier(target), default: []].append(contentsOf: read)
            }
        }
        // A layer that lights the scene (`environment(.feed(layer))`) is read
        // like a picture: on a frame that drew nothing into it, it is filled
        // empty before the environment is baked from it, and lights nothing.
        if let fed = environmentLayer { readsAsRecorded.append(fed) }
        // A filter over the whole frame that reads a layer (a slit scan's
        // delay map) reads it like a picture: it runs after every layer, so
        // there is nothing to order, and a map the frame drew nothing into
        // is filled empty rather than read as its handle last left it.
        for filter in frameFilters { readsAsRecorded.append(contentsOf: filter.layersRead) }
        // A layer a compute step reads is read like a picture too: a plain one
        // no block opened this frame is filled empty before the step runs,
        // where the step would otherwise read whatever its texture last held.
        var stepReads: [RenderTarget] = []
        for step in dispatches {
            for texture in step.textures {
                if let layer = texture?.layerTarget { stepReads.append(layer) }
            }
        }
        func fieldInputs(of node: RenderTarget) -> [RenderTarget] {
            guard case let .simField(owner) = node.origin, let field = owner.layer else { return [] }
            return (field.modulation.map { [$0] } ?? []) + field.inputs
        }

        // A plain layer something reads and no block opened is filled empty.
        // Its clear color is a frame before's, since no block reset it.
        var unopened: [RenderTarget] = []
        func noteUnopened(_ read: RenderTarget) {
            // A layer's depth is read through its carrier, and stands for the layer.
            let layer = read.carrierOf ?? read
            guard layer.isPlainLayer, index[ObjectIdentifier(layer)] == nil else { return }
            layer.clearColor = .clear
            index[ObjectIdentifier(layer)] = nodes.count
            nodes.append(layer)
            unopened.append(layer)
        }
        for read in readsAsRecorded { noteUnopened(read) }
        for node in renderTargets + filterOps { for read in node.opInputs { noteUnopened(read) } }
        for read in stepReads { noteUnopened(read) }

        // A result something reads that this frame did not ask for.
        var unmade: [RenderTarget] = []
        func noteUnmade(_ read: RenderTarget) {
            guard !read.isCarrier, !read.takesDrawing, index[ObjectIdentifier(read)] == nil,
                  !unmade.contains(where: { $0 === read }) else { return }
            unmade.append(read)
        }
        for read in readsAsRecorded { noteUnmade(read) }
        for node in renderTargets + filterOps { for read in node.opInputs { noteUnmade(read) } }

        // The layer that fills what a read names: the layer itself, or the one
        // a carrier belongs to. A feedback layer's last frame has none, since it
        // is ready before the frame starts.
        var filler = index
        for (i, node) in nodes.enumerated() {
            if let depth = node.depthLayer { filler[ObjectIdentifier(depth)] = i }
            if let normals = node.normalLayer { filler[ObjectIdentifier(normals)] = i }
            if case let .accumulate(owner) = node.origin, let accumulator = owner.layer {
                filler[ObjectIdentifier(accumulator.meanLayer)] = i
                filler[ObjectIdentifier(accumulator.sumLayer)] = i
            }
        }

        var waitsOn = [[Int]](repeating: [], count: nodes.count)
        var selfReading: [RenderTarget] = []
        for (i, node) in nodes.enumerated() {
            var reads = node.opInputs + (pictures[ObjectIdentifier(node)] ?? [])
            // A field reads its modulation map and its kernel's extra layers
            // this frame when they are drawn layers; a filter's result among
            // them is read as the frame before left it, by the field's own
            // rule, so it is nothing to wait on.
            reads += fieldInputs(of: node).filter { read in
                filler[ObjectIdentifier(read)].map { nodes[$0].fillRank < 6 } ?? false
            }
            for read in reads {
                guard let from = filler[ObjectIdentifier(read)] else { continue }
                if from == i {
                    // A layer cannot wait on itself. A plain one reads its
                    // handle as the frame before left it; a layer that keeps
                    // its picture reads storage of its own.
                    if node.isPlainLayer, !selfReading.contains(where: { $0 === node }) {
                        selfReading.append(node)
                    }
                    continue
                }
                if !waitsOn[i].contains(from) { waitsOn[i].append(from) }
            }
        }

        // A layer that draws points a step wrote: the draw was recorded after
        // the step, so the step runs ahead of the layer, with every waiting
        // step before it that it depends on, and the layer waits on what those
        // steps read. Only a step that waits for a layer needs this (the others
        // run ahead of every layer already), and only a draw of particles or of
        // a point cloud carries the stamp.
        var stepsAhead: [Int: (steps: [Int], reads: [Int])] = [:]
        let firstWaiting = firstLayerReadingDispatch
        if firstWaiting < dispatches.endIndex {
            // What a step binds that another step may have written: its
            // buffers, and its textures that are not a layer's picture.
            func bound(by step: RecordedDispatch) -> [ObjectIdentifier] {
                var found: [ObjectIdentifier] = []
                for buffer in step.buffers { if let buffer { found.append(ObjectIdentifier(buffer)) } }
                for texture in step.textures {
                    if let shared = texture?.sharedStorage { found.append(ObjectIdentifier(shared)) }
                }
                return found
            }
            // The steps a draw depends on, for the step that wrote its points:
            // that step, and each waiting step before it that binds something
            // a step already among them binds. One walk backward finds them
            // all, since a step can only depend on the steps before it.
            var dependencies: [Int: [Int]] = [:]
            func steps(neededBy writer: Int) -> [Int] {
                if let known = dependencies[writer] { return known }
                var held = Set(bound(by: dispatches[writer]))
                var needed = [writer]
                var earlier = writer - 1
                while earlier >= firstWaiting {
                    let own = bound(by: dispatches[earlier])
                    if own.contains(where: held.contains) {
                        needed.append(earlier)
                        held.formUnion(own)
                    }
                    earlier -= 1
                }
                needed.reverse()
                dependencies[writer] = needed
                return needed
            }
            // The waiting steps that bind each buffer, in the order recorded,
            // so a draw finds the step that wrote its points without walking
            // the steps again.
            var binders: [ObjectIdentifier: [Int]] = [:]
            for step in firstWaiting ..< dispatches.endIndex {
                for buffer in dispatches[step].buffers {
                    if let buffer { binders[ObjectIdentifier(buffer), default: []].append(step) }
                }
            }
            var wanted: [Int: Set<Int>] = [:]
            for batch in batches where batch.target !== wipedRuns {
                guard let buffer = batch.particleBuffer, let recorded = batch.stepsBefore,
                      let target = batch.target, let node = index[ObjectIdentifier(target)],
                      recorded > firstWaiting,
                      let writer = binders[ObjectIdentifier(buffer)]?.last(where: { $0 < recorded })
                else { continue }
                wanted[node, default: []].formUnion(steps(neededBy: writer))
            }
            // Whether filling `from` already waits, directly or through other
            // layers, on `goal`. A walk over the waits, kept on a list.
            func waits(_ from: Int, on goal: Int) -> Bool {
                var pending = [from]
                var seen = [Bool](repeating: false, count: nodes.count)
                while let next = pending.popLast() {
                    if next == goal { return true }
                    guard !seen[next] else { continue }
                    seen[next] = true
                    pending.append(contentsOf: waitsOn[next])
                }
                return false
            }
            for node in wanted.keys.sorted() {
                guard let steps = wanted[node]?.sorted() else { continue }
                var reads: [Int] = []
                // A picture no layer of this frame fills (a feedback layer's
                // last frame, a result kept from an earlier one) has no place
                // in the order to wait for, so its steps stay after the layers.
                var everyReadIsFilled = true
                for step in steps {
                    for texture in dispatches[step].textures {
                        guard let layer = texture?.layerTarget else { continue }
                        guard let from = filler[ObjectIdentifier(layer)] else {
                            everyReadIsFilled = false
                            continue
                        }
                        if !reads.contains(from) { reads.append(from) }
                    }
                }
                // No order puts a step between a layer and itself.
                guard everyReadIsFilled, !reads.contains(where: { waits($0, on: node) }) else { continue }
                for from in reads where !waitsOn[node].contains(from) { waitsOn[node].append(from) }
                stepsAhead[node] = (steps, reads)
            }
        }

        // Lowest rank first among the layers with nothing left to wait on, the
        // recorded order within a rank; when every layer left waits on another,
        // some of them wait on each other, and the lowest of those goes early.
        // A layer that only waits on such a circle is never the one: filled
        // early it would show nothing of this frame, and the circle would
        // still be there to break.
        let ranked = nodes.indices.sorted {
            (nodes[$0].fillRank, $0) < (nodes[$1].fillRank, $1)
        }
        var filled = [Bool](repeating: false, count: nodes.count)
        // Whether `start` waits, through layers still to be filled, on itself.
        // A walk over the waits, kept on a list.
        func isOnACircle(_ start: Int) -> Bool {
            var pending = waitsOn[start].filter { !filled[$0] }
            var seen = [Bool](repeating: false, count: nodes.count)
            while let next = pending.popLast() {
                if next == start { return true }
                guard !seen[next] else { continue }
                seen[next] = true
                pending.append(contentsOf: waitsOn[next].filter { !filled[$0] })
            }
            return false
        }
        var schedule = LayerSchedule(selfReading: selfReading, unopened: unopened, unmade: unmade)
        // A layer made in an earlier frame is one the sketch keeps: its handle
        // can name what the frame before drew.
        func isKept(_ layer: RenderTarget) -> Bool { layer.isPlainLayer && layer.madeInFrame != frameSerial }
        schedule.aKeptLayerReadsItself = selfReading.contains(where: isKept)
        schedule.order.reserveCapacity(nodes.count)
        while schedule.order.count < nodes.count {
            let ready = ranked.first { i in !filled[i] && waitsOn[i].allSatisfy { filled[$0] } }
            let next = ready ?? ranked.first { !filled[$0] && isOnACircle($0) }
                ?? ranked.first { !filled[$0] }!
            if ready == nil {
                schedule.early.append(nodes[next])
                for read in waitsOn[next] where !filled[read] {
                    if isKept(nodes[read]) { schedule.readsAKeptLayerEarly = true }
                    if case .simField = nodes[read].origin { schedule.readsAFieldEarly = true }
                }
            }
            filled[next] = true
            schedule.order.append(nodes[next])
        }
        // A step runs ahead of its layer only where every layer it reads did
        // come first; a layer filled early by a loop elsewhere keeps the step
        // after the layers, where it reads this frame's pictures.
        var place = [Int](repeating: 0, count: nodes.count)
        for (position, layer) in schedule.order.enumerated() {
            if let node = index[ObjectIdentifier(layer)] { place[node] = position }
        }
        for (node, ahead) in stepsAhead where ahead.reads.allSatisfy({ place[$0] < place[node] }) {
            schedule.computeAhead[ObjectIdentifier(nodes[node])] = ahead.steps
        }
        return schedule
    }
}
