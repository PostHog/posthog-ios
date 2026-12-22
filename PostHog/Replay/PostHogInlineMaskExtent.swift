#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import QuartzCore
    import UIKit

    extension PostHogInlineMask {
        /// A copy in an `ExtentTree`.
        struct ExtentEntry {
            let copy: MirrorNode
            /// Where the copy's own drawing can reach, in window coordinates: the bounding box when rotated, or Core
            /// Animation's conversion where the mirror couldn't place the copy (3D or flipped geometry, or through a
            /// portal). The whole window when that drawing can't be bounded.
            let frame: CGRect
            /// `frame` cut to the rects its own and its ancestors' `masksToBounds` and masks confine it to; nil when one of
            /// those masks draws content or can't be bounded by a rect, so where its colour shows isn't known.
            let visibleFrame: CGRect?
            /// Whether `visibleFrame` is the shape its colour shows in: false when the copy or a clipping ancestor is
            /// rotated, skewed or moved in 3D, where a frame is only the bounding box of its shape.
            let showsAsRect: Bool
            /// Bounds-to-window map, when affine and sublayers sit unchanged in bounds, so a cover can be placed.
            let coverable: CGAffineTransform?
            /// Where its shadow, cast by its whole subtree, can reach in window coordinates; nil when it casts none.
            var shadow: CGRect?
            /// `frame` and `shadow` with every descendant's: a zero-size layer (a portal source) still reaches what it holds.
            var subtreeFrame: CGRect
            /// The index past its last descendant: in pre-order, a subtree is the range up to it.
            var subtreeEnd: Int
        }

        /// What a copy's ancestors pass down to it in an `ExtentTree`.
        fileprivate struct Ancestry {
            let isDrawn: Bool
            let fadesApart: Bool
            /// Where they let it show, in window coordinates; nil when one's mask can't be bounded by a rect.
            let clip: CGRect?
            /// Whether `clip` is exactly the shape they let it show in, not a bounding box of a rotated one.
            let clipsToRect: Bool
        }

        /// The mirror flattened in paint order (the window's pre-order), with each copy's window place. A masked view
        /// is painted before its reporter's overlay; UI above it, in any host, after.
        struct ExtentTree {
            private(set) var entries: [ExtentEntry] = []
            private let root: MirrorNode
            private let tracked: Set<ObjectIdentifier>
            /// Where each drawn tracked copy sits in paint order.
            private var drawn: [ObjectIdentifier: Int] = [:]
            /// Entries with a non-zero `zPosition`, or moved in depth inside a `CATransformLayer`. Either reorders only
            /// among siblings, since copies flatten their subtree.
            private var layered: [(index: Int, parent: Int?)] = []

            /// nil when the root lands nowhere finite, so no extent can be located in it. `tracked` are the copies whose
            /// drawn place is looked up: reporters', and rect-only regions'.
            init?(root: MirrorNode, copies: CopyIndex, tracked: Set<ObjectIdentifier>) {
                self.root = root
                self.tracked = tracked
                entries.reserveCapacity(copies.count)
                let bounds = copies.windowFrame(of: root, root: root, local: root.bounds)
                let frame = collect(root, parent: nil, from: Ancestry(isDrawn: true, fadesApart: false, clip: bounds, clipsToRect: true), copies: copies)
                guard !frame.isNull, frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite else { return nil }
            }

            /// Entries `rect` reaches in paint order, up to the reporter's own copy unless a `zPosition` can reorder
            /// them against it. `ordered` is false when it can, or when the reporter's copy isn't drawn here.
            func entries(reachedBy rect: CGRect, reporter copies: Set<ObjectIdentifier>) -> (indices: [Int], ordered: Bool) {
                // The last copy: a portal painted earlier can show the reporter while its source is still drawn.
                let reporterIndex = copies.compactMap { drawn[$0] }.max()
                let reordered = reporterIndex.map { reporter in layered.contains { canReorder($0, against: reporter, in: rect) } } ?? false
                let end = reordered ? entries.count : reporterIndex ?? entries.count
                var indices: [Int] = []
                var index = 0
                while index < end {
                    let entry = entries[index]
                    guard entry.subtreeFrame.intersects(rect) else {
                        index = entry.subtreeEnd
                        continue
                    }
                    if entry.frame.intersects(rect) || entry.shadow?.intersects(rect) == true { indices.append(index) }
                    index += 1
                }
                return (indices, reporterIndex != nil && !reordered)
            }

            /// The entries of the drawn `copies`, placed as the mirror drew them; a hidden copy isn't drawn.
            func drawnEntries(of copies: Set<ObjectIdentifier>) -> [ExtentEntry] {
                copies.compactMap { drawn[$0].map { entries[$0] } }
            }

            /// A `zPosition` moves a layer only among its siblings. So it changes what's painted before the reporter only
            /// when its parent is on the reporter's branch: it's the branch itself, or a sibling of it whose subtree
            /// reaches the extent. Anywhere else, it reorders a subtree that's wholly before or after the reporter.
            private func canReorder(_ layered: (index: Int, parent: Int?), against reporter: Int, in rect: CGRect) -> Bool {
                guard let parent = layered.parent, isOnBranch(parent, of: reporter) else { return false }
                return isOnBranch(layered.index, of: reporter) || entries[layered.index].subtreeFrame.intersects(rect)
            }

            /// A `CATransformLayer` sorts its sublayers by depth, so a 3D transform reorders them as a `zPosition` does.
            private static func movesInDepth(_ layer: MirrorNode) -> Bool {
                guard layer.superlayer?.kind == .transform else { return false }
                return layer.anchorPointZ != 0 || layer.transform.m43 != 0 || !CATransform3DIsAffine(layer.transform)
            }

            /// Whether the entry is the reporter or one of its ancestors: in pre-order, the reporter lies in its subtree.
            private func isOnBranch(_ index: Int, of reporter: Int) -> Bool {
                index <= reporter && reporter < entries[index].subtreeEnd
            }

            /// Appends the layer and its subtree in pre-order, and returns the subtree's frame. Hidden copies are kept: a
            /// portal hides the source it shows, and what's masked there has to be masked in the portal's copy too.
            private mutating func collect(_ layer: MirrorNode, parent: Int?, from ancestry: Ancestry, copies: CopyIndex) -> CGRect {
                let isDrawn = ancestry.isDrawn && !layer.isHidden
                // An ancestor's ungrouped opacity fades its descendants' covers apart from their content too.
                let fadesApart = ancestry.fadesApart || PostHogInlineMask.fadesApart(layer)
                let placement = copies.placement(of: layer)
                let frame = reach(of: layer, copies: copies)
                let index = entries.count
                let coverable = fadesApart ? nil : placement.flatMap { $0.hasPlainSublayers ? $0.toWindow : nil }
                let ownClip = layer.mask.map { maskClip($0, of: layer, copies: copies) } ?? CGRect.infinite
                let clip = ancestry.clip.flatMap { parent in ownClip.map { parent.intersection($0) } }
                let isAxisAligned = placement.map { $0.toWindow.b == 0 && $0.toWindow.c == 0 } ?? false
                let clipsToRect = ancestry.clipsToRect && (isAxisAligned || (layer.mask == nil && !layer.masksToBounds))
                entries.append(ExtentEntry(copy: layer, frame: frame, visibleFrame: clip.map { frame.intersection($0) },
                                           showsAsRect: clipsToRect && isAxisAligned, coverable: coverable, shadow: nil,
                                           subtreeFrame: frame, subtreeEnd: index + 1))
                if isDrawn, tracked.contains(ObjectIdentifier(layer)) { drawn[ObjectIdentifier(layer)] = index }
                if isDrawn, layer.zPosition != 0 || Self.movesInDepth(layer) { layered.append((index, parent)) }
                let bounds = layer.masksToBounds ? copies.windowFrame(of: layer, root: root, local: layer.bounds) : CGRect.infinite
                let sublayers = Ancestry(isDrawn: isDrawn, fadesApart: fadesApart, clip: clip.map { $0.intersection(bounds) },
                                         clipsToRect: clipsToRect)
                var subtreeFrame = frame
                for sublayer in layer.sublayers ?? [] {
                    subtreeFrame = subtreeFrame.union(collect(sublayer, parent: index, from: sublayers, copies: copies))
                }
                if let shadow = shadowReach(of: layer, subtree: subtreeFrame, copies: copies) {
                    entries[index].shadow = shadow
                    subtreeFrame = subtreeFrame.union(shadow)
                }
                entries[index].subtreeFrame = subtreeFrame
                entries[index].subtreeEnd = entries.count
                return subtreeFrame
            }

            /// Where the layer's own drawing can reach in the window.
            private func reach(of layer: MirrorNode, copies: CopyIndex) -> CGRect {
                copies.windowFrame(of: layer, root: root, local: PostHogInlineMask.drawnRect(layer))
            }

            /// Where `mask` lets `layer` show, in window coordinates: what the mask draws, mapped through its geometry. nil
            /// when it draws content or a shape path, whose shape the colour would take, or its transform isn't affine.
            private func maskClip(_ mask: MirrorNode, of layer: MirrorNode, copies: CopyIndex) -> CGRect? {
                guard !PostHogInlineMask.maskDrawsContent(mask), !PostHogInlineMask.drawsContent(mask),
                      CATransform3DIsAffine(mask.transform) else { return nil }
                let bounds = mask.bounds
                let anchor = CGPoint(x: bounds.minX + mask.anchorPoint.x * bounds.width, y: bounds.minY + mask.anchorPoint.y * bounds.height)
                let toLayer = CGAffineTransform(translationX: -anchor.x, y: -anchor.y)
                    .concatenating(mask.affineTransform())
                    .concatenating(CGAffineTransform(translationX: mask.position.x, y: mask.position.y))
                return copies.windowFrame(of: layer, root: root, local: PostHogInlineMask.drawnRect(mask).applying(toLayer))
            }

            /// Where the layer's shadow can reach in the window: its `shadowPath`, or the window frame of everything it
            /// holds (`subtree`), offset and blurred. The whole window when that isn't finite; clipped away by `masksToBounds`.
            private func shadowReach(of layer: MirrorNode, subtree: CGRect, copies: CopyIndex) -> CGRect? {
                guard !layer.masksToBounds, layer.shadowOpacity > 0, PostHogInlineMask.isVisible(layer.shadowColor) else { return nil }
                let offset = layer.shadowOffset
                // A Gaussian blur fades out within three radii.
                let blur = layer.shadowRadius * 3
                let reach: CGRect
                if let path = layer.shadowPath {
                    let local = path.boundingBox.offsetBy(dx: offset.width, dy: offset.height).insetBy(dx: -blur, dy: -blur)
                    reach = copies.windowFrame(of: layer, root: root, local: local)
                } else {
                    guard !subtree.isNull else { return nil }
                    // The outset in window units, for a scaled or rotated copy.
                    let outset = blur + max(abs(offset.width), abs(offset.height))
                    let bounds = layer.bounds
                    let own = copies.windowFrame(of: layer, root: root, local: bounds)
                    let widened = copies.windowFrame(of: layer, root: root, local: bounds.insetBy(dx: -outset, dy: -outset))
                    let margin = max(own.minX - widened.minX, widened.maxX - own.maxX, own.minY - widened.minY, widened.maxY - own.maxY)
                    reach = subtree.insetBy(dx: -margin, dy: -margin)
                }
                guard !reach.isNull, reach.minX.isFinite, reach.minY.isFinite, reach.width.isFinite, reach.height.isFinite else { return root.bounds }
                return reach
            }
        }

        /// How a copy the extent reaches is masked.
        enum ExtentTreatment {
            /// Its content, as the walk masks it.
            case redact(Kind)
            /// A backdrop draws what's behind it: covered over the extent, or hidden.
            case backdrop
            /// Colour of its own and nothing else to mask (or already masked): black.
            case color(strippingFirst: Bool)

            var redactsContent: Bool {
                if case .redact = self { return true }
                return false
            }
        }

        /// Rounding slack for extent containment, so edge-aligned copies count as inside.
        fileprivate static let extentTolerance: CGFloat = 0.5

        /// Whether `frame` covers `rect` and reaches past it on at least one side, as an enclosing view's background does:
        /// its colour already shows around the extent. A frame on the extent's own may be the masked view's, whose colour
        /// can be the data. `frame` is where the colour shows, after clipping, not where it's drawn.
        static func encloses(_ frame: CGRect, _ rect: CGRect) -> Bool {
            let inside = rect.insetBy(dx: -extentTolerance, dy: -extentTolerance)
            return frame.insetBy(dx: -extentTolerance, dy: -extentTolerance).contains(rect) && !inside.contains(frame)
        }

        /// Whether the copy draws content of its own: contents, a shape, text or a pattern background.
        static func drawsContent(_ copy: MirrorNode) -> Bool {
            copy.contents != nil || copy.path != nil || copy.string != nil
                || copy.backgroundColor?.pattern != nil
        }

        /// Whether the copy shows colour of its own without content: a background, border, gradient or shadow.
        static func drawsColor(_ copy: MirrorNode) -> Bool {
            isVisible(copy.backgroundColor) || copy.borderWidth > 0 && isVisible(copy.borderColor)
                || copy.colors?.isEmpty == false || copy.shadowOpacity > 0 && isVisible(copy.shadowColor)
        }

        /// Whether a sublayer can cover the copy's content: a blend could let the content through it, and ungrouped
        /// opacity fades the two apart. A filter or a plain or shape mask applies to the cover and the content together. A
        /// mask drawn from content would cut the cover into that content's shape, so its copy is replaced whole instead.
        static func layerAllowsCover(_ copy: MirrorNode) -> Bool {
            copy.compositingFilter == nil && (copy.mask.map { !maskDrawsContent($0) } ?? true) && !fadesApart(copy)
        }

        /// Whether the copy's opacity applies per sublayer rather than to their composite.
        static func fadesApart(_ copy: MirrorNode) -> Bool {
            copy.opacity < 1 && !copy.allowsGroupOpacity
        }

        /// Whether an ancestor's ungrouped opacity fades the copy's sublayers apart from its content.
        static func ancestorFadesApart(_ copy: MirrorNode) -> Bool {
            var ancestor = copy.superlayer
            while let layer = ancestor {
                if fadesApart(layer) { return true }
                ancestor = layer.superlayer
            }
            return false
        }

        /// Whether `node` is attached under `root` with neither itself nor any ancestor up to `root` hidden.
        static func isDrawn(_ node: MirrorNode, root: MirrorNode) -> Bool {
            var current: MirrorNode? = node
            while let layer = current {
                if layer.isHidden { return false }
                if layer === root { return true }
                current = layer.superlayer
            }
            return false
        }

        /// Whether `node` is a `CALayer.mask` or inside a mask's sublayer tree.
        static func isMaskSubtree(_ node: MirrorNode) -> Bool {
            var current: MirrorNode? = node
            while let layer = current {
                if let parent = layer.superlayer, parent.mask === layer { return true }
                current = layer.superlayer
            }
            return false
        }

        /// The rect, in bounds coordinates, the copy's own drawing can reach: its bounds, or past them for a shape's
        /// path and stroke and contents that don't scale to the bounds. A filter's spread (a blur's fringe) isn't counted.
        static func drawnRect(_ copy: MirrorNode) -> CGRect {
            let bounds = copy.bounds
            guard !copy.masksToBounds else { return bounds }
            var rect = bounds
            let gravity = copy.contentsGravity
            if let contents = copy.contents, gravity != .resize, gravity != .resizeAspect {
                rect = PostHogGPUMirrorCapture.contentsExtent(contents, gravity: gravity, bounds: bounds, contentsScale: copy.contentsScale,
                                                              contentsRect: copy.contentsRect)
            }
            if let path = copy.path {
                // A stroke reaches half its width past the path, and a miter join up to `miterLimit` half-widths; a
                // square cap stays within twice.
                let outset = copy.lineWidth / 2 * max(copy.miterLimit, 2)
                rect = rect.union(path.boundingBox.insetBy(dx: -outset, dy: -outset))
            }
            return rect
        }

        /// The part of `rect` (window coordinates) to cover in a copy placed by `toWindow`, in its bounds coordinates:
        /// out to whole output pixels at `scale` plus `outset` more, and clipped to the bounds unless the content can spill past them.
        static func hole(_ rect: CGRect, in copy: MirrorNode, toWindow: CGAffineTransform, scale: CGFloat, outset: CGFloat = 0) -> CGRect? {
            guard abs(toWindow.a * toWindow.d - toWindow.b * toWindow.c) > .ulpOfOne, scale > 0 else { return nil }
            // A cover edge inside a pixel would leave that pixel to rounding.
            let pixels = rect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.insetBy(dx: -outset, dy: -outset)
            let local = pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale).concatenating(toWindow.inverted()))
            let hole = local.intersection(drawnRect(copy))
            return hole.isNull || hole.isEmpty ? nil : hole
        }

        /// A shadow can show the shape of what casts it, from outside the extent.
        static func dropShadow(of entry: ExtentEntry, castInto rect: CGRect) {
            guard entry.shadow?.intersects(rect) == true, entry.copy.shadowOpacity != 0 else { return }
            entry.copy.shadowOpacity = 0
        }

        /// Black over `hole`, painted over the copy's own background and content and under its sublayers. Its border
        /// and shadow are drawn past any sublayer, so they turn black and off all round.
        static func cover(_ hole: CGRect, in copy: MirrorNode) {
            let cover = MirrorNode(kind: .plain)
            cover.frame = hole
            cover.backgroundColor = black
            copy.insertSublayer(cover, at: 0)
            blackOut(copy, .edges)
        }
    }

    extension PostHogInlineMask.Pass {
        private struct Tracked {
            let region: Int
            let copies: Set<ObjectIdentifier>
        }

        private struct TrackedRegions {
            var reporters: [Tracked] = []
            var uncopiedReporters: [Int] = []
            var rectOnly: [Tracked] = []
        }

        /// Masks what's painted under each drawn reporter copy before it, and places each rect-only region where the
        /// mirror draws its copies (shadow included): the live rect can span the window while an ancestor the
        /// presentation tree can't be read through moves. Extent reporters with no copy in the mirror keep their rect
        /// and only pin mutable backing stores (or black out written-in-place contents) intersecting that rect on main
        /// before `materialize`, leaving non-mutable layers untouched and skipping `ExtentTree` when no tracked region
        /// needs it. Returns the regions masked inline and, by index, drawn rects for rect-only regions or outset rects
        /// for uncopied extent reporters over a downsampled pin. A region with no drawn copy keeps its rect.
        mutating func redactExtents(_ regions: [PostHogReplayIntegration.MaskedRegion]) -> (masked: Set<Int>, drawnRects: [Int: [CGRect]]) {
            guard let root else { return ([], [:]) }
            let trackedRegions = tracked(regions)
            let outputFrame = CGRect(origin: .zero, size: root.bounds.size)
            // A full-frame rect already blacks out the whole output image in the rect pass. Keep off-screen rects so a
            // mirrored layer spanning past the window edge is still pinned before it can redraw on screen.
            let uncopiedRects = trackedRegions.uncopiedReporters.compactMap { regionIndex -> (Int, CGRect)? in
                let rect = regions[regionIndex].rect
                guard !rect.isNull, !rect.isEmpty, !rect.contains(outputFrame) else { return nil }
                return (regionIndex, rect)
            }
            var masked: Set<Int> = []
            var drawnRects: [Int: [CGRect]] = [:]
            // Flattened once, and only when a tracked region needs it.
            let tracked = (trackedRegions.reporters + trackedRegions.rectOnly).reduce(into: Set<ObjectIdentifier>()) { $0.formUnion($1.copies) }
            if !tracked.isEmpty, let tree = PostHogInlineMask.ExtentTree(root: root, copies: index, tracked: tracked) {
                for region in trackedRegions.rectOnly {
                    let reach = tree.drawnEntries(of: region.copies).map { $0.frame.union($0.shadow ?? .null) }
                    if !reach.isEmpty { drawnRects[region.region] = reach }
                }
                for reporter in trackedRegions.reporters {
                    let drawn = tree.drawnEntries(of: reporter.copies)
                    guard !drawn.isEmpty else {
                        hedgeLog("[Session Replay] Mask reporter not drawn in the mirror; masking its measured rect.")
                        redactExtent(regions[reporter.region].rect, in: tree, reporter: reporter.copies)
                        continue
                    }
                    // Each copy is its own extent, ordered against itself: a portal draws the reporter again elsewhere.
                    for entry in drawn {
                        redactExtent(entry.frame, in: tree, reporter: [ObjectIdentifier(entry.copy)])
                    }
                }
                #if TESTING
                    mask.extentStatsForTesting.count = trackedRegions.reporters.count
                #endif
                masked = Set(trackedRegions.reporters.map(\.region))
            }
            for (regionIndex, rect) in uncopiedRects {
                hedgeLog("[Session Replay] Mask reporter has no copy in the mirror; pinning mutable contents under its measured rect.")
                if let outset = pinMutableContents(under: rect, in: root, outputFrame: outputFrame) {
                    drawnRects[regionIndex] = [outset]
                }
            }
            return (masked, drawnRects)
        }

        /// Main thread. Freezes every drawn live backing store intersecting `rect` (and all its sibling copies), or
        /// blacks out written-in-place contents, without touching non-mutable layers. Returns a 1-output-pixel outset rect
        /// when an intersecting store is downsampled and the outset rect intersects `outputFrame`.
        private mutating func pinMutableContents(under rect: CGRect, in root: MirrorNode, outputFrame: CGRect) -> CGRect? {
            guard !index.mutableCopies.isEmpty else { return nil }
            var resampled = false
            for node in index.mutableCopies {
                guard !visited.contains(ObjectIdentifier(node)),
                      PostHogInlineMask.isDrawn(node, root: root)
                else { continue }
                let frame = index.windowFrame(of: node, root: root, local: PostHogInlineMask.drawnRect(node))
                let frameUnknown = frame.isNull || !frame.minX.isFinite || !frame.minY.isFinite || !frame.width.isFinite || !frame.height.isFinite
                guard frameUnknown || frame.intersects(rect) else { continue }
                if node.pinnedDownsampled { resampled = true }
                let source = index.source(of: node)
                let allCopies = source.map { index.copies(of: $0) } ?? [node]
                if node.contents.map(PostHogGPUMirrorCapture.isWrittenInPlace) == true {
                    blackOutGroup(allCopies)
                    continue
                }
                guard node.liveBackingStore != nil else { continue }
                let group = allCopies.filter { PostHogInlineMask.isDrawn($0, root: root) }
                guard let pinnedResampled = pinBackingStores(group) else {
                    blackOutGroup(allCopies)
                    continue
                }
                resampled = resampled || pinnedResampled
            }
            guard resampled, scale > 0, scale.isFinite else { return nil }
            let outsetRect = rect
                .applying(CGAffineTransform(scaleX: scale, y: scale))
                .integral
                .insetBy(dx: -1, dy: -1)
                .applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            guard outsetRect.minX.isFinite, outsetRect.minY.isFinite,
                  outsetRect.width.isFinite, outsetRect.height.isFinite,
                  outsetRect.intersects(outputFrame)
            else { return nil }
            return outsetRect
        }

        private mutating func blackOutGroup(_ group: [MirrorNode]) {
            for sibling in group {
                visited.insert(ObjectIdentifier(sibling))
                if PostHogInlineMask.isMaskSubtree(sibling) {
                    // Opaque black has alpha 1.0 and would reveal pixels the mask hid; clear and hide it instead.
                    sibling.isHidden = true
                    sibling.contents = nil
                    sibling.backgroundColor = nil
                    sibling.sublayers = []
                } else {
                    PostHogInlineMask.blackOut(sibling, [.content, .fill, .colors, .edges])
                }
            }
        }

        /// The reporter and rect-only regions with a copy in the mirror (and their copies), plus extent reporters with
        /// no copy in the mirror.
        private func tracked(_ regions: [PostHogReplayIntegration.MaskedRegion]) -> TrackedRegions {
            var result = TrackedRegions()
            for (regionIndex, region) in regions.enumerated() where region.inline != .owned {
                guard let layer = (region.object as? UIView)?.layer ?? (region.object as? CALayer) else { continue }
                let copies = Set(index.copies(of: layer).map(ObjectIdentifier.init))
                if copies.isEmpty {
                    if case .extent = region.inline, isExtentEnabled {
                        result.uncopiedReporters.append(regionIndex)
                    }
                    continue
                }
                let tracked = Tracked(region: regionIndex, copies: copies)
                switch region.inline {
                case .owned: break
                case .extent: if isExtentEnabled { result.reporters.append(tracked) }
                case .rectOnly, .portal: result.rectOnly.append(tracked)
                }
            }
            return result
        }

        private var isExtentEnabled: Bool {
            #if TESTING
                mask.isExtentEnabledForTesting
            #else
                true
            #endif
        }

        /// Masks what the extent reaches before the reporter, whichever view drew it: content as the walk does, and
        /// colour black. Partly inside, the layer is covered over the extent, or replaced whole when it can't be. Later
        /// paint is kept. Each copy's other copies, where a portal shows its source again, are masked the same way.
        private mutating func redactExtent(_ rect: CGRect, in tree: PostHogInlineMask.ExtentTree, reporter: Set<ObjectIdentifier>) {
            let reached = tree.entries(reachedBy: rect, reporter: reporter)
            #if TESTING
                if !reached.ordered { mask.extentStatsForTesting.unordered += 1 }
            #endif
            let inside = rect.insetBy(dx: -PostHogInlineMask.extentTolerance, dy: -PostHogInlineMask.extentTolerance)
            // Under a mask drawn from content or a shape, what's blacked out shows in that content's shape, text included, on any
            // background kept around it: then no background is kept, and the extent is black under the mask's shape too.
            // The same when blacking out inner geometry would draw it on the kept background.
            let keepsEnclosing = !reached.indices.contains { tree.entries[$0].visibleFrame == nil }
                && !showsInnerGeometry(reached.indices, in: tree, under: rect)
            // The end of a subtree a redaction hid.
            var skipUntil = 0
            for entryIndex in reached.indices where entryIndex >= skipUntil {
                let entry = tree.entries[entryIndex]
                let copy = entry.copy
                PostHogInlineMask.dropShadow(of: entry, castInto: rect)
                let source = index.source(of: copy)
                guard let treatment = extentTreatment(of: entry, under: rect, source: source, keepsEnclosing: keepsEnclosing) else { continue }
                let others = source.map { index.copies(of: $0).filter { $0 !== copy } } ?? []
                let isPartial = !inside.contains(entry.frame)
                let kind: PostHogInlineMask.Kind
                switch treatment {
                case .backdrop:
                    if maskBackdrop(entry, under: rect, others: others) { skipUntil = entry.subtreeEnd }
                    continue
                case let .redact(redacted): kind = redacted
                case .color: kind = .container
                }
                if isPartial, coverPartially(entry, under: rect, kind: kind, others: others) { continue }
                if maskWhole(copy, others: others, treatment: treatment, kind: kind, replacing: isPartial) {
                    skipUntil = entry.subtreeEnd
                }
                #if TESTING
                    if isPartial { mask.extentStatsForTesting.replaced += 1 }
                #endif
            }
        }

        /// Whether blacking out what the extent reaches would draw a shape smaller than the extent on a kept background:
        /// any treated copy that isn't text, which draws as rows, or a flat rect covering the whole extent, whose outline is
        /// the extent's. A backdrop could show anything, so it counts. Text inside the extent hides its sublayers.
        private func showsInnerGeometry(_ indices: [Int], in tree: PostHogInlineMask.ExtentTree, under rect: CGRect) -> Bool {
            let inside = rect.insetBy(dx: -PostHogInlineMask.extentTolerance, dy: -PostHogInlineMask.extentTolerance)
            var skipUntil = 0
            for entryIndex in indices where entryIndex >= skipUntil {
                let entry = tree.entries[entryIndex]
                switch extentTreatment(of: entry, under: rect, source: index.source(of: entry.copy), keepsEnclosing: true) {
                case nil: continue
                case .backdrop: return true
                case .redact(.label), .redact(.textField), .redact(.textView), .redact(.unreadableText):
                    if inside.contains(entry.frame) { skipUntil = entry.subtreeEnd }
                case .redact, .color:
                    let tolerance = -PostHogInlineMask.extentTolerance
                    guard entry.showsAsRect, entry.visibleFrame?.insetBy(dx: tolerance, dy: tolerance).contains(rect) == true else { return true }
                }
            }
            return false
        }

        /// Masks a backdrop, which the walk's redaction doesn't: covered over the extent, or hidden. Whether the copy's
        /// subtree was hidden.
        private mutating func maskBackdrop(_ entry: PostHogInlineMask.ExtentEntry, under rect: CGRect, others: [MirrorNode]) -> Bool {
            guard !coverPartially(entry, under: rect, kind: .container, others: others) else { return false }
            // Hidden only where no cover can be placed: hiding takes its sublayers, outside the extent too.
            ([entry.copy] + others).forEach { hide($0) }
            return true
        }

        /// Masks the whole copy and each other copy of its source not masked yet. Whether `copy`'s subtree was hidden.
        private mutating func maskWhole(_ copy: MirrorNode, others: [MirrorNode], treatment: PostHogInlineMask.ExtentTreatment,
                                        kind: PostHogInlineMask.Kind, replacing: Bool) -> Bool
        {
            let source = index.source(of: copy)
            for other in others where !visited.contains(ObjectIdentifier(other)) || !treatment.redactsContent {
                _ = maskWhole(other, source: source, treatment: treatment, kind: kind, replacing: replacing)
            }
            return maskWhole(copy, source: source, treatment: treatment, kind: kind, replacing: replacing)
        }

        /// Masks the whole copy: black, or its content as the walk does. Whether its subtree was hidden with it.
        private mutating func maskWhole(_ copy: MirrorNode, source: CALayer?, treatment: PostHogInlineMask.ExtentTreatment,
                                        kind: PostHogInlineMask.Kind, replacing: Bool) -> Bool
        {
            guard case let .color(strippingFirst) = treatment else {
                let hid = redactOwnContent(copy, source: source, as: kind, replacingWhole: replacing)
                PostHogInlineMask.blackOut(copy, [.colors, .edges])
                return hid
            }
            visited.insert(ObjectIdentifier(copy))
            PostHogInlineMask.blackOut(copy, strippingFirst ? [.content, .colors, .edges] : [.colors, .edges])
            return false
        }

        /// nil when the copy shows nothing of its own under `rect` (only its shadow reached it), or only the colour of
        /// a flat, rectangular enclosing background, when `keepsEnclosing`. Copies already masked keep their redaction and only lose their colour.
        private func extentTreatment(of entry: PostHogInlineMask.ExtentEntry, under rect: CGRect, source: CALayer?,
                                     keepsEnclosing: Bool) -> PostHogInlineMask.ExtentTreatment?
        {
            guard entry.frame.intersects(rect) else { return nil }
            let copy = entry.copy
            // Only colour seen around the extent is a background: clipping can leave it on the extent's own rect.
            let enclosing = keepsEnclosing && entry.showsAsRect && !PostHogInlineMask.drawsContent(copy)
                && entry.visibleFrame.map { PostHogInlineMask.encloses($0, rect) } ?? false
            let drawsColor = PostHogInlineMask.drawsColor(copy) && !enclosing
            if visited.contains(ObjectIdentifier(copy)) {
                return drawsColor ? .color(strippingFirst: false) : nil
            }
            if copy.isBackdrop { return .backdrop }
            let kind = kind(of: copy, source: source)
            if PostHogInlineMask.drawsContent(copy) || kind.isTextInput { return .redact(kind) }
            return drawsColor ? .color(strippingFirst: true) : nil
        }

        /// Covers the part of a partly reached copy under `rect`, and the same part of its other copies; false when only
        /// replacing it whole is safe, as for contents written in place, which can move out from under the cover.
        private mutating func coverPartially(_ entry: PostHogInlineMask.ExtentEntry, under rect: CGRect, kind: PostHogInlineMask.Kind,
                                             others: [MirrorNode]) -> Bool
        {
            guard kind.allowsCover, let toWindow = entry.coverable, PostHogInlineMask.layerAllowsCover(entry.copy),
                  !(entry.copy.contents.map(PostHogGPUMirrorCapture.isWrittenInPlace) ?? false),
                  let resampled = pinBackingStore(of: entry.copy, others: others)
            else { return false }
            let hole = PostHogInlineMask.hole(rect, in: entry.copy, toWindow: toWindow, scale: scale, outset: resampled ? 1 : 0)
            apply(hole, to: entry.copy, others: others)
            return true
        }

        /// Whether `other` can take the same bounds-space cover as `copy` (otherwise `apply` blacks it out whole).
        private static func canCover(_ other: MirrorNode, matching copy: MirrorNode) -> Bool {
            other.bounds == copy.bounds && CATransform3DIsIdentity(other.sublayerTransform) && !other.isGeometryFlipped
                && PostHogInlineMask.layerAllowsCover(other) && !PostHogInlineMask.ancestorFadesApart(other)
        }

        /// Covers the hole in `copy` and in each other copy of its source: a hole in bounds coordinates is the same
        /// part of the source in every copy. A copy whose bounds or sublayer space differs, or that can't take a cover
        /// (an ancestor's ungrouped opacity included), is blacked out whole.
        private mutating func apply(_ hole: CGRect?, to copy: MirrorNode, others: [MirrorNode]) {
            guard let hole else { return }
            PostHogInlineMask.cover(hole, in: copy)
            for other in others {
                if Self.canCover(other, matching: copy) {
                    PostHogInlineMask.cover(hole, in: other)
                } else {
                    visited.insert(ObjectIdentifier(other))
                    PostHogInlineMask.blackOut(other, [.content, .fill, .colors, .edges])
                }
            }
        }

        private struct PinnedStore {
            let store: AnyObject
            let size: CGSize
            let gravity: CALayerContentsGravity
            let scale: CGFloat
            let rect: CGRect
            let center: CGRect
            let image: CGImage
            let pinnedScale: CGFloat
            let resampled: Bool
        }

        /// Main thread. Gives `copy` and each coverable sibling copy sharing a backing store a bitmap of the buffer it
        /// shows now: a host redraw swaps the store's buffers in place, and `prepareBackingStores` copies it only later
        /// on `encodeQueue`, so a redraw before then would show new content under covers placed for the old. Nil when
        /// one can't be drawn within the budget or has a contents transform; true when one was drawn below its own scale,
        /// whose coarser pixels can blend across the cover's edge.
        private mutating func pinBackingStore(of copy: MirrorNode, others: [MirrorNode]) -> Bool? {
            pinBackingStores([copy] + others.filter { Self.canCover($0, matching: copy) })
        }

        private mutating func pinBackingStores(_ nodes: [MirrorNode]) -> Bool? {
            // The bitmap is drawn upright into bounds, which a contents transform would turn or move again.
            for node in nodes where node.liveBackingStore != nil {
                if PostHogGPUMirrorCapture.contentsTransformKey.flatMap({ $0.changedValue(in: node) }) != nil {
                    return nil
                }
            }
            var resampled = false
            var shared: PinnedStore?
            for node in nodes {
                if node.pinnedDownsampled { resampled = true }
                guard let store = node.liveBackingStore else { continue }
                if let shared,
                   shared.store === (store as AnyObject),
                   node.bounds.size == shared.size,
                   node.contentsGravity == shared.gravity,
                   node.contentsScale == shared.scale,
                   node.contentsRect == shared.rect,
                   node.contentsCenter == shared.center,
                   !shared.resampled || shared.pinnedScale >= requiredPinScale(for: node) - 0.001
                {
                    node.applyPinnedBackingStore(shared.image, scale: shared.pinnedScale, resampled: shared.resampled)
                    resampled = resampled || shared.resampled
                    continue
                }
                let remainingBytes = PostHogInlineMask.maxCacheBytes - pinnedBytes
                let maxPixels = min(PostHogInlineMask.maxBitmapBytes, remainingBytes) / 4
                let originalGravity = node.contentsGravity
                let originalScale = node.contentsScale
                let originalRect = node.contentsRect
                let originalCenter = node.contentsCenter
                guard maxPixels > 0,
                      let pinned = node.pinBackingStore(captureScale: scale, maxPixels: maxPixels, toWindow: resolvedToWindow(for: node))
                else { return nil }
                pinnedBytes += pinned.bytes
                resampled = resampled || pinned.resampled
                if shared == nil, let image = node.contents, CFGetTypeID(image as AnyObject) == CGImage.typeID {
                    // swiftlint:disable:next force_cast
                    shared = PinnedStore(store: store as AnyObject, size: node.bounds.size, gravity: originalGravity,
                                         scale: originalScale, rect: originalRect, center: originalCenter,
                                         image: image as! CGImage, pinnedScale: node.contentsScale, resampled: pinned.resampled)
                }
            }
            return resampled
        }

        private func resolvedToWindow(for node: MirrorNode) -> CGAffineTransform? {
            node.placement?.toWindow ?? root.flatMap { node.affineTransform(to: $0) }
        }

        private func requiredPinScale(for node: MirrorNode) -> CGFloat {
            MirrorNode.copyPixelScale(
                contentsScale: node.contentsScale,
                contentsGravity: node.contentsGravity,
                toWindow: resolvedToWindow(for: node),
                captureScale: scale
            )
        }

        private mutating func hide(_ copy: MirrorNode) {
            copy.isHidden = true
            visited.insert(ObjectIdentifier(copy))
        }
    }
#endif
