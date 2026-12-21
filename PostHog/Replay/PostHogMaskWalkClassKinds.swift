#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import ObjectiveC
    import UIKit

    /// The class checks the mask walk makes of a view, each answered by the view's class and its layer's class alone.
    struct PostHogMaskWalkClassKinds: OptionSet {
        let rawValue: UInt32

        static let textView = Self(rawValue: 1 << 0)
        static let textField = Self(rawValue: 1 << 1)
        static let reactNativeText = Self(rawValue: 1 << 2)
        static let reactNativeParagraph = Self(rawValue: 1 << 3)
        static let imageView = Self(rawValue: 1 << 4)
        static let reactNativeImage = Self(rawValue: 1 << 5)
        static let reactNativeImageComponent = Self(rawValue: 1 << 6)
        static let reactNativeSvg = Self(rawValue: 1 << 7)
        static let label = Self(rawValue: 1 << 8)
        static let webView = Self(rawValue: 1 << 9)
        static let composeMultiplatform = Self(rawValue: 1 << 10)
        static let button = Self(rawValue: 1 << 11)
        static let uiSwitch = Self(rawValue: 1 << 12)
        static let sandboxed = Self(rawValue: 1 << 13)
        static let picker = Self(rawValue: 1 << 14)
        static let swiftUITextBased = Self(rawValue: 1 << 15)
        static let swiftUIImageLayer = Self(rawValue: 1 << 16)
        static let swiftUIFlattened = Self(rawValue: 1 << 17)
        /// A SwiftUI generic view whose layer isn't one of the safe SwiftUI layer types.
        static let swiftUIGenericUnsafeLayer = Self(rawValue: 1 << 18)

        /// The kinds whose branch also needs to know whether the view has subviews.
        static let readsSubviews: Self = [.picker, .swiftUITextBased, .swiftUIImageLayer, .swiftUIGenericUnsafeLayer]
    }

    /// `PostHogMaskWalkClassKinds` per (view class, layer class). Main thread only: anywhere else it computes every time.
    ///
    /// Only pairs of classes from a loaded image are kept. Those are never freed, so no other class can take their
    /// address; a class made at run time (a KVO subclass, `objc_allocateClassPair`) can be disposed and its address
    /// reused, so its pairs are computed every time.
    final class PostHogMaskWalkClassKindCache {
        private struct Key: Hashable {
            let view: ObjectIdentifier
            let layer: ObjectIdentifier
        }

        private enum Entry {
            case kinds(PostHogMaskWalkClassKinds, view: AnyClass, layer: AnyClass)
            case uncacheable
        }

        static let capacity = 1024

        private var entries: [Key: Entry] = [:]

        func kinds(of view: UIView, compute: (UIView) -> PostHogMaskWalkClassKinds) -> PostHogMaskWalkClassKinds {
            guard Thread.isMainThread, let viewClass = object_getClass(view), let layerClass = object_getClass(view.layer) else {
                return compute(view)
            }
            let key = Key(view: ObjectIdentifier(viewClass), layer: ObjectIdentifier(layerClass))
            switch entries[key] {
            case let .kinds(kinds, cachedView, cachedLayer) where cachedView == viewClass && cachedLayer == layerClass:
                return kinds
            case .uncacheable:
                return compute(view)
            case .kinds, nil:
                break
            }
            let kinds = compute(view)
            if entries.count >= Self.capacity {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = Self.isFromImage(viewClass) && Self.isFromImage(layerClass)
                ? .kinds(kinds, view: viewClass, layer: layerClass)
                : .uncacheable
            return kinds
        }

        static func isFromImage(_ cls: AnyClass) -> Bool {
            class_getImageName(cls) != nil
        }
    }
#endif
