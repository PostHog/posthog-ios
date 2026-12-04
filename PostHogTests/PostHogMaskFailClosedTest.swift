//
//  Fail-closed masking coverage (GitHub issue #821). Three paths could put content
//  the config masks into an uploaded snapshot: a screenshot sent raw after the
//  masked render failed, and two visibility checks that skipped a subtree the
//  screenshot still draws — a zero-size non-clipping parent (React Native's default
//  `overflow: visible` wrapper) and a view whose model alpha already parked at 0
//  while it fades out.
//

#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import CoreGraphics
    import Foundation
    @testable import PostHog
    import Testing
    import UIKit

    private final class CustomDrawnSecretView: UIView {
        override func draw(_ rect: CGRect) {
            ("Sensitive content" as NSString).draw(in: rect, withAttributes: [.foregroundColor: UIColor.black])
        }
    }

    @Suite("Replay masking fails closed", .serialized)
    @MainActor
    struct PostHogMaskFailClosedTest {
        private typealias Sut = (sdk: PostHogSDK, integration: PostHogReplayIntegration)

        private func makeSut(maskAllTextInputs: Bool = true, maskAllImages: Bool = true) -> Sut {
            let config = PostHogConfig(projectToken: "phc_maskFailClosedTest")
            config.disableReachabilityForTesting = true
            config.sessionReplayConfig.maskAllTextInputs = maskAllTextInputs
            config.sessionReplayConfig.maskAllImages = maskAllImages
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

        private func makeWindow(containing view: UIView) -> UIWindow {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            window.addSubview(view)
            window.layoutIfNeeded()
            return window
        }

        /// `makeWindow`, shown and committed so its layers have presentation copies to hold animations on.
        private func makeCommittedWindow(containing view: UIView) async throws -> UIWindow {
            let window = makeWindow(containing: view)
            window.isHidden = false
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            return window
        }

        private func makeSecretLabel(frame: CGRect) -> UILabel {
            let label = UILabel(frame: frame)
            label.text = "SSN 123-45-6789"
            return label
        }

        // MARK: - Mask render failure

        /// An image whose pixel size rounds to zero even when rounding up (1/10,000 pt), so
        /// `PostHogGraphicsImageRenderer` returns nil exactly as it does when the full-frame malloc or the CGContext fails.
        private func makeUnrenderableImage() -> UIImage {
            let pixel = CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return UIImage(cgImage: pixel.makeImage()!, scale: 10000, orientation: .up)
        }

        private func makeRenderableImage() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            }
        }

        @Test("a screenshot whose masked render fails carries no image and is marked for dropping")
        func maskRenderFailureDropsTheFrame() {
            let wireframe = RRScreenshotFrame()
            wireframe.type = "screenshot"
            wireframe.image = makeUnrenderableImage()
            wireframe.maskableWidgets = [CGRect(x: 0, y: 0, width: 10, height: 10)]

            let dict = wireframe.toDict()

            #expect(dict["base64"] == nil)
            #expect(wireframe.maskRenderFailed)
        }

        @Test("a screenshot with nothing to mask still sends the image")
        func unmaskedScreenshotStillSends() {
            let wireframe = RRScreenshotFrame()
            wireframe.type = "screenshot"
            wireframe.image = makeRenderableImage()

            let dict = wireframe.toDict()

            #expect(dict["base64"] != nil)
            #expect(!wireframe.maskRenderFailed)
        }

        @Test("a successful masked render sends the redacted image")
        func maskedScreenshotSends() {
            let wireframe = RRScreenshotFrame()
            wireframe.type = "screenshot"
            wireframe.image = makeRenderableImage()
            wireframe.maskableWidgets = [CGRect(x: 0, y: 0, width: 10, height: 10)]

            let dict = wireframe.toDict()

            #expect(dict["base64"] != nil)
            #expect(!wireframe.maskRenderFailed)
        }

        private func captureSnapshotTypes(
            failures: [Bool],
            queueTogether: Bool = false,
            episodeFirstFrames: Set<Int> = []
        ) -> [[Int]] {
            captureSnapshots(failures: failures, queueTogether: queueTogether, episodeFirstFrames: episodeFirstFrames)
                .map { $0.compactMap { $0["type"] as? Int } }
        }

        private func captureSnapshots(
            failures: [Bool],
            queueTogether: Bool = false,
            episodeFirstFrames: Set<Int> = [],
            windowSizes: [CGSize] = []
        ) -> [[[String: Any]]] {
            guard let (sdk, _, captured) = try? makeScreenshotReplaySut() else { return [] }
            defer { sdk.close() }
            let integration = PostHogReplayIntegration()
            let window = makeWindow(containing: UIView())
            let queue = PostHogReplayIntegration.dispatchQueue

            if queueTogether {
                queue.suspend()
            }
            for (index, fails) in failures.enumerated() {
                let wireframe = RRScreenshotFrame()
                wireframe.type = "screenshot"
                wireframe.image = fails ? makeUnrenderableImage() : makeRenderableImage()
                wireframe.maskableWidgets = [CGRect(x: index * 5, y: 0, width: 10, height: 10)]
                if index < windowSizes.count {
                    window.frame = CGRect(origin: .zero, size: windowSizes[index])
                }
                integration.captureSnapshot(
                    wireframe,
                    window: window,
                    windowSize: window.bounds.size,
                    screenName: "Screen",
                    postHog: sdk,
                    timestampDate: Date(),
                    episodeFirstFrame: episodeFirstFrames.contains(index)
                )
                if !queueTogether {
                    queue.sync {}
                }
            }
            if queueTogether {
                queue.resume()
                queue.sync {}
            }
            return captured.posts.map(\.data)
        }

        @Test("first-frame failure preserves metadata for recovery")
        func firstFrameFailurePreservesMetadata() {
            #expect(captureSnapshotTypes(failures: [true, false]) == [[4, 2]])
        }

        @Test("a queued recovery frame includes metadata after the first render fails")
        func queuedRecoveryIncludesMetadata() {
            #expect(captureSnapshotTypes(failures: [true, false, false], queueTogether: true) == [[4, 2], [2]])
        }

        @Test("a later render failure does not resend metadata that was already sent")
        func laterFailureDoesNotResendMetadata() {
            #expect(captureSnapshotTypes(failures: [false, true, false]) == [[4, 2], [2]])
        }

        @Test("queued successful frames send metadata only once")
        func queuedSuccessesSendMetadataOnce() {
            #expect(captureSnapshotTypes(failures: [false, false], queueTogether: true) == [[4, 2], [2]])
        }

        @Test("a failed opening frame of a new bridge episode keeps its metadata pending")
        func failedEpisodeOpeningPreservesMetadata() {
            #expect(captureSnapshotTypes(failures: [false, true, false], episodeFirstFrames: [1]) == [[4, 2], [4, 2]])
        }

        @Test("metadata is resent when the same window changes size, as on rotation or a fold")
        func windowResizeResendsMetadata() {
            let portrait = CGSize(width: 320, height: 640)
            let landscape = CGSize(width: 640, height: 320)
            let snapshots = captureSnapshots(
                failures: [false, false, false, false],
                windowSizes: [portrait, landscape, landscape, portrait]
            )
            #expect(snapshots.map { $0.compactMap { $0["type"] as? Int } } == [[4, 2], [4, 2], [2], [4, 2]])
            let metaSizes = snapshots.flatMap { $0 }
                .filter { $0["type"] as? Int == 4 }
                .compactMap { $0["data"] as? [String: Any] }
                .map { [$0["width"] as? Int, $0["height"] as? Int] }
            #expect(metaSizes == [[320, 640], [640, 320], [320, 640]])
        }

        @Test("a sub-point resize that reports the same size does not resend metadata")
        func subPointResizeKeepsMetadata() {
            #expect(captureSnapshots(
                failures: [false, false, false],
                windowSizes: [CGSize(width: 320, height: 640), CGSize(width: 320.2, height: 640.3), CGSize(width: 640, height: 320)]
            ).map { $0.compactMap { $0["type"] as? Int } } == [[4, 2], [2], [4, 2]])
        }

        // MARK: - Zero-size parents

        @Test("text inside a zero-size non-clipping parent is masked")
        func zeroSizeNonClippingParentIsTraversed() {
            let sut = makeSut()
            defer { teardown(sut) }

            let wrapper = UIView(frame: .zero)
            wrapper.clipsToBounds = false
            let label = makeSecretLabel(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            wrapper.addSubview(label)
            let window = makeWindow(containing: wrapper)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 24, y: 120, width: 200, height: 32)])
        }

        @Test("a zero-size clipping parent draws nothing, so its subtree is skipped")
        func zeroSizeClippingParentIsSkipped() {
            let sut = makeSut()
            defer { teardown(sut) }

            let wrapper = UIView(frame: .zero)
            wrapper.clipsToBounds = true
            wrapper.addSubview(makeSecretLabel(frame: CGRect(x: 24, y: 120, width: 200, height: 32)))
            let window = makeWindow(containing: wrapper)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("a preceding sibling cannot clear an inherited no-capture mask", arguments: [true, false])
        func inheritedMaskSurvivesSiblingTraversal(zeroSizeFirstChild: Bool) throws {
            let sut = makeSut()
            defer { teardown(sut) }

            let parent = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            parent.accessibilityIdentifier = "ph-no-capture"
            let firstChild = UIView(frame: zeroSizeFirstChild ? .zero : CGRect(x: 0, y: 0, width: 20, height: 20))
            firstChild.clipsToBounds = false
            parent.addSubview(firstChild)
            let secret = CustomDrawnSecretView(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            parent.addSubview(secret)
            let window = makeWindow(containing: parent)

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            #expect(rects.contains(secret.frame))
        }

        @Test("a full-window no-capture leaf is masked itself")
        func fullWindowNoCaptureLeaf() throws {
            let sut = makeSut()
            defer { teardown(sut) }

            let secret = CustomDrawnSecretView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            secret.accessibilityIdentifier = "ph-no-capture"
            let window = makeWindow(containing: secret)
            try #require(secret.toAbsoluteRect(window).equalTo(window.frame))

            #expect(sut.integration.collectMaskableRects(in: window) == [secret.frame])
        }

        @Test("inherited masking respects explicit no-mask and stays within the marked subtree")
        func inheritedMaskRespectsScopeAndNoMask() {
            let sut = makeSut()
            defer { teardown(sut) }

            let parent = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            parent.accessibilityIdentifier = "ph-no-capture"
            let unmaskedChild = CustomDrawnSecretView(frame: CGRect(x: 24, y: 80, width: 200, height: 32))
            unmaskedChild.accessibilityIdentifier = "ph-no-mask"
            parent.addSubview(unmaskedChild)
            let secret = CustomDrawnSecretView(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            parent.addSubview(secret)
            let window = makeWindow(containing: parent)
            window.addSubview(CustomDrawnSecretView(frame: CGRect(x: 24, y: 160, width: 200, height: 32)))

            #expect(sut.integration.collectMaskableRects(in: window) == [parent.frame, secret.frame])
        }

        @Test("a full-window no-capture view masks its own drawing, not only its subviews")
        func fullWindowNoCaptureViewIsMasked() {
            let sut = makeSut()
            defer { teardown(sut) }

            let tagged = CustomDrawnSecretView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            tagged.accessibilityIdentifier = "ph-no-capture"
            let child = UIView(frame: CGRect(x: 24, y: 600, width: 20, height: 20))
            tagged.addSubview(child)
            let window = makeWindow(containing: tagged)

            #expect(sut.integration.collectMaskableRects(in: window) == [window.bounds, child.frame])
        }

        @Test("an unclipped child drawing outside a shrinking no-capture view stays masked")
        func overflowingChildOfShrinkingNoCaptureViewIsMasked() async throws {
            let sut = makeSut()
            defer { teardown(sut) }

            // The model frame fills the window while the rendered bounds animate down to 100pt.
            let tagged = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            tagged.accessibilityIdentifier = "ph-no-capture"
            let secret = CustomDrawnSecretView(frame: CGRect(x: 24, y: 600, width: 200, height: 32))
            tagged.addSubview(secret)
            let window = try await makeCommittedWindow(containing: tagged)
            defer { window.isHidden = true }
            // Shrunk around its centre, its subviews where the model puts them.
            try await hold(tagged.layer, keyPath: "bounds", at: NSValue(cgRect: CGRect(x: 110, y: 270, width: 100, height: 100)))

            let rects = try #require(sut.integration.collectMaskableRects(in: window))
            let taggedRect = tagged.toPresentationRect(window)
            let secretRect = secret.toPresentationRect(window)
            #expect(secretRect == secret.frame)
            #expect(!taggedRect.contains(secretRect))
            #expect(rects == [taggedRect, secretRect])
        }

        @Test("a collapsed clipping parent is walked while its presentation bounds remain visible", arguments: [true, false])
        func collapsingClippingParentUsesRenderedBounds(presentationIsVisible: Bool) async throws {
            let sut = makeSut()
            defer { teardown(sut) }

            let wrapper = UIView(frame: .zero)
            wrapper.clipsToBounds = true
            let label = makeSecretLabel(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            wrapper.addSubview(label)
            let window = try await makeCommittedWindow(containing: wrapper)
            defer { window.isHidden = true }
            // Rendered over the whole window around the model's zero-size frame, its subviews where the model puts them.
            let rendered = presentationIsVisible ? CGRect(x: -160, y: -320, width: 320, height: 640) : .zero
            try await hold(wrapper.layer, keyPath: "bounds", at: NSValue(cgRect: rendered))

            #expect(wrapper.frame == .zero)
            #expect(sut.integration.collectMaskableRects(in: window) == (presentationIsVisible ? [label.frame] : []))
        }

        // MARK: - Empty text fields

        enum EmptyField: String, CaseIterable {
            case plainWithMaskAllTextInputs, secure, emailContentType, passwordContentType
        }

        @Test("an empty sensitive text field is masked before autofill fills it", arguments: EmptyField.allCases)
        func emptySensitiveTextFieldIsMasked(kind: EmptyField) {
            let sut = makeSut(maskAllTextInputs: kind == .plainWithMaskAllTextInputs)
            defer { teardown(sut) }

            let field = UITextField(frame: CGRect(x: 24, y: 120, width: 200, height: 40))
            switch kind {
            case .plainWithMaskAllTextInputs: break
            case .secure: field.isSecureTextEntry = true
            case .emailContentType: field.textContentType = .emailAddress
            case .passwordContentType: field.textContentType = .password
            }
            let window = makeWindow(containing: field)

            // The rects are measured while the field is empty, and autofill fills it before the frame renders.
            let rects = sut.integration.collectMaskableRects(in: window)
            field.text = "user@example.com"

            #expect(rects == [field.frame])
        }

        @Test("a masked empty text field still masks a subview drawn outside its bounds", arguments: [false, true])
        func emptyTextFieldOverflowingSubviewIsMasked(noCapture: Bool) {
            let sut = makeSut(maskAllTextInputs: !noCapture)
            defer { teardown(sut) }

            let field = UITextField(frame: CGRect(x: 24, y: 120, width: 200, height: 40))
            field.clipsToBounds = false
            if noCapture {
                field.accessibilityIdentifier = "ph-no-capture"
            }
            let overflow = noCapture ? CustomDrawnSecretView(frame: CGRect(x: 0, y: 60, width: 80, height: 32))
                : makeSecretLabel(frame: CGRect(x: 0, y: 60, width: 200, height: 32))
            field.addSubview(overflow)
            let window = makeWindow(containing: field)

            #expect(isCovered(overflow.toAbsoluteRect(window), by: sut.integration.collectMaskableRects(in: window)))
        }

        enum EmptyTextView: String, CaseIterable {
            case secure, emailContentType, passwordContentType
        }

        @Test("an empty sensitive text view is masked before autofill fills it", arguments: EmptyTextView.allCases)
        func emptySensitiveTextViewIsMasked(kind: EmptyTextView) {
            let sut = makeSut(maskAllTextInputs: false)
            defer { teardown(sut) }

            let textView = UITextView(frame: CGRect(x: 24, y: 120, width: 200, height: 80))
            switch kind {
            case .secure: textView.isSecureTextEntry = true
            case .emailContentType: textView.textContentType = .emailAddress
            case .passwordContentType: textView.textContentType = .password
            }
            let window = makeWindow(containing: textView)

            let rects = sut.integration.collectMaskableRects(in: window)
            textView.text = "user@example.com"

            #expect(rects == [textView.frame])
        }

        @Test("an empty non-sensitive text view stays unmasked")
        func emptyPlainTextViewIsNotMasked() {
            let sut = makeSut()
            defer { teardown(sut) }

            let window = makeWindow(containing: UITextView(frame: CGRect(x: 24, y: 120, width: 200, height: 80)))

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("an empty non-sensitive text field stays unmasked when text inputs aren't masked")
        func emptyPlainTextFieldIsNotMasked() {
            let sut = makeSut(maskAllTextInputs: false)
            defer { teardown(sut) }

            let window = makeWindow(containing: UITextField(frame: CGRect(x: 24, y: 120, width: 200, height: 40)))

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        // MARK: - Fading views

        @Test("text inside a view that is fading out is masked")
        func fadingOutParentIsTraversed() async throws {
            let sut = makeSut()
            defer { teardown(sut) }

            let fading = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            fading.alpha = 0
            fading.addSubview(makeSecretLabel(frame: CGRect(x: 24, y: 120, width: 200, height: 32)))
            let window = try await makeCommittedWindow(containing: fading)
            defer { window.isHidden = true }
            try await hold(fading.layer, keyPath: "opacity", at: 1)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 24, y: 120, width: 200, height: 32)])
        }

        @Test("a fully transparent view draws nothing, so its subtree is skipped")
        func transparentParentIsSkipped() {
            let sut = makeSut()
            defer { teardown(sut) }

            let transparent = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            transparent.alpha = 0
            transparent.addSubview(makeSecretLabel(frame: CGRect(x: 24, y: 120, width: 200, height: 32)))
            let window = makeWindow(containing: transparent)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        // MARK: - Content drawn outside a masked view's bounds

        private func makePhoto(size: CGSize) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.red.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }

        private func isCovered(_ target: CGRect, by rects: [CGRect]?) -> Bool {
            rects?.contains { $0.contains(target) } == true
        }

        @Test("an unclipped aspect-fill image is masked where it overflows its view", arguments: [false, true])
        func unclippedAspectFillImage(clipsToBounds: Bool) {
            let sut = makeSut()
            defer { teardown(sut) }

            let imageView = UIImageView(frame: CGRect(x: 100, y: 120, width: 100, height: 100))
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = clipsToBounds
            imageView.image = makePhoto(size: CGSize(width: 200, height: 100))
            let window = makeWindow(containing: imageView)

            // Filling 100x100 with a 2:1 image draws it 200x100, centred: 50pt past each side.
            let expected = clipsToBounds ? imageView.frame : CGRect(x: 50, y: 120, width: 200, height: 100)
            #expect(sut.integration.collectMaskableRects(in: window) == [expected])
        }

        @Test("an unclipped image drawn at its natural size is masked where it overflows its view")
        func unclippedTopLeftImage() {
            let sut = makeSut()
            defer { teardown(sut) }

            let imageView = UIImageView(frame: CGRect(x: 100, y: 120, width: 50, height: 50))
            imageView.contentMode = .topLeft
            imageView.clipsToBounds = false
            imageView.image = makePhoto(size: CGSize(width: 120, height: 80))
            let window = makeWindow(containing: imageView)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 100, y: 120, width: 120, height: 80)])
        }

        private func attributedText(with attachment: NSTextAttachment) -> NSAttributedString {
            let text = NSMutableAttributedString(string: "Receipt ")
            text.append(NSAttributedString(attachment: attachment))
            return text
        }

        @Test("an image attachment in text is masked when only images are masked", arguments: ["label", "textView"])
        func imageAttachmentInText(kind: String) {
            let sut = makeSut(maskAllTextInputs: false, maskAllImages: true)
            defer { teardown(sut) }

            let text = attributedText(with: NSTextAttachment(image: makePhoto(size: CGSize(width: 24, height: 24))))
            let frame = CGRect(x: 24, y: 120, width: 200, height: 40)
            let view: UIView
            switch kind {
            case "label":
                let label = UILabel(frame: frame)
                label.attributedText = text
                view = label
            default:
                let textView = UITextView(frame: frame)
                textView.attributedText = text
                view = textView
            }
            let window = makeWindow(containing: view)

            #expect(isCovered(frame, by: sut.integration.collectMaskableRects(in: window)))
        }

        @Test("an image overflowing text masked for its attachment is still masked", arguments: ["label", "textView"])
        func imageOverflowingAttachmentText(kind: String) {
            let sut = makeSut(maskAllTextInputs: false, maskAllImages: true)
            defer { teardown(sut) }

            let text = attributedText(with: NSTextAttachment(image: makePhoto(size: CGSize(width: 24, height: 24))))
            let frame = CGRect(x: 24, y: 120, width: 200, height: 40)
            let view: UIView
            switch kind {
            case "label":
                let label = UILabel(frame: frame)
                label.attributedText = text
                view = label
            default:
                let textView = UITextView(frame: frame)
                textView.attributedText = text
                view = textView
            }
            view.clipsToBounds = false
            let photo = UIImageView(frame: CGRect(x: 0, y: 60, width: 80, height: 80))
            photo.image = makePhoto(size: CGSize(width: 80, height: 80))
            view.addSubview(photo)
            let window = makeWindow(containing: view)

            #expect(isCovered(photo.toAbsoluteRect(window), by: sut.integration.collectMaskableRects(in: window)))
        }

        @Test("a plain subview overflowing no-capture text is masked", arguments: ["label", "textView"])
        func plainSubviewOverflowingNoCaptureText(kind: String) {
            let sut = makeSut(maskAllTextInputs: false, maskAllImages: false)
            defer { teardown(sut) }

            let frame = CGRect(x: 24, y: 120, width: 200, height: 40)
            let view: UIView
            switch kind {
            case "label":
                let label = UILabel(frame: frame)
                label.text = "Sensitive"
                view = label
            default:
                let textView = UITextView(frame: frame)
                textView.text = "Sensitive"
                view = textView
            }
            view.accessibilityIdentifier = "ph-no-capture"
            view.clipsToBounds = false
            let overflow = CustomDrawnSecretView(frame: CGRect(x: 0, y: 60, width: 80, height: 32))
            view.addSubview(overflow)
            let window = makeWindow(containing: view)

            #expect(isCovered(overflow.toAbsoluteRect(window), by: sut.integration.collectMaskableRects(in: window)))
        }

        @Test("a symbol attachment in text stays visible when only images are masked")
        func symbolAttachmentInLabel() throws {
            let sut = makeSut(maskAllTextInputs: false, maskAllImages: true)
            defer { teardown(sut) }

            let label = UILabel(frame: CGRect(x: 24, y: 120, width: 200, height: 40))
            label.attributedText = try attributedText(with: NSTextAttachment(image: #require(UIImage(systemName: "star"))))
            let window = makeWindow(containing: label)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("an unclipped label's layer shadow is masked with the label", arguments: [false, true])
        func labelLayerShadow(clipsToBounds: Bool) {
            let sut = makeSut()
            defer { teardown(sut) }

            let label = makeSecretLabel(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            label.clipsToBounds = clipsToBounds
            label.layer.shadowOpacity = 1
            label.layer.shadowOffset = CGSize(width: 0, height: 60)
            label.layer.shadowRadius = 0
            let window = makeWindow(containing: label)

            let rects = sut.integration.collectMaskableRects(in: window)
            if clipsToBounds {
                // A clipping layer clips its shadow too, so the mask stays on the label.
                #expect(rects == [label.frame])
            } else {
                #expect(isCovered(label.frame.union(label.frame.offsetBy(dx: 0, dy: 60)), by: rects))
            }
        }

        @Test("a masked button's title drawn outside the button is masked")
        func buttonTitleOutsideBounds() throws {
            let sut = makeSut()
            defer { teardown(sut) }

            let button = UIButton(type: .system)
            button.frame = CGRect(x: 24, y: 120, width: 100, height: 44)
            button.clipsToBounds = false
            button.setTitle("SSN 123-45-6789", for: .normal)
            button.contentHorizontalAlignment = .left
            button.titleEdgeInsets = UIEdgeInsets(top: 0, left: 200, bottom: 0, right: -200)
            let window = makeWindow(containing: button)
            button.layoutIfNeeded()

            let title = try #require(button.titleLabel)
            let titleRect = title.toAbsoluteRect(window)
            try #require(!button.frame.contains(titleRect), "the title must sit outside the button for this test")

            #expect(isCovered(titleRect, by: sut.integration.collectMaskableRects(in: window)))
        }
    }
#endif
