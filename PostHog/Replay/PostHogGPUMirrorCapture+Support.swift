#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import IOSurface
    import Metal
    import QuartzCore
    import UIKit

    extension PostHogGPUMirrorCapture {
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

        // MARK: - Metal placeholder

        /// Grey with stripes and a label, so it isn't mistaken for a privacy mask. At most `maxPlaceholderPixels` on its
        /// longer side, keeping the layer's aspect ratio; stripes and label are sized to that bitmap.
        func placeholder(size layerSize: CGSize, scale: CGFloat) -> CGImage? {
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
