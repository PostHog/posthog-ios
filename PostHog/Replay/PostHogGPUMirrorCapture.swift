#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import IOSurface
    import Metal
    import QuartzCore
    import UIKit

    /// Screenshots a window by rendering a shallow copy of its presentation layer tree with `CARenderer` into a Metal
    /// texture, keeping all `CATransaction` commits on main so background queues never touch the live window context.
    ///
    /// Not reproduced: content hosted in another render context (`CALayerHost`), portals that don't show a source from
    /// this window either in place or on themselves, image-queue contents such as video, and `CAMetalLayer` pixels,
    /// which are drawn as a labelled placeholder.
    final class PostHogGPUMirrorCapture {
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
            /// `key` for `shouldArchiveValue(forKey:)`, nil for a key that check doesn't skip reads of. NSString-backed,
            /// so passing it back to Objective-C doesn't bridge it again.
            private let archiveKey: String?
            private let defaultValue: NSObject?
            private static let valueForKey = #selector(NSObject.value(forKey:))

            init?(_ name: String) {
                guard CALayer.instancesRespond(to: NSSelectorFromString(name)) else { return nil }
                self.name = name
                key = name as NSString
                // UIKit's layers archive contentsMultiplyColor while it's unset, so checking first would only add a call.
                archiveKey = name == "contentsMultiplyColor" ? nil : key as String
                defaultValue = CALayer().value(forKey: name) as? NSObject
            }

            /// The layer's value when it differs from a fresh layer's.
            func changedValue(in layer: CALayer) -> NSObject? {
                // A layer archives only the keys set on it: cheaper than reading a value KVC boxes, mostly to the default.
                if let archiveKey, !layer.shouldArchiveValue(forKey: archiveKey) { return nil }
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

        struct Walk {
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
            /// Nodes that recorded a live `CABackingStore`, so `freeze` knows in O(1) whether off-main copying is needed.
            var backingStoreNodes: [MirrorNode] = []
            /// The root's `containsAppDefinedLayer`: true once a layer the walk visits, or one under a layer or mask it
            /// doesn't walk, has an app-defined class.
            var containsAppDefinedLayer = false
            /// Whether a `ph-no-capture` view or a `postHogMask()` is drawn where a model puts it because its presentation,
            /// or that of a layer above it, has no place. Either can mask content beside it, which may be presented
            /// elsewhere, so the whole frame is masked.
            var hasUnplacedMask = false

            /// `layer` and everything under it, which the walk doesn't visit.
            mutating func noteUnwalked(_ layer: CALayer) {
                if !containsAppDefinedLayer, layer.containsAppDefinedLayer { containsAppDefinedLayer = true }
            }

            /// What `findMaskableLayers` visits under each view's layer the walk mirrors, and the views the walk meets.
            var candidates: PostHogLayerCandidateRecorder

            init(scale: CGFloat, root: CALayer, maskableLayerClass: ((AnyClass) -> Bool)?) {
                self.scale = scale
                self.root = root
                self.maskableLayerClass = maskableLayerClass
                candidates = PostHogLayerCandidateRecorder(recordsCandidates: maskableLayerClass != nil)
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
        /// What a view or layer draws into. Copied into a `CGImage` off-main in `prepareBackingStores` (before main-thread
        /// `materialize`) so `CARenderer` never receives the live store; tracked for a foreground redraw as a safety net
        /// if Core Animation discards it while suspended (see `redrawSharedBackingStores`).
        private static let backingStoreType = "CABackingStore"
        /// Shareable contents whose pixels their owner can write in place: an IOSurface, and Core Animation's wrapper of
        /// one, which hands its surface out. The frame reads them at encode, after the mask walk, so a cover placed over
        /// part of them can miss what moved there. A backing store swaps in its redrawn buffer, which
        /// `prepareBackingStores` would copy if a redraw ran before it, so the mask walk gives a partly covered copy a
        /// bitmap of it on main instead.
        private static let inPlaceContentTypes: Set<String> = ["CAIOSurface"]
        /// Shareable contents that are Objective-C objects, so they have no CF type of their own: SwiftUI draws text on
        /// Liquid Glass into a tinted image, and hands an `Image` layer its bitmap as a proxy wrapping one CGImage. Both
        /// are replaced, not redrawn in place, when the content changes.
        private static let shareablePrivateContentClasses: Set<String> = ["CATintedImage", "_SwiftUIProxyImage"]
        /// Core Foundation's own type IDs are small indexes into its class table. An Objective-C object reports
        /// whatever its `_cfTypeID` returns (IOSurface returns its class pointer), and `CFCopyTypeIDDescription` reads
        /// past the table and faults on an ID that size.
        private static let maxDescribableTypeID = CFTypeID(UInt16.max)
        static let maxPlaceholders = 8
        /// The copy stretches its placeholder to the layer, so the bitmap only needs to be big enough to read.
        static let maxPlaceholderPixels: CGFloat = 1024
        /// Slack around the visible rect so antialiased edges of a layer just outside it still render.
        private static let cullMargin: CGFloat = 1
        static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        private static let defaultAnchor = CGPoint(x: 0.5, y: 0.5)
        private static let resize = CALayerContentsGravity.resize.rawValue as NSString
        private static let resizeAspect = CALayerContentsGravity.resizeAspect.rawValue as NSString
        private static let linear = CALayerContentsFilter.linear.rawValue as NSString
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
        /// Host layers whose backing store a mirror copied, held weakly for the foreground redraw safety net.
        private let sharedBackingStoreLayers = NSHashTable<CALayer>.weakObjects()
        private var shareableClasses: [ObjectIdentifier: Bool] = [:]
        var placeholders: [TargetKey: CGImage] = [:]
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
        /// on main: both cost tens of ms that would otherwise land on the first capture's main-thread turn. All `CALayer`
        /// setup and teardown for the warm-up tree stays on main so no `CATransaction` commits off-main.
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
            let encodeGen = Self.encodeGeneration
            let finishWarming = { [self] in
                warming.removeValue(forKey: key)?.forEach { $0() }
            }
            DispatchQueue.global(qos: .utility).async { [self] in
                let target = makeTarget(key)
                DispatchQueue.main.async { [self] in
                    // `purge` already called this warm-up's completions back.
                    guard generation == purgeGeneration else { return }
                    guard let target else {
                        // Captures at this size create the renderer on main again, and fall back if that fails too.
                        failedKeys.insert(key)
                        finishWarming()
                        return
                    }
                    guard targets[key] == nil, Self.encodeGeneration == encodeGen else {
                        finishWarming()
                        return
                    }
                    target.attachWarmUpTreeOnMain()
                    // Running warm-up on `encodeQueue` lets `drainEncodeQueue()` skip or await it on `didEnterBackground`
                    // and serializes `CARenderer` renders on the shared `MTLCommandQueue`, though another size queues behind it.
                    Self.encodeQueue.async { [self] in
                        if Self.encodeGeneration == encodeGen {
                            target.renderWarmUpAndWait()
                        }
                        DispatchQueue.main.async { [self] in
                            // Always tear down the warm-up tree on main, even if `purge` overtook it.
                            target.detachWarmUpTreeOnMain()
                            guard generation == purgeGeneration else { return }
                            if Self.encodeGeneration == encodeGen, targets[key] == nil {
                                install(target, for: key)
                            }
                            finishWarming()
                        }
                    }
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

            /// Every mirror copy made so far (on main, during `materializeIfNeeded`) that is still alive.
            var copiesForTesting: [CALayer] {
                copiesForTestingLock.withLock { copiesTableForTesting.allObjects }
            }

            var copiesMadeForTesting: Int {
                copiesForTestingLock.withLock { copiesMadeCountForTesting }
            }

            /// Main thread. Whether a frame's mirror is still attached to a renderer.
            var hasAttachedFrameForTesting: Bool {
                targets.values.contains { $0.hasAttachedFrameForTesting }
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

        /// Main thread. Safety net that has every host layer whose backing store a mirror copied draw again on
        /// foregrounding, in case Core Animation discarded it while suspended without marking its layer for display
        /// (static text, an SVG). Not done by `purge`: a memory warning in the background would forget the layers
        /// before the app comes back.
        func redrawSharedBackingStores() {
            sharedBackingStoreLayers.allObjects.forEach { $0.setNeedsDisplay() }
        }

        #if TESTING
            var sharedBackingStoreLayersForTesting: [CALayer] { sharedBackingStoreLayers.allObjects }
        #endif

        // MARK: - Targets

        private func makeAndInstallTarget(_ key: TargetKey) -> Target? {
            guard let target = makeTarget(key) else { return nil }
            target.prepareWrapperOnMain()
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
            let place = Self.placed(presentation, of: root, walk: &walk)
            let isPlain = CATransform3DIsIdentity(place.sublayerTransform) && !presentation.isGeometryFlipped
            // Window coordinates are the root's bounds coordinates, the space mask rects are measured in.
            let space: Space = isPlain ? .known(toWindow: .identity, visible: place.bounds) : .unknown
            guard let copy = mirror(root, parent: .unknown, childSpace: space, walk: &walk) else { return nil }
            // The texture shows the window's bounds wherever its frame sits on screen, as the mask rects do.
            copy.anchorPoint = .zero
            copy.position = place.bounds.origin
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
            let shown = animating ? (source.presentation() ?? source) : source
            if source.isHidden || shown.isHidden || shown.opacity == 0 {
                walk.culled.insert(ObjectIdentifier(source))
                walk.noteUnwalked(source)
                return nil
            }
            let shownPlace = animating ? Self.placed(shown, of: source, walk: &walk) : source

            var ownVisible = true
            var placedGeometry: Geometry?
            var childSpace = rootChildSpace ?? .unknown
            // The root's bounds are window coordinates.
            var toWindow: CGAffineTransform? = childSpace.isKnown ? .identity : nil
            if case let .known(parentToWindow, visible) = parent {
                guard let placed = place(shown, at: shownPlace, info: info, parentToWindow: parentToWindow, visible: visible) else {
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
                let presentation = (animating || !info.presentationSafe) ? shown : (source.presentation() ?? source)
                let presentationPlace = presentation === shown ? shownPlace : Self.placed(presentation, of: source, walk: &walk)
                return mirrorPortal(source, presentation: presentation, geometry: Geometry.read(presentationPlace), info: info, walk: &walk)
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

            let presentation = (animating || !info.presentationSafe) ? shown : (source.presentation() ?? source)
            let presentationPlace = presentation === shown ? shownPlace : Self.placed(presentation, of: source, walk: &walk)
            let placement = toWindow.map { PostHogInlineMask.Placement(toWindow: $0, hasPlainSublayers: childSpace.isKnown) }
            let presentationGeometry = (presentation === shown ? placedGeometry : nil) ?? Geometry.read(presentationPlace)
            let copy = makeCopy(of: source, presentation: presentation, geometry: presentationGeometry, info: info, placement: placement, walk: &walk)
            if !children.isEmpty { copy.sublayers = children }
            // Placed from the model, copied from the presentation: where they differ (a change not yet committed),
            // this subtree's copies don't sit where the placement says.
            if placement != nil, presentation !== shown, !presentationGeometry.isSame(as: placedGeometry ?? Geometry.read(shownPlace)) {
                walk.copies.forgetPlacements(from: firstCopy)
            }
            return copy
        }

        private func mirrorChildren(of source: CALayer, info: ClassInfo, space: Space, walk: inout Walk) -> [MirrorNode] {
            let enclosingGlass = walk.glass
            if info.copiesWithInitLayer, PostHogGlassStandIn.isGlassBackground(source) { walk.glass = PostHogGlassStandIn.kind(of: source) }
            defer { walk.glass = enclosingGlass }
            var children: [MirrorNode] = []
            source.forEachSublayer { child in
                if let childCopy = mirror(child, parent: space, walk: &walk) {
                    children.append(childCopy)
                }
            }
            return children
        }

        private func mirrorPortal(_ portal: CALayer, presentation: CALayer, geometry: Geometry, info: ClassInfo, walk: inout Walk) -> MirrorNode? {
            guard let content = portalContent(portal, walk: &walk) else { return nil }
            let copy = makeCopy(of: portal, presentation: presentation, geometry: geometry, info: info, walk: &walk)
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

        /// `geometry` holds `presentation`'s values, or the model's while `presentation`'s position or bounds are NaN (see
        /// `placed`), so neither is read from `presentation`.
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
            copyStyle(from: presentation, bounds: geometry.bounds, to: copy)
            copyContents(from: presentation, source: source, info: info, scale: walk.scale, to: copy)
            if !glassBackground { copyEffects(from: presentation, source: source, to: copy) }
            // CARenderer draws nothing for a signed-distance-field layer, so a `destIn` meant to shape glass with it
            // would erase everything under it instead.
            if info.signedDistanceField { copy.compositingFilter = nil }
            if info.glassShape, let glass = walk.glass { PostHogGlassStandIn.fill(copy, source: source, kind: glass) }

            if info.metal {
                copy.contents = placeholder(size: geometry.bounds.size, scale: walk.scale)
                copy.contentsGravity = .resize
                copy.contentsScale = walk.scale
                copy.contentsRect = Self.unitRect
                copy.contentsCenter = Self.unitRect
            } else if let contents = copy.contents {
                if !isShareable(contents) {
                    copy.contents = nil
                } else if backingStoreTypeIDs.contains(CFGetTypeID(contents as AnyObject)) {
                    sharedBackingStoreLayers.add(source)
                    copy.setBackingStoreContents(contents)
                    walk.backingStoreNodes.append(copy)
                    walk.copies.recordMutable(copy)
                } else if Self.isWrittenInPlace(contents) {
                    walk.copies.recordMutable(copy)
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
        private func place(_ layer: CALayer, at place: CALayer, info: ClassInfo, parentToWindow: CGAffineTransform, visible clip: CGRect) -> Placed? {
            let transform = place.transform
            guard CATransform3DIsAffine(transform) else {
                return Placed(ownVisible: true, toWindow: nil, children: .unknown, geometry: nil)
            }
            let bounds = place.bounds
            let anchor = place.anchorPoint
            let position = place.position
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
                reaches = ownExtent(layer, bounds: bounds, info: info).map { $0 != bounds && $0.applying(toWindow).intersects(visible) } ?? true
            }

            // Sublayers sit in bounds coordinates, then sublayerTransform and geometry flipping apply; culling
            // below stops rather than modelling either.
            let sublayerTransform = place.sublayerTransform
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
        private func ownExtent(_ layer: CALayer, bounds: CGRect, info: ClassInfo) -> CGRect? {
            if info.copiesWithInitLayer || info.kind == .shape || layer.filters != nil { return nil }
            if layer.shadowOpacity > 0, layer.shadowColor != nil { return nil }
            guard !info.metal, let contents = layer.contents, let gravity = layer.contentsGravityName,
                  !gravity.isEqual(Self.resize), !gravity.isEqual(Self.resizeAspect) else { return bounds }
            return Self.contentsExtent(contents, gravity: CALayerContentsGravity(rawValue: gravity as String), bounds: bounds,
                                       contentsScale: layer.contentsScale, contentsRect: layer.contentsRect)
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

        private func copyStyle(from presentation: CALayer, bounds: CGRect, to copy: MirrorNode) {
            copyOpacity(from: presentation, to: copy)
            if let color = presentation.backgroundColor { copy.backgroundColor = color }
            let cornerRadii = Self.cornerRadiiKey?.changedValue(in: presentation)
            if presentation.cornerRadius != 0 || cornerRadii != nil {
                if presentation.cornerRadius.isNaN {
                    // UIKit's capsule radius; CARenderer draws a NaN radius square.
                    copy.cornerRadius = min(bounds.width, bounds.height) / 2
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
            } else if let filter = source.minificationFilterName, !filter.isEqual(Self.linear) {
                copy.minificationFilter = CALayerContentsFilter(rawValue: filter as String)
            }
            guard let contents else { return }
            copy.contents = contents
            if let gravity = source.contentsGravityName, !gravity.isEqual(Self.resize) { copy.contentsGravity = .init(rawValue: gravity as String) }
            if presentation.contentsRect != Self.unitRect { copy.contentsRect = presentation.contentsRect }
            if source.contentsCenter != Self.unitRect { copy.contentsCenter = source.contentsCenter }
            if let filter = source.magnificationFilterName, !filter.isEqual(Self.linear) { copy.magnificationFilter = .init(rawValue: filter as String) }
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
                // CAShapeLayer's setter stores its own immutable copy; a subclass's getter may return the host's mutable path.
                copy.path = type(of: shape) == CAShapeLayer.self ? shape.path : shape.path.map(Self.detachedPath)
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
