#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @testable import PostHog
    import Testing
    import UIKit

    /// A prewarmed mirror, a window, and an SDK whose replay config the integration reads. Its recording is stopped, so
    /// its own capture loop stays out of the way.
    @MainActor
    struct GPUCaptureFixture {
        let mirror: PostHogGPUMirrorCapture
        let window: UIWindow
        let sut: PostHogSDK
        let integration: PostHogReplayIntegration
        var config: PostHogSessionReplayConfig { sut.config.sessionReplayConfig }
        var mask: PostHogInlineMask { mirror.inlineMask }

        func close() {
            window.rootViewController = nil
            window.isHidden = true
            sut.close()
        }
    }

    /// Fixtures shared by the GPU capture suites.
    @MainActor
    protocol GPUCaptureTesting {}

    extension GPUCaptureTesting {
        #if GPU_MASK_BENCHMARKS
            nonisolated static var benchmarksEnabled: Bool { true }
        #else
            nonisolated static var benchmarksEnabled: Bool { false }
        #endif

        static func isMagenta(_ pixel: RGBA) -> Bool {
            pixel.red > 200 && pixel.green < 60 && pixel.blue > 200
        }

        /// Magenta of any brightness, a dark magenta included.
        static func isMagentaHue(_ pixel: RGBA) -> Bool {
            Int(pixel.red) - Int(pixel.green) > 40 && Int(pixel.blue) - Int(pixel.green) > 40
        }

        static func isStar(_ pixel: RGBA) -> Bool {
            pixel.red < 80 && pixel.green < 80 && pixel.blue > 180
        }

        static func isBlack(_ pixel: RGBA) -> Bool {
            pixel.red < 20 && pixel.green < 20 && pixel.blue < 20 && pixel.alpha > 230
        }

        /// Starts a capture behind a held encode queue, lets its first turn queue the encode, then backgrounds the app, so
        /// the drain skips the queued encode. `lifecycle` must be the publisher the integration installed with.
        func startCaptureThenBackground(_ lifecycle: MockApplicationLifecyclePublisher, startCapture: () -> Bool) async {
            PostHogReplayIntegration.gpuEncodeQueueForTesting.async { Thread.sleep(forTimeInterval: 0.5) }
            #expect(startCapture())
            await withCheckedContinuation { continuation in
                PostHogGPUMirrorCapture.onNextRunLoopTurn { continuation.resume() }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            lifecycle.simulateAppDidEnterBackground()
        }

        /// `freeze`, waits for off-main backing-store prep, then materializes the frame's layers on main, for a test
        /// that reads them or encodes directly.
        func freezeAndMaterialize(_ frame: PostHogGPUMirrorCapture.Frame) {
            frame.freeze()
            PostHogReplayIntegration.gpuEncodeQueueForTesting.sync {}
            _ = frame.materializeIfNeeded()
        }

        func makeFixture(window: UIWindow? = nil, gpu: Bool = true) async throws -> GPUCaptureFixture {
            let mirror = try makeMirror()
            let window = window ?? makeWindow()
            let (sut, integration, _) = try makeScreenshotReplaySut { $0.captureMethod = gpu ? .gpu : .standard }
            sut.stopSessionRecording()
            await prewarm(mirror, for: window)
            return GPUCaptureFixture(mirror: mirror, window: window, sut: sut, integration: integration)
        }

        func capture(_ fixture: GPUCaptureFixture, scale: CGFloat = 1) async throws -> PostHogReplayIntegration.MaskCaptureForTesting {
            fixture.window.layoutIfNeeded()
            // Displays freshly added views, as the app's own commit would have before a capture.
            CATransaction.flush()
            let result = await withCheckedContinuation { continuation in
                fixture.integration.gpuPathCaptureForTesting(window: fixture.window, mirror: fixture.mirror, scale: scale) {
                    continuation.resume(returning: $0)
                }
            }
            return try #require(result)
        }

        /// Masked text draws as `*` in `color` (nil for the text's own), and the first frame (bars) must leak nothing either,
        /// unless `checkingFirstFrame` is off.
        func captureStars(_ fixture: GPUCaptureFixture, color: UIColor? = .blue, checkingFirstFrame: Bool = true,
                          keeping noCapture: [UIView] = []) async throws -> PostHogReplayIntegration.MaskCaptureForTesting
        {
            PostHogInlineMask.textColorForTesting = color
            defer { PostHogInlineMask.textColorForTesting = nil }
            let first = try await capture(fixture)
            if checkingFirstFrame { try expectFullyMasked(first, keeping: noCapture) }
            fixture.mask.waitForTextDrawsForTesting()
            return try await capture(fixture)
        }

        /// No magenta left and no region left to the rect pass but those of `noCapture`, views that are `ph-no-capture` or
        /// under one: inline masking covered everything else.
        @discardableResult
        func expectFullyMasked(_ result: PostHogReplayIntegration.MaskCaptureForTesting, keeping noCapture: [UIView] = [],
                               sourceLocation: SourceLocation = #_sourceLocation) throws -> Pixels
        {
            let pixels = try Pixels(result.image)
            #expect(pixels.count(where: Self.isMagenta) == 0, "source pixels left", sourceLocation: sourceLocation)
            let kept = noCapture.map { $0.toPresentationRect($0.window, outsets: $0.drawnOutsets) }
            #expect(result.rectRegions == kept, "regions left to the rect pass", sourceLocation: sourceLocation)
            return pixels
        }

        func checkerboard(_ size: CGSize, cell: CGFloat = 4) throws -> UIImage {
            try #require(PostHogGraphicsImageRenderer(size: size, scale: 1).image { context in
                for y in stride(from: 0, to: size.height, by: cell) {
                    for x in stride(from: 0, to: size.width, by: cell) {
                        context.setFillColor((Int(x / cell + y / cell) % 2 == 0 ? UIColor.magenta : UIColor.black).cgColor)
                        context.fill(CGRect(x: x, y: y, width: cell, height: cell))
                    }
                }
            })
        }

        static func median(_ values: [Double]) -> Double {
            values.sorted()[values.count / 2]
        }

        func makeMirror() throws -> PostHogGPUMirrorCapture {
            // Its own instance per test, so no renderer or frame carries over between tests.
            let mirror = try #require(PostHogGPUMirrorCapture(), "the simulator has no Metal device")
            // The 1ms production budget lets a slow runner leave a second text view unread on the first capture.
            mirror.inlineMask.textBudget = .infinity
            return mirror
        }

        func makeWindow(frame: CGRect = CGRect(x: 0, y: 0, width: 200, height: 300), background: UIColor = .white) -> UIWindow {
            let window = UIWindow(frame: frame)
            window.backgroundColor = background
            // Shown without becoming key, so the SDK's own capture loop never picks it up.
            window.isHidden = false
            return window
        }

        func prewarm(_ mirror: PostHogGPUMirrorCapture, for window: UIWindow, scale: CGFloat = 1) async {
            await withCheckedContinuation { continuation in
                mirror.prewarm(size: window.bounds.size, scale: scale) { continuation.resume() }
            }
        }

        func noCaptureView(_ frame: CGRect, color: UIColor = .magenta) -> UIView {
            let view = UIView(frame: frame)
            view.backgroundColor = color
            view.accessibilityIdentifier = "ph-no-capture"
            return view
        }

        /// Magenta layer contents: drawn content, which a mask has to remove, unlike a background colour.
        func magentaContents(_ size: CGSize) throws -> CGImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return try #require(UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.magenta.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }.cgImage)
        }
    }
#endif
