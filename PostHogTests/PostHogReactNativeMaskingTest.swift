//
//  Masking coverage for React Native component views. React Native's New
//  Architecture (Fabric) renders text as RCTParagraphComponentView and images as
//  RCTImageComponentView — not the legacy RCTTextView/RCTImageView — and
//  react-native-svg draws into RNSVGSvgView. The integration resolves all of
//  these classes by name (NSClassFromString) when it is created, so this suite
//  registers plain UIView stubs under the real Objective-C runtime names and
//  needs no React Native dependency: the stubs resolve exactly like the real
//  classes do in a React Native host app.
//

#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @testable import PostHog
    import Testing
    import UIKit

    // Registered with the Objective-C runtime under the exact names React Native
    // exports, so NSClassFromString finds them at integration init.
    @objc(RCTParagraphComponentView) private final class FabricParagraphViewStub: UIView {}
    @objc(RCTImageComponentView) private final class FabricImageViewStub: UIView {}
    @objc(RNSVGSvgView) private final class SvgViewStub: UIView {}
    @objc(RNSVGRenderable) private class SvgRenderableViewStub: UIView {}
    @objc(RNSVGGroup) private class SvgGroupViewStub: SvgRenderableViewStub {}
    @objc(RNSVGText) private final class SvgTextViewStub: SvgGroupViewStub {}
    @objc(RNSVGImage) private final class SvgImageViewStub: SvgRenderableViewStub {}
    @objc(RNSVGRect) private final class SvgRectViewStub: SvgRenderableViewStub {}
    @objc(RNSVGPath) private final class SvgPathViewStub: SvgRenderableViewStub {}
    @objc(RNSVGDefs) private final class SvgDefsViewStub: UIView {}
    @objc(RNSVGPattern) private final class SvgPatternViewStub: SvgGroupViewStub {}

    /// Derives its label from its subviews the way RCTView does when none is assigned.
    private final class DerivedLabelContainerView: UIView {
        override var accessibilityLabel: String? {
            get { subviews.compactMap(\.accessibilityLabel).joined(separator: " ") }
            set { _ = newValue }
        }
    }

    @Suite("Replay masking for React Native (Fabric) component views", .serialized)
    @MainActor
    struct PostHogReactNativeMaskingTest {
        private typealias Sut = (sdk: PostHogSDK, integration: PostHogReplayIntegration)

        /// An integration with a bound config, so the maskAllTextInputs/maskAllImages
        /// heuristics are live (a bare `PostHogReplayIntegration()` has no config and
        /// skips them). Resets the static install flag a prior replay suite may have
        /// left set, so this install binds fresh instead of no-opping onto a stale one.
        private func makeSut(maskText: Bool, maskImages: Bool) -> Sut {
            let config = PostHogConfig(projectToken: "phc_reactNativeMaskingTest")
            config.disableReachabilityForTesting = true
            config.sessionReplayConfig.maskAllTextInputs = maskText
            config.sessionReplayConfig.maskAllImages = maskImages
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

        private func makeWindow(containing views: UIView...) -> UIWindow {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            for view in views {
                window.addSubview(view)
            }
            window.layoutIfNeeded()
            return window
        }

        @Test("Fabric paragraph view is masked under maskAllTextInputs")
        func fabricParagraphViewMasked() {
            let sut = makeSut(maskText: true, maskImages: false)
            defer { teardown(sut) }

            let paragraph = FabricParagraphViewStub(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            let window = makeWindow(containing: paragraph)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 24, y: 120, width: 200, height: 32)])
        }

        @Test("Fabric image component view is masked under maskAllImages")
        func fabricImageComponentViewMasked() {
            let sut = makeSut(maskText: false, maskImages: true)
            defer { teardown(sut) }

            let image = FabricImageViewStub(frame: CGRect(x: 40, y: 200, width: 160, height: 100))
            let window = makeWindow(containing: image)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 40, y: 200, width: 160, height: 100)])
        }

        @Test("react-native-svg image content is masked under maskAllImages")
        func svgImageMasked() {
            let sut = makeSut(maskText: false, maskImages: true)
            defer { teardown(sut) }

            let svg = SvgViewStub(frame: CGRect(x: 10, y: 300, width: 300, height: 180))
            svg.addSubview(SvgImageViewStub())
            let window = makeWindow(containing: svg)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 10, y: 300, width: 300, height: 180)])
        }

        @Test("react-native-svg vector shapes are not masked under maskAllImages")
        func svgShapesNotMaskedAsImages() {
            let sut = makeSut(maskText: false, maskImages: true)
            defer { teardown(sut) }

            // An icon: <Svg><G><Path/></G></Svg>
            let icon = SvgViewStub(frame: CGRect(x: 10, y: 300, width: 24, height: 24))
            let group = SvgGroupViewStub()
            group.addSubview(SvgPathViewStub())
            icon.addSubview(group)
            let window = makeWindow(containing: icon)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("a window-sized react-native-svg pattern behind a screen does not mask the whole frame")
        func svgBackdropDoesNotMaskTheFrame() {
            let sut = makeSut(maskText: true, maskImages: true)
            defer { teardown(sut) }

            // <Svg><Defs><Pattern><Circle/></Pattern></Defs><Rect fill="url(#pattern)"/></Svg>, as large as
            // the window and behind the screen's content.
            let backdrop = SvgViewStub(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            let defs = SvgDefsViewStub()
            let pattern = SvgPatternViewStub()
            pattern.addSubview(SvgPathViewStub())
            defs.addSubview(pattern)
            backdrop.addSubview(defs)
            backdrop.addSubview(SvgRectViewStub())
            let text = FabricParagraphViewStub(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            let window = makeWindow(containing: backdrop, text)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 24, y: 120, width: 200, height: 32)])
        }

        @Test("a react-native-svg image nested in a group or a pattern masks the svg under maskAllImages")
        func svgNestedImageMasked() {
            let sut = makeSut(maskText: false, maskImages: true)
            defer { teardown(sut) }

            let grouped = SvgViewStub(frame: CGRect(x: 10, y: 100, width: 120, height: 80))
            let group = SvgGroupViewStub()
            group.addSubview(SvgImageViewStub())
            grouped.addSubview(group)
            grouped.addSubview(SvgRectViewStub())

            let patterned = SvgViewStub(frame: CGRect(x: 10, y: 300, width: 120, height: 80))
            let defs = SvgDefsViewStub()
            let pattern = SvgPatternViewStub()
            pattern.addSubview(SvgImageViewStub())
            defs.addSubview(pattern)
            patterned.addSubview(defs)
            patterned.addSubview(SvgRectViewStub())

            let window = makeWindow(containing: grouped, patterned)

            #expect(Set(sut.integration.collectMaskableRects(in: window) ?? []) == [
                CGRect(x: 10, y: 100, width: 120, height: 80),
                CGRect(x: 10, y: 300, width: 120, height: 80),
            ])
        }

        @Test("react-native-svg text content is masked under maskAllTextInputs")
        func svgTextMasked() {
            let sut = makeSut(maskText: true, maskImages: false)
            defer { teardown(sut) }

            let svg = SvgViewStub(frame: CGRect(x: 10, y: 300, width: 300, height: 180))
            let group = SvgGroupViewStub()
            group.addSubview(SvgTextViewStub())
            svg.addSubview(group)
            let window = makeWindow(containing: svg)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 10, y: 300, width: 300, height: 180)])
        }

        @Test("A ph-no-mask accessibilityIdentifier token unmasks a Fabric paragraph view")
        func noMaskIdentifierTokenUnmasksParagraph() {
            let sut = makeSut(maskText: true, maskImages: false)
            defer { teardown(sut) }

            let paragraph = FabricParagraphViewStub(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            // Compound identifier pins the substring match (React Native example:
            // testID="screen-title-ph-no-mask").
            paragraph.accessibilityIdentifier = "screen-title ph-no-mask"
            let window = makeWindow(containing: paragraph)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("A sensitive UITextField nested under a ph-no-mask ancestor is not collected")
        func noMaskAncestorSkipsSensitiveSubtree() {
            let sut = makeSut(maskText: true, maskImages: false)
            defer { teardown(sut) }

            let container = UIView(frame: CGRect(x: 0, y: 80, width: 320, height: 200))
            container.accessibilityIdentifier = "safe-chrome ph-no-mask"
            container.addSubview(UITextField(frame: CGRect(x: 12, y: 12, width: 160, height: 40)))
            container.addSubview(FabricParagraphViewStub(frame: CGRect(x: 12, y: 64, width: 160, height: 32)))
            let window = makeWindow(containing: container)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("A secure UITextField nested under a ph-no-mask ancestor stays masked")
        func noMaskAncestorKeepsSecureFieldMasked() {
            let sut = makeSut(maskText: false, maskImages: false)
            defer { teardown(sut) }

            let container = UIView(frame: CGRect(x: 0, y: 80, width: 320, height: 200))
            container.accessibilityIdentifier = "ph-no-mask"
            let wrapper = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
            let secureField = UITextField(frame: CGRect(x: 12, y: 12, width: 160, height: 40))
            secureField.isSecureTextEntry = true
            secureField.text = "hunter2"
            wrapper.addSubview(secureField)
            wrapper.addSubview(UITextField(frame: CGRect(x: 12, y: 64, width: 160, height: 40)))
            container.addSubview(wrapper)
            let window = makeWindow(containing: container)

            #expect(sut.integration.collectMaskableRects(in: window) == [CGRect(x: 12, y: 92, width: 160, height: 40)])
        }

        @Test("A ph-no-mask accessibilityLabel token unmasks Fabric paragraph view")
        func noMaskLabelTokenUnmasksParagraph() {
            let sut = makeSut(maskText: true, maskImages: false)
            defer { teardown(sut) }

            let paragraph = FabricParagraphViewStub(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            paragraph.accessibilityLabel = "ph-no-mask"
            let window = makeWindow(containing: paragraph)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("A ph-no-mask token is matched case-insensitively")
        func noMaskTokenIsCaseInsensitive() {
            let sut = makeSut(maskText: true, maskImages: false)
            defer { teardown(sut) }

            let paragraph = FabricParagraphViewStub(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            paragraph.accessibilityIdentifier = "Screen-Title PH-NO-MASK"
            let window = makeWindow(containing: paragraph)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("A ph-no-mask ancestor takes precedence over a ph-no-capture descendant")
        func noMaskAncestorOutranksNoCaptureDescendant() {
            let sut = makeSut(maskText: false, maskImages: false)
            defer { teardown(sut) }

            let container = UIView(frame: CGRect(x: 0, y: 80, width: 320, height: 200))
            container.accessibilityIdentifier = "safe-chrome ph-no-mask"
            let tagged = FabricParagraphViewStub(frame: CGRect(x: 12, y: 12, width: 160, height: 32))
            tagged.accessibilityIdentifier = "ph-no-capture"
            container.addSubview(tagged)
            let window = makeWindow(containing: container)

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("A full-window container whose derived label contains a ph-no-capture child is not masked whole")
        func fullWindowContainerWithDerivedLabelIsNotMasked() {
            let sut = makeSut(maskText: false, maskImages: false)
            defer { teardown(sut) }

            // RCTView answers `accessibilityLabel` with its descendants' labels joined
            // (RCTRecursiveAccessibilityLabel), so the root container of a screen holding a
            // PostHogMaskView reports the token too. Only the wrapper is masked.
            let root = DerivedLabelContainerView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            let maskView = UIView(frame: CGRect(x: 24, y: 120, width: 200, height: 32))
            maskView.accessibilityLabel = "ph-no-capture"
            root.addSubview(maskView)
            let window = makeWindow(containing: root)

            #expect(root.accessibilityLabel == "ph-no-capture")
            #expect(sut.integration.collectMaskableRects(in: window) == [maskView.frame])
        }

        @Test("nothing is masked with both flags off")
        func nothingMaskedWithFlagsOff() {
            let sut = makeSut(maskText: false, maskImages: false)
            defer { teardown(sut) }

            let svg = SvgViewStub(frame: CGRect(x: 10, y: 340, width: 300, height: 180))
            svg.addSubview(SvgTextViewStub())
            svg.addSubview(SvgImageViewStub())
            let window = makeWindow(
                containing: FabricParagraphViewStub(frame: CGRect(x: 24, y: 120, width: 200, height: 32)),
                FabricImageViewStub(frame: CGRect(x: 40, y: 200, width: 160, height: 100)),
                svg
            )

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("text-only React Native views are not masked under maskAllImages")
        func textViewsNotMaskedByImageSetting() {
            let sut = makeSut(maskText: false, maskImages: true)
            defer { teardown(sut) }

            let svg = SvgViewStub(frame: CGRect(x: 10, y: 340, width: 300, height: 180))
            let group = SvgGroupViewStub()
            group.addSubview(SvgTextViewStub())
            svg.addSubview(group)
            let window = makeWindow(
                containing: FabricParagraphViewStub(frame: CGRect(x: 24, y: 120, width: 200, height: 32)),
                svg
            )

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }

        @Test("image-only React Native views are not masked under maskAllTextInputs")
        func imageViewsNotMaskedByTextSetting() {
            let sut = makeSut(maskText: true, maskImages: false)
            defer { teardown(sut) }

            let svg = SvgViewStub(frame: CGRect(x: 10, y: 340, width: 300, height: 180))
            svg.addSubview(SvgImageViewStub())
            let window = makeWindow(
                containing: FabricImageViewStub(frame: CGRect(x: 40, y: 200, width: 160, height: 100)),
                svg
            )

            #expect(sut.integration.collectMaskableRects(in: window) == [])
        }
    }
    /// Pins that reading the label carrier via `super.accessibilityLabel` sees only an
    /// explicitly assigned label, never one UIKit or React Native derives from content.
    /// Load-bearing for `ph-no-mask`: a derived label would let user or server copy
    /// containing the token unmask a subtree.
    @Suite("Accessibility token carriers", .serialized)
    @MainActor
    struct PostHogAccessibilityTokenCarrierTest {
        /// Overrides the getter the way RCTView and UILabel do.
        private final class OverridingLabelView: UIView {
            override var accessibilityLabel: String? {
                get { "ph-no-mask" }
                set { _ = newValue }
            }
        }

        @Test("An explicitly assigned accessibilityLabel carries the token")
        func explicitLabelIsRead() {
            let view = UIView()
            view.accessibilityLabel = "ph-no-mask"

            #expect(view.isNoMask())
        }

        @Test("A UILabel's text-derived accessibilityLabel does not carry the token")
        func textDerivedLabelIsNotRead() {
            let label = UILabel()
            label.text = "ph-no-mask"

            // UIKit does not populate `accessibilityLabel` from `text` at the property level
            // outside an active accessibility context, so the token never reaches the match.
            #expect(label.accessibilityLabel == nil)
            #expect(label.isNoMask() == false)
        }

        @Test("A subclass override of accessibilityLabel does not carry the token")
        func overriddenLabelIsNotRead() {
            let view = OverridingLabelView()

            #expect(view.accessibilityLabel == "ph-no-mask")
            #expect(view.isNoMask() == false)
        }

        @Test("The same carriers apply to ph-no-capture")
        func noCaptureUsesSameCarriers() {
            let label = UILabel()
            label.text = "ph-no-capture"

            #expect(label.isNoCapture() == false)
        }
    }

    @Suite("Accessibility token scan matches the case-insensitive Foundation search")
    struct AccessibilityTokenScanTest {
        /// The three SDK tokens, plus "ss" and "fi" tokens that the sharp s and ligature fold gate must also cover.
        private static let tokens = ["ph-no-mask", "ph-no-capture", "ph-no-rageclick", "ph-no-pass", "ph-no-fist"]

        /// The exhaustive sweeps take tens of seconds, so they run only on request:
        /// `POSTHOG_TOKEN_SCAN_SWEEP=1 make test`, or `TEST_RUNNER_POSTHOG_TOKEN_SCAN_SWEEP=1` for xcodebuild.
        private static let fullSweep = ProcessInfo.processInfo.environment["POSTHOG_TOKEN_SCAN_SWEEP"] == "1"

        /// The case-insensitive Foundation search whose answers the scan must reproduce.
        private static func reference(_ string: String, _ token: String) -> Bool {
            string.range(of: token, options: .caseInsensitive) != nil
        }

        /// Checks a native Swift string and bridged `NSString`s, which take different storage paths. One built from
        /// UTF-16 units has no contiguous UTF-8 when it isn't ASCII, so it takes the UTF-16 copy.
        private func agrees(_ string: String, _ token: String) -> Bool {
            [string, NSString(string: string) as String, Self.utf16Backed(string)].allSatisfy {
                AccessibilityTokenScan.contains($0, token: token) == Self.reference($0, token)
            }
        }

        private static func utf16Backed(_ string: String) -> String {
            let units = Array(string.utf16)
            return NSString(characters: units, length: units.count) as String
        }

        @Test("a non-ASCII label bridged from UTF-16 units takes the UTF-16 copy and still finds its token")
        func utf16BackedLabel() {
            let label = Self.utf16Backed("Кнопка ph-NO-mask в списке")
            #expect(label.utf8.withContiguousStorageIfAvailable { _ in true } == nil)
            #expect(AccessibilityTokenScan.contains(label, token: "ph-no-mask"))
            #expect(!AccessibilityTokenScan.contains(label, token: "ph-no-capture"))
            #expect(!AccessibilityTokenScan.contains(Self.utf16Backed(""), token: "ph-no-mask"))
        }

        private func mismatches(inserting values: some Sequence<UInt32>, everyPosition: Bool) -> [String] {
            var mismatches: [String] = []
            for value in values {
                guard let scalar = Unicode.Scalar(value) else { continue }
                let text = String(scalar)
                for token in Self.tokens {
                    let characters = Array(token)
                    var candidates = [token + text, text + token]
                    for index in everyPosition ? Array(characters.indices) : [characters.count / 2] {
                        var copy = characters
                        copy[index] = Character(text)
                        candidates.append(String(copy))
                        candidates.append(String(characters[..<index]) + text + String(characters[index...]))
                    }
                    for candidate in candidates where !agrees(candidate, token) {
                        mismatches.append("U+\(String(value, radix: 16)) in \(candidate.debugDescription)")
                    }
                }
            }
            return mismatches
        }

        @Test("Finds the token at the start, middle and end, in any case and next to non-ASCII text",
              arguments: [
                  "ph-no-mask", "PH-NO-MASK", "Ph-No-MaSk", "ph-no-mask trailing", "xx ph-no-mask yy",
                  "leading ph-no-mask", "caf\u{E9} ph-no-mask", "\u{65E5}\u{672C}\u{8A9E} PH-NO-MASK \u{1F600}",
              ])
        func findsToken(_ string: String) {
            #expect(AccessibilityTokenScan.contains(string, token: "ph-no-mask"))
            #expect(AccessibilityTokenScan.contains(NSString(string: string) as String, token: "ph-no-mask"))
        }

        @Test("Rejects empty, partial and look-alike tokens",
              arguments: [
                  "", "p", "ph-", "ph-no-captur", "PH-NO-CAPTUR", "h-no-capture", "ph\u{2013}no-capture",
                  "ph-no_capture", "ph-no-cap ture", "\u{65E5}\u{672C}\u{8A9E}", "caf\u{E9}",
              ])
        func rejectsNonToken(_ string: String) {
            #expect(!AccessibilityTokenScan.contains(string, token: "ph-no-capture"))
            #expect(!AccessibilityTokenScan.contains(NSString(string: string) as String, token: "ph-no-capture"))
        }

        @Test("Exact, mixed case, embedded, near-miss, non-ASCII, Kelvin, long s, sharp s and empty inputs agree",
              arguments: [
                  "", "ph-no-mask", "PH-NO-MASK", "Ph-No-MaSk", "xx ph-no-mask yy", "label ph-no-capture.",
                  "PH-NO-CAPTURE", "ph-no-rageclick", "PH-NO-RAGECLICK", "ph-no-mas", "ph-no-masks", "ph\u{2013}no-mask",
                  "ph-no_mask", "ph-no-ma sk", "p", "h-no-mask", "caf\u{E9} ph-no-mask", "\u{65E5}\u{672C}\u{8A9E}",
                  "\u{1F600} ph-no-capture \u{1F600}", "ph-no-mas\u{212A}", "ph-no-rageclic\u{212A}",
                  "PH-NO-MA\u{17F}K", "ph-no-ma\u{17F}k", "ph-no-mask\u{301}", "ph-no-mas\u{212A}\u{301}",
                  "\u{130}ph-no-mask", "ph-no-rageclick\u{131}", "\u{FB01}ph-no-capture", "ph-no-capt\u{17F}",
                  "ph-no-captu\u{212A}", "e\u{301}ph-no-mask", "ph-no-m\u{200B}ask", "ph-no-pa\u{1E9E}",
                  "PH-NO-PA\u{DF}", "ph-no-\u{FB01}st", "Stra\u{DF}e",
              ])
        func fixedCasesAgree(_ string: String) {
            for token in Self.tokens {
                #expect(agrees(string, token), "\(string.debugDescription) vs \(token)")
            }
        }

        @Test("Fold-gate scalars and combining marks agree in and around every token")
        func gateScalarsAndCombiningMarksAgree() {
            let gate = (UInt32(0x80) ... 0xFFFF).filter(AccessibilityTokenScan.foldsToASCII)
            let mismatches = mismatches(inserting: gate + Array(0x300 ... 0x36F), everyPosition: false)
            #expect(mismatches.isEmpty, "\(mismatches.prefix(10))")
        }

        @Test("The fold gate is every scalar with an ASCII case mapping, plus the capital sharp s")
        func foldGateMatchesCaseMappings() {
            let mapped = (UInt32(0x80) ... 0xFFFF).compactMap(Unicode.Scalar.init).filter { scalar in
                let properties = scalar.properties
                return [properties.lowercaseMapping, properties.uppercaseMapping, properties.titlecaseMapping]
                    .contains { $0.unicodeScalars.contains(where: \.isASCII) }
            }
            let gate = Set((UInt32(0x80) ... 0x10FFFF).filter(AccessibilityTokenScan.foldsToASCII))
            #expect(gate == Set(mapped.map(\.value)).union([0x1E9E]))
        }

        @Test("Every BMP scalar substituted into, inserted into or added around a token agrees",
              .enabled(if: fullSweep))
        func bmpScalarsAgree() {
            let mismatches = mismatches(inserting: UInt32(0x80) ... 0xFFFF, everyPosition: true)
            #expect(mismatches.isEmpty, "\(mismatches.prefix(10))")
        }

        @Test("Every scalar above the BMP agrees, with no ASCII case mapping", .enabled(if: fullSweep))
        func scalarsAboveBMPAgree() {
            let mismatches = mismatches(inserting: UInt32(0x10000) ... 0x10FFFF, everyPosition: false)
            #expect(mismatches.isEmpty, "\(mismatches.prefix(10))")
            let mapped = (UInt32(0x10000) ... 0x10FFFF).compactMap(Unicode.Scalar.init).filter { scalar in
                let properties = scalar.properties
                return [properties.lowercaseMapping, properties.uppercaseMapping, properties.titlecaseMapping]
                    .contains { $0.unicodeScalars.contains(where: \.isASCII) }
            }
            #expect(mapped.isEmpty)
        }

        @Test("The fused masking-token scan answers as the per-token scan, on random and fold-case strings")
        func maskingTokensAgreeWithPerTokenScan() {
            let fixed = [
                "", "PH-NO-MASK", "ph-no-maskph-no-capture", "PH-NO-CAPTUREph-no-mask", "ph-no-ph-no-mask", "ph-no-captur",
                "ph-no-ma\u{301}sk", "ph-no-\u{301}capture", "ph-no-mask\u{301}", "ph\u{301}-no-capture", "ph-no-ma\u{17F}k",
                "PH-NO-MA\u{17F}K", "ph-no-mas\u{212A}", "ph-no-captu\u{212A}e", "ph-no-capture\u{DF}", "\u{DF} ph-no-mask",
                "Stra\u{DF}e ph-no-capture", "\u{130}ph-no-mask", "ph-no-capture\u{131}", "\u{FB01}ph-no-capture",
                "\u{65E5}\u{672C} PH-NO-MASK \u{1F600}", "caf\u{E9} ph-no-capture",
            ]
            let pieces = [
                "ph-no-", "PH-NO-", "Ph-No-", "mask", "MASK", "capture", "CaPtUrE", "ph-no-mask", "ph-no-capture", "ph-no-maskph-no-capture",
                "ph", "-", "no", "-no-", "ma", "sk", "capt", "ure", "x", " ", ".", "\u{301}", "\u{308}", "\u{DF}", "\u{1E9E}", "\u{17F}",
                "\u{212A}", "\u{130}", "\u{131}", "\u{FB01}", "\u{FB06}", "\u{E9}", "e\u{301}", "\u{65E5}", "\u{1F600}", "\u{200B}",
            ]
            var random = SplitMix64(seed: 0x5048_4E4F)
            let generated = (0 ..< 20000).map { _ in
                (0 ..< Int(random.next() % 9)).map { _ in pieces[Int(random.next() % UInt64(pieces.count))] }.joined()
            }
            var mismatches: [String] = []
            for string in fixed + generated {
                for candidate in [string, NSString(string: string) as String] {
                    let expected = AccessibilityTokenScan.MaskingTokens(
                        noMask: AccessibilityTokenScan.contains(candidate, token: "ph-no-mask"),
                        noCapture: AccessibilityTokenScan.contains(candidate, token: "ph-no-capture")
                    )
                    if AccessibilityTokenScan.maskingTokens(in: candidate) != expected { mismatches.append(candidate.debugDescription) }
                }
            }
            #expect(mismatches.isEmpty, "\(mismatches.prefix(10))")
            #expect(generated.contains { $0.lowercased().contains("ph-no-mask") } && generated.contains { $0.lowercased().contains("ph-no-capture") })
        }

        @Test("A view's noMaskAndNoCapture answers as isNoMask and isNoCapture")
        @MainActor
        func viewMarksAgree() {
            let carriers: [(String?, String?)] = [
                (nil, nil), ("", ""), ("PH-NO-MASK", nil), (nil, "x ph-no-mask"), ("ph-no-capture", "ph-no-mask"),
                ("ph-no-maskph-no-capture", nil), ("ph-no-mas\u{212A}", "ph-no-captur\u{212A}"), ("Stra\u{DF}e", "\u{65E5} ph-no-capture"),
            ]
            for (identifier, label) in carriers {
                for flagged in [false, true] {
                    let view = UIView()
                    view.accessibilityIdentifier = identifier
                    view.accessibilityLabel = label
                    if flagged { view.setPostHogNoMask(true, owner: view) }
                    let marks = view.noMaskAndNoCapture()
                    #expect(marks.noMask == view.isNoMask() && marks.noCapture == view.isNoCapture(),
                            "\(String(describing: identifier)) / \(String(describing: label)) / \(flagged)")
                }
            }
        }

        @Test("Views agree for identifier, label, nil and empty carriers")
        @MainActor
        func viewCarriersAgree() {
            let carriers: [(String?, String?)] = [
                (nil, nil), ("", ""), ("PH-NO-MASK", nil), (nil, "x ph-no-mask"),
                ("ph-no-mas\u{212A}", "ph-no-rageclic\u{212A}"), ("\u{65E5}\u{672C}", "ph-no-capture"),
                ("ph\u{2013}no-mask", "ph-no-mas"), ("Stra\u{DF}e", "\u{65E5}\u{672C} ph-no-mask"),
            ]
            for (identifier, label) in carriers {
                let view = UIView()
                view.accessibilityIdentifier = identifier
                view.accessibilityLabel = label
                func expected(_ token: String) -> Bool {
                    [identifier, label].contains { $0.map { Self.reference($0, token) } ?? false }
                }
                let actual = (view.isNoMask(), view.isNoCapture(), view.isNoRageClick())
                #expect(actual == (expected("ph-no-mask"), expected("ph-no-capture"), expected("ph-no-rageclick")),
                        "\(String(describing: identifier)) / \(String(describing: label))")
            }
        }
    }

    /// A seeded generator, so a failing random case reproduces.
    private struct SplitMix64: RandomNumberGenerator {
        var seed: UInt64

        mutating func next() -> UInt64 {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var value = seed
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

#endif
