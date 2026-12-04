#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    @testable import PostHog
    import Testing
    import UIKit

    /// Core Animation raises an Objective-C exception, which Swift can't catch, whenever a presentation layer is read
    /// while an animation it can't interpolate runs. Replay skips those frames instead of crashing the app (#1155).
    @Suite("Replay unreadable presentation", .serialized)
    @MainActor
    struct PostHogReplayUnreadablePresentationTest {
        private func window(level: UIWindow.Level = .normal) -> UIWindow {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 300))
            window.windowLevel = level
            window.rootViewController = UIViewController()
            window.rootViewController?.view.frame = window.bounds
            window.makeKeyAndVisible()
            return window
        }

        /// A view whose animation mixes an NSNumber with a boxed CGPoint, the pair Core Animation can't interpolate. Its
        /// label is masked, so measuring the mask reads through the animation.
        @discardableResult
        private func addMismatchedAnimation(to window: UIWindow, forKey key: String? = "mismatched") -> UIView {
            let view = UIView(frame: CGRect(x: 0, y: 40, width: 200, height: 100))
            view.backgroundColor = .green
            let label = UILabel(frame: CGRect(x: 10, y: 10, width: 120, height: 20))
            label.text = "secret"
            view.addSubview(label)
            window.rootViewController?.view.addSubview(view)
            let animation = CABasicAnimation(keyPath: "position")
            animation.fromValue = NSNumber(value: 0.0)
            animation.toValue = NSValue(cgPoint: CGPoint(x: 100, y: 100))
            animation.duration = 60
            view.layer.add(animation, forKey: key)
            // Commits the animation and lets it leave its first frame, so reading the presentation interpolates.
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            return view
        }

        @Test("Masking skips the frame while an animation can't be read, and resumes once it ends")
        func maskingSkipsAndResumes() {
            let window = window()
            defer { window.isHidden = true }
            let view = addMismatchedAnimation(to: window)
            #expect(window.layer.hasUnreadablePresentation)
            #expect(PostHogReplayIntegration().collectMaskableRects(in: window) == nil)

            view.layer.removeAllAnimations()
            // The presentation applies it until the run loop commits the removal.
            CATransaction.flush()
            #expect(PostHogReplayIntegration().collectMaskableRects(in: window) != nil)
            #expect(window.toImage(renderer: .presentationTree) != nil)
        }

        @Test("An animation added without a key is checked too")
        func unkeyedAnimationIsChecked() {
            let window = window()
            defer { window.isHidden = true }
            let view = addMismatchedAnimation(to: window, forKey: nil)
            #expect(view.layer.animationKeys() == nil)
            #expect(window.layer.hasUnreadablePresentation)
            #expect(PostHogReplayIntegration().collectMaskableRects(in: window) == nil)
        }

        @Test("An animation removed but not yet committed is still checked")
        func uncommittedRemovalIsChecked() {
            let window = window()
            defer { window.isHidden = true }
            let view = addMismatchedAnimation(to: window)
            view.layer.removeAllAnimations()
            #expect(window.layer.hasUnreadablePresentation)
            #expect(PostHogReplayIntegration().collectMaskableRects(in: window) == nil)
            CATransaction.flush()
            #expect(!window.layer.hasUnreadablePresentation)
        }

        @Test("Animations Core Animation can interpolate don't skip frames")
        func readableAnimationsAreCaptured() {
            let window = window()
            defer { window.isHidden = true }
            let view = UIView(frame: CGRect(x: 0, y: 40, width: 200, height: 100))
            window.rootViewController?.view.addSubview(view)
            UIView.animate(withDuration: 60) {
                view.center = CGPoint(x: 100, y: 200)
                view.alpha = 0.5
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            #expect(view.layer.animationKeys() != nil)
            #expect(!window.layer.hasUnreadablePresentation)
            #expect(PostHogReplayIntegration().collectMaskableRects(in: window) != nil)
        }

        @Test("An upper window that can't be read hides the windows under it")
        func unreadableUpperWindowFailsClosed() {
            let base = window()
            let alert = window(level: .alert)
            defer {
                base.isHidden = true
                alert.isHidden = true
            }
            addMismatchedAnimation(to: alert)
            let layers = PostHogReplayIntegration.screenshotLayers(keyWindow: alert, candidates: [base, alert])
            #expect(layers.map(ObjectIdentifier.init) == [ObjectIdentifier(alert)])
        }

        @Test("Mask rects passed in still skip the frame")
        func overrideMaskRectsSkipFrame() {
            let window = window()
            defer { window.isHidden = true }
            let view = addMismatchedAnimation(to: window)
            #expect(PostHogReplayIntegration().prepareScreenshotWireframe(window, overrideMaskRects: []) == nil)

            view.layer.removeAllAnimations()
            CATransaction.flush()
            #expect(PostHogReplayIntegration().prepareScreenshotWireframe(window, overrideMaskRects: []) != nil)
        }

        @Test("Touches are skipped while an animation can't be read")
        func touchIsSkipped() {
            let window = window()
            defer { window.isHidden = true }
            let view = addMismatchedAnimation(to: window)
            #expect(PostHogReplayIntegration().unmaskedTouch(UITouch(), in: window) == nil)

            view.layer.removeAllAnimations()
            CATransaction.flush()
            #expect(PostHogReplayIntegration().unmaskedTouch(UITouch(), in: window) != nil)
        }

        @Test("A base window whose own layer can't be read is hidden under the window above")
        func unreadableBaseLayerFailsClosed() {
            let base = window()
            let alert = window(level: .alert)
            defer {
                base.isHidden = true
                alert.isHidden = true
            }
            #expect(PostHogReplayIntegration.screenshotLayers(keyWindow: alert, candidates: [base, alert]).count == 2)

            let animation = CABasicAnimation(keyPath: "position")
            animation.fromValue = NSNumber(value: 0.0)
            animation.toValue = NSValue(cgPoint: CGPoint(x: 100, y: 150))
            animation.duration = 60
            base.layer.add(animation, forKey: "mismatched")
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            let layers = PostHogReplayIntegration.screenshotLayers(keyWindow: alert, candidates: [base, alert])
            #expect(layers.map(ObjectIdentifier.init) == [ObjectIdentifier(alert)])
        }

        @Test("Measuring one window's masks doesn't read another window's presentation")
        func otherWindowsReportersAreNotRead() {
            let tapped = window()
            let other = window(level: .alert)
            defer {
                tapped.isHidden = true
                other.isHidden = true
            }
            // A transparent ancestor makes the visibility check read its presentation.
            let hidden = addMismatchedAnimation(to: other)
            hidden.alpha = 0
            let mask = PostHogMaskReporterUIView(frame: hidden.bounds)
            hidden.addSubview(mask)
            mask.layoutSubviews()
            defer { mask.removeFromSuperview() }

            #expect(!tapped.hasUnreadablePresentationForReplay())
            #expect(PostHogSessionReplayMaskRegistry.shared.maskedRects(in: tapped).regions.isEmpty)
        }

        @Test("The bridge skips the frame and recording stays active")
        func bridgeSkipsFrame() throws {
            let config = PostHogConfig(projectToken: UUID().uuidString)
            config.sessionReplay = true
            config.sessionReplayConfig.captureNetworkTelemetry = false
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.disableRemoteConfigForTesting = true
            config.preloadFeatureFlags = false
            config.captureApplicationLifecycleEvents = false
            config.captureScreenViews = false
            config.setBeforeSend { _ in nil }
            PostHogStorage(config).setDictionary(forKey: .remoteConfig, contents: ["sessionRecording": ["endpoint": "/s/"]])
            PostHogReplayIntegration.clearInstalls()
            let sdk = PostHogSDK.with(config)
            defer { sdk.close() }
            let integration = try #require(sdk.getReplayIntegration())
            let window = window()
            defer { window.isHidden = true }
            addMismatchedAnimation(to: window)

            #expect(!integration.captureBridgeSnapshot(episodeFirstFrame: false, window: window))
            #expect(sdk.isSessionReplayActive())
            #expect(window.hasUnreadablePresentationForReplay())
        }

        #if canImport(Metal)
            @Test("The GPU path skips the frame before mirroring")
            func gpuSkipsFrame() throws {
                let window = window()
                defer { window.isHidden = true }
                addMismatchedAnimation(to: window)
                let mirror = try #require(PostHogGPUMirrorCapture(), "the simulator has no Metal device")
                guard case .skipped = PostHogReplayIntegration().mirrorAndMask(window, mirror: mirror, scale: 1) else {
                    Issue.record("expected the frame to be skipped")
                    return
                }
            }

            @Test("The GPU path checks an animation added this turn, which its own commit starts")
            func gpuChecksUncommittedAnimation() throws {
                let window = window()
                defer { window.isHidden = true }
                let view = UIView(frame: CGRect(x: 0, y: 40, width: 200, height: 100))
                window.rootViewController?.view.addSubview(view)
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                let animation = CABasicAnimation(keyPath: "position")
                animation.fromValue = NSNumber(value: 0.0)
                animation.toValue = NSValue(cgPoint: CGPoint(x: 100, y: 100))
                animation.duration = 60
                animation.beginTime = CACurrentMediaTime() - 1
                view.layer.add(animation, forKey: "mismatched")
                let mirror = try #require(PostHogGPUMirrorCapture(), "the simulator has no Metal device")
                guard case .skipped = PostHogReplayIntegration().mirrorAndMask(window, mirror: mirror, scale: 1) else {
                    Issue.record("expected the frame to be skipped")
                    return
                }
            }
        #endif
    }
#endif
