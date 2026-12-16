// Sources/MomusCapture/ImageEncoder.swift
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Ultra-low-memory pixel buffer and CGImage encoder.
/// Uses direct `CGDataProvider` + `ImageIO` (`CGImageDestination`) inside `autoreleasepool`
/// without creating a `CIContext` or retaining GPU caches across frames.
enum ImageEncoder {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    struct EncodedImage: Sendable {
        let data: Data
        let width: Int
        let height: Int
    }

    /// Encodes a `kCVPixelFormatType_32BGRA` `CVPixelBuffer` directly to JPEG without copying pixel data
    /// or initializing `CIContext`.
    static func encodeJPEG(from pixelBuffer: CVPixelBuffer, quality: Double) -> EncodedImage? {
        autoreleasepool {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            guard width > 0, height > 0 else { return nil }

            let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            guard lockResult == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                return nil
            }
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let totalBytes = bytesPerRow * height
            guard totalBytes > 0 else { return nil }

            // Zero-copy provider valid for the duration of this locked scope.
            guard let provider = CGDataProvider(
                dataInfo: nil,
                data: baseAddress,
                size: totalBytes,
                releaseData: { _, _, _ in }
            ) else {
                return nil
            }

            // BGRA little-endian; skip alpha channel for fast, warning-free JPEG encoding.
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )

            guard let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: sRGBColorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ) else {
                return nil
            }

            guard let data = encodeJPEG(from: cgImage, quality: quality) else {
                return nil
            }
            return EncodedImage(data: data, width: width, height: height)
        }
    }

    /// Encodes a `kCVPixelFormatType_32BGRA` `CVPixelBuffer` directly to lossless PNG (preserving alpha).
    static func encodePNG(from pixelBuffer: CVPixelBuffer) -> EncodedImage? {
        autoreleasepool {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            guard width > 0, height > 0 else { return nil }

            let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            guard lockResult == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                return nil
            }
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let totalBytes = bytesPerRow * height
            guard totalBytes > 0 else { return nil }

            guard let provider = CGDataProvider(
                dataInfo: nil,
                data: baseAddress,
                size: totalBytes,
                releaseData: { _, _, _ in }
            ) else {
                return nil
            }

            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )

            guard let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: sRGBColorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ) else {
                return nil
            }

            guard let data = encodePNG(from: cgImage) else {
                return nil
            }
            return EncodedImage(data: data, width: width, height: height)
        }
    }

    static func encodeJPEG(from cgImage: CGImage, quality: Double) -> Data? {
        autoreleasepool {
            let clamped = StreamSettings.clampQuality(quality)
            let mutableData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                mutableData as CFMutableData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: clamped
            ]
            CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                return nil
            }
            return mutableData as Data
        }
    }

    static func encodePNG(from cgImage: CGImage) -> Data? {
        autoreleasepool {
            let mutableData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                mutableData as CFMutableData,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            CGImageDestinationAddImage(destination, cgImage, nil)
            guard CGImageDestinationFinalize(destination) else {
                return nil
            }
            return mutableData as Data
        }
    }

    /// Reads image dimensions from encoded JPEG/PNG headers without decoding full pixel buffers.
    static func imageDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    /// Re-encodes / downscales a JPEG/PNG buffer (e.g., from `simctl io screenshot`) to fit `maxWidth`
    /// while preserving aspect ratio and low memory footprint.
    static func fitJPEG(from imageData: Data, maxWidth: Int, quality: Double) -> EncodedImage? {
        autoreleasepool {
            guard let dims = imageDimensions(from: imageData) else {
                return nil
            }
            // Fast path: already fits within maxWidth and is already JPEG (FF D8)
            let isJPEG = imageData.count >= 2 && imageData[0] == 0xFF && imageData[1] == 0xD8
            if isJPEG && dims.width <= maxWidth && quality >= 0.72 {
                return EncodedImage(data: imageData, width: dims.width, height: dims.height)
            }

            guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
                return nil
            }

            let targetWidth = min(dims.width, maxWidth)
            let scale = Double(targetWidth) / Double(dims.width)
            let targetHeight = max(2, Int((Double(dims.height) * scale).rounded()))
            let maxPixel = max(targetWidth, targetHeight)

            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: false,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary),
                  let jpeg = encodeJPEG(from: cgImage, quality: quality) else {
                return nil
            }
            return EncodedImage(data: jpeg, width: cgImage.width, height: cgImage.height)
        }
    }

    /// Computes output capture dimensions capped by `maxWidth`, preserving aspect ratio and ensuring even sizes.
    static func scaledDimensions(
        windowBounds: CGRect,
        scaleFactor: CGFloat,
        maxWidth: Int
    ) -> (width: Int, height: Int) {
        let rawW = max(2.0, Double(windowBounds.width * scaleFactor))
        let rawH = max(2.0, Double(windowBounds.height * scaleFactor))
        let capW = Double(StreamSettings.clampMaxWidth(maxWidth))

        let factor = rawW > capW ? (capW / rawW) : 1.0
        var w = max(2, Int((rawW * factor).rounded()))
        var h = max(2, Int((rawH * factor).rounded()))
        // Keep even pixel dimensions for clean Video/ScreenCaptureKit alignment
        if w % 2 != 0 { w = max(2, w - 1) }
        if h % 2 != 0 { h = max(2, h - 1) }
        return (w, h)
    }
}
