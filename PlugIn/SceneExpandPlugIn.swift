import AppKit
import CoreMedia
import Foundation
import FxPlug
import Metal
import SwiftUI

/// Main Final Cut Pro FxPlug 4 Tileable Effect for SceneExpand.
///
/// Workflow in Final Cut Pro:
/// 1. Place a 16:9 clip inside a 9:16 timeline (Spatial Conform: Fit) and apply SceneExpand.
/// 2. Optionally adjust Vertical Offset / Scale in the Inspector.
/// 3. Pick Local (Apple Silicon) or a Cloud Model and click "Expand Scene".
/// 4. The plugin generates the outpainted background once, caches it by UUID, and composites
///    the live video at 60fps in Metal with dynamic border exposure/tint matching and live grain.
@objc(SceneExpandPlugIn)
public final class SceneExpandPlugIn: NSObject, FxTileableEffect {
    private let apiManager: PROAPIAccessing

    // Thread-safe snapshot of the most recently rendered source frame for on-demand expansion.
    private let frameLock = NSLock()
    private var latestSourceSnapshot: CGImage?
    private var lastSnapshotUptime: TimeInterval = 0
    private var isExpanding: Bool = false

    public required init?(apiManager: PROAPIAccessing) {
        self.apiManager = apiManager
        super.init()
    }

    // MARK: - FxPlug Properties

    public func properties(_ outProperties: AutoreleasingUnsafeMutablePointer<NSDictionary>?) throws {
        outProperties?.pointee = [
            kFxPropertyKey_MayRemapTime: false,
            kFxPropertyKey_PixelTransformSupport: kFxPixelTransform_ScaleTranslate,
            kFxPropertyKey_VariesWhenParamsAreStatic: true,
            kFxPropertyKey_NeedsFullBuffer: true,
            kFxPropertyKey_ChangesOutputSize: false
        ] as NSDictionary
    }

    // MARK: - Inspector Parameters

    public func addParameters() throws {
        guard let paramAPI = apiManager.api(for: FxParameterCreationAPI_v5.self) as? FxParameterCreationAPI_v5 else {
            throw NSError(domain: "SceneExpand.PlugIn", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Unable to acquire FxParameterCreationAPI_v5."
            ])
        }

        let notAnimatable = FxParameterFlags(kFxParameterFlag_NOT_ANIMATABLE)
        let hidden = FxParameterFlags(kFxParameterFlag_HIDDEN | kFxParameterFlag_NOT_ANIMATABLE)

        paramAPI.addPopupMenu(
            withName: "AI Engine",
            parameterID: SceneExpandParamID.backend.rawValue,
            defaultValue: UInt32(OutpaintBackend.localAppleSilicon.rawValue),
            menuEntries: OutpaintBackend.allCases.map(\.displayName),
            parameterFlags: notAnimatable
        )

        paramAPI.addStringParameter(
            withName: "Scene Prompt (Optional)",
            parameterID: SceneExpandParamID.prompt.rawValue,
            defaultValue: "",
            parameterFlags: notAnimatable
        )

        paramAPI.addPushButton(
            withName: "Expand Scene",
            parameterID: SceneExpandParamID.expandButton.rawValue,
            selector: #selector(expandScenePressed),
            parameterFlags: notAnimatable
        )

        paramAPI.addPushButton(
            withName: "Regenerate (New Seed)",
            parameterID: SceneExpandParamID.regenerateButton.rawValue,
            selector: #selector(regeneratePressed),
            parameterFlags: notAnimatable
        )

        paramAPI.addPushButton(
            withName: "Open Studio & Cloud Setup...",
            parameterID: SceneExpandParamID.openStudioButton.rawValue,
            selector: #selector(openStudioPressed),
            parameterFlags: notAnimatable
        )

        paramAPI.addPushButton(
            withName: "Clear Expanded Plate",
            parameterID: SceneExpandParamID.clearPlateButton.rawValue,
            selector: #selector(clearPlatePressed),
            parameterFlags: notAnimatable
        )

        paramAPI.addStringParameter(
            withName: "Status",
            parameterID: SceneExpandParamID.statusText.rawValue,
            defaultValue: "Ready — click Expand Scene",
            parameterFlags: FxParameterFlags(kFxParameterFlag_NOT_ANIMATABLE | kFxParameterFlag_DISABLED)
        )

        // Framing Controls
        paramAPI.startParameterSubGroup(
            "Framing",
            parameterID: SceneExpandParamID.framingGroup.rawValue,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addFloatSlider(
            withName: "Vertical Offset",
            parameterID: SceneExpandParamID.verticalOffset.rawValue,
            defaultValue: 0.0,
            parameterMin: -0.45,
            parameterMax: 0.45,
            sliderMin: -0.35,
            sliderMax: 0.35,
            delta: 0.005,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addFloatSlider(
            withName: "Horizontal Offset",
            parameterID: SceneExpandParamID.horizontalOffset.rawValue,
            defaultValue: 0.0,
            parameterMin: -0.45,
            parameterMax: 0.45,
            sliderMin: -0.35,
            sliderMax: 0.35,
            delta: 0.005,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addPercentSlider(
            withName: "Source Scale",
            parameterID: SceneExpandParamID.sourceScale.rawValue,
            defaultValue: 1.0,
            parameterMin: 0.5,
            parameterMax: 2.0,
            sliderMin: 0.75,
            sliderMax: 1.5,
            delta: 0.01,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addToggleButton(
            withName: "Auto-Detect Black Bars",
            parameterID: SceneExpandParamID.autoDetectBars.rawValue,
            defaultValue: true,
            parameterFlags: notAnimatable
        )
        paramAPI.endParameterSubGroup()

        // Realism & Seam Blending Controls
        paramAPI.startParameterSubGroup(
            "Realism & Seam Blend",
            parameterID: SceneExpandParamID.blendGroup.rawValue,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addPercentSlider(
            withName: "Seam Feather",
            parameterID: SceneExpandParamID.seamFeather.rawValue,
            defaultValue: 0.025,
            parameterMin: 0.0,
            parameterMax: 0.15,
            sliderMin: 0.0,
            sliderMax: 0.08,
            delta: 0.002,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addPercentSlider(
            withName: "Live Exposure Match",
            parameterID: SceneExpandParamID.exposureMatch.rawValue,
            defaultValue: 0.75,
            parameterMin: 0.0,
            parameterMax: 1.0,
            sliderMin: 0.0,
            sliderMax: 1.0,
            delta: 0.01,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addPercentSlider(
            withName: "Live Color Match",
            parameterID: SceneExpandParamID.colorMatch.rawValue,
            defaultValue: 0.55,
            parameterMin: 0.0,
            parameterMax: 1.0,
            sliderMin: 0.0,
            sliderMax: 1.0,
            delta: 0.01,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addPercentSlider(
            withName: "Live Camera Grain",
            parameterID: SceneExpandParamID.grainAmount.rawValue,
            defaultValue: 0.25,
            parameterMin: 0.0,
            parameterMax: 1.0,
            sliderMin: 0.0,
            sliderMax: 1.0,
            delta: 0.01,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.addPercentSlider(
            withName: "Expanded Edge Blur",
            parameterID: SceneExpandParamID.expandedBlur.rawValue,
            defaultValue: 0.0,
            parameterMin: 0.0,
            parameterMax: 1.0,
            sliderMin: 0.0,
            sliderMax: 1.0,
            delta: 0.01,
            parameterFlags: FxParameterFlags(kFxParameterFlag_DEFAULT)
        )
        paramAPI.endParameterSubGroup()

        // Diagnostics
        paramAPI.startParameterSubGroup(
            "Diagnostics",
            parameterID: SceneExpandParamID.diagnosticsGroup.rawValue,
            parameterFlags: FxParameterFlags(kFxParameterFlag_COLLAPSED)
        )
        paramAPI.addToggleButton(
            withName: "Show Seam Guide",
            parameterID: SceneExpandParamID.showSeamGuide.rawValue,
            defaultValue: false,
            parameterFlags: notAnimatable
        )
        paramAPI.endParameterSubGroup()

        // Hidden persistent clip state
        paramAPI.addStringParameter(
            withName: "Plate ID",
            parameterID: SceneExpandParamID.hiddenPlateID.rawValue,
            defaultValue: "",
            parameterFlags: hidden
        )
        paramAPI.addIntSlider(
            withName: "Seed",
            parameterID: SceneExpandParamID.hiddenSeed.rawValue,
            defaultValue: 42,
            parameterMin: 1,
            parameterMax: Int32.max,
            sliderMin: 1,
            sliderMax: 999_999,
            delta: 1,
            parameterFlags: hidden
        )
        paramAPI.addStringParameter(
            withName: "Active Rect",
            parameterID: SceneExpandParamID.hiddenActiveRect.rawValue,
            defaultValue: "",
            parameterFlags: hidden
        )
        paramAPI.addStringParameter(
            withName: "Ref Border RGB",
            parameterID: SceneExpandParamID.hiddenRefBorderRGB.rawValue,
            defaultValue: "",
            parameterFlags: hidden
        )
    }

    // MARK: - State Packing & Tile Bounds

    public func pluginState(
        _ pluginState: AutoreleasingUnsafeMutablePointer<NSData>?,
        at renderTime: CMTime,
        quality qualityLevel: UInt
    ) throws {
        guard let getAPI = apiManager.api(for: FxParameterRetrievalAPI_v6.self) as? FxParameterRetrievalAPI_v6 else {
            throw NSError(domain: "SceneExpand.PlugIn", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Unable to acquire FxParameterRetrievalAPI_v6."
            ])
        }

        var vOff = 0.0, hOff = 0.0, scale = 1.0
        var feather = 0.025, expMatch = 0.75, colMatch = 0.55, grain = 0.25, blur = 0.0
        var showGuide: ObjCBool = false
        var plateIDNS: NSString = ""
        var activeRectNS: NSString = ""
        var refRGBNS: NSString = ""

        getAPI.getFloatValue(&vOff, fromParameter: SceneExpandParamID.verticalOffset.rawValue, at: renderTime)
        getAPI.getFloatValue(&hOff, fromParameter: SceneExpandParamID.horizontalOffset.rawValue, at: renderTime)
        getAPI.getFloatValue(&scale, fromParameter: SceneExpandParamID.sourceScale.rawValue, at: renderTime)
        getAPI.getFloatValue(&feather, fromParameter: SceneExpandParamID.seamFeather.rawValue, at: renderTime)
        getAPI.getFloatValue(&expMatch, fromParameter: SceneExpandParamID.exposureMatch.rawValue, at: renderTime)
        getAPI.getFloatValue(&colMatch, fromParameter: SceneExpandParamID.colorMatch.rawValue, at: renderTime)
        getAPI.getFloatValue(&grain, fromParameter: SceneExpandParamID.grainAmount.rawValue, at: renderTime)
        getAPI.getFloatValue(&blur, fromParameter: SceneExpandParamID.expandedBlur.rawValue, at: renderTime)
        getAPI.getBoolValue(&showGuide, fromParameter: SceneExpandParamID.showSeamGuide.rawValue, at: renderTime)
        getAPI.getStringParameterValue(&plateIDNS, fromParameter: SceneExpandParamID.hiddenPlateID.rawValue)
        getAPI.getStringParameterValue(&activeRectNS, fromParameter: SceneExpandParamID.hiddenActiveRect.rawValue)
        getAPI.getStringParameterValue(&refRGBNS, fromParameter: SceneExpandParamID.hiddenRefBorderRGB.rawValue)

        let activeRect: ExpandedPlateRecord.NormalizedRect
        if let data = (activeRectNS as String).data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ExpandedPlateRecord.NormalizedRect.self, from: data) {
            activeRect = decoded
        } else {
            activeRect = .full
        }

        let refRGB: [Float]
        if let data = (refRGBNS as String).data(using: .utf8),
           let decoded = try? JSONDecoder().decode([Float].self, from: data) {
            refRGB = decoded
        } else {
            refRGB = []
        }

        let seconds = CMTimeGetSeconds(renderTime)
        let state = SceneExpandRenderState(
            plateID: plateIDNS as String,
            verticalOffset: Float(vOff),
            horizontalOffset: Float(hOff),
            sourceScale: Float(scale),
            seamFeather: Float(feather),
            exposureMatch: Float(expMatch),
            colorMatch: Float(colMatch),
            grainAmount: Float(grain),
            expandedBlur: Float(blur),
            showSeamGuide: showGuide.boolValue,
            activeRect: activeRect,
            referenceBorderRGB: refRGB,
            frameTimeSeconds: seconds.isFinite ? Float(seconds) : 0.0
        )

        let encoded = try JSONEncoder().encode(state)
        pluginState?.pointee = encoded as NSData
    }

    public func destinationImageRect(
        _ destinationImageRect: UnsafeMutablePointer<FxRect>,
        sourceImages: [FxImageTile],
        destinationImage: FxImageTile,
        pluginState: Data?,
        at renderTime: CMTime
    ) throws {
        if let src = sourceImages.first {
            destinationImageRect.pointee = src.imagePixelBounds
        } else {
            destinationImageRect.pointee = destinationImage.imagePixelBounds
        }
    }

    public func sourceTileRect(
        _ sourceTileRect: UnsafeMutablePointer<FxRect>,
        sourceImageIndex: UInt,
        sourceImages: [FxImageTile],
        destinationTileRect: FxRect,
        destinationImage: FxImageTile,
        pluginState: Data?,
        at renderTime: CMTime
    ) throws {
        if let src = sourceImages.first {
            sourceTileRect.pointee = src.imagePixelBounds
        } else {
            sourceTileRect.pointee = destinationTileRect
        }
    }

    // MARK: - GPU Render

    public func renderDestinationImage(
        _ destinationImage: FxImageTile,
        sourceImages: [FxImageTile],
        pluginState: Data?,
        at renderTime: CMTime
    ) throws {
        guard let sourceTile = sourceImages.first,
              let data = pluginState,
              let state = try? JSONDecoder().decode(SceneExpandRenderState.self, from: data) else {
            return
        }

        // Capture a CGImage snapshot only periodically (never on every 60fps playback frame)
        // so clicking "Expand Scene" or "Regenerate" has an up-to-date frame with minimal overhead.
        let now = ProcessInfo.processInfo.systemUptime
        let minInterval: TimeInterval = state.plateID.isEmpty ? 0.25 : 1.0
        var shouldCapture = false
        frameLock.lock()
        if latestSourceSnapshot == nil || (now - lastSnapshotUptime) >= minInterval {
            lastSnapshotUptime = now
            shouldCapture = true
        }
        frameLock.unlock()

        if shouldCapture, let cgSnap = FrameUtilities.cgImage(from: sourceTile.ioSurface) {
            frameLock.lock()
            latestSourceSnapshot = cgSnap
            frameLock.unlock()
        }

        let devices = MTLCopyAllDevices()
        guard let device = devices.first(where: { $0.registryID == destinationImage.deviceRegistryID })
                ?? MTLCreateSystemDefaultDevice(),
              let srcTex = sourceTile.metalTexture(for: device),
              let dstTex = destinationImage.metalTexture(for: device) else {
            throw NSError(domain: "SceneExpand.PlugIn", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Could not obtain Metal textures from FxImageTile IOSurfaces."
            ])
        }

        let fullBounds = destinationImage.imagePixelBounds
        let tileBounds = destinationImage.tilePixelBounds
        let srcBounds = sourceTile.tilePixelBounds

        let fullW = UInt32(max(1, fullBounds.right - fullBounds.left))
        let fullH = UInt32(max(1, fullBounds.top - fullBounds.bottom))
        let tileOriginX = UInt32(max(0, tileBounds.left - fullBounds.left))
        let tileOriginY = UInt32(max(0, fullBounds.top - tileBounds.top))
        let srcOriginX = UInt32(max(0, srcBounds.left - sourceTile.imagePixelBounds.left))
        let srcOriginY = UInt32(max(0, sourceTile.imagePixelBounds.top - srcBounds.top))

        let uniforms = state.makeUniforms(
            tileOriginX: tileOriginX,
            tileOriginY: tileOriginY,
            fullWidth: fullW,
            fullHeight: fullH,
            srcOriginX: srcOriginX,
            srcOriginY: srcOriginY
        )

        try MetalRenderer.shared.render(
            deviceRegistryID: destinationImage.deviceRegistryID,
            sourceTexture: srcTex,
            destinationTexture: dstTex,
            plateID: state.plateID,
            uniforms: uniforms
        )
    }

    // MARK: - Inspector Button Actions

    @objc public func expandScenePressed() {
        triggerExpansion(forceNewSeed: false)
    }

    @objc public func regeneratePressed() {
        triggerExpansion(forceNewSeed: true)
    }

    @objc public func clearPlatePressed() {
        updateParametersSafely { setAPI, getAPI in
            var oldID: NSString = ""
            getAPI.getStringParameterValue(&oldID, fromParameter: SceneExpandParamID.hiddenPlateID.rawValue)
            if oldID.length > 0 {
                MetalRenderer.shared.invalidatePlateTexture(id: oldID as String)
            }
            setAPI.setStringParameterValue("", toParameter: SceneExpandParamID.hiddenPlateID.rawValue)
            setAPI.setStringParameterValue("Cleared — click Expand Scene", toParameter: SceneExpandParamID.statusText.rawValue)
        }
    }

    @objc public func openStudioPressed() {
        guard let windowAPI = apiManager.api(for: FxRemoteWindowAPI.self) as? FxRemoteWindowAPI else {
            return
        }
        var currentID: NSString = ""
        if let getAPI = apiManager.api(for: FxParameterRetrievalAPI_v6.self) as? FxParameterRetrievalAPI_v6 {
            getAPI.getStringParameterValue(&currentID, fromParameter: SceneExpandParamID.hiddenPlateID.rawValue)
        }

        windowAPI.remoteWindow(of: NSSize(width: 540, height: 480)) { [weak self] window, error in
            guard let self, let window, error == nil else { return }
            DispatchQueue.main.async {
                let rootView = StudioWindowView(
                    currentPlateID: currentID as String,
                    onSelectPlate: { [weak self] record in
                        self?.applySavedRecord(record)
                    },
                    onRequestExpand: { [weak self] backend, prompt in
                        self?.updateParametersSafely { setAPI, _ in
                            setAPI.setIntValue(Int32(backend.rawValue), toParameter: SceneExpandParamID.backend.rawValue, at: .zero)
                            setAPI.setStringParameterValue(prompt, toParameter: SceneExpandParamID.prompt.rawValue)
                        }
                        self?.triggerExpansion(forceNewSeed: true)
                    }
                )
                window.title = "SceneExpand Studio"
                window.contentView = NSHostingView(rootView: rootView)
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    // MARK: - Async Expansion Pipeline

    private func triggerExpansion(forceNewSeed: Bool) {
        frameLock.lock()
        if isExpanding {
            frameLock.unlock()
            return
        }
        guard let sourceFrame = latestSourceSnapshot else {
            frameLock.unlock()
            updateParametersSafely { setAPI, _ in
                setAPI.setStringParameterValue("Move playhead over clip first, then click Expand", toParameter: SceneExpandParamID.statusText.rawValue)
            }
            return
        }
        isExpanding = true
        frameLock.unlock()

        // Read current Inspector parameters on the host call thread.
        var backendRaw: Int32 = 0
        var promptNS: NSString = ""
        var seedInt: Int32 = 42
        var autoBars: ObjCBool = true

        if let getAPI = apiManager.api(for: FxParameterRetrievalAPI_v6.self) as? FxParameterRetrievalAPI_v6 {
            getAPI.getIntValue(&backendRaw, fromParameter: SceneExpandParamID.backend.rawValue, at: .zero)
            getAPI.getStringParameterValue(&promptNS, fromParameter: SceneExpandParamID.prompt.rawValue)
            getAPI.getIntValue(&seedInt, fromParameter: SceneExpandParamID.hiddenSeed.rawValue, at: .zero)
            getAPI.getBoolValue(&autoBars, fromParameter: SceneExpandParamID.autoDetectBars.rawValue, at: .zero)
        }

        let backend = OutpaintBackend(rawValue: Int(backendRaw)) ?? .localAppleSilicon
        let prompt = promptNS as String
        let seed: UInt64 = forceNewSeed ? UInt64.random(in: 1...999_999) : UInt64(max(1, seedInt))
        let settings = SharedSettingsStore.shared.load()

        updateParametersSafely { setAPI, _ in
            setAPI.setStringParameterValue("Expanding via \(backend.displayName)...", toParameter: SceneExpandParamID.statusText.rawValue)
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                self.frameLock.lock()
                self.isExpanding = false
                self.frameLock.unlock()
            }

            do {
                let activeRect: ExpandedPlateRecord.NormalizedRect = autoBars.boolValue
                    ? FrameUtilities.detectActiveVideoRect(in: sourceFrame)
                    : ExpandedPlateRecord.NormalizedRect(minX: 0, minY: 0.34, maxX: 1, maxY: 0.66)

                let refBorderRGB = FrameUtilities.sampleReferenceBorderRGB(
                    in: sourceFrame,
                    activeRect: activeRect
                )

                guard let maskImage = FrameUtilities.createOutpaintMask(
                    width: sourceFrame.width,
                    height: sourceFrame.height,
                    activeRect: activeRect,
                    overlapPixels: 8
                ) else {
                    throw OutpaintError.encodingFailed
                }

                let engine = try OutpaintRouter.engine(for: backend)
                let request = OutpaintRequest(
                    sourceImage: sourceFrame,
                    maskImage: maskImage,
                    activeRect: activeRect,
                    prompt: prompt,
                    seed: seed,
                    steps: settings.defaultInferenceSteps,
                    guidanceScale: settings.defaultGuidanceScale
                )

                let expandedImage = try await engine.expand(request)

                let plateID = UUID().uuidString
                let record = ExpandedPlateRecord(
                    id: plateID,
                    createdAt: Date(),
                    backend: backend,
                    prompt: prompt,
                    seed: seed,
                    canvasWidth: expandedImage.width,
                    canvasHeight: expandedImage.height,
                    activeRectNorm: activeRect,
                    referenceBorderRGB: refBorderRGB
                )
                try PlateCache.shared.save(image: expandedImage, record: record)
                self.applySavedRecord(record)
            } catch {
                self.updateParametersSafely { setAPI, _ in
                    setAPI.setStringParameterValue("Error: \(error.localizedDescription)", toParameter: SceneExpandParamID.statusText.rawValue)
                }
            }
        }
    }

    private func applySavedRecord(_ record: ExpandedPlateRecord) {
        let rectJSON = (try? String(data: JSONEncoder().encode(record.activeRectNorm), encoding: .utf8)) ?? ""
        let rgbJSON = (try? String(data: JSONEncoder().encode(record.referenceBorderRGB), encoding: .utf8)) ?? ""

        updateParametersSafely { setAPI, _ in
            setAPI.setStringParameterValue(record.id, toParameter: SceneExpandParamID.hiddenPlateID.rawValue)
            setAPI.setIntValue(Int32(record.seed % UInt64(Int32.max)), toParameter: SceneExpandParamID.hiddenSeed.rawValue, at: .zero)
            setAPI.setStringParameterValue(rectJSON, toParameter: SceneExpandParamID.hiddenActiveRect.rawValue)
            setAPI.setStringParameterValue(rgbJSON, toParameter: SceneExpandParamID.hiddenRefBorderRGB.rawValue)
            setAPI.setStringParameterValue("Ready (\(record.backend.displayName) · Seed \(record.seed))", toParameter: SceneExpandParamID.statusText.rawValue)
        }
    }

    /// Safely mutates FxPlug parameters from async tasks or remote UI callbacks
    /// wrapped in `FxCustomParameterActionAPI_v4.startAction` / `endAction`.
    private func updateParametersSafely(
        _ work: @escaping (FxParameterSettingAPI_v5, FxParameterRetrievalAPI_v6) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let actionAPI = self.apiManager.api(for: FxCustomParameterActionAPI_v4.self) as? FxCustomParameterActionAPI_v4,
                  let setAPI = self.apiManager.api(for: FxParameterSettingAPI_v5.self) as? FxParameterSettingAPI_v5,
                  let getAPI = self.apiManager.api(for: FxParameterRetrievalAPI_v6.self) as? FxParameterRetrievalAPI_v6 else {
                return
            }
            actionAPI.startAction(self)
            work(setAPI, getAPI)
            actionAPI.endAction(self)
        }
    }
}
