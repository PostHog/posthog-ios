import Foundation

#if (os(iOS) || TESTING) && (!SWIFT_PACKAGE || Surveys)
    struct SurveyProgress: Codable {
        var version = 2
        let resetEpoch: String
        let submissionId: String
        let questionOrder: [String]
        var questionIndex = 0
        var responses: [String: StoredSurveyResponse] = [:]
        var questionText: [String: String] = [:]
        var language: String?

        static func questionOrder(for survey: PostHogSurvey) -> [String] {
            survey.questions.map { question in
                let kind: String
                switch question {
                case .open: kind = "open"
                case .link: kind = "link"
                case .rating: kind = "rating"
                case .singleChoice: kind = "single_choice"
                case .multipleChoice: kind = "multiple_choice"
                case .unknown: kind = "unknown"
                }
                return "\(kind):\(question.id)"
            }
        }
    }

    struct StoredSurveyResponse: Codable {
        let type: Int
        let text: String?
        let rating: Int?
        let choices: [String]?
        let clicked: Bool?

        init(_ response: PostHogSurveyResponse) {
            type = response.type.rawValue
            text = response.textValue
            rating = response.ratingValue
            choices = response.selectedOptions
            clicked = response.linkClicked
        }

        var response: PostHogSurveyResponse? {
            switch PostHogSurveyResponseType(rawValue: type) {
            case .openEnded: return .openEnded(text)
            case .rating: return .rating(rating)
            case .singleChoice: return .singleChoice(choices?.first)
            case .multipleChoice: return .multipleChoice(choices)
            case .link: return .link(clicked ?? false)
            case nil: return nil
            }
        }
    }

    final class SurveyProgressStore {
        let storage: PostHogStorage

        init(storage: PostHogStorage) {
            self.storage = storage
        }

        static func key(_ survey: PostHogSurvey) -> String {
            "\(survey.id)/\(survey.currentIteration ?? 0)"
        }

        private static func validProgress(_ json: Any, for survey: PostHogSurvey, generation: String) -> SurveyProgress? {
            guard let data = try? JSONSerialization.data(withJSONObject: json),
                  let progress = try? JSONDecoder().decode(SurveyProgress.self, from: data),
                  progress.version == 2, progress.resetEpoch == generation, !progress.submissionId.isEmpty,
                  survey.questions.indices.contains(progress.questionIndex),
                  progress.questionOrder == SurveyProgress.questionOrder(for: survey),
                  progress.responses.values.allSatisfy({ $0.response != nil })
            else { return nil }
            return progress
        }

        func load(_ survey: PostHogSurvey) -> SurveyProgress? {
            storage.withSurveyState { generation in
                let records = storage.getDictionary(forKey: .surveyProgress) ?? [:]
                guard storage.isSurveyGenerationCurrent(generation) else { return nil }
                guard let json = records[Self.key(survey)] else { return nil }
                guard let progress = Self.validProgress(json, for: survey, generation: generation) else {
                    removeLocked(survey)
                    return nil
                }
                return progress
            }
        }

        /// Keys of the surveys whose saved progress `load` would return, from one records read. Removes the
        /// invalid records like `load` does. Call inside `withSurveyState` with its generation.
        func validProgressKeysLocked(for surveys: [PostHogSurvey], generation: String) -> Set<String> {
            var records = storage.getDictionary(forKey: .surveyProgress) ?? [:]
            guard !records.isEmpty, storage.isSurveyGenerationCurrent(generation) else { return [] }
            var validKeys = Set<String>()
            var removedInvalid = false
            for survey in surveys {
                let recordKey = Self.key(survey)
                guard let json = records[recordKey] else { continue }
                if Self.validProgress(json, for: survey, generation: generation) != nil {
                    validKeys.insert(recordKey)
                } else {
                    records.removeValue(forKey: recordKey)
                    removedInvalid = true
                }
            }
            if removedInvalid, storage.isSurveyGenerationCurrent(generation) {
                storage.setDictionary(forKey: .surveyProgress, contents: records)
            }
            return validKeys
        }

        func save(_ progress: SurveyProgress, for survey: PostHogSurvey) {
            storage.withSurveyState { generation in
                guard progress.resetEpoch == generation,
                      let data = try? JSONEncoder().encode(progress),
                      let json = try? JSONSerialization.jsonObject(with: data) else { return }
                var records = storage.getDictionary(forKey: .surveyProgress) ?? [:]
                guard storage.isSurveyGenerationCurrent(generation) else { return }
                records[Self.key(survey)] = json
                storage.setDictionary(forKey: .surveyProgress, contents: records)
            }
        }

        func reconcile(_ surveys: [PostHogSurvey]) {
            storage.withSurveyState { generation in
                let keys = Set(surveys.filter(\.isActive).map(Self.key))
                let records = storage.getDictionary(forKey: .surveyProgress) ?? [:]
                guard storage.isSurveyGenerationCurrent(generation) else { return }
                storage.setDictionary(forKey: .surveyProgress, contents: records.filter { entry in
                    (entry.key as? String).map(keys.contains) ?? false
                })
            }
        }

        func remove(_ survey: PostHogSurvey) {
            storage.withSurveyState { _ in removeLocked(survey) }
        }

        private func removeLocked(_ survey: PostHogSurvey) {
            let generation = storage.withSurveyState { $0 }
            var records = storage.getDictionary(forKey: .surveyProgress) ?? [:]
            guard storage.isSurveyGenerationCurrent(generation) else { return }
            records.removeValue(forKey: Self.key(survey))
            storage.setDictionary(forKey: .surveyProgress, contents: records)
        }
    }
#endif
