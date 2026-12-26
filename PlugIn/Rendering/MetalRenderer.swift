import CoreGraphics
import Foundation
import Metal
import MetalKit
import simd

/// CPU-side mirror of `SceneExpandUniforms` in `SceneExpandShaders.metal`.
/// Field order and alignment must remain identical to the MSL struct.
public struct SceneExpandUniforms {
    public var activeRect: SIMD4<Float>
    public var videoOffset: SIMD2<Float>
    public var videoScale: Float
    public var seamFeather: Float

    public var exposureMatch: Float
    public var colorMatch: Float
    public var grainAmount: Float
    public var expandedBlur: Float

    public var referenceBorderRGB: SIMD4<Float>

    public var plateOffset: SIMD2<Float>
    public var plateRotation: Float
    public var frameTimeSeconds: Float

    public var hasExpandedPlate: UInt32
    public var showSeamGuide: UInt32
    public var tileOriginX: UInt32
    public var tileOriginY: UInt32
    public var fullWidth: UInt32
    public var fullHeight: UInt32
    public var srcOriginX: UInt32
    public var srcOriginY: UInt32
}

private struct BorderStatsGPU {
    var meanRGB: SIMD4<Float>
}

/// Manages per-GPU Metal pipelines, command queues, and cached plate textures.
/// Thread-safe for concurrent FxPlug 4 tile rendering calls.
public final class MetalRenderer: @unchecked Sendable {
    public static let shared = MetalRenderer()

    private struct DeviceContext {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue
        let borderStatsPipeline: MTLComputePipelineState
        let compositePipeline: MTLComputePipelineState
        let fallbackPlateTexture: MTLTexture
        var plateTextures: [String: MTLTexture] = [:]
    }

    private let lock = NSLock()
    private var contexts: [UInt64: DeviceContext] = [:]

    private init() {}

    public func render(
        deviceRegistryID: UInt64,
        sourceTexture: MTLTexture,
        destinationTexture: MTLTexture,
        plateID: String,
        uniforms: SceneExpandUniforms
    ) throws {
        let ctx = try context(for: deviceRegistryID)
        let plateTexture = textureForPlate(id: plateID, context: ctx)

        var mutableUniforms = uniforms
        if plateTexture == nil {
            mutableUniforms.hasExpandedPlate = 0
        }

        guard let commandBuffer = ctx.commandQueue.makeCommandBuffer(),
              let statsBuffer = ctx.device.makeBuffer(
                  length: MemoryLayout<BorderStatsGPU>.stride,
                  options: .storageModePrivate
              ) else {
            throw NSError(domain: "SceneExpand.MetalRenderer", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Failed to allocate Metal command buffer or stats buffer."
            ])
        }

        // Pass 1: Sample live frame's active video borders for exposure/color tracking.
        if mutableUniforms.hasExpandedPlate != 0,
           let statsEncoder = commandBuffer.makeComputeCommandEncoder() {
            statsEncoder.setComputePipelineState(ctx.borderStatsPipeline)
            statsEncoder.setTexture(sourceTexture, index: 0)
            statsEncoder.setBytes(&mutableUniforms, length: MemoryLayout<SceneExpandUniforms>.stride, index: 0)
            statsEncoder.setBuffer(statsBuffer, offset: 0, index: 1)
            statsEncoder.dispatchThreadgroups(
                MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            statsEncoder.endEncoding()
        }

        // Pass 2: Composite live video + AI-expanded plate + live grain + optional seam guide.
        if let compEncoder = commandBuffer.makeComputeCommandEncoder() {
            compEncoder.setComputePipelineState(ctx.compositePipeline)
            compEncoder.setTexture(sourceTexture, index: 0)
            compEncoder.setTexture(plateTexture ?? ctx.fallbackPlateTexture, index: 1)
            compEncoder.setTexture(destinationTexture, index: 2)
            compEncoder.setBytes(&mutableUniforms, length: MemoryLayout<SceneExpandUniforms>.stride, index: 0)
            compEncoder.setBuffer(statsBuffer, offset: 0, index: 1)

            let w = ctx.compositePipeline.threadExecutionWidth
            let h = max(1, ctx.compositePipeline.maxTotalThreadsPerThreadgroup / w)
            let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
            let threadsPerGrid = MTLSize(
                width: destinationTexture.width,
                height: destinationTexture.height,
                depth: 1
            )
            compEncoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
            compEncoder.endEncoding()
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw error
        }
    }

    /// Evicts a cached GPU texture when a plate is regenerated or cleared.
    public func invalidatePlateTexture(id: String) {
        lock.lock()
        for key in contexts.keys {
            contexts[key]?.plateTextures.removeValue(forKey: id)
        }
        lock.unlock()
    }

    // MARK: - Private

    private func context(for registryID: UInt64) throws -> DeviceContext {
        lock.lock()
        defer { lock.unlock() }

        if let existing = contexts[registryID] {
            return existing
        }

        let devices = MTLCopyAllDevices()
        let device = devices.first(where: { $0.registryID == registryID }) ?? MTLCreateSystemDefaultDevice()
        guard let mtlDevice = device,
              let commandQueue = mtlDevice.makeCommandQueue() else {
            throw NSError(domain: "SceneExpand.MetalRenderer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No Metal device available."
            ])
        }

        let bundle = Bundle(for: MetalRenderer.self)
        let library = try mtlDevice.makeDefaultLibrary(bundle: bundle)

        guard let statsFn = library.makeFunction(name: "sampleBorderStatsKernel"),
              let compFn = library.makeFunction(name: "compositeExpandedSceneKernel") else {
            throw NSError(domain: "SceneExpand.MetalRenderer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Missing Metal kernel functions in default library."
            ])
        }

        let statsPSO = try mtlDevice.makeComputePipelineState(function: statsFn)
        let compPSO = try mtlDevice.makeComputePipelineState(function: compFn)

        // 1x1 transparent fallback texture so binding slot 1 is always valid.
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: 1,
            height: 1,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let fallback = mtlDevice.makeTexture(descriptor: desc) else {
            throw NSError(domain: "SceneExpand.MetalRenderer", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create fallback Metal texture."
            ])
        }

        let ctx = DeviceContext(
            device: mtlDevice,
            commandQueue: commandQueue,
            borderStatsPipeline: statsPSO,
            compositePipeline: compPSO,
            fallbackPlateTexture: fallback
        )
        contexts[registryID] = ctx
        return ctx
    }

    private func textureForPlate(id: String, context: DeviceContext) -> MTLTexture? {
        guard !id.isEmpty else { return nil }

        lock.lock()
        if let cached = contexts[context.device.registryID]?.plateTextures[id] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let cgImage = PlateCache.shared.loadImage(for: id) else {
            return nil
        }

        let loader = MTKTextureLoader(device: context.device)
        let options: [MTKTextureLoader.Option: Any] = [
            .SRGB: false,
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue)
        ]

        guard let tex = try? loader.newTexture(cgImage: cgImage, options: options) else {
            return nil
        }

        lock.lock()
        contexts[context.device.registryID]?.plateTextures[id] = tex
        lock.unlock()
        return tex
    }
}
