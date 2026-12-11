#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import QuartzCore
    import UIKit

    /// What `findMaskableLayers` visits under each view's layer, recorded while the GPU mirror walks the tree, so the
    /// mask walk doesn't walk those layers again.
    struct PostHogLayerCandidateRecorder {
        enum Scope {
            case none
            /// A view's layer: its own candidates.
            case owner(ObjectIdentifier)
            /// Visited with the owner's.
            case member
        }

        enum Mark {
            case none
            case owner(outerView: ObjectIdentifier?, outer: [PostHogReplayIntegration.LayerCandidate])
            case member(Int)
        }

        /// By view layer.
        private(set) var table: PostHogReplayIntegration.LayerCandidates = [:]
        /// Off inside masks and a portal's copy of its source, where `findMaskableLayers` doesn't look.
        var isRecording: Bool
        /// The view whose layer `candidates` is recorded for.
        private var owner: ObjectIdentifier?
        private var candidates: [PostHogReplayIntegration.LayerCandidate] = []

        init(isRecording: Bool) {
            self.isRecording = isRecording
        }

        /// `findMaskableLayers` stops at another view's layer, which starts that view's candidates.
        func scope(of layer: CALayer) -> Scope {
            guard isRecording else { return .none }
            guard let view = layer.delegate as? UIView, ObjectIdentifier(view) != owner else { return .member }
            return .owner(ObjectIdentifier(view))
        }

        /// A layer of the owner's that the walk doesn't descend into: `findMaskableLayers` scans it live.
        mutating func recordUnwalked(_ layer: CALayer, scope: Scope) {
            if case .member = scope { candidates.append(.subtree(layer)) }
        }

        mutating func begin(_ scope: Scope, for layer: CALayer, isMaskable: Bool) -> Mark {
            switch scope {
            case .none:
                return .none
            case let .owner(view):
                let mark = Mark.owner(outerView: owner, outer: candidates)
                owner = view
                candidates = []
                return mark
            case .member:
                let start = candidates.count
                if isMaskable { candidates.append(.layer(layer)) }
                return .member(start)
            }
        }

        /// `culled`: `findMaskableLayers` skips the layer and its subtree. A culled view's layer keeps no entry, so
        /// the mask walk falls back to the live walk for it.
        mutating func end(_ mark: Mark, for layer: CALayer, culled: Bool) {
            switch mark {
            case .none:
                break
            case let .owner(outerView, outer):
                if !culled { table[ObjectIdentifier(layer)] = candidates }
                owner = outerView
                candidates = outer
            case let .member(start):
                if culled { candidates.removeSubrange(start...) }
            }
        }
    }
#endif
