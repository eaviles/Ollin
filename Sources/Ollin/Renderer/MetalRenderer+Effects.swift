// MetalRenderer, the layered-effects half: resolving the deferred effect graph
// (render targets, filters, generators, combines, feedback, and sim fields) at
// render time, entirely GPU-resident. One extension of the renderer; the stored
// state it drives lives with the type in MetalRenderer.swift.

import Foundation
import Metal
import MetalKit
import simd
import CoreGraphics
import COllinShaders
import MetalPerformanceShaders   // tuned image kernels (Gaussian blur) behind the effect filters

extension OllinMaterial {
    /// Whether any of the PBR map-set gates the drawer packs are up, which is
    /// what routes a mesh batch to the surface-mapped pipeline: a
    /// metallic-roughness map, an occlusion map, an emissive map, a constant
    /// emissive factor (rgb with no map), the surface glowing in its own color
    /// (`emissiveIntensity`), a height map (parallax), a triplanar projection,
    /// or a detail-map pair.
    var usesSurfaceMaps: Bool {
        mrGate > 0 || occlusionStrength > 0 || emissive.w > 0
            || emissive.x > 0 || emissive.y > 0 || emissive.z > 0 || emissiveIntensity > 0
            || parallax > 0 || triplanar > 0 || detailScale > 0
    }
}

extension MetalRenderer {
    // MARK: Layered effects (render targets + filters)

    /// The frame's geometry buffers, bundled so the effect-target passes and the
    /// main pass draw from the same uploads.
    struct GeometryBuffers {
        var triangle: MTLBuffer?
        var sdf: MTLBuffer?
        var image: MTLBuffer?
        var glyph: MTLBuffer?
        var point: MTLBuffer?
        var mesh: MTLBuffer?
        var sdfGroup: MTLBuffer?
        var sdfNode: MTLBuffer?
        var sdf3DGroup: MTLBuffer?
        var sdf3DNode: MTLBuffer?
        var instancedMesh: MTLBuffer?
        var meshInstance: MTLBuffer?
        var line: MTLBuffer? = nil
    }

    /// Fill every effects layer this frame, ahead of the main pass: render each
    /// geometry target's tagged batches into its own texture, then run each filter
    /// op into its output texture. Each layer ends with `texture` set, so the main
    /// pass (and later filters) can sample it. A no-op when the frame used no
    /// targets, so the ordinary path is byte-identical. `pooled` reuses per-frame
    /// textures on the live ring; the headless paths allocate fresh and wait.
    /// Frame-scoped state for one encode drive: the user-shader error channel, the
    /// texture-pool cursors, and the same-frame repeat stamp. Called exactly once per
    /// drive (render / image / benchmark), ahead of every pass that acquires pooled
    /// textures or reads `statefulEncodeIsRepeat`: the GI probe update and the
    /// deferred reflection pass both do, and both may run on frames that use no
    /// effect layers, so this cannot live inside `encodeEffectTargets`'s early-out.
    func beginStatefulEncode(_ drawer: Drawer) {
        noteRun(of: drawer)
        // Reset the user-shader error state for this frame; any failing shader
        // sets it, and the host reads it afterward to drive the error overlay.
        currentUserShaderError = nil
        frameComputeUniforms = drawer.computeUniforms   // for user-shader ShaderInfo
        targetTexNext = 0
        filterTexNext = 0
        filterTexFree.removeAll(keepingCapacity: true)
        fieldTexNext = 0
        satTexNext = 0
        targetDepthNext = 0
        ssrOccurrenceThisFrame.removeAll(keepingCapacity: true)
        // A second encode of the same sketch frame (the frame-grab / Syphon off-screen
        // re-render) must not advance persistent state twice; see `lastStatefulEncode`.
        // The stamp is the drawer's own count of the frames it has begun, never
        // the sketch's frame count: a run started over counts from 1 again on
        // the same drawer, and its first frame would then read as a second
        // encode of the old run's, and step nothing.
        let stamp = (drawer: drawer.serial, frame: drawer.frameSerial)
        statefulEncodeIsRepeat = lastStatefulEncode?.drawer == stamp.drawer
            && lastStatefulEncode?.frame == stamp.frame
        if !statefulEncodeIsRepeat {
            lastStatefulEncode = stamp
            statefulEncodeSerial &+= 1
            accumulatorsClearedThisEncode.removeAll(keepingCapacity: true)
        }
        // A frame with no camera has no origin of its own, and what was kept waits
        // for the next one measured where it was: taken to the world's center and
        // back, a far place would lose its digits on the way.
        if drawer.camera3D != nil { measureKeptState(from: drawer.worldOrigin) }
        // A history the sketch let go of takes its ring with it. Here, since a
        // whole-frame filter can hold one on a frame that fills no layer.
        if layerHistorySlots.contains(where: { $0.value.owner == nil }) {
            layerHistorySlots = layerHistorySlots.filter { $0.value.owner != nil }
        }
    }

    /// Fill every layer the frame drew into or made from another, ahead of the
    /// canvas's own pass, which samples them.
    ///
    /// `shadows` is what the frame's shadow pass rendered, for the solids a layer
    /// holds: the maps and the cubes are in world space, so a layer looking from
    /// anywhere reads them, and the structure is there only in a frame where a
    /// caster traces (a pass handed one draws through the traced build of the
    /// lit fragments, which costs every pixel on a GPU that traces in software).
    func encodeEffectTargets(_ drawer: Drawer, into cb: MTLCommandBuffer,
                                     buffers: GeometryBuffers, pooled: Bool,
                                     gi: GIResolved? = nil,
                                     shadows: ShadowMaps = ShadowMaps()) {
        // A feedback layer's last frame is ready before the frame starts, so it
        // is resolved here, ahead of every pass and on a frame with no layer to
        // fill: a frame that leaves the layer alone reads the last block's
        // picture, where the carrier would otherwise still name the texture the
        // last block itself read.
        resolveFeedbackFronts()
        // An accumulator that was reset is empty from here on, for the same
        // reason: on a frame that adds no pass nothing later would say so.
        clearResetAccumulators(into: cb)
        // Every layer the frame fills, each after the layers it reads (the order
        // and its rules are `LayerSchedule`'s).
        let schedule = drawer.layerSchedule()
        if let note = schedule.unmadeNote { drawer.noteOnce(note) }
        guard !schedule.isEmpty || !drawer.frameFilters.isEmpty else {
            finishLayers(drawer, into: cb)
            return
        }
        if let note = schedule.earlyNote { drawer.noteOnce(note) }
        if let note = schedule.selfNote { drawer.noteOnce(note) }
        // A generator reads no input: a single fullscreen fragment pass into a
        // sampleable filter texture.
        func fillGenerator(_ target: RenderTarget, _ generator: Generator) {
            guard let out = acquireFilterTexture(width: target.pixelWidth,
                                                 height: target.pixelHeight, pooled: pooled) else { return }
            encodeGenerator(generator, output: out,
                            width: target.pixelWidth, height: target.pixelHeight,
                            scale: target.scale, into: cb)
            target.texture = out
        }
        // What the frame drew into a layer, laid into its color. Every layer that
        // takes drawing comes through here (a plain layer, a feedback layer, an
        // accumulator's pass, a field's marks), so each sorts its solids by
        // depth, clips, and holds a volume as the others do. `msaa` nil draws
        // into `color` alone with one sample and no depth: a pass of nothing
        // but light, which has no solid to sort behind.
        //
        // A layer that holds a 3D scene carries a depth attachment so its
        // solids z-test. The multisampled depth resolves (nearest sample) into
        // a buffer a later step can read, which is what comes back; a 2D layer
        // takes none of this. Nil when the pass could not be made.
        //
        // A layer keeps a depth too for a mark placed at one (`depth(at:)`,
        // `depth(_:)`) under a camera, with or without a solid beside it: the
        // canvas's rule, which keeps a depth under any camera. Read from what
        // the frame recorded, since a depth in force reaches a mark by more
        // routes than a setter (a state restored, a batch replayed).
        var holdsPlacedMarks = Set<ObjectIdentifier>()
        for batch in drawer.batches where batch.depth != nil {
            if let target = batch.target { holdsPlacedMarks.insert(ObjectIdentifier(target)) }
        }
        struct DrawnLayer { let depth: MTLTexture? }
        func drawLayer(_ target: RenderTarget, msaa: MTLTexture?, color: MTLTexture,
                       storage: MTLStorageMode, layerFormat: MTLPixelFormat? = nil,
                       caller: String) -> DrawnLayer? {
            let pw = target.pixelWidth, ph = target.pixelHeight
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = target.clearColor.mtlClearColor
            if let msaa {
                pass.colorAttachments[0].texture = msaa
                pass.colorAttachments[0].resolveTexture = color
                pass.colorAttachments[0].storeAction = .multisampleResolve
            } else {
                pass.colorAttachments[0].texture = color
                pass.colorAttachments[0].storeAction = .store
            }
            var depthResolve: MTLTexture? = nil
            let keepsDepth = target.needsDepth
                || (drawer.camera3D != nil && holdsPlacedMarks.contains(ObjectIdentifier(target)))
            if msaa != nil, keepsDepth,
               let depth = acquireTargetDepth(width: pw, height: ph, pooled: pooled, storage: storage) {
                pass.depthAttachment.texture = depth.msaa
                pass.depthAttachment.resolveTexture = depth.resolve
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.clearDepth = CameraDepth.far
                pass.depthAttachment.storeAction = .multisampleResolve
                pass.depthAttachment.depthResolveFilter = CameraDepth.nearest
                depthResolve = depth.resolve
            }
            // A clip pushed inside this layer gives its pass a stencil attachment.
            let passHasStencil = msaa != nil
                && attachClipStencil(to: pass, active: target.needsStencil,
                                     width: pw, height: ph, storage: storage)
            guard let enc = countedEncoder(cb, pass, caller: caller) else { return nil }
            // Geometry inside the block used canvas coordinates, so map by the logical
            // size; a fraction-res layer's smaller attachment just downsamples.
            encode(drawer, viewport: SIMD2(Float(target.width), Float(target.height)), into: enc,
                   triangleBuffer: buffers.triangle, sdfBuffer: buffers.sdf, imageBuffer: buffers.image,
                   glyphBuffer: buffers.glyph, pointBuffer: buffers.point, meshBuffer: buffers.mesh, lineBuffer: buffers.line,
                   instancedMeshBuffer: buffers.instancedMesh,
                   meshInstanceBuffer: buffers.meshInstance,
                   sdfGroupBuffer: buffers.sdfGroup, sdfNodeBuffer: buffers.sdfNode,
                   sdf3DGroupBuffer: buffers.sdf3DGroup, sdf3DNodeBuffer: buffers.sdf3DNode,
                   depthFormat: depthResolve != nil ? depthPixelFormat : nil,
                   stencil: passHasStencil,
                   shadowMap: shadows.twoD, shadowCube: shadows.cube, shadowAccel: shadows.accel,
                   gi: gi, target: target,
                   singleSample: msaa == nil, layerFormat: layerFormat)
            enc.endEncoding()
            encodeVolumes(drawer, target: target, color: color, depth: depthResolve,
                          phase: 0, into: cb)
            return DrawnLayer(depth: depthResolve)
        }
        // A layer that set a camera of its own this frame is drawn through it:
        // for the length of its pass the drawer answers every camera question
        // (the view and projection, the lighting's eye, the fog's framing, the
        // depth the layer hands on) with the layer's camera.
        func encodeGeometry(_ target: RenderTarget) {
            drawer.withPassCamera(for: target) { encodeGeometryPass(target) }
        }
        func encodeGeometryPass(_ target: RenderTarget) {
            let pw = target.pixelWidth, ph = target.pixelHeight
            let storage = attachmentStorage(for: drawer, target: target)
            guard let tex = acquireTargetTextures(width: pw, height: ph, pooled: pooled,
                                                  format: target.pixelFormat, storage: storage) else { return }
            guard let drawn = drawLayer(target, msaa: tex.msaa, color: tex.resolve, storage: storage,
                                        caller: #function) else { return }
            let depthResolve = drawn.depth
            target.texture = tex.resolve
            target.filledBy = layerFill(for: drawer)
            // The layer's depth and normals are this frame's or none: a frame
            // that drew no solid into the layer leaves neither, where the
            // handles would otherwise go on showing the last frame that did.
            if depthResolve == nil, let depthLayer = target.depthLayer {
                depthLayer.texture = nil
                depthLayer.depthReconstruction = nil
            }
            let asksNormals = drawer.asksNormals(of: target)
            if !asksNormals { target.normalLayer?.texture = nil }
            // Expose the scene's depth as a gray layer when the sketch read `.depth`:
            // linearize the clip-space depth over the camera's near/far into 0…1,
            // encoded so the existing perceptual DoF decode recovers it exactly. Only
            // run when the layer was actually accessed: a 3D target you don't defocus
            // pays only for its own occlusion above, not this pass.
            if let depthResolve, let depthLayer = target.depthLayer {
                depthLayer.texture = normalizeDepth(depthResolve, camera: drawer.camera3D,
                                                    width: pw, height: ph, into: cb, pooled: pooled)
                // Stamp the camera geometry on the depth layer so a combine that
                // reconstructs view-space position from it (ambient occlusion) can.
                // A depth made with no camera (a depth scene) carries none, and
                // never the camera of an earlier frame.
                depthLayer.depthReconstruction = drawer.camera3D.map {
                    DepthReconstruction(camera: $0, pixelWidth: pw, pixelHeight: ph)
                }
            }
            // The mesh-normal G-buffer, when this 3D target feeds an ambient-occlusion
            // combine: a dedicated single-sample mesh pass so SSAO occludes against a true
            // surface normal rather than one reconstructed from depth. Asked of the frame
            // as recorded (`Drawer.asksNormals`), so a target that doesn't run AO never
            // encodes it and stays byte-identical. The `normals` accessor instantiates the
            // layer here (the sketch never names it, so unlike `depth` nothing else creates
            // it); the combine then reads its texture.
            if asksNormals {
                target.normals.texture = encodeMeshNormals(drawer, for: target, into: cb,
                                                           meshBuffer: buffers.mesh,
                                                           width: pw, height: ph, pooled: pooled)
            }
        }
        // A feedback layer: like a geometry target, but rendered into persistent
        // ping-pong storage. The block reads the *front* (last frame, exposed as
        // `previous`) while drawing into the *back*; the pair flips after the frame.
        func fillFeedback(_ target: RenderTarget, _ fb: Feedback) {
            let pw = target.pixelWidth, ph = target.pixelHeight
            let storage = attachmentStorage(for: drawer, target: target)
            guard let slot = feedbackSlot(for: fb, width: pw, height: ph, format: target.pixelFormat, into: cb),
                  let msaa = makeFloatMSAA(width: pw, height: ph, storage: storage,
                                           format: target.pixelFormat) else { return }
            let front = slot.flipped ? slot.b : slot.a
            let back  = slot.flipped ? slot.a : slot.b
            if statefulEncodeIsRepeat {
                // This frame's first encode already rendered into what is now the
                // front and flipped the pair. Re-rendering would read this frame's
                // own result as `previous` (one step ahead); serve the existing
                // textures instead, with no second flip.
                fb.previousLayer.texture = back  // what the first encode read
                target.texture = front           // what the first encode produced
                return
            }
            fb.previousLayer.texture = front     // `previous` resolves to last frame
            slot.writtenIn = statefulEncodeSerial
            let drawn = drawer.withPassCamera(for: target) {
                drawLayer(target, msaa: msaa, color: back, storage: storage, caller: #function)
            }
            guard drawn != nil else { return }
            target.texture = back                // `image` resolves to this frame
            feedbackUsedThisFrame.insert(ObjectIdentifier(fb))
        }
        // An accumulator: this frame's pass renders like a geometry target into a
        // transient layer, and a compute pass then adds it into the persistent
        // single-precision sum and writes the mean beside it. A reset replaces the
        // sum instead of adding to it, and the divide uses the pass count the
        // drawer noted when the block was recorded.
        func fillAccumulator(_ target: RenderTarget, _ acc: Accumulator) {
            let pw = target.pixelWidth, ph = target.pixelHeight
            guard let slot = accumulatorSlot(for: acc, width: pw, height: ph) else { return }
            if statefulEncodeIsRepeat {
                // The first encode of this frame already added the pass; adding it
                // again would count it twice. Serve what it left.
                acc.meanLayer.texture = slot.mean
                acc.sumLayer.texture = slot.sum
                return
            }
            // A pass of light particles alone needs no multisampling (their
            // coverage is their own) and draws straight into a single-sample
            // layer in single precision: a pixel that many faint points pile
            // onto in one frame keeps every one of them, which half float does
            // not, and the layer is still a quarter of the memory of the
            // multisampled one, with none of its per-sample blend. Every Apple
            // GPU blends that format and only the newer ones multisample it,
            // so anything else drawn into the accumulator keeps the multisampled
            // pass every layer has: half float, or single precision where the
            // accumulator asked for it and this GPU multisamples that format
            // (a pass of thousands of faint shapes on one pixel, which half
            // float stops adding to), half float where it does not.
            let lightOnly = drawer.drawsOnlyLight(on: target)
            let passFormat: MTLPixelFormat = target.pixelFormat == .rgba32Float && !multisamplesSinglePrecision
                ? linearFormat : target.pixelFormat
            let frameTexture: MTLTexture
            let passMSAA: MTLTexture?
            let storage = attachmentStorage(for: drawer, target: target)
            if lightOnly {
                guard let tex = acquireFilterTexture(width: pw, height: ph, pooled: pooled,
                                                     format: .rgba32Float) else { return }
                frameTexture = tex
                passMSAA = nil
            } else {
                guard let tex = acquireTargetTextures(width: pw, height: ph, pooled: pooled,
                                                      format: passFormat, storage: storage) else { return }
                frameTexture = tex.resolve
                passMSAA = tex.msaa
            }
            let drawn = drawer.withPassCamera(for: target) {
                drawLayer(target, msaa: passMSAA, color: frameTexture, storage: storage,
                          layerFormat: lightOnly ? .rgba32Float : passFormat, caller: #function)
            }
            guard drawn != nil else { return }
            target.texture = frameTexture
            // Counted as in the sum only once the add is in the command buffer.
            if encodeAccumulate(acc, frame: frameTexture, slot: slot, into: cb) {
                acc.notePassesAdded()
            }
            acc.meanLayer.texture = slot.mean
            acc.sumLayer.texture = slot.sum
        }
        // A simulation field: a persistent ping-pong like feedback, but the renderer
        // evolves the state itself. Render this frame's drawn seeds into a transient
        // texture, then run the field's `Sim` (inject the seeds onto the front state,
        // step it N times) writing the result into the back buffer.
        func fillField(_ target: RenderTarget, _ sf: SimField) {
            let pw = target.pixelWidth, ph = target.pixelHeight
            if statefulEncodeIsRepeat {
                // The sim already stepped (and flipped) for this frame; re-stepping
                // would run it at 2x speed while recording. Serve the stepped state.
                if sf.sim.watercolorConfig != nil {
                    if let slot = watercolorSlots[ObjectIdentifier(sf)] {
                        target.texture = slot.display
                    }
                } else if sf.sim.fluidConfig != nil {
                    if let slot = fluidSlot(for: sf, width: pw, height: ph,
                                            format: target.pixelFormat, into: cb) {
                        target.texture = slot.flipped ? slot.dyeB : slot.dyeA
                    }
                } else if sf.sim.usesWarpState {
                    if let slot = selfWarpSlots[ObjectIdentifier(sf)] {
                        target.texture = slot.flipped ? slot.histB : slot.histA
                    }
                } else if let slot = feedbackSlot(for: sf, width: pw, height: ph,
                                                  fill: initialNoiseFill(sf.sim, format: target.pixelFormat,
                                                                         into: cb),
                                                  format: target.pixelFormat, into: cb) {
                    target.texture = slot.flipped ? slot.b : slot.a
                }
                return
            }
            // The field can be read back from here on (`snapshot()`): the reader
            // blits the texture behind the field's `image`, chosen by the sim the
            // field runs when it is asked. Weak, so a field outliving its
            // renderer reads nil.
            sf.reader = { [weak self] field in self?.readField(field) }
            // The seed pair follows the field's precision: the geometry pipelines the
            // marks draw through are built for the target's format, and an attachment
            // of another format reads back as noise (alpha 1.875 on a full mark, seen
            // once when a `.float32` field drew into a half-float seed).
            let storage = attachmentStorage(for: drawer, target: target)
            guard let msaa = makeFloatMSAA(width: pw, height: ph, storage: storage,
                                           format: target.pixelFormat),
                  let seed = acquireFilterTexture(width: pw, height: ph, pooled: pooled,
                                                  format: target.pixelFormat) else { return }
            // Render this frame's drawn seed marks into `seed` (cleared transparent so
            // an empty block seeds nothing and the field just evolves). Shared by both
            // the single-field sims and the fluid. A pass that cannot be made leaves
            // the seed as it is and the field still steps.
            _ = drawer.withPassCamera(for: target) {
                drawLayer(target, msaa: msaa, color: seed, storage: storage, caller: #function)
            }
            if let config = sf.sim.watercolorConfig {
                // Watercolor: its own persistent flow / pigment / deposit pairs plus
                // paper and the dried-glaze stack, evolved by the dedicated wash
                // pipeline. `image` resolves to the rendered painting.
                guard let slot = watercolorSlot(for: sf, config: config, width: pw, height: ph,
                                                format: target.pixelFormat, into: cb) else { return }
                runWatercolor(config, field: sf as? WatercolorField, seed: seed, slot: slot,
                              width: pw, height: ph, into: cb, pooled: pooled)
                target.texture = slot.display
                watercolorUsedThisFrame.insert(ObjectIdentifier(sf))
            } else if let config = sf.sim.selfWarpConfig {
                // Self-warp: its own persistent source / motion / history state, evolved
                // by the dedicated motion-feedback chain. `image` resolves to the freshly
                // warped history.
                guard let slot = selfWarpSlot(for: sf, width: pw, height: ph,
                                              format: target.pixelFormat, into: cb) else { return }
                runSelfWarp(config, seed: seed, slot: slot,
                            width: pw, height: ph, into: cb, pooled: pooled)
                target.texture = slot.flipped ? slot.histA : slot.histB
                selfWarpUsedThisFrame.insert(ObjectIdentifier(sf))
            } else if let config = sf.sim.datamoshConfig {
                // Datamosh: the self-warp's state and motion fit, with blocks that
                // refresh or hold. `image` resolves to the freshly decoded picture.
                guard let slot = selfWarpSlot(for: sf, width: pw, height: ph,
                                              format: target.pixelFormat, into: cb) else { return }
                runDatamosh(config, seed: seed, slot: slot,
                            width: pw, height: ph, into: cb, pooled: pooled)
                target.texture = slot.flipped ? slot.histA : slot.histB
                selfWarpUsedThisFrame.insert(ObjectIdentifier(sf))
            } else if let config = sf.sim.fluidConfig {
                // Multi-field fluid: its own persistent velocity + dye pairs, evolved by
                // the dedicated solver. `image` resolves to the freshly advected dye.
                guard let slot = fluidSlot(for: sf, width: pw, height: ph,
                                           format: target.pixelFormat, into: cb) else { return }
                let velFront = slot.flipped ? slot.velB : slot.velA
                let velBack  = slot.flipped ? slot.velA : slot.velB
                let dyeFront = slot.flipped ? slot.dyeB : slot.dyeA
                let dyeBack  = slot.flipped ? slot.dyeA : slot.dyeB
                runFluid(config, force: sf.seedForce, seed: seed,
                         velFront: velFront, velBack: velBack, dyeFront: dyeFront, dyeBack: dyeBack,
                         width: pw, height: ph, into: cb, pooled: pooled)
                target.texture = dyeBack
                fluidUsedThisFrame.insert(ObjectIdentifier(sf))
            } else {
                // Single-field sim (reaction-diffusion, Game of Life, multi-scale Turing):
                // one ping-pong pair. Turing steps through its own multi-pass pipeline,
                // since one step needs a blur pyramid and a whole-field extent first, but
                // its storage is the same single pair, so it shares the slot, the flip,
                // and the repeat arm above.
                let rest = sf.sim.restState
                let format = target.pixelFormat
                guard let slot = feedbackSlot(for: sf, width: pw, height: ph,
                                              restState: MTLClearColor(red: Double(rest.x), green: Double(rest.y),
                                                                       blue: Double(rest.z), alpha: Double(rest.w)),
                                              fill: initialNoiseFill(sf.sim, format: format, into: cb),
                                              format: format, into: cb) else { return }
                let front = slot.flipped ? slot.b : slot.a
                let back  = slot.flipped ? slot.a : slot.b
                if let turing = sf.sim.turingConfig {
                    runMultiScaleTuring(turing.scales, state: front, seed: seed, output: back,
                                        width: pw, height: ph, into: cb, pooled: pooled)
                } else {
                    // The modulation map, when the field has one and it was drawn (or
                    // generated) this frame. The fill order puts those layers ahead
                    // of the field, so the texture is this frame's content; a map
                    // absent from this frame's targets is skipped rather than
                    // sampled stale, and the field falls back to the plain step.
                    let modulation = sf.modulation.flatMap { map in
                        drawer.renderTargets.contains(where: { $0 === map }) ? map.texture : nil
                    }
                    // A kernel's extra layers: the ones drawn this frame; a filtered or
                    // combined layer as it resolved at the end of the frame before
                    // (a field waits on no filter, since a filter of the field's own
                    // picture is the usual one); a blank for the rest, so
                    // `input(info, i)` always reads something defined.
                    let inputs: [MTLTexture] = sf.sim.userKernel == nil ? [] :
                        sf.inputs.prefix(SimField.maxInputs).enumerated().map { index, layer in
                            if drawer.renderTargets.contains(where: { $0 === layer }) {
                                return layer.texture ?? blankInput()
                            }
                            if drawer.filterOps.contains(where: { $0 === layer }) {
                                delayedInputsThisFrame.append((sf, index, layer))
                                return delayedInputSlots[ObjectIdentifier(sf)]?.textures[index] ?? blankInput()
                            }
                            return blankInput()
                        }
                    // The edge rule is set by the sampler: a sim that taps its neighbors
                    // through the field's sampler wraps or clamps as the field says,
                    // and one whose physics fix its boundary keeps the image sampler.
                    let sampler = sf.sim.honorsEdge ? simSampler(for: sf.edge) : imageSampler
                    runSimulation(sf.sim, state: front, seed: seed, output: back,
                                  modulation: modulation, inputs: inputs, age: slot.age,
                                  sampler: sampler, format: format,
                                  wrapsX: sf.sim.honorsEdge && sf.edge.wrapsX,
                                  wrapsY: sf.sim.honorsEdge && sf.edge.wrapsY,
                                  width: pw, height: ph, scale: sf.scale, into: cb, pooled: pooled)
                    slot.age += 1
                }
                target.texture = back
                feedbackUsedThisFrame.insert(ObjectIdentifier(sf))
            }
        }
        // A filter or a combine, run once what it reads is filled.
        func runOp(_ output: RenderTarget) {
            // Every pass of this op works in its output's precision, which follows
            // the layer it reads (a `.float32` source keeps float32 to the end).
            // Set for the length of the op alone: a layer's pass or a field's step
            // that comes after it in the order asks for its own formats.
            filterChainFormat = output.pixelFormat == linearFormat ? nil : output.pixelFormat
            defer { filterChainFormat = nil }
            switch output.origin {
            case let .filter(input, filter):
                guard let src = input.texture else { return }
                output.texture = applyFilter(filter, input: src,
                                             width: output.pixelWidth, height: output.pixelHeight,
                                             scale: output.scale, into: cb, pooled: pooled)
            case let .combine(base, aux, op):
                // A second layer that holds nothing yet (a feedback layer no
                // block has drawn into, in a run just begun) is an empty one.
                guard let b = base.texture else { return }
                // A depth that holds nothing leaves a combine that reads one
                // with nothing to do: the base is the result. A blank read as
                // a depth would be the nearest depth there is, everywhere.
                if aux.texture == nil, op.readsAuxAsDepth {
                    // A reflection keeps a history by its call site and its
                    // turn there, so one that is passed through still takes
                    // its turn, and the next keeps its own history.
                    if case .screenSpaceReflections = op.kind {
                        ssrOccurrenceThisFrame[op.sourceID, default: 0] += 1
                    }
                    output.texture = b
                    return
                }
                let a = aux.texture ?? blankInput()
                // Ambient occlusion reads the base's mesh-normal G-buffer when it was
                // captured (a 3D base feeding AO); nil otherwise → the shader's
                // depth-reconstruction fallback.
                output.texture = applyCombine(op, base: b, aux: a, depth: aux.depthReconstruction,
                                              normals: base.normalLayer?.texture,
                                              width: output.pixelWidth, height: output.pixelHeight,
                                              scale: output.scale, into: cb, pooled: pooled)
            default:
                return
            }
        }
        for layer in schedule.order {
            // A layer that draws points a layer-reading step writes: every
            // layer the step reads is filled by now, so the step runs here and
            // the layer draws this frame's points.
            if let ahead = schedule.computeAhead[ObjectIdentifier(layer)] {
                encodeCompute(drawer, into: cb, part: .these(ahead))
            }
            switch layer.origin {
            case let .generator(generator):
                fillGenerator(layer, generator)
            case let .ocean(request):
                // An ocean field: three stages rather than a generator's one (the
                // spectrum, the inverse transform of it, and the resolve into
                // world units).
                layer.texture = encodeOceanField(request, into: cb, pooled: pooled)
            case .geometry:
                // A plain layer the frame reads and never opened is among these:
                // no run is tagged for it, so its pass clears it and draws nothing.
                encodeGeometry(layer)
            case let .feedback(owner):
                if let feedback = owner.layer { fillFeedback(layer, feedback) }
            case let .accumulate(owner):
                if let accumulator = owner.layer { fillAccumulator(layer, accumulator) }
            case let .simField(owner):
                if let field = owner.layer { fillField(layer, field) }
            case .filter, .combine:
                runOp(layer)
            }
        }
        finishLayers(drawer, into: cb)
    }

    /// Clear the sum and the mean of every accumulator that was reset.
    ///
    /// A reset answered by the frame's own pass, replacing the sum, would
    /// leave the old mean and sum to be read until that pass ran: on a
    /// frame with no block they would stay on screen, and inside the block
    /// itself the old mean could be drawn into the pass that becomes the
    /// new sum. So the two are cleared here, ahead of every layer of the
    /// frame, and the reset is done with: whatever reads them (a draw, a
    /// filter, a combine, a compute step) reads an empty picture, and the
    /// frame's pass, when there is one, adds to nothing.
    private func clearResetAccumulators(into cb: MTLCommandBuffer) {
        for slot in accumulatorSlots.values {
            guard let accumulator = slot.owner as? Accumulator, accumulator.needsClear else { continue }
            clearFloatTexture(slot.sum, into: cb)
            clearFloatTexture(slot.mean, into: cb)
            accumulator.needsClear = false
            accumulatorsClearedThisEncode.append(accumulator)
        }
    }

    /// What closes a frame's layers, whether it filled any or none: the reads
    /// the sketch asked for are copied out, each layer that keeps its picture
    /// and was drawn this frame is advanced, and the storage of a layer the
    /// sketch no longer holds is let go. A frame with no layer to fill comes
    /// here too, so a read asked on it is answered (with nothing, for a plain
    /// layer the frame left alone) and a layer that is gone does not keep its
    /// textures until some later frame happens to fill one.
    private func finishLayers(_ drawer: Drawer, into cb: MTLCommandBuffer) {
        keepDelayedInputs(into: cb)
        // What the sketch asked to read back, copied out now that every layer
        // and op has resolved, and delivered once the GPU is done with the frame.
        encodeLayerReadbacks(drawer, into: cb)
        // Advance each feedback layer drawn this frame (its back becomes next frame's
        // front), then prune slots whose owner the sketch has released (live reload,
        // or a layer no longer held) so the map stays bounded.
        for id in feedbackUsedThisFrame { feedbackSlots[id]?.flipped.toggle() }
        feedbackUsedThisFrame.removeAll(keepingCapacity: true)
        if feedbackSlots.contains(where: { $0.value.owner == nil }) {
            feedbackSlots = feedbackSlots.filter { $0.value.owner != nil }
        }
        if accumulatorSlots.contains(where: { $0.value.owner == nil }) {
            accumulatorSlots = accumulatorSlots.filter { $0.value.owner != nil }
        }
        for id in fluidUsedThisFrame { fluidSlots[id]?.flipped.toggle() }
        fluidUsedThisFrame.removeAll(keepingCapacity: true)
        if fluidSlots.contains(where: { $0.value.owner == nil }) {
            fluidSlots = fluidSlots.filter { $0.value.owner != nil }
        }
        for id in watercolorUsedThisFrame { watercolorSlots[id]?.flipped.toggle() }
        watercolorUsedThisFrame.removeAll(keepingCapacity: true)
        if watercolorSlots.contains(where: { $0.value.owner == nil }) {
            watercolorSlots = watercolorSlots.filter { $0.value.owner != nil }
        }
        for id in selfWarpUsedThisFrame { selfWarpSlots[id]?.flipped.toggle() }
        selfWarpUsedThisFrame.removeAll(keepingCapacity: true)
        if selfWarpSlots.contains(where: { $0.value.owner == nil }) {
            selfWarpSlots = selfWarpSlots.filter { $0.value.owner != nil }
        }
        // Advance each SSR temporal history drawn this frame (its back becomes next frame's
        // front). Slots aren't pruned here (`ssrHistorySlot` bounds the map on allocation),
        // so a skipped SSR frame keeps its accumulation.
        for id in ssrHistoryUsedThisFrame { ssrHistorySlots[id]?.flipped.toggle() }
        ssrHistoryUsedThisFrame.removeAll(keepingCapacity: true)
    }

    /// Apply the whole-frame `postProcess` filters to the resolved float frame,
    /// returning the texture to present (the input itself when there are none).
    ///
    /// `scale` is how many of the frame's texels make a canvas pixel: 1 for an
    /// export, whose frame is the canvas's size, and the drawable's height over
    /// the canvas's for a window, whose frame is as large as the window shows
    /// it. A filter's sizes are canvas pixels, so a blur is as wide in a window
    /// of any size as in the exported frame.
    func applyFrameFilters(_ drawer: Drawer, resolved: MTLTexture,
                                   width: Int, height: Int, scale: Double = 1,
                                   into cb: MTLCommandBuffer,
                                   pooled: Bool) -> MTLTexture {
        var current = resolved
        for filter in drawer.frameFilters {
            guard let out = applyFilter(filter, input: current, width: width, height: height,
                                        scale: scale, into: cb, pooled: pooled),
                  out !== current else { continue }
            // Nothing reads the picture between two filters again, so the next one
            // may be written into it.
            if current !== resolved { releaseFilterTexture(current, pooled: pooled) }
            current = out
        }
        return current
    }

    /// The whole-frame filters over a canvas that is kept (`noClear`), returning the
    /// texture to show. The pile itself is only read, so what a filter makes of it is
    /// never summed into the next frame. The passes keep the pile's own precision: a
    /// long exposure holds more light than a half float can.
    func applyFrameFilters(_ drawer: Drawer, overPile pile: MTLTexture,
                           width: Int, height: Int, scale: Double,
                           into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture {
        filterChainFormat = pile.pixelFormat == linearFormat ? nil : pile.pixelFormat
        defer { filterChainFormat = nil }
        return applyFrameFilters(drawer, resolved: pile, width: width, height: height,
                                 scale: scale, into: cb, pooled: pooled)
    }

    /// Blur `source` into `output` with the hardware Gaussian. `sigma` is in texels
    /// (`LayerMeasure.sigma`). `open` reads nothing past the texture's edge, which is
    /// right for light and for a shadow (a mark leaving the layer takes its spread
    /// with it); without it the border runs on, which is right for a picture.
    private func encodeGaussian(_ source: MTLTexture, into output: MTLTexture, sigma: Double,
                                open: Bool, in cb: MTLCommandBuffer) {
        let blur = MPSImageGaussianBlur(device: device, sigma: Float(sigma))
        blur.edgeMode = open ? .zero : .clamp
        blur.encode(commandBuffer: cb, sourceTexture: source, destinationTexture: output)
    }

    /// The alpha of `input`, moved by `move` texels and blurred where it lands, with
    /// nothing past the layer's edge. What the move carries over an edge still spreads
    /// back, so the texture has room past the layer on the side it moves toward
    /// (`ollin_fx_shadow` finds the layer in it by the sizes): as far as the blur
    /// reaches or the move goes, in steps, so an offset that eases keeps its texture.
    /// It stops at the layer's own side again or 1024 texels, whichever is more, which
    /// cuts only a shadow blurred by a third of the layer and moved past all of it. The
    /// side is told from the numbers the shader is handed. The kernel has an offset of
    /// its own, which puts a narrow blur in the wrong place (measured 2026-12-18), so a
    /// pass moves it.
    private func encodeMovedBlur(of input: MTLTexture, sigma: Double, movedBy move: Vector2,
                                 into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        func room(_ side: Int, _ move: Float) -> Int {
            let reach = min(Double(abs(move)), 3 * sigma)
            guard reach > 0 else { return 0 }
            return max(0, min(Int((reach / 64).rounded(.up)) * 64, max(side, 1024), 16_384 - side))
        }
        let x = Float(move.x), y = Float(move.y)
        let across = room(input.width, x), down = room(input.height, y)
        guard let blurred = acquireFilterTexture(width: input.width + across, height: input.height + down,
                                                 pooled: pooled) else { return nil }
        guard x != 0 || y != 0 else {
            encodeGaussian(input, into: blurred, sigma: sigma, open: true, in: cb)
            return blurred
        }
        guard let carried = acquireFilterTexture(width: input.width + across, height: input.height + down,
                                                 pooled: pooled) else { return nil }
        encodeEffectFragment("ollin_fx_carry", inputs: [input], output: carried,
                             params: [SIMD4(x, y, x < 0 ? Float(across) : 0, y < 0 ? Float(down) : 0)], into: cb)
        encodeGaussian(carried, into: blurred, sigma: sigma, open: true, in: cb)
        releaseFilterTexture(carried, pooled: pooled)
        return blurred
    }

    /// A glow: the part of `input` over `threshold`, blurred by `sigma` texels and
    /// handed to `combine` beside the input. The bright part is read for the last
    /// time by the blur, so the result is written over it, and the blurred one goes
    /// back to the pool: a glow holds its result and nothing else.
    private func encodeGlow(of input: MTLTexture, threshold: Double, sigma: Double,
                            combine: String, params: [SIMD4<Float>], width: Int, height: Int,
                            into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        guard let bright = acquireFilterTexture(width: width, height: height, pooled: pooled),
              let blurred = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
        encodeEffectFragment("ollin_fx_brightpass", inputs: [input], output: bright,
                             params: [SIMD4(Float(threshold), 0, 0, 0)], into: cb)
        encodeGaussian(bright, into: blurred, sigma: sigma, open: true, in: cb)
        encodeEffectFragment(combine, inputs: [input, blurred], output: bright, params: params, into: cb)
        releaseFilterTexture(blurred, pooled: pooled)
        return bright
    }

    /// Encode one pass described as data (`EffectPass`): its layers bound in
    /// order, a lookup table uploaded where the pass reads one, the rows at
    /// buffer 0, into a fresh output texture.
    private func encodeSinglePass(_ pass: EffectPass, layers: [MTLTexture],
                                  width: Int, height: Int,
                                  into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        var inputs: [MTLTexture] = []
        for input in pass.inputs {
            switch input {
            case .layer(let index):
                guard index < layers.count else { return nil }
                inputs.append(layers[index])
            case .table(let samples):
                guard let tex = makeLUTTexture(samples) else { return nil }
                inputs.append(tex)
            }
        }
        guard let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
        encodeEffectFragment(pass.fragment, inputs: inputs, output: output, params: pass.params, into: cb)
        return output
    }

    /// Run one `filter` from `input` into a freshly acquired output texture. A
    /// filter that is one fullscreen fragment pass is described as data by
    /// `Filter.singlePass` (the same description the web recorder writes down)
    /// and encoded here; the rest are orchestrated below: blur is a hardware MPS
    /// kernel, bloom a bright-pass + blur + add-back chain, and the solves and
    /// ladders run their own sequences. Every pass reads premultiplied-linear
    /// input and writes the same. `f` is the float vector of the type's parameters.
    ///
    /// `scale` is how many texels the layer keeps to a canvas pixel (1 for the
    /// canvas itself, so for every whole-frame filter). A filter's sizes are
    /// canvas pixels, and `LayerMeasure` is where each pass turns them into what
    /// its fragments need, so the scale changes how finely a result is kept and
    /// never how wide a blur is or how far an outline reaches.
    private func applyFilter(_ filter: Filter, input: MTLTexture, width: Int, height: Int,
                             scale: Double = 1, into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        let measure = LayerMeasure(width: width, height: height, scale: scale)
        if let single = filter.singlePass(width: width, height: height, scale: scale,
                                          resolve: effectiveQuality) {
            return encodeSinglePass(single, layers: [input], width: width, height: height,
                                    into: cb, pooled: pooled)
        }
        // Two passes through one scratch texture, kept in single precision so a
        // block transform's coefficients and a blur's first direction lose nothing.
        if let pair = filter.pairPass(width: width, height: height, scale: scale) {
            guard let scratch = acquireSATTexture(width: pair.scratchWidth, height: pair.scratchHeight,
                                                  pooled: pooled) else { return nil }
            encodeEffectFragment(pair.first.fragment, inputs: [input], output: scratch,
                                 params: pair.first.params, into: cb, format: .rgba32Float)
            return encodeSinglePass(pair.second, layers: [input, scratch],
                                    width: width, height: height, into: cb, pooled: pooled)
        }
        // A layer style: the field or the blur it reads, then its composite over the layer.
        if let styled = filter.styledPass(width: width, height: height, scale: scale) {
            let prepared: MTLTexture?
            switch styled.preparation {
            case .field(let field):
                prepared = measuredDistanceField(of: input, field, width: width, height: height,
                                                 into: cb, pooled: pooled)
            case let .blur(sigma, move):
                prepared = encodeMovedBlur(of: input, sigma: sigma, movedBy: move, into: cb, pooled: pooled)
            }
            guard let prepared else { return nil }
            let output = encodeSinglePass(styled.pass, layers: [input, prepared], width: width, height: height,
                                          into: cb, pooled: pooled)
            if case .blur = styled.preparation { releaseFilterTexture(prepared, pooled: pooled) }
            return output
        }
        // One fragment pass into a fresh output texture (the common shape).
        func pass(_ fragment: String, _ inputs: [MTLTexture], _ params: [SIMD4<Float>]) -> MTLTexture? {
            guard let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            encodeEffectFragment(fragment, inputs: inputs, output: output, params: params, into: cb)
            return output
        }
        let aspect = Float(width) / Float(max(1, height))
        let f = { (a: Double, b: Double, c: Double, d: Double) in
            SIMD4<Float>(Float(a), Float(b), Float(c), Float(d)) }

        switch filter.kind {
        case let .shader(shader):
            guard let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            // One that does not compile leaves the picture as it came. Its output was
            // never written, and holds whatever an earlier pass left there.
            guard encodeUserShader(shader, variant: .filter, inputs: [input], output: output,
                                   width: width, height: height, scale: scale, into: cb) else {
                releaseFilterTexture(output, pooled: pooled)
                return input
            }
            return output
        case let .slitScan(history, delay):
            // The layer joins the ring once a frame (a second scan of the same
            // history reads what the first appended, and a repeated encode of a
            // frame appends nothing), then every pixel is read from the slice
            // its delay names.
            guard let slot = layerHistorySlot(for: history, width: input.width, height: input.height,
                                              format: input.pixelFormat, into: cb),
                  let output = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            if let stamp = lastStatefulEncode, !statefulEncodeIsRepeat,
               slot.lastAppend?.drawer != stamp.drawer || slot.lastAppend?.frame != stamp.frame,
               let blit = cb.namedBlitEncoder() {
                blit.copy(from: input, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: input.width, height: input.height, depth: 1),
                          to: slot.array, destinationSlice: slot.next, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.endEncoding()
                slot.next = (slot.next + 1) % slot.capacity
                slot.count = min(slot.count + 1, slot.capacity)
                slot.lastAppend = stamp
            }
            // A map's brightness is read off its stored numbers for a picture,
            // times their coverage (the level `SlitScan` reads), and off its
            // linear light, encoded, for a layer; the shader is told which.
            var map: MTLTexture? = nil
            var mapIsLinear = false
            if case let .map(image) = delay {
                if let layer = image.layerTarget {
                    map = layer.texture
                    mapIsLinear = true
                } else {
                    // The map is stretched over the layer and read with the
                    // level the stretch asks for, so one larger than the layer
                    // is read small.
                    map = image.linearTexture(for: device, minified: image.width > width || image.height > height,
                                              asLevel: true, ordering: commandQueue)
                }
            }
            encodeEffectFragment("ollin_fx_slitscan", inputs: [input, slot.array, map ?? blankInput()],
                                 output: output,
                                 params: [f(Double(slot.newest), Double(slot.count), Double(slot.capacity),
                                            Double(delay.rawIndex)),
                                          f(mapIsLinear ? 1 : 0, 0, 0, 0)],
                                 into: cb)
            return output
        case .gaussianBlur(let radius):
            guard let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            encodeGaussian(input, into: output, sigma: measure.sigma(radius), open: false, in: cb)
            return output
        case .bloom(let threshold, let intensity, let radius):
            return encodeGlow(of: input, threshold: threshold, sigma: measure.sigma(radius),
                              combine: "ollin_fx_bloom_combine", params: [f(intensity, 0, 0, 0)],
                              width: width, height: height, into: cb, pooled: pooled)
        case let .halation(threshold, radius, tint, amount):
            // The same bright pass and blur as bloom; the add-back is the film's.
            return encodeGlow(of: input, threshold: threshold, sigma: measure.sigma(radius),
                              combine: "ollin_fx_halation_combine", params: [f(amount, 0, 0, 0), tint],
                              width: width, height: height, into: cb, pooled: pooled)

        case let .softProof(lut, warning, amount):
            // A printing condition whose profiles could not be read leaves the
            // layer alone rather than showing something invented.
            guard let lut, let table = proofLUTTexture(lut) else { return nil }
            return pass("ollin_fx_soft_proof", [input, table],
                        [f(amount, warning == nil ? 0 : 1, lut.readsDisplayP3 ? 1 : 0, 0),
                         warning ?? SIMD4<Float>(repeating: 0)])

        case let .lut(table, amount):
            // The curves form was the single pass above; a cube reaches here,
            // read through a 3D texture kept across frames by its contents.
            guard let cube = colorLUTTexture(table) else { return nil }
            return pass("ollin_fx_lut3d", [input, cube],
                        [f(amount, 0, 0, 0), table.domainScale, table.domainOffset])

        case .fourier(let channel):
            // A layer the transform cannot work on comes back untouched rather
            // than empty; the note is printed where the filter is recorded, which
            // is the one place that knows the sketch's own line.
            guard fourierFits(input) else { return input }
            let n = input.width
            guard let complex = acquireSATTexture(width: n, height: n, pooled: pooled),
                  let shifted = acquireSATTexture(width: n, height: n, pooled: pooled)
            else { return input }
            encodeEffectFragment("ollin_fft_extract", inputs: [input], output: complex,
                                 params: [SIMD4(channel.rawIndex, 0, 0, 0)],
                                 into: cb, format: .rgba32Float)
            guard let spectrum = fourierLadder(complex, inverse: false, normalize: false,
                                               into: cb, pooled: pooled) else { return input }
            // Put the lowest frequency in the middle, where a spectrum is legible
            // and a mask drawn over it covers what it looks like it covers.
            encodeEffectFragment("ollin_fft_shift", inputs: [spectrum], output: shifted,
                                 params: [], into: cb, format: .rgba32Float)
            return shifted
        case .inverseFourier:
            guard fourierFits(input) else { return input }
            let n = input.width
            guard let unshifted = acquireSATTexture(width: n, height: n, pooled: pooled)
            else { return input }
            encodeEffectFragment("ollin_fft_shift", inputs: [input], output: unshifted,
                                 params: [], into: cb, format: .rgba32Float)
            guard let picture = fourierLadder(unshifted, inverse: true, normalize: true,
                                              into: cb, pooled: pooled) else { return input }
            return pass("ollin_fft_real", [picture], [])
        case .spectrum(let gain):
            let texels = Float(max(1, input.width * input.height))
            return pass("ollin_fft_view", [input], [SIMD4(Float(gain), 1 / texels, 0, 0)])

        // Design filters. The three alpha-shape effects (liquid metal, heatmap,
        // gem smoke) first extract the layer's alpha as a mask and Gaussian-blur
        // it into smooth interior/halo fields; the fragment reads those beside
        // the layer. Blur sigmas scale with the layer so shapes read the same at
        // any resolution.
        case let .liquidMetal(repetition, softness, dispersion, distortion, contour,
                              angle, tint, phase):
            guard let field = poissonInteriorField(of: input, width: width, height: height,
                                                   into: cb, pooled: pooled),
                  let output = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            encodeEffectFragment("ollin_fx_liquid_metal", inputs: [input, field], output: output,
                                 params: [SIMD4(Float(repetition), Float(softness),
                                                Float(dispersion), Float(distortion)),
                                          SIMD4(Float(contour), Float(angle), Float(phase), aspect),
                                          tint,
                                          SIMD4(Float(measure.canvas.height), 0, 0, 0)], into: cb)
            return output
        case let .heatmap(colors, contour, innerGlow, outerGlow, angle, noise, phase):
            guard let (wide, tight) = blurredAlphaFields(of: input, width: width, height: height,
                                                         sigmas: (0.10, 0.02), into: cb, pooled: pooled),
                  let tightTex = tight,
                  let output = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            encodeEffectFragment("ollin_fx_heatmap", inputs: [input, tightTex, wide], output: output,
                                 params: [SIMD4(Float(colors.count), Float(contour),
                                                Float(innerGlow), Float(outerGlow)),
                                          SIMD4(Float(angle), Float(noise), Float(phase), aspect)]
                                         + colors, into: cb)
            return output
        case let .gemSmoke(colors, body, innerSwirl, outerSwirl, innerGlow, outerGlow,
                           offset, scale, angle, phase):
            guard let field = poissonInteriorField(of: input, width: width, height: height,
                                                   into: cb, pooled: pooled),
                  let output = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            encodeEffectFragment("ollin_fx_gem_smoke", inputs: [input, field], output: output,
                                 params: [SIMD4(Float(colors.count), Float(innerSwirl),
                                                Float(outerSwirl), Float(innerGlow)),
                                          SIMD4(Float(outerGlow), Float(offset), Float(scale),
                                                Float(angle)),
                                          SIMD4(Float(phase), aspect, 0, 0),
                                          body] + colors, into: cb)
            return output
        case let .diffuse(threshold, sharpness):
            return diffusedColorField(of: input, width: width, height: height,
                                      threshold: threshold, sharpness: sharpness,
                                      into: cb, pooled: pooled)

        case let .distanceField(source, threshold, maxDistance):
            return measuredDistanceField(of: input, width: width, height: height,
                                         source: source, threshold: threshold,
                                         maxDistance: maxDistance, scale: scale, into: cb, pooled: pooled)
        case let .boxBlur(radius):
            guard let sat = summedAreaTable(of: input, width: width, height: height,
                                            into: cb, pooled: pooled) else { return nil }
            // The table is read at whole texels, so the radius is the nearest
            // whole number of them.
            return pass("ollin_fx_box_blur", [sat, input], [f(measure.inTexels(radius).rounded(), 0, 0, 0)])
        case let .adaptiveThreshold(window, bias, invert):
            // The published default window is an eighth of the image width; the radius is
            // half of it, since the window is measured across and the shader reaches out.
            let side = window.map(measure.inTexels) ?? (Double(width) / 8)
            guard let sat = summedAreaTable(of: input, width: width, height: height,
                                            into: cb, pooled: pooled) else { return nil }
            return pass("ollin_fx_adaptive_threshold", [sat, input],
                        [f(max(1, (side / 2).rounded()), bias, invert ? 1 : 0, 0)])

        case let .xdog(radius, sharpening, threshold, softness, flow, foreground, background):
            // Four passes: the structure tensor of the brightness; that tensor blurred,
            // so the direction at every texel is its neighborhood's; the difference of
            // Gaussians taken across that direction; and the response gathered along
            // it, then cut into ink and paper. The paper the picture is read over is
            // the background's brightness, with a transparent background counting as
            // white, so empty space never reads as ink.
            guard let tensor = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let smoothed = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let response = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            // Every pass steps by a canvas pixel, and the tensor's blur is two of
            // them, so the line scale is the canvas's at any layer scale.
            let texel = measure.pixel
            let paperLuma = background.x * 0.2126 + background.y * 0.7152 + background.z * 0.0722
            let paper = paperLuma * background.w + (1 - background.w)
            encodeEffectFragment("ollin_fx_xdog_tensor", inputs: [input], output: tensor,
                                 params: [SIMD4(texel.x, texel.y, paper, 0)], into: cb)
            let blur = MPSImageGaussianBlur(device: device, sigma: Float(measure.inTexels(2)))
            blur.edgeMode = .clamp
            blur.encode(commandBuffer: cb, sourceTexture: tensor, destinationTexture: smoothed)
            encodeEffectFragment("ollin_fx_xdog_across", inputs: [input, smoothed], output: response,
                                 params: [SIMD4(texel.x, texel.y, Float(radius), Float(sharpening)),
                                          SIMD4(paper, 0, 0, 0)], into: cb)
            encodeEffectFragment("ollin_fx_xdog_along", inputs: [response], output: output,
                                 params: [SIMD4(texel.x, texel.y, Float(flow), Float(threshold)),
                                          SIMD4(Float(softness), 0, 0, 0), foreground, background],
                                 into: cb)
            return output

        case let .brushwork(radius, stretch, sharpness):
            // Three passes: the structure tensor of the color; that tensor blurred, so
            // the direction and anisotropy at every texel are its neighborhood's; and
            // the sector filter over the layer, its brush shaped by both.
            guard let tensor = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let smoothed = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            let texel = measure.pixel
            encodeEffectFragment("ollin_fx_brushwork_tensor", inputs: [input], output: tensor,
                                 params: [SIMD4(texel.x, texel.y, 0, 0)], into: cb)
            let blur = MPSImageGaussianBlur(device: device, sigma: Float(measure.inTexels(2)))
            blur.edgeMode = .clamp
            blur.encode(commandBuffer: cb, sourceTexture: tensor, destinationTexture: smoothed)
            // The stretch is the brush's aspect ratio at full anisotropy, so the
            // technique's own tuning parameter is 1 / (sqrt(stretch) - 1); a stretch of
            // 1 is a round brush whatever the tensor says.
            let alpha = stretch > 1.0001 ? 1 / (stretch.squareRoot() - 1) : 1e6
            // The sector polynomials: the sectors overlap by one texel at the center of
            // a brush whose minor axis is at least half the radius (zeta = 2 / r), and
            // at their sides by the amount that puts the zero crossing midway between
            // one sector width and two (eta at 3π / 2N, with N = 8 sectors).
            let zeta = 2 / radius
            let gamma = 3 * Double.pi / 16
            let eta = (zeta + cos(gamma)) / (sin(gamma) * sin(gamma))
            encodeEffectFragment("ollin_fx_brushwork", inputs: [input, smoothed], output: output,
                                 params: [SIMD4(texel.x, texel.y, Float(radius), Float(alpha)),
                                          SIMD4(Float(sharpness), Float(zeta), Float(eta), 0)],
                                 into: cb)
            return output

        case let .shock(iterations, flow, radius, smoothing, threshold):
            // Six passes a round, repeated: the structure tensor of the color (kept from
            // the previous estimate where the picture has gone flat); its blur; the line
            // integral convolution along the flow; the tensor again over the smoothed
            // layer; its blur; and the shock across the flow, its sign read from the
            // layer or, when `smoothing` asks, from the layer blurred. Then one more
            // convolution along the flow at a small fixed sigma, over the last tensor,
            // to anti-alias the steps the shocks made.
            guard let tensor = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let smoothed = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let a = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let b = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            let softens = smoothing > 0.01
            let gray = softens ? acquireFilterTexture(width: width, height: height, pooled: pooled) : nil
            if softens && gray == nil { return nil }
            let texel = measure.pixel
            let tensorBlur = MPSImageGaussianBlur(device: device, sigma: Float(measure.inTexels(2)))
            tensorBlur.edgeMode = .clamp
            let grayBlur = softens
                ? MPSImageGaussianBlur(device: device, sigma: Float(measure.inTexels(smoothing))) : nil
            grayBlur?.edgeMode = .clamp
            // The gradient magnitude under which a texel keeps its previous direction,
            // the technique's own relaxation threshold on a 0…1 display scale.
            let floorMagnitude: Float = 0.002
            func estimate(_ image: MTLTexture, hasPrevious: Bool) {
                encodeEffectFragment("ollin_fx_shock_tensor", inputs: [image, smoothed], output: tensor,
                                     params: [SIMD4(texel.x, texel.y, floorMagnitude, hasPrevious ? 1 : 0)],
                                     into: cb)
                tensorBlur.encode(commandBuffer: cb, sourceTexture: tensor, destinationTexture: smoothed)
            }
            var current = input
            for round in 0 ..< iterations {
                estimate(current, hasPrevious: round > 0)
                let flowed = current === a ? b : a
                encodeEffectFragment("ollin_fx_shock_flow", inputs: [current, smoothed], output: flowed,
                                     params: [SIMD4(texel.x, texel.y, Float(flow), 1)], into: cb)
                estimate(flowed, hasPrevious: true)
                var sign = flowed
                if let gray, let grayBlur {
                    grayBlur.encode(commandBuffer: cb, sourceTexture: flowed, destinationTexture: gray)
                    sign = gray
                }
                let shocked = flowed === a ? b : a
                // The Laplacian's sigma follows the reach, 1.5 at the technique's radius of 2.
                encodeEffectFragment("ollin_fx_shock_sharpen", inputs: [flowed, smoothed, sign], output: shocked,
                                     params: [SIMD4(texel.x, texel.y, Float(0.75 * radius), Float(radius.rounded())),
                                              SIMD4(Float(threshold), 0, 0, 0)], into: cb)
                current = shocked
            }
            let output = current === a ? b : a
            encodeEffectFragment("ollin_fx_shock_flow", inputs: [current, smoothed], output: output,
                                 params: [SIMD4(texel.x, texel.y, 1.25, 0)], into: cb)
            return output

        case let .hatching(spacing, length, directions, foreground, background):
            // Three passes: the structure tensor of the color, the one brushwork
            // takes; that tensor blurred, so the direction at every texel is its
            // neighborhood's; and the hatching, which walks that flow once per
            // layer and cuts the walk into strokes at the picture's own tone.
            guard let tensor = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let smoothed = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            let texel = measure.pixel
            // The tensor is normalized before it is stored, so a gradient as gentle
            // as a tone crossing the whole canvas still says which way the picture
            // runs; unnormalized it would be far under a half float's smallest
            // number and read as flat, and every stroke would fall back to level.
            encodeEffectFragment("ollin_fx_brushwork_tensor", inputs: [input], output: tensor,
                                 params: [SIMD4(texel.x, texel.y, 1, 0)], into: cb)
            let blur = MPSImageGaussianBlur(device: device, sigma: Float(measure.inTexels(2)))
            blur.edgeMode = .clamp
            blur.encode(commandBuffer: cb, sourceTexture: tensor, destinationTexture: smoothed)
            // Half the stroke each way from the pixel, so the walk is the length.
            let steps = min(max((length / 2).rounded(), 1), 48)
            // A layer free to cover the whole page leaves the next one nothing to
            // do, so every layer but the last stops at half the paper and hands on
            // what is left, which is about where one direction starts to read as a
            // smudge rather than as strokes.
            let layerCap: Float = 0.5
            encodeEffectFragment("ollin_fx_hatching", inputs: [input, smoothed], output: output,
                                 params: [SIMD4(texel.x, texel.y, Float(spacing), Float(steps)),
                                          SIMD4(Float(directions), layerCap, 0, 0),
                                          foreground, background],
                                 into: cb)
            return output

        // Every single-pass filter was encoded from its `singlePass` description
        // above; the list stays exhaustive so a new kind must choose a side.
        case .colorGrade, .invert, .posterize, .threshold, .sepia, .valueMap, .colorVision, .duotone,
             .gradientMap, .antialias, .edges, .sharpen, .vignette, .chromaticAberration,
             .halftone, .dither, .ditherDuo, .grain, .filmGrain, .pixelate, .lineScreen, .solarize,
             .temperature, .vibrance, .exposure, .develop, .levels, .colorama, .lumaKey, .motionBlur,
             .radialBlur, .bilateral, .emboss, .oilPaint, .crosshatch, .toon, .median,
             .contour, .cmykHalftone, .normalMap, .relight, .iridescence, .glitter,
             .thinFilm, .diffraction, .scanlines, .glitch, .crt, .kaleidoscope, .swirl,
             .droste, .bulge, .wave, .ripple, .mirror, .polar, .tile, .perturb,
             .lensDistortion, .cornerPin, .channelMixer,
             .flutedGlass, .water, .paperTexture, .melt, .fieldMap, .arrows, .holographicFoil,
             .chrome, .bubbleWrap, .anaglyph, .mirage, .schlieren, .vhs, .lightLeak, .pagePeel,
             .jpeg, .tiltShift, .progressiveBlur, .wipe, .repeated:
            return nil
        // Every layer style was encoded from its `styledPass` description above.
        case .outline, .shadow, .glow, .edgeGlow, .bevel:
            return nil
        }
    }

    /// Point every feedback layer's `previous` at what its last block drew: the
    /// front of its pair, or on a second encode of one frame the texture the
    /// first encode read, when that encode drew the layer's block and flipped
    /// the pair.
    func resolveFeedbackFronts() {
        for slot in feedbackSlots.values {
            guard let feedback = slot.owner as? Feedback else { continue }
            let front = slot.flipped ? slot.b : slot.a
            let back = slot.flipped ? slot.a : slot.b
            let drawnThisFrame = statefulEncodeIsRepeat && slot.writtenIn == statefulEncodeSerial
            feedback.previousLayer.texture = drawnThisFrame ? back : front
        }
    }

    /// Build a summed-area table of `input`: every texel holding the sum of everything
    /// above and to the left of it, itself included (Crow 1984), so that afterwards the
    /// average over any rectangle is four reads whatever its size.
    ///
    /// The build is recursive doubling (Hensley et al. 2005). One pass adds what sits
    /// `step` texels back, and doubling `step` carries a row's whole prefix in a number of
    /// passes that grows with the logarithm of its width: eleven passes across a 1080
    /// canvas rather than 1080. The same ladder then runs down the columns, and the two
    /// ladders together are what make the table two-dimensional.
    ///
    /// The table is `rgba32Float` because it holds sums rather than colors, and each
    /// element goes in biased by -0.5, which halves the largest magnitude it has to carry.
    /// Both are precision, and precision is this structure's one real weakness: a table
    /// spends about `log2(width * height)` bits of its mantissa on the running total, so
    /// a small window at the far corner of a large canvas is where error shows first. A
    /// float32 table over a 1080 square leaves about 4 bits more than an 8-bit picture
    /// needs, which is why the width is not optional.
    func summedAreaTable(of input: MTLTexture, width: Int, height: Int,
                         into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        guard let front = acquireSATTexture(width: width, height: height, pooled: pooled),
              let back = acquireSATTexture(width: width, height: height, pooled: pooled)
        else { return nil }
        let wide: MTLPixelFormat = .rgba32Float
        encodeEffectFragment("ollin_sat_seed", inputs: [input], output: front,
                             params: [], into: cb, format: wide)
        var read = front, write = back
        for (axis, extent) in [(0.0, width), (1.0, height)] {
            var step = 1
            while step < extent {
                encodeEffectFragment("ollin_sat_scan", inputs: [read], output: write,
                                     params: [SIMD4<Float>(Float(step), Float(axis), 0, 0)],
                                     into: cb, format: wide)
                swap(&read, &write)
                step *= 2
            }
        }
        return read
    }

    /// Whether a texture is one the transform can work on: square, and a power
    /// of two on a side. The radix-2 butterfly halves the length at every rung,
    /// so anything else has no ladder to climb.
    func fourierFits(_ texture: MTLTexture) -> Bool {
        let n = texture.width
        return texture.height == n && n >= 2 && n & (n - 1) == 0
    }

    /// The two-dimensional discrete Fourier transform of `input`, as a ladder of
    /// butterfly passes over a ping-pong pair: the rows first, then the columns,
    /// log2(n) passes each. Both complex fields the texture carries (rg and ba)
    /// are transformed together, since the butterfly reads them the same way.
    ///
    /// The pair is `rgba32Float` and that is load-bearing: the sum a transform
    /// builds is the whole picture added up, so the low frequencies of a 256
    /// square field run into the tens of thousands, well past what half float
    /// holds with any precision left over.
    ///
    /// `normalize` divides by the texel count on the way back, which is what
    /// makes the inverse the exact opposite of the forward. The ocean asks for
    /// the raw sum instead, because its spectrum is written as the amplitudes
    /// of the waves themselves rather than as a transformed picture.
    func fourierLadder(_ input: MTLTexture, inverse: Bool, normalize: Bool,
                       into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        let n = input.width
        guard input.height == n, n >= 2, n & (n - 1) == 0 else { return nil }
        guard let first = acquireSATTexture(width: n, height: n, pooled: pooled),
              let second = acquireSATTexture(width: n, height: n, pooled: pooled)
        else { return nil }
        let wide: MTLPixelFormat = .rgba32Float
        var read = input, write = first
        for axis in [0.0, 1.0] {
            var size = 2
            while size <= n {
                // The scale is applied at the last rung of each axis, so the divide costs
                // no pass of its own.
                let scale: Float = (inverse && normalize && size == n) ? 1 / Float(n) : 1
                encodeEffectFragment("ollin_fft_stage", inputs: [read], output: write,
                                     params: [SIMD4<Float>(Float(n), Float(size), Float(axis),
                                                           inverse ? 1 : 0),
                                              SIMD4<Float>(scale, 0, 0, 0)],
                                     into: cb, format: wide)
                read = write
                write = (write === first) ? second : first
                size *= 2
            }
        }
        return read
    }

    /// One frame of a wave field: the spectrum at this instant, the inverse
    /// transform of it, and the resolve that turns the transformed pair into
    /// (sideways x, height, sideways z, fold) in world units.
    func encodeOceanField(_ request: OceanRequest, into cb: MTLCommandBuffer,
                          pooled: Bool) -> MTLTexture? {
        let n = request.resolution
        let wide: MTLPixelFormat = .rgba32Float
        guard let spectrum = acquireSATTexture(width: n, height: n, pooled: pooled) else { return nil }
        encodeEffectFragment("ollin_ocean_spectrum", inputs: [], output: spectrum,
                             params: request.ocean.spectrumParams(resolution: n,
                                                                  time: request.time,
                                                                  amplitude: request.amplitude),
                             into: cb, format: wide)
        guard let waves = fourierLadder(spectrum, inverse: true, normalize: false,
                                        into: cb, pooled: pooled),
              let surface = acquireSATTexture(width: n, height: n, pooled: pooled)
        else { return nil }
        encodeEffectFragment("ollin_ocean_resolve", inputs: [waves], output: surface,
                             params: request.ocean.resolveParams(resolution: n),
                             into: cb, format: wide)
        return surface
    }

    /// Measure how far every pixel is from the nearest edge in `input`, and which way
    /// that edge lies: the jump-flooding algorithm (Rong & Tan 2006) over the effects
    /// substrate, with the extra leading step-1 pass of the 1+JFA variant (Rong & Tan
    /// 2007), which costs one pass and removes most of the algorithm's errors.
    ///
    /// The ladder ping-pongs through two `rg32Float` textures carrying the position of
    /// the nearest seed found so far, because the seed pass places those positions
    /// *between* pixels and a half float cannot hold a fraction of a pixel past 1024.
    ///
    /// The first rung is the smallest power of two whose ladder reaches `far` (a rung of
    /// `k` followed by every halving of it carries a seed `2k - 1` texels), so asking for
    /// a short `maxDistance` genuinely shortens the work: 64 pixels is 8 passes where the
    /// whole of a 1080 square canvas is 12.
    private func measuredDistanceField(of input: MTLTexture, width: Int, height: Int,
                                       source: Filter.FieldSource, threshold: Double,
                                       maxDistance: Double?, scale: Double = 1,
                                       into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        measuredDistanceField(of: input, MeasuredField(source: source, threshold: threshold,
                                                      maxDistance: maxDistance,
                                                      width: width, height: height, scale: scale),
                              width: width, height: height, into: cb, pooled: pooled)
    }

    /// The ladder itself, over a field described as data (`MeasuredField`, the same
    /// description the web page runs).
    private func measuredDistanceField(of input: MTLTexture, _ field: MeasuredField,
                                       width: Int, height: Int, into cb: MTLCommandBuffer,
                                       pooled: Bool) -> MTLTexture? {
        guard let front = acquireFieldTexture(width: width, height: height, pooled: pooled),
              let back = acquireFieldTexture(width: width, height: height, pooled: pooled),
              let output = acquireFilterTexture(width: width, height: height, pooled: pooled)
        else { return nil }

        let cut = field.row
        encodeEffectFragment("ollin_field_seed", inputs: [input], output: front,
                             params: [cut], into: cb, format: .rg32Float)
        var read = front, write = back
        for step in field.steps {                         // the 1+ of 1+JFA, then the ladder
            encodeEffectFragment("ollin_field_flood", inputs: [read], output: write,
                                 params: [SIMD4<Float>(Float(step), 0, 0, 0)],
                                 into: cb, format: .rg32Float)
            swap(&read, &write)
        }
        encodeEffectFragment("ollin_field_resolve", inputs: [read, input], output: output,
                             params: [cut], into: cb)
        return output
    }

    /// Work out the light arriving at every pixel of a flat scene, by radiance
    /// cascades (Sannikov; credited in `ATTRIBUTION.md` and written from the published
    /// description, never from anyone's shader).
    ///
    /// The ladder is a sequence of light fields, each holding one ring of distance
    /// around every point it samples. Rung 0 puts a probe every `spacing` pixels and
    /// gives it four directions over a span of `spacing` pixels. Each rung above it
    /// halves the probes along both axes, quadruples the directions, and takes a span
    /// four times as long beginning where the rung below it ended. Those two changes
    /// cancel, so **every rung is one texture of the same size**, which is why the
    /// whole ladder costs what one rung costs times the number of rungs.
    ///
    /// Three things about the arrangement are load-bearing:
    ///
    /// - **The probe grid is padded to a multiple of `2^(rungs-1)`.** Every rung
    ///   divides it in half, and a grid that cannot be halved that many times puts one
    ///   rung's probes out of step with the next one's, which shows up as a grid of
    ///   bright and dark cells rather than as light.
    /// - **The march is against a measured distance field, not a step per pixel.** The
    ///   field is built once and shared by every rung and every bounce, and it is what
    ///   makes the cost independent of how much was drawn: a ray crosses an empty room
    ///   in one step whatever stands outside it.
    /// - **A bounce needs the light *outside* a surface, and only the field knows where
    ///   that is.** The field's direction channels point at the nearest edge, so a
    ///   surface pixel can read the light standing just off its own face. Sampling the
    ///   light *at* a surface reads zero every time, because a probe inside a shape
    ///   meets that shape at once and sees nothing else.
    private func radianceCascades(scene: MTLTexture, lights: MTLTexture,
                                  width: Int, height: Int, reach: Double?,
                                  brightness: Double, bounces: Int, sky: SIMD4<Float>,
                                  quality: RenderQuality,
                                  into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        let spacing = Double(resolveLightProbeSpacing(quality))
        let steps = Float(resolveLightMarchSteps(quality))
        let diagonal = (Double(width) * Double(width) + Double(height) * Double(height)).squareRoot()
        let far = min(reach ?? diagonal, diagonal)

        // Rung i spans `spacing · 4^i` pixels and starts where rung i-1 ended, so a
        // ladder of n rungs reaches `spacing · (4^n - 1) / 3`. Take the shortest ladder
        // that covers `far`, which is what makes a short reach genuinely cheaper.
        var rungs = 1
        while spacing * (pow(4.0, Double(rungs)) - 1) / 3 < far && rungs < 8 { rungs += 1 }

        let halvings = 1 << (rungs - 1)
        func probeCount(_ extent: Int) -> Int {
            let count = max(1, Int((Double(extent) / spacing).rounded(.up)))
            return ((count + halvings - 1) / halvings) * halvings
        }
        let probesX = probeCount(width), probesY = probeCount(height)
        let ladderW = probesX * 2, ladderH = probesY * 2

        guard let emissionA = acquireFilterTexture(width: width, height: height, pooled: pooled),
              let front = acquireFilterTexture(width: ladderW, height: ladderH, pooled: pooled),
              let back = acquireFilterTexture(width: ladderW, height: ladderH, pooled: pooled),
              let output = acquireFilterTexture(width: width, height: height, pooled: pooled)
        else { return nil }
        var emissionB: MTLTexture? = nil
        if bounces > 0 {
            guard let second = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            emissionB = second
        }

        // The scene as the ladder reads it: what each pixel gives off, and whether it
        // stops a ray. A lamp stops light as well as making it, so the two coverages
        // are taken together, and the one field measured from that covers both.
        encodeEffectFragment("ollin_light_scene", inputs: [scene, lights], output: emissionA,
                             params: [SIMD4<Float>(Float(brightness), 0, 0, 0)], into: cb)
        guard let field = measuredDistanceField(of: emissionA, width: width, height: height,
                                                source: .alpha, threshold: 0.5,
                                                maxDistance: far, into: cb, pooled: pooled)
        else { return nil }

        // The field the ladder marches carries one more thing in its alpha: whether
        // the surface nearest each pixel gives off any light. That is what lets a ray
        // skip reading the emission of a wall it can already tell is dark, which is
        // most of what a ray meets. Every ladder marks the field again against the
        // emission it reads, since a bounce turns lit walls into emitters.
        guard let marked = acquireFilterTexture(width: width, height: height, pooled: pooled)
        else { return nil }
        let geometry = SIMD4<Float>(Float(probesX), Float(probesY), Float(width), Float(height))
        let litSky = SIMD4<Float>(sky.x * sky.w, sky.y * sky.w, sky.z * sky.w, sky.w)
        var emission = emissionA
        for bounce in 0...max(0, bounces) {
            encodeEffectFragment("ollin_light_mark", inputs: [field, emission], output: marked,
                                 params: [SIMD4<Float>(Float(width), Float(height), 0, 0)],
                                 into: cb)
            var read = front, write = back
            for rung in stride(from: rungs - 1, through: 0, by: -1) {
                let top = rung == rungs - 1
                encodeEffectFragment(
                    "ollin_light_cascade",
                    // At the top there is no rung above; the flag says so, and the
                    // scene stands in for the binding so it is never left unset.
                    inputs: [marked, emission, top ? emission : read], output: write,
                    params: [SIMD4<Float>(Float(rung), Float(rungs), Float(spacing), Float(spacing)),
                             geometry,
                             SIMD4<Float>(steps, top ? 1 : 0, Float(far), 0),
                             litSky],
                    into: cb)
                swap(&read, &write)
            }
            encodeEffectFragment("ollin_light_resolve", inputs: [read], output: output,
                                 params: [SIMD4<Float>(0, 0, Float(spacing), 0), geometry],
                                 into: cb)
            guard bounce < bounces, let other = emissionB else { break }
            encodeEffectFragment("ollin_light_bounce",
                                 inputs: [emission, scene, output, field], output: other,
                                 params: [SIMD4<Float>(1, 1.0 / 255, 0, 0),
                                          SIMD4<Float>(Float(width), Float(height), 0, 0)],
                                 into: cb)
            emissionB = emission
            emission = other
        }
        return output
    }

    /// Let the color of every drawn pixel out into the empty space around it
    /// until it settles: a Laplace solve whose sources are the layer's own
    /// marks, run coarse to fine so a color reaches across the whole layer in a
    /// few passes instead of one texel a pass.
    ///
    /// The constraints are carried down the ladder as a **premultiplied** pyramid
    /// rather than being resampled from the layer at each level, and that is what
    /// makes a hairline mark survive the coarse levels: box-averaging (color × w,
    /// w) keeps a texel's color exactly and lets its weight fall off, so a mark
    /// one texel wide still speaks at 32 across, where a plain downsample would
    /// have dropped it entirely.
    private func diffusedColorField(of input: MTLTexture, width: Int, height: Int,
                                    threshold: Double, sharpness: Double,
                                    into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        guard let sources = acquireFilterTexture(width: width, height: height, pooled: pooled)
        else { return nil }
        encodeEffectFragment("ollin_fx_diffuse_sources", inputs: [input], output: sources,
                             params: [SIMD4(Float(threshold), 0, 0, 0)], into: cb)
        // Not the convolution pyramid the seamless clone uses, and that is a real
        // difference rather than an oversight. A pyramid interpolates scattered
        // values: a source *votes*, weighted by how much of its texel it covers.
        // A relaxation's source *blocks*: it is held outright, so it walls off
        // what is on either side of it. Diffusion curves are named for that wall,
        // and under a pyramid a curve one texel wide stops dividing its two sides
        // (a red/blue probe came back with blue at 172 on the warm side, where it
        // has to stay under 110; `aCurveCarriesADifferentColorOnEachSide` pins it).
        // No weighting fixes it: at the coarse levels both sides land in the same
        // texel and get averaged, which is what a pyramid does and what a wall
        // must not do.
        //
        // The clone has no such wall to keep (its constraints are one closed rim
        // with nothing to separate), so it takes the faster solver and this keeps
        // the slower one.
        // `sharpness` buys V-cycles. Each takes about half of what is left of
        // the far field's error (a hairline's residual sits against its wall,
        // and the half of it that lands in the wall's own coarse block is
        // dropped at every level), so three leave a few percent and six leave
        // nothing a level can measure.
        return relaxedLaplaceField(sources: sources, width: width, height: height,
                                   cycles: 3 + Int((sharpness * 3).rounded()),
                                   into: cb, pooled: pooled)
    }

    /// The fitted kernels a convolution pyramid runs, one set per field it stands in
    /// for. Both h1 and g are symmetric, so only half of each is carried: h1's outer,
    /// inner and center taps, the h2 weight on what comes up from below, and g's outer
    /// and center taps. The numbers are the published fits, not tuning parameters: they
    /// are what makes the pyramid approximate its field rather than blur.
    enum ConvolutionKernel {
        /// The membrane: the field that is the average of its neighbors away from
        /// wherever it is held. What a soap film does, and what smooth interpolation
        /// from a rim of known values needs.
        case membrane

        var weights: (SIMD4<Float>, SIMD4<Float>) {
            switch self {
            case .membrane:
                return (SIMD4(0.1507146, 0.6835785, 1.0334191, 0.0269546),
                        SIMD4(0.0311849, 0.7752854, 0, 0))
            }
        }
    }

    /// Spread a texture of constraints into a field defined everywhere, as one pass
    /// down the sizes and one back up (a convolution pyramid).
    ///
    /// Constraints arrive premultiplied (value x weight, weight) and both parts pass
    /// through together, so the normalize at the end turns values held here and there
    /// into a value everywhere. That is what lets a rim one texel thick decide a
    /// picture a thousand texels wide: the pyramid carries the rim's *weight* down
    /// beside its value, and dividing at the top restores the scale.
    ///
    /// Cost is one pass per level each way, a couple of dozen for a 1080 layer and
    /// nearly all of them tiny, against the hundreds a relaxation needs, and it does
    /// not have a relaxation's problem of a thin constraint failing to insulate the
    /// coarse levels.
    func convolutionPyramidField(constraints: MTLTexture, kernel: ConvolutionKernel,
                                 width: Int, height: Int,
                                 into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        let (h, g) = kernel.weights
        let params = [h, g]

        // The pyramid's intermediates run in float32, and that is not tidiness.
        // The kernels are not normalized (h1 sums to about 2.7), so magnitudes
        // climb steeply on the way down and fall just as steeply on the way up,
        // and a layer's worth of levels walks straight out of half float at both
        // ends. Underflow is what shows: the weight channel reaches zero in the
        // deepest interior, the normalize has nothing to divide by, and the patch's
        // own color comes back raw as a ragged blob ringed by concentric ripples,
        // right where the answer should be smoothest. Rescaling h1 to sum to one is
        // exactly equivalent on paper (scale it by s, take h2 to h2 / s^4, and level
        // zero is unchanged) and no help at all in practice: it trades the overflow
        // end for the underflow end. Width is the fix, and it is only ever a
        // transient ladder of textures.
        //
        // Measured on a flat backdrop, where the answer is exactly the backdrop:
        // a disc of radius 240 on a 512 layer went from 179/255 worst error to 1.
        func pyramidTexture(_ w: Int, _ h: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                             width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .renderTarget]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        let wide: MTLPixelFormat = .rgba32Float

        var sizes: [(Int, Int)] = [(width, height)]
        while max(sizes[sizes.count - 1].0, sizes[sizes.count - 1].1) > 1 {
            let (w, hgt) = sizes[sizes.count - 1]
            sizes.append((max(1, w / 2), max(1, hgt / 2)))
        }

        // Down: each level is the one above it filtered and halved. Level 0 is the
        // constraints themselves, unfiltered, because the filter belongs to the step and not
        // to the input.
        var analysis: [MTLTexture] = [constraints]
        for level in 1 ..< sizes.count {
            let (lw, lh) = sizes[level]
            guard let out = pyramidTexture(lw, lh) else { return nil }
            encodeEffectFragment("ollin_cp_analyze", inputs: [analysis[level - 1]], output: out,
                                 params: params, into: cb, format: wide)
            analysis.append(out)
        }

        // Up: the top has nothing coarser to add, then each level adds its own
        // filtered detail to the level below it upsampled.
        let (tw, th) = sizes[sizes.count - 1]
        guard var carried = pyramidTexture(tw, th) else { return nil }
        encodeEffectFragment("ollin_cp_top", inputs: [analysis[sizes.count - 1]], output: carried,
                             params: params, into: cb, format: wide)
        for level in stride(from: sizes.count - 2, through: 0, by: -1) {
            let (lw, lh) = sizes[level]
            guard let out = pyramidTexture(lw, lh) else { return nil }
            encodeEffectFragment("ollin_cp_synthesize", inputs: [analysis[level], carried],
                                 output: out, params: params, into: cb, format: wide)
            carried = out
        }

        guard let field = acquireFilterTexture(width: width, height: height, pooled: pooled)
        else { return nil }
        encodeEffectFragment("ollin_cp_normalize", inputs: [carried], output: field,
                             params: params, into: cb)
        return field
    }

    /// The relaxation the diffusion filter runs: a coarse-to-fine cascade of
    /// Jacobi passes for a first guess, then multigrid V-cycles that solve for
    /// the correction, with every held texel a wall of zero correction. The
    /// constraints arrive premultiplied (value x weight, weight) and pass down
    /// the ladder in that form.
    ///
    /// The cascade alone is not a solve, and a centered probe curve hides
    /// that: it sits on a texel boundary at every power-of-two level, so its
    /// two sides never share a texel. Off that alignment they do, from about
    /// 33 across down, and the texel holds their mean as a hard wall; a few
    /// passes per finer level reach a few texels, so a region held by one side
    /// of the curve alone comes back the mean of both, at any `sharpness`. The
    /// cycles are what put the far side right, and
    /// `aCurveHoldsItsFarSideOffTheAlignment` pins it.
    private func relaxedLaplaceField(sources: MTLTexture, width: Int, height: Int,
                                     cycles: Int,
                                     into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        // The ladder of sizes, coarsest first, each half the next. The finest
        // level is the layer itself. It runs all the way down to a few texels
        // across: one Jacobi pass averages a texel with its neighbors, so the
        // error falls like the square of the size, and a few dozen passes
        // settle a 4-across picture completely.
        var sizes: [(Int, Int)] = [(width, height)]
        while min(sizes[0].0, sizes[0].1) > 4 {
            sizes.insert((max(1, sizes[0].0 / 2), max(1, sizes[0].1 / 2)), at: 0)
        }
        func texel(_ level: Int) -> SIMD4<Float> {
            SIMD4(1 / Float(sizes[level].0), 1 / Float(sizes[level].1), 0, 0)
        }
        func fresh(_ level: Int) -> MTLTexture? {
            acquireFilterTexture(width: sizes[level].0, height: sizes[level].1, pooled: pooled)
        }

        // The constraint pyramid, built downward so every level sees every mark.
        var pyramid: [MTLTexture] = [sources]
        for level in stride(from: sizes.count - 2, through: 0, by: -1) {
            guard let smaller = fresh(level) else { return nil }
            encodeEffectFragment("ollin_fx_diffuse_reduce", inputs: [pyramid[0]], output: smaller,
                                 params: [texel(level + 1)], into: cb)
            pyramid.insert(smaller, at: 0)
        }

        // The first guess: the cascade. The bottom of the ladder takes the
        // passes, and every level above inherits a settled answer and smooths
        // the detail its own size adds (the constraints stand in as the first
        // level's guess; their empty texels read black and wash out at once).
        var solved: MTLTexture? = nil
        var finest: (MTLTexture, MTLTexture)? = nil
        for level in sizes.indices {
            let isFinest = level == sizes.count - 1
            let iterations = isFinest ? 4 : (level < 3 ? 40 : 14)
            guard let texA = fresh(level), let texB = fresh(level) else { return nil }
            if isFinest { finest = (texA, texB) }
            var read = solved ?? pyramid[level]
            for i in 0..<iterations {
                let out = i % 2 == 0 ? texA : texB
                encodeEffectFragment("ollin_fx_diffuse_jacobi", inputs: [pyramid[level], read],
                                     output: out, params: [texel(level)], into: cb)
                read = out
            }
            solved = read
        }
        guard var u = solved, let pair = finest else { return nil }
        let top = sizes.count - 1
        guard top > 0 else { return u }

        // The V-cycles. Per level below the top: the residual the level was
        // handed, the residual it hands down after its own correction, and a
        // correction ping-pong pair.
        var handed: [MTLTexture?] = Array(repeating: nil, count: top)
        var passed: [MTLTexture?] = Array(repeating: nil, count: top)
        var corrA: [MTLTexture?] = Array(repeating: nil, count: top)
        var corrB: [MTLTexture?] = Array(repeating: nil, count: top)
        for level in 0..<top {
            handed[level] = fresh(level); passed[level] = fresh(level)
            corrA[level] = fresh(level); corrB[level] = fresh(level)
        }
        guard let fineResidual = fresh(top),
              handed.allSatisfy({ $0 != nil }), passed.allSatisfy({ $0 != nil }),
              corrA.allSatisfy({ $0 != nil }), corrB.allSatisfy({ $0 != nil })
        else { return nil }
        let preSmooth = 2, coarsePreSmooth = 4, postSmooth = 3, bottomSmooth = 30
        var correction: [MTLTexture?] = Array(repeating: nil, count: top)

        func relax(_ passes: Int) {
            for _ in 0..<passes {
                let out = u === pair.0 ? pair.1 : pair.0
                encodeEffectFragment("ollin_fx_diffuse_jacobi", inputs: [pyramid[top], u],
                                     output: out, params: [texel(top)], into: cb)
                u = out
            }
        }
        // `passes` steps on a level's correction equation, from nothing or
        // from the correction it already holds.
        func correct(_ level: Int, passes: Int, fromNothing: Bool) {
            var current = correction[level]
            for i in 0..<passes {
                let out = (current === corrA[level]) ? corrB[level]! : corrA[level]!
                let none: Float = (i == 0 && fromNothing) ? 1 : 0
                encodeEffectFragment("ollin_fx_diffuse_correct",
                                     inputs: [pyramid[level], handed[level]!, current ?? handed[level]!],
                                     output: out,
                                     params: [SIMD4(texel(level).x, texel(level).y, none, 0)],
                                     into: cb)
                current = out
            }
            correction[level] = current
        }

        for _ in 0..<cycles {
            relax(preSmooth)
            encodeEffectFragment("ollin_fx_diffuse_defect", inputs: [pyramid[top], pyramid[top], u],
                                 output: fineResidual, params: [texel(top)], into: cb)
            // Down: restrict the residual, correct, and hand down what is left.
            for level in stride(from: top - 1, through: 0, by: -1) {
                let above = level == top - 1 ? fineResidual : passed[level + 1]!
                encodeEffectFragment("ollin_fx_diffuse_restrict", inputs: [pyramid[level], above],
                                     output: handed[level]!, params: [texel(level + 1)], into: cb)
                correct(level, passes: level == 0 ? bottomSmooth : coarsePreSmooth, fromNothing: true)
                if level > 0 {
                    encodeEffectFragment("ollin_fx_diffuse_defect",
                                         inputs: [pyramid[level], handed[level]!, correction[level]!],
                                         output: passed[level]!,
                                         params: [SIMD4(texel(level).x, texel(level).y, 1, 0)], into: cb)
                }
            }
            // Up: add each level's correction to the one above and smooth again.
            for level in 1..<top {
                let out = (correction[level] === corrA[level]) ? corrB[level]! : corrA[level]!
                encodeEffectFragment("ollin_fx_diffuse_prolong",
                                     inputs: [pyramid[level], correction[level - 1]!, correction[level]!],
                                     output: out, params: [texel(level)], into: cb)
                correction[level] = out
                correct(level, passes: postSmooth, fromNothing: false)
            }
            let out = u === pair.0 ? pair.1 : pair.0
            encodeEffectFragment("ollin_fx_diffuse_prolong",
                                 inputs: [pyramid[top], correction[top - 1]!, u],
                                 output: out, params: [texel(top)], into: cb)
            u = out
            relax(postSmooth)
        }
        return u
    }

    /// Solve the interior-inflation field of `input`'s alpha shape (a constant-
    /// source Poisson problem, zero at the silhouette) as coarse-to-fine Jacobi
    /// relaxation passes, and hand back the normalized silhouette ramp
    /// R = 1 − u/u_max (1 at the edge, 0 at the deepest interior; 1 outside).
    /// Coarse levels converge the pillow's bulk cheaply; each finer level seeds
    /// from the previous solution (the pass reads its predecessor by uv, so the
    /// upsample is a free bilinear sample) and refines the boundary.
    private func poissonInteriorField(of input: MTLTexture, width: Int, height: Int,
                                      into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        guard let mask = acquireFilterTexture(width: width, height: height, pooled: pooled)
        else { return nil }
        encodeEffectFragment("ollin_fx_alpha_mask", inputs: [input], output: mask,
                             params: [], into: cb)

        let aspect = Double(width) / Double(max(1, height))
        // The longer side follows the layer's shape, and is held to a texture:
        // a layer a hundred times wider than tall would ask for more.
        func dims(_ minSide: Int) -> (Int, Int) {
            width >= height
                ? (min(Image.maxSide, max(1, Int((Double(minSide) * aspect).rounded()))), minSide)
                : (minSide, min(Image.maxSide, max(1, Int((Double(minSide) / aspect).rounded()))))
        }

        var solved: MTLTexture? = nil
        var solveDims = (0, 0)
        for (minSide, iterations) in [(32, 24), (64, 16), (128, 10), (256, 8)] {
            let (lw, lh) = dims(minSide)
            guard let texA = acquireFilterTexture(width: lw, height: lh, pooled: pooled),
                  let texB = acquireFilterTexture(width: lw, height: lh, pooled: pooled)
            else { return nil }
            var read = solved ?? mask
            for i in 0..<iterations {
                let out = i % 2 == 0 ? texA : texB
                let seedZero: Float = (solved == nil && i == 0) ? 1 : 0
                encodeEffectFragment("ollin_fx_poisson_jacobi", inputs: [mask, read], output: out,
                                     params: [SIMD4(1 / Float(lw), 1 / Float(lh), 0.05, seedZero)],
                                     into: cb)
                read = out
            }
            solved = read
            solveDims = (lw, lh)
        }
        guard let u = solved else { return nil }

        // Reduce to the field's peak (the normalizer), then bake the ramp.
        var peak = u
        var (mw, mh) = solveDims
        while mw > 1 || mh > 1 {
            let nw = max(1, mw / 4), nh = max(1, mh / 4)
            guard let out = acquireFilterTexture(width: nw, height: nh, pooled: pooled)
            else { return nil }
            encodeEffectFragment("ollin_fx_max_reduce", inputs: [peak], output: out,
                                 params: [SIMD4(1 / Float(mw), 1 / Float(mh), 0, 0)], into: cb)
            peak = out
            (mw, mh) = (nw, nh)
        }
        guard let field = acquireFilterTexture(width: solveDims.0, height: solveDims.1,
                                               pooled: pooled) else { return nil }
        encodeEffectFragment("ollin_fx_poisson_normalize", inputs: [u, peak, mask], output: field,
                             params: [], into: cb)
        return field
    }

    /// Extract `input`'s alpha as a grayscale mask and Gaussian-blur it into the
    /// smooth interior/halo field(s) the alpha-shape design filters read. Sigmas
    /// are fractions of the layer's shorter side; the second is optional.
    private func blurredAlphaFields(of input: MTLTexture, width: Int, height: Int,
                                    sigmas: (Double, Double?), into cb: MTLCommandBuffer,
                                    pooled: Bool) -> (MTLTexture, MTLTexture?)? {
        guard let mask = acquireFilterTexture(width: width, height: height, pooled: pooled),
              let wide = acquireFilterTexture(width: width, height: height, pooled: pooled)
        else { return nil }
        encodeEffectFragment("ollin_fx_alpha_mask", inputs: [input], output: mask,
                             params: [], into: cb)
        let side = Double(min(width, height))
        let wideBlur = MPSImageGaussianBlur(device: device, sigma: Float(sigmas.0 * side))
        wideBlur.edgeMode = .clamp
        wideBlur.encode(commandBuffer: cb, sourceTexture: mask, destinationTexture: wide)
        var tight: MTLTexture? = nil
        if let s2 = sigmas.1 {
            guard let t = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            let tightBlur = MPSImageGaussianBlur(device: device, sigma: Float(s2 * side))
            tightBlur.edgeMode = .clamp
            tightBlur.encode(commandBuffer: cb, sourceTexture: mask, destinationTexture: t)
            tight = t
        }
        return (wide, tight)
    }

    /// Run one two-input `op` (mask / displace / mix) over `base` modulated by `aux`
    /// into a freshly acquired output texture, the multi-input sibling of
    /// `applyFilter`. Each is a single fullscreen fragment pass binding both layers,
    /// reading premultiplied-linear and writing the same. The two inputs may differ
    /// in size; the fragment samples by normalized coordinates, so it doesn't matter.
    private func applyCombine(_ op: Combine, base: MTLTexture, aux: MTLTexture,
                              depth: DepthReconstruction? = nil, normals: MTLTexture? = nil,
                              width: Int, height: Int, scale: Double = 1,
                              into cb: MTLCommandBuffer, pooled: Bool) -> MTLTexture? {
        let measure = LayerMeasure(width: width, height: height, scale: scale)
        if let single = op.singlePass(width: width, height: height, scale: scale,
                                      resolve: effectiveQuality) {
            return encodeSinglePass(single, layers: [base, aux], width: width, height: height,
                                    into: cb, pooled: pooled)
        }
        switch op.kind {
        case let .shader(shader):
            guard let output = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            guard encodeUserShader(shader, variant: .combine, inputs: [base, aux], output: output,
                                   width: width, height: height, scale: scale, into: cb) else {
                releaseFilterTexture(output, pooled: pooled)
                return base
            }
            return output
        case .mask, .displace, .lineIntegralConvolution, .disperse, .mix, .paintMix, .anaglyph, .wipe:
            return nil   // encoded from `singlePass` above
        case let .seamlessClone(amount, threshold):
            // Three passes and no new solver: read the patch's rim as boundary values,
            // settle them on the shared Laplace ladder, add the answer back under the
            // patch. The rim carries a *signed* difference (base minus patch), which the
            // linear-float intermediates hold and the ladder's premultiplied averaging
            // preserves down the pyramid, so a one-texel ring still speaks at the
            // coarse sizes where the field is actually settled.
            guard let boundary = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            encodeEffectFragment("ollin_fx_clone_boundary", inputs: [base, aux], output: boundary,
                                 params: [SIMD4(1 / Float(width), 1 / Float(height),
                                                Float(threshold), 0)], into: cb)
            guard let membrane = convolutionPyramidField(constraints: boundary, kernel: .membrane,
                                                         width: width, height: height,
                                                         into: cb, pooled: pooled),
                  let out = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            encodeEffectFragment("ollin_fx_seamless_clone", inputs: [base, aux, membrane],
                                 output: out,
                                 params: [SIMD4(Float(amount), Float(threshold), 0, 0)], into: cb)
            return out
        case let .defocus(focus, range, canvasBlur, quality, blades, irisAngle, catsEye):
            // The canvas depth of field's own gather over a layer (`applyDepthOfField`
            // runs the same passes), fed by the layer prepass, which reads the aux
            // depth map and resolves its anti-aliased rims to their nearer side, and
            // the ramp law: zero blur inside `focus +- range`, growing with the
            // distance from the band to reach `maxBlur` (canvas pixels, turned here
            // into the texels the gather walks) at the map's ends. The tile passes bound how far each pixel gathers,
            // and the median after the gather takes out the disc grain the moved
            // spiral leaves. The shape of the opening goes in the spare slots: the
            // blade count falls back to the camera that drew the depth layer, so a
            // scene defocused by its own depth uses the same iris its flare ghosts
            // and its path-traced export do; a hand-drawn depth map carries no camera,
            // so it stays round until the call names a blade count itself. `maxBlur`
            // under half a pixel is a pass-through, so the op is free to leave in.
            // Held to the layer's longer side, as the canvas blur's cap is. The ramp
            // reaches the cap at the map's ends, so a held cap is a gentler ramp too.
            let maxBlur = Self.heldBlurCap(measure.inTexels(canvasBlur), width: width, height: height)
            guard maxBlur >= 0.5 else { return base }
            let taps = Float(resolveDofTaps(quality))
            let irisBlades = Double(max(0, blades ?? depth?.apertureBlades ?? 0))
            let irisReach = irisBlades >= 3 ? (Double.pi / (irisBlades * sin(.pi / irisBlades) * cos(.pi / irisBlades))).squareRoot() : 1
            let k = max(8, Int((Double(maxBlur + 1) * irisReach).rounded(.up)) + 1)
            let lens = SIMD4<Float>(0, 1, 0, 0)
            let band = SIMD4<Float>(Float(focus), Float(range), Float(maxBlur), Float(k))
            let shape = SIMD4<Float>(1 / Float(width), 1 / Float(height), taps, Float(irisBlades))
            let law = SIMD4<Float>(0, 1, Float(irisAngle), Float(catsEye))
            guard let coc = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let slopes = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let gathered = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let out = acquireFilterTexture(width: width, height: height, pooled: pooled)
            else { return nil }
            encodeEffectFragment("ollin_fx_lens_dof_layer_prepass", inputs: [aux], output: coc,
                                 params: [lens, band, shape], into: cb)
            // The blur's slope across each surface, for the gather's Jacobian.
            encodeEffectFragment("ollin_fx_lens_dof_slope", inputs: [coc], output: slopes,
                                 params: [lens], into: cb)
            // Small bright sources come out of the gather's input and are drawn after
            // it as discs of their own, as on the canvas, under this op's ramp law
            // and through its iris. The gather reads the flattened layer.
            let sprites = lensSpritesEnabled
                ? encodeLensSpriteCollect(resolved: base, coc: coc, width: width, height: height,
                                          params: [lens, band, shape],
                                          iris: SIMD4(1, Float(irisAngle), Float(catsEye), 0),
                                          into: cb, pooled: pooled)
                : nil
            let gatherBase = sprites?.flattened ?? base
            guard let reach = encodeLensTiles(coc: coc, base: gatherBase, width: width, height: height, k: k,
                                              lens: lens, band: band, into: cb, pooled: pooled)
            else { return nil }
            encodeEffectFragment(Self.lensGatherFragment(blades: Int(irisBlades)),
                                 inputs: [gatherBase, coc, reach, gatherBase, coc, slopes, slopes], output: gathered,
                                 params: [lens, band, shape, law], into: cb)
            encodeEffectFragment("ollin_fx_lens_dof_median", inputs: [gathered, coc], output: out,
                                 params: [lens, band, shape], into: cb)
            if let sprites {
                encodeLensSprites(sprites, coc: coc, reach: reach, output: out,
                                  params: [lens, band, shape], into: cb)
            }
            return out
        case let .ambientOcclusion(radius, intensity, bias, quality):
            // Two passes: a hemisphere-kernel occlusion estimate (rebuilding view-space
            // position + normal from the aux depth, with the camera geometry stamped on
            // the depth layer, a neutral perspective when the aux carries none, e.g. a
            // hand-drawn depth map), then a depth-aware blur that softens it and multiplies
            // the base. The sample budget is passed in the texel row's third slot, as the
            // bokeh gather's does.
            let samples = Float(resolveSSAOSamples(quality))
            let texel = SIMD4<Float>(1 / Float(width), 1 / Float(height), samples, 0)
            let d = depth ?? .neutral
            guard let aoTex = acquireFilterTexture(width: width, height: height, pooled: pooled),
                  let out = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            // The mesh-normal G-buffer at texture index 1 (depth stays 0) when it was
            // captured: the shader reads a true view-space normal instead of reconstructing
            // one from depth. A never-sampled stand-in (the depth) keeps the binding valid
            // otherwise, gated by the `hasNormals` flag in params[0].w.
            let hasNormals: Float = normals != nil ? 1 : 0
            encodeEffectFragment("ollin_fx_ssao", inputs: [aux, normals ?? aux], output: aoTex,
                                 params: [SIMD4(Float(radius), Float(intensity), Float(bias), hasNormals), texel,
                                          SIMD4(d.near, d.far, d.tanHalfFovX, d.tanHalfFovY),
                                          SIMD4(d.principalX, d.principalY, d.isPerspective ? 1 : 0, 0)],
                                 into: cb)
            encodeEffectFragment("ollin_fx_ssao_blur", inputs: [base, aoTex, aux], output: out,
                                 params: [SIMD4(Float(intensity), 0, 0, 0), texel], into: cb)
            return out
        case let .light(reach, brightness, bounces, sky, quality):
            return radianceCascades(scene: base, lights: aux, width: width, height: height,
                                    reach: reach.map(measure.inTexels), brightness: brightness, bounces: bounces,
                                    sky: sky, quality: quality, into: cb, pooled: pooled)
        case let .screenSpaceReflections(intensity, maxDistance, thickness, roughness, fresnel, edgeFade, quality):
            // Four passes: a screen-space ray march (rebuilding view-space position + normal from
            // the aux depth, reflecting the eye ray about the normal, then marching until it
            // crosses the depth buffer) writes a premultiplied reflection; a depth-aware,
            // roughness-scaled blur softens it; a temporal pass reprojects last frame's reflection
            // and accumulates it (killing the contact-seam flicker that no spatial filter removes);
            // a final pass composites the accumulated reflection over the base. The march/blur/
            // temporal run at a quality-resolved fraction of the resolution and the composite
            // upsamples back to full, so live trades reflection resolution for frame rate while
            // export resolves to full (snapshots and exported art are never downscaled). The
            // camera geometry is passed in params[2..3] byte-for-byte as SSAO's does; the
            // march budget is passed in the texel row's third slot.
            let steps = Float(resolveSSRSteps(quality))
            let scale = resolveSSRScale(quality)
            let sw = max(1, Int((Double(width) * scale).rounded()))
            let sh = max(1, Int((Double(height) * scale).rounded()))
            let texel = SIMD4<Float>(1 / Float(sw), 1 / Float(sh), steps, Float(fresnel))
            let d = depth ?? .neutral
            let occurrence = ssrOccurrenceThisFrame[op.sourceID, default: 0]
            ssrOccurrenceThisFrame[op.sourceID] = occurrence + 1
            let slotKey = SSRSlotKey(source: op.sourceID, occurrence: occurrence)
            guard let reflTex = acquireFilterTexture(width: sw, height: sh, pooled: pooled),
                  let reflBlur = acquireFilterTexture(width: sw, height: sh, pooled: pooled),
                  let slot = ssrHistorySlot(key: slotKey, width: sw, height: sh, into: cb),
                  let out = acquireFilterTexture(width: width, height: height, pooled: pooled) else { return nil }
            let hasNormals: Float = normals != nil ? 1 : 0
            let front = slot.flipped ? slot.b : slot.a
            let back  = slot.flipped ? slot.a : slot.b
            if statefulEncodeIsRepeat && slot.valid {
                // The frame's first encode already traced, blended, and flipped: the
                // front holds this frame's accumulated reflection. Re-blending would
                // advance the EMA twice per displayed frame and hand a recorder a
                // frame one temporal step ahead of the screen; composite only.
                encodeEffectFragment("ollin_fx_ssr_composite", inputs: [base, front], output: out,
                                     params: [SIMD4(0, 0, 0, 0),
                                              SIMD4(1 / Float(width), 1 / Float(height), 0, 0)], into: cb)
                return out
            }
            // Pass 1: trace the premultiplied reflection.
            encodeEffectFragment("ollin_fx_ssr", inputs: [base, aux, normals ?? aux], output: reflTex,
                                 params: [SIMD4(Float(intensity), Float(maxDistance), Float(thickness), hasNormals),
                                          texel,
                                          SIMD4(d.near, d.far, d.tanHalfFovX, d.tanHalfFovY),
                                          SIMD4(d.principalX, d.principalY, d.isPerspective ? 1 : 0, 0),
                                          SIMD4(Float(edgeFade), Float(roughness), 6, 0)],
                                 into: cb)
            // Pass 2: roughness blur, reflection only (composite flag 0).
            encodeEffectFragment("ollin_fx_ssr_resolve", inputs: [base, reflTex, aux], output: reflBlur,
                                 params: [SIMD4(Float(roughness), 0, 0, 0), texel], into: cb)
            // Pass 3: temporal accumulation into the history back buffer (reading the front +
            // last frame's view·projection), then advance the slot's previous transform.
            let alpha = slot.valid ? Float(resolveSSRAlpha(quality)) : 0
            let iv = d.inverseView, pv = slot.previousViewProjection
            encodeEffectFragment("ollin_fx_ssr_temporal", inputs: [reflBlur, aux, front], output: back,
                                 params: [SIMD4(1 / Float(sw), 1 / Float(sh), alpha, slot.valid ? 1 : 0),
                                          SIMD4(0, 0, 0, 0),
                                          SIMD4(d.near, d.far, d.tanHalfFovX, d.tanHalfFovY),
                                          SIMD4(d.principalX, d.principalY, d.isPerspective ? 1 : 0, 0),
                                          iv.columns.0, iv.columns.1, iv.columns.2, iv.columns.3,
                                          pv.columns.0, pv.columns.1, pv.columns.2, pv.columns.3],
                                 into: cb)
            slot.previousViewProjection = d.viewProjection
            slot.valid = true
            ssrHistoryUsedThisFrame.insert(slotKey)
            // Pass 4: composite the accumulated reflection (upsampled from `back`) over the base.
            encodeEffectFragment("ollin_fx_ssr_composite", inputs: [base, back], output: out,
                                 params: [SIMD4(0, 0, 0, 0),
                                          SIMD4(1 / Float(width), 1 / Float(height), 0, 0)], into: cb)
            return out
        }
    }

    /// Evolve a `SimField` one frame: inject the drawn `seed` onto the `state` (the
    /// front buffer), then run the sim's step fragment N times, ping-ponging between
    /// two scratch textures and landing the last step in `output` (the back buffer).
    /// All fragment passes on the effect pipeline, reading/writing the float field.
    private func runSimulation(_ sim: Sim, state: MTLTexture, seed: MTLTexture, output: MTLTexture,
                               modulation: MTLTexture? = nil, inputs: [MTLTexture] = [], age: Int = 0,
                               sampler: MTLSamplerState? = nil, format: MTLPixelFormat? = nil,
                               wrapsX: Bool = false, wrapsY: Bool = false,
                               width: Int, height: Int, scale: Double = 1,
                               into cb: MTLCommandBuffer, pooled: Bool) {
        // The scratch pair matches the field's precision, or a `.float32` state would
        // lose its low bits on every pass through a half-float intermediate.
        guard let s0 = acquireFilterTexture(width: width, height: height, pooled: pooled, format: format),
              let s1 = acquireFilterTexture(width: width, height: height, pooled: pooled, format: format) else { return }
        let texel = SIMD4<Float>(1 / Float(width), 1 / Float(height), 0, 0)
        let steps = max(1, sim.substeps)
        if let kernel = sim.userKernel {
            // A kernel of the sketch's own: its inject (or the data inject) lays the
            // marks onto the state, then its step runs the substeps. The kernels read
            // the state through the field's edge sampler and see the pass index, the
            // age, and the substep count in the rows the wrapper appends after their
            // own parameters.
            func simRows(pass: Int) -> [SIMD4<Float>] {
                [SIMD4(texel.x, texel.y, Float(pass), ShaderSeed.age(age)),
                 SIMD4(Float(steps), Float(inputs.count), 0, 0)]
            }
            if let inject = kernel.inject {
                encodeUserShader(inject, variant: .simInject, inputs: [state, seed] + inputs, output: s0,
                                 width: width, height: height, scale: scale, into: cb,
                                 format: format, sampler: sampler, extraRows: simRows(pass: 0))
            } else {
                encodeEffectFragment(sim.injectFragment, inputs: [state, seed], output: s0,
                                     params: [texel], into: cb, format: format, sampler: sampler)
            }
            var read = s0
            for i in 0..<steps {
                let write = (i == steps - 1) ? output : (read === s0 ? s1 : s0)
                encodeUserShader(kernel.step, variant: .simStep, inputs: [read] + inputs, output: write,
                                 width: width, height: height, scale: scale, into: cb,
                                 format: format, sampler: sampler, extraRows: simRows(pass: i))
                read = write
            }
            return
        }
        // Inject the seed marks onto the current state (composited by the seed's
        // alpha, or added, per the sim's inject fragment). The sim's parameter rows
        // are bound too, for the injects that read one (the sandpile's pour); the rest
        // never look past the texel row.
        encodeEffectFragment(sim.injectFragment, inputs: [state, seed], output: s0,
                             params: [texel] + sim.params, into: cb, format: format, sampler: sampler)
        // Step: read s0, ping-pong s0↔s1 between steps, write the final step into the
        // back buffer. Read and write are always distinct, so there's no in-pass hazard.
        // With a modulation map (and a sim that has a modulated variant), the map is bound
        // as a second input and the variant fragment lerps the parameters per texel;
        // without one, the plain fragment encodes exactly as it always has.
        let step: (name: String, extra: [MTLTexture])
        if let map = modulation, let modulated = sim.modulatedStepFragment {
            step = (modulated, [map])
        } else {
            step = (sim.stepFragment, [])
        }
        var read = s0
        for i in 0..<steps {
            let write = (i == steps - 1) ? output : (read === s0 ? s1 : s0)
            // The texel row's z and w carry the pass index and the field's frame
            // age for a step that alternates or hashes by pass (the falling sand's
            // block tiling and friction coin). Every other step reads only xy.
            let row = SIMD4<Float>(texel.x, texel.y, Float(i), ShaderSeed.age(age))
            encodeEffectFragment(step.name, inputs: [read] + step.extra, output: write,
                                 params: [row] + sim.params + sim.fieldRows(wrapsX: wrapsX, wrapsY: wrapsY),
                                 into: cb, format: format, sampler: sampler)
            read = write
        }
    }

    /// The sampler a simulation field's `edge` binds for its passes: the image
    /// sampler's filtering (linear, no anisotropy, the passes name level 0) with the
    /// address mode per axis the field asked for. One per edge shape, kept.
    func simSampler(for edge: FieldEdge) -> MTLSamplerState? {
        let key = (edge.wrapsX ? 1 : 0) | (edge.wrapsY ? 2 : 0)
        if let cached = simSamplers[key] { return cached }
        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.mipFilter = .linear
        desc.sAddressMode = edge.wrapsX ? .repeat : .clampToEdge
        desc.tAddressMode = edge.wrapsY ? .repeat : .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: desc) else { return nil }
        simSamplers[key] = sampler
        return sampler
    }

    /// The 1x1 transparent-black texture a kernel's missing input binds.
    /// Copy each filtered layer a sim read this frame into its field's slot, now
    /// that the filters have resolved, for the field's next step to read. A layer
    /// that did not resolve leaves its slot empty, so the next step reads zero
    /// rather than an older frame.
    private func keepDelayedInputs(into cb: MTLCommandBuffer) {
        defer { delayedInputsThisFrame.removeAll(keepingCapacity: true) }
        if delayedInputSlots.contains(where: { $0.value.owner == nil }) {
            delayedInputSlots = delayedInputSlots.filter { $0.value.owner != nil }
        }
        guard !delayedInputsThisFrame.isEmpty else { return }
        var blit: MTLBlitCommandEncoder?
        for (field, index, layer) in delayedInputsThisFrame {
            let id = ObjectIdentifier(field)
            let slot = delayedInputSlots[id] ?? DelayedInputSlot(owner: field)
            delayedInputSlots[id] = slot
            guard let source = layer.texture else {
                slot.textures[index] = nil
                continue
            }
            var kept = slot.textures[index]
            if kept == nil || kept!.width != source.width || kept!.height != source.height
                || kept!.pixelFormat != source.pixelFormat {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: source.pixelFormat, width: source.width, height: source.height,
                    mipmapped: false)
                desc.usage = [.shaderRead]
                desc.storageMode = .private
                kept = device.makeTexture(descriptor: desc)
                slot.textures[index] = kept
            }
            guard let kept else { continue }
            if blit == nil { blit = cb.namedBlitEncoder() }
            blit?.copy(from: source, to: kept)
        }
        blit?.endEncoding()
    }

    // MARK: Layer histories (the slit scan's ring)

    /// `history`'s ring at the scanned layer's size and format, allocated on
    /// first use, a size or format change, or after the address was reused by
    /// another history, and cleared to transparent so a slice not yet written
    /// reads as nothing rather than as what the memory held.
    private func layerHistorySlot(for history: LayerHistory, width: Int, height: Int,
                                  format: MTLPixelFormat, into cb: MTLCommandBuffer) -> LayerHistorySlot? {
        let id = ObjectIdentifier(history)
        if let slot = layerHistorySlots[id], slot.owner === history, slot.w == width, slot.h == height,
           slot.format == format, slot.capacity == history.capacity {
            return slot
        }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = format
        desc.width = width
        desc.height = height
        desc.arrayLength = history.capacity
        desc.usage = [.shaderRead]
        desc.storageMode = .private
        guard let array = device.makeTexture(descriptor: desc) else { return nil }
        if let blit = cb.namedBlitEncoder() {
            // A fill of zero bytes is transparent black in every float format.
            let bytesPerRow = width * (format == .rgba32Float ? 16 : 8)
            let zeros = device.makeBuffer(length: bytesPerRow * height, options: .storageModePrivate)
            if let zeros {
                blit.fill(buffer: zeros, range: 0..<zeros.length, value: 0)
                for slice in 0..<history.capacity {
                    blit.copy(from: zeros, sourceOffset: 0, sourceBytesPerRow: bytesPerRow,
                              sourceBytesPerImage: zeros.length,
                              sourceSize: MTLSize(width: width, height: height, depth: 1),
                              to: array, destinationSlice: slice, destinationLevel: 0,
                              destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                }
            }
            blit.endEncoding()
        }
        let slot = LayerHistorySlot(array: array, w: width, h: height, format: format,
                                    capacity: history.capacity, owner: history)
        layerHistorySlots[id] = slot
        return slot
    }

    // MARK: Layer readbacks (a layer's pixels, or its cell tones, to the CPU)

    /// Copy out what the sketch asked to read back this frame, inside the
    /// frame's own command buffer: a layer's pixels through the present pass
    /// into a display texture of the layer's size and a blit into a shared
    /// buffer (the frame grab's road, so the bytes are the layer as it would be
    /// shown), or its cell tones through the reduction kernel straight into a
    /// shared buffer. The delivery is arranged for when the GPU is done; a
    /// headless drive delivers it itself after its wait. A frame nobody asks
    /// lets go of the storage.
    private func encodeLayerReadbacks(_ drawer: Drawer, into cb: MTLCommandBuffer) {
        guard !drawer.layerReadbacks.isEmpty else {
            releaseLayerReadbackStorage()
            return
        }
        // A repeated encode of the same frame delivers nothing new.
        if statefulEncodeIsRepeat { return }
        var items: [LayerReadbackBatch.Item?] = []
        for request in drawer.layerReadbacks {
            let target = request.target
            // A plain layer the frame drew nothing into has nothing to read: its
            // handle may still name the texture of an earlier frame, which is
            // the pool's by now.
            // A layer's depth is read through its carrier, and stands for the layer.
            let layer = target.carrierOf ?? target
            let leftAlone = layer.isPlainLayer && !drawer.renderTargets.contains(where: { $0 === layer })
            guard !leftAlone, let source = target.texture else {
                items.append(nil)
                continue
            }
            let width = source.width, height = source.height
            switch request.kind {
            case .pixels:
                guard let texture = takeReadbackTexture(width: width, height: height),
                      let presentEncoder = countedEncoder(cb, presentPass(into: texture),
                                                          caller: "layer snapshot") else {
                    items.append(nil)
                    continue
                }
                // A renderer whose frames go to an HDR video writes them as PQ
                // codes with no alpha, which are not a picture's colors: the
                // snapshot is the same light as the extended output's.
                encodePresent(from: source, drawer: drawer, into: presentEncoder, alpha: .premultiplied,
                              encoding: presentEncoding == .pqRec2020 ? .linearDisplayP3Extended : nil)
                presentEncoder.endEncoding()
                let bytesPerRow = width * displayBytesPerPixel
                let byteCount = bytesPerRow * height
                guard let buffer = takeReadbackBuffer(length: byteCount),
                      let blit = cb.namedBlitEncoder() else {
                    readbackTextures.append(texture)
                    items.append(nil)
                    continue
                }
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: buffer, destinationOffset: 0,
                          destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
                blit.endEncoding()
                items.append(.init(kind: .pixels, width: width, height: height,
                                   buffer: buffer, texture: texture))
            case let .cells(columns, rows):
                let byteCount = columns * rows * MemoryLayout<SIMD4<Float>>.stride
                guard columns >= 1, rows >= 1, let buffer = takeReadbackBuffer(length: byteCount) else {
                    items.append(nil)
                    continue
                }
                encodeLayerCells(from: source, columns: columns, rows: rows, drawer: drawer,
                                 into: buffer, cb: cb)
                items.append(.init(kind: request.kind, width: width, height: height,
                                   buffer: buffer, texture: nil))
            }
        }
        let batch = LayerReadbackBatch(items: items, askers: drawer.layerReadbacks.map(\.askers), drawer: drawer)
        pendingLayerReadbacks.append(batch)
        // Command buffers complete in the order they were committed and the run
        // loop runs its blocks in order, so deliveries land in frame order; the
        // run loop rather than the main queue so a frame lands during a drag or
        // a test's wait, and a wake-up so it lands as soon as the GPU is done.
        // The block holds the batch weakly: an export delivers each frame's
        // reads itself and never turns the run loop, so a block that held its
        // batch would keep every frame's buffers until the export was over.
        // `pendingLayerReadbacks` holds a batch until it is delivered.
        cb.addCompletedHandler { [weak self, weak batch] _ in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    if let batch { self?.finishLayerReadbacks(batch) }
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// The glyph mosaic's cell tones off a layer: one threadgroup per cell of
    /// the `columns` by `rows` grid averages the cell's texels, each encoded as
    /// the present would store it, into `buffer` (one `float4` a cell).
    private func encodeLayerCells(from source: MTLTexture, columns: Int, rows: Int, drawer: Drawer,
                                  into buffer: MTLBuffer, cb: MTLCommandBuffer) {
        guard let state = try? libraryComputePipeline("ollin_layer_cells"),
              let encoder = cb.namedComputeEncoder() else { return }
        var present = presentUniforms(for: drawer, alpha: .premultiplied)
        var grid = SIMD4<UInt32>(UInt32(columns), UInt32(rows), UInt32(source.width), UInt32(source.height))
        encoder.setComputePipelineState(state)
        encoder.setTexture(source, index: 0)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setBytes(&present, length: MemoryLayout<OllinPresentUniforms>.stride, index: 1)
        encoder.setBytes(&grid, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 2)
        let lanes = min(256, state.maxTotalThreadsPerThreadgroup)
        profile.computeDispatches += 1
        encoder.dispatchThreadgroups(MTLSize(width: columns, height: rows, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: lanes, height: 1, depth: 1))
        encoder.endEncoding()
    }

    /// The delivery half of a readback, on the main thread once the GPU has
    /// finished the frame: build each answer from its bytes, hand each to the
    /// drawer for the one that asked (`Drawer.deliverLayerReadback`), and put
    /// the storage back for a later frame. Runs once per batch, whichever road
    /// reaches it first.
    private func finishLayerReadbacks(_ batch: LayerReadbackBatch) {
        guard !batch.delivered else { return }
        batch.delivered = true
        pendingLayerReadbacks.removeAll { $0 === batch }
        var results: [LayerReadbackResult?] = []
        defer {
            for (askers, result) in zip(batch.askers, results) {
                for asker in askers {
                    batch.drawer?.deliverLayerReadback(result, to: asker, askedIn: batch.frame)
                }
            }
        }
        for item in batch.items {
            guard let item else {
                results.append(nil)
                continue
            }
            switch item.kind {
            case .pixels:
                let image = displayImage(from: item.buffer, width: item.width, height: item.height,
                                         alpha: .premultiplied).map { Image(cgImage: $0, for: presentEncoding.output) }
                results.append(LayerReadbackResult(kind: .pixels, pixelWidth: item.width,
                                                   pixelHeight: item.height, image: image, cells: nil))
            case let .cells(columns, rows):
                let count = columns * rows
                let cells = Array(UnsafeBufferPointer(
                    start: item.buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count),
                    count: count))
                results.append(LayerReadbackResult(kind: item.kind, pixelWidth: item.width,
                                                   pixelHeight: item.height, image: nil, cells: cells))
            }
            if readbackBuffers.count <= MetalRenderer.maxFramesInFlight * 2 { readbackBuffers.append(item.buffer) }
            if let texture = item.texture, readbackTextures.count <= MetalRenderer.maxFramesInFlight {
                readbackTextures.append(texture)
            }
        }
    }

    /// Deliver every batch still pending, in order: the headless drives call
    /// this after waiting for a frame, since no run loop turns between their
    /// frames.
    func finishPendingLayerReadbacks() {
        for batch in pendingLayerReadbacks { finishLayerReadbacks(batch) }
    }

    /// Forget the pending batches of a frame the GPU threw away: their bytes
    /// were never written, and the drawer keeps the results it had.
    func dropPendingLayerReadbacks() {
        for batch in pendingLayerReadbacks {
            batch.delivered = true
            for item in batch.items.compactMap({ $0 }) {
                readbackBuffers.append(item.buffer)
                if let texture = item.texture { readbackTextures.append(texture) }
            }
        }
        pendingLayerReadbacks.removeAll()
    }

    /// A display texture of the readback's size: one put back by an earlier
    /// delivery, or a fresh one. One of another size is dropped rather than kept.
    private func takeReadbackTexture(width: Int, height: Int) -> MTLTexture? {
        while let texture = readbackTextures.popLast() {
            if texture.width == width, texture.height == height { return texture }
        }
        return makeDisplayTexture(width: width, height: height)
    }

    /// A shared buffer of the readback's byte count, the same way.
    private func takeReadbackBuffer(length: Int) -> MTLBuffer? {
        while let buffer = readbackBuffers.popLast() {
            if buffer.length == length { return buffer }
        }
        return device.makeBuffer(length: length, options: .storageModeShared)
    }

    /// Let go of the readback storage on a frame nobody asked for. A delivery
    /// still in flight puts its own back afterwards, and the next such frame
    /// lets go of that too.
    private func releaseLayerReadbackStorage() {
        guard !readbackTextures.isEmpty || !readbackBuffers.isEmpty else { return }
        readbackTextures.removeAll()
        readbackBuffers.removeAll()
    }

    func blankInput() -> MTLTexture {
        if let blank = blankInputTexture { return blank }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: linearFormat, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let tex = device.makeTexture(descriptor: desc)!
        var zero: [UInt16] = [0, 0, 0, 0]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 8)
        blankInputTexture = tex
        return tex
    }

    /// Read a simulation field's current state back to the CPU: the front of its slot
    /// (the state the last stepped frame left), copied on the GPU into a shared buffer
    /// (`getBytes` on a private texture is not a path every Mac GPU offers) and waited
    /// for, then widened to `Float` per channel. `nil` for a field this renderer has
    /// not stepped. What is read is the texture behind the field's `image`: the
    /// state itself for a sim that keeps one pair, the dye for the fluid, the
    /// moved picture for the self-warp and the datamosh, and the rendered
    /// painting for the watercolor (its water, pigment, and paper stay inside).
    /// The sim is asked now, not when the reader was set, so a field handed
    /// another sim is read as that one and never as the state the old one left.
    func readField(_ field: SimField) -> FieldSnapshot? {
        let id = ObjectIdentifier(field)
        let tex: MTLTexture
        if field.sim.watercolorConfig != nil {
            guard let slot = watercolorSlots[id], slot.owner === field else { return nil }
            tex = slot.display
        } else if field.sim.fluidConfig != nil {
            guard let slot = fluidSlots[id], slot.owner === field else { return nil }
            tex = slot.flipped ? slot.dyeB : slot.dyeA
        } else if field.sim.usesWarpState {
            guard let slot = selfWarpSlots[id], slot.owner === field else { return nil }
            tex = slot.flipped ? slot.histB : slot.histA
        } else {
            guard let slot = feedbackSlots[id], slot.owner === field else { return nil }
            tex = slot.flipped ? slot.b : slot.a
        }
        let w = tex.width, h = tex.height
        let single = tex.pixelFormat == .rgba32Float
        let bytesPerPixel = single ? 16 : 8
        let bytesPerRow = w * bytesPerPixel
        let byteCount = bytesPerRow * h
        guard let buffer = device.makeBuffer(length: byteCount, options: .storageModeShared),
              let cb = commandQueue.makeCommandBuffer(),
              let blit = cb.namedBlitEncoder() else { return nil }
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let count = w * h
        var values = [SIMD4<Float>](repeating: .zero, count: count)
        if single {
            let floats = buffer.contents().bindMemory(to: Float.self, capacity: count * 4)
            for i in 0..<count {
                values[i] = SIMD4(floats[i * 4], floats[i * 4 + 1], floats[i * 4 + 2], floats[i * 4 + 3])
            }
        } else {
            let halves = buffer.contents().bindMemory(to: UInt16.self, capacity: count * 4)
            for i in 0..<count {
                values[i] = SIMD4(Float(Float16(bitPattern: halves[i * 4])),
                                  Float(Float16(bitPattern: halves[i * 4 + 1])),
                                  Float(Float16(bitPattern: halves[i * 4 + 2])),
                                  Float(Float16(bitPattern: halves[i * 4 + 3])))
            }
        }
        return FieldSnapshot(width: w, height: h, values: values)
    }

    /// Evolve a fluid `SimField` one frame: splat the drawn `seed` (its color into the
    /// dye, the block's `force` into the velocity), confine the vorticity, project the
    /// velocity to a divergence-free field with a Jacobi pressure solve + gradient
    /// subtraction, then advect velocity and dye along the flow. The persistent
    /// `velFront`/`dyeFront` are read; the evolved fields land in `velBack`/`dyeBack`
    /// (next frame's fronts). Every intermediate field is pooled scratch — each
    /// `acquireFilterTexture` call returns a distinct texture, so the passes never
    /// alias — and Metal serializes the read-after-write chain across the passes.
    private func runFluid(_ config: Sim.FluidConfig, force: Vector2, seed: MTLTexture,
                          velFront: MTLTexture, velBack: MTLTexture,
                          dyeFront: MTLTexture, dyeBack: MTLTexture,
                          width: Int, height: Int, into cb: MTLCommandBuffer, pooled: Bool) {
        // Every step between the pairs is in the pairs' own format, the field's
        // precision: a step in half float would cut what the pair then keeps.
        let format = dyeBack.pixelFormat
        func scratch() -> MTLTexture? {
            acquireFilterTexture(width: width, height: height, pooled: pooled, format: format)
        }
        guard let velSplat = scratch(), let dyeSplat = scratch(), let curl = scratch(),
              let velVort = scratch(), let div = scratch(), let pA = scratch(), let pB = scratch(),
              let velProj = scratch() else { return }
        let texel = SIMD4<Float>(1 / Float(width), 1 / Float(height), 0, 0)
        let dt = config.dt

        // 1. Splat: push the velocity by `force`, add the dye color, where marks landed.
        //    `force` is canvas points per frame (the brush's motion); dividing by the
        //    timestep turns it into a velocity, so advecting by `dt` moves the dye at the
        //    brush's own speed.
        let inv = dt > 0 ? 1 / dt : 0
        encodeEffectFragment("ollin_fluid_splat_velocity", inputs: [velFront, seed], output: velSplat,
                             params: [texel, SIMD4(Float(force.x) * inv, Float(force.y) * inv, 0, 0)], into: cb)
        encodeEffectFragment("ollin_fluid_splat_dye", inputs: [dyeFront, seed], output: dyeSplat,
                             params: [texel], into: cb)
        // 2. Vorticity confinement: read the curl of the splatted velocity, push the
        //    swirl back in (buoyancy reads the dye for an optional upward lift).
        encodeEffectFragment("ollin_fluid_curl", inputs: [velSplat], output: curl,
                             params: [texel], into: cb)
        encodeEffectFragment("ollin_fluid_vorticity", inputs: [velSplat, curl, dyeSplat], output: velVort,
                             params: [texel, SIMD4(config.curl, dt, config.buoyancy, 0)], into: cb)
        // 3. Projection: divergence → clear pressure → Jacobi iterations → subtract its
        //    gradient, leaving the velocity incompressible. The ping-pong leaves the
        //    converged pressure in `pRead`.
        encodeEffectFragment("ollin_fluid_divergence", inputs: [velVort], output: div,
                             params: [texel], into: cb)
        clearFloatTexture(pA, into: cb)
        var pRead = pA, pWrite = pB
        for _ in 0..<max(1, config.pressureIterations) {
            encodeEffectFragment("ollin_fluid_pressure", inputs: [pRead, div], output: pWrite,
                                 params: [texel], into: cb)
            swap(&pRead, &pWrite)
        }
        encodeEffectFragment("ollin_fluid_gradient_subtract", inputs: [pRead, velVort], output: velProj,
                             params: [texel], into: cb)
        // 4. Advect velocity by itself, then the dye by the new velocity, into the
        //    persistent back buffers (next frame's fronts).
        encodeEffectFragment("ollin_fluid_advect", inputs: [velProj, velProj], output: velBack,
                             params: [texel, SIMD4(dt, config.velocityDissipation, 0, 0)], into: cb)
        encodeEffectFragment("ollin_fluid_advect", inputs: [velBack, dyeSplat], output: dyeBack,
                             params: [texel, SIMD4(dt, config.densityDissipation, 0, 0)], into: cb)
    }

    /// Evolve a self-warp `SimField` one frame: measure how the picture moved between
    /// the previous drawn source and this frame's, then carry the accumulated history
    /// along that motion and mix the fresh drawing back in. The motion is a
    /// coarse-to-fine windowed least-squares fit over the luminance (solved on a
    /// sixteenth-of-the-field grid for reach, refined on a quarter grid for locality),
    /// stored in uv units so every later pass is resolution independent, and steadied
    /// against last frame's field by `smoothing`. The passes chain through pooled
    /// scratch, landing the motion in the flow pair's back and the warped picture in
    /// the history pair's back, which the field's `image` serves.
    private func runSelfWarp(_ config: Sim.SelfWarpConfig, seed: MTLTexture,
                             slot: SelfWarpSlot, width: Int, height: Int,
                             into cb: MTLCommandBuffer, pooled: Bool) {
        let flowFront = slot.flipped ? slot.flowB : slot.flowA
        let flowBack  = slot.flipped ? slot.flowA : slot.flowB
        let histFront = slot.flipped ? slot.histB : slot.histA
        let histBack  = slot.flipped ? slot.histA : slot.histB
        // First use: source and history begin as this frame's drawing, so the first
        // frame measures zero motion and shows the drawing itself, not a jump from
        // black.
        if !slot.primed {
            if let blit = cb.namedBlitEncoder() {
                blit.copy(from: seed, to: slot.source)
                blit.copy(from: seed, to: histFront)
                blit.endEncoding()
            }
            slot.primed = true
        }
        measureWarpMotion(seed: seed, slot: slot, flowFront: flowFront, flowBack: flowBack,
                          smoothing: config.smoothing, into: cb, pooled: pooled)
        // 3. Carry the history along the motion, fade it by decay, and mix the fresh
        //    drawing back in where it covers.
        encodeEffectFragment("ollin_warp_advect",
                             inputs: [histFront, seed, flowBack], output: histBack,
                             params: [SIMD4(1 / Float(width), 1 / Float(height), 0, 0),
                                      SIMD4(config.strength, config.refresh, config.decay, 0)],
                             into: cb)
        // 4. This frame's drawing becomes next frame's "previous" source. The blit is
        //    ordered after the passes above, so they still read the old source.
        if let blit = cb.namedBlitEncoder() {
            blit.copy(from: seed, to: slot.source)
            blit.endEncoding()
        }
    }

    /// The self-warp's motion fit: the motion between the last drawing (the
    /// slot's source) and this one (`seed`), a coarse solve initialized from
    /// last frame's motion and a fine one that folds in `smoothing`, landing in
    /// `flowBack` in uv units.
    private func measureWarpMotion(seed: MTLTexture, slot: SelfWarpSlot,
                                   flowFront: MTLTexture, flowBack: MTLTexture, smoothing: Float,
                                   into cb: MTLCommandBuffer, pooled: Bool) {
        let fw = slot.flowW, fh = slot.flowH
        let cw = max(4, fw / 4), ch = max(4, fh / 4)
        guard let lumaPrev = acquireFilterTexture(width: fw, height: fh, pooled: pooled),
              let lumaCur  = acquireFilterTexture(width: fw, height: fh, pooled: pooled),
              let coarse   = acquireFilterTexture(width: cw, height: ch, pooled: pooled) else { return }
        // 1. Luminance at the flow resolution, for both endpoints: the downsample is
        //    the fit's low-pass, so motion is solved on these, never on the pictures.
        encodeEffectFragment("ollin_warp_luma", inputs: [slot.source], output: lumaPrev,
                             params: [], into: cb)
        encodeEffectFragment("ollin_warp_luma", inputs: [seed], output: lumaCur,
                             params: [], into: cb)
        // 2. The two-level fit. The coarse solve initializes from last frame's motion
        //    (steady movement keeps its lock past the window's reach) and its result
        //    initializes the fine one, which folds in the temporal smoothing.
        encodeEffectFragment("ollin_warp_flow",
                             inputs: [lumaPrev, lumaCur, flowFront, flowFront], output: coarse,
                             params: [SIMD4(1 / Float(cw), 1 / Float(ch), 0, 0),
                                      SIMD4(0, 0, 0, 0)], into: cb)
        encodeEffectFragment("ollin_warp_flow",
                             inputs: [lumaPrev, lumaCur, coarse, flowFront], output: flowBack,
                             params: [SIMD4(1 / Float(fw), 1 / Float(fh), 0, 0),
                                      SIMD4(smoothing, 0, 0, 0)], into: cb)
    }

    /// Evolve a datamosh `SimField` one frame, on the self-warp's state: measure
    /// the drawing's motion as the self-warp does, decide every block's fate and
    /// vector (`ollin_mosh_blocks`, one texel a block), then decode: a refreshing
    /// block shows this frame's drawing, a held one re-reads the last decoded
    /// picture behind its vector. The decoded picture lands in the history pair's
    /// back, which the field's `image` serves.
    private func runDatamosh(_ config: Sim.DatamoshConfig, seed: MTLTexture,
                             slot: SelfWarpSlot, width: Int, height: Int,
                             into cb: MTLCommandBuffer, pooled: Bool) {
        let flowFront = slot.flipped ? slot.flowB : slot.flowA
        let flowBack  = slot.flipped ? slot.flowA : slot.flowB
        let histFront = slot.flipped ? slot.histB : slot.histA
        let histBack  = slot.flipped ? slot.histA : slot.histB
        // First use: the decoded picture starts as this frame's drawing.
        if !slot.primed {
            if let blit = cb.namedBlitEncoder() {
                blit.copy(from: seed, to: slot.source)
                blit.copy(from: seed, to: histFront)
                blit.endEncoding()
            }
            slot.primed = true
        }
        measureWarpMotion(seed: seed, slot: slot, flowFront: flowFront, flowBack: flowBack,
                          smoothing: 0.5, into: cb, pooled: pooled)
        let side = config.blockSize
        let bw = (width + side - 1) / side, bh = (height + side - 1) / side
        guard let blocks = acquireFilterTexture(width: bw, height: bh, pooled: pooled) else { return }
        let size = SIMD4<Float>(Float(width), Float(height), Float(side), Float(slot.frames))
        // The periods gone by, counted here in double precision, and the share
        // of the current one: a block's turn is then exact at any age.
        let period = Double(config.period)
        let turns = (Double(slot.frames) / period).rounded(.down)
        let share = min(Float((Double(slot.frames) - turns * period) / period), Float(1).nextDown)
        encodeEffectFragment("ollin_mosh_blocks", inputs: [flowBack], output: blocks,
                             params: [size,
                                      SIMD4(config.amount, config.motion, config.wander, config.period),
                                      SIMD4(config.drift.x, config.drift.y, Float(ShaderSeed.folded(config.seed)), 0),
                                      SIMD4(ShaderSeed.age(Int(turns)), max(share, 0), 0, 0)],
                             into: cb)
        encodeEffectFragment("ollin_mosh_decode", inputs: [histFront, seed, blocks], output: histBack,
                             params: [size], into: cb)
        // This frame's drawing becomes the next frame's last drawing.
        if let blit = cb.namedBlitEncoder() {
            blit.copy(from: seed, to: slot.source)
            blit.endEncoding()
        }
        slot.frames += 1
    }

    /// Evolve a watercolor `SimField` one frame: the classic three-layer wash model.
    /// Each main step moves water in the shallow-water layer (velocity substeps with
    /// the paper's slope, divergence relaxation so local additions push globally, and
    /// the edge-darkening pressure shed at the wet rim), advects the suspended
    /// pigment along the flow, exchanges pigment with the deposit layer by each
    /// pigment's density/staining/granulation, and (backruns on) seeps moisture
    /// through the paper's pores, expanding the wet mask into damp ground. A pending
    /// `dry()` first bakes last frame's wash into the dried-glaze stack (fresh
    /// textures, swapped in; the old ones stay valid for any in-flight frame) and
    /// restarts the wash on the still-damp sheet. The passes chain through pooled
    /// scratch, landing each field's final state in its persistent back buffer, and
    /// the finished painting (Kubelka-Munk layers over glazes over paper) renders
    /// into the slot's display texture, which the field's `image` serves.
    private func runWatercolor(_ config: Sim.WatercolorConfig, field: WatercolorField?,
                               seed: MTLTexture, slot: WatercolorSlot,
                               width: Int, height: Int, into cb: MTLCommandBuffer, pooled: Bool) {
        // Every step between the kept textures is in their own format.
        let format = slot.display.pixelFormat
        func scratch() -> MTLTexture? {
            acquireFilterTexture(width: width, height: height, pooled: pooled, format: format)
        }
        guard let f0 = scratch(), let f1 = scratch(), let p0 = scratch(), let p1 = scratch(),
              let d0 = scratch(), let d1 = scratch(),
              let blurA = scratch(), let blurB = scratch() else { return }
        let texel = SIMD4<Float>(1 / Float(width), 1 / Float(height), 0, 0)

        let flowFront = slot.flipped ? slot.flowB : slot.flowA
        let flowBack  = slot.flipped ? slot.flowA : slot.flowB
        let pigFront  = slot.flipped ? slot.pigB : slot.pigA
        let pigBack   = slot.flipped ? slot.pigA : slot.pigB
        let depFront  = slot.flipped ? slot.depB : slot.depA
        let depBack   = slot.flipped ? slot.depA : slot.depB
        var flowRead = flowFront
        var pigRead = pigFront
        var depRead = depFront

        // The optical rows the render/dry passes share: params[2+2k] = pigment k's
        // absorption, params[3+2k] = its scattering. Unused palette slots are inert
        // (zero coefficients give an invisible layer).
        var kmRows: [SIMD4<Float>] = []
        for k in 0..<3 {
            if k < config.pigments.count {
                let p = config.pigments[k]
                kmRows.append(SIMD4(Float(p.k.x), Float(p.k.y), Float(p.k.z), 0))
                kmRows.append(SIMD4(Float(p.s.x), Float(p.s.y), Float(p.s.z), 0))
            } else {
                kmRows.append(SIMD4(0, 0, 0, 0))
                kmRows.append(SIMD4(0, 0, 0, 0))
            }
        }
        let paperRow = SIMD4<Float>(config.paperColor.x, config.paperColor.y, config.paperColor.z, 0)

        // A pending dry(): bake last frame's wash (the state the sketch saw when it
        // called dry()) into the glaze stack, then start this frame's wash from clean
        // water on the still-damp sheet, so a following wet stroke can bloom back.
        if let field, field.pendingDry {
            field.pendingDry = false
            if let newR = makeFloatResolve(width: width, height: height, format: format),
               let newT = makeFloatResolve(width: width, height: height, format: format),
               let cleanPig = scratch(), let cleanFlow = scratch(), let cleanDep = scratch() {
                let bake = [texel, paperRow] + kmRows
                encodeEffectFragment("ollin_wash_dry_r", inputs: [pigRead, depRead, slot.driedR, slot.driedT],
                                     output: newR, params: bake, into: cb)
                encodeEffectFragment("ollin_wash_dry_t", inputs: [pigRead, depRead, slot.driedR, slot.driedT],
                                     output: newT, params: bake, into: cb)
                encodeEffectFragment("ollin_wash_dry_pig", inputs: [pigRead], output: cleanPig,
                                     params: [texel], into: cb)
                clearFloatTexture(cleanFlow, into: cb)
                clearFloatTexture(cleanDep, into: cb)
                slot.driedR = newR
                slot.driedT = newT
                flowRead = cleanFlow
                pigRead = cleanPig
                depRead = cleanDep
            }
        }
        // A pending blot(): lift the standing water but keep the pigment parked
        // (the "drying but still damp" state a backrun starts from). Nothing is
        // baked; the next wet touch can still move this paint.
        if let field, field.pendingBlot {
            field.pendingBlot = false
            if let dampPig = scratch(), let stillFlow = scratch() {
                encodeEffectFragment("ollin_wash_blot_pig", inputs: [pigRead], output: dampPig,
                                     params: [texel], into: cb)
                clearFloatTexture(stillFlow, into: cb)
                flowRead = stillFlow
                pigRead = dampPig
            }
        }

        func nextFlow() -> MTLTexture { flowRead === f0 ? f1 : f0 }
        func nextPig() -> MTLTexture { pigRead === p0 ? p1 : p0 }

        // 1. Inject this frame's marks: alpha wets the mask and adds pressure
        //    (dry-brush gates by paper height), color channels add pigment.
        var dest = nextFlow()
        encodeEffectFragment("ollin_wash_inject_flow", inputs: [flowRead, seed, slot.paper], output: dest,
                             params: [texel, SIMD4(1.0, config.dryBrush, 0, 0)], into: cb)
        flowRead = dest
        dest = nextPig()
        encodeEffectFragment("ollin_wash_inject_pigment", inputs: [pigRead, seed, slot.paper], output: dest,
                             params: [texel, SIMD4(1.0, config.dryBrush, 0, 0)], into: cb)
        pigRead = dest

        let transferRow = SIMD4<Float>(config.backruns ? config.absorbency * 0.05 : 0,
                                       0.3, 0.9, 0.997)   // (absorb, cmin, cmax, damp-dry rate)
        var pigmentRows: [SIMD4<Float>] = []
        for k in 0..<3 {
            if k < config.pigments.count {
                let p = config.pigments[k]
                pigmentRows.append(SIMD4(Float(p.density), Float(p.staining), Float(p.granulation), 0))
            } else {
                pigmentRows.append(SIMD4(0, 1, 0, 0))
            }
        }

        let steps = max(1, config.speed)
        for step in 0..<steps {
            let final = step == steps - 1
            // 2. Shallow water: four CFL substeps (slope enters on the first), then
            //    the divergence relaxes out.
            for sub in 0..<4 {
                let out = nextFlow()
                encodeEffectFragment("ollin_wash_velocity", inputs: [flowRead, slot.paper], output: out,
                                     params: [texel, SIMD4(config.viscosity, config.drag, 0.25,
                                                           sub == 0 ? 1 : 0)], into: cb)
                flowRead = out
            }
            for _ in 0..<max(1, config.relaxation) {
                let out = nextFlow()
                encodeEffectFragment("ollin_wash_relax", inputs: [flowRead], output: out,
                                     params: [texel, SIMD4(0.1, 0, 0, 0)], into: cb)
                flowRead = out
            }
            // 3. Edge darkening: blur the mask, shed pressure where it falls off.
            let blurParams = [texel, SIMD4<Float>(max(1, (config.edgeWidth / 2).rounded()),
                                                  config.edgeWidth / 3, 0, 0)]
            encodeEffectFragment("ollin_wash_blur_h", inputs: [flowRead], output: blurA,
                                 params: blurParams, into: cb)
            encodeEffectFragment("ollin_wash_blur_v", inputs: [blurA], output: blurB,
                                 params: blurParams, into: cb)
            let flowAfterOutward = (final && !config.backruns) ? flowBack : nextFlow()
            encodeEffectFragment("ollin_wash_outward", inputs: [flowRead, blurB], output: flowAfterOutward,
                                 params: [texel, SIMD4(config.edgeDarkening, 0, 0, 0)], into: cb)
            flowRead = flowAfterOutward
            // 4. Pigment is advected by the flow: four upwind substeps matching the CFL clamp.
            for _ in 0..<4 {
                let out = nextPig()
                encodeEffectFragment("ollin_wash_pigment", inputs: [pigRead, flowRead], output: out,
                                     params: [texel, SIMD4(0.25, 0, 0, 0)], into: cb)
                pigRead = out
            }
            // 5. Settling and lifting: both halves read the same snapshot (encode
            //    before advancing either read), so the exchange conserves pigment.
            let transferParams = [texel, transferRow] + pigmentRows
            let depDest = final ? depBack : (depRead === d0 ? d1 : d0)
            let pigAfterTransfer = (final && !config.backruns) ? pigBack : nextPig()
            encodeEffectFragment("ollin_wash_transfer_dep", inputs: [pigRead, depRead, slot.paper, flowRead],
                                 output: depDest, params: transferParams, into: cb)
            encodeEffectFragment("ollin_wash_transfer_pig", inputs: [pigRead, depRead, slot.paper, flowRead],
                                 output: pigAfterTransfer, params: transferParams, into: cb)
            depRead = depDest
            pigRead = pigAfterTransfer
            // 6. Backruns: moisture seeps through damp paper, and paper saturated
            //    past the threshold joins the wet area.
            if config.backruns {
                let pigDest = final ? pigBack : nextPig()
                encodeEffectFragment("ollin_wash_capillary", inputs: [pigRead, slot.paper], output: pigDest,
                                     params: [texel, SIMD4(0.02, 0.01, 0.3, 0.9)], into: cb)
                pigRead = pigDest
                let flowDest = final ? flowBack : nextFlow()
                encodeEffectFragment("ollin_wash_expand", inputs: [flowRead, pigRead], output: flowDest,
                                     params: [texel, SIMD4(0.4, 0, 0, 0)], into: cb)
                flowRead = flowDest
            }
        }
        // 7. Render the painting: wet wash over dried glazes over the sheet.
        encodeEffectFragment("ollin_wash_render", inputs: [pigRead, depRead, slot.driedR, slot.driedT],
                             output: slot.display, params: [texel, paperRow] + kmRows, into: cb)
    }

    /// `sf`'s persistent watercolor slot, allocating the three ping-pong pairs, the
    /// paper, the dried-glaze stack, and the display texture on first use, a size
    /// change, or address reuse; the paper regenerates in place when its seed or
    /// grain was retuned live (same command buffer, so every later pass reads the
    /// fresh sheet). A new slot starts as bare paper: clean stack (reflectance 0,
    /// transmittance 1), dry fields, and the display rendered once so a field read
    /// before its first step already shows the sheet.
    private func watercolorSlot(for sf: AnyObject, config: Sim.WatercolorConfig,
                                width: Int, height: Int, format: MTLPixelFormat,
                                into cb: MTLCommandBuffer) -> WatercolorSlot? {
        let id = ObjectIdentifier(sf)
        let texel = SIMD4<Float>(1 / Float(width), 1 / Float(height), 0, 0)
        let paperParams = [texel, SIMD4<Float>(config.paperSeed, config.grain, 0, 0)]
        if let slot = watercolorSlots[id], slot.owner === sf, slot.w == width, slot.h == height {
            if slot.paperSeed != config.paperSeed || slot.paperGrain != config.grain {
                encodeEffectFragment("ollin_wash_paper", inputs: [], output: slot.paper,
                                     params: paperParams, into: cb)
                slot.paperSeed = config.paperSeed
                slot.paperGrain = config.grain
            }
            return slot
        }
        // Every texture the wash keeps is in the field's format, its precision:
        // the water, the pigment, and the deposit are loops, written over
        // themselves every frame.
        func kept() -> MTLTexture? { makeFloatResolve(width: width, height: height, format: format) }
        guard let flowA = kept(), let flowB = kept(), let pigA = kept(), let pigB = kept(),
              let depA = kept(), let depB = kept(), let paper = kept(),
              let driedR = kept(), let driedT = kept(), let display = kept() else { return nil }
        let zero = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        for tex in [flowA, flowB, pigA, pigB, depA, depB, driedR] {
            clearFloatTexture(tex, color: zero, into: cb)
        }
        clearFloatTexture(driedT, color: MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1), into: cb)
        encodeEffectFragment("ollin_wash_paper", inputs: [], output: paper,
                             params: paperParams, into: cb)
        let emptyRows = [SIMD4<Float>](repeating: SIMD4(0, 0, 0, 0), count: 6)
        encodeEffectFragment("ollin_wash_render", inputs: [pigA, depA, driedR, driedT], output: display,
                             params: [texel,
                                      SIMD4(config.paperColor.x, config.paperColor.y, config.paperColor.z, 0)]
                                     + emptyRows, into: cb)
        let slot = WatercolorSlot(flowA: flowA, flowB: flowB, pigA: pigA, pigB: pigB,
                                  depA: depA, depB: depB, paper: paper,
                                  driedR: driedR, driedT: driedT, display: display,
                                  w: width, h: height,
                                  paperSeed: config.paperSeed, paperGrain: config.grain, owner: sf)
        watercolorSlots[id] = slot
        return slot
    }

    /// The starting-state fill a self-organizing sim needs, or `nil` for every other
    /// sim, which starts from a constant rest state: seeded white noise for a
    /// multi-scale Turing field, seeded random states for the state automata (their
    /// `stateSeedFill`). Handed to `feedbackSlot` so it applies exactly once, when
    /// the pair is first allocated.
    private func initialNoiseFill(_ sim: Sim, format: MTLPixelFormat? = nil,
                                  into cb: MTLCommandBuffer) -> ((MTLTexture) -> Void)? {
        if let turing = sim.turingConfig {
            return { tex in
                let texel = SIMD4<Float>(1 / Float(tex.width), 1 / Float(tex.height), 0, 0)
                self.encodeEffectFragment("ollin_sim_turing_seed", inputs: [], output: tex,
                                          params: [texel, SIMD4(Float(turing.seed), 0, 0, 0)], into: cb,
                                          format: format)
            }
        }
        if let fill = sim.stateSeedFill {
            return { tex in
                let texel = SIMD4<Float>(1 / Float(tex.width), 1 / Float(tex.height), 0, 0)
                self.encodeEffectFragment("ollin_sim_state_seed", inputs: [], output: tex,
                                          params: [texel, SIMD4(Float(fill.seed), Float(fill.levels),
                                                                Float(fill.empty), 0)],
                                          into: cb, format: format)
            }
        }
        return nil
    }

    /// One step of a multi-scale Turing field, McCabe's rule: at every pixel each scale
    /// compares the field's average over a small disc against its average over a larger
    /// one, the scale whose two averages differ least wins and nudges the pixel toward
    /// whichever average is the greater, and the whole field is then stretched back
    /// across its full range so the nudges cannot accumulate into a runaway.
    ///
    /// The passes, in order: inject the drawn seed marks; build a blur pyramid down to
    /// 1x1 (each rung the 2x2 mean of the one above, so one texel holds the mean of a
    /// 2^k box and any radius is a fractional rung); per scale, measure its disagreement
    /// and run it down the same halving chain to the rung matching its variation radius;
    /// step; reduce the stepped field to its minimum and maximum through a 4x4 chain;
    /// normalize into the back buffer.
    ///
    /// The pyramid is what makes this real time. Gathering a disc of radius 32 costs
    /// thousands of taps per pixel per scale, where a rung costs one, and the radii a
    /// multi-scale field wants (doubling from 1 to 32 or beyond) are exactly the rungs a
    /// halving pyramid produces. It also serves the variation averaging for free, so a
    /// scale's disagreement is smoothed by the same chain that blurs the field.
    private func runMultiScaleTuring(_ scales: [TuringScale], state: MTLTexture, seed: MTLTexture,
                                     output: MTLTexture, width: Int, height: Int,
                                     into cb: MTLCommandBuffer, pooled: Bool) {
        guard !scales.isEmpty else { return }
        // Every step is in the state's own format, the field's precision: a
        // single-precision state stepped through half-float textures would be
        // cut on the way and keep nothing of what it was asked to.
        let format = output.pixelFormat
        func scratch(_ w: Int, _ h: Int) -> MTLTexture? {
            acquireFilterTexture(width: w, height: h, pooled: pooled, format: format)
        }
        // Pyramid rung sizes, halving (rounding up, so an odd side keeps its last
        // half-block) until 1x1. Rung 0 is the injected field itself, at full size.
        var rungs: [(w: Int, h: Int)] = [(width, height)]
        while rungs.count < MetalRenderer.turingPyramidLevels {
            let last = rungs[rungs.count - 1]
            guard last.w > 1 || last.h > 1 else { break }
            rungs.append((max(1, (last.w + 1) / 2), max(1, (last.h + 1) / 2)))
        }
        // Extent chain sizes, quartering until 1x1, over the stepped field.
        var extentSizes: [(w: Int, h: Int)] = []
        var (ew, eh) = (width, height)
        repeat {
            ew = max(1, (ew + 3) / 4)
            eh = max(1, (eh + 3) / 4)
            extentSizes.append((ew, eh))
        } while ew > 1 || eh > 1

        // How many rungs down a radius sits: a radius r spans a box of side 2r, which is
        // rung log2(2r). Kept in step with `ollin_turing_blur`.
        func rung(for radius: Double) -> Int {
            let level = (Foundation.log2(max(radius, 0.5) * 2)).rounded()
            return min(max(Int(level), 0), rungs.count - 1)
        }

        // Acquire every texture before encoding anything, so a pool miss aborts the
        // step cleanly rather than leaving a half-run pipeline.
        guard let injected = scratch(width, height), let stepped = scratch(width, height)
        else { return }
        var levels: [MTLTexture] = [injected]
        for rung in rungs.dropFirst() {
            guard let tex = scratch(rung.w, rung.h) else { return }
            levels.append(tex)
        }
        // Each scale's variation chain: measured at full size, then halved down to the
        // rung its variation radius names, so a fine scale's chain is short.
        var variationChains: [[MTLTexture]] = []
        for scale in scales {
            var chain: [MTLTexture] = []
            for depth in 0...rung(for: scale.variationRadius) {
                guard let tex = scratch(rungs[depth].w, rungs[depth].h) else { return }
                chain.append(tex)
            }
            variationChains.append(chain)
        }
        var extents: [MTLTexture] = []
        for size in extentSizes {
            guard let tex = scratch(size.w, size.h) else { return }
            extents.append(tex)
        }

        let texel = SIMD4<Float>(1 / Float(width), 1 / Float(height), 0, 0)
        let frame = SIMD4<Float>(1 / Float(width), 1 / Float(height),
                                 Float(width) / Float(height), Float(levels.count))
        encodeEffectFragment("ollin_sim_inject_luma", inputs: [state, seed], output: injected,
                             params: [texel], into: cb)
        for i in 1..<levels.count {
            let src = rungs[i - 1], dst = rungs[i]
            encodeEffectFragment("ollin_sim_turing_downsample", inputs: [levels[i - 1]], output: levels[i],
                                 params: [SIMD4(1 / Float(src.w), 1 / Float(src.h),
                                                Float(dst.w), Float(dst.h))], into: cb)
        }
        // The passes read a fixed-width binding, so a shallow pyramid repeats its top
        // rung to fill it; `levelCount` keeps the shader off the padding.
        var boundLevels = levels
        while boundLevels.count < MetalRenderer.turingPyramidLevels {
            boundLevels.append(levels[levels.count - 1])
        }
        for (i, scale) in scales.enumerated() {
            let chain = variationChains[i]
            encodeEffectFragment("ollin_sim_turing_variation", inputs: boundLevels, output: chain[0],
                                 params: [frame, SIMD4(Float(scale.activatorRadius),
                                                       Float(scale.inhibitorRadius),
                                                       Float(scale.symmetry), Float(scale.weight))],
                                 into: cb)
            for depth in 1..<chain.count {
                let src = rungs[depth - 1], dst = rungs[depth]
                encodeEffectFragment("ollin_sim_turing_downsample", inputs: [chain[depth - 1]],
                                     output: chain[depth],
                                     params: [SIMD4(1 / Float(src.w), 1 / Float(src.h),
                                                    Float(dst.w), Float(dst.h))], into: cb)
            }
        }
        var params: [SIMD4<Float>] = [frame, SIMD4(Float(scales.count), 0, 0, 0)]
        for scale in scales {
            params.append(SIMD4(Float(scale.activatorRadius), Float(scale.inhibitorRadius),
                                Float(scale.amount), Float(scale.weight)))
            params.append(SIMD4(Float(scale.symmetry), 0, 0, 0))
        }
        var boundVariations = variationChains.map { $0[$0.count - 1] }
        while boundVariations.count < TuringScale.maxScales {
            boundVariations.append(boundVariations[boundVariations.count - 1])
        }
        encodeEffectFragment("ollin_sim_turing_step", inputs: boundLevels + boundVariations,
                             output: stepped, params: params, into: cb)
        var source = stepped
        var sourceSize = (w: width, h: height)
        for (i, tex) in extents.enumerated() {
            encodeEffectFragment("ollin_sim_turing_extent", inputs: [source], output: tex,
                                 params: [SIMD4(1 / Float(sourceSize.w), 1 / Float(sourceSize.h),
                                                Float(extentSizes[i].w), Float(extentSizes[i].h))], into: cb)
            source = tex
            sourceSize = extentSizes[i]
        }
        encodeEffectFragment("ollin_sim_turing_normalize", inputs: [stepped, source], output: output,
                             params: [texel], into: cb)
    }

    /// Fill a generator's layer: one fullscreen fragment pass that reads no input,
    /// just its parameters. `aspect` lets the fragment keep cells square.
    private func encodeGenerator(_ generator: Generator, output: MTLTexture,
                                 width: Int, height: Int, scale: Double,
                                 into cb: MTLCommandBuffer) {
        if case let .shader(shader) = generator.kind {
            // One that does not compile makes nothing. Its layer is emptied, since the
            // texture holds whatever an earlier pass left in it.
            if !encodeUserShader(shader, variant: .generator, inputs: [], output: output,
                                 width: width, height: height, scale: scale, into: cb) {
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = output
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                pass.colorAttachments[0].storeAction = .store
                countedEncoder(cb, pass)?.endEncoding()
            }
            return
        }
        // Every pattern is one fragment pass described as data (the same
        // description the web recorder writes down). A generator reads no
        // layer, only the lookup strips a texture generator carries its
        // scatter in.
        guard let pass = generator.pass(width: width, height: height, scale: scale) else { return }
        var inputs: [MTLTexture] = []
        for input in pass.inputs {
            guard case .table(let samples) = input, let tex = makeLUTTexture(samples) else { continue }
            inputs.append(tex)
        }
        encodeEffectFragment(pass.fragment, inputs: inputs, output: output, params: pass.params, into: cb)
    }

    /// Encode one fullscreen filter (or generator) fragment pass: bind `inputs` as
    /// fragment textures 0… (empty for a generator, which reads nothing), the packed
    /// `params` rows as fragment buffer 0, and draw the present triangle into
    /// `output` (single-sample, replace). Shaders read `constant float4 *params`.
    func encodeEffectFragment(_ fragment: String, inputs: [MTLTexture],
                                      output: MTLTexture, params: [SIMD4<Float>],
                                      into cb: MTLCommandBuffer,
                                      format: MTLPixelFormat? = nil,
                                      sampler: MTLSamplerState? = nil) {
        // The pipeline is built against the texture it writes, whatever format that
        // is, so a pass in a single-precision chain never meets a half-float pipeline.
        let format = format ?? (output.pixelFormat == linearFormat ? nil : output.pixelFormat)
        guard let state = try? pipeline(.effect(fragment, format: format)) else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = countedEncoder(cb, pass) else { return }
        enc.setRenderPipelineState(state)
        for (i, tex) in inputs.enumerated() { enc.setFragmentTexture(tex, index: i) }
        enc.setFragmentSamplerState(sampler ?? imageSampler, index: 0)
        let p = params.isEmpty ? [SIMD4<Float>(repeating: 0)] : params
        p.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// Encode one user-supplied `Shader` pass: compile (and cache) its pipeline, then
    /// draw the present triangle into `output`, binding the input layer(s) as fragment
    /// textures 0…, the user `params` at buffer 0, and the per-frame `OllinShaderUniforms`
    /// at buffer 1. A compile error is reported (stderr once per source, and to the host
    /// sink) and the pass is skipped, so a broken shader never crashes the frame; a
    /// later clean compile clears the reported error.
    ///
    /// `scale` is how many texels the output keeps to a canvas pixel. The shader
    /// is told the layer as it is kept (`resolution`) and one canvas pixel in its
    /// own coordinates (`pixel`, the measure every built-in pass steps by), so
    /// which of the two it measures with is the shader's choice.
    @discardableResult
    private func encodeUserShader(_ shader: Shader, variant: UserShaderVariant,
                                  inputs: [MTLTexture], output: MTLTexture,
                                  width: Int, height: Int, scale: Double = 1,
                                  into cb: MTLCommandBuffer,
                                  format: MTLPixelFormat? = nil,
                                  sampler: MTLSamplerState? = nil,
                                  extraRows: [SIMD4<Float>] = []) -> Bool {
        let format = format ?? (output.pixelFormat == linearFormat ? nil : output.pixelFormat)
        let (state, hash) = userShaderState(for: shader, variant: variant, format: format)
        guard let state else {
            reportUserShaderError(hash)
            return false
        }

        let pixel = LayerMeasure(width: width, height: height, scale: scale).pixel
        var u = OllinShaderUniforms(
            resolution: SIMD2(Float(width), Float(height)),
            mouse: frameComputeUniforms.mouse,
            time: frameComputeUniforms.time,
            deltaTime: frameComputeUniforms.dt,
            frame: frameComputeUniforms.frameCount,
            paramCount: UInt32(min(shader.params.count, Int(OLLIN_SHADER_PARAM_COUNT))),
            pixel: SIMD2(pixel.x, pixel.y))
        // A simulation kernel's rows (texel, pass, age, substeps, inputs) follow the
        // user's own, at the row index the wrapper reads them from.
        let params = shader.paddedParams + extraRows

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = countedEncoder(cb, pass) else { return false }
        enc.setRenderPipelineState(state)
        for (i, tex) in inputs.enumerated() { enc.setFragmentTexture(tex, index: i) }
        enc.setFragmentSamplerState(sampler ?? imageSampler, index: 0)
        params.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        enc.setFragmentBytes(&u, length: MemoryLayout<OllinShaderUniforms>.stride, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        return true
    }

    /// Draw one stroke medium's run (its pipeline already set, its vertex pairs
    /// bound): the medium's settings and the wet ground bound to the fragment,
    /// then the stroke laid as one coat when the pass carries a stencil (each
    /// sample takes the first of the stroke's triangles to reach it, the cores
    /// ordered ahead of the fringes) and its coat bit cleared again under the same
    /// triangles, so the next stroke starts clear. With no stencil (it could not
    /// be allocated), or under a medium that lays a second coat where it crosses
    /// itself (ink, as a pen does), the run draws as one ordinary pass.
    func encodeMediumRun(_ medium: StrokeMedium, vertexCount: Int, key: PipelineKey,
                         ground: MTLTexture?, standIn: MTLTexture?, pixelScale: SIMD2<Float>,
                         hasStencil: Bool, clipLevel: Int, depthTested: Bool,
                         into encoder: MTLRenderCommandEncoder) {
        guard vertexCount > 0 else { return }
        var u = medium.uniforms(pixelScale: pixelScale, hasGround: ground != nil)
        encoder.setFragmentBytes(&u, length: MemoryLayout<OllinStrokeMedium>.stride, index: 0)
        if let texture = ground ?? standIn { encoder.setFragmentTexture(texture, index: 0) }
        encoder.setFragmentSamplerState(imageSampler, index: 0)
        guard hasStencil, medium.laysOneCoat else {
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
            return
        }
        encoder.setDepthStencilState(clipDepthStencilState(
            ClipStateKey(depth: depthTested ? .test : .always, stencil: .coat)))
        encoder.setStencilReferenceValue(UInt32(clipLevel))
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
        var clearKey = key
        clearKey.vertex = "ollin_ribbon_vertex"
        clearKey.fragment = "ollin_clip_fragment"
        clearKey.blend = .normal
        clearKey.isClipWrite = true
        guard let clear = try? pipeline(clearKey) else { return }
        encoder.setRenderPipelineState(clear)
        encoder.setDepthStencilState(clipDepthStencilState(ClipStateKey(depth: .always, stencil: .coatClear)))
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
    }

    /// Draw one fill medium's run (its pipeline already set, its vertex pairs
    /// bound): the medium's settings and the ground bound to the fragment, then
    /// the run's triangles. A fill's bands never overlap, so it lays one coat
    /// with no help from the stencil.
    func encodeFillMediumRun(_ medium: FillMedium, vertexCount: Int, ground: MTLTexture?,
                             standIn: MTLTexture?, pixelScale: SIMD2<Float>,
                             into encoder: MTLRenderCommandEncoder) {
        guard vertexCount > 0 else { return }
        var u = medium.uniforms(pixelScale: pixelScale, hasGround: ground != nil)
        encoder.setFragmentBytes(&u, length: MemoryLayout<OllinFillMedium>.stride, index: 0)
        if let texture = ground ?? standIn { encoder.setFragmentTexture(texture, index: 0) }
        encoder.setFragmentSamplerState(imageSampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
    }

    /// Bind what a paint fragment reads beside its geometry: the shader's `params`
    /// at fragment buffer 0 and the per-frame uniforms at 1, the same two bindings
    /// a layer shader gets. `resolution` is the pass's size in texels and
    /// `viewport` its size in canvas points, so the `pixel` a paint is told is
    /// one canvas pixel as a share of the surface it draws into: its `position`
    /// times that is its place on the surface from 0 to 1, however finely the
    /// surface is kept. The rest is the frame's clock and cursor.
    func bindPaint(_ shader: Shader, resolution: SIMD2<Float>, viewport: SIMD2<Float>,
                   into encoder: MTLRenderCommandEncoder) {
        var u = OllinShaderUniforms(
            resolution: resolution,
            mouse: frameComputeUniforms.mouse,
            time: frameComputeUniforms.time,
            deltaTime: frameComputeUniforms.dt,
            frame: frameComputeUniforms.frameCount,
            paramCount: UInt32(min(shader.params.count, Int(OLLIN_SHADER_PARAM_COUNT))),
            pixel: SIMD2(viewport.x > 0 ? 1 / viewport.x : 0, viewport.y > 0 ? 1 / viewport.y : 0))
        let params = shader.paddedParams
        params.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        encoder.setFragmentBytes(&u, length: MemoryLayout<OllinShaderUniforms>.stride, index: 1)
    }

    /// Surface a user shader's recorded compile error (`userShaderErrors[hash]`) the
    /// way every user-shader pass does: to the host's pull channel after the frame,
    /// and to stderr once per source. Nothing to say when no error is recorded.
    func reportUserShaderError(_ hash: UInt64) {
        guard let err = userShaderErrors[hash] else { return }
        currentUserShaderError = err   // surfaced to the host after the frame
        if !printedShaderErrorHashes.contains(hash) {
            FileHandle.standardError.write(Data(
                "Ollin: shader compile failed\n\(err.message)\n".utf8))
            printedShaderErrorHashes.insert(hash)
        }
    }

    /// The compiled library for a user shader under `variant`, built and cached on
    /// first use (keyed by the composed-source hash, returned alongside). Returns
    /// `(nil, hash)` on a compile error, recording it in `userShaderErrors[hash]` so
    /// it isn't retried every frame. `format` joins the key for the layer variants,
    /// whose pipeline it is part of; a paint's pipelines are keyed on their own.
    func userShaderLibrary(for shader: Shader, variant: UserShaderVariant,
                           format: MTLPixelFormat? = nil) -> (MTLLibrary?, UInt64) {
        let format = format ?? linearFormat
        // Composing the source splices the whole shared library in, a few hundred
        // kilobytes, and hashing that on every encode is what a simulation's
        // substeps paid for: 17 ms a substep in a debug build, so a 25-substep
        // field ran at two frames a second with the GPU idle. What the shader
        // itself says (its text, its file, its modules, the variant and the
        // format) decides the composed hash, so it is remembered by that.
        let sourceName = shader.diagnosticSourceName
        let startLine = shader.diagnosticStartLine
        let quick = "\(variant)|\(format.rawValue)|\(shader.modules.rawValue)|\(sourceName)|\(startLine)|"
            + shader.resourcePath + "|" + shader.source
        if let hash = userShaderHashes[quick] {
            if let lib = userShaderLibraries[hash] { return (lib, hash) }
            if userShaderErrors[hash] != nil { return (nil, hash) }
        }
        let resolved = resolveUserShaderSource(shader)
        let (composed, offset) = MetalRenderer.composeUserShaderSource(
            userSource: resolved.source, modules: shader.modules, variant: variant,
            sourceName: sourceName, sourceStartLine: startLine)
        let hash = MetalRenderer.fnv1a(composed + "\n// format \(format.rawValue)")
        userShaderHashes[quick] = hash
        if let lib = userShaderLibraries[hash] { return (lib, hash) }
        if userShaderErrors[hash] != nil { return (nil, hash) }   // cached failure
        // An include the resolver could not honor is reported as the shader's error
        // before the compiler sees the source, since what follows would only be a pile
        // of undeclared identifiers pointing away from the real mistake.
        if !resolved.problems.isEmpty {
            userShaderErrors[hash] = ShaderCompileError(
                message: resolved.problems.joined(separator: "\n"), raw: "")
            return (nil, hash)
        }
        do {
            let lib = try device.makeLibrary(source: composed, options: ollinShaderCompileOptions())
            // Every variant's wrapper calls the user's `shade`, so a library with
            // none compiled only because nothing reached for it: say what is missing.
            let entry = variant == .paint ? "ollin_paint_fragment" : "ollin_user_fragment"
            guard lib.makeFunction(name: entry) != nil else {
                userShaderErrors[hash] = ShaderCompileError(
                    message: "\(sourceName):\(startLine): the shader has no "
                        + "shade(float2 uv, ShaderInfo info) function.", raw: "")
                return (nil, hash)
            }
            userShaderLibraries[hash] = lib
            return (lib, hash)
        } catch {
            let cleaned = MetalRenderer.cleanShaderDiagnostics(
                (error as NSError).localizedDescription, userLineOffset: offset,
                sourceName: sourceName, sourceStartLine: startLine)
            userShaderErrors[hash] = ShaderCompileError(
                message: cleaned, raw: (error as NSError).localizedDescription)
            return (nil, hash)
        }
    }

    /// The compiled pipeline for a user shader's layer pass, built from its library
    /// and cached by the same hash. Returns `(nil, hash)` when the library did not
    /// compile (the error is already recorded) or the pipeline could not be built.
    private func userShaderState(for shader: Shader,
                                 variant: UserShaderVariant,
                                 format: MTLPixelFormat? = nil) -> (MTLRenderPipelineState?, UInt64) {
        // The output format is part of the pipeline, so a kernel over a `.float32`
        // field and the same kernel over a half-float one are two states.
        let format = format ?? linearFormat
        let (lib, hash) = userShaderLibrary(for: shader, variant: variant, format: format)
        if let p = userShaderPipelines[hash] { return (p, hash) }
        // A library that compiled under a pipeline the device refused is a
        // failure already recorded: the library is still in its cache, so
        // without this the device would be asked again on every frame.
        guard let lib, userShaderErrors[hash] == nil else { return (nil, hash) }
        do {
            guard let vfn = lib.makeFunction(name: "ollin_user_vertex"),
                  let ffn = lib.makeFunction(name: "ollin_user_fragment") else {
                userShaderErrors[hash] = ShaderCompileError(
                    message: "\(shader.diagnosticSourceName):\(shader.diagnosticStartLine): the shader has no "
                        + "shade(float2 uv, ShaderInfo info) function.", raw: "")
                return (nil, hash)
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = ffn
            desc.rasterSampleCount = 1
            desc.colorAttachments[0].pixelFormat = format
            try noteUserPipelineBuild()
            let state = try device.makeRenderPipelineState(descriptor: desc)
            userShaderPipelines[hash] = state
            return (state, hash)
        } catch {
            userShaderErrors[hash] = ShaderCompileError(
                message: "\(shader.diagnosticSourceName):\(shader.diagnosticStartLine): "
                    + "the shader's pipeline could not be built: \((error as NSError).localizedDescription)",
                raw: (error as NSError).localizedDescription)
            return (nil, hash)
        }
    }

    /// Drop every cached user-shader library, pipeline, and error, so the next encode
    /// recompiles from source. Used on a framework-shader reload (the spliced library
    /// may have changed) and when OllinLive reloads a watched user `.metal` file.
    func invalidateUserShaderCaches() {
        MetalRenderer.dropUserShaderLibraryText()
        userShaderLibraries.removeAll()
        userShaderPipelines.removeAll()
        paintPipelines.removeAll()
        refusedPaintPipelines.removeAll()
        userShaderErrors.removeAll()
        userShaderSources.removeAll()
        userShaderHashes.removeAll()
        printedShaderErrorHashes.removeAll()
    }

    /// The user's MSL for a shader, with any file it includes already read in: the
    /// inline source, or the cached contents of its `.metal` resource (read and resolved
    /// once per path, re-read after an invalidation so an edited file hot-reloads, which
    /// covers a file the shader includes as well as the shader itself).
    private func resolveUserShaderSource(_ shader: Shader) -> MetalRenderer.ResolvedShaderSource {
        // An inline shader's `#include` resolves against the folder of the `.swift` it
        // was written in; a `.metal` resource's against its own folder. Either way the
        // spelling is relative to the file the author is looking at.
        if !shader.source.isEmpty {
            let resolved = ShaderIncludes.resolveFromFilesystem(
                shader.source, name: shader.sourceFile, startLine: shader.diagnosticStartLine)
            return .init(source: resolved.source, problems: resolved.problems)
        }
        guard !shader.resourcePath.isEmpty else { return .init(source: "", problems: []) }
        if let cached = userShaderSources[shader.resourcePath] { return cached }
        let content = (try? String(contentsOfFile: shader.resourcePath, encoding: .utf8)) ?? ""
        let resolved = ShaderIncludes.resolveFromFilesystem(content, name: shader.resourcePath)
        let entry = MetalRenderer.ResolvedShaderSource(source: resolved.source,
                                                       problems: resolved.problems)
        userShaderSources[shader.resourcePath] = entry
        return entry
    }

    /// A small linear-float lookup texture (256×1) for `gradientMap`, uploaded from
    /// baked straight-alpha samples. `rgba32Float` so the `[SIMD4<Float>]` uploads
    /// verbatim; tiny, so allocated per use rather than pooled.
    private func makeLUTTexture(_ samples: [SIMD4<Float>]) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: samples.count, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        samples.withUnsafeBytes {
            tex.replace(region: MTLRegionMake2D(0, 0, samples.count, 1), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: samples.count * MemoryLayout<SIMD4<Float>>.stride)
        }
        return tex
    }

    /// The 3D lookup a live soft proof reads: one texel per lattice node, sampled
    /// with the ordinary linear image sampler, whose interpolation across three axes
    /// is exactly the trilinear read a lookup table wants (and whose clamped edges
    /// are what keeps the ends of the ramp on the outermost nodes). Kept across
    /// frames, since the lattice behind it is: a sketch proofs against the same
    /// printing condition every frame and re-uploading half a megabyte for that
    /// would be pure waste. Bounded, so sweeping a parameter through conditions cannot
    /// grow it without end.
    private func proofLUTTexture(_ lut: ProofLUT) -> MTLTexture? {
        let id = ObjectIdentifier(lut)
        if let cached = proofLUTTextures[id], cached.owner === lut { return cached.texture }

        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = lut.size
        desc.height = lut.size
        desc.depth = lut.size
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard lut.samples.count == lut.size * lut.size * lut.size,
              let texture = device.makeTexture(descriptor: desc) else { return nil }
        let rowBytes = lut.size * MemoryLayout<SIMD4<Float>>.stride
        lut.samples.withUnsafeBytes {
            texture.replace(region: MTLRegionMake3D(0, 0, 0, lut.size, lut.size, lut.size),
                            mipmapLevel: 0, slice: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: rowBytes, bytesPerImage: rowBytes * lut.size)
        }
        if proofLUTTextures.count >= 8 {
            proofLUTTextures.removeValue(forKey: proofLUTTextures.keys.first!)
        }
        proofLUTTextures[id] = (owner: lut, texture: texture)
        return texture
    }

    /// The 3D texture a cube look reads, one texel per node, read by the
    /// fragment at whole coordinates (the tetrahedral read wants the corners
    /// themselves, never the sampler's trilinear blend of them). Kept across
    /// frames keyed by the table's contents, since a look is applied every
    /// frame and re-uploading half a megabyte for that would be pure waste;
    /// bounded, so sweeping a parameter through looks cannot grow it without
    /// end.
    private func colorLUTTexture(_ table: ColorLUT) -> MTLTexture? {
        if let cached = colorLUTTextures[table.fingerprint] { return cached }
        let n = table.size
        guard table.form == .cube, table.samples.count == n * n * n else { return nil }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = n
        desc.height = n
        desc.depth = n
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        let rowBytes = n * MemoryLayout<SIMD4<Float>>.stride
        table.samples.withUnsafeBytes {
            texture.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n),
                            mipmapLevel: 0, slice: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: rowBytes, bytesPerImage: rowBytes * n)
        }
        if colorLUTTextures.count >= 8 {
            colorLUTTextures.removeValue(forKey: colorLUTTextures.keys.first!)
        }
        colorLUTTextures[table.fingerprint] = texture
        return texture
    }

    /// `acc`'s persistent sum and mean, allocated on first use, a size change, or
    /// after the address was reused by a different accumulator. A fresh slot starts
    /// with the reset pending, so the first pass replaces rather than adds.
    private func accumulatorSlot(for acc: Accumulator, width: Int, height: Int) -> AccumulatorSlot? {
        let id = ObjectIdentifier(acc)
        if let slot = accumulatorSlots[id], slot.owner === acc, slot.w == width, slot.h == height {
            return slot
        }
        func make(_ format: MTLPixelFormat) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false)
            // Written by the kernel that adds a pass, and by the pass that
            // clears them when the accumulator is reset.
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            return device.makeTexture(descriptor: desc)
        }
        guard let sum = make(.rgba32Float), let mean = make(linearFormat) else { return nil }
        let slot = AccumulatorSlot(sum: sum, mean: mean, w: width, h: height, owner: acc)
        accumulatorSlots[id] = slot
        // A sum made new holds nothing, whatever an earlier renderer's held.
        // Its memory is whatever it was, so the first pass replaces it.
        acc.noteSumMadeNew()
        return slot
    }

    /// Add this frame's pass (`frame`, the transient layer's resolve) into the
    /// running sum and write the mean: one compute dispatch over the layer. After
    /// a reset the pass replaces the sum. The divide uses the passes the drawer
    /// counted when the block was recorded (never zero once a pass was recorded).
    /// Returns whether the add was encoded.
    private func encodeAccumulate(_ acc: Accumulator, frame: MTLTexture, slot: AccumulatorSlot,
                                  into cb: MTLCommandBuffer) -> Bool {
        guard let state = try? computePipeline(for: MetalRenderer.accumulateKernel),
              let encoder = cb.namedComputeEncoder() else { return false }
        let passes = max(1, acc.passesAtRecord)
        var params = SIMD4<Float>(1 / Float(passes), acc.needsClear ? 1 : 0, 0, 0)
        acc.needsClear = false
        encoder.setComputePipelineState(state)
        encoder.setTexture(frame, index: 0)
        encoder.setTexture(slot.sum, index: 1)
        encoder.setTexture(slot.mean, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        let tew = state.threadExecutionWidth
        let groupWidth = max(1, min(slot.w, tew))
        let groupHeight = max(1, min(slot.h, state.maxTotalThreadsPerThreadgroup / tew))
        profile.computeDispatches += 1
        encoder.dispatchThreads(MTLSize(width: slot.w, height: slot.h, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: groupWidth, height: groupHeight, depth: 1))
        encoder.endEncoding()
        return true
    }

    /// `fb`'s persistent ping-pong slot, allocating both textures (and clearing them
    /// to transparent, so the very first frame's `previous` reads clean) on first use,
    /// a size change, or after the address was reused by a different layer.
    ///
    /// `fill` overrides the constant clear for a field whose starting state is not
    /// uniform: a multi-scale Turing field must begin as noise, because a constant
    /// field is a fixed point of its rule (every average equal, so no scale ever
    /// fires) and it would sit there forever.
    private func feedbackSlot(for fb: AnyObject, width: Int, height: Int,
                              restState: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                              fill: ((MTLTexture) -> Void)? = nil,
                              format: MTLPixelFormat? = nil,
                              into cb: MTLCommandBuffer) -> FeedbackSlot? {
        let id = ObjectIdentifier(fb)
        let format = format ?? linearFormat
        if let slot = feedbackSlots[id], slot.owner === fb, slot.w == width, slot.h == height,
           slot.format == format {
            return slot
        }
        guard let a = makeFloatResolve(width: width, height: height, format: format),
              let b = makeFloatResolve(width: width, height: height, format: format) else { return nil }
        // A freshly allocated pair starts at the owner's rest state (transparent for a
        // feedback layer, the sim's substrate for a SimField) rather than undefined.
        if let fill {
            fill(a)
            fill(b)
        } else {
            clearFloatTexture(a, color: restState, into: cb)
            clearFloatTexture(b, color: restState, into: cb)
        }
        let slot = FeedbackSlot(a: a, b: b, w: width, h: height, format: format, owner: fb)
        feedbackSlots[id] = slot
        return slot
    }

    /// The SSR temporal-history slot for `key`, allocating the ping-pong pair (cleared to
    /// zero, so the first frame's accumulation starts from a clean, reflection-free history) on
    /// first use or a size change (live half-res versus full-res export reallocates and
    /// reconverges rather than reading a mismatched slot). Allocating past a small budget
    /// first drops slots untouched this frame: call-site keys are static per binary, but a
    /// live-reload edit that moves the call's line orphans the old key, and an orphan should
    /// cost two textures at most briefly (a dropped-but-live slot only loses its history and
    /// reconverges).
    private func ssrHistorySlot(key: SSRSlotKey, width: Int, height: Int,
                                into cb: MTLCommandBuffer) -> SSRHistorySlot? {
        if let slot = ssrHistorySlots[key], slot.w == width, slot.h == height { return slot }
        if ssrHistorySlots.count >= 32 {
            for stale in ssrHistorySlots.keys where !ssrHistoryUsedThisFrame.contains(stale) {
                ssrHistorySlots.removeValue(forKey: stale)
            }
        }
        guard let a = makeFloatResolve(width: width, height: height),
              let b = makeFloatResolve(width: width, height: height) else { return nil }
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        clearFloatTexture(a, color: clear, into: cb)
        clearFloatTexture(b, color: clear, into: cb)
        let slot = SSRHistorySlot(a: a, b: b, w: width, h: height)
        ssrHistorySlots[key] = slot
        return slot
    }

    /// `sf`'s persistent fluid slot, allocating the velocity and dye ping-pong pairs
    /// (cleared to a still, dye-free rest state) on first use, a size change, or after
    /// the address was reused by a different field. The fluid analogue of
    /// `feedbackSlot`, keeping two pairs instead of one.
    private func fluidSlot(for sf: AnyObject, width: Int, height: Int,
                           format: MTLPixelFormat, into cb: MTLCommandBuffer) -> FluidSlot? {
        let id = ObjectIdentifier(sf)
        if let slot = fluidSlots[id], slot.owner === sf, slot.w == width, slot.h == height {
            return slot
        }
        guard let velA = makeFloatResolve(width: width, height: height, format: format),
              let velB = makeFloatResolve(width: width, height: height, format: format),
              let dyeA = makeFloatResolve(width: width, height: height, format: format),
              let dyeB = makeFloatResolve(width: width, height: height, format: format) else { return nil }
        let rest = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        for tex in [velA, velB, dyeA, dyeB] { clearFloatTexture(tex, color: rest, into: cb) }
        let slot = FluidSlot(velA: velA, velB: velB, dyeA: dyeA, dyeB: dyeB,
                             w: width, h: height, owner: sf)
        fluidSlots[id] = slot
        return slot
    }

    /// `sf`'s persistent self-warp slot, allocating the source, motion, and history
    /// textures (cleared; the first `runSelfWarp` primes source and history from the
    /// first drawing) on first use, a size change, or after the address was reused by
    /// a different field. The motion pair lives on a quarter-resolution grid: motion
    /// is a smooth quantity, the coarser grid regularizes the fit, and the fit's
    /// window reaches further in picture pixels for the same cost.
    private func selfWarpSlot(for sf: AnyObject, width: Int, height: Int,
                              format: MTLPixelFormat, into cb: MTLCommandBuffer) -> SelfWarpSlot? {
        let id = ObjectIdentifier(sf)
        if let slot = selfWarpSlots[id], slot.owner === sf, slot.w == width, slot.h == height {
            return slot
        }
        // The pictures (the source and the history) are in the field's format:
        // the drawn seed is, and it is copied into them texel for texel, which
        // only two textures of one format can do. The motion is a smooth
        // quantity on a coarse grid and stays half float.
        let fw = max(8, width / 4), fh = max(8, height / 4)
        guard let source = makeFloatResolve(width: width, height: height, format: format),
              let flowA = makeFloatResolve(width: fw, height: fh),
              let flowB = makeFloatResolve(width: fw, height: fh),
              let histA = makeFloatResolve(width: width, height: height, format: format),
              let histB = makeFloatResolve(width: width, height: height, format: format) else { return nil }
        let rest = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        for tex in [source, flowA, flowB, histA, histB] {
            clearFloatTexture(tex, color: rest, into: cb)
        }
        let slot = SelfWarpSlot(source: source, flowA: flowA, flowB: flowB,
                                histA: histA, histB: histB,
                                w: width, h: height, flowW: fw, flowH: fh, owner: sf)
        selfWarpSlots[id] = slot
        return slot
    }

    /// Clear `tex` to `color` with an empty render pass (a render target has no
    /// blit fill-to-color), so a freshly allocated persistent texture starts clean
    /// rather than with undefined contents.
    func clearFloatTexture(_ tex: MTLTexture,
                                   color: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                                   into cb: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = color
        pass.colorAttachments[0].storeAction = .store
        countedEncoder(cb, pass)?.endEncoding()
    }

    /// Acquire an MSAA + resolve pair for a geometry target. Pooled: reuse the slot
    /// for this frame-ring index (safe: the frame semaphore gates slot reuse).
    private func acquireTargetTextures(width: Int, height: Int, pooled: Bool,
                                       format: MTLPixelFormat? = nil,
                                       storage: MTLStorageMode) -> (msaa: MTLTexture, resolve: MTLTexture)? {
        let format = format ?? linearFormat
        guard pooled else {
            guard let msaa = makeFloatMSAA(width: width, height: height, storage: storage, format: format),
                  let resolve = makeFloatResolve(width: width, height: height, format: format) else { return nil }
            return (msaa, resolve)
        }
        let slot = targetTexNext; targetTexNext += 1
        var pool = targetTexPool[frameIndex]
        if slot < pool.count, pool[slot].w == width, pool[slot].h == height, pool[slot].format == format,
           pool[slot].msaa.storageMode == storage {
            return (pool[slot].msaa, pool[slot].resolve)
        }
        guard let msaa = makeFloatMSAA(width: width, height: height, storage: storage, format: format),
              let resolve = makeFloatResolve(width: width, height: height, format: format) else { return nil }
        let entry = (msaa, resolve, width, height, format)
        if slot < pool.count { pool[slot] = entry } else { pool.append(entry) }
        targetTexPool[frameIndex] = pool
        return (msaa, resolve)
    }

    /// Acquire an MSAA + resolve depth pair for a 3D-holding render target, mirroring
    /// `acquireTargetTextures`. The MSAA buffer is in the pass's storage (memoryless,
    /// tile-only, unless the pass is too heavy to bin whole); the resolve is the
    /// sampleable single-sample `depth32Float` the `depth` layer reads from.
    private func acquireTargetDepth(width: Int, height: Int, pooled: Bool,
                                    storage: MTLStorageMode) -> (msaa: MTLTexture, resolve: MTLTexture)? {
        guard pooled else {
            guard let msaa = makeDepthMSAA(width: width, height: height, storage: storage),
                  let resolve = makeDepthResolve(width: width, height: height) else { return nil }
            return (msaa, resolve)
        }
        let slot = targetDepthNext; targetDepthNext += 1
        var pool = targetDepthPool[frameIndex]
        if slot < pool.count, pool[slot].w == width, pool[slot].h == height,
           pool[slot].msaa.storageMode == storage {
            return (pool[slot].msaa, pool[slot].resolve)
        }
        guard let msaa = makeDepthMSAA(width: width, height: height, storage: storage),
              let resolve = makeDepthResolve(width: width, height: height) else { return nil }
        let entry = (msaa, resolve, width, height)
        if slot < pool.count { pool[slot] = entry } else { pool.append(entry) }
        targetDepthPool[frameIndex] = pool
        return (msaa, resolve)
    }

    /// Acquire a single-sample linear-float intermediate for a filter result.
    func acquireFilterTexture(width: Int, height: Int, pooled: Bool,
                              format: MTLPixelFormat? = nil) -> MTLTexture? {
        let format = format ?? filterChainFormat ?? linearFormat
        guard pooled else { return makeFilterTexture(width: width, height: height, format: format) }
        var pool = filterTexPool[frameIndex]
        if let free = filterTexFree.lastIndex(where: {
            pool[$0].w == width && pool[$0].h == height && pool[$0].format == format
        }) { return pool[filterTexFree.remove(at: free)].tex }
        let slot = filterTexNext; filterTexNext += 1
        if slot < pool.count, pool[slot].w == width, pool[slot].h == height,
           pool[slot].format == format { return pool[slot].tex }
        guard let tex = makeFilterTexture(width: width, height: height, format: format) else { return nil }
        let entry = (tex, width, height, format)
        if slot < pool.count { pool[slot] = entry } else { pool.append(entry) }
        filterTexPool[frameIndex] = pool
        return tex
    }

    /// Hand a filter texture back before the frame ends, for a later pass of the same
    /// frame to write. Only for one nothing encoded after this reads: the passes run in
    /// the order they are encoded, so what is written next cannot reach what was read
    /// before. A texture the pool did not give out is left alone.
    func releaseFilterTexture(_ texture: MTLTexture, pooled: Bool) {
        guard pooled,
              let slot = filterTexPool[frameIndex].firstIndex(where: { $0.tex === texture }),
              slot < filterTexNext, !filterTexFree.contains(slot) else { return }
        filterTexFree.append(slot)
    }

    /// One of the `rg32Float` scratch textures a measured distance field floods through.
    /// Pooled by ring slot exactly like `acquireFilterTexture`, so a sketch that measures
    /// a field every frame allocates the pair once and never writes one an in-flight
    /// frame is still reading.
    func acquireFieldTexture(width: Int, height: Int, pooled: Bool) -> MTLTexture? {
        guard pooled else { return makeFieldTexture(width: width, height: height) }
        let slot = fieldTexNext; fieldTexNext += 1
        var pool = fieldTexPool[frameIndex]
        if slot < pool.count, pool[slot].w == width, pool[slot].h == height { return pool[slot].tex }
        guard let tex = makeFieldTexture(width: width, height: height) else { return nil }
        let entry = (tex, width, height)
        if slot < pool.count { pool[slot] = entry } else { pool.append(entry) }
        fieldTexPool[frameIndex] = pool
        return tex
    }

    /// One of the `rgba32Float` scratch textures a summed-area table scans through,
    /// pooled by ring slot exactly like `acquireFilterTexture`.
    func acquireSATTexture(width: Int, height: Int, pooled: Bool) -> MTLTexture? {
        guard pooled else { return makeSATTexture(width: width, height: height) }
        let slot = satTexNext; satTexNext += 1
        var pool = satTexPool[frameIndex]
        if slot < pool.count, pool[slot].w == width, pool[slot].h == height { return pool[slot].tex }
        guard let tex = makeSATTexture(width: width, height: height) else { return nil }
        let entry = (tex, width, height)
        if slot < pool.count { pool[slot] = entry } else { pool.append(entry) }
        satTexPool[frameIndex] = pool
        return tex
    }

    /// A four-channel 32-bit float texture: one side of a summed-area table's scan.
    func makeSATTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    /// A two-channel 32-bit float texture: the seed position a jump flood carries.
    func makeFieldTexture(width: Int, height: Int) -> MTLTexture? {
        // A descriptor past the largest texture ends the process, so a size no
        // texture has is no texture, and the pass that asked for it is skipped.
        guard (1 ... Image.maxSide).contains(width), (1 ... Image.maxSide).contains(height) else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg32Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    /// A single-sample linear-float texture for an intermediate filter result:
    /// sampled, MPS-written, and fragment-rendered, so it carries all three usages.
    func makeFilterTexture(width: Int, height: Int, format: MTLPixelFormat? = nil) -> MTLTexture? {
        // As for a field texture: a size no texture has is no texture.
        guard (1 ... Image.maxSide).contains(width), (1 ... Image.maxSide).contains(height) else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format ?? linearFormat, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    /// Average a supersampled frame back down to the canvas: one box pass over the
    /// `scale` x `scale` block under each output pixel, in linear light and ahead of
    /// the tone map, so the one 8-bit quantization point stays in the present pass.
    /// At scale 1 it hands the input straight back, so an ordinary export never
    /// touches this and stays byte-identical.
    func encodeSupersampleResolve(_ source: MTLTexture, scale: Int, width: Int, height: Int,
                                  into cb: MTLCommandBuffer) -> MTLTexture {
        guard scale > 1, let output = makeFilterTexture(width: width, height: height) else { return source }
        encodeEffectFragment("ollin_fx_supersample_resolve", inputs: [source], output: output,
                             params: [SIMD4(1 / Float(source.width), 1 / Float(source.height),
                                            Float(scale), 0)],
                             into: cb)
        return output
    }

    /// Fold one moment of a subframe average into the running mean, each moment
    /// weighted 1/count, and hand back the mean so far: the finished average once
    /// the last moment is in. The first moment clears the sum. The mean is single
    /// precision and sized to the canvas, rebuilt when the canvas changes size.
    func foldSubframe(_ frame: MTLTexture, step: Subframe, into cb: MTLCommandBuffer,
                      width: Int, height: Int) -> MTLTexture? {
        if subframeMean?.front.width != width || subframeMean?.front.height != height {
            guard let a = makeFilterTexture(width: width, height: height, format: .rgba32Float),
                  let b = makeFilterTexture(width: width, height: height, format: .rgba32Float)
            else { return nil }
            subframeMean = (a, b)
        }
        guard let (front, back) = subframeMean else { return nil }
        if step.index == 0 { clearFloatTexture(front, into: cb) }
        encodeEffectFragment("ollin_fx_weighted_sum", inputs: [front, frame], output: back,
                             params: [SIMD4(1 / Float(step.count), 0, 0, 0)], into: cb)
        subframeMean = (back, front)
        return back
    }

    /// Upload `drawer`'s recorded geometry and issue its draws into `encoder`,
    /// one per batch in call order so triangles and SDF shapes composite
    /// front-to-back as the sketch drew them. Shared by the on-screen and
    /// off-screen (export) paths.
    func encode(_ drawer: Drawer, viewport: SIMD2<Float>,
                        attachment: SIMD2<Float>? = nil,
                        // The pixel size of the attachment this pass actually renders
                        // into, when that differs from `attachment` (a temporal upscale
                        // renders the geometry smaller than the drawable). Only the
                        // light grid reads it, and only to check that the grid it would
                        // take was culled over the view this pass is drawing.
                        renderSize: SIMD2<Float>? = nil,
                        into encoder: MTLRenderCommandEncoder,
                        triangleBuffer: MTLBuffer?, sdfBuffer: MTLBuffer?,
                        imageBuffer: MTLBuffer?, glyphBuffer: MTLBuffer?,
                        pointBuffer: MTLBuffer?, meshBuffer: MTLBuffer?,
                        lineBuffer: MTLBuffer? = nil,
                        instancedMeshBuffer: MTLBuffer? = nil,
                        meshInstanceBuffer: MTLBuffer? = nil,
                        sdfGroupBuffer: MTLBuffer? = nil, sdfNodeBuffer: MTLBuffer? = nil,
                        sdf3DGroupBuffer: MTLBuffer? = nil, sdf3DNodeBuffer: MTLBuffer? = nil,
                        depthFormat: MTLPixelFormat?,
                        stencil hasStencil: Bool = false,
                        shadowMap: MTLTexture? = nil,
                        shadowCube: MTLTexture? = nil,
                        shadowAccel: MTLAccelerationStructure? = nil,
                        reflectAccel: MTLAccelerationStructure? = nil,
                        reflectGeoOffsets: MTLBuffer? = nil,
                        halfResField: (color: MTLTexture, depth: MTLTexture, region: SIMD4<Float>)? = nil,
                        halfResFieldShadow: MTLTexture? = nil,
                        deferredReflection: (texture: MTLTexture, guide: MTLTexture,
                                             scale: Float)? = nil,
                        contactShadow: MTLTexture? = nil,
                        gi: GIResolved? = nil,
                        caustics: MTLTexture? = nil,
                        pathTraced: PathTracedLayer? = nil,
                        sceneBehind: (texture: MTLTexture, depth: MTLTexture,
                                      bounds: MTLTexture, spans: MTLTexture,
                                      viewProjection: simd_float4x4,
                                      inverseViewProjection: simd_float4x4)? = nil,
                        skippingTransmissive: Bool = false,
                        // The ground a wet stroke medium drags (the frame drawn once
                        // more without its wet strokes; `encodeStrokeGroundPass`),
                        // and the flag that pass itself sets to leave them out.
                        strokeGround: MTLTexture? = nil,
                        skippingWetStrokes: Bool = false,
                        target passTarget: RenderTarget? = nil,
                        // The overlay pass draws only the runs a `withOverlay` block
                        // tagged, and every other pass skips them.
                        overlay passOverlay: Bool = false,
                        taaJitter: SIMD2<Float> = .zero,
                        // Which of an export's temporal-AA passes this is, and how
                        // many there are: a traced shadow then traces its share of
                        // one sample set (see `OllinLighting.shadowPass`). nil, every
                        // pass outside that loop, traces the whole set.
                        taaPass: (index: Int, count: Int)? = nil,
                        // The canvas's own color format when it is not the shared
                        // linear one (a single-precision accumulation surface). A
                        // layer pass takes its format from `passTarget` instead.
                        canvasColorFormat: MTLPixelFormat? = nil,
                        // The hidden layer's pass (the canvas depth of field's
                        // second layer): the first layer's resolved depth and the
                        // peel's rule. Every 3D kind with a peel variant draws
                        // through it, keeping only what lies behind that depth; a
                        // kind without one draws as it does on the canvas, and the
                        // live grid and a mesh's ink line stay out. nil (every
                        // other pass) leaves the loop unchanged.
                        peel: (depth: MTLTexture, params: OllinPeel)? = nil,
                        // A single-sample pass (an accumulator's pass of light
                        // particles alone): every pipeline is built for one sample,
                        // and the light particles take the splat that keeps a sub-
                        // pixel point's light where multisampling would have.
                        singleSample: Bool = false,
                        // The attachment format when the pass draws into one of
                        // the renderer's own choosing rather than its layer's.
                        layerFormat: MTLPixelFormat? = nil) {
        let vertices = drawer.vertices
        let instances = drawer.sdfInstances
        let imageVertices = drawer.imageVertices
        let glyphVertices = drawer.glyphVertices
        let points = drawer.points
        let meshVertices = drawer.meshVertices
        let groups = drawer.sdfGroups
        let nodes = drawer.sdfNodes
        let groups3D = drawer.sdf3DGroups
        let nodes3D = drawer.sdf3DNodes
        let batches = drawer.batches
        // A pass holding only a volume still resolves its lighting for it.
        guard !batches.isEmpty || (peel == nil && !passOverlay && !skippingTransmissive
                                   && drawer.hasVolumes(for: passTarget)) else { return }

        if !vertices.isEmpty, let triangleBuffer {
            vertices.withUnsafeBytes { raw in
                triangleBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !instances.isEmpty, let sdfBuffer {
            instances.withUnsafeBytes { raw in
                sdfBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !imageVertices.isEmpty, let imageBuffer {
            imageVertices.withUnsafeBytes { raw in
                imageBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !glyphVertices.isEmpty, let glyphBuffer {
            glyphVertices.withUnsafeBytes { raw in
                glyphBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !points.isEmpty, let pointBuffer {
            points.withUnsafeBytes { raw in
                pointBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !meshVertices.isEmpty, let meshBuffer {
            meshVertices.withUnsafeBytes { raw in
                meshBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !drawer.instancedMeshVertices.isEmpty, let instancedMeshBuffer {
            drawer.instancedMeshVertices.withUnsafeBytes { raw in
                instancedMeshBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !drawer.meshInstances.isEmpty, let meshInstanceBuffer {
            drawer.meshInstances.withUnsafeBytes { raw in
                meshInstanceBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        // The lines through the camera: every core vertex of the frame, then every
        // fringe vertex, so a batch finds its fringe past the whole core run.
        let lineStride = MemoryLayout<OllinLineVertex>.stride
        if drawer.lineVertexCount > 0, let lineBuffer {
            drawer.lineCoreVertices.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                lineBuffer.contents().copyMemory(from: base, byteCount: raw.count)
            }
            drawer.lineFringeVertices.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                (lineBuffer.contents() + drawer.lineCoreVertices.count * lineStride)
                    .copyMemory(from: base, byteCount: raw.count)
            }
        }
        if !groups.isEmpty, let sdfGroupBuffer {
            groups.withUnsafeBytes { raw in
                sdfGroupBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !nodes.isEmpty, let sdfNodeBuffer {
            nodes.withUnsafeBytes { raw in
                sdfNodeBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !groups3D.isEmpty, let sdf3DGroupBuffer {
            groups3D.withUnsafeBytes { raw in
                sdf3DGroupBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        if !nodes3D.isEmpty, let sdf3DNodeBuffer {
            nodes3D.withUnsafeBytes { raw in
                sdf3DNodeBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }

        // Texels per canvas point for this pass: a layer's own pixel size over its
        // logical size, or the canvas attachment the caller named over the viewport
        // (1:1 when it named none). The light particle path sizes a one-pixel
        // point in texels from it; nothing else reads it.
        let attachmentSize: SIMD2<Float> = passTarget.map {
            SIMD2(Float($0.pixelWidth), Float($0.pixelHeight))
        } ?? (attachment ?? viewport)
        let pixelScale = SIMD2<Float>(viewport.x > 0 ? attachmentSize.x / viewport.x : 1,
                                      viewport.y > 0 ? attachmentSize.y / viewport.y : 1)
        // The fewest pixels a canvas unit takes along either side in this pass,
        // counted on the smaller size the geometry is really drawn at when
        // there is one: an image run that lands more texels than this on a
        // canvas unit reads its picture small (`GeometryBatch.imageTexelRate`).
        let drawnSize = renderSize ?? attachmentSize
        let pixelsPerUnit = min(viewport.x > 0 ? drawnSize.x / viewport.x : 1,
                                viewport.y > 0 ? drawnSize.y / viewport.y : 1)
        // A single-precision layer (or accumulation surface) builds every pipeline
        // drawn into it against its own format; the canvas and half-float layers
        // leave the key untouched.
        let passColorFormat: MTLPixelFormat? = (layerFormat ?? passTarget?.pixelFormat).map {
            $0 == linearFormat ? nil : $0
        } ?? canvasColorFormat
        var uniforms = Uniforms(viewport: viewport, clipDepth: 0,
                                batchTransformed: 0,
                                batchTransform: matrix_identity_float3x3,
                                pixelScale: pixelScale)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)

        // 3D camera constants for the points3D batches, bound once at index 2 —
        // distinct from the 2D Uniforms at index 1, so the 2D batches around a 3D
        // one are undisturbed. Built from the camera and the viewport's aspect.
        var uniforms3D: Uniforms3D? = nil
        if let camera = drawer.camera3D {
            // `taaJitter` is the main canvas's sub-pixel offset under temporal AA
            // (zero otherwise, and always zero for a render-target pass, which has
            // no accumulation to resolve a jitter with).
            var u3 = makeUniforms3D(drawer, camera: camera, viewport: viewport, jitter: taaJitter)
            encoder.setVertexBytes(&u3, length: MemoryLayout<Uniforms3D>.stride, index: 2)
            uniforms3D = u3   // the raymarch fragment also reads it (the ray + depth + step budget)
        }
        // The hidden layer's peel: the first layer's depth, bound once for every
        // peel variant in the pass (fragment texture 29); the rule is bound per
        // batch below, since whether a face turned away stays out is the kind's.
        if let peel { encoder.setFragmentTexture(peel.depth, index: 29) }

        // Every device-side decision a lighting uniform needs, applied the same way
        // to the frame's own light set and to each scoped one (see `Drawer.LightState`).
        // Read-only but for the renderer's own texture-array caches, so resolving a
        // second set neither disturbs the first nor draws anything.
        func resolvedLighting(set: Int) -> OllinLighting {
            // 3D mesh lighting for one light set, bound to the mesh fragment per mesh
            // batch below. `enabled` is 0 when that set set no light, so the mesh
            // fragment keeps the byte-identical normal-as-color path. One function, so
            // the frame's own set and a scoped one can never be resolved differently.
            var lighting = drawer.makeLighting(set: set)
            // Many lights: turn the tiled path on for this pass when the frame culled a
            // grid over exactly this view. A render target of its own proportions draws
            // its own camera view, so unless it happens to be the same size it falls
            // through to the frame's first `OLLIN_MAX_LIGHTS` instead.
            let gridSize = passTarget.map { SIMD2<Float>(Float($0.pixelWidth), Float($0.pixelHeight)) }
                ?? renderSize ?? attachmentSize
            // And a layer looking through another camera than the one the grid was
            // culled over draws another view whatever its size, so it reads the
            // inline lights as well.
            if drawer.camera3D == currentLightGridCamera {
                applyLightGrid(to: &lighting, width: Int(gridSize.x), height: Int(gridSize.y), set: set)
            } else {
                lighting.sceneLightCount = 0
            }
            // Image-based lighting: when an environment baked successfully this frame (resolved
            // by the caller before this pass), light the physically-based materials through its
            // maps. Otherwise leave iblEnabled 0, the flat-ambient path, byte-identical.
            if lighting.enabled != 0, drawer.environment != nil, currentIBL != nil {
                lighting.iblEnabled = 1
                // The user intensity times the per-environment auto-exposure normalization.
                lighting.iblIntensity = Float(drawer.environment?.intensity ?? 1) * currentIBLNormalization
                lighting.iblMaxMip = Float(currentIBLMaxMip)
                lighting.iblRotation = Float(drawer.environment?.rotation ?? 0)
            } else {
                lighting.iblEnabled = 0   // noLights() stays flat; no environment → flat ambient
            }
            // Area lights (rect/disk/tube) shade through the LTC tables: resolve them once per
            // frame so `ltcEnabled` gates the fragment's reads. The tables bind below with a
            // never-sampled stand-in when absent, so the declared textures are never missing.
            let setLights: [Light] = drawer.activeLights(inSet: set)
            if lighting.enabled != 0,
               setLights.contains(where: { (l: Light) -> Bool in
                   l.kind == .rectangle || l.kind == .disk || l.kind == .tube }) {
                lighting.ltcEnabled = ensureLTCTables() ? 1 : 0
            }
            // Light shaping (IES profiles / cookies): bake the frame's arrays once so the
            // gates open only when a packed light references a layer. The `makeLighting`
            // call above rebuilt `usedIESProfiles`/`usedLightCookies`, so the lists match
            // the packed indices. Same stand-in-binding discipline as the LTC tables.
            if lighting.enabled != 0, !drawer.usedIESProfiles.isEmpty {
                lighting.iesEnabled = ensureIESArray(drawer.usedIESProfiles) ? 1 : 0
            }
            if lighting.enabled != 0, !drawer.usedLightCookies.isEmpty {
                lighting.cookieEnabled = ensureCookieArray(drawer.usedLightCookies) ? 1 : 0
            }
            // Atmosphere: the renderer owns the quality-to-budget mapping, so the volumetric
            // march's step count resolves here (export lifts the automatic `.default` to
            // `.detail` through `effectiveQuality`, like the PCSS taps).
            if lighting.fogColor.w > 0 {
                lighting.fogParams2.x = Float(resolveVolumetricSteps(drawer.volumetricQualitySetting))
            }
            // Shadows only apply when the shadow pass actually populated a map / structure
            // (the render/image paths); the accumulation/texture paths pass nil, so clear the
            // caster index there and bind the 1×1 / dummy stand-ins so the fragment never
            // reads them. A directional/spot caster populates the 2D map, a point caster the
            // cube, or, on a ray-tracing device, the acceleration structure.
            // Clear the caster only when nothing can use it: a marched SDF field self-shadows
            // analytically (no map), so it keeps the caster index even when the map pass didn't
            // run. Meshes still see no shadow without a map (they'd sample the all-lit dummy).
            if shadowMap == nil && shadowCube == nil && shadowAccel == nil && drawer.sdf3DGroups.isEmpty {
                lighting.shadowLight = -1
            }
            // A ray-traced point or area caster: switch the fragment to the RT path (shadowKind 2)
            // and resolve the sketch's quality tier to a concrete ray count for this GPU. The
            // structure is bound whenever *any* caster traces against it, so the flip asks
            // whether the primary is one of the kinds that trace: a directional key beside a
            // traced point light keeps its own 2D map.
            if shadowAccel != nil, lighting.shadowKind == 1 || casterGPUKind(lighting) >= 3 {
                lighting.shadowKind = 2
                lighting.shadowSamples = resolveShadowSamples(drawer.shadowQualitySetting)
                // A traced *panel* caster reads `shadowDepthB` as the sampled panel's scale
                // about its center (the shadowSoftness dial; 0.5 default = the physical
                // extent); the packing left the 2D map's linearization term there.
                if casterGPUKind(lighting) >= 3 {
                    lighting.shadowDepthB = Float(drawer.shadowSoftnessAmount * 2)
                }
            } else if lighting.shadowLight >= 0 && lighting.shadowKind == 0 {
                // A directional/spot 2D caster runs PCSS (soft shadows): it budgets texture taps,
                // not rays, and the count is hardware-independent (cheap samples on any GPU).
                lighting.shadowSamples = resolveShadowTaps2D(drawer.shadowQualitySetting)
            }
            // The caster list follows those device-side decisions: slot 0 mirrors them, and
            // every extra caster takes what its own kind needs (or drops, with no map, cube,
            // or structure to read).
            finalizeShadowCasters(drawer, &lighting, renderedMap: shadowMap != nil,
                                  renderedCube: shadowCube != nil, traced: shadowAccel != nil)
            if let taaPass, taaPass.count > 1 {
                shareTracedShadows(&lighting, pass: taaPass, setting: drawer.shadowQualitySetting)
            }
            // Ray-traced reflections: a physically-based metal traces the caster accel for its
            // reflection (replacing the IBL prefilter sample). The flag gates it; off → the
            // byte-identical IBL-prefilter path. The renderer owns the hardware check, so this is
            // set only when the shadow pass actually built a reflection accel on a tracing device.
            // When the pre-pass traced (and, live, accumulated) the reflection off-screen, the
            // fragments sample that texture by screen position instead of tracing inline (the
            // anti-aliased path); the scale is 1 while the layer renders at full resolution.
            if reflectAccel != nil { lighting.rtReflections = 1 }
            if let deferredReflection {
                lighting.rtReflectionDeferred = 1
                lighting.rtReflectionScale = deferredReflection.scale
            }
            // Caustics: the resolved photon layer this frame's caustics pass produced
            // (nil keeps `causticsEnabled` 0 and every carrier's branch untaken,
            // byte-identical). Main canvas only, like the deferred reflection; the
            // scale is 1 while the layer renders at full resolution.
            // The scene behind the glass (`sceneThroughGlass()`): the layer this frame's
            // pre-pass drew with every transmissive surface taken out, read by a transmissive
            // fragment along its own refracted direction. nil keeps `sceneBehind.x` 0 and
            // every carrier's branch untaken, byte-identical. The view projection is the one
            // the layer was actually drawn with, so an exit point lands on the texel it
            // holds; the layer's top mip drives the roughness blur, and the fade band is a
            // fixed fraction of the frame. The inverse turns the layer's depth back into
            // scene points, the ground a solid body's exiting ray walks to. The last
            // value is the walk's test switch (`MetalRenderer.skipsSceneBlocks`).
            if let sceneBehind {
                lighting.sceneBehind = SIMD4(1, Float(sceneBehind.texture.mipmapLevelCount - 1),
                                             Float(sceneBehindEdgeFade),
                                             MetalRenderer.skipsSceneBlocks ? 0 : 1)
                lighting.sceneViewProjection = sceneBehind.viewProjection
                lighting.sceneInverseViewProjection = sceneBehind.inverseViewProjection
            }
            if caustics != nil {
                lighting.causticsEnabled = 1
                lighting.causticsScale = 1.0
            }
            // Global illumination: the probe field this frame's GI pass resolved (nil keeps
            // `giOrigin.w` 0 and every carrier's GI branch untaken, byte-identical). The
            // renderer owns the hardware check, so this is set only when that pass actually
            // updated the atlases on a tracing device.
            packGI(gi, into: &lighting, intensity: drawer.giIntensity)
            // A directional/spot caster has each field render into the 2D map (so meshes receive it
            // from there); a point/ray-traced caster has no map a field can render into, so the lit
            // mesh fragments resolve the cast another way. `fieldCasterCount` > 0 turns that on (only
            // for a point/RT caster with fields); 0 keeps the mesh path byte-identical.
            lighting.fieldCasterCount = resolveFieldCasterCount(lighting, drawer)
            // How they resolve it: sample a precomputed half-res field-shadow texture by screen
            // position (the live RenderQuality path) when one was rendered this frame, else the inline
            // per-pixel march (full-res / export, byte-identical). The viewport scales the screen uv.
            if halfResFieldShadow != nil {
                lighting.fieldShadowMode = 1
                lighting.fieldShadowScale = Float(resolveRaymarchScale(drawer.raymarchQualitySetting))
            }
            // Contact shadows: the mask the pre-pass marched this frame, sampled by the
            // mesh fragments by screen position. nil = the pass didn't run (no caster,
            // no camera, or a pass that never runs pre-passes: targets, accumulation,
            // texture handoff), so the gate zeroes and the fragments' sample branch is
            // untaken, byte-identical. The scale is 1 while the mask renders full-res.
            if contactShadow != nil {
                lighting.contactShadow.y = 1.0
                lighting.contactShadow.z = Float(resolveContactShadowSteps())
            } else {
                lighting.contactShadow.x = 0
            }
            return lighting
        }
        var lighting = resolvedLighting(set: 0)
        // A cloud's shadow on this pass's solids: the volumes drawn into this target
        // with a thickness, each with its transmittance grid toward every caster
        // (prepared ahead of the pass), as the table the lit mesh fragments read at
        // buffer 11. The overlay has no solids to shade; every other pass takes it,
        // the hidden layer and the pass behind the glass included, so what a lens
        // or a pane shows of a floor is shadowed as the floor is. Only the frame's
        // own lights cast (a scoped set resolves no casters), so the count rides
        // on set 0 alone.
        let volumeShadow = passOverlay ? VolumeShadowTable()
            : volumeShadowTable(target: passTarget, lighting: lighting)
        lighting.volumeShadowCount = Int32(volumeShadow.entries.count)
        if !volumeShadow.textures.isEmpty {
            encoder.useResources(volumeShadow.textures, usage: .read, stages: .fragment)
        }
        // The scoped sets resolved up front: the shaping/LTC texture arrays they share
        // are baked while resolving, so every set must have packed before the first
        // draw binds one. A frame with no scoped set resolves once, as it always did.
        var setLighting: [Int: OllinLighting] = [:]
        for set in 1 ... max(drawer.lightSets.count, 1) where set <= drawer.lightSets.count {
            setLighting[set] = resolvedLighting(set: set)
        }
        /// The uniform a batch's light set shades against.
        func resolved(forSet set: Int) -> OllinLighting {
            set == 0 ? lighting : (setLighting[set] ?? lighting)
        }
        let shadowTexture = shadowMap ?? ensureDummyShadowMap()
        let shadowCubeTexture = shadowCube ?? ensureDummyPointShadowMap()
        // The volumes that composite over this pass once it ends read the same
        // lighting, shadow map, and camera (the hidden layer, the overlay, and the
        // pass behind the glass are not the pass a volume draws over).
        if peel == nil, !passOverlay, !skippingTransmissive {
            keepVolumeLight(drawer, target: passTarget, lighting: lighting, sets: setLighting,
                            shadowMap: shadowTexture, uniforms3D: uniforms3D)
        }
        // When the mesh fragments are compiled with RT shadows, an acceleration structure
        // is always part of their signature, so bind the real one this frame or a dummy
        // Skybox backdrop: when the environment shows as the scene's background, fill the
        // frame with it (a fullscreen view-ray cube sample) before the geometry, with depth
        // disabled, so the depth-tested meshes composite in front and a mirror's reflection
        // matches what's behind it. The per-batch loop resets the pipeline + depth state.
        var skyKey = PipelineKey.skybox(depth: depthFormat)
        if hasStencil { skyKey.stencilFormat = .stencil8 }
        // The draws outside the batch loop are built for the pass's own color
        // format and sample count as every batch is, or a sky over a canvas
        // kept in single precision is a pipeline made for another attachment.
        if let passColorFormat { skyKey.colorFormat = passColorFormat }
        skyKey.singleSample = singleSample
        var skyboxDrawn = false
        // Never in the overlay pass: that pass starts from the finished frame, and
        // the backdrop drawn again there, full-frame with no depth, would cover
        // everything the frame drew (it did: a captioned scene under a sky lost
        // every surface and kept the sky and the caption).
        if !passOverlay, lighting.iblEnabled != 0, drawer.environment?.showsBackground == true,
           var skyUniforms = uniforms3D, let skyTex = currentIBLSkyboxTexture,
           let skyPipe = try? pipeline(skyKey) {
            skyboxDrawn = true
            encoder.setRenderPipelineState(skyPipe)
            // Always-pass, no write. The explicit state, not nil: the Metal
            // validation layer rejects a nil depth-stencil state.
            encoder.setDepthStencilState(noDepthState)
            encoder.setFragmentBytes(&skyUniforms, length: MemoryLayout<Uniforms3D>.stride, index: 0)
            // params.y is the auto-exposure-normalized intensity (shared with the lighting);
            // params.z the backdrop blur as an equirect mip LOD. The blur is the user's value
            // or auto — a gentle soft-focus at 1K easing to sharp at 4K (a magnified low-res
            // backdrop wants softening; the bicubic reconstruction keeps it un-blocky either way).
            // A cloudy procedural sky opts out of the auto soft-focus: its bake is the
            // content's own resolution (clouds are self-antialiased volume, not a
            // magnified photograph), so the sharp bicubic read is the right default.
            // Gated on the source really being a sky: a stray clouds value on an HDRI
            // is ignored by the bake and must not change its backdrop either.
            let cloudySky = drawer.environment.map { env in
                if case .sky = env.source { env.clouds != nil } else { false }
            } ?? false
            let autoBlur: Float = cloudySky
                ? 0 : max(0, min(0.15, 0.15 * (4096 - Float(skyTex.width)) / 3072))
            let blur = drawer.environment?.backgroundBlur.map { Float($0) } ?? autoBlur
            var skyParams = SIMD4<Float>(lighting.iblRotation, lighting.iblIntensity, blur * 4.0, 0)
            encoder.setFragmentBytes(&skyParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            // The procedural sky's own sun, drawn at its size when it lights the scene
            // (the bake left it out); all zeros, the gate closed, for every other backdrop.
            var skySun = drawer.skySunDisc ?? [SIMD4<Float>](repeating: .zero, count: 2)
            encoder.setFragmentBytes(&skySun, length: skySun.count * MemoryLayout<SIMD4<Float>>.stride,
                                     index: 2)
            encoder.setFragmentTexture(skyTex, index: 0)
            profile.drawCalls += 1   // the skybox backdrop
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        // that's never traced (the fragment only traces it when shadowKind == 2).
        // Bind one acceleration structure at fragment buffer 3: the fragment traces it for
        // both the point shadow (shadowKind 2) and the reflection (rtReflections); when both
        // are active they're the same object, otherwise whichever is set (a never-traced dummy
        // when neither). The per-geometry offsets at buffer 7 feed the reflection hit fetch.
        let traceAccel = shadowAccel ?? reflectAccel
        let shadowAccelStructure = rayTracedShadows ? (traceAccel ?? ensureDummyShadowAccel()) : nil
        // Whether this pass's lit fragments can trace at all. Every traced path asks
        // the lighting first (a caster of the traced kind, `rtReflections`), and the
        // lighting says so only when this pass was handed a structure: with neither
        // one, nothing traces, and the lit kinds draw through the pipelines built
        // without the traced paths. Only a device that traces has the two variants.
        let passTracesNothing = rayTracedShadows && usesUntracedPipelines && traceAccel == nil
        // A pass that has a structure to cast shadows against and traces no
        // reflections (`rtReflections` is set above from this same structure) draws
        // its lit kinds through the build without the reflection and refraction
        // paths, which are most of what the traversal costs.
        let passTracesShadowsOnly = rayTracedShadows && usesUntracedPipelines
            && traceAccel != nil && reflectAccel == nil
        let geoOffsetsBuffer = rayTracedShadows ? (reflectGeoOffsets ?? ensureDummyGeoOffsets()) : nil

        // Air fog backdrop: with atmosphere on, fill the frame with the air's own glow
        // (ambient fog + marched light shafts) right after the skybox, with the same
        // no-depth recipe, so beams hang in empty air; the depth-tested surfaces, which
        // fog themselves to their own depth, composite in front. Premultiplied
        // source-over, so with no fog density (beams only) the backdrop is untouched.
        // The per-batch loop resets the pipeline + depth state, like the skybox.
        var airKey = PipelineKey.fogAir(depth: depthFormat)
        if hasStencil { airKey.stencilFormat = .stencil8 }
        if let passColorFormat { airKey.colorFormat = passColorFormat }
        airKey.singleSample = singleSample
        // Aerial perspective's air veil steps aside behind a skybox: the backdrop is
        // the world at infinity with its own atmosphere in it (the procedural sky
        // literally *is* this scattering integral to infinity), so painting the
        // scene-scale veil over it would double-count; only the marched beams still
        // add. The flag is stored in the reserved fogParams2.z, read by the air fragment
        // alone (no surface path touches it). Classic fog keeps painting over the
        // sky: fog is an occluding medium, and a fogged frame should swallow its
        // backdrop too.
        if lighting.fogColor.w > 1.5 { lighting.fogParams2.z = skyboxDrawn ? 1 : 0 }
        // Never in the overlay pass, for the backdrop's reason: drawn again over the
        // finished frame with no depth, the air took every pixel as open to the far
        // plane, and a low mist under a caption became one sheet below the horizon.
        if !passOverlay, lighting.fogColor.w > 0, var airUniforms = uniforms3D,
           let airPipe = try? pipeline(airKey) {
            encoder.setRenderPipelineState(airPipe)
            encoder.setDepthStencilState(noDepthState)
            encoder.setFragmentBytes(&airUniforms, length: MemoryLayout<Uniforms3D>.stride, index: 0)
            encoder.setFragmentBytes(&lighting, length: MemoryLayout<OllinLighting>.stride, index: 1)
            encoder.setFragmentTexture(shadowTexture, index: 1)
            if let shadowSampler { encoder.setFragmentSamplerState(shadowSampler, index: 1) }
            encoder.setFragmentTexture(iesArrayTexture ?? shapingStandIn(), index: 10)
            encoder.setFragmentTexture(cookieArrayTexture ?? shapingStandIn(), index: 11)
            profile.drawCalls += 1   // the aerial-perspective air veil
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        // The strip must be bound whenever the SDF fragment runs (it references
        // the texture even for all-solid frames), so resolve it once per encode.
        let strip = gradientStripTexture(for: drawer.gradientRows)

        let vertexStride = MemoryLayout<OllinVertex>.stride
        let instanceStride = MemoryLayout<SDFInstance>.stride
        let groupStride = MemoryLayout<SDFGroupInstance>.stride
        let group3DStride = MemoryLayout<SDF3DGroupInstance>.stride
        let imageStride = MemoryLayout<OllinImageVertex>.stride
        let pointStride = MemoryLayout<OllinPoint>.stride
        let meshStride = MemoryLayout<OllinMeshVertex>.stride
        let meshInstanceStride = MemoryLayout<OllinMeshInstance>.stride
        // Everything the lit solid/textured mesh fragments read, bound the same
        // way for the `.mesh3D` and `.meshInstanced` arms (one function so the
        // two can never drift): shadow maps + samplers, the lighting + finish
        // uniforms, the RT acceleration structure and reflection-fetch buffers,
        // the SDF field buffers, IBL, LTC, light shaping, sheen, contact shadow,
        // the deferred reflection layer, and the GI atlases. The comments on
        // each binding live here, once.
        func bindLitMeshFragment(_ batchFinish: OllinMaterial, set: Int) {
            var batchLighting = resolved(forSet: set)
            // Shadow maps at fragment textures 1 (2D, directional/spot) and 2
            // (cube, point): the real map when that caster is active, a 1×1 dummy
            // otherwise (`lighting.shadowLight`/`shadowKind` gate the sampling).
            // Both share the one comparison sampler (lessEqual hardware PCF).
            encoder.setFragmentTexture(shadowTexture, index: 1)
            encoder.setFragmentTexture(shadowCubeTexture, index: 2)
            // 2D map: comparison sampler (hardware PCF). Cube: plain sampler (it
            // stores linear distance, read with `.sample`, manual PCF in-shader).
            if let shadowSampler { encoder.setFragmentSamplerState(shadowSampler, index: 1) }
            if let shadowCubeSampler { encoder.setFragmentSamplerState(shadowCubeSampler, index: 2) }
            encoder.setFragmentBytes(&batchLighting, length: MemoryLayout<OllinLighting>.stride, index: 0)
            // A cloud's shadow table (buffer 11; `volumeShadowCount` gates the read):
            // the pass's entries, or the one zero entry, so the declared argument is
            // always bound.
            if let table = volumeShadow.buffer { encoder.setFragmentBuffer(table, offset: 0, index: 11) }
            // Many lights: this set's whole light list (buffer 8) and the per-tile
            // index lists (buffer 9) its own cull wrote. Read only past
            // `OLLIN_MAX_LIGHTS` (`sceneLightCount` gates it); a one-element stand-in
            // otherwise, so the declared arguments are never missing.
            bindLightGrid(encoder, set: set)
            // The surface finish (shading model + Blinn-Phong/rim/subsurface/
            // iridescence) is one uniform bound per batch.
            var finish = batchFinish
            encoder.setFragmentBytes(&finish, length: MemoryLayout<OllinMaterial>.stride, index: 1)
            // Ray-traced point shadows: the fragment traces this acceleration
            // structure at buffer 3 (a dummy when shadowKind != 2, never traced).
            if let accel = shadowAccelStructure {
                useTracedScene(encoder, accel)
                encoder.setFragmentAccelerationStructure(accel, bufferIndex: 3)
            }
            // Ray-traced reflections: the flat mesh buffer (whole, offset 0, for absolute
            // indexing) at fragment buffer 6 and the per-geometry base-vertex offsets at 7,
            // so a physically-based fragment can fetch a reflection hit's triangle. Bound
            // whenever the fragment is RT-compiled (a dummy offsets buffer when reflections
            // are off; `lighting.rtReflections` gates the read). Both feed `ollin_rt_reflection`.
            // An instanced-only frame has no flat mesh buffer; the accel is empty then, so
            // no hit can read it and the offsets dummy satisfies the declared argument.
            if rayTracedShadows {
                encoder.setFragmentBuffer(meshBuffer ?? geoOffsetsBuffer, offset: 0, index: 6)
            }
            if let geoOffsetsBuffer {
                encoder.setFragmentBuffer(geoOffsetsBuffer, offset: 0, index: 7)
            }
            // The SDF field group + nodes (buffers 4/5) so a lit mesh can march them
            // toward a point/ray-traced caster (a field's cast shadow). Always allocated
            // (min one element) for a 3D frame; `lighting.fieldCasterCount` gates the
            // march, so this is inert (and byte-identical) when there are no fields.
            if let sdf3DGroupBuffer { encoder.setFragmentBuffer(sdf3DGroupBuffer, offset: 0, index: 4) }
            if let sdf3DNodeBuffer { encoder.setFragmentBuffer(sdf3DNodeBuffer, offset: 0, index: 5) }
            // The half-res field-shadow texture (the live RenderQuality path) the fragment
            // samples when `lighting.fieldShadowMode == 1`; a never-sampled stand-in (the
            // gradient `strip`) otherwise, so the declared texture is always bound.
            encoder.setFragmentTexture(halfResFieldShadow ?? strip, index: 3)
            // The image-based-lighting maps the physically-based fragment samples when
            // `lighting.iblEnabled == 1`: the irradiance + prefiltered cubes (tex 4/5)
            // and the BRDF LUT (tex 6). Never-sampled stand-ins (a 1×1 cube, the
            // gradient strip) otherwise, so the declared textures are always bound.
            if iblPlaceholderCube == nil { iblPlaceholderCube = makeCubeTexture(face: 1, mipped: false) }
            encoder.setFragmentTexture(currentIBLIrradiance ?? iblPlaceholderCube, index: 4)
            encoder.setFragmentTexture(currentIBLPrefilter ?? iblPlaceholderCube, index: 5)
            encoder.setFragmentTexture(iblBRDFLUTTexture ?? strip, index: 6)
            // The LTC tables (tex 8/9) for area lights; never-sampled stand-ins when
            // unloaded (`lighting.ltcEnabled` gates the read).
            encoder.setFragmentTexture(ltcMatTexture ?? strip, index: 8)
            encoder.setFragmentTexture(ltcAmpTexture ?? strip, index: 9)
            // The light-shaping arrays (tex 10/11: IES profiles + cookies); the
            // array stand-in otherwise (`iesEnabled`/`cookieEnabled` gate).
            encoder.setFragmentTexture(iesArrayTexture ?? shapingStandIn(), index: 10)
            encoder.setFragmentTexture(cookieArrayTexture ?? shapingStandIn(), index: 11)
            // The sheen directional-albedo LUT (tex 12); a never-sampled stand-in
            // unless a material carries sheen (its sheen color gates the read).
            encoder.setFragmentTexture(sheenLUT ?? strip, index: 12)
            // The contact-shadow mask (tex 16), sampled by screen position when
            // `lighting.contactShadow.x` is set; a never-sampled stand-in otherwise.
            encoder.setFragmentTexture(contactShadow ?? strip, index: 16)
            // The scene behind the glass (tex 27), read along a transmissive surface's
            // own refracted direction when `lighting.sceneBehind.x` is set; a
            // never-sampled stand-in otherwise.
            encoder.setFragmentTexture(sceneBehind?.texture ?? strip, index: 27)
            // Its resolved depth (tex 28), the ground the lens walk reads; the slot
            // is a `depth2d`, so the stand-in is a depth texture too.
            encoder.setFragmentTexture(sceneBehind?.depth ?? ensureDummyDepth(), index: 28)
            // The lens walk's skip table (tex 30): that depth's nearest and farthest
            // by block and by region; a never-sampled stand-in otherwise.
            encoder.setFragmentTexture(sceneBehind?.bounds ?? strip, index: 30)
            // How far each pixel's own surface runs on in depth (tex 31), read where
            // the walk's ray goes under a pixel; a never-sampled stand-in otherwise.
            encoder.setFragmentTexture(sceneBehind?.spans ?? strip, index: 31)
            // The pre-traced reflection layer (tex 7) when the deferred path is on;
            // a never-sampled stand-in otherwise (`rtReflectionDeferred` gates the
            // read). Only part of the RT-compiled fragment signature.
            if rayTracedShadows {
                encoder.setFragmentTexture(deferredReflection?.texture ?? strip, index: 7)
                // The reflection G-buffer's normal + coverage (tex 26): the guide the
                // half-size layer's four taps are weighted by. Read only inside the
                // same `rtReflectionDeferred` branch, so the stand-in is never sampled.
                encoder.setFragmentTexture(deferredReflection?.guide ?? strip, index: 26)
                // The GI probe atlases + relocation offsets (tex 13/14/15);
                // never-sampled stand-ins unless the frame resolved a probe
                // field (`giOrigin.w` gates).
                encoder.setFragmentTexture(gi?.irradiance ?? strip, index: 13)
                encoder.setFragmentTexture(gi?.depth ?? strip, index: 14)
                encoder.setFragmentTexture(gi?.offsets ?? strip, index: 15)
                // The resolved caustics layer (tex 25), added by screen position
                // when `causticsEnabled`; a never-sampled stand-in otherwise.
                encoder.setFragmentTexture(caustics ?? strip, index: 25)
            }
        }
        // On the half-res raymarch tier all fields composite in one upsample at the first field
        // batch; this flag skips the rest (their geometry already merged into the half-res target).
        var compositedHalfResFields = false
        // The path-traced export layer composites once, at the first batch the trace
        // took (the traced image covers all of them, so draw order against the 2D
        // content around them holds); this flag skips the rest.
        var pathTracedComposited = false
        func compositePathTraced(_ layer: PathTracedLayer) {
            guard !pathTracedComposited else { return }
            encodePathTraceComposite(layer, into: encoder, uniforms3D: uniforms3D,
                                     depthFormat: depthFormat, hasStencil: hasStencil)
            pathTracedComposited = true
        }
        for i in batches.indices {
            let batch = batches[i]
            let next = i + 1 < batches.count ? batches[i + 1] : nil
            // Each pass draws only its own batches: the main pass (passTarget nil)
            // skips target-tagged runs, and a target pass skips everything but its
            // own. `next` stays the globally-next batch so the buffer range is right.
            if batch.target !== passTarget { continue }
            if batch.overlay != passOverlay { continue }
            // The scene-behind pre-pass draws the frame with the glass taken out, so a
            // refracted read finds what stands behind the body rather than the body
            // itself. Off (the default) this never fires and the loop is unchanged.
            if skippingTransmissive, batch.isTransmissive { continue }
            // The wet-ground pre-pass draws the frame with the wet strokes taken
            // out, so a wet stroke drags what lies under it, never itself.
            if skippingWetStrokes, batch.readsGround { continue }
            // A clip batch without a stencil attachment can't draw (its pipeline
            // declares the stencil format); skip it, so a failed stencil allocation
            // degrades to unclipped drawing rather than a validation error.
            if !hasStencil, batch.kind == .clipPush || batch.kind == .clipPop { continue }
            // A retained `Batch` replay: hand the whole reference off before the
            // pipeline lookup (each of its inner runs resolves its own pipeline),
            // then restore this loop's uniforms binding and carry on.
            if batch.kind == .retained {
                if let handle = batch.retained {
                    encodeRetained(handle, reference: batch, drawer: drawer,
                                   loopUniforms: uniforms, into: encoder,
                                   depthFormat: depthFormat, hasStencil: hasStencil, colorFormat: passColorFormat,
                                   resolution: attachmentSize,
                                   strokeGround: strokeGround, skippingWetStrokes: skippingWetStrokes,
                                   standIn: strip)
                }
                continue
            }
            // The pipeline for this batch's geometry kind, blend mode, *and* the
            // pass's depth format; built on first use of a combination. A mesh batch
            // selects its variant: wireframe (edges only) or textured (a material
            // texture). Skip the batch if it can't be built (never expected; same shaders).
            let meshWireframe = batch.kind == .mesh3D && batch.meshWireframe
            let meshGrid = batch.kind == .mesh3D && batch.meshGrid
            // A run outside the lit scene: painted with a picture, or depth alone.
            // The drawer opens one only for those, so neither is ever a wireframe,
            // a matcap, or a material's run.
            let meshOccluder = batch.kind == .mesh3D && batch.meshOccluder
            let meshPicture = batch.kind == .mesh3D && !meshOccluder && batch.picture != nil
            let meshMatcap = batch.kind == .mesh3D && !batch.meshWireframe && !meshGrid && batch.matcap != nil
                && !meshPicture && !meshOccluder
            // A surface-mapped batch (any of the PBR map-set gates the drawer verified
            // and packed into the finish: metallic-roughness, occlusion, an emissive
            // map or constant emissive factor) takes the textured path's second twin.
            // A frame with placed decals routes *every* lit mesh batch there: the
            // decal loop lives only in that fragment, so a plain solid or textured
            // mesh can receive a stamp too (its map gates all stay zero, so it
            // shades as before, and a frame with no decals keeps its exact routing).
            let meshSurfaceMapped = batch.kind == .mesh3D && !batch.meshWireframe && !meshGrid
                && !meshMatcap && !meshPicture && !meshOccluder
                && (batch.finish.usesSurfaceMaps || !drawer.placedDecals.isEmpty)
            // A normal-mapped batch (nonzero `finish.normalScale`, set only when the
            // drawer verified uvs + tangents) takes the textured path's twin pipeline;
            // a normal map alone is enough to be "textured" (the base slot then binds
            // a 1×1 white stand-in, so the fragment's multiply is the identity). A
            // batch that also carries surface maps takes the second twin instead,
            // which folds the bend in behind the same gate.
            let meshNormalMapped = batch.kind == .mesh3D && !batch.meshWireframe && !meshGrid
                && !meshMatcap && !meshSurfaceMapped
                && batch.material?.normalTexture != nil && batch.finish.normalScale > 0
            let meshTextured = batch.kind == .mesh3D && !batch.meshWireframe && !meshGrid && !meshMatcap
                && (batch.material?.texture != nil || meshNormalMapped || meshSurfaceMapped)
            var pipelineKey = PipelineKey.forBatch(batch.kind, batch.blendMode, depth: depthFormat,
                                                   textured: meshTextured, wireframe: meshWireframe,
                                                   matcap: meshMatcap, grid: meshGrid,
                                                   normalMapped: meshNormalMapped,
                                                   surfaceMapped: meshSurfaceMapped,
                                                   light: batch.particleStyle == .light,
                                                   edges: batch.edgeSet != nil,
                                                   picture: meshPicture, occluder: meshOccluder,
                                                   shapeNeeds: batch.shapeNeeds,
                                                   imageHold: batch.imageHold,
                                                   squares: batch.imageSamplesNearest,
                                                   placesDepth: depthFormat != nil && batch.depth != nil)
            // A stencil-carrying pass (clipping active) needs every pipeline in it
            // to declare the stencil format, clipped or not.
            if hasStencil { pipelineKey.stencilFormat = .stencil8 }
            if let passColorFormat { pipelineKey.colorFormat = passColorFormat }
            // A pass with nothing to trace against draws its lit kinds through the
            // variant that traces nothing (see `PipelineKey.untraced`).
            if passTracesNothing, pipelineKey.holdsTracedPaths { pipelineKey.untraced = true }
            if passTracesShadowsOnly, pipelineKey.holdsTracedPaths { pipelineKey.tracesShadowsOnly = true }
            if singleSample {
                if batch.kind == .particles, batch.particleStyle == .light {
                    pipelineKey.vertex = "ollin_particle_splat_vertex"
                    pipelineKey.fragment = "ollin_particle_splat_fragment"
                }
                pipelineKey.singleSample = true
            }
            // One vertex a particle: a batch whose largest size the sketch named
            // draws each particle as a point primitive when that size fits the
            // GPU's point at this pass's texels per point, the quad otherwise.
            let particlePoints = batch.kind == .particles
                && batch.particleMaxSize.map {
                    MetalRenderer.particlePointFits(maxSize: $0, style: batch.particleStyle,
                                                    pixelScale: pixelScale)
                } ?? false
            if particlePoints { pipelineKey = pipelineKey.particlePoints() }
            // The hidden layer's pass: the 3D kinds with a peel variant draw through
            // it, with the rule bound per batch (a closed mesh's faces turned away
            // stay out; blades, splats, lines, water, and a depth scene have no
            // inside to keep out). The live grid is chrome and stays out whole, and
            // so does the ink line below, which rings the first layer's silhouette.
            if let peel {
                if meshGrid { continue }
                let cullsBackFaces: Bool
                switch batch.kind {
                case .mesh3D: cullsBackFaces = !meshWireframe && batch.meshClosed
                case .meshInstanced: cullsBackFaces = batch.meshClosed
                // Set again for each entry as it is drawn.
                case .meshField: cullsBackFaces = batch.field?.isClosed(entry: 0) ?? true
                case .points3D, .lines3D, .strands, .ocean, .depthScene: cullsBackFaces = false
                default: cullsBackFaces = false
                }
                let honors: Bool
                switch batch.kind {
                case .mesh3D: honors = !meshWireframe
                case .meshInstanced, .meshField, .points3D, .lines3D, .strands, .ocean, .depthScene,
                     .sdfGroup3D:
                    honors = true
                default: honors = false
                }
                if honors {
                    pipelineKey.peel = true
                    var rule = peel.params
                    rule.rule.y = cullsBackFaces ? 1 : 0
                    encoder.setFragmentBytes(&rule, length: MemoryLayout<OllinPeel>.stride, index: 10)
                }
            }
            // A batch painted by a shader draws through that shader's own pipeline
            // for its path; one that does not compile is skipped (and reported), so
            // a broken paint draws nothing rather than the vertex data as a color.
            let state: MTLRenderPipelineState
            if let paintShader = batch.paintShader,
               batch.kind == .sdf || batch.kind == .triangles || batch.kind == .fringe {
                guard let paint = paintPipeline(for: paintShader, kind: batch.kind, key: pipelineKey) else { continue }
                state = paint
            } else if batch.medium != nil, batch.kind == .fringe {
                guard let medium = try? pipeline(MetalRenderer.mediumKey(pipelineKey)) else { continue }
                state = medium
            } else if batch.fillMedium != nil, batch.kind == .triangles {
                guard let medium = try? pipeline(MetalRenderer.fillMediumKey(pipelineKey)) else { continue }
                state = medium
            } else {
                guard let plain = try? pipeline(pipelineKey) else { continue }
                state = plain
            }
            // In a depth pass (active camera): 3D batches z-test + write depth. A 2D
            // batch that opted into a depth (`depth(at:)`) does too: its constant
            // clip-z is fed to the 2D vertex shader so it occludes / is occluded by
            // 3D geometry, while a plain 2D batch leaves depth alone (clip-z 0) and
            // composites over in draw order. With no depth attachment the encoder
            // keeps its default state, so 2D-only frames are byte-identical to before.
            // A stencil pass layers the clip test on top: a content batch at a clip
            // level tests `equal` against it (the reference value), the clip push/pop
            // batches raise and lower it, and level-0 batches keep the plain states.
            if depthFormat != nil || hasStencil {
                // 3D splats, a depth-scene backdrop, and any depth-placed 2D batch
                // z-test + write; a plain 2D batch leaves depth alone. The depth
                // scene and 3D batches set their own clip-z (a fragment SV_Depth and
                // the camera projection), so only plain 2D batches feed `clipDepth`.
                let wantsDepth = depthFormat != nil && (batch.kind == .points3D || batch.kind == .lines3D
                    || batch.kind == .mesh3D
                    || batch.kind == .meshInstanced || batch.kind == .meshField
                    || batch.kind == .strands || batch.kind == .ocean
                    || batch.kind == .depthScene || batch.kind == .sdfGroup3D || batch.depth != nil)
                if hasStencil {
                    switch batch.kind {
                    case .clipPush:
                        // Raise the level where the enclosing level passes, so nested
                        // clips intersect. Depth is untouched.
                        encoder.setDepthStencilState(
                            clipDepthStencilState(ClipStateKey(depth: .always, stencil: .push)))
                        encoder.setStencilReferenceValue(UInt32(max(0, batch.clipLevel - 1)))
                    case .clipPop:
                        // Lower the popped level back, everywhere it was raised.
                        encoder.setDepthStencilState(
                            clipDepthStencilState(ClipStateKey(depth: .always, stencil: .pop)))
                        encoder.setStencilReferenceValue(UInt32(batch.clipLevel))
                    default:
                        if batch.clipLevel > 0 {
                            let depthMode: ClipStateKey.Depth = meshGrid ? .testNoWrite
                                : (wantsDepth ? .test : .always)
                            encoder.setDepthStencilState(
                                clipDepthStencilState(ClipStateKey(depth: depthMode, stencil: .equal)))
                            encoder.setStencilReferenceValue(UInt32(batch.clipLevel))
                        } else if depthFormat != nil {
                            encoder.setDepthStencilState(meshGrid ? depthTestNoWriteState
                                                         : (wantsDepth ? depthTestState : noDepthState))
                        } else {
                            // Unclipped content in a stencil-only pass: back to
                            // always-pass (nil is rejected by the validation layer).
                            encoder.setDepthStencilState(noDepthState)
                        }
                    }
                } else {
                    // The grid z-tests but doesn't write depth (occluded by the scene, occludes nothing).
                    encoder.setDepthStencilState(meshGrid ? depthTestNoWriteState
                                                 : (wantsDepth ? depthTestState : noDepthState))
                }
                if depthFormat != nil,
                   batch.kind != .points3D && batch.kind != .lines3D && batch.kind != .mesh3D
                    && batch.kind != .meshInstanced && batch.kind != .meshField && batch.kind != .strands && batch.kind != .ocean
                    && batch.kind != .depthScene && batch.kind != .sdfGroup3D {
                    uniforms.clipDepth = batch.depth ?? 0
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                }
            }
            switch batch.kind {
            case .triangles, .fringe:   // .fringe shares the triangle vertex buffer; only the pipeline differs (coverage is stored in `aa.x`)
                let end = next?.vertexStart ?? vertices.count
                let count = end - batch.vertexStart
                guard count > 0, let triangleBuffer else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(triangleBuffer, offset: batch.vertexStart * vertexStride, index: 0)
                if let paintShader = batch.paintShader {
                    bindPaint(paintShader, resolution: attachmentSize, viewport: viewport, into: encoder)
                }
                // A ribbon run's vertices come in pairs (`ollin_ribbon_vertex`).
                let drawn = batch.isRibbon ? count / 2 : count
                profile.countDraw(batch.kind, drawn)
                if let medium = batch.medium, batch.kind == .fringe {
                    encodeMediumRun(medium, vertexCount: drawn, key: pipelineKey,
                                    ground: strokeGround, standIn: strip, pixelScale: uniforms.pixelScale,
                                    hasStencil: hasStencil, clipLevel: batch.clipLevel,
                                    depthTested: depthFormat != nil && batch.depth != nil, into: encoder)
                } else if let medium = batch.fillMedium, batch.kind == .triangles {
                    encodeFillMediumRun(medium, vertexCount: drawn, ground: strokeGround, standIn: strip,
                                        pixelScale: uniforms.pixelScale, into: encoder)
                } else {
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: drawn)
                }
            case .sdf:
                let end = next?.instanceStart ?? instances.count
                let count = end - batch.instanceStart
                guard count > 0, let sdfBuffer else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(sdfBuffer, offset: batch.instanceStart * instanceStride, index: 0)
                // Rebind per batch — an image/glyph batch in between binds its own
                // texture at the same index.
                encoder.setFragmentTexture(strip, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                if let paintShader = batch.paintShader {
                    bindPaint(paintShader, resolution: attachmentSize, viewport: viewport, into: encoder)
                }
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            case .sdfGroup:
                // Composed SDF fields: each group is a covering quad whose fragment runs
                // the node VM. The group buffer is offset to this batch's first group; the
                // node buffer is bound whole to the fragment (groups carry an absolute
                // nodeStart), which walks [nodeStart, nodeStart + nodeCount).
                let end = next?.sdfGroupStart ?? groups.count
                let count = end - batch.sdfGroupStart
                guard count > 0, let sdfGroupBuffer, let sdfNodeBuffer else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(sdfGroupBuffer, offset: batch.sdfGroupStart * groupStride, index: 0)
                encoder.setFragmentBuffer(sdfNodeBuffer, offset: 0, index: 0)
                // The gradient strip + sampler (a gradient `fill`/`stroke` paints the merged
                // field/outline by field position); bound at 0 like the per-shape SDF path.
                encoder.setFragmentTexture(strip, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            case .sdfGroup3D:
                // Half-res tier: the fields were already sphere-traced into the half-res
                // color+depth in the pre-pass, and all of them composite in one upsample at
                // the first field batch (depth still decides mesh occlusion), so skip the rest.
                if let hf = halfResField, peel == nil {
                    if compositedHalfResFields { continue }
                    compositedHalfResFields = true
                    var upKey = PipelineKey.raymarchUpsample(depth: depthFormat ?? depthPixelFormat)
                    if hasStencil { upKey.stencilFormat = .stencil8 }
                    if let passColorFormat { upKey.colorFormat = passColorFormat }
                    guard let upState = try? pipeline(upKey) else { continue }
                    encoder.setRenderPipelineState(upState)
                    var region = hf.region
                    encoder.setFragmentBytes(&region, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    encoder.setFragmentTexture(hf.color, index: 0)
                    encoder.setFragmentTexture(hf.depth, index: 1)
                    profile.countDraw(batch.kind, 0)   // the fields were marched in the half-res pre-pass
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    continue
                }
                // Raymarched composed 3D fields: one instanced fullscreen triangle per
                // field, the fragment sphere-tracing it and writing depth so it z-tests
                // against the meshes (state set above). The group buffer is offset to this
                // batch's first field; the node buffer is bound whole (fields carry an
                // absolute nodeStart). Reuses the mesh lighting / material finish / shadow
                // bindings, plus the camera (with its inverse view-projection) for the ray.
                let end = next?.sdf3DGroupStart ?? groups3D.count
                let count = end - batch.sdf3DGroupStart
                guard count > 0, let sdf3DGroupBuffer, let sdf3DNodeBuffer,
                      var u3 = uniforms3D else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setFragmentBuffer(sdf3DGroupBuffer, offset: batch.sdf3DGroupStart * group3DStride, index: 0)
                encoder.setFragmentBuffer(sdf3DNodeBuffer, offset: 0, index: 1)
                // A field is absent from the deferred reflection layer (that pre-pass
                // traces the mesh carriers only), so its fragment must trace inline:
                // clear the deferred flag on the field's own lighting copy, or the
                // ambient's deferred branch reads the fragment's zero stand-in sample
                // and quietly leaves the raw environment in place of the traced scene
                // (a blinding silhouette rim wherever the environment outshines it).
                var fieldLighting = resolved(forSet: batch.lightSet)
                fieldLighting.rtReflectionDeferred = 0
                encoder.setFragmentBytes(&fieldLighting, length: MemoryLayout<OllinLighting>.stride, index: 2)
                bindLightGrid(encoder, set: batch.lightSet)   // many lights, exactly as the mesh carriers
                var finish3D = batch.finish
                encoder.setFragmentBytes(&finish3D, length: MemoryLayout<OllinMaterial>.stride, index: 3)
                encoder.setFragmentBytes(&u3, length: MemoryLayout<Uniforms3D>.stride, index: 4)
                encoder.setFragmentTexture(shadowTexture, index: 1)
                encoder.setFragmentTexture(shadowCubeTexture, index: 2)
                if let shadowSampler { encoder.setFragmentSamplerState(shadowSampler, index: 1) }
                if let shadowCubeSampler { encoder.setFragmentSamplerState(shadowCubeSampler, index: 2) }
                // The gradient strip + sampler (a gradient `fill` paints the field by screen
                // position); bound at 0, free here since the shadow textures take 1/2.
                encoder.setFragmentTexture(strip, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                // The image-based-lighting maps (tex 4/5/6), so a field under an environment
                // takes the same ambient a mesh does; never-sampled stand-ins otherwise
                // (`lighting.iblEnabled` gates the read), like the mesh path below.
                if iblPlaceholderCube == nil { iblPlaceholderCube = makeCubeTexture(face: 1, mipped: false) }
                encoder.setFragmentTexture(currentIBLIrradiance ?? iblPlaceholderCube, index: 4)
                encoder.setFragmentTexture(currentIBLPrefilter ?? iblPlaceholderCube, index: 5)
                encoder.setFragmentTexture(iblBRDFLUTTexture ?? strip, index: 6)
                // The LTC tables (tex 8/9) for area lights; never-sampled stand-ins when
                // unloaded (`lighting.ltcEnabled` gates the read).
                encoder.setFragmentTexture(ltcMatTexture ?? strip, index: 8)
                encoder.setFragmentTexture(ltcAmpTexture ?? strip, index: 9)
                // The light-shaping arrays (tex 10/11: IES profiles + cookies); the array
                // stand-in when the frame carries none (`iesEnabled`/`cookieEnabled` gate).
                encoder.setFragmentTexture(iesArrayTexture ?? shapingStandIn(), index: 10)
                encoder.setFragmentTexture(cookieArrayTexture ?? shapingStandIn(), index: 11)
                // The sheen directional-albedo LUT (tex 12); a never-sampled stand-in
                // unless a material carries sheen (its sheen color gates the read).
                encoder.setFragmentTexture(sheenLUT ?? strip, index: 12)
                // The GI probe atlases + relocation offsets (tex 13/14/15), matching the
                // mesh path; never-sampled stand-ins unless the frame resolved a probe
                // field (`giOrigin.w` gates).
                if rayTracedShadows {
                    encoder.setFragmentTexture(gi?.irradiance ?? strip, index: 13)
                    encoder.setFragmentTexture(gi?.depth ?? strip, index: 14)
                    encoder.setFragmentTexture(gi?.offsets ?? strip, index: 15)
                }
                // The mesh acceleration structure at buffer 5 so a marched field receives a mesh's
                // cast shadow under a ray-traced point caster (it traces toward the light, the
                // reverse of the cast). A dummy when shadowKind != 2, never traced; the cube path
                // (shadowKind 1) needs nothing, its cube + sampler are already bound at 2.
                if let accel = shadowAccelStructure {
                    useTracedScene(encoder, accel)
                    encoder.setFragmentAccelerationStructure(accel, bufferIndex: 5)
                }
                // The reflection-trace inputs (buffers 6/7), read only under `lighting.rtReflections`
                // (which implies meshes exist, so `meshBuffer` is real there); the offsets dummy
                // stands in for both on a mesh-less RT frame so the bindings are never missing.
                if rayTracedShadows {
                    if let verts = meshBuffer ?? geoOffsetsBuffer {
                        encoder.setFragmentBuffer(verts, offset: 0, index: 6)
                    }
                    if let geoOffsetsBuffer {
                        encoder.setFragmentBuffer(geoOffsetsBuffer, offset: 0, index: 7)
                    }
                }
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3, instanceCount: count)
            case .image:
                let end = next?.imageStart ?? imageVertices.count
                let count = end - batch.imageStart
                // A run that lands its picture on fewer pixels than it has
                // texels reads the picture's smaller levels, which a picture
                // whose pixels were written gets made here, in front of this
                // frame on its own queue (`Image.texture(for:minified:ordering:)`).
                // The margin is for a draw at the picture's own size, whose
                // rate is one but for the arithmetic.
                guard count > 0, let imageBuffer, let source = batch.image,
                      let texture = source.texture(for: device,
                                                   minified: batch.imageTexelRate > pixelsPerUnit * 1.0005,
                                                   ordering: commandQueue) else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(imageBuffer, offset: batch.imageStart * imageStride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                // A run that reads one part binds it for the call; the other
                // fragments take no part from here (`PipelineKey.image`).
                if case .one(var part) = batch.imageHold {
                    encoder.setFragmentBytes(&part, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                }
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            case .glyphAtlas:
                let end = next?.glyphStart ?? glyphVertices.count
                let count = end - batch.glyphStart
                guard count > 0, let glyphBuffer, let page = batch.atlas,
                      let texture = page.texture(for: device) else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(glyphBuffer, offset: batch.glyphStart * imageStride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            case .particles:
                // GPU-resident particle buffer (written by a compute dispatch this
                // frame), drawn as one disc per particle: a point primitive each
                // when the batch's largest size is named and fits, else a strip of
                // four vertices instanced once per particle. Uniforms are already
                // bound at index 1; the particle struct is read at index 0.
                guard batch.particleCount > 0,
                      let buffer = batch.particleBuffer?.realizedBuffer(for: device) else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                profile.countDraw(batch.kind, batch.particleCount)
                if particlePoints {
                    encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: batch.particleCount)
                } else {
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                           instanceCount: batch.particleCount)
                }
            case .points3D:
                // 3D point-cloud splats: one instanced camera-facing quad per point,
                // projected by the camera constants bound at index 2 above. Each draw
                // is a run in the per-frame `points` array (count from the next
                // batch's start), like the SDF/triangle paths.
                guard drawer.camera3D != nil else { continue }
                if let gpuBuffer = batch.particleBuffer {
                    // A GPU-resident cloud (an attractor flow, say): the splats were
                    // written by a compute dispatch this frame and are read straight
                    // from that buffer, never uploaded through the frame's point list.
                    guard batch.particleCount > 0,
                          let buffer = gpuBuffer.realizedBuffer(for: device) else { continue }
                    encoder.setRenderPipelineState(state)
                    encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                    bindPlaces(from: drawer.originOnGPU, to: encoder)
                    profile.countDraw(batch.kind, batch.particleCount)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                                           instanceCount: batch.particleCount)
                    continue
                }
                let end = next?.pointStart ?? points.count
                let count = end - batch.pointStart
                guard count > 0, let pointBuffer else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(pointBuffer, offset: batch.pointStart * pointStride, index: 0)
                bindPlaces(from: .zero, to: encoder)
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            case .lines3D:
                // A mesh's feature edges: the edge set at vertex buffer 0, the copies
                // the solid draw placed at 4 (its run of the frame's placements, or a
                // kernel's buffer), the stroke at 5, six vertices an edge for every
                // copy. The core first, under the depth state set above, then the
                // fringe with the same geometry under a state that writes no depth.
                if let edgeSet = batch.edgeSet {
                    guard drawer.camera3D != nil, let edges = edgeSet.metalBuffer(for: device) else { continue }
                    let copies: Int
                    if let gpuBuffer = batch.particleBuffer {
                        guard batch.particleCount > 0,
                              let ib = gpuBuffer.realizedBuffer(for: device) else { continue }
                        encoder.setVertexBuffer(ib, offset: 0, index: 4)
                        bindPlaces(from: drawer.originOnGPU, to: encoder)
                        copies = batch.particleCount
                    } else {
                        guard batch.meshInstanceCount > 0, let meshInstanceBuffer else { continue }
                        encoder.setVertexBuffer(meshInstanceBuffer,
                                                offset: batch.meshInstanceStart * meshInstanceStride,
                                                index: 4)
                        bindPlaces(from: .zero, to: encoder)
                        copies = batch.meshInstanceCount
                    }
                    encoder.setVertexBuffer(edges, offset: 0, index: 0)
                    var style = batch.edgeStyle
                    let vertexCount = edgeSet.edges.count * 6
                    // A weight of a point or less on the canvas has no solid core
                    // (the ramp never reaches full coverage), so its core pass would
                    // only rasterize quads to discard them; a weight in the world
                    // can have a core near and none far, and draws both.
                    let hasCore = style.worldUnits > 0.5 || style.halfWidth > 0.5
                    if depthFormat == nil || hasCore {
                        style.core = depthFormat == nil ? 0 : 1
                        encoder.setVertexBytes(&style, length: MemoryLayout<OllinEdgeStyle>.stride, index: 5)
                        encoder.setRenderPipelineState(state)
                        profile.countDraw(batch.kind, vertexCount * copies)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount,
                                               instanceCount: copies)
                    }
                    if depthFormat != nil,
                       let fringe = try? pipeline(PipelineKey.meshEdgesFringe(pipelineKey)) {
                        style.core = 0
                        encoder.setVertexBytes(&style, length: MemoryLayout<OllinEdgeStyle>.stride, index: 5)
                        if hasStencil, batch.clipLevel > 0 {
                            encoder.setDepthStencilState(
                                clipDepthStencilState(ClipStateKey(depth: .testNoWrite, stencil: .equal)))
                        } else {
                            encoder.setDepthStencilState(depthTestNoWriteState)
                        }
                        encoder.setRenderPipelineState(fringe)
                        profile.countDraw(batch.kind, vertexCount * copies)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount,
                                               instanceCount: copies)
                    }
                    continue
                }
                // Lines through the camera: the core first, under the depth state set
                // above (test and write), then the fringe, which tests depth but writes
                // none, so its soft edge never stops something drawn later behind it.
                // Both read the camera constants bound at index 2.
                guard drawer.camera3D != nil, let lineBuffer else { continue }
                encoder.setRenderPipelineState(state)
                if batch.lineCoreCount > 0 {
                    encoder.setVertexBuffer(lineBuffer, offset: batch.lineCoreStart * lineStride, index: 0)
                    profile.countDraw(batch.kind, batch.lineCoreCount)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: batch.lineCoreCount)
                }
                if batch.lineFringeCount > 0 {
                    if depthFormat != nil {
                        if hasStencil, batch.clipLevel > 0 {
                            encoder.setDepthStencilState(
                                clipDepthStencilState(ClipStateKey(depth: .testNoWrite, stencil: .equal)))
                        } else {
                            encoder.setDepthStencilState(depthTestNoWriteState)
                        }
                    }
                    let start = drawer.lineCoreVertices.count + batch.lineFringeStart
                    encoder.setVertexBuffer(lineBuffer, offset: start * lineStride, index: 0)
                    profile.countDraw(batch.kind, batch.lineFringeCount)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: batch.lineFringeCount)
                }
            case .mesh3D:
                // Path-traced export: the traced layer stands in for every solid mesh
                // batch (composited once, at the first, so draw order against the 2D
                // content holds); wireframe, the grid, and matcap batches (the unlit
                // stylized finish, e.g. an area light's glowing prop) are not in the
                // traced scene and keep rastering, depth-tested against the traced depth.
                if let pathTraced, !batch.meshWireframe, !batch.meshOutsideLighting, batch.matcap == nil {
                    compositePathTraced(pathTraced)
                    continue
                }
                // Solid 3D mesh: a flat triangle list (indices already expanded), drawn
                // through the camera constants bound at index 2. Depth-tested + writing
                // (state set above), so meshes occlude each other and the point clouds
                // / depth scene in the same pass.
                let end = next?.meshStart ?? meshVertices.count
                let count = end - batch.meshStart
                guard count > 0, let meshBuffer, drawer.camera3D != nil else { continue }
                // A textured or matcap mesh needs its texture at fragment index 0; if it
                // can't be built, skip rather than draw against the wrong pipeline.
                if meshTextured {
                    // Base color at 0 (a 1×1 white stand-in for a map-only mesh,
                    // the multiply identity); the normal map, sampled as raw
                    // data (no sRGB decode), at 17 on the normal-mapped twin. Like
                    // the base texture, a map that can't build skips the batch
                    // rather than drawing against the wrong pipeline. Every map
                    // is asked for with its smaller levels: a surface is read
                    // small wherever it stands away from the camera, and the
                    // draw cannot say where that is before it is shaded.
                    let base = batch.material?.texture?.texture(for: device, minified: true, ordering: commandQueue)
                        ?? whiteStandIn()
                    guard let texture = base else { continue }
                    encoder.setFragmentTexture(texture, index: 0)
                    // A picture on a surface, where a pixel's footprint can be a long
                    // thin shape worth resolving: a mesh's maps and a picture painted
                    // on one read through `surfaceSampler`, everything else in the
                    // frame through the plain one.
                    encoder.setFragmentSamplerState(surfaceSampler, index: 0)
                    if meshNormalMapped {
                        guard let nm = batch.material?.normalTexture?.linearTexture(for: device, minified: true,
                                                                                     ordering: commandQueue)
                        else { continue }
                        encoder.setFragmentTexture(nm, index: 17)
                    }
                    if meshSurfaceMapped {
                        // The second twin declares all four map slots; each binds
                        // its real texture when that gate is up (skipping the
                        // batch if it can't build, like the base texture) and the
                        // white stand-in otherwise: the gates keep an unbound
                        // slot unsampled, the stand-in keeps validation happy.
                        // Metallic-roughness and occlusion are data (the raw
                        // texture view); emissive is color (sRGB).
                        var normal: MTLTexture? = whiteStandIn()
                        if batch.finish.normalScale > 0 {
                            normal = batch.material?.normalTexture?.linearTexture(for: device, minified: true,
                                                                                 ordering: commandQueue)
                        }
                        var mr: MTLTexture? = whiteStandIn()
                        if batch.finish.mrGate > 0 {
                            mr = batch.material?.metallicRoughnessTexture?.linearTexture(for: device, minified: true,
                                                                                        ordering: commandQueue)
                        }
                        var occ: MTLTexture? = whiteStandIn()
                        if batch.finish.occlusionStrength > 0 {
                            occ = batch.material?.occlusionTexture?.linearTexture(for: device, minified: true,
                                                                                 ordering: commandQueue)
                        }
                        var emit: MTLTexture? = whiteStandIn()
                        if batch.finish.emissive.w > 0 {
                            emit = batch.material?.emissiveTexture?.texture(for: device, minified: true,
                                                                            ordering: commandQueue)
                        }
                        var height: MTLTexture? = whiteStandIn()
                        if batch.finish.parallax > 0 {
                            // The march reads its first level by name, so a
                            // height map is never asked for more.
                            height = batch.material?.heightTexture?.linearTexture(for: device, ordering: commandQueue)
                        }
                        // The detail pair (both data: the color map's 128-gray
                        // neutral must reach the shader as stored values, and a
                        // normal map never decodes as color).
                        var detailColor: MTLTexture? = whiteStandIn()
                        if batch.finish.detailScale > 0, batch.finish.detailGates.x > 0 {
                            detailColor = batch.material?.detailTexture?.linearTexture(for: device, minified: true,
                                                                                      ordering: commandQueue)
                        }
                        var detailNormal: MTLTexture? = whiteStandIn()
                        if batch.finish.detailScale > 0, batch.finish.detailGates.y > 0 {
                            detailNormal = batch.material?.detailNormalTexture?.linearTexture(for: device, minified: true,
                                                                                             ordering: commandQueue)
                        }
                        guard let normal, let mr, let occ, let emit, let height,
                              let detailColor, let detailNormal else { continue }
                        encoder.setFragmentTexture(normal, index: 17)
                        encoder.setFragmentTexture(mr, index: 18)
                        encoder.setFragmentTexture(occ, index: 19)
                        encoder.setFragmentTexture(emit, index: 20)
                        encoder.setFragmentTexture(height, index: 21)
                        encoder.setFragmentTexture(detailColor, index: 22)
                        encoder.setFragmentTexture(detailNormal, index: 23)
                        // The frame's decals: their packed uniform at buffer 2
                        // and the shared image array at texture 24 (`count == 0`
                        // gates the loop, the array stand-in then never sampled).
                        // The array bake is content-hash cached, so repeated
                        // batches reuse it.
                        var decalsU = drawer.decalsUniform()
                        encoder.setFragmentBytes(&decalsU, length: MemoryLayout<OllinDecals>.stride,
                                                 index: 2)
                        var decalArray: MTLTexture? = shapingStandIn()
                        if !drawer.usedDecals.isEmpty, ensureDecalArray(drawer.usedDecals) {
                            decalArray = decalArrayTexture
                        }
                        guard let decalArray else { continue }
                        encoder.setFragmentTexture(decalArray, index: 24)
                    }
                } else if meshMatcap {
                    guard let texture = batch.matcap?.texture(for: device, minified: true,
                                                               ordering: commandQueue) else { continue }
                    encoder.setFragmentTexture(texture, index: 0)
                    encoder.setFragmentSamplerState(imageSampler, index: 0)
                } else if meshPicture {
                    // The picture lies on a surface here, so it is read through the
                    // surface's sampler: a sheet running away from the camera covers a
                    // long thin strip of its picture in one pixel. Where the pixel
                    // covers a square of it, as on a mesh painted with the picture and
                    // left where it was, the two samplers read the same.
                    guard let texture = batch.picture?.texture(for: device, minified: true,
                                                                ordering: commandQueue) else { continue }
                    encoder.setFragmentTexture(texture, index: 0)
                    encoder.setFragmentSamplerState(surfaceSampler, index: 0)
                }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(meshBuffer, offset: batch.meshStart * meshStride, index: 0)
                // Lighting, the shadow map, and the material finish feed only the lit
                // solid/textured fragments — the wireframe and matcap pipelines declare
                // none of them (matcap bakes its lighting into the texture), and the grid
                // overlay is unlit (it binds only its own params).
                if meshGrid {
                    var grid = batch.gridParams
                    encoder.setFragmentBytes(&grid, length: MemoryLayout<OllinGridParams>.stride, index: 0)
                } else if !meshWireframe && !meshMatcap && !meshPicture && !meshOccluder {
                    bindLitMeshFragment(batch.finish, set: batch.lightSet)
                }
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
                // The ink line (`Material.outlineWidth`): the same run once more as an
                // inverted hull, every vertex pushed out along its normal by the width
                // in screen pixels and the faces toward the eye culled, so only the rim
                // past the silhouette lands, depth-tested like the surface it rings (a
                // nearer shape hides a farther one's line). The generator meshes wind
                // counter-clockwise seen from outside, which is what makes `.front`
                // the faces toward the eye. Nothing else in the frame culls, so the
                // cull mode goes back to none before the next batch.
                if batch.finish.outline.w > 0, !meshWireframe, !meshGrid, !meshMatcap,
                   !meshPicture, !meshOccluder, peel == nil {
                    var outlineKey = PipelineKey.meshOutline(batch.blendMode, depth: depthFormat)
                    if hasStencil { outlineKey.stencilFormat = .stencil8 }
                    if let passColorFormat { outlineKey.colorFormat = passColorFormat }
                    if let outlineState = try? pipeline(outlineKey) {
                        encoder.setRenderPipelineState(outlineState)
                        var finish = batch.finish
                        encoder.setVertexBytes(&finish, length: MemoryLayout<OllinMaterial>.stride,
                                               index: 1)
                        encoder.setFrontFacing(.counterClockwise)
                        encoder.setCullMode(.front)
                        profile.drawCalls += 1
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
                        encoder.setCullMode(.none)
                        encoder.setFrontFacing(.clockwise)
                    }
                }
            case .meshInstanced:
                // One mesh, many placements: the local-space base run at vertex
                // buffer 0 and the per-copy matrices at 4, placed per vertex on
                // the GPU, so the whole field is one draw. Copies shade through
                // the solid lit fragment, so the full lit binding set applies.
                //
                // Path-traced export: the traced layer stands in for the copies the
                // trace took. One it left out (a matcap prop, a run whose kernel
                // would not build) is not in the set and rasters here instead,
                // depth-tested against the traced depth.
                if let pathTraced, pathTracedCopyBatches.contains(i) {
                    compositePathTraced(pathTraced)
                    continue
                }
                guard batch.instancedVertexCount > 0, drawer.camera3D != nil,
                      let instancedMeshBuffer else { continue }
                let copies: Int
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(instancedMeshBuffer,
                                        offset: batch.instancedVertexStart * meshStride, index: 0)
                if let gpuBuffer = batch.particleBuffer {
                    // GPU-resident placements (a compute kernel writes them; the
                    // particle/point-cloud rule): read straight from that buffer,
                    // never uploaded through the frame's instance list.
                    guard batch.particleCount > 0,
                          let ib = gpuBuffer.realizedBuffer(for: device) else { continue }
                    encoder.setVertexBuffer(ib, offset: 0, index: 4)
                    bindPlaces(from: drawer.originOnGPU, to: encoder)
                    copies = batch.particleCount
                } else {
                    guard batch.meshInstanceCount > 0, let meshInstanceBuffer else { continue }
                    encoder.setVertexBuffer(meshInstanceBuffer,
                                            offset: batch.meshInstanceStart * meshInstanceStride,
                                            index: 4)
                    bindPlaces(from: .zero, to: encoder)
                    copies = batch.meshInstanceCount
                }
                bindLitMeshFragment(batch.finish, set: batch.lightSet)
                profile.countDraw(batch.kind, batch.instancedVertexCount * copies)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                       vertexCount: batch.instancedVertexCount,
                                       instanceCount: copies)
            case .meshField:
                // A retained field: the GPU already culled every copy and wrote
                // one `MTLDrawPrimitivesIndirectArguments` per entry
                // (`encodeMeshFieldCulling`, earlier in this command buffer), so
                // this arm binds the shared state once and issues one indirect
                // draw per entry, the CPU never seeing a copy. The depth
                // requirement is load-bearing: only depth-carrying drives encode
                // the cull, so it also keeps stale arguments from ever drawing
                // (the accumulating drives pass no depth format).
                //
                // Path-traced export: as for the instanced draw above, a field the
                // trace took is already in the traced layer. One over its traced
                // copy budget is not, and keeps rastering, which is what its budget
                // promises: the copies still draw, the mirrors just miss them.
                if let pathTraced, pathTracedCopyBatches.contains(i) {
                    compositePathTraced(pathTraced)
                    continue
                }
                // The visible set is this draw's own (`fieldView`): the cull
                // ran once for every draw of the field, each through its pass's view.
                guard depthFormat != nil, drawer.camera3D != nil,
                      let fieldHandle = batch.field,
                      let resources = fieldHandle.gpuResources(for: device),
                      let visible = fieldHandle.cullProducts(view: batch.fieldView, for: device)
                else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(resources.vertices, offset: 0, index: 0)
                encoder.setVertexBuffer(resources.instances, offset: 0, index: 4)
                encoder.setVertexBuffer(visible.compacted, offset: 0, index: 5)
                var fieldModel = batch.fieldTransform
                encoder.setVertexBytes(&fieldModel, length: MemoryLayout<simd_float4x4>.stride,
                                       index: 6)
                bindLitMeshFragment(batch.finish, set: batch.lightSet)
                // Counts what was recorded (copies placed); the visible count
                // lives on the GPU and never round-trips.
                profile.countDraw(batch.kind, fieldHandle.copyCount)
                let argStride = MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride
                for entry in 0 ..< resources.entryCount {
                    if entry > 0 {
                        profile.drawCalls += 1
                        if let peel, fieldHandle.isClosed(entry: entry) != fieldHandle.isClosed(entry: entry - 1) {
                            var rule = peel.params
                            rule.rule.y = fieldHandle.isClosed(entry: entry) ? 1 : 0
                            encoder.setFragmentBytes(&rule, length: MemoryLayout<OllinPeel>.stride, index: 10)
                        }
                    }
                    encoder.drawPrimitives(type: .triangle,
                                           indirectBuffer: visible.drawArguments,
                                           indirectBufferOffset: entry * argStride)
                }
            case .strands:
                // A StrandField: two GPU stages grow the blades inside this draw
                // (tile cull + per-tile detail in the object stage, ribbon
                // synthesis in the mesh stage). Nothing is bound but parameters:
                // no vertex, index, or instance buffer exists. Blades emit the
                // solid path's MeshOut, so the full lit binding set applies.
                guard depthFormat != nil, drawer.camera3D != nil,
                      let strandField = batch.strandField else { continue }
                // The pipeline above built even where the stages cannot be fed
                // (a paravirtualized GPU says yes to all of it and then has no
                // object-stage binding to call), and that call throws rather
                // than fails, taking the process with it. So the field is left
                // undrawn on a device that cannot be driven this way.
                guard hasMeshShaders else {
                    drawer.noteOnce("drawStrands grows its blades in a mesh pipeline, which this GPU cannot be driven through (a virtual machine's display usually cannot); the field was left undrawn.")
                    continue
                }
                let tiling = strandField.tiling
                encoder.setRenderPipelineState(state)
                var strandParams = makeStrandParams(strandField, batch: batch,
                                                    drawer: drawer, viewport: viewport)
                let strandLength = MemoryLayout<OllinStrandParams>.stride
                encoder.setObjectBytes(&strandParams, length: strandLength, index: 4)
                encoder.setMeshBytes(&strandParams, length: strandLength, index: 4)
                if var u3 = uniforms3D {
                    encoder.setMeshBytes(&u3, length: MemoryLayout<Uniforms3D>.stride, index: 2)
                }
                bindLitMeshFragment(batch.finish, set: batch.lightSet)
                profile.countDraw(batch.kind, strandField.bladeCount)
                encoder.drawMeshThreadgroups(
                    MTLSize(width: tiling.tilesX, height: tiling.tilesZ, depth: 1),
                    threadsPerObjectThreadgroup: MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerMeshThreadgroup: MTLSize(width: Int(OLLIN_STRAND_BUNDLE),
                                                       height: 1, depth: 1))
            case .ocean:
                // A wave field drawn as water. Like the strands, no vertex, index,
                // or instance buffer exists: each vertex works out which corner of
                // which cell it is from its own index and reads the field for where
                // the water has moved it, so the whole surface is one draw of a
                // grid that was never built. The field is bound to both stages (the
                // vertex moves the corner, the fragment reads the slope around it
                // per pixel), and the scene's own environment, where one is set, is
                // what the surface reflects.
                guard depthFormat != nil, drawer.camera3D != nil,
                      let draw = batch.oceanDraw,
                      let fieldTexture = draw.field.layer.texture,
                      let u3 = uniforms3D else { continue }
                let oceanLighting = resolved(forSet: batch.lightSet)
                let environment = oceanLighting.iblEnabled != 0 ? currentIBLSkyboxTexture : nil
                encoder.setRenderPipelineState(state)
                var oceanParams = makeOceanParams(draw, batch: batch, drawer: drawer,
                                                  view: u3.view, lighting: oceanLighting,
                                                  environment: environment != nil)
                let oceanLength = MemoryLayout<OllinOceanParams>.stride
                encoder.setVertexBytes(&oceanParams, length: oceanLength, index: 8)
                encoder.setFragmentBytes(&oceanParams, length: oceanLength, index: 0)
                encoder.setVertexTexture(fieldTexture, index: 0)
                encoder.setFragmentTexture(fieldTexture, index: 0)
                // The second slot must hold something even with no environment set
                // (the fragment's read is behind a flag, but the binding is not):
                // the field itself stands in, the way the chromatic pass stands in
                // for its own unused drive.
                encoder.setFragmentTexture(environment ?? fieldTexture, index: 1)
                let oceanVertices = draw.segments * draw.segments * 6
                profile.countDraw(batch.kind, oceanVertices)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: oceanVertices)
            case .depthScene:
                // A backdrop quad (in `imageVertices`, like an image) whose fragment
                // also writes per-pixel depth from the depth map: color at texture 0,
                // depth at texture 1. The depth-test state (set above) writes the
                // fragment's SV_Depth so 2D drawn after composites against it.
                let end = next?.imageStart ?? imageVertices.count
                let count = end - batch.imageStart
                // Depth comes from either a metric float map (meters) or the
                // normalized gray map; the fragment branches on the quad's tint.a.
                // Both pictures are read over the backdrop's quad with the
                // level its size asks for, so each is asked for its smaller
                // levels when the quad lands it small, as an image run is.
                func readsSmall(_ picture: Image) -> Bool {
                    guard count >= 6 else { return false }
                    let quad = imageVertices[batch.imageStart ..< batch.imageStart + 6]
                    return Drawer.texelRate(of: quad, width: picture.width, height: picture.height) > pixelsPerUnit * 1.0005
                }
                let depthTex = batch.metricDepth?.texture(for: device)
                    ?? batch.depthImage.flatMap { map in
                        map.hasCPUPixels
                            ? map.linearTexture(for: device, minified: readsSmall(map), asLevel: true, ordering: commandQueue)
                            : map.texture(for: device, minified: readsSmall(map), ordering: commandQueue)
                    }
                guard count > 0, let imageBuffer, let color = batch.image,
                      let colorTex = color.texture(for: device, minified: readsSmall(color), ordering: commandQueue),
                      let depthTex
                else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(imageBuffer, offset: batch.imageStart * imageStride, index: 0)
                encoder.setFragmentTexture(colorTex, index: 0)
                encoder.setFragmentTexture(depthTex, index: 1)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            case .clipPush:
                // The clip region's fill triangles, drawn stencil-only (color masked
                // off; the increment state + reference were set above). Uses the
                // triangle buffer like a `.triangles` run.
                let end = next?.vertexStart ?? vertices.count
                let count = end - batch.vertexStart
                guard count > 0, let triangleBuffer else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(triangleBuffer, offset: batch.vertexStart * vertexStride, index: 0)
                profile.countDraw(batch.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            case .clipPop:
                // One fullscreen triangle decrementing the popped level (state +
                // reference set above); the vertex stage synthesizes its corners,
                // so no buffer is bound.
                encoder.setRenderPipelineState(state)
                profile.countDraw(batch.kind, 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            case .retained:
                continue   // handed off before the pipeline lookup above
            }
        }
    }

    /// Replay a recorded `Batch` from its own persistent buffers: the retained
    /// sibling of the per-batch arms in `encode` above, restricted to the kinds a
    /// recording can hold (2D geometry, images, atlas text, SDF groups, point
    /// clouds). The reference batch supplies the draw-time context: its CTM is passed in
    /// the flag-gated `batchTransform` uniform (identity leaves the flag 0, so an
    /// untransformed replay renders byte-identically to the recording), and its
    /// clip level / 2D depth apply to every inner run. Inner runs keep their own
    /// recorded blend modes. On exit the loop's uniforms binding is restored, so
    /// the batches after the replay are undisturbed.
    private func encodeRetained(_ handle: Batch, reference: GeometryBatch,
                                drawer: Drawer, loopUniforms: Uniforms,
                                into encoder: MTLRenderCommandEncoder,
                                depthFormat: MTLPixelFormat?, hasStencil: Bool,
                                colorFormat: MTLPixelFormat? = nil,
                                // The pass's pixel size, a shader paint's `info.resolution`.
                                resolution: SIMD2<Float> = .zero,
                                // The wet ground and its pre-pass's flag (see `encode`),
                                // and a texture to bind where there is no ground.
                                strokeGround: MTLTexture? = nil,
                                skippingWetStrokes: Bool = false,
                                standIn: MTLTexture? = nil) {
        let resources = handle.gpuResources(for: device)
        var u = loopUniforms
        if depthFormat != nil { u.clipDepth = reference.depth ?? 0 }
        if let t = reference.retainedTransform {
            u.batchTransformed = 1
            u.batchTransform = t
        }
        encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)

        let vertexStride = MemoryLayout<OllinVertex>.stride
        let instanceStride = MemoryLayout<SDFInstance>.stride
        let groupStride = MemoryLayout<SDFGroupInstance>.stride
        let imageStride = MemoryLayout<OllinImageVertex>.stride
        let pointStride = MemoryLayout<OllinPoint>.stride
        let inner = handle.innerBatches
        for j in inner.indices {
            let run = inner[j]
            let next = j + 1 < inner.count ? inner[j + 1] : nil
            if skippingWetStrokes, run.readsGround { continue }
            var key = PipelineKey.forBatch(run.kind, run.blendMode, depth: depthFormat,
                                           shapeNeeds: run.shapeNeeds, imageHold: run.imageHold,
                                           squares: run.imageSamplesNearest,
                                           placesDepth: depthFormat != nil && reference.depth != nil)
            if hasStencil { key.stencilFormat = .stencil8 }
            if let colorFormat { key.colorFormat = colorFormat }
            // A recorded run painted by a shader replays through that shader's
            // pipeline, as it drew (see the main loop).
            let state: MTLRenderPipelineState
            if let paintShader = run.paintShader,
               run.kind == .sdf || run.kind == .triangles || run.kind == .fringe {
                guard let paint = paintPipeline(for: paintShader, kind: run.kind, key: key) else { continue }
                state = paint
            } else if run.medium != nil, run.kind == .fringe {
                guard let medium = try? pipeline(MetalRenderer.mediumKey(key)) else { continue }
                state = medium
            } else if run.fillMedium != nil, run.kind == .triangles {
                guard let medium = try? pipeline(MetalRenderer.fillMediumKey(key)) else { continue }
                state = medium
            } else {
                guard let plain = try? pipeline(key) else { continue }
                state = plain
            }
            // Depth/stencil per the main loop's rules, at the reference batch's
            // clip level and depth: point-cloud runs z-test + write, 2D runs do
            // only when the replay was depth-placed. Untouched when the pass
            // carries neither attachment (the byte-identical rule).
            if depthFormat != nil || hasStencil {
                let wantsDepth = depthFormat != nil
                    && (run.kind == .points3D || reference.depth != nil)
                if hasStencil, reference.clipLevel > 0 {
                    encoder.setDepthStencilState(clipDepthStencilState(
                        ClipStateKey(depth: wantsDepth ? .test : .always, stencil: .equal)))
                    encoder.setStencilReferenceValue(UInt32(reference.clipLevel))
                } else if depthFormat != nil {
                    encoder.setDepthStencilState(wantsDepth ? depthTestState : noDepthState)
                } else {
                    encoder.setDepthStencilState(noDepthState)
                }
            }
            switch run.kind {
            case .triangles, .fringe:
                let end = next?.vertexStart ?? handle.vertices.count
                let count = end - run.vertexStart
                guard count > 0, let buffer = resources.triangle else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(buffer, offset: run.vertexStart * vertexStride, index: 0)
                if let paintShader = run.paintShader {
                    bindPaint(paintShader, resolution: resolution, viewport: loopUniforms.viewport, into: encoder)
                }
                let drawn = run.isRibbon ? count / 2 : count
                profile.countDraw(run.kind, drawn)
                if let medium = run.medium, run.kind == .fringe {
                    encodeMediumRun(medium, vertexCount: drawn, key: key,
                                    ground: strokeGround, standIn: standIn ?? resources.strip,
                                    pixelScale: u.pixelScale,
                                    hasStencil: hasStencil, clipLevel: reference.clipLevel,
                                    depthTested: depthFormat != nil && reference.depth != nil, into: encoder)
                } else if let medium = run.fillMedium, run.kind == .triangles {
                    encodeFillMediumRun(medium, vertexCount: drawn, ground: strokeGround,
                                        standIn: standIn ?? resources.strip, pixelScale: u.pixelScale,
                                        into: encoder)
                } else {
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: drawn)
                }
            case .sdf:
                let end = next?.instanceStart ?? handle.sdfInstances.count
                let count = end - run.instanceStart
                guard count > 0, let buffer = resources.sdf, let strip = resources.strip else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(buffer, offset: run.instanceStart * instanceStride, index: 0)
                // The batch's own strip: recorded instances carry handle-relative
                // gradient rows. Later frame batches rebind theirs, like after an
                // image batch.
                encoder.setFragmentTexture(strip, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                if let paintShader = run.paintShader {
                    bindPaint(paintShader, resolution: resolution, viewport: loopUniforms.viewport, into: encoder)
                }
                profile.countDraw(run.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            case .sdfGroup:
                let end = next?.sdfGroupStart ?? handle.sdfGroups.count
                let count = end - run.sdfGroupStart
                guard count > 0, let groupBuffer = resources.sdfGroup,
                      let nodeBuffer = resources.sdfNode, let strip = resources.strip else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(groupBuffer, offset: run.sdfGroupStart * groupStride, index: 0)
                encoder.setFragmentBuffer(nodeBuffer, offset: 0, index: 0)
                encoder.setFragmentTexture(strip, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                profile.countDraw(run.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            case .image:
                let end = next?.imageStart ?? handle.imageVertices.count
                let count = end - run.imageStart
                // A kept batch is replayed under a transform of its own, at
                // any size, so its pictures always have their smaller levels.
                guard count > 0, let buffer = resources.image, let source = run.image,
                      let texture = source.texture(for: device, minified: true,
                                                   ordering: commandQueue) else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(buffer, offset: run.imageStart * imageStride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                if case .one(var part) = run.imageHold {
                    encoder.setFragmentBytes(&part, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                }
                profile.countDraw(run.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            case .glyphAtlas:
                let end = next?.glyphStart ?? handle.glyphVertices.count
                let count = end - run.glyphStart
                guard count > 0, let buffer = resources.glyph, let page = run.atlas,
                      let texture = page.texture(for: device) else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(buffer, offset: run.glyphStart * imageStride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentSamplerState(imageSampler, index: 0)
                profile.countDraw(run.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            case .points3D:
                // Recorded world-space splats replay through whatever camera is
                // active this frame (Uniforms3D is already bound at index 2 when
                // one is); without a camera there's nothing to project, like a
                // live drawPointCloud. The replay CTM is 2D-only, so it doesn't
                // apply here.
                let end = next?.pointStart ?? handle.points.count
                let count = end - run.pointStart
                guard count > 0, let buffer = resources.point, drawer.camera3D != nil else { continue }
                encoder.setRenderPipelineState(state)
                encoder.setVertexBuffer(buffer, offset: run.pointStart * pointStride, index: 0)
                bindPlaces(from: SIMD4<Float>((drawer.worldOrigin - handle.anchor).simd3, 0), to: encoder)
                profile.countDraw(run.kind, count)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            default:
                continue   // unsupported kinds are gated out at record time
            }
        }

        // Restore the loop's uniforms binding for the batches after the replay.
        var restore = loopUniforms
        encoder.setVertexBytes(&restore, length: MemoryLayout<Uniforms>.stride, index: 1)
    }

    /// Say where the places a vertex stage is about to read are measured from: zero
    /// for what the drawer baked, the frame's origin for what is in the sketch's own
    /// world (a kernel's buffer, a recorded batch). Every draw of a point cloud or of
    /// instanced copies binds it.
    func bindPlaces(from origin: SIMD4<Float>, to encoder: MTLRenderCommandEncoder) {
        var origin = origin
        encoder.setVertexBytes(&origin, length: MemoryLayout<SIMD4<Float>>.stride, index: 6)
    }

    /// Which of a frame's dispatches an `encodeCompute` call encodes.
    enum ComputePart {
        /// Every dispatch, for a drive with no layer passes.
        case all
        /// The dispatches recorded before the first one that reads a layer.
        case beforeLayers
        /// The dispatches at these indices that have not run yet, in the
        /// order recorded: the steps a layer about to be filled draws the
        /// points of, run among the layer passes once the layers they read
        /// are filled.
        case these([Int])
        /// Every dispatch from the first that reads a layer on that has not
        /// run among the layer passes.
        case afterLayers
    }

    /// Encode the frame's recorded compute dispatches into one compute encoder,
    /// ahead of the geometry render pass in the *same* command buffer — so a
    /// simulation step and the draw that reads its output stay ordered within the
    /// frame (Metal's intra-command-buffer hazard tracking inserts the dependency).
    /// The standard `OllinComputeUniforms` are bound at index 10 (with this
    /// dispatch's thread count as `particleCount`) and the custom params, if any, at
    /// index 11; the kernel's own buffers bind at 0…9. Threadgroup size comes from
    /// the pipeline, dispatched non-uniformly so the count needn't be a multiple.
    /// A dispatch with textures also gets a linear clamped sampler at index 0.
    ///
    /// `part` picks the dispatches around the layer passes: a drive that draws
    /// layers encodes `.beforeLayers` ahead of them and `.afterLayers` right after
    /// them, so a kernel reading a layer reads this frame's picture
    /// (`Drawer.firstLayerReadingDispatch`); a drive with no layer passes encodes
    /// `.all` at once. Between the two, the layer passes run the steps a layer
    /// draws the points of with `.these` (`LayerSchedule.computeAhead`), and
    /// `computeRanAmongLayers` holds the ones that did, so no dispatch runs
    /// twice and `.afterLayers` runs the rest in the order they were recorded.
    func encodeCompute(_ drawer: Drawer, into commandBuffer: MTLCommandBuffer,
                       part: ComputePart = .all) {
        let split = drawer.firstLayerReadingDispatch
        let end = drawer.dispatches.endIndex
        let indices: [Int]
        switch part {
        case .all:
            indices = Array(drawer.dispatches.indices)
            computeRanAmongLayers.removeAll(keepingCapacity: true)
        case .beforeLayers:
            indices = Array(0 ..< split)
            computeRanAmongLayers.removeAll(keepingCapacity: true)
        case .these(let wanted):
            indices = wanted.filter { $0 >= split && $0 < end && !computeRanAmongLayers.contains($0) }
            computeRanAmongLayers.formUnion(indices)
        case .afterLayers:
            indices = (split ..< end).filter { !computeRanAmongLayers.contains($0) }
            computeRanAmongLayers.removeAll(keepingCapacity: true)
        }
        guard !indices.isEmpty,
              let encoder = commandBuffer.namedComputeEncoder() else { return }
        for step in indices {
            let dispatch = drawer.dispatches[step]
            guard dispatch.threadCount > 0,
                  let state = try? computePipeline(for: dispatch.kernel) else { continue }
            encoder.setComputePipelineState(state)
            for (index, bindable) in dispatch.buffers.enumerated() {
                encoder.setBuffer(bindable?.realizedBuffer(for: device), offset: 0, index: index)
            }
            for (index, bindable) in dispatch.textures.enumerated() {
                encoder.setTexture(computeTexture(for: bindable), index: index)
            }
            if !dispatch.textures.isEmpty {
                encoder.setSamplerState(imageSampler, index: 0)
            }
            var uniforms = drawer.computeUniforms
            uniforms.particleCount = UInt32(dispatch.threadCount)
            encoder.setBytes(&uniforms, length: MemoryLayout<OllinComputeUniforms>.stride, index: 10)
            if !dispatch.params.isEmpty {
                dispatch.params.withUnsafeBytes {
                    encoder.setBytes($0.baseAddress!, length: $0.count, index: 11)
                }
            }
            // Threadgroup shaped to the grid: the execution width along x, the rest
            // of the budget along y. A 1-D buffer dispatch (height 1) collapses to
            // the old `width × 1`; a 2-D texture dispatch tiles in both axes. A 3-D
            // one takes a short run along y and the rest of the budget along z, a
            // block compact in all three axes, so a sample's neighbors are in the
            // group that reads them. `dispatchThreads` handles a grid that isn't a
            // multiple of the group.
            let tew = state.threadExecutionWidth
            let budget = state.maxTotalThreadsPerThreadgroup
            let groupWidth = max(1, min(dispatch.gridWidth, tew))
            let groupHeight: Int
            let groupDepth: Int
            if dispatch.gridDepth > 1 {
                groupHeight = max(1, min(dispatch.gridHeight, 4))
                groupDepth = max(1, min(dispatch.gridDepth, budget / (groupWidth * groupHeight)))
            } else {
                groupHeight = max(1, min(dispatch.gridHeight, budget / tew))
                groupDepth = 1
            }
            profile.computeDispatches += 1
            encoder.dispatchThreads(
                MTLSize(width: dispatch.gridWidth, height: dispatch.gridHeight, depth: dispatch.gridDepth),
                threadsPerThreadgroup: MTLSize(width: groupWidth, height: groupHeight, depth: groupDepth))
        }
        encoder.endEncoding()
    }

    /// Encode every drawn `MeshField`'s per-frame GPU passes, ahead of the render
    /// passes in the same command buffer (hazard tracking orders them before the
    /// draws): zero the visible counts (one blit), then cull every copy and
    /// GPU-write each entry's `MTLDrawPrimitivesIndirectArguments` (one compute
    /// encoder). Runs once per frame for every draw of a field, each into that
    /// draw's own products (`MeshField.cullProducts`), so a field drawn on the
    /// canvas and in a layer is culled through each view; the depth-carrying
    /// drives all call it, and the `.meshField` draw arm requires a depth pass,
    /// so a field can never draw stale arguments. A frame whose clock can repeat
    /// (`Drawer.runsOnFixedClock`) compacts the camera's set in copy order, so
    /// copies meeting at equal depth resolve the same way on every run; the
    /// shadow set keeps the one-pass append, since a depth map keeps the nearest
    /// depth whatever order the copies arrive in.
    func encodeMeshFieldCulling(_ drawer: Drawer, into commandBuffer: MTLCommandBuffer,
                                viewport: SIMD2<Float>) {
        let fieldBatches = drawer.batches.filter { $0.kind == .meshField }
        guard !fieldBatches.isEmpty,
              let cullState = try? computePipeline(for: MeshField.cullKernel),
              let encodeState = try? computePipeline(for: MeshField.encodeKernel) else { return }
        let ordered = drawer.runsOnFixedClock
        let countState = ordered ? try? computePipeline(for: MeshField.countKernel) : nil
        let scanState = ordered ? try? computePipeline(for: MeshField.scanKernel) : nil
        let placeState = ordered ? try? computePipeline(for: MeshField.placeKernel) : nil
        // The unjittered view-projection: sub-pixel TAA jitter is far inside the
        // bounding-sphere conservatism, so culling ignores it. The view is the one
        // the draw's own pass looks through: the canvas's camera at the canvas's
        // shape, or a layer's camera (its own, else the canvas's) at the layer's.
        func viewPlanes(for batch: GeometryBatch) -> [SIMD4<Float>]? {
            guard let camera = drawer.camera(for: batch.target) else { return nil }
            let size = batch.target.map { SIMD2<Float>(Float($0.width), Float($0.height)) } ?? viewport
            let aspect = size.y > 0 ? Double(size.x / size.y) : 1
            return MeshField.frustumPlanes(of: camera.drawnViewProjection(aspect: aspect))
        }

        var work: [(batch: GeometryBatch, resources: MeshField.GPUResources,
                    products: MeshField.CullProducts, field: MeshField, planes: [SIMD4<Float>])] = []
        for batch in fieldBatches {
            guard let field = batch.field, let planes = viewPlanes(for: batch),
                  let resources = field.gpuResources(for: device),
                  let products = field.cullProducts(view: batch.fieldView, for: device) else { continue }
            work.append((batch, resources, products, field, planes))
        }
        guard !work.isEmpty else { return }

        // The shadow pass has its own frustum: a directional/spot caster's 2D
        // map is a box in the world, and copies outside it cannot reach the map.
        // Cull the shadow set against those planes; a cube (point) caster is
        // omnidirectional, so its set compacts uncculled (identity).
        let lighting = drawer.makeLighting()
        let castsShadows = lighting.enabled != 0 && lighting.shadowLight >= 0
        let lightPlanes: [SIMD4<Float>]? = castsShadows && lighting.shadowKind == 0
            ? MeshField.frustumPlanes(of: lighting.lightViewProjection) : nil

        guard let reset = commandBuffer.namedBlitEncoder() else { return }
        for item in work {
            reset.fill(buffer: item.products.counts, range: 0 ..< item.products.counts.length, value: 0)
            reset.fill(buffer: item.products.shadowCounts,
                       range: 0 ..< item.products.shadowCounts.length, value: 0)
        }
        reset.endEncoding()

        guard let compute = commandBuffer.namedComputeEncoder() else { return }
        for (batch, resources, products, field, planes) in work {
            var params = OllinFieldCullParams()
            withUnsafeMutableBytes(of: &params.planes) { raw in
                let dst = raw.bindMemory(to: SIMD4<Float>.self)
                for (i, plane) in planes.enumerated() { dst[i] = plane }
            }
            params.fieldModel = batch.fieldTransform
            params.copyCount = UInt32(field.copyCount)
            params.entryCount = UInt32(resources.entryCount)
            params.cullEnabled = field.isCullingEnabled ? 1 : 0
            let width = cullState.threadExecutionWidth
            compute.setBuffer(resources.instances, offset: 0, index: 0)
            compute.setBuffer(resources.entries, offset: 0, index: 1)
            compute.setBuffer(products.counts, offset: 0, index: 2)
            compute.setBuffer(products.compacted, offset: 0, index: 3)
            compute.setBytes(&params, length: MemoryLayout<OllinFieldCullParams>.stride, index: 4)
            let copies = MTLSize(width: field.copyCount, height: 1, depth: 1)
            let group = MTLSize(width: width, height: 1, depth: 1)
            // Copies at equal depth draw the one that lands first, so a frame
            // whose clock can repeat compacts in copy order (three passes over
            // the SIMD groups' counts); a live frame appends in whatever order
            // the threads arrive, which is one pass.
            if drawer.runsOnFixedClock, let countState, let scanState, let placeState {
                compute.setBuffer(resources.blockOffsets, offset: 0, index: 5)
                compute.setBuffer(resources.entryBases, offset: 0, index: 6)
                var groupWidth = UInt32(width)
                compute.setBytes(&groupWidth, length: MemoryLayout<UInt32>.stride, index: 7)
                compute.setComputePipelineState(countState)
                compute.dispatchThreads(copies, threadsPerThreadgroup: group)
                compute.setComputePipelineState(scanState)
                compute.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
                compute.setComputePipelineState(placeState)
                compute.dispatchThreads(copies, threadsPerThreadgroup: group)
                profile.computeDispatches += 2
            } else {
                compute.setComputePipelineState(cullState)
                compute.dispatchThreads(copies, threadsPerThreadgroup: group)
            }
            compute.setComputePipelineState(encodeState)
            compute.setBuffer(products.drawArguments, offset: 0, index: 0)
            compute.dispatchThreads(MTLSize(width: resources.entryCount, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(width, resources.entryCount),
                                                                   height: 1, depth: 1))
            profile.computeDispatches += 2

            // The shadow set belongs to a placement, and a draw that repeats an
            // earlier one's (the same copies seen from a second view) casts
            // nothing of its own.
            guard castsShadows, !batch.fieldPlacementRepeats else { continue }
            var shadowParams = params
            if let lightPlanes {
                withUnsafeMutableBytes(of: &shadowParams.planes) { raw in
                    let dst = raw.bindMemory(to: SIMD4<Float>.self)
                    for (i, plane) in lightPlanes.enumerated() { dst[i] = plane }
                }
            } else {
                shadowParams.cullEnabled = 0
            }
            compute.setComputePipelineState(cullState)
            // Rebind the instance buffer: the encode dispatch above repointed
            // index 0 at the draw-arguments buffer.
            compute.setBuffer(resources.instances, offset: 0, index: 0)
            compute.setBuffer(products.shadowCounts, offset: 0, index: 2)
            compute.setBuffer(products.shadowCompacted, offset: 0, index: 3)
            compute.setBytes(&shadowParams, length: MemoryLayout<OllinFieldCullParams>.stride,
                             index: 4)
            compute.dispatchThreads(MTLSize(width: field.copyCount, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
            compute.setComputePipelineState(encodeState)
            compute.setBuffer(products.shadowArguments, offset: 0, index: 0)
            compute.dispatchThreads(MTLSize(width: resources.entryCount, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(width, resources.entryCount),
                                                                   height: 1, depth: 1))
            profile.computeDispatches += 2
        }
        compute.endEncoding()
    }

    /// Pack a `StrandField`'s GPU parameters for one draw: the camera frustum
    /// planes (the same extraction the mesh fields cull with), the draw-time
    /// field matrix, the derived tile grid, and the sketch clock for the sway.
    func makeStrandParams(_ field: StrandField, batch: GeometryBatch,
                          drawer: Drawer, viewport: SIMD2<Float>) -> OllinStrandParams {
        var params = OllinStrandParams()
        if let camera = drawer.camera3D {
            let aspect = viewport.y > 0 ? Double(viewport.x / viewport.y) : 1
            let planes = MeshField.frustumPlanes(of: camera.drawnViewProjection(aspect: aspect))
            withUnsafeMutableBytes(of: &params.planes) { raw in
                let dst = raw.bindMemory(to: SIMD4<Float>.self)
                for (i, plane) in planes.enumerated() { dst[i] = plane }
            }
            let eye = camera.eye.simd3
            params.eye = SIMD4<Float>(eye.x, eye.y, eye.z,
                                      field.isLevelOfDetailEnabled ? 1 : 0)
        }
        params.fieldModel = batch.fieldTransform
        params.lowColor = field.lowColor.simd4
        params.tipColor = field.tipColor.simd4
        let tiling = field.tiling
        params.patch = SIMD4<Float>(Float(field.width / 2), Float(field.depth / 2),
                                    Float(tiling.tileEdge), 0)
        params.blade = SIMD4<Float>(Float(field.bladeHeight), Float(field.heightVariance),
                                    Float(field.bladeWidth), Float(field.lean))
        params.sway = SIMD4<Float>(Float(field.swayAmplitude), Float(field.swayFrequency),
                                   drawer.computeUniforms.time, Float(ShaderSeed.folded(field.seed)))
        params.lod = SIMD4<Float>(Float(field.detailNear), Float(field.detailFar), 0, 0)
        params.tilesX = UInt32(tiling.tilesX)
        params.tilesZ = UInt32(tiling.tilesZ)
        params.bladesPerTile = UInt32(StrandField.bladesPerTile)
        params.cullEnabled = field.isCullingEnabled ? 1 : 0
        return params
    }

    /// The constants one ocean draw needs: where the patch sits, what the water
    /// looks like, and the one light the sparkle comes from. The camera position
    /// is read back out of the view matrix rather than off the camera value, so
    /// every projection (and a camera a move is driving) gives the same answer.
    func makeOceanParams(_ draw: OceanDraw, batch: GeometryBatch, drawer: Drawer,
                         view: simd_float4x4, lighting: OllinLighting,
                         environment: Bool) -> OllinOceanParams {
        var params = OllinOceanParams()
        params.model = batch.fieldTransform
        let water = draw.water
        params.deepColor = water.deep.simd4
        params.shallowColor = water.shallow.simd4
        params.skyColor = water.sky.simd4
        params.foamColor = water.foam.simd4
        // The sun of this scene: the first directional light, pointed back at
        // where it comes from. With none set the sparkle is off and the water is
        // body color and reflection alone.
        if let sun = drawer.resolvedLights.first(where: { $0.kind == .directional }) {
            let toLight = (-sun.direction).normalized
            params.sun = SIMD4<Float>(Float(toLight.x), Float(toLight.y), Float(toLight.z), 1)
            let tint = sun.specular ?? sun.color
            params.sunColor = SIMD4<Float>(Float(tint.red), Float(tint.green), Float(tint.blue),
                                           Float(water.sparkle * sun.intensity))
        }
        let eye = simd_inverse(view).columns.3
        params.eye = SIMD4<Float>(eye.x, eye.y, eye.z, Float(draw.field.ocean.patchSize))
        params.grid = SIMD4<Float>(Float(draw.segments), Float(draw.field.resolution),
                                   Float(water.foamAmount), environment ? 1 : 0)
        params.tuning = SIMD4<Float>(Float(water.reflectance), Float(water.sparkleTightness),
                                     Float(draw.tiles),
                                     Float(max(0.01, draw.field.ocean.waveHeight * 0.5)))
        params.environment = SIMD4<Float>(lighting.iblRotation, lighting.iblIntensity, 0, 0)
        return params
    }

    /// The texture a compute step binds for one of its pictures. A layer
    /// that holds nothing (a depth no frame drew, a feedback layer before
    /// its first block) is an empty picture to a kernel, one clear texel,
    /// never a texture left unbound: this GPU reads an unbound one as
    /// empty, and Metal's validation, which a debug run turns on, stops at
    /// it.
    func computeTexture(for bindable: (any ComputeTextureBindable)?) -> MTLTexture? {
        bindable?.metalTexture(for: device) ?? (bindable?.isLayer == true ? blankInput() : nil)
    }

    /// Execute this frame's recorded compute dispatches *without* rendering geometry —
    /// for headless drivers advancing a stateful sim (a `Simulation`, a ping-pong
    /// `ComputeTexture`) through frames they don't capture: the frames before the one
    /// being grabbed, and `--skip` warmup. The live window and a captured frame run
    /// the steps as part of their full render, but an *un*-captured frame otherwise
    /// records its dispatches and drops them, so the sim never evolves on the GPU.
    /// This runs just the compute, in its own command buffer (no geometry pass, no
    /// readback), so the GPU-resident state carries forward to the next frame at a
    /// fraction of a full render's cost. A no-op when nothing was recorded.
    func stepCompute(_ drawer: Drawer) {
        guard !drawer.dispatches.isEmpty,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        encodeCompute(drawer, into: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    /// The gradient strip texture holding `rows` (one baked ramp per row),
    /// reused while the rows are unchanged and rebuilt — as a fresh texture, see
    /// `gradientStrip` — when they differ. With no gradients in the frame a
    /// 1-row placeholder keeps the SDF fragment's texture argument valid.
    func gradientStripTexture(for rows: [[UInt8]]) -> MTLTexture? {
        if let existing = gradientStrip, rows == gradientStripRows { return existing }
        guard let texture = MetalRenderer.makeGradientStrip(device: device, rows: rows) else { return nil }
        gradientStrip = texture
        gradientStripRows = rows
        return texture
    }

    /// Bake `rows` into a strip texture. The shared builder behind the frame's
    /// cached strip above and each retained `Batch`'s own strip (a batch's SDF
    /// instances carry handle-relative row indices, so it resolves them against
    /// its own bake, never the frame's). A pure function of its inputs, so it
    /// stays callable off the main actor.
    nonisolated static func makeGradientStrip(device: MTLDevice, rows: [[UInt8]]) -> MTLTexture? {
        let height = max(rows.count, 1)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb, width: BakedGradient.width,
            height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        let bytesPerRow = BakedGradient.width * 4
        var flat: [UInt8] = []
        flat.reserveCapacity(bytesPerRow * height)
        for row in rows { flat.append(contentsOf: row) }
        if rows.isEmpty { flat = [UInt8](repeating: 0, count: bytesPerRow) }
        flat.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, BakedGradient.width, height),
                            mipmapLevel: 0, withBytes: raw.baseAddress!,
                            bytesPerRow: bytesPerRow)
        }
        return texture
    }
}

/// Pack up to four plane points two to a params row (the domain-coloring zeros
/// and poles), zero-filling the slots a shorter list leaves empty, so the colors
/// that follow always start at the same row.
