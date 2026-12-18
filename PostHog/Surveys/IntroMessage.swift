//
//  IntroMessage.swift
//  PostHog
//
//  Created by PostHog Code on 2026-08-06.
//

#if os(iOS) && (!SWIFT_PACKAGE || Surveys)
    import SwiftUI

    /// Optional intro screen shown before the first question — the leading mirror of the
    /// trailing `ConfirmationMessage`. Advancing records no response and sends no survey event.
    struct IntroMessage: View {
        @Environment(\.surveyAppearance) private var appearance
        @Environment(\.colorScheme) private var colorScheme

        let onStart: () -> Void

        var body: some View {
            VStack(spacing: 16) {
                if !appearance.introScreenHeader.isEmpty {
                    Text(appearance.introScreenHeader)
                        .surveyFont(.body, bold: true)
                        .foregroundStyle(foregroundTextColor)
                }
                if let description = appearance.introScreenDescription, appearance.introScreenDescriptionContentType == .text {
                    Text(description)
                        .surveyFont(.body)
                        .foregroundStyle(foregroundTextColor)
                }

                BottomSection(label: appearance.introScreenButtonText, action: onStart)
                    .padding(.top, 20)
            }
        }

        private var foregroundTextColor: Color {
            appearance.textColor ?? appearance.backgroundColor.getContrastingTextColor(in: colorScheme)
        }
    }

    #Preview {
        IntroMessage {}
    }
#endif
