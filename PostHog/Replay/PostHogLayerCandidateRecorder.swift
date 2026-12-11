#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import QuartzCore
    import UIKit

    /// What the mask walk would find again, recorded while the GPU mirror walks the tree: the views whose layers the walk
    /// meets, in its order, and what `findMaskableLayers` visits under each view's layer.
    struct PostHogLayerCandidateRecorder {
        enum Scope {
            case none
            /// A view's layer, recorded at `views[record]`: its own candidates.
            case owner(record: Int32)
            /// Visited with the owner's.
            case member
        }

        enum Mark {
            case none
            case owner(record: Int32, outerRecord: Int32, outer: [PostHogReplayIntegration.LayerCandidate])
            case member(Int)
        }

        /// By view layer.
        private(set) var table: PostHogReplayIntegration.LayerCandidates = [:]
        /// Pre-order. A record's children are the views whose layers the walk met under its view's layer, with no other
        /// view's layer between.
        private(set) var views: [PostHogReplayIntegration.ViewRecord] = []
        /// Off inside masks and a portal's copy of its source, where the mask walk doesn't look.
        var isRecording = true
        /// Whether `table` is recorded; views are either way.
        let recordsCandidates: Bool
        /// The record of the view whose layer `candidates` is recorded for.
        private var owner: Int32 = -1
        private var candidates: [PostHogReplayIntegration.LayerCandidate] = []

        /// The last walk's view count, to reserve for the next. Main thread, as `build` is.
        private static var lastViewCount = 0
        /// Delegate classes found to be views in this walk, whose views keep them loaded until it ends.
        private var viewClasses: [ObjectIdentifier] = []

        init(recordsCandidates: Bool) {
            self.recordsCandidates = recordsCandidates
        }

        /// A class check per layer costs more than reading the delegate, so it's made once per class.
        private mutating func isView(_ delegate: CALayerDelegate) -> Bool {
            guard let cls = object_getClass(delegate) else { return false }
            let id = ObjectIdentifier(cls)
            if viewClasses.contains(id) { return true }
            guard delegate.isKind(of: UIView.self) else { return false }
            viewClasses.append(id)
            return true
        }

        /// Records the view whose layer `layer` is, unwalked until `begin`. `findMaskableLayers` stops at another view's
        /// layer, which starts that view's candidates. A sublayer whose delegate is the view of the layer it sits under
        /// (`UIDropShadowView` has one) is part of that view's layer.
        mutating func scope(of layer: CALayer) -> Scope {
            guard isRecording else { return .none }
            guard let delegate = layer.delegate, isView(delegate) else { return .member }
            let view = unsafeDowncast(delegate as AnyObject, to: UIView.self)
            guard owner < 0 || views[Int(owner)].view !== view else { return .member }
            if views.isEmpty { views.reserveCapacity(Self.lastViewCount) }
            let record = Int32(views.count)
            views.append(PostHogReplayIntegration.ViewRecord(view: view))
            if owner >= 0 {
                let last = views[Int(owner)].lastChild
                if last >= 0 { views[Int(last)].nextSibling = record } else { views[Int(owner)].firstChild = record }
                views[Int(owner)].lastChild = record
            }
            return .owner(record: record)
        }

        /// A layer that the walk doesn't descend into: `findMaskableLayers` scans it live, and so does the mask walk
        /// when it's a view's.
        mutating func recordUnwalked(_ layer: CALayer, scope: Scope) {
            switch scope {
            case .none:
                break
            case let .owner(record):
                views[Int(record)].walk = .live
            case .member:
                if recordsCandidates { candidates.append(.subtree(layer)) }
            }
        }

        mutating func begin(_ scope: Scope, for layer: CALayer, isMaskable: Bool) -> Mark {
            switch scope {
            case .none:
                return .none
            case let .owner(record):
                let mark = Mark.owner(record: record, outerRecord: owner, outer: recordsCandidates ? candidates : [])
                owner = record
                if recordsCandidates { candidates = [] }
                return mark
            case .member:
                let start = candidates.count
                if isMaskable, recordsCandidates { candidates.append(.layer(layer)) }
                return .member(start)
            }
        }

        /// `culled`: `findMaskableLayers` skips the layer and its subtree, and the mask walk the view. A culled view's
        /// layer keeps no entry, so the mask walk falls back to the live walk for it.
        mutating func end(_ mark: Mark, for layer: CALayer, culled: Bool) {
            switch mark {
            case .none:
                break
            case let .owner(record, outerRecord, outer):
                if !culled {
                    if recordsCandidates { table[ObjectIdentifier(layer)] = candidates }
                    // The mask walk also leaves out a clipping view of zero size, which the mirror keeps when it can't
                    // place it. It reads that view's visibility again, as clipping can change after this.
                    views[Int(record)].walk = layer.masksToBounds && !views[Int(record)].view.isVisibleForMasking() ? .live : .replayed
                }
                owner = outerRecord
                if recordsCandidates { candidates = outer }
                if outerRecord < 0 { Self.lastViewCount = views.count }
            case let .member(start):
                if culled { candidates.removeSubrange(start...) }
            }
        }
    }
#endif
