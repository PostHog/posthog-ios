#if os(iOS) && TEST_PRESENTATION_MASKS
    @testable import PostHog
    import Testing
    import UIKit

    /// The settled path as a hosted app runs it: a window in a scene, rendered with `drawHierarchy`, which only draws what
    /// the render server last showed, and animations the render server starts.
    @Suite("Replay mask occlusion in a hosted window", .serialized)
    @MainActor
    struct PostHogMaskOcclusionFidelityTest {
        /// Main actor: its async helpers would otherwise resume on the cooperative pool, off the main thread UIKit needs.
        @MainActor
        private final class Harness {
            let server = MockPostHogServer()
            let sdk: PostHogSDK
            let integration = PostHogReplayIntegration()
            let window: UIWindow
            let root = UIViewController()

            init() throws {
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                window = UIWindow(windowScene: scene)
                window.frame = scene.coordinateSpace.bounds
                root.view.backgroundColor = .white
                window.rootViewController = root
                window.makeKeyAndVisible()
                root.view.frame = window.bounds
                server.start()
                let config = PostHogConfig(projectToken: "phc_maskOcclusionFidelity", host: "http://localhost:9001")
                config.disableReachabilityForTesting = true
                config.disableQueueTimerForTesting = true
                config.disableFlushOnBackgroundForTesting = true
                config.disableRemoteConfigForTesting = true
                config.captureApplicationLifecycleEvents = false
                config.captureScreenViews = false
                config.sessionReplayConfig.maskAllTextInputs = true
                config.sessionReplayConfig.maskAllImages = true
                sdk = PostHogSDK.with(config)
                _ = integration.install(sdk)
                integration.stop()
            }

            func close() {
                integration.uninstall(sdk)
                sdk.close()
                server.stop()
                window.isHidden = true
                window.rootViewController = nil
            }

            /// Both settle samples a settle window apart, as `scheduleSettledCapture` takes them.
            func settledMasks() async throws -> (bands: [PostHogReplayIntegration.SettleBand], maskRects: [[CGRect]?]) {
                let sentinels = integration.settleSamples(of: [window])
                try await Task.sleep(nanoseconds: UInt64(PostHogReplayIntegration.settleWindowSeconds * 1_000_000_000))
                let masks = integration.settledMasks(since: sentinels, in: [window])
                return (masks.bands, masks.maskRects)
            }

            /// A settled capture after an earlier one, so occluders that held still are cut: the `drawHierarchy` render
            /// and the WebP encode.
            func uploadedFrame() async throws -> (pixels: Pixels, bands: [PostHogReplayIntegration.SettleBand]) {
                _ = try await settledMasks()
                let (bands, maskRects) = try await settledMasks()
                let wireframe = try #require(integration.prepareScreenshotWireframe(window, overrideMaskRects: maskRects[0]))
                wireframe.image = window.toImage(renderer: .fidelity)
                let base64 = try #require(wireframe.toDict()["base64"] as? String)
                let encoded = try #require(base64.split(separator: ",").last)
                let data = try #require(Data(base64Encoded: String(encoded)))
                return try (Pixels(#require(UIImage(data: data))), bands)
            }
        }

        private func settle(_ window: UIWindow) async throws {
            window.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 300_000_000)
        }

        private func maskedBackdrop(_ bounds: CGRect) -> UIImageView {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
                UIColor.magenta.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }
            let view = UIImageView(image: image)
            view.frame = bounds
            return view
        }

        private func card(_ frame: CGRect, color: UIColor = .green, radius: CGFloat = 0) -> UIView {
            let view = UIView(frame: frame)
            view.backgroundColor = color
            view.layer.cornerRadius = radius
            return view
        }

        /// Magenta, or magenta blended into another colour at an edge.
        private static func showsBackdrop(_ pixel: RGBA) -> Bool {
            pixel.red > 100 && pixel.blue > 100 && pixel.green < 200
        }

        private static func isGreen(_ pixel: RGBA) -> Bool {
            pixel.green > 200 && pixel.red < 100 && pixel.blue < 100
        }

        @Test("opaque cards in front of a masked backdrop are uploaded, with no backdrop and no text")
        func opaqueCardsShow() async throws {
            let h = try Harness()
            defer { h.close() }
            let bounds = h.root.view.bounds
            h.root.view.addSubview(maskedBackdrop(bounds))
            h.root.view.addSubview(card(CGRect(x: 20.3, y: 120.6, width: bounds.width - 40.5, height: 160.2)))
            let rounded = card(CGRect(x: 20, y: 320, width: bounds.width - 40, height: 160), radius: 24)
            let label = UILabel(frame: CGRect(x: 30, y: 30, width: 220, height: 40))
            label.text = "Account 4242"
            label.textColor = .magenta
            rounded.addSubview(label)
            h.root.view.addSubview(rounded)
            try await settle(h.window)

            let (pixels, bands) = try await h.uploadedFrame()
            #expect(bands == [.still])
            #expect(pixels.count(where: Self.showsBackdrop) == 0)
            #expect(pixels.count(where: Self.isGreen) > 20000)
        }

        @Test("a translucent card in front of a masked backdrop stays masked")
        func translucentCardMasked() async throws {
            let h = try Harness()
            defer { h.close() }
            let bounds = h.root.view.bounds
            h.root.view.addSubview(maskedBackdrop(bounds))
            h.root.view.addSubview(card(CGRect(x: 20, y: 120, width: bounds.width - 40, height: 300), color: UIColor.green.withAlphaComponent(0.7)))
            try await settle(h.window)

            let (pixels, _) = try await h.uploadedFrame()
            #expect(pixels.count(where: { Self.showsBackdrop($0) || $0.green > 60 }) == 0)
        }

        @Test("a card fading in under an animation added without a key stays masked", arguments: [false, true])
        func keylessFadeMasked(onAncestor: Bool) async throws {
            let h = try Harness()
            defer { h.close() }
            let bounds = h.root.view.bounds
            h.root.view.addSubview(maskedBackdrop(bounds))
            let parent = UIView(frame: bounds)
            let card = card(CGRect(x: 20, y: 120, width: bounds.width - 40, height: 300))
            parent.addSubview(card)
            h.root.view.addSubview(parent)
            try await settle(h.window)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.3
            fade.toValue = 0.3
            fade.duration = 30
            (onAncestor ? parent.layer : card.layer).add(fade, forKey: nil)
            try await settle(h.window)
            try #require(card.layer.animationKeys() == nil && parent.layer.animationKeys() == nil)

            let (pixels, _) = try await h.uploadedFrame()
            #expect(pixels.count(where: Self.showsBackdrop) == 0)
            #expect(pixels.count(where: Self.isGreen) == 0)
        }

        @Test("a masked view moved in front of a card by an animation added without a key stays masked")
        func keylessZPositionMasked() async throws {
            let h = try Harness()
            defer { h.close() }
            let bounds = h.root.view.bounds
            let backdrop = maskedBackdrop(bounds)
            h.root.view.addSubview(backdrop)
            h.root.view.addSubview(card(CGRect(x: 20, y: 120, width: bounds.width - 40, height: 300)))
            try await settle(h.window)
            let raise = CABasicAnimation(keyPath: "zPosition")
            raise.fromValue = 10
            raise.toValue = 10
            raise.duration = 30
            backdrop.layer.add(raise, forKey: nil)
            try await settle(h.window)

            let (pixels, _) = try await h.uploadedFrame()
            #expect(pixels.count(where: Self.showsBackdrop) == 0)
            #expect(pixels.count(where: Self.isGreen) == 0)
        }

        /// The render server depth-sorts these in front of the card the walk draws after them.
        @Test("a masked view raised in 3D in front of a card stays masked", arguments: Raised3D.allCases)
        func raisedIn3DMasked(_ raised: Raised3D) async throws {
            let h = try Harness()
            defer { h.close() }
            let bounds = h.root.view.bounds
            let backdrop = maskedBackdrop(bounds)
            let card = card(CGRect(x: 20, y: 120, width: bounds.width - 40, height: 300))
            switch raised {
            case .transformLayer:
                let container = TransformLayerView(frame: bounds)
                backdrop.layer.zPosition = 10
                container.addSubview(backdrop)
                card.layer.zPosition = 1
                h.root.view.addSubview(container)
            case .translated:
                backdrop.layer.transform = CATransform3DMakeTranslation(0, 0, 10)
                h.root.view.addSubview(backdrop)
            case .keylessTranslation:
                h.root.view.addSubview(backdrop)
            }
            h.root.view.addSubview(card)
            try await settle(h.window)
            if raised == .keylessTranslation {
                let raise = CABasicAnimation(keyPath: "transform.translation.z")
                raise.fromValue = 10
                raise.toValue = 10
                raise.duration = 30
                backdrop.layer.add(raise, forKey: nil)
                try await settle(h.window)
            }

            let (pixels, _) = try await h.uploadedFrame()
            #expect(pixels.count(where: Self.showsBackdrop) == 0)
        }

        enum Raised3D: CaseIterable {
            case transformLayer, translated, keylessTranslation
        }

        private final class TransformLayerView: UIView {
            override class var layerClass: AnyClass { CATransformLayer.self }
        }

        @Test("a blur over a card's edge voids that card's cut")
        func blurVoidsCut() async throws {
            let h = try Harness()
            defer { h.close() }
            let bounds = h.root.view.bounds
            h.root.view.addSubview(maskedBackdrop(bounds))
            let card = card(CGRect(x: 20, y: 120, width: bounds.width - 40, height: 300))
            h.root.view.addSubview(card)
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
            blur.frame = CGRect(x: 0, y: 380, width: bounds.width, height: 120)
            h.root.view.addSubview(blur)
            try await settle(h.window)

            let (pixels, _) = try await h.uploadedFrame()
            #expect(pixels.count(where: Self.showsBackdrop) == 0)
            #expect(pixels.count(where: Self.isGreen) == 0)
        }
    }
#endif
