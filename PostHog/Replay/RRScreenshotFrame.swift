//
//  RRScreenshotFrame.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 21.03.24.
//

import Foundation
#if os(iOS)
    import UIKit
#endif

class RRScreenshotFrame {
    var id: Int = 0
    var posX: Int = 0
    var posY: Int = 0
    var width: Int = 0
    var height: Int = 0
    var type: String? // screenshot
    #if os(iOS)
        var image: UIImage?
        var maskableWidgets: [CGRect]?
        var screenshotPixelScale: CGFloat = 1
        /// Set by `toDict()` when mask rects were collected but the redacted image could not
        /// be rendered. The caller must drop the frame: the wireframe carries no image, and
        /// the raw screenshot would show masked content.
        private(set) var maskRenderFailed = false
        /// The replay integration's mask generation when this frame was collected.
        var maskingGeneration = 0
    #endif
    var base64: String?

    #if os(iOS)
        private func hasMaskableWidgets() -> Bool {
            guard let maskableWidgets else {
                return false
            }

            return !maskableWidgets.isEmpty
        }

        private func maskImage() -> UIImage? {
            guard hasMaskableWidgets(), let image else {
                return nil
            }
            return RRScreenshotFrame.maskImage(image, maskableWidgets: maskableWidgets ?? [], pixelScale: screenshotPixelScale)
        }

        /// The rect pass, resample and WebP encode as `toDict()` runs them: the image that's encoded, and its base64 (nil
        /// when encoding failed). nil when there's no image, or the rect pass couldn't render.
        func encodeImage() -> (image: UIImage, base64: String?)? {
            guard let image else { return nil }
            let encoded: UIImage
            if hasMaskableWidgets() {
                guard let masked = maskImage() else { return nil }
                encoded = masked
            } else if type == "screenshot" {
                encoded = RRScreenshotFrame.unmaskedScreenshot(image, pixelScale: screenshotPixelScale)
            } else {
                encoded = image
            }
            return (encoded, encoded.toBase64())
        }

        // Shared so tests can redact through the exact production path instead of reimplementing it.
        static func maskImage(_ image: UIImage, maskableWidgets: [CGRect], pixelScale: CGFloat = 1) -> UIImage? {
            guard !maskableWidgets.isEmpty else { return nil }
            return autoreleasepool { paintMasks(maskableWidgets, on: image, pixelScale: pixelScale) }
        }

        /// Nothing to hide, so unlike masking a failed resample can fall back to the native image.
        static func unmaskedScreenshot(_ image: UIImage, pixelScale: CGFloat) -> UIImage {
            autoreleasepool { resample(image, pixelScale: pixelScale) ?? image }
        }

        private static func resample(_ image: UIImage, pixelScale: CGFloat) -> UIImage? {
            // Already at the upload resolution, so resampling would only cost time.
            guard pixelScale < image.scale else { return image }
            return PostHogGraphicsImageRenderer(size: image.size, scale: pixelScale, roundingUp: true).image { context in
                // Nearest-neighbour drops thin glyph stems when downsampling.
                context.interpolationQuality = .medium
                image.draw(at: .zero)
            }
        }

        /// Resamples and masks in one pass, filling every upload pixel that a masked native pixel falls in. That hides
        /// what a mask covers only because `.medium` downsampling reads no native pixel outside an upload pixel's own
        /// area (`.high` and `.default` do; `RRScreenshotFrameOnePassMaskTest` checks it). `.copy` skips the alpha
        /// blend, which on a transparent bitmap gives the same result.
        private static func paintMasks(_ masks: [CGRect], on image: UIImage, pixelScale: CGFloat) -> UIImage? {
            let downsampling = pixelScale < image.scale
            // A native pixel a mask edge only partly covers still holds some of what the mask covers.
            let toNative = downsampling ? nativePixelMapping(of: image) : nil
            return PostHogGraphicsImageRenderer(size: image.size, scale: downsampling ? pixelScale : image.scale, roundingUp: true)
                .image { context in
                    if downsampling {
                        // Nearest-neighbour drops thin glyph stems when downsampling.
                        context.interpolationQuality = .medium
                    }
                    image.draw(at: .zero, blendMode: .copy, alpha: 1)
                    // Whole pixels, so a mask edge that falls mid-pixel can't leave part of it showing.
                    let toPixels = context.userSpaceToDeviceSpaceTransform
                    let toPoints = toPixels.inverted()
                    UIColor.black.setFill()
                    let bounds = CGRect(origin: .zero, size: image.size)
                    for mask in masks where mask.size != .zero {
                        // A view presented at a NaN place measures as a rect so large that scaling it to pixels overflows,
                        // which would paint nothing.
                        let rect = mask.isFinite ? mask.intersection(bounds) : bounds
                        guard !rect.isEmpty else { continue }
                        let covered = toNative.map { rect.applying($0).integral.applying($0.inverted()) } ?? rect
                        UIRectFill(covered.applying(toPixels).integral.applying(toPoints))
                        if rect == bounds { break }
                    }
                }
        }

        /// Points to native pixels: the image's bitmap stretched over its size.
        private static func nativePixelMapping(of image: UIImage) -> CGAffineTransform? {
            guard image.size.width > 0, image.size.height > 0 else { return nil }
            guard let cgImage = image.cgImage else { return CGAffineTransform(scaleX: image.scale, y: image.scale) }
            // A quarter-turn orientation swaps the bitmap's axes against the image's size.
            let turned = [.left, .leftMirrored, .right, .rightMirrored].contains(image.imageOrientation)
            let width = turned ? cgImage.height : cgImage.width, height = turned ? cgImage.width : cgImage.height
            return CGAffineTransform(scaleX: CGFloat(width) / image.size.width, y: CGFloat(height) / image.size.height)
        }
    #endif

    func toDict() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "x": posX,
            "y": posY,
            "width": width,
            "height": height,
        ]

        dict["type"] = type

        #if os(iOS)
            if let image = image {
                if hasMaskableWidgets() {
                    if let maskedImage = maskImage() {
                        base64 = maskedImage.toBase64()
                    } else {
                        // Renderer allocation can fail under memory pressure. Leave base64
                        // unset and let the caller drop the frame — never the raw image.
                        maskRenderFailed = true
                    }
                } else if type == "screenshot" {
                    base64 = RRScreenshotFrame.unmaskedScreenshot(image, pixelScale: screenshotPixelScale).toBase64()
                } else {
                    base64 = image.toBase64()
                }

                self.image = nil
                maskableWidgets = nil
            }
        #endif

        dict["base64"] = base64

        return dict
    }
}
