#if !SWIFT_PACKAGE || Surveys
    #if os(iOS)
        @testable import PostHog
        import SwiftUI
        import Testing

        @Suite("Survey contrasting text color")
        struct SurveyContrastingTextColorTests {
            private let background = Color(uiColor: .tertiarySystemBackground)

            @Test("Dynamic background resolves against the given scheme")
            func dynamicColor() {
                #expect(background.getContrastingTextColor(in: .light) == .black)
                #expect(background.getContrastingTextColor(in: .dark) == .white)
            }

            @Test("Ignores the device style when the scheme is given")
            func ignoresCurrentTraits() {
                var result: Color?
                UITraitCollection(userInterfaceStyle: .dark).performAsCurrent {
                    result = background.getContrastingTextColor(in: .light)
                }
                #expect(result == .black)
            }

            @Test("Static colors are unaffected by the scheme", arguments: [
                (Color.white, Color.black, ColorScheme.light),
                (Color.white, Color.black, ColorScheme.dark),
                (Color.black, Color.white, ColorScheme.light),
                (Color.black, Color.white, ColorScheme.dark),
            ])
            func staticColor(color: Color, expected: Color, scheme: ColorScheme) {
                #expect(color.getContrastingTextColor(in: scheme) == expected)
            }
        }
    #endif
#endif
