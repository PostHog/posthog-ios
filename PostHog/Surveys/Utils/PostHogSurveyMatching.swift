//
//  PostHogSurveyMatching.swift
//  PostHog
//
//  Created by PostHog Code on 2026-06-30.
//
//  Self-contained helper types used by `PostHogSurveyIntegration` for survey
//  state, condition matching, and rating bucketing. Kept in a separate file so
//  the integration stays within the file-length limit.
//

#if (os(iOS) || TESTING) && (!SWIFT_PACKAGE || Surveys)

    import Foundation

    enum NextSurveyQuestion {
        case index(Int)
        case end
    }

    extension PostHogSurvey: CustomStringConvertible {
        var description: String {
            "\(name) [\(id)]"
        }
    }

    extension PostHogSurvey {
        var isActive: Bool {
            startDate != nil && endDate == nil
        }

        var hasEvents: Bool {
            conditions?.events?.values.count ?? 0 > 0
        }

        var canActivateRepeatedly: Bool {
            (conditions?.events?.repeatedActivation == true && hasEvents) ||
                schedule == .always
        }

        var requiresFeatureFlagEvaluation: Bool {
            let keys = [linkedFlagKey, targetingFlagKey, canActivateRepeatedly ? nil : internalTargetingFlagKey] +
                (featureFlagKeys?.compactMap { $0.key.isEmpty ? nil : $0.value } ?? [])
            return keys.contains { !($0?.isEmpty ?? true) }
        }
    }

    /// Survey state read once per matching pass.
    struct SurveyMatchingState {
        var seen: [AnyHashable: Any] = [:]
        var progressKeys: Set<String> = []
        var lastSeenDate: Date?
        var generation: String?

        func hasProgress(_ survey: PostHogSurvey) -> Bool {
            progressKeys.contains(SurveyProgressStore.key(survey))
        }
    }

    /// Matching inputs read on the main thread, before a pass leaves it.
    struct SurveyMatchingInputs {
        var supportsResume: Bool
        var deviceType: String?
    }

    private let kSurveySeenKeyPrefix = "seenSurvey_"

    extension PostHogSurveyIntegration {
        /// Matches surveys and also reports the survey state generation the match read.
        func matchActiveSurveys(
            forceReload: Bool = false,
            inputs: SurveyMatchingInputs,
            callback: @escaping ([PostHogSurvey], String?) -> Void
        ) {
            getSurveys(forceReload: forceReload) { [weak self] surveys in
                guard let self else { return }
                guard !surveys.isEmpty else {
                    callback([], nil)
                    return
                }
                guard let state = self.readSurveyMatchingState(for: surveys, supportsResume: inputs.supportsResume) else {
                    return
                }

                let matchingSurveys = surveys
                    .lazy
                    .filter { // 1. unseen surveys,
                        state.hasProgress($0) || !self.getSurveySeen(survey: $0, in: state.seen)
                    }
                    .filter(\.isActive) // 2. that are active,
                    .filter { survey in // 3. and match display conditions,
                        // TODO: Check screen conditions
                        // TODO: Check event conditions
                        self.doesSurveyDeviceTypesMatch(survey: survey, deviceType: inputs.deviceType) &&
                            // web-only conditions (CSS selector / URL) can never be satisfied natively
                            !self.hasWebOnlyConditions(survey: survey)
                    }
                    .filter { survey in // 3.5. wait period has passed
                        self.hasWaitPeriodPassed(survey: survey, lastSeenDate: state.lastSeenDate)
                    }
                    .filter { survey in // 4. and match linked flags
                        let allKeys: [String?] = [
                            [survey.linkedFlagKey],
                            [survey.targetingFlagKey],
                            // we check internal targeting flags only if this survey cannot be activated repeatedly
                            [survey.canActivateRepeatedly || state.hasProgress(survey) ? nil : survey.internalTargetingFlagKey],
                            survey.featureFlagKeys?.compactMap { kvp in
                                kvp.key.isEmpty ? nil : kvp.value
                            } ?? [],
                        ]
                        .joined()
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }

                        guard allKeys.isEmpty || self.canEvaluateSurveyFeatureFlags else { return false }
                        // all keys must be enabled
                        return Set(allKeys)
                            .allSatisfy(self.isSurveyFeatureFlagEnabled) && self.matchesLinkedFlagVariant(survey)
                    }
                    .filter { survey in // 5. and if event-based, have been activated by that event
                        survey.hasEvents ? self.isSurveyEventActivated(survey: survey) : true
                    }

                callback(Array(matchingSurveys).sorted { state.hasProgress($0) && !state.hasProgress($1) }, state.generation)
            }
        }

        /// Reads the survey state a matching pass needs under one survey state lock. The lock is released
        /// before the filter runs so flag evaluation never runs while holding the cross-process file lock.
        /// Returns `nil` if the integration was uninstalled before the state could be read.
        func readSurveyMatchingState(for surveys: [PostHogSurvey], supportsResume: Bool) -> SurveyMatchingState? {
            guard let progressStore else { return nil }
            let storage = progressStore.storage
            return storage.withSurveyState { generation in
                SurveyMatchingState(
                    seen: storage.getDictionary(forKey: .surveySeen) ?? [:],
                    progressKeys: supportsResume ? progressStore.validProgressKeysLocked(for: surveys, generation: generation) : [],
                    lastSeenDate: storage.getString(forKey: .lastSeenSurveyDate).flatMap(toISO8601Date),
                    generation: generation
                )
            }
        }

        var surveyMatchingInputs: SurveyMatchingInputs {
            SurveyMatchingInputs(supportsResume: supportsSurveyResume, deviceType: PostHogContext.deviceType)
        }

        /// Returns the computed storage key for a given survey
        func getSurveySeenKey(_ survey: PostHogSurvey) -> String {
            let surveySeenKey = "\(kSurveySeenKeyPrefix)\(survey.id)"
            if let currentIteration = survey.currentIteration, currentIteration > 0 {
                return "\(surveySeenKey)_\(currentIteration)"
            }
            return surveySeenKey
        }

        /// Returns the seenSurvey_ value for a survey from a seen dictionary.
        ///
        /// Note: if the survey can be repeatedly activated by its events, or if the key is missing, this value will default to false.
        func getSurveySeen(survey: PostHogSurvey, in seen: [AnyHashable: Any]) -> Bool {
            if survey.canActivateRepeatedly {
                // if this survey can activate repeatedly, we override this return value
                return false
            }

            return seen[getSurveySeenKey(survey)] as? Bool ?? false
        }

        private func getMatchTypeOrDefault(_ matchType: PostHogSurveyMatchType?) -> PostHogSurveyMatchType {
            matchType ?? .iContains
        }

        private func doesSurveyDeviceTypesMatch(survey: PostHogSurvey, deviceType: String?) -> Bool {
            guard
                let conditions = survey.conditions,
                let deviceTypes = conditions.deviceTypes, deviceTypes.count > 0
            else {
                // not device type restrictions, assume true
                return true
            }

            guard let deviceType else {
                // if we don't know the current device type, we assume it is not a match
                return false
            }

            let matchType = getMatchTypeOrDefault(conditions.deviceTypesMatchType)

            return matchType.matches(targets: deviceTypes, value: deviceType)
        }

        /// Checks if a survey is scoped to web-only display conditions (CSS selector or URL).
        ///
        /// These conditions can only be evaluated in a web context, so a survey that carries them
        /// should never display in a native app. This keeps web-only surveys from leaking onto iOS
        /// when the same survey is enabled across both surfaces.
        private func hasWebOnlyConditions(survey: PostHogSurvey) -> Bool {
            guard let conditions = survey.conditions else {
                return false
            }

            let hasSelector = !(conditions.selector?.isEmpty ?? true)
            let hasUrl = !(conditions.url?.isEmpty ?? true)

            return hasSelector || hasUrl
        }

        func hasWaitPeriodPassed(survey: PostHogSurvey, lastSeenDate: Date?) -> Bool {
            guard let waitPeriodInDays = survey.conditions?.seenSurveyWaitPeriodInDays else {
                return true
            }
            guard let lastSeenDate else {
                return true
            }
            let now = Date()
            let diffSeconds = abs(now.timeIntervalSince(lastSeenDate))
            let diffDays = Int(ceil(diffSeconds / secondsPerDay))
            return diffDays > waitPeriodInDays
        }
    }

    #if os(iOS)
        extension PostHogSurveyIntegration {
            /// Starts a matching pass, or returns false and asks the pass in flight to run once more.
            func beginSurveyMatchingPass() -> Bool {
                surveyMatchingLock.withLock {
                    guard !surveyMatchingInFlight else {
                        surveyMatchingRerun = true
                        return false
                    }
                    surveyMatchingInFlight = true
                    return true
                }
            }

            func endSurveyMatchingPass() {
                let rerun = surveyMatchingLock.withLock { () -> Bool in
                    defer {
                        surveyMatchingInFlight = false
                        surveyMatchingRerun = false
                    }
                    return surveyMatchingRerun
                }
                // Schedules any rerun on main; when a match queued main completion,
                // this runs from its defer so the rerun follows it.
                guard rerun else { return }
                DispatchQueue.main.async { [weak self] in self?.showNextSurvey() }
            }
        }
    #endif

    extension PostHogSurveyIntegration {
        /// Fills the in-memory survey cache from cached remote config without holding
        /// `surveyRefreshProcessingLock` during JSON decoding, and rejects the cache write if a live
        /// `onRemoteConfigLoaded` refresh (or `stop()`) populated the cache or advanced the generation.
        func fillSurveyCacheFromRemoteConfig(
            _ remoteConfig: PostHogRemoteConfig,
            callback: @escaping SurveyCallback
        ) {
            let generation = freshFeatureFlagsLock.withLock { surveyRefreshGeneration }
            guard let cachedConfig = remoteConfig.getRemoteConfig() else {
                return callback([])
            }
            let loadedSurveys = decodeSurveys(from: cachedConfig)
            let eventMap = eventConditionsByName(in: loadedSurveys) { $0.conditions?.events?.values }
            let cancelMap = eventConditionsByName(in: loadedSurveys) { $0.conditions?.cancelEvents?.values }

            let surveys: [PostHogSurvey]? = surveyRefreshProcessingLock.withLock {
                if let cached = allSurveysLock.withLock({ self.allSurveys }) {
                    return cached
                }
                guard isCurrentSurveyRefresh(generation) else { return nil }
                updateSurveyCache(loadedSurveys, events: eventMap, cancelEvents: cancelMap)
                return loadedSurveys
            }
            if let surveys {
                callback(surveys)
            }
        }

        func decodeAndSetSurveys(
            remoteConfig: [String: Any]?,
            beforeCacheUpdate: (([PostHogSurvey]) -> Bool)? = nil,
            callback: @escaping SurveyCallback
        ) {
            guard let remoteConfig else { return callback([]) }
            let loadedSurveys: [PostHogSurvey] = decodeSurveys(from: remoteConfig)
            guard beforeCacheUpdate?(loadedSurveys) != false else { return }

            let eventMap = eventConditionsByName(in: loadedSurveys) { $0.conditions?.events?.values }
            let cancelMap = eventConditionsByName(in: loadedSurveys) { $0.conditions?.cancelEvents?.values }

            updateSurveyCache(loadedSurveys, events: eventMap, cancelEvents: cancelMap)
            callback(loadedSurveys)
        }

        private func eventConditionsByName(
            in surveys: [PostHogSurvey],
            values: (PostHogSurvey) -> [PostHogEventCondition]?
        ) -> [String: [(surveyId: String, condition: PostHogEventCondition)]] {
            surveys.reduce(into: [:]) { result, survey in
                for eventCondition in values(survey) ?? [] {
                    result[eventCondition.name, default: []].append(
                        (surveyId: survey.id, condition: eventCondition)
                    )
                }
            }
        }

        func decodeSurveys(from remoteConfig: [String: Any]) -> [PostHogSurvey] {
            #if TESTING
                testOnDecodeSurveys?()
            #endif
            guard let surveysJSON = remoteConfig["surveys"] as? [[String: Any]] else {
                // surveys not json, disabled
                return []
            }

            // Decode each survey individually so one malformed entry doesn't drop the entire list
            return surveysJSON.compactMap { surveyJSON in
                do {
                    let jsonData = try JSONSerialization.data(withJSONObject: surveyJSON)
                    return try PostHogApi.jsonDecoder.decode(PostHogSurvey.self, from: jsonData)
                } catch {
                    hedgeLog("Error decoding Survey: \(error)")
                    return nil
                }
            }
        }

        func canRenderSurvey(survey: PostHogSurvey) -> Bool {
            // only render popover surveys for now
            guard survey.type == .popover else { return false }
            // The display survey drops question types this SDK can't render, which would shift every
            // later question's index out of line with the full survey used for branching and responses.
            if let question = survey.questions.first(where: { $0.toDisplayQuestion() == nil }) {
                hedgeLog("[Surveys] Skipping survey \(survey.id): unsupported question type \(question)")
                return false
            }
            return true
        }

        var canEvaluateSurveyFeatureFlags: Bool {
            guard let remoteConfig = postHog?.remoteConfig else { return false }
            return freshFeatureFlagsLock.withLock {
                surveyAwaitingFeatureFlagsGeneration == nil && !surveyFeatureFlagsUnavailable && activeSurveyResets == 0
            } && !remoteConfig.isLoadingFeatureFlags
                // Checking a flag before any have loaded would read no value and filter out flag-gated surveys.
                && remoteConfig.getFeatureFlags() != nil
        }

        func beginSurveyReset() {
            freshFeatureFlagsLock.withLock {
                surveyResetGeneration += 1
                activeSurveyResets += 1
            }
        }

        func endSurveyReset() {
            freshFeatureFlagsLock.withLock {
                surveyResetGeneration += 1
                activeSurveyResets = max(0, activeSurveyResets - 1)
            }
        }

        func subscribeToRemoteConfigUpdates() {
            remoteConfigLoadedToken = postHog?.remoteConfig?.onRemoteConfigLoaded.subscribe { [weak self] remoteConfig in
                guard let self, let remoteConfig else { return }
                self.surveyRefreshProcessingLock.withLock {
                    let generation = self.beginSurveyRefresh()
                    self.decodeAndSetSurveys(
                        remoteConfig: remoteConfig,
                        beforeCacheUpdate: { _ in self.isCurrentSurveyRefresh(generation) },
                        callback: { surveys in
                            _ = self.refreshFeatureFlagsIfNeeded(for: surveys, generation: generation)
                            self.showNextSurvey()
                        }
                    )
                }
            }
            featureFlagsLoadedToken = postHog?.remoteConfig?.onFeatureFlagsLoaded.subscribe { [weak self] flags in
                guard let self else { return }
                if flags != nil {
                    self.freshFeatureFlagsLock.withLock {
                        if self.surveyAwaitingFeatureFlagsGeneration == nil {
                            self.surveyFeatureFlagsUnavailable = false
                        }
                    }
                }
                self.showNextSurvey()
            }
        }

        func unsubscribeFromRemoteConfigUpdates() {
            remoteConfigLoadedToken = nil
            featureFlagsLoadedToken = nil
            freshFeatureFlagsLock.withLock {
                surveyRefreshGeneration += 1
                surveyAwaitingFeatureFlagsGeneration = nil
                surveyFeatureFlagsUnavailable = false
            }
        }

        func beginSurveyRefresh() -> Int {
            freshFeatureFlagsLock.withLock {
                surveyRefreshGeneration += 1
                surveyAwaitingFeatureFlagsGeneration = surveyRefreshGeneration
                return surveyRefreshGeneration
            }
        }

        func isCurrentSurveyRefresh(_ generation: Int) -> Bool {
            freshFeatureFlagsLock.withLock { surveyRefreshGeneration == generation }
        }

        func refreshFeatureFlagsIfNeeded(for surveys: [PostHogSurvey], generation: Int) -> Bool {
            let needsFlags = surveys.contains(where: \.requiresFeatureFlagEvaluation)
            let shouldRefresh = freshFeatureFlagsLock.withLock {
                guard surveyRefreshGeneration == generation else { return false }
                surveyAwaitingFeatureFlagsGeneration = needsFlags ? generation : nil
                if !needsFlags { surveyFeatureFlagsUnavailable = false }
                return needsFlags
            }
            guard shouldRefresh else { return freshFeatureFlagsLock.withLock { surveyRefreshGeneration == generation } }

            postHog?.remoteConfig?.reloadFeatureFlagsForSurvey { [weak self] flags in
                guard let self else { return }
                let shouldShow = self.freshFeatureFlagsLock.withLock {
                    guard self.surveyAwaitingFeatureFlagsGeneration == generation else { return false }
                    self.surveyAwaitingFeatureFlagsGeneration = nil
                    self.surveyFeatureFlagsUnavailable = flags == nil
                    return true
                }
                if shouldShow { self.showNextSurvey() }
            }
            return true
        }

        func reconcileEventActivations(with surveys: [PostHogSurvey]) {
            let current = surveys.reduce(into: [String: [PostHogEventCondition]]()) {
                $0[$1.id] = $1.conditions?.events?.values ?? []
            }
            eventActivatedSurveysLock.withLock {
                eventActivatedSurveys = eventActivatedSurveys.reduce(into: [:]) { result, activation in
                    let retained = activation.value.filter { current[activation.key]?.contains($0) == true }
                    if !retained.isEmpty { result[activation.key] = retained }
                }
            }
        }
    }

    extension PostHogSurveyMatchType {
        func matches(targets: [String], value: String) -> Bool {
            switch self {
            // value contains any of the targets (case-insensitive)
            case .iContains:
                targets.contains { target in
                    value.lowercased().contains(target.lowercased())
                }
            // value contains *none* of the targets (case-insensitive)
            case .notIContains:
                targets.allSatisfy { target in
                    !value.lowercased().contains(target.lowercased())
                }
            // value matches any of the targets as a regex pattern
            case .regex:
                targets.contains { target in
                    value.range(of: target, options: .regularExpression) != nil
                }
            // value matches *none* of the targets as a regex pattern
            case .notRegex:
                targets.allSatisfy { target in
                    value.range(of: target, options: .regularExpression) == nil
                }
            // any of the targets is an exact match
            case .exact:
                targets.contains { target in
                    target == value
                }
            // *none* of the targets is an exact match
            case .isNot:
                targets.allSatisfy { target in
                    target != value
                }
            // any of the targets is numerically less than the value (value > target)
            case .gt:
                targets.contains { target in
                    if let targetNum = Double(target), let valueNum = Double(value) {
                        return valueNum > targetNum
                    }
                    return false
                }
            // any of the targets is numerically greater than the value (value < target)
            case .lt:
                targets.contains { target in
                    if let targetNum = Double(target), let valueNum = Double(value) {
                        return valueNum < targetNum
                    }
                    return false
                }
            case .unknown:
                false
            }
        }
    }

    /// Returns next question index based on a branching step result
    /// - Parameters:
    ///   - nextIndex: The next index to process
    ///   - totalQuestions: The total number of questions in the survey
    /// - Returns: The next question index if found, or nil if not
    func processBranchingStep(nextIndex: Any, totalQuestions: Int) -> NextSurveyQuestion? {
        if let nextIndex = nextIndex as? Int {
            return .index(min(nextIndex, totalQuestions - 1))
        }
        if let nextIndex = nextIndex as? String, nextIndex.lowercased() == "end" {
            return .end
        }
        return nil
    }

    // Gets the response bucket for a given rating response value, given the scale.
    // For example, for a scale of 3, the buckets are "negative", "neutral" and "positive".
    func getRatingBucketForResponseValue(scale: PostHogSurveyRatingScale, value: Int) -> String? {
        // swiftlint:disable:previous cyclomatic_complexity
        // Validate input ranges
        switch scale {
        case .threePoint where RatingBucket.threePointRange.contains(value):
            return sentimentBucket(value, negatives: BucketThresholds.ThreePoint.negatives, neutrals: BucketThresholds.ThreePoint.neutrals)

        case .fivePoint where RatingBucket.fivePointRange.contains(value):
            return sentimentBucket(value, negatives: BucketThresholds.FivePoint.negatives, neutrals: BucketThresholds.FivePoint.neutrals)

        case .sevenPoint where RatingBucket.sevenPointRange.contains(value):
            return sentimentBucket(value, negatives: BucketThresholds.SevenPoint.negatives, neutrals: BucketThresholds.SevenPoint.neutrals)

        case .tenPoint where RatingBucket.tenPointRange.contains(value):
            switch value {
            case BucketThresholds.TenPoint.detractors: return RatingBucket.detractors
            case BucketThresholds.TenPoint.passives: return RatingBucket.passives
            default: return RatingBucket.promoters
            }

        default:
            hedgeLog("[Surveys] Cannot get rating bucket for invalid scale: \(scale). The scale must be one of: 3 (1-3), 5 (1-5), 7 (1-7), 10 (0-10).")
            return nil
        }
    }

    private func sentimentBucket(_ value: Int, negatives: ClosedRange<Int>, neutrals: ClosedRange<Int>) -> String {
        if negatives.contains(value) { return RatingBucket.negative }
        if neutrals.contains(value) { return RatingBucket.neutral }
        return RatingBucket.positive
    }

    enum RatingBucket {
        // Bucket names
        static let negative = "negative"
        static let neutral = "neutral"
        static let positive = "positive"
        static let detractors = "detractors"
        static let passives = "passives"
        static let promoters = "promoters"

        // Scale ranges
        static let threePointRange = 1 ... 3
        static let fivePointRange = 1 ... 5
        static let sevenPointRange = 1 ... 7
        static let tenPointRange = 0 ... 10
    }

    enum BucketThresholds {
        enum ThreePoint {
            static let negatives = 1 ... 1
            static let neutrals = 2 ... 2
        }

        enum FivePoint {
            static let negatives = 1 ... 2
            static let neutrals = 3 ... 3
        }

        enum SevenPoint {
            static let negatives = 1 ... 3
            static let neutrals = 4 ... 4
        }

        enum TenPoint {
            static let detractors = 0 ... 6
            static let passives = 7 ... 8
        }
    }

    extension PostHogSurveyIntegration {
        /// Returns next question index
        /// - Parameters:
        ///   - survey: The survey which contains the question
        ///   - questionIndex: The current question index
        ///   - response: The current question response
        /// - Returns: The next question `.index()` if found, or `.end` survey reach the end
        func getNextSurveyStep(
            survey: PostHogSurvey,
            questionIndex: Int,
            response: PostHogSurveyResponse
        ) -> NextSurveyQuestion {
            let question = survey.questions[questionIndex]
            let nextQuestionIndex = min(questionIndex + 1, survey.questions.count - 1)

            guard let branching = question.branching else {
                return questionIndex == survey.questions.count - 1 ? .end : .index(nextQuestionIndex)
            }

            switch branching {
            case .end:
                return .end

            case let .specificQuestion(index):
                return .index(min(index, survey.questions.count - 1))

            case let .responseBased(responseValues):
                return getResponseBasedNextQuestionIndex(
                    survey: survey,
                    question: question,
                    response: response,
                    responseValues: responseValues
                ) ?? (questionIndex == survey.questions.count - 1 ? .end : .index(nextQuestionIndex))

            case .next, .unknown:
                return questionIndex == survey.questions.count - 1 ? .end : .index(nextQuestionIndex)
            }
        }

        /// Returns next question index based on response value (from responseValues dictionary)
        ///
        /// - Parameters:
        ///   - survey: The survey which contains the question
        ///   - question: The current question
        ///   - response: The response to the current question
        ///   - responseValues: The response values dictionary
        /// - Returns: The next index if found in the `responseValues`
        private func getResponseBasedNextQuestionIndex(
            survey: PostHogSurvey,
            question: PostHogSurveyQuestion,
            response: PostHogSurveyResponse?,
            responseValues: [String: Any]
        ) -> NextSurveyQuestion? {
            guard let response else {
                hedgeLog("[Surveys] Got response based branching, but missing the actual response.")
                return nil
            }

            switch (question, response.type) {
            case let (.singleChoice(singleChoiceQuestion), .singleChoice):
                let singleChoiceResponse = response.selectedOptions?.first
                var responseIndex = singleChoiceQuestion.choices.firstIndex(of: singleChoiceResponse ?? "")

                if responseIndex == nil, singleChoiceQuestion.hasOpenChoice == true {
                    // if the response is not found in the choices, it must be the open choice, which is always the last choice
                    responseIndex = singleChoiceQuestion.choices.count - 1
                }

                if let responseIndex, let nextIndex = responseValues["\(responseIndex)"] {
                    return processBranchingStep(nextIndex: nextIndex, totalQuestions: survey.questions.count)
                }

                hedgeLog("[Surveys] Could not find response index for specific question.")
                return nil

            case let (.rating(ratingQuestion), .rating):
                if let responseInt = response.ratingValue,
                   let ratingBucket = getRatingBucketForResponseValue(scale: ratingQuestion.scale, value: responseInt),
                   let nextIndex = responseValues[ratingBucket]
                {
                    return processBranchingStep(nextIndex: nextIndex, totalQuestions: survey.questions.count)
                }
                hedgeLog("[Surveys] Could not get response bucket for rating question.")
                return nil

            default:
                hedgeLog("[Surveys] Got response based branching for an unsupported question type.")
                return nil
            }
        }
    }

    #if TESTING
        extension PostHogSurveyMatchType {
            var matchFunction: (_ targets: [String], _ value: String) -> Bool {
                matches
            }
        }
    #endif

#endif
