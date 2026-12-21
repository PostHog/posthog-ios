#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @testable import PostHog
    import QuartzCore
    import SwiftUI
    import Testing
    import UIKit

    /// An app layer with its own `init(layer:)`: the mirror can't tell it copies safely, so it's drawn from its model
    /// and left out while it moves, though reading its presentation doesn't trap.
    private final class AppLayer: CALayer {
        override init() {
            super.init()
        }

        override init(layer: Any) {
            super.init(layer: layer)
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
        }
    }

    private final class AppLayerView: UIView {
        override class var layerClass: AnyClass { AppLayer.self }
    }

    private final class TransformLayerView: UIView {
        override class var layerClass: AnyClass { CATransformLayer.self }
    }

    /// Draws its text in `draw(_:)`, as React Native's `RCTParagraphTextView` does.
    private final class TextDrawingView: UIView {
        let text: String

        init(frame: CGRect, text: String) {
            self.text = text
            super.init(frame: frame)
            backgroundColor = .clear
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        override func draw(_: CGRect) {
            (text as NSString).draw(at: CGPoint(x: 2, y: 2), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 22), .foregroundColor: UIColor.magenta])
        }
    }

    @Suite("Replay GPU inline masking", .serialized)
    @MainActor
    struct PostHogGPUInlineMaskTest: GPUCaptureTesting {
        private func image(_ size: CGSize, _ draw: (CGContext) -> Void) throws -> UIImage {
            let image = PostHogGraphicsImageRenderer(size: size, scale: 1).image(actions: draw)
            return try #require(image)
        }

        private func secretLabel(_ frame: CGRect, text: String = "Secret value 42") -> UILabel {
            let label = UILabel(frame: frame)
            label.text = text
            label.textColor = .magenta
            label.font = .boldSystemFont(ofSize: 22)
            return label
        }

        // MARK: - Text

        @Test("A masked label is drawn as `*` in place, with no rect left for it")
        func labelIsStarred() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = secretLabel(CGRect(x: 10, y: 40, width: 180, height: 40))
            fixture.window.addSubview(label)

            fixture.config.maskAllTextInputs = false
            #expect(try await Pixels(capture(fixture).image).count(where: Self.isMagenta) > 50)
            fixture.config.maskAllTextInputs = true

            let result = try await captureStars(fixture)
            let pixels = try expectFullyMasked(result)
            #expect(result.inlineRegionCount == 1)
            #expect(pixels.count(in: label.frame, where: Self.isStar) > 30)
            #expect(pixels.count(in: CGRect(x: 0, y: 100, width: 200, height: 200), where: Self.isStar) == 0)
        }

        @Test("`*` is drawn in the label's own colour and font, inside its text rect")
        func starsUseLabelStyle() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = UILabel(frame: CGRect(x: 10, y: 40, width: 180, height: 60))
            label.text = "John Smith"
            label.textColor = .red
            label.font = .systemFont(ofSize: 30)
            label.textAlignment = .right
            fixture.window.addSubview(label)

            let pixels = try await Pixels(captureStars(fixture, color: nil).image)
            let isRed = { (pixel: RGBA) in pixel.red > 200 && pixel.green < 60 && pixel.blue < 60 }
            #expect(pixels.count(in: label.frame, where: isRed) > 40)
            // Right-aligned: the text's left end is empty.
            #expect(pixels.count(in: CGRect(x: 10, y: 40, width: 40, height: 60), where: isRed) == 0)
            #expect(pixels.count(in: CGRect(x: 0, y: 110, width: 200, height: 190), where: isRed) == 0)
        }

        @Test("A masked button keeps its chrome and draws its title as `*`")
        func buttonTitleIsStarred() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let button = UIButton(type: .system)
            button.frame = CGRect(x: 20, y: 40, width: 160, height: 50)
            button.setTitle("Pay Jane Doe", for: .normal)
            button.setTitleColor(.magenta, for: .normal)
            button.titleLabel?.font = .boldSystemFont(ofSize: 22)
            button.backgroundColor = .green
            fixture.window.addSubview(button)

            let pixels = try await expectFullyMasked(captureStars(fixture))
            #expect(pixels.count(in: button.frame, where: Self.isStar) > 20)
            #expect(pixels[25, 45] == .green)
        }

        @Test("A text field being edited drops its caret and selection and draws one `*` per character")
        func editingTextFieldIsStarred() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let field = UITextField(frame: CGRect(x: 10, y: 40, width: 180, height: 44))
            field.text = "my secret value"
            field.textColor = .magenta
            field.tintColor = .magenta
            field.font = .boldSystemFont(ofSize: 20)
            field.borderStyle = .roundedRect
            fixture.window.addSubview(field)
            fixture.window.makeKey()
            defer { field.resignFirstResponder() }
            field.becomeFirstResponder()
            try #require(field.isFirstResponder)
            field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)

            let pixels = try await expectFullyMasked(captureStars(fixture))
            #expect(pixels.count(in: field.frame, where: Self.isStar) > 30)
        }

        @Test("A secure field draws one `*` per character, and an empty field its placeholder, masked")
        func secureAndPlaceholderFieldsAreStarred() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let secure = UITextField(frame: CGRect(x: 10, y: 40, width: 180, height: 44))
            secure.isSecureTextEntry = true
            secure.text = "hunter2"
            secure.textColor = .magenta
            secure.font = .boldSystemFont(ofSize: 24)
            let empty = UITextField(frame: CGRect(x: 10, y: 120, width: 180, height: 44))
            empty.attributedPlaceholder = NSAttributedString(string: "Your email", attributes: [.foregroundColor: UIColor.magenta,
                                                                                                .font: UIFont.boldSystemFont(ofSize: 24)])
            fixture.window.addSubview(secure)
            fixture.window.addSubview(empty)

            let result = try await captureStars(fixture)
            let pixels = try expectFullyMasked(result)
            // The fields, and the empty field's placeholder label, which the walk reaches through the field's subviews.
            #expect(result.inlineRegionCount == 3)
            #expect(pixels.count(in: secure.frame, where: Self.isStar) > 20)
            #expect(pixels.count(in: empty.frame, where: Self.isStar) > 20)
        }

        @Test("Fields alike but for a left view draw their `*` each inside its own text rect")
        func fieldsWithDifferentTextRectsDontShareStars() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            func field(y: CGFloat) -> UITextField {
                let field = UITextField(frame: CGRect(x: 10, y: y, width: 180, height: 44))
                field.text = "secret"
                field.textColor = .magenta
                field.font = .boldSystemFont(ofSize: 24)
                fixture.window.addSubview(field)
                return field
            }
            let plain = field(y: 40)
            let indented = field(y: 120)
            indented.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 80, height: 44))
            indented.leftViewMode = .always
            fixture.window.layoutIfNeeded()
            let textRect = indented.convert(indented.textRect(forBounds: indented.bounds), to: fixture.window)
            try #require(textRect.minX >= 80)

            let pixels = try await expectFullyMasked(captureStars(fixture))
            let stars = pixels.points(where: Self.isStar)
            let plainStars = stars.filter { plain.frame.contains($0) }
            let indentedStars = stars.filter { indented.frame.contains($0) }
            #expect(plainStars.count > 20)
            #expect(indentedStars.count > 20)
            #expect(indentedStars.allSatisfy { $0.x >= textRect.minX - 1 }, "\(indentedStars.map(\.x).min() ?? 0) left of \(textRect.minX)")
        }

        @Test("A scrolled text view draws its visible text as `*`, and nothing else of it")
        func scrolledTextViewIsStarred() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let textView = UITextView(frame: CGRect(x: 10, y: 40, width: 180, height: 140))
            textView.text = (1 ... 40).map { "Line \($0) private note" }.joined(separator: "\n")
            textView.textColor = .magenta
            textView.font = .boldSystemFont(ofSize: 17)
            fixture.window.addSubview(textView)
            textView.layoutIfNeeded()
            textView.contentOffset = CGPoint(x: 0, y: 240)

            let pixels = try await expectFullyMasked(captureStars(fixture))
            #expect(pixels.count(in: textView.frame, where: Self.isStar) > 200)
            #expect(pixels.count(in: CGRect(x: 0, y: 190, width: 200, height: 110), where: Self.isStar) == 0)
        }

        @Test("A text shadow, drawn into the label's own contents, doesn't survive")
        func labelShadowIsDropped() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = secretLabel(CGRect(x: 10, y: 40, width: 180, height: 40))
            label.textColor = .black
            label.shadowColor = .magenta
            label.shadowOffset = CGSize(width: 3, height: 3)
            let layerShadow = secretLabel(CGRect(x: 10, y: 120, width: 180, height: 40))
            layerShadow.textColor = .black
            layerShadow.layer.shadowColor = UIColor.magenta.cgColor
            layerShadow.layer.shadowOpacity = 1
            layerShadow.layer.shadowRadius = 0
            layerShadow.layer.shadowOffset = CGSize(width: 4, height: 4)
            fixture.window.addSubview(label)
            fixture.window.addSubview(layerShadow)

            try await expectFullyMasked(captureStars(fixture))
        }

        @Test("Ruby annotations, which draw their own text, are dropped from masked text")
        func rubyAnnotationsAreDropped() {
            let ruby = NSAttributedString.Key(kCTRubyAnnotationAttributeName as String)
            let annotation = CTRubyAnnotationCreateWithAttributes(.auto, .auto, .before, "ひみつ" as CFString, [:] as CFDictionary)
            let text = NSMutableAttributedString(string: "秘密 code")
            text.addAttribute(ruby, value: annotation, range: NSRange(location: 0, length: 2))
            text.addAttribute(.foregroundColor, value: UIColor.red, range: NSRange(location: 0, length: 2))

            let masked = PostHogInlineMask.masked(text, keepingWhitespace: true, lineBreakMode: .byWordWrapping)
            #expect(masked.string == "** ****")
            var rubyRuns = 0
            masked.enumerateAttribute(ruby, in: NSRange(location: 0, length: masked.length)) { value, _, _ in
                if value != nil { rubyRuns += 1 }
            }
            #expect(rubyRuns == 0)
            #expect(masked.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == .red)
        }

        @Test("Masked text past the length cap keeps its bars: no signature, nothing read or drawn")
        func overlongTextKeepsBars() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let textView = UITextView(frame: CGRect(x: 10, y: 40, width: 180, height: 200))
            textView.text = String(repeating: "Secret 42 ", count: PostHogInlineMask.maxTextLength / 10 + 1)
            textView.textColor = .magenta
            textView.font = .boldSystemFont(ofSize: 18)
            fixture.window.addSubview(textView)
            fixture.config.maskAllTextInputs = true

            let result = try await captureStars(fixture)
            try expectFullyMasked(result)
            #expect(result.inlineRegionCount == 1)
            #expect(fixture.mask.textBarsForTesting == 2)
            #expect(fixture.mask.textDrawsForTesting == 0)
        }

        @Test("Masked text too large to draw keeps its bars, and is never drawn")
        func oversizedTextKeepsBars() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = secretLabel(CGRect(x: 0, y: 0, width: 1200, height: 1200))
            label.numberOfLines = 0
            try #require(1200 * 1200 * 4 > PostHogInlineMask.maxBitmapBytes)
            fixture.window.addSubview(label)

            try await expectFullyMasked(captureStars(fixture))
            try await expectFullyMasked(captureStars(fixture))
            #expect(fixture.mask.textDrawsForTesting == 0)
            #expect(fixture.mask.textBarsForTesting == 4)
        }

        // MARK: - Images

        @Test("A masked image is filled black over its bounds")
        func imageIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let checker = try UIImageView(image: checkerboard(CGSize(width: 160, height: 100)))
            checker.frame = CGRect(x: 20, y: 20, width: 160, height: 100)
            let text = try UIImageView(image: image(CGSize(width: 160, height: 100)) { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
                ("SSN 078-05-1120" as NSString).draw(at: CGPoint(x: 4, y: 36), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 20)])
            })
            text.frame = CGRect(x: 20, y: 160, width: 160, height: 100)
            fixture.window.addSubview(checker)
            fixture.window.addSubview(text)

            let pixels = try await expectFullyMasked(capture(fixture))
            #expect(pixels.count(in: checker.frame, where: Self.isBlack) == 160 * 100)
            #expect(pixels.count(in: text.frame, where: Self.isBlack) == 160 * 100)
            #expect(pixels[100, 140] == .white)
        }

        /// A photo-like image: a red-to-blue gradient with white text over it.
        private func photo(_ size: CGSize) throws -> UIImage {
            try image(size) { context in
                let colors = [UIColor.red.cgColor, UIColor.blue.cgColor] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: nil) {
                    context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: 0), options: [])
                }
                ("ID 4242 Jane Doe" as NSString).draw(at: CGPoint(x: 6, y: size.height / 2 - 12),
                                                      withAttributes: [.font: UIFont.boldSystemFont(ofSize: 18), .foregroundColor: UIColor.white])
            }
        }

        @Test("A masked photo is filled black, keeping none of its colours")
        func photoIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let view = try UIImageView(image: photo(CGSize(width: 160, height: 100)))
            view.frame = CGRect(x: 20, y: 40, width: 160, height: 100)
            fixture.window.addSubview(view)

            fixture.config.maskAllImages = false
            let control = try await Pixels(capture(fixture).image)
            fixture.config.maskAllImages = true
            try #require(control.maxNeighbourStep(in: view.frame.insetBy(dx: 2, dy: 2)) > 100, "the photo didn't render sharp")

            let pixels = try await expectFullyMasked(capture(fixture))
            #expect(pixels.count(in: view.frame, where: Self.isBlack) == 160 * 100)
            // Nothing outside it changes.
            #expect(pixels[100, 150] == .white)
        }

        @Test("Masked images off a fractional origin at 3x, and rotated, are black over every pixel they reach")
        func fractionalAndRotatedImagesKeepNoDetail() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let fractional = try UIImageView(image: checkerboard(CGSize(width: 100, height: 60)))
            fractional.frame = CGRect(x: 20.33, y: 30.67, width: 100, height: 60)
            let rotated = try UIImageView(image: checkerboard(CGSize(width: 100, height: 60)))
            rotated.frame = CGRect(x: 40, y: 170, width: 100, height: 60)
            rotated.transform = CGAffineTransform(rotationAngle: 0.3)
            fixture.window.addSubview(fractional)
            fixture.window.addSubview(rotated)

            let pixels = try await expectFullyMasked(capture(fixture, scale: 3))
            let scaled = { (rect: CGRect) in rect.applying(CGAffineTransform(scaleX: 3, y: 3)) }
            let inner = scaled(fractional.frame).insetBy(dx: 2, dy: 2).integral
            #expect(pixels.count(in: inner, where: Self.isBlack) == Int(inner.width * inner.height))
            let rotatedInner = scaled(CGRect(x: rotated.center.x - 25, y: rotated.center.y - 12, width: 50, height: 24))
            #expect(pixels.count(in: rotatedInner, where: Self.isBlack) == Int(rotatedInner.width * rotatedInner.height))
            #expect(pixels.count(where: Self.isMagentaHue) == 0)
        }

        @Test("A masked image through a portal or under a 3D transform is black")
        func unplaceableImagesAreBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 100, height: 60))
            let image = try UIImageView(image: checkerboard(CGSize(width: 100, height: 60)))
            image.frame = source.bounds
            source.addSubview(image)
            fixture.window.addSubview(source)
            let portalRect = CGRect(x: 10, y: 110, width: 100, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))
            let tilted = try UIImageView(image: checkerboard(CGSize(width: 100, height: 60)))
            tilted.frame = CGRect(x: 50, y: 200, width: 100, height: 60)
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / 300
            tilted.layer.transform = CATransform3DRotate(perspective, 0.5, 0, 1, 0)
            fixture.window.addSubview(tilted)

            let pixels = try await expectFullyMasked(capture(fixture))
            #expect(pixels.count(where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: portalRect.insetBy(dx: 2, dy: 2), where: Self.isBlack) == 96 * 56)
            #expect(pixels.count(in: CGRect(x: 90, y: 215, width: 20, height: 30), where: Self.isBlack) == 20 * 30)
        }

        @Test("A masked image's shadow, shaped by its contents, doesn't survive outside its bounds")
        func imageShadowIsDropped() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let cutout = try image(CGSize(width: 100, height: 60)) { context in
                context.clear(CGRect(x: 0, y: 0, width: 100, height: 60))
                UIColor.black.setFill()
                for x in stride(from: 0, to: 100, by: 20) {
                    context.fill(CGRect(x: x, y: 0, width: 10, height: 60))
                }
            }
            let view = UIImageView(image: cutout)
            view.frame = CGRect(x: 20, y: 40, width: 100, height: 60)
            view.layer.shadowColor = UIColor.magenta.cgColor
            view.layer.shadowOpacity = 1
            view.layer.shadowRadius = 0
            view.layer.shadowOffset = CGSize(width: 0, height: 80)
            fixture.window.addSubview(view)

            try await expectFullyMasked(capture(fixture))
        }

        @Test("An image that spills past its bounds is clipped to them: the rect pass would miss the spill")
        func imageOverflowIsClipped() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let spilling = try UIImageView(image: checkerboard(CGSize(width: 140, height: 140)))
            spilling.contentMode = .center
            spilling.frame = CGRect(x: 70, y: 100, width: 60, height: 60)
            let container = noCaptureView(CGRect(x: 70, y: 200, width: 40, height: 40), color: .clear)
            container.layer.contents = try magentaContents(CGSize(width: 120, height: 120))
            container.layer.contentsGravity = .center
            fixture.window.addSubview(spilling)
            fixture.window.addSubview(container)

            let pixels = try await expectFullyMasked(capture(fixture), keeping: [container])
            #expect(pixels.count(in: CGRect(x: 10, y: 100, width: 50, height: 60), where: { $0.red < 200 }) == 0)
        }

        // MARK: - Containers and effects

        @Test("A ph-no-capture view is a black block over its bounds: no chrome, nothing inside it drawn")
        func noCaptureViewIsBlackWhole() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = noCaptureView(CGRect(x: 10, y: 20, width: 180, height: 260), color: .green)
            container.layer.cornerRadius = 12
            container.layer.borderWidth = 4
            container.layer.borderColor = UIColor.orange.cgColor
            container.alpha = 0.8
            let label = secretLabel(CGRect(x: 10, y: 10, width: 160, height: 40))
            let image = try UIImageView(image: checkerboard(CGSize(width: 80, height: 60)))
            image.frame = CGRect(x: 10, y: 60, width: 80, height: 60)
            let child = UIView(frame: CGRect(x: 100, y: 140, width: 60, height: 60))
            child.backgroundColor = .blue
            for view in [label, image, child] {
                container.addSubview(view)
            }
            fixture.window.addSubview(container)

            let blocked = [container, label, image, child]
            let pixels = try await expectFullyMasked(captureStars(fixture, keeping: blocked), keeping: blocked)
            #expect(pixels.count(in: container.frame, where: Self.isBlack) == 180 * 260)
            #expect(pixels[11, 21] == RGBA(red: 0, green: 0, blue: 0, alpha: 255))
            #expect(pixels[100, 290] == .white)
        }

        enum NoCaptureText: String, CaseIterable {
            case childLabel, childDrawnText
            /// Painted over the view, not under it: React Native Fabric mounts the children of a view that forms no
            /// stacking context (a plain styled `View`) as its siblings.
            case siblingLabel, siblingFabricParagraph
        }

        @Test("Text in or over a ph-no-capture view is black with text masking off", arguments: NoCaptureText.allCases)
        func noCaptureTextIsBlackWithTextMaskingOff(text placement: NoCaptureText) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            fixture.config.maskAllTextInputs = false
            fixture.config.maskAllImages = false
            let container = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            container.backgroundColor = .green
            container.layer.cornerRadius = 4
            fixture.window.addSubview(container)
            let inContainer = CGRect(x: 8, y: 8, width: 164, height: 44)
            let overContainer = inContainer.offsetBy(dx: container.frame.minX, dy: container.frame.minY)
            let text = "SECRET 42"
            switch placement {
            case .childLabel:
                container.addSubview(secretLabel(inContainer, text: text))
            case .childDrawnText:
                container.addSubview(TextDrawingView(frame: inContainer, text: text))
            case .siblingLabel:
                fixture.window.addSubview(secretLabel(overContainer, text: text))
            case .siblingFabricParagraph:
                let paragraphClass = try #require(NSClassFromString("RCTParagraphComponentView") as? UIView.Type)
                let paragraph = paragraphClass.init(frame: overContainer)
                paragraph.addSubview(TextDrawingView(frame: paragraph.bounds, text: text))
                fixture.window.addSubview(paragraph)
            }
            try #require(try await Pixels(capture(fixture).image).count(in: container.frame, where: Self.isMagenta) > 50)

            container.accessibilityLabel = "ph-no-capture"
            let masked = try await capture(fixture)
            let pixels = try expectFullyMasked(masked, keeping: [container] + container.subviews)
            #expect(masked.deferredMeasurements == 0, "no-capture rects come from the mirror, not from measuring the views")
            #expect(pixels.count(where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: container.frame, where: Self.isBlack) == 180 * 60)
        }

        @Test("A ph-no-capture view with a rect-only region too keeps that region alone, not a second rect for its inline one")
        func noCaptureViewWithRectOnlyRegionKeepsOneRect() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let view = noCaptureView(CGRect(x: 10, y: 20, width: 180, height: 60))
            fixture.window.addSubview(view)
            let frame = try #require(fixture.mirror.build(window: fixture.window, scale: 1))
            defer { frame.release() }
            let rect = view.toPresentationRect(fixture.window, outsets: view.drawnOutsets)
            let regions = [PostHogReplayIntegration.MaskedRegion(view, rect: rect, inline: .owned),
                           PostHogReplayIntegration.MaskedRegion(view, rect: rect, inline: .rectOnly)]

            let remaining = fixture.mirror.maskInline(regions, in: frame, tag: fixture.integration.inlineMaskTag(view:layer:))
            #expect(remaining.map(\.inline) == [.rectOnly])
        }

        @Test("A ph-no-capture view a smaller lens portal shows is black only inside the portal, not over what's past its edge")
        func noCaptureViewInLensPortalStaysInsidePortal() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let bystander = UIView(frame: CGRect(x: 0, y: 150, width: 200, height: 100))
            bystander.backgroundColor = .green
            fixture.window.addSubview(bystander)
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.addSubview(noCaptureView(source.bounds.insetBy(dx: 10, dy: 10)))
            fixture.window.addSubview(source)
            let portalRect = CGRect(x: 40, y: 180, width: 60, height: 40)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagentaHue) == 0)
            let blackOutsidePortal = pixels.count(in: bystander.frame, where: Self.isBlack) - pixels.count(in: portalRect, where: Self.isBlack)
            #expect(blackOutsidePortal == 0, "\(blackOutsidePortal) black pixels outside the portal")
        }

        @Test("A ph-no-capture view its clipping ancestor cuts away is masked only where it shows, not at its measured rect",
              arguments: [
                  (y: 99.0, shadowed: false, rects: [CGRect(x: 10, y: 99, width: 180, height: 1)]),
                  (y: 100.5, shadowed: false, rects: []),
                  (y: 120.0, shadowed: true, rects: []),
                  (y: 100.5, shadowed: true, rects: []),
              ])
        func clippedAwayNoCaptureViewKeepsNoRect(y: Double, shadowed: Bool, rects: [CGRect]) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let bystander = UIView(frame: CGRect(x: 0, y: 100, width: 200, height: 100))
            bystander.backgroundColor = .green
            fixture.window.addSubview(bystander)
            let clipper = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
            clipper.clipsToBounds = true
            let card = noCaptureView(CGRect(x: 10, y: y, width: 180, height: 60))
            if shadowed {
                card.layer.shadowOpacity = 0.2
                card.layer.shadowColor = UIColor.black.cgColor
            }
            clipper.addSubview(card)
            fixture.window.addSubview(clipper)

            let result = try await capture(fixture)
            #expect(result.rectRegions == rects)
            #expect(result.deferredMeasurements == 0)
            #expect(try Pixels(result.image).count(in: bystander.frame, where: Self.isBlack) == 0)
        }

        @Test("A ph-no-capture view under a portal source the portal hides is masked only in the portal, whichever comes first",
              arguments: [false, true])
        func noCaptureViewUnderHiddenPortalSourceIsMaskedOnlyInPortal(portalAfterSource: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let sourceBystander = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            sourceBystander.backgroundColor = .green
            fixture.window.addSubview(sourceBystander)
            let source = UIView(frame: sourceBystander.frame)
            source.addSubview(noCaptureView(source.bounds.insetBy(dx: 10, dy: 10)))
            fixture.window.addSubview(source)
            let portalRect = CGRect(x: 40, y: 180, width: 60, height: 40)
            let portal = try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false, hidesSource: true)
            if portalAfterSource {
                fixture.window.layer.addSublayer(portal)
            } else {
                fixture.window.layer.insertSublayer(portal, at: 0)
            }

            let result = try await capture(fixture)
            let shownInPortal = CGRect(x: 50, y: 190, width: 50, height: 30)
            #expect(result.rectRegions == [shownInPortal])
            let pixels = try Pixels(result.image)
            #expect(pixels.count(in: sourceBystander.frame, where: Self.isBlack) == 0)
            #expect(pixels.count(in: portalRect, where: Self.isBlack) == Int(shownInPortal.width * shownInPortal.height))
            #expect(pixels.count(where: Self.isMagentaHue) == 0)
        }

        @Test("A masked view whose layer mask is text, as in gradient text, is black over its bounds, not in the glyphs' shape",
              arguments: [false, true])
        func textShapedLayerMaskDoesNotSurvive(noCapture: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let frame = CGRect(x: 10, y: 20, width: 180, height: 60)
            let masked: UIView
            if noCapture {
                masked = noCaptureView(frame, color: .green)
            } else {
                let image = try UIImageView(image: checkerboard(frame.size))
                image.frame = frame
                masked = image
            }
            let glyphs = UILabel(frame: masked.bounds)
            glyphs.text = "SSN 078-05-1120"
            glyphs.font = .boldSystemFont(ofSize: 28)
            masked.mask = glyphs
            fixture.window.addSubview(masked)

            let pixels = try await expectFullyMasked(capture(fixture), keeping: noCapture ? [masked] : [])
            #expect(pixels.count(in: frame, where: Self.isBlack) == Int(frame.width * frame.height))
        }

        @Test("A colour enclosing an extent behind a text-shaped layer mask is black under it, not in the glyphs' shape")
        func enclosingColourWithTextShapedMaskIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let colour = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            colour.backgroundColor = .magenta
            let glyphs = UILabel(frame: colour.bounds)
            glyphs.text = "SSN 078-05-1120"
            glyphs.font = .boldSystemFont(ofSize: 28)
            colour.mask = glyphs
            fixture.window.addSubview(colour)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 30, y: 30, width: 140, height: 40))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: reporter.frame, where: Self.isBlack) == 140 * 40)
        }

        @Test("A colour behind an extent inside a container whose layer mask is text is black under it, not in the glyphs' shape")
        func enclosingColourUnderAncestorTextShapedMaskIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            let colour = UIView(frame: container.bounds)
            colour.backgroundColor = .magenta
            container.addSubview(colour)
            let glyphs = UILabel(frame: container.bounds)
            glyphs.text = "SSN 078-05-1120"
            glyphs.font = .boldSystemFont(ofSize: 28)
            container.mask = glyphs
            fixture.window.addSubview(container)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 30, y: 30, width: 140, height: 40))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: reporter.frame, where: Self.isBlack) == 140 * 40)
            #expect(pixels.count(in: CGRect(x: 10, y: 20, width: 20, height: 60), where: Self.isMagentaHue) > 0)
        }

        @Test("A colour clipped by an ancestor to an extent's own rect is black under it, though it reaches past unclipped")
        func colourClippedToExtentByAncestorIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = UIView(frame: CGRect(x: 30, y: 30, width: 140, height: 40))
            container.clipsToBounds = true
            let colour = UIView(frame: CGRect(x: -20, y: -10, width: 180, height: 60))
            colour.backgroundColor = .magenta
            container.addSubview(colour)
            fixture.window.addSubview(container)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 30, y: 30, width: 140, height: 40))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: reporter.frame, where: Self.isBlack) == 140 * 40)
        }

        /// Masks `extent` and expects no magenta in it and `black` (the extent by default) fully black. A shape that
        /// doesn't fill the extent leaves the window's background around it, and a rotated one blends at its edges.
        private func expectExtentBlack(_ fixture: GPUCaptureFixture, _ extent: CGRect, black: CGRect? = nil) async throws {
            let reporter = PostHogMaskReporterUIView(frame: extent)
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(in: extent, where: \.isMagenta) == 0)
            let black = black ?? extent
            #expect(pixels.count(in: black, where: Self.isBlack) == Int(black.width * black.height))
        }

        @Test("A colour running off the window edge is black under an extent that is only its visible part")
        func colourClippedToExtentByWindowEdgeIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let band = UIView(frame: CGRect(x: -60, y: 200, width: 320, height: 60))
            band.backgroundColor = .magenta
            fixture.window.addSubview(band)

            try await expectExtentBlack(fixture, CGRect(x: 0, y: 200, width: 200, height: 60))
        }

        @Test("A rotated thin bar across an extent is black under it, not kept as an enclosing background")
        func rotatedBarAcrossExtentIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let bar = UIView(frame: CGRect(x: 0, y: 0, width: 140, height: 10))
            bar.center = CGPoint(x: 100, y: 150)
            bar.backgroundColor = .magenta
            bar.transform = CGAffineTransform(rotationAngle: .pi / 4)
            fixture.window.addSubview(bar)

            try await expectExtentBlack(fixture, CGRect(x: 80, y: 130, width: 40, height: 40), black: CGRect(x: 98, y: 148, width: 4, height: 4))
        }

        @Test("A rotated view under an extent that is its unrotated frame is black under it")
        func rotatedViewUnderUnrotatedFrameExtentIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let card = UIView(frame: CGRect(x: 50, y: 100, width: 100, height: 100))
            card.backgroundColor = .magenta
            card.transform = CGAffineTransform(rotationAngle: .pi / 9)
            fixture.window.addSubview(card)

            try await expectExtentBlack(fixture, CGRect(x: 50, y: 100, width: 100, height: 100), black: CGRect(x: 70, y: 120, width: 60, height: 60))
        }

        @Test("A pattern background enclosing an extent is black under it, as it can show the data")
        func patternBackgroundEnclosingExtentIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let tile = try image(CGSize(width: 8, height: 8)) { context in
                context.setFillColor(UIColor.magenta.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 8))
                context.setFillColor(UIColor.white.cgColor)
                context.fill(CGRect(x: 4, y: 0, width: 4, height: 8))
            }
            let field = UITextField(frame: CGRect(x: 10, y: 120, width: 180, height: 60))
            field.text = "secret"
            field.backgroundColor = UIColor(patternImage: tile)
            fixture.window.addSubview(field)

            try await expectExtentBlack(fixture, CGRect(x: 30, y: 130, width: 140, height: 40))
        }

        private static func signaturePath(in rect: CGRect) -> CGPath {
            let path = CGMutablePath()
            path.addRect(CGRect(x: rect.minX + 10, y: rect.minY + 10, width: 30, height: 8))
            path.addEllipse(in: CGRect(x: rect.midX, y: rect.minY + 20, width: 30, height: 20))
            return path
        }

        @Test("A view under a shape-path layer mask is black under its extent, not in the path's shape on a kept background")
        func shapePathMaskedViewIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let view = UIView(frame: CGRect(x: 40, y: 120, width: 120, height: 60))
            view.backgroundColor = .blue
            let shape = CAShapeLayer()
            shape.path = Self.signaturePath(in: view.bounds)
            view.layer.mask = shape
            fixture.window.addSubview(view)

            try await expectExtentBlack(fixture, view.frame)
        }

        @Test("A coloured child under a container with a shape-path layer mask is black under the extent")
        func shapePathMaskedContainerIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = UIView(frame: CGRect(x: 40, y: 220, width: 120, height: 60))
            let child = UIView(frame: container.bounds)
            child.backgroundColor = .blue
            container.addSubview(child)
            let shape = CAShapeLayer()
            shape.path = Self.signaturePath(in: container.bounds)
            container.layer.mask = shape
            fixture.window.addSubview(container)

            try await expectExtentBlack(fixture, container.frame)
        }

        @Test("Bars of different heights inside a masked chart are black under the extent, not drawn on the enclosing panel")
        func barChartInsideEnclosingPanelIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let panel = UIView(frame: CGRect(x: 0, y: 100, width: 200, height: 150))
            panel.backgroundColor = .systemTeal
            fixture.window.addSubview(panel)
            let chart = UIView(frame: CGRect(x: 30, y: 120, width: 140, height: 100))
            for (position, height) in [20, 50, 80].enumerated() {
                let bar = UIView(frame: CGRect(x: 10 + position * 40, y: 100 - height, width: 30, height: height))
                bar.backgroundColor = .blue
                chart.addSubview(bar)
            }
            fixture.window.addSubview(chart)

            try await expectExtentBlack(fixture, chart.frame)
        }

        @Test("An auto-masked view keeps its chrome; the same view under ph-no-capture doesn't")
        func autoMaskedViewKeepsChrome() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            func framedImage(_ frame: CGRect) throws -> UIImageView {
                let view = try UIImageView(image: checkerboard(frame.size))
                view.frame = frame
                view.layer.borderWidth = 6
                view.layer.borderColor = UIColor.orange.cgColor
                return view
            }
            let auto = try framedImage(CGRect(x: 20, y: 20, width: 160, height: 100))
            let tagged = try framedImage(CGRect(x: 20, y: 160, width: 160, height: 100))
            tagged.accessibilityIdentifier = "ph-no-capture"
            fixture.window.addSubview(auto)
            fixture.window.addSubview(tagged)

            let pixels = try await expectFullyMasked(capture(fixture), keeping: [tagged])
            let isOrange = { (pixel: RGBA) in pixel.red > 240 && (110 ... 150).contains(pixel.green) && pixel.blue < 20 }
            #expect(pixels.count(in: auto.frame, where: isOrange) > 1000)
            #expect(pixels.count(in: auto.frame.insetBy(dx: 6, dy: 6), where: Self.isBlack) == 148 * 88)
            #expect(pixels.count(in: tagged.frame, where: Self.isBlack) == 160 * 100)
        }

        @Test("A blur over masked text samples the masked copy, not the text")
        func visualEffectOverMaskedText() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = secretLabel(CGRect(x: 10, y: 40, width: 180, height: 80), text: "████")
            label.font = .systemFont(ofSize: 60)
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .light))
            blur.frame = CGRect(x: 0, y: 20, width: 200, height: 120)
            fixture.window.addSubview(label)
            fixture.window.addSubview(blur)

            let pixels = try await expectFullyMasked(captureStars(fixture))
            #expect(pixels.count(where: { $0.red > 150 && $0.green < 120 && $0.blue > 150 }) == 0)
        }

        @Test("ph-no-mask stays visible, and a postHogMask reporter's extent is masked in the mirror instead of as a rect")
        func noMaskStaysVisibleAndReportersMaskInline() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let visible = secretLabel(CGRect(x: 10, y: 20, width: 180, height: 40))
            visible.accessibilityIdentifier = "ph-no-mask"
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 200, width: 100, height: 60))
            fixture.window.addSubview(visible)
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let result = try await capture(fixture)
            #expect(result.inlineRegionCount == 1)
            #expect(result.rectRegions.isEmpty)
            let pixels = try Pixels(result.image)
            #expect(pixels.count(in: visible.frame, where: Self.isMagenta) > 50)
            // The window's white background encloses the extent, so it's kept.
            #expect(pixels.count(in: reporter.frame) { $0.red > 230 && $0.green > 230 && $0.blue > 230 } == 100 * 60)
        }

        @Test("A shape drawn past its zero-size bounds under a postHogMask extent is masked, with no rect for the reporter")
        func shapePastBoundsUnderExtentIsMasked() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let shape = CAShapeLayer()
            shape.frame = CGRect(x: 5, y: 5, width: 0, height: 0)
            shape.path = UIBezierPath(rect: CGRect(x: 35, y: 55, width: 100, height: 50)).cgPath
            shape.fillColor = UIColor.magenta.cgColor
            shape.strokeColor = UIColor.magenta.cgColor
            shape.lineWidth = 6
            fixture.window.layer.addSublayer(shape)
            #expect(try await Pixels(capture(fixture).image).count(where: Self.isMagenta) > 4000)

            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 150, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            try await expectFullyMasked(capture(fixture))
            #expect(fixture.mask.extentStatsForTesting.count == 1)
        }

        @Test("A clipped, blurred layer partly under a postHogMask extent is covered there: only the blur's fringe crosses the cover's edge")
        func blurredLayerPartlyUnderExtentIsCovered() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let layer = CALayer()
            layer.frame = CGRect(x: 20, y: 40, width: 160, height: 100)
            layer.masksToBounds = true
            layer.contents = try magentaContents(layer.bounds.size)
            layer.filters = [try gaussianBlur()]
            fixture.window.layer.addSublayer(layer)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            // A Gaussian blur of radius 8 reaches about three radii past the cover's edge.
            #expect(pixels.count(in: CGRect(x: 20, y: 40, width: 56, height: 100), where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: CGRect(x: 124, y: 40, width: 56, height: 100), where: Self.isMagentaHue) > 0)
        }

        @Test("A translucent layer with group opacity off, partly under a postHogMask extent, is replaced whole: a cover would fade apart from its content",
              arguments: [false, true])
        func ungroupedOpacityPartlyUnderExtentIsReplaced(onAncestor: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = secretLabel(CGRect(x: 20, y: 40, width: 160, height: 100))
            label.backgroundColor = .magenta
            label.textColor = .black
            let translucent: UIView
            if onAncestor {
                translucent = UIView(frame: label.frame)
                label.frame = translucent.bounds
                translucent.addSubview(label)
            } else {
                translucent = label
            }
            translucent.layer.opacity = 0.5
            translucent.layer.allowsGroupOpacity = false
            fixture.window.addSubview(translucent)
            fixture.config.maskAllTextInputs = false
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let result = try await capture(fixture)
            #expect(result.rectRegions.isEmpty)
            let pixels = try Pixels(result.image)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
            // Half-transparent black over the window's white, which encloses the extent and is kept: one even grey.
            #expect(pixels.count(in: reporter.frame) { abs(Int($0.red) - 128) < 12 && $0.red == $0.green && $0.green == $0.blue } == 80 * 100)
        }

        @Test("A bare text layer under a postHogMask extent keeps no glyphs, as bars or as stars, at any contents scale",
              arguments: [CGFloat(1), 3])
        func bareTextLayerUnderExtentIsMasked(contentsScale: CGFloat) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let host = UIView(frame: CGRect(x: 0, y: 100, width: 200, height: 150))
            fixture.window.addSubview(host)
            let text = CATextLayer()
            text.frame = CGRect(x: 30, y: 20, width: 140, height: 40)
            text.string = "Secret value 42"
            text.fontSize = 22
            text.contentsScale = contentsScale
            text.foregroundColor = UIColor.magenta.cgColor
            host.layer.addSublayer(text)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 30, y: 120, width: 140, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }

            let pixels = try await Pixels(captureStars(fixture).image)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: reporter.frame, where: Self.isStar) > 100)
        }

        @Test("A shadow cast into a postHogMask extent from outside it doesn't survive, whether its own content or a sublayer's casts it",
              arguments: [false, true])
        func shadowCastIntoExtentIsDropped(castBySublayer: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let caster = CALayer()
            let content = CGRect(x: 20, y: 20, width: 160, height: 40)
            if castBySublayer {
                // Zero-size, so only what it holds reaches the extent.
                caster.frame = CGRect(origin: content.origin, size: .zero)
                let sublayer = CALayer()
                sublayer.frame = CGRect(origin: .zero, size: content.size)
                sublayer.contents = try magentaContents(content.size)
                caster.addSublayer(sublayer)
            } else {
                caster.frame = content
                caster.contents = try magentaContents(content.size)
            }
            caster.shadowColor = UIColor.magenta.cgColor
            caster.shadowOpacity = 1
            caster.shadowRadius = 0
            caster.shadowOffset = CGSize(width: 0, height: 120)
            fixture.window.layer.addSublayer(caster)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 130, width: 160, height: 60))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: content, where: Self.isMagenta) > 1000)
        }

        // MARK: - Portals

        private func makePortal(showing source: CALayer, frame: CGRect, matchesPosition: Bool = true, matchesTransform: Bool = true,
                                hidesSource: Bool = true) throws -> CALayer
        {
            let portalClass = try #require(NSClassFromString("CAPortalLayer") as? CALayer.Type)
            let portal = portalClass.init()
            portal.frame = frame
            portal.masksToBounds = true
            portal.setValue(source, forKey: "sourceLayer")
            portal.setValue(hidesSource, forKey: "hidesSourceLayer")
            portal.setValue(matchesPosition, forKey: "matchesPosition")
            portal.setValue(matchesTransform, forKey: "matchesTransform")
            portal.setValue(0, forKey: "sourceContextId")
            return portal
        }

        @Test("Text a matched portal draws where it sits, clipped away there, is masked in the portal's copy")
        func matchedPortalTextIsStarred() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let clipper = UIView(frame: CGRect(x: 10, y: 200, width: 40, height: 40))
            clipper.clipsToBounds = true
            let label = secretLabel(CGRect(x: 10, y: -150, width: 160, height: 40))
            clipper.addSubview(label)
            fixture.window.addSubview(clipper)
            let labelRect = label.convert(label.bounds, to: fixture.window)
            fixture.window.layer.addSublayer(try makePortal(showing: label.layer, frame: labelRect))

            let pixels = try await expectFullyMasked(captureStars(fixture))
            #expect(pixels.count(in: labelRect, where: Self.isStar) > 30)
        }

        @Test("Text a lens portal draws at its own position is masked there, with no rect for the portal")
        func lensPortalTextIsStarred() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.addSubview(secretLabel(CGRect(x: 5, y: 10, width: 170, height: 40)))
            fixture.window.addSubview(source)
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))

            let pixels = try await expectFullyMasked(captureStars(fixture))
            #expect(pixels.count(in: portalRect, where: Self.isStar) > 30)
        }

        @Test("A portal showing an unmasked view from inside a masked container is masked with the container")
        func portalOfDescendantIsMaskedWithItsAncestor() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = noCaptureView(CGRect(x: 10, y: 20, width: 180, height: 80), color: .clear)
            // Unmasked itself, so it's no region of its own: only the container's mask covers it.
            let source = UIView(frame: CGRect(x: 10, y: 10, width: 160, height: 60))
            source.accessibilityIdentifier = "ph-no-mask"
            let drawn = CALayer()
            drawn.frame = source.bounds
            drawn.contents = try magentaContents(source.bounds.size)
            source.layer.addSublayer(drawn)
            container.addSubview(source)
            fixture.window.addSubview(container)
            let portalRect = CGRect(x: 20, y: 180, width: 160, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))

            let pixels = try await expectFullyMasked(capture(fixture), keeping: [container])
            #expect(pixels.count(in: portalRect, where: Self.isBlack) == 160 * 60)
        }

        @Test("An image under a postHogMask overlay is black, and so is the copy a portal shows elsewhere")
        func portalOfImageUnderExtentIsBlack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let source = try UIImageView(image: checkerboard(CGSize(width: 180, height: 60)))
            source.frame = CGRect(x: 10, y: 20, width: 180, height: 60)
            // ph-no-mask so only the overlay masks it.
            source.accessibilityIdentifier = "ph-no-mask"
            let reporter = PostHogMaskReporterUIView(frame: source.frame)
            fixture.window.addSubview(source)
            fixture.window.addSubview(reporter)
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))
            fixture.window.layoutIfNeeded()

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(result.rectRegions.isEmpty)
            #expect(pixels.count(where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: portalRect.insetBy(dx: 2, dy: 2)) { !Self.isBlack($0) } == 0)
        }

        @Test("A postHogMask overlay beside a portal's source, not inside it, masks the copy the portal shows elsewhere",
              arguments: [true, false])
        func siblingReporterMasksPortalShownElsewhere(extentInline: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            fixture.mask.isExtentEnabledForTesting = extentInline
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.layer.contents = try magentaContents(source.bounds.size)
            // ph-no-mask so only the overlay masks it.
            source.accessibilityIdentifier = "ph-no-mask"
            let reporter = PostHogMaskReporterUIView(frame: source.frame)
            fixture.window.addSubview(source)
            fixture.window.addSubview(reporter)
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))
            fixture.window.layoutIfNeeded()

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(pixels.count(where: Self.isMagenta) == 0, "\(pixels.count(in: portalRect, where: Self.isMagenta)) in the portal")
            if extentInline {
                // Masked in the portal's own copy, with no whole-portal rect.
                #expect(result.rectRegions.isEmpty)
            } else {
                #expect(result.rectRegions.contains(portalRect))
            }
        }

        @Test("A portal showing its source elsewhere keeps its whole rect while a mask under the source isn't masked inline",
              arguments: [false, true])
        func portalKeepsRectForMaskLeftToRectPass(zeroSizeReporter: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            let reporter: PostHogMaskReporterUIView
            if zeroSizeReporter {
                source.layer.contents = try magentaContents(source.bounds.size)
                // ph-no-mask so nothing but the reporter, laid out at no size and so with no region to mask inline, masks it.
                source.accessibilityIdentifier = "ph-no-mask"
                reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 20, width: 0, height: 0))
            } else {
                // The image is masked inline, the reporter beside it is left to the rect pass.
                fixture.mask.isExtentEnabledForTesting = false
                let image = try UIImageView(image: checkerboard(CGSize(width: 80, height: 60)))
                image.frame = CGRect(x: 0, y: 0, width: 80, height: 60)
                source.addSubview(image)
                reporter = PostHogMaskReporterUIView(frame: CGRect(x: 100, y: 0, width: 80, height: 60))
            }
            source.addSubview(reporter)
            fixture.window.addSubview(source)
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))
            fixture.window.layoutIfNeeded()

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(result.rectRegions.contains(portalRect))
            #expect(pixels.count(in: portalRect.insetBy(dx: 2, dy: 2)) { !Self.isBlack($0) } == 0)
        }

        @Test("A postHogMask overlay beside a source hidden by a portal painted first masks the copy the portal shows elsewhere",
              arguments: [true, false])
        func siblingReporterMasksPortalPaintedBeforeItsHiddenSource(extentInline: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            fixture.mask.isExtentEnabledForTesting = extentInline
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.layer.contents = try magentaContents(source.bounds.size)
            source.accessibilityIdentifier = "ph-no-mask"
            let reporter = PostHogMaskReporterUIView(frame: source.frame)
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false,
                                                            hidesSource: true))
            fixture.window.addSubview(source)
            fixture.window.addSubview(reporter)
            fixture.window.layoutIfNeeded()

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(pixels.count(where: Self.isMagenta) == 0, "\(pixels.count(in: portalRect, where: Self.isMagenta)) in the portal")
            #expect(result.rectRegions.contains(portalRect))
        }

        @Test("A postHogMask overlay inside a portal's source masks the copy the portal shows elsewhere")
        func reporterInsideSourceMasksPortalShownElsewhere() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.layer.contents = try magentaContents(source.bounds.size)
            source.accessibilityIdentifier = "ph-no-mask"
            let reporter = PostHogMaskReporterUIView(frame: source.bounds)
            source.addSubview(reporter)
            fixture.window.addSubview(source)
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(where: Self.isMagenta) == 0, "\(pixels.count(in: portalRect, where: Self.isMagenta)) in the portal")
        }

        @Test("A postHogMask overlay inside a source still drawn where it sits masks it there, though a portal painted earlier shows it too")
        func reporterInsideSourceShownEarlierByPortalIsMasked() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.layer.contents = try magentaContents(source.bounds.size)
            source.accessibilityIdentifier = "ph-no-mask"
            let reporter = PostHogMaskReporterUIView(frame: source.bounds)
            source.addSubview(reporter)
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false,
                                                            hidesSource: false))
            fixture.window.addSubview(source)
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(in: source.frame, where: Self.isMagenta) == 0)
            #expect(pixels.count(in: portalRect, where: Self.isMagenta) == 0)
        }

        /// Moves `view` with a long position animation, still running at capture.
        private func move(_ view: UIView) {
            let animation = CABasicAnimation(keyPath: "position")
            animation.fromValue = CGPoint(x: view.layer.position.x + 40, y: view.layer.position.y)
            animation.toValue = view.layer.position
            animation.duration = 100
            view.layer.add(animation, forKey: "move")
        }

        @Test("A postHogMask overlay under a moving app layer, drawn only through a portal, masks the portal and nothing outside it")
        func reporterUnderMovingAppLayerMasksWhereThePortalDrawsIt() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            try #require(!PostHogGPUMirrorCapture.isPresentationSafe(AppLayer.self))
            let bystander = UIView(frame: CGRect(x: 10, y: 220, width: 180, height: 60))
            bystander.layer.contents = try magentaContents(bystander.bounds.size)
            bystander.accessibilityIdentifier = "ph-no-mask"
            let mover = AppLayerView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            let source = UIView(frame: mover.bounds)
            source.layer.contents = try magentaContents(source.bounds.size)
            // ph-no-mask so only the overlay masks it.
            source.accessibilityIdentifier = "ph-no-mask"
            let reporter = PostHogMaskReporterUIView(frame: source.bounds)
            source.addSubview(reporter)
            mover.addSubview(source)
            fixture.window.addSubview(bystander)
            fixture.window.addSubview(mover)
            let portalRect = CGRect(x: 10, y: 120, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false))
            fixture.window.layoutIfNeeded()
            move(mover)
            // Where the moving app layer is presented can't be read without copying it.
            try #require(reporter.toPresentationRect(fixture.window).contains(fixture.window.bounds))

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(fixture.mask.extentStatsForTesting.count == 1)
            #expect(pixels.count(in: portalRect, where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: bystander.frame, where: Self.isMagenta) == 180 * 60, "content outside the overlay was masked")
        }

        @Test("A postHogMask overlay on a moving app layer, which the mirror leaves out, masks the whole window and nothing on the layer is drawn")
        func reporterOnMovingAppLayerKeepsItsLiveRect() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mover = AppLayerView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            mover.layer.contents = try magentaContents(mover.bounds.size)
            let reporter = PostHogMaskReporterUIView(frame: mover.bounds)
            mover.addSubview(reporter)
            fixture.window.addSubview(mover)
            fixture.window.layoutIfNeeded()
            move(mover)

            let result = try await capture(fixture)
            #expect(fixture.mask.extentStatsForTesting.count == 0)
            // Where the moving app layer is presented can't be read without copying it.
            #expect(result.rectRegions.contains { $0.contains(fixture.window.bounds) })
            #expect(try Pixels(result.image).count(where: Self.isMagentaHue) == 0)
        }

        // MARK: - iOS 26 SwiftUI layers

        @available(iOS 26.0, *)
        @Test("iOS 26 SwiftUI text and image layers are masked as `*` rows and black")
        func swiftUILayersAreMasked() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let magenta = Color(red: 1, green: 0, blue: 1)
            let checker = try checkerboard(CGSize(width: 120, height: 80))
            let host = UIHostingController(rootView: VStack(spacing: 30) {
                Text("Secret value").font(.system(size: 28, weight: .bold)).foregroundStyle(magenta)
                Image(uiImage: checker)
            })
            host.view.frame = fixture.window.bounds
            fixture.window.addSubview(host.view)

            fixture.config.maskAllTextInputs = false
            fixture.config.maskAllImages = false
            let control = try await Pixels(capture(fixture).image)
            try #require(control.count(where: Self.isMagenta) > 200, "SwiftUI didn't render in this hostless window")
            fixture.config.maskAllTextInputs = true
            fixture.config.maskAllImages = true

            let result = try await captureStars(fixture)
            let pixels = try expectFullyMasked(result)
            #expect(result.inlineRegionCount >= 2)
            #expect(pixels.count(where: Self.isStar) > 30)
        }

        @Test("Every class the mask walk masks as text, a web view or a sandboxed view has a masking kind of its own; images are containers")
        func walkedClassesHaveMaskingKinds() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let classes = fixture.integration.maskedClassesForTesting
            let images: [AnyClass] = [UIImageView.self] + ["RCTImageView", "RCTImageComponentView", "SwiftUI.ImageLayer"].compactMap(NSClassFromString)
            #expect(classes.count >= 10)
            for (view, layer) in classes {
                let tag = fixture.integration.inlineMaskTag(view: view, layer: layer)
                let isImage = images.contains { $0 == (view ?? layer) }
                #expect((tag == .container) == isImage, "\(view.map(NSStringFromClass) ?? "no view") / \(NSStringFromClass(layer))")
            }
        }

        // MARK: - Drawing off main, the budget and the default path

        @Test("Uncached text shows as bars, is drawn off the main thread, and shows as `*` from a later capture on")
        func textIsDrawnOffMainForLaterCaptures() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = secretLabel(CGRect(x: 10, y: 40, width: 180, height: 40))
            fixture.window.addSubview(label)
            let mask = fixture.mirror.inlineMask
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }

            let bars = try expectFullyMasked(await capture(fixture))
            #expect(mask.textBarsForTesting == 1)
            #expect(mask.textCacheHitsForTesting == 0)
            // One solid bar across the label: far more coloured pixels than its `*` have.
            #expect(bars.count(in: label.frame, where: Self.isStar) > 1500)

            mask.waitForTextDrawsForTesting()
            #expect(mask.textDrawsForTesting == 1)
            #expect(mask.textDrawsOnMainForTesting == 0)

            let stars = try expectFullyMasked(await capture(fixture))
            #expect(mask.textBarsForTesting == 1)
            #expect(mask.textCacheHitsForTesting == 1)
            #expect((30 ..< 1500).contains(stars.count(in: label.frame, where: Self.isStar)))

            _ = try await capture(fixture)
            mask.waitForTextDrawsForTesting()
            #expect(mask.textDrawsForTesting == 1)
            #expect(mask.textCacheHitsForTesting == 2)
        }

        @Test("Text read past the main-thread budget keeps its bars and is read by a later capture")
        func overBudgetTextWaitsForALaterCapture() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            fixture.window.addSubview(secretLabel(CGRect(x: 10, y: 40, width: 180, height: 40)))
            let mask = fixture.mirror.inlineMask
            mask.textBudget = 0
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }

            for _ in 0 ..< 2 {
                try expectFullyMasked(await capture(fixture))
                mask.waitForTextDrawsForTesting()
            }
            #expect(mask.textBarsForTesting == 2)
            #expect(mask.textDrawsForTesting == 0)

            mask.textBudget = 0.001
            try await expectFullyMasked(captureStars(fixture))
            #expect(mask.textDrawsForTesting == 1)
        }

        /// A screen with one label, captured until its text is cached, so the next screen change is the only new text.
        private func showScreen(_ fixture: GPUCaptureFixture) async throws -> UIViewController {
            let screen = UIViewController()
            screen.view.frame = fixture.window.bounds
            screen.view.addSubview(secretLabel(CGRect(x: 10, y: 10, width: 180, height: 30), text: "Background"))
            fixture.window.rootViewController = screen
            try await expectFullyMasked(captureStars(fixture))
            return screen
        }

        /// A new screen in place of the last, as an alert or sheet presents (the test bundle has no scene to present
        /// in): the cached label behind it, and `count` labels of new text.
        private func showOverlay(_ fixture: GPUCaptureFixture, labels count: Int) -> (UIViewController, [UILabel]) {
            let overlay = UIViewController()
            overlay.view.frame = fixture.window.bounds
            overlay.view.addSubview(secretLabel(CGRect(x: 10, y: 10, width: 180, height: 30), text: "Background"))
            // Lengths differ, so each masks to its own `*` and is drawn on its own.
            let labels = (0 ..< count).map { secretLabel(CGRect(x: 10, y: 60 + CGFloat($0) * 50, width: 180, height: 40),
                                                         text: String(repeating: "x", count: 3 + $0 * 2)) }
            labels.forEach(overlay.view.addSubview)
            fixture.window.rootViewController = overlay
            return (overlay, labels)
        }

        @Test("Newly presented text is drawn as `*` on main on its first capture, with no bars")
        func presentedTextIsStarredOnFirstCapture() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mask = fixture.mask
            // A slow runner could spend the production budget before the third label.
            mask.presentedTextBudget = .infinity
            let previous = try await showScreen(fixture)
            defer { withExtendedLifetime(previous) {} }
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }
            let bars = mask.textBarsForTesting, onMain = mask.textDrawsOnMainForTesting

            let (overlay, labels) = showOverlay(fixture, labels: 3)
            let pixels = try expectFullyMasked(await capture(fixture))
            #expect(mask.textBarsForTesting == bars)
            #expect(mask.textDrawsOnMainForTesting == onMain + 3)
            for label in labels {
                #expect((30 ..< 1500).contains(pixels.count(in: label.frame, where: Self.isStar)))
            }

            // Drawn whole, the window closes: new text on the same screen takes the off-main path.
            let added = secretLabel(CGRect(x: 10, y: 220, width: 180, height: 40), text: "Arrived later")
            overlay.view.addSubview(added)
            try expectFullyMasked(await capture(fixture))
            mask.waitForTextDrawsForTesting()
            #expect(mask.textBarsForTesting == bars + 1)
            #expect(mask.textDrawsOnMainForTesting == onMain + 3)
        }

        @Test("A new screen with nothing to mask closes the window, so text that appears on it later is drawn off main")
        func emptyPresentedScreenClosesWindow() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mask = fixture.mask
            let previous = try await showScreen(fixture)
            defer { withExtendedLifetime(previous) {} }
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }
            let empty = UIViewController()
            empty.view.frame = fixture.window.bounds
            fixture.window.rootViewController = empty
            try expectFullyMasked(await capture(fixture))
            let bars = mask.textBarsForTesting, onMain = mask.textDrawsOnMainForTesting

            empty.view.addSubview(secretLabel(CGRect(x: 10, y: 60, width: 180, height: 40), text: "Loaded later"))
            try expectFullyMasked(await capture(fixture))
            mask.waitForTextDrawsForTesting()
            #expect(mask.textBarsForTesting == bars + 1)
            #expect(mask.textDrawsOnMainForTesting == onMain)
        }

        @Test("Scrolling a container between one and two visible children isn't a new screen, so its text is drawn off main")
        func containerScrollIsNotANewScreen() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mask = fixture.mask
            let container = UIViewController()
            container.view.frame = fixture.window.bounds
            let scroll = UIScrollView(frame: container.view.bounds)
            scroll.contentSize = CGSize(width: 200, height: 600)
            container.view.addSubview(scroll)
            let pages = (0 ..< 2).map { index in
                let page = UIViewController()
                container.addChild(page)
                page.view.frame = CGRect(x: 0, y: CGFloat(index) * 300, width: 200, height: 300)
                page.view.addSubview(secretLabel(CGRect(x: 10, y: 10, width: 180, height: 30), text: "Page \(index)"))
                scroll.addSubview(page.view)
                page.didMove(toParent: container)
                return page
            }
            fixture.window.rootViewController = container
            try await expectFullyMasked(captureStars(fixture))
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }
            let bars = mask.textBarsForTesting, onMain = mask.textDrawsOnMainForTesting

            // Both pages visible: the topmost view controller moves from the first page to the container.
            scroll.contentOffset = CGPoint(x: 0, y: 150)
            pages[0].view.addSubview(secretLabel(CGRect(x: 10, y: 200, width: 180, height: 30), text: "Scrolled in"))
            try expectFullyMasked(await capture(fixture))
            mask.waitForTextDrawsForTesting()
            #expect(mask.textBarsForTesting == bars + 1)
            #expect(mask.textDrawsOnMainForTesting == onMain)
        }

        @Test("New text on an unchanged screen, as scrolling brings in, keeps its bars and is drawn off main")
        func unchangedScreenTextIsDrawnOffMain() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mask = fixture.mask
            let screen = try await showScreen(fixture)
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }
            let bars = mask.textBarsForTesting, draws = mask.textDrawsForTesting, onMain = mask.textDrawsOnMainForTesting

            screen.view.addSubview(secretLabel(CGRect(x: 10, y: 60, width: 180, height: 40), text: "Scrolled in"))
            try expectFullyMasked(await capture(fixture))
            mask.waitForTextDrawsForTesting()
            #expect(mask.textBarsForTesting == bars + 1)
            #expect(mask.textDrawsForTesting == draws + 1)
            #expect(mask.textDrawsOnMainForTesting == onMain)
        }

        @Test("Presented text past the main-thread draw budget keeps its bars and is drawn off main")
        func presentedTextPastBudgetFallsBack() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mask = fixture.mask
            let previous = try await showScreen(fixture)
            defer { withExtendedLifetime(previous) {} }
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }
            // Spent by the first text, whatever it costs.
            mask.presentedTextBudget = 1e-9
            let bars = mask.textBarsForTesting, draws = mask.textDrawsForTesting, onMain = mask.textDrawsOnMainForTesting

            _ = showOverlay(fixture, labels: 3)
            try expectFullyMasked(await capture(fixture))
            mask.waitForTextDrawsForTesting()
            #expect(mask.textDrawsOnMainForTesting == onMain + 1)
            #expect(mask.textBarsForTesting == bars + 2)
            #expect(mask.textDrawsForTesting == draws + 3)
        }

        @Test("Presented text keeps its main-thread budget for up to presentedTextCaptures captures, then falls back off main")
        func presentedTextWindowExpiresAfterCap() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mask = fixture.mask
            let previous = try await showScreen(fixture)
            defer { withExtendedLifetime(previous) {} }
            PostHogInlineMask.textColorForTesting = .blue
            defer { PostHogInlineMask.textColorForTesting = nil }
            // Spent by the first text each capture, and nothing drawn off main until the window has closed.
            mask.presentedTextBudget = 1e-9
            mask.textBudget = 0
            let draws = mask.textDrawsForTesting, onMain = mask.textDrawsOnMainForTesting

            _ = showOverlay(fixture, labels: PostHogInlineMask.presentedTextCaptures + 1)
            for step in 1 ... PostHogInlineMask.presentedTextCaptures {
                try expectFullyMasked(await capture(fixture))
                #expect(mask.textDrawsOnMainForTesting == onMain + step)
            }

            try expectFullyMasked(await capture(fixture))
            #expect(mask.textDrawsOnMainForTesting == onMain + PostHogInlineMask.presentedTextCaptures)
            #expect(mask.textDrawsForTesting == draws + PostHogInlineMask.presentedTextCaptures)

            mask.textBudget = .infinity
            try expectFullyMasked(await capture(fixture))
            mask.waitForTextDrawsForTesting()
            #expect(mask.textDrawsOnMainForTesting == onMain + PostHogInlineMask.presentedTextCaptures)
            #expect(mask.textDrawsForTesting == draws + PostHogInlineMask.presentedTextCaptures + 1)
        }

        @Test("With GPU capture off, the default path collects the same rects and never builds a mirror or copy map")
        func defaultPathIsUnchanged() async throws {
            let mirror = try makeMirror()
            let (sut, integration, _) = try makeScreenshotReplaySut { $0.captureMethod = .standard }
            // drawHierarchy draws nothing in this hostless bundle.
            PostHogReplayIntegration.screenshotRendererForTesting = .presentationTree
            defer { PostHogReplayIntegration.screenshotRendererForTesting = nil }
            integration.gpuMirror = mirror
            defer { sut.close() }
            let window = makeWindow()
            window.addSubview(secretLabel(CGRect(x: 10, y: 40, width: 180, height: 40)))
            window.addSubview(noCaptureView(CGRect(x: 10, y: 100, width: 100, height: 60)))
            window.layoutIfNeeded()

            #expect(integration.startScreenshotCapture(window: window, screenName: nil, postHog: sut))
            await waitUntil(timeout: 5) { !integration.isScreenshotRenderInFlightForTesting }
            #expect(mirror.copiesMadeForTesting == 0)
            #expect(!mirror.hasAttachedFrameForTesting)

            let result = try #require(integration.defaultPathCaptureForTesting(window: window))
            #expect(result.inlineRegionCount == 0)
            #expect(result.rectRegions == integration.collectMaskableRects(in: window))
            #expect(result.rectRegions.count == 2)
            #expect(mirror.copiesMadeForTesting == 0)
        }

        @Test("The upload's rect pass and encode give the same bytes as before they were shared with the capture hooks")
        func uploadEncodeIsUnchanged() throws {
            let screenshot = try image(CGSize(width: 200, height: 300)) { context in
                UIColor.magenta.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 200, height: 300))
                UIColor.blue.setFill()
                context.fill(CGRect(x: 40, y: 40, width: 80, height: 120))
            }
            let rects = [CGRect(x: 10, y: 10, width: 60, height: 40), CGRect(x: 50, y: 200, width: 100, height: 50)]
            for (maskable, type, pixelScale) in [(rects, nil, 1), ([], nil, 1), (rects, "screenshot", 0.5), ([], "screenshot", 0.5)] as [([CGRect], String?, CGFloat)] {
                let wireframe = RRScreenshotFrame()
                wireframe.type = type
                wireframe.image = screenshot
                wireframe.maskableWidgets = maskable
                wireframe.screenshotPixelScale = pixelScale
                let unmasked = type == "screenshot" ? RRScreenshotFrame.unmaskedScreenshot(screenshot, pixelScale: pixelScale) : screenshot
                let expected = maskable.isEmpty ? unmasked.toBase64()
                    : RRScreenshotFrame.maskImage(screenshot, maskableWidgets: maskable, pixelScale: pixelScale)?.toBase64()
                let shared = wireframe.encodeImage()?.base64
                #expect(wireframe.toDict()["base64"] as? String == expected)
                #expect(shared == expected)
                #expect(!wireframe.maskRenderFailed)
            }
        }

        // MARK: - Cost

        @Test(
            "Cost of masking a photo grid at 2x: turn 1 and the whole capture (prints, doesn't assert)",
            .enabled(if: benchmarksEnabled, "compile-gated (GPU_MASK_BENCHMARKS) — use `make gpuMaskBenchmarks`")
        )
        func photoGridCost() async throws {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.backgroundColor = .white
            window.isHidden = false
            let fixture = try await makeFixture(window: window)
            defer { fixture.close() }
            await prewarm(fixture.mirror, for: window, scale: 2)
            let image = try photo(CGSize(width: 120, height: 120))
            for index in 0 ..< 18 {
                let view = UIImageView(image: image)
                view.frame = CGRect(x: 8 + CGFloat(index % 3) * 130, y: 60 + CGFloat(index / 3) * 130, width: 120, height: 120)
                window.addSubview(view)
            }
            func median(_ values: [Double]) -> Double {
                values.sorted()[values.count / 2]
            }
            var turn1: [Double] = [], turn2: [Double] = [], turn3: [Double] = [], total: [Double] = []
            for _ in 0 ..< 9 {
                let start = CACurrentMediaTime()
                let result = try await capture(fixture, scale: 2)
                total.append((CACurrentMediaTime() - start) * 1000)
                turn1.append(result.turn1Milliseconds)
                turn2.append(result.turn2Milliseconds)
                turn3.append(result.turn3Milliseconds)
            }
            print("PHOTO-COST median ms: turn1 \(median(turn1)), turn2 \(median(turn2)), turn3 \(median(turn3)), capture through encode \(median(total))")
        }

        @Test(
            "Turn-1 cost on a text-heavy screen, with and without inline masking (prints, doesn't assert)",
            .enabled(if: benchmarksEnabled, "compile-gated (GPU_MASK_BENCHMARKS) — use `make gpuMaskBenchmarks`")
        )
        func turnOneCost() async throws {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.backgroundColor = .white
            window.isHidden = false
            let fixture = try await makeFixture(window: window)
            defer { fixture.close() }
            for row in 0 ..< 40 {
                let label = UILabel(frame: CGRect(x: 16, y: 60 + CGFloat(row) * 16, width: 370, height: 16))
                label.text = "Row \(row): Jane Doe paid $\(row * 7).50 for order #\(1000 + row)"
                label.font = .systemFont(ofSize: 13)
                window.addSubview(label)
            }
            let field = UITextField(frame: CGRect(x: 16, y: 720, width: 370, height: 36))
            field.text = "jane.doe@example.com"
            field.borderStyle = .roundedRect
            let textView = UITextView(frame: CGRect(x: 16, y: 760, width: 370, height: 100))
            textView.text = (1 ... 12).map { "Note line \($0) about the account" }.joined(separator: "\n")
            window.addSubview(field)
            window.addSubview(textView)

            let mask = fixture.mirror.inlineMask
            // Measured with the production budget, not the fixture's unlimited one.
            mask.textBudget = 0.001
            func median(_ values: [Double]) -> Double {
                values.sorted()[values.count / 2]
            }
            var off: [Double] = [], cold: [Double] = [], warm: [Double] = [], warmT2: [Double] = [], warmT3: [Double] = []
            for _ in 0 ..< 9 {
                mask.isEnabledForTesting = false
                off.append(try await capture(fixture).turn1Milliseconds)
                mask.isEnabledForTesting = true
                mask.clearCacheForTesting()
                cold.append(try await capture(fixture).turn1Milliseconds)
                // Texts past the budget are read by the captures that follow.
                for _ in 0 ..< 4 {
                    mask.waitForTextDrawsForTesting()
                    _ = try await capture(fixture)
                }
                mask.waitForTextDrawsForTesting()
                let warmResult = try await capture(fixture)
                warm.append(warmResult.turn1Milliseconds)
                warmT2.append(warmResult.turn2Milliseconds)
                warmT3.append(warmResult.turn3Milliseconds)
            }
            print("INLINE-COST turn1 ms median: walk+freeze \(median(off)), walk+inline+freeze cold \(median(cold)), warm \(median(warm)), turn2 \(median(warmT2)), turn3 \(median(warmT3))")
            print("INLINE-COST turn1 ms min: walk+freeze \(off.min() ?? 0), walk+inline+freeze cold \(cold.min() ?? 0), warm \(warm.min() ?? 0)")
        }

        @Test(
            "Cost of ph-no-capture cards with text painted over them at 2x (prints, doesn't assert)",
            .enabled(if: benchmarksEnabled, "compile-gated (GPU_MASK_BENCHMARKS) — use `make gpuMaskBenchmarks`")
        )
        func noCaptureCardsCost() async throws {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.backgroundColor = .white
            window.isHidden = false
            let fixture = try await makeFixture(window: window)
            defer { fixture.close() }
            fixture.config.maskAllTextInputs = false
            fixture.config.maskAllImages = false
            await prewarm(fixture.mirror, for: window, scale: 2)
            let image = try photo(CGSize(width: 40, height: 40))
            // A card's own subviews are blocked as descendants; its text is a sibling over it, as Fabric mounts it.
            for index in 0 ..< 12 {
                let card = UIView(frame: CGRect(x: 16, y: 40 + CGFloat(index) * 68, width: 370, height: 60))
                card.backgroundColor = .systemGray5
                card.accessibilityLabel = "ph-no-capture"
                for column in 0 ..< 6 {
                    let child = column.isMultiple(of: 2) ? UIImageView(image: image) : UIView()
                    child.frame = CGRect(x: 8 + CGFloat(column) * 60, y: 10, width: 40, height: 40)
                    child.backgroundColor = .systemTeal
                    card.addSubview(child)
                }
                window.addSubview(card)
                let label = UILabel(frame: card.frame.insetBy(dx: 12, dy: 18))
                label.text = "Card \(index): Jane Doe, account \(4000 + index)"
                window.addSubview(label)
            }
            func median(_ values: [Double]) -> Double {
                values.sorted()[values.count / 2]
            }
            var turn1: [Double] = [], turn2: [Double] = [], turn3: [Double] = [], total: [Double] = [], rects = 0
            for _ in 0 ..< 31 {
                let start = CACurrentMediaTime()
                let result = try await capture(fixture, scale: 2)
                total.append((CACurrentMediaTime() - start) * 1000)
                turn1.append(result.turn1Milliseconds)
                turn2.append(result.turn2Milliseconds)
                turn3.append(result.turn3Milliseconds)
                rects = result.rectRegions.count
            }
            print("NOCAPTURE-COST rects \(rects), median ms: turn1 \(median(turn1)), turn2 \(median(turn2)), turn3 \(median(turn3)), capture through encode \(median(total)); "
                + "min turn1 \(turn1.min() ?? 0)")
        }

        private final class DrawnRowView: UIView {
            private let index: Int

            init(frame: CGRect, index: Int) {
                self.index = index
                super.init(frame: frame)
                isOpaque = false
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) {
                fatalError()
            }

            override func draw(_ rect: CGRect) {
                UIColor(white: index.isMultiple(of: 2) ? 0.94 : 0.88, alpha: 1).setFill()
                UIRectFill(rect)
                let text = "Row \(index): custom draw(_:) backing store" as NSString
                text.draw(at: CGPoint(x: 4, y: 1), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 12),
                    .foregroundColor: UIColor.darkText,
                ])
            }
        }

        @Test(
            "Cost of 40 custom draw(_:) CABackingStore views at 2x: turn 1, turn 2, turn 3 and total (prints, doesn't assert)",
            .enabled(if: benchmarksEnabled, "compile-gated (GPU_MASK_BENCHMARKS) — use `make gpuMaskBenchmarks`")
        )
        func drawnViewsCost() async throws {
            let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let fixture = try await makeFixture(window: window)
            defer { fixture.close() }
            fixture.config.maskAllTextInputs = false
            fixture.config.maskAllImages = false
            await prewarm(fixture.mirror, for: window, scale: 2)
            var firstContents: AnyObject?
            for row in 0 ..< 40 {
                let view = DrawnRowView(frame: CGRect(x: 16, y: 60 + CGFloat(row) * 20, width: 370, height: 18), index: row)
                view.contentScaleFactor = 2
                window.addSubview(view)
                view.layer.displayIfNeeded()
                if firstContents == nil { firstContents = view.layer.contents as AnyObject? }
            }
            window.layoutIfNeeded()
            CATransaction.flush()
            let sampleContents = try #require(firstContents)
            let sampleKind = try #require(CFCopyTypeIDDescription(CFGetTypeID(sampleContents)) as String?)
            try #require(sampleKind == "CABackingStore", "expected CABackingStore, got \(sampleKind)")
            var turn1: [Double] = [], turn2: [Double] = [], turn3: [Double] = [], total: [Double] = []
            for _ in 0 ..< 15 {
                let start = CACurrentMediaTime()
                let result = try await capture(fixture, scale: 2)
                total.append((CACurrentMediaTime() - start) * 1000)
                turn1.append(result.turn1Milliseconds)
                turn2.append(result.turn2Milliseconds)
                turn3.append(result.turn3Milliseconds)
            }
            print("DRAWN-COST median ms: turn1 \(Self.median(turn1)), turn2 \(Self.median(turn2)), turn3 \(Self.median(turn3)), "
                + "capture through encode \(Self.median(total)); "
                + "max turn1 \(turn1.max() ?? 0), max turn2 \(turn2.max() ?? 0), max turn3 \(turn3.max() ?? 0)")
        }

        // MARK: - ph-no-capture under masked views, and run styling

        @Test("A ph-no-capture view inside a masked image view is a black block")
        func noCaptureUnderMaskedImageViewIsBlocked() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let image = try UIImageView(image: checkerboard(CGSize(width: 180, height: 200)))
            image.frame = CGRect(x: 10, y: 20, width: 180, height: 200)
            let blocked = noCaptureView(CGRect(x: 20, y: 20, width: 100, height: 100), color: .magenta)
            image.addSubview(blocked)
            fixture.window.addSubview(image)
            let result = try await capture(fixture)
            let gpuMagenta = try Pixels(result.image).count(where: Self.isMagenta)
            #expect(gpuMagenta == 0)
        }

        @Test("A ph-no-capture view inside a masked button is a black block")
        func noCaptureUnderMaskedButtonIsBlocked() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let button = UIButton(type: .system)
            button.frame = CGRect(x: 10, y: 20, width: 180, height: 120)
            button.setTitle("Pay", for: .normal)
            let blocked = noCaptureView(CGRect(x: 10, y: 50, width: 100, height: 60), color: .magenta)
            button.addSubview(blocked)
            fixture.window.addSubview(button)
            let result = try await capture(fixture)
            let gpuMagenta = try Pixels(result.image).count(where: Self.isMagenta)
            #expect(gpuMagenta == 0)
        }

        @Test("Masked attributed text draws its `*` in one colour, without highlights")
        func maskedTextDropsPerRunStyling() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let label = UILabel(frame: CGRect(x: 10, y: 40, width: 180, height: 50))
            let text = NSMutableAttributedString(string: "-1234", attributes: [.foregroundColor: UIColor.red, .font: UIFont.boldSystemFont(ofSize: 28)])
            text.append(NSAttributedString(string: " +5678", attributes: [.foregroundColor: UIColor.green, .font: UIFont.boldSystemFont(ofSize: 28),
                                                                          .backgroundColor: UIColor.yellow]))
            label.attributedText = text
            fixture.window.addSubview(label)

            let pixels = try await Pixels(captureStars(fixture, color: nil).image)
            let red = pixels.count(in: label.frame) { $0.red > 200 && $0.green < 60 && $0.blue < 60 }
            let green = pixels.count(in: label.frame) { $0.green > 200 && $0.red < 60 && $0.blue < 60 }
            let yellow = pixels.count(in: label.frame) { $0.red > 200 && $0.green > 200 && $0.blue < 60 }
            #expect(red == 0 || green == 0)
            #expect(yellow == 0)
        }

        // MARK: - Filters, masks and faded copies

        private func gaussianBlur(radius: CGFloat = 8) throws -> NSObject {
            let filterClass: AnyObject = try #require(NSClassFromString("CAFilter"))
            let blur = try #require(filterClass.perform(NSSelectorFromString("filterWithType:"), with: "gaussianBlur")?.takeUnretainedValue() as? NSObject)
            blur.setValue(radius, forKey: "inputRadius")
            return blur
        }

        @Test("A blurred container away from a postHogMask extent keeps its blur and colour")
        func blurredContainerAwayFromExtentIsUntouched() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 100))
            container.backgroundColor = .green
            container.accessibilityIdentifier = "ph-no-mask"
            container.layer.filters = [try gaussianBlur()]
            let child = try UIImageView(image: checkerboard(CGSize(width: 160, height: 80), cell: 8))
            child.frame = CGRect(x: 10, y: 10, width: 160, height: 80)
            child.accessibilityIdentifier = "ph-no-mask"
            container.addSubview(child)
            fixture.window.addSubview(container)
            fixture.window.addSubview(PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 220, width: 60, height: 40)))

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(pixels.maxNeighbourStep(in: CGRect(x: 40, y: 50, width: 100, height: 40)) < 120)
            #expect(pixels.count(in: container.frame, where: Self.isBlack) == 0)
        }

        @Test("A blurred layer partly under a postHogMask extent is covered there and keeps its blur elsewhere")
        func blurredLayerPartlyUnderExtentKeepsBlurOutsideIt() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let size = CGSize(width: 180, height: 100)
            let content = try image(size) { context in
                context.setFillColor(UIColor.magenta.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 80, height: 100))
                for y in stride(from: CGFloat(0), to: 100, by: 8) {
                    for x in stride(from: CGFloat(80), to: 180, by: 8) {
                        context.setFillColor((Int(x / 8 + y / 8) % 2 == 0 ? UIColor.green : UIColor.white).cgColor)
                        context.fill(CGRect(x: x, y: y, width: 8, height: 8))
                    }
                }
            }
            let layer = CALayer()
            layer.frame = CGRect(origin: CGPoint(x: 10, y: 40), size: size)
            layer.contents = content.cgImage
            layer.filters = [try gaussianBlur()]
            fixture.window.layer.addSublayer(layer)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 10, y: 40, width: 80, height: 100))
            fixture.window.addSubview(reporter)
            defer { reporter.removeFromSuperview() }

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            let outside = CGRect(x: 120, y: 60, width: 50, height: 60)
            #expect(pixels.count(where: Self.isMagentaHue) == 0)
            // Still drawn, and blurred: green and white blend.
            #expect(pixels.count(in: outside) { $0.green > 200 && Int($0.green) - Int($0.red) > 40 } > 1000)
            #expect(pixels.maxNeighbourStep(in: outside) < 120)
        }

        @Test("Content a container's mask hides stays hidden when a postHogMask extent reaches part of the container")
        func maskedContainerPartlyUnderExtentKeepsItsMask() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 100))
            container.backgroundColor = .green
            container.accessibilityIdentifier = "ph-no-mask"
            let maskLayer = CALayer()
            maskLayer.frame = CGRect(x: 0, y: 0, width: 180, height: 50)
            maskLayer.backgroundColor = UIColor.black.cgColor
            container.layer.mask = maskLayer
            let child = UIView(frame: container.bounds)
            child.accessibilityIdentifier = "ph-no-mask"
            child.layer.contents = try magentaContents(child.bounds.size)
            container.addSubview(child)
            fixture.window.addSubview(container)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 10, y: 20, width: 60, height: 30))
            fixture.window.addSubview(reporter)

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(pixels.count(in: CGRect(x: 10, y: 72, width: 180, height: 46), where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: reporter.frame, where: Self.isBlack) == 60 * 30)
        }

        @Test("Content a container's shape mask hides stays hidden when a postHogMask extent reaches part of the container")
        func shapeMaskedContainerPartlyUnderExtentKeepsItsClip() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let container = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 100))
            container.backgroundColor = .green
            container.accessibilityIdentifier = "ph-no-mask"
            let maskLayer = CAShapeLayer()
            maskLayer.frame = container.bounds
            maskLayer.path = UIBezierPath(rect: CGRect(x: 0, y: 0, width: 180, height: 50)).cgPath
            container.layer.mask = maskLayer
            let child = UIView(frame: container.bounds)
            child.accessibilityIdentifier = "ph-no-mask"
            child.layer.contents = try magentaContents(child.bounds.size)
            container.addSubview(child)
            fixture.window.addSubview(container)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 10, y: 20, width: 60, height: 30))
            fixture.window.addSubview(reporter)

            let pixels = try await Pixels(capture(fixture).image)
            #expect(pixels.count(in: CGRect(x: 10, y: 72, width: 180, height: 46), where: Self.isMagentaHue) == 0)
            #expect(pixels.count(in: reporter.frame, where: Self.isBlack) == 60 * 30)
        }

        @Test("A sibling a CATransformLayer sorts behind a postHogMask reporter by its transform drops the paint order, as a zPosition does")
        func depthSortedSiblingDropsPaintOrder() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let stage = TransformLayerView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 20, y: 40, width: 100, height: 60))
            let behind = UIView(frame: CGRect(x: 20, y: 40, width: 100, height: 60))
            behind.accessibilityIdentifier = "ph-no-mask"
            behind.layer.contents = try magentaContents(behind.bounds.size)
            behind.layer.transform = CATransform3DMakeTranslation(0, 0, -10)
            stage.addSubview(behind)
            fixture.window.addSubview(stage)
            fixture.window.layoutIfNeeded()
            #expect(try await Pixels(capture(fixture).image).count(in: behind.frame, where: Self.isMagentaHue) == 100 * 60)
            stage.insertSubview(reporter, belowSubview: behind)
            fixture.window.layoutIfNeeded()

            let pixels = try await Pixels(capture(fixture).image)
            #expect(fixture.mask.extentStatsForTesting.unordered == 1)
            #expect(pixels.count(in: reporter.frame, where: Self.isMagentaHue) == 0)
        }

        @Test("A source's copy a portal shows under an ancestor with ungrouped opacity is masked where the extent covers the source",
              arguments: [true, false])
        func portalCopyUnderFadingAncestorIsMasked(lens: Bool) async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.layer.contents = try magentaContents(source.bounds.size)
            source.accessibilityIdentifier = "ph-no-mask"
            fixture.window.addSubview(source)
            let reporter = PostHogMaskReporterUIView(frame: CGRect(x: 10, y: 20, width: 80, height: 60))
            fixture.window.addSubview(reporter)
            let fader = CALayer()
            fader.frame = fixture.window.bounds
            fader.opacity = 0.5
            fader.allowsGroupOpacity = false
            let portalRect = lens ? CGRect(x: 10, y: 180, width: 180, height: 60) : source.frame
            fader.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: !lens, matchesTransform: !lens))
            fixture.window.layer.addSublayer(fader)

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            let covered = CGRect(x: portalRect.minX, y: portalRect.minY, width: 80, height: 60)
            #expect(pixels.count(in: covered.insetBy(dx: 1, dy: 1), where: Self.isMagentaHue) == 0)
        }

        @Test("A source's layer a portal draws but the mirror culls where it sits keeps the whole-portal rect under an overlay")
        func portalOfDescendantCulledInPlaceKeepsItsRect() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let clipper = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 50))
            clipper.clipsToBounds = true
            let source = UIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60))
            source.accessibilityIdentifier = "ph-no-mask"
            // Below the clip where it sits, so only the portal draws it.
            let clippedAway = UIView(frame: CGRect(x: 0, y: 40, width: 180, height: 20))
            clippedAway.accessibilityIdentifier = "ph-no-mask"
            clippedAway.layer.contents = try magentaContents(clippedAway.bounds.size)
            source.addSubview(clippedAway)
            clipper.addSubview(source)
            fixture.window.addSubview(clipper)
            fixture.window.addSubview(PostHogMaskReporterUIView(frame: CGRect(x: 10, y: 20, width: 180, height: 60)))
            let portalRect = CGRect(x: 10, y: 180, width: 180, height: 60)
            fixture.window.layer.addSublayer(try makePortal(showing: source.layer, frame: portalRect, matchesPosition: false, matchesTransform: false,
                                                            hidesSource: false))

            let result = try await capture(fixture)
            let pixels = try Pixels(result.image)
            #expect(pixels.count(where: Self.isMagenta) == 0)
            #expect(result.rectRegions.contains(portalRect))
        }

        @Test("A text field with no text or placeholder under a postHogMask extent caches nothing")
        func emptyTextIsNotCached() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let field = UITextField(frame: CGRect(x: 20, y: 40, width: 160, height: 40))
            field.accessibilityIdentifier = "ph-no-mask"
            fixture.window.addSubview(field)
            fixture.window.addSubview(PostHogMaskReporterUIView(frame: field.frame))

            _ = try await capture(fixture)
            fixture.mask.waitForTextDrawsForTesting()
            #expect(fixture.mask.textCacheEntryCountForTesting == 0)
        }

        @Test("A `*` bitmap that doesn't fit the cache evicts the oldest, which is drawn again when next captured")
        func textCacheEvictsOldestBitmaps() async throws {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let mask = fixture.mirror.inlineMask
            // Each bitmap is just under a quarter of the cache, so the fifth doesn't fit beside the first four.
            let frame = CGRect(x: 0, y: 0, width: 1000, height: 1040)
            for length in 1 ... 5 {
                let label = secretLabel(frame, text: String(repeating: "x", count: length))
                fixture.window.addSubview(label)
                _ = try await capture(fixture)
                mask.waitForTextDrawsForTesting()
                label.removeFromSuperview()
            }
            #expect(mask.textDrawsForTesting == 5)
            #expect(mask.textCacheEntryCountForTesting == 4)

            fixture.window.addSubview(secretLabel(frame, text: "x"))
            _ = try await capture(fixture)
            mask.waitForTextDrawsForTesting()
            #expect(mask.textDrawsForTesting == 6)
            #expect(mask.textCacheEntryCountForTesting == 4)
        }
    }
    /// `PrivateLayerKey.changedValue(in:)` skips the KVC read when `shouldArchiveValue(forKey:)` says the layer doesn't
    /// hold the key. Pins, on the OS the tests run on, that the skip never hides a value that differs from the default.
    @Suite("Replay GPU mirror private layer keys", .serialized)
    @MainActor
    struct PostHogPrivateLayerKeyArchiveTest {
        private static let names = ["cornerRadii", "contentsTransform", "contentsMultiplyColor", "contentsSwizzle"]

        private struct Key {
            let name: String
            let key: PostHogGPUMirrorCapture.PrivateLayerKey
            let defaultValue: NSObject?
        }

        private func keys() throws -> [Key] {
            let keys = Self.names.compactMap { name in
                PostHogGPUMirrorCapture.PrivateLayerKey(name).map { Key(name: name, key: $0, defaultValue: CALayer().value(forKey: name) as? NSObject) }
            }
            try #require(!keys.isEmpty)
            return keys
        }

        /// Checks every key on `layer`: the pre-filtered read finds exactly what a plain KVC read finds. Returns the
        /// names of the keys whose value differs from the default.
        @discardableResult
        private func expectSameAsPlainRead(_ layer: CALayer, _ keys: [Key], _ context: String) -> Set<String> {
            var changed: Set<String> = []
            for key in keys {
                let value = layer.value(forKey: key.name) as? NSObject
                let differs = value.map { !$0.isEqual(key.defaultValue) } ?? false
                let filtered = key.key.changedValue(in: layer) != nil
                #expect(filtered == differs, "\(key.name) on \(type(of: layer)) \(context): pre-filtered \(filtered), plain read \(differs)")
                if differs { changed.insert(key.name) }
            }
            return changed
        }

        private func expectSameAsPlainRead(tree root: CALayer, _ keys: [Key], _ context: String) {
            expectSameAsPlainRead(root, keys, context + " model")
            if PostHogGPUMirrorCapture.isPresentationSafe(type(of: root)), let presentation = root.presentation() {
                expectSameAsPlainRead(presentation, keys, context + " presentation")
            }
            for sublayer in root.sublayers ?? [] {
                expectSameAsPlainRead(tree: sublayer, keys, context)
            }
        }

        /// A value of the default's type that differs from it.
        private func nonDefaultValue(for key: Key) throws -> NSObject {
            switch key.defaultValue {
            case nil:
                return unsafeBitCast(UIColor.red.cgColor, to: NSObject.self)
            case let string as NSString:
                return (string as String) == "AAAA" ? "RGBA" as NSString : "AAAA" as NSString
            case let value as NSValue:
                var size = 0
                var alignment = 0
                NSGetSizeAndAlignment(value.objCType, &size, &alignment)
                var bytes = [UInt8](repeating: 0, count: size)
                value.getValue(&bytes, size: size)
                bytes.withUnsafeMutableBytes { raw in
                    for index in 0 ..< size / 8 {
                        raw.storeBytes(of: 7.0 + Double(index), toByteOffset: index * 8, as: Double.self)
                    }
                }
                return NSValue(bytes: bytes, objCType: value.objCType)
            case let other? where CFGetTypeID(other) == CGColor.typeID:
                return unsafeBitCast(UIColor.red.cgColor, to: NSObject.self)
            case let other?:
                throw NonDefaultValueUnknown(name: key.name, defaultValue: other)
            }
        }

        private struct NonDefaultValueUnknown: Error {
            let name: String
            let defaultValue: NSObject
        }

        private func freshLayers() -> [CALayer] {
            [CALayer(), CAShapeLayer(), CATextLayer(), CAGradientLayer()]
        }

        @Test("Layers with each key unset, set, reset, and set to its default, as models and as presentations mid-animation")
        func syntheticLayers() async throws {
            let keys = try keys()
            for layer in freshLayers() {
                #expect(expectSameAsPlainRead(layer, keys, "fresh").isEmpty)
            }
            for key in keys {
                let value = try nonDefaultValue(for: key)
                for layer in freshLayers() {
                    layer.setValue(value, forKey: key.name)
                    #expect(expectSameAsPlainRead(layer, keys, "set \(key.name)") == [key.name])
                    layer.setValue(key.defaultValue, forKey: key.name)
                    expectSameAsPlainRead(layer, keys, "reset \(key.name)")
                }
                for layer in freshLayers() {
                    layer.setValue(key.defaultValue, forKey: key.name)
                    expectSameAsPlainRead(layer, keys, "set \(key.name) to its default")
                }
            }

            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
            window.isHidden = false
            defer { window.isHidden = true }
            for key in keys {
                let value = try nonDefaultValue(for: key)
                for layer in freshLayers() {
                    layer.frame = CGRect(x: 10, y: 10, width: 100, height: 100)
                    window.layer.addSublayer(layer)
                    CATransaction.flush()
                    let animation = CABasicAnimation(keyPath: "opacity")
                    animation.fromValue = 1
                    animation.toValue = 0.5
                    animation.duration = 30
                    layer.add(animation, forKey: "fade")
                    CATransaction.flush()
                    try await Task.sleep(nanoseconds: 5_000_000)
                    layer.setValue(value, forKey: key.name)
                    expectSameAsPlainRead(tree: layer, keys, "set \(key.name) uncommitted")
                    CATransaction.flush()
                    expectSameAsPlainRead(tree: layer, keys, "set \(key.name)")
                    layer.setValue(key.defaultValue, forKey: key.name)
                    CATransaction.flush()
                    expectSameAsPlainRead(tree: layer, keys, "reset \(key.name)")
                    layer.removeAllAnimations()
                    layer.removeFromSuperlayer()
                }
            }
        }

        @Test("UIKit and SwiftUI layers, as models and as presentations")
        func systemLayers() async throws {
            let keys = try keys()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
            window.backgroundColor = .white
            window.isHidden = false
            defer { window.isHidden = true }
            let photo = try #require(PostHogGraphicsImageRenderer(size: CGSize(width: 40, height: 40), scale: 2).image { context in
                context.setFillColor(UIColor.blue.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            })
            let cgPhoto = try #require(photo.cgImage)
            let label = UILabel()
            label.text = "Hello"
            let toggle = UISwitch()
            toggle.isOn = true
            let field = UITextField()
            field.borderStyle = .roundedRect
            field.text = "text"
            let symbol = UIImageView(image: UIImage(systemName: "star.fill"))
            symbol.tintColor = .systemPink
            let template = UIImageView(image: photo.withRenderingMode(.alwaysTemplate))
            template.tintColor = .systemGreen
            let rounded = UIView()
            rounded.backgroundColor = .orange
            rounded.layer.cornerRadius = 12
            var capsule = UIButton.Configuration.borderedProminent()
            capsule.cornerStyle = .capsule
            capsule.title = "Capsule"
            var views: [UIView] = [
                label, toggle, field, symbol, template, rounded,
                UIButton(configuration: .filled(), primaryAction: UIAction(title: "Tap") { _ in }),
                UIButton(configuration: capsule),
                UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial)),
                UIImageView(image: photo),
                UIImageView(image: UIImage(cgImage: cgPhoto, scale: 2, orientation: .upMirrored)),
                UIImageView(image: UIImage(cgImage: cgPhoto, scale: 2, orientation: .right)),
                UIHostingController(rootView: VStack(spacing: 8) {
                    Text("SwiftUI text")
                    Image(systemName: "heart.fill").foregroundColor(.red)
                    Text("blurred").blur(radius: 3)
                    RoundedRectangle(cornerRadius: 10).fill(Color.green).frame(width: 60, height: 30)
                    Capsule().fill(Color.blue).frame(width: 60, height: 20)
                }).view,
            ]
            #if compiler(>=6.2)
                if #available(iOS 26.0, *) {
                    let configured = UIView()
                    configured.backgroundColor = .purple
                    configured.cornerConfiguration = .corners(radius: 14)
                    views.append(configured)
                }
            #endif
            for (index, view) in views.enumerated() {
                view.frame = CGRect(x: 10 + CGFloat(index % 3) * 130, y: 40 + CGFloat(index / 3) * 70, width: 120, height: 60)
                window.addSubview(view)
            }
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 300_000_000)
            expectSameAsPlainRead(tree: window.layer, keys, "at rest")

            toggle.setOn(false, animated: true)
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 50_000_000)
            expectSameAsPlainRead(tree: toggle.layer, keys, "switch animating")
        }
    }
    /// The GPU mirror keeps a shape layer's path without copying it: CAShapeLayer stores its own immutable copy.
    @Suite("Replay GPU mirror shape layer paths", .serialized)
    @MainActor
    struct PostHogShapePathImmutabilityTest {
        @Test("The setter stores its own copy, which later changes to the path set don't reach, and the getter returns it each time")
        func setterStoresItsOwnCopy() throws {
            let mutable = CGMutablePath()
            mutable.addRect(CGRect(x: 0, y: 0, width: 10, height: 10))
            let bezier = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: 10, height: 10))
            let cases: [(String, CGPath, () -> Void)] = [
                ("CGMutablePath", mutable, { mutable.addRect(CGRect(x: 0, y: 0, width: 50, height: 50)) }),
                ("CGPath(rect:)", CGPath(rect: CGRect(x: 0, y: 0, width: 10, height: 10), transform: nil), {}),
                ("UIBezierPath.cgPath", bezier.cgPath, { bezier.append(UIBezierPath(rect: CGRect(x: 0, y: 0, width: 50, height: 50))) }),
            ]
            for (name, path, mutate) in cases {
                let shape = CAShapeLayer()
                shape.path = path
                let stored = try #require(shape.path)
                #expect(stored !== path, "\(name): the layer keeps the path it was given")
                #expect(shape.path === stored, "\(name): the getter returns a different path each time")
                let before = stored.boundingBox
                mutate()
                #expect(shape.path === stored)
                #expect(stored.boundingBox == before, "\(name): changing the path set changed the stored one")
            }
            #expect(mutable.boundingBox != CGRect(x: 0, y: 0, width: 10, height: 10))
        }

        @Test("A presentation shares its model's path")
        func presentationSharesTheModelPath() async throws {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
            window.isHidden = false
            defer { window.isHidden = true }
            let shape = CAShapeLayer()
            shape.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
            shape.path = CGPath(ellipseIn: shape.bounds, transform: nil)
            window.layer.addSublayer(shape)
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            let views: [UIView] = [UISwitch(), spinner, UIProgressView(progressViewStyle: .default), UISegmentedControl(items: ["a", "b"])]
            for (index, view) in views.enumerated() {
                view.frame = CGRect(x: 10, y: 100 + CGFloat(index) * 60, width: 120, height: 40)
                window.addSubview(view)
            }
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 100_000_000)
            var presented = 0
            func visit(_ layer: CALayer) {
                if let shape = layer as? CAShapeLayer, let path = shape.path, let presentation = shape.presentation() {
                    presented += 1
                    #expect(presentation.path === path, "\(type(of: shape)) under \(String(describing: shape.superlayer?.delegate))")
                }
                layer.sublayers?.forEach(visit)
            }
            visit(window.layer)
            #expect(presented > 0)
        }
    }
#endif
