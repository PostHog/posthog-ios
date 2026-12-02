//
//  UIView+Util.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 21.03.24.
//

#if os(iOS)
    import Foundation
    import IOSurface
    internal import PostHogObjCExceptionSupport
    import UIKit

    extension UIView {
        func isVisible() -> Bool {
            if isHidden || alpha == 0 || frame == .zero {
                return false
            }
            return true
        }

        /// Whether this view reaches `window`'s screen. UIKit skips a hidden or fully
        /// transparent subtree, so a view under one is absent from the screenshot even though it
        /// is still attached, and a `cover` holding the whole window leaves only its own subtree
        /// on screen. One walk up the ancestry answers both, and reaching another window (or no
        /// window) answers no. `isVisible()` reads the view alone.
        func isVisibleToWindow(_ window: UIWindow, insideCover cover: UIView? = nil) -> Bool {
            var isInsideCover = cover == nil
            var view: UIView? = self
            while let current = view, current !== window {
                if current.isHidden || !current.hasRenderedOpacity {
                    return false
                }
                if current === cover {
                    isInsideCover = true
                }
                view = current.superview
            }
            return view != nil && isInsideCover
        }

        /// Whether this view and its superviews up to and including `ancestor` are all shown.
        func isVisible(upTo ancestor: UIView) -> Bool {
            var view: UIView? = self
            while let current = view {
                if current.isHidden || !current.hasRenderedOpacity {
                    return false
                }
                if current === ancestor {
                    return true
                }
                view = current.superview
            }
            return false
        }

        /// Visibility for the mask walk, stricter than `isVisible()` because anything it
        /// calls invisible is never masked while the screenshot may still draw it:
        /// - A view fading out parks its model `alpha` at 0 on the first frame of the
        ///   animation, while the presentation layer the screenshot renders is still opaque.
        /// - A zero-size view that does not clip still draws its subviews. React Native's
        ///   default `overflow: visible` produces exactly that: a 0x0 wrapper around
        ///   visible content, so its subtree still needs the walk.
        func isVisibleForMasking() -> Bool {
            if isHidden || !hasRenderedOpacity {
                return false
            }
            // An app-defined layer that's animating can't be read, so it isn't taken as collapsed.
            if frame == .zero, clipsToBounds,
               layer.readablePresentation.map(\.bounds.isEmpty) ?? (!layer.isAppDefined && bounds.isEmpty)
            {
                return false
            }
            return true
        }

        /// Whether the screenshot draws this view at all. During an opacity animation the
        /// model `alpha` sits at the destination while the presentation layer holds the
        /// in-flight value the screenshot renders, so a view fading out reads as opaque
        /// here. The model value comes first, so `presentation()` — which copies the layer —
        /// is only paid for on a view that is already transparent.
        var hasRenderedOpacity: Bool {
            if alpha > 0 {
                return true
            }
            guard let presentationOpacity = layer.readablePresentation?.opacity else {
                // An app-defined layer animating can't be read, so it counts as drawn and stays masked.
                return layer.isAppDefined
            }
            return presentationOpacity > 0
        }

        var hasRunningAnimation: Bool {
            !(layer.animationKeys()?.isEmpty ?? true)
        }

        func isNoCapture() -> Bool {
            containsAccessibilityToken("ph-no-capture")
        }

        /// Whether this view (and its subviews) is explicitly marked as non-maskable, via the
        /// `.postHogNoMask()` modifier or a `ph-no-mask` token on its `accessibilityIdentifier`
        /// or `accessibilityLabel` — the carriers React Native can reach, since it cannot apply
        /// the modifier. Unlike the sibling tokens, this one reduces masking rather than adding it.
        func isNoMask() -> Bool {
            postHogNoMask || containsAccessibilityToken("ph-no-mask")
        }

        /// `isNoMask()` and `isNoCapture()`, from one read and one scan of the accessibility identifier and label.
        func noMaskAndNoCapture() -> (noMask: Bool, noCapture: Bool) {
            var tokens = accessibilityIdentifier.map { AccessibilityTokenScan.maskingTokens(in: $0) } ?? .init()
            // read from the parent's view, as `containsAccessibilityToken` does
            if !tokens.noMask || !tokens.noCapture, let label = super.accessibilityLabel {
                let inLabel = AccessibilityTokenScan.maskingTokens(in: label)
                tokens.noMask = tokens.noMask || inLabel.noMask
                tokens.noCapture = tokens.noCapture || inLabel.noCapture
            }
            return (postHogNoMask || tokens.noMask, tokens.noCapture)
        }

        /// Whether this view is explicitly marked to be excluded from rage click detection,
        /// via the `ph-no-rageclick` token on its `accessibilityIdentifier` or `accessibilityLabel`.
        func isNoRageClick() -> Bool {
            postHogNoRageClick || containsAccessibilityToken("ph-no-rageclick")
        }

        private func containsAccessibilityToken(_ token: String) -> Bool {
            if let identifier = accessibilityIdentifier, AccessibilityTokenScan.contains(identifier, token: token) {
                return true
            }
            // read accessibilityLabel from the parent's view to skip the RCTRecursiveAccessibilityLabel on RN which is slow and may cause an endless loop
            // see https://github.com/facebook/react-native/issues/33084
            if let label = super.accessibilityLabel, AccessibilityTokenScan.contains(label, token: token) {
                return true
            }
            return false
        }

        /// Backing flag for the SwiftUI `.postHogNoRageClick()` modifier. Owner-set
        /// backed (see `PostHogFlagOwners`) so overlapping regions don't clear each
        /// other on teardown.
        var postHogNoRageClick: Bool {
            isPostHogFlagOwned(&AssociatedKeys.phNoRageClick)
        }

        func setPostHogNoRageClick(_ enabled: Bool, owner: UIView) {
            setPostHogFlag(&AssociatedKeys.phNoRageClick, enabled: enabled, owner: owner)
        }

        /// `presentationScale` is the pixels per point of a presentation-tree render, at most the screen's. drawHierarchy ignores it.
        func toImage(
            afterScreenUpdates: Bool = false,
            renderer screenshotRenderer: PostHogScreenshotRenderer = .fidelity,
            presentationScale: CGFloat? = nil
        ) -> UIImage? {
            // Controller traversal belongs on main, even for an off-main caller.
            let hasCamera = {
                (self as? UIWindow ?? self.window)?.hasCameraForReplay() ?? false
            }
            guard !(Thread.isMainThread ? hasCamera() : DispatchQueue.main.sync(execute: hasCamera)) else {
                return nil
            }

            let bounds = self.bounds
            let size = bounds.size

            if !size.hasSize() {
                return nil
            }

            // Rendering the presentation tree copies every layer in it, which can trap on an app-defined one.
            if !afterScreenUpdates, screenshotRenderer == .presentationTree, layer.containsAppDefinedLayer {
                hedgeLog("[Session Replay] Skipping snapshot: the window holds an app-defined layer the motion renderer can't copy")
                return nil
            }

            // Use native screen scale and gamut for best drawHierarchy performance.
            // Using a non-native scale can trigger internal rescaling overhead, and a bitmap in
            // another gamut makes drawHierarchy convert every pixel on the main thread.
            let nativeScale = (self as? UIWindow ?? window)?.screen.scale ?? 1
            let drawsHierarchy = afterScreenUpdates || screenshotRenderer == .fidelity
            let gamut = screenshotGamut(drawingHierarchy: drawsHierarchy)
            // render(in:) draws on the CPU, so its cost grows with the pixel count. No rounding up: a stretched render
            // maps points to pixels at a scale other than `scale`, and the masks, painted at `scale`, would miss its edge.
            let scale = drawsHierarchy ? nativeScale : min(presentationScale ?? nativeScale, nativeScale)
            let renderer = PostHogGraphicsImageRenderer(size: size, scale: scale, gamut: gamut)

            var drawn = true
            let image = autoreleasepool {
                renderer.image { context in
                    if afterScreenUpdates {
                        /// The bridge capture passes `true`: a freshly-presented native VC renders black otherwise.
                        drawn = drawHierarchy(in: bounds, afterScreenUpdates: true)
                        return
                    }
                    switch screenshotRenderer {
                    case .fidelity:
                        drawn = drawHierarchy(in: bounds, afterScreenUpdates: false)
                    case .presentationTree:
                        (layer.presentation() ?? layer).render(in: context)
                    }
                }
            }
            // drawHierarchy returns false with no frame to copy (no window scene, hidden window) and leaves the bitmap blank.
            guard drawn else {
                hedgeLog("[Session Replay] Skipping snapshot: drawHierarchy produced no image data")
                return nil
            }
            return image
        }

        func screenshotGamut(drawingHierarchy: Bool) -> UIDisplayGamut {
            guard drawingHierarchy, let screen = (self as? UIWindow ?? window)?.screen else {
                return .unspecified
            }
            return screen.traitCollection.displayGamut
        }

        // you need this because of SwiftUI otherwise the coordinates always zeroed for some reason
        func toAbsoluteRect(_ window: UIWindow?) -> CGRect {
            convert(bounds, to: window)
        }

        /// Mask geometry only. During a CA animation the model layer parks at the destination
        /// while the presentation layer holds the in-flight position the screenshot renders, so
        /// mask rects have to come from the presentation tree.
        /// `outsets` grows the rect past the bounds, for content drawn outside them.
        func toPresentationRect(_ window: UIWindow?, outsets: UIEdgeInsets = .zero) -> CGRect {
            if layer.hasAppDefinedLayerInChain {
                return layer.failingClosedWhileAnimating(convert(bounds.outset(by: outsets), to: window), in: window)
            }
            guard layer.presentation() != nil else {
                // UIView's own convert, not the layer's: it resolves a nil window to the view's.
                return convert(bounds.outset(by: outsets), to: window)
            }
            return layer.toPresentationRect(window, outsets: outsets)
        }

        /// How far past its bounds the view draws its own content: an image view that doesn't
        /// clip draws its image at the size its content mode gives it, and an unclipped layer
        /// shadow repeats that content at an offset.
        var drawnOutsets: UIEdgeInsets {
            var content = bounds
            if !clipsToBounds, let imageView = self as? UIImageView {
                content = imageView.drawnImageExtent.union(imageView.replacedImageExtent ?? .null)
            }
            return layer.drawnOutsets(of: content)
        }
    }

    /// How `toImage` draws a view that isn't captured after screen updates.
    enum PostHogScreenshotRenderer {
        /// `drawHierarchy`, at full fidelity (blur, video, Metal), for when the settle check measured little enough
        /// movement that the render server's last frame, which it shows, still matches the tree the masks measure.
        case fidelity
        /// `render(in:)` of the presentation tree, the source `toPresentationRect` measures, at the same instant, so
        /// masks agree with pixels mid-motion. Blur, video and Metal render flat, and filters and `layer.mask` are
        /// skipped: content that must stay hidden needs `postHogMask()`.
        case presentationTree
    }

    extension UIImageView {
        /// The union of the bounds and where each image the view can draw lands, in bounds
        /// coordinates. Only fill-to-bounds content modes keep the image inside the bounds.
        var drawnImageExtent: CGRect {
            switch contentMode {
            case .scaleToFill, .scaleAspectFit, .redraw:
                return bounds
            default:
                return imageSources.reduce(bounds) { $0.union(drawnRect(ofImageSized: $1.size)) }
            }
        }

        /// Every image the view is set to draw.
        var imageSources: [UIImage] {
            [image, highlightedImage].compactMap { $0 } + (animationImages ?? []) + (highlightedAnimationImages ?? [])
        }

        /// Whether an animation on the layer draws an image the view isn't set to draw, such as a transition's
        /// cached previous image.
        var animatesReplacedImage: Bool {
            layer.animatesContents(outside: imageSources.compactMap(\.cgImage))
        }

        /// Where an image replaced since the last commit lands, in bounds coordinates: the presentation layer still
        /// holds it, and the default capture draws it. Measured on the presented layer, whose bounds, gravity and
        /// contents rect place it. A gravity that scales the contents to the bounds keeps them inside (nil). Otherwise
        /// the layer may draw them rotated or flipped (an EXIF orientation), which the public API doesn't expose, so
        /// the measured extent grows by the contents' longest drawn side: a turned copy anchored by the same gravity
        /// can't land further out. Contents whose size can't be read reach arbitrarily far. Nil when nothing was
        /// replaced.
        var replacedImageExtent: CGRect? {
            // An app-defined layer's presentation can't be read, and an animation can draw an image the view no longer
            // holds, so an image replaced since the last commit can't be measured.
            if layer.isAppDefined || animatesReplacedImage {
                let gravity = layer.contentsGravity
                if gravity == .resize || gravity == .resizeAspect {
                    return nil
                }
                return bounds.insetBy(dx: -Self.unmeasuredImageReach, dy: -Self.unmeasuredImageReach)
            }
            guard let presented = layer.readablePresentation, let contents = presented.contents,
                  layer.contents.map({ $0 as AnyObject !== contents as AnyObject }) ?? true
            else { return nil }
            let gravity = presented.contentsGravity
            if gravity == .resize || gravity == .resizeAspect {
                return nil
            }
            let presentedBounds = presented.bounds
            let extent: CGRect
            if let size = CALayer.contentsSize(presented, contents: contents) {
                let drawn = CALayer.drawnSize(of: size, gravity: gravity, in: presentedBounds)
                let turned = CALayer.drawnSize(of: CGSize(width: size.height, height: size.width), gravity: gravity, in: presentedBounds)
                let reach = max(drawn.width, drawn.height, turned.width, turned.height)
                extent = presentedBounds.insetBy(dx: -max(0, drawn.width - presentedBounds.width) - reach,
                                                 dy: -max(0, drawn.height - presentedBounds.height) - reach)
            } else {
                extent = presentedBounds.insetBy(dx: -Self.unmeasuredImageReach, dy: -Self.unmeasuredImageReach)
            }
            return bounds.outset(by: CALayer.outsets(of: extent, past: presentedBounds))
        }

        private static let unmeasuredImageReach: CGFloat = 100_000

        private func drawnRect(ofImageSized imageSize: CGSize) -> CGRect {
            var size = imageSize
            if contentMode == .scaleAspectFill, imageSize.width > 0, imageSize.height > 0 {
                let scale = max(bounds.width / imageSize.width, bounds.height / imageSize.height)
                size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
            }

            let originX: CGFloat
            switch contentMode {
            case .left, .topLeft, .bottomLeft: originX = 0
            case .right, .topRight, .bottomRight: originX = bounds.width - size.width
            default: originX = (bounds.width - size.width) / 2
            }
            let originY: CGFloat
            switch contentMode {
            case .top, .topLeft, .topRight: originY = 0
            case .bottom, .bottomLeft, .bottomRight: originY = bounds.height - size.height
            default: originY = (bounds.height - size.height) / 2
            }
            return CGRect(x: bounds.minX + originX, y: bounds.minY + originY, width: size.width, height: size.height)
        }
    }

    extension CGRect {
        func outset(by outsets: UIEdgeInsets) -> CGRect {
            inset(by: UIEdgeInsets(top: -outsets.top, left: -outsets.left, bottom: -outsets.bottom, right: -outsets.right))
        }
    }

    extension UIWindow {
        /// CameraUI layers on iOS 26 can trap in init(layer:) when Core Animation copies
        /// them. Skip the frame before either masking or rendering reads presentation layers.
        /// Call on main; inspecting controllers does not copy the camera's layer tree.
        func hasCameraForReplay() -> Bool {
            func containsCamera(_ controller: UIViewController) -> Bool {
                if let picker = controller as? UIImagePickerController,
                   picker.sourceType == .camera,
                   picker.viewIfLoaded?.window === self
                {
                    return true
                }
                if let presented = controller.presentedViewController, containsCamera(presented) {
                    return true
                }
                return controller.children.contains(where: containsCamera)
            }
            return rootViewController.map(containsCamera) ?? false
        }

        /// Whether a capture has to skip this window: reading its presentation tree would raise. See
        /// `CALayer.hasUnreadablePresentation`. The next capture tries again. Call on main, after any commit the
        /// reads that follow depend on: a presentation applies only committed animations.
        func hasUnreadablePresentationForReplay() -> Bool {
            guard layer.hasUnreadablePresentation else { return false }
            hedgeLog("Skipping a capture: Core Animation raises reading an animation in the window")
            return true
        }
    }

    extension CALayer {
        private static let sublayersGetter = #selector(getter: CALayer.sublayers)
        private static let contentsGravityGetter = #selector(getter: CALayer.contentsGravity)
        private static let minificationFilterGetter = #selector(getter: CALayer.minificationFilter)
        private static let magnificationFilterGetter = #selector(getter: CALayer.magnificationFilter)

        // These read the NSString CALayer returns, without bridging it to a Swift String.
        var contentsGravityName: NSString? { string(Self.contentsGravityGetter) }
        var minificationFilterName: NSString? { string(Self.minificationFilterGetter) }
        var magnificationFilterName: NSString? { string(Self.magnificationFilterGetter) }

        private func string(_ getter: Selector) -> NSString? {
            guard let object = perform(getter)?.takeUnretainedValue() else { return nil }
            return unsafeDowncast(object, to: NSString.self)
        }

        /// Calls `body` with each sublayer, read through the public getter without bridging the array to a Swift
        /// Array. The getter returns the layer's live array, so the walk runs on a copy that holds each sublayer:
        /// `body` may add or remove sublayers.
        func forEachSublayer(_ body: (CALayer) -> Void) {
            guard let sublayers = perform(Self.sublayersGetter)?.takeUnretainedValue(),
                  let array = CFArrayCreateCopy(nil, unsafeBitCast(sublayers, to: CFArray.self))
            else { return }
            for index in 0 ..< CFArrayGetCount(array) {
                body(Unmanaged<CALayer>.fromOpaque(CFArrayGetValueAtIndex(array, index)!).takeUnretainedValue())
            }
        }

        func toPresentationRect(_ window: UIWindow?, outsets: UIEdgeInsets = .zero) -> CGRect {
            if hasAppDefinedLayerInChain {
                return failingClosedWhileAnimating(convert(bounds.outset(by: outsets), to: window?.layer), in: window)
            }
            guard let presentationLayer = presentation() else {
                return convert(bounds.outset(by: outsets), to: window?.layer)
            }
            return presentationLayer.convert(
                presentationLayer.bounds.outset(by: outsets),
                to: window?.layer.presentation() ?? window?.layer
            )
        }

        /// Whether the app defines this layer's class. `presentation()` copies a layer through its class's
        /// `init(layer:)`, which traps for a Swift subclass that declares its own initializer but not that one. The
        /// runtime can't tell that subclass from one that implements it, so every class whose `initWithLayer:` comes
        /// from neither CALayer nor a system image counts.
        var isAppDefined: Bool {
            Self.isAppDefined(type(of: self))
        }

        /// The layer as the screen shows it, read without copying an app-defined layer: `presentation()` for a system
        /// layer (nil before its first commit), the model for an app-defined one while nothing animates it, and nil
        /// while something does. Callers treat an unreadable app-defined layer as drawn, so it stays masked.
        var readablePresentation: CALayer? {
            guard isAppDefined else { return presentation() }
            return animationKeys() == nil ? self : nil
        }

        /// Whether this layer or an ancestor is app-defined. Converting a presentation copies every ancestor's.
        var hasAppDefinedLayerInChain: Bool {
            if let memo = ChainMemo.current {
                return memo.appDefinedInChain(self)
            }
            #if TESTING
                Self.chainStepsForTesting += 1
            #endif
            return isAppDefined || superlayer?.hasAppDefinedLayerInChain == true
        }

        /// Whether this layer or a sublayer, at any depth, is app-defined. Rendering a presentation copies them all.
        var containsAppDefinedLayer: Bool {
            isAppDefined || mask?.containsAppDefinedLayer == true || sublayers?.contains(where: \.containsAppDefinedLayer) == true
        }

        /// Whether reading this layer's presentation raises. Core Animation raises an Objective-C exception, which
        /// Swift can't catch, when it interpolates an animation whose values it can't mix, such as an NSNumber and a
        /// boxed CGPoint, and it raises again on every read while that animation runs. Every layer is probed, since
        /// `animationKeys()` misses an animation added without a key and one removed but not yet committed. An
        /// app-defined layer is skipped: replay doesn't read its presentation.
        var hasUnreadableOwnPresentation: Bool {
            !isAppDefined && !PHLayerSafeAccess.canReadPresentation(of: self)
        }

        /// Whether reading the presentation of this layer or a sublayer, at any depth, raises. Rendering the
        /// presentation tree or converting through it reads each one, so a frame that would is skipped instead.
        var hasUnreadablePresentation: Bool {
            hasUnreadableOwnPresentation || mask?.hasUnreadablePresentation == true
                || sublayers?.contains(where: \.hasUnreadablePresentation) == true
        }

        /// `modelRect` for a layer in an app-defined chain, whose presentation can't be read. The model matches the
        /// screen only while nothing in the chain animates; while something does, the mask covers the whole window.
        func failingClosedWhileAnimating(_ modelRect: CGRect, in window: UIWindow?) -> CGRect {
            hasAnimationInChain ? modelRect.union(window?.bounds ?? modelRect) : modelRect
        }

        /// Whether an animation on this layer draws contents other than `known`, read off the animations without
        /// copying the layer: a `CATransition` draws the cached previous contents, and a `contents` animation draws
        /// its values, or the previous contents when it has no `fromValue`.
        func animatesContents(outside known: @autoclosure () -> [AnyObject]) -> Bool {
            guard let keys = animationKeys() else { return false }
            let knownIDs = Set(known().map(ObjectIdentifier.init))
            func isKnown(_ value: Any) -> Bool {
                knownIDs.contains(ObjectIdentifier(value as AnyObject))
            }
            return keys.contains { key in
                switch animation(forKey: key) {
                case is CATransition:
                    return true
                case let keyframes as CAKeyframeAnimation where keyframes.keyPath == "contents":
                    return !(keyframes.values ?? []).allSatisfy(isKnown)
                case let basic as CABasicAnimation where basic.keyPath == "contents":
                    guard let from = basic.fromValue else { return true }
                    return ![from, basic.toValue, basic.byValue].compactMap { $0 }.allSatisfy(isKnown)
                default:
                    return false
                }
            } == true
        }

        /// Whether this layer or an ancestor has an animation, so the model may not match the screen.
        var hasAnimationInChain: Bool {
            if let memo = ChainMemo.current {
                return memo.animationInChain(self)
            }
            return animationKeys() != nil || superlayer?.hasAnimationInChain == true
        }

        /// Answers the chain questions once per layer for the duration of `body`, so a walk that measures many regions
        /// under the same ancestors pays for each ancestor once rather than once per region. The tree must not change
        /// inside `body`: the memo ends with it, so the next walk reads layers and animations afresh. Off the main
        /// thread, or nested, `body` runs unmemoized.
        static func memoizingChains<T>(_ body: () -> T) -> T {
            guard Thread.isMainThread, ChainMemo.active == nil else {
                return body()
            }
            ChainMemo.active = ChainMemo()
            defer { ChainMemo.active = nil }
            return body()
        }

        #if TESTING
            /// Layers `hasAppDefinedLayerInChain` has classified, memoized or not.
            static var chainStepsForTesting = 0
        #endif

        private final class ChainMemo {
            /// Main thread only; read through `current`.
            static var active: ChainMemo?

            static var current: ChainMemo? {
                Thread.isMainThread ? active : nil
            }

            // Values retain their layer so an identifier can't be reused by a new layer inside the scope.
            private var appDefined: [ObjectIdentifier: (layer: CALayer, inChain: Bool)] = [:]
            private var animating: [ObjectIdentifier: (layer: CALayer, inChain: Bool)] = [:]

            func appDefinedInChain(_ layer: CALayer) -> Bool {
                Self.inChain(layer, &appDefined) {
                    #if TESTING
                        CALayer.chainStepsForTesting += 1
                    #endif
                    return $0.isAppDefined
                }
            }

            func animationInChain(_ layer: CALayer) -> Bool {
                Self.inChain(layer, &animating) { $0.animationKeys() != nil }
            }

            private static func inChain(_ layer: CALayer, _ cache: inout [ObjectIdentifier: (layer: CALayer, inChain: Bool)],
                                        _ holds: (CALayer) -> Bool) -> Bool
            {
                let key = ObjectIdentifier(layer)
                if let cached = cache[key] {
                    return cached.inChain
                }
                let inChain = holds(layer) || layer.superlayer.map { inChain($0, &cache, holds) } == true
                cache[key] = (layer, inChain)
                return inChain
            }
        }

        static func isAppDefined(_ cls: AnyClass) -> Bool {
            let key = ObjectIdentifier(cls)
            guard Thread.isMainThread else {
                return lockedIsAppDefined(cls, key)
            }
            if let cached = mainAppDefinedClasses[key] {
                return cached
            }
            let appDefined = lockedIsAppDefined(cls, key)
            mainAppDefinedClasses[key] = appDefined
            return appDefined
        }

        /// Main-thread copy of `appDefinedClasses`, read without the lock.
        private static var mainAppDefinedClasses: [ObjectIdentifier: Bool] = [:]

        private static func lockedIsAppDefined(_ cls: AnyClass, _ key: ObjectIdentifier) -> Bool {
            appDefinedLock.lock()
            defer { appDefinedLock.unlock() }
            if let cached = appDefinedClasses[key] {
                return cached
            }
            let appDefined = !hasSystemInitWithLayer(cls)
            appDefinedClasses[key] = appDefined
            return appDefined
        }

        private static let appDefinedLock = NSLock()
        private static var appDefinedClasses: [ObjectIdentifier: Bool] = [:]

        private static func hasSystemInitWithLayer(_ cls: AnyClass) -> Bool {
            let selector = NSSelectorFromString("initWithLayer:")
            let implementation = class_getMethodImplementation(cls, selector)
            if implementation == class_getMethodImplementation(CALayer.self, selector) {
                return true
            }
            var info = Dl_info()
            guard let implementation, dladdr(unsafeBitCast(implementation, to: UnsafeRawPointer.self), &info) != 0,
                  let image = info.dli_fname
            else {
                return false
            }
            let path = String(cString: image)
            return path.contains("/System/Library/") || path.contains("/usr/lib/")
        }

        /// The size `contents` draws at before gravity places it, in points. Nil for contents the layer draws itself.
        static func contentsSize(_ layer: CALayer, contents: Any) -> CGSize? {
            let object = contents as AnyObject
            let typeID = CFGetTypeID(object)
            let pixels: CGSize
            if typeID == CGImage.typeID {
                let image = object as! CGImage
                pixels = CGSize(width: image.width, height: image.height)
            } else if typeID == IOSurfaceGetTypeID() {
                let surface = object as! IOSurfaceRef
                pixels = CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
            } else {
                return nil
            }
            let scale = layer.contentsScale > 0 ? layer.contentsScale : 1
            return CGSize(width: pixels.width / scale * layer.contentsRect.width, height: pixels.height / scale * layer.contentsRect.height)
        }

        /// The size contents of `size` draw at under a `gravity` that doesn't scale them to `bounds`.
        static func drawnSize(of size: CGSize, gravity: CALayerContentsGravity, in bounds: CGRect) -> CGSize {
            guard gravity == .resizeAspectFill, size.width > 0, size.height > 0 else { return size }
            let fill = max(bounds.width / size.width, bounds.height / size.height)
            return CGSize(width: size.width * fill, height: size.height * fill)
        }

        fileprivate static func outsets(of drawn: CGRect, past bounds: CGRect) -> UIEdgeInsets {
            UIEdgeInsets(
                top: max(0, bounds.minY - drawn.minY),
                left: max(0, bounds.minX - drawn.minX),
                bottom: max(0, drawn.maxY - bounds.maxY),
                right: max(0, drawn.maxX - bounds.maxX)
            )
        }

        /// How far past `bounds` the layer draws, given `content`, the extent of its own drawing
        /// in bounds coordinates. A shadow without a `shadowPath` repeats the content's shape,
        /// text included, so it counts; `masksToBounds` clips the shadow away.
        /// Either the model's shadow or the presentation's can be drawn (the GPU capture copies the
        /// presentation's, mid-animation or before a commit), so the larger of the two counts. An app-defined layer's
        /// presentation isn't copied: while one animates, its mask already spans the window.
        func drawnOutsets(of content: CGRect) -> UIEdgeInsets {
            let clips = masksToBounds
            let modelOutsets = Self.outsets(of: self, content: content, clips: clips)
            guard let presented = readablePresentation else { return modelOutsets }
            let presentedOutsets = Self.outsets(of: presented, content: presented.bounds.outset(by: Self.outsets(of: content, past: bounds)),
                                                clips: clips && presented.masksToBounds)
            return UIEdgeInsets(top: max(modelOutsets.top, presentedOutsets.top), left: max(modelOutsets.left, presentedOutsets.left),
                                bottom: max(modelOutsets.bottom, presentedOutsets.bottom), right: max(modelOutsets.right, presentedOutsets.right))
        }

        private static func outsets(of layer: CALayer, content: CGRect, clips: Bool) -> UIEdgeInsets {
            var drawn = content
            if !clips, layer.shadowOpacity > 0, layer.shadowColor != nil, layer.shadowPath == nil {
                // Pad by twice the blur radius so the shadow's soft edge is covered too.
                let blur = layer.shadowRadius * 2
                drawn = drawn.union(
                    content.offsetBy(dx: layer.shadowOffset.width, dy: layer.shadowOffset.height).insetBy(dx: -blur, dy: -blur)
                )
            }
            return outsets(of: drawn, past: layer.bounds)
        }

        /// Backing flag for the SwiftUI `.postHogNoRageClick()` modifier on layer-backed
        /// views. Owner-set backed, same as the UIView flag.
        var postHogNoRageClick: Bool {
            isPostHogFlagOwned(&AssociatedKeys.phNoRageClick)
        }

        func setPostHogNoRageClick(_ enabled: Bool, owner: UIView) {
            setPostHogFlag(&AssociatedKeys.phNoRageClick, enabled: enabled, owner: owner)
        }
    }

    /// Case-insensitive token search that answers exactly like `String.range(of:options: .caseInsensitive)`
    /// for a lowercase ASCII token, without Foundation's slow case folding in the common case. It scans the
    /// string's UTF-8 storage, or one UTF-16 copy of a bridged non-ASCII `NSString`, and asks Foundation only
    /// when a scalar that folds to ASCII is present (Kelvin sign, long s, sharp s, ...) or a non-ASCII string has a hit.
    enum AccessibilityTokenScan {
        /// `token` must be lowercase ASCII.
        static func contains(_ string: String, token: String) -> Bool {
            if let answer = string.utf8.withContiguousStorageIfAvailable({ contains($0, in: string, token: token) }) {
                return answer
            }
            // Bridged non-ASCII NSStrings: one bulk UTF-16 copy is cheaper than transcoding to UTF-8. String.utf16 has no
            // contiguous storage here and copies one unit per call, so the copy goes through NSString.
            let bridged = string as NSString
            let length = bridged.length
            guard length > 0 else { return false }
            return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: length) { units in
                bridged.getCharacters(units.baseAddress!, range: NSRange(location: 0, length: length))
                return contains(UnsafeBufferPointer(units), in: string, token: token)
            }
        }

        /// Whether Foundation's case-insensitive search can fold this non-ASCII scalar to ASCII letters.
        static func foldsToASCII(_ value: UInt32) -> Bool {
            switch value {
            case 0xDF, 0x130, 0x131, 0x149, 0x17F, 0x1F0, 0x1E96 ... 0x1E9A, 0x1E9E, 0x212A, 0xFB00 ... 0xFB06:
                return true
            default:
                return false
            }
        }

        /// Whether a string holds `ph-no-mask` and `ph-no-capture`, each as `contains` answers it.
        struct MaskingTokens: Equatable {
            var noMask = false
            var noCapture = false
        }

        /// `contains` for both masking tokens, in one scan for their shared prefix.
        static func maskingTokens(in string: String) -> MaskingTokens {
            if let answer = string.utf8.withContiguousStorageIfAvailable({ maskingTokens($0, in: string) }) {
                return answer
            }
            let scan = { (units: UnsafeBufferPointer<UInt16>) in maskingTokens(units, in: string) }
            return string.utf16.withContiguousStorageIfAvailable(scan) ?? Array(string.utf16).withUnsafeBufferPointer(scan)
        }

        private static func maskingTokens<Unit: FixedWidthInteger & UnsignedInteger>(
            _ units: UnsafeBufferPointer<Unit>, in string: String
        ) -> MaskingTokens {
            guard let firstNonASCII = units.firstIndex(where: { $0 >= 0x80 }) else {
                return asciiMaskingTokens(units)
            }
            // As in `contains`, per token: Foundation answers a hit, or any string that may fold.
            let mayFold = Unit.bitWidth == 16
                ? units[firstNonASCII...].contains { foldsToASCII(UInt32($0)) }
                : string.unicodeScalars.contains { foldsToASCII($0.value) }
            var tokens = mayFold ? MaskingTokens(noMask: true, noCapture: true) : asciiMaskingTokens(units)
            if tokens.noMask { tokens.noMask = string.range(of: "ph-no-mask", options: .caseInsensitive) != nil }
            if tokens.noCapture { tokens.noCapture = string.range(of: "ph-no-capture", options: .caseInsensitive) != nil }
            return tokens
        }

        private static func asciiMaskingTokens<Unit: FixedWidthInteger & UnsignedInteger>(_ units: UnsafeBufferPointer<Unit>) -> MaskingTokens {
            var tokens = MaskingTokens()
            let prefixLength = 6 // "ph-no-"
            let shortest = prefixLength + 4 // "mask"
            guard units.count >= shortest else { return tokens }
            for start in 0 ... units.count - shortest where asciiHas(units, "ph-no-", at: start) {
                let suffix = start + prefixLength
                if !tokens.noMask, asciiHas(units, "mask", at: suffix) { tokens.noMask = true }
                if !tokens.noCapture, asciiHas(units, "capture", at: suffix) { tokens.noCapture = true }
                if tokens.noMask, tokens.noCapture { break }
            }
            return tokens
        }

        /// Whether `needle`, lowercase ASCII, sits at `start`, ignoring ASCII case.
        private static func asciiHas<Unit: FixedWidthInteger & UnsignedInteger>(
            _ units: UnsafeBufferPointer<Unit>, _ needle: StaticString, at start: Int
        ) -> Bool {
            needle.withUTF8Buffer { needle in
                guard start + needle.count <= units.count else { return false }
                for index in 0 ..< needle.count where lowercased(units[start + index]) != Unit(needle[index]) {
                    return false
                }
                return true
            }
        }

        private static func contains<Unit: FixedWidthInteger & UnsignedInteger>(
            _ units: UnsafeBufferPointer<Unit>, in string: String, token: String
        ) -> Bool {
            guard let firstNonASCII = units.firstIndex(where: { $0 >= 0x80 }) else {
                return asciiContains(units, token: token)
            }
            // Only Foundation can answer when a scalar folds to ASCII, or when a combining mark could split a hit.
            let mayFold = Unit.bitWidth == 16
                ? units[firstNonASCII...].contains { foldsToASCII(UInt32($0)) }
                : string.unicodeScalars.contains { foldsToASCII($0.value) }
            guard mayFold || asciiContains(units, token: token) else { return false }
            return string.range(of: token, options: .caseInsensitive) != nil
        }

        private static func asciiContains<Unit: FixedWidthInteger & UnsignedInteger>(
            _ units: UnsafeBufferPointer<Unit>, token: String
        ) -> Bool {
            var token = token
            return token.withUTF8 { needle in
                let last = units.count - needle.count
                guard last >= 0 else { return false }
                for start in 0 ... last {
                    var index = 0
                    while index < needle.count, lowercased(units[start + index]) == Unit(needle[index]) {
                        index += 1
                    }
                    if index == needle.count {
                        return true
                    }
                }
                return false
            }
        }

        private static func lowercased<Unit: FixedWidthInteger & UnsignedInteger>(_ unit: Unit) -> Unit {
            unit >= 0x41 && unit <= 0x5A ? unit | 0x20 : unit
        }
    }
#endif
