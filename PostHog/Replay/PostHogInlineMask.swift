#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import QuartzCore
    import UIKit

    /// Masks a GPU capture's mirror in place, between the mask walk and `freeze`: text as `*`, drawn off main (bars
    /// until drawn), images and any other content black. A `ph-no-capture` view is a black block over its bounds, chrome
    /// and subtree included, and keeps its rect for the rect pass, which covers what's painted over it. A `postHogMask()`
    /// reporter masks everything painted under its extent before it: content the same way, and chrome black. Whatever can't be placed, whole portals and objects
    /// with no copy use the rect pass. Main thread.
    final class PostHogInlineMask {
        /// How copies of a class are redacted, before the instance it applies to is known.
        enum Tag {
            case label, textField, textView, unreadableText, opaque, container
        }

        /// How a masked copy's content is redacted, chosen from its source.
        enum Kind {
            /// Text read from the view, drawn as `*` in its own style and place.
            case label(UILabel), textField(UITextField), textView(UITextView)
            /// Text that can't be read (SwiftUI, React Native): grey rows of `*` sized from the bounds alone, resolved
            /// with the traits.
            case unreadableText(UITraitCollection)
            /// Filled black, with nothing below it drawn: web views, sandboxed views, controls.
            case opaque
            /// Chrome (geometry, background, border, corners, opacity, gradients) kept, content filled black.
            case container
            /// A `ph-no-capture` view, or one under it: its bounds filled opaque black, square, with no chrome and
            /// nothing below it drawn.
            case blocked

            /// A tag whose instance doesn't match it (it can't, short of a class lying about itself) is filled black.
            fileprivate init(_ tag: Tag, view: UIView?, layer: CALayer) {
                switch tag {
                case .label: self = (view as? UILabel).map(Kind.label) ?? .opaque
                case .textField: self = (view as? UITextField).map(Kind.textField) ?? .opaque
                case .textView: self = (view as? UITextView).map(Kind.textView) ?? .opaque
                case .unreadableText:
                    self = .unreadableText((view ?? PostHogGlassStandIn.nearestView(of: layer))?.traitCollection ?? UITraitCollection.current)
                case .opaque: self = .opaque
                case .container: self = .container
                }
            }

            /// Kinds whose descendants are dropped: a text input's caret and selection are contentless layers whose
            /// positions give away glyph widths, and the other kinds replace their whole subtree.
            var dropsDescendants: Bool {
                switch self {
                case .container: return false
                case .label, .textField, .textView, .unreadableText, .opaque, .blocked: return true
                }
            }

            /// Text inputs, whose caret and selection are chrome that gives away glyph widths.
            var isTextInput: Bool {
                switch self {
                case .textField, .textView: return true
                case .label, .unreadableText, .opaque, .container, .blocked: return false
                }
            }

            /// Text inputs and opaque and blocked views are replaced whole, since a cover would show their caret,
            /// selection or subviews around it.
            var allowsCover: Bool {
                switch self {
                case .textField, .textView, .opaque, .blocked: return false
                case .label, .unreadableText, .container: return true
                }
            }

            /// How this kind's text shows until it's drawn; nil for kinds without text.
            fileprivate func textBars(size: CGSize) -> TextBars? {
                switch self {
                case let .label(label): return TextBars(label)
                case let .textField(field): return TextBars(field, size: size)
                case let .textView(textView): return TextBars(textView)
                case let .unreadableText(traits): return TextBars(rowsWith: traits)
                case .opaque, .container, .blocked: return nil
                }
            }

            /// The cache key of this kind's `*` bitmap; nil for kinds without text and for text too long or large to
            /// draw. The size is checked first: it's free, and the length check scans no text.
            fileprivate func textSignature(size: CGSize, scale: CGFloat, bars: TextBars) -> TextSignature? {
                guard PostHogInlineMask.bitmapBytes(size, scale: scale) <= PostHogInlineMask.maxBitmapBytes else { return nil }
                switch self {
                case let .label(label): return TextSignature(label, size: size, scale: scale, bars: bars)
                case let .textField(field): return TextSignature(field, size: size, scale: scale, bars: bars)
                case let .textView(textView): return TextSignature(textView, size: size, scale: scale, bars: bars)
                case let .unreadableText(traits): return TextSignature(rowsOf: size, scale: scale, traits: traits, bars: bars)
                case .opaque, .container, .blocked: return nil
                }
            }

            /// The main-thread read the draw queue draws from; nil when there's nothing to draw.
            fileprivate func readText(size: CGSize) -> TextSource? {
                switch self {
                case let .label(label): return TextSource(label, size: size)
                case let .textField(field): return TextSource(field, size: size)
                case let .textView(textView): return TextSource(textView, size: size)
                case let .unreadableText(traits): return TextSource(rowsOf: size, traits: traits)
                case .opaque, .container, .blocked: return nil
                }
            }
        }

        /// Every copy a mirror made, in build order, and by source. One source can have several copies: where it sits
        /// and under each portal that shows it. Each copy carries its source and placement.
        struct CopyMap {
            private var copies: [MirrorNode] = []
            /// Each source's first copy; `laterCopies` holds the rest, so most sources need no array.
            private var bySource: [ObjectIdentifier: MirrorNode] = [:]
            private var laterCopies: [ObjectIdentifier: [MirrorNode]] = [:]
            /// In-place copies hidden because a portal that hides its source draws the source instead.
            private var hiddenByPortal: Set<ObjectIdentifier> = []
            /// Copies whose contents can change in place before `materialize` (live backing stores or written in place).
            private var mutableCopies: [MirrorNode] = []

            var count: Int { copies.count }

            mutating func reserve(_ capacity: Int) {
                copies.reserveCapacity(capacity)
                bySource.reserveCapacity(capacity)
            }

            /// `copy` must have a source.
            mutating func record(_ copy: MirrorNode) {
                guard let source = copy.source else { return }
                copies.append(copy)
                let id = ObjectIdentifier(source)
                if let first = bySource.updateValue(copy, forKey: id) {
                    bySource[id] = first
                    laterCopies[id, default: []].append(copy)
                }
            }

            /// The last copy of `source` made outside any portal.
            func inPlaceCopy(of source: CALayer) -> MirrorNode? {
                Self.copies(of: ObjectIdentifier(source), bySource: bySource, laterCopies: laterCopies).last { $0.isInPlaceCopy }
            }

            func hasInPlaceCopy(of source: CALayer) -> Bool {
                inPlaceCopy(of: source) != nil
            }

            fileprivate static func copies(of id: ObjectIdentifier, bySource: [ObjectIdentifier: MirrorNode],
                                           laterCopies: [ObjectIdentifier: [MirrorNode]]) -> [MirrorNode]
            {
                guard let first = bySource[id] else { return [] }
                return [first] + (laterCopies[id] ?? [])
            }

            /// Main thread. Only copies have a source, and every copy is recorded here.
            func dropSources() {
                copies.forEach { $0.dropSource() }
            }

            mutating func recordHiddenByPortal(_ copy: MirrorNode) {
                hiddenByPortal.insert(ObjectIdentifier(copy))
            }

            mutating func recordMutable(_ copy: MirrorNode) {
                mutableCopies.append(copy)
            }

            func sources(in range: Range<Int>) -> [CALayer] {
                copies[range].compactMap(\.source)
            }

            /// Drops the placement of every copy recorded from `index` on.
            func forgetPlacements(from index: Int) {
                for position in index ..< copies.count {
                    copies[position].placement = nil
                }
            }

            func index() -> CopyIndex {
                CopyIndex(bySource: bySource, laterCopies: laterCopies, hiddenByPortal: hiddenByPortal,
                          mutableCopies: mutableCopies, count: copies.count)
            }
        }

        /// Where the mirror placed a copy, as it culled: from its bounds to the window (the root copy's bounds).
        struct Placement {
            let toWindow: CGAffineTransform
            /// Whether its sublayers sit in its bounds unchanged (no sublayer transform, not flipped).
            let hasPlainSublayers: Bool
        }

        struct CopyIndex {
            fileprivate let bySource: [ObjectIdentifier: MirrorNode]
            fileprivate let laterCopies: [ObjectIdentifier: [MirrorNode]]
            fileprivate let hiddenByPortal: Set<ObjectIdentifier>
            let mutableCopies: [MirrorNode]
            let count: Int

            /// Whether `copy`, or a layer above it up to `root`, is hidden because a portal draws its source instead.
            /// Checked by identity: the mask pass hides layers of its own in blocked copies.
            func isHiddenByPortal(_ copy: MirrorNode, root: MirrorNode) -> Bool {
                guard !hiddenByPortal.isEmpty else { return false }
                var current: MirrorNode? = copy
                while let layer = current, layer !== root {
                    if hiddenByPortal.contains(ObjectIdentifier(layer)) { return true }
                    current = layer.superlayer
                }
                return false
            }

            func copies(of source: CALayer) -> [MirrorNode] {
                CopyMap.copies(of: ObjectIdentifier(source), bySource: bySource, laterCopies: laterCopies)
            }

            func source(of copy: MirrorNode) -> CALayer? {
                copy.source
            }

            /// nil for a copy the mirror couldn't place (3D or flipped geometry above it, or through a portal), and for
            /// layers it added that aren't copies.
            func placement(of copy: MirrorNode) -> Placement? {
                copy.placement
            }

            /// `local`, a rect in the copy's bounds coordinates, in the window: from its placement, else Core Animation's
            /// conversion to `root`.
            func windowFrame(of copy: MirrorNode, root: MirrorNode, local: CGRect) -> CGRect {
                placement(of: copy).map { local.applying($0.toWindow) } ?? copy.convert(local, to: root)
            }
        }

        /// Main-thread time per capture for reading the text of views whose `*` isn't drawn yet. Past it, text keeps its
        /// bars and is read by a later capture.
        var textBudget: CFTimeInterval = 0.001
        /// Main-thread time per capture for reading and drawing the `*` of newly presented text (an alert, sheet or
        /// screen) on main, so it never shows as bars. Past it, text takes the `textBudget` path.
        var presentedTextBudget: CFTimeInterval = 0.008
        /// Captures that keep `presentedTextBudget` after the screen changes, unless one draws all its text sooner.
        static let presentedTextCaptures = 3

        private weak var lastScreen: AnyObject?
        private var hasScreen = false
        private var presentedCapturesLeft = 0

        private var tags: [ClassPair: Tag] = [:]

        /// `*` bitmaps by signature, drawn on `drawQueue`; guarded by `lock`, as is `drawnOrder`, oldest first.
        private var entries: [TextSignature: TextEntry] = [:]
        private var drawnOrder: [TextSignature] = []
        private var cacheBytes = 0
        private let lock = NSLock()
        private let drawQueue = DispatchQueue(label: "com.posthog.PostHogInlineMask.text", qos: .utility)

        private enum TextEntry {
            case drawing
            case drawn(CGImage)
        }

        private struct ClassPair: Hashable {
            let view: ObjectIdentifier?
            let layer: ObjectIdentifier
        }

        static let maxCacheBytes = 16 * 1024 * 1024
        /// Larger text isn't drawn and keeps its bars, so one bitmap evicts at most a quarter of the cache.
        static let maxBitmapBytes = maxCacheBytes / 4
        /// UTF-16 units past which text gets no signature and keeps its bars: keying it scans every character on main, every capture.
        static let maxTextLength = 4096
        private static let barHeightFraction: CGFloat = 0.55
        private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        #if TESTING
            /// Replaces the colour masked text is drawn in, so a test can tell `*` from the source's own pixels.
            static var textColorForTesting: UIColor?

            private var drawsForTesting = 0
            private var drawsOnMainForTesting = 0
            private(set) var textCacheHitsForTesting = 0
            private(set) var textBarsForTesting = 0
            /// Regions masked inline in the last capture, whole-portal regions dropped for it included.
            private(set) var lastInlineRegionCountForTesting = 0
            struct ExtentStatsForTesting {
                /// Extents masked inline in the last capture, and how many ignored paint order.
                var count = 0
                var unordered = 0
                /// Copies partly under an extent that were replaced whole.
                var replaced = 0
                /// Main-thread time spent on extents.
                var milliseconds: Double = 0
            }

            var extentStatsForTesting = ExtentStatsForTesting()
            /// Off leaves every region to the rect pass.
            var isEnabledForTesting = true
            /// Off leaves reporter extents to the rect pass.
            var isExtentEnabledForTesting = true

            var textDrawsForTesting: Int {
                lock.withLock { drawsForTesting }
            }

            var textDrawsOnMainForTesting: Int {
                lock.withLock { drawsOnMainForTesting }
            }

            var textCacheEntryCountForTesting: Int {
                lock.withLock { entries.count }
            }

            /// Returns once every `*` bitmap queued so far is drawn.
            func waitForTextDrawsForTesting() {
                drawQueue.sync {}
            }

            func clearCacheForTesting() {
                waitForTextDrawsForTesting()
                purgeTextCache()
            }
        #endif

        /// Any thread. Frees the drawn `*` bitmaps; text being drawn stays queued.
        func purgeTextCache() {
            let freed: [TextSignature: TextEntry] = lock.withLock {
                let all = entries
                entries = entries.filter { if case .drawing = $0.value { return true } else { return false } }
                drawnOrder.removeAll()
                cacheBytes = 0
                return all
            }
            // Released here, outside the lock.
            withExtendedLifetime(freed) {}
        }

        /// Main thread, once per capture before `mask`. `screen` is what the capture shows (its topmost view
        /// controller); a different one than the last capture's opens the `presentedTextBudget` window. The first screen
        /// in the process doesn't: that capture usually lands during app launch, when main is busiest, so its text takes
        /// the off-main path. The mask lives in the shared mirror, so this state outlives a replay session, and replay
        /// restarting on the same screen doesn't open the window either. Held weakly, so a new screen at a freed one's
        /// address still counts as new.
        func noteScreen(_ screen: AnyObject) {
            if hasScreen, screen !== lastScreen, !Self.isContainment(screen, lastScreen) {
                presentedCapturesLeft = Self.presentedTextCaptures
            }
            hasScreen = true
            lastScreen = screen
        }

        /// A container and one of its children name the same screen: the topmost view controller moves between them as
        /// scrolling changes which children are visible. A presented, pushed or selected one is never the other's parent.
        private static func isContainment(_ screen: AnyObject, _ other: AnyObject?) -> Bool {
            guard let screen = screen as? UIViewController, let other = other as? UIViewController else { return false }
            func isAncestor(_ ancestor: UIViewController, of child: UIViewController) -> Bool {
                sequence(first: child, next: \.parent).contains { $0 === ancestor }
            }
            return isAncestor(screen, of: other) || isAncestor(other, of: screen)
        }

        /// Redacts the regions' copies it can and returns the regions left for the rect pass, in order. Without
        /// `usesPresentedBudget` (a window layer under the key window) text takes the `textBudget` path and the
        /// `presentedTextBudget` window is left as it is.
        func mask(_ regions: [PostHogReplayIntegration.MaskedRegion], in frame: PostHogGPUMirrorCapture.Frame, usesPresentedBudget: Bool = true,
                  tag: (_ viewClass: AnyClass?, _ layerClass: AnyClass) -> Tag) -> [PostHogReplayIntegration.MaskedRegion]
        {
            #if TESTING
                lastInlineRegionCountForTesting = 0
                extentStatsForTesting = .init()
                guard isEnabledForTesting else { return regions }
            #endif
            guard !regions.isEmpty else {
                // No text pending either, so the window closes as it would after a fully drawn capture.
                if usesPresentedBudget {
                    presentedCapturesLeft = 0
                }
                return regions
            }
            return withoutActuallyEscaping(tag) { tag in
                var pass = Pass(mask: self, index: frame.copies.index(), portals: PortalIndex(frame.portalSources), scale: frame.scale,
                                root: frame.rootCopy, tag: tag,
                                presentedBudget: usesPresentedBudget && presentedCapturesLeft > 0 ? presentedTextBudget : 0)
                defer {
                    if usesPresentedBudget, presentedCapturesLeft > 0 {
                        presentedCapturesLeft = pass.textPending ? presentedCapturesLeft - 1 : 0
                    }
                }
                var handled: [ObjectIdentifier: Bool] = [:]
                var inline = Set(regions.indices.filter { index in
                    let region = regions[index]
                    guard region.inline == .owned else { return false }
                    let owns = handled[region.owner] ?? pass.redact(region.object)
                    handled[region.owner] = owns
                    return owns
                })
                #if TESTING
                    let extentStart = CACurrentMediaTime()
                    defer { extentStatsForTesting.milliseconds = (CACurrentMediaTime() - extentStart) * 1000 }
                #endif
                // After the owned regions, so what they masked is left as it is.
                let extents = pass.redactExtents(regions)
                inline.formUnion(extents.masked)
                // A whole-portal region is dropped once everything it depends on was masked inline, the portal's
                // copy included.
                let inlineOwners = Set(inline.map { regions[$0].owner })
                inline.formUnion(regions.indices.filter { index in
                    guard case let .portal(coveredBy) = regions[index].inline else { return false }
                    return !coveredBy.isEmpty && coveredBy.isSubset(of: inlineOwners)
                })
                #if TESTING
                    lastInlineRegionCountForTesting = inline.count
                #endif
                // A `ph-no-capture` region keeps a rect too, once, as the default path masks it: what's painted over the
                // view isn't in its copy's subtree (React Native mounts a plain styled `View`'s children as its siblings).
                // The rect is where the mirror draws each copy, so the view isn't measured.
                // An owner that already keeps a rect-only region doesn't need its inline one too.
                var blockedWithoutRect = pass.blocked.subtracting(regions.indices.filter { !inline.contains($0) }.map { regions[$0].owner })
                var remaining: [PostHogReplayIntegration.MaskedRegion] = []
                for (regionIndex, region) in regions.enumerated() {
                    guard !inline.contains(regionIndex) || blockedWithoutRect.remove(region.owner) != nil else { continue }
                    // A rect-only or portal region drawn in the mirror is masked where its copies are drawn; an uncopied
                    // extent reporter can supply an outset rect when a mutable backing store under it was downsampled.
                    let rects = extents.drawnRects[regionIndex] ?? (pass.blocked.contains(region.owner) ? pass.copyRects(of: region.object) : nil)
                    remaining += rects.map { rects in
                        rects.map { PostHogReplayIntegration.MaskedRegion(region.object, rect: $0, inline: region.inline) }
                    } ?? [region]
                }
                return remaining
            }
        }

        private func kind(of layer: CALayer, tag: (AnyClass?, AnyClass) -> Tag) -> Kind {
            let view = (layer.delegate as? UIView).flatMap { $0.layer === layer ? $0 : nil }
            let viewClass: AnyClass? = view.map { type(of: $0) }
            let layerClass: AnyClass = type(of: layer)
            let pair = ClassPair(view: viewClass.map(ObjectIdentifier.init), layer: ObjectIdentifier(layerClass))
            let known = tags[pair] ?? tag(viewClass, layerClass)
            tags[pair] = known
            return Kind(known, view: view, layer: layer)
        }

        // MARK: - One capture

        /// The frame's portal sources, each with the layers above it, so finding the ones under a masked object costs a
        /// set lookup per source.
        fileprivate struct PortalIndex {
            private var sources: [(layer: CALayer, ancestors: Set<ObjectIdentifier>)] = []

            init(_ portalSources: [PostHogPortalSource]) {
                for source in portalSources {
                    var ancestors: Set<ObjectIdentifier> = []
                    var current = source.view.layer.superlayer
                    while let next = current {
                        ancestors.insert(ObjectIdentifier(next))
                        current = next.superlayer
                    }
                    sources.append((source.view.layer, ancestors))
                }
            }

            func sources(under layer: CALayer) -> [CALayer] {
                let id = ObjectIdentifier(layer)
                return sources.filter { $0.ancestors.contains(id) }.map(\.layer)
            }
        }

        struct Pass {
            let mask: PostHogInlineMask
            let index: CopyIndex
            fileprivate let portals: PortalIndex
            let scale: CGFloat
            let root: MirrorNode?
            let tag: (AnyClass?, AnyClass) -> Tag
            let presentedBudget: CFTimeInterval
            var visited: Set<ObjectIdentifier> = []
            fileprivate var signatures: [ObjectIdentifier: TextSignature?] = [:]
            /// Whether each view looked up is `ph-no-capture` or under one, for this capture.
            fileprivate var noCapture: [ObjectIdentifier: Bool] = [:]
            /// Objects redacted as `ph-no-capture`.
            fileprivate var blocked: Set<ObjectIdentifier> = []
            fileprivate var spent: CFTimeInterval = 0
            fileprivate var presentedSpent: CFTimeInterval = 0
            /// Bytes of backing stores pinned on main this capture, held to the text bitmap cache's size.
            var pinnedBytes = 0
            /// Whether text with a signature showed bars: its `*` weren't drawn yet.
            fileprivate(set) var textPending = false

            /// Redacts every copy of `object`, and every copy of a portal source under it (a portal draws those
            /// outside the object's own copies). False when it has no copy, so its pixels aren't the mirror's to mask.
            mutating func redact(_ object: AnyObject) -> Bool {
                guard let layer = (object as? UIView)?.layer ?? (object as? CALayer) else { return false }
                let own = index.copies(of: layer)
                guard !own.isEmpty else { return false }
                let view = object as? UIView ?? (layer.delegate as? UIView).flatMap { $0.layer === layer ? $0 : nil }
                var kind = mask.kind(of: layer, tag: tag)
                if let view, isNoCapture(view) {
                    kind = .blocked
                    blocked.insert(ObjectIdentifier(object))
                }
                for copy in own {
                    redactTree(copy, source: layer, kind: kind)
                }
                for source in portals.sources(under: layer) {
                    for copy in index.copies(of: source) {
                        if case .blocked = kind {
                            // Black where the portal shows it, as the rect pass masks the portal.
                            _ = redactOwnContent(copy, source: source, as: .blocked)
                        } else if kind.dropsDescendants {
                            copy.isHidden = true
                        } else {
                            redactTree(copy, source: source, kind: nil)
                        }
                    }
                }
                return true
            }

            /// Where the mirror draws each copy of `object`, in window coordinates: its bounds, since a blocked copy draws
            /// nothing past them, cut to what clipping copies above it show (a portal can show a source through a
            /// smaller viewport), skipping copies a portal hides. Empty when none is left visible. nil when there's
            /// no copy, a copy lands nowhere finite, or there's no root to place it in, so the region keeps its
            /// measured rect.
            func copyRects(of object: AnyObject) -> [CGRect]? {
                guard let root, let layer = (object as? UIView)?.layer ?? (object as? CALayer) else { return nil }
                let copies = index.copies(of: layer)
                let rects = copies.filter { !index.isHiddenByPortal($0, root: root) }.map { visibleFrame(of: $0, root: root) }
                let finite = rects.allSatisfy { !$0.isNull && $0.minX.isFinite && $0.minY.isFinite && $0.width.isFinite && $0.height.isFinite }
                guard !copies.isEmpty, finite else { return nil }
                return rects.filter { !$0.isEmpty }
            }

            /// The copy's bounds in the window, intersected with every clipping copy above it. Empty, not null, when
            /// clipped away entirely, so a hidden copy isn't mistaken for one that lands nowhere.
            private func visibleFrame(of copy: MirrorNode, root: MirrorNode) -> CGRect {
                var frame = index.windowFrame(of: copy, root: root, local: copy.bounds)
                var ancestor = copy.superlayer
                while let clipper = ancestor, clipper !== root, !frame.isNull {
                    let clip = clipper.masksToBounds ? index.windowFrame(of: clipper, root: root, local: clipper.bounds) : .null
                    // A clip that lands nowhere finite is skipped: the rect stays wider, never narrower.
                    if !clip.isNull, clip.minX.isFinite, clip.minY.isFinite, clip.width.isFinite, clip.height.isFinite {
                        frame = frame.intersects(clip) ? frame.intersection(clip) : CGRect(origin: frame.origin, size: .zero)
                    }
                    ancestor = clipper.superlayer
                }
                return frame
            }

            /// The walk masks a `ph-no-capture` view's rect, or each subview's when it fills the window, so its
            /// subviews are blocked too.
            private mutating func isNoCapture(_ view: UIView) -> Bool {
                if let known = noCapture[ObjectIdentifier(view)] { return known }
                let tagged = view.isNoCapture() || view.superview.map { isNoCapture($0) } ?? false
                noCapture[ObjectIdentifier(view)] = tagged
                return tagged
            }

            private mutating func redactTree(_ copy: MirrorNode, source: CALayer?, kind known: Kind?) {
                guard !visited.contains(ObjectIdentifier(copy)) else { return }
                guard !redactOwnContent(copy, source: source, as: known ?? kind(of: copy, source: source)) else { return }
                for sublayer in copy.sublayers ?? [] {
                    redactTree(sublayer, source: index.source(of: sublayer), kind: nil)
                }
            }

            /// How a copy is redacted: text layers, whose strings aren't read, are `*` rows; anything else by its source.
            func kind(of copy: MirrorNode, source: CALayer?) -> Kind {
                // A `ph-no-capture` view nested in a masked view is still one black block, as on the default path.
                if let source, let view = source.delegate as? UIView, view.layer === source, view.isNoCapture() {
                    return .blocked
                }
                if copy.kind == .text {
                    return .unreadableText(source.flatMap(PostHogGlassStandIn.nearestView)?.traitCollection ?? UITraitCollection.current)
                }
                return source.map { mask.kind(of: $0, tag: tag) } ?? .container
            }

            /// Redacts one copy's own content as `kind`, or fills it black when `replacingWhole`, and marks it done.
            /// Whether its sublayers were hidden, as kinds that replace their subtree do.
            mutating func redactOwnContent(_ copy: MirrorNode, source: CALayer?, as kind: Kind, replacingWhole: Bool = false) -> Bool {
                visited.insert(ObjectIdentifier(copy))
                var descendantsDrew = false
                if case .unreadableText = kind {
                    // A React Native Fabric paragraph draws its text in a child view, hidden below.
                    descendantsDrew = subviewsDrawContent(copy)
                }
                if kind.dropsDescendants {
                    // Before the redaction, which can add bars of its own.
                    copy.sublayers?.forEach { $0.isHidden = true }
                }
                if replacingWhole {
                    PostHogInlineMask.blackOut(copy, [.content, .fill])
                } else {
                    redactCopy(copy, source: source, as: kind, descendantsDrew: descendantsDrew)
                }
                return kind.dropsDescendants
            }

            /// Whether a visible view's layer below the copy, at any depth, draws the content `stripContent` removes.
            /// Layers that aren't a view's own, such as a Fabric view's border bitmap, are chrome, not text.
            private func subviewsDrawContent(_ copy: MirrorNode) -> Bool {
                (copy.sublayers ?? []).contains { sublayer in
                    guard !sublayer.isHidden, let source = index.source(of: sublayer),
                          (source.delegate as? UIView)?.layer === source else { return false }
                    return sublayer.contents != nil || sublayer.path != nil || sublayer.string != nil || subviewsDrawContent(sublayer)
                }
            }

            /// Redacts one copy's own content in place.
            private mutating func redactCopy(_ copy: MirrorNode, source: CALayer?, as kind: Kind, descendantsDrew: Bool) {
                if copy.isBackdrop {
                    // A backdrop draws what's behind it, and has no chrome of its own.
                    copy.isHidden = true
                    return
                }
                let hadContent = PostHogInlineMask.stripContent(copy)
                switch kind {
                case .container:
                    if hadContent { PostHogInlineMask.blackOut(copy, .fill) }
                case .opaque:
                    PostHogInlineMask.blackOut(copy, .fill)
                case .blocked:
                    PostHogInlineMask.blackOut(copy, [.fill, .colors, .edges])
                    copy.cornerRadius = 0
                    copy.opacity = 1
                case .unreadableText:
                    // Rows only where the layer or its subtree drew something, so nothing reads as text that wasn't there.
                    if hadContent || descendantsDrew { setText(copy, source: source, kind: kind, fallbackToBlack: true) }
                case .label, .textField, .textView:
                    setText(copy, source: source, kind: kind, fallbackToBlack: false)
                }
            }

            /// A drawn `*` bitmap costs a lookup. Newly presented text is drawn here, within its budget. Otherwise the text
            /// shows as glyph-free bars this frame and, within the read budget, is read on main and drawn on the draw
            /// queue for a later capture.
            private mutating func setText(_ copy: MirrorNode, source: CALayer?, kind: Kind, fallbackToBlack: Bool) {
                let size = copy.bounds.size
                guard let bars = kind.textBars(size: size) else { return }
                let key = source.map(ObjectIdentifier.init) ?? ObjectIdentifier(copy)
                let known = signatures[key] ?? kind.textSignature(size: size, scale: scale, bars: bars)
                signatures[key] = known
                if known?.isEmpty == true {
                    if fallbackToBlack { PostHogInlineMask.blackOut(copy, .fill) }
                    return
                }
                if let signature = known {
                    guard showDrawn(signature, on: copy, kind: kind, size: size, fallbackToBlack: fallbackToBlack) else { return }
                    textPending = true
                }
                PostHogInlineMask.addBars(bars, to: copy)
                #if TESTING
                    mask.textBarsForTesting += 1
                #endif
            }

            /// Shows the drawn bitmap, draws it here within the presented budget, or queues a draw within the read budget.
            /// Whether the copy still needs bars.
            private mutating func showDrawn(_ signature: TextSignature, on copy: MirrorNode, kind: Kind, size: CGSize, fallbackToBlack: Bool) -> Bool {
                switch mask.entry(for: signature) {
                case let .drawn(image)?:
                    PostHogInlineMask.setContents(image, on: copy, scale: scale)
                    return false
                case .drawing?:
                    return true
                case nil:
                    // Checked before each draw, so the last one can run past the budget by up to a `maxBitmapBytes` bitmap.
                    if presentedSpent < presentedBudget {
                        let start = CACurrentMediaTime()
                        defer { presentedSpent += CACurrentMediaTime() - start }
                        guard let text = kind.readText(size: size) else {
                            if fallbackToBlack { PostHogInlineMask.blackOut(copy, .fill) }
                            return false
                        }
                        guard let image = PostHogInlineMask.draw(text, scale: scale) else { return true }
                        mask.store(image, for: signature)
                        PostHogInlineMask.setContents(image, on: copy, scale: scale)
                        return false
                    }
                    guard spent < mask.textBudget else { return true }
                    let start = CACurrentMediaTime()
                    let text = kind.readText(size: size)
                    spent += CACurrentMediaTime() - start
                    guard let text else {
                        if fallbackToBlack { PostHogInlineMask.blackOut(copy, .fill) }
                        return false
                    }
                    mask.enqueue(text, for: signature, scale: scale)
                    return true
                }
            }
        }

        // MARK: - Copy redaction

        /// Removes everything the copy draws besides chrome: contents, shape paths, text, shadows, background filters and
        /// compositing. Filters are kept: they act on the redaction too. A mask keeps its geometry but not its content
        /// (`flattenMask`). Whether it drew content of its own.
        static func stripContent(_ copy: MirrorNode) -> Bool {
            flattenMask(copy)
            var hadContent = copy.contents != nil
            if hadContent { copy.contents = nil }
            if copy.path != nil {
                copy.path = nil
                hadContent = true
            }
            if copy.string != nil {
                copy.string = nil
                // The setter queues a redisplay, which draws the copy a backing store with glyphs at commit. Setting
                // contents cancels it.
                copy.contents = nil
                hadContent = true
            }
            if copy.shadowOpacity != 0 { copy.shadowOpacity = 0 }
            if copy.backgroundFilters != nil { copy.backgroundFilters = nil }
            if copy.compositingFilter != nil { copy.compositingFilter = nil }
            return hadContent
        }

        /// What `blackOut` turns black.
        struct BlackOut: OptionSet {
            let rawValue: Int
            /// Content and blends removed first (`stripContent`), so nothing can tint the black.
            static let content = BlackOut(rawValue: 1 << 0)
            /// The whole bounds black, contents dropped.
            static let fill = BlackOut(rawValue: 1 << 1)
            /// Visible background and gradient colours black, the shape kept.
            static let colors = BlackOut(rawValue: 1 << 2)
            /// Border black and shadow off: Core Animation draws both past anything placed under the sublayers.
            static let edges = BlackOut(rawValue: 1 << 3)
        }

        static let black = UIColor.black.cgColor

        /// A mask drawn from content, such as a label masking a gradient, would cut the redaction into that content's
        /// shape and upload it as a silhouette. It's kept opaque over its own bounds instead, and the copy's sublayers,
        /// which it may have hidden, are hidden with it. A plain or shape mask only clips, so it's kept.
        static func flattenMask(_ copy: MirrorNode) {
            guard let mask = copy.mask, maskDrawsContent(mask) else { return }
            copy.sublayers?.forEach { $0.isHidden = true }
            mask.sublayers?.forEach { $0.isHidden = true }
            mask.mask = nil
            _ = stripContent(mask)
            mask.backgroundColor = black
        }

        static func maskDrawsContent(_ mask: MirrorNode) -> Bool {
            mask.contents != nil || mask.string != nil || mask.mask != nil
                || (mask.sublayers ?? []).contains { !$0.isHidden }
        }

        static func blackOut(_ copy: MirrorNode, _ parts: BlackOut) {
            flattenMask(copy)
            if parts.contains(.content) { _ = stripContent(copy) }
            if parts.contains(.fill) {
                copy.contents = nil
                copy.backgroundColor = black
            }
            if parts.contains(.colors) {
                if isVisible(copy.backgroundColor) { copy.backgroundColor = black }
                if let colors = copy.colors, !colors.isEmpty {
                    copy.colors = colors.map { _ in black }
                }
            }
            if parts.contains(.edges) {
                if copy.borderWidth > 0 { copy.borderColor = black }
                if copy.shadowOpacity != 0 { copy.shadowOpacity = 0 }
            }
        }

        static func isVisible(_ color: CGColor?) -> Bool {
            color.map { $0.alpha > 0 } ?? false
        }

        private static func setContents(_ image: CGImage, on copy: MirrorNode, scale: CGFloat) {
            copy.contentsGravity = .resize
            copy.contentsScale = scale
            copy.contentsRect = PostHogGPUMirrorCapture.unitRect
            copy.contentsCenter = PostHogGPUMirrorCapture.unitRect
            for key in PostHogGPUMirrorCapture.contentsKeys {
                key.reset(on: copy)
            }
            // Last: a text layer queues a redisplay when its scale changes, which would draw over the image at commit.
            // Setting contents cancels it.
            copy.contents = image
        }

        // MARK: - Text cache

        private func entry(for signature: TextSignature) -> TextEntry? {
            let entry = lock.withLock { entries[signature] }
            #if TESTING
                if case .drawn? = entry { textCacheHitsForTesting += 1 }
            #endif
            return entry
        }

        private func enqueue(_ text: TextSource, for signature: TextSignature, scale: CGFloat) {
            lock.withLock { entries[signature] = .drawing }
            drawQueue.async { [weak self] in
                guard let self else { return }
                store(Self.draw(text, scale: scale), for: signature)
            }
        }

        /// Any thread. Caches a drawn bitmap (nil drops the entry), evicting the oldest past the cap.
        private func store(_ image: CGImage?, for signature: TextSignature) {
            // Released after the lock, outside it.
            var evicted: [CGImage] = []
            lock.withLock {
                #if TESTING
                    drawsForTesting += 1
                    if Thread.isMainThread { drawsOnMainForTesting += 1 }
                #endif
                guard let image else {
                    entries[signature] = nil
                    return
                }
                let bytes = image.byteCount
                // Dropped from the order in one go: removing them one by one shifts the array each time, under the lock.
                var evictedCount = 0
                while cacheBytes + bytes > Self.maxCacheBytes, evictedCount < drawnOrder.count {
                    if case let .drawn(old)? = entries.removeValue(forKey: drawnOrder[evictedCount]) {
                        cacheBytes -= old.byteCount
                        evicted.append(old)
                    }
                    evictedCount += 1
                }
                drawnOrder.removeFirst(evictedCount)
                entries[signature] = .drawn(image)
                drawnOrder.append(signature)
                cacheBytes += bytes
            }
            evicted.removeAll()
        }

        // MARK: - Text

        /// Rows for text that can't be read: its colour is unknown, and grey reads on light, dark and coloured backgrounds.
        fileprivate static let rowColor = UIColor.systemGray

        /// The colour masked text is drawn in.
        fileprivate static func starColor(_ color: UIColor) -> UIColor {
            #if TESTING
                return textColorForTesting ?? color
            #else
                return color
            #endif
        }

        /// Non-whitespace becomes `*` (rrweb's `maskText`), or every character does (rrweb's `maskInputValue`).
        fileprivate static func masked(_ text: String, keepingWhitespace: Bool) -> String {
            keepingWhitespace ? String(text.map { $0.isWhitespace ? $0 : "*" }) : String(repeating: "*", count: text.count)
        }

        /// `masked(_:keepingWhitespace:)` for each run, keeping its attributes except attachments (images), shadows, and
        /// ruby annotations (which draw their own unmasked text), so the text wraps or clips as the view would.
        static func masked(_ text: NSAttributedString, keepingWhitespace: Bool, lineBreakMode: NSLineBreakMode) -> NSAttributedString {
            let result = NSMutableAttributedString()
            // One colour for all the `*`: per-run colours, highlights and decorations would show what each run says
            // (a red "-1,234" next to a green "+5,678").
            let color = text.length > 0 ? text.attribute(.foregroundColor, at: 0, effectiveRange: nil) : nil
            text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
                var kept = attributes
                kept[.attachment] = nil
                kept[.shadow] = nil
                kept[NSAttributedString.Key(kCTRubyAnnotationAttributeName as String)] = nil
                for key: NSAttributedString.Key in [.backgroundColor, .underlineStyle, .underlineColor, .strikethroughStyle,
                                                    .strikethroughColor, .strokeColor, .strokeWidth, .link]
                {
                    kept[key] = nil
                }
                kept[.foregroundColor] = color
                let style = ((attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                style.lineBreakMode = lineBreakMode
                kept[.paragraphStyle] = style
                let run = (text.string as NSString).substring(with: range)
                result.append(NSAttributedString(string: masked(run, keepingWhitespace: keepingWhitespace), attributes: kept))
            }
            return result
        }

        /// Contentless bars in the text's colour, one per line the bounds hold: no glyph shapes, no layout, no bitmap.
        private static func addBars(_ bars: TextBars, to copy: MirrorNode) {
            let bounds = copy.bounds
            let lineHeight = min(bars.lineHeight, bounds.height)
            guard lineHeight > 0 else { return }
            let lines = bars.singleLine ? 1 : min(200, max(1, Int(bounds.height / lineHeight)))
            let barHeight = lineHeight * barHeightFraction
            let top = bounds.minY + (bounds.height - CGFloat(lines) * lineHeight) / 2
            let color = bars.cgColor()
            for line in 0 ..< lines {
                let bar = MirrorNode(kind: .plain)
                bar.frame = CGRect(x: bounds.minX, y: top + CGFloat(line) * lineHeight + (lineHeight - barHeight) / 2, width: bounds.width, height: barHeight)
                bar.backgroundColor = color
                copy.addSublayer(bar)
            }
        }

        private static func bitmapBytes(_ size: CGSize, scale: CGFloat) -> Int {
            Int((size.width * scale).rounded(.up)) * Int((size.height * scale).rounded(.up)) * 4
        }

        /// Any thread. Masks and lays out `source`, then draws it in Core Animation's own pixel format, so committing the
        /// bitmap needs no conversion.
        private static func draw(_ source: TextSource, scale: CGFloat) -> CGImage? {
            guard let laidOut = source.laidOut() else { return nil }
            let size = source.size
            let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
            guard width > 0, height > 0,
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: sRGB, bitmapInfo: PostHogGPUMirrorCapture.Target.bgraBitmapInfo)
            else { return nil }
            // Cleared so no stale bytes show wherever no text is drawn.
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            context.clip(to: laidOut.clip ?? CGRect(origin: .zero, size: size))
            UIGraphicsPushContext(context)
            // Clipping line breaks keep a single line from wrapping; without this option the rect's origin would be the
            // baseline.
            laidOut.text.draw(with: laidOut.rect, options: .usesLineFragmentOrigin, context: nil)
            UIGraphicsPopContext()
            return context.makeImage()
        }
    }

    // MARK: - Text inputs

    /// The glyph-free bars shown until the `*` are drawn, or instead of them for text too long or large to draw: one per
    /// line of `lineHeight`, or one for single-line text, in the text's colour where it was read (else the label colour),
    /// and grey for text that can't be read.
    private struct TextBars: Equatable {
        let lineHeight: CGFloat
        let singleLine: Bool
        let color: UIColor?
        let style: Int

        init(_ label: UILabel) {
            self.init(lineHeight: label.font.lineHeight, singleLine: label.numberOfLines == 1, color: label.textColor, traits: label.traitCollection)
        }

        init(_ field: UITextField, size: CGSize) {
            self.init(lineHeight: field.font?.lineHeight ?? size.height, singleLine: true, color: field.textColor, traits: field.traitCollection)
        }

        init(_ textView: UITextView) {
            self.init(lineHeight: textView.font?.lineHeight ?? UIFont.preferredFont(forTextStyle: .body).lineHeight, singleLine: false,
                      color: textView.textColor, traits: textView.traitCollection)
        }

        init(rowsWith traits: UITraitCollection) {
            self.init(lineHeight: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).lineHeight, singleLine: false,
                      color: PostHogInlineMask.rowColor, traits: traits)
        }

        private init(lineHeight: CGFloat, singleLine: Bool, color: UIColor?, traits: UITraitCollection) {
            self.lineHeight = lineHeight
            self.singleLine = singleLine
            self.color = color
            style = traits.userInterfaceStyle.rawValue
        }

        func cgColor() -> CGColor {
            let traits = UITraitCollection(userInterfaceStyle: UIUserInterfaceStyle(rawValue: style) ?? .unspecified)
            return PostHogInlineMask.starColor(color ?? .label).resolvedColor(with: traits).cgColor
        }
    }

    /// What a `*` bitmap is drawn from, cheap to read on every capture and free of the text itself: the masked string
    /// with the style and layout inputs. Two views with equal signatures draw the same bitmap. Text longer than
    /// `maxTextLength` has none.
    private struct TextSignature: Hashable {
        let masked: String
        let size: CGSize
        let scale: CGFloat
        let font: UIFont?
        let alignment: Int
        let lines: Int
        let flags: Int
        /// Where a text view's text starts, scrolled, and how wide it lays out.
        let origin: CGPoint
        let layoutWidth: CGFloat
        /// Where a field draws its text: its left, right and clear-button views and border style move it.
        let textRect: CGRect
        /// Its colour and appearance are drawn too.
        let bars: TextBars
        /// No text to draw: nothing is drawn or cached for it.
        let isEmpty: Bool

        /// Written out because `CGSize` and `CGPoint` aren't `Hashable` in older SDKs.
        func hash(into hasher: inout Hasher) {
            hasher.combine(masked)
            hasher.combine(size.width)
            hasher.combine(size.height)
            hasher.combine(scale)
            hasher.combine(origin.x)
            hasher.combine(origin.y)
            hasher.combine(textRect.origin.x)
            hasher.combine(textRect.origin.y)
            hasher.combine(textRect.size.width)
            hasher.combine(textRect.size.height)
        }

        init?(_ label: UILabel, size: CGSize, scale: CGFloat, bars: TextBars) {
            guard let masked = Self.key(label.text ?? "", keepingWhitespace: true) else { return nil }
            self.init(masked, size: size, scale: scale, font: label.font, alignment: label.textAlignment.rawValue, lines: label.numberOfLines,
                      flags: label.lineBreakMode.rawValue, bars: bars, isEmpty: masked.isEmpty)
        }

        init?(_ field: UITextField, size: CGSize, scale: CGFloat, bars: TextBars) {
            // The placeholder shows only when there's no text; a leading NUL keeps the two apart.
            let text = field.text ?? ""
            guard let key = Self.key(text.isEmpty ? field.placeholder ?? "" : text, keepingWhitespace: false) else { return nil }
            self.init(text.isEmpty ? "\u{0}" + key : key, size: size, scale: scale, font: field.font, alignment: field.textAlignment.rawValue,
                      lines: 1, flags: (field.isEditing ? 1 : 0) | (field.isSecureTextEntry ? 2 : 0),
                      textRect: TextSource.fieldRect(field, bounds: CGRect(origin: .zero, size: size)), bars: bars, isEmpty: key.isEmpty)
        }

        init?(_ textView: UITextView, size: CGSize, scale: CGFloat, bars: TextBars) {
            guard let masked = Self.key(textView.text ?? "", keepingWhitespace: true) else { return nil }
            let layout = TextSource.textViewLayout(textView)
            self.init(masked, size: size, scale: scale, font: textView.font, alignment: textView.textAlignment.rawValue, lines: 0, flags: 0,
                      origin: layout.origin, layoutWidth: layout.width, bars: bars, isEmpty: masked.isEmpty)
        }

        init(rowsOf size: CGSize, scale: CGFloat, traits: UITraitCollection, bars: TextBars) {
            self.init("", size: size, scale: scale, font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits), alignment: 0,
                      lines: 0, flags: 0, bars: bars)
        }

        private init(_ masked: String, size: CGSize, scale: CGFloat, font: UIFont?, alignment: Int, lines: Int, flags: Int,
                     origin: CGPoint = .zero, layoutWidth: CGFloat = 0, textRect: CGRect = .zero, bars: TextBars, isEmpty: Bool = false)
        {
            self.masked = masked
            self.size = size
            self.scale = scale
            self.font = font
            self.alignment = alignment
            self.lines = lines
            self.flags = flags
            self.origin = origin
            self.layoutWidth = layoutWidth
            self.textRect = textRect
            self.bars = bars
            self.isEmpty = isEmpty
        }

        /// The text masked per unicode scalar, which is cheap: equal masked text gives an equal key, and the bitmap is
        /// drawn per character. nil past `maxTextLength`, checked before the scan.
        private static func key(_ text: String, keepingWhitespace: Bool) -> String? {
            guard text.utf16.count <= PostHogInlineMask.maxTextLength else { return nil }
            var masked = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                masked.append(keepingWhitespace && scalar.properties.isWhitespace ? scalar : "*")
            }
            return String(masked)
        }
    }

    private extension CGImage {
        var byteCount: Int { bytesPerRow * height }
    }

    /// A view's text as read on main: what only UIKit can give (the text, its rects, colours resolved against the
    /// view's traits), for the draw queue to mask, lay out and draw.
    private struct TextSource {
        enum Layout {
            /// UILabel centres its text vertically in `rect`.
            case label(rect: CGRect, singleLine: Bool, lineHeight: CGFloat)
            /// One line centred in `rect`, scrolled to its end while editing as the field shows it.
            case field(rect: CGRect, editing: Bool, lineHeight: CGFloat)
            /// Already scrolled into the visible bounds' space.
            case textView(rect: CGRect)
            /// Rows of `*` filling the bounds, which depend only on the bounds, so they reveal nothing about the text.
            case rows(font: UIFont, color: UIColor)
        }

        /// Not mutated after it's read: the draw queue reads it.
        let text: NSAttributedString?
        let layout: Layout
        let size: CGSize

        init?(_ label: UILabel, size: CGSize) {
            guard let text = label.attributedText, text.length > 0 else { return nil }
            self.text = Self.resolvingColors(text, traits: label.traitCollection)
            let rect = label.textRect(forBounds: CGRect(origin: .zero, size: size), limitedToNumberOfLines: label.numberOfLines)
            layout = .label(rect: rect, singleLine: label.numberOfLines == 1, lineHeight: Self.firstFont(text, default: label.font).lineHeight)
            self.size = size
        }

        init?(_ field: UITextField, size: CGSize) {
            let source: NSAttributedString
            if let text = field.attributedText, text.length > 0 {
                source = text
            } else if let placeholder = field.attributedPlaceholder, placeholder.length > 0 {
                source = placeholder
            } else if let placeholder = field.placeholder, !placeholder.isEmpty {
                source = NSAttributedString(string: placeholder, attributes: [.font: field.font as Any, .foregroundColor: UIColor.placeholderText])
            } else {
                return nil
            }
            text = Self.resolvingColors(source, traits: field.traitCollection)
            layout = .field(rect: Self.fieldRect(field, bounds: CGRect(origin: .zero, size: size)), editing: field.isEditing,
                            lineHeight: Self.firstFont(source, default: field.font).lineHeight)
            self.size = size
        }

        /// Where the field draws its text, or its placeholder when it has none.
        static func fieldRect(_ field: UITextField, bounds: CGRect) -> CGRect {
            guard let text = field.attributedText, text.length > 0 else { return field.placeholderRect(forBounds: bounds) }
            return field.isEditing ? field.editingRect(forBounds: bounds) : field.textRect(forBounds: bounds)
        }

        init?(_ textView: UITextView, size: CGSize) {
            guard let text = textView.attributedText, text.length > 0 else { return nil }
            self.text = Self.resolvingColors(text, traits: textView.traitCollection)
            let layout = Self.textViewLayout(textView)
            self.layout = .textView(rect: CGRect(x: layout.origin.x, y: layout.origin.y, width: layout.width,
                                                 height: max(size.height - layout.origin.y, textView.contentSize.height)))
            self.size = size
        }

        init(rowsOf size: CGSize, traits: UITraitCollection) {
            text = nil
            let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
            let font = size.height < body.lineHeight ? body.withSize(max(1, body.pointSize * size.height / body.lineHeight)) : body
            layout = .rows(font: font, color: PostHogInlineMask.starColor(PostHogInlineMask.rowColor).resolvedColor(with: traits))
            self.size = size
        }

        /// Where a text view's text starts in its visible bounds (scrolled by the offset) and how wide it lays out.
        static func textViewLayout(_ textView: UITextView) -> (origin: CGPoint, width: CGFloat) {
            let inset = textView.textContainerInset, padding = textView.textContainer.lineFragmentPadding, offset = textView.contentOffset
            return (CGPoint(x: inset.left + padding - offset.x, y: inset.top - offset.y),
                    max(0, textView.bounds.width - inset.left - inset.right - 2 * padding))
        }

        /// The masked text, where it's drawn and where it's clipped.
        struct LaidOut {
            let text: NSAttributedString
            let rect: CGRect
            var clip: CGRect?
        }

        /// Any thread. nil when there's nothing to draw.
        func laidOut() -> LaidOut? {
            switch layout {
            case let .label(rect, singleLine, lineHeight):
                guard let text else { return nil }
                let masked = PostHogInlineMask.masked(text, keepingWhitespace: true, lineBreakMode: singleLine ? .byClipping : .byWordWrapping)
                var drawn = rect
                drawn.origin.y = (size.height - rect.height) / 2
                // Clipped rather than wrapped or truncated: `*` can be wider than the glyphs it replaces.
                if singleLine { drawn.size.height = max(rect.height, lineHeight) }
                return LaidOut(text: masked, rect: drawn)
            case let .field(rect, editing, lineHeight):
                guard let text else { return nil }
                let masked = PostHogInlineMask.masked(text, keepingWhitespace: false, lineBreakMode: .byClipping)
                let width = masked.size().width
                let left = editing && width > rect.width ? rect.maxX - width : rect.minX
                return LaidOut(text: masked, rect: CGRect(x: left, y: rect.midY - lineHeight / 2, width: max(rect.maxX - left, width), height: lineHeight),
                               clip: rect)
            case let .textView(rect):
                guard let text else { return nil }
                return LaidOut(text: PostHogInlineMask.masked(text, keepingWhitespace: true, lineBreakMode: .byWordWrapping), rect: rect)
            case let .rows(font, color):
                return Self.rows(size: size, font: font, color: color)
            }
        }

        private static func rows(size: CGSize, font: UIFont, color: UIColor) -> LaidOut? {
            let starWidth = NSAttributedString(string: "*", attributes: [.font: font]).size().width
            let rows = max(1, Int(size.height / font.lineHeight))
            let perRow = starWidth > 0 ? Int(size.width / starWidth) : 0
            guard perRow > 0 else { return nil }
            let string = Array(repeating: String(repeating: "*", count: perRow), count: rows).joined(separator: "\n")
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byClipping
            style.minimumLineHeight = font.lineHeight
            style.maximumLineHeight = font.lineHeight
            let text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
            let height = CGFloat(rows) * font.lineHeight
            return LaidOut(text: text, rect: CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height))
        }

        /// Colours resolved against `traits`, since drawing runs off main where dynamic colours can't be.
        private static func resolvingColors(_ text: NSAttributedString, traits: UITraitCollection) -> NSAttributedString {
            let resolved = NSMutableAttributedString(attributedString: text)
            text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
                for (key, value) in attributes {
                    guard let color = value as? UIColor else { continue }
                    let drawn = key == .foregroundColor ? PostHogInlineMask.starColor(color) : color
                    resolved.addAttribute(key, value: drawn.resolvedColor(with: traits), range: range)
                }
            }
            return resolved
        }

        private static func firstFont(_ text: NSAttributedString, default font: UIFont?) -> UIFont {
            (text.length > 0 ? text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont : nil) ?? font ?? UIFont.systemFont(ofSize: UIFont.labelFontSize)
        }
    }
#endif
