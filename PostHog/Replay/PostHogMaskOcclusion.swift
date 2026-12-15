#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import UIKit

    /// Masks are painted over the finished screenshot, so a masked view behind other content would also black out what
    /// sits in front of it: a full-screen masked backdrop blacks out the whole frame. Where an opaque view in front hides
    /// a masked view, the masked pixels aren't in the screenshot, so the mask is cut there. Every check fails closed:
    /// anything that might let the masked view show through keeps the mask.
    extension PostHogReplayIntegration {
        /// An opaque view in front of a masked view, and the window rect cut out of the mask behind it.
        struct MaskOccluder: Equatable {
            let owner: ObjectIdentifier
            /// Held so `owner`'s address can't be reused by another view between the two settle samples.
            let view: UIView
            let rect: CGRect
            /// The masked views it's cut out of: a masked view moved in front of it or behind it changes them.
            var cut: Set<ObjectIdentifier> = []
            /// The masked views in `cut`, held for the same reason as `view`.
            var cutObjects: [AnyObject] = []

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.owner == rhs.owner && lhs.rect == rhs.rect && lhs.cut == rhs.cut
            }
        }

        struct WeakObject {
            weak var object: AnyObject?
        }

        /// An occluder as the last settled capture found it, held weakly so a view removed since isn't kept alive.
        struct SettledOccluder {
            weak var view: UIView?
            let rect: CGRect
            let cut: Set<ObjectIdentifier>
            /// The masked views in `cut`: while they're alive, no other view can have their addresses.
            let cutObjects: [WeakObject]

            init(_ occluder: MaskOccluder) {
                view = occluder.view
                rect = occluder.rect
                cut = occluder.cut
                cutObjects = occluder.cutObjects.map(WeakObject.init)
            }

            func matches(_ occluder: MaskOccluder) -> Bool {
                view === occluder.view && rect == occluder.rect && cut == occluder.cut
                    && cutObjects.allSatisfy { $0.object != nil }
            }
        }

        struct MaskOcclusion {
            /// The regions' rects, without the parts opaque views in front of them hide.
            let rects: [CGRect]
            /// The occluders cut out, in paint order. Two settle samples must agree on them before the cut is used.
            let occluders: [MaskOccluder]
        }

        /// A region cut into more pieces than this keeps its whole rect.
        static let maxOcclusionPieces = 32
        /// Occluders smaller than this on either side aren't cut out: they'd split masks into slivers for little gain.
        static let minOccluderSide: CGFloat = 8
        /// Pulled in from the occluder's edges, so its anti-aliased edge pixels, which blend in what's behind, stay masked.
        static let occluderEdgeInset: CGFloat = 1
        /// Only a mask covering at least this share of the window is cut. A mask that size is what blacks out a screen;
        /// cutting smaller ones gains little and costs a walk of the window on every capture.
        static let minCutRegionShare: CGFloat = 0.25

        /// Main thread. `regions` are `window`'s, from `collectMaskedRegions`, measured now. Nil when nothing is cut.
        func maskOcclusion(of regions: [MaskedRegion], in window: UIWindow) -> MaskOcclusion? {
            let minArea = window.bounds.width * window.bounds.height * Self.minCutRegionShare
            var regionIndices: [ObjectIdentifier: [Int]] = [:]
            var regionViews: [UIView] = []
            for (index, region) in regions.enumerated() where region.inline == .owned {
                guard let view = region.object as? UIView, region.rect.width * region.rect.height >= minArea else { continue }
                if regionIndices[region.owner] == nil { regionViews.append(view) }
                regionIndices[region.owner, default: []].append(index)
            }
            // An app-defined layer's presentation can't be copied safely.
            guard !regionIndices.isEmpty, !window.layer.isAppDefined, let windowPresentation = window.layer.presentation()
            else { return nil }
            // A replicator draws copies of a masked view that no mask covers, and wherever they land, the full mask of a
            // region they land in is all that hides them.
            if regions.contains(where: { region in
                Self.isReplicated((region.object as? UIView)?.layer ?? (region.object as? CALayer))
            }) {
                return nil
            }

            var walk = MaskOcclusionWalk(window: window, windowPresentation: windowPresentation, regions: regions,
                                         regionIndices: regionIndices, regionViews: regionViews)
            walk.visit(window, clip: window.bounds, ancestorsDrawAsIs: true, appDefinedAbove: false)
            walk.voidOccludersUnderSamplers(in: window.layer)
            let occluders = walk.appliedOccluders
            guard !occluders.isEmpty else { return nil }

            var rects: [CGRect] = []
            for (index, region) in regions.enumerated() {
                rects += walk.pieces(of: index) ?? [region.rect]
            }
            return MaskOcclusion(rects: rects, occluders: occluders)
        }

        /// Whether a replicator at or above `layer` draws copies of it.
        fileprivate static func isReplicated(_ layer: CALayer?) -> Bool {
            var current = layer
            while let ancestor = current {
                if ancestor is CAReplicatorLayer { return true }
                current = ancestor.superlayer
            }
            return false
        }

        /// The settle check's sample of one window: its masked regions, and the occluders cut out of them.
        struct SettleSample {
            let regions: [MaskedRegion]?
            let occlusion: MaskOcclusion?
        }

        /// Main thread. `layers` are the screen's windows, bottom first.
        func settleSamples(of layers: [UIWindow]) -> [SettleSample] {
            layers.map { layer in
                let regions = collectMaskedRegions(in: layer)
                return SettleSample(regions: regions, occlusion: regions.flatMap { maskOcclusion(of: $0, in: layer) })
            }
        }

        /// Main thread, a settle window after `sentinels` were sampled from the same `layers`. Each window's band and the
        /// rects to mask it with. Cuts are made only when every window is rendered with `drawHierarchy` (all bands allow
        /// `.fidelity`): it draws what the screen last showed, which the occluders were checked against. And only with
        /// the occluders the last settled capture also found: an occluder committed just before the first sample may
        /// not be drawn yet when a slow frame (a new screen's first) takes longer than the settle window.
        /// `uncutMaskRects` are the same rects without the cuts, for masking the windows below: their uploaded images
        /// don't have this window's occluders on top.
        func settledMasks(since sentinels: [SettleSample], in layers: [UIWindow])
            -> (bands: [SettleBand], maskRects: [[CGRect]?], uncutMaskRects: [[CGRect]?])
        {
            let regionsNow = layers.map { collectMaskedRegions(in: $0) }
            let verdicts = zip(sentinels, regionsNow).map { Self.settleVerdict(before: $0.regions, after: $1) }
            let rendersWithFidelity = verdicts.allSatisfy(\.band.usesFidelity)
            var settled: [ObjectIdentifier: [SettledOccluder]] = [:]
            let maskRects = layers.indices.map { index -> [CGRect]? in
                let regions = regionsNow[index]
                let window = ObjectIdentifier(layers[index])
                let previous = lastSettledOccluders[window] ?? []
                return Self.settledMaskRects(verdict: verdicts[index], regions: regions,
                                             occlusionBefore: rendersWithFidelity ? sentinels[index].occlusion : nil)
                {
                    guard let now = regions.flatMap({ self.maskOcclusion(of: $0, in: layers[index]) }) else { return nil }
                    // Only a capture whose two samples agree is settled, so only it vouches for the next one.
                    if now.occluders == sentinels[index].occlusion?.occluders {
                        settled[window] = now.occluders.map(SettledOccluder.init)
                    }
                    let held = now.occluders.count == previous.count && zip(previous, now.occluders).allSatisfy { $0.matches($1) }
                    return held ? now : nil
                }
            }
            lastSettledOccluders = settled
            let uncutMaskRects = zip(verdicts, regionsNow).map { $0.inflatedRects ?? $1?.map(\.rect) }
            return (verdicts.map(\.band), maskRects, uncutMaskRects)
        }

        /// The settled path's mask rects for one window: swept when the masks drifted; cut by occluders only when the masks
        /// held still and both samples found the same occluders in the same places, so they're where the screen last
        /// drew them; and as collected otherwise. `occlusionNow` is only measured when it can be used.
        static func settledMaskRects(verdict: (band: SettleBand, inflatedRects: [CGRect]?), regions: [MaskedRegion]?,
                                     occlusionBefore: MaskOcclusion?, occlusionNow: () -> MaskOcclusion?) -> [CGRect]?
        {
            if let inflated = verdict.inflatedRects { return inflated }
            let collected = regions?.map(\.rect)
            guard verdict.band == .still, let before = occlusionBefore, let now = occlusionNow(), now.occluders == before.occluders
            else { return collected }
            return now.rects
        }

        /// `rect` without `cuts`, or nil past `maxOcclusionPieces`.
        static func subtracting(_ cuts: [CGRect], from rect: CGRect) -> [CGRect]? {
            var pieces: [CGRect]? = [rect]
            for cut in cuts {
                pieces = pieces.flatMap { removing(cut, from: $0) }
            }
            return pieces
        }

        /// `pieces` without `cut`, or nil past `maxOcclusionPieces`: each piece that overlaps it becomes the up to four
        /// bands around the overlap.
        fileprivate static func removing(_ cut: CGRect, from pieces: [CGRect]) -> [CGRect]? {
            let remaining = pieces.flatMap { piece -> [CGRect] in
                let overlap = piece.intersection(cut)
                guard !overlap.isNull, !overlap.isEmpty else { return [piece] }
                var bands: [CGRect] = []
                if overlap.minY > piece.minY {
                    bands.append(CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: overlap.minY - piece.minY))
                }
                if overlap.maxY < piece.maxY {
                    bands.append(CGRect(x: piece.minX, y: overlap.maxY, width: piece.width, height: piece.maxY - overlap.maxY))
                }
                if overlap.minX > piece.minX {
                    bands.append(CGRect(x: piece.minX, y: overlap.minY, width: overlap.minX - piece.minX, height: overlap.height))
                }
                if overlap.maxX < piece.maxX {
                    bands.append(CGRect(x: overlap.maxX, y: overlap.minY, width: piece.maxX - overlap.maxX, height: overlap.height))
                }
                return bands
            }
            return remaining.count > maxOcclusionPieces ? nil : remaining
        }
    }

    /// Walks the window in paint order. A masked view becomes active once drawn; each opaque view drawn after it is cut out
    /// of its mask where they overlap. Model state is checked on the way down, to prune; before a cut is made, the
    /// presentation the screen shows is checked against it for the occluder and every ancestor, since `animationKeys()`
    /// misses an animation added without a key. Its opacity and shape checks are stricter than `PostHogPresentationCover`'s
    /// (pattern colours, exact presentation equality), so the two aren't shared.
    private struct MaskOcclusionWalk {
        let window: UIWindow
        let windowPresentation: CALayer
        let regions: [PostHogReplayIntegration.MaskedRegion]
        let regionIndices: [ObjectIdentifier: [Int]]
        /// The masked views and their ancestors: until a masked view is drawn, nothing else can cut or be cut.
        let pathToRegions: Set<ObjectIdentifier>
        /// Regions already drawn, so behind whatever is drawn next, and still being cut.
        private var active: [Int] = []
        /// What's left of each region cut so far, every cut applied; nil once it's too fragmented, so it keeps its whole rect.
        private var cutPieces: [Int: [CGRect]?] = [:]
        /// Each region's cuts, as indexes into `occluders`: rebuilt from when a sampler voids one.
        private var regionCuts: [Int: [Int]] = [:]
        private(set) var occluders: [PostHogReplayIntegration.MaskOccluder] = []
        /// Occluders a sampler overlaps, see `voidOccludersUnderSamplers(in:)`: not cut out.
        private var voided: Set<Int> = []
        /// The views from the window down to the one being visited.
        private var chain: [UIView] = []
        /// Each ancestor's checks, made once for all the occluders under it. The occluder's own check isn't kept: it also
        /// compares the background colour, which an ancestor doesn't need to match.
        private var presentationMatches: [ObjectIdentifier: Bool] = [:]
        private var orderMatches: [ObjectIdentifier: Bool] = [:]

        init(window: UIWindow, windowPresentation: CALayer, regions: [PostHogReplayIntegration.MaskedRegion],
             regionIndices: [ObjectIdentifier: [Int]], regionViews: [UIView])
        {
            self.window = window
            self.windowPresentation = windowPresentation
            self.regions = regions
            self.regionIndices = regionIndices
            var path: Set<ObjectIdentifier> = []
            for view in regionViews {
                var current: UIView? = view
                while let candidate = current, path.insert(ObjectIdentifier(candidate)).inserted {
                    current = candidate.superview
                }
            }
            pathToRegions = path
        }

        /// What's left of each region once the walk is done: nil for one that keeps its whole rect. While walking,
        /// `cutPieces` also holds cuts a sampler later voids; that only leaves more masked, as later cuts were measured
        /// against less of the region.
        func pieces(of index: Int) -> [CGRect]? {
            guard let cuts = regionCuts[index], let pieces = cutPieces[index] ?? nil else { return nil }
            guard cuts.contains(where: voided.contains) else { return pieces }
            let applied = cuts.filter { !voided.contains($0) }.map { occluders[$0].rect }
            return PostHogReplayIntegration.subtracting(applied, from: regions[index].rect)
        }

        /// The occluders not voided, in paint order: what two samples compare.
        var appliedOccluders: [PostHogReplayIntegration.MaskOccluder] {
            occluders.enumerated().filter { !voided.contains($0.offset) }.map(\.element)
        }

        /// `clip`: what the clipping ancestors let `view` draw into. `ancestorsDrawAsIs`: whether every ancestor's model
        /// draws its subtree unchanged. `appDefinedAbove`: whether an ancestor's layer is app-defined, so its presentation
        /// can't be read safely. `orderKnown`: whether every ancestor's paint order was read, so `view` is drawn where the
        /// walk visits it.
        mutating func visit(_ view: UIView, clip: CGRect, ancestorsDrawAsIs: Bool, appDefinedAbove: Bool, orderKnown: Bool = true) {
            let id = ObjectIdentifier(view)
            // Before any masked view is drawn, only the way to one matters.
            if active.isEmpty, !pathToRegions.contains(id) { return }
            guard view.isVisibleForMasking() else { return }
            // A `ph-no-capture` subtree is blocked whole, so nothing in it is cut or cuts.
            if view.isNoCapture() { return }

            let layer = view.layer
            let appDefined = appDefinedAbove || layer.isAppDefined
            let drawsAsIs = ancestorsDrawAsIs && Self.modelDrawsAsIs(layer)
            if drawsAsIs, view !== window, !active.isEmpty, let (rect, shown) = occluderRect(view, clip: clip, appDefined: appDefined) {
                cut(rect, by: view, shown: shown)
            }

            // A 3D transform can depth-sort a layer in front of siblings drawn after it, and a transform layer doesn't
            // flatten its sublayers, so they're depth-sorted against what's outside it.
            let selfOrderKnown = orderKnown && !(layer is CATransformLayer) && CATransform3DIsAffine(layer.transform)
            if let indices = regionIndices[id] {
                // A masked view's subviews are its own content: they're masked with it, never cut out of it. One whose
                // place in paint order is unknown may be drawn after anything that would cut it, so nothing does.
                if selfOrderKnown { active += indices }
                return
            }

            var childClip = clip
            var childrenDrawAsIs = drawsAsIs
            if drawsAsIs, view.clipsToBounds {
                if let (rect, _) = stableWindowRect(of: view, appDefined: appDefined),
                   let inset = Self.insetForCorners(rect, of: layer)
                {
                    childClip = clip.intersection(inset)
                } else {
                    childrenDrawAsIs = false
                }
            }
            let ordered = Self.paintOrder(of: view)
            // Subviews whose drawing order can't be read are still walked, but nothing in them cuts or is cut.
            if ordered == nil { childrenDrawAsIs = false }
            chain.append(view)
            for child in ordered ?? view.subviews {
                visit(child, clip: childClip, ancestorsDrawAsIs: childrenDrawAsIs, appDefinedAbove: appDefined,
                      orderKnown: selfOrderKnown && CATransform3DIsAffine(layer.sublayerTransform) && ordered != nil)
            }
            chain.removeLast()
        }

        /// What's left of an active region so far.
        private func uncut(_ index: Int) -> [CGRect] {
            guard let pieces = cutPieces[index] else { return [regions[index].rect] }
            return pieces ?? []
        }

        private mutating func cut(_ rect: CGRect, by view: UIView, shown: CALayer) {
            let hits = active.filter { index in
                uncut(index).contains { $0.intersects(rect) }
            }
            guard !hits.isEmpty, screenMatchesModel(for: view, shown: shown) else { return }
            let occluder = occluders.count
            occluders.append(.init(owner: ObjectIdentifier(view), view: view, rect: rect, cut: Set(hits.map { regions[$0].owner }),
                                   cutObjects: hits.map { regions[$0].object }))
            for index in hits {
                regionCuts[index, default: []].append(occluder)
                let remaining = PostHogReplayIntegration.removing(rect, from: uncut(index))
                cutPieces[index] = .some(remaining)
                // Too fragmented, so it keeps its whole rect, or nothing left: either way nothing more is cut from it.
                if remaining?.isEmpty ?? true { active.removeAll { $0 == index } }
            }
        }

        /// Voids every occluder a sampler overlaps, after the walk: one anywhere in the window, a view's layer or not, in
        /// front of the occluder or behind it, since telling which costs more than the cut is worth. A sampler draws
        /// pixels from elsewhere on screen, so it can carry a masked view's pixels into a cut: a backdrop (a blur, Liquid
        /// Glass) draws what's behind it, a compositing filter blends with it, a portal or replicant draws a copy of
        /// another view.
        mutating func voidOccludersUnderSamplers(in layer: CALayer) {
            // Hidden layers are walked too: one being shown may be drawn before its model says so.
            guard !occluders.isEmpty, voided.count < occluders.count else { return }
            if Self.isSampler(layer) {
                // A portal can draw its source outside its own bounds, and a replicator draws copies anywhere: they void
                // every cut.
                let anywhere = NSStringFromClass(type(of: layer)).contains("Portal")
                    || PostHogReplayIntegration.isReplicated(layer)
                let rect = anywhere ? CGRect.infinite
                    : layer.toPresentationRect(window).union(layer.convert(layer.bounds, to: window.layer))
                for (index, occluder) in occluders.enumerated() where occluder.rect.intersects(rect) {
                    voided.insert(index)
                }
            }
            layer.forEachSublayer { voidOccludersUnderSamplers(in: $0) }
        }

        private static let backdropLayerClass: AnyClass? = NSClassFromString("CABackdropLayer")

        private static func isSampler(_ layer: CALayer) -> Bool {
            if let backdropClass = backdropLayerClass, layer.isKind(of: backdropClass) { return true }
            if !(layer.backgroundFilters?.isEmpty ?? true) { return true }
            // Blends with what's under it: `destinationOut` and the like can clear an occluder's pixels.
            if layer.compositingFilter != nil { return true }
            // `CAPortalLayer`, and the `_UIReplicantLayer` of a `snapshotView`.
            let name = NSStringFromClass(type(of: layer))
            return name.contains("Portal") || name.contains("Replicant")
        }

        /// The part of `view` its own opaque background covers, and its presentation, or nil when it may let what's
        /// behind show.
        private func occluderRect(_ view: UIView, clip: CGRect, appDefined: Bool) -> (CGRect, CALayer)? {
            let layer = view.layer
            guard let background = layer.backgroundColor, background.alpha >= 1, background.pattern == nil,
                  let (windowRect, shown) = stableWindowRect(of: view, appDefined: appDefined),
                  let inset = Self.insetForCorners(windowRect, of: layer)
            else { return nil }
            let rect = inset
                .insetBy(dx: PostHogReplayIntegration.occluderEdgeInset, dy: PostHogReplayIntegration.occluderEdgeInset)
                .intersection(clip)
            guard !rect.isNull, rect.width >= PostHogReplayIntegration.minOccluderSide,
                  rect.height >= PostHogReplayIntegration.minOccluderSide
            else { return nil }
            return (rect, shown)
        }

        /// Whether the screen draws `view` and every ancestor as their models say: the presentation of each matches the
        /// model in everything that makes the occluder opaque and in front, and each ancestor's sublayers are committed
        /// in the order and at the `zPosition`s the walk used.
        private mutating func screenMatchesModel(for view: UIView, shown: CALayer) -> Bool {
            let layer = view.layer
            guard Self.drawsAsModeled(layer, shown: shown), shown.backgroundColor.map({ layer.backgroundColor == $0 }) ?? false
            else { return false }
            for ancestor in chain {
                guard ancestorDrawsAsModeled(ancestor.layer), orderMatchesModel(ancestor.layer) else { return false }
            }
            return true
        }

        private mutating func ancestorDrawsAsModeled(_ layer: CALayer) -> Bool {
            let id = ObjectIdentifier(layer)
            if let known = presentationMatches[id] { return known }
            let matches = layer.presentation().map { Self.drawsAsModeled(layer, shown: $0) } ?? false
            presentationMatches[id] = matches
            return matches
        }

        /// Whether `shown`, `layer`'s presentation, matches the model in what the walk relied on.
        private static func drawsAsModeled(_ layer: CALayer, shown: CALayer) -> Bool {
            shown.opacity == layer.opacity && shown.isHidden == layer.isHidden
                && CATransform3DEqualToTransform(shown.transform, layer.transform)
                && CATransform3DEqualToTransform(shown.sublayerTransform, layer.sublayerTransform)
                && shown.zPosition == layer.zPosition && shown.cornerRadius == layer.cornerRadius
                && cornerRadii(of: shown) == cornerRadii(of: layer)
                && shown.masksToBounds == layer.masksToBounds && (shown.mask == nil) == (layer.mask == nil)
                // What `modelDrawsAsIs` required of the model.
                && shown.compositingFilter == nil && (shown.filters?.isEmpty ?? true)
                && (shown.backgroundFilters?.isEmpty ?? true) && !shown.shouldRasterize && !isLeftOutOfScreenshots(shown)
        }

        private mutating func orderMatchesModel(_ layer: CALayer) -> Bool {
            let id = ObjectIdentifier(layer)
            if let known = orderMatches[id] { return known }
            let matches = layer.presentation().map { Self.committedInModelOrder(layer, shown: $0) } ?? false
            orderMatches[id] = matches
            return matches
        }

        /// Where `view` is on screen, or nil when that's uncertain: an app-defined layer in the chain, whose presentation
        /// can't be copied safely; a view not yet committed, so not yet on screen; or one whose model and presentation
        /// geometry disagree, so a change is on its way.
        private func stableWindowRect(of view: UIView, appDefined: Bool) -> (CGRect, CALayer)? {
            let layer = view.layer
            guard !appDefined, let presentation = layer.presentation() else { return nil }
            let model = layer.convert(layer.bounds, to: window.layer)
            let shown = presentation.convert(presentation.bounds, to: windowPresentation)
            return model == shown ? (shown, presentation) : nil
        }

        /// Rounded corners leave what's behind showing: pulled in by the largest radius on every side, whatever the
        /// corner curve or which corners are rounded, scaled as the layer is on screen. Nil when a radius can't be read.
        private static func insetForCorners(_ rect: CGRect, of layer: CALayer) -> CGRect? {
            var radius = layer.cornerRadius
            // UIKit's capsule radius.
            if radius.isNaN { radius = min(layer.bounds.width, layer.bounds.height) / 2 }
            guard let radii = cornerRadii(of: layer) else { return nil }
            radius = max(radius, radii.max() ?? 0)
            guard radius > 0 else { return rect }
            let bounds = layer.bounds
            let scale = max(bounds.width > 0 ? rect.width / bounds.width : 1, bounds.height > 0 ? rect.height / bounds.height : 1, 1)
            return rect.insetBy(dx: radius * scale, dy: radius * scale)
        }

        /// iOS 26 rounds UIKit's own views (button backgrounds, `cornerConfiguration`, sheets) per corner through this,
        /// leaving `cornerRadius` at 0. Nil where CALayer doesn't declare it.
        private static let cornerRadiiKey: String? = {
            let key = "cornerRadii"
            return CALayer.instancesRespond(to: NSSelectorFromString(key)) ? key : nil
        }()

        private static let defaultCornerRadii: NSObject? = cornerRadiiKey.flatMap { CALayer().value(forKey: $0) as? NSObject }

        /// The layer's per-corner radii (each corner's width and height), empty when unset, or nil when they're set
        /// but can't be read.
        private static func cornerRadii(of layer: CALayer) -> [CGFloat]? {
            guard let key = cornerRadiiKey else { return [] }
            let value = layer.value(forKey: key) as? NSObject
            if value == defaultCornerRadii || value == nil { return [] }
            // Four CGSizes, one per corner.
            guard let value = value as? NSValue else { return nil }
            var size = 0
            NSGetSizeAndAlignment(value.objCType, &size, nil)
            let count = 8
            guard size == count * MemoryLayout<CGFloat>.size else { return nil }
            var radii = [CGFloat](repeating: 0, count: count)
            radii.withUnsafeMutableBytes { value.getValue($0.baseAddress!, size: size) }
            return radii.allSatisfy(\.isFinite) ? radii : nil
        }

        /// Whether the layer's model draws itself and its sublayers unchanged: fully opaque, unmasked, unfiltered, not
        /// rasterized, not replicating or depth-sorting its sublayers, with no animation it reports, and axis-aligned,
        /// so its window rect is exactly what it covers.
        private static func modelDrawsAsIs(_ layer: CALayer) -> Bool {
            guard layer.opacity >= 1, !layer.isHidden, layer.mask == nil, layer.animationKeys() == nil, layer.compositingFilter == nil,
                  layer.filters?.isEmpty ?? true, layer.backgroundFilters?.isEmpty ?? true, !layer.shouldRasterize,
                  !(layer is CAReplicatorLayer), !(layer is CATransformLayer), !isLeftOutOfScreenshots(layer)
            else { return false }
            return isAxisAligned(layer.transform) && isAxisAligned(layer.sublayerTransform)
        }

        private static let disableUpdateMaskKey = "disableUpdateMask"

        /// Whether the layer is kept out of screenshots, as a secure text field's canvas is (and as apps that move their
        /// content into one rely on): `drawHierarchy` leaves it out, so what's behind it shows instead. Read only where
        /// the key exists, and counted as left out when it can't be read as a number.
        private static func isLeftOutOfScreenshots(_ layer: CALayer) -> Bool {
            guard layer.responds(to: NSSelectorFromString(disableUpdateMaskKey)) else { return false }
            guard let mask = layer.value(forKey: disableUpdateMaskKey) as? NSNumber else { return true }
            return mask.uint32Value != 0
        }

        private static func isAxisAligned(_ transform: CATransform3D) -> Bool {
            guard CATransform3DIsAffine(transform) else { return false }
            let affine = CATransform3DGetAffineTransform(transform)
            return affine.b == 0 && affine.c == 0 && affine.a != 0 && affine.d != 0
        }

        /// `view`'s subviews in the order Core Animation draws them: their layers' order under `view.layer`, sorted by
        /// `zPosition`. Layers can be reordered without UIKit knowing, so it's read off the layer tree. A subview's layer
        /// can sit one level down, in a plain layer that isn't a view's (UIKit wraps a presented controller's view in
        /// one). Nil when a subview's layer is anywhere else or its wrapper changes how it draws. Whether the screen shows
        /// that order is checked before a cut, in `orderMatchesModel`.
        private static func paintOrder(of view: UIView) -> [UIView]? {
            let subviews = view.subviews
            guard !subviews.isEmpty else { return [] }
            var byLayer: [ObjectIdentifier: UIView] = [:]
            for subview in subviews {
                byLayer[ObjectIdentifier(subview.layer)] = subview
            }
            // Each view with the zPosition Core Animation sorts it by among `view.layer`'s sublayers: its own, or its
            // wrapper's, which is 0.
            var ordered: [(view: UIView, zPosition: CGFloat)] = []
            ordered.reserveCapacity(subviews.count)
            var wrapped = true
            view.layer.forEachSublayer { sublayer in
                guard wrapped else { return }
                if let subview = byLayer.removeValue(forKey: ObjectIdentifier(sublayer)) {
                    ordered.append((subview, sublayer.zPosition))
                    return
                }
                var inside: [UIView] = []
                sublayer.forEachSublayer { inner in
                    if let subview = byLayer.removeValue(forKey: ObjectIdentifier(inner)) { inside.append(subview) }
                }
                guard !inside.isEmpty else { return }
                // A wrapper's zPosition would sort its whole group among its siblings.
                guard sublayer.zPosition == 0, isPlainWrapper(sublayer) else {
                    wrapped = false
                    return
                }
                ordered += sortedByZPosition(inside.map { ($0, $0.layer.zPosition) }).map { ($0, 0) }
            }
            guard wrapped, byLayer.isEmpty else { return nil }
            return sortedByZPosition(ordered)
        }

        /// The views in order of `zPosition`, keeping their order where it's equal, as Core Animation draws them.
        private static func sortedByZPosition(_ views: [(view: UIView, zPosition: CGFloat)]) -> [UIView] {
            guard views.contains(where: { $0.zPosition != 0 }) else { return views.map(\.view) }
            return views.enumerated()
                .sorted { ($0.element.zPosition, $0.offset) < ($1.element.zPosition, $1.offset) }
                .map(\.element.view)
        }

        /// Whether a layer wrapping subviews' layers draws them unchanged, on screen as in the model: it neither clips
        /// nor changes them, and its sublayers are committed in order.
        private static func isPlainWrapper(_ layer: CALayer) -> Bool {
            guard modelDrawsAsIs(layer), !layer.masksToBounds, !layer.isAppDefined, let shown = layer.presentation(),
                  drawsAsModeled(layer, shown: shown)
            else { return false }
            return committedInModelOrder(layer, shown: shown)
        }

        /// Whether `shown`, `layer`'s presentation, has the model's sublayers in the model's order and `zPosition`s, none
        /// with a 3D transform that could depth-sort it out of that order (an animation added without a key sets one on
        /// the presentation only). Reading `shown.sublayers` copies each one's presentation, so none may be app-defined.
        private static func committedInModelOrder(_ layer: CALayer, shown: CALayer) -> Bool {
            let model = layer.sublayers ?? []
            guard !model.contains(where: \.isAppDefined) else { return false }
            let committed = shown.sublayers ?? []
            return model.count == committed.count && zip(model, committed).allSatisfy { model, committed in
                committed.model() === model && committed.zPosition == model.zPosition
                    && CATransform3DIsAffine(model.transform) && CATransform3DIsAffine(committed.transform)
            }
        }
    }
#endif
