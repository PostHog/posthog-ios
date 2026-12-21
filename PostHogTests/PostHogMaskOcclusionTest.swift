#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    @testable import PostHog
    import Testing
    import UIKit

    @Suite("Replay masks cut where an opaque view in front hides the masked view", .serialized)
    @MainActor
    struct PostHogMaskOcclusionTest {
        private typealias Sut = (sdk: PostHogSDK, integration: PostHogReplayIntegration)
        private static let windowBounds = CGRect(x: 0, y: 0, width: 200, height: 300)
        private static let cardFrame = CGRect(x: 40, y: 60, width: 100, height: 80)

        private func makeSut(maskText: Bool = true, maskImages: Bool = true) -> Sut {
            let config = PostHogConfig(projectToken: "phc_maskOcclusionTest")
            config.disableReachabilityForTesting = true
            config.sessionReplayConfig.maskAllTextInputs = maskText
            config.sessionReplayConfig.maskAllImages = maskImages
            PostHogReplayIntegration.clearInstalls()
            let sdk = PostHogSDK.with(config)
            let integration = PostHogReplayIntegration()
            _ = integration.install(sdk)
            return (sdk, integration)
        }

        private func teardown(_ sut: Sut, _ window: UIWindow) {
            window.isHidden = true
            sut.integration.uninstall(sut.sdk)
            sut.sdk.close()
        }

        /// A shown window holding `views`, committed so its views are on screen.
        private func makeWindow(_ views: UIView...) -> UIWindow {
            makeWindow(views)
        }

        private func makeWindow(_ views: [UIView]) -> UIWindow {
            let window = UIWindow(frame: Self.windowBounds)
            window.backgroundColor = .white
            for view in views {
                window.addSubview(view)
            }
            window.isHidden = false
            window.layoutIfNeeded()
            CATransaction.flush()
            return window
        }

        /// A masked image view: its image isn't from an asset catalog, so `maskAllImages` masks it.
        private func maskedImage(_ frame: CGRect = windowBounds, color: UIColor = .magenta) -> UIImageView {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            }
            let view = UIImageView(image: image)
            view.frame = frame
            return view
        }

        private func card(_ frame: CGRect = cardFrame, color: UIColor = .green) -> UIView {
            let view = UIView(frame: frame)
            view.backgroundColor = color
            return view
        }

        private func rects(_ sut: Sut, _ window: UIWindow) throws -> [CGRect] {
            let regions = try #require(sut.integration.collectMaskedRegions(in: window))
            return sut.integration.maskOcclusion(of: regions, in: window)?.rects ?? regions.map(\.rect)
        }

        private func isMasked(_ point: CGPoint, by rects: [CGRect]) -> Bool {
            rects.contains { $0.contains(point) }
        }

        // MARK: - Cuts

        @Test("an opaque view in front of a masked backdrop is cut out of its mask, and the rest stays masked")
        func opaqueCardIsCut() throws {
            let sut = makeSut()
            let card = card()
            let window = makeWindow(maskedImage(), card)
            defer { teardown(sut, window) }

            let rects = try rects(sut, window)
            #expect(!isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects))
            // The card's edge pixels blend in the backdrop, so they stay masked.
            #expect(isMasked(CGPoint(x: card.frame.minX + 0.5, y: card.frame.midY), by: rects))
            #expect(isMasked(CGPoint(x: card.frame.maxX - 0.5, y: card.frame.midY), by: rects))
            for point in [CGPoint(x: 10, y: 10), CGPoint(x: 190, y: 290), CGPoint(x: 90, y: 50), CGPoint(x: 90, y: 150),
                          CGPoint(x: 30, y: 100), CGPoint(x: 150, y: 100)]
            {
                #expect(isMasked(point, by: rects), "backdrop at \(point)")
            }
        }

        @Test("an opaque view inside a transparent container in front is cut out")
        func opaqueChildOfTransparentContainerIsCut() throws {
            let sut = makeSut()
            let container = UIView(frame: Self.windowBounds)
            let card = card()
            container.addSubview(card)
            let window = makeWindow(maskedImage(), container)
            defer { teardown(sut, window) }

            #expect(try !isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
        }

        @Test("rounded corners are pulled in by the whole radius")
        func roundedCornersInset() throws {
            let sut = makeSut()
            let card = card()
            card.layer.cornerRadius = 12
            let window = makeWindow(maskedImage(), card)
            defer { teardown(sut, window) }

            let rects = try rects(sut, window)
            #expect(!isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects))
            #expect(isMasked(CGPoint(x: card.frame.minX + 2, y: card.frame.minY + 2), by: rects))
            #expect(isMasked(CGPoint(x: card.frame.minX + 12, y: card.frame.minY + 12), by: rects))
        }

        @Test("a view rounded with cornerConfiguration is pulled in by its largest corner radius")
        func cornerConfigurationInset() throws {
            guard #available(iOS 26.0, *) else { return }
            let sut = makeSut()
            let rounded = card(CGRect(x: 20, y: 60, width: 160, height: 80))
            rounded.cornerConfiguration = .corners(radius: .fixed(24))
            let capsule = card(CGRect(x: 20, y: 180, width: 160, height: 80))
            capsule.cornerConfiguration = .capsule()
            let window = makeWindow(maskedImage(), rounded, capsule)
            defer { teardown(sut, window) }
            try #require(rounded.layer.cornerRadius == 0 && capsule.layer.cornerRadius == 0)

            let rects = try rects(sut, window)
            #expect(!isMasked(CGPoint(x: rounded.frame.midX, y: rounded.frame.midY), by: rects))
            #expect(isMasked(CGPoint(x: rounded.frame.minX + 4, y: rounded.frame.minY + 4), by: rects))
            #expect(isMasked(CGPoint(x: rounded.frame.minX + 20, y: rounded.frame.midY), by: rects))
            // Pulled in by half its height, nothing of the capsule is left to cut.
            #expect(isMasked(CGPoint(x: capsule.frame.midX, y: capsule.frame.midY), by: rects))
        }

        @Test("a clipping ancestor limits the cut to what it shows")
        func clippedByAncestor() throws {
            let sut = makeSut()
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
            let card = card(CGRect(x: 40, y: 60, width: 100, height: 80))
            scroll.addSubview(card)
            let window = makeWindow(maskedImage(), scroll)
            defer { teardown(sut, window) }

            let rects = try rects(sut, window)
            #expect(!isMasked(CGPoint(x: 90, y: 80), by: rects))
            // Below the scroll view the card isn't drawn, so the backdrop shows there.
            #expect(isMasked(CGPoint(x: 90, y: 120), by: rects))
        }

        @Test("a higher zPosition draws in front even when added first")
        func zPositionOrders() throws {
            let sut = makeSut()
            let card = card()
            card.layer.zPosition = 1
            let window = makeWindow(card, maskedImage())
            defer { teardown(sut, window) }

            #expect(try !isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
        }

        @Test("an opaque view in front cuts the masks of every masked view behind it, and none in front")
        func cutsOnlyWhatsBehind() throws {
            let sut = makeSut()
            let backdrop = maskedImage()
            let card = card()
            let front = maskedImage(CGRect(x: 60, y: 80, width: 40, height: 40), color: .blue)
            let window = makeWindow(backdrop, card, front)
            defer { teardown(sut, window) }

            let rects = try rects(sut, window)
            #expect(isMasked(CGPoint(x: 80, y: 100), by: rects), "the masked view on the card")
            #expect(!isMasked(CGPoint(x: 130, y: 130), by: rects), "the rest of the card")
        }

        // MARK: - Fails closed

        @Test("nothing is cut where what's in front may let the masked view show", arguments: OcclusionCase.allCases)
        func failsClosed(_ occlusionCase: OcclusionCase) throws {
            let sut = makeSut()
            let card = card()
            let backdrop = maskedImage()
            var views: [UIView] = [backdrop, card]
            switch occlusionCase {
            case .translucentBackground: card.backgroundColor = UIColor.green.withAlphaComponent(0.99)
            case .noBackground: card.backgroundColor = nil
            case .patternBackground: card.backgroundColor = UIColor(patternImage: maskedImage().image!)
            case .alpha: card.alpha = 0.99
            case .ancestorAlpha:
                let parent = UIView(frame: Self.windowBounds)
                parent.alpha = 0.99
                parent.addSubview(card)
                views = [backdrop, parent]
            case .rotated: card.transform = CGAffineTransform(rotationAngle: 0.1)
            case .ancestorRotated:
                let parent = UIView(frame: Self.windowBounds)
                parent.transform = CGAffineTransform(rotationAngle: 0.1)
                parent.addSubview(card)
                views = [backdrop, parent]
            case .layerMask:
                let mask = CALayer()
                mask.frame = card.bounds
                mask.backgroundColor = UIColor.black.cgColor
                card.layer.mask = mask
            case .compositingFilter: card.layer.compositingFilter = "multiplyBlendMode"
            case .animating:
                let animation = CABasicAnimation(keyPath: "opacity")
                animation.fromValue = 0
                animation.toValue = 1
                animation.duration = 10
                card.layer.add(animation, forKey: "fade")
            case .behind: views = [card, backdrop]
            case .lowerZPosition: card.layer.zPosition = -1
            case .tooSmall:
                // Just under the minimum once its edges are pulled in.
                let width = PostHogReplayIntegration.minOccluderSide + 2 * PostHogReplayIntegration.occluderEdgeInset - 1
                card.frame = CGRect(x: 40, y: 60, width: width, height: 100)
            case .noCaptureBackdrop: backdrop.accessibilityIdentifier = "ph-no-capture"
            case .childOfMaskedView:
                card.frame = CGRect(x: 20, y: 20, width: 100, height: 80)
                backdrop.addSubview(card)
                views = [backdrop]
            case .hidden: card.isHidden = true
            case .rasterized:
                card.layer.shouldRasterize = true
                card.layer.rasterizationScale = 0.25
            case .ancestorSublayerTransform, .ancestorPerspective:
                let parent = UIView(frame: Self.windowBounds)
                var transform = CATransform3DMakeRotation(0.1, 0, 0, 1)
                if occlusionCase == .ancestorPerspective {
                    transform = CATransform3DIdentity
                    transform.m34 = -1.0 / 500
                }
                parent.layer.sublayerTransform = transform
                parent.addSubview(card)
                views = [backdrop, parent]
            case .replicatedBackdrop:
                let replicator = ReplicatorView(frame: Self.windowBounds)
                replicator.addSubview(backdrop)
                views = [replicator, card]
            case .appDefinedLayer:
                let custom = AppDefinedLayerView(frame: Self.cardFrame)
                custom.backgroundColor = .green
                views = [backdrop, custom]
            case .smallMask:
                backdrop.frame = CGRect(x: 20, y: 40, width: 120, height: 120)
            case .blurOverCard, .hiddenBlurOverCard:
                let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
                blur.frame = CGRect(x: 100, y: 100, width: 80, height: 80)
                // Hidden in the model, it can still be drawn while an animation shows it.
                blur.isHidden = occlusionCase == .hiddenBlurOverCard
                views = [backdrop, card, blur]
            case .replicatedSmallMask:
                let replicator = ReplicatorView(frame: CGRect(x: 0, y: 200, width: 100, height: 40))
                let label = UILabel(frame: CGRect(x: 0, y: 0, width: 80, height: 20))
                label.text = "4242"
                replicator.addSubview(label)
                views = [backdrop, card, replicator]
            case .replicatorMask:
                let replicator = ReplicatorView(frame: CGRect(x: 0, y: 200, width: 100, height: 40))
                replicator.accessibilityIdentifier = "ph-no-capture"
                views = [backdrop, card, replicator]
            case .compositingChildInCard:
                let hole = CALayer()
                hole.frame = CGRect(x: 20, y: 20, width: 40, height: 30)
                hole.backgroundColor = UIColor.black.cgColor
                hole.compositingFilter = "destinationOut"
                card.layer.addSublayer(hole)
            case .backdropInCard:
                // A layer that isn't a view's, as SwiftUI's materials are.
                let backdropClass = try #require(NSClassFromString("CABackdropLayer") as? CALayer.Type)
                let backdrop = backdropClass.init()
                backdrop.frame = CGRect(x: 60, y: 0, width: 40, height: 20)
                card.layer.addSublayer(backdrop)
            case .leftOutOfScreenshots:
                card.layer.setValue(NSNumber(value: UInt32(1)), forKey: "disableUpdateMask")
            case .backdropInTransformLayer:
                // A transform layer doesn't flatten: the backdrop's zPosition sorts it in front of the card.
                let container = TransformLayerView(frame: Self.windowBounds)
                backdrop.layer.zPosition = 10
                container.addSubview(backdrop)
                card.layer.zPosition = 1
                views = [container, card]
            case .backdropZTranslated:
                backdrop.layer.transform = CATransform3DMakeTranslation(0, 0, 10)
            case .uncommittedMove, .reorderedLayer, .snapshotOverCard, .replicatedSnapshot: break
            }
            let window = makeWindow(views)
            if occlusionCase == .uncommittedMove { card.frame = card.frame.offsetBy(dx: 0, dy: 40) }
            if occlusionCase == .reorderedLayer { window.layer.insertSublayer(card.layer, at: 0) }
            if occlusionCase == .replicatedSnapshot {
                // Away from the card: the replicator can draw a copy anywhere.
                let copy = try #require(backdrop.snapshotView(afterScreenUpdates: false))
                copy.frame = CGRect(x: 0, y: 0, width: 30, height: 30)
                let replicator = ReplicatorView(frame: CGRect(x: 160, y: 260, width: 40, height: 40))
                replicator.addSubview(copy)
                window.addSubview(replicator)
                CATransaction.flush()
            }
            if occlusionCase == .snapshotOverCard {
                // A replicant draws a copy of the masked view. A portal draws one too, but can't be made with public API.
                let copy = try #require(backdrop.snapshotView(afterScreenUpdates: false))
                copy.frame = CGRect(x: 100, y: 100, width: 80, height: 80)
                window.addSubview(copy)
                CATransaction.flush()
            }
            defer { teardown(sut, window) }
            let regions = try #require(sut.integration.collectMaskedRegions(in: window))
            let center = card.convert(CGPoint(x: card.bounds.midX, y: card.bounds.midY), to: window)

            #expect(sut.integration.maskOcclusion(of: regions, in: window) == nil)
            #expect(isMasked(center, by: try rects(sut, window)))
        }

        @Test("an occluder whose screen still shows what its model just cleared keeps the mask", arguments: ClearedOnModel.allCases)
        func clearedOnModelKeepsMask(_ cleared: ClearedOnModel) throws {
            let sut = makeSut()
            let card = card()
            switch cleared {
            case .leftOutOfScreenshots: card.layer.setValue(NSNumber(value: UInt32(1)), forKey: "disableUpdateMask")
            case .compositingFilter: card.layer.compositingFilter = "multiplyBlendMode"
            case .rasterized: card.layer.shouldRasterize = true
            }
            let window = makeWindow(maskedImage(), card)
            defer { teardown(sut, window) }

            // Not committed, so the screen still draws the card as before.
            switch cleared {
            case .leftOutOfScreenshots: card.layer.setValue(NSNumber(value: UInt32(0)), forKey: "disableUpdateMask")
            case .compositingFilter: card.layer.compositingFilter = nil
            case .rasterized: card.layer.shouldRasterize = false
            }
            let regions = try #require(sut.integration.collectMaskedRegions(in: window))
            #expect(sut.integration.maskOcclusion(of: regions, in: window) == nil)
        }

        enum ClearedOnModel: CaseIterable {
            case leftOutOfScreenshots, compositingFilter, rasterized
        }

        enum OcclusionCase: CaseIterable {
            case translucentBackground, noBackground, patternBackground, alpha, ancestorAlpha, rotated, ancestorRotated,
                 layerMask, compositingFilter, animating, behind, lowerZPosition, tooSmall, noCaptureBackdrop, childOfMaskedView,
                 hidden, rasterized, ancestorSublayerTransform, ancestorPerspective, replicatedBackdrop, appDefinedLayer, smallMask,
                 blurOverCard, hiddenBlurOverCard, snapshotOverCard, replicatedSnapshot, replicatedSmallMask, replicatorMask, compositingChildInCard, backdropInCard, leftOutOfScreenshots, uncommittedMove, reorderedLayer,
                 backdropInTransformLayer, backdropZTranslated
        }

        private final class ReplicatorView: UIView {
            override class var layerClass: AnyClass { CAReplicatorLayer.self }
        }

        private final class TransformLayerView: UIView {
            override class var layerClass: AnyClass { CATransformLayer.self }
        }

        private final class AppDefinedLayer: CALayer {}

        private final class AppDefinedLayerView: UIView {
            override class var layerClass: AnyClass { AppDefinedLayer.self }
        }

        /// `animationKeys()` doesn't list an animation added without a key, so only the presentation shows it.
        @Test("an animation added without a key keeps the mask", arguments: KeylessAnimation.allCases)
        func keylessAnimationKeepsMask(_ animation: KeylessAnimation) throws {
            let sut = makeSut()
            let backdrop = maskedImage()
            let parent = UIView(frame: Self.windowBounds)
            let card = card()
            parent.addSubview(card)
            let window = makeWindow(backdrop, parent)
            defer { teardown(sut, window) }
            let hold: (String, Any) -> Void = { keyPath, value in
                let hold = CABasicAnimation(keyPath: keyPath)
                hold.fromValue = value
                hold.toValue = value
                hold.duration = 60
                // Started already: a hostless bundle has no render server to start it, so the presentation reads it now.
                hold.beginTime = CACurrentMediaTime() - 1
                (animation == .backdropZPosition || animation == .backdropZTranslation ? backdrop.layer : animation == .ancestorOpacity ? parent.layer : card.layer)
                    .add(hold, forKey: nil)
            }
            switch animation {
            case .opacity, .ancestorOpacity: hold("opacity", 0.3)
            case .backgroundColor: hold("backgroundColor", UIColor.green.withAlphaComponent(0.3).cgColor)
            case .cornerRadius: hold("cornerRadius", 40)
            case .backdropZPosition: hold("zPosition", 10)
            case .backdropZTranslation: hold("transform.translation.z", 10)
            }
            CATransaction.flush()
            try #require(card.layer.animationKeys() == nil && backdrop.layer.animationKeys() == nil && parent.layer.animationKeys() == nil)

            #expect(try isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
        }

        enum KeylessAnimation: CaseIterable {
            case opacity, ancestorOpacity, backgroundColor, cornerRadius, backdropZPosition, backdropZTranslation
        }

        /// A window showing `views` in a root view controller's view. UIKit draws that view inside a layer that isn't a
        /// view's (`_UIMultiLayer` on iOS 26), so the walk reads paint order through it.
        private func makeControllerWindow(_ views: UIView...) -> (UIWindow, wrapper: CALayer?) {
            let window = UIWindow(frame: Self.windowBounds)
            let root = UIViewController()
            window.rootViewController = root
            root.view.frame = window.bounds
            for view in views {
                root.view.addSubview(view)
            }
            window.isHidden = false
            window.layoutIfNeeded()
            CATransaction.flush()
            let wrapper = root.view.superview.flatMap { $0.layer.superlayer === $0.superview?.layer ? nil : $0.layer.superlayer }
            return (window, wrapper)
        }

        /// Whether UIKit wraps a root view controller's view in a layer that isn't a view's. iOS 27 doesn't, and there a
        /// view whose layer is re-parented counts as detached, so no wrapper can be built in its place.
        private nonisolated static func uikitWrapsControllerView() async -> Bool {
            await MainActor.run {
                let window = UIWindow(frame: windowBounds)
                window.rootViewController = UIViewController()
                window.isHidden = false
                window.layoutIfNeeded()
                defer { window.isHidden = true }
                guard let wrapped = window.rootViewController?.view.superview else { return false }
                return wrapped.layer.superlayer !== wrapped.superview?.layer
            }
        }

        @Test("an opaque view in a root view controller's view is cut out")
        func controllerViewIsCut() throws {
            let sut = makeSut()
            let card = card()
            let (window, _) = makeControllerWindow(maskedImage(), card)
            defer { teardown(sut, window) }

            #expect(try !isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
        }

        /// Core Animation sorts a wrapped view by its wrapper's zPosition, not its own.
        @Test("a raised wrapped view is still drawn where its wrapper is, behind a masked view after it",
              .enabled("needs UIKit to wrap the controller's view, as iOS 26 does", uikitWrapsControllerView))
        func raisedWrappedViewKeepsWrapperOrder() throws {
            let sut = makeSut()
            let card = card()
            let (window, foundWrapper) = makeControllerWindow(card)
            defer { teardown(sut, window) }
            try #require(foundWrapper != nil, "UIKit no longer wraps the controller's view")
            let wrapped = try #require(window.rootViewController?.view.superview)
            let transitionView = try #require(wrapped.superview)
            wrapped.layer.zPosition = 1
            transitionView.addSubview(maskedImage())
            window.layoutIfNeeded()
            CATransaction.flush()

            #expect(try isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
        }

        @Test("nothing is cut through a wrapping layer that changes how its views draw",
              .enabled("needs UIKit to wrap the controller's view, as iOS 26 does", uikitWrapsControllerView), arguments: [Wrapping.translucent, .clipping, .raised])
        func changingWrapperKeepsMask(_ wrapping: Wrapping) throws {
            let sut = makeSut()
            let card = card()
            let (window, foundWrapper) = makeControllerWindow(maskedImage(), card)
            defer { teardown(sut, window) }
            let wrapper = try #require(foundWrapper, "UIKit no longer wraps the controller's view")
            switch wrapping {
            case .translucent: wrapper.opacity = 0.5
            case .clipping:
                wrapper.masksToBounds = true
            case .raised: wrapper.zPosition = 1
            }
            CATransaction.flush()

            #expect(try isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
        }

        enum Wrapping {
            case translucent, clipping, raised
        }

        @Test("rounded corners are pulled in by the radius as scaled on screen")
        func scaledCornersInset() throws {
            let sut = makeSut()
            let container = UIView(frame: Self.windowBounds)
            let card = card(CGRect(x: 85, y: 135, width: 30, height: 30))
            card.layer.cornerRadius = 10
            container.addSubview(card)
            container.transform = CGAffineTransform(scaleX: 5, y: 5)
            let window = makeWindow(maskedImage(), container)
            defer { teardown(sut, window) }

            let shown = card.convert(card.bounds, to: window)
            let rects = try rects(sut, window)
            #expect(!isMasked(CGPoint(x: shown.midX, y: shown.midY), by: rects))
            // Outside the rounded corner, 50pt on screen: masked, though it's past the unscaled 10pt radius.
            #expect(isMasked(CGPoint(x: shown.minX + 12, y: shown.minY + 12), by: rects))
        }

        @Test("a scrolled clipping ancestor limits the cut to what it shows")
        func scrolledClip() throws {
            let sut = makeSut()
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.contentSize = CGSize(width: 200, height: 400)
            let card = card(CGRect(x: 40, y: 60, width: 100, height: 80))
            scroll.addSubview(card)
            scroll.contentOffset = CGPoint(x: 0, y: 100)
            let window = makeWindow(maskedImage(), scroll)
            defer { teardown(sut, window) }

            let rects = try rects(sut, window)
            #expect(!isMasked(CGPoint(x: 90, y: 20), by: rects), "the card, scrolled up")
            #expect(isMasked(CGPoint(x: 90, y: 70), by: rects), "where the card was before the scroll")
        }

        @Test("only masks a view owns are cut")
        func onlyOwnedRegionsAreCut() throws {
            let sut = makeSut()
            let backdrop = maskedImage()
            let window = makeWindow(backdrop, card())
            defer { teardown(sut, window) }

            for inline in [PostHogReplayIntegration.InlineMasking.extent, .rectOnly, .portal(coveredBy: [])] {
                let region = PostHogReplayIntegration.MaskedRegion(backdrop, rect: Self.windowBounds, inline: inline)
                #expect(sut.integration.maskOcclusion(of: [region], in: window) == nil)
            }
            let layerRegion = PostHogReplayIntegration.MaskedRegion(backdrop.layer, rect: Self.windowBounds, inline: .owned)
            #expect(sut.integration.maskOcclusion(of: [layerRegion], in: window) == nil)
        }

        @Test("a view not yet committed isn't on screen, so it doesn't cut")
        func uncommittedViewDoesNotCut() throws {
            let sut = makeSut()
            let window = makeWindow(maskedImage())
            defer { teardown(sut, window) }
            let card = card()
            window.addSubview(card)

            #expect(try isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
        }

        @Test("overlapping cuts leave every point either in a piece or in a cut, never both")
        func overlappingCutsTile() throws {
            let rect = CGRect(x: 0, y: 0, width: 200, height: 300)
            let cuts = [CGRect(x: 40, y: 60, width: 100, height: 80), CGRect(x: 100, y: 100, width: 80, height: 120),
                        CGRect(x: 0, y: 0, width: 50, height: 50), CGRect(x: 30, y: 250, width: 200, height: 100)]
            let pieces = try #require(PostHogReplayIntegration.subtracting(cuts, from: rect))
            var mismatches: [CGPoint] = []
            for y in stride(from: 0.5, to: 300, by: 1) {
                for x in stride(from: 0.5, to: 200, by: 1) {
                    let point = CGPoint(x: x, y: y)
                    let inPiece = pieces.filter { $0.contains(point) }.count
                    let inCut = cuts.contains { $0.contains(point) }
                    if inPiece != (inCut ? 0 : 1) { mismatches.append(point) }
                }
            }
            #expect(mismatches.isEmpty, "\(mismatches.prefix(5))")
        }

        @Test("a region cut into too many pieces keeps its whole rect")
        func tooManyPiecesKeepsWholeRect() {
            let rect = CGRect(x: 0, y: 0, width: 400, height: 400)
            let cuts = (0 ..< 20).map { CGRect(x: CGFloat($0) * 20 + 2, y: CGFloat($0) * 20 + 2, width: 10, height: 10) }
            #expect(PostHogReplayIntegration.subtracting(cuts, from: rect) == nil)
            #expect(PostHogReplayIntegration.subtracting([CGRect(x: -10, y: -10, width: 500, height: 500)], from: rect) == [])
        }

        @Test("a masked view behind many small opaque views keeps its whole rect")
        func manyOccludersKeepWholeRect() throws {
            let sut = makeSut()
            let cards = (0 ..< 42).map { index in
                card(CGRect(x: 10 + CGFloat(index % 6) * 30, y: 20 + CGFloat(index / 6) * 50, width: 20, height: 20))
            }
            let window = makeWindow([maskedImage()] + cards)
            defer { teardown(sut, window) }

            #expect(try rects(sut, window) == [Self.windowBounds])
        }

        /// Counts the copies `presentation()` makes. A Swift layer without its own `init(layer:)` traps on the first one.
        private final class CopyCountingLayer: CALayer {
            nonisolated(unsafe) static var copies = 0

            override init() {
                super.init()
            }

            override init(layer: Any) {
                Self.copies += 1
                super.init(layer: layer)
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }
        }

        private final class AppDefinedLayerWindow: UIWindow {
            override class var layerClass: AnyClass { CopyCountingLayer.self }
        }

        private final class CopyCountingLayerView: UIView {
            override class var layerClass: AnyClass { CopyCountingLayer.self }
        }

        @Test("nothing is cut in a window whose layer the app defines")
        func appDefinedWindowIsNotCut() throws {
            let sut = makeSut()
            let window = AppDefinedLayerWindow(frame: Self.windowBounds)
            try #require(window.layer.isAppDefined)
            let card = card()
            window.addSubview(maskedImage())
            window.addSubview(card)
            window.isHidden = false
            window.layoutIfNeeded()
            CATransaction.flush()
            defer { teardown(sut, window) }

            CopyCountingLayer.copies = 0
            #expect(try isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: rects(sut, window)))
            #expect(CopyCountingLayer.copies == 0, "the window's presentation was copied")
        }

        @Test("an app-defined sibling layer is not copied when checking an occluder's ancestor order")
        func appDefinedSiblingLayerIsNotCopied() throws {
            let sut = makeSut()
            let custom = CopyCountingLayerView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
            try #require(custom.layer.isAppDefined)
            let window = makeWindow(maskedImage(), card(), custom)
            defer { teardown(sut, window) }

            CopyCountingLayer.copies = 0
            _ = try rects(sut, window)
            #expect(CopyCountingLayer.copies == 0, "the app-defined sibling layer's presentation was copied")
        }

        // MARK: - Settle check

        /// One settled capture: both settle samples, as `scheduleSettledCapture` takes them.
        private func settledCapture(_ sut: Sut, _ windows: [UIWindow], between change: () -> Void = {})
            -> (bands: [PostHogReplayIntegration.SettleBand], maskRects: [[CGRect]?], uncutMaskRects: [[CGRect]?])
        {
            let sentinels = sut.integration.settleSamples(of: windows)
            change()
            for window in windows {
                window.layoutIfNeeded()
            }
            CATransaction.flush()
            return sut.integration.settledMasks(since: sentinels, in: windows)
        }

        @Test("occluders are cut from the second still capture that finds them, not the first")
        func cutFromSecondStillCapture() throws {
            let sut = makeSut()
            let card = card()
            let window = makeWindow(maskedImage(), card)
            defer { teardown(sut, window) }
            let center = CGPoint(x: card.frame.midX, y: card.frame.midY)

            let first = settledCapture(sut, [window])
            #expect(first.bands == [.still])
            #expect(first.maskRects[0] == [Self.windowBounds], "may not be drawn yet")
            let second = settledCapture(sut, [window])
            #expect(!isMasked(center, by: try #require(second.maskRects[0])))
            let third = settledCapture(sut, [window])
            #expect(!isMasked(center, by: try #require(third.maskRects[0])))
        }

        @Test("an occluder that moved, was swapped, appeared or went away between the samples cuts nothing", arguments: SettleChange.allCases)
        func changedOccluderIsNotCut(_ change: SettleChange) throws {
            let sut = makeSut()
            let card = card()
            let window = change == .appeared ? makeWindow(maskedImage()) : makeWindow(maskedImage(), card)
            defer { teardown(sut, window) }
            _ = settledCapture(sut, [window])
            _ = settledCapture(sut, [window])

            let (bands, maskRects, _) = settledCapture(sut, [window]) {
                switch change {
                case .moved: card.frame = card.frame.offsetBy(dx: 0, dy: 40)
                case .swapped:
                    // Another view in the same place, as when a list reuses its cells.
                    card.removeFromSuperview()
                    window.addSubview(self.card())
                case .appeared: window.addSubview(card)
                case .removed: card.removeFromSuperview()
                case .turnedTranslucent: card.backgroundColor = UIColor.green.withAlphaComponent(0.5)
                }
            }
            #expect(bands == [.still], "the masks held still")
            #expect(maskRects[0] == [Self.windowBounds])
        }

        @Test("an occluder that held still but now hides a different masked view isn't cut on that capture")
        func maskMovedBehindOccluderIsNotCut() throws {
            let sut = makeSut()
            let card = card()
            let front = maskedImage(CGRect(x: 0, y: 40, width: 200, height: 150))
            let window = makeWindow(maskedImage(), card, front)
            defer { teardown(sut, window) }
            _ = settledCapture(sut, [window])
            _ = settledCapture(sut, [window])

            let (bands, maskRects, _) = settledCapture(sut, [window]) {
                window.insertSubview(front, belowSubview: card)
            }
            #expect(bands == [.still])
            let center = CGPoint(x: card.frame.midX, y: card.frame.midY)
            #expect(isMasked(center, by: try #require(maskRects[0])))
            // The first settled capture since the change only vouches for the next one.
            let next = settledCapture(sut, [window])
            #expect(isMasked(center, by: try #require(next.maskRects[0])))
            let after = settledCapture(sut, [window])
            #expect(!isMasked(center, by: try #require(after.maskRects[0])))
        }

        @Test("an occluder change between the samples doesn't vouch for the next capture's cut")
        func unsettledChangeDoesNotSeedNextCapture() throws {
            let sut = makeSut()
            let card = card()
            let window = makeWindow(maskedImage(), card)
            defer { teardown(sut, window) }

            _ = settledCapture(sut, [window]) {
                card.frame = card.frame.offsetBy(dx: 0, dy: 40)
            }
            let movedCenter = CGPoint(x: card.frame.midX, y: card.frame.midY)
            let firstSettled = settledCapture(sut, [window])
            #expect(isMasked(movedCenter, by: try #require(firstSettled.maskRects[0])))
            let secondSettled = settledCapture(sut, [window])
            #expect(!isMasked(movedCenter, by: try #require(secondSettled.maskRects[0])))
        }

        enum SettleChange: CaseIterable {
            case moved, swapped, appeared, removed, turnedTranslucent
        }

        @Test("masks that drifted keep their swept rects, and masks that moved keep theirs, uncut")
        func onlyStillMasksAreCut() {
            let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
            let region = PostHogReplayIntegration.MaskedRegion(UIView(), rect: rect, inline: .owned)
            let inflated = [CGRect(x: 0, y: 0, width: 120, height: 120)]
            let occlusion = PostHogReplayIntegration.MaskOcclusion(
                rects: [], occluders: [.init(owner: ObjectIdentifier(region.object), view: UIView(), rect: rect)]
            )
            func rects(_ band: PostHogReplayIntegration.SettleBand, _ inflated: [CGRect]?) -> [CGRect]? {
                PostHogReplayIntegration.settledMaskRects(verdict: (band, inflated), regions: [region], occlusionBefore: occlusion) { occlusion }
            }
            #expect(rects(.drift, inflated) == inflated)
            #expect(rects(.motion, nil) == [rect])
            #expect(rects(.still, nil) == [])
        }

        @Test("a still window isn't cut while another window's motion renders the frame from the presentation tree")
        func noCutUnlessDrawnWithFidelity() throws {
            let sut = makeSut()
            let card = card()
            let still = makeWindow(maskedImage(), card)
            let movingImage = maskedImage(CGRect(x: 0, y: 0, width: 100, height: 100))
            let moving = makeWindow(movingImage)
            defer {
                teardown(sut, still)
                moving.isHidden = true
            }

            _ = settledCapture(sut, [still, moving])
            _ = settledCapture(sut, [still, moving])
            let (bands, maskRects, _) = settledCapture(sut, [still, moving]) {
                movingImage.frame = movingImage.frame.offsetBy(dx: 0, dy: 150)
            }
            #expect(bands == [.still, .motion])
            #expect(maskRects[0] == [Self.windowBounds])
        }

        @Test("each window is cut by its own occluders")
        func windowsCutIndependently() throws {
            let sut = makeSut()
            let card = card()
            let lower = makeWindow(maskedImage())
            let upper = makeWindow(maskedImage(), card)
            defer {
                teardown(sut, lower)
                upper.isHidden = true
            }

            _ = settledCapture(sut, [lower, upper])
            let (bands, maskRects, uncutMaskRects) = settledCapture(sut, [lower, upper])
            #expect(bands == [.still, .still])
            #expect(maskRects[0] == [Self.windowBounds])
            #expect(!isMasked(CGPoint(x: card.frame.midX, y: card.frame.midY), by: try #require(maskRects[1])))
            #expect(uncutMaskRects[1] == [Self.windowBounds], "the lower window is uploaded without the upper one's card")
        }

        // MARK: - Pixels

        /// The frame the settled path uploads: both settle samples, the render, and the WebP encode.
        private func uploadedFrame(_ sut: Sut, _ window: UIWindow) throws -> Pixels {
            _ = settledCapture(sut, [window])
            let (_, maskRects, _) = settledCapture(sut, [window])
            let wireframe = try #require(sut.integration.prepareScreenshotWireframe(window, overrideMaskRects: maskRects[0]))
            // drawHierarchy has no window scene in this hostless bundle, so only the presentation-tree renderer yields a frame.
            wireframe.image = try #require(window.toImage(renderer: .presentationTree))
            let base64 = try #require(wireframe.toDict()["base64"] as? String)
            let encoded = try #require(base64.split(separator: ",").last)
            let data = try #require(Data(base64Encoded: String(encoded)))
            return try Pixels(#require(UIImage(data: data)))
        }

        private static func isGreen(_ pixel: RGBA) -> Bool {
            pixel.green > 200 && pixel.red < 60 && pixel.blue < 60
        }

        private static func isBlack(_ pixel: RGBA) -> Bool {
            pixel.red < 20 && pixel.green < 20 && pixel.blue < 20
        }

        private static func isMagenta(_ pixel: RGBA) -> Bool {
            pixel.red > 200 && pixel.green < 60 && pixel.blue > 200
        }

        @Test("the uploaded frame shows an opaque view in front of a masked backdrop, and none of the backdrop")
        func uploadedFrameShowsCard() throws {
            let sut = makeSut()
            let window = makeWindow(maskedImage(), card())
            defer { teardown(sut, window) }

            let pixels = try uploadedFrame(sut, window)
            #expect(pixels.count(where: Self.isMagenta) == 0, "backdrop pixels")
            let inner = Self.cardFrame.insetBy(dx: 2, dy: 2)
            // Lossy WebP rings a few pixels next to the masks' black.
            #expect(Double(pixels.count(in: inner, where: Self.isGreen)) >= Double(inner.width * inner.height) * 0.99)
            #expect(pixels.count(where: Self.isBlack) > 40000)
        }

        @Test("a view rounded with cornerConfiguration shows no backdrop at its corners")
        func uploadedFrameCornerConfiguration() throws {
            guard #available(iOS 26.0, *) else { return }
            let sut = makeSut()
            let rounded = card(CGRect(x: 20, y: 60, width: 160, height: 80))
            rounded.cornerConfiguration = .corners(radius: .fixed(24))
            let window = makeWindow(maskedImage(), rounded)
            defer { teardown(sut, window) }
            try #require(rounded.layer.cornerRadius == 0)

            let pixels = try uploadedFrame(sut, window)
            #expect(pixels.count(where: Self.isMagenta) == 0, "backdrop pixels at the corners")
            #expect(pixels.count(where: Self.isGreen) > 0, "the card is cut out")
        }

        @Test("an opaque view at a fractional frame shows no backdrop at its blended edges")
        func uploadedFrameFractionalEdges() throws {
            let sut = makeSut()
            let window = makeWindow(maskedImage(), card(CGRect(x: 40.4, y: 60.6, width: 100.3, height: 80.2)))
            defer { teardown(sut, window) }

            let pixels = try uploadedFrame(sut, window)
            // A blended edge would mix in the magenta backdrop; lossy WebP only rings green a little toward red and blue.
            #expect(pixels.count(where: { $0.red > 100 && $0.blue > 100 }) == 0, "backdrop blended into the edges")
            #expect(pixels.count(where: Self.isGreen) > 7000)
        }

        @Test("text on an opaque view in front of a masked backdrop stays masked")
        func uploadedFrameMasksTextOnCard() throws {
            let sut = makeSut()
            let card = card()
            let label = UILabel(frame: CGRect(x: 10, y: 10, width: 80, height: 30))
            label.text = "Secret 42"
            label.textColor = .magenta
            card.addSubview(label)
            let window = makeWindow(maskedImage(color: .blue), card)
            defer { teardown(sut, window) }

            let pixels = try uploadedFrame(sut, window)
            #expect(pixels.count(where: Self.isMagenta) == 0, "text pixels")
            #expect(pixels.count(where: { $0.blue > 200 && $0.red < 60 && $0.green < 60 }) == 0, "backdrop pixels")
            #expect(pixels.count(where: Self.isGreen) > 3000)
        }
    }
#endif
