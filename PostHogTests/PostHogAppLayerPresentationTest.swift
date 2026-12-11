#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @testable import PostHog
    import QuartzCore
    import Testing
    import UIKit

    @Suite("Replay never copies an app-defined layer's presentation", .serialized)
    @MainActor
    struct PostHogAppLayerPresentationTest {
        private typealias Sut = (sdk: PostHogSDK, integration: PostHogReplayIntegration)

        private func makeSut() -> Sut {
            let config = PostHogConfig(projectToken: "phc_appLayerPresentationTest")
            config.disableReachabilityForTesting = true
            config.sessionReplayConfig.maskAllTextInputs = true
            PostHogReplayIntegration.clearInstalls()
            let sdk = PostHogSDK.with(config)
            let integration = PostHogReplayIntegration()
            _ = integration.install(sdk)
            return (sdk, integration)
        }

        private func teardown(_ sut: Sut) {
            sut.integration.uninstall(sut.sdk)
            sut.sdk.close()
        }

        private func commit() async throws {
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        /// A masked field under an app-defined container, committed and settled.
        private func fieldUnderAppLayer(in window: UIWindow) async throws -> (container: UIView, field: UIView) {
            let container = AppLayerView(frame: CGRect(x: 20, y: 20, width: 160, height: 160))
            let field = UITextField(frame: CGRect(x: 10, y: 10, width: 120, height: 60))
            field.text = "secret"
            container.addSubview(field)
            window.addSubview(container)
            window.layoutIfNeeded()
            try await commit()
            try #require(container.layer.isAppDefined)
            AppLayer.copies = 0
            return (container, field)
        }

        @Test("Only layer classes the app defines count as app-defined")
        func appDefinedClassification() {
            #expect(!CALayer().isAppDefined)
            #expect(!CAShapeLayer().isAppDefined)
            #expect(!CAGradientLayer().isAppDefined)
            #expect(!UIView().layer.isAppDefined)
            #expect(!UITextField().layer.isAppDefined)
            #expect(AppLayer().isAppDefined)
        }

        @Test("A masked field under a still app-defined layer is masked where it sits")
        func fieldUnderStillAppLayerIsMaskedWhereItSits() async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let (_, field) = try await fieldUnderAppLayer(in: window)

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(AppLayer.copies == 0)
            #expect(rects == [field.convert(field.bounds, to: window)])
        }

        @Test("A masked field under a moving app-defined layer is masked over the whole window")
        func fieldUnderMovingAppLayerFailsClosed() async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let (container, _) = try await fieldUnderAppLayer(in: window)
            try await hold(container.layer, keyPath: "position", at: NSValue(cgPoint: CGPoint(x: 100, y: 250)))
            AppLayer.copies = 0

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(AppLayer.copies == 0)
            #expect(rects.contains { $0.contains(window.bounds) }, "\(rects)")
        }

        @Test("A masked view moved under an app-defined layer in this turn is masked where it draws")
        func viewMovedUnderAppLayerBeforeCommitIsMaskedWhereItDraws() async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let (container, field) = try await fieldUnderAppLayer(in: window)

            // No animation and no commit: until Core Animation commits, the model is ahead of what's drawn.
            field.frame.origin.y = 150

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            // The field's own layer is a system one, so its presentation is safe to read; the container doesn't move.
            let drawn = try #require(field.layer.presentation()).frame.offsetBy(dx: container.frame.minX, dy: container.frame.minY)
            #expect(AppLayer.copies == 0)
            #expect(rects.contains { $0.contains(drawn) }, "drawn at \(drawn), masked \(rects)")
        }

        @Test("A transparent app-defined masked view that's animating stays masked")
        func animatingTransparentAppLayerStaysMasked() async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let view = AppLayerView(frame: CGRect(x: 20, y: 40, width: 120, height: 60))
            view.accessibilityIdentifier = "ph-no-capture"
            view.alpha = 0
            window.addSubview(view)
            window.layoutIfNeeded()
            try await commit()
            try await hold(view.layer, keyPath: "opacity", at: 1)
            AppLayer.copies = 0

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(AppLayer.copies == 0)
            #expect(rects.contains { $0.contains(view.frame) }, "\(rects)")
        }

        @Test("A collapsed clipping app-defined view that's animating keeps its children masked")
        func collapsingAppLayerKeepsChildrenMasked() async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let container = AppLayerView(frame: .zero)
            container.clipsToBounds = true
            let field = UITextField(frame: CGRect(x: 10, y: 10, width: 120, height: 60))
            field.text = "secret"
            container.addSubview(field)
            window.addSubview(container)
            window.layoutIfNeeded()
            try await commit()
            try await hold(container.layer, keyPath: "bounds", at: NSValue(cgRect: CGRect(x: 0, y: 0, width: 160, height: 160)))
            AppLayer.copies = 0

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(AppLayer.copies == 0)
            #expect(rects.contains { $0.contains(window.bounds) }, "\(rects)")
        }

        @Test("An unclipped masked image view with an app-defined layer is masked wherever a replaced image could draw")
        func unclippedAppLayerImageViewFailsClosed() async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let imageView = AppLayerImageView(image: try magentaImage(CGSize(width: 20, height: 20)))
            imageView.frame = CGRect(x: 80, y: 120, width: 40, height: 40)
            imageView.contentMode = .center
            imageView.accessibilityIdentifier = "ph-no-capture"
            window.addSubview(imageView)
            window.layoutIfNeeded()
            try await commit()
            AppLayer.copies = 0

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(AppLayer.copies == 0)
            #expect(rects.contains { $0.contains(window.bounds) }, "\(rects)")
        }

        @Test("A window of UIKit views holds no app-defined layer and keeps its motion frames")
        func uikitWindowKeepsMotionFrames() async throws {
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let field = UITextField()
            field.text = "secret"
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            let stack = UIStackView(arrangedSubviews: [
                field, UILabel(), UIImageView(image: UIImage(systemName: "star")), UISwitch(), UISlider(), spinner,
                UIButton(type: .system), UIVisualEffectView(effect: UIBlurEffect(style: .regular)), UITableView(),
            ])
            stack.axis = .vertical
            stack.frame = window.bounds
            window.addSubview(stack)
            window.layoutIfNeeded()
            try await commit()

            #expect(!window.layer.containsAppDefinedLayer)
            #expect(window.toImage(renderer: .presentationTree) != nil)
        }

        @Test("A motion frame of a window holding an app-defined layer is skipped")
        func motionFrameWithAppLayerIsSkipped() async throws {
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            _ = try await fieldUnderAppLayer(in: window)

            #expect(window.toImage(renderer: .presentationTree) == nil)
            #expect(AppLayer.copies == 0)
        }
    }

    @Suite("The per-walk chain memo answers what the per-region walk does", .serialized)
    @MainActor
    struct PostHogChainMemoTest {
        private static let depth = 30
        private static let leafFields = 10

        private typealias Sut = (sdk: PostHogSDK, integration: PostHogReplayIntegration)

        private func makeSut() -> Sut {
            let config = PostHogConfig(projectToken: "phc_chainMemoTest")
            config.disableReachabilityForTesting = true
            config.sessionReplayConfig.maskAllTextInputs = true
            PostHogReplayIntegration.clearInstalls()
            let sdk = PostHogSDK.with(config)
            let integration = PostHogReplayIntegration()
            _ = integration.install(sdk)
            return (sdk, integration)
        }

        private func teardown(_ sut: Sut) {
            sut.integration.uninstall(sut.sdk)
            sut.sdk.close()
        }

        private func commit() async throws {
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        /// `depth` nested containers, the one at `appDefinedAt` app-defined, with a masked field at every level and
        /// `leafFields` more in the deepest. Returns the containers, outermost first.
        private func nestedFields(appDefinedAt: Int?, in window: UIWindow) -> [UIView] {
            var containers: [UIView] = []
            var parent: UIView = window
            for level in 0 ..< Self.depth {
                let frame = level == 0 ? parent.bounds : parent.bounds.insetBy(dx: 2, dy: 2)
                let container = level == appDefinedAt ? AppLayerView(frame: frame) : UIView(frame: frame)
                parent.addSubview(container)
                let field = UITextField(frame: CGRect(x: 1, y: 1, width: 20, height: 8))
                field.text = "secret"
                container.addSubview(field)
                containers.append(container)
                parent = container
            }
            for index in 0 ..< Self.leafFields {
                let field = UITextField(frame: CGRect(x: 0, y: 12 + CGFloat(index) * 16, width: 60, height: 14))
                field.text = "secret"
                parent.addSubview(field)
            }
            return containers
        }

        private func allLayers(_ layer: CALayer) -> [CALayer] {
            [layer] + (layer.sublayers ?? []).flatMap(allLayers) + (layer.mask.map(allLayers) ?? [])
        }

        /// Steps a chain memo that keeps only "app-defined" may take to answer each of `layers` once: one per layer
        /// with an app-defined chain, and a full walk to the root for each of the others.
        private func memoStepBound(_ layers: [CALayer]) -> Int {
            layers.reduce(0) { steps, layer in
                steps + (layer.hasAppDefinedLayerInChain ? 1 : Array(sequence(first: layer, next: \.superlayer)).count)
            }
        }

        @Test("Each layer gets the same chain answers with the memo, and a walk classifies each app-defined chain once",
              arguments: [Int?.none, 0, 10, 29], [false, true])
        func memoMatchesWalk(appDefinedAt: Int?, animating: Bool) async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let containers = nestedFields(appDefinedAt: appDefinedAt, in: window)
            window.layoutIfNeeded()
            try await commit()
            if animating {
                try await hold(containers[Self.depth / 2].layer, keyPath: "opacity", at: 1)
            }
            let layers = allLayers(window.layer)

            CALayer.chainStepsForTesting = 0
            let walked = layers.map { ($0.hasAppDefinedLayerInChain, $0.hasAnimationInChain) }
            let walkedSteps = CALayer.chainStepsForTesting
            CALayer.chainStepsForTesting = 0
            let memoized = CALayer.memoizingChains { layers.map { ($0.hasAppDefinedLayerInChain, $0.hasAnimationInChain) } }
            let memoizedSteps = CALayer.chainStepsForTesting
            #expect(memoized.elementsEqual(walked) { $0 == $1 })
            let bound = memoStepBound(layers)
            #expect(memoizedSteps <= walkedSteps, "memo: \(memoizedSteps), walk: \(walkedSteps)")
            #expect(memoizedSteps <= bound, "steps: \(memoizedSteps), bound: \(bound)")
            if appDefinedAt != nil {
                #expect(memoizedSteps < walkedSteps, "memo: \(memoizedSteps), walk: \(walkedSteps)")
            }

            CALayer.chainStepsForTesting = 0
            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(CALayer.chainStepsForTesting <= bound, "walk steps: \(CALayer.chainStepsForTesting), bound: \(bound)")
            #expect(rects.count == Self.depth + Self.leafFields)
            if appDefinedAt != nil, animating {
                #expect(rects.contains { $0.contains(window.bounds) }, "\(rects)")
            }
        }

        enum Change: CaseIterable {
            /// The field's container moves under an app-defined layer that animates.
            case becomesAppDefined
            /// An app-defined ancestor starts to animate.
            case startsAnimating
        }

        @Test("A walk sees a chain that became app-defined or animated after the walk before it", arguments: Change.allCases)
        func nextWalkSeesChangedChain(change: Change) async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let container = change == .startsAnimating
                ? AppLayerView(frame: CGRect(x: 20, y: 20, width: 160, height: 160))
                : UIView(frame: CGRect(x: 20, y: 20, width: 160, height: 160))
            let field = UITextField(frame: CGRect(x: 10, y: 10, width: 120, height: 60))
            field.text = "secret"
            container.addSubview(field)
            window.addSubview(container)
            window.layoutIfNeeded()
            try await commit()

            let first = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(first == [field.convert(field.bounds, to: window)])

            let animated: UIView
            switch change {
            case .becomesAppDefined:
                let wrapper = AppLayerView(frame: window.bounds)
                window.addSubview(wrapper)
                wrapper.addSubview(container)
                window.layoutIfNeeded()
                try await commit()
                animated = wrapper
            case .startsAnimating:
                animated = container
            }
            try await hold(animated.layer, keyPath: "opacity", at: 1)

            let second = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(second.contains { $0.contains(window.bounds) }, "\(second)")
        }

        enum MidWalkChange: CaseIterable {
            /// An app-defined ancestor starts to animate.
            case startsAnimating
            /// The fields' container moves under an app-defined layer.
            case becomesAppDefined
            /// The fields' container moves out from under an app-defined layer.
            case leavesAppDefined
        }

        /// Two masked fields in a container; the second's `accessibilityIdentifier` getter, which the walk reads after
        /// it measured the first, makes the change. The walk must answer the second field's chain afresh.
        @Test("A chain change made by app code during a walk reaches the fields measured after it", arguments: MidWalkChange.allCases)
        func midWalkChainChange(change: MidWalkChange) async throws {
            let sut = makeSut()
            defer { teardown(sut) }
            let window = makeReplayTestWindow()
            defer { window.isHidden = true }
            let wrapper = AppLayerView(frame: window.bounds)
            window.addSubview(wrapper)
            let container = change != .becomesAppDefined
                ? AppLayerView(frame: CGRect(x: 20, y: 20, width: 160, height: 200))
                : UIView(frame: CGRect(x: 20, y: 20, width: 160, height: 200))
            let first = UITextField(frame: CGRect(x: 10, y: 10, width: 120, height: 30))
            first.text = "secret"
            let second = MarkReadTriggerField(frame: CGRect(x: 10, y: 60, width: 120, height: 30))
            second.text = "secret"
            container.addSubview(first)
            container.addSubview(second)
            (change == .leavesAppDefined ? wrapper : window).addSubview(container)
            window.layoutIfNeeded()
            try await commit()

            var fired = 0
            second.onMarkRead = { [weak container, weak window] in
                fired += 1
                guard let container else { return }
                switch change {
                case .startsAnimating:
                    let animation = CABasicAnimation(keyPath: "position.y")
                    animation.fromValue = 120
                    animation.toValue = 260
                    animation.duration = 10
                    container.layer.add(animation, forKey: "midWalk")
                case .becomesAppDefined:
                    wrapper.addSubview(container)
                case .leavesAppDefined:
                    window?.addSubview(container)
                }
            }
            AppLayer.copies = 0

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(fired == 1)
            #expect(AppLayer.copies == 0)
            switch change {
            case .startsAnimating:
                #expect(rects.contains { $0.contains(window.bounds) }, "\(rects)")
            case .becomesAppDefined, .leavesAppDefined:
                for field in [first, second] {
                    let drawn = field.convert(field.bounds, to: window)
                    #expect(rects.contains { $0.contains(drawn) }, "\(drawn) not in \(rects)")
                }
            }
        }

        @Test("Off the main thread the chain checks bypass a walk's memo")
        func offMainSkipsMemo() {
            let parent = CALayer()
            let child = CALayer()
            parent.addSublayer(child)

            let appLayer = AppLayer()
            appLayer.addSublayer(parent)

            let (onMain, offMain) = CALayer.memoizingChains { () -> (Bool, Bool) in
                _ = child.hasAppDefinedLayerInChain
                parent.removeFromSuperlayer()
                nonisolated(unsafe) let child = child
                nonisolated(unsafe) var offMain = false
                let done = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    offMain = child.hasAppDefinedLayerInChain
                    done.signal()
                }
                done.wait()
                return (child.hasAppDefinedLayerInChain, offMain)
            }
            #expect(onMain, "the walk's memo answers on main")
            #expect(!offMain)
            #expect(!child.hasAppDefinedLayerInChain, "the memo ends with the walk")
        }

        @Test("A nested memo scope shares the outer walk's memo")
        func nestedScopeSharesMemo() {
            let child = CALayer()
            let appLayer = AppLayer()
            appLayer.addSublayer(child)

            let nested = CALayer.memoizingChains { () -> Bool in
                _ = child.hasAppDefinedLayerInChain
                child.removeFromSuperlayer()
                return CALayer.memoizingChains { child.hasAppDefinedLayerInChain }
            }
            #expect(nested, "the nested scope reads the outer memo")
            #expect(!child.hasAppDefinedLayerInChain)
        }
    }

    /// A text field that runs `onMarkRead` once, the first time the walk reads its masking marks.
    private final class MarkReadTriggerField: UITextField {
        var onMarkRead: (() -> Void)?

        override var accessibilityIdentifier: String? {
            get {
                if let onMarkRead {
                    self.onMarkRead = nil
                    onMarkRead()
                }
                return super.accessibilityIdentifier
            }
            set { super.accessibilityIdentifier = newValue }
        }
    }

    /// An app-defined layer that counts the copies `presentation()` makes of it. A Swift layer without its own
    /// `init(layer:)` traps on the first one.
    private final class AppLayer: CALayer {
        nonisolated(unsafe) static var copies = 0

        override init() {
            super.init()
        }

        override init(layer: Any) {
            Self.copies += 1
            super.init(layer: layer)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    private final class AppLayerView: UIView {
        override class var layerClass: AnyClass {
            AppLayer.self
        }
    }

    private final class AppLayerImageView: UIImageView {
        override class var layerClass: AnyClass {
            AppLayer.self
        }
    }
#endif
