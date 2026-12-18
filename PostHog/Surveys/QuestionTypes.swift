//
//  QuestionTypes.swift
//  PostHog
//
//  Created by Ioannis Josephides on 13/03/2025.
//

#if os(iOS) && (!SWIFT_PACKAGE || Surveys)
    import SwiftUI

    struct OpenTextQuestionView: View {
        @Environment(\.surveyAppearance) private var appearance
        @Environment(\.colorScheme) private var colorScheme

        let question: PostHogDisplayOpenQuestion
        let onNextQuestion: (String?) -> Void

        @State private var text: String = ""

        var body: some View {
            VStack(spacing: 16) {
                QuestionHeader(
                    question: question.question,
                    description: question.questionDescription,
                    contentType: question.questionDescriptionContentType
                )

                textEditorView
                    .frame(height: 80)
                    .foregroundColor(inputTextColor)
                    .overlay(
                        Group {
                            if text.isEmpty, let placeholder = appearance.placeholder, !placeholder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(placeholder)
                                    .foregroundColor(inputTextColor.opacity(0.5))
                                    .offset(x: 5, y: 8)
                            }
                        },
                        alignment: .topLeading
                    )
                    .padding(8)
                    .tint(inputTextColor)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(inputBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(appearance.borderColor, lineWidth: 1)
                    )

                BottomSection(
                    label: question.buttonText ?? appearance.submitButtonText,
                    isSubmitEnabled: canSubmit,
                    onSkip: question.isOptional ? { onNextQuestion(nil) } : nil
                ) {
                    let resp = text.trimmingCharacters(in: .whitespaces)
                    onNextQuestion(resp.isEmpty ? nil : text)
                }
            }
        }

        private var canSubmit: Bool {
            if question.isOptional { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return !text.isEmpty
        }

        private var inputBackground: Color {
            appearance.effectiveInputBackground
        }

        private var inputTextColor: Color {
            appearance.effectiveInputTextColor(in: colorScheme)
        }

        @ViewBuilder
        private var textEditorView: some View {
            if #available(iOS 16.0, *) {
                TextEditor(text: $text)
                    .scrollContentBackground(.hidden)
            } else {
                TextEditor(text: $text)
            }
        }
    }

    struct LinkQuestionView: View {
        @Environment(\.surveyAppearance) private var appearance

        let question: PostHogDisplayLinkQuestion
        let onNextQuestion: (Bool) -> Void

        var body: some View {
            VStack(spacing: 16) {
                QuestionHeader(
                    question: question.question,
                    description: question.questionDescription,
                    contentType: question.questionDescriptionContentType
                )

                BottomSection(label: question.buttonText ?? appearance.submitButtonText) {
                    onNextQuestion(true)
                    if let link, UIApplication.shared.canOpenURL(link) {
                        UIApplication.shared.open(link)
                    }
                }
            }
        }

        private var link: URL? {
            if let link = question.link {
                return URL(string: link)
            }
            return nil
        }
    }

    struct RatingQuestionView: View {
        @Environment(\.surveyAppearance) private var appearance

        let question: PostHogDisplayRatingQuestion
        let onNextQuestion: (Int?) -> Void
        @State var rating: Int?

        var body: some View {
            VStack(spacing: 16) {
                QuestionHeader(
                    question: question.question,
                    description: question.questionDescription,
                    contentType: question.questionDescriptionContentType
                )

                if question.ratingType == .emoji {
                    EmojiRating(
                        selectedValue: selection,
                        scale: scale,
                        lowerBoundLabel: question.lowerBoundLabel,
                        upperBoundLabel: question.upperBoundLabel
                    )
                } else {
                    NumberRating(
                        selectedValue: selection,
                        scale: scale,
                        lowerBoundLabel: question.lowerBoundLabel,
                        upperBoundLabel: question.upperBoundLabel
                    )
                }

                if !question.skipSubmitButton {
                    BottomSection(
                        label: question.buttonText ?? appearance.submitButtonText,
                        isSubmitEnabled: canSubmit,
                        onSkip: question.isOptional ? { onNextQuestion(nil) } : nil
                    ) {
                        onNextQuestion(rating)
                    }
                } else if question.isOptional {
                    SkipSection { onNextQuestion(nil) }
                        .padding(.bottom, 16)
                }
            }
        }

        var selection: Binding<Int?> {
            Binding(get: { rating }, set: { value in
                rating = value
                if question.skipSubmitButton, let value {
                    onNextQuestion(value)
                }
            })
        }

        private var canSubmit: Bool {
            rating != nil
        }

        private var scale: PostHogSurveyRatingScale {
            PostHogSurveyRatingScale(range: question.scaleLowerBound ... question.scaleUpperBound)
        }
    }

    struct SingleChoiceQuestionView: View {
        @Environment(\.surveyAppearance) private var appearance

        let question: PostHogDisplayChoiceQuestion
        let onNextQuestion: (String?) -> Void

        @State private var selectedChoices: Set<Int> = []
        @State private var openChoiceInput: String = ""

        var body: some View {
            VStack(spacing: 16) {
                QuestionHeader(
                    question: question.question,
                    description: question.questionDescription,
                    contentType: question.questionDescriptionContentType
                )

                MultipleChoiceOptions(
                    allowsMultipleSelection: false,
                    hasOpenChoiceQuestion: question.hasOpenChoice,
                    options: question.choices,
                    selectedOptions: selection,
                    openChoiceInput: $openChoiceInput,
                    shuffleOptions: question.shuffleOptions
                )

                if !question.shouldAutoSubmit {
                    BottomSection(
                        label: question.buttonText ?? appearance.submitButtonText,
                        isSubmitEnabled: canSubmit,
                        onSkip: question.isOptional ? { onNextQuestion(nil) } : nil
                    ) {
                        onNextQuestion(response)
                    }
                } else if question.isOptional {
                    SkipSection { onNextQuestion(nil) }
                        .padding(.bottom, 16)
                }
            }
        }

        var selection: Binding<Set<Int>> {
            Binding(get: { selectedChoices }, set: { value in
                selectedChoices = value
                if question.shouldAutoSubmit, let response = response(for: value) {
                    onNextQuestion(response)
                }
            })
        }

        private var response: String? {
            response(for: selectedChoices)
        }

        private func response(for selectedChoices: Set<Int>) -> String? {
            guard let index = selectedChoices.first, question.choices.indices.contains(index) else { return nil }
            if index == openChoiceIndex(for: question) {
                return openChoiceInput.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return question.choices[index]
        }

        private var canSubmit: Bool {
            selectedChoices.count == 1 && (hasOpenChoiceSelected ? !openChoiceInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : true)
        }

        private var hasOpenChoiceSelected: Bool {
            isOpenChoiceSelected(in: selectedChoices, for: question)
        }
    }

    struct MultipleChoiceQuestionView: View {
        @Environment(\.surveyAppearance) private var appearance

        let question: PostHogDisplayChoiceQuestion
        let onNextQuestion: ([String]?) -> Void

        @State private var selectedChoices: Set<Int> = []
        @State private var openChoiceInput: String = ""

        var body: some View {
            VStack(spacing: 16) {
                QuestionHeader(
                    question: question.question,
                    description: question.questionDescription,
                    contentType: question.questionDescriptionContentType
                )

                MultipleChoiceOptions(
                    allowsMultipleSelection: true,
                    hasOpenChoiceQuestion: question.hasOpenChoice,
                    options: question.choices,
                    selectedOptions: $selectedChoices,
                    openChoiceInput: $openChoiceInput,
                    shuffleOptions: question.shuffleOptions
                )

                BottomSection(
                    label: question.buttonText ?? appearance.submitButtonText,
                    isSubmitEnabled: canSubmit,
                    onSkip: question.isOptional ? { onNextQuestion(nil) } : nil
                ) {
                    onNextQuestion(response)
                }
            }
        }

        private var response: [String]? {
            let openIndex = openChoiceIndex(for: question)
            let resp = selectedChoices.sorted().compactMap { index -> String? in
                guard index < question.choices.count else { return nil }
                return index == openIndex ? openChoiceInput.trimmingCharacters(in: .whitespacesAndNewlines) : question.choices[index]
            }
            return resp.isEmpty ? nil : resp
        }

        private var canSubmit: Bool {
            !selectedChoices.isEmpty && (hasOpenChoiceSelected ? !openChoiceInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : true)
        }

        private var hasOpenChoiceSelected: Bool {
            isOpenChoiceSelected(in: selectedChoices, for: question)
        }
    }

    private func openChoiceIndex(for question: PostHogDisplayChoiceQuestion) -> Int? {
        guard question.hasOpenChoice == true else { return nil }
        return question.choices.count - 1
    }

    private func isOpenChoiceSelected(in selectedChoices: Set<Int>, for question: PostHogDisplayChoiceQuestion) -> Bool {
        guard let openIndex = openChoiceIndex(for: question) else { return false }
        return selectedChoices.contains(openIndex)
    }
#endif
