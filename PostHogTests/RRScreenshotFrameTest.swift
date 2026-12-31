//
//  RRScreenshotFrameTest.swift
//  PostHogTests
//

import Foundation
@testable import PostHog
import Testing
#if os(iOS)
    import UIKit
#endif

@Suite("RRScreenshotFrame Tests")
struct RRScreenshotFrameTest {
    // A tiny base64 data URL as produced by `UIImage.toBase64()`.
    static let base64Image = "data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/"

    static func makeWireframe() -> RRScreenshotFrame {
        let wireframe = RRScreenshotFrame()
        wireframe.id = 42
        wireframe.posX = 16
        wireframe.posY = 120
        wireframe.width = 343
        wireframe.height = 44
        return wireframe
    }

    @Suite("toDict")
    struct ToDictTests {
        @Test("only produces the required geometry keys when nothing else is set")
        func onlyRequiredKeysWhenNothingSet() {
            let dict = RRScreenshotFrame().toDict()

            #expect(Set(dict.keys) == ["id", "x", "y", "width", "height"])
            #expect(dict["id"] as? Int == 0)
            #expect(dict["x"] as? Int == 0)
            #expect(dict["y"] as? Int == 0)
            #expect(dict["width"] as? Int == 0)
            #expect(dict["height"] as? Int == 0)
        }

        @Test("always includes the required geometry keys with their values")
        func includesRequiredKeys() {
            let dict = RRScreenshotFrameTest.makeWireframe().toDict()

            #expect(dict["id"] as? Int == 42)
            #expect(dict["x"] as? Int == 16)
            #expect(dict["y"] as? Int == 120)
            #expect(dict["width"] as? Int == 343)
            #expect(dict["height"] as? Int == 44)
            #expect(dict.count == 5)
        }

        @Test("a single optional field only produces its own key", arguments: [
            ("type", { (w: RRScreenshotFrame) in w.type = "screenshot" }, "screenshot"),
            ("base64", { (w: RRScreenshotFrame) in w.base64 = RRScreenshotFrameTest.base64Image }, RRScreenshotFrameTest.base64Image),
        ])
        func singleFieldOnlyProducesItsOwnKey(key: String, set: (RRScreenshotFrame) -> Void, expected: String) {
            let wireframe = RRScreenshotFrame()
            set(wireframe)

            let dict = wireframe.toDict()

            #expect(Set(dict.keys) == ["id", "x", "y", "width", "height", key])
            #expect(dict[key].map { String(describing: $0) } == expected)
            #expect(dict["id"] as? Int == 0)
        }

        @Test("includes the screenshot type and image")
        func includesScreenshotFields() {
            let wireframe = RRScreenshotFrameTest.makeWireframe()
            wireframe.type = "screenshot"
            wireframe.base64 = RRScreenshotFrameTest.base64Image

            let dict = wireframe.toDict()

            #expect(Set(dict.keys) == ["id", "x", "y", "width", "height", "type", "base64"])
            #expect(dict["type"] as? String == "screenshot")
            #expect(dict["base64"] as? String == RRScreenshotFrameTest.base64Image)
            #expect(!dict.values.contains { $0 is NSNull })
        }
    }

    #if os(iOS)
        @Suite("maskImage")
        struct MaskImageTests {
            @Test("fills every pixel of a mask rect, including its corners")
            func fillsCorners() throws {
                let white = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { ctx in
                    UIColor.white.setFill()
                    ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
                }
                let rect = CGRect(x: 20, y: 20, width: 60, height: 40)

                let masked = try #require(RRScreenshotFrame.maskImage(white, maskableWidgets: [rect]))

                for corner in [CGPoint(x: 20, y: 20), CGPoint(x: 79, y: 20), CGPoint(x: 20, y: 59), CGPoint(x: 79, y: 59)] {
                    #expect(Self.red(of: masked, at: corner) == 0, "corner \(corner) is not masked")
                }
                for outside in [CGPoint(x: 19, y: 20), CGPoint(x: 80, y: 59), CGPoint(x: 20, y: 19), CGPoint(x: 79, y: 60)] {
                    #expect(Self.red(of: masked, at: outside) == 255, "mask spilled outside its rect at \(outside)")
                }
            }

            @Test("masks the whole image for a rect that isn't finite, or that scaling to pixels overflows",
                  arguments: [CGRect(x: -CGFloat.greatestFiniteMagnitude / 2, y: -CGFloat.greatestFiniteMagnitude / 2,
                                     width: .greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                              CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 100), CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100)], [1, 3] as [CGFloat])
            func masksEverythingForUnboundedRect(rect: CGRect, scale: CGFloat) throws {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 3
                let white = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100), format: format).image { ctx in
                    UIColor.white.setFill()
                    ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
                }

                let masked = try #require(RRScreenshotFrame.maskImage(white, maskableWidgets: [rect], pixelScale: scale))

                let last = 100 * scale - 1
                for point in [CGPoint(x: 0, y: 0), CGPoint(x: last, y: 0), CGPoint(x: 50 * scale, y: 50 * scale), CGPoint(x: last, y: last)] {
                    #expect(Self.red(of: masked, at: point) == 0, "\(point) is not masked")
                }
            }

            /// Red channel of the pixel at `point`, read by drawing the image into a 1x1 bitmap.
            private static func red(of image: UIImage, at point: CGPoint) -> UInt8? {
                guard let cgImage = image.cgImage else { return nil }
                var pixel = [UInt8](repeating: 0, count: 4)
                guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return nil }
                // CGContext's origin is bottom-left: shift so the target pixel lands on (0, 0).
                context.draw(cgImage, in: CGRect(x: -point.x, y: point.y - CGFloat(cgImage.height) + 1,
                                                 width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)))
                return pixel[0]
            }
        }
    #endif
}

#if os(iOS)
    @Suite("maskImage in one pass")
    struct RRScreenshotFrameOnePassMaskTest {
        private static let size = CGSize(width: 200, height: 300)
        /// Fractional origins and sizes, one thinner than a native pixel, one overlapping another, one past the edge.
        private static let masks = [
            CGRect(x: 10.3, y: 20.7, width: 33.4, height: 17.15),
            CGRect(x: 100.1, y: 150.55, width: 0.2, height: 40.2),
            CGRect(x: 150.66, y: 5.2, width: 41.9, height: 80.33),
            CGRect(x: 30.5, y: 30.25, width: 20.125, height: 50.6),
            CGRect(x: 190.5, y: 290.2, width: 20, height: 20),
        ]
        /// Native scales, one non-integer.
        private static let scales: [CGFloat] = [2, 2.5, 3]
        /// Upload scales: integer and non-integer downsampling ratios, down to and past the `screenshotScale` floor (0.1
        /// of native, so 0.2 at 2x), and at or above native scale.
        private static let pixelScales: [CGFloat] = [0.2, 0.3, 0.5, 1, 1.5, 2, 3]

        struct Bitmap: Equatable {
            let width: Int
            let height: Int
            let rgba: [UInt8]

            init(_ image: CGImage) throws {
                width = image.width
                height = image.height
                var rgba = [UInt8](repeating: 0, count: width * height * 4)
                let context = try #require(CGContext(
                    data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                self.rgba = rgba
            }

            func pixel(_ index: Int) -> ArraySlice<UInt8> {
                rgba[index * 4 ..< index * 4 + 4]
            }
        }

        /// High-contrast noise. `secretSeed` re-rolls only the native pixels that any mask touches.
        static func noise(
            scale: CGFloat, seed: UInt64, secretSeed: UInt64? = nil, displayP3: Bool = false, size: CGSize = size
        ) throws -> UIImage {
            let width = Int(size.width * scale), height = Int(size.height * scale)
            var state = seed
            var secretState = secretSeed ?? 0
            func next(_ s: inout UInt64) -> UInt8 {
                s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return UInt8(truncatingIfNeeded: s >> 56) & 0x80 == 0 ? 0 : 255
            }
            let touched = masks.map { $0.applying(CGAffineTransform(scaleX: scale, y: scale)).integral }
            var rgba = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let i = (y * width + x) * 4
                    let secret = secretSeed != nil && touched.contains { $0.contains(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)) }
                    for c in 0 ..< 3 {
                        let value = next(&state)
                        rgba[i + c] = secret ? next(&secretState) : value
                    }
                }
            }
            let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
            let space = try #require(displayP3 ? CGColorSpace(name: CGColorSpace.displayP3) : CGColorSpaceCreateDeviceRGB())
            let cgImage = try #require(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
        }

        static func masked(_ image: UIImage, pixelScale: CGFloat) throws -> Bitmap {
            try Bitmap(#require(RRScreenshotFrame.maskImage(image, maskableWidgets: masks, pixelScale: pixelScale)?.cgImage))
        }

        /// Output pixels whose area meets any native pixel a mask touches.
        static func covered(_ output: Bitmap, scale: CGFloat) -> Set<Int> {
            // Native pixels to output pixels, from the bitmap sizes so native scale maps exactly.
            let kx = CGFloat(output.width) / (size.width * scale).rounded(.down)
            let ky = CGFloat(output.height) / (size.height * scale).rounded(.down)
            // Absorbs float error, so an edge that lands on a pixel boundary doesn't claim the next pixel.
            let slack: CGFloat = 1e-6
            var covered = Set<Int>()
            for mask in masks {
                let native = mask.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
                let minX = max(0, Int((native.minX * kx + slack).rounded(.down)))
                let minY = max(0, Int((native.minY * ky + slack).rounded(.down)))
                let maxX = min(output.width, Int((native.maxX * kx - slack).rounded(.up)))
                let maxY = min(output.height, Int((native.maxY * ky - slack).rounded(.up)))
                for y in minY ..< max(minY, maxY) {
                    for x in minX ..< max(minX, maxX) {
                        covered.insert(y * output.width + x)
                    }
                }
            }
            return covered
        }

        @Test("every output pixel a mask touches is opaque black", arguments: scales, pixelScales)
        func coveredPixelsAreBlack(scale: CGFloat, pixelScale: CGFloat) throws {
            let output = try Self.masked(Self.noise(scale: scale, seed: 1), pixelScale: pixelScale)
            let covered = Self.covered(output, scale: scale)
            try #require(!covered.isEmpty)
            let leaks = covered.filter { output.pixel($0) != [0, 0, 0, 255] }
            #expect(leaks.isEmpty, "\(leaks.count) of \(covered.count) masked pixels are not black")
        }

        @Test("nothing under a mask reaches any output pixel", arguments: scales, pixelScales)
        func maskedContentHasNoEffect(scale: CGFloat, pixelScale: CGFloat) throws {
            let first = try Self.masked(Self.noise(scale: scale, seed: 7, secretSeed: 11), pixelScale: pixelScale)
            let second = try Self.masked(Self.noise(scale: scale, seed: 7, secretSeed: 99), pixelScale: pixelScale)
            #expect(first == second)
        }

        @Test("a Display P3 screenshot hides what's under its masks", arguments: scales, pixelScales)
        func displayP3HidesMaskedContent(scale: CGFloat, pixelScale: CGFloat) throws {
            let first = try Self.masked(Self.noise(scale: scale, seed: 7, secretSeed: 11, displayP3: true), pixelScale: pixelScale)
            let second = try Self.masked(Self.noise(scale: scale, seed: 7, secretSeed: 99, displayP3: true), pixelScale: pixelScale)
            #expect(first == second)
            let leaks = Self.covered(first, scale: scale).filter { first.pixel($0) != [0, 0, 0, 255] }
            #expect(leaks.isEmpty, "\(leaks.count) masked pixels are not black")
        }

        @Test("a full-screen 3x screenshot at the default upload scale hides what's under its masks")
        func fullScreenHidesMaskedContent() throws {
            let screen = CGSize(width: 390, height: 844)
            let first = try Self.masked(Self.noise(scale: 3, seed: 7, secretSeed: 11, size: screen), pixelScale: 1)
            let second = try Self.masked(Self.noise(scale: 3, seed: 7, secretSeed: 99, size: screen), pixelScale: 1)
            #expect(first == second)
        }

        /// The same picture stored turned a quarter turn, as a camera image would be.
        static func rotated(_ image: UIImage) throws -> UIImage {
            let cgImage = try #require(image.cgImage)
            let context = try #require(CGContext(
                data: nil, width: cgImage.height, height: cgImage.width, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.interpolationQuality = .none
            context.translateBy(x: CGFloat(cgImage.height), y: 0)
            context.rotate(by: .pi / 2)
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            return try UIImage(cgImage: #require(context.makeImage()), scale: image.scale, orientation: .right)
        }

        @Test("a screenshot stored rotated hides what's under its masks", arguments: scales, pixelScales)
        func rotatedHidesMaskedContent(scale: CGFloat, pixelScale: CGFloat) throws {
            let image = try Self.rotated(Self.noise(scale: scale, seed: 7, secretSeed: 11))
            try #require(image.size == Self.size)
            let first = try Self.masked(image, pixelScale: pixelScale)
            let second = try Self.masked(Self.rotated(Self.noise(scale: scale, seed: 7, secretSeed: 99)), pixelScale: pixelScale)
            #expect(first == second)
            let leaks = Self.covered(first, scale: scale).filter { first.pixel($0) != [0, 0, 0, 255] }
            #expect(leaks.isEmpty, "\(leaks.count) masked pixels are not black")
        }

        @Test("pixels away from the masks match the unmasked screenshot", arguments: scales, pixelScales)
        func farPixelsMatchUnmasked(scale: CGFloat, pixelScale: CGFloat) throws {
            let image = try Self.noise(scale: scale, seed: 3)
            let masked = try Self.masked(image, pixelScale: pixelScale)
            let unmasked = try Bitmap(#require(RRScreenshotFrame.unmaskedScreenshot(image, pixelScale: pixelScale).cgImage))
            try #require(masked.width == unmasked.width && masked.height == unmasked.height)
            let covered = Self.covered(masked, scale: scale)
            var compared = 0, differing = 0
            for y in 0 ..< masked.height {
                for x in 0 ..< masked.width {
                    let near = (-2 ... 2).contains { dy in (-2 ... 2).contains { dx in
                        covered.contains((y + dy) * masked.width + (x + dx))
                    } }
                    if near { continue }
                    compared += 1
                    let index = y * masked.width + x
                    if zip(masked.pixel(index), unmasked.pixel(index)).contains(where: { abs(Int($0) - Int($1)) > 2 }) {
                        differing += 1
                    }
                }
            }
            #expect(compared > 0)
            #expect(differing == 0, "\(differing) of \(compared) far pixels differ")
        }
    }
#endif
