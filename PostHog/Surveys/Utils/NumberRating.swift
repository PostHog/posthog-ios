//
//  NumberRating.swift
//  PostHog
//
//  Created by Ioannis Josephides on 11/03/2025.
//

#if os(iOS) && (!SWIFT_PACKAGE || Surveys)
    import SwiftUI

    struct NumberRating: View {
        @Environment(\.surveyAppearance) private var appearance
        @Environment(\.colorScheme) private var colorScheme

        @Binding var selectedValue: Int?
        let scale: PostHogSurveyRatingScale
        let lowerBoundLabel: String
        let upperBoundLabel: String

        var body: some View {
            VStack {
                SegmentedControl(
                    range: scale.range,
                    height: 45,
                    selectedValue: $selectedValue
                ) { value, selected in
                    Text("\(value)")
                        .surveyFont(.body, bold: true)
                        .foregroundColor(
                            foregroundTextColor(selected: selected)
                        )
                } separatorView: { value, _ in
                    if value != scale.range.upperBound {
                        EdgeBorder(lineWidth: 1, edges: [.trailing])
                            .foregroundStyle(appearance.borderColor)
                    }
                } indicatorView: { size in
                    Rectangle()
                        .fill(ratingButtonActiveColor)
                        .frame(height: size.height)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .background(ratingButtonColor)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(appearance.borderColor, lineWidth: 2)
                )
                if !lowerBoundLabel.isEmpty || !upperBoundLabel.isEmpty {
                    HStack {
                        Text(lowerBoundLabel)
                            .surveyFont(.callout)
                            .foregroundColor(appearance.descriptionTextColor)
                            .frame(alignment: .leading)
                        Spacer()
                        Text(upperBoundLabel)
                            .surveyFont(.callout)
                            .foregroundColor(appearance.descriptionTextColor)
                            .frame(alignment: .trailing)
                    }
                }
            }

            .padding(2)
        }

        private func foregroundTextColor(selected: Bool) -> Color {
            // The number sits on a rectangle filled with the active color, so contrast against it.
            selected ? ratingButtonActiveColor.getContrastingTextColor(in: colorScheme) : inputTextColor.opacity(0.5)
        }

        private var ratingButtonColor: Color {
            appearance.ratingButtonColor ?? Color(uiColor: .secondarySystemBackground)
        }

        private var ratingButtonActiveColor: Color {
            appearance.ratingButtonActiveColor ?? .black
        }

        private var inputTextColor: Color {
            appearance.effectiveInputTextColor(in: colorScheme)
        }
    }

    #if DEBUG
        @available(iOS 18.0, *)
        private struct TestView: View {
            @State var selectedValue: Int?

            var body: some View {
                NavigationView {
                    VStack(spacing: 15) {
                        NumberRating(
                            selectedValue: $selectedValue,
                            scale: .tenPoint,
                            lowerBoundLabel: "Unlikely",
                            upperBoundLabel: "Very Likely"
                        )
                    }
                    .padding()
                }
                .navigationBarTitle(Text("Number Rating"))
                .environment(\.colorScheme, .light)
            }
        }

        @available(iOS 18.0, *)
        #Preview {
            TestView()
        }
    #endif
#endif
