import struct GraphicsCore.Affine2D
import CoreGraphics
import Foundation
import Metal

package enum LayerFilter: Sendable {
    case gaussian(Double, Double)
    case offset(Double, Double)
    case matrix([Double])
    case blend(Int, Blend)
}

struct EffectLayer: Sendable {
    let content: DisplayList
    let filters: [LayerFilter]
    let clip, mask: DisplayList?
    let mode: MaskMode
    let opacity: Float
    let placement: Affine2D

    var lists: [DisplayList] { [content, clip, mask].compactMap { $0 } }
}

struct LayerRaster: Sendable {
    let scene: Scene
    let inputs: [RasterSource]
}

struct EffectRaster: Sendable {
    let content: LayerRaster
    let clip, mask: LayerRaster?
    let mode: MaskMode
    let filters: [LayerFilter]
    let width, height: Int
    let scale: SIMD2<Double>
}

extension PageReplay {
    func composite(_ layer: EffectLayer, in plan: PagePlan, transform: Affine2D) throws {
        let placement = try transform.compose(layer.placement).checked()
        let region = layer.content.bounds
        guard layer.opacity > 0, region.applying(placement).intersects(canvas) else { return }
        // Rasterize the full filter extent, including inputs outside a requested tile.
        // Work in the layer's axes so blur and offset rotate with the content.
        var box = region
        if placement.b == 0, placement.c == 0 {
            box = try region.applying(placement).integral.applying(placement.inverted())
        }
        let w = ceil(box.width * hypot(placement.a, placement.b))
        let h = ceil(box.height * hypot(placement.c, placement.d))
        guard (1...16384).contains(w), (1...16384).contains(h),
              ceil(w / 256) * ceil(h / 256) <= 256 else { throw MVGError.capacityExceeded }
        let size = PixelRect(x: 0, y: 0, width: Int(w), height: Int(h))
        let sx = w / box.width, sy = h / box.height
        let toPixels = Affine2D(scaleX: sx, y: sy).translatedBy(x: -box.minX, y: -box.minY)
        let local = RenderOptions(canvas: size, pageToPixels: toPixels, region: size,
                                  antialiasing: options.antialiasing, textRasterization: options.textRasterization,
                                  textAntialiasing: options.textAntialiasing)
        func raster(_ list: DisplayList) throws -> LayerRaster {
            guard let child = plan.children[list.id] else { throw MVGError.invalidResource }
            let replay = PageReplay(options: local, atlas: atlasCache)
            try replay.record(child)
            return LayerRaster(scene: replay.scene, inputs: replay.textures)
        }
        let source = try EffectRaster(content: raster(layer.content), clip: layer.clip.map(raster),
                                      mask: layer.mask.map(raster), mode: layer.mode, filters: layer.filters,
                                      width: Int(w), height: Int(h), scale: .init(sx, sy))
        let mapping = try placement.compose(toPixels.inverted()).checked()
        scene.beginClip(try RecordedPath(region.mvgPath).vectorPath(placement, canvas: canvas))
        scene.fill(.rect(0, 0, Float(w), Float(h)), with: .image(textures.count, opacity: layer.opacity),
                   transform: Transform(Float(mapping.a), Float(mapping.b), Float(mapping.c), Float(mapping.d),
                                        Float(mapping.tx), Float(mapping.ty)))
        scene.endClip()
        textures.append(.effect(source))
    }
}

struct EffectPass: Sendable {
    let input, other, target: Int
    let values: [Float]

    func encode(_ command: any MTLCommandBuffer, _ textures: [any MTLTexture],
                _ pipelines: inout Pipelines) throws {
        let state = try pipelines.state(for: "layer_effect")
        guard let encoder = command.makeComputeCommandEncoder() else { throw MVGError.gpuFailure }
        defer { encoder.endEncoding() }
        encoder.setComputePipelineState(state)
        encoder.setTexture(textures[input], index: 0)
        encoder.setTexture(textures[other], index: 1)
        encoder.setTexture(textures[target], index: 2)
        values.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        encoder.dispatchThreads(.init(width: textures[target].width, height: textures[target].height, depth: 1),
                                threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
    }
}
