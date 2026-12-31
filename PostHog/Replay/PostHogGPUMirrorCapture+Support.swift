#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import IOSurface
    import Metal
    import QuartzCore
    import UIKit

    extension PostHogGPUMirrorCapture {
        enum MaterializeResult {
            case ready
            /// A background drain ran since `freeze`, so the frame is skipped without making layers or falling back.
            case drained
            case failed
        }

        private enum FrameStage {
            case built, preparing, prepared, drained, materialized, encoding, encoded, released
        }

        /// One mirrored tree: `CALayer` commits and teardowns stay on main while backing-store copying and
        /// `CARenderer.render()` run on `encodeQueue`. Out-of-order steps are no-ops and `release` is idempotent.
        final class Frame {
            private let target: Target
            var scale: CGFloat { target.scale }
            /// The mirror's nodes until they're made into layers on main, or `release`.
            private var rootNode: MirrorNode?
            private var backingStoreNodes: [MirrorNode]
            /// Token of the attachment on `target.wrapper` once materialized, until `release`.
            private var attachmentToken: UInt64?
            /// `encodeGeneration` when `freeze` ran; if a background drain moves it before `materializeIfNeeded`, the
            /// frame is skipped without making layers.
            private var freezeGeneration = 0
            /// Main-thread callbacks waiting for off-main backing-store copying to finish.
            private var onPrepared: [() -> Void] = []
            /// Source layers whose whole subtree the mirror left out (hidden, transparent, clipped away, far off
            /// screen, or an app class an animation moves). Nothing under them reaches this frame's pixels, so the
            /// mask walk can skip them.
            /// Emptied by `freeze`, since the walk runs before it.
            private(set) var culledLayers: Set<ObjectIdentifier>
            /// Views whose layers this frame also draws through a portal. The mask walk visits each again, ignoring
            /// `culledLayers`: culling describes where the source sits, not where the portal shows it.
            /// Emptied by `freeze`.
            private(set) var portalSources: [PostHogPortalSource]
            /// Every copy in the mirror, by source, for masking them in place. Emptied by `freeze`.
            private(set) var copies: PostHogInlineMask.CopyMap
            /// The window layer's `containsAppDefinedLayer` when the walk ran.
            let containsAppDefinedLayer: Bool
            /// Whether a layer is drawn from its model while the window shows a `ph-no-capture` view or a `postHogMask()`.
            /// Either can mask content that isn't under it, and only one of the two may be drawn away from where it's
            /// presented, so the whole frame is masked.
            let masksWholeFrame: Bool
            /// nil when `build` had no `maskableLayerClass`. It and `viewRecords`, the views the walk met, hold live layers
            /// and views, so they're let go on main, by `releaseMaskWalkRecords`, `freeze` or `release`.
            private(set) var layerCandidates: PostHogReplayIntegration.LayerCandidates?
            private(set) var viewRecords: [PostHogReplayIntegration.ViewRecord]?
            /// The window's copy, whose bounds are window coordinates; nil after `freeze`.
            var rootCopy: MirrorNode? { stageLock.withLock { stage == .built ? rootNode : nil } }
            /// Guards `stage` and handoff fields; never held across `target.renderLock` or callbacks.
            private let stageLock = NSLock()
            private var stage = FrameStage.built

            #if TESTING
                private let madeForTesting: (CALayer) -> Void
            #endif

            init(target: Target, root: MirrorNode, walk: Walk, madeForTesting: @escaping (CALayer) -> Void) {
                self.target = target
                rootNode = root
                backingStoreNodes = walk.backingStoreNodes
                #if TESTING
                    self.madeForTesting = madeForTesting
                #endif
                culledLayers = walk.culled
                portalSources = walk.portalSources.map { drawn in
                    var source = drawn.source
                    source.hasInPlaceCopies = walk.copies.sources(in: drawn.copies).allSatisfy(walk.copies.hasInPlaceCopy)
                    return source
                }
                copies = walk.copies
                containsAppDefinedLayer = walk.containsAppDefinedLayer
                // A portal draws its source even when a parent of the source is hidden.
                masksWholeFrame = walk.hasLayerDrawnFromModel
                    && ([walk.root] + walk.portalSources.map(\.source.view.layer)).contains(where: PostHogGPUMirrorCapture.holdsMaskingView)
                layerCandidates = walk.maskableLayerClass == nil ? nil : walk.candidates.table
                viewRecords = walk.candidates.views
            }

            /// Main thread.
            func releaseMaskWalkRecords() {
                (layerCandidates, viewRecords) = (nil, nil)
            }

            /// Main thread, after the mask walk and in the same turn as `build`. Seals the frame: its nodes hold the values
            /// the walk read, so host changes after this don't reach it. Any live `CABackingStore`s still on the tree are
            /// copied into immutable `CGImage`s off-main in `prepareBackingStores` on `encodeQueue` (via
            /// `BackingStoreCopyWorker`) before turn 2 materializes the layers on main; a host redraw before then still
            /// reaches the frame because a backing store swaps its buffers in place, so the mask walk pins the backing
            /// store of a copy it covers only in part. An `IOSurface` the host writes in place before the render also
            /// reaches the frame.
            func freeze() {
                dispatchPrecondition(condition: .onQueue(.main))
                let freezeResult: (nodes: [MirrorNode], generation: Int)? = stageLock.withLock {
                    guard stage == .built else { return nil }
                    let root = rootNode
                    let nodes = backingStoreNodes.filter { $0.hasLiveBackingStore && ($0.superlayer != nil || $0 === root) }
                    backingStoreNodes = []
                    let generation = PostHogGPUMirrorCapture.encodeGeneration
                    freezeGeneration = generation
                    stage = nodes.isEmpty ? .prepared : .preparing
                    return (nodes, generation)
                }
                guard let (nodesToPrepare, generation) = freezeResult else { return }
                releaseMaskWalkRecords()
                copies.dropSources()
                portalSources = []
                // They hold no layers now, so they're freed off main.
                let retired = (copies, culledLayers)
                copies = .init()
                culledLayers = []
                PostHogGPUMirrorCapture.encodeQueue.async { [self] in
                    if !nodesToPrepare.isEmpty {
                        prepareBackingStores(nodesToPrepare, ifStillAt: generation)
                    }
                    withExtendedLifetime(retired) {}
                }
            }

            /// `encodeQueue`. Copies live `CABackingStore`s into `CGImage`s on the dedicated non-exiting copy pthread
            /// without committing any `CATransaction`.
            private func prepareBackingStores(_ nodes: [MirrorNode], ifStillAt generation: Int) {
                dispatchPrecondition(condition: .onQueue(PostHogGPUMirrorCapture.encodeQueue))
                guard stageLock.withLock({ stage == .preparing }) else { return }
                if PostHogGPUMirrorCapture.encodeGeneration == generation {
                    let copied = MirrorNode.withBackingStoreCopyScratch { [self] scratch in
                        for node in nodes {
                            guard PostHogGPUMirrorCapture.encodeGeneration == generation,
                                  stageLock.withLock({ stage == .preparing })
                            else { break }
                            node.prepareBackingStore(captureScale: target.scale, scratch: scratch)
                        }
                    }
                    if !copied {
                        nodes.forEach { $0.clearLiveBackingStore() }
                    }
                }
                let waiters: [() -> Void] = stageLock.withLock {
                    if stage == .preparing {
                        if PostHogGPUMirrorCapture.encodeGeneration == generation {
                            stage = .prepared
                        } else {
                            stage = .drained
                            rootNode = nil
                        }
                    }
                    let pending = onPrepared
                    onPrepared = []
                    return pending
                }
                if !waiters.isEmpty {
                    DispatchQueue.main.async {
                        waiters.forEach { $0() }
                    }
                }
            }

            /// Main thread. Runs `block` on main once off-main backing-store copying (if any) has finished, without
            /// blocking main. Runs synchronously when nothing is pending.
            func whenPreparedOnMain(_ block: @escaping () -> Void) {
                dispatchPrecondition(condition: .onQueue(.main))
                let deferred: Bool = stageLock.withLock {
                    guard stage == .preparing else { return false }
                    onPrepared.append(block)
                    return true
                }
                if !deferred {
                    block()
                }
            }

            /// Main thread, after `freeze` and `whenPreparedOnMain`. Builds the `CALayer` tree from the nodes and commits
            /// it on main so `CARenderer` sees it off-main. Skipped when a background drain ran since `freeze`.
            @discardableResult
            func materializeIfNeeded() -> MaterializeResult {
                dispatchPrecondition(condition: .onQueue(.main))
                let pending: (result: MaterializeResult, node: MirrorNode?) = stageLock.withLock {
                    if stage == .materialized { return (.ready, nil) }
                    if stage == .drained { return (.drained, nil) }
                    guard stage == .prepared, let rootNode else { return (.failed, nil) }
                    guard PostHogGPUMirrorCapture.encodeGeneration == freezeGeneration else {
                        self.rootNode = nil
                        stage = .drained
                        return (.drained, nil)
                    }
                    self.rootNode = nil
                    stage = .materialized
                    return (.ready, rootNode)
                }
                guard let rootNode = pending.node else { return pending.result }
                guard let token = target.attachOnMain({
                    rootNode.materialize { node, layer in
                        #if TESTING
                            if node.isCopy { madeForTesting(layer) }
                        #endif
                    }
                }) else {
                    stageLock.withLock {
                        if stage == .materialized { stage = .released }
                    }
                    return .failed
                }
                stageLock.withLock { attachmentToken = token }
                return .ready
            }

            /// `encodeQueue`, after `materializeIfNeeded`. Encodes the GPU render without waiting for it and without
            /// committing any `CATransaction`; false when the layers weren't made, were replaced, or couldn't encode.
            func encode() -> Bool {
                let token: UInt64? = stageLock.withLock {
                    guard stage == .materialized, let attachmentToken else { return nil }
                    stage = .encoding
                    return attachmentToken
                }
                guard let token else { return false }
                let rendered = target.renderIfAttached(token)
                stageLock.withLock {
                    if stage == .encoding {
                        stage = rendered ? .encoded : .materialized
                    }
                }
                return rendered
            }

            /// The thread that called `encode`, after it. Calls `completion` on `queue` once the GPU has finished, telling a
            /// blank frame apart from a failed one. Keep the frame unreleased until then.
            func readbackResult(on queue: DispatchQueue, completion: @escaping (Readback) -> Void) {
                guard stageLock.withLock({ stage == .encoded }) else {
                    queue.async { completion(.failed) }
                    return
                }
                target.readback(on: queue, completion: completion)
            }

            static func tearDown(_ layer: CALayer) {
                if let sublayers = layer.sublayers {
                    sublayers.forEach(tearDown)
                    layer.sublayers = nil
                }
                if let mask = layer.mask {
                    tearDown(mask)
                    layer.mask = nil
                }
            }

            /// Any thread (hops to main if needed). Safe to call more than once.
            func release() {
                guard Thread.isMainThread else {
                    DispatchQueue.main.async { [self] in release() }
                    return
                }
                let cleanup: (detachToken: UInt64?, waiters: [() -> Void])? = stageLock.withLock {
                    guard stage != .released else { return nil }
                    stage = .released
                    rootNode = nil
                    backingStoreNodes = []
                    let detachToken = attachmentToken
                    attachmentToken = nil
                    let waiters = onPrepared
                    onPrepared = []
                    return (detachToken, waiters)
                }
                guard let (detachToken, waiters) = cleanup else { return }
                releaseMaskWalkRecords()
                copies = .init()
                portalSources = []
                if let detachToken {
                    target.detachOnMain(token: detachToken)
                }
                if !waiters.isEmpty {
                    DispatchQueue.main.async {
                        waiters.forEach { $0() }
                    }
                }
            }
        }

        /// `[cls alloc]` + `initWithLayer:` through the runtime: Swift can't call a non-required initializer on a
        /// metatype. alloc's +1 is consumed by init; init's result is returned retained.
        func initLayerCopy(_ source: CALayer) -> CALayer? {
            let cls: AnyClass = type(of: source)
            guard let allocated = (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
                  let copy = (allocated as AnyObject).perform(NSSelectorFromString("initWithLayer:"), with: source)?.takeRetainedValue() as? CALayer,
                  type(of: copy) == cls, copy.superlayer == nil, (copy.sublayers ?? []).isEmpty, copy.mask == nil
            else { return nil }
            copy.delegate = nil
            return copy
        }

        /// The names of `cls` and its superclasses, matched by name since most are private.
        static func classChain(_ cls: AnyClass) -> [String] {
            var chain: [String] = []
            var current: AnyClass? = cls
            while let next = current {
                chain.append(NSStringFromClass(next))
                current = class_getSuperclass(next)
            }
            return chain
        }

        /// The presentation copy when `isPresentationSafe` allows one, else the model layer.
        static func presented(_ layer: CALayer) -> CALayer {
            guard isPresentationSafe(type(of: layer)), let presentation = layer.presentation() else { return layer }
            return presentation
        }

        /// The layer the walk reads the `Geometry` of `source` from: `presentation`, or its model while that has no place.
        /// Whole, since a cover drawn at its model's position but its presented scale would show what it hides. Everything
        /// else is read from `presentation`, so a layer fading out isn't drawn opaque.
        static func placed(_ presentation: CALayer, of source: CALayer, walk: inout Walk) -> CALayer {
            guard !presentation.hasPlace else { return presentation }
            // Everything in the window moves with its own layer, masks included.
            if source !== walk.root { walk.hasLayerDrawnFromModel = true }
            return source
        }

        /// Whether `layer` or one under it is a shown `ph-no-capture` view's or `postHogMask()`'s.
        private static func holdsMaskingView(_ layer: CALayer) -> Bool {
            guard !layer.isHidden else { return false }
            if let view = layer.delegate as? UIView {
                guard view.hasRenderedOpacity else { return false }
                if view.isNoCapture() && !view.isNoMask() || (view as? PostHogMaskReporterUIView)?.isMaskingEnabled == true { return true }
            }
            var holds = false
            layer.forEachSublayer { holds = holds || holdsMaskingView($0) }
            return holds
        }

        /// `presentation()` instantiates the layer's class through `initWithLayer:`; a Swift subclass that doesn't
        /// override `init(layer:)` traps there. CALayer's own implementation, and any that lives in a system image
        /// (found with `dladdr`, since the app's own subclasses are the ones that can trap), are trusted.
        static func isPresentationSafe(_ cls: AnyClass) -> Bool {
            let key = ObjectIdentifier(cls)
            presentationSafetyLock.lock()
            defer { presentationSafetyLock.unlock() }
            if let cached = presentationSafety[key] { return cached }
            let safe = hasSystemInitWithLayer(cls)
            presentationSafety[key] = safe
            return safe
        }

        private static let presentationSafetyLock = NSLock()
        private static var presentationSafety: [ObjectIdentifier: Bool] = [:]

        private static func hasSystemInitWithLayer(_ cls: AnyClass) -> Bool {
            let selector = NSSelectorFromString("initWithLayer:")
            let implementation = class_getMethodImplementation(cls, selector)
            if implementation == class_getMethodImplementation(CALayer.self, selector) { return true }
            var info = Dl_info()
            guard dladdr(unsafeBitCast(implementation, to: UnsafeRawPointer.self), &info) != 0, let name = info.dli_fname else { return false }
            let path = String(cString: name)
            return path.contains("/System/Library/") || path.contains("/usr/lib/")
        }

        // MARK: - Metal placeholder

        /// Grey with stripes and a label, so it isn't mistaken for a privacy mask. At most `maxPlaceholderPixels` on its
        /// longer side, keeping the layer's aspect ratio; stripes and label are sized to that bitmap.
        func placeholder(size layerSize: CGSize, scale: CGFloat) -> CGImage? {
            // A layer's bounds can be infinite, with or without an animation.
            guard layerSize.width.isFinite, layerSize.height.isFinite else { return nil }
            let longest = max(layerSize.width, layerSize.height) * scale
            let fit = longest > Self.maxPlaceholderPixels ? Self.maxPlaceholderPixels / longest : 1
            let size = CGSize(width: layerSize.width * fit, height: layerSize.height * fit)
            let key = TargetKey(size: size, scale: scale)
            guard key.width > 0, key.height > 0 else { return nil }
            if let cached = placeholders[key] { return cached }
            let image = PostHogGraphicsImageRenderer(size: size, scale: scale).image { context in
                let bounds = CGRect(origin: .zero, size: size)
                UIColor(white: 0.62, alpha: 1).setFill()
                context.fill(bounds)

                context.saveGState()
                context.clip(to: bounds)
                context.setStrokeColor(UIColor(white: 0.52, alpha: 1).cgColor)
                context.setLineWidth(6)
                for offset in stride(from: -size.height, to: size.width, by: 18) {
                    context.move(to: CGPoint(x: offset, y: size.height))
                    context.addLine(to: CGPoint(x: offset + size.height, y: 0))
                }
                context.strokePath()
                context.restoreGState()

                let text = "Metal content" as NSString
                let fontSize = min(17, max(8, min(size.width / 9, size.height / 3)))
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                    .foregroundColor: UIColor(white: 0.15, alpha: 1),
                ]
                let textSize = text.size(withAttributes: attributes)
                let label = CGRect(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2,
                                   width: textSize.width, height: textSize.height)
                UIColor(white: 0.85, alpha: 1).setFill()
                UIBezierPath(roundedRect: label.insetBy(dx: -8, dy: -4), cornerRadius: 6).fill()
                text.draw(in: label, withAttributes: attributes)
            }?.cgImage
            if placeholders.count >= Self.maxPlaceholders { placeholders.removeAll() }
            placeholders[key] = image
            return image
        }
    }
#endif
