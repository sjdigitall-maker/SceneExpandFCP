import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import IOSurface
import UniformTypeIdentifiers

/// Utilities for converting FxPlug IOSurfaces to CGImages, automatically detecting
/// letterbox/pillarbox bars on a 9:16 canvas, generating outpaint masks, and encoding PNGs.
public enum FrameUtilities {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Converts an FxPlug `IOSurface` into an upright `CGImage`.
    public static func cgImage(from ioSurface: IOSurfaceRef) -> CGImage? {
        let ciImage = CIImage(ioSurface: ioSurface)
        return ciContext.createCGImage(ciImage, from: ciImage.extent)
    }

    /// Detects the active non-black / non-transparent video rectangle inside a canvas
    /// (for example, a 16:9 clip centered inside a 9:16 Final Cut Pro project).
    /// Returns normalized [0..1] top-left coordinates.
    public static func detectActiveVideoRect(
        in image: CGImage,
        lumaThreshold: UInt8 = 6,
        alphaThreshold: UInt8 = 10
    ) -> ExpandedPlateRecord.NormalizedRect {
        let width = image.width
        let height = image.height
        guard width > 16, height > 16 else { return .full }

        // Downsample to <= 360px on the long side for near-instant border detection.
        let scale = min(1.0, 360.0 / Double(max(width, height)))
        let sw = max(16, Int(Double(width) * scale))
        let sh = max(16, Int(Double(height) * scale))

        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: sw,
            height: sh,
            bitsPerComponent: 8,
            bytesPerRow: sw * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .full
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sw, height: sh))

        func isActivePixel(x: Int, y: Int) -> Bool {
            let idx = (y * sw + x) * 4
            let a = rgba[idx + 3]
            if a < alphaThreshold { return false }
            let r = rgba[idx]
            let g = rgba[idx + 1]
            let b = rgba[idx + 2]
            return r > lumaThreshold || g > lumaThreshold || b > lumaThreshold
        }

        // A row/column is considered active if at least 2% of its pixels are non-black.
        let minActivePerRow = max(2, sw / 50)
        let minActivePerCol = max(2, sh / 50)

        var minY = 0
        while minY < sh {
            var count = 0
            for x in 0..<sw where isActivePixel(x: x, y: minY) { count += 1 }
            if count >= minActivePerRow { break }
            minY += 1
        }

        var maxY = sh - 1
        while maxY > minY {
            var count = 0
            for x in 0..<sw where isActivePixel(x: x, y: maxY) { count += 1 }
            if count >= minActivePerRow { break }
            maxY -= 1
        }

        var minX = 0
        while minX < sw {
            var count = 0
            for y in minY...maxY where isActivePixel(x: minX, y: y) { count += 1 }
            if count >= minActivePerCol { break }
            minX += 1
        }

        var maxX = sw - 1
        while maxX > minX {
            var count = 0
            for y in minY...maxY where isActivePixel(x: maxX, y: y) { count += 1 }
            if count >= minActivePerCol { break }
            maxX -= 1
        }

        guard maxX > minX + 4, maxY > minY + 4 else {
            return .full
        }

        // Inset slightly (1 pixel at analysis res) to avoid dark anti-aliased edge halos.
        let padX = 1.0 / Float(sw)
        let padY = 1.0 / Float(sh)
        return ExpandedPlateRecord.NormalizedRect(
            minX: min(max(Float(minX) / Float(sw) + padX, 0), 0.95),
            minY: min(max(Float(minY) / Float(sh) + padY, 0), 0.95),
            maxX: max(min(Float(maxX + 1) / Float(sw) - padX, 1), 0.05),
            maxY: max(min(Float(maxY + 1) / Float(sh) - padY, 1), 0.05)
        )
    }

    /// Computes the average RGB along the active video border strips (in [0..1])
    /// to anchor live exposure/color matching during playback.
    public static func sampleReferenceBorderRGB(
        in image: CGImage,
        activeRect: ExpandedPlateRecord.NormalizedRect
    ) -> [Float] {
        let w = min(image.width, 360)
        let h = min(image.height, 640)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return [0.5, 0.5, 0.5]
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let x0 = max(0, min(w - 1, Int(activeRect.minX * Float(w)) + 2))
        let x1 = max(x0, min(w - 1, Int(activeRect.maxX * Float(w)) - 2))
        let y0 = max(0, min(h - 1, Int(activeRect.minY * Float(h)) + 2))
        let y1 = max(y0, min(h - 1, Int(activeRect.maxY * Float(h)) - 2))

        var rSum = 0.0, gSum = 0.0, bSum = 0.0
        var count = 0.0

        func accum(x: Int, y: Int) {
            let i = (y * w + x) * 4
            rSum += Double(rgba[i]) / 255.0
            gSum += Double(rgba[i + 1]) / 255.0
            bSum += Double(rgba[i + 2]) / 255.0
            count += 1.0
        }

        for x in stride(from: x0, through: x1, by: max(1, (x1 - x0) / 64)) {
            accum(x: x, y: y0)
            accum(x: x, y: y1)
        }
        for y in stride(from: y0, through: y1, by: max(1, (y1 - y0) / 64)) {
            accum(x: x0, y: y)
            accum(x: x1, y: y)
        }

        guard count > 0 else { return [0.5, 0.5, 0.5] }
        return [Float(rSum / count), Float(gSum / count), Float(bSum / count)]
    }

    /// Generates an 8-bit grayscale outpainting mask where WHITE (255) = regions to generate
    /// and BLACK (0) = original live video to preserve.
    public static func createOutpaintMask(
        width: Int,
        height: Int,
        activeRect: ExpandedPlateRecord.NormalizedRect,
        overlapPixels: Int = 6
    ) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        // Fill entire canvas white (expand everywhere outside active video).
        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Paint active video region black (preserve), inset slightly by overlapPixels
        // so the diffusion model blends cleanly into the border.
        // Note: CoreGraphics has bottom-left origin; activeRect is top-left normalized.
        let x = CGFloat(activeRect.minX) * CGFloat(width) + CGFloat(overlapPixels)
        let w = max(1, CGFloat(activeRect.maxX - activeRect.minX) * CGFloat(width) - CGFloat(overlapPixels * 2))
        let topY = CGFloat(activeRect.minY) * CGFloat(height) + CGFloat(overlapPixels)
        let h = max(1, CGFloat(activeRect.maxY - activeRect.minY) * CGFloat(height) - CGFloat(overlapPixels * 2))
        let cgY = CGFloat(height) - topY - h

        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: x, y: cgY, width: w, height: h))
        return ctx.makeImage()
    }

    /// Encodes a `CGImage` to PNG `Data`.
    public static func pngData(from image: CGImage) -> Data? {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    /// Decodes PNG/JPEG `Data` into a `CGImage`.
    public static func cgImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Resizes a `CGImage` to exact target dimensions using high-quality interpolation.
    public static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        if image.width == width && image.height == height { return image }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
