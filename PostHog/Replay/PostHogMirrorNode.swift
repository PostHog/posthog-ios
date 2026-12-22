#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import QuartzCore
    import UIKit

    /// One layer of a GPU capture's mirror: recorded on main from the window's presentation tree, masked there in place,
    /// then turned into a `CALayer` by `materialize`. It answers to `CALayer`'s names, so the inline mask edits nodes as
    /// it would layers. A value never set reads as a fresh layer of its kind (or its prebuilt layer) reads, and only set
    /// values reach the layer, as the copy helpers set only what differs from a fresh layer.
    final class MirrorNode {
        /// The `CALayer` subclass the node becomes.
        enum Kind {
            case plain, gradient, text, shape
            /// Flattening one into a plain layer would draw its sublayers off the 3D places their masks are measured at.
            case transform
        }

        let kind: Kind
        /// The layer this node copies; nil for layers the mirror or the mask adds, and after `dropSource`.
        private(set) var source: CALayer?
        /// Whether the node copies a window layer, which stays known after `dropSource`.
        let isCopy: Bool
        /// Whether the mirror made this copy outside any portal.
        var isInPlaceCopy = false
        /// Where the mirror placed the node; nil when it couldn't (3D or flipped geometry above it, or through a portal).
        var placement: PostHogInlineMask.Placement?
        /// A layer made on main from a live one (a backdrop, glass panel material), in a transaction main committed.
        /// `materialize` parents it and applies the node's values; nothing else touches it.
        let prebuilt: CALayer?
        /// A backdrop draws what's behind it, and only through its own class.
        let isBackdrop: Bool
        private(set) weak var superlayer: MirrorNode?
        private var children: [MirrorNode] = []
        private var hasSetSublayers = false
        private var _mask: MirrorNode??
        private var privateValues: [(key: PostHogGPUMirrorCapture.PrivateLayerKey, value: NSObject?)] = []

        init(kind: Kind, source: CALayer? = nil) {
            self.kind = kind
            self.source = source
            isCopy = source != nil
            prebuilt = nil
            isBackdrop = false
        }

        init(prebuilt: CALayer, kind: Kind, isBackdrop: Bool, source: CALayer? = nil) {
            self.kind = kind
            self.source = source
            isCopy = source != nil
            self.prebuilt = prebuilt
            self.isBackdrop = isBackdrop
        }

        /// What an unset value reads from.
        var defaults: CALayer {
            prebuilt ?? Self.freshLayer(kind)
        }

        private static let freshPlain = CALayer()
        private static let freshGradient = CAGradientLayer()
        private static let freshText = CATextLayer()
        private static let freshShape = CAShapeLayer()
        private static let freshTransform = CATransformLayer()

        private static func freshLayer(_ kind: Kind) -> CALayer {
            switch kind {
            case .plain: return freshPlain
            case .gradient: return freshGradient
            case .text: return freshText
            case .shape: return freshShape
            case .transform: return freshTransform
            }
        }

        /// The kind of node that copies a layer of a class with these names (see `PostHogGPUMirrorCapture.classChain`).
        static func kind(ofClassChain chain: [String]) -> Kind {
            if chain.contains("CAGradientLayer") { return .gradient }
            if chain.contains("CATextLayer") { return .text }
            if chain.contains("CAShapeLayer") { return .shape }
            if chain.contains("CATransformLayer") { return .transform }
            return .plain
        }

        private static func makeLayer(_ kind: Kind) -> CALayer {
            switch kind {
            case .plain: return CALayer()
            case .gradient: return CAGradientLayer()
            case .text: return CATextLayer()
            case .shape: return CAShapeLayer()
            case .transform: return CATransformLayer()
            }
        }

        // MARK: - Tree

        var sublayers: [MirrorNode]? {
            get { children.isEmpty ? nil : children }
            set {
                children.forEach { $0.superlayer = nil }
                hasSetSublayers = true
                guard let newValue else {
                    children = []
                    return
                }
                // Fresh nodes are taken as given; from the first one already placed (or listed twice), each moves as
                // `addSublayer` moves it.
                children = newValue
                for index in newValue.indices {
                    let node = newValue[index]
                    guard node.superlayer == nil else {
                        children = Array(newValue[..<index])
                        newValue[index...].forEach(addSublayer)
                        return
                    }
                    node.superlayer = self
                }
            }
        }

        var mask: MirrorNode? {
            get { _mask ?? nil }
            set {
                (_mask ?? nil)?.superlayer = nil
                newValue?.removeFromSuperlayer()
                // Core Animation makes the masked layer the mask's superlayer.
                newValue?.superlayer = self
                _mask = .some(newValue)
            }
        }

        func addSublayer(_ node: MirrorNode) {
            node.removeFromSuperlayer()
            node.superlayer = self
            children.append(node)
        }

        func insertSublayer(_ node: MirrorNode, at index: UInt32) {
            node.removeFromSuperlayer()
            node.superlayer = self
            children.insert(node, at: min(Int(index), children.count))
        }

        private func removeFromSuperlayer() {
            guard let parent = superlayer else { return }
            if parent.mask === self {
                parent._mask = .some(nil)
            } else {
                parent.children.removeAll { $0 === self }
            }
            superlayer = nil
        }

        // MARK: - Values

        private var _bounds: CGRect?
        var bounds: CGRect {
            get { _bounds ?? defaults.bounds }
            set { _bounds = newValue }
        }

        private var _position: CGPoint?
        var position: CGPoint {
            get { _position ?? defaults.position }
            set { _position = newValue }
        }

        private var _anchorPoint: CGPoint?
        var anchorPoint: CGPoint {
            get { _anchorPoint ?? defaults.anchorPoint }
            set { _anchorPoint = newValue }
        }

        private var _anchorPointZ: CGFloat?
        var anchorPointZ: CGFloat {
            get { _anchorPointZ ?? defaults.anchorPointZ }
            set { _anchorPointZ = newValue }
        }

        private var _zPosition: CGFloat?
        var zPosition: CGFloat {
            get { _zPosition ?? defaults.zPosition }
            set { _zPosition = newValue }
        }

        private var _transform: CATransform3D?
        var transform: CATransform3D {
            get { _transform ?? defaults.transform }
            set { _transform = newValue }
        }

        private var _sublayerTransform: CATransform3D?
        var sublayerTransform: CATransform3D {
            get { _sublayerTransform ?? defaults.sublayerTransform }
            set { _sublayerTransform = newValue }
        }

        private var _masksToBounds: Bool?
        var masksToBounds: Bool {
            get { _masksToBounds ?? defaults.masksToBounds }
            set { _masksToBounds = newValue }
        }

        private var _isDoubleSided: Bool?
        var isDoubleSided: Bool {
            get { _isDoubleSided ?? defaults.isDoubleSided }
            set { _isDoubleSided = newValue }
        }

        private var _isGeometryFlipped: Bool?
        var isGeometryFlipped: Bool {
            get { _isGeometryFlipped ?? defaults.isGeometryFlipped }
            set { _isGeometryFlipped = newValue }
        }

        private var _isHidden: Bool?
        var isHidden: Bool {
            get { _isHidden ?? defaults.isHidden }
            set { _isHidden = newValue }
        }

        private var _opacity: Float?
        var opacity: Float {
            get { _opacity ?? defaults.opacity }
            set { _opacity = newValue }
        }

        private var _backgroundColor: CGColor??
        var backgroundColor: CGColor? {
            get { _backgroundColor ?? defaults.backgroundColor }
            set { _backgroundColor = .some(newValue) }
        }

        private var _cornerRadius: CGFloat?
        var cornerRadius: CGFloat {
            get { _cornerRadius ?? defaults.cornerRadius }
            set { _cornerRadius = newValue }
        }

        private var _cornerCurve: CALayerCornerCurve?
        var cornerCurve: CALayerCornerCurve {
            get { _cornerCurve ?? defaults.cornerCurve }
            set { _cornerCurve = newValue }
        }

        private var _maskedCorners: CACornerMask?
        var maskedCorners: CACornerMask {
            get { _maskedCorners ?? defaults.maskedCorners }
            set { _maskedCorners = newValue }
        }

        private var _borderWidth: CGFloat?
        var borderWidth: CGFloat {
            get { _borderWidth ?? defaults.borderWidth }
            set { _borderWidth = newValue }
        }

        private var _borderColor: CGColor??
        var borderColor: CGColor? {
            get { _borderColor ?? defaults.borderColor }
            set { _borderColor = .some(newValue) }
        }

        private var _shadowColor: CGColor??
        var shadowColor: CGColor? {
            get { _shadowColor ?? defaults.shadowColor }
            set { _shadowColor = .some(newValue) }
        }

        private var _shadowOpacity: Float?
        var shadowOpacity: Float {
            get { _shadowOpacity ?? defaults.shadowOpacity }
            set { _shadowOpacity = newValue }
        }

        private var _shadowOffset: CGSize?
        var shadowOffset: CGSize {
            get { _shadowOffset ?? defaults.shadowOffset }
            set { _shadowOffset = newValue }
        }

        private var _shadowRadius: CGFloat?
        var shadowRadius: CGFloat {
            get { _shadowRadius ?? defaults.shadowRadius }
            set { _shadowRadius = newValue }
        }

        private var _shadowPath: CGPath??
        var shadowPath: CGPath? {
            get { _shadowPath ?? defaults.shadowPath }
            set { _shadowPath = .some(newValue) }
        }

        private var _contentsScale: CGFloat?
        var contentsScale: CGFloat {
            get { _contentsScale ?? defaults.contentsScale }
            set { _contentsScale = newValue }
        }

        private var _contentsGravity: CALayerContentsGravity?
        var contentsGravity: CALayerContentsGravity {
            get { _contentsGravity ?? defaults.contentsGravity }
            set { _contentsGravity = newValue }
        }

        private var _contentsRect: CGRect?
        var contentsRect: CGRect {
            get { _contentsRect ?? defaults.contentsRect }
            set { _contentsRect = newValue }
        }

        private var _contentsCenter: CGRect?
        var contentsCenter: CGRect {
            get { _contentsCenter ?? defaults.contentsCenter }
            set { _contentsCenter = newValue }
        }

        private var _minificationFilter: CALayerContentsFilter?
        var minificationFilter: CALayerContentsFilter {
            get { _minificationFilter ?? defaults.minificationFilter }
            set { _minificationFilter = newValue }
        }

        private var _magnificationFilter: CALayerContentsFilter?
        var magnificationFilter: CALayerContentsFilter {
            get { _magnificationFilter ?? defaults.magnificationFilter }
            set { _magnificationFilter = newValue }
        }

        private var _allowsEdgeAntialiasing: Bool?
        var allowsEdgeAntialiasing: Bool {
            get { _allowsEdgeAntialiasing ?? defaults.allowsEdgeAntialiasing }
            set { _allowsEdgeAntialiasing = newValue }
        }

        private var _allowsGroupOpacity: Bool?
        var allowsGroupOpacity: Bool {
            get { _allowsGroupOpacity ?? defaults.allowsGroupOpacity }
            set { _allowsGroupOpacity = newValue }
        }

        private var _filters: [Any]??
        var filters: [Any]? {
            get { _filters ?? defaults.filters }
            set { _filters = .some(newValue) }
        }

        private var _backgroundFilters: [Any]??
        var backgroundFilters: [Any]? {
            get { _backgroundFilters ?? defaults.backgroundFilters }
            set { _backgroundFilters = .some(newValue) }
        }

        private var _compositingFilter: Any??
        var compositingFilter: Any? {
            get { _compositingFilter ?? defaults.compositingFilter }
            set { _compositingFilter = .some(newValue) }
        }

        private var _colors: [Any]??
        var colors: [Any]? {
            get { _colors ?? (defaults as? CAGradientLayer)?.colors }
            set { _colors = .some(newValue) }
        }

        private var _locations: [NSNumber]??
        var locations: [NSNumber]? {
            get { _locations ?? (defaults as? CAGradientLayer)?.locations }
            set { _locations = .some(newValue) }
        }

        private var _startPoint: CGPoint?
        var startPoint: CGPoint {
            get { _startPoint ?? (defaults as? CAGradientLayer)?.startPoint ?? .zero }
            set { _startPoint = newValue }
        }

        private var _endPoint: CGPoint?
        var endPoint: CGPoint {
            get { _endPoint ?? (defaults as? CAGradientLayer)?.endPoint ?? .zero }
            set { _endPoint = newValue }
        }

        private var _type: CAGradientLayerType?
        var type: CAGradientLayerType {
            get { _type ?? (defaults as? CAGradientLayer)?.type ?? .axial }
            set { _type = newValue }
        }

        private var _string: Any??
        var string: Any? {
            get { _string ?? (defaults as? CATextLayer)?.string }
            set { _string = .some(newValue) }
        }

        private var _font: CFTypeRef??
        var font: CFTypeRef? {
            get { _font ?? (defaults as? CATextLayer)?.font }
            set { _font = .some(newValue) }
        }

        private var _fontSize: CGFloat?
        var fontSize: CGFloat {
            get { _fontSize ?? (defaults as? CATextLayer)?.fontSize ?? 0 }
            set { _fontSize = newValue }
        }

        private var _foregroundColor: CGColor??
        var foregroundColor: CGColor? {
            get { _foregroundColor ?? (defaults as? CATextLayer)?.foregroundColor }
            set { _foregroundColor = .some(newValue) }
        }

        private var _alignmentMode: CATextLayerAlignmentMode?
        var alignmentMode: CATextLayerAlignmentMode {
            get { _alignmentMode ?? (defaults as? CATextLayer)?.alignmentMode ?? .natural }
            set { _alignmentMode = newValue }
        }

        private var _isWrapped: Bool?
        var isWrapped: Bool {
            get { _isWrapped ?? (defaults as? CATextLayer)?.isWrapped ?? false }
            set { _isWrapped = newValue }
        }

        private var _truncationMode: CATextLayerTruncationMode?
        var truncationMode: CATextLayerTruncationMode {
            get { _truncationMode ?? (defaults as? CATextLayer)?.truncationMode ?? .none }
            set { _truncationMode = newValue }
        }

        private var _path: CGPath??
        var path: CGPath? {
            get { _path ?? (defaults as? CAShapeLayer)?.path }
            set { _path = .some(newValue) }
        }

        private var _fillColor: CGColor??
        var fillColor: CGColor? {
            get { _fillColor ?? (defaults as? CAShapeLayer)?.fillColor }
            set { _fillColor = .some(newValue) }
        }

        private var _strokeColor: CGColor??
        var strokeColor: CGColor? {
            get { _strokeColor ?? (defaults as? CAShapeLayer)?.strokeColor }
            set { _strokeColor = .some(newValue) }
        }

        private var _lineWidth: CGFloat?
        var lineWidth: CGFloat {
            get { _lineWidth ?? (defaults as? CAShapeLayer)?.lineWidth ?? 0 }
            set { _lineWidth = newValue }
        }

        private var _fillRule: CAShapeLayerFillRule?
        var fillRule: CAShapeLayerFillRule {
            get { _fillRule ?? (defaults as? CAShapeLayer)?.fillRule ?? .nonZero }
            set { _fillRule = newValue }
        }

        private var _lineCap: CAShapeLayerLineCap?
        var lineCap: CAShapeLayerLineCap {
            get { _lineCap ?? (defaults as? CAShapeLayer)?.lineCap ?? .butt }
            set { _lineCap = newValue }
        }

        private var _lineJoin: CAShapeLayerLineJoin?
        var lineJoin: CAShapeLayerLineJoin {
            get { _lineJoin ?? (defaults as? CAShapeLayer)?.lineJoin ?? .miter }
            set { _lineJoin = newValue }
        }

        private var _lineDashPattern: [NSNumber]??
        var lineDashPattern: [NSNumber]? {
            get { _lineDashPattern ?? (defaults as? CAShapeLayer)?.lineDashPattern }
            set { _lineDashPattern = .some(newValue) }
        }

        private var _lineDashPhase: CGFloat?
        var lineDashPhase: CGFloat {
            get { _lineDashPhase ?? (defaults as? CAShapeLayer)?.lineDashPhase ?? 0 }
            set { _lineDashPhase = newValue }
        }

        private var _miterLimit: CGFloat?
        var miterLimit: CGFloat {
            get { _miterLimit ?? (defaults as? CAShapeLayer)?.miterLimit ?? 0 }
            set { _miterLimit = newValue }
        }

        private var _strokeStart: CGFloat?
        var strokeStart: CGFloat {
            get { _strokeStart ?? (defaults as? CAShapeLayer)?.strokeStart ?? 0 }
            set { _strokeStart = newValue }
        }

        private var _strokeEnd: CGFloat?
        var strokeEnd: CGFloat {
            get { _strokeEnd ?? (defaults as? CAShapeLayer)?.strokeEnd ?? 0 }
            set { _strokeEnd = newValue }
        }

        private enum Contents {
            case value(Any?)
            case liveBackingStore(Any)
        }

        private var _contents: Contents?
        var contents: Any? {
            get {
                switch _contents {
                case let .value(value): return value
                case let .liveBackingStore(backingStore): return backingStore
                case nil: return defaults.contents
                }
            }
            set { _contents = .value(newValue) }
        }

        func setBackingStoreContents(_ value: Any) {
            _contents = .liveBackingStore(value)
        }

        /// The live `CABackingStore` if this node still holds one that hasn't been copied into a `CGImage`.
        var liveBackingStore: Any? {
            if case let .liveBackingStore(backingStore) = _contents { return backingStore }
            return nil
        }

        var hasLiveBackingStore: Bool {
            liveBackingStore != nil
        }

        /// Whether `pinBackingStore` replaced this node's backing store with a bitmap below `contentsScale`,
        /// so any later cover on the same copy still outsets by 1 pixel to keep downsampled edge pixels hidden.
        private(set) var pinnedDownsampled = false

        /// The frame setter of a layer with no transform: its bounds keep their origin.
        var frame: CGRect {
            get { bounds.applying(toSuperlayer) }
            set {
                bounds = CGRect(origin: bounds.origin, size: newValue.size)
                position = CGPoint(x: newValue.minX + anchorPoint.x * newValue.width, y: newValue.minY + anchorPoint.y * newValue.height)
            }
        }

        func affineTransform() -> CGAffineTransform {
            CATransform3DGetAffineTransform(transform)
        }

        /// A private layer value, read and written through KVC: nil when never set.
        func privateValue(for key: PostHogGPUMirrorCapture.PrivateLayerKey) -> NSObject?? {
            privateValues.first { $0.key.name == key.name }.map(\.value)
        }

        func setPrivateValue(_ value: NSObject?, for key: PostHogGPUMirrorCapture.PrivateLayerKey) {
            if let index = privateValues.firstIndex(where: { $0.key.name == key.name }) {
                privateValues[index].value = value
            } else {
                privateValues.append((key, value))
            }
        }

        private var toSuperlayer: CGAffineTransform {
            let anchor = CGPoint(x: bounds.minX + anchorPoint.x * bounds.width, y: bounds.minY + anchorPoint.y * bounds.height)
            return CGAffineTransform(translationX: -anchor.x, y: -anchor.y).concatenating(affineTransform())
                .concatenating(CGAffineTransform(translationX: position.x, y: position.y))
        }

        // MARK: - Layers

        /// Main thread. Lets go of the window's layer, so the node, freed off-main, never holds a window layer's last
        /// reference.
        func dropSource() {
            source = nil
        }

        /// Main thread, inside a transaction the caller commits. Builds the layer tree from the nodes alone and the layers
        /// prebuilt on main: no host layer, UIKit or presentation is read. `made` sees each node with its layer.
        func materialize(_ made: (MirrorNode, CALayer) -> Void) -> CALayer { // swiftlint:disable:this cyclomatic_complexity
            let layer = prebuilt ?? Self.makeLayer(kind)
            if let gradient = layer as? CAGradientLayer {
                if let value = _colors { gradient.colors = value }
                if let value = _locations { gradient.locations = value }
                if let value = _startPoint { gradient.startPoint = value }
                if let value = _endPoint { gradient.endPoint = value }
                if let value = _type { gradient.type = value }
            }
            if let text = layer as? CATextLayer {
                if let value = _string { text.string = value }
                if let value = _font { text.font = value }
                if let value = _fontSize { text.fontSize = value }
                if let value = _foregroundColor { text.foregroundColor = value }
                if let value = _alignmentMode { text.alignmentMode = value }
                if let value = _isWrapped { text.isWrapped = value }
                if let value = _truncationMode { text.truncationMode = value }
            }
            if let shape = layer as? CAShapeLayer {
                if let value = _path { shape.path = value }
                if let value = _fillColor { shape.fillColor = value }
                if let value = _strokeColor { shape.strokeColor = value }
                if let value = _lineWidth { shape.lineWidth = value }
                if let value = _fillRule { shape.fillRule = value }
                if let value = _lineCap { shape.lineCap = value }
                if let value = _lineJoin { shape.lineJoin = value }
                if let value = _lineDashPattern { shape.lineDashPattern = value }
                if let value = _lineDashPhase { shape.lineDashPhase = value }
                if let value = _miterLimit { shape.miterLimit = value }
                if let value = _strokeStart { shape.strokeStart = value }
                if let value = _strokeEnd { shape.strokeEnd = value }
            }
            if let value = _bounds { layer.bounds = value }
            if let value = _position { layer.position = value }
            if let value = _anchorPoint { layer.anchorPoint = value }
            if let value = _anchorPointZ { layer.anchorPointZ = value }
            if let value = _zPosition { layer.zPosition = value }
            if let value = _transform { layer.transform = value }
            if let value = _sublayerTransform { layer.sublayerTransform = value }
            if let value = _masksToBounds { layer.masksToBounds = value }
            if let value = _isDoubleSided { layer.isDoubleSided = value }
            if let value = _isGeometryFlipped { layer.isGeometryFlipped = value }
            if let value = _isHidden { layer.isHidden = value }
            if let value = _opacity { layer.opacity = value }
            if let value = _backgroundColor { layer.backgroundColor = value }
            if let value = _cornerRadius { layer.cornerRadius = value }
            if let value = _cornerCurve { layer.cornerCurve = value }
            if let value = _maskedCorners { layer.maskedCorners = value }
            if let value = _borderWidth { layer.borderWidth = value }
            if let value = _borderColor { layer.borderColor = value }
            if let value = _shadowColor { layer.shadowColor = value }
            if let value = _shadowOpacity { layer.shadowOpacity = value }
            if let value = _shadowOffset { layer.shadowOffset = value }
            if let value = _shadowRadius { layer.shadowRadius = value }
            if let value = _shadowPath { layer.shadowPath = value }
            if let value = _contentsScale { layer.contentsScale = value }
            if let value = _contentsGravity { layer.contentsGravity = value }
            if let value = _contentsRect { layer.contentsRect = value }
            if let value = _contentsCenter { layer.contentsCenter = value }
            if let value = _minificationFilter { layer.minificationFilter = value }
            if let value = _magnificationFilter { layer.magnificationFilter = value }
            if let value = _allowsEdgeAntialiasing { layer.allowsEdgeAntialiasing = value }
            if let value = _allowsGroupOpacity { layer.allowsGroupOpacity = value }
            if let value = _filters { layer.filters = value }
            if let value = _backgroundFilters { layer.backgroundFilters = value }
            if let value = _compositingFilter { layer.compositingFilter = value }
            for (key, value) in privateValues {
                key.apply(value, to: layer)
            }
            if hasSetSublayers || !children.isEmpty {
                layer.sublayers = children.isEmpty ? nil : children.map { $0.materialize(made) }
            }
            if let mask = _mask {
                layer.mask = mask?.materialize(made)
            }
            // Last: a text layer queues a redisplay when its string or scale changes, which would draw over the
            // contents at commit. Setting contents cancels it.
            applyContents(to: layer)
            made(self, layer)
            return layer
        }

        private static let maxBackingStorePixels = 4_194_304

        /// Runs `body` synchronously with the single scratch `CALayer` owned exclusively by
        /// `BackingStoreCopyWorker`'s non-exiting pthread. Returns `false` if the worker thread could not start.
        static func withBackingStoreCopyScratch(_ body: @escaping (CALayer) -> Void) -> Bool {
            BackingStoreCopyWorker.shared.sync(body)
        }

        #if TESTING
            static var backingStoreCopyWaitingCallersForTesting: Int {
                BackingStoreCopyWorker.shared.waitingCallersForTesting
            }
        #endif

        /// Runs exclusively on `BackingStoreCopyWorker`'s non-exiting pthread. Replaces a live `CABackingStore` with a
        /// copied `CGImage` on this node before main-thread `materialize`, keeping pixel copy work off-main without
        /// committing any `CATransaction`.
        func prepareBackingStore(captureScale: CGFloat, scratch: CALayer) {
            assert(BackingStoreCopyWorker.isOnWorkerThread, "prepareBackingStore must run on BackingStoreCopyWorker's non-exiting pthread")
            guard case let .liveBackingStore(backingStore) = _contents else { return }
            autoreleasepool {
                if let copied = copyBackingStore(backingStore, captureScale: captureScale, scratch: scratch) {
                    _contents = .value(copied.image)
                    _contentsGravity = .resize
                    _contentsScale = copied.scale
                    _contentsRect = PostHogGPUMirrorCapture.unitRect
                    _contentsCenter = PostHogGPUMirrorCapture.unitRect
                } else {
                    _contents = .value(nil)
                }
            }
        }

        /// Fail-closed fallback when the backing-store copy worker cannot be started, so a live `CABackingStore` never
        /// reaches `CARenderer`.
        func clearLiveBackingStore() {
            if case .liveBackingStore = _contents {
                _contents = .value(nil)
            }
        }

        private struct BackingStoreSource {
            let contents: Any
            let size: CGSize
            let contentsScale: CGFloat
            let contentsGravity: CALayerContentsGravity
            let contentsRect: CGRect
            let contentsCenter: CGRect
        }

        private struct BackingStoreImage {
            let image: CGImage
            let scale: CGFloat
            let bytes: Int
        }

        /// Main thread. Copies a live backing store into an immutable `CGImage` on this node, bounded by `maxPixels`
        /// without downscaling past `copyPixelScale` (falling back to capture scale if a non-`.resize` store exceeds
        /// `maxPixels` at native density). Returns the bitmap's byte size and whether it was drawn below `contentsScale`,
        /// or nil when it can't be copied within `maxPixels`.
        func pinBackingStore(captureScale: CGFloat, maxPixels: Int, toWindow: CGAffineTransform? = nil) -> (bytes: Int, resampled: Bool)? {
            dispatchPrecondition(condition: .onQueue(.main))
            guard let backingStore = liveBackingStore else { return nil }
            let safeContentsScale = contentsScale > 0 && contentsScale.isFinite ? contentsScale : 1
            let resolvedToWindow = toWindow ?? placement?.toWindow
            let requestedScale = Self.copyPixelScale(
                contentsScale: safeContentsScale,
                contentsGravity: contentsGravity,
                toWindow: resolvedToWindow,
                captureScale: captureScale
            )
            let source = BackingStoreSource(
                contents: backingStore,
                size: bounds.size,
                contentsScale: safeContentsScale,
                contentsGravity: contentsGravity,
                contentsRect: contentsRect,
                contentsCenter: contentsCenter
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let scratch = CALayer()
            let copied: BackingStoreImage
            if let nativeOrResize = Self.rasterizeBackingStore(
                source,
                requestedScale: requestedScale,
                maxPixels: maxPixels,
                downscaleToFit: false,
                interpolationQuality: requestedScale < safeContentsScale ? .low : .high,
                scratch: scratch
            ) {
                copied = nativeOrResize
            } else if contentsGravity != .resize,
                      case let cappedScale = Self.copyPixelScale(
                          contentsScale: safeContentsScale,
                          contentsGravity: .resize,
                          toWindow: resolvedToWindow,
                          captureScale: captureScale
                      ),
                      cappedScale < requestedScale,
                      let downsampled = Self.rasterizeBackingStore(
                          source,
                          requestedScale: cappedScale,
                          maxPixels: maxPixels,
                          downscaleToFit: false,
                          interpolationQuality: .low,
                          scratch: scratch
                      )
            {
                copied = downsampled
            } else {
                return nil
            }
            let resampled = copied.scale < safeContentsScale
            applyPinnedBackingStore(copied.image, scale: copied.scale, resampled: resampled)
            return (copied.bytes, resampled)
        }

        /// Replaces this node's backing store with an already-pinned bitmap from another copy of the same source.
        func applyPinnedBackingStore(_ image: CGImage, scale: CGFloat, resampled: Bool) {
            pinnedDownsampled = resampled
            contents = image
            contentsScale = scale
            contentsGravity = .resize
            contentsRect = PostHogGPUMirrorCapture.unitRect
            contentsCenter = PostHogGPUMirrorCapture.unitRect
        }

        /// CARenderer drawing a host's live backing store can leave the host's own static drawing blank on screen.
        private func applyContents(to layer: CALayer) {
            switch _contents {
            case let .value(value):
                layer.contents = value
            case .liveBackingStore:
                // Never hand a live backing store to `CARenderer`; production frames run `prepareBackingStore` first.
                layer.contents = nil
            case nil:
                break
            }
        }

        /// Only `.resize` contents are capped to the capture scale. Any other gravity is copied at the store's own density so
        /// it renders exactly like the live store, which the GPU mask goldens pin; a capped copy renders drawn text differently.
        static func copyPixelScale(
            contentsScale: CGFloat,
            contentsGravity: CALayerContentsGravity,
            toWindow: CGAffineTransform?,
            captureScale: CGFloat
        ) -> CGFloat {
            let safeContentsScale = contentsScale > 0 && contentsScale.isFinite ? contentsScale : 1
            guard contentsGravity == .resize,
                  captureScale > 0, captureScale.isFinite,
                  let toWindow
            else { return safeContentsScale }
            let transformScale = max(hypot(toWindow.a, toWindow.b), hypot(toWindow.c, toWindow.d))
            let effectiveCaptureScale = captureScale * (transformScale.isFinite && transformScale > 1 ? transformScale : 1)
            return min(safeContentsScale, effectiveCaptureScale)
        }

        /// Copies the backing store into an image sized to this node's bounds; unclipped content spilling past
        /// bounds under a non-resizing `contentsGravity` is clipped to the bounds.
        private func copyBackingStore(_ contents: Any, captureScale: CGFloat, scratch: CALayer) -> BackingStoreImage? {
            let rawScale = contentsScale
            let safeContentsScale = rawScale > 0 && rawScale.isFinite ? rawScale : 1
            let requestedScale = Self.copyPixelScale(
                contentsScale: safeContentsScale,
                contentsGravity: contentsGravity,
                toWindow: placement?.toWindow,
                captureScale: captureScale
            )
            let source = BackingStoreSource(
                contents: contents,
                size: bounds.size,
                contentsScale: safeContentsScale,
                contentsGravity: contentsGravity,
                contentsRect: contentsRect,
                contentsCenter: contentsCenter
            )
            return Self.rasterizeBackingStore(
                source,
                requestedScale: requestedScale,
                maxPixels: Self.maxBackingStorePixels,
                downscaleToFit: true,
                interpolationQuality: .high,
                scratch: scratch
            )
        }

        /// Renders a backing store into an immutable BGRA `CGImage` sized to `source.size` using the caller-owned
        /// `scratch` layer so off-main callers never allocate a `CALayer` or commit a `CATransaction`. When
        /// `downscaleToFit` is false, stores above `maxPixels` return nil rather than shrinking below `requestedScale`.
        private static func rasterizeBackingStore(
            _ source: BackingStoreSource,
            requestedScale: CGFloat,
            maxPixels: Int,
            downscaleToFit: Bool,
            interpolationQuality: CGInterpolationQuality,
            scratch: CALayer
        ) -> BackingStoreImage? {
            let size = source.size
            guard maxPixels > 0, maxPixels <= Int.max / 4,
                  size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
                  requestedScale.isFinite, requestedScale > 0
            else { return nil }
            let maxPixelsFloat = CGFloat(maxPixels)
            let upWidth = (size.width * requestedScale - 0.001).rounded(.up)
            let upHeight = (size.height * requestedScale - 0.001).rounded(.up)
            let pixelScale: CGFloat
            let rawWidth: CGFloat
            let rawHeight: CGFloat
            if upWidth.isFinite, upHeight.isFinite, upWidth <= maxPixelsFloat, upHeight <= maxPixelsFloat, upWidth * upHeight <= maxPixelsFloat {
                pixelScale = requestedScale
                rawWidth = upWidth
                rawHeight = upHeight
            } else if downscaleToFit {
                let boundsArea = size.width * size.height
                guard boundsArea.isFinite, boundsArea > 0 else { return nil }
                pixelScale = min(requestedScale, (maxPixelsFloat / boundsArea).squareRoot())
                guard pixelScale.isFinite, pixelScale > 0 else { return nil }
                rawWidth = (size.width * pixelScale).rounded(.down)
                rawHeight = (size.height * pixelScale).rounded(.down)
            } else {
                return nil
            }
            guard rawWidth.isFinite, rawHeight.isFinite,
                  rawWidth >= 1, rawHeight >= 1,
                  rawWidth <= maxPixelsFloat, rawHeight <= maxPixelsFloat
            else { return nil }
            let pixelsWidth = Int(rawWidth)
            let pixelsHeight = Int(rawHeight)
            guard pixelsWidth <= maxPixels / pixelsHeight,
                  let context = CGContext(data: nil, width: pixelsWidth, height: pixelsHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB) ?? PostHogGraphicsImageRenderer.colorSpace(for: .unspecified),
                                          bitmapInfo: PostHogGPUMirrorCapture.Target.bgraBitmapInfo)
            else { return nil }
            context.interpolationQuality = interpolationQuality
            context.translateBy(x: 0, y: CGFloat(pixelsHeight))
            context.scaleBy(x: CGFloat(pixelsWidth) / size.width, y: -CGFloat(pixelsHeight) / size.height)
            scratch.bounds = CGRect(origin: .zero, size: size)
            scratch.contents = source.contents
            scratch.contentsGravity = source.contentsGravity
            scratch.contentsScale = source.contentsScale
            scratch.contentsRect = source.contentsRect
            scratch.contentsCenter = source.contentsCenter
            scratch.render(in: context)
            scratch.contents = nil
            guard let image = context.makeImage() else { return nil }
            return BackingStoreImage(image: image, scale: pixelScale, bytes: pixelsWidth * pixelsHeight * 4)
        }

        // MARK: - Conversion

        /// `rect`, in this node's bounds coordinates, in `target`'s, as `CALayer.convert(_:to:)` gives it for the
        /// materialized layers.
        func convert(_ rect: CGRect, to target: MirrorNode) -> CGRect {
            mappedUp(rect, to: target) ?? convertThroughLayers(rect, to: target)
        }

        /// Exact 2D affine transform from this node's bounds coordinates to `target`'s, or nil if any step up to
        /// `target` is 3D, non-affine, passes through a transform layer, or `target` isn't an ancestor.
        func affineTransform(to target: MirrorNode) -> CGAffineTransform? {
            var composed = CATransform3DIdentity
            var node = self
            while node !== target {
                guard let parent = node.superlayer, node.kind != .transform, parent.kind != .transform else { return nil }
                let step = node.transform(toSuperlayer: parent)
                guard CATransform3DIsAffine(step) else { return nil }
                composed = CATransform3DConcat(composed, step)
                node = parent
            }
            guard CATransform3DIsAffine(composed) else { return nil }
            return CATransform3DGetAffineTransform(composed)
        }

        /// Core Animation's own mapping up to an ancestor, checked against it: affine steps compose exactly, and a 3D step
        /// composes only onto nothing pending, else the rect is bounded before and after it. nil where that isn't known to
        /// hold: a transform layer on the way, `target` not above, or a corner behind the eye.
        private func mappedUp(_ rect: CGRect, to target: MirrorNode) -> CGRect? {
            var rect = rect
            var pending = CATransform3DIdentity
            var node = self
            while node !== target {
                guard let parent = node.superlayer, node.kind != .transform, parent.kind != .transform else { return nil }
                var step = node.transform(toSuperlayer: parent)
                let isAffine = CATransform3DIsAffine(step)
                step.m13 = 0
                step.m23 = 0
                step.m33 = 0
                step.m43 = 0
                if isAffine {
                    pending = CATransform3DConcat(pending, step)
                } else if CATransform3DIsIdentity(pending) {
                    pending = step
                } else {
                    guard let bounded = rect.boundingBox(projectedBy: pending)?.boundingBox(projectedBy: step) else { return nil }
                    rect = bounded
                    pending = CATransform3DIdentity
                }
                node = parent
            }
            return rect.boundingBox(projectedBy: pending)
        }

        /// Maps this space into `superlayer`'s, as Core Animation places a sublayer (or a mask).
        private func transform(toSuperlayer superlayer: MirrorNode) -> CATransform3D {
            var transform = CATransform3DIdentity
            if isGeometryFlipped {
                transform = CATransform3DTranslate(CATransform3DMakeScale(1, -1, 1), 0, -(bounds.minY + bounds.maxY), 0)
            }
            let anchor = CGPoint(x: bounds.minX + anchorPoint.x * bounds.width, y: bounds.minY + anchorPoint.y * bounds.height)
            transform = CATransform3DConcat(transform, CATransform3DMakeTranslation(-anchor.x, -anchor.y, -anchorPointZ))
            transform = CATransform3DConcat(transform, self.transform)
            transform = CATransform3DConcat(transform, CATransform3DMakeTranslation(position.x, position.y, zPosition))
            let parentBounds = superlayer.bounds
            let parentAnchor = CATransform3DMakeTranslation(parentBounds.minX + superlayer.anchorPoint.x * parentBounds.width,
                                                            parentBounds.minY + superlayer.anchorPoint.y * parentBounds.height,
                                                            superlayer.anchorPointZ)
            transform = CATransform3DConcat(transform, CATransform3DInvert(parentAnchor))
            transform = CATransform3DConcat(transform, superlayer.sublayerTransform)
            return CATransform3DConcat(transform, parentAnchor)
        }

        /// Rare cases `mappedUp` doesn't model: asks Core Animation, on stand-in layers with the geometry of the nodes
        /// above this one and `target`.
        private func convertThroughLayers(_ rect: CGRect, to target: MirrorNode) -> CGRect {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            var standIns: [ObjectIdentifier: CALayer] = [:]
            func standIn(_ node: MirrorNode) -> CALayer {
                if let made = standIns[ObjectIdentifier(node)] { return made }
                let layer: CALayer = node.kind == .transform ? CATransformLayer() : CALayer()
                standIns[ObjectIdentifier(node)] = layer
                layer.bounds = node.bounds
                layer.position = node.position
                layer.anchorPoint = node.anchorPoint
                layer.anchorPointZ = node.anchorPointZ
                layer.zPosition = node.zPosition
                layer.transform = node.transform
                layer.sublayerTransform = node.sublayerTransform
                layer.isGeometryFlipped = node.isGeometryFlipped
                if let parent = node.superlayer {
                    let parentLayer = standIn(parent)
                    if parent.mask === node { parentLayer.mask = layer } else { parentLayer.addSublayer(layer) }
                }
                return layer
            }
            return standIn(self).convert(rect, to: standIn(target))
        }
    }

    private extension CGRect {
        /// The bounding box of the corners `transform` maps, nil when one lands behind the eye or off any finite position.
        func boundingBox(projectedBy transform: CATransform3D) -> CGRect? {
            if CATransform3DIsIdentity(transform) { return self }
            var minX = CGFloat.infinity, minY = CGFloat.infinity, maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
            for corner in [CGPoint(x: self.minX, y: self.minY), CGPoint(x: self.maxX, y: self.minY),
                           CGPoint(x: self.minX, y: self.maxY), CGPoint(x: self.maxX, y: self.maxY)]
            {
                let depth = corner.x * transform.m14 + corner.y * transform.m24 + transform.m44
                guard depth > 0, depth.isFinite else { return nil }
                let projectedX = (corner.x * transform.m11 + corner.y * transform.m21 + transform.m41) / depth
                let projectedY = (corner.x * transform.m12 + corner.y * transform.m22 + transform.m42) / depth
                guard projectedX.isFinite, projectedY.isFinite else { return nil }
                minX = Swift.min(minX, projectedX)
                maxX = Swift.max(maxX, projectedX)
                minY = Swift.min(minY, projectedY)
                maxY = Swift.max(maxY, projectedY)
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
    }

    /// Runs all off-main backing-store `CALayer.render(in:)` copies on one lazily started, detached, non-exiting
    /// pthread without a `RunLoop`. A reapable GCD worker commits any implicit `CATransaction` created by mutating
    /// a `CALayer` when GCD reaps the idle thread (`CA::Transaction::release_thread`). Because this thread never exits
    /// and has no `RunLoop`, its implicit transaction is never committed; `CA_ASSERT_MAIN_THREAD_TRANSACTIONS=1` still
    /// traps on layer mutation off-main, since that assertion checks the mutating thread rather than the commit.
    private final class BackingStoreCopyWorker {
        static let shared = BackingStoreCopyWorker()

        private static let workerKey: pthread_key_t? = {
            var key = pthread_key_t()
            return pthread_key_create(&key, nil) == 0 ? key : nil
        }()

        static var isOnWorkerThread: Bool {
            guard let key = workerKey else { return true }
            return pthread_getspecific(key) != nil
        }

        private let callerLock = NSLock()
        private let workCondition = NSCondition()
        private var started = false
        private var pendingWork: ((CALayer) -> Void)?
        private var completed = false

        #if TESTING
            private let waitingCallersLock = NSLock()
            private var waitingCallers = 0

            var waitingCallersForTesting: Int {
                waitingCallersLock.withLock { waitingCallers }
            }
        #endif

        func sync(_ body: @escaping (CALayer) -> Void) -> Bool {
            #if TESTING
                waitingCallersLock.withLock { waitingCallers += 1 }
                callerLock.lock()
                waitingCallersLock.withLock { waitingCallers -= 1 }
            #else
                callerLock.lock()
            #endif
            defer { callerLock.unlock() }

            workCondition.lock()
            if !started {
                guard startThread() else {
                    workCondition.unlock()
                    return false
                }
                started = true
            }
            completed = false
            pendingWork = body
            workCondition.signal()
            while !completed {
                workCondition.wait()
            }
            pendingWork = nil
            workCondition.unlock()
            return true
        }

        private func startThread() -> Bool {
            var attr = pthread_attr_t()
            guard pthread_attr_init(&attr) == 0 else { return false }
            defer { pthread_attr_destroy(&attr) }
            guard pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED) == 0 else { return false }
            // Align QoS with `encodeQueue` (`userInitiated`) to avoid priority inversion during frame capture.
            _ = pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0)

            let context = Unmanaged.passRetained(self).toOpaque()
            var thread: pthread_t?
            let result = pthread_create(&thread, &attr, { rawPointer in
                let worker = Unmanaged<BackingStoreCopyWorker>.fromOpaque(rawPointer).takeRetainedValue()
                pthread_setname_np("com.posthog.replay.backingStoreCopy")
                worker.run()
                return nil
            }, context)
            if result != 0 {
                Unmanaged<BackingStoreCopyWorker>.fromOpaque(context).release()
                return false
            }
            return true
        }

        private func takeNextWork() -> (CALayer) -> Void {
            workCondition.lock()
            defer { workCondition.unlock() }
            while true {
                if let work = pendingWork {
                    pendingWork = nil
                    return work
                }
                workCondition.wait()
            }
        }

        private func run() {
            if let key = Self.workerKey {
                pthread_setspecific(key, UnsafeRawPointer(bitPattern: 1))
            }
            let scratch = CALayer()
            let disabled = NSNull()
            scratch.actions = [
                "bounds": disabled,
                "contents": disabled,
                "contentsGravity": disabled,
                "contentsScale": disabled,
                "contentsRect": disabled,
                "contentsCenter": disabled,
            ]
            while true {
                autoreleasepool {
                    let work = takeNextWork()
                    work(scratch)
                    // Always drop references to the host's `CABackingStore`, even if `work` returns early.
                    scratch.contents = nil
                }
                workCondition.lock()
                completed = true
                workCondition.signal()
                workCondition.unlock()
            }
        }
    }
#endif
