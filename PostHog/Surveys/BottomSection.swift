//
//  BottomSection.swift
//  PostHog
//
//  Created by Ioannis Josephides on 18/03/2025.
//

#if os(iOS) && (!SWIFT_PACKAGE || Surveys)
    import SwiftUI

    struct BottomSection: View {
        let label: String
        var isSubmitEnabled: Bool = true
        var onSkip: (() -> Void)?
        let action: () -> Void

        var body: some View {
            VStack(spacing: 8) {
                Button(label, action: action)
                    .buttonStyle(SurveyButtonStyle())
                    .accessibilityIdentifier("posthog.survey.primary-action")
                    .disabled(!isSubmitEnabled)

                if let onSkip {
                    SkipSection(action: onSkip)
                }
            }
            .padding(.bottom, 16)
        }
    }

    struct SkipSection: View {
        @Environment(\.surveyAppearance) private var appearance

        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Text(appearance.skipButtonText).underline()
            }
            .buttonStyle(SurveySkipButtonStyle())
            .accessibilityIdentifier("posthog.survey.skip-action")
        }
    }

#endif
