//
//  PostHogPresentationCover.swift
//  PostHog
//

#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    import UIKit

    /// A presented view controller can hide everything behind it while that content stays
    /// attached to the window — SwiftUI's `fullScreenCover` does this on newer OS versions,
    /// where UIKit no longer takes the presenter's view out of the hierarchy. Redaction rects
    /// collected from the covered content would then be painted over the cover's own pixels,
    /// so the capture path asks here which view, if any, holds the whole window.
    enum PostHogPresentationCover {
        /// The frontmost presented view that covers `window` completely and opaquely, or nil
        /// when content behind the presentation still shows. Only a cover that spans the whole
        /// window qualifies, so a sheet, a partial cover, or a transition still on its way in
        /// keeps everything behind it masked — the check fails closed.
        ///
        /// A cover that isn't placed (see `isPlaced`) measures as almost infinite, wherever it's drawn, so it isn't one either.
        /// A caller that leaves out what a cover hides fails closed the other way: it passes `countsUnplaced`.
        static func frontmostFullWindowCover(in window: UIWindow, countsUnplaced: Bool = false) -> UIView? {
            var cover: UIView?
            var controller = window.rootViewController
            while let presented = controller?.presentedViewController {
                // A deeper presentation sits in front, so it wins over the one before it.
                cover = fullWindowCoverView(presented, in: window, countsUnplaced: countsUnplaced) ?? cover
                controller = presented
            }
            return cover
        }

        /// Presented views that can't be checked as covers, because an app-defined layer in their chain is animating.
        /// Any of them may hide the window, so a capture that leaves one out can't draw what's behind it instead.
        static func unreadablePresentedViews(in window: UIWindow) -> [UIView] {
            var views: [UIView] = []
            var controller = window.rootViewController
            while let presented = controller?.presentedViewController {
                if let view = presented.viewIfLoaded, view.layer.hasAppDefinedLayerInChain, view.layer.hasAnimationInChain {
                    views.append(view)
                }
                controller = presented
            }
            return views
        }

        private static func fullWindowCoverView(_ controller: UIViewController, in window: UIWindow, countsUnplaced: Bool) -> UIView? {
            guard
                let view = controller.viewIfLoaded,
                hasOpaqueBackground(view),
                hasUnobstructedCoverage(view, in: window, countsUnplaced: countsUnplaced),
                view.convert(view.bounds, to: window).contains(window.bounds),
                view.toPresentationRect(window).contains(window.bounds)
            else {
                return nil
            }
            return view
        }

        private static func hasUnobstructedCoverage(_ view: UIView, in window: UIWindow, countsUnplaced: Bool) -> Bool {
            // Under an app-defined layer the presentation can't be converted without copying it. The model matches the
            // screen only while nothing in the chain animates; while something does, it's no cover.
            let readsModel = view.layer.hasAppDefinedLayerInChain
            if readsModel, view.layer.hasAnimationInChain {
                return false
            }
            var current = view
            while true {
                let layer = current.layer
                let shown = readsModel ? layer : layer.presentation() ?? layer
                guard isUnmodifiedRectangle(layer, in: window.layer),
                      readsModel || isUnmodifiedRectangle(shown, in: window.layer.presentation() ?? window.layer),
                      countsUnplaced || current === window || isPlaced(shown)
                else {
                    return false
                }
                if current === window { return true }
                guard let parent = current.superview, drawsLast(current, in: parent) else { return false }
                current = parent
            }
        }

        /// False when a NaN in `layer`'s geometry leaves where it's drawn unknown. A NaN scale or rotation is no
        /// `isUnmodifiedRectangle`.
        private static func isPlaced(_ layer: CALayer) -> Bool {
            layer.hasPlace && !layer.anchorPoint.isNaN && !layer.transform.m41.isNaN && !layer.transform.m42.isNaN
        }

        // Check both trees: destination values can already be opaque/rectangular while the
        // rendered cover still exposes the presenter. Unknown shapes keep the masks behind them.
        static func isUnmodifiedRectangle(_ layer: CALayer, in windowLayer: CALayer) -> Bool {
            guard !layer.isHidden, layer.opacity >= 1,
                  layer.cornerRadius == 0, layer.mask == nil,
                  CATransform3DIsAffine(layer.transform),
                  CATransform3DIsIdentity(layer.sublayerTransform)
            else {
                return false
            }
            let transform = CATransform3DGetAffineTransform(layer.transform)
            guard transform.a > 0, transform.d > 0, transform.b == 0, transform.c == 0 else {
                return false
            }
            return !layer.masksToBounds || layer.convert(layer.bounds, to: windowLayer).contains(windowLayer.bounds)
        }

        /// Whether `view` is the last of its siblings to be drawn. Subview order alone does not
        /// settle that: sibling layers composite by `zPosition` and fall back to that order only
        /// when the values tie. Raising `zPosition` is how an app keeps a banner above the
        /// presentations made after it — the very case the caller exists to catch — so a sibling
        /// sitting earlier in the array still wins when its `zPosition` is higher.
        private static func drawsLast(_ view: UIView, in parent: UIView) -> Bool {
            let viewPosition = view.layer.zPosition
            let renderedViewPosition = view.layer.readablePresentation?.zPosition ?? viewPosition
            var isAfterView = false
            for sibling in parent.subviews {
                if sibling === view {
                    isAfterView = true
                    continue
                }
                // A sibling that paints nothing leaves the cover's own pixels on screen, so it
                // cannot obstruct it. An overlay host parked in the window between uses is
                // exactly that, and it often carries the raised `zPosition` handled below.
                if drawsNothing(sibling) {
                    continue
                }
                let position = sibling.layer.zPosition
                if position > viewPosition || (position == viewPosition && isAfterView) {
                    return false
                }
                // Model order can already hide a sibling that is still rendered above the cover. An app-defined sibling
                // that's animating can't be read, so it may be.
                let rendered = sibling.layer.readablePresentation
                if rendered == nil, sibling.layer.isAppDefined {
                    return false
                }
                let renderedPosition = rendered?.zPosition ?? position
                if renderedPosition > renderedViewPosition || (renderedPosition == renderedViewPosition && isAfterView) {
                    return false
                }
            }
            // False also when `view` is no subview of `parent`, which no caller should reach.
            return isAfterView
        }

        /// Whether `view` and its subtree paint nothing at all. Both trees again, and this one
        /// decides to *drop* masks, so only a view the model and the rendered layer agree on
        /// counts: a flag parked at its destination while the render server still shows the
        /// view keeps everything behind the presentation masked.
        private static func drawsNothing(_ view: UIView) -> Bool {
            // An app-defined layer that's animating can't be read, so it isn't taken as hidden.
            if view.isHidden, view.layer.readablePresentation?.isHidden ?? !view.layer.isAppDefined {
                return true
            }
            return !view.hasRenderedOpacity
        }

        /// Whether `view`'s background is opaque both in the model and as rendered: a cover fading in doesn't hide what's
        /// behind it yet. UIKit stores the layer's color resolved for the view's current traits.
        static func hasOpaqueBackground(_ view: UIView) -> Bool {
            let layer = view.layer
            // Presentation style and isOpaque are not proof of the pixels currently painted.
            return (layer.backgroundColor?.alpha ?? 0) >= 1 &&
                ((layer.readablePresentation ?? layer).backgroundColor?.alpha ?? 0) >= 1
        }
    }
#endif
