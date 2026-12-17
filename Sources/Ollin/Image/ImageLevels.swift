import Foundation
import Metal
import os

// The smaller levels of a picture's texture.
//
// A picture drawn on fewer pixels than it has texels is read from a smaller
// level: the level above averaged down, so that one read stands for all the
// texels the pixel covers. The average is the mean of the area a texel of the
// smaller level covers on the one above. Where a side halves exactly that is
// two texels at a half each. A side of `2d + 1` texels becomes `d`, and each
// texel of the smaller level then covers `2 + 1 / d` of the larger: three
// texels, with weights that slide across the level,
//
//     (d - i) / (2d + 1),   d / (2d + 1),   (i + 1) / (2d + 1)
//
// for texel `i`. Every texel of the larger level is given the same total
// weight, so a level holds exactly the light of the one above, at any size. The
// stock blit reads two texels at every size, which on an odd side leaves
// texels out of the average or weighs them unevenly: a strip of white, black,
// white came back black.
//
// The mean is taken of what the sampler returns. For a color texture that is
// light times coverage (the sRGB format decodes on a read and encodes on a
// write), which is the quantity a filter may average; for a picture held as
// light (`.rgba16Float`) it is the same quantity as it is stored; and for a map
// of values (`.rgba8Unorm`, `.rgba16Unorm`) it is the stored values themselves.
//
// Each level is made from the one above, and the one above is kept in 16-bit
// float while the chain is built: a level's eight bits are rounded once, from
// the mean, and never read back to make the next. Reading them back drifts the
// tone by a few parts in a thousand over a chain.
//
// A color stored in eight bits is held to its stored coverage. The two round on
// their own, so a texel whose coverage rounds to nothing could keep a code or
// two of light.

/// Builds the smaller levels of picture textures on one device.
final class PictureLevels: @unchecked Sendable {

    /// The builder for `device`, made once. `nil` when its shader did not
    /// compile, which is said once on stderr; the caller then takes the blit.
    static func builder(for device: MTLDevice) -> PictureLevels? {
        builders.withLockUnchecked { known in
            let id = ObjectIdentifier(device)
            if let entry = known[id], entry.device === device { return entry.builder }
            let builder = PictureLevels(device: device)
            known[id] = (device, builder)
            return builder
        }
    }

    private static let builders =
        OSAllocatedUnfairLock<[ObjectIdentifier: (device: MTLDevice, builder: PictureLevels?)]>(uncheckedState: [:])

    private let device: MTLDevice
    private let library: MTLLibrary
    /// The queue a build takes when its caller names none: the caller then
    /// waits for the build.
    private let ownQueue: MTLCommandQueue
    private let states = OSAllocatedUnfairLock<[MTLPixelFormat: MTLRenderPipelineState]>(uncheckedState: [:])

    private init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue() else { return nil }
        queue.label = "Ollin picture levels"
        do {
            library = try device.makeLibrary(source: PictureLevels.source, options: ollinShaderCompileOptions())
        } catch {
            Image.noteOnce("a picture's smaller levels are made by the stock blit, since their own shader did not compile (\(error.localizedDescription))",
                           key: "picture levels: no shader")
            return nil
        }
        self.device = device
        self.ownQueue = queue
    }

    /// The formats a picture's texture takes, and so the ones a build serves.
    static func serves(_ format: MTLPixelFormat) -> Bool {
        format == .rgba8Unorm_srgb || format == .bgra8Unorm_srgb || format == .rgba8Unorm
            || format == .rgba16Unorm || format == .rgba16Float
    }

    /// Whether a texture of `format` holds color the sampler decodes, whose
    /// stored light is held to its coverage.
    private static func holdsColor(_ format: MTLPixelFormat) -> Bool {
        format == .rgba8Unorm_srgb || format == .bgra8Unorm_srgb
    }

    private func state(for format: MTLPixelFormat) -> MTLRenderPipelineState? {
        states.withLockUnchecked { known in
            if let state = known[format] { return state }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "Ollin picture levels"
            descriptor.vertexFunction = library.makeFunction(name: "ollin_level_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "ollin_level_fragment")
            descriptor.colorAttachments[0].pixelFormat = PictureLevels.scratchFormat(for: format)
            descriptor.colorAttachments[1].pixelFormat = format
            let state = try? device.makeRenderPipelineState(descriptor: descriptor)
            known[format] = state
            return state
        }
    }

    /// What the chain of a texture of `format` is kept in while it is built:
    /// half floats, which say more than the eight bits a level is rounded to,
    /// and whole ones for sixteen-bit numbers, which a half float has eleven
    /// bits of.
    private static func scratchFormat(for format: MTLPixelFormat) -> MTLPixelFormat {
        format == .rgba16Unorm ? .rgba32Float : .rgba16Float
    }

    /// Fill every level of `texture` below its first, from its first, and
    /// commit the work. `texture` was made with its levels and as a render
    /// target. With `base`, the first level is copied from that texture's
    /// first (the same size and format) before anything is averaged.
    ///
    /// The work goes on `queue` when one is named, and is not waited for: a
    /// queue runs its command buffers in the order they are committed, so a
    /// frame still being encoded on that queue runs after this and finds the
    /// levels made. With no queue the work goes on the builder's own, and the
    /// caller waits on what comes back. `nil` when the work could not be made,
    /// and nothing was committed: the levels then hold nothing.
    func fill(_ texture: MTLTexture, copyingFirstLevelOf base: MTLTexture? = nil,
              on queue: MTLCommandQueue?) -> MTLCommandBuffer? {
        let levels = texture.mipmapLevelCount
        guard let buffer = (queue ?? ownQueue).makeCommandBuffer() else { return nil }
        buffer.label = "Ollin picture levels"
        if let base {
            // With no first level there is nothing to make the rest from, and
            // nothing is committed.
            guard let blit = buffer.makeBlitCommandEncoder() else { return nil }
            blit.copy(from: base, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
        if levels > 1, !encodePasses(for: texture, into: buffer) {
            // The stock blit, which leaves every level defined where a pass
            // that could not be made would leave it holding nothing.
            guard let blit = buffer.makeBlitCommandEncoder() else { return nil }
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
        }
        buffer.commit()
        return buffer
    }

    /// One pass a level: read the level above, write the mean to the scratch
    /// chain and to the texture. False when a pass could not be made, with
    /// nothing drawn by the ones before it that the blit will not write again.
    private func encodePasses(for texture: MTLTexture, into buffer: MTLCommandBuffer) -> Bool {
        let levels = texture.mipmapLevelCount
        guard PictureLevels.serves(texture.pixelFormat), texture.usage.contains(.renderTarget),
              let state = state(for: texture.pixelFormat) else { return false }
        let scratchDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: PictureLevels.scratchFormat(for: texture.pixelFormat), width: max(1, texture.width / 2),
            height: max(1, texture.height / 2), mipmapped: levels > 2)
        scratchDescriptor.usage = [.shaderRead, .renderTarget]
        scratchDescriptor.storageMode = .private
        guard let scratch = device.makeTexture(descriptor: scratchDescriptor),
              scratch.mipmapLevelCount == levels - 1 else { return false }
        scratch.label = "Ollin picture levels, the chain"

        // Each pass reads one level through a view of that level alone, so no
        // texture is read and written in one pass. All are made before any
        // pass is, so a view that cannot be made stops the build whole.
        var reads: [MTLTexture] = []
        for level in 1 ..< levels {
            let read = level == 1
                ? texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D,
                                          levels: 0 ..< 1, slices: 0 ..< 1)
                : scratch.makeTextureView(pixelFormat: scratch.pixelFormat, textureType: .type2D,
                                          levels: (level - 2) ..< (level - 1), slices: 0 ..< 1)
            guard let read else { return false }
            reads.append(read)
        }
        var holdsToCoverage: UInt32 = PictureLevels.holdsColor(texture.pixelFormat) ? 1 : 0
        for level in 1 ..< levels {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = scratch
            pass.colorAttachments[0].level = level - 1
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[1].texture = texture
            pass.colorAttachments[1].level = level
            pass.colorAttachments[1].loadAction = .dontCare
            pass.colorAttachments[1].storeAction = .store
            // The passes already made are whole, and the blit the caller falls
            // back on writes every level again.
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
            encoder.label = "Ollin picture level \(level)"
            encoder.setRenderPipelineState(state)
            encoder.setFragmentTexture(reads[level - 1], index: 0)
            encoder.setFragmentBytes(&holdsToCoverage, length: MemoryLayout<UInt32>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        return true
    }

    /// The taps one side of a texel of the smaller level takes from a side of
    /// `size` texels on the level above: the first texel read, and the weight of
    /// it and of the two after it. The shader's `ollin_level_taps` in Swift,
    /// for a reference a test builds.
    static func taps(at index: Int, of size: Int) -> (first: Int, weights: [Double]) {
        if size <= 1 { return (0, [1]) }
        if size % 2 == 0 { return (index * 2, [0.5, 0.5]) }
        let half = size / 2, whole = Double(size)
        return (index * 2, [Double(half - index) / whole, Double(half) / whole, Double(index + 1) / whole])
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct OllinLevelVertex { float4 position [[position]]; };

    // One triangle over the whole level.
    vertex OllinLevelVertex ollin_level_vertex(uint id [[vertex_id]]) {
        OllinLevelVertex out;
        out.position = float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
        return out;
    }

    struct OllinLevelTaps { uint first; float3 weight; };

    // What texel `at` of the smaller level takes along one side from a side of
    // `size` texels: an even side halves, an odd side of 2d + 1 gives each of
    // its d texels three with weights that slide, a side of one passes through.
    static inline OllinLevelTaps ollin_level_taps(uint at, uint size) {
        OllinLevelTaps taps;
        taps.first = at * 2;
        if (size <= 1) { taps.first = 0; taps.weight = float3(1.0, 0.0, 0.0); return taps; }
        if ((size & 1) == 0) { taps.weight = float3(0.5, 0.5, 0.0); return taps; }
        uint half_size = size / 2;
        taps.weight = float3(float(half_size - at), float(half_size), float(at + 1)) / float(size);
        return taps;
    }

    struct OllinLevelOut {
        float4 kept [[color(0)]];     // the mean, for the next level to read
        float4 stored [[color(1)]];   // the picture's own level
    };

    fragment OllinLevelOut ollin_level_fragment(OllinLevelVertex in [[stage_in]],
                                                texture2d<float> above [[texture(0)]],
                                                constant uint &holdsToCoverage [[buffer(0)]]) {
        uint2 at = uint2(in.position.xy);
        OllinLevelTaps across = ollin_level_taps(at.x, above.get_width());
        OllinLevelTaps down = ollin_level_taps(at.y, above.get_height());
        float4 mean = float4(0.0);
        for (uint j = 0; j < 3; j++) {
            if (down.weight[j] == 0.0) { continue; }
            for (uint i = 0; i < 3; i++) {
                if (across.weight[i] == 0.0) { continue; }
                mean += above.read(uint2(across.first + i, down.first + j)) * (across.weight[i] * down.weight[j]);
            }
        }
        OllinLevelOut out;
        out.kept = mean;
        out.stored = mean;
        if (holdsToCoverage != 0) {
            // The coverage is written as the step it was rounded to here, so
            // the color is held to the coverage that is stored and never to a
            // neighbor of it the target would round a tie to.
            float coverage = round(saturate(mean.a) * 255.0) / 255.0;
            out.stored = float4(min(mean.rgb, float3(coverage)), coverage);
        }
        return out;
    }
    """
}
