import Foundation
import simd

/// Stable FxPlug 4 parameter IDs (must stay within 1...9998 and never change once shipped).
public enum SceneExpandParamID: UInt32 {
    // AI Engine & Actions
    case backend            = 100
    case prompt             = 101
    case expandButton       = 102
    case regenerateButton   = 103
    case openStudioButton   = 104
    case clearPlateButton   = 105
    case statusText         = 106

    // Framing Subgroup
    case framingGroup       = 200
    case verticalOffset     = 201
    case horizontalOffset   = 202
    case sourceScale        = 203
    case autoDetectBars     = 204

    // Realism & Seam Blend Subgroup
    case blendGroup         = 300
    case seamFeather        = 301
    case exposureMatch      = 302
    case colorMatch         = 303
    case grainAmount        = 304
    case expandedBlur       = 305

    // Diagnostics Subgroup
    case diagnosticsGroup   = 400
    case showSeamGuide      = 401

    // Hidden Persistent State (stored per clip inside the FCP project)
    case hiddenPlateID      = 900
    case hiddenSeed         = 901
    case hiddenActiveRect   = 902
    case hiddenRefBorderRGB = 903
}

/// Snapshot of parameter values serialized by `pluginState(_:at:quality:)`
/// and consumed safely on concurrent GPU threads during `renderDestinationImage(...)`.
public struct SceneExpandRenderState: Codable, Sendable {
    public var plateID: String
    public var verticalOffset: Float
    public var horizontalOffset: Float
    public var sourceScale: Float
    public var seamFeather: Float
    public var exposureMatch: Float
    public var colorMatch: Float
    public var grainAmount: Float
    public var expandedBlur: Float
    public var showSeamGuide: Bool
    public var activeRect: ExpandedPlateRecord.NormalizedRect
    public var referenceBorderRGB: [Float]
    public var frameTimeSeconds: Float

    public func makeUniforms(
        tileOriginX: UInt32,
        tileOriginY: UInt32,
        fullWidth: UInt32,
        fullHeight: UInt32,
        srcOriginX: UInt32,
        srcOriginY: UInt32
    ) -> SceneExpandUniforms {
        let refRGB: SIMD4<Float>
        if referenceBorderRGB.count >= 3 {
            refRGB = SIMD4<Float>(referenceBorderRGB[0], referenceBorderRGB[1], referenceBorderRGB[2], 1.0)
        } else {
            refRGB = SIMD4<Float>(0.5, 0.5, 0.5, 0.0)
        }

        return SceneExpandUniforms(
            activeRect: SIMD4<Float>(activeRect.minX, activeRect.minY, activeRect.maxX, activeRect.maxY),
            videoOffset: SIMD2<Float>(horizontalOffset, verticalOffset),
            videoScale: max(0.25, sourceScale),
            seamFeather: max(0.0, seamFeather),
            exposureMatch: exposureMatch,
            colorMatch: colorMatch,
            grainAmount: grainAmount,
            expandedBlur: expandedBlur,
            referenceBorderRGB: refRGB,
            plateOffset: SIMD2<Float>(0, 0),
            plateRotation: 0,
            frameTimeSeconds: frameTimeSeconds,
            hasExpandedPlate: plateID.isEmpty ? 0 : 1,
            showSeamGuide: showSeamGuide ? 1 : 0,
            tileOriginX: tileOriginX,
            tileOriginY: tileOriginY,
            fullWidth: fullWidth,
            fullHeight: fullHeight,
            srcOriginX: srcOriginX,
            srcOriginY: srcOriginY
        )
    }
}
