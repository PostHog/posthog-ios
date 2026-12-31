#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    import IOSurface
    import Metal
    @testable import PostHog
    import QuartzCore
    import SwiftUI
    import Testing
    import UIKit

    private final class GlassBackdropView: UIView {
        override class var layerClass: AnyClass { NSClassFromString("CABackdropLayer") ?? CALayer.self }
    }

    private final class GlassSDFView: UIView {
        override class var layerClass: AnyClass { NSClassFromString("CASDFLayer") ?? CALayer.self }
    }

    private final class GlassShapeView: UIView {
        override class var layerClass: AnyClass { NSClassFromString("CASDFElementLayer") ?? CALayer.self }
    }

    private final class MetalView: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
    }

    /// Fills itself with `color`, redrawing its own contents on each change.
    private final class SwatchView: UIView {
        var color = UIColor.red {
            didSet { setNeedsDisplay() }
        }

        override func draw(_: CGRect) {
            color.setFill()
            UIRectFill(bounds)
        }
    }

    /// Draws white with one or more magenta blocks, redrawing its own backing store in place on each change.
    private final class SlidingSecretView: UIView {
        var secretX: CGFloat = 10 {
            didSet { setNeedsDisplay() }
        }

        var extraSecretX: CGFloat? {
            didSet { setNeedsDisplay() }
        }

        var background = UIColor.white {
            didSet { setNeedsDisplay() }
        }

        override func draw(_: CGRect) {
            background.setFill()
            UIRectFill(bounds)
            UIColor.magenta.setFill()
            UIRectFill(CGRect(x: secretX, y: 10, width: 60, height: 80))
            if let extraSecretX {
                UIRectFill(CGRect(x: extraSecretX, y: 10, width: 40, height: 80))
            }
        }
    }

    /// White, with a green tab near its bottom-right corner, so a frame shows where and which way up its pixels landed.
    private final class CornerTabView: UIView {
        override func draw(_: CGRect) {
            UIColor.white.setFill()
            UIRectFill(bounds)
            UIColor.green.setFill()
            UIRectFill(CGRect(x: 120, y: 70, width: 30, height: 20))
        }
    }

    private final class TransformLayerView: UIView {
        override class var layerClass: AnyClass { CATransformLayer.self }
    }

    /// White, with its left 80 points magenta.
    private final class LeftSecretView: UIView {
        override func draw(_: CGRect) {
            UIColor.white.setFill()
            UIRectFill(bounds)
            UIColor.magenta.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 80, height: bounds.height))
        }
    }

    private final class AppAnimatableLayer: CALayer {
        @objc var progress: CGFloat = 0

        override init() {
            super.init()
        }

        override init(layer: Any) {
            super.init(layer: layer)
            progress = (layer as? AppAnimatableLayer)?.progress ?? 0
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
        }
    }

    private final class AppLayerView: UIView {
        override class var layerClass: AnyClass { AppAnimatableLayer.self }
    }

    /// An app layer with its own designated `init()` and no `init(layer:)`: Core Animation copying it for its
    /// presentation traps.
    private final class TrappingLayer: CALayer {
        var tag: Int

        override init() {
            tag = 1
            super.init()
        }

        required init?(coder: NSCoder) {
            tag = 1
            super.init(coder: coder)
        }
    }

    private final class TrappingView: UIView {
        override class var layerClass: AnyClass { TrappingLayer.self }
    }

    /// Adds `pendingSublayer` to its layer on its next layout.
    private final class SublayerAddingView: UIView {
        var pendingSublayer: CALayer?

        override func layoutSubviews() {
            super.layoutSubviews()
            if let pendingSublayer { layer.addSublayer(pendingSublayer) }
            pendingSublayer = nil
        }
    }

    /// An app-defined layer that runs `onRead` once, the next time its `isHidden` is read.
    private final class ReadObservingLayer: CALayer {
        var onRead: (() -> Void)?

        override init() {
            super.init()
        }

        override init(layer: Any) {
            super.init(layer: layer)
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
        }

        override var isHidden: Bool {
            get {
                let onRead = onRead
                self.onRead = nil
                onRead?()
                return super.isHidden
            }
            set { super.isHidden = newValue }
        }
    }

    @Suite("Replay GPU capture", .serialized)
    @MainActor
    struct PostHogGPUCaptureTest: GPUCaptureTesting {
        /// Holds the encode queue until the next `drainGPUEncodes`, so work queued behind it runs after the drain. A fixed sleep
        /// let a slow runner reach the drain only after the queued encode had already run.
        private func holdEncodeQueue() {
            let generation = PostHogReplayIntegration.backgroundGenerationForTesting
            PostHogReplayIntegration.gpuEncodeQueueForTesting.async {
                let deadline = Date().addingTimeInterval(5)
                while PostHogReplayIntegration.backgroundGenerationForTesting == generation, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }
        }

        /// Blocks the GPU encode queue until the returned closure runs, so what main queues meanwhile waits behind it.
        private func blockEncodeQueue() -> () -> Void {
            let gate = DispatchSemaphore(value: 0)
            PostHogReplayIntegration.gpuEncodeQueueForTesting.async { gate.wait() }
            return { gate.signal() }
        }

        private func readback(_ frame: PostHogGPUMirrorCapture.Frame) async -> CGImage? {
            await withCheckedContinuation { continuation in
                frame.readbackResult(on: .global()) { continuation.resume(returning: $0.image) }
            }
        }

        /// Turn 1 and turn 2 of a capture, without the replay pipeline around them: the pixels and the mask rects.
        private func render(_ window: UIWindow, with mirror: PostHogGPUMirrorCapture, scale: CGFloat = 1,
                            integration: PostHogReplayIntegration = PostHogReplayIntegration()) async throws -> (CGImage, [CGRect])
        {
            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: scale))
            #expect(frame.scale == scale)
            let rects = try #require(integration.maskableRects(for: frame, in: window).rects)
            freezeAndMaterialize(frame)
            #expect(frame.encode())
            let image = await withCheckedContinuation { continuation in
                frame.readbackResult(on: .global()) { continuation.resume(returning: $0.image) }
            }
            frame.release()
            return try (#require(image), rects)
        }

        /// What a frame does with a masked view's magenta pixels.
        private enum FrameOutcome {
            /// Drawn, every pixel under a mask rect.
            case drawn
            /// Left out of a frame that still uploads.
            case hidden
            /// The frame is dropped for one from the default capture path.
            case fallback
        }

        /// One GPU frame through `render`'s steps, expecting `outcome` and no magenta outside its mask rects.
        private func expectNoUnmaskedMagenta(_ window: UIWindow, mirror: PostHogGPUMirrorCapture,
                                             integration: PostHogReplayIntegration = PostHogReplayIntegration(),
                                             expect outcome: FrameOutcome = .drawn,
                                             sourceLocation: SourceLocation = #_sourceLocation) async throws
        {
            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1), sourceLocation: sourceLocation)
            let walk = integration.maskableRects(for: frame, in: window)
            guard let rects = walk.rects else {
                frame.release()
                #expect(outcome == .fallback && walk == .fallback, "frame \(walk), expected \(outcome)", sourceLocation: sourceLocation)
                return
            }
            #expect(outcome != .fallback, "frame drawn, mask rects \(rects)", sourceLocation: sourceLocation)
            freezeAndMaterialize(frame)
            #expect(frame.encode(), sourceLocation: sourceLocation)
            let image = await withCheckedContinuation { continuation in
                frame.readbackResult(on: .global()) { continuation.resume(returning: $0.image) }
            }
            frame.release()
            let cgImage = try #require(image, sourceLocation: sourceLocation)
            let drawn = try Pixels(cgImage).points(where: Self.isMagenta).count
            switch outcome {
            case .drawn: #expect(drawn > 0, "no magenta drawn, so nothing was shown masked", sourceLocation: sourceLocation)
            case .hidden: #expect(drawn == 0, "\(drawn) magenta pixels drawn, expected none", sourceLocation: sourceLocation)
            case .fallback: break
            }
            // maskImage returns nil for no rects, when every magenta pixel is unmasked.
            let unmasked = try (rects.isEmpty ? Pixels(cgImage) : maskedPixels(cgImage, rects)).points(where: Self.isMagenta)
            let box = unmasked.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: CGSize(width: 1, height: 1))) }
            #expect(unmasked.count == 0, "magenta pixels unmasked in \(box), mask rects \(rects)", sourceLocation: sourceLocation)
        }

        // MARK: - Mask walk

        @Test("The mask walk skips exactly the subtrees the mirror left out of the frame")
        func maskWalkSkipsOnlyCulledSubtrees() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let visible = noCaptureView(CGRect(x: 10, y: 10, width: 40, height: 40))
            let partlyVisible = noCaptureView(CGRect(x: 180, y: 60, width: 40, height: 40))

            let clipper = UIView(frame: CGRect(x: 10, y: 120, width: 60, height: 60))
            clipper.clipsToBounds = true
            let clippedAway = noCaptureView(CGRect(x: 100, y: 0, width: 40, height: 40))
            clipper.addSubview(clippedAway)

            let farAway = noCaptureView(CGRect(x: 10, y: 5000, width: 40, height: 40))

            for view in [visible, partlyVisible, clipper, farAway] {
                window.addSubview(view)
            }
            window.layoutIfNeeded()

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            let integration = PostHogReplayIntegration()
            let unculled = try #require(integration.collectMaskableRects(in: window))
            let culled = try #require(integration.collectMaskableRects(in: window, culledLayers: frame.culledLayers))

            #expect(frame.culledLayers.contains(ObjectIdentifier(clippedAway.layer)))
            #expect(frame.culledLayers.contains(ObjectIdentifier(farAway.layer)))
            #expect(!frame.culledLayers.contains(ObjectIdentifier(visible.layer)))
            #expect(!frame.culledLayers.contains(ObjectIdentifier(partlyVisible.layer)))

            let visibleRects = [visible.frame, partlyVisible.frame]
            let culledRects = [clippedAway.convert(clippedAway.bounds, to: window), farAway.frame]
            #expect(Set(unculled.map(NSCoder.string(for:))) == Set((visibleRects + culledRects).map(NSCoder.string(for:))))
            #expect(Set(culled.map(NSCoder.string(for:))) == Set(visibleRects.map(NSCoder.string(for:))))
        }

        // MARK: - Pixels

        @Test("Mask rects line up with the mirrored pixels at each output scale, and masking covers them", arguments: [1, 0.5] as [CGFloat])
        func maskRectsCoverMirroredPixels(scale: CGFloat) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window, scale: scale)

            let marker = UIView(frame: CGRect(x: 120, y: 20, width: 30, height: 30))
            marker.backgroundColor = .blue
            let moved = UIView(frame: CGRect(x: 10, y: 100, width: 150, height: 150))
            moved.bounds.origin = CGPoint(x: 5, y: 10)
            moved.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
            // Inset inside its masked field, as text is: masks are drawn with rounded corners.
            let field = noCaptureView(CGRect(x: 30, y: 40, width: 60, height: 50), color: .clear)
            let secret = UIView(frame: field.bounds.insetBy(dx: 5, dy: 5))
            secret.backgroundColor = .magenta
            field.addSubview(secret)
            moved.addSubview(field)
            window.addSubview(marker)
            window.addSubview(moved)

            let (image, rects) = try await render(window, with: mirror, scale: scale)
            let pixels = try Pixels(image)
            #expect(pixels.width == Int((200 * scale).rounded(.up)))
            #expect(pixels.height == Int((300 * scale).rounded(.up)))
            let fieldRect = field.convert(field.bounds, to: window)
            #expect(rects.contains(fieldRect))

            func pixel(_ x: CGFloat, _ y: CGFloat) -> RGBA {
                pixels[Int(x * scale), Int(y * scale)]
            }

            // Upright and in place: the marker sits where UIKit lays it out.
            #expect(pixel(135, 35) == .blue)
            #expect(pixel(135, 265) == .white)

            let magenta = pixels.points(where: Self.isMagenta)
            #expect(!magenta.isEmpty)
            let secretRect = secret.convert(secret.bounds, to: window)
            let covering = secretRect.insetBy(dx: -1 / scale, dy: -1 / scale)
            #expect(magenta.allSatisfy { covering.contains(CGPoint(x: ($0.x + 0.5) / scale, y: ($0.y + 0.5) / scale)) })
            let inner = secretRect.insetBy(dx: 1 / scale, dy: 1 / scale)
            #expect(Self.isMagenta(pixel(inner.midX, inner.midY)))
            #expect(Self.isMagenta(pixel(inner.minX, inner.minY)))
            #expect(Self.isMagenta(pixel(inner.maxX - 1 / scale, inner.maxY - 1 / scale)))

            let uiImage = UIImage(cgImage: image, scale: scale, orientation: .up)
            let maskedImage = try #require(RRScreenshotFrame.maskImage(uiImage, maskableWidgets: rects, pixelScale: scale)?.cgImage)
            let masked = try Pixels(maskedImage)
            #expect(masked.width == pixels.width && masked.height == pixels.height)
            #expect(masked.points(where: Self.isMagenta).isEmpty)
        }

        /// A clear `ph-no-capture` field with magenta inset in it, as text sits in a text field.
        private func secretField(_ frame: CGRect, inset: CGFloat = 5) -> UIView {
            let field = noCaptureView(frame, color: .clear)
            let secret = UIView(frame: field.bounds.insetBy(dx: inset, dy: inset))
            secret.backgroundColor = .magenta
            field.addSubview(secret)
            return field
        }

        private func expectMagentaMasked(_ image: UIImage, _ rects: [CGRect]) throws {
            #expect(!(try Pixels(#require(image.cgImage))).points(where: Self.isMagenta).isEmpty)
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        private func expectMagentaMasked(_ image: CGImage, _ rects: [CGRect]) throws {
            try expectMagentaMasked(UIImage(cgImage: image), rects)
        }

        /// One capture's pixels and mask rects, through the GPU mirror or the default path's renderer for motion.
        private func capture(_ window: UIWindow, gpu: Bool, mirror: PostHogGPUMirrorCapture,
                             integration: PostHogReplayIntegration) async throws -> (UIImage, [CGRect])
        {
            if gpu {
                let (image, rects) = try await render(window, with: mirror, integration: integration)
                return (UIImage(cgImage: image), rects)
            }
            window.layoutIfNeeded()
            let motion = try settledCapture(window, band: .motion, integration: integration)
            return (motion.image, motion.rects)
        }

        /// The default path's pixels and mask rects for a settled capture in `band`.
        private func settledCapture(_ window: UIWindow, band: PostHogReplayIntegration.SettleBand,
                                    integration: PostHogReplayIntegration = PostHogReplayIntegration()) throws
            -> (image: UIImage, rects: [CGRect], renderer: PostHogScreenshotRenderer)
        {
            let regions = try #require(integration.collectMaskedRegions(in: window))
            let renderer: PostHogScreenshotRenderer = band.usesFidelity ? .fidelity : .presentationTree
            // drawHierarchy draws nothing in this hostless bundle, so a fidelity choice is rendered from the presentation tree.
            return try (#require(window.toImage(renderer: .presentationTree)), regions.map(\.rect), renderer)
        }

        @Test("A layer rotated in 3D about an anchor off its plane has its mask over its pixels")
        func anchorPointZIsMirrored() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let field = secretField(CGRect(x: 40, y: 80, width: 120, height: 100), inset: 10)
            window.addSubview(field)
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / 400
            field.layer.transform = CATransform3DRotate(perspective, 0.6, 0, 1, 0)
            field.layer.anchorPointZ = 80

            let (image, rects) = try await render(window, with: mirror)
            try expectMagentaMasked(image, rects)
        }

        @Test("A masked view lifted off a rotated transform layer's plane keeps its 3D place, where its mask is", arguments: [false, true])
        func transformLayerKeepsSublayersIn3D(nested: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
            await prewarm(mirror, for: window)

            let container = UIView(frame: CGRect(x: 50, y: 100, width: 200, height: 200))
            container.layer.sublayerTransform.m34 = -1 / 500
            window.addSubview(container)
            var host: UIView = container
            let rotations = [CATransform3DMakeRotation(55 * .pi / 180, 0, 1, 0), CATransform3DMakeRotation(35 * .pi / 180, 1, 0, 0)]
            for rotation in rotations.prefix(nested ? 2 : 1) {
                let transformView = TransformLayerView(frame: host.bounds)
                transformView.layer.transform = rotation
                host.addSubview(transformView)
                host = transformView
            }
            let secret = noCaptureView(CGRect(x: 60, y: 60, width: 80, height: 80))
            secret.layer.zPosition = 40
            host.addSubview(secret)

            let (image, rects) = try await render(window, with: mirror)
            try expectMagentaMasked(image, rects)
        }

        @Test("A single-sided layer facing away, flipped itself or by a 3D parent, is hidden with its sublayers, as on screen",
              arguments: [false, true], [false, true])
        func backFacingSingleSidedLayerIsHidden(doubleSided: Bool, flippedByParent: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let frame = CGRect(x: 20, y: 40, width: 160, height: 120)
            let container: UIView = flippedByParent ? TransformLayerView(frame: frame) : UIView(frame: frame)
            window.addSubview(container)
            let card = UIView(frame: container.bounds)
            card.backgroundColor = .magenta
            card.layer.isDoubleSided = doubleSided
            let face = CALayer()
            face.frame = CGRect(x: 10, y: 10, width: 60, height: 40)
            face.backgroundColor = UIColor.blue.cgColor
            card.layer.addSublayer(face)
            container.addSubview(card)
            let flip = CATransform3DMakeRotation(.pi, 0, 1, 0)
            if flippedByParent {
                container.layer.transform = flip
            } else {
                card.layer.transform = flip
            }

            let (image, _) = try await render(window, with: mirror)
            let pixels = try Pixels(image)
            #expect(pixels.points(where: Self.isMagenta).isEmpty == !doubleSided)
            #expect(pixels.points(where: { $0 == .blue }).isEmpty == !doubleSided)
        }

        @Test("A layer whose clipping an animation still holds on, its model already off, is drawn clipped", arguments: [false, true])
        func heldMasksToBoundsStillClips(asMask: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            // 60x60, with a sublayer hanging 60pt past its right edge.
            let clipper = CALayer()
            clipper.masksToBounds = true
            let hanging = CALayer()
            hanging.frame = CGRect(x: 60, y: 0, width: 60, height: 60)
            clipper.addSublayer(hanging)
            if asMask {
                clipper.frame = CGRect(x: 20, y: 20, width: 60, height: 60)
                clipper.backgroundColor = UIColor.black.cgColor
                hanging.backgroundColor = UIColor.black.cgColor
                let content = CALayer()
                content.frame = CGRect(x: 20, y: 20, width: 160, height: 120)
                content.backgroundColor = UIColor.magenta.cgColor
                content.mask = clipper
                window.layer.addSublayer(content)
            } else {
                clipper.frame = CGRect(x: 40, y: 40, width: 60, height: 60)
                clipper.backgroundColor = UIColor.blue.cgColor
                hanging.backgroundColor = UIColor.magenta.cgColor
                window.layer.addSublayer(clipper)
            }
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            let (committed, _) = try await render(window, with: mirror)
            let clippedMagenta = try Pixels(committed).points(where: Self.isMagenta).count

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clipper.masksToBounds = false
            CATransaction.commit()
            try await hold(clipper, keyPath: "masksToBounds", at: true)
            try #require(clipper.presentation()?.masksToBounds == true)

            let (held, _) = try await render(window, with: mirror)
            #expect(try Pixels(held).points(where: Self.isMagenta).count == clippedMagenta)
        }

        @Test("A window placed away from the screen's origin, or transformed, is drawn in its own bounds, where its masks are",
              arguments: [false, true])
        func offsetWindowIsDrawnInItsBounds(transformed: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow(frame: CGRect(x: 30, y: 60, width: 200, height: 300))
            if transformed { window.transform = CGAffineTransform(scaleX: 0.5, y: 0.5) }
            await prewarm(mirror, for: window)

            let marker = UIView(frame: CGRect(x: 120, y: 20, width: 30, height: 30))
            marker.backgroundColor = .blue
            window.addSubview(marker)
            window.addSubview(secretField(CGRect(x: 20, y: 100, width: 80, height: 60)))

            let (image, rects) = try await render(window, with: mirror)
            let pixels = try Pixels(image)
            #expect(pixels[135, 35] == .blue)
            #expect(pixels[2, 2] == .white)
            #expect(pixels[197, 297] == .white)
            try expectMagentaMasked(image, rects)
        }

        // MARK: - Default capture renderer for motion

        /// Runs `pendingLayout` the next time it lays out.
        private final class RelayoutView: UIView {
            var pendingLayout: ((RelayoutView) -> Void)?
            private(set) var layoutCount = 0

            override func layoutSubviews() {
                super.layoutSubviews()
                layoutCount += 1
                pendingLayout?(self)
                pendingLayout = nil
            }
        }

        /// A secret field at y 20, committed, in a container whose pending layout moves it to y 160, or adds a second
        /// secret field there instead.
        private func fieldWithPendingRelayout(in window: UIWindow, adds: Bool = false) async throws -> (container: RelayoutView, field: UIView) {
            let container = RelayoutView(frame: CGRect(x: 0, y: 0, width: 200, height: 240))
            let field = secretField(CGRect(x: 20, y: 20, width: 120, height: 60))
            container.addSubview(field)
            window.addSubview(container)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            let target = CGRect(x: 20, y: 160, width: 120, height: 60)
            let added = secretField(target)
            container.pendingLayout = { container in
                if adds {
                    container.addSubview(added)
                } else {
                    field.frame = target
                }
            }
            container.setNeedsLayout()
            return (container, field)
        }

        @Test("A layout pending when masks are measured stays pending through the presentation-tree and fidelity renders, which draw what was measured",
              arguments: [false, true])
        func presentedRenderersLeaveAPendingLayoutPending(fidelity: Bool) async throws {
            let window = makeWindow()
            let (container, field) = try await fieldWithPendingRelayout(in: window)
            let layouts = container.layoutCount

            let (image, rects, renderer) = try settledCapture(window, band: fidelity ? .still : .motion)
            #expect(renderer == (fidelity ? .fidelity : .presentationTree))
            #expect(container.layoutCount == layouts)
            #expect(field.frame.minY == 20)
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        // MARK: - Non-finite geometry

        /// Animates `keyPath` to `value` until the test ends, and waits for the presentation layer to show it.
        private func present(_ value: CGFloat, at keyPath: String, of layer: CALayer, forKey key: String? = "held") async throws {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = value
            animation.toValue = value
            animation.duration = 1000
            layer.add(animation, forKey: key)
            CATransaction.flush()
            func isPresented() -> Bool {
                guard let presented = layer.presentation()?.value(forKeyPath: keyPath) as? CGFloat else { return false }
                return value.isNaN ? presented.isNaN : presented == value
            }
            await waitUntil(isPresented)
            try #require(isPresented())
        }

        private func solidView(_ frame: CGRect, _ color: UIColor) -> UIView {
            let view = UIView(frame: frame)
            view.backgroundColor = color
            return view
        }

        /// `animationKeys()` doesn't list an animation added without a key.
        @Test("A layer an animation gives a NaN position or bounds is drawn with its sublayers where its model is",
              arguments: ["position.x", "position.y", "bounds.origin.x", "bounds.origin.y", "bounds.size.width", "bounds.size.height"], ["held", nil])
        func layerPresentedWithNaNIsDrawnFromItsModel(keyPath: String, key: String?) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let broken = solidView(CGRect(x: 20, y: 20, width: 80, height: 80), .red)
            broken.addSubview(solidView(CGRect(x: 20, y: 20, width: 40, height: 40), .blue))
            window.addSubview(broken)
            try await present(.nan, at: keyPath, of: broken.layer, forKey: key)
            try #require((broken.layer.animationKeys() == nil) == (key == nil))

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[30, 30] == .red)
            #expect(pixels[60, 60] == .blue)
            #expect(pixels[110, 110] == .white)
        }

        @Test("A layer given a NaN position is drawn at the opacity it's presented at, not its model's",
              arguments: [(model: 1, presented: 0, key: "opacity"), (model: 1, presented: 0, key: nil), (model: 0, presented: 1, key: "opacity")]
              as [(model: Float, presented: CGFloat, key: String?)])
        func layerPresentedWithNaNKeepsItsPresentedOpacity(model: Float, presented: CGFloat, key: String?) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let broken = solidView(CGRect(x: 20, y: 20, width: 80, height: 80), .red)
            window.addSubview(broken)
            broken.layer.opacity = model
            try await present(presented, at: "opacity", of: broken.layer, forKey: key)
            try await present(.nan, at: "position.x", of: broken.layer, forKey: key == nil ? nil : "position")

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[60, 60] == (presented == 0 ? .white : .red))
        }

        @Test("A layer given a NaN position or bounds takes its geometry from its model, and its color from what's presented",
              arguments: ["position.x", "bounds.size.width"], ["held", nil])
        func layerPresentedWithNaNKeepsItsPresentedStyle(keyPath: String, key: String?) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let broken = solidView(CGRect(x: 20, y: 20, width: 80, height: 80), .red)
            broken.layer.cornerRadius = .nan
            window.addSubview(broken)
            let recolor = CABasicAnimation(keyPath: "backgroundColor")
            recolor.fromValue = UIColor.blue.cgColor
            recolor.toValue = UIColor.blue.cgColor
            recolor.duration = 1000
            broken.layer.add(recolor, forKey: key == nil ? nil : "color")
            try await present(0.5, at: "transform.scale", of: broken.layer, forKey: key == nil ? nil : "scale")
            try await present(.nan, at: keyPath, of: broken.layer, forKey: key)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[60, 60] == .blue)
            #expect(pixels[60, 24] == .blue, "at the model's scale")
            #expect(pixels[24, 24] == .white, "a NaN corner radius rounds the model's bounds")
        }

        @Test("A window an animation gives a NaN position or bounds is drawn", arguments: ["position.x", "bounds.origin.x", "bounds.size.width"])
        func windowPresentedWithNaNIsDrawn(keyPath: String) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            window.addSubview(solidView(CGRect(x: 20, y: 20, width: 80, height: 80), .blue))
            try await present(.nan, at: keyPath, of: window.layer)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[60, 60] == .blue)
        }

        @Test("A Metal layer with infinite bounds, which it can have without an animation too, doesn't stop the frame",
              arguments: [false, true], [CGSize(width: CGFloat.infinity, height: 80), CGSize(width: 80, height: CGFloat.infinity)])
        func metalLayerWithInfiniteBoundsKeepsTheFrame(animated: Bool, size: CGSize) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let metal = MetalView(frame: CGRect(x: 20, y: 20, width: 80, height: 80))
            window.addSubview(metal)
            window.addSubview(solidView(CGRect(x: 20, y: 160, width: 80, height: 80), .blue))
            if animated {
                let isWide = size.width == .infinity
                try await present(.infinity, at: isWide ? "bounds.size.width" : "bounds.size.height", of: metal.layer)
            } else {
                metal.layer.bounds.size = size
            }

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[60, 200] == .blue)
        }

        @Test("A Metal layer an animation gives NaN bounds draws its placeholder where its model is")
        func metalLayerPresentedWithNaNBoundsDrawsPlaceholder() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let metal = MetalView(frame: CGRect(x: 20, y: 20, width: 80, height: 80))
            window.addSubview(metal)
            try await present(.nan, at: "bounds.size.width", of: metal.layer)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels.count(in: metal.frame) { $0 != .white } == 80 * 80)
        }

        @Test("A mask layer an animation gives a NaN position masks from where its model is")
        func maskLayerPresentedWithNaNMasksFromItsModel() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let masked = solidView(CGRect(x: 20, y: 20, width: 80, height: 80), .red)
            let mask = CALayer()
            mask.frame = CGRect(x: 0, y: 0, width: 40, height: 80)
            mask.backgroundColor = UIColor.black.cgColor
            masked.layer.mask = mask
            window.addSubview(masked)
            try await present(.nan, at: "position.x", of: mask)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[40, 60] == .red)
            #expect(pixels[80, 60] == .white)
        }

        @Test("A NaN layer under a geometry-flipped parent, where masks are placed by asking Core Animation, masks the whole frame")
        func layerPresentedWithNaNUnderFlippedParentMasksTheFrame() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let secret = CGRect(x: 40, y: 80, width: 80, height: 80)
            fixture.window.addSubview(solidView(secret, .magenta))
            let reporter = PostHogMaskReporterUIView(frame: secret)
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            let flipped = CALayer()
            flipped.frame = fixture.window.bounds
            flipped.isGeometryFlipped = true
            let broken = CALayer()
            broken.frame = CGRect(x: 0, y: 0, width: 0, height: 300)
            flipped.addSublayer(broken)
            fixture.window.layer.addSublayer(flipped)
            try await present(.nan, at: "position.x", of: broken)

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isBlack) == pixels.width * pixels.height)
        }

        @Test("A masked view inside a layer an animation gives a NaN position, or given one itself, is masked where it's drawn",
              arguments: [false, true], [1, 3] as [CGFloat])
        func maskedTextPresentedWithNaNIsMasked(onLabel: Bool, scale: CGFloat) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = solidView(CGRect(x: 10, y: 10, width: 160, height: 160), .white)
            let label = UILabel(frame: CGRect(x: 10, y: 10, width: 140, height: 60))
            label.font = .systemFont(ofSize: 40, weight: .black)
            label.text = "Secret"
            label.textColor = .magenta
            container.addSubview(label)
            fixture.window.addSubview(container)
            try await present(.nan, at: "position.x", of: onLabel ? label.layer : container.layer)

            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }
            _ = try await capture(fixture, scale: scale)
            fixture.mask.waitForTextDrawsForTesting()
            let pixels = try await Pixels(capture(fixture, scale: scale).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            #expect(pixels.count(where: Self.isStar) > 0)
        }

        @Test("A ph-no-capture view or postHogMask extent an animation gives a NaN position or bounds masks the whole frame, since the content beside it may be elsewhere",
              arguments: ["ph-no-capture", "postHogMask"], ["position.x", "bounds.size.width"])
        func maskBesideItsContentPresentedWithNaNStillMasks(kind: String, keyPath: String) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let secret = CGRect(x: 40, y: 80, width: 80, height: 80)
            fixture.window.addSubview(solidView(secret, .magenta))
            let mask = kind == "postHogMask" ? PostHogMaskReporterUIView(frame: secret) : noCaptureView(secret, color: .clear)
            fixture.window.addSubview(mask)
            defer { mask.removeFromSuperview() }
            try await present(.nan, at: keyPath, of: mask.layer)
            // The model is past the content it masks, and transparent, as when both animate out.
            mask.layer.position.y = 5000
            mask.layer.opacity = 0
            try await present(0.5, at: "opacity", of: mask.layer, forKey: "opacity")

            for scale in [1, 3] as [CGFloat] {
                let pixels = try await Pixels(capture(fixture, scale: scale).image)
                #expect(pixels.count(where: Self.isBlack) == pixels.width * pixels.height, "scale \(scale)")
            }
            let (image, rects, _) = try settledCapture(fixture.window, band: .motion)
            try expectMagentaMasked(image, rects)
        }

        @Test("A NaN position masks the whole frame when it's on a layer above the masking view, and not when nothing it's on masks",
              arguments: ["wrapper", "mask", "hidden", "transparent", "disabled", "window"], ["held", nil])
        func onlyShownMaskingViewsWithoutAPlaceMaskTheFrame(target: String, key: String?) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let window = fixture.window
            let secret = CGRect(x: 40, y: 80, width: 80, height: 80)
            window.addSubview(solidView(secret, .magenta))
            let mask = target == "disabled" ? PostHogMaskReporterUIView(frame: secret) : noCaptureView(secret, color: .clear)
            (mask as? PostHogMaskReporterUIView)?.isMaskingEnabled = false
            mask.isHidden = target == "hidden"
            mask.alpha = target == "transparent" ? 0 : 1
            let wrapper = UIView(frame: window.bounds)
            wrapper.addSubview(mask)
            window.addSubview(wrapper)
            defer { wrapper.removeFromSuperview() }
            let broken = target == "window" ? window.layer : ["mask", "disabled"].contains(target) ? mask.layer : wrapper.layer
            try await present(.nan, at: "position.x", of: broken, forKey: key)

            let result = PostHogReplayIntegration().mirrorAndMask(window, mirror: fixture.mirror, scale: 1, collectMaskRects: true)
            guard case let .frozen(frame, wireframe, maskRects) = result else {
                Issue.record("the frame wasn't captured")
                return
            }
            frame.release()
            if ["wrapper", "mask"].contains(target) {
                #expect(wireframe.maskableWidgets == [window.bounds])
                #expect(maskRects == [window.bounds])
            } else {
                #expect(wireframe.maskableWidgets?.contains { !$0.isFinite || $0.contains(window.bounds) } != true)
                #expect(maskRects != [window.bounds])
            }
        }

        @Test("A masking view in a window an animation gives a NaN position or bounds is masked where it's drawn, and nothing else is",
              arguments: ["ph-no-capture", "postHogMask"], ["position.x", "bounds.origin.x", "bounds.size.width"])
        func maskInWindowPresentedWithNaNMasksItsPlace(kind: String, keyPath: String) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let secret = CGRect(x: 40, y: 80, width: 80, height: 80)
            fixture.window.addSubview(solidView(secret, .magenta))
            let mask = kind == "postHogMask" ? PostHogMaskReporterUIView(frame: secret) : noCaptureView(secret, color: .clear)
            fixture.window.addSubview(mask)
            defer { mask.removeFromSuperview() }
            try await present(.nan, at: keyPath, of: fixture.window.layer)

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            #expect(pixels.count(in: secret, where: Self.isBlack) == 80 * 80)
            #expect(pixels.count(where: Self.isBlack) < 100 * 100)
        }

        @Test("A portal an animation gives a NaN position draws its source on itself, and not where the source sits",
              arguments: ["position.x", "bounds.size.width"], ["held", nil])
        func portalPresentedWithNaNStillHidesItsSource(keyPath: String, key: String?) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let source = solidView(CGRect(x: 20, y: 20, width: 120, height: 60), .magenta)
            window.addSubview(source)
            let portal = try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 120, height: 60))
            window.layer.addSublayer(portal)
            try await present(.nan, at: keyPath, of: portal, forKey: key)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels.count(in: source.frame, where: Self.isMagenta) == 0)
            #expect(pixels.count(in: portal.frame, where: Self.isMagenta) > 0)
        }

        @Test("A full-window cover an animation gives a NaN position or bounds still covers what's behind it, also while it's scaled down",
              arguments: ["position.x", "bounds.size.width"], [false, true])
        func coverPresentedWithNaNStillCovers(keyPath: String, scaled: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let presenter = CoveredController()
            window.rootViewController = presenter
            defer { window.rootViewController = nil }
            presenter.view = solidView(window.bounds, .magenta)
            let cover = UIViewController()
            cover.view = solidView(window.bounds, .white)
            presenter.cover = cover
            window.addSubview(cover.view)
            window.layoutIfNeeded()
            if scaled { try await present(0.5, at: "transform.scale", of: cover.view.layer, forKey: "scale") }
            try await present(.nan, at: keyPath, of: cover.view.layer)

            try await expectNoUnmaskedMagenta(window, mirror: mirror, expect: .hidden)
        }

        /// Both hide what's beside them, as an overlay does.
        private func maskingView(_ kind: String, _ frame: CGRect) -> UIView {
            kind == "postHogMask" ? PostHogMaskReporterUIView(frame: frame) : noCaptureView(frame, color: .clear)
        }

        /// Moves `layer`'s model down, and keeps it presented where it was.
        private func moveModelDown(_ layer: CALayer, by offset: CGFloat) async throws {
            let shown = layer.position.y
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.position.y += offset
            CATransaction.commit()
            try await present(shown, at: "position.y", of: layer, forKey: "y")
        }

        @Test("Content given a NaN position, itself or by the layer it's in, masks the whole frame when its mask is beside it and still moving",
              arguments: ["ph-no-capture", "postHogMask"], [("content", true), ("content", false), ("wrapper", true), ("wrapper", false)])
        func contentPresentedWithNaNBesideItsMaskMasksTheFrame(kind: String, moving: (target: String, isNaN: Bool)) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let secret = CGRect(x: 40, y: 20, width: 80, height: 80)
            let wrapper = UIView(frame: fixture.window.bounds)
            let content = solidView(secret, .magenta)
            wrapper.addSubview(content)
            fixture.window.addSubview(wrapper)
            let mask = maskingView(kind, secret)
            fixture.window.addSubview(mask)
            defer { mask.removeFromSuperview() }
            let target = moving.target == "content" ? content.layer : wrapper.layer
            try await moveModelDown(target, by: 150)
            try await moveModelDown(mask.layer, by: 150)
            if moving.isNaN { try await present(.nan, at: "position.x", of: target) }

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            #expect((pixels.count(where: Self.isBlack) == pixels.width * pixels.height) == moving.isNaN)
        }

        @Test("A portal given a NaN position, itself or by the layer it's in, masks the whole frame when its source holds a mask",
              arguments: ["ph-no-capture", "postHogMask"], ["none", "portal", "wrapper"])
        func portalOfMaskPresentedWithNaNMasksTheFrame(kind: String, target: String) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let secret = CGRect(x: 40, y: 80, width: 80, height: 80)
            fixture.window.addSubview(solidView(secret, .magenta))
            let source = UIView(frame: CGRect(x: 110, y: 0, width: 80, height: 80))
            source.addSubview(maskingView(kind, source.bounds))
            fixture.window.addSubview(source)
            defer { source.removeFromSuperview() }
            let wrapper = CALayer()
            wrapper.frame = fixture.window.bounds
            let portal = try makeLensPortal(showing: source, frame: secret)
            wrapper.addSublayer(portal)
            fixture.window.layer.addSublayer(wrapper)
            try await moveModelDown(portal, by: 120)
            if target != "none" { try await present(.nan, at: "position.x", of: target == "portal" ? portal : wrapper) }

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            #expect((pixels.count(where: Self.isBlack) == pixels.width * pixels.height) == (target != "none"))
        }

        @Test("Content given a NaN position in a portal's source under a hidden or transparent parent masks the whole frame when its mask is beside it, and only when the portal shows them",
              arguments: ["ph-no-capture", "postHogMask"], [(hiddenParent: true, shown: true), (hiddenParent: false, shown: true), (hiddenParent: true, shown: false), (hiddenParent: false, shown: false)])
        func portalSourceUnderInvisibleParentPresentedWithNaNMasksTheFrame(kind: String, source: (hiddenParent: Bool, shown: Bool)) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let parent = UIView(frame: fixture.window.bounds)
            parent.isHidden = source.hiddenParent
            parent.alpha = source.hiddenParent ? 1 : 0
            let host = UIView(frame: fixture.window.bounds)
            let content = solidView(CGRect(x: 40, y: 20, width: 80, height: 80), .magenta)
            let mask = maskingView(kind, content.frame)
            [content, mask].forEach(host.addSubview)
            parent.addSubview(host)
            fixture.window.addSubview(parent)
            defer { mask.removeFromSuperview() }
            let other = solidView(CGRect(x: 0, y: 0, width: 20, height: 20), .blue)
            fixture.window.addSubview(other)
            if source.shown { fixture.window.layer.addSublayer(try makePortal(showing: host.layer, frame: host.frame)) }
            for layer in [content.layer, mask.layer] {
                try await moveModelDown(layer, by: 150)
            }
            try await present(.nan, at: "position.x", of: source.shown ? content.layer : other.layer)

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            #expect((pixels.count(where: Self.isBlack) == pixels.width * pixels.height) == source.shown)
        }

        /// A white full-window cover in a full-window container, over a presenter showing `behind`.
        private func coverInContainer(in window: UIWindow, over behind: [UIView]) throws -> (cover: UIView, container: UIView) {
            let presenter = CoveredController()
            presenter.view = UIView(frame: window.bounds)
            window.rootViewController = presenter
            behind.forEach(presenter.view.addSubview)
            let cover = UIViewController()
            cover.view = solidView(window.bounds, .white)
            presenter.cover = cover
            let container = UIView(frame: window.bounds)
            container.addSubview(cover.view)
            window.addSubview(container)
            window.layoutIfNeeded()
            CATransaction.flush()
            try #require(PostHogPresentationCover.frontmostFullWindowCover(in: window) === cover.view)
            return (cover.view, container)
        }

        private func giveNaN(_ keyPath: String, to layer: CALayer) async throws {
            guard keyPath == "transform" else { return try await present(.nan, at: keyPath, of: layer) }
            // Unlike a position or bounds, a model can hold it.
            layer.transform = CATransform3DMakeTranslation(0, .nan, 0)
            CATransaction.flush()
        }

        @Test("What's behind a full-window cover stays masked when the cover, or the layer it's in, has a NaN position, bounds, anchor point or translation",
              arguments: [(gpu: false, target: "cover"), (gpu: false, target: "container"), (gpu: true, target: "container")],
              ["position.x", "bounds.size.width", "anchorPoint.x", "transform"])
        func coverPresentedWithNaNKeepsMasksBehindIt(capturing: (gpu: Bool, target: String), keyPath: String) async throws {
            let fixture = try await makeFixture(gpu: capturing.gpu)
            defer { fixture.close() }
            let window = fixture.window
            let label = UILabel(frame: CGRect(x: 10, y: 10, width: 180, height: 60))
            label.font = .systemFont(ofSize: 40, weight: .black)
            label.text = "Secret"
            label.textColor = .magenta
            // On `.gpu`, a `ph-no-capture` view alone would mask the whole frame.
            let field = secretField(CGRect(x: 20, y: 120, width: 120, height: 60))
            let (cover, container) = try coverInContainer(in: window, over: capturing.gpu ? [label] : [label, field])
            // Drawn mostly below the window, so `.gpu` shows what's behind.
            try await present(window.bounds.height * 1.25, at: "position.y", of: cover.layer, forKey: "y")
            try await giveNaN(keyPath, to: capturing.target == "cover" ? cover.layer : container.layer)

            #expect(PostHogPresentationCover.frontmostFullWindowCover(in: window) == nil)
            // The mirror's readback returns no image with a NaN transform.
            if capturing.gpu, keyPath == "transform" { return }
            let (image, rects) = try await capture(window, gpu: capturing.gpu, mirror: fixture.mirror, integration: fixture.integration)
            try expectMagentaMasked(image, rects)
        }

        @Test("A window under one whose full-window cover has a NaN position, bounds, anchor point or translation still isn't captured",
              arguments: ["position.x", "bounds.size.width", "anchorPoint.x", "transform"])
        func coverPresentedWithNaNStillHidesTheWindowBelow(keyPath: String) async throws {
            let app = makeWindow()
            let lock = makeWindow(background: .clear)
            lock.windowLevel = .alert
            defer {
                lock.rootViewController = nil
                [app, lock].forEach { $0.isHidden = true }
            }
            let (cover, _) = try coverInContainer(in: lock, over: [])
            try await giveNaN(keyPath, to: cover.layer)

            #expect(PostHogReplayIntegration.screenshotLayers(keyWindow: lock, candidates: [app, lock]) == [lock])
        }

        @Test("A full-window cover given a NaN position that the mirror left out still falls back to the default capture")
        func culledCoverPresentedWithNaNFallsBack() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            defer { window.rootViewController = nil }
            let container = try farCulledCover(in: window)
            try await present(.nan, at: "position.x", of: #require(container.subviews.first).layer)

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            #expect(PostHogReplayIntegration().maskableRects(for: frame, in: window) == .fallback)
        }

        @Test("In `.standard`, a NaN position or bounds on a masked view, or on the layer it's in, masks the whole frame for an explicit mask and at least its place for text and images masked by default",
              arguments: ["ph-no-capture", "postHogMask", "label", "image"],
              [("view", "position.x"), ("view", "bounds.size.width"), ("wrapper", "position.x"), ("wrapper", "bounds.size.width")])
        func standardCaptureMasksViewPresentedWithNaN(kind: String, broken: (target: String, keyPath: String)) async throws {
            let fixture = try await makeFixture(gpu: false)
            defer { fixture.close() }
            let window = fixture.window
            let secret = CGRect(x: 40, y: 80, width: 80, height: 80)
            let view: UIView
            switch kind {
            case "label":
                let label = UILabel(frame: secret)
                label.text = "Secret"
                view = label
            case "image":
                view = try UIImageView(image: UIImage(cgImage: magentaContents(secret.size)))
                view.frame = secret
            default:
                window.addSubview(solidView(secret, .magenta))
                view = maskingView(kind, secret)
            }
            let wrapper = UIView(frame: window.bounds)
            wrapper.addSubview(view)
            window.addSubview(wrapper)
            defer { wrapper.removeFromSuperview() }
            try await present(.nan, at: broken.keyPath, of: broken.target == "view" ? view.layer : wrapper.layer)

            let motion = try settledCapture(window, band: .motion, integration: fixture.integration)
            let settled = fixture.integration.settledMasks(since: fixture.integration.settleSamples(of: [window]), in: [window])
            try #require(settled.bands == [.still])
            for rects in try [motion.rects, #require(settled.maskRects[0])] {
                let pixels = try maskedPixels(motion.image, rects)
                let isExplicit = ["ph-no-capture", "postHogMask"].contains(kind)
                let masked = isExplicit ? CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height) : secret
                #expect(pixels.count(in: masked, where: Self.isBlack) == Int(masked.width * masked.height))
            }
        }

        @Test("A layer a finite animation moves is drawn where the animation presents it", arguments: ["held", nil])
        func layerPresentedWithFinitePositionIsDrawn(key: String?) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let moving = solidView(CGRect(x: 20, y: 20, width: 40, height: 40), .blue)
            window.addSubview(moving)
            try await present(140, at: "position.x", of: moving.layer, forKey: key)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[140, 40] == .blue)
            #expect(pixels[40, 40] == .white)
        }

        // MARK: - Layer candidates from the mirror walk

        /// A layer of the class SwiftUI draws `Text` into on iOS 26, taken out of a hosting view: the class can't be
        /// made directly.
        private func swiftUITextLayer(_ frame: CGRect) async throws -> CALayer {
            let type: AnyClass = try #require(NSClassFromString("_TtC7SwiftUIP33_863CCF9D49B535DAEB1C7D61BEE53B5914CGDrawingLayer"))
            let window = makeWindow()
            window.rootViewController = UIHostingController(rootView: Text("Secret").font(.title))
            window.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 300_000_000)
            window.layoutIfNeeded()
            func find(_ layer: CALayer) -> CALayer? {
                layer.isKind(of: type) ? layer : (layer.sublayers ?? []).lazy.compactMap(find).first
            }
            let layer = try #require(find(window.layer))
            window.rootViewController = nil
            window.isHidden = true
            layer.removeFromSuperlayer()
            try #require(!(layer.delegate is UIView))
            layer.frame = frame
            return layer
        }

        /// A view on the fixture's window that adds `text` to its layer on its next layout, with `extra` already under it.
        private func textAddingHost(_ fixture: GPUCaptureFixture, extra: CALayer? = nil) async throws -> (host: SublayerAddingView, text: CALayer) {
            let text = try await swiftUITextLayer(CGRect(x: 10, y: 40, width: 100, height: 30))
            let host = SublayerAddingView(frame: CGRect(x: 20, y: 20, width: 160, height: 120))
            extra.map(host.layer.addSublayer)
            fixture.window.addSubview(host)
            fixture.window.layoutIfNeeded()
            CATransaction.flush()
            host.pendingSublayer = text
            return (host, text)
        }

        private func isRecorded(_ layer: CALayer, under owner: CALayer, in frame: PostHogGPUMirrorCapture.Frame) throws -> Bool {
            try #require(frame.layerCandidates?[ObjectIdentifier(owner)]).contains {
                if case let .layer(recorded) = $0 { return recorded === layer }
                return false
            }
        }

        /// The frame's mask walk equals the live one and masks `text`.
        private func expectMaskWalkMatchesLive(_ fixture: GPUCaptureFixture, _ frame: PostHogGPUMirrorCapture.Frame, masking text: CALayer,
                                               sourceLocation: SourceLocation = #_sourceLocation) throws
        {
            let rects = try #require(fixture.integration.maskableRects(for: frame, in: fixture.window).rects, sourceLocation: sourceLocation)
            let live = try #require(fixture.integration.collectMaskedRegions(in: fixture.window, culledLayers: frame.culledLayers),
                                    sourceLocation: sourceLocation).map(\.rect)
            #expect(rects == live, sourceLocation: sourceLocation)
            let textRect = text.convert(text.bounds, to: fixture.window.layer)
            #expect(rects.contains { $0.insetBy(dx: -1, dy: -1).contains(textRect) }, "\(rects)", sourceLocation: sourceLocation)
        }

        @Test("A layout pending at capture runs before the mirror walk records the layers the iOS 26 layer walk masks")
        func pendingLayoutIsRecordedByTheMirrorWalk() async throws {
            guard #available(iOS 26.0, *) else { return }
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let (host, text) = try await textAddingHost(fixture)
            host.setNeedsLayout()

            let frame = try #require(fixture.mirror.build(window: fixture.window, scale: 1))
            defer { frame.release() }
            #expect(!frame.containsAppDefinedLayer)
            #expect(try isRecorded(text, under: host.layer, in: frame))
            try expectMaskWalkMatchesLive(fixture, frame, masking: text)
        }

        /// The mask rects of `frame`, and the view layers whose walk came from the recorded candidates.
        private func maskRectsAndRecordedWalks(_ fixture: GPUCaptureFixture, _ frame: PostHogGPUMirrorCapture.Frame) throws -> (rects: [CGRect], recorded: Set<ObjectIdentifier>) {
            PostHogReplayIntegration.recordedLayerWalksForTesting = []
            let rects = try #require(fixture.integration.maskableRects(for: frame, in: fixture.window).rects)
            return (rects, PostHogReplayIntegration.recordedLayerWalksForTesting)
        }

        /// A rect within a point of `layer`'s own bounds, not just one that contains it.
        private func isMasked(_ layer: CALayer, by rects: [CGRect], in window: UIWindow) -> Bool {
            let layerRect = layer.convert(layer.bounds, to: window.layer)
            return rects.contains { $0.insetBy(dx: -1, dy: -1).contains(layerRect) && layerRect.insetBy(dx: -1, dy: -1).contains($0) }
        }

        @Test("A recorded layer tagged no-mask stays unmasked, answered from the recorded candidates")
        func recordedNoMaskLayerStaysUnmasked() async throws {
            guard #available(iOS 26.0, *) else { return }
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let (host, text) = try await textAddingHost(fixture)
            text.setPostHogNoMask(true, owner: host)
            host.setNeedsLayout()

            let frame = try #require(fixture.mirror.build(window: fixture.window, scale: 1))
            defer { frame.release() }
            #expect(try isRecorded(text, under: host.layer, in: frame))
            let (rects, recorded) = try maskRectsAndRecordedWalks(fixture, frame)
            #expect(recorded.contains(ObjectIdentifier(host.layer)), "the host's layer walk didn't use the recorded candidates")
            #expect(!isMasked(text, by: rects, in: fixture.window), "\(rects)")
        }

        @Test("A no-mask tag removed between captures masks the layer on the next capture")
        func removedNoMaskTagMasksOnTheNextCapture() async throws {
            guard #available(iOS 26.0, *) else { return }
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let (host, text) = try await textAddingHost(fixture)
            text.setPostHogNoMask(true, owner: host)
            host.setNeedsLayout()

            let first = try #require(fixture.mirror.build(window: fixture.window, scale: 1))
            #expect(try isRecorded(text, under: host.layer, in: first))
            let (firstRects, firstRecorded) = try maskRectsAndRecordedWalks(fixture, first)
            first.release()
            #expect(firstRecorded.contains(ObjectIdentifier(host.layer)), "the first host layer walk didn't use the recorded candidates")
            #expect(!isMasked(text, by: firstRects, in: fixture.window), "\(firstRects)")

            text.setPostHogNoMask(false, owner: host)
            let second = try #require(fixture.mirror.build(window: fixture.window, scale: 1))
            defer { second.release() }
            #expect(try isRecorded(text, under: host.layer, in: second))
            let (secondRects, secondRecorded) = try maskRectsAndRecordedWalks(fixture, second)
            #expect(secondRecorded.contains(ObjectIdentifier(host.layer)), "the second host layer walk didn't use the recorded candidates")
            #expect(isMasked(text, by: secondRects, in: fixture.window), "\(secondRects)")
        }

        @Test("A portal's source is masked where it sits, answered from the recorded candidates")
        func portalSourceContentIsMaskedFromTheRecordedCandidates() async throws {
            guard #available(iOS 26.0, *) else { return }
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let (host, text) = try await textAddingHost(fixture)
            host.setNeedsLayout()
            fixture.window.layer.addSublayer(try makePortal(showing: host.layer, frame: CGRect(x: 20, y: 200, width: 160, height: 120)))

            let frame = try #require(fixture.mirror.build(window: fixture.window, scale: 1))
            defer { frame.release() }
            #expect(frame.portalSources.contains { $0.view === host })
            #expect(try isRecorded(text, under: host.layer, in: frame))
            let (rects, recorded) = try maskRectsAndRecordedWalks(fixture, frame)
            #expect(recorded.contains(ObjectIdentifier(host.layer)), "the host's layer walk didn't use the recorded candidates")
            #expect(isMasked(text, by: rects, in: fixture.window), "\(rects)")
        }

        @Test("A layout an app-defined layer dirties while the mirror walks it runs in build's commit, so the mask walk runs live")
        func layoutDirtiedDuringTheMirrorWalkFallsBackToTheLiveWalk() async throws {
            guard #available(iOS 26.0, *) else { return }
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let trigger = ReadObservingLayer()
            trigger.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
            trigger.backgroundColor = UIColor.blue.cgColor
            let (host, text) = try await textAddingHost(fixture, extra: trigger)
            trigger.onRead = { [weak host] in host?.setNeedsLayout() }

            let frame = try #require(fixture.mirror.build(window: fixture.window, scale: 1))
            defer { frame.release() }
            #expect(trigger.onRead == nil, "the walk didn't read the layer")
            #expect(text.superlayer === host.layer, "the layout didn't run in build")
            #expect(frame.containsAppDefinedLayer)
            #expect(try !isRecorded(text, under: host.layer, in: frame))
            try expectMaskWalkMatchesLive(fixture, frame, masking: text)
        }

        @Test("A layer key reports a value only where it differs from a fresh layer's")
        func layerKeyReportsChangedValue() throws {
            let key = try #require(PostHogGPUMirrorCapture.PrivateLayerKey("cornerRadius"))
            let layer = CALayer()
            #expect(key.changedValue(in: layer) == nil)
            layer.cornerRadius = 8
            #expect(key.changedValue(in: layer) == NSNumber(value: 8))
            key.reset(on: layer)
            #expect(layer.cornerRadius == 0)
            #expect(PostHogGPUMirrorCapture.PrivateLayerKey("posthogNoSuchLayerKey") == nil)
        }

        // MARK: - Masks of uncommitted changes

        /// Moves `layer` down by `distance` over a long linear animation, so its presentation stays near the start while
        /// the model already sits at the end.
        private func animateDown(_ layer: CALayer, by distance: CGFloat) async throws {
            let start = layer.position
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.position.y += distance
            CATransaction.commit()
            let animation = CABasicAnimation(keyPath: "position")
            animation.fromValue = NSValue(cgPoint: start)
            animation.toValue = NSValue(cgPoint: layer.position)
            animation.duration = 1000
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            layer.add(animation, forKey: "position")
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            let presented = try #require(layer.presentation()?.position)
            #expect(abs(presented.y - start.y) < 1)
        }

        @Test("A view added under a parent mid-animation, before it commits, is never drawn unmasked, and the GPU frame masks it where the parent's presentation places it",
              arguments: [true, false])
        func uncommittedChildUnderAnimatingParentIsMasked(gpu: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let parent = UIView(frame: CGRect(x: 20, y: 20, width: 160, height: 100))
            window.addSubview(parent)
            CATransaction.flush()
            try await animateDown(parent.layer, by: 150)
            let field = secretField(CGRect(x: 10, y: 10, width: 120, height: 60))
            parent.addSubview(field)
            try #require(field.layer.presentation() == nil)
            let expected = try #require(parent.layer.presentation()).convert(field.frame, to: window.layer)

            let (image, rects) = try await capture(window, gpu: gpu, mirror: mirror, integration: PostHogReplayIntegration())
            if gpu {
                // `build` commits first, so the child has a presentation by the time masks are measured.
                #expect(rects.contains { $0.insetBy(dx: -1, dy: -1).contains(expected) })
                try expectMagentaMasked(image, rects)
            } else {
                // The presentation tree the default path renders doesn't hold the uncommitted view yet.
                #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
            }
        }

        @Test("GPU capture flushes the pending commit, so a sensitive image view cleared this turn uploads none of the old image")
        func gpuClearedImageViewUploadsNoOldImage() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            defer { sut.close() }
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let size = CGSize(width: 160, height: 80)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let photo = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.magenta.setFill()
                context.fill(CGRect(x: 10, y: 10, width: 140, height: 60))
            }
            let imageView = UIImageView(image: photo)
            imageView.frame = CGRect(x: 20, y: 40, width: 160, height: 80)
            window.addSubview(imageView)
            let symbol = UIImageView(image: UIImage(systemName: "star.fill"))
            symbol.frame = CGRect(x: 20, y: 200, width: 40, height: 40)
            window.addSubview(symbol)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            try #require(imageView.layer.presentation()?.contents != nil)
            let rects = try #require(integration.collectMaskableRects(in: window))
            try #require(rects.contains { $0.insetBy(dx: -1, dy: -1).contains(imageView.frame) })
            // Committed and unchanged, a symbol stays unmasked.
            #expect(!rects.contains { $0.intersects(symbol.frame) })

            // No run-loop turn in between: the presentation layer still holds the photo.
            imageView.image = nil

            try await expectNoUnmaskedMagenta(window, mirror: mirror, integration: integration, expect: .hidden)
        }

        @Test("GPU capture flushes the pending commit, so a masked label cleared this turn uploads none of its old text")
        func gpuClearedLabelUploadsNoOldText() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            defer { sut.close() }
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let label = UILabel(frame: CGRect(x: 20, y: 40, width: 160, height: 80))
            label.text = "SECRET"
            label.font = .boldSystemFont(ofSize: 48)
            label.textColor = .magenta
            window.addSubview(label)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            let (before, rects) = try await render(window, with: mirror, integration: integration)
            try #require(rects.contains { $0.insetBy(dx: -1, dy: -1).contains(label.frame) })
            try expectMagentaMasked(before, rects)

            // No run-loop turn in between: the layer still holds the old text's bitmap.
            label.text = ""
            try #require(label.layer.needsDisplay())

            try await expectNoUnmaskedMagenta(window, mirror: mirror, integration: integration, expect: .hidden)
        }

        @Test("GPU capture flushes the pending commit, so a masked image view cleared or switched to a symbol this turn uploads none of the old image",
              arguments: [false, true], [false, true])
        func gpuReplacedImageUploadsNoOldPixels(replacedWithSymbol: Bool, noCapture: Bool) async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeScreenshotReplaySut {
                $0.captureMethod = .gpu
                $0.maskAllImages = !noCapture
            }
            defer { sut.close() }
            let window = makeWindow()
            await prewarm(mirror, for: window)

            // Unclipped and centered, the 160x160 photo hangs past the 40x40 bounds.
            let imageView = try UIImageView(image: magentaImage(CGSize(width: 160, height: 160)))
            imageView.contentMode = .center
            imageView.clipsToBounds = false
            imageView.frame = CGRect(x: 80, y: 100, width: 40, height: 40)
            if noCapture {
                imageView.accessibilityIdentifier = "ph-no-capture"
            }
            window.addSubview(imageView)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            let (before, rects) = try await render(window, with: mirror, integration: integration)
            try expectMagentaMasked(before, rects)

            // No run-loop turn in between: the presentation layer still holds the photo.
            imageView.image = replacedWithSymbol ? UIImage(systemName: "star.fill") : nil
            try #require(imageView.layer.presentation()?.contents != nil)

            try await expectNoUnmaskedMagenta(window, mirror: mirror, integration: integration, expect: .hidden)
        }

        /// A `pixels`-sized magenta bitmap at 1x.
        private func magentaImage(_ pixels: CGSize) throws -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: pixels, format: format).image { context in
                UIColor.magenta.setFill()
                context.fill(CGRect(origin: .zero, size: pixels))
            }
            return try UIImage(cgImage: #require(image.cgImage), scale: 1, orientation: .up)
        }

        @Test("The mirror draws a still app layer whose copy traps from its model and leaves a moving one out, never copying either")
        func mirrorNeverCopiesTrappingLayers() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            try #require(!PostHogGPUMirrorCapture.isPresentationSafe(TrappingLayer.self))
            let still = TrappingView(frame: CGRect(x: 20, y: 20, width: 80, height: 80))
            still.backgroundColor = .magenta
            let moving = TrappingView(frame: CGRect(x: 20, y: 160, width: 80, height: 80))
            moving.backgroundColor = .blue
            window.addSubview(still)
            window.addSubview(moving)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await hold(moving.layer, keyPath: "position", at: NSValue(cgPoint: CGPoint(x: 140, y: 200)))

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.culledLayers.contains(ObjectIdentifier(moving.layer)))
            #expect(!frame.culledLayers.contains(ObjectIdentifier(still.layer)))
            frame.release()
            let (image, _) = try await render(window, with: mirror)
            let pixels = try Pixels(image)
            #expect(pixels[60, 60] == .magenta)
            #expect(pixels[60, 200] == .white)
            #expect(pixels[140, 200] == .white)
        }

        @Test("A layer under a static app layer is measured where Core Animation places it, through transforms, flips and anchor points",
              arguments: [false, true])
        func layerUnderStaticAppLayerIsMeasuredAsPlaced(perspective: Bool) async throws {
            let window = makeWindow()
            let app = try appLayerView()
            window.addSubview(app)
            let middle = CALayer()
            middle.bounds = CGRect(x: 7, y: -5, width: 90, height: 70)
            middle.position = CGPoint(x: 60, y: 50)
            middle.anchorPoint = CGPoint(x: 0.3, y: 0.8)
            middle.transform = CATransform3DMakeAffineTransform(CGAffineTransform(rotationAngle: 0.4).scaledBy(x: 1.2, y: 0.7))
            middle.isGeometryFlipped = true
            middle.sublayerTransform = CATransform3DTranslate(CATransform3DMakeScale(0.9, 1.1, 1), 4, -3, 0)
            let leaf = CALayer()
            leaf.bounds = CGRect(x: 3, y: 2, width: 30, height: 20)
            leaf.position = CGPoint(x: 20, y: 25)
            if perspective {
                middle.sublayerTransform.m34 = -1 / 500
                middle.anchorPointZ = 15
                leaf.transform = CATransform3DMakeRotation(0.5, 0, 1, 0)
                leaf.anchorPointZ = 10
                leaf.zPosition = 5
            }
            app.layer.addSublayer(middle)
            middle.addSublayer(leaf)
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            try #require(leaf.presentation() != nil)

            let measured = leaf.presentedRect(in: window.layer)
            let placed = leaf.convert(leaf.bounds, to: window.layer)
            #expect(measured.isExact)
            #expect([measured.rect.minX - placed.minX, measured.rect.minY - placed.minY, measured.rect.maxX - placed.maxX,
                     measured.rect.maxY - placed.maxY].allSatisfy { abs($0) < 0.01 }, "\(measured.rect) vs \(placed)")
        }

        @Test("An app layer moved since its last commit, without an animation, keeps what the screen shows masked through the settle check, or skips the frame",
              arguments: [20, 150] as [CGFloat])
        func uncommittedAppLayerMoveStaysMaskedThroughTheSettleCheck(distance: CGFloat) async throws {
            let window = makeWindow()
            let integration = PostHogReplayIntegration()
            let container = try appLayerView()
            let field = secretField(CGRect(x: 10, y: 10, width: 120, height: 60))
            container.addSubview(field)
            window.addSubview(container)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            let committed = field.convert(field.bounds, to: window)
            let sentinel = integration.collectMaskedRegions(in: window)

            // No run-loop turn in between: the model moves, the screen still shows the last commit.
            container.frame.origin.y += distance
            try #require(container.layer.animationKeys() == nil)
            let regions = integration.collectMaskedRegions(in: window)
            let verdict = PostHogReplayIntegration.settleVerdict(before: sentinel, after: regions)
            if verdict.band == .motion {
                // Too far to inflate over: the motion renderer would draw it, and it can't copy the app layer.
                #expect(window.toImage(renderer: .presentationTree) == nil)
                return
            }
            let rects = try #require(verdict.inflatedRects ?? regions?.map(\.rect))
            #expect(rects.contains { $0.insetBy(dx: -1, dy: -1).contains(committed) }, "\(rects)")
        }

        @Test("A masked view moving under a static app layer, inside a smaller ancestor, is masked where it's presented",
              arguments: [false, true])
        func movingViewUnderStaticAppLayerIsMaskedWherePresented(gpu: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let holder = UIView(frame: CGRect(x: 20, y: 20, width: 100, height: 100))
            let app = try appLayerView()
            app.frame = CGRect(x: 10, y: 10, width: 80, height: 80)
            let field = secretField(CGRect(x: 5, y: 5, width: 60, height: 30))
            app.addSubview(field)
            holder.addSubview(app)
            window.addSubview(holder)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            // Presented far below the holder, the model still inside it.
            try await hold(field.layer, keyPath: "position", at: NSValue(cgPoint: CGPoint(x: 35, y: 220)))
            try #require(app.layer.animationKeys() == nil)

            if gpu {
                try await expectNoUnmaskedMagenta(window, mirror: mirror)
            } else {
                let presented = CGRect(x: 35, y: 235, width: 60, height: 30)
                let rects = try #require(PostHogReplayIntegration().collectMaskableRects(in: window))
                #expect(rects.contains { $0.insetBy(dx: -1, dy: -1).contains(presented) }, "\(rects)")
            }
        }

        @Test("A sensitive text field or text view cleared since its last commit stays masked while it still shows the old text",
              arguments: [false, true])
        func clearedTextInputStaysMaskedUntilCommitted(textView: Bool) async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            defer { sut.close() }
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let frame = CGRect(x: 20, y: 40, width: 160, height: 80)
            let font = UIFont.boldSystemFont(ofSize: 48)
            let input: UIView
            let clear: () -> Void
            if textView {
                let view = UITextView(frame: frame)
                view.text = "SECRET"
                view.font = font
                view.textColor = .magenta
                input = view
                clear = { view.text = "" }
            } else {
                let field = UITextField(frame: frame)
                field.text = "SECRET"
                field.font = font
                field.textColor = .magenta
                input = field
                clear = { field.text = "" }
            }
            window.addSubview(input)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            let (before, rects) = try await render(window, with: mirror, integration: integration)
            try #require(rects.contains { $0.insetBy(dx: -1, dy: -1).contains(input.frame) })
            try expectMagentaMasked(before, rects)

            // No run-loop turn in between: the presentation layers still hold the old text.
            clear()

            try await expectNoUnmaskedMagenta(window, mirror: mirror, integration: integration, expect: .hidden)
        }

        /// A view whose layer, like Lottie's, is an app class with its own `init(layer:)`: the mirror copies it from its
        /// model, since it never calls `presentation()` on app classes, and leaves it out while it moves.
        private func appLayerView() throws -> UIView {
            try #require(!PostHogGPUMirrorCapture.isPresentationSafe(AppAnimatableLayer.self))
            let view = AppLayerView(frame: CGRect(x: 20, y: 20, width: 160, height: 100))
            view.backgroundColor = .lightGray
            return view
        }

        @Test("A masked view under an animating app layer is left out with it, leaving no magenta unmasked")
        func maskedViewUnderAnimatingAppLayerIsNotExposed() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let view = try appLayerView()
            view.addSubview(secretField(CGRect(x: 10, y: 10, width: 120, height: 60)))
            window.addSubview(view)
            CATransaction.flush()
            try await animateDown(view.layer, by: 150)

            try await expectNoUnmaskedMagenta(window, mirror: mirror, expect: .hidden)
        }

        @Test("An animating app layer is left out of the frame with its subtree, as culled")
        func animatingAppLayerIsLeftOutWithItsSubtree() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let view = try appLayerView()
            let marker = UIView(frame: CGRect(x: 10, y: 10, width: 120, height: 60))
            marker.backgroundColor = .blue
            view.addSubview(marker)
            window.addSubview(view)
            CATransaction.flush()
            try await animateDown(view.layer, by: 150)

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.culledLayers.contains(ObjectIdentifier(view.layer)))
            frame.release()
            let (image, rects) = try await render(window, with: mirror)
            #expect(rects.isEmpty)
            #expect(try Pixels(image).points(where: { $0 == .blue }).isEmpty)
        }

        @Test("An animating app sublayer of a masked view, drawn at its model geometry away from the mask, leaves no magenta unmasked")
        func animatingAppSublayerOfMaskedViewIsNotExposed() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let field = noCaptureView(CGRect(x: 20, y: 40, width: 120, height: 60), color: .clear)
            let secret = AppAnimatableLayer()
            secret.frame = CGRect(x: 10, y: 10, width: 100, height: 40)
            secret.backgroundColor = UIColor.magenta.cgColor
            field.layer.addSublayer(secret)
            window.addSubview(field)
            CATransaction.flush()
            try #require(!PostHogGPUMirrorCapture.isPresentationSafe(AppAnimatableLayer.self))
            // The presentation stays inside the field, the model already sits 150pt below it.
            try await animateDown(secret, by: 150)

            try await expectNoUnmaskedMagenta(window, mirror: mirror, expect: .hidden)
        }

        @Test("A masked view under an app layer moved since its last commit, without an animation, is drawn where its mask is")
        func maskedViewUnderUncommittedAppLayerMoveIsDrawnMasked() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let container = try appLayerView()
            container.addSubview(secretField(CGRect(x: 10, y: 10, width: 120, height: 60)))
            window.addSubview(container)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            try #require(container.layer.presentation() != nil)

            // No run-loop turn in between: the model moves, the presentation stays.
            container.frame.origin.y += 150
            try #require(container.layer.animationKeys() == nil)

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        private final class ViewBox {
            var view: UIView?
        }

        /// An app-layer view with magenta inset in it, as a Lottie view wrapped for SwiftUI.
        private struct AppLayerRepresentable: UIViewRepresentable {
            let box: ViewBox
            /// Also draws magenta past its bottom edge, unclipped.
            let overflows: Bool

            func makeUIView(context _: Context) -> UIView {
                let view = AppLayerView(frame: CGRect(x: 0, y: 0, width: 120, height: 60))
                view.backgroundColor = .clear
                let secret = UIView(frame: CGRect(x: 5, y: 5, width: 110, height: overflows ? 120 : 50))
                secret.backgroundColor = .magenta
                view.addSubview(secret)
                box.view = view
                return view
            }

            func updateUIView(_: UIView, context _: Context) {}
        }

        private struct MaskedAppLayerContent: View {
            let box: ViewBox
            var overflows = false

            var body: some View {
                VStack(alignment: .leading, spacing: 0) {
                    AppLayerRepresentable(box: box, overflows: overflows).frame(width: 120, height: 60).postHogMask()
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(20)
                .background(Color.white)
            }
        }

        @Test("An animating app layer in postHogMask content, drawn at its model geometry away from the reporter's mask, leaves no magenta unmasked")
        func animatingAppLayerInPostHogMaskContentIsNotExposed() async throws {
            let mirror = try makeMirror()
            let window = makeSceneWindow()
            defer { closeSceneWindow(window) }
            await prewarm(mirror, for: window)
            let content = try await hostMaskedAppLayerContent(in: window, mirror: mirror)

            // The presentation stays under the reporter, the model already sits 150pt below it.
            try await animateDown(content.layer, by: 150)

            try await expectNoUnmaskedMagenta(window, mirror: mirror, expect: .hidden)
        }

        /// A window in the test host's scene, which SwiftUI content needs to lay out. Close it with `closeSceneWindow`.
        private func makeSceneWindow() -> UIWindow {
            let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first.map(UIWindow.init(windowScene:)) ?? makeWindow()
            window.frame = CGRect(x: 0, y: 0, width: 200, height: 300)
            window.backgroundColor = .white
            window.isHidden = false
            return window
        }

        private func closeSceneWindow(_ window: UIWindow) {
            window.isHidden = true
            window.rootViewController = nil
        }

        /// Hosts `MaskedAppLayerContent` in `window` and returns its app-layer view, laid out and masked by its
        /// reporter sibling.
        private func hostMaskedAppLayerContent(in window: UIWindow, mirror: PostHogGPUMirrorCapture, overflows: Bool = false) async throws -> UIView {
            let box = ViewBox()
            window.rootViewController = UIHostingController(rootView: MaskedAppLayerContent(box: box, overflows: overflows))
            window.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 300_000_000)
            let content = try #require(box.view)
            try #require(content.window === window)
            try #require(!PostHogGPUMirrorCapture.isPresentationSafe(type(of: content.layer)))
            let contentRect = content.convert(content.bounds, to: window)
            let frame = try #require(mirror.build(window: window, scale: 1))
            let initial = try #require(PostHogReplayIntegration().maskableRects(for: frame, in: window).rects)
            frame.release()
            try #require(initial.contains { $0.insetBy(dx: -1, dy: -1).contains(contentRect) })
            // The reporter is the content's sibling, not its ancestor.
            var ancestor = content.superview
            while let current = ancestor {
                try #require(!(current is PostHogMaskReporterUIView))
                ancestor = current.superview
            }
            return content
        }

        @Test("postHogMask content animating away under a static app layer is masked in the GPU mirror")
        func contentMovingUnderStaticAppLayerIsMaskedInMirror() async throws {
            let mirror = try makeMirror()
            let window = makeSceneWindow()
            defer { closeSceneWindow(window) }
            await prewarm(mirror, for: window)
            let content = try await hostMaskedAppLayerContent(in: window, mirror: mirror)
            let secret = try #require(content.subviews.first)
            try await animateDown(secret.layer, by: 150)
            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @Test("A static app layer in postHogMask content is drawn under the reporter's mask")
        func staticAppLayerInPostHogMaskContentIsDrawn() async throws {
            let mirror = try makeMirror()
            let window = makeSceneWindow()
            defer { closeSceneWindow(window) }
            await prewarm(mirror, for: window)
            _ = try await hostMaskedAppLayerContent(in: window, mirror: mirror)

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @Test("What an animating app layer in postHogMask content draws past its bounds is left out with it")
        func unclippedDescendantOfAnimatingAppLayerInPostHogMaskContentIsLeftOut() async throws {
            let mirror = try makeMirror()
            let window = makeSceneWindow()
            defer { closeSceneWindow(window) }
            await prewarm(mirror, for: window)
            let content = try await hostMaskedAppLayerContent(in: window, mirror: mirror, overflows: true)

            try await animateDown(content.layer, by: 150)

            try await expectNoUnmaskedMagenta(window, mirror: mirror, expect: .hidden)
        }

        @Test("An app layer in postHogMask content presented out of its ancestor, its model still under the reporter, is left out")
        func appLayerAnimatingOutOfItsAncestorInPostHogMaskContentIsLeftOut() async throws {
            let mirror = try makeMirror()
            let window = makeSceneWindow()
            defer { closeSceneWindow(window) }
            await prewarm(mirror, for: window)
            let content = try await hostMaskedAppLayerContent(in: window, mirror: mirror)

            var outside = content.layer.position
            outside.y += 180
            try await hold(content.layer, keyPath: "position", at: NSValue(cgPoint: outside))

            try await expectNoUnmaskedMagenta(window, mirror: mirror, expect: .hidden)
        }

        @Test("A full-window cover under a static app layer, with a postHogMask reporter in it, is drawn instead of skipping the frame")
        func coverUnderStaticAppLayerWithReporterIsDrawn() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let presenter = CoveredController()
            window.rootViewController = presenter
            defer { window.rootViewController = nil }
            presenter.view.frame = window.bounds
            presenter.view.addSubview(secretField(CGRect(x: 20, y: 200, width: 120, height: 60)))
            let container = try appLayerView()
            container.frame = window.bounds
            let cover = UIViewController()
            cover.view.frame = container.bounds
            cover.view.backgroundColor = .white
            let secret = UIView(frame: CGRect(x: 20, y: 40, width: 120, height: 60))
            secret.backgroundColor = .magenta
            // Larger than the secret: masks are drawn with rounded corners.
            let reporter = PostHogMaskReporterUIView(frame: secret.frame.insetBy(dx: -8, dy: -8))
            cover.view.addSubview(secret)
            cover.view.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            container.addSubview(cover.view)
            presenter.cover = cover
            window.addSubview(container)
            window.layoutIfNeeded()
            CATransaction.flush()
            try #require(PostHogPresentationCover.frontmostFullWindowCover(in: window) === cover.view)

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @available(iOS 26.0, *)
        @Test("SwiftUI text, a bare layer, under a static app layer is drawn where its mask is")
        func swiftUITextUnderStaticAppLayerIsDrawn() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            defer { sut.close() }
            let window = makeSceneWindow()
            defer { closeSceneWindow(window) }
            await prewarm(mirror, for: window)

            let root = UIViewController()
            root.view = try appLayerView()
            root.view.backgroundColor = .white
            let text = Text("SECRET").font(.system(size: 44, weight: .heavy)).foregroundColor(Color(UIColor.magenta))
            let host = UIHostingController(rootView: text)
            host.view.backgroundColor = .clear
            root.addChild(host)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            window.rootViewController = root
            root.view.frame = window.bounds
            host.view.frame = CGRect(x: 10, y: 40, width: 180, height: 80)
            window.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 300_000_000)

            try await expectNoUnmaskedMagenta(window, mirror: mirror, integration: integration)
        }

        @Test("A masked view under an app layer animating only its opacity is drawn where its masks are, not hidden")
        func maskedViewUnderAppLayerAnimatingOpacityStillDraws() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let view = try appLayerView()
            view.addSubview(secretField(CGRect(x: 10, y: 10, width: 120, height: 60)))
            window.addSubview(view)
            CATransaction.flush()
            try await hold(view.layer, keyPath: "opacity", at: Float(1))

            let (image, rects) = try await render(window, with: mirror)
            try expectMagentaMasked(image, rects)
        }

        /// Holds `layer`'s `keyPath` at `value` for the whole capture, whatever the model says.
        private func hold(_ layer: CALayer, keyPath: String, at value: Any) async throws {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = value
            animation.toValue = value
            animation.duration = 1000
            animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - 1
            layer.add(animation, forKey: keyPath)
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        /// Reports a cover as presented without presenting it, which a window outside a scene can't.
        private final class CoveredController: UIViewController {
            var cover: UIViewController?
            override var presentedViewController: UIViewController? { cover }
        }

        /// A full-window cover whose app layer the mirror leaves out as it moves, over a presenter with a masked view.
        private func animatingAppLayerCover(in window: UIWindow) async throws -> UIView {
            let presenter = CoveredController()
            window.rootViewController = presenter
            presenter.view.frame = window.bounds
            presenter.view.addSubview(secretField(CGRect(x: 20, y: 200, width: 120, height: 60)))
            let cover = UIViewController()
            cover.view = try appLayerView()
            // Taller than the window, so it still covers the window from where the model has moved to.
            cover.view.frame = window.bounds.insetBy(dx: 0, dy: -30)
            cover.view.addSubview(secretField(CGRect(x: 20, y: 70, width: 120, height: 60)))
            presenter.cover = cover
            window.addSubview(cover.view)
            CATransaction.flush()
            let presented = cover.view.layer.position
            cover.view.layer.position.y += 20
            try await hold(cover.view.layer, keyPath: "position", at: NSValue(cgPoint: presented))
            // Its presentation can't be read without copying the app layer, so it isn't measured as a cover.
            try #require(PostHogPresentationCover.frontmostFullWindowCover(in: window) == nil)
            try #require(PostHogPresentationCover.unreadablePresentedViews(in: window).contains { $0 === cover.view })
            window.layoutIfNeeded()
            return cover.view
        }

        @Test("A full-window cover drawn by an animating app layer falls back to the default capture instead of dropping the cover")
        func animatingAppLayerCoverFallsBack() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            defer { window.rootViewController = nil }
            let cover = try await animatingAppLayerCover(in: window)

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.culledLayers.contains(ObjectIdentifier(cover.layer)))
            frame.release()
            try await expectNoUnmaskedMagenta(window, mirror: mirror, expect: .fallback)
        }

        @Test("A full-window cover presenting a view the mirror leaves out, under an animating app layer, falls back to the default capture")
        func readableCoverPresentingUnreadableViewFallsBack() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let presenter = CoveredController()
            window.rootViewController = presenter
            defer { window.rootViewController = nil }
            presenter.view.frame = window.bounds
            let outer = CoveredController()
            outer.view.frame = window.bounds
            outer.view.backgroundColor = .white
            presenter.cover = outer
            window.addSubview(outer.view)
            let inner = UIViewController()
            inner.view = try appLayerView()
            inner.view.frame = window.bounds.insetBy(dx: 0, dy: -30)
            inner.view.addSubview(secretField(CGRect(x: 20, y: 70, width: 120, height: 60)))
            outer.cover = inner
            outer.view.addSubview(inner.view)
            CATransaction.flush()
            let presented = inner.view.layer.position
            inner.view.layer.position.y += 20
            try await hold(inner.view.layer, keyPath: "position", at: NSValue(cgPoint: presented))
            try #require(PostHogPresentationCover.frontmostFullWindowCover(in: window) === outer.view)

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            try #require(frame.culledLayers.contains(ObjectIdentifier(inner.view.layer)))
            #expect(PostHogReplayIntegration().maskableRects(for: frame, in: window) == .fallback)
        }

        @Test("A full-window cover under a far-culled container falls back to the default capture instead of exposing the presenter")
        func farCulledCoverFallsBack() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            defer { window.rootViewController = nil }
            let container = try farCulledCover(in: window)

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            try #require(frame.culledLayers.contains(ObjectIdentifier(container.layer)))
            #expect(PostHogReplayIntegration().maskableRects(for: frame, in: window) == .fallback)
        }

        /// A full-window cover over a presenter with a masked view, under a container placed far enough off screen for
        /// the mirror to leave it out. Returns the container.
        private func farCulledCover(in window: UIWindow) throws -> UIView {
            let presenter = CoveredController()
            window.rootViewController = presenter
            presenter.view.frame = window.bounds
            presenter.view.addSubview(secretField(CGRect(x: 20, y: 200, width: 120, height: 60)))
            let offset = window.bounds.height * 10
            let container = UIView(frame: window.bounds.offsetBy(dx: 0, dy: offset))
            let cover = UIViewController()
            cover.view.frame = window.bounds.offsetBy(dx: 0, dy: -offset)
            cover.view.backgroundColor = .white
            cover.view.addSubview(secretField(CGRect(x: 20, y: 40, width: 120, height: 60)))
            container.addSubview(cover.view)
            presenter.cover = cover
            window.addSubview(container)
            window.layoutIfNeeded()
            try #require(PostHogPresentationCover.frontmostFullWindowCover(in: window) === cover.view)
            return container
        }

        @Test("A masked view whose shadow is fading out, the model already at no shadow, keeps the shadow it still draws masked")
        func fadingShadowOfMaskedViewIsMasked() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let field = secretField(CGRect(x: 20, y: 40, width: 120, height: 60))
            field.layer.shadowColor = UIColor.magenta.cgColor
            field.layer.shadowRadius = 0
            field.layer.shadowOffset = CGSize(width: 0, height: 100)
            field.layer.shadowOpacity = 0
            window.addSubview(field)
            CATransaction.flush()
            try await hold(field.layer, keyPath: "shadowOpacity", at: Float(1))
            try #require(field.layer.presentation()?.shadowOpacity == 1)

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @available(iOS 26.0, *)
        @Test("Corners UIKit rounds per corner, leaving cornerRadius at 0, are rounded in the copy")
        func perCornerRadiiAreCopied() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let card = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 80))
            card.backgroundColor = .blue
            card.cornerConfiguration = .corners(radius: .fixed(30))
            window.addSubview(card)
            #expect(card.layer.cornerRadius == 0)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[22, 22] == .white)
            #expect(pixels[137, 97] == .white)
            #expect(pixels[80, 60] == .blue)
            #expect(pixels[80, 21] == .blue)
        }

        @Test("A NaN corner radius, UIKit's capsule, is drawn as a capsule")
        func nanCornerRadiusIsCapsule() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let platter = CALayer()
            platter.frame = CGRect(x: 20, y: 100, width: 160, height: 60)
            platter.backgroundColor = UIColor.blue.cgColor
            platter.cornerRadius = .nan
            window.layer.addSublayer(platter)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[100, 130] == .blue)
            #expect(pixels[22, 102] == .white)
            #expect(pixels[177, 157] == .white)
            #expect(pixels[100, 101] == .blue)
        }

        @Test("Template images keep their tint in the copy")
        func templateImagesKeepTheirTint() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let symbol = UIImage(systemName: "square.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 40))
            let imageView = UIImageView(image: symbol)
            imageView.tintColor = .red
            imageView.contentMode = .center
            imageView.frame = CGRect(x: 20, y: 20, width: 160, height: 160)
            window.addSubview(imageView)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[100, 100] == .red)
            // Centred at its own size, not stretched to the view.
            #expect(pixels[25, 25] == .white)
            #expect(pixels[175, 175] == .white)
        }

        /// The shape Liquid Glass builds: a backdrop with the glass background filter over a signed-distance-field shape.
        /// Built from the private classes because UIKit only builds real glass in a window with a scene.
        private func makeGlass(frame: CGRect, cornerRadius: CGFloat, filter: String) throws -> CALayer {
            let backdropClass = try #require(NSClassFromString("CABackdropLayer") as? CALayer.Type)
            let shapeClass = try #require(NSClassFromString("CASDFElementLayer") as? CALayer.Type)
            let filterClass: AnyObject = try #require(NSClassFromString("CAFilter"))
            let glassFilter = try #require(filterClass.perform(NSSelectorFromString("filterWithType:"), with: filter)?.takeUnretainedValue())
            let backdrop = backdropClass.init()
            backdrop.frame = frame
            backdrop.filters = [glassFilter]
            backdrop.setValue(true, forKey: "tracksLuma")
            backdrop.setValue(6, forKey: "marginWidth")
            let shape = shapeClass.init()
            shape.frame = backdrop.bounds
            shape.cornerRadius = cornerRadius
            backdrop.addSublayer(shape)
            return backdrop
        }

        /// Glass without luminance tracking or a sampling margin, over a shape whose output range ends at
        /// `outputMaximum`: a sheet's when that's tens of points, clear glass's when it's 1.
        private func makeUntrackedGlass(frame: CGRect, outputMaximum: Double, marginWidth: Double = 0) throws -> CALayer {
            let backdrop = try makeGlass(frame: frame, cornerRadius: 20, filter: "glassBackground")
            backdrop.setValue(false, forKey: "tracksLuma")
            backdrop.setValue(marginWidth, forKey: "marginWidth")
            let sdfClass = try #require(NSClassFromString("CASDFLayer") as? CALayer.Type)
            let outputClass = try #require(NSClassFromString("CASDFOutputEffect") as? NSObject.Type)
            let output = outputClass.init()
            output.setValue(outputMaximum, forKey: "maximum")
            let sdf = sdfClass.init()
            sdf.frame = backdrop.bounds
            sdf.setValue(output, forKey: "effect")
            sdf.sublayers = backdrop.sublayers
            backdrop.sublayers = [sdf]
            return backdrop
        }

        @Test("A sheet's glass, which shares clear glass's zero margin, fills like regular glass, not clear")
        func sheetGlassIsNotClear() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeUntrackedGlass(frame: CGRect(x: 20, y: 40, width: 160, height: 80), outputMaximum: 34))
            window.layer.addSublayer(try makeUntrackedGlass(frame: CGRect(x: 20, y: 160, width: 160, height: 80), outputMaximum: 1))

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[100, 80].green > 200)
            #expect(pixels[100, 200].green < 120)
        }

        @Test("iOS 27's clear glass, with a half-point margin and an output range ending past 1, still fills as clear")
        func clearGlassWithSmallMarginIsClear() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeUntrackedGlass(frame: CGRect(x: 20, y: 40, width: 160, height: 80), outputMaximum: 8.9, marginWidth: 16))
            window.layer.addSublayer(try makeUntrackedGlass(frame: CGRect(x: 20, y: 160, width: 160, height: 80), outputMaximum: 1.53, marginWidth: 0.53))

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[100, 80].green > 200)
            #expect(pixels[100, 200].green < 120)
        }

        @Test("Panel-sized glass (sheets, alerts) draws as a blurred system material; control-sized keeps the flat fill")
        func panelGlassDrawsAsBackdropMaterial() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .green)
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 10, y: 10, width: 180, height: 150), cornerRadius: 20, filter: "glassBackground"))
            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 20, y: 200, width: 160, height: 60), cornerRadius: 30, filter: "glassBackground"))

            let pixels = try await Pixels(render(window, with: mirror).0)
            // The material maps green to about (141, 255, 141); 0.6 white over green would be (153, 255, 153).
            let panel = pixels[100, 85]
            #expect((132 ... 148).contains(panel.red) && panel.green > 235 && (132 ... 148).contains(panel.blue), "\(panel)")
            // Rounded like the shape.
            #expect(pixels[11, 11] == RGBA(red: 0, green: 255, blue: 0, alpha: 255))
            // 0.85 white over green.
            let control = pixels[100, 230]
            #expect(control.red > 200 && control.blue > 200)
        }

        @Test("Light panel glass over a light grey comes out a lighter grey, as on screen, not white")
        func lightPanelGlassOverGreyIsNotWhite() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: UIColor(white: 0.8, alpha: 1))
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 10, y: 10, width: 180, height: 150), cornerRadius: 20, filter: "glassBackground"))

            // iOS 26 draws a sheet over a dimmed white page (204) at about 236.
            let panel = try await Pixels(render(window, with: mirror).0)[100, 85]
            #expect([panel.red, panel.green, panel.blue].allSatisfy { (226 ... 246).contains($0) }, "\(panel)")
        }

        @Test("Panel glass at the edge of the window keeps its colour up to the edge instead of fading")
        func panelGlassAtWindowEdgeDoesNotFade() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .green)
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 0, y: 10, width: 180, height: 150), cornerRadius: 20, filter: "glassBackground"))

            let pixels = try await Pixels(render(window, with: mirror).0)
            let interior = pixels[100, 85]
            let edge = pixels[1, 85]
            let difference = [(edge.red, interior.red), (edge.green, interior.green), (edge.blue, interior.blue)]
                .map { abs(Int($0.0) - Int($0.1)) }.max() ?? 0
            #expect(difference <= 4, "edge \(edge) vs interior \(interior)")
        }

        @Test("Untinted glass controls in dark mode read as dark grey over black, not black")
        func darkGlassControlIsDarkGrey() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .black)
            window.overrideUserInterfaceStyle = .dark
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 20, y: 100, width: 160, height: 60), cornerRadius: 30, filter: "glassBackground"))

            // iOS 26 draws regular glass over black at about (19, 19, 19) to (25, 25, 25).
            let pixel = try await Pixels(render(window, with: mirror).0)[100, 130]
            #expect((15 ... 30).contains(pixel.red) && pixel.red == pixel.green && pixel.green == pixel.blue, "\(pixel)")
        }

        @Test("Untinted dark glass in a bar reads lighter than on a button, as iOS 26 draws it")
        func darkGlassInBarIsLighterThanButton() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .black)
            window.overrideUserInterfaceStyle = .dark
            await prewarm(mirror, for: window)

            final class FloatingBarContainer: UIView {}
            let bar = FloatingBarContainer(frame: CGRect(x: 20, y: 200, width: 160, height: 60))
            bar.addSubview(try makeGlassGroup(frame: bar.bounds, tinted: false))
            window.addSubview(bar)
            window.addSubview(try makeGlassGroup(frame: CGRect(x: 20, y: 100, width: 160, height: 60), tinted: false))

            // iOS 26 over black: about 25 for a tab bar platter or bar item, 19 for a glass button.
            let pixels = try await Pixels(render(window, with: mirror).0)
            let barPixel = pixels[100, 230], buttonPixel = pixels[100, 130]
            #expect((24 ... 30).contains(barPixel.red), "\(barPixel)")
            #expect((18 ... 23).contains(buttonPixel.red), "\(buttonPixel)")
        }

        @Test("Glass without a view of its own (SwiftUI) takes dark mode from the nearest view above it")
        func darkPanelGlassUsesDarkMaterial() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .green)
            window.overrideUserInterfaceStyle = .dark
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 10, y: 10, width: 180, height: 150), cornerRadius: 20, filter: "glassBackground"))

            // The dark material maps green to about (0, 127, 0); the light one would brighten it.
            let panel = try await Pixels(render(window, with: mirror).0)[100, 85]
            #expect(panel.red < 20 && (115 ... 140).contains(panel.green) && panel.blue < 20)
        }

        @Test("Liquid Glass draws as a flat translucent fill in its shape instead of nothing")
        func liquidGlassDrawsAsFlatFill() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 20, y: 100, width: 160, height: 60), cornerRadius: 30,
                                                   filter: "glassBackground"))
            // Other backdrops keep their own rendering and get no fill.
            window.layer.addSublayer(try makeGlass(frame: CGRect(x: 20, y: 200, width: 160, height: 60), cornerRadius: 30,
                                                   filter: "gaussianBlur"))

            let pixels = try await Pixels(render(window, with: mirror).0)
            let inside = pixels[100, 130]
            #expect(inside.red > 200 && inside.green > 150 && inside.blue > 150)
            // Rounded like the shape: the frame's corner stays outside it.
            #expect(pixels[21, 101] == .red)
            #expect(pixels[10, 130] == .red)
            #expect(pixels[100, 230].green < 60)
        }

        /// UIKit's glass built from views, so the shape can find the control that owns it: a group holding a material
        /// with the glass background over the shape and, for tinted glass, a sibling layer composited `destIn`.
        /// `untintedShapes` share the group, as a toolbar's plain buttons share it with a tinted one: the tint layer keeps
        /// their outlines hidden.
        private func makeGlassGroup(frame: CGRect, tinted: Bool, tintMatrix: [Float]? = nil, tintedShape: CGRect? = nil,
                                    untintedShapes: [CGRect] = []) throws -> UIView
        {
            let filterClass: AnyObject = try #require(NSClassFromString("CAFilter"))
            let glassFilter = try #require(filterClass.perform(NSSelectorFromString("filterWithType:"), with: "glassBackground")?.takeUnretainedValue())
            let group = UIView(frame: frame)
            let material = UIView(frame: group.bounds)
            let backdrop = GlassBackdropView(frame: group.bounds)
            backdrop.layer.filters = [glassFilter]
            backdrop.layer.setValue(true, forKey: "tracksLuma")
            backdrop.layer.setValue(6, forKey: "marginWidth")
            let tintedFrame = tintedShape ?? group.bounds
            for shapeFrame in [tintedFrame] + untintedShapes {
                let shape = GlassShapeView(frame: shapeFrame)
                shape.layer.cornerRadius = shapeFrame.height / 2
                backdrop.addSubview(shape)
            }
            material.addSubview(backdrop)
            group.addSubview(material)
            if tinted {
                // The tint is a gradient shape drawn through the colour matrix; the shape it's cut to is composited `destIn`.
                let tintMaterial = GlassSDFView(frame: group.bounds)
                let gradientClass = try #require(NSClassFromString("CASDFGradientEffect") as? NSObject.Type)
                tintMaterial.layer.setValue(gradientClass.init(), forKey: "effect")
                let tintCutout = UIView(frame: group.bounds)
                tintCutout.layer.compositingFilter = "destIn"
                for shapeFrame in [tintedFrame] + untintedShapes {
                    let outline = GlassShapeView(frame: shapeFrame)
                    outline.isHidden = shapeFrame != tintedFrame
                    tintCutout.addSubview(outline)
                }
                tintMaterial.addSubview(tintCutout)
                if var tintMatrix {
                    let matrixFilter = try #require(filterClass.perform(NSSelectorFromString("filterWithType:"), with: "vibrantColorMatrix")?
                        .takeUnretainedValue() as? NSObject)
                    let value = NSValue(bytes: &tintMatrix, objCType: "{CAColorMatrix=ffffffffffffffffffff}")
                    matrixFilter.setValue(value, forKey: "inputColorMatrix")
                    tintMaterial.layer.filters = [matrixFilter]
                }
                group.addSubview(tintMaterial)
            }
            return group
        }

        @Test("Tinted glass takes the tint its material's colour matrix gives the light background, before any owner's tint")
        func tintedGlassTakesMaterialTint() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            // Luminance weights scaled per channel plus offsets, as SwiftUI builds `.glassEffect(.regular.tint(.orange))`:
            // white maps to (1, 0.5, 0).
            let orange: [Float] = [0.06, 0.2, 0.02, 0, 0.72,
                                   0.05, 0.15, 0.0, 0, 0.3,
                                   0, 0, 0, 0, 0,
                                   0, 0, 0, 1, 0]
            let button = UIButton(type: .custom)
            button.frame = CGRect(x: 20, y: 100, width: 160, height: 60)
            button.tintColor = .blue
            button.addSubview(try makeGlassGroup(frame: button.bounds, tinted: true, tintMatrix: orange))
            window.addSubview(button)

            let pixel = try await Pixels(render(window, with: mirror).0)[100, 130]
            #expect(pixel.red > 245 && (118 ... 137).contains(pixel.green) && pixel.blue < 10)
        }

        @Test("In dark mode the tint is what the colour matrix gives the dark background, not white")
        func darkTintedGlassAppliesMatrixToDarkBackground() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            window.overrideUserInterfaceStyle = .dark
            await prewarm(mirror, for: window)

            // iOS 26's dark prominent-glass blue: black maps to (0, 0.559, 1), white to a lighter (0.17, 0.63, 0.97).
            let blue: [Float] = [0.043, 0.146, 0.015, 0, -0.031,
                                 0.014, 0.048, 0.005, 0, 0.559,
                                 -0.008, -0.027, -0.003, 0, 1.006,
                                 0, 0, 0, 1, 0]
            let button = UIButton(type: .custom)
            button.frame = CGRect(x: 20, y: 100, width: 160, height: 60)
            button.addSubview(try makeGlassGroup(frame: button.bounds, tinted: true, tintMatrix: blue))
            window.addSubview(button)

            let pixel = try await Pixels(render(window, with: mirror).0)[100, 130]
            #expect(pixel.red < 10 && (135 ... 150).contains(pixel.green) && pixel.blue > 245)
        }

        @Test("Only the glass shapes the tint layer outlines are tinted, when one group holds several")
        func sharedGlassGroupTintsOnlyItsTintedShape() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            let blue: [Float] = [0, 0, 0, 0, 0,
                                 0, 0, 0, 0, 0,
                                 0, 0, 0, 0, 1,
                                 0, 0, 0, 1, 0]
            let group = try makeGlassGroup(frame: CGRect(x: 10, y: 100, width: 180, height: 60), tinted: true, tintMatrix: blue,
                                           tintedShape: CGRect(x: 100, y: 0, width: 80, height: 60),
                                           untintedShapes: [CGRect(x: 0, y: 0, width: 60, height: 60)])
            window.addSubview(group)

            let pixels = try await Pixels(render(window, with: mirror).0)
            let plain = pixels[40, 130], tinted = pixels[150, 130]
            #expect(plain.red > 230 && plain.green > 190 && plain.blue > 190)
            #expect(tinted.red < 20 && tinted.green < 20 && tinted.blue > 230)
        }

        private static func isGrey(_ pixel: RGBA) -> Bool {
            max(pixel.red, pixel.green, pixel.blue) - min(pixel.red, pixel.green, pixel.blue) < 20 && (90 ... 200).contains(pixel.red)
        }

        @Test("Tinted glass takes the tint of the button it belongs to")
        func tintedGlassTakesButtonTint() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            let button = UIButton(type: .custom)
            button.frame = CGRect(x: 20, y: 100, width: 160, height: 60)
            button.tintColor = .red
            button.addSubview(try makeGlassGroup(frame: button.bounds, tinted: true))
            window.addSubview(button)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[100, 130] == .red)
        }

        @available(iOS 15.0, *)
        @Test("Glass with a white label, or tinted with no tint to read, is grey so its label still reads")
        func untintableGlassContrastsWithItsLabel() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            window.overrideUserInterfaceStyle = .light
            await prewarm(mirror, for: window)

            window.addSubview(try makeGlassGroup(frame: CGRect(x: 20, y: 20, width: 160, height: 60), tinted: true))
            var configuration = UIButton.Configuration.plain()
            configuration.baseForegroundColor = .white
            let button = UIButton(configuration: configuration)
            button.frame = CGRect(x: 20, y: 100, width: 160, height: 60)
            button.addSubview(try makeGlassGroup(frame: button.bounds, tinted: false))
            window.addSubview(button)
            // Plain glass with a dark label keeps the light fill.
            window.addSubview(try makeGlassGroup(frame: CGRect(x: 20, y: 200, width: 160, height: 60), tinted: false))

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(Self.isGrey(pixels[100, 50]))
            #expect(Self.isGrey(pixels[100, 130]))
            #expect(pixels[100, 230].red > 230 && pixels[100, 230].green > 230)
        }

        @Test("Tinted-image contents, which SwiftUI draws text on glass into, are shared with the copy")
        func tintedImageContentsAreShared() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            let image = try #require(context.makeImage())
            let tintedImageClass: AnyObject = try #require(NSClassFromString("CATintedImage"))
            let tinted = try #require(tintedImageClass.perform(NSSelectorFromString("tintedImageWithCGImage:tint:"), with: image,
                                                               with: UIColor.red.cgColor)?.takeUnretainedValue())
            let layer = CALayer()
            layer.frame = CGRect(x: 20, y: 20, width: 100, height: 100)
            layer.contents = tinted
            window.layer.addSublayer(layer)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[70, 70] != .white)
            #expect(pixels[150, 150] == .white)
        }

        // MARK: - Portals

        private func makePortal(showing source: CALayer, frame: CGRect, matchesPosition: Bool = true, matchesTransform: Bool = true,
                                sourceContextId: UInt32 = 0, hidesSource: Bool = true) throws -> CALayer
        {
            let portalClass = try #require(NSClassFromString("CAPortalLayer") as? CALayer.Type)
            let portal = portalClass.init()
            portal.frame = frame
            portal.masksToBounds = true
            portal.setValue(source, forKey: "sourceLayer")
            portal.setValue(hidesSource, forKey: "hidesSourceLayer")
            portal.setValue(matchesPosition, forKey: "matchesPosition")
            portal.setValue(matchesTransform, forKey: "matchesTransform")
            portal.setValue(sourceContextId, forKey: "sourceContextId")
            return portal
        }

        private func count(_ pixels: Pixels, in rect: CGRect, where predicate: (RGBA) -> Bool) -> Int {
            var count = 0
            for y in Int(rect.minY) ..< Int(rect.maxY) {
                for x in Int(rect.minX) ..< Int(rect.maxX) where predicate(pixels[x, y]) {
                    count += 1
                }
            }
            return count
        }

        @Test("A matched portal draws a source clipped away where it sits, and the source stays masked")
        func matchedPortalContentStaysMasked() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            // The secret sits outside its clipping parent, so nothing of it shows where it sits.
            let clipper = UIView(frame: CGRect(x: 10, y: 200, width: 40, height: 40))
            clipper.clipsToBounds = true
            // Inset inside its masked field, as text is: masks are drawn with rounded corners.
            let field = noCaptureView(CGRect(x: 10, y: -150, width: 120, height: 60), color: .clear)
            let secret = UIView(frame: field.bounds.insetBy(dx: 5, dy: 5))
            secret.backgroundColor = .magenta
            field.addSubview(secret)
            clipper.addSubview(field)
            window.addSubview(clipper)
            let fieldRect = field.convert(field.bounds, to: window)
            let secretRect = secret.convert(secret.bounds, to: window)
            window.layer.addSublayer(try makePortal(showing: field.layer, frame: fieldRect))
            window.layoutIfNeeded()

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.culledLayers.contains(ObjectIdentifier(field.layer)))
            #expect(frame.portalSources.contains { $0.view === field && $0.portalRect == nil })
            frame.release()

            let (image, rects) = try await render(window, with: mirror)
            let pixels = try Pixels(image)
            #expect(count(pixels, in: secretRect, where: Self.isMagenta) > Int(secretRect.width * secretRect.height) * 9 / 10)
            #expect(rects.contains(fieldRect))

            let masked = try Pixels(#require(RRScreenshotFrame.maskImage(UIImage(cgImage: image), maskableWidgets: rects, pixelScale: 1)?.cgImage))
            #expect(masked.points(where: Self.isMagenta).isEmpty)
        }

        @Test("A matched portal that hides its source leaves the source out where the portal doesn't show it")
        func hidingPortalLeavesSourceOut() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 100, width: 120, height: 60))
            source.backgroundColor = .blue
            window.addSubview(source)
            // Over the left half only.
            window.layer.addSublayer(try makePortal(showing: source.layer, frame: CGRect(x: 20, y: 100, width: 60, height: 60)))

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[50, 130] == .blue)
            #expect(pixels[110, 130] == .white)
        }

        @Test("A source shown by two matched portals is drawn by each")
        func sourceSharedByTwoPortals() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 100, width: 120, height: 60))
            source.backgroundColor = .blue
            window.addSubview(source)
            window.layer.addSublayer(try makePortal(showing: source.layer, frame: CGRect(x: 20, y: 100, width: 40, height: 60)))
            window.layer.addSublayer(try makePortal(showing: source.layer, frame: CGRect(x: 100, y: 100, width: 40, height: 60)))

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[40, 130] == .blue)
            #expect(pixels[120, 130] == .blue)
            #expect(pixels[80, 130] == .white)
        }

        @Test("Portals that don't show their source in place, or show another context's, stay out of the frame",
              arguments: [(false, true, 0), (true, false, 0), (true, true, 7), (false, false, 7)] as [(Bool, Bool, UInt32)])
        func unmatchedPortalsStayOut(matchesPosition: Bool, matchesTransform: Bool, sourceContextId: UInt32) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let secret = noCaptureView(CGRect(x: 20, y: 20, width: 60, height: 40))
            window.addSubview(secret)
            let portalRect = CGRect(x: 100, y: 200, width: 60, height: 40)
            let portal = try makePortal(showing: secret.layer, frame: portalRect, matchesPosition: matchesPosition,
                                        matchesTransform: matchesTransform, sourceContextId: sourceContextId, hidesSource: false)
            #expect((portal.value(forKey: "sourceContextId") as? NSNumber)?.uint32Value == sourceContextId)
            window.layer.addSublayer(portal)

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.portalSources.isEmpty)
            frame.release()

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(count(pixels, in: portalRect, where: Self.isMagenta) == 0)
            #expect(Self.isMagenta(pixels[50, 40]))
        }

        /// A portal that shows its source at its own position, as SwiftUI's glass shows its text: the source's bounds
        /// land on the portal's.
        private func makeLensPortal(showing source: UIView, frame: CGRect) throws -> CALayer {
            try makePortal(showing: source.layer, frame: frame, matchesPosition: false, matchesTransform: false)
        }

        private func maskedPixels(_ image: CGImage, _ rects: [CGRect]) throws -> Pixels {
            try maskedPixels(UIImage(cgImage: image), rects)
        }

        private func maskedPixels(_ image: UIImage, _ rects: [CGRect]) throws -> Pixels {
            try Pixels(#require(RRScreenshotFrame.maskImage(image, maskableWidgets: rects, pixelScale: image.scale)?.cgImage))
        }

        @Test("A lens portal draws its source on the portal, and masked text in it masks the whole portal and where it sits")
        func lensPortalWithMaskedTextMasksWholePortal() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let field = noCaptureView(CGRect(x: 10, y: 10, width: 100, height: 40), color: .clear)
            let secret = UIView(frame: field.bounds.insetBy(dx: 5, dy: 5))
            secret.backgroundColor = .magenta
            field.addSubview(secret)
            source.addSubview(field)
            window.addSubview(source)
            let portalRect = CGRect(x: 40, y: 180, width: 120, height: 60)
            window.layer.addSublayer(try makeLensPortal(showing: source, frame: portalRect))

            let (image, rects) = try await render(window, with: mirror)
            let pixels = try Pixels(image)
            // Hidden where it sits, drawn on the portal at the field's offset in the source.
            #expect(count(pixels, in: CGRect(x: 35, y: 35, width: 90, height: 30), where: Self.isMagenta) == 0)
            #expect(count(pixels, in: CGRect(x: 55, y: 195, width: 90, height: 30), where: Self.isMagenta) > 90 * 30 * 9 / 10)
            #expect(rects.contains(portalRect))

            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        @Test("A lens portal over a source with no masked views draws it on the portal, unmasked")
        func lensPortalDrawsUnmaskedContent() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let label = UIView(frame: CGRect(x: 10, y: 10, width: 100, height: 40))
            label.backgroundColor = .blue
            source.addSubview(label)
            window.addSubview(source)
            window.layer.addSublayer(try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 120, height: 60)))

            let (image, rects) = try await render(window, with: mirror)
            #expect(rects.isEmpty)
            let pixels = try Pixels(image)
            #expect(pixels[100, 210] == .blue)
            #expect(pixels[60, 50] == .white)
        }

        @Test("A lens portal whose bounds start away from zero is a window onto its source's coordinates")
        func lensPortalWithOffsetBoundsShowsSourceAtItsCoordinates() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            // iOS 27's glass bars: a bar-sized source placing each button where the bar shows it, and a portal per
            // button whose bounds start at the button's position.
            let source = UIView(frame: window.bounds)
            let button = UIView(frame: CGRect(x: 40, y: 180, width: 120, height: 60))
            button.backgroundColor = .blue
            source.addSubview(button)
            window.addSubview(source)
            let portal = try makeLensPortal(showing: source, frame: button.frame)
            portal.bounds = button.frame
            window.layer.addSublayer(portal)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels[100, 210] == .blue)
            #expect(pixels[39, 179] == .white)
            #expect(pixels[161, 241] == .white)
        }

        @Test("A postHogMask reporter under a lens portal's source masks the whole portal")
        func lensPortalWithReporterMasksWholePortal() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 10, y: 10, width: 30, height: 20))
            source.addSubview(reporter)
            window.addSubview(source)
            defer { reporter.removeFromSuperview() }
            let portal = try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 120, height: 60))
            window.layer.addSublayer(portal)

            let (_, rects) = try await render(window, with: mirror)
            #expect(rects.contains(window.layer.convert(portal.bounds, from: portal)))
        }

        @Test("A postHogMask reporter under a lens portal's source collapsed to scale 0 still masks the whole portal")
        func lensPortalOverCollapsedSourceWithReporterMasksWholePortal() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let secret = UIView(frame: CGRect(x: 20, y: 15, width: 60, height: 30))
            secret.backgroundColor = .magenta
            let reporter = PostHogMaskReporterUIView(frame: secret.frame.insetBy(dx: -8, dy: -8))
            source.addSubview(secret)
            source.addSubview(reporter)
            window.addSubview(source)
            defer { reporter.removeFromSuperview() }
            source.transform = CGAffineTransform(scaleX: 0, y: 0)
            let portalRect = CGRect(x: 40, y: 180, width: 120, height: 60)
            window.layer.addSublayer(try makeLensPortal(showing: source, frame: portalRect))

            let (image, rects) = try await render(window, with: mirror)
            #expect(reporter.hasCompletedFirstLayout)
            #expect(rects.contains(portalRect))
            try expectMagentaMasked(image, rects)
        }

        @Test("A lens portal whose source sits in a masked secure text field masks the whole portal")
        func lensPortalSourceInSecureFieldMasksWholePortal() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let field = UITextField(frame: CGRect(x: 10, y: 10, width: 180, height: 100))
            field.isSecureTextEntry = true
            field.text = "hunter2"
            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let secret = UIView(frame: CGRect(x: 20, y: 15, width: 60, height: 30))
            secret.backgroundColor = .magenta
            source.addSubview(secret)
            field.addSubview(source)
            window.addSubview(field)
            let portalRect = CGRect(x: 40, y: 180, width: 120, height: 60)
            window.layer.addSublayer(try makeLensPortal(showing: source, frame: portalRect))

            let (image, rects) = try await render(window, with: mirror)
            #expect(rects.contains(field.frame))
            #expect(rects.contains(portalRect))
            try expectMagentaMasked(image, rects)
        }

        @Test("A lens portal under a perspective transform masks the whole portal when its source has masks")
        func lensPortalWithPerspectiveMasksWholePortal() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let field = noCaptureView(CGRect(x: 10, y: 10, width: 100, height: 40))
            source.addSubview(field)
            window.addSubview(source)
            let portal = try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 120, height: 60))
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / 200
            portal.transform = CATransform3DRotate(perspective, 0.4, 0, 1, 0)
            window.layer.addSublayer(portal)

            let (image, rects) = try await render(window, with: mirror)
            #expect(rects.contains(window.layer.convert(portal.bounds, from: portal)))
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        @Test("A lens portal smaller than its source, masked whole, draws nothing of the source past its bounds",
              arguments: [true, false])
        func lensPortalMaskedWholeClipsItsSource(reporter: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 160, height: 80))
            let secret = UIView(frame: source.bounds.insetBy(dx: 10, dy: 10))
            secret.backgroundColor = .magenta
            source.addSubview(secret)
            let reporterView = reporter ? PostHogMaskReporterUIView(frame: secret.frame) : nil
            if let reporterView {
                source.addSubview(reporterView)
            } else {
                secret.accessibilityIdentifier = "ph-no-capture"
            }
            defer { reporterView?.removeFromSuperview() }
            window.addSubview(source)
            let portal = try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 60, height: 40))
            portal.masksToBounds = false
            window.layer.addSublayer(portal)

            let (image, rects) = try await render(window, with: mirror)
            #expect(rects.contains(window.layer.convert(portal.bounds, from: portal)))
            try expectMagentaMasked(image, rects)
        }

        @Test("Renderers are cached per output scale")
        func renderersAreKeyedByScale() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window, scale: 3)
            #expect(!mirror.needsPrewarm(for: window.bounds.size, scale: 3))
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1.5))
        }

        @Test("An empty window size never waits for a renderer, so a capture can't keep re-waiting for one")
        func emptySizeNeedsNoPrewarm() throws {
            let mirror = try makeMirror()
            #expect(!mirror.needsPrewarm(for: .zero, scale: 1))
            #expect(!mirror.needsPrewarm(for: CGSize(width: 200, height: 0), scale: 1))
            #expect(mirror.needsPrewarm(for: CGSize(width: 200, height: 300), scale: 1))
        }

        @Test("Metal layers render as the placeholder instead of their pixels or nothing", arguments: [1, 0.5] as [CGFloat])
        func metalLayerRendersPlaceholder(scale: CGFloat) async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            await prewarm(mirror, for: window, scale: scale)

            let metal = MetalView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            window.addSubview(metal)

            let pixels = try await Pixels(render(window, with: mirror, scale: scale).0)

            #expect(pixels[Int(10 * scale), Int(10 * scale)] == .red)
            let region = CGRect(x: 20, y: 40, width: 160, height: 100).applying(CGAffineTransform(scaleX: scale, y: scale))
            var grey = 0, transparent = 0
            for y in Int(region.minY) ..< Int(region.maxY) {
                for x in Int(region.minX) ..< Int(region.maxX) {
                    let pixel = pixels[x, y]
                    if pixel.alpha != 255 {
                        transparent += 1
                    }
                    if pixel.red == pixel.green, pixel.green == pixel.blue, pixel.red > 100 {
                        grey += 1
                    }
                }
            }
            #expect(transparent == 0)
            #expect(grey > Int(region.width * region.height) * 8 / 10)
        }

        @Test("A layer whose mask is hidden or transparent draws nothing, as on screen", arguments: [true, false])
        func layerWithInvisibleMaskIsNotDrawn(hidden: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let layer = CALayer()
            layer.frame = CGRect(x: 20, y: 20, width: 160, height: 100)
            layer.backgroundColor = UIColor.magenta.cgColor
            let mask = CALayer()
            mask.frame = layer.bounds
            mask.backgroundColor = UIColor.black.cgColor
            if hidden {
                mask.isHidden = true
            } else {
                mask.opacity = 0
            }
            layer.mask = mask
            window.layer.addSublayer(layer)

            let pixels = try await Pixels(render(window, with: mirror).0)
            #expect(pixels.points(where: Self.isMagenta).isEmpty)
            #expect(pixels[100, 70] == .white)
        }

        @Test("A frame that renders nothing at all reads back as a failure, so the capture falls back")
        func blankFrameReadsBackAsFailure() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .clear)
            await prewarm(mirror, for: window)

            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            freezeAndMaterialize(frame)
            #expect(frame.encode())
            let image = await withCheckedContinuation { continuation in
                frame.readbackResult(on: .global()) { continuation.resume(returning: $0.image) }
            }
            frame.release()
            #expect(image == nil)
        }

        @Test("A capture renders off main: the encode finishes while main waits on the encode queue, with the frozen mirror's pixels")
        func encodeRunsOffMain() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .blue)
            await prewarm(mirror, for: window)

            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            frame.freeze()
            var encodedOnMain: Bool?
            PostHogReplayIntegration.beforeEncodeForTesting = {
                encodedOnMain = Thread.isMainThread
                return true
            }
            defer { PostHogReplayIntegration.beforeEncodeForTesting = nil }
            var encodedAgain = true
            let readback = await withCheckedContinuation { continuation in
                PostHogReplayIntegration.encodeAndReadBack(frame) { continuation.resume(returning: $0) }
                PostHogReplayIntegration.gpuEncodeQueueForTesting.sync {}
                // Already encoded by the queued block, so a second encode is refused.
                encodedAgain = frame.encode()
            }
            frame.release()
            #expect(encodedOnMain == false)
            #expect(!encodedAgain)
            let image = try #require(readback?.image)
            #expect(try Pixels(image)[100, 150] == .blue)
        }

        @Test("A capture whose app went to the background before its render submits no GPU work and reports the skip")
        func encodeSkipsInBackground() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            freezeAndMaterialize(frame)
            let readback = await withCheckedContinuation { continuation in
                holdEncodeQueue()
                PostHogReplayIntegration.encodeAndReadBack(frame) { continuation.resume(returning: $0) }
                // As on `didEnterBackground`, with the encode still queued.
                PostHogReplayIntegration.drainGPUEncodes()
            }
            if let readback {
                Issue.record("read back \(readback), expected a skip")
            }
            // Still frozen: the skipped capture never encoded.
            #expect(frame.encode())
            frame.release()
        }

        @Test("A capture back from the background renders while the off-main lifecycle flag still reads backgrounded")
        func encodeRunsWithStaleBackgroundFlag() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .blue)
            await prewarm(mirror, for: window)
            // Between willEnterForeground and didBecomeActive: main reads `.inactive`, the observed flag still says background.
            let center = NotificationCenter()
            let lifecycle = ApplicationLifecyclePublisher(notificationCenter: center, applicationState: { .inactive })
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            DI.main.appLifecyclePublisher = lifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            try #require(!lifecycle.isInBackground)
            try #require(await Task.detached { lifecycle.isInBackground }.value)

            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            frame.freeze()
            let readback = await withCheckedContinuation { continuation in
                PostHogReplayIntegration.encodeAndReadBack(frame) { continuation.resume(returning: $0) }
            }
            frame.release()
            let image = try #require(readback?.image)
            #expect(try Pixels(image)[100, 150] == .blue)
        }

        @Test("didEnterBackground returns only once a queued encode has run, skipping its render, even after replay stopped",
              arguments: [false, true])
        func backgroundDrainsQueuedEncode(replayStopped: Bool) async throws {
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let mirror = try makeMirror()
            let (sut, _, _) = try makeSut()
            defer { sut.close() }
            let window = makeWindow()
            await prewarm(mirror, for: window)
            var rendered = false
            PostHogReplayIntegration.beforeEncodeForTesting = {
                rendered = true
                return true
            }
            defer { PostHogReplayIntegration.beforeEncodeForTesting = nil }

            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            frame.freeze()
            var skipped: Bool?
            holdEncodeQueue()
            PostHogReplayIntegration.encodeAndReadBack(frame) { skipped = $0 == nil }
            if replayStopped {
                sut.stopSessionRecording()
            }
            mockLifecycle.simulateAppDidEnterBackground()
            // The encode already ran, so its completion is already queued here.
            PostHogReplayIntegration.dispatchQueue.sync {}
            frame.release()

            #expect(skipped == true)
            #expect(!rendered)
        }

        @Test("didEnterBackground drains a queued encode when the app switched to GPU capture after install")
        func backgroundDrainsAfterSwitchingToGPU() async throws {
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let mirror = try makeMirror()
            let (sut, _, _) = try makeSut(gpuCapture: false)
            defer { sut.close() }
            sut.config.sessionReplayConfig.captureMethod = .gpu
            let window = makeWindow()
            await prewarm(mirror, for: window)
            var rendered = false
            PostHogReplayIntegration.beforeEncodeForTesting = {
                rendered = true
                return true
            }
            defer { PostHogReplayIntegration.beforeEncodeForTesting = nil }

            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            frame.freeze()
            var skipped: Bool?
            holdEncodeQueue()
            PostHogReplayIntegration.encodeAndReadBack(frame) { skipped = $0 == nil }
            mockLifecycle.simulateAppDidEnterBackground()
            PostHogReplayIntegration.dispatchQueue.sync {}
            frame.release()

            #expect(skipped == true)
            #expect(!rendered)
        }

        @Test("Captures render off main while main keeps scrolling and redrawing the layers their copies share contents with")
        func encodeOffMainWhileMainCommits() async throws {
            let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            let scroll = UIScrollView(frame: window.bounds)
            window.addSubview(scroll)
            let swatch = SwatchView(frame: CGRect(x: 0, y: 600, width: 320, height: 40))
            window.addSubview(swatch)
            var labels: [UILabel] = []
            for row in 0 ..< 120 {
                let cell = UIView(frame: CGRect(x: 0, y: CGFloat(row) * 44, width: 320, height: 44))
                let shape = CAShapeLayer()
                shape.path = CGPath(ellipseIn: CGRect(x: 4, y: 4, width: 36, height: 36), transform: nil)
                shape.fillColor = UIColor.systemTeal.cgColor
                cell.layer.addSublayer(shape)
                let label = UILabel(frame: CGRect(x: 48, y: 0, width: 260, height: 44))
                label.text = "row \(row)"
                cell.addSubview(label)
                labels.append(label)
                scroll.addSubview(cell)
            }
            scroll.contentSize = CGSize(width: 320, height: 120 * 44)
            let fixture = try await makeFixture(window: window)
            defer { fixture.close() }

            var tick = 0
            let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
                tick += 1
                scroll.contentOffset.y = CGFloat(tick * 7 % 4000)
                labels[tick % labels.count].text = "tick \(tick)"
                swatch.color = tick.isMultiple(of: 2) ? .red : .green
            }
            RunLoop.main.add(timer, forMode: .common)
            defer { timer.invalidate() }

            // Inset from the swatch's edges, which blend with the window's background.
            let swatchPixels = CGRect(x: 2, y: 602, width: 316, height: 36)
            let area = Int(swatchPixels.width * swatchPixels.height)
            for _ in 0 ..< 12 {
                let pixels = try await Pixels(capture(fixture).image)
                let red = pixels.count(in: swatchPixels) { $0.red > 200 && $0.green < 60 }
                let green = pixels.count(in: swatchPixels) { $0.green > 200 && $0.red < 60 }
                // A redraw racing the off-main render may show, but whole: never part old and part new.
                #expect(red == area || green == area, "\(red) red and \(green) green of \(area) swatch pixels")
            }
            #expect(tick > 0, "main never scrolled during the captures")
        }

        /// A GPU capture during which `redraw` runs on main after turn 1 froze the mirror: while the encode is held on
        /// its queue, or before that queue makes the frame's layers, as when it's still busy with the previous frame.
        private func capture(_ fixture: GPUCaptureFixture, redrawingWhileEncodeHeld held: Bool, redraw: @escaping () -> Void) async throws -> Pixels {
            guard held else {
                fixture.window.layoutIfNeeded()
                CATransaction.flush()
                let release = blockEncodeQueue()
                let result = await withCheckedContinuation { continuation in
                    fixture.integration.gpuPathCaptureForTesting(window: fixture.window, mirror: fixture.mirror, scale: 1) {
                        continuation.resume(returning: $0)
                    }
                    redraw()
                    release()
                }
                return try Pixels(#require(result).image)
            }
            let entered = DispatchSemaphore(value: 0)
            let proceed = DispatchSemaphore(value: 0)
            PostHogReplayIntegration.beforeEncodeForTesting = {
                entered.signal()
                proceed.wait()
                return true
            }
            defer { PostHogReplayIntegration.beforeEncodeForTesting = nil }
            async let result = capture(fixture)
            while entered.wait(timeout: .now()) == .timedOut {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            redraw()
            // Run-loop turns, so the redraw is committed and displayed as the app's own commit would.
            try await Task.sleep(nanoseconds: 50_000_000)
            proceed.signal()
            return try await Pixels(result.image)
        }

        private func expectNoMagenta(_ pixels: Pixels, _ note: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let leaked = pixels.points(where: Self.isMagenta)
            let box = leaked.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: CGSize(width: 1, height: 1))) }
            let yellow = pixels.count { $0.red > 240 && $0.green > 240 && $0.blue < 30 }
            #expect(leaked.isEmpty, "\(note): \(leaked.count) magenta pixels unmasked in \(box); \(yellow) yellow (redrawn) pixels", sourceLocation: sourceLocation)
        }

        @Test("A layer drawn in draw(_:), partly covered for a postHogMask extent and redrawn in place before the encode, uploads no sensitive pixels past the cover",
              arguments: [true, false], [1, 5])
        func partlyCoveredLayerRedrawnBeforeEncodeLeaksNothing(redrawWhileEncodeHeld: Bool, redraws: Int) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let paint = SlidingSecretView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            fixture.window.addSubview(paint)
            // The left half of the drawn layer is the extent, so its copy is covered there and keeps its shared contents.
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let before = try await Pixels(capture(fixture).image)
            #expect(before.count(where: Self.isMagenta) == 0)
            #expect(before.count(in: reporter.frame, where: Self.isBlack) == 80 * 100)
            #expect(before.count(in: CGRect(x: 102, y: 42, width: 76, height: 96)) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 76 * 96,
                    "the right half kept, so the layer was covered, not replaced")

            // The secret moves right in place, its reporter with it, as a layout change would. The last redraw turns the
            // background yellow, so the frame tells which contents it read.
            let pixels = try await capture(fixture, redrawingWhileEncodeHeld: redrawWhileEncodeHeld) {
                for step in 0 ..< redraws {
                    let last = step == redraws - 1
                    paint.secretX = last || step.isMultiple(of: 2) ? 90 : 50
                    paint.background = last ? .yellow : (step.isMultiple(of: 2) ? .cyan : .white)
                    reporter.frame.origin.x = 100
                    CATransaction.flush()
                }
            }
            expectNoMagenta(pixels, "draw held=\(redrawWhileEncodeHeld) redraws=\(redraws)")
        }

        @Test("A drawn layer partly covered for a postHogMask extent shows its uncovered pixels where and as the app drew them")
        func partlyCoveredDrawnLayerKeepsItsUncoveredPixels() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            fixture.window.addSubview(CornerTabView(frame: CGRect(x: 20, y: 40, width: 160, height: 100)))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }

            let pixels = try await Pixels(capture(fixture).image)
            let isGreen: (RGBA) -> Bool = { $0.green > 200 && $0.red < 60 && $0.blue < 60 }
            let tab = CGRect(x: 140, y: 110, width: 30, height: 20)
            #expect(pixels.count(in: tab.insetBy(dx: 1, dy: 1), where: isGreen) == 28 * 18)
            #expect(pixels.count(where: isGreen) == pixels.count(in: tab, where: isGreen), "green outside the tab")
            #expect(pixels.count(in: reporter.frame, where: Self.isBlack) == 80 * 100)
        }

        @Test("A drawn layer at a fractional window origin, partly covered for a postHogMask extent, tints no pixel past the cover with the covered pixels")
        func partlyCoveredLayerAtFractionalOriginBleedsNothing() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let paint = SlidingSecretView(frame: CGRect(x: 20.5, y: 40, width: 160, height: 100))
            // Magenta from window x 40 to 100, flush with the reporter's left and right edges.
            paint.secretX = 19.5
            fixture.window.addSubview(paint)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 40, y: 40, width: 60, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }

            let pixels = try await Pixels(capture(fixture).image)
            let tinted = pixels.points { $0.red > 200 && $0.blue > 200 && $0.green < 235 }
            #expect(tinted.isEmpty, "\(tinted.count) magenta-tinted pixels, first \(tinted.prefix(4))")
            #expect(pixels.count(in: CGRect(x: 102, y: 42, width: 76, height: 96)) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 76 * 96,
                    "the right part kept, so the layer was covered, not replaced")
        }

        @Test("A second postHogMask extent on an already-pinned downsampled layer at a fractional origin still bleeds nothing past its cover")
        func secondReporterOnDownsampledPinAtFractionalOriginBleedsNothing() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let paint = SlidingSecretView(frame: CGRect(x: 20.5, y: 40, width: 200, height: 100))
            // Magenta flush with both reporters' edges (window x 40..100 and x 140..180), so whichever reporter runs
            // second in registry order exercises the already-pinned downsampled path.
            paint.secretX = 19.5
            paint.extraSecretX = 119.5
            fixture.window.addSubview(paint)
            let firstReporter = PostHogMaskReporterUIView(frame: CGRect(x: 40, y: 40, width: 60, height: 100))
            let secondReporter = PostHogMaskReporterUIView(frame: CGRect(x: 140, y: 40, width: 40, height: 100))
            fixture.window.addSubview(firstReporter)
            fixture.window.addSubview(secondReporter)
            defer {
                firstReporter.removeFromSuperview()
                secondReporter.removeFromSuperview()
            }

            let pixels = try await Pixels(capture(fixture).image)
            let tinted = pixels.points { $0.red > 200 && $0.blue > 200 && $0.green < 235 }
            #expect(tinted.isEmpty, "\(tinted.count) magenta-tinted pixels, first \(tinted.prefix(4))")
            #expect(pixels.count(in: CGRect(x: 102, y: 42, width: 36, height: 96)) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 36 * 96,
                    "the middle part kept, so the layer was covered, not replaced")
        }

        @Test("A partly covered drawn layer too large to pin is replaced whole")
        func partlyCoveredLayerTooLargeToPinIsReplacedWhole() async throws {
            let fixture = try await makeFixture(window: makeWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640)))
            defer { fixture.close() }
            // Over the pinned bitmap budget even at one pixel per point.
            let paint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 1100, height: 1000))
            fixture.window.addSubview(paint)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 0, y: 0, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            let rest = CGRect(x: 100, y: 0, width: 220, height: 640)
            #expect(pixels.count(in: rest, where: Self.isBlack) == 220 * 640, "the layer was covered, not replaced")
        }

        @Test("Partly covered drawn layers past the capture's pin budget are replaced whole")
        func partlyCoveredLayersPastPinBudgetAreReplacedWhole() async throws {
            let fixture = try await makeFixture(window: makeWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640)))
            defer { fixture.close() }
            // Five layers under the per-layer cap (3.6 MB each at 1x); four fit in the 16 MB capture budget, the fifth does not.
            var strips: [CGRect] = []
            var reporters: [PostHogMaskReporterUIView] = []
            defer { reporters.forEach { $0.removeFromSuperview() } }
            for index in 0 ..< 5 {
                let x = CGFloat(index) * 64
                fixture.window.addSubview(SlidingSecretView(frame: CGRect(x: x, y: 0, width: 900, height: 1000)))
                let reporter = PostHogMaskReporterUIView(frame: CGRect(x: x, y: 0, width: 64, height: 100))
                fixture.window.addSubview(reporter)
                reporters.append(reporter)
                strips.append(CGRect(x: x + 2, y: 102, width: 60, height: 536))
            }

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            let replaced = strips.filter { pixels.count(in: $0, where: Self.isBlack) == 60 * 536 }
            let covered = strips.filter { pixels.count(in: $0) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 60 * 536 }
            #expect(replaced.count == 1, "expected 1 layer past the capture budget to be replaced whole, got \(replaced.count)")
            #expect(covered.count == 4, "expected 4 under-budget layers to be covered, got \(covered.count)")
        }

        @Test("A partly covered drawn layer with a contents transform is replaced whole instead of pinned")
        func partlyCoveredLayerWithContentsTransformIsReplacedWhole() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let paint = SlidingSecretView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            let key = try #require(PostHogGPUMirrorCapture.contentsTransformKey)
            key.set(NSValue(cgAffineTransform: CGAffineTransform(scaleX: -1, y: 1)), on: paint.layer)
            try #require(key.changedValue(in: paint.layer) != nil)
            fixture.window.addSubview(paint)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            let uncovered = CGRect(x: 102, y: 42, width: 76, height: 96)
            #expect(pixels.count(in: uncovered, where: Self.isBlack) == 76 * 96, "the layer was covered, not replaced")
        }

        @Test("A drawn layer partly under a postHogMask reporter with no copy in the mirror leaks nothing when redrawn before the encode")
        func partlyCoveredLayerUnderUncopiedReporterRedrawnBeforeEncodeLeaksNothing() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let paint = SlidingSecretView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            fixture.window.addSubview(paint)
            // Non-clipping container far off screen so the mirror far-culls its subtree (leaving the reporter with no
            // copy in the mirror), while the reporter itself sits back on screen over the left half of `paint`.
            let offscreen = UIView(frame: CGRect(x: 1200, y: 0, width: 100, height: 100))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: -1180, y: 40, width: 80, height: 100))
            offscreen.addSubview(reporter)
            fixture.window.addSubview(offscreen)
            defer {
                reporter.removeFromSuperview()
                offscreen.removeFromSuperview()
            }
            fixture.window.layoutIfNeeded()
            try #require(reporter.toPresentationRect(fixture.window) == CGRect(x: 20, y: 40, width: 80, height: 100))

            let pixels = try await capture(fixture, redrawingWhileEncodeHeld: false) {
                paint.secretX = 90
                paint.background = .yellow
                CATransaction.flush()
            }
            expectNoMagenta(pixels, "uncopied reporter held=false")
            #expect(pixels.count(in: CGRect(x: 20, y: 40, width: 80, height: 100), where: Self.isBlack) == 80 * 100)
            #expect(pixels.count(in: CGRect(x: 102, y: 42, width: 76, height: 96)) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 76 * 96,
                    "the right half kept Turn 1 pixels, so the layer was pinned and covered, not redrawn or replaced")
            #expect(fixture.mask.extentStatsForTesting.count == 0, "reporter had a mirror copy instead of exercising the uncopied path")
        }

        @Test("A drawn layer spanning the window edge, masked on its off-screen half by an uncopied reporter, leaks nothing if redrawn onto screen before the encode")
        func edgeSpanningLayerUnderOffscreenUncopiedReporterLeaksNothing() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            // Window is 200x300; `paint` spans x 120..280 with secret initially off screen (x 210..270).
            let paint = SlidingSecretView(frame: CGRect(x: 120, y: 40, width: 160, height: 100))
            paint.secretX = 90
            fixture.window.addSubview(paint)
            // Reporter sits over the off-screen part (x 205..280), so `place()` culls it and it has no mirror copy.
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 205, y: 40, width: 75, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await capture(fixture, redrawingWhileEncodeHeld: false) {
                // Redraw moves the secret onto the visible left half (window x 130..190).
                paint.secretX = 10
                paint.background = .yellow
                CATransaction.flush()
            }
            expectNoMagenta(pixels, "offscreen uncopied reporter held=false")
            #expect(fixture.mask.extentStatsForTesting.count == 0, "reporter had a mirror copy instead of exercising the uncopied path")
        }

        @Test("Pinning a partly covered backing store caps scale only for .resize gravity; other gravities keep native density",
              arguments: [false, true])
        func partlyCoveredPinScaleFollowsGravity(stretched: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let paint = SlidingSecretView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            paint.contentMode = stretched ? .scaleToFill : .left
            paint.contentScaleFactor = 3
            window.addSubview(paint)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            window.layoutIfNeeded()
            paint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(paint.layer.contents as AnyObject?)) == "CABackingStore")

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            let copy = try #require(frame.copies.index().copies(of: paint.layer).first)
            try #require(copy.liveBackingStore != nil)
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporter.frame, inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            let expectedScale: CGFloat = stretched ? 1 : 3
            #expect(copy.liveBackingStore == nil)
            let pinned = try #require(copy.contents as AnyObject?)
            try #require(CFGetTypeID(pinned) == CGImage.typeID)
            #expect(copy.contentsScale == expectedScale)
            #expect((pinned as! CGImage).width == Int(160 * expectedScale))
        }

        @Test("An off-screen scrolled postHogMask reporter with no mirror copy leaves visible non-mutable views untouched")
        func offscreenScrolledReporterDoesNotCorruptVisibleContent() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let card = UIView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            card.backgroundColor = .systemGreen
            window.addSubview(card)
            let imageLayer = CALayer()
            imageLayer.frame = CGRect(x: 20, y: 40, width: 120, height: 80)
            imageLayer.contents = try #require(PostHogGraphicsImageRenderer(size: imageLayer.bounds.size, scale: 1).image { context in
                context.setFillColor(UIColor.blue.cgColor)
                context.fill(imageLayer.bounds)
            }?.cgImage)
            window.layer.addSublayer(imageLayer)
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 160, width: 200, height: 140))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: -120, width: 80, height: 100))
            scroll.addSubview(reporter)
            window.addSubview(scroll)
            defer { reporter.removeFromSuperview() }
            window.layoutIfNeeded()
            try #require(reporter.toPresentationRect(window) == CGRect(x: 20, y: 40, width: 80, height: 100))

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            let index = frame.copies.index()
            try #require(index.copies(of: reporter.layer).isEmpty)
            let cardCopy = try #require(index.copies(of: card.layer).first)
            let imageCopy = try #require(index.copies(of: imageLayer).first)
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporter.toPresentationRect(window), inline: .extent)
            let remaining = mirror.maskInline([region], in: frame) { _, _ in .container }

            #expect(remaining.count == 1)
            #expect(mirror.inlineMask.extentStatsForTesting.count == 0)
            #expect(mirror.inlineMask.extentStatsForTesting.replaced == 0)
            #expect(cardCopy.sublayers == nil)
            #expect(cardCopy.backgroundColor == UIColor.systemGreen.cgColor)
            #expect(imageCopy.sublayers == nil)
            #expect(imageCopy.contents != nil)
            #expect(imageCopy.backgroundColor == nil)
        }

        @Test("An off-screen scrolled postHogMask reporter does not turn a visible view's border black")
        func offscreenScrolledReporterDoesNotCorruptVisibleContentBorder() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let card = UIView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            card.backgroundColor = .white
            card.layer.borderWidth = 4
            card.layer.borderColor = UIColor.green.cgColor
            fixture.window.addSubview(card)
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 160, width: 200, height: 140))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: -120, width: 80, height: 100))
            scroll.addSubview(reporter)
            fixture.window.addSubview(scroll)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()
            try #require(reporter.toPresentationRect(fixture.window) == CGRect(x: 20, y: 40, width: 80, height: 100))

            let pixels = try await Pixels(capture(fixture).image)
            let rightBorder = CGRect(x: 177, y: 44, width: 2, height: 92)
            #expect(pixels.count(in: rightBorder) { $0.green > 200 && $0.red < 60 && $0.blue < 60 } == 2 * 92,
                    "visible border outside the uncopied reporter was blacked out")
            #expect(fixture.mask.extentStatsForTesting.count == 0)
            #expect(fixture.mask.extentStatsForTesting.replaced == 0)
        }

        @Test("A clipped postHogMask reporter inside a scroll view does not over-redact a header text field")
        func clippedScrollReporterDoesNotOverRedactHeaderTextField() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            fixture.config.maskAllTextInputs = false
            let field = UITextField(frame: CGRect(x: 20, y: 20, width: 160, height: 40))
            field.backgroundColor = .white
            fixture.window.addSubview(field)
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 160, width: 200, height: 140))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: -120, width: 80, height: 100))
            scroll.addSubview(reporter)
            fixture.window.addSubview(scroll)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()
            try #require(reporter.toPresentationRect(fixture.window) == CGRect(x: 20, y: 40, width: 80, height: 100))

            let pixels = try await Pixels(capture(fixture).image)
            let isWhite: (RGBA) -> Bool = { $0.red > 240 && $0.green > 240 && $0.blue > 240 }
            #expect(pixels.count(in: CGRect(x: 102, y: 22, width: 76, height: 36), where: isWhite) == 76 * 36,
                    "header text field was replaced whole outside the uncopied reporter's rect")
            #expect(pixels.count(in: CGRect(x: 22, y: 22, width: 76, height: 16), where: isWhite) == 76 * 16,
                    "header text field above the uncopied reporter's rect was blacked out")
            #expect(fixture.mask.extentStatsForTesting.count == 0)
            #expect(fixture.mask.extentStatsForTesting.replaced == 0)
        }

        @Test("A drawn layer at a fractional window origin under an uncopied postHogMask reporter bleeds nothing past the outset rect")
        func partlyCoveredLayerAtFractionalOriginUnderUncopiedReporterBleedsNothing() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let paint = SlidingSecretView(frame: CGRect(x: 20.5, y: 40, width: 160, height: 100))
            paint.secretX = 19.5
            fixture.window.addSubview(paint)
            let offscreen = UIView(frame: CGRect(x: 1200, y: 0, width: 100, height: 100))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: -1160, y: 40, width: 60, height: 100))
            offscreen.addSubview(reporter)
            fixture.window.addSubview(offscreen)
            defer {
                reporter.removeFromSuperview()
                offscreen.removeFromSuperview()
            }
            fixture.window.layoutIfNeeded()
            try #require(reporter.toPresentationRect(fixture.window) == CGRect(x: 40, y: 40, width: 60, height: 100))

            let pixels = try await Pixels(capture(fixture).image)
            let tinted = pixels.points { $0.red > 200 && $0.blue > 200 && $0.green < 235 }
            #expect(tinted.isEmpty, "\(tinted.count) magenta-tinted pixels, first \(tinted.prefix(4))")
            #expect(pixels.count(in: CGRect(x: 102, y: 42, width: 76, height: 96)) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 76 * 96,
                    "the right part kept, so the layer was pinned and covered, not replaced")
            #expect(fixture.mask.extentStatsForTesting.count == 0)
        }

        @Test("A non-.resize backing store over the per-bitmap cap at native density falls back to capture scale instead of replacing whole")
        func partlyCoveredNonResizeOverCapFallsBackToCaptureScale() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 700))
            await prewarm(mirror, for: window)
            let paint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 700, height: 700))
            paint.contentMode = .left
            paint.contentScaleFactor = 3
            window.addSubview(paint)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 0, y: 0, width: 80, height: 100))
            window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            window.layoutIfNeeded()
            paint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(paint.layer.contents as AnyObject?)) == "CABackingStore")

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            let copy = try #require(frame.copies.index().copies(of: paint.layer).first)
            try #require(copy.liveBackingStore != nil)
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporter.frame, inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            #expect(copy.liveBackingStore == nil)
            #expect(copy.contentsScale == 1)
            #expect(copy.contentsGravity == .resize)
            #expect(copy.pinnedDownsampled == true)
            let pinned = try #require(copy.contents as AnyObject?)
            try #require(CFGetTypeID(pinned) == CGImage.typeID)
            #expect((pinned as! CGImage).width == 700)
            #expect(mirror.inlineMask.extentStatsForTesting.replaced == 0)
        }

        @Test("A non-overlapping non-.resize portal under a partial reporter pins at capture scale instead of blacking out both copies")
        func nonOverlappingNonResizePortalUnderPartialReporterPinsAtCaptureScale() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 1450))
            await prewarm(mirror, for: window)
            let paint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 700, height: 700))
            paint.contentMode = .left
            paint.contentScaleFactor = 3
            let portal = try makePortal(showing: paint.layer, frame: CGRect(x: 0, y: 750, width: 700, height: 700),
                                        matchesPosition: false, matchesTransform: false, hidesSource: false)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 0, y: 0, width: 80, height: 100))
            window.addSubview(paint)
            window.layer.addSublayer(portal)
            window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            window.layoutIfNeeded()
            paint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(paint.layer.contents as AnyObject?)) == "CABackingStore")

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            let root = try #require(frame.rootCopy)
            let copies = frame.copies.index().copies(of: paint.layer)
            try #require(copies.count == 2)
            let sourceCopy = try #require(copies.first { $0.placement != nil })
            let portalCopy = try #require(copies.first { $0.placement == nil })
            let portalTransform = try #require(portalCopy.affineTransform(to: root))
            #expect(portalTransform.a == 1 && portalTransform.b == 0 && portalTransform.c == 0 && portalTransform.d == 1)
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporter.frame, inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            for copy in [sourceCopy, portalCopy] {
                #expect(copy.liveBackingStore == nil)
                let pinned = try #require(copy.contents as AnyObject?)
                #expect(CFGetTypeID(pinned) == CGImage.typeID)
                #expect(copy.contentsScale == 1)
                #expect(copy.backgroundColor == nil)
                #expect(copy.pinnedDownsampled == true)
            }
            #expect(mirror.inlineMask.extentStatsForTesting.replaced == 0)
        }

        @Test("A placementless affine portal passed its resolved window transform pins at capture scale")
        func placementlessAffinePortalPinBackingStoreUsesResolvedToWindow() async throws {
            let maxPixels = PostHogInlineMask.maxBitmapBytes / 4

            // 700x700 @ 3x .resize exceeds the 4 MB cap at native 3x, so it only pins if `toWindow` caps it to 1x.
            let largeMirror = try makeMirror()
            let largeWindow = makeWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 700))
            let largePaint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 700, height: 700))
            largePaint.contentMode = .scaleToFill
            largePaint.contentScaleFactor = 3
            let largePortal = try makePortal(showing: largePaint.layer, frame: CGRect(x: 0, y: 0, width: 700, height: 700),
                                             matchesPosition: false, matchesTransform: false, hidesSource: true)
            largeWindow.addSubview(largePaint)
            largeWindow.layer.addSublayer(largePortal)
            largeWindow.layoutIfNeeded()
            largePaint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(largePaint.layer.contents as AnyObject?)) == "CABackingStore")

            let largeFrame = try #require(largeMirror.build(window: largeWindow, scale: 1))
            defer { largeFrame.release() }
            let largeRoot = try #require(largeFrame.rootCopy)
            let largePortalCopy = try #require(largeFrame.copies.index().copies(of: largePaint.layer).first { $0.placement == nil })
            let largePinned = try #require(largePortalCopy.pinBackingStore(
                captureScale: 1,
                maxPixels: maxPixels,
                toWindow: try #require(largePortalCopy.affineTransform(to: largeRoot))
            ))
            #expect(largePinned.bytes == 700 * 700 * 4)
            #expect(largePinned.resampled == true)
            #expect(largePortalCopy.contentsScale == 1)
            #expect(CFGetTypeID(try #require(largePortalCopy.contents as AnyObject?)) == CGImage.typeID)

            // 300x300 @ 3x .resize fits under 4 MB at 3x (3_240_000 bytes), so `toWindow` is required to pin at 1x (360_000 bytes).
            let smallMirror = try makeMirror()
            let smallWindow = makeWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 700))
            let smallPaint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
            smallPaint.contentMode = .scaleToFill
            smallPaint.contentScaleFactor = 3
            let smallPortal = try makePortal(showing: smallPaint.layer, frame: CGRect(x: 0, y: 0, width: 300, height: 300),
                                             matchesPosition: false, matchesTransform: false, hidesSource: true)
            smallWindow.addSubview(smallPaint)
            smallWindow.layer.addSublayer(smallPortal)
            smallWindow.layoutIfNeeded()
            smallPaint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(smallPaint.layer.contents as AnyObject?)) == "CABackingStore")

            let smallFrame = try #require(smallMirror.build(window: smallWindow, scale: 1))
            defer { smallFrame.release() }
            let smallRoot = try #require(smallFrame.rootCopy)
            let smallPortalCopy = try #require(smallFrame.copies.index().copies(of: smallPaint.layer).first { $0.placement == nil })
            let smallPinned = try #require(smallPortalCopy.pinBackingStore(
                captureScale: 1,
                maxPixels: maxPixels,
                toWindow: try #require(smallPortalCopy.affineTransform(to: smallRoot))
            ))
            #expect(smallPinned.bytes == 300 * 300 * 4)
            #expect(smallPinned.resampled == true)
            #expect(smallPortalCopy.contentsScale == 1)
            #expect(CFGetTypeID(try #require(smallPortalCopy.contents as AnyObject?)) == CGImage.typeID)
        }

        @Test("A partly covered backing store shown through a portal reuses the pinned bitmap and leaks nothing on redraw")
        func partlyCoveredPortalCopiesReusePinnedStoreAndLeakNothingOnRedraw() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let paint = SlidingSecretView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            let portal = try makePortal(showing: paint.layer, frame: CGRect(x: 20, y: 170, width: 160, height: 100),
                                        matchesPosition: false, matchesTransform: false, hidesSource: false)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            window.addSubview(paint)
            window.layer.addSublayer(portal)
            window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            window.layoutIfNeeded()
            paint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(paint.layer.contents as AnyObject?)) == "CABackingStore")

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            let copies = frame.copies.index().copies(of: paint.layer)
            try #require(copies.count == 2)
            try #require(copies.allSatisfy { $0.liveBackingStore != nil })
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporter.frame, inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            #expect(copies.allSatisfy { $0.liveBackingStore == nil })
            let firstImage = try #require(copies[0].contents as AnyObject?)
            let secondImage = try #require(copies[1].contents as AnyObject?)
            try #require(CFGetTypeID(firstImage) == CGImage.typeID)
            #expect(firstImage === secondImage)

            let fixture = try await makeFixture()
            defer { fixture.close() }
            let livePaint = SlidingSecretView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            let livePortal = try makePortal(showing: livePaint.layer, frame: CGRect(x: 20, y: 170, width: 160, height: 100),
                                            matchesPosition: false, matchesTransform: false, hidesSource: false)
            let liveReporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(livePaint)
            fixture.window.layer.addSublayer(livePortal)
            fixture.window.addSubview(liveReporter)
            defer { liveReporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()
            livePaint.layer.displayIfNeeded()

            let pixels = try await capture(fixture, redrawingWhileEncodeHeld: false) {
                livePaint.secretX = 90
                livePaint.background = .yellow
                liveReporter.frame.origin.x = 100
                CATransaction.flush()
            }
            expectNoMagenta(pixels, "portal pinned store reuse")
            let isWhite: (RGBA) -> Bool = { $0.red > 240 && $0.green > 240 && $0.blue > 240 }
            #expect(pixels.count(in: CGRect(x: 102, y: 42, width: 76, height: 96), where: isWhite) == 76 * 96,
                    "source right half kept, so the layer was covered, not replaced")
            #expect(pixels.count(in: CGRect(x: 102, y: 172, width: 76, height: 96), where: isWhite) == 76 * 96,
                    "portal right half kept, so the portal copy was covered, not replaced")
        }

        @Test("A magnified portal under an uncopied postHogMask reporter does not reuse the source's downsampled pin and bleeds nothing")
        func magnifiedPortalUnderUncopiedReporterDoesNotReuseDownsampledPinAndBleedsNothing() async throws {
            let windowFrame = CGRect(x: 0, y: 0, width: 640, height: 520)
            let mirror = try makeMirror()
            let window = makeWindow(frame: windowFrame)
            await prewarm(mirror, for: window)
            let paint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
            paint.contentScaleFactor = 3
            paint.contentMode = .scaleToFill
            paint.secretX = 0
            let portal = try makePortal(showing: paint.layer, frame: .zero,
                                        matchesPosition: false, matchesTransform: false, hidesSource: false)
            portal.bounds = paint.bounds
            portal.anchorPoint = .zero
            portal.position = CGPoint(x: 0, y: 120)
            portal.transform = CATransform3DMakeScale(4, 4, 1)
            let offscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: -3000, y: 120, width: 240, height: 400))
            offscreen.addSubview(reporter)
            window.addSubview(paint)
            window.layer.addSublayer(portal)
            window.addSubview(offscreen)
            defer {
                reporter.removeFromSuperview()
                offscreen.removeFromSuperview()
            }
            window.layoutIfNeeded()
            paint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(paint.layer.contents as AnyObject?)) == "CABackingStore")
            try #require(reporter.toPresentationRect(window) == CGRect(x: 0, y: 120, width: 240, height: 400))

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            try #require(frame.copies.index().copies(of: reporter.layer).isEmpty)
            let copies = frame.copies.index().copies(of: paint.layer)
            try #require(copies.count == 2)
            try #require(copies.allSatisfy { $0.liveBackingStore != nil })
            let sourceCopy = try #require(copies.first { $0.placement != nil })
            let portalCopy = try #require(copies.first { $0.placement == nil })
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: CGRect(x: 0, y: 120, width: 240, height: 400), inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            #expect(sourceCopy.liveBackingStore == nil)
            #expect(portalCopy.liveBackingStore == nil)
            let sourceImage = try #require(sourceCopy.contents as AnyObject?)
            let portalImage = try #require(portalCopy.contents as AnyObject?)
            try #require(CFGetTypeID(sourceImage) == CGImage.typeID)
            try #require(CFGetTypeID(portalImage) == CGImage.typeID)
            #expect(sourceCopy.pinnedDownsampled == true)
            #expect(portalCopy.pinnedDownsampled == false)
            #expect(sourceImage !== portalImage)
            #expect((portalImage as! CGImage).width == 480)

            let fixture = try await makeFixture(window: makeWindow(frame: windowFrame))
            defer { fixture.close() }
            let livePaint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
            livePaint.contentScaleFactor = 3
            livePaint.contentMode = .scaleToFill
            livePaint.secretX = 0
            let livePortal = try makePortal(showing: livePaint.layer, frame: .zero,
                                            matchesPosition: false, matchesTransform: false, hidesSource: false)
            livePortal.bounds = livePaint.bounds
            livePortal.anchorPoint = .zero
            livePortal.position = CGPoint(x: 0, y: 120)
            livePortal.transform = CATransform3DMakeScale(4, 4, 1)
            let liveOffscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let liveReporter = PostHogMaskReporterUIView(frame: CGRect(x: -3000, y: 120, width: 240, height: 400))
            liveOffscreen.addSubview(liveReporter)
            fixture.window.addSubview(livePaint)
            fixture.window.layer.addSublayer(livePortal)
            fixture.window.addSubview(liveOffscreen)
            defer {
                liveReporter.removeFromSuperview()
                liveOffscreen.removeFromSuperview()
            }
            fixture.window.layoutIfNeeded()
            livePaint.layer.displayIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            let portalRight = CGRect(x: 240, y: 120, width: 400, height: 400)
            let tinted = pixels.points {
                $0.red > 200 && $0.blue > 200 && $0.green < 235
            }.filter { portalRight.contains($0) }
            #expect(tinted.isEmpty, "\(tinted.count) magenta-tinted pixels in portal right region, first \(tinted.prefix(4))")
            #expect(fixture.mask.extentStatsForTesting.count == 0)
        }

        @Test("A rotated non-uniformly-scaled portal whose AABB shrinks under an uncopied reporter does not reuse the source's downsampled pin")
        func rotatedNonUniformPortalUnderUncopiedReporterDoesNotReuseDownsampledPin() async throws {
            let windowFrame = CGRect(x: 0, y: 0, width: 640, height: 520)
            let mirror = try makeMirror()
            let window = makeWindow(frame: windowFrame)
            await prewarm(mirror, for: window)
            let paint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
            paint.contentScaleFactor = 3
            paint.contentMode = .scaleToFill
            paint.secretX = 0
            // Scale (0.15, 3.0) then rotate +90deg maps 200x40 -> 120x30 (AABB ratios 0.6 and 0.75), while true scale is 3.0.
            let portalTransform = CATransform3DConcat(
                CATransform3DMakeScale(0.15, 3, 1),
                CATransform3DMakeRotation(.pi / 2, 0, 0, 1)
            )
            let portal = try makePortal(showing: paint.layer, frame: .zero,
                                        matchesPosition: false, matchesTransform: false, hidesSource: false)
            portal.bounds = paint.bounds
            portal.anchorPoint = .zero
            portal.position = CGPoint(x: 200, y: 120)
            portal.transform = portalTransform
            let reporterRect = CGRect(x: 80, y: 120, width: 120, height: 9)
            let offscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let reporter = PostHogMaskReporterUIView(frame: reporterRect.offsetBy(dx: -3000, dy: 0))
            offscreen.addSubview(reporter)
            window.addSubview(paint)
            window.layer.addSublayer(portal)
            window.addSubview(offscreen)
            defer {
                reporter.removeFromSuperview()
                offscreen.removeFromSuperview()
            }
            window.layoutIfNeeded()
            paint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(paint.layer.contents as AnyObject?)) == "CABackingStore")
            try #require(reporter.toPresentationRect(window) == reporterRect)

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            try #require(frame.copies.index().copies(of: reporter.layer).isEmpty)
            let copies = frame.copies.index().copies(of: paint.layer)
            try #require(copies.count == 2)
            let sourceCopy = try #require(copies.first { $0.placement != nil })
            let portalCopy = try #require(copies.first { $0.placement == nil })
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporterRect, inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            #expect(sourceCopy.liveBackingStore == nil)
            #expect(portalCopy.liveBackingStore == nil)
            let sourceImage = try #require(sourceCopy.contents as AnyObject?)
            let portalImage = try #require(portalCopy.contents as AnyObject?)
            try #require(CFGetTypeID(sourceImage) == CGImage.typeID)
            try #require(CFGetTypeID(portalImage) == CGImage.typeID)
            #expect(sourceCopy.pinnedDownsampled == true)
            #expect(portalCopy.pinnedDownsampled == false)
            #expect(sourceImage !== portalImage)
            #expect((portalImage as! CGImage).width == 600)

            let fixture = try await makeFixture(window: makeWindow(frame: windowFrame))
            defer { fixture.close() }
            let livePaint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
            livePaint.contentScaleFactor = 3
            livePaint.contentMode = .scaleToFill
            livePaint.secretX = 0
            let livePortal = try makePortal(showing: livePaint.layer, frame: .zero,
                                            matchesPosition: false, matchesTransform: false, hidesSource: false)
            livePortal.bounds = livePaint.bounds
            livePortal.anchorPoint = .zero
            livePortal.position = CGPoint(x: 200, y: 120)
            livePortal.transform = portalTransform
            let liveOffscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let liveReporter = PostHogMaskReporterUIView(frame: reporterRect.offsetBy(dx: -3000, dy: 0))
            liveOffscreen.addSubview(liveReporter)
            fixture.window.addSubview(livePaint)
            fixture.window.layer.addSublayer(livePortal)
            fixture.window.addSubview(liveOffscreen)
            defer {
                liveReporter.removeFromSuperview()
                liveOffscreen.removeFromSuperview()
            }
            fixture.window.layoutIfNeeded()
            livePaint.layer.displayIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            let unmaskedPortal = CGRect(x: 80, y: 129, width: 120, height: 21)
            let tinted = pixels.points {
                $0.red > 200 && $0.blue > 200 && $0.green < 235
            }.filter { unmaskedPortal.contains($0) }
            #expect(tinted.isEmpty, "\(tinted.count) magenta-tinted pixels in rotated portal, first \(tinted.prefix(4))")
            #expect(fixture.mask.extentStatsForTesting.count == 0)
        }

        @Test("A 3D perspective portal under an uncopied reporter does not reuse the source's downsampled pin")
        func perspectivePortalUnderUncopiedReporterDoesNotReuseDownsampledPin() async throws {
            let windowFrame = CGRect(x: 0, y: 0, width: 640, height: 520)
            let mirror = try makeMirror()
            let window = makeWindow(frame: windowFrame)
            await prewarm(mirror, for: window)
            let paint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
            paint.contentScaleFactor = 3
            paint.contentMode = .scaleToFill
            paint.secretX = 0
            // Positive Y rotation tilts x > 0 away from the eye so the AABB stays within 160x100 while the step is non-affine.
            var portalTransform = CATransform3DIdentity
            portalTransform.m34 = -1.0 / 500.0
            portalTransform = CATransform3DRotate(portalTransform, 0.6, 0, 1, 0)
            let portal = try makePortal(showing: paint.layer, frame: .zero,
                                        matchesPosition: false, matchesTransform: false, hidesSource: false)
            portal.bounds = paint.bounds
            portal.anchorPoint = .zero
            portal.position = CGPoint(x: 100, y: 180)
            portal.transform = portalTransform
            let reporterRect = CGRect(x: 100, y: 180, width: 60, height: 100)
            let offscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let reporter = PostHogMaskReporterUIView(frame: reporterRect.offsetBy(dx: -3000, dy: 0))
            offscreen.addSubview(reporter)
            window.addSubview(paint)
            window.layer.addSublayer(portal)
            window.addSubview(offscreen)
            defer {
                reporter.removeFromSuperview()
                offscreen.removeFromSuperview()
            }
            window.layoutIfNeeded()
            paint.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(paint.layer.contents as AnyObject?)) == "CABackingStore")
            try #require(reporter.toPresentationRect(window) == reporterRect)

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            try #require(frame.copies.index().copies(of: reporter.layer).isEmpty)
            let copies = frame.copies.index().copies(of: paint.layer)
            try #require(copies.count == 2)
            let sourceCopy = try #require(copies.first { $0.placement != nil })
            let portalCopy = try #require(copies.first { $0.placement == nil })
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporterRect, inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            #expect(sourceCopy.liveBackingStore == nil)
            #expect(portalCopy.liveBackingStore == nil)
            let sourceImage = try #require(sourceCopy.contents as AnyObject?)
            let portalImage = try #require(portalCopy.contents as AnyObject?)
            try #require(CFGetTypeID(sourceImage) == CGImage.typeID)
            try #require(CFGetTypeID(portalImage) == CGImage.typeID)
            #expect(sourceCopy.pinnedDownsampled == true)
            #expect(portalCopy.pinnedDownsampled == false)
            #expect(sourceImage !== portalImage)
            #expect((portalImage as! CGImage).width == 480)

            let fixture = try await makeFixture(window: makeWindow(frame: windowFrame))
            defer { fixture.close() }
            let livePaint = SlidingSecretView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
            livePaint.contentScaleFactor = 3
            livePaint.contentMode = .scaleToFill
            livePaint.secretX = 0
            let livePortal = try makePortal(showing: livePaint.layer, frame: .zero,
                                            matchesPosition: false, matchesTransform: false, hidesSource: false)
            livePortal.bounds = livePaint.bounds
            livePortal.anchorPoint = .zero
            livePortal.position = CGPoint(x: 100, y: 180)
            livePortal.transform = portalTransform
            let liveOffscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let liveReporter = PostHogMaskReporterUIView(frame: reporterRect.offsetBy(dx: -3000, dy: 0))
            liveOffscreen.addSubview(liveReporter)
            fixture.window.addSubview(livePaint)
            fixture.window.layer.addSublayer(livePortal)
            fixture.window.addSubview(liveOffscreen)
            defer {
                liveReporter.removeFromSuperview()
                liveOffscreen.removeFromSuperview()
            }
            fixture.window.layoutIfNeeded()
            livePaint.layer.displayIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            let unmaskedPortal = CGRect(x: 160, y: 180, width: 120, height: 100)
            let tinted = pixels.points {
                $0.red > 200 && $0.blue > 200 && $0.green < 235
            }.filter { unmaskedPortal.contains($0) }
            #expect(tinted.isEmpty, "\(tinted.count) magenta-tinted pixels in perspective portal, first \(tinted.prefix(4))")
            #expect(fixture.mask.extentStatsForTesting.count == 0)
        }

        @Test("An unpinnable CALayer.mask or mask sublayer under an uncopied reporter is hidden and cleared instead of painted opaque black",
              arguments: [false, true])
        func writtenInPlaceMaskUnderUncopiedReporterHidesInsteadOfRevealing(nestedInMaskSublayer: Bool) async throws {
            func makeHalfAlphaSurface() throws -> IOSurface {
                let surface = try #require(IOSurface(properties: [.width: 160, .height: 100, .bytesPerElement: 4, .pixelFormat: 0x4247_5241]))
                surface.lock(options: [], seed: nil)
                defer { surface.unlock(options: [], seed: nil) }
                let context = CGContext(data: surface.baseAddress, width: surface.width, height: surface.height, bitsPerComponent: 8,
                                        bytesPerRow: surface.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                context?.clear(CGRect(x: 0, y: 0, width: 160, height: 100))
                context?.setFillColor(UIColor.white.cgColor)
                context?.fill(CGRect(x: 0, y: 0, width: 80, height: 100))
                return surface
            }

            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let secret = UIView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            secret.backgroundColor = .magenta
            let surfaceLayer = CALayer()
            surfaceLayer.frame = secret.bounds
            surfaceLayer.contents = try makeHalfAlphaSurface()
            if nestedInMaskSublayer {
                let container = CALayer()
                container.frame = secret.bounds
                container.addSublayer(surfaceLayer)
                secret.layer.mask = container
            } else {
                secret.layer.mask = surfaceLayer
            }
            let reporterRect = CGRect(x: 20, y: 40, width: 80, height: 100)
            let offscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let reporter = PostHogMaskReporterUIView(frame: reporterRect.offsetBy(dx: -3000, dy: 0))
            offscreen.addSubview(reporter)
            window.addSubview(secret)
            window.addSubview(offscreen)
            defer {
                reporter.removeFromSuperview()
                offscreen.removeFromSuperview()
            }
            window.layoutIfNeeded()
            try #require(reporter.toPresentationRect(window) == reporterRect)

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            try #require(frame.copies.index().copies(of: reporter.layer).isEmpty)
            let maskCopy = try #require(frame.copies.index().copies(of: surfaceLayer).first)
            let region = PostHogReplayIntegration.MaskedRegion(reporter, rect: reporterRect, inline: .extent)
            _ = mirror.maskInline([region], in: frame) { _, _ in .container }

            #expect(maskCopy.isHidden == true)
            #expect(maskCopy.contents == nil)
            #expect(maskCopy.backgroundColor == nil)
            #expect(maskCopy.sublayers == nil)

            let fixture = try await makeFixture()
            defer { fixture.close() }
            let liveSecret = UIView(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            liveSecret.backgroundColor = .magenta
            let liveSurfaceLayer = CALayer()
            liveSurfaceLayer.frame = liveSecret.bounds
            liveSurfaceLayer.contents = try makeHalfAlphaSurface()
            if nestedInMaskSublayer {
                let container = CALayer()
                container.frame = liveSecret.bounds
                container.addSublayer(liveSurfaceLayer)
                liveSecret.layer.mask = container
            } else {
                liveSecret.layer.mask = liveSurfaceLayer
            }
            let liveOffscreen = UIView(frame: CGRect(x: 3000, y: 0, width: 100, height: 100))
            let liveReporter = PostHogMaskReporterUIView(frame: reporterRect.offsetBy(dx: -3000, dy: 0))
            liveOffscreen.addSubview(liveReporter)
            fixture.window.addSubview(liveSecret)
            fixture.window.addSubview(liveOffscreen)
            defer {
                liveReporter.removeFromSuperview()
                liveOffscreen.removeFromSuperview()
            }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            let hiddenRight = CGRect(x: 100, y: 40, width: 80, height: 100)
            let revealed = pixels.points(where: Self.isMagenta).filter { hiddenRight.contains($0) }
            #expect(revealed.isEmpty, "\(revealed.count) magenta pixels revealed outside the uncopied reporter by blacked-out mask")
            #expect(fixture.mask.extentStatsForTesting.count == 0)
        }

        @Test(
            "Main-thread cost of pinning a partly covered layer's backing store, per layer (prints, doesn't assert)",
            .enabled(if: benchmarksEnabled, "compile-gated (GPU_MASK_BENCHMARKS) — use `make gpuMaskBenchmarks`")
        )
        func pinnedBackingStoreCost() throws {
            let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            defer { window.isHidden = true }
            let nativeScale = window.screen.scale
            func median(_ values: [Double]) -> Double {
                values.sorted()[values.count / 2]
            }
            let maxPixels = PostHogInlineMask.maxBitmapBytes / 4
            let cases: [(label: String, size: CGSize, mode: UIView.ContentMode)] = [
                ("402x874 resize", CGSize(width: 402, height: 874), .scaleToFill),
                ("370x44 resize", CGSize(width: 370, height: 44), .scaleToFill),
                ("370x44 left", CGSize(width: 370, height: 44), .left),
            ]
            var costs: [String] = []
            for item in cases {
                let view = SlidingSecretView(frame: CGRect(origin: .zero, size: item.size))
                view.contentMode = item.mode
                window.addSubview(view)
                defer { view.removeFromSuperview() }
                CATransaction.flush()
                let backingStore = try #require(view.layer.contents)
                try #require(try Self.kind(of: backingStore as AnyObject) == "CABackingStore")
                var times: [Double] = []
                var pinnedScale: CGFloat = 0
                for _ in 0 ..< 15 {
                    let node = MirrorNode(kind: .plain)
                    node.bounds = view.layer.bounds
                    node.contentsScale = view.layer.contentsScale
                    node.contentsGravity = view.layer.contentsGravity
                    node.placement = PostHogInlineMask.Placement(toWindow: .identity, hasPlainSublayers: true)
                    node.setBackingStoreContents(backingStore)
                    let start = CACurrentMediaTime()
                    _ = try #require(node.pinBackingStore(captureScale: 1, maxPixels: maxPixels))
                    times.append((CACurrentMediaTime() - start) * 1000)
                    pinnedScale = node.contentsScale
                }
                costs.append("\(item.label) (\(Int(pinnedScale))x) \(String(format: "%.2f", median(times)))")
            }
            print("PIN-COST per layer median ms (native \(nativeScale)x, capture 1x): \(costs.joined(separator: ", "))")
        }

        @Test("A label partly covered for a postHogMask extent whose text moves out from under the cover before the encode uploads none of it",
              arguments: [true, false])
        func partlyCoveredLabelRedrawnBeforeEncodeLeaksNothing(redrawWhileEncodeHeld: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            fixture.config.maskAllTextInputs = false
            let label = UILabel(frame: CGRect(x: 20, y: 40, width: 160, height: 100))
            label.text = "WW"
            label.font = .boldSystemFont(ofSize: 30)
            label.textColor = .magenta
            label.backgroundColor = .white
            label.textAlignment = .left
            fixture.window.addSubview(label)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let before = try await Pixels(capture(fixture).image)
            #expect(before.count(where: Self.isMagenta) == 0)
            #expect(before.count(in: CGRect(x: 102, y: 42, width: 76, height: 96)) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 76 * 96,
                    "the right half kept, so the label was covered, not replaced")

            let pixels = try await capture(fixture, redrawingWhileEncodeHeld: redrawWhileEncodeHeld) {
                label.textAlignment = .right
                label.backgroundColor = .yellow
                reporter.frame.origin.x = 100
                CATransaction.flush()
            }
            expectNoMagenta(pixels, "label held=\(redrawWhileEncodeHeld)")
        }

        @Test("A lens portal or its source mid-animation has its masks where the pixels are drawn", arguments: [true, false])
        func animatingLensPortalMasksFollowPresentation(animatePortal: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let field = noCaptureView(CGRect(x: 10, y: 10, width: 100, height: 40), color: .clear)
            let secret = UIView(frame: field.bounds.insetBy(dx: 5, dy: 5))
            secret.backgroundColor = .magenta
            field.addSubview(secret)
            source.addSubview(field)
            window.addSubview(source)
            let portal = try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 120, height: 60))
            window.layer.addSublayer(portal)

            // Held at its start for the whole capture, while the model already sits at the destination.
            let moving = animatePortal ? portal : source.layer
            let start = moving.position
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            moving.position.y += 50
            CATransaction.commit()
            let animation = CABasicAnimation(keyPath: "position")
            animation.fromValue = NSValue(cgPoint: start)
            animation.toValue = NSValue(cgPoint: start)
            animation.duration = 1000
            animation.beginTime = moving.convertTime(CACurrentMediaTime(), from: nil) - 1
            moving.add(animation, forKey: "position")
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(moving.presentation()?.position == start)

            let (image, rects) = try await render(window, with: mirror)
            let pixels = try Pixels(image)
            #expect(count(pixels, in: CGRect(x: 55, y: 195, width: 90, height: 30), where: Self.isMagenta) > 90 * 30 * 9 / 10)
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        @Test("A matched portal whose source's parent is mid-animation draws the source where its masks are measured")
        func matchedPortalUnderAnimatingParentFollowsPresentation() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let parent = UIView(frame: CGRect(x: 20, y: 20, width: 160, height: 100))
            let field = secretField(CGRect(x: 10, y: 10, width: 120, height: 60))
            parent.addSubview(field)
            window.addSubview(parent)
            // Over the whole window, so the source shows wherever the portal places it.
            window.layer.addSublayer(try makePortal(showing: field.layer, frame: window.bounds))
            CATransaction.flush()
            try await animateDown(parent.layer, by: 150)

            let (image, rects) = try await render(window, with: mirror)
            // Where the parent's presentation holds it: 20 + 10 + 5 down.
            #expect(try count(Pixels(image), in: CGRect(x: 35, y: 35, width: 110, height: 50), where: Self.isMagenta) > 110 * 50 * 9 / 10)
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        @Test("A matched portal whose source's superlayer has a sublayer transform is left out instead of drawn off its masks")
        func matchedPortalUnderSublayerTransformIsLeftOut() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let container = UIView(frame: window.bounds)
            container.layer.sublayerTransform = CATransform3DMakeScale(0.5, 0.5, 1)
            let field = secretField(CGRect(x: 20, y: 20, width: 120, height: 60))
            container.addSubview(field)
            window.addSubview(container)
            window.layer.addSublayer(try makePortal(showing: field.layer, frame: window.bounds))
            window.layoutIfNeeded()

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(!frame.portalSources.contains { $0.view === field })
            frame.release()

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @Test("A matched portal that transforms or flips its own sublayers is left out instead of drawn off its masks",
              arguments: [false, true])
        func matchedPortalTransformingItsSublayersIsLeftOut(flipped: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let field = secretField(CGRect(x: 20, y: 20, width: 120, height: 60))
            window.addSubview(field)
            let portal = try makePortal(showing: field.layer, frame: window.bounds)
            if flipped {
                portal.isGeometryFlipped = true
            } else {
                portal.sublayerTransform = CATransform3DMakeScale(0.5, 0.5, 1)
            }
            window.layer.addSublayer(portal)
            window.layoutIfNeeded()

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(!frame.portalSources.contains { $0.view === field })
            frame.release()

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @Test("A lens portal that transforms or flips its own sublayers keeps what it draws inside its mask",
              arguments: [false, true])
        func lensPortalTransformingItsSublayersStaysMasked(flipped: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            source.addSubview(secretField(CGRect(x: 10, y: 10, width: 100, height: 40)))
            window.addSubview(source)
            let portalRect = CGRect(x: 40, y: 180, width: 120, height: 60)
            let portal = try makeLensPortal(showing: source, frame: portalRect)
            if flipped {
                portal.isGeometryFlipped = true
            } else {
                portal.sublayerTransform = CATransform3DMakeTranslation(60, 30, 0)
            }
            window.layer.addSublayer(portal)
            window.layoutIfNeeded()

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.portalSources.contains { $0.view === source && $0.portalRect == portalRect })
            frame.release()

            // Clipped to the portal, which is masked whole.
            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @Test("A matched portal whose source's superlayer is an app layer moved since its last commit draws the source where its mask is")
        func matchedPortalOverUncommittedAppSuperlayerDrawsSourceMasked() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let container = try appLayerView()
            container.frame = CGRect(x: 0, y: 0, width: 200, height: 120)
            container.backgroundColor = .clear
            let field = secretField(CGRect(x: 20, y: 20, width: 120, height: 60))
            container.addSubview(field)
            window.addSubview(container)
            window.layer.addSublayer(try makePortal(showing: field.layer, frame: window.bounds))
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            try #require(container.layer.presentation() != nil)

            // No run-loop turn in between, no animation: the model moves, the presentation stays.
            container.frame.origin.y += 150
            try #require(container.layer.animationKeys() == nil)

            // `build` commits the move, so the portal places the source where its mask is measured.
            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.portalSources.contains { $0.view === field })
            frame.release()

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @Test("A lens portal under an animating app layer is left out with it, and its source is drawn where it sits, masked")
        func lensPortalUnderAnimatingAppLayerIsLeftOut() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            source.addSubview(secretField(CGRect(x: 10, y: 10, width: 100, height: 40)))
            window.addSubview(source)
            let container = try appLayerView()
            container.frame = CGRect(x: 20, y: 100, width: 160, height: 80)
            container.backgroundColor = .clear
            window.addSubview(container)
            container.layer.addSublayer(try makeLensPortal(showing: source, frame: CGRect(x: 20, y: 10, width: 120, height: 60)))
            CATransaction.flush()
            try await animateDown(container.layer, by: 100)

            let frame = try #require(mirror.build(window: window, scale: 1))
            #expect(frame.culledLayers.contains(ObjectIdentifier(container.layer)))
            #expect(frame.portalSources.isEmpty)
            frame.release()

            try await expectNoUnmaskedMagenta(window, mirror: mirror)
        }

        @Test("A lens portal whose bounds origin is mid-animation draws its source where its masks are measured")
        func lensPortalWithAnimatingBoundsOriginFollowsPresentation() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            source.addSubview(secretField(CGRect(x: 10, y: 10, width: 100, height: 40)))
            window.addSubview(source)
            // Taller than the source, so it would still show the source moved down by the model's origin.
            let portal = try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 150, width: 120, height: 140))
            window.layer.addSublayer(portal)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            portal.bounds.origin.y = 60
            CATransaction.commit()
            try await hold(portal, keyPath: "bounds.origin", at: NSValue(cgPoint: .zero))
            try #require(portal.presentation()?.bounds.origin == .zero)

            let (image, rects) = try await render(window, with: mirror)
            // On the portal at the field's offset in the source: 150 + 10 + 5 down.
            #expect(try count(Pixels(image), in: CGRect(x: 55, y: 165, width: 90, height: 30), where: Self.isMagenta) > 90 * 30 * 9 / 10)
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        @Test("A portal inside another portal's source draws nothing through the outer portal")
        func nestedPortalIsNotDrawnThroughOuterPortal() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let secret = noCaptureView(CGRect(x: 20, y: 240, width: 60, height: 40))
            window.addSubview(secret)
            let outerSource = UIView(frame: CGRect(x: 20, y: 20, width: 160, height: 80))
            outerSource.backgroundColor = .blue
            window.addSubview(outerSource)
            outerSource.layer.addSublayer(try makePortal(showing: secret.layer, frame: CGRect(x: 10, y: 10, width: 60, height: 40),
                                                         matchesPosition: false, matchesTransform: false))
            window.layer.addSublayer(try makePortal(showing: outerSource.layer, frame: CGRect(x: 20, y: 120, width: 160, height: 80),
                                                    matchesPosition: false, matchesTransform: false))

            let (image, rects) = try await render(window, with: mirror)
            let pixels = try Pixels(image)
            #expect(pixels[150, 160] == .blue)
            #expect(count(pixels, in: CGRect(x: 30, y: 130, width: 60, height: 40), where: Self.isMagenta) == 0)
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        @Test("postHogMask reporters in a portal's source mask what the portal draws when the source sits under a transparent or hidden parent",
              arguments: [(true, false), (false, false), (true, true), (false, true)] as [(Bool, Bool)])
        func portalSourceUnderInvisibleParentKeepsReporterMasks(lens: Bool, hiddenParent: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let parent = UIView(frame: window.bounds)
            if hiddenParent {
                parent.isHidden = true
            } else {
                parent.alpha = 0
            }
            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            let secret = UIView(frame: CGRect(x: 20, y: 15, width: 60, height: 30))
            secret.backgroundColor = .magenta
            // Larger than the secret: masks are drawn with rounded corners.
            let reporter = PostHogMaskReporterUIView(frame: secret.frame.insetBy(dx: -8, dy: -8))
            source.addSubview(secret)
            source.addSubview(reporter)
            parent.addSubview(source)
            window.addSubview(parent)
            defer { reporter.removeFromSuperview() }
            let portal = lens
                ? try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 120, height: 60))
                : try makePortal(showing: source.layer, frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            window.layer.addSublayer(portal)

            let (image, rects) = try await render(window, with: mirror)
            #expect(!(try Pixels(image)).points(where: Self.isMagenta).isEmpty)
            #expect(try maskedPixels(image, rects).points(where: Self.isMagenta).isEmpty)
        }

        @Test("A postHogMask reporter not yet laid out under a portal source's transparent parent masks what the portal draws instead of skipping the frame",
              arguments: [true, false])
        func unsettledReporterUnderInvisibleParentMasksPortal(lens: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let parent = UIView(frame: window.bounds)
            parent.alpha = 0
            let source = UIView(frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            source.backgroundColor = .magenta
            parent.addSubview(source)
            window.addSubview(parent)
            let portal = lens
                ? try makeLensPortal(showing: source, frame: CGRect(x: 40, y: 180, width: 120, height: 60))
                : try makePortal(showing: source.layer, frame: CGRect(x: 20, y: 20, width: 120, height: 60))
            window.layer.addSublayer(portal)

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            // `build` commits, which lays out any reporter already there: this one arrives after it.
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 10, y: 10, width: 60, height: 30))
            source.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            try #require(!reporter.hasCompletedFirstLayout)
            let rects = try #require(PostHogReplayIntegration().collectMaskableRects(in: window, culledLayers: frame.culledLayers,
                                                                                     portalSources: frame.portalSources))
            #expect(rects.contains(lens ? window.layer.convert(portal.bounds, from: portal) : source.frame))
        }

        @Test("A huge Metal layer's placeholder bitmap is capped instead of sized to the layer")
        func hugeMetalLayerPlaceholderIsCapped() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            await prewarm(mirror, for: window)

            let metal = MetalView(frame: CGRect(x: -5000, y: -5000, width: 10000, height: 10000))
            window.addSubview(metal)
            window.layoutIfNeeded()

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            freezeAndMaterialize(frame)
            let images = mirror.copiesForTesting.compactMap { $0.contents as AnyObject? }
                .filter { CFGetTypeID($0) == CGImage.typeID }.map { $0 as! CGImage }
            let placeholder = try #require(images.first)
            #expect(max(placeholder.width, placeholder.height) <= 1024, "\(placeholder.width) x \(placeholder.height)")
        }

        // MARK: - Lifecycle

        private func makeSut(gpuCapture: Bool = true) throws -> (PostHogSDK, PostHogReplayIntegration, ReplaySnapshots) {
            try makeScreenshotReplaySut { $0.captureMethod = gpuCapture ? .gpu : .standard }
        }

        /// A window with magenta content inset in a masked field, as text sits in a text field: masks are drawn with
        /// rounded corners, so a fully magenta field would show at the corners. The magenta is layer contents, since a
        /// background colour survives inline masking as chrome.
        private func windowWithContent(frame: CGRect = CGRect(x: 0, y: 0, width: 200, height: 300)) throws -> UIWindow {
            let window = makeWindow(frame: frame)
            let field = noCaptureView(CGRect(x: 10, y: 10, width: 60, height: 50), color: .clear)
            let secret = UIView(frame: field.bounds.insetBy(dx: 5, dy: 5))
            secret.layer.contents = try magentaContents(secret.bounds.size)
            field.addSubview(secret)
            window.addSubview(field)
            window.layoutIfNeeded()
            return window
        }

        @Test("A first capture waits for its renderer, uploads one screenshot and gives the slot back")
        func captureCompletes() async throws {
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let window = try windowWithContent()

            // No renderer yet: the capture keeps the slot while one is built off-main, then resumes.
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1))
            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            #expect(integration.isScreenshotRenderInFlightForTesting)

            await waitForCaptureToFinish(integration)
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(snapshots.screenshots.count == 1)
        }

        @Test("A capture whose mirror leaves out the full-window cover uploads one screenshot from the default path")
        func culledCoverCaptureFallsBackAndUploads() async throws {
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeSut()
            // drawHierarchy draws nothing in this hostless bundle; the fallback still has to upload a frame.
            PostHogReplayIntegration.screenshotRendererForTesting = .presentationTree
            defer { PostHogReplayIntegration.screenshotRendererForTesting = nil }
            integration.gpuMirror = mirror
            defer { sut.close() }
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let window = makeWindow()
            await prewarm(mirror, for: window)
            defer { window.rootViewController = nil }
            _ = try farCulledCover(in: window)
            let frame = try #require(mirror.build(window: window, scale: 1))
            try #require(integration.maskableRects(for: frame, in: window) == .fallback)
            frame.release()

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))

            await waitForCaptureToFinish(integration)
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(snapshots.screenshots.count == 1)
        }

        @Test("Replay stopping between the two turns drops the frame and frees the slot")
        func replayStoppedBetweenTurns() async throws {
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let window = try windowWithContent()
            await prewarm(mirror, for: window)

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            sut.stopSessionRecording()

            await waitForCaptureToFinish(integration)
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(snapshots.screenshots.isEmpty)
        }

        @Test("The window going away between the two turns drops the frame and frees the slot")
        func windowGoneBetweenTurns() async throws {
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            await prewarm(mirror, for: makeWindow())

            weak var weakWindow: UIWindow?
            // The pool drains UIKit's autoreleased references; a shown window is retained by the app until hidden.
            let started = try autoreleasepool {
                let window = try windowWithContent()
                weakWindow = window
                let started = integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut)
                window.isHidden = true
                return started
            }
            #expect(started)
            #expect(weakWindow == nil)

            await waitForCaptureToFinish(integration)
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(snapshots.screenshots.isEmpty)
        }

        @Test("The app going to the background between the two turns drops the frame and frees the slot")
        func backgroundedBetweenTurns() async throws {
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let window = try windowWithContent()
            await prewarm(mirror, for: window)

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            mockLifecycle.isInBackground = true

            await waitForCaptureToFinish(integration)
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(snapshots.screenshots.isEmpty)
        }

        @Test("A capture whose queued encode the background drain skipped uploads nothing, falls back to nothing and frees the slot")
        func drainedEncodeEndsCapture() async throws {
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            // A fallback here would upload a frame from the default path.
            PostHogReplayIntegration.screenshotRendererForTesting = .presentationTree
            defer { PostHogReplayIntegration.screenshotRendererForTesting = nil }
            var rendered = false
            PostHogReplayIntegration.beforeEncodeForTesting = {
                rendered = true
                return true
            }
            defer { PostHogReplayIntegration.beforeEncodeForTesting = nil }
            let window = try windowWithContent()
            await prewarm(mirror, for: window)

            await startCaptureThenBackground(mockLifecycle) {
                integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut)
            }

            await waitForCaptureToFinish(integration)
            #expect(!rendered)
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(snapshots.screenshots.isEmpty)
        }

        @Test("A capture whose render fails falls back to the default path, unless the app went to the background meanwhile",
              arguments: [false, true])
        func failedEncodeFallsBack(backgrounded: Bool) async throws {
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            // drawHierarchy draws nothing in this hostless bundle; the fallback still has to upload a frame.
            PostHogReplayIntegration.screenshotRendererForTesting = .presentationTree
            defer { PostHogReplayIntegration.screenshotRendererForTesting = nil }
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            PostHogReplayIntegration.beforeEncodeForTesting = {
                DispatchQueue.main.sync { mockLifecycle.isInBackground = backgrounded }
                return false
            }
            defer { PostHogReplayIntegration.beforeEncodeForTesting = nil }
            let window = try windowWithContent()
            await prewarm(mirror, for: window)

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))

            await waitForCaptureToFinish(integration)
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(snapshots.screenshots.count == (backgrounded ? 0 : 1))
        }

        @Test("With the flag off, a capture takes the default path and never touches the GPU capture")
        func flagOffTakesDefaultPath() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut(gpuCapture: false)
            defer { sut.close() }
            integration.gpuMirror = mirror
            let window = try windowWithContent()

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            await waitForCaptureToFinish(integration)
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1))
            #expect(!mirror.hasAttachedFrameForTesting)
        }

        @Test("GPU and default capture upload the size screenshotScale sets: one pixel per point unset, else that fraction of native",
              arguments: [nil, 0.5, 1.0] as [Double?], [true, false])
        func uploadedScreenshotSize(screenshotScale: Double?, gpu: Bool) async throws {
            let mirror = try makeMirror()
            let (sut, integration, snapshots) = try makeScreenshotReplaySut {
                $0.captureMethod = gpu ? .gpu : .standard
                $0.screenshotScale = screenshotScale.map { NSNumber(value: $0) }
            }
            integration.gpuMirror = mirror
            defer { sut.close() }
            // drawHierarchy draws nothing in this hostless bundle; the default path's size is what's under test.
            PostHogReplayIntegration.screenshotRendererForTesting = .presentationTree
            defer { PostHogReplayIntegration.screenshotRendererForTesting = nil }
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let window = try windowWithContent(frame: UIScreen.main.bounds)
            try #require(window.screen.scale == 3, "the expected sizes are for a 3x simulator")
            // 402x874 pt (iPhone 17 Pro): 402x874 px unset, 603x1311 at 0.5, 1206x2622 at 1.0.
            let pixelsPerPoint = screenshotScale.map { 3 * CGFloat($0) } ?? 1
            // Each size builds its own renderer; build it up front so the wait below only covers the capture.
            if gpu {
                await prewarm(mirror, for: window, scale: integration.gpuPixelScale(window))
            }

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            await waitForCaptureToFinish(integration)

            let image = try snapshots.firstScreenshotImage()
            #expect(image.width == Int((window.bounds.width * pixelsPerPoint).rounded(.up)))
            #expect(image.height == Int((window.bounds.height * pixelsPerPoint).rounded(.up)))
            #expect(try Pixels(image).points(where: Self.isMagenta).isEmpty)
        }

        @Test("Shared high-resolution contents are filtered when the mirror downscales them, not point-sampled")
        func downscaledContentsAreFiltered() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window, scale: 0.5)

            // A 1 px black column every 6 px at 3x: thin strokes, as in small glyphs, one per output pixel at 0.5x.
            // Point or bilinear sampling lands between strokes and drops them; filtering keeps 1/6 of each.
            let side = 120
            let stripes = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            stripes.setFillColor(UIColor.white.cgColor)
            stripes.fill(CGRect(x: 0, y: 0, width: side, height: side))
            stripes.setFillColor(UIColor.black.cgColor)
            for x in stride(from: 0, to: side, by: 6) {
                stripes.fill(CGRect(x: x, y: 0, width: 1, height: side))
            }
            let view = UIView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            view.layer.contents = stripes.makeImage()
            view.layer.contentsScale = 3
            window.addSubview(view)

            let pixels = try await Pixels(render(window, with: mirror, scale: 0.5).0)
            // The view covers 20 x 20 output pixels; keep clear of its edges.
            let greys = (12 ..< 28).flatMap { y in (12 ..< 28).map { x in Int(pixels[x, y].red) } }
            // 5/6 white: about 212.
            #expect(greys.allSatisfy { (190 ... 235).contains($0) }, "min \(greys.min() ?? -1) max \(greys.max() ?? -1)")
        }

        @Test("Mirrored layer trees are freed after each capture")
        func mirroredLayersAreFreed() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeScreenshotReplaySut { $0.captureMethod = .gpu }
            integration.gpuMirror = mirror
            defer { sut.close() }
            let mockLifecycle = MockApplicationLifecyclePublisher()
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let window = try windowWithContent()
            // Nested, as in real screens: only layers below the root's children were kept alive.
            let list = UIView(frame: CGRect(x: 0, y: 70, width: 200, height: 200))
            for row in 0 ..< 40 {
                let label = UILabel(frame: CGRect(x: 10, y: CGFloat(row) * 5, width: 180, height: 5))
                label.text = "Row \(row)"
                list.addSubview(label)
            }
            window.addSubview(list)

            let captures = 30
            for _ in 0 ..< captures {
                #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
                await waitForCaptureToFinish(integration)
            }
            // Detached on the encode queue, then taken apart on the replay queue.
            PostHogReplayIntegration.gpuEncodeQueueForTesting.sync {}
            await drainReplayQueue()

            let perCapture = mirror.copiesMadeForTesting / captures
            let live = mirror.copiesForTesting.count
            #expect(perCapture > 40)
            #expect(live < perCapture, "\(live) mirror layers alive after \(captures) captures of \(perCapture)")
        }

        @Test("A memory warning while GPU capture is configured frees the cached renderers")
        func memoryWarningPurgesRenderers() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let window = makeWindow()
            await prewarm(mirror, for: window)
            #expect(!mirror.needsPrewarm(for: window.bounds.size, scale: 1))

            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1))
        }

        @Test("Uninstalling frees the cached renderers, and later memory warnings are no longer observed")
        func uninstallPurgesRenderers() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            integration.gpuMirror = mirror
            let window = makeWindow()
            await prewarm(mirror, for: window)

            sut.close()
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1))

            await prewarm(mirror, for: window)
            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            #expect(!mirror.needsPrewarm(for: window.bounds.size, scale: 1))
        }

        @Test("Coming back to the foreground redraws the host layers whose backing stores a capture shared, even after a purge")
        func foregroundRedrawsSharedBackingStores() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            let image = UIImageView(frame: CGRect(x: 80, y: 20, width: 40, height: 40))
            image.image = Self.solidImage(.blue)
            window.addSubview(drawn)
            window.addSubview(image)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            let contents = try #require(drawn.layer.contents as AnyObject?)
            try #require(try Self.kind(of: contents) == "CABackingStore")

            let frame = try #require(mirror.build(window: window, scale: 1))
            frame.release()
            #expect(mirror.sharedBackingStoreLayersForTesting.contains { $0 === drawn.layer })
            #expect(!mirror.sharedBackingStoreLayersForTesting.contains { $0 === image.layer })
            #expect(!drawn.layer.needsDisplay())

            // Suspended apps often get a memory warning before they come back.
            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            #expect(drawn.layer.needsDisplay())
        }

        @Test("Uninstalling stops redrawing shared backing stores on foreground")
        func uninstallStopsForegroundRedraw() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeSut()
            integration.gpuMirror = mirror
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            frame.release()
            try #require(mirror.sharedBackingStoreLayersForTesting.contains { $0 === drawn.layer })

            sut.close()
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            #expect(!drawn.layer.needsDisplay())
        }

        @Test("Purging frees the cached renderers, so the next capture at that size builds its renderer again")
        func purgeFreesRenderers() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            #expect(!mirror.needsPrewarm(for: window.bounds.size, scale: 1))

            mirror.purge()
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1))
            let (image, _) = try await render(window, with: mirror)
            #expect(try Pixels(image)[100, 150] == .white)
        }

        @Test("Purging while a frame is in flight leaves that frame's renderer to finish it")
        func purgeDuringFrameKeepsItsRenderer() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .blue)
            await prewarm(mirror, for: window)

            let frame = try #require(mirror.build(window: window, scale: 1))
            freezeAndMaterialize(frame)
            mirror.purge()
            #expect(frame.encode())
            let image = await withCheckedContinuation { continuation in
                frame.readbackResult(on: .global()) { continuation.resume(returning: $0.image) }
            }
            frame.release()
            #expect(try Pixels(#require(image))[100, 150] == .blue)
        }

        @Test("Purging while a frame's layers wait to be made off main leaves the frame its renderer, and its release frees them")
        func purgeBeforeMaterializeKeepsFrameRenderer() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .blue)
            await prewarm(mirror, for: window)

            let frame = try #require(mirror.build(window: window, scale: 1))
            let unblock = blockEncodeQueue()
            frame.freeze()
            mirror.purge()
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1))
            unblock()
            let readback = await withCheckedContinuation { continuation in
                PostHogReplayIntegration.encodeAndReadBack(frame) { continuation.resume(returning: $0) }
            }
            frame.release()
            #expect(try Pixels(#require(readback?.image))[100, 150] == .blue)
            PostHogReplayIntegration.gpuEncodeQueueForTesting.sync {}
            await drainReplayQueue()
            #expect(mirror.copiesMadeForTesting > 0)
            #expect(mirror.copiesForTesting.isEmpty)
        }

        @Test("Purging while a renderer warms up keeps it out of the cache, and still calls back the capture waiting for it")
        func purgeDuringPrewarmLeavesCacheEmpty() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            var completed = false
            mirror.prewarm(size: window.bounds.size, scale: 1) { completed = true }
            mirror.purge()
            #expect(completed)

            // Long enough for the warm-up purged above to finish and report back.
            try await Task.sleep(nanoseconds: 1_000_000_000)
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: 1))
        }

        @Test("A memory warning while a capture waits on the warm-up ends that capture, without starting another warm-up")
        func purgeWhileCaptureWaitsOnWarmUpDoesNotWarmUpAgain() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            PostHogReplayIntegration.prewarmWindowForTesting = window
            defer { PostHogReplayIntegration.prewarmWindowForTesting = nil }
            let (sut, integration, _) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let scale = integration.gpuPixelScale(window)
            // Let any warm-up the SDK's setup started finish, then start from an empty cache.
            try await Task.sleep(nanoseconds: 1_000_000_000)
            mirror.purge()
            try #require(mirror.needsPrewarm(for: window.bounds.size, scale: scale))

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            mirror.purge()
            await waitForCaptureToFinish(integration)
            // Long enough for a second warm-up, had one started, to finish.
            try await Task.sleep(nanoseconds: 1_000_000_000)
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: scale))
        }

        // MARK: - Deferred materialization and main-thread CATransaction safety

        @Test("A host change after turn 1, before the frame's layers are made on turn 2, doesn't reach the frame")
        func hostChangeBeforeMaterializeIsNotCopied() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let view = UIView(frame: CGRect(x: 20, y: 20, width: 60, height: 60))
            view.backgroundColor = .blue
            window.addSubview(view)
            window.layoutIfNeeded()

            let frame = try #require(mirror.build(window: window, scale: 1))
            let unblock = blockEncodeQueue()
            frame.freeze()
            view.backgroundColor = .red
            view.frame.origin = CGPoint(x: 100, y: 200)
            CATransaction.flush()
            unblock()
            PostHogReplayIntegration.gpuEncodeQueueForTesting.sync {}
            try #require(frame.materializeIfNeeded() == .ready)
            #expect(frame.encode())
            let image = await readback(frame)
            frame.release()
            let pixels = try Pixels(#require(image))
            #expect(pixels[50, 50] == .blue)
            #expect(pixels[130, 230] == .white)
        }

        @Test("A background drain skips a frame's queued backing-store prep or render, and the frame's release still detaches and frees its layers",
              arguments: [false, true])
        func drainedFrameStillDetaches(madeBeforeDrain: Bool) async throws {
            let mirror = try makeMirror()
            let window = try windowWithContent()
            // Include a drawn view so `freeze()` queues off-main backing-store prep when `!madeBeforeDrain`.
            let drawn = DrawnView(frame: CGRect(x: 100, y: 10, width: 40, height: 40))
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            await prewarm(mirror, for: window)

            let frame = try #require(mirror.build(window: window, scale: 1))
            if madeBeforeDrain { freezeAndMaterialize(frame) }
            holdEncodeQueue()
            if !madeBeforeDrain { frame.freeze() }
            let readback = await withCheckedContinuation { continuation in
                PostHogReplayIntegration.encodeAndReadBack(frame) { continuation.resume(returning: $0) }
                // As on `didEnterBackground`, with backing-store prep (or only the render) still queued.
                PostHogReplayIntegration.drainGPUEncodes()
            }
            #expect(readback == nil)
            #expect((mirror.copiesMadeForTesting > 0) == madeBeforeDrain)
            frame.release()
            #expect(!mirror.hasAttachedFrameForTesting)
            await drainReplayQueue()
            #expect(mirror.copiesForTesting.isEmpty)
        }

        @Test("A frame released before its layers are made makes none and leaves nothing attached")
        func releaseBeforeMaterializeLeavesNothingAttached() async throws {
            let mirror = try makeMirror()
            let window = try windowWithContent()
            let drawn = DrawnView(frame: CGRect(x: 100, y: 10, width: 40, height: 40))
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            await prewarm(mirror, for: window)

            let frame = try #require(mirror.build(window: window, scale: 1))
            let unblock = blockEncodeQueue()
            frame.freeze()
            frame.release()
            unblock()
            PostHogReplayIntegration.gpuEncodeQueueForTesting.sync {}
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(mirror.copiesMadeForTesting == 0)
            #expect(!frame.encode())
        }

        @Test("Off-main GPU capture stages never increment the live UIWindow CAContext.commitId or leak backing stores or mirror layers")
        func offMainWorkNeverCommitsLiveWindowContext() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            CATransaction.flush()

            let context = try #require(window.layer.value(forKey: "context") as? NSObject)
            let readCommitId: () -> UInt32 = {
                (context.value(forKey: "commitId") as? NSNumber)?.uint32Value ?? 0
            }
            // Positive check that `commitId` tracks live commits on this window.
            let baseline = readCommitId()
            CATransaction.begin()
            window.layer.opacity = 0.99
            CATransaction.commit()
            CATransaction.flush()
            let afterMainCommit = readCommitId()
            #expect(afterMainCommit > baseline)
            CATransaction.begin()
            window.layer.opacity = 1
            CATransaction.commit()
            CATransaction.flush()

            let backingStore = try #require(drawn.layer.contents as AnyObject?)
            try #require(try Self.kind(of: backingStore) == "CABackingStore")

            func runOffMainBlockingMain(on queue: DispatchQueue, _ work: @escaping () -> Void) {
                let done = DispatchSemaphore(value: 0)
                queue.async {
                    precondition(!Thread.isMainThread)
                    work()
                }
                // Separate block so the previous closure's captures release before main checks counts.
                queue.async { done.signal() }
                done.wait()
            }

            // 1. Target Metal/CARenderer creation off-main does not commit the live window context.
            let device = try #require(MTLCreateSystemDefaultDevice())
            let commandQueue = try #require(device.makeCommandQueue())
            let key = PostHogGPUMirrorCapture.TargetKey(size: window.bounds.size, scale: 1)
            let serialUtility = DispatchQueue(label: "test.gpuCapture.offMainUtility", qos: .utility)
            let beforeTargetMake = readCommitId()
            var createdTarget: PostHogGPUMirrorCapture.Target?
            runOffMainBlockingMain(on: serialUtility) {
                createdTarget = PostHogGPUMirrorCapture.Target.make(key, device: device, queue: commandQueue)
            }
            #expect(readCommitId() == beforeTargetMake, "Target.make committed a CATransaction off-main")
            let warmTarget = try #require(createdTarget)

            // 2. Warm-up render off-main (between main-thread attach and detach) does not commit the live window context.
            warmTarget.attachWarmUpTreeOnMain()
            let beforeWarmRender = readCommitId()
            runOffMainBlockingMain(on: PostHogGPUMirrorCapture.encodeQueue) {
                warmTarget.renderWarmUpAndWait()
            }
            #expect(readCommitId() == beforeWarmRender, "renderWarmUpAndWait committed a CATransaction off-main")
            warmTarget.detachWarmUpTreeOnMain()

            // 3. Full prewarm + build + off-main backing-store prep + materialize + off-main encode + off-main readback.
            await prewarm(mirror, for: window)
            CATransaction.flush()

            let backingStoreRetainBefore = CFGetRetainCount(backingStore)
            let frame = try autoreleasepool {
                try #require(mirror.build(window: window, scale: 1))
            }
            // Freeze queues `prepareBackingStores` onto `encodeQueue`; block main while it completes so any
            // `commitId` bump can only come from off-main.
            let beforePrepare = readCommitId()
            frame.freeze()
            runOffMainBlockingMain(on: PostHogGPUMirrorCapture.encodeQueue) {}
            #expect(readCommitId() == beforePrepare, "off-main backing-store copy committed a CATransaction")
            #expect(CFGetRetainCount(backingStore) == backingStoreRetainBefore, "scratch layer retained backingStore")

            try #require(frame.materializeIfNeeded() == .ready)
            CATransaction.flush()

            let beforeEncode = readCommitId()
            var encoded = false
            runOffMainBlockingMain(on: PostHogGPUMirrorCapture.encodeQueue) {
                encoded = frame.encode()
            }
            #expect(encoded)
            #expect(readCommitId() == beforeEncode, "frame.encode() committed a CATransaction off-main")

            let beforeReadback = readCommitId()
            var readbackImage: CGImage?
            let readbackDone = DispatchSemaphore(value: 0)
            frame.readbackResult(on: DispatchQueue.global(qos: .userInitiated)) { result in
                precondition(!Thread.isMainThread)
                readbackImage = result.image
                readbackDone.signal()
            }
            readbackDone.wait()
            #expect(readCommitId() == beforeReadback, "readback committed a CATransaction off-main")
            let image = try #require(readbackImage)
            #expect(try Pixels(image)[40, 40] == .red)

            frame.release()
            CATransaction.flush()
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(mirror.copiesMadeForTesting > 0)
            await drainMain()
            #expect(mirror.copiesForTesting.isEmpty)
        }

        @Test("Exiting pthreads never commit the live UIWindow CAContext.commitId or leak backing stores during GPU capture")
        func exitingPthreadNeverCommitsLiveWindowContext() async throws {
            final class PthreadBox {
                let work: () -> Void
                init(_ work: @escaping () -> Void) {
                    self.work = work
                }
            }

            func runOnExitingPthread(_ work: @escaping () -> Void) throws {
                let context = Unmanaged.passRetained(PthreadBox(work)).toOpaque()
                var thread: pthread_t?
                let created = pthread_create(&thread, nil, { rawPointer in
                    let box = Unmanaged<PthreadBox>.fromOpaque(rawPointer).takeRetainedValue()
                    autoreleasepool {
                        precondition(!Thread.isMainThread)
                        box.work()
                    }
                    return nil
                }, context)
                guard created == 0, let thread else {
                    Unmanaged<PthreadBox>.fromOpaque(context).release()
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(created))
                }
                let joined = pthread_join(thread, nil)
                try #require(joined == 0, "pthread_join failed with \(joined)")
            }

            let mirror = try makeMirror()
            let window = makeWindow()
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            let label = UILabel(frame: CGRect(x: 80, y: 20, width: 80, height: 30))
            label.text = "Hello"
            label.textColor = .black
            label.backgroundColor = .white
            window.addSubview(drawn)
            window.addSubview(label)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            label.layer.displayIfNeeded()
            CATransaction.flush()

            let context = try #require(window.layer.value(forKey: "context") as? NSObject)
            let readCommitId: () -> UInt32 = {
                (context.value(forKey: "commitId") as? NSNumber)?.uint32Value ?? 0
            }
            // Positive check that `commitId` tracks live commits on this window.
            let baseline = readCommitId()
            CATransaction.begin()
            window.layer.opacity = 0.99
            CATransaction.commit()
            CATransaction.flush()
            #expect(readCommitId() > baseline)
            CATransaction.begin()
            window.layer.opacity = 1
            CATransaction.commit()
            CATransaction.flush()

            // Confirm the live window view has a real `CABackingStore` so step 4 exercises `prepareBackingStores`.
            try autoreleasepool {
                let liveDrawnContents = try #require(drawn.layer.contents as AnyObject?)
                try #require(try Self.kind(of: liveDrawnContents) == "CABackingStore")
            }

            // 1. Target Metal/CARenderer creation on an exiting pthread.
            let device = try #require(MTLCreateSystemDefaultDevice())
            let commandQueue = try #require(device.makeCommandQueue())
            let key = PostHogGPUMirrorCapture.TargetKey(size: window.bounds.size, scale: 1)
            let beforeTargetMake = readCommitId()
            var createdTarget: PostHogGPUMirrorCapture.Target?
            try runOnExitingPthread {
                createdTarget = PostHogGPUMirrorCapture.Target.make(key, device: device, queue: commandQueue)
            }
            #expect(readCommitId() == beforeTargetMake, "Target.make on exiting pthread committed a CATransaction")
            let warmTarget = try #require(createdTarget)

            // 2. Warm-up render on an exiting pthread (between main-thread attach and detach).
            warmTarget.attachWarmUpTreeOnMain()
            let beforeWarmRender = readCommitId()
            try runOnExitingPthread {
                warmTarget.renderWarmUpAndWait()
            }
            #expect(readCommitId() == beforeWarmRender, "renderWarmUpAndWait on exiting pthread committed a CATransaction")
            warmTarget.detachWarmUpTreeOnMain()

            // 3. Direct backing-store copy via the dedicated non-exiting worker pthread, invoked from an exiting pthread.
            final class BackingStoreDeallocProbe {
                let onDeinit: () -> Void
                init(_ onDeinit: @escaping () -> Void) {
                    self.onDeinit = onDeinit
                }

                deinit {
                    onDeinit()
                }
            }
            var probeKey: UInt8 = 0
            var drawnDeallocated = false
            var labelDeallocated = false
            var labelHadBackingStore = false
            var scratchClearedAfterDrawn = false
            var scratchClearedAfterLabel = true
            var workerRan = false
            let beforeDirectCopy = readCommitId()

            try autoreleasepool {
                let drawnBackingStore: AnyObject = try autoreleasepool {
                    let view = DrawnView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
                    view.layer.setNeedsDisplay()
                    view.layer.displayIfNeeded()
                    let store = try #require(view.layer.contents as AnyObject?)
                    view.layer.contents = nil
                    return store
                }
                try #require(try Self.kind(of: drawnBackingStore) == "CABackingStore")
                objc_setAssociatedObject(
                    drawnBackingStore,
                    &probeKey,
                    BackingStoreDeallocProbe { drawnDeallocated = true },
                    .OBJC_ASSOCIATION_RETAIN_NONATOMIC
                )

                let labelBackingStore: AnyObject? = autoreleasepool {
                    let view = UILabel(frame: CGRect(x: 0, y: 0, width: 80, height: 30))
                    view.text = "Hello"
                    view.textColor = .black
                    view.backgroundColor = .white
                    view.layer.setNeedsDisplay()
                    view.layer.displayIfNeeded()
                    guard let store = view.layer.contents as AnyObject?,
                          (try? Self.kind(of: store)) == "CABackingStore"
                    else { return nil }
                    view.layer.contents = nil
                    return store
                }
                if let labelBackingStore {
                    labelHadBackingStore = true
                    objc_setAssociatedObject(
                        labelBackingStore,
                        &probeKey,
                        BackingStoreDeallocProbe { labelDeallocated = true },
                        .OBJC_ASSOCIATION_RETAIN_NONATOMIC
                    )
                }

                let drawnNode = MirrorNode(kind: .plain)
                drawnNode.bounds = drawn.layer.bounds
                drawnNode.contentsScale = drawn.layer.contentsScale
                drawnNode.contentsGravity = drawn.layer.contentsGravity
                drawnNode.setBackingStoreContents(drawnBackingStore)

                var labelNode: MirrorNode?
                if let labelBackingStore {
                    let node = MirrorNode(kind: .plain)
                    node.bounds = label.layer.bounds
                    node.contentsScale = label.layer.contentsScale
                    node.contentsGravity = label.layer.contentsGravity
                    node.setBackingStoreContents(labelBackingStore)
                    labelNode = node
                }

                try runOnExitingPthread {
                    workerRan = MirrorNode.withBackingStoreCopyScratch { scratch in
                        drawnNode.prepareBackingStore(captureScale: 1, scratch: scratch)
                        scratchClearedAfterDrawn = scratch.contents == nil
                        if let labelNode {
                            labelNode.prepareBackingStore(captureScale: 1, scratch: scratch)
                            scratchClearedAfterLabel = scratch.contents == nil
                        }
                    }
                }
                #expect(!drawnNode.hasLiveBackingStore)
                let drawnCopied = try #require(drawnNode.contents as AnyObject?)
                #expect(CFGetTypeID(drawnCopied) == CGImage.typeID)
                if let labelNode {
                    #expect(!labelNode.hasLiveBackingStore)
                    let labelCopied = try #require(labelNode.contents as AnyObject?)
                    #expect(CFGetTypeID(labelCopied) == CGImage.typeID)
                }
                // Positive control: the associated probes stay alive while the backing stores are still in scope.
                #expect(!drawnDeallocated, "dealloc probe fired while DrawnView CABackingStore was still alive")
                if labelHadBackingStore {
                    #expect(!labelDeallocated, "dealloc probe fired while UILabel CABackingStore was still alive")
                }
            }
            #expect(workerRan)
            #expect(readCommitId() == beforeDirectCopy, "backing-store copy from exiting pthread committed a CATransaction")
            #expect(scratchClearedAfterDrawn, "copyBackingStore left DrawnView CABackingStore on scratch layer")
            #expect(scratchClearedAfterLabel, "copyBackingStore left UILabel CABackingStore on scratch layer")
            #expect(drawnDeallocated, "DrawnView CABackingStore leaked after backing-store copy")
            if labelHadBackingStore {
                #expect(labelDeallocated, "UILabel CABackingStore leaked after backing-store copy")
            }

            // 4. Full prewarm + build + off-main prepareBackingStores + materialize + exiting-pthread encode/readback.
            await prewarm(mirror, for: window)
            CATransaction.flush()

            let frame = try autoreleasepool {
                try #require(mirror.build(window: window, scale: 1))
            }
            let beforePrepare = readCommitId()
            frame.freeze()
            PostHogGPUMirrorCapture.encodeQueue.sync {}
            #expect(readCommitId() == beforePrepare, "prepareBackingStores committed a CATransaction")
            var scratchClearedAfterPrepare = false
            #expect(MirrorNode.withBackingStoreCopyScratch { scratch in
                scratchClearedAfterPrepare = scratch.contents == nil
            })
            #expect(scratchClearedAfterPrepare, "prepareBackingStores left CABackingStore on scratch layer")

            try #require(frame.materializeIfNeeded() == .ready)
            CATransaction.flush()

            let beforeEncode = readCommitId()
            var encoded = false
            try runOnExitingPthread {
                encoded = frame.encode()
            }
            #expect(encoded)
            #expect(readCommitId() == beforeEncode, "frame.encode() on exiting pthread committed a CATransaction")

            let beforeReadback = readCommitId()
            var readbackImage: CGImage?
            let readbackDone = DispatchSemaphore(value: 0)
            try runOnExitingPthread {
                frame.readbackResult(on: DispatchQueue.global(qos: .userInitiated)) { result in
                    precondition(!Thread.isMainThread)
                    readbackImage = result.image
                    readbackDone.signal()
                }
            }
            readbackDone.wait()
            #expect(readCommitId() == beforeReadback, "readbackResult from exiting pthread committed a CATransaction")
            let image = try #require(readbackImage)
            #expect(try Pixels(image)[40, 40] == .red)

            frame.release()
            CATransaction.flush()
            #expect(!mirror.hasAttachedFrameForTesting)
            #expect(mirror.copiesMadeForTesting > 0)
            await drainMain()
            #expect(mirror.copiesForTesting.isEmpty)
        }

        @Test("Backing-store copy worker serializes concurrent callers on one named pthread, clears scratch contents, and honors drain cancellation")
        func backingStoreCopyWorkerConcurrencyAndDrainCancellation() async throws {
            let group = DispatchGroup()
            let lock = NSLock()
            var threadNames: [String] = []
            var threadIDs: [UInt] = []
            var sawNonNilScratchContents = false

            for _ in 0 ..< 8 {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let ran = MirrorNode.withBackingStoreCopyScratch { scratch in
                        var nameBuffer = [CChar](repeating: 0, count: 64)
                        pthread_getname_np(pthread_self(), &nameBuffer, nameBuffer.count)
                        let name = String(cString: nameBuffer)
                        let threadID = UInt(bitPattern: pthread_self())
                        let hadContents = scratch.contents != nil
                        // Intentionally leave contents set to verify the worker clears it before the next caller.
                        scratch.contents = UIColor.red.cgColor
                        lock.withLock {
                            threadNames.append(name)
                            threadIDs.append(threadID)
                            if hadContents { sawNonNilScratchContents = true }
                        }
                    }
                    #expect(ran)
                    group.leave()
                }
            }
            group.wait()
            #expect(threadNames.count == 8)
            #expect(Set(threadNames) == ["com.posthog.replay.backingStoreCopy"])
            #expect(Set(threadIDs).count == 1)
            #expect(!sawNonNilScratchContents)

            // Verify the worker releases `work` and its captures before signaling completion.
            weak var weakToken: NSObject?
            do {
                let token = NSObject()
                weakToken = token
                let ran = MirrorNode.withBackingStoreCopyScratch { _ in
                    withExtendedLifetime(token) {}
                }
                #expect(ran)
            }
            #expect(weakToken == nil, "worker retained closure capture after signaling completion")

            // Hold the worker busy while `freeze()` queues `prepareBackingStores`, then trigger a drain before release.
            let mirror = try makeMirror()
            let window = makeWindow()
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            await prewarm(mirror, for: window)

            let frame = try #require(mirror.build(window: window, scale: 1))
            var liveNodes: [MirrorNode] = []
            func collectLiveNodes(_ node: MirrorNode) {
                if node.hasLiveBackingStore { liveNodes.append(node) }
                node.sublayers?.forEach(collectLiveNodes)
                if let mask = node.mask { collectLiveNodes(mask) }
            }
            if let rootCopy = frame.rootCopy { collectLiveNodes(rootCopy) }
            try #require(!liveNodes.isEmpty)

            let workerEntered = DispatchSemaphore(value: 0)
            let releaseWorker = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                _ = MirrorNode.withBackingStoreCopyScratch { _ in
                    workerEntered.signal()
                    releaseWorker.wait()
                }
            }
            workerEntered.wait()

            let generationBeforeDrain = PostHogGPUMirrorCapture.encodeGeneration
            frame.freeze()
            let waitingDeadline = Date().addingTimeInterval(5)
            while MirrorNode.backingStoreCopyWaitingCallersForTesting == 0, Date() < waitingDeadline {
                sched_yield()
            }
            #expect(MirrorNode.backingStoreCopyWaitingCallersForTesting > 0, "prepareBackingStores never waited on the busy worker")

            let drainDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                PostHogGPUMirrorCapture.drainEncodeQueue()
                drainDone.signal()
            }
            let deadline = Date().addingTimeInterval(5)
            while PostHogGPUMirrorCapture.encodeGeneration == generationBeforeDrain, Date() < deadline {
                sched_yield()
            }
            #expect(PostHogGPUMirrorCapture.encodeGeneration > generationBeforeDrain)
            #expect(drainDone.wait(timeout: .now() + 0.2) == .timedOut, "drainEncodeQueue returned while a copy was still in flight")
            releaseWorker.signal()
            drainDone.wait()

            let allStillLive = liveNodes.allSatisfy(\.hasLiveBackingStore)
            #expect(allStillLive, "nodes were copied after drain bumped encodeGeneration")
            #expect(frame.materializeIfNeeded() == .drained)
            frame.release()
            #expect(!mirror.hasAttachedFrameForTesting)
            await drainMain()
            #expect(mirror.copiesForTesting.isEmpty)

            // Verify `clearLiveBackingStore()` clears and releases `.liveBackingStore` nodes while preserving `.value` nodes.
            let sentinel = NSObject()
            let sentinelRetainBefore = CFGetRetainCount(sentinel)
            let liveNode = MirrorNode(kind: .plain)
            liveNode.setBackingStoreContents(sentinel)
            liveNode.clearLiveBackingStore()
            #expect(!liveNode.hasLiveBackingStore)
            #expect(liveNode.contents == nil)
            #expect(CFGetRetainCount(sentinel) == sentinelRetainBefore)

            let value = NSObject()
            let valueNode = MirrorNode(kind: .plain)
            valueNode.contents = value
            valueNode.clearLiveBackingStore()
            #expect(!valueNode.hasLiveBackingStore)
            #expect((valueNode.contents as AnyObject?) === value)
        }

        @Test("Releasing a frame while its render is in flight defers detachment back to main and frees every mirror layer")
        func releaseDuringInFlightRenderDefersDetachToMain() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .blue)
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            await prewarm(mirror, for: window)

            for _ in 0 ..< 5 {
                let frame = try #require(mirror.build(window: window, scale: 1))
                freezeAndMaterialize(frame)
                let started = DispatchSemaphore(value: 0)
                let finished = DispatchSemaphore(value: 0)
                PostHogGPUMirrorCapture.encodeQueue.async {
                    started.signal()
                    _ = frame.encode()
                    finished.signal()
                }
                started.wait()
                frame.release()
                finished.wait()
                await drainMain()
                CATransaction.flush()
                #expect(!mirror.hasAttachedFrameForTesting)
                #expect(mirror.copiesForTesting.isEmpty)
            }
        }

        @Test("A frame released after a later frame at its size made its layers leaves the later frame's layers to render")
        func releaseAfterLaterFrameKeepsItsLayers() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            await prewarm(mirror, for: window)

            let first = try #require(mirror.build(window: window, scale: 1))
            freezeAndMaterialize(first)
            window.backgroundColor = .blue
            let second = try #require(mirror.build(window: window, scale: 1))
            freezeAndMaterialize(second)
            first.release()
            PostHogReplayIntegration.gpuEncodeQueueForTesting.sync {}
            #expect(second.encode())
            let image = await readback(second)
            second.release()
            #expect(try Pixels(#require(image))[100, 150] == .blue)
            #expect(!mirror.hasAttachedFrameForTesting)
        }

        @Test("A frame whose layers a later frame replaced fails to encode instead of drawing the later frame's pixels")
        func encodeAfterLaterFrameReplacedLayersFails() async throws {
            let mirror = try makeMirror()
            let window = makeWindow(background: .red)
            await prewarm(mirror, for: window)

            let first = try #require(mirror.build(window: window, scale: 1))
            freezeAndMaterialize(first)
            window.backgroundColor = .blue
            let second = try #require(mirror.build(window: window, scale: 1))
            freezeAndMaterialize(second)
            #expect(!first.encode())
            first.release()
            second.release()
        }

        @Test("Stale frame never renders or detaches a newer frame that reuses the same root layer")
        func staleFrameNeverMatchesReusedRootAddress() async throws {
            let device = try #require(MTLCreateSystemDefaultDevice())
            let commandQueue = try #require(device.makeCommandQueue())
            let size = CGSize(width: 40, height: 40)
            let key = PostHogGPUMirrorCapture.TargetKey(size: size, scale: 1)
            let target = try #require(PostHogGPUMirrorCapture.Target.make(key, device: device, queue: commandQueue))

            let reusedRoot = CALayer()
            reusedRoot.frame = CGRect(origin: .zero, size: size)
            reusedRoot.backgroundColor = UIColor.red.cgColor
            let middleRoot = CALayer()
            middleRoot.frame = CGRect(origin: .zero, size: size)
            middleRoot.backgroundColor = UIColor.blue.cgColor

            func makeFrame(_ root: CALayer) -> PostHogGPUMirrorCapture.Frame {
                let node = MirrorNode(prebuilt: root, kind: .plain, isBackdrop: false)
                let walk = PostHogGPUMirrorCapture.Walk(scale: 1, root: root, maskableLayerClass: nil)
                return PostHogGPUMirrorCapture.Frame(target: target, root: node, walk: walk, madeForTesting: { _ in })
            }

            let first = makeFrame(reusedRoot)
            let second = makeFrame(middleRoot)
            let third = makeFrame(reusedRoot)
            defer {
                first.release()
                second.release()
                third.release()
            }

            // A -> B -> A: `third` attaches the exact same `ObjectIdentifier` as `first`.
            freezeAndMaterialize(first)
            freezeAndMaterialize(second)
            second.release()
            freezeAndMaterialize(third)

            let firstEncoded = await withCheckedContinuation { cont in
                PostHogGPUMirrorCapture.encodeQueue.async {
                    cont.resume(returning: first.encode())
                }
            }
            #expect(!firstEncoded)

            first.release()
            #expect(target.hasAttachedFrameForTesting)

            let thirdEncoded = await withCheckedContinuation { cont in
                PostHogGPUMirrorCapture.encodeQueue.async {
                    cont.resume(returning: third.encode())
                }
            }
            #expect(thirdEncoded)

            third.release()
            #expect(!target.hasAttachedFrameForTesting)
        }

        @Test("A shape layer's dash phase and miter limit are mirrored")
        func shapeDashPhaseAndMiterLimitAreMirrored() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let shape = CAShapeLayer()
            shape.frame = CGRect(x: 20, y: 20, width: 100, height: 100)
            shape.path = CGPath(rect: CGRect(x: 0, y: 0, width: 100, height: 100), transform: nil)
            shape.strokeColor = UIColor.black.cgColor
            shape.lineDashPattern = [6, 4]
            shape.lineDashPhase = 3
            shape.miterLimit = 2
            window.layer.addSublayer(shape)
            CATransaction.flush()

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            freezeAndMaterialize(frame)
            let copy = try #require(mirror.copiesForTesting.compactMap { $0 as? CAShapeLayer }.first { $0.lineDashPattern == [6, 4] })
            #expect(copy.lineDashPhase == 3)
            #expect(copy.miterLimit == 2)
        }

        /// A shape layer whose getter hands out the app's own path, which the host can still change.
        private final class HostPathShapeLayer: CAShapeLayer {
            nonisolated(unsafe) static var hostPath: CGPath?
            override var path: CGPath? {
                get { Self.hostPath }
                set {}
            }
        }

        @Test("A shape layer subclass's path can't be changed by the host after the frame is built")
        func subclassShapePathIsDetached() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let original = CGRect(x: 0, y: 0, width: 10, height: 10)
            let hostPath = CGMutablePath()
            hostPath.addRect(original)
            HostPathShapeLayer.hostPath = hostPath
            defer { HostPathShapeLayer.hostPath = nil }
            let shape = HostPathShapeLayer()
            shape.frame = CGRect(x: 20, y: 20, width: 100, height: 100)
            shape.strokeColor = UIColor.black.cgColor
            shape.lineDashPattern = [7, 3]
            window.layer.addSublayer(shape)
            CATransaction.flush()

            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            hostPath.addRect(CGRect(x: 0, y: 0, width: 90, height: 90))
            freezeAndMaterialize(frame)
            let copy = try #require(mirror.copiesForTesting.compactMap { $0 as? CAShapeLayer }.first { $0.lineDashPattern == [7, 3] })
            #expect(try #require(copy.path).boundingBox == original)
        }

        @Test("No GPU warm-up runs while the app is in the background, and one runs once it becomes active")
        func noWarmUpInBackground() async throws {
            let mirror = try makeMirror()
            let mockLifecycle = MockApplicationLifecyclePublisher()
            mockLifecycle.isInBackground = true
            DI.main.appLifecyclePublisher = mockLifecycle
            defer { DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared }
            let window = makeWindow()
            PostHogReplayIntegration.prewarmWindowForTesting = window
            defer { PostHogReplayIntegration.prewarmWindowForTesting = nil }
            let (sut, integration, _) = try makeSut()
            integration.gpuMirror = mirror
            defer { sut.close() }
            let scale = integration.gpuPixelScale(window)

            integration.prewarmGPUCapture(sut)
            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            await waitForCaptureToFinish(integration)
            // Long enough for any warm-up started above to finish.
            try await Task.sleep(nanoseconds: 1_000_000_000)
            #expect(mirror.needsPrewarm(for: window.bounds.size, scale: scale))

            mockLifecycle.isInBackground = false
            mockLifecycle.simulateAppDidBecomeActive()
            await waitUntil { !mirror.needsPrewarm(for: window.bounds.size, scale: scale) }
            #expect(!mirror.needsPrewarm(for: window.bounds.size, scale: scale))
        }

        // MARK: - Routing

        @Test("captures with the standard method by default")
        func defaultCaptureMethod() {
            #expect(PostHogSessionReplayConfig().captureMethod == .standard)
        }

        // MARK: - Shared contents

        private func copiedContents(_ contents: AnyObject, in mirror: PostHogGPUMirrorCapture, window: UIWindow) throws -> [AnyObject?] {
            let layer = CALayer()
            layer.frame = CGRect(x: 20, y: 20, width: 40, height: 40)
            layer.contents = contents
            window.layer.addSublayer(layer)
            defer { layer.removeFromSuperlayer() }
            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            freezeAndMaterialize(frame)
            return mirror.copiesForTesting.filter { $0.frame == layer.frame }.map { $0.contents as AnyObject? }
        }

        private func copyShares(_ contents: AnyObject, in mirror: PostHogGPUMirrorCapture, window: UIWindow) throws -> Bool {
            try copiedContents(contents, in: mirror, window: window).contains { $0 === contents }
        }

        private func copyHoldsImage(of contents: AnyObject, in mirror: PostHogGPUMirrorCapture, window: UIWindow) throws -> Bool {
            let copied = try copiedContents(contents, in: mirror, window: window)
            return !copied.contains { $0 === contents } && copied.contains { $0.map { CFGetTypeID($0) == CGImage.typeID } ?? false }
        }

        /// The contents Core Animation keeps for a view or a layer that draws itself.
        private func drawnContents(_ drawn: CALayer, in window: UIWindow) throws -> AnyObject {
            drawn.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
            window.layer.addSublayer(drawn)
            defer { drawn.removeFromSuperlayer() }
            drawn.setNeedsDisplay()
            drawn.displayIfNeeded()
            return try #require(drawn.contents as AnyObject?)
        }

        /// What `contents` is: its CF type for a Core Foundation object, otherwise its class.
        private static func kind(of contents: AnyObject) throws -> String {
            guard NSStringFromClass(try #require(object_getClass(contents))) == "__NSCFType" else {
                return NSStringFromClass(try #require(object_getClass(contents)))
            }
            return try #require(CFCopyTypeIDDescription(CFGetTypeID(contents)) as String?)
        }

        private func fillSurface(_ surface: IOSurface, background: UIColor, secretX: Int) {
            surface.lock(options: [], seed: nil)
            defer { surface.unlock(options: [], seed: nil) }
            let context = CGContext(data: surface.baseAddress, width: surface.width, height: surface.height, bitsPerComponent: 8,
                                    bytesPerRow: surface.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.setFillColor(background.cgColor)
            context?.fill(CGRect(x: 0, y: 0, width: surface.width, height: surface.height))
            context?.setFillColor(UIColor.magenta.cgColor)
            context?.fill(CGRect(x: secretX, y: 10, width: 60, height: 80))
        }

        /// A layer at (20, 40) showing a 160x100 IOSurface, white with a magenta block at x 10.
        private func surfaceLayer(in fixture: GPUCaptureFixture) throws -> (CALayer, IOSurface) {
            let surface = try #require(IOSurface(properties: [.width: 160, .height: 100, .bytesPerElement: 4, .pixelFormat: 0x4247_5241]))
            fillSurface(surface, background: .white, secretX: 10)
            let layer = CALayer()
            layer.frame = CGRect(x: 20, y: 40, width: 160, height: 100)
            layer.contents = surface
            fixture.window.layer.addSublayer(layer)
            return (layer, surface)
        }

        /// Writes the surface in place, as a camera preview or a custom renderer would, and tells the layer.
        private func write(_ surface: IOSurface, of layer: CALayer, background: UIColor, secretX: Int) {
            fillSurface(surface, background: background, secretX: secretX)
            let contentsChanged = NSSelectorFromString("setContentsChanged")
            if layer.responds(to: contentsChanged) { layer.perform(contentsChanged) }
        }

        private func expectNoMagenta(_ pixels: Pixels, sourceLocation: SourceLocation = #_sourceLocation) {
            let leaked = pixels.points(where: Self.isMagenta)
            let box = leaked.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: CGSize(width: 1, height: 1))) }
            #expect(leaked.isEmpty, "\(leaked.count) magenta pixels unmasked in \(box)", sourceLocation: sourceLocation)
        }

        @Test("A layer showing an IOSurface, partly under a postHogMask extent and written in place before the encode, uploads no sensitive pixels")
        func partlyCoveredSurfaceWrittenBeforeEncodeLeaksNothing() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let (layer, surface) = try surfaceLayer(in: fixture)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let before = try await Pixels(capture(fixture).image)
            #expect(before.count(where: Self.isMagenta) == 0)
            #expect(before.count(in: reporter.frame, where: Self.isBlack) == 80 * 100)

            // The secret moves right in place, its reporter with it, after turn 1 froze the mirror and before the next
            // turn encodes it.
            async let result = capture(fixture)
            await Task.yield()
            write(surface, of: layer, background: .yellow, secretX: 90)
            reporter.frame.origin.x = 100
            CATransaction.flush()
            expectNoMagenta(try await Pixels(result.image))
            #expect(fixture.mask.extentStatsForTesting.replaced == 1, "replaced whole, not covered")
        }

        @Test("A layer fully under a postHogMask extent showing an IOSurface written in place is black, before and after the write")
        func fullyMaskedSurfaceStaysBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let (layer, surface) = try surfaceLayer(in: fixture)
            let reporter = PostHogMaskReporterUIView(frame: layer.frame)
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            for secretX in [10, 90] {
                write(surface, of: layer, background: .white, secretX: secretX)
                let result = try await capture(fixture)
                let pixels = try expectFullyMasked(result)
                #expect(pixels.count(in: layer.frame, where: Self.isBlack) == 160 * 100)
                #expect(fixture.mask.extentStatsForTesting.replaced == 0)
            }
        }

        @Test("A layer with image or drawn contents partly under a postHogMask extent is covered there and keeps its pixels elsewhere",
              arguments: [false, true])
        func partlyCoveredImageOrDrawnLayerIsCovered(drawn: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let frame = CGRect(x: 20, y: 40, width: 160, height: 100)
            if drawn {
                fixture.window.addSubview(LeftSecretView(frame: frame))
            } else {
                let layer = CALayer()
                layer.frame = frame
                layer.contents = try #require(PostHogGraphicsImageRenderer(size: frame.size, scale: 1).image { context in
                    context.setFillColor(UIColor.white.cgColor)
                    context.fill(CGRect(origin: .zero, size: frame.size))
                    context.setFillColor(UIColor.magenta.cgColor)
                    context.fill(CGRect(x: 0, y: 0, width: 80, height: 100))
                }?.cgImage)
                fixture.window.layer.addSublayer(layer)
            }
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            expectNoMagenta(pixels)
            #expect(pixels.count(in: CGRect(x: 102, y: 42, width: 76, height: 96)) { $0.red > 240 && $0.green > 240 && $0.blue > 240 } == 76 * 96,
                    "the right half kept, so the layer was covered, not replaced")
            #expect(fixture.mask.extentStatsForTesting.replaced == 0)
        }

        @Test("Copies share image, surface and tinted-image contents, hold an image of backing-store contents, and drop any other kind")
        func sharedContentsKinds() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let view = DrawnView()
            let viewDrawn = try drawnContents(view.layer, in: window)
            try #require(try Self.kind(of: viewDrawn) == "CABackingStore")
            #expect(try copyHoldsImage(of: viewDrawn, in: mirror, window: window))
            // iOS 26 keeps a layer's own drawing as a tinted image; earlier versions as a backing store.
            let layerDrawn = try drawnContents(DrawnLayer(), in: window)
            if try Self.kind(of: layerDrawn) == "CABackingStore" {
                #expect(try copyHoldsImage(of: layerDrawn, in: mirror, window: window))
            } else {
                try #require(try Self.kind(of: layerDrawn) == "CATintedImage")
                #expect(try copyShares(layerDrawn, in: mirror, window: window))
            }

            let image = try #require(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }.cgImage)
            #expect(try copyShares(image, in: mirror, window: window))
            let surface = try #require(IOSurface(properties: [.width: 4, .height: 4, .bytesPerElement: 4, .pixelFormat: 0x4247_5241]))
            #expect(try copyShares(surface, in: mirror, window: window))

            #expect(try !copyShares(NSObject(), in: mirror, window: window))
        }

        private func renderCopy(of layer: CALayer, in window: UIWindow, with mirror: PostHogGPUMirrorCapture,
                                inspect: (CALayer) throws -> Void) async throws -> Pixels
        {
            window.layoutIfNeeded()
            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            freezeAndMaterialize(frame)
            try inspect(try #require(mirror.copiesForTesting.first { $0.frame == layer.frame }))
            try #require(frame.encode())
            let image = await withCheckedContinuation { continuation in
                frame.readbackResult(on: .global()) { continuation.resume(returning: $0.image) }
            }
            return try Pixels(#require(image))
        }

        private static func isRed(_ pixel: RGBA) -> Bool {
            pixel.red > 200 && pixel.green < 60 && pixel.blue < 60
        }

        private static func isBlue(_ pixel: RGBA) -> Bool {
            pixel.red < 60 && pixel.green < 60 && pixel.blue > 200
        }

        @Test("A view drawn in draw(_:) renders its pixels through an image copied from its backing store, never the live store")
        func backingStoreRendersFromCopiedImage() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            let backingStore = try #require(drawn.layer.contents as AnyObject?)
            try #require(try Self.kind(of: backingStore) == "CABackingStore")

            let pixels = try await renderCopy(of: drawn.layer, in: window, with: mirror) { copy in
                let copied = try #require(copy.contents as AnyObject?)
                #expect(copied !== backingStore)
                #expect(CFGetTypeID(copied) == CGImage.typeID)
            }
            #expect(pixels.count(in: drawn.frame.insetBy(dx: 1, dy: 1), where: Self.isRed) == 38 * 38)
            #expect(pixels.count(where: Self.isRed) <= 40 * 40)
        }

        @Test("A view showing its backing store at the left of wider bounds keeps its pixels where they are on screen")
        func leftGravityBackingStoreStaysAligned() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let drawn = SplitView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            drawn.contentMode = .left
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            // Wider bounds don't redraw a view that isn't `.redraw`, so its store keeps the old size.
            drawn.frame.size.width = 80
            window.layoutIfNeeded()
            try #require(!drawn.layer.needsDisplay())
            let backingStore = try #require(drawn.layer.contents as AnyObject?)
            try #require(try Self.kind(of: backingStore) == "CABackingStore")
            try #require(drawn.layer.contentsGravity == .left)

            let pixels = try await renderCopy(of: drawn.layer, in: window, with: mirror) { copy in
                #expect((copy.contents as AnyObject?) !== backingStore)
            }
            #expect(pixels.count(in: CGRect(x: 21, y: 21, width: 18, height: 38), where: Self.isRed) == 18 * 38)
            #expect(pixels.count(in: CGRect(x: 41, y: 21, width: 18, height: 38), where: Self.isBlue) == 18 * 38)
            #expect(pixels.count(in: CGRect(x: 61, y: 21, width: 38, height: 38)) { Self.isRed($0) || Self.isBlue($0) } == 0)
        }

        @Test("A backing store is copied at capture scale only with .resize gravity; other gravities keep its own pixel density",
              arguments: [false, true])
        func backingStoreCopyScaleFollowsGravity(stretched: Bool) async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let drawn = DrawnView(frame: CGRect(x: 20, y: 20, width: 40, height: 40))
            drawn.contentMode = stretched ? .scaleToFill : .left
            drawn.contentScaleFactor = 3
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            try #require(try Self.kind(of: #require(drawn.layer.contents as AnyObject?)) == "CABackingStore")

            let expectedScale: CGFloat = stretched ? 1 : 3
            _ = try await renderCopy(of: drawn.layer, in: window, with: mirror) { copy in
                let copied = try #require(copy.contents as AnyObject?)
                try #require(CFGetTypeID(copied) == CGImage.typeID)
                #expect(copy.contentsScale == expectedScale)
                #expect((copied as! CGImage).width == Int(40 * expectedScale))
            }
        }

        @Test("A backing store above the pixel cap is scaled down to fit instead of dropped or handing CARenderer the live store")
        func oversizedBackingStoreIsScaledDown() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)
            let drawn = DrawnView(frame: CGRect(x: 0, y: 0, width: 2100, height: 2100))
            drawn.contentScaleFactor = 1
            window.addSubview(drawn)
            window.layoutIfNeeded()
            drawn.layer.displayIfNeeded()
            let backingStore = try #require(drawn.layer.contents as AnyObject?)
            try #require(try Self.kind(of: backingStore) == "CABackingStore")

            let pixels = try await renderCopy(of: drawn.layer, in: window, with: mirror) { copy in
                let copied = try #require(copy.contents as AnyObject?)
                #expect(copied !== backingStore)
                try #require(CFGetTypeID(copied) == CGImage.typeID)
                let image = copied as! CGImage
                #expect(image.width < 2100)
                #expect(image.height < 2100)
                #expect(image.width * image.height <= 4_194_304)
            }
            #expect(pixels.count(in: window.bounds.insetBy(dx: 1, dy: 1), where: Self.isRed) == 198 * 298)
        }

        /// A SwiftUI `Image(uiImage:)` filling the window, and the layer that shows it.
        private func showSwiftUIImage(_ model: SwiftUIImageModel, in window: UIWindow) async throws -> CALayer {
            window.rootViewController = UIHostingController(rootView: SwiftUIImageView(model: model))
            window.layoutIfNeeded()
            // SwiftUI sets the layer's contents on its next update.
            try await Task.sleep(nanoseconds: 300_000_000)
            return try #require(Self.layers(in: window.layer).first { NSStringFromClass(type(of: $0)).contains("ImageLayer") && $0.contents != nil })
        }

        private static func layers(in root: CALayer) -> [CALayer] {
            [root] + (root.sublayers ?? []).flatMap(layers(in:))
        }

        private static func solidImage(_ color: UIColor) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            }
        }

        @Test("A SwiftUI image renders, and the next capture after it changes shows the new one")
        func swiftUIImagesRender() async throws {
            let mirror = try makeMirror()
            // In an app host SwiftUI only updates a window that has a scene.
            let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first.map(UIWindow.init(windowScene:)) ?? makeWindow()
            window.frame = CGRect(x: 0, y: 0, width: 200, height: 300)
            window.isHidden = false
            defer { window.isHidden = true }
            await prewarm(mirror, for: window)
            let model = SwiftUIImageModel(Self.solidImage(.red))
            let imageLayer = try await showSwiftUIImage(model, in: window)
            let first = try #require(imageLayer.contents as AnyObject?)
            // iOS 26 wraps the bitmap in an Objective-C proxy; earlier versions hand the layer the CGImage itself.
            try #require(["_SwiftUIProxyImage", "CGImage"].contains(try Self.kind(of: first)))

            #expect(try await Pixels(render(window, with: mirror).0)[100, 150] == .red)

            model.image = Self.solidImage(.blue)
            try await Task.sleep(nanoseconds: 300_000_000)
            // The on-screen layer takes the new image after a capture shared the old one.
            #expect(try #require(imageLayer.contents as AnyObject?) !== first)
            #expect(try await Pixels(render(window, with: mirror).0)[100, 150] == .blue)
        }

        @Test("Contents whose CF type ID is an address, like IOSurface's, are dropped instead of described")
        func addressTypedContentsAreDropped() async throws {
            let mirror = try makeMirror()
            let window = makeWindow()
            await prewarm(mirror, for: window)

            let contents = AddressTypedContents()
            try #require(CFGetTypeID(contents) > CFTypeID(UInt32.max))
            #expect(try !copyShares(contents, in: mirror, window: window))
        }
    }

    private extension PostHogReplayIntegration.GPUMaskWalk {
        var rects: [CGRect]? {
            guard case let .rects(rects) = self else { return nil }
            return rects
        }
    }

    private final class SwiftUIImageModel: ObservableObject {
        @Published var image: UIImage

        init(_ image: UIImage) {
            self.image = image
        }
    }

    private struct SwiftUIImageView: View {
        @ObservedObject var model: SwiftUIImageModel

        var body: some View {
            Image(uiImage: model.image).resizable().frame(width: 100, height: 100)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private final class DrawnView: UIView {
        override func draw(_: CGRect) {
            UIColor.red.setFill()
            UIRectFill(bounds)
        }
    }

    private final class SplitView: UIView {
        override func draw(_: CGRect) {
            UIColor.red.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: bounds.width / 2, height: bounds.height))
            UIColor.blue.setFill()
            UIRectFill(CGRect(x: bounds.width / 2, y: 0, width: bounds.width / 2, height: bounds.height))
        }
    }

    private final class DrawnLayer: CALayer {
        override func draw(in ctx: CGContext) {
            ctx.setFillColor(UIColor.red.cgColor)
            ctx.fill(bounds)
        }
    }

    /// An Objective-C object reporting its class pointer as its CF type ID, the way IOSurface does: Core Foundation
    /// asks Objective-C objects for `_cfTypeID`.
    private final class AddressTypedContents: NSObject {
        @objc func _cfTypeID() -> UInt {
            unsafeBitCast(AddressTypedContents.self as AnyClass, to: UInt.self)
        }
    }

    /// The mask walk replays the views the GPU mirror's walk met, and reads a view's subviews only where its child records
    /// aren't exactly them, in order.
    @Suite("Mask walk replay of the GPU mirror's views", .serialized)
    @MainActor
    struct PostHogMaskWalkReplayTest: GPUCaptureTesting {
        private struct Walked {
            let replay: [ObjectIdentifier]
            let live: [ObjectIdentifier]
            let replays: Int
            let guardFallbacks: Int
        }

        private let integration = PostHogReplayIntegration()

        private func makeTree() -> (window: UIWindow, parent: UIView, plain: UIView, first: UIView, second: UIView) {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 300))
            window.backgroundColor = .white
            window.isHidden = false
            let parent = UIView(frame: window.bounds)
            window.addSubview(parent)
            let plain = UIView(frame: CGRect(x: 10, y: 10, width: 100, height: 30))
            let first = Self.noCapture(CGRect(x: 10, y: 60, width: 100, height: 30))
            let second = Self.noCapture(CGRect(x: 10, y: 110, width: 100, height: 30))
            plain.backgroundColor = .red
            for view in [plain, first, second] {
                parent.addSubview(view)
            }
            return (window, parent, plain, first, second)
        }

        private static func noCapture(_ frame: CGRect) -> UIView {
            let view = UIView(frame: frame)
            view.backgroundColor = .blue
            view.accessibilityIdentifier = "ph-no-capture"
            return view
        }

        /// Builds a frame of `window`, runs `afterBuild`, then collects its masks from the frame's records, edited by
        /// `edit`, and live.
        private func walk(_ window: UIWindow, afterBuild: () -> Void = {},
                          editing edit: (inout [PostHogReplayIntegration.ViewRecord]) throws -> Void = { _ in },
                          records otherRecords: [PostHogReplayIntegration.ViewRecord]? = nil) throws -> Walked
        {
            window.layoutIfNeeded()
            CATransaction.flush()
            let mirror = try #require(PostHogGPUMirrorCapture(), "the simulator has no Metal device")
            let frame = try #require(mirror.build(window: window, scale: 1))
            defer { frame.release() }
            afterBuild()
            var records = try otherRecords ?? #require(frame.viewRecords)
            try edit(&records)
            let replays = PostHogReplayIntegration.ViewReplay.replaysForTesting
            let guardFallbacks = PostHogReplayIntegration.ViewReplay.guardFallbacksForTesting
            let replayed = integration.collectMaskedRegions(in: window, culledLayers: frame.culledLayers, portalSources: frame.portalSources,
                                                            containsAppDefinedLayer: frame.containsAppDefinedLayer,
                                                            layerCandidates: frame.layerCandidates, viewRecords: records) ?? []
            let walkedReplays = PostHogReplayIntegration.ViewReplay.replaysForTesting - replays
            let walkedFallbacks = PostHogReplayIntegration.ViewReplay.guardFallbacksForTesting - guardFallbacks
            let live = integration.collectMaskedRegions(in: window, culledLayers: frame.culledLayers, portalSources: frame.portalSources,
                                                        containsAppDefinedLayer: frame.containsAppDefinedLayer,
                                                        layerCandidates: frame.layerCandidates) ?? []
            return Walked(replay: replayed.map(\.owner), live: live.map(\.owner), replays: walkedReplays, guardFallbacks: walkedFallbacks)
        }

        private func index(of view: UIView, in records: [PostHogReplayIntegration.ViewRecord]) throws -> Int {
            try #require(records.firstIndex { $0.view === view })
        }

        @Test("replays the views the mirror met, masking what the live walk masks")
        func replaysTheMirrorsViews() throws {
            let tree = makeTree()
            let walked = try walk(tree.window)
            #expect(walked.replays == 1)
            #expect(walked.guardFallbacks == 0)
            #expect(walked.replay == [ObjectIdentifier(tree.first), ObjectIdentifier(tree.second)])
            #expect(walked.replay == walked.live)
        }

        @Test("collecting twice from one frame's records gives the same masks")
        func repeatedCollectsOnOneFrame() throws {
            let tree = makeTree()
            let mirror = try #require(PostHogGPUMirrorCapture(), "the simulator has no Metal device")
            tree.window.layoutIfNeeded()
            CATransaction.flush()
            let frame = try #require(mirror.build(window: tree.window, scale: 1))
            defer { frame.release() }
            let replays = PostHogReplayIntegration.ViewReplay.replaysForTesting
            let collect = {
                integration.collectMaskedRegions(in: tree.window, culledLayers: frame.culledLayers, portalSources: frame.portalSources,
                                                 containsAppDefinedLayer: frame.containsAppDefinedLayer,
                                                 layerCandidates: frame.layerCandidates, viewRecords: frame.viewRecords)?.map(\.owner) ?? []
            }
            let first = collect()
            let second = collect()
            #expect(PostHogReplayIntegration.ViewReplay.replaysForTesting - replays == 2)
            #expect(first == second)
            #expect(first == [ObjectIdentifier(tree.first), ObjectIdentifier(tree.second)])
        }

        // UIKit derives subviews from sublayers, so this can't leave the records out of order. Pinned here so an OS
        // that stops doing it shows.
        @Test("reordering sublayers reorders the subviews, and the replay follows")
        func reorderedSublayers() throws {
            let tree = makeTree()
            tree.parent.layer.insertSublayer(tree.second.layer, below: tree.first.layer)
            #expect(tree.parent.subviews == [tree.plain, tree.second, tree.first])
            let walked = try walk(tree.window)
            #expect(walked.replays == 1)
            #expect(walked.guardFallbacks == 0)
            #expect(walked.replay == [ObjectIdentifier(tree.second), ObjectIdentifier(tree.first)])
            #expect(walked.replay == walked.live)
        }

        @Test("a view's layer moved under another view's layer makes it that view's subview, and the replay follows")
        func layerMovedUnderAnotherView() throws {
            let tree = makeTree()
            tree.plain.layer.addSublayer(tree.first.layer)
            #expect(tree.first.superview === tree.plain)
            #expect(tree.plain.subviews == [tree.first])
            #expect(tree.parent.subviews == [tree.plain, tree.second])
            let walked = try walk(tree.window)
            #expect(walked.guardFallbacks == 0)
            #expect(Set(walked.replay) == [ObjectIdentifier(tree.first), ObjectIdentifier(tree.second)])
            #expect(walked.replay == walked.live)
        }

        // The walk records the view under the parent's, which the guard rejects. Neither walk reaches the view then, as
        // before the replay.
        @Test("a view's layer moved under a plain layer leaves the view with no superview, and the parent is walked live")
        func layerMovedUnderAPlainLayer() throws {
            let tree = makeTree()
            let foreign = CALayer()
            foreign.frame = tree.parent.bounds
            tree.parent.layer.addSublayer(foreign)
            foreign.addSublayer(tree.first.layer)
            #expect(tree.first.superview == nil)
            #expect(tree.parent.subviews == [tree.plain, tree.second])
            let walked = try walk(tree.window)
            #expect(walked.guardFallbacks == 1)
            #expect(walked.replay == [ObjectIdentifier(tree.second)])
            #expect(walked.replay == walked.live)
        }

        @Test("a zero-size clipping view the mirror can't place is skipped, as the live walk skips it")
        func zeroSizeClippingViewUnderATransform() throws {
            let tree = makeTree()
            tree.parent.layer.sublayerTransform = CATransform3DMakeScale(1, 1, 1.5)
            let clipping = UIView(frame: .zero)
            clipping.clipsToBounds = true
            let hidden = Self.noCapture(CGRect(x: 0, y: 0, width: 50, height: 20))
            clipping.addSubview(hidden)
            tree.parent.addSubview(clipping)
            let walked = try walk(tree.window)
            #expect(walked.replays == 1)
            #expect(walked.guardFallbacks == 0)
            #expect(!walked.replay.contains(ObjectIdentifier(hidden)))
            #expect(walked.replay == walked.live)
        }

        @Test("a zero-size clipping view that stops clipping after the mirror's walk is read again, so its private child is masked")
        func zeroSizeClippingViewStopsClipping() throws {
            let tree = makeTree()
            tree.parent.layer.sublayerTransform = CATransform3DMakeScale(1, 1, 1.5)
            let clipping = UIView(frame: .zero)
            clipping.clipsToBounds = true
            let hidden = Self.noCapture(CGRect(x: 0, y: 0, width: 50, height: 20))
            clipping.addSubview(hidden)
            tree.parent.addSubview(clipping)
            let walked = try walk(tree.window, afterBuild: { clipping.clipsToBounds = false })
            #expect(walked.live.contains(ObjectIdentifier(hidden)))
            #expect(walked.replay.contains(ObjectIdentifier(hidden)))
            #expect(walked.replay == walked.live)
        }

        @Test("a subview added after the mirror's walk is found by the live walk of its superview")
        func subviewAddedAfterTheWalk() throws {
            let tree = makeTree()
            let added = Self.noCapture(CGRect(x: 10, y: 160, width: 100, height: 30))
            let walked = try walk(tree.window, afterBuild: { tree.parent.addSubview(added) })
            #expect(walked.guardFallbacks == 1)
            #expect(walked.replay.contains(ObjectIdentifier(added)))
            #expect(walked.replay == walked.live)
        }

        @Test("a child record dropped from the records falls back to the live walk")
        func droppedChildRecord() throws {
            let tree = makeTree()
            let walked = try walk(tree.window, editing: { records in
                guard let first = try? index(of: tree.first, in: records), let plain = try? index(of: tree.plain, in: records) else { return }
                records[plain].nextSibling = records[first].nextSibling
            })
            #expect(walked.guardFallbacks == 1)
            #expect(walked.replay == [ObjectIdentifier(tree.first), ObjectIdentifier(tree.second)])
            #expect(walked.replay == walked.live)
        }

        @Test("child records out of order fall back to the live walk")
        func reorderedChildRecords() throws {
            let tree = makeTree()
            let walked = try walk(tree.window, editing: { records in
                guard let parent = try? index(of: tree.parent, in: records), let plain = try? index(of: tree.plain, in: records),
                      let first = try? index(of: tree.first, in: records) else { return }
                // plain, first, second becomes first, plain, second.
                records[parent].firstChild = Int32(first)
                records[plain].nextSibling = records[first].nextSibling
                records[first].nextSibling = Int32(plain)
            })
            #expect(walked.guardFallbacks == 1)
            #expect(walked.replay == [ObjectIdentifier(tree.first), ObjectIdentifier(tree.second)])
            #expect(walked.replay == walked.live)
        }

        @Test("a visible view whose record says skipped is walked live, so its mask is still collected")
        func skippedRecordOfAVisibleView() throws {
            let tree = makeTree()
            let walked = try walk(tree.window, editing: { records in
                records[try index(of: tree.first, in: records)].walk = .skipped
            })
            #expect(walked.guardFallbacks == 0)
            #expect(walked.replay == [ObjectIdentifier(tree.first), ObjectIdentifier(tree.second)])
            #expect(walked.replay == walked.live)
        }

        @Test("a skipped record whose view is hidden in this capture stays out of the masks")
        func skippedRecordOfAHiddenView() throws {
            let tree = makeTree()
            let walked = try walk(tree.window, afterBuild: { tree.first.isHidden = true }, editing: { records in
                records[try index(of: tree.first, in: records)].walk = .skipped
            })
            #expect(walked.guardFallbacks == 0)
            #expect(walked.replay == [ObjectIdentifier(tree.second)])
            #expect(walked.replay == walked.live)
        }

        @Test("each window replays its own records, and another window's records are walked live")
        func multipleWindows() throws {
            let one = makeTree()
            let other = makeTree()
            let own = try walk(other.window)
            #expect(own.replays == 1)
            #expect(own.replay == own.live)

            let mirror = try #require(PostHogGPUMirrorCapture(), "the simulator has no Metal device")
            let frame = try #require(mirror.build(window: one.window, scale: 1))
            defer { frame.release() }
            let foreign = try walk(other.window, records: frame.viewRecords)
            #expect(foreign.replays == 0)
            #expect(foreign.replay == [ObjectIdentifier(other.first), ObjectIdentifier(other.second)])
            #expect(foreign.replay == foreign.live)
        }
    }
#endif
