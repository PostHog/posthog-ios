//
//  SurveySheet.swift
//  PostHog
//
//  Created by Ioannis Josephides on 12/03/2025.
//

#if os(iOS) && (!SWIFT_PACKAGE || Surveys)

    import SwiftUI

    struct SurveySheet: View {
        // Observed so the sheet re-renders when the displayed survey is updated in place
        // (e.g. re-translated after a language change), not just when questions advance.
        @ObservedObject var displayManager: SurveyDisplayController
        // The `.sheet(item:)` snapshot: keeps content rendered while the sheet animates out
        // after dismissal clears `displayedSurvey`.
        let fallbackSurvey: PostHogDisplaySurvey
        /// Bottom-center surveys use the system sheet. Other `appearance.position` values use a card.
        var presentsAsSheet: Bool = true
        var maximumCardContentHeight: CGFloat = .infinity

        @State private var sheetHeight: CGFloat = .zero

        private var survey: PostHogDisplaySurvey {
            displayManager.displayedSurvey ?? fallbackSurvey
        }

        var body: some View {
            Group {
                if presentsAsSheet {
                    surveyContent(for: survey)
                        .id(displayManager.currentQuestionIndex)
                        .animation(.linear(duration: 0.25), value: displayManager.currentQuestionIndex)
                        .readFrame(in: .named("survey-scroll-view")) { frame in
                            sheetHeight = frame.height
                        }
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                SurveyDismissButton(action: displayManager.dismissSurvey)
                            }
                        }
                        .surveyBottomSheet(height: sheetHeight)
                } else {
                    cardContent
                }
            }
            // Default for text without an explicit survey font, such as inputs, placeholders and rating labels.
            .font(appearance.font(.body))
            .environment(\.surveyAppearance, appearance)
        }

        private var cardContent: some View {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    SurveyDismissButton(action: displayManager.dismissSurvey)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                ScrollView {
                    surveyContent(for: survey)
                        .id(displayManager.currentQuestionIndex)
                        .animation(.linear(duration: 0.25), value: displayManager.currentQuestionIndex)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                        .readFrame { frame in
                            sheetHeight = frame.height
                        }
                }
                .frame(height: min(sheetHeight, maximumCardContentHeight))
            }
            .background(appearance.backgroundColor)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }

        @ViewBuilder
        private func surveyContent(for survey: PostHogDisplaySurvey) -> some View {
            if displayManager.isSurveyCompleted, appearance.displayThankYouMessage {
                ConfirmationMessage(onClose: displayManager.dismissSurvey)
            } else if displayManager.showingIntroScreen {
                IntroMessage(onStart: displayManager.dismissIntroScreen)
            } else if let currentQuestion = currentQuestion(in: survey) {
                switch currentQuestion {
                case let currentQuestion as PostHogDisplayOpenQuestion:
                    OpenTextQuestionView(question: currentQuestion) { resp in
                        displayManager.onNextQuestion(index: displayManager.currentQuestionIndex, response: .openEnded(resp))
                    }
                case let currentQuestion as PostHogDisplayLinkQuestion:
                    LinkQuestionView(question: currentQuestion) { resp in
                        displayManager.onNextQuestion(index: displayManager.currentQuestionIndex, response: .link(resp))
                    }
                case let currentQuestion as PostHogDisplayRatingQuestion:
                    RatingQuestionView(question: currentQuestion) { resp in
                        displayManager.onNextQuestion(index: displayManager.currentQuestionIndex, response: .rating(resp))
                    }
                    .id(currentQuestion.id)
                case let currentQuestion as PostHogDisplayChoiceQuestion:
                    if currentQuestion.isMultipleChoice {
                        MultipleChoiceQuestionView(question: currentQuestion) { resp in
                            displayManager.onNextQuestion(index: displayManager.currentQuestionIndex, response: .multipleChoice(resp))
                        }
                    } else {
                        SingleChoiceQuestionView(question: currentQuestion) { resp in
                            displayManager.onNextQuestion(index: displayManager.currentQuestionIndex, response: .singleChoice(resp))
                        }
                        .id(currentQuestion.id)
                    }
                default:
                    EmptyView()
                }
            }
        }

        private func currentQuestion(in survey: PostHogDisplaySurvey) -> PostHogDisplaySurveyQuestion? {
            guard displayManager.currentQuestionIndex <= survey.questions.count - 1 else {
                return nil
            }
            return survey.questions[displayManager.currentQuestionIndex]
        }

        private var appearance: SwiftUISurveyAppearance {
            .getAppearanceWithDefaults(survey.appearance)
        }
    }

    private struct SurveyDismissButton: View {
        @Environment(\.surveyAppearance) private var appearance
        @Environment(\.colorScheme) private var colorScheme
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Image(systemName: "xmark")
                    .font(.body)
                    .foregroundColor(appearance.textColor ?? appearance.backgroundColor.getContrastingTextColor(in: colorScheme))
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("posthog.survey.dismiss")
        }
    }

    extension View {
        func surveyBottomSheet(height: CGFloat) -> some View {
            modifier(
                SurveyBottomSheetWithWithDetents(height: height)
            )
        }
    }

    private struct SurveyBottomSheetWithWithDetents: ViewModifier {
        @Environment(\.surveyAppearance) private var appearance

        @State private var sheetHeight: CGFloat = .zero
        @State private var safeAreaInsetsTop: CGFloat = .zero

        let height: CGFloat

        func body(content: Content) -> some View {
            NavigationView {
                scrolledContent(with: content)
                    .background(appearance.backgroundColor)
                    .navigationBarTitleDisplayMode(.inline)
                    .readSafeAreaInsets { insets in
                        DispatchQueue.main.async {
                            if safeAreaInsetsTop == .zero {
                                safeAreaInsetsTop = insets.top
                            }
                        }
                    }
            }
            // Keep a single column in regular-width containers, where the default style is a
            // split view that can hide the survey in a collapsed sidebar.
            .navigationViewStyle(.stack)
            .interactiveDismissDisabled()
            .background(
                SurveyPresentationDetentsRepresentable(sheetHeight: adjustedSheetHeight)
            )
        }

        @ViewBuilder
        private func scrolledContent(with content: Content) -> some View {
            if #available(iOS 16.4, *) {
                ScrollView {
                    content
                        .padding(.horizontal, 16)
                }
                .coordinateSpace(name: "survey-scroll-view")
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            } else {
                ScrollView {
                    content
                        .padding(.horizontal, 16)
                }
                .coordinateSpace(name: "survey-scroll-view")
            }
        }

        var adjustedSheetHeight: CGFloat {
            height + safeAreaInsetsTop
        }
    }

    struct SwiftUISurveyAppearance {
        /// PostScript name of the survey font's regular face, or nil to use the system font.
        var fontName: String?
        var backgroundColor: Color
        var submitButtonColor: Color
        var submitButtonText: String
        var submitButtonTextColor: Color
        var skipButtonText: String = "Skip"
        var textColor: Color?
        var descriptionTextColor: Color
        var ratingButtonColor: Color?
        var ratingButtonActiveColor: Color?
        var inputBackground: Color?
        var inputTextColor: Color?
        var displayThankYouMessage: Bool
        var thankYouMessageHeader: String
        var thankYouMessageDescription: String?
        var thankYouMessageDescriptionContentType: PostHogDisplaySurveyTextContentType = .text
        var thankYouMessageCloseButtonText: String
        var displayIntroScreen: Bool = false
        var introScreenHeader: String = ""
        var introScreenDescription: String?
        var introScreenDescriptionContentType: PostHogDisplaySurveyTextContentType = .text
        var introScreenButtonText: String = "Get started"
        var borderColor: Color
        var placeholder: String?
    }

    private struct SurveyAppearanceEnvironmentKey: EnvironmentKey {
        static let defaultValue: SwiftUISurveyAppearance = .getAppearanceWithDefaults()
    }

    extension EnvironmentValues {
        var surveyAppearance: SwiftUISurveyAppearance {
            get { self[SurveyAppearanceEnvironmentKey.self] }
            set { self[SurveyAppearanceEnvironmentKey.self] = newValue }
        }
    }

    extension SwiftUISurveyAppearance {
        static func getAppearanceWithDefaults(_ appearance: PostHogDisplaySurveyAppearance? = nil) -> SwiftUISurveyAppearance {
            SwiftUISurveyAppearance(
                fontName: resolveSurveyFontName(appearance?.fontFamily),
                backgroundColor: colorFrom(css: appearance?.backgroundColor, defaultColor: .tertiarySystemBackground),
                submitButtonColor: colorFrom(css: appearance?.submitButtonColor, defaultColor: .black),
                submitButtonText: appearance?.submitButtonText ?? "Submit",
                submitButtonTextColor: colorFrom(css: appearance?.submitButtonTextColor, defaultColor: .white),
                skipButtonText: appearance?.skipButtonText.nilIfBlank ?? "Skip",
                textColor: colorFrom(css: appearance?.textColor),
                descriptionTextColor: colorFrom(css: appearance?.descriptionTextColor, defaultColor: .secondaryLabel),
                ratingButtonColor: colorFrom(css: appearance?.ratingButtonColor),
                ratingButtonActiveColor: colorFrom(css: appearance?.ratingButtonActiveColor),
                inputBackground: colorFrom(css: appearance?.inputBackground),
                inputTextColor: colorFrom(css: appearance?.inputTextColor),
                displayThankYouMessage: appearance?.displayThankYouMessage ?? true,
                thankYouMessageHeader: appearance?.thankYouMessageHeader ?? "Thank you for your feedback!",
                thankYouMessageDescription: appearance?.thankYouMessageDescription,
                thankYouMessageDescriptionContentType: appearance?.thankYouMessageDescriptionContentType ?? .text,
                thankYouMessageCloseButtonText: appearance?.thankYouMessageCloseButtonText ?? "Close",
                displayIntroScreen: appearance?.displayIntroScreen ?? false,
                introScreenHeader: appearance?.introScreenHeader ?? "",
                introScreenDescription: appearance?.introScreenDescription,
                introScreenDescriptionContentType: appearance?.introScreenDescriptionContentType ?? .text,
                introScreenButtonText: appearance?.introScreenButtonText ?? "Get started",
                borderColor: colorFrom(css: appearance?.borderColor, defaultColor: .systemFill)
            )
        }

        private static func colorFrom(css hex: String?, defaultColor: UIColor) -> Color {
            guard let hex = hex, !hex.isEmpty else { return Color(uiColor: defaultColor) }
            return Color(uiColor: UIColor(hex: hex))
        }

        private static func colorFrom(css hex: String?) -> Color? {
            guard let hex = hex, !hex.isEmpty else { return nil }
            return Color(uiColor: UIColor(hex: hex))
        }

        /// Computed input background color matching JS SDK behavior:
        /// - Use user-provided inputBackground if set
        /// - Otherwise use #f8f8f8 if survey background is white (for slight contrast)
        /// - Otherwise default to white
        var effectiveInputBackground: Color {
            if let userInputBg = inputBackground {
                return userInputBg
            }
            if backgroundColor == Color.white || backgroundColor == Color(uiColor: .tertiarySystemBackground) {
                return Color(uiColor: UIColor(hex: "#f8f8f8"))
            }
            return .white
        }

        /// Computed input text color matching JS SDK behavior:
        /// - Use user-provided inputTextColor if set
        /// - Otherwise auto-contrast from effectiveInputBackground
        func effectiveInputTextColor(in colorScheme: ColorScheme) -> Color {
            inputTextColor ?? effectiveInputBackground.getContrastingTextColor(in: colorScheme)
        }
    }

    @available(iOS 16.0, *)
    extension PresentationDetent {
        /// Same as .large detent but without shrinking the source view
        static let almostLarge = Self.custom(AlmostLarge.self)
    }

    @available(iOS 16.0, *)
    struct AlmostLarge: CustomPresentationDetent {
        static func height(in context: Context) -> CGFloat? {
            context.maxDetentValue - 0.5
        }
    }

    /// Resolves a CSS `font-family` value to the PostScript name of an installed font, or nil to keep the system font.
    func resolveSurveyFontName(_ css: String?) -> String? {
        guard let family = surveyFontFamilyName(css) else { return nil }
        // CSS names a font family ("Arial"), while `UIFont(name:)` is documented for PostScript or full names ("ArialMT").
        // A family descriptor matches by family, but an unknown family resolves to a fallback font, so check the result.
        let font = UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: family]), size: 0)
        return font.familyName.caseInsensitiveCompare(family) == .orderedSame ? font.fontName : nil
    }

    enum SurveyTextStyle {
        case body
        case callout

        fileprivate var systemFont: Font {
            switch self {
            case .body: return .body
            case .callout: return .callout
            }
        }

        fileprivate var textStyle: Font.TextStyle {
            switch self {
            case .body: return .body
            case .callout: return .callout
            }
        }

        /// Size at the default content size category; `Font.custom(_:size:relativeTo:)` scales it with Dynamic Type.
        fileprivate var defaultPointSize: CGFloat {
            let style: UIFont.TextStyle = self == .body ? .body : .callout
            let traits = UITraitCollection(preferredContentSizeCategory: .large)
            return UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize
        }
    }

    extension SwiftUISurveyAppearance {
        func font(_ style: SurveyTextStyle, bold: Bool = false) -> Font {
            let font = fontName.map { Font.custom($0, size: style.defaultPointSize, relativeTo: style.textStyle) }
                ?? style.systemFont
            return bold ? font.bold() : font
        }
    }

    private struct SurveyFontModifier: ViewModifier {
        @Environment(\.surveyAppearance) private var appearance
        let style: SurveyTextStyle
        let bold: Bool

        func body(content: Content) -> some View {
            content.font(appearance.font(style, bold: bold))
        }
    }

    extension View {
        /// Applies the survey's `fontFamily` (or the system font) at the given text style's size and Dynamic Type scaling.
        func surveyFont(_ style: SurveyTextStyle, bold: Bool = false) -> some View {
            modifier(SurveyFontModifier(style: style, bold: bold))
        }
    }

#endif
