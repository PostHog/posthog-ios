#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import IOSurface
    import Metal
    import QuartzCore
    import UIKit

    /// Screenshots a window by rendering a shallow copy of its presentation layer tree, sharing the live layers'
    /// `contents`, with `CARenderer` into a Metal texture: main only walks the tree and encodes the render.
    ///
    /// Not reproduced: content hosted in another render context (`CALayerHost`), portals that don't show a source from
    /// this window either in place or on themselves, image-queue contents such as video, and `CAMetalLayer` pixels,
    /// which are drawn as a labelled placeholder.
    final class PostHogGPUMirrorCapture {
        /// One mirrored tree, taken through `freeze` on main, then `encode` and `readbackResult` on `encodeQueue`, then
        /// `release` on main, in that order. `freeze` makes the layers and `release` detaches them on `encodeQueue` too,
        /// so per frame that queue runs make, render, detach. Each step is a no-op (or reports failure) out of order or after
        /// `release`, from any of those threads, and `release` is safe to call more than once, so every exit of a capture
        /// can simply release.
        final class Frame {
            private let target: Target
            var scale: CGFloat { target.scale }
            /// The mirror's nodes until they're made into layers on `encodeQueue`, or `release`.
            private var rootNode: MirrorNode?
            /// The cached wrapper keeps the mirror alive until `release`; this only identifies it. `encodeQueue` only.
            private weak var root: CALayer?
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
            /// nil when `build` had no `maskableLayerClass`. Holds live layers, so it's let go on main, by
            /// `releaseLayerCandidates`, `freeze` or `release`.
            private(set) var layerCandidates: PostHogReplayIntegration.LayerCandidates?
            /// The window's copy, whose bounds are window coordinates; nil after `freeze`.
            var rootCopy: MirrorNode? { stageLock.withLock { stage == .built ? rootNode : nil } }
            /// Held through the render, so a `release` on main waits for one in flight.
            private let stageLock = NSLock()
            private var stage = FrameStage.built

            #if TESTING
                private let madeForTesting: (CALayer) -> Void
            #endif

            fileprivate init(target: Target, root: MirrorNode, walk: Walk, madeForTesting: @escaping (CALayer) -> Void) {
                self.target = target
                rootNode = root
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
                layerCandidates = walk.maskableLayerClass == nil ? nil : walk.candidates.table
            }

            /// Main thread.
            func releaseLayerCandidates() {
                layerCandidates = nil
            }

            /// Main thread, after the mask walk and in the same turn as `build`. Seals the frame: its nodes hold the values
            /// the walk read, so host changes after this don't reach it, and queues making its layers on `encodeQueue`,
            /// ahead of the encode. A copy shares its host layer's contents, which the render reads then. A host redraw doesn't
            /// reach the frame, as Core Animation draws it into a new backing store, but an `IOSurface` the host writes in place
            /// before the render does.
            func freeze() {
                let sealed = stageLock.withLock {
                    guard stage == .built else { return false }
                    stage = .sealed
                    return true
                }
                guard sealed else { return }
                layerCandidates = nil
                copies.dropSources()
                portalSources = []
                // They hold no layers now, so they're freed off main, after the make.
                let retired = (copies, culledLayers)
                copies = .init()
                culledLayers = []
                let generation = PostHogGPUMirrorCapture.encodeGeneration
                PostHogGPUMirrorCapture.encodeQueue.async { [self] in
                    materialize(ifStillAt: generation)
                    withExtendedLifetime(retired) {}
                }
            }

            /// `encodeQueue`. Makes the layers from the nodes and commits them so CARenderer sees them. Skipped, as the
            /// encode is, when a background drain ran since `freeze`: the frame then never encodes.
            private func materialize(ifStillAt generation: Int) {
                dispatchPrecondition(condition: .notOnQueue(.main))
                guard PostHogGPUMirrorCapture.encodeGeneration == generation else { return }
                let rootNode: MirrorNode? = stageLock.withLock {
                    guard stage == .sealed, let rootNode = self.rootNode else { return nil }
                    self.rootNode = nil
                    stage = .materialized
                    return rootNode
                }
                guard let rootNode else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let root = rootNode.materialize { node, layer in
                    #if TESTING
                        if node.isCopy { madeForTesting(layer) }
                    #endif
                }
                target.wrapper.sublayers = [root]
                CATransaction.commit()
                CATransaction.flush()
                self.root = root
            }

            /// `encodeQueue`, after `freeze`. Encodes the GPU render without waiting for it; false when the layers
            /// weren't made or nothing could be encoded.
            func encode() -> Bool {
                stageLock.withLock {
                    guard stage == .materialized, let root, target.wrapper.sublayers?.first === root, target.render() else { return false }
                    stage = .encoded
                    return true
                }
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

            private static func tearDown(_ layer: CALayer) {
                layer.sublayers?.forEach(tearDown)
                layer.sublayers = nil
                layer.mask.map(tearDown)
                layer.mask = nil
            }

            /// Main thread. Drops the nodes, and detaches the mirror from the cached renderer on `encodeQueue`, after
            /// anything queued for this frame; the layers are taken apart and freed off-main.
            func release() {
                let previous: FrameStage = stageLock.withLock {
                    defer {
                        stage = .released
                        rootNode = nil
                    }
                    return stage
                }
                guard previous != .released else { return }
                layerCandidates = nil
                copies = .init()
                // Only `freeze` queues making layers.
                guard previous != .built else { return }
                // Never skipped by a background drain, unlike the make and the render: the layers would stay attached.
                PostHogGPUMirrorCapture.encodeQueue.async { [self] in
                    detach()
                }
            }

            /// `encodeQueue`. Leaves the wrapper alone once another frame's layers replaced these.
            private func detach() {
                let wrapper = target.wrapper
                guard let root, wrapper.sublayers?.first === root else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let detached = wrapper.sublayers ?? []
                wrapper.sublayers = nil
                CATransaction.commit()
                PostHogReplayIntegration.dispatchQueue.async {
                    // Unparented explicitly, in a transaction this thread commits: freeing a nested tree unparents
                    // its layers in an implicit transaction instead, which a thread without a run loop never
                    // commits, and that keeps every layer below the top level alive.
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    detached.forEach(Self.tearDown)
                    CATransaction.commit()
                }
            }
        }

        private enum FrameStage {
            case built, sealed, materialized, encoded, released
        }

        private struct ClassInfo {
            let kind: MirrorNode.Kind
            let unmirrorable: Bool
            let portal: Bool
            let glassShape: Bool
            let signedDistanceField: Bool
            let metal: Bool
            let copiesWithInitLayer: Bool
            let presentationSafe: Bool
            let isAppDefined: Bool
            /// Whether the walk's `maskableLayerClass` matches; nil until a walk with one asks.
            var isMaskableLayer: Bool?
        }

        /// A private CALayer property newer OSes draw with. Read and written through KVC, which CALayer answers for any
        /// key; nil where CALayer doesn't declare it, so older OSes skip it.
        struct PrivateLayerKey {
            let name: String
            /// Bridged once: KVC takes an `NSString`, and bridging `name` for every layer shows in the mirror walk.
            private let key: NSString
            private let defaultValue: NSObject?
            private static let valueForKey = #selector(NSObject.value(forKey:))

            init?(_ name: String) {
                guard CALayer.instancesRespond(to: NSSelectorFromString(name)) else { return nil }
                self.name = name
                key = name as NSString
                defaultValue = CALayer().value(forKey: name) as? NSObject
            }

            /// The layer's value when it differs from a fresh layer's.
            func changedValue(in layer: CALayer) -> NSObject? {
                guard let value = layer.perform(Self.valueForKey, with: key)?.takeUnretainedValue() as? NSObject,
                      !value.isEqual(defaultValue)
                else { return nil }
                return value
            }

            func set(_ value: NSObject, on layer: CALayer) {
                layer.setValue(value, forKey: name)
            }

            func reset(on layer: CALayer) {
                if changedValue(in: layer) != nil { layer.setValue(defaultValue, forKey: name) }
            }

            /// The node's value when it differs from a fresh layer's.
            func changedValue(in node: MirrorNode) -> NSObject? {
                guard let recorded = node.privateValue(for: self) else { return changedValue(in: node.defaults) }
                guard let value = recorded, !value.isEqual(defaultValue) else { return nil }
                return value
            }

            func set(_ value: NSObject, on node: MirrorNode) {
                node.setPrivateValue(value, for: self)
            }

            func reset(on node: MirrorNode) {
                if changedValue(in: node) != nil { node.setPrivateValue(defaultValue, for: self) }
            }

            /// Any thread: writes only the layer `materialize` makes.
            func apply(_ value: NSObject?, to layer: CALayer) {
                layer.setValue(value, forKey: name)
            }
        }

        fileprivate struct Walk {
            let scale: CGFloat
            let root: CALayer
            /// Set when the walk records `layerCandidates`.
            let maskableLayerClass: ((AnyClass) -> Bool)?
            var culled: Set<ObjectIdentifier> = []
            /// Each portal source the mirror draws, with the range of `copies` its portal's copy of the source holds.
            var portalSources: [(source: PostHogPortalSource, copies: Range<Int>)] = []
            /// Sources a portal draws in place of themselves: left out where they sit, without being culled.
            var hiddenSources: Set<ObjectIdentifier> = []
            var portalsInProgress: Set<ObjectIdentifier> = []
            /// The Liquid Glass background the walk is inside, if any.
            var glass: PostHogGlassStandIn.Kind?
            var copies = PostHogInlineMask.CopyMap()
            /// The root's `containsAppDefinedLayer`: true once a layer the walk visits, or one under a layer or mask it
            /// doesn't walk, has an app-defined class.
            var containsAppDefinedLayer = false

            /// `layer` and everything under it, which the walk doesn't visit.
            mutating func noteUnwalked(_ layer: CALayer) {
                if !containsAppDefinedLayer, layer.containsAppDefinedLayer { containsAppDefinedLayer = true }
            }

            /// What `findMaskableLayers` visits under each view's layer the walk mirrors.
            var candidates: PostHogLayerCandidateRecorder

            init(scale: CGFloat, root: CALayer, maskableLayerClass: ((AnyClass) -> Bool)?) {
                self.scale = scale
                self.root = root
                self.maskableLayerClass = maskableLayerClass
                candidates = PostHogLayerCandidateRecorder(isRecording: maskableLayerClass != nil)
            }
        }

        /// Where a layer's sublayers land in the window.
        private enum Space {
            /// `toWindow` maps their positions to window coordinates, and only `visible` of the window (after
            /// clipping ancestors) can still show them.
            case known(toWindow: CGAffineTransform, visible: CGRect)
            /// Not modelled (a 3D, flipped or sublayer transform above, or inside a mask): nothing below is culled.
            case unknown

            var isKnown: Bool {
                if case .known = self { return true }
                return false
            }
        }

        /// What `place` found: whether the layer's own bounds reach the visible area, its bounds-to-window map (nil
        /// when its transform isn't affine), its sublayers' space, and the geometry it read (nil when not affine).
        private struct Placed {
            let ownVisible: Bool
            let toWindow: CGAffineTransform?
            let children: Space
            let geometry: Geometry?
        }

        /// The values a copy is placed from, read once per layer.
        private struct Geometry {
            let bounds: CGRect
            let position: CGPoint
            let anchorPoint: CGPoint
            let transform: CATransform3D
            let sublayerTransform: CATransform3D

            static func read(_ layer: CALayer) -> Geometry {
                Geometry(bounds: layer.bounds, position: layer.position, anchorPoint: layer.anchorPoint, transform: layer.transform,
                         sublayerTransform: layer.sublayerTransform)
            }

            func isSame(as other: Geometry) -> Bool {
                position == other.position && bounds == other.bounds && anchorPoint == other.anchorPoint
                    && CATransform3DEqualToTransform(transform, other.transform)
                    && CATransform3DEqualToTransform(sublayerTransform, other.sublayerTransform)
            }
        }

        /// nil when the device has no Metal; callers keep the `drawHierarchy` path.
        static let shared = PostHogGPUMirrorCapture()

        /// Serial, so renders never overlap, and each frame's layers are made before its render and detached after it.
        /// Not the replay queue: frame teardown and WebP encode run there and would hold the next render back.
        /// User-initiated: a lower QoS slows the render, and the render slot stays held until it ends.
        static let encodeQueue = DispatchQueue(label: "com.posthog.PostHogReplayIntegration.gpuEncode", qos: .userInitiated)
        /// Bumped by each `drainEncodeQueue`. Not `isInBackground`: off main that reads a flag only `didBecomeActive` clears.
        private static var drainGeneration = 0
        private static let drainGenerationLock = NSLock()

        /// Any thread. Work queued on `encodeQueue` before a drain checks this hasn't moved, and skips itself if it has.
        static var encodeGeneration: Int {
            drainGenerationLock.withLock { drainGeneration }
        }

        /// Main thread, on `didEnterBackground`. Skips the layer makes and encodes still queued and waits for one in
        /// flight, so no GPU work is submitted in the background. Detaches still run.
        static func drainEncodeQueue() {
            drainGenerationLock.withLock { drainGeneration += 1 }
            encodeQueue.sync {}
        }

        // Matched by name: these are private Core Animation / UIKit classes with no public symbol to compare against.
        /// Contexts hosting another process's or context's pixels: nothing in-process to share.
        private static let unmirrorableClasses: Set<String> = ["CALayerHost"]
        /// Shows another layer's subtree; mirrored only when it shows it in place (see `portalContent`).
        private static let portalClass = "CAPortalLayer"
        /// A Liquid Glass shape, drawn as a flat stand-in under a backdrop with the glass background filter.
        private static let glassShapeClass = "CASDFElementLayer"
        private static let signedDistanceFieldPrefix = "CASDF"
        /// Backdrop blur only renders through the layer's own class; every other layer is copied into a plain CALayer.
        static let initLayerClasses: Set<String> = ["UICABackdropLayer", "CABackdropLayer"]
        /// Private contents types safe to share, besides CGImage and IOSurface. Image-queue contents (CAMetalLayer,
        /// video) are excluded: handing them to a second renderer stops the on-screen layer from updating.
        private static let shareablePrivateContentTypes: Set<String> = ["CAIOSurface", backingStoreType]
        /// What a view or layer draws into. Core Animation can discard one shared with a mirror while the app is
        /// suspended, without asking its layer to draw again (see `redrawSharedBackingStores`).
        private static let backingStoreType = "CABackingStore"
        /// Shareable contents whose pixels their owner can write in place: an IOSurface, and Core Animation's wrapper of
        /// one, which hands its surface out. The frame reads them at encode, after the mask walk, so a cover placed over
        /// part of them can miss what moved there. A backing store is redrawn into a new buffer instead.
        private static let inPlaceContentTypes: Set<String> = ["CAIOSurface"]
        /// Shareable contents that are Objective-C objects, so they have no CF type of their own: SwiftUI draws text on
        /// Liquid Glass into a tinted image, and hands an `Image` layer its bitmap as a proxy wrapping one CGImage. Both
        /// are replaced, not redrawn in place, when the content changes.
        private static let shareablePrivateContentClasses: Set<String> = ["CATintedImage", "_SwiftUIProxyImage"]
        /// Core Foundation's own type IDs are small indexes into its class table. An Objective-C object reports
        /// whatever its `_cfTypeID` returns (IOSurface returns its class pointer), and `CFCopyTypeIDDescription` reads
        /// past the table and faults on an ID that size.
        private static let maxDescribableTypeID = CFTypeID(UInt16.max)
        private static let maxPlaceholders = 8
        /// The copy stretches its placeholder to the layer, so the bitmap only needs to be big enough to read.
        private static let maxPlaceholderPixels: CGFloat = 1024
        /// Slack around the visible rect so antialiased edges of a layer just outside it still render.
        private static let cullMargin: CGFloat = 1
        private static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        private static let defaultAnchor = CGPoint(x: 0.5, y: 0.5)
        private static let nextTurnFallbackDelay: TimeInterval = 0.02
        /// iOS 26 rounds UIKit's own views (button backgrounds, `cornerConfiguration`, sheets) per corner through this,
        /// leaving `cornerRadius` at 0.
        static let cornerRadiiKey = PrivateLayerKey("cornerRadii")
        /// iOS 26 image views place, tint and recolour their image through these rather than through gravity and a
        /// pre-tinted bitmap: without them a template symbol draws black and at the wrong size.
        static let contentsKeys = ([contentsTransformKey] + ["contentsMultiplyColor", "contentsSwizzle"].map(PrivateLayerKey.init)).compactMap { $0 }
        /// Set on an image view's layer that draws its image rotated or flipped (an EXIF orientation), stored unrotated.
        static let contentsTransformKey = PrivateLayerKey("contentsTransform")

        private let queue: MTLCommandQueue
        private let device: MTLDevice
        // Main thread only.
        private var targets: [TargetKey: Target] = [:]
        private var warming: [TargetKey: [() -> Void]] = [:]
        /// Bumped by `purge`, so a warm-up it overtook doesn't refill the cache.
        private(set) var purgeGeneration = 0
        private var failedKeys: Set<TargetKey> = []
        private var classInfoCache: [ObjectIdentifier: ClassInfo] = [:]
        private var shareableTypeIDs: [CFTypeID: Bool] = [:]
        private var backingStoreTypeIDs: Set<CFTypeID> = []
        /// Host layers whose backing store a mirror shared, held weakly.
        private let sharedBackingStoreLayers = NSHashTable<CALayer>.weakObjects()
        private var shareableClasses: [ObjectIdentifier: Bool] = [:]
        private var placeholders: [TargetKey: CGImage] = [:]
        /// Main thread only.
        let inlineMask = PostHogInlineMask()
        /// The last frame's copy count, to size the next frame's copy map up front.
        private var lastCopyCount = 0

        /// nil when the device has no Metal or no Apple-family GPU. Production code uses `shared`; tests make their own.
        init?() {
            // The render target uses shared storage, which non-Apple-family GPUs (Intel or AMD Macs) don't offer for textures.
            guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.apple1), let queue = device.makeCommandQueue() else { return nil }
            self.device = device
            self.queue = queue
        }

        /// Main thread. Runs `block` once, on main, when the run loop next wakes: after this turn's Core Animation commit,
        /// ahead of the next turn's work. The wake-up covers an idle app, the timer a turn that polls instead of waiting.
        static func onNextRunLoopTurn(_ block: @escaping () -> Void) {
            var fired = false
            var cancel: () -> Void = {}
            let runOnce = {
                guard !fired else { return }
                fired = true
                cancel()
                cancel = {}
                block()
            }
            let timer = Timer(timeInterval: nextTurnFallbackDelay, repeats: false) { _ in runOnce() }
            let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.afterWaiting.rawValue, false, 0) { _, _ in
                runOnce()
            }
            cancel = {
                timer.invalidate()
                observer.map { CFRunLoopObserverInvalidate($0) }
            }
            let runLoop = CFRunLoopGetMain()
            RunLoop.main.add(timer, forMode: .common)
            observer.map { CFRunLoopAddObserver(runLoop, $0, .commonModes) }
            CFRunLoopWakeUp(runLoop)
        }

        /// Main thread. Whether a capture at this size would have to create its renderer first. Never for an empty
        /// size, which has no renderer to wait for.
        func needsPrewarm(for size: CGSize, scale: CGFloat) -> Bool {
            let key = TargetKey(size: size, scale: scale)
            return key.width > 0 && key.height > 0 && targets[key] == nil && !failedKeys.contains(key)
        }

        /// Main thread. Creates the renderer for `size` and runs a first render through it off-main, then calls `completion`
        /// on main: both cost tens of ms that would otherwise land on the first capture's main-thread turn.
        func prewarm(size: CGSize, scale: CGFloat, completion: (() -> Void)? = nil) {
            let key = TargetKey(size: size, scale: scale)
            guard key.width > 0, key.height > 0, targets[key] == nil, !failedKeys.contains(key) else {
                completion?()
                return
            }
            if warming[key] != nil {
                if let completion { warming[key]?.append(completion) }
                return
            }
            warming[key] = completion.map { [$0] } ?? []
            let generation = purgeGeneration
            DispatchQueue.global(qos: .utility).async { [self] in
                let target = makeTarget(key)
                target?.warmUp()
                DispatchQueue.main.async { [self] in
                    // `purge` already called this warm-up's completions back.
                    guard generation == purgeGeneration else { return }
                    if let target {
                        if targets[key] == nil { install(target, for: key) }
                    } else {
                        // Captures at this size create the renderer on main again, and fall back if that fails too.
                        failedKeys.insert(key)
                    }
                    let completions = warming.removeValue(forKey: key) ?? []
                    completions.forEach { $0() }
                }
            }
        }

        /// Main thread. Commits the host's pending changes, then records the window's presentation tree into the
        /// mirror's nodes, without making layers or rendering. The mask walk runs between this and `freeze`, against
        /// the same presentation state.
        /// nil when no renderer could be created or nothing of the window renders.
        /// `scale` is the output's pixels per point. `maskableLayerClass` picks the layers the iOS 26 layer walk can mask,
        /// for the frame to record where they sit; it must answer the same for a class on every build.
        func build(window: UIWindow, scale: CGFloat,
                   maskableLayerClass: ((AnyClass) -> Bool)? = PostHogReplayIntegration.maskableLayerClassFilter) -> Frame?
        {
            let key = TargetKey(size: window.bounds.size, scale: scale)
            guard key.width > 0, key.height > 0, let target = targets[key] ?? makeAndInstallTarget(key) else { return nil }

            // Commits this turn's changes first: a layer that isn't animating is then presented where its model is, so
            // the mirror and the mask walk can read either.
            CATransaction.flush()
            var walk = Walk(scale: scale, root: window.layer, maskableLayerClass: maskableLayerClass)
            walk.copies.reserve(lastCopyCount)
            // Explicit, so the layers made here from live ones (backdrops, glass panels) are committed by this thread.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let root = mirrorRoot(window.layer, walk: &walk)
            CATransaction.commit()
            guard let root else { return nil }
            lastCopyCount = walk.copies.count
            #if TESTING
                let made: (CALayer) -> Void = { [weak self] copy in
                    guard let self else { return }
                    copiesForTestingLock.withLock {
                        self.copiesTableForTesting.add(copy)
                        self.copiesMadeCountForTesting += 1
                    }
                }
            #else
                let made: (CALayer) -> Void = { _ in }
            #endif
            return Frame(target: target, root: root, walk: walk, madeForTesting: made)
        }

        /// Main thread, after the mask walk and before `freeze`. Returns the regions still needing the rect pass.
        func maskInline(_ regions: [PostHogReplayIntegration.MaskedRegion], in frame: Frame, usesPresentedBudget: Bool = true,
                        tag: (_ viewClass: AnyClass?, _ layerClass: AnyClass) -> PostHogInlineMask.Tag) -> [PostHogReplayIntegration.MaskedRegion]
        {
            inlineMask.mask(regions, in: frame, usesPresentedBudget: usesPresentedBudget, tag: tag)
        }

        #if TESTING
            private let copiesForTestingLock = NSLock()
            private let copiesTableForTesting = NSHashTable<CALayer>.weakObjects()
            private var copiesMadeCountForTesting = 0

            /// Every mirror copy made so far (on `encodeQueue`, after `freeze`) that is still alive.
            var copiesForTesting: [CALayer] {
                copiesForTestingLock.withLock { copiesTableForTesting.allObjects }
            }

            var copiesMadeForTesting: Int {
                copiesForTestingLock.withLock { copiesMadeCountForTesting }
            }

            /// Main thread. Whether a frame's mirror is still attached to a renderer, once `encodeQueue` ran what's
            /// queued on it.
            var hasAttachedFrameForTesting: Bool {
                Self.encodeQueue.sync {
                    targets.values.contains { !($0.wrapper.sublayers ?? []).isEmpty }
                }
            }
        #endif

        /// Main thread. Frees the cached renderers, their textures, the placeholders and the masked-text bitmaps; the next
        /// capture builds what it needs again. A frame in flight holds its own renderer until it's released, so this is
        /// safe at any point. Warm-ups in flight are dropped, and whoever waits on them is called back now.
        func purge() {
            purgeGeneration += 1
            let waiting = warming.values.flatMap { $0 }
            warming.removeAll()
            targets.removeAll()
            failedKeys.removeAll()
            placeholders.removeAll()
            inlineMask.purgeTextCache()
            waiting.forEach { $0() }
        }

        /// Main thread. Has every host layer whose backing store a mirror shared draw again. Core Animation can discard
        /// a shared store while the app is suspended without marking its layer for display, and a layer that doesn't
        /// redraw on its own (static text, an SVG) then stays blank on screen. Not done by `purge`: a memory warning
        /// in the background would forget the layers before the app comes back.
        func redrawSharedBackingStores() {
            sharedBackingStoreLayers.allObjects.forEach { $0.setNeedsDisplay() }
        }

        #if TESTING
            var sharedBackingStoreLayersForTesting: [CALayer] { sharedBackingStoreLayers.allObjects }
        #endif

        // MARK: - Targets

        private func makeAndInstallTarget(_ key: TargetKey) -> Target? {
            guard let target = makeTarget(key) else { return nil }
            install(target, for: key)
            return target
        }

        private func install(_ target: Target, for key: TargetKey) {
            // Rotation alternates between two sizes; anything else is stale.
            if targets.count >= 2 { targets.removeAll() }
            targets[key] = target
        }

        /// Any thread.
        private func makeTarget(_ key: TargetKey) -> Target? {
            Target.make(key, device: device, queue: queue)
        }

        // MARK: - Mirror

        private func mirrorRoot(_ root: CALayer, walk: inout Walk) -> MirrorNode? {
            let presentation = Self.presented(root)
            let isPlain = CATransform3DIsIdentity(presentation.sublayerTransform) && !presentation.isGeometryFlipped
            // Window coordinates are the root's bounds coordinates, the space mask rects are measured in.
            let space: Space = isPlain ? .known(toWindow: .identity, visible: presentation.bounds) : .unknown
            guard let copy = mirror(root, parent: .unknown, childSpace: space, walk: &walk) else { return nil }
            // The texture shows the window's bounds wherever its frame sits on screen, as the mask rects do.
            copy.anchorPoint = .zero
            copy.position = presentation.bounds.origin
            copy.transform = CATransform3DIdentity
            return copy
        }

        /// `parent` is the space the layer's position is expressed in. The root, which isn't placed, passes its
        /// sublayers' space as `childSpace`. Returns nil when nothing of the subtree renders.
        private func mirror(_ source: CALayer, parent: Space, childSpace rootChildSpace: Space? = nil, throughPortal: Bool = false,
                            walk: inout Walk) -> MirrorNode?
        {
            let info = classInfo(type(of: source), maskableLayerClass: walk.maskableLayerClass)
            if info.isAppDefined { walk.containsAppDefinedLayer = true }
            let candidateScope = walk.candidates.scope(of: source)
            if info.unmirrorable || !throughPortal && walk.hiddenSources.contains(ObjectIdentifier(source)) {
                walk.noteUnwalked(source)
                walk.candidates.recordUnwalked(source, scope: candidateScope)
                return nil
            }
            // `build`'s commit puts a layer that isn't animating where its model is, so culling reads the model
            // unless it animates: presentation() allocates a copy per layer. Layers that render are copied from their
            // presentation state, the state the mask rects are measured from. A class whose presentation can't be
            // copied is drawn from its model, so while an animation moves it, it's left out with its subtree, as
            // culled: everything drawn then sits where the mask walk measures it.
            if !info.presentationSafe, source.hasGeometricAnimation {
                walk.culled.insert(ObjectIdentifier(source))
                walk.noteUnwalked(source)
                return nil
            }
            let animating = info.presentationSafe && source.animationKeys() != nil
            let geometry = animating ? (source.presentation() ?? source) : source
            if source.isHidden || geometry.isHidden || geometry.opacity == 0 {
                walk.culled.insert(ObjectIdentifier(source))
                walk.noteUnwalked(source)
                return nil
            }

            var ownVisible = true
            var placedGeometry: Geometry?
            var childSpace = rootChildSpace ?? .unknown
            // The root's bounds are window coordinates.
            var toWindow: CGAffineTransform? = childSpace.isKnown ? .identity : nil
            if case let .known(parentToWindow, visible) = parent {
                guard let placed = place(geometry, info: info, parentToWindow: parentToWindow, visible: visible) else {
                    walk.culled.insert(ObjectIdentifier(source))
                    walk.noteUnwalked(source)
                    return nil
                }
                childSpace = placed.children
                ownVisible = placed.ownVisible
                toWindow = placed.toWindow
                placedGeometry = placed.geometry
            }

            if info.portal {
                // Its own sublayers aren't walked, and its mask only when the portal is drawn.
                walk.noteUnwalked(source)
                walk.candidates.recordUnwalked(source, scope: candidateScope)
                let presentation = (animating || !info.presentationSafe) ? geometry : (source.presentation() ?? source)
                return mirrorPortal(source, presentation: presentation, info: info, walk: &walk)
            }

            let firstCopy = walk.copies.count
            let candidates = walk.candidates.begin(candidateScope, for: source, isMaskable: info.isMaskableLayer == true)
            let children = mirrorChildren(of: source, info: info, space: childSpace, walk: &walk)
            walk.candidates.end(candidates, for: source, culled: !ownVisible && children.isEmpty)
            if !ownVisible, children.isEmpty {
                walk.culled.insert(ObjectIdentifier(source))
                source.mask.map { walk.noteUnwalked($0) }
                return nil
            }

            let presentation = (animating || !info.presentationSafe) ? geometry : (source.presentation() ?? source)
            let placement = toWindow.map { PostHogInlineMask.Placement(toWindow: $0, hasPlainSublayers: childSpace.isKnown) }
            let presentationGeometry = (presentation === geometry ? placedGeometry : nil) ?? Geometry.read(presentation)
            let copy = makeCopy(of: source, presentation: presentation, geometry: presentationGeometry, info: info, placement: placement, walk: &walk)
            if !children.isEmpty { copy.sublayers = children }
            // Placed from the model, copied from the presentation: where they differ (a change not yet committed),
            // this subtree's copies don't sit where the placement says.
            if placement != nil, presentation !== geometry, !presentationGeometry.isSame(as: placedGeometry ?? Geometry.read(geometry)) {
                walk.copies.forgetPlacements(from: firstCopy)
            }
            return copy
        }

        private func mirrorChildren(of source: CALayer, info: ClassInfo, space: Space, walk: inout Walk) -> [MirrorNode] {
            let enclosingGlass = walk.glass
            if info.copiesWithInitLayer, PostHogGlassStandIn.isGlassBackground(source) { walk.glass = PostHogGlassStandIn.kind(of: source) }
            defer { walk.glass = enclosingGlass }
            var children: [MirrorNode] = []
            for child in source.sublayers ?? [] {
                if let childCopy = mirror(child, parent: space, walk: &walk) {
                    children.append(childCopy)
                }
            }
            return children
        }

        private func mirrorPortal(_ portal: CALayer, presentation: CALayer, info: ClassInfo, walk: inout Walk) -> MirrorNode? {
            guard let content = portalContent(portal, walk: &walk) else { return nil }
            let copy = makeCopy(of: portal, presentation: presentation, geometry: Geometry.read(presentation), info: info, walk: &walk)
            copy.sublayers = [content.layer]
            if content.clips { copy.masksToBounds = true }
            return copy
        }

        /// The subtree a portal shows, mirrored again under the portal's copy; nil leaves the portal out of the frame.
        ///
        /// Only a portal that shows a view's layer from this window, from that layer's own render context, is drawn
        /// (`PostHogPortalSource.placement`). Its pixels land either where the source sits, where the mask walk
        /// measures the source's views, or on the portal, where `Frame.portalSources` has the walk mask the whole portal
        /// unless the source is clean. The walk visits each source again without culling, since a source can be clipped
        /// or culled where it sits yet still show through the portal. Any other portal stays out, as does a portal
        /// inside a source being drawn through another: its masks would only be found where the inner portal sits.
        /// `clips` is true when the portal shows its source on itself, so masks there can only cover the portal's bounds.
        private func portalContent(_ portal: CALayer, walk: inout Walk) -> (layer: MirrorNode, clips: Bool)? {
            guard walk.portalsInProgress.isEmpty,
                  let source = portal.value(forKey: "sourceLayer") as? CALayer,
                  let view = source.delegate as? UIView,
                  source.isInside(walk.root),
                  let placement = PostHogPortalSource.placement(of: portal, source: source, root: walk.root)
            else { return nil }

            let id = ObjectIdentifier(source)
            let firstCopy = walk.copies.count
            walk.portalsInProgress.insert(id)
            let records = walk.candidates.isRecording
            walk.candidates.isRecording = false
            let content = mirror(source, parent: .unknown, throughPortal: true, walk: &walk)
            walk.candidates.isRecording = records
            walk.portalsInProgress.remove(id)
            guard let content else { return nil }
            let copies = firstCopy ..< walk.copies.count

            if portal.value(forKey: "hidesSourceLayer") as? Bool == true {
                walk.hiddenSources.insert(id)
                // A source mirrored before its portal; `view` makes it view-backed.
                if let copy = walk.copies.inPlaceCopy(of: source) {
                    copy.isHidden = true
                    walk.copies.recordHiddenByPortal(copy)
                }
            }
            switch placement {
            case let .inPlace(toPortal):
                walk.portalSources.append((PostHogPortalSource(view: view, portal: portal, portalRect: nil), copies))
                // Puts the source's copy, positioned in its superlayer's space, where that space sits in the portal.
                let space = MirrorNode(kind: .plain)
                space.anchorPoint = .zero
                space.transform = CATransform3DMakeAffineTransform(toPortal)
                space.sublayers = [content]
                return (space, false)
            case .atPortal:
                let portalRect = PostHogPortalSource.portalRect(of: portal, root: walk.root)
                walk.portalSources.append((PostHogPortalSource(view: view, portal: portal, portalRect: portalRect), copies))
                // The source's coordinates become the portal's bounds coordinates: a portal whose bounds start away
                // from zero (iOS 27 draws each glass button through one onto a bar-sized source) is a window onto them.
                content.anchorPoint = .zero
                content.position = .zero
                content.transform = CATransform3DIdentity
                return (content, true)
            }
        }

        /// `geometry` holds `presentation`'s values.
        private func makeCopy(of source: CALayer, presentation: CALayer, geometry: Geometry, info: ClassInfo,
                              placement: PostHogInlineMask.Placement? = nil, walk: inout Walk) -> MirrorNode
        {
            // CARenderer drops a glass background's whole subtree, so it's copied as a plain layer without its filters.
            let glassBackground = info.copiesWithInitLayer && PostHogGlassStandIn.isGlassBackground(source)
            let prebuilt = info.copiesWithInitLayer && !glassBackground ? initLayerCopy(source) : nil
            let copy = prebuilt.map { MirrorNode(prebuilt: $0, kind: info.kind, isBackdrop: true, source: source) }
                ?? plainCopy(presentation, kind: info.kind, source: source)
            copy.placement = placement
            if walk.portalsInProgress.isEmpty { copy.isInPlaceCopy = true }
            walk.copies.record(copy)
            copyGeometry(from: presentation, geometry: geometry, source: source, to: copy)
            // A transform layer renders none of its own style, contents, effects or mask, and warns when they're set.
            if info.kind == .transform {
                copyOpacity(from: presentation, to: copy)
                source.mask.map { walk.noteUnwalked($0) }
                return copy
            }
            copyStyle(from: presentation, to: copy)
            copyContents(from: presentation, source: source, info: info, scale: walk.scale, to: copy)
            if !glassBackground { copyEffects(from: presentation, source: source, to: copy) }
            // CARenderer draws nothing for a signed-distance-field layer, so a `destIn` meant to shape glass with it
            // would erase everything under it instead.
            if info.signedDistanceField { copy.compositingFilter = nil }
            if info.glassShape, let glass = walk.glass { PostHogGlassStandIn.fill(copy, source: source, kind: glass) }

            if info.metal {
                copy.contents = placeholder(size: presentation.bounds.size, scale: walk.scale)
                copy.contentsGravity = .resize
                copy.contentsScale = walk.scale
                copy.contentsRect = Self.unitRect
                copy.contentsCenter = Self.unitRect
            } else if let contents = copy.contents {
                if !isShareable(contents) {
                    copy.contents = nil
                } else if backingStoreTypeIDs.contains(CFGetTypeID(contents as AnyObject)) {
                    sharedBackingStoreLayers.add(source)
                }
            }

            copyMask(of: source, to: copy, walk: &walk)
            return copy
        }

        private func copyMask(of source: CALayer, to copy: MirrorNode, walk: inout Walk) {
            guard let mask = source.mask else { return }
            // A mask that renders nothing (hidden, transparent) shows nothing of the layer. The copy is hidden
            // rather than left out, since a portal hiding its source may already hold it.
            let records = walk.candidates.isRecording
            walk.candidates.isRecording = false
            copy.mask = mirror(mask, parent: .unknown, walk: &walk)
            walk.candidates.isRecording = records
            if copy.mask == nil { copy.isHidden = true }
        }

        /// The layer's place in window coordinates. nil when its subtree is left out of the frame: it clips to a
        /// rect outside the visible area, or sits far outside it. Otherwise whether its own bounds reach the
        /// visible area, and the space its sublayers live in. Anything it can't model is kept, not culled.
        private func place(_ layer: CALayer, info: ClassInfo, parentToWindow: CGAffineTransform, visible clip: CGRect) -> Placed? {
            let transform = layer.transform
            guard CATransform3DIsAffine(transform) else {
                return Placed(ownVisible: true, toWindow: nil, children: .unknown, geometry: nil)
            }
            let bounds = layer.bounds
            let anchor = layer.anchorPoint
            let position = layer.position
            let toWindow = CGAffineTransform(translationX: -(bounds.minX + anchor.x * bounds.width), y: -(bounds.minY + anchor.y * bounds.height))
                .concatenating(CATransform3DGetAffineTransform(transform))
                .concatenating(CGAffineTransform(translationX: position.x, y: position.y))
                .concatenating(parentToWindow)
            let frame = bounds.applying(toWindow)
            let visible = clip.insetBy(dx: -Self.cullMargin, dy: -Self.cullMargin)
            var reaches = frame.intersects(visible)
            if !reaches {
                if layer.masksToBounds { return nil }
                // Far cull: a non-clipping layer more than a visible-area's size outside it is left out with its whole
                // subtree, unvisited (off-screen pages and cells; on device it halved the build on large trees). A
                // sublayer positioned back on screen from there is dropped from the pixels, and from the mask walk
                // with it, so a wrong guess costs fidelity, never an unmasked pixel. A culled full-window cover is the
                // exception: what it hides goes unmasked, so the mask walk skips that frame.
                if !frame.intersects(visible.insetBy(dx: -visible.width, dy: -visible.height)) { return nil }
                reaches = ownExtent(layer, info: info).map { $0 != bounds && $0.applying(toWindow).intersects(visible) } ?? true
            }

            // Sublayers sit in bounds coordinates, then sublayerTransform and geometry flipping apply; culling
            // below stops rather than modelling either.
            let sublayerTransform = layer.sublayerTransform
            let geometry = Geometry(bounds: bounds, position: position, anchorPoint: anchor, transform: transform, sublayerTransform: sublayerTransform)
            guard CATransform3DIsIdentity(sublayerTransform), !layer.isGeometryFlipped else {
                return Placed(ownVisible: reaches, toWindow: toWindow, children: .unknown, geometry: geometry)
            }
            let visibleToChildren = layer.masksToBounds ? clip.intersection(frame) : clip
            return Placed(ownVisible: reaches, toWindow: toWindow, children: .known(toWindow: toWindow, visible: visibleToChildren), geometry: geometry)
        }

        /// The rect the layer draws its own pixels in (not its sublayers'), in its bounds coordinates, as the
        /// copy this mirror makes of it would draw them; nil when that can't be bounded (shadows, filters,
        /// shape paths, blur). Contents that don't scale to the bounds can spill past them.
        private func ownExtent(_ layer: CALayer, info: ClassInfo) -> CGRect? {
            if info.copiesWithInitLayer || info.kind == .shape || layer.filters != nil { return nil }
            if layer.shadowOpacity > 0, layer.shadowColor != nil { return nil }
            let bounds = layer.bounds
            let gravity = layer.contentsGravity
            guard !info.metal, let contents = layer.contents, gravity != .resize, gravity != .resizeAspect else { return bounds }
            return Self.contentsExtent(contents, gravity: gravity, bounds: bounds, contentsScale: layer.contentsScale, contentsRect: layer.contentsRect)
        }

        /// `ownExtent` for contents drawn with a gravity that doesn't scale them to the bounds.
        static func contentsExtent(_ contents: Any, gravity: CALayerContentsGravity, bounds: CGRect, contentsScale: CGFloat,
                                   contentsRect: CGRect) -> CGRect
        {
            let object = contents as AnyObject
            let typeID = CFGetTypeID(object)
            var size: CGSize
            if typeID == CGImage.typeID {
                let image = object as! CGImage
                size = CGSize(width: image.width, height: image.height)
            } else if typeID == IOSurfaceGetTypeID() {
                let surface = object as! IOSurfaceRef
                size = CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
            } else {
                // Backing stores are drawn by the layer itself at its own size.
                return bounds
            }
            let scale = contentsScale > 0 ? contentsScale : 1
            size = CGSize(width: size.width / scale * contentsRect.width, height: size.height / scale * contentsRect.height)
            if gravity == .resizeAspectFill, size.width > 0, size.height > 0 {
                let fill = max(bounds.width / size.width, bounds.height / size.height)
                size = CGSize(width: size.width * fill, height: size.height * fill)
            }
            return bounds.insetBy(dx: -max(0, size.width - bounds.width), dy: -max(0, size.height - bounds.height))
        }

        // The copy helpers set only what differs from a fresh layer's defaults: each set is a transaction write,
        // and most layers in a UI tree are plain, unrounded, unshadowed rectangles.

        private func copyGeometry(from presentation: CALayer, geometry: Geometry, source: CALayer, to copy: MirrorNode) {
            copy.bounds = geometry.bounds
            copy.position = geometry.position
            if geometry.anchorPoint != Self.defaultAnchor { copy.anchorPoint = geometry.anchorPoint }
            let anchorPointZ = presentation.anchorPointZ
            if anchorPointZ != 0 { copy.anchorPointZ = anchorPointZ }
            let zPosition = presentation.zPosition
            if zPosition != 0 { copy.zPosition = zPosition }
            let transform = geometry.transform
            if !CATransform3DIsIdentity(transform) {
                copy.transform = transform
                // Rotated or skewed edges cross output pixels diagonally.
                if transform.m12 != 0 || transform.m21 != 0 { copy.allowsEdgeAntialiasing = true }
            }
            if !CATransform3DIsIdentity(geometry.sublayerTransform) { copy.sublayerTransform = geometry.sublayerTransform }
            if presentation.masksToBounds, copy.kind != .transform { copy.masksToBounds = true }
            if !presentation.isDoubleSided { copy.isDoubleSided = false }
            if source.isGeometryFlipped { copy.isGeometryFlipped = true }
        }

        private func copyOpacity(from presentation: CALayer, to copy: MirrorNode) {
            if presentation.opacity != 1 { copy.opacity = presentation.opacity }
        }

        private func copyStyle(from presentation: CALayer, to copy: MirrorNode) {
            copyOpacity(from: presentation, to: copy)
            if let color = presentation.backgroundColor { copy.backgroundColor = color }
            let cornerRadii = Self.cornerRadiiKey?.changedValue(in: presentation)
            if presentation.cornerRadius != 0 || cornerRadii != nil {
                if presentation.cornerRadius.isNaN {
                    // UIKit's capsule radius; CARenderer draws a NaN radius square.
                    copy.cornerRadius = min(presentation.bounds.width, presentation.bounds.height) / 2
                } else if presentation.cornerRadius != 0 {
                    copy.cornerRadius = presentation.cornerRadius
                }
                if let cornerRadii { Self.cornerRadiiKey?.set(cornerRadii, on: copy) }
                copy.cornerCurve = presentation.cornerCurve
                copy.maskedCorners = presentation.maskedCorners
            }
            if presentation.borderWidth != 0 {
                copy.borderWidth = presentation.borderWidth
                copy.borderColor = presentation.borderColor
            }
            if presentation.shadowOpacity != 0 {
                copy.shadowColor = presentation.shadowColor
                copy.shadowOpacity = presentation.shadowOpacity
                copy.shadowOffset = presentation.shadowOffset
                copy.shadowRadius = presentation.shadowRadius
                copy.shadowPath = presentation.shadowPath.map(Self.detachedPath)
            }
        }

        private func copyContents(from presentation: CALayer, source: CALayer, info: ClassInfo, scale: CGFloat, to copy: MirrorNode) {
            // Also sets the rasterization scale of text and shape layers, which have no contents.
            if source.contentsScale != 1 { copy.contentsScale = source.contentsScale }
            let contents = presentation.contents ?? source.contents
            let drawsPixels = contents != nil || info.kind == .text || info.kind == .shape
            if drawsPixels, source.contentsScale > scale {
                // Minified from screen scale, the default filter drops thin strokes such as glyph stems; trilinear keeps them.
                copy.minificationFilter = .trilinear
            } else if source.minificationFilter != .linear {
                copy.minificationFilter = source.minificationFilter
            }
            guard let contents else { return }
            copy.contents = contents
            if source.contentsGravity != .resize { copy.contentsGravity = source.contentsGravity }
            if presentation.contentsRect != Self.unitRect { copy.contentsRect = presentation.contentsRect }
            if source.contentsCenter != Self.unitRect { copy.contentsCenter = source.contentsCenter }
            if source.magnificationFilter != .linear { copy.magnificationFilter = source.magnificationFilter }
            for key in Self.contentsKeys {
                if let value = key.changedValue(in: presentation) { key.set(value, on: copy) }
            }
        }

        private func copyEffects(from presentation: CALayer, source: CALayer, to copy: MirrorNode) {
            if source.allowsEdgeAntialiasing { copy.allowsEdgeAntialiasing = true }
            if !source.allowsGroupOpacity { copy.allowsGroupOpacity = false }
            if let filters = presentation.filters { copy.filters = filters.map(Self.detachedFilter) }
            if let filters = presentation.backgroundFilters { copy.backgroundFilters = filters.map(Self.detachedFilter) }
            if let filter = presentation.compositingFilter { copy.compositingFilter = Self.detachedFilter(filter) }
        }

        /// A copy of a filter the host can still change (filters are mutable through KVC) before the mirror is
        /// rendered. Values that can't be copied, such as a blend mode's name, are kept.
        static func detachedFilter(_ filter: Any) -> Any {
            guard let object = filter as? NSObject, object.responds(to: copyWithZone) else { return filter }
            return object.copy()
        }

        private static let copyWithZone = NSSelectorFromString("copyWithZone:")

        /// A path the host can't change before the mirror is rendered: it may be a `CGMutablePath`. Copying an
        /// immutable path retains it.
        static func detachedPath(_ path: CGPath) -> CGPath {
            path.copy() ?? path
        }

        private func plainCopy(_ presentation: CALayer, kind: MirrorNode.Kind, source: CALayer) -> MirrorNode {
            let copy = MirrorNode(kind: kind, source: source)
            switch kind {
            case .gradient:
                let gradient = presentation as! CAGradientLayer
                copy.colors = gradient.colors
                copy.locations = gradient.locations
                copy.startPoint = gradient.startPoint
                copy.endPoint = gradient.endPoint
                copy.type = gradient.type
            case .text:
                let text = presentation as! CATextLayer
                copy.string = text.string
                copy.font = text.font
                copy.fontSize = text.fontSize
                copy.foregroundColor = text.foregroundColor
                copy.alignmentMode = text.alignmentMode
                copy.isWrapped = text.isWrapped
                copy.truncationMode = text.truncationMode
            case .shape:
                let shape = presentation as! CAShapeLayer
                copy.path = shape.path.map(Self.detachedPath)
                copy.fillColor = shape.fillColor
                copy.strokeColor = shape.strokeColor
                copy.lineWidth = shape.lineWidth
                copy.fillRule = shape.fillRule
                copy.lineCap = shape.lineCap
                copy.lineJoin = shape.lineJoin
                copy.lineDashPattern = shape.lineDashPattern
                copy.lineDashPhase = shape.lineDashPhase
                copy.miterLimit = shape.miterLimit
                copy.strokeStart = shape.strokeStart
                copy.strokeEnd = shape.strokeEnd
            case .plain, .transform:
                break
            }
            return copy
        }

        /// `[cls alloc]` + `initWithLayer:` through the runtime: Swift can't call a non-required initializer on a
        /// metatype. alloc's +1 is consumed by init; init's result is returned retained.
        private func initLayerCopy(_ source: CALayer) -> CALayer? {
            let cls: AnyClass = type(of: source)
            guard let allocated = (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
                  let copy = (allocated as AnyObject).perform(NSSelectorFromString("initWithLayer:"), with: source)?.takeRetainedValue() as? CALayer,
                  type(of: copy) == cls, copy.superlayer == nil, (copy.sublayers ?? []).isEmpty, copy.mask == nil
            else { return nil }
            copy.delegate = nil
            return copy
        }

        private func classInfo(_ cls: AnyClass, maskableLayerClass: ((AnyClass) -> Bool)?) -> ClassInfo {
            let key = ObjectIdentifier(cls)
            if let cached = classInfoCache[key], cached.isMaskableLayer != nil || maskableLayerClass == nil { return cached }
            var info = classInfoCache[key] ?? makeClassInfo(cls)
            info.isMaskableLayer = maskableLayerClass?(cls)
            classInfoCache[key] = info
            return info
        }

        private func makeClassInfo(_ cls: AnyClass) -> ClassInfo {
            let chain = Self.classChain(cls)
            return ClassInfo(kind: MirrorNode.kind(ofClassChain: chain),
                             unmirrorable: chain.contains { Self.unmirrorableClasses.contains($0) },
                             portal: chain.contains(Self.portalClass),
                             glassShape: chain.contains(Self.glassShapeClass),
                             signedDistanceField: chain.contains { $0.hasPrefix(Self.signedDistanceFieldPrefix) },
                             metal: chain.contains("CAMetalLayer"),
                             copiesWithInitLayer: chain.contains { Self.initLayerClasses.contains($0) },
                             presentationSafe: Self.isPresentationSafe(cls),
                             isAppDefined: CALayer.isAppDefined(cls))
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
        private static func presented(_ layer: CALayer) -> CALayer {
            (isPresentationSafe(type(of: layer)) ? layer.presentation() : nil) ?? layer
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

        /// Whether a copy sharing `contents` can show pixels written after the mask walk.
        static func isWrittenInPlace(_ contents: Any) -> Bool {
            let typeID = CFGetTypeID(contents as AnyObject)
            return typeID == IOSurfaceGetTypeID() || privateTypeName(typeID).map(inPlaceContentTypes.contains) ?? false
        }

        private static func privateTypeName(_ typeID: CFTypeID) -> String? {
            typeID <= maxDescribableTypeID ? CFCopyTypeIDDescription(typeID) as String? : nil
        }

        private func isShareable(_ contents: Any) -> Bool {
            let object = contents as AnyObject
            let typeID = CFGetTypeID(object)
            let shareableType = shareableTypeIDs[typeID] ?? {
                let description = Self.privateTypeName(typeID)
                let shareable = typeID == CGImage.typeID || typeID == IOSurfaceGetTypeID()
                    || Self.shareablePrivateContentTypes.contains(description ?? "")
                if description == Self.backingStoreType { backingStoreTypeIDs.insert(typeID) }
                shareableTypeIDs[typeID] = shareable
                return shareable
            }()
            if shareableType { return true }
            let cls: AnyClass = type(of: object)
            let key = ObjectIdentifier(cls)
            if let cached = shareableClasses[key] { return cached }
            let shareable = Self.shareablePrivateContentClasses.contains(NSStringFromClass(cls))
            shareableClasses[key] = shareable
            return shareable
        }

        // MARK: - Metal placeholder

        /// Grey with stripes and a label, so it isn't mistaken for a privacy mask. At most `maxPlaceholderPixels` on its
        /// longer side, keeping the layer's aspect ratio; stripes and label are sized to that bitmap.
        private func placeholder(size layerSize: CGSize, scale: CGFloat) -> CGImage? {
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

    extension CALayer {
        /// Whether this layer is `ancestor` or sits somewhere under it.
        func isInside(_ ancestor: CALayer) -> Bool {
            var current: CALayer? = self
            while let layer = current {
                if layer === ancestor { return true }
                current = layer.superlayer
            }
            return false
        }
    }
#endif
