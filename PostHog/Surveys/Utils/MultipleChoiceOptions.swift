//
//  MultipleChoiceOptions.swift
//  PostHog
//
//  Created by Ioannis Josephides on 11/03/2025.
//

#if os(iOS) && (!SWIFT_PACKAGE || Surveys)
    import SwiftUI

    struct MultipleChoiceOptions: View {
        @Environment(\.surveyAppearance) private var appearance
        @Environment(\.colorScheme) private var colorScheme

        let allowsMultipleSelection: Bool
        let hasOpenChoiceQuestion: Bool
        let options: [String]
        @State private var displayOrder: [Int]

        // Selection is keyed by choice index, not label text, so an in-place content swap
        // (e.g. re-translating the survey) keeps the same options selected and the caller reads
        // the current-language label at submit time.
        @Binding var selectedOptions: Set<Int>
        @Binding var openChoiceInput: String
        @State private var textFieldRect: CGRect = .zero
        @FocusState private var isTextFieldFocused: Bool

        init(
            allowsMultipleSelection: Bool,
            hasOpenChoiceQuestion: Bool,
            options: [String],
            selectedOptions: Binding<Set<Int>>,
            openChoiceInput: Binding<String>,
            shuffleOptions: Bool = false
        ) {
            self.allowsMultipleSelection = allowsMultipleSelection
            self.hasOpenChoiceQuestion = hasOpenChoiceQuestion
            self.options = options
            _selectedOptions = selectedOptions
            _openChoiceInput = openChoiceInput
            _displayOrder = State(initialValue: surveyChoiceOrder(options: options, hasOpenChoice: hasOpenChoiceQuestion, shuffleOptions: shuffleOptions))
        }

        private var inputTextColor: Color {
            appearance.effectiveInputTextColor(in: colorScheme)
        }

        var body: some View {
            VStack {
                ForEach(updatedSurveyChoiceOrder(displayOrder, optionCount: options.count, hasOpenChoice: hasOpenChoiceQuestion), id: \.self) { index in
                    let option = options[index]
                    let isSelected = isSelected(index)

                    Button {
                        withAnimation(.linear(duration: 0.15)) {
                            setSelected(!isSelected, index: index)
                        }
                    } label: {
                        if isOpenChoice(index) {
                            VStack(alignment: .leading) {
                                Text("\(option):")
                                    .multilineTextAlignment(.leading)
                                // Invisible text for calculating TextField placement
                                Text("text-field-placeholder")
                                    .opacity(0)
                                    .frame(maxWidth: .infinity)
                                    .multilineTextAlignment(.leading)
                                    .readFrame(in: .named("SurveyButton")) { frame in
                                        textFieldRect = frame
                                    }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .modifier(SurveyOptionStyle(isChecked: isSelected, textColor: inputTextColor))
                            .coordinateSpace(name: "SurveyButton")
                        } else {
                            Text(option)
                                .modifier(SurveyOptionStyle(isChecked: isSelected, textColor: inputTextColor))
                                .multilineTextAlignment(.leading)
                        }
                    }
                    // text field needs to overlay the Button so it can receive touches first when enabled
                    .overlay(openChoiceField(index), alignment: .topLeading)
                }
            }
            .onChange(of: options.count) { count in
                selectedOptions = updatedSurveyChoiceSelection(selectedOptions, previousCount: displayOrder.count, optionCount: count, hasOpenChoice: hasOpenChoiceQuestion)
                displayOrder = updatedSurveyChoiceOrder(displayOrder, optionCount: count, hasOpenChoice: hasOpenChoiceQuestion)
            }
        }

        private func isOpenChoice(_ index: Int) -> Bool {
            hasOpenChoiceQuestion && index == options.count - 1
        }

        private func isSelected(_ index: Int) -> Bool {
            selectedOptions.contains(index)
        }

        private func setSelected(_ selected: Bool, index: Int) {
            if selected {
                if allowsMultipleSelection {
                    selectedOptions.insert(index)
                } else {
                    selectedOptions = [index]
                }

                let isOpenChoice = self.isOpenChoice(index)
                // requires a small delay since textfield is enabled/disabled based on `selectedOptions` state update
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    isTextFieldFocused = isOpenChoice
                }
            } else {
                selectedOptions.remove(index)
            }
        }

        @ViewBuilder
        private func openChoiceField(_ index: Int) -> some View {
            if isOpenChoice(index) {
                TextField("", text: $openChoiceInput)
                    .focused($isTextFieldFocused)
                    .foregroundColor(isSelected(index) ? inputTextColor : inputTextColor.opacity(0.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(maxWidth: textFieldRect.size.width)
                    .disabled(!isSelected(index))
                    .offset(
                        x: textFieldRect.origin.x,
                        y: textFieldRect.origin.y
                    )
            }
        }
    }

    private struct SurveyOptionStyle: ViewModifier {
        let isChecked: Bool
        let textColor: Color

        func body(content: Content) -> some View {
            HStack(alignment: .center, spacing: 8) {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .surveyFont(.body, bold: isChecked)
                    .animation(.linear(duration: 0.15), value: isChecked)

                if isChecked {
                    CheckIcon()
                        .frame(width: 16, height: 12)
                }
            }
            .contentShape(Rectangle())
            .padding(10)
            .frame(minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(isChecked ? textColor : textColor.opacity(0.5), lineWidth: 1)
            )
            .foregroundColor(isChecked ? textColor : textColor.opacity(0.5))
            .contentShape(Rectangle())
        }
    }

    #if DEBUG
        @available(iOS 18.0, *)
        private struct TestView: View {
            @State var selectedOptions: Set<Int> = []
            @State var openChoiceInput = ""

            var body: some View {
                MultipleChoiceOptions(
                    allowsMultipleSelection: true,
                    hasOpenChoiceQuestion: true,
                    options: [
                        "Tutorials",
                        "Customer case studies",
                        "Product announcements",
                        "Other",
                    ],
                    selectedOptions: $selectedOptions,
                    openChoiceInput: $openChoiceInput
                )
                .colorScheme(.dark)
                .padding()
            }
        }

        @available(iOS 18.0, *)
        #Preview {
            TestView()
        }
    #endif
#endif

func surveyChoiceOrder(options: [String], hasOpenChoice: Bool, shuffleOptions: Bool) -> [Int] {
    let indices = Array(options.indices)
    guard shuffleOptions else { return indices }
    let regular = hasOpenChoice ? Array(indices.dropLast()) : indices
    var shuffled = regular.shuffled()
    // Match web: avoid the original display order when the random shuffle leaves it unchanged.
    if shuffled.map({ options[$0] }) == regular.map({ options[$0] }) { shuffled.reverse() }
    if hasOpenChoice, !options.isEmpty { shuffled.append(options.count - 1) }
    return shuffled
}

// Reconcile a live translation without randomizing options the person is already answering.
func updatedSurveyChoiceOrder(_ order: [Int], optionCount: Int, hasOpenChoice: Bool) -> [Int] {
    let regularCount = max(0, optionCount - (hasOpenChoice ? 1 : 0))
    let previousRegular = hasOpenChoice ? Array(order.dropLast()) : order
    let retained = previousRegular.filter { $0 < regularCount }
    let added = (0 ..< regularCount).filter { !retained.contains($0) }
    return retained + added + (hasOpenChoice && optionCount > 0 ? [optionCount - 1] : [])
}

func updatedSurveyChoiceSelection(_ selected: Set<Int>, previousCount: Int, optionCount: Int, hasOpenChoice: Bool) -> Set<Int> {
    let regularCount = max(0, optionCount - (hasOpenChoice ? 1 : 0))
    return Set(selected.compactMap { index in
        if hasOpenChoice, index == previousCount - 1 {
            return optionCount > 0 ? optionCount - 1 : nil
        }
        return index < regularCount ? index : nil
    })
}
