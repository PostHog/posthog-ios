#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @_spi(PostHogInternal) @testable import PostHog
    import Testing

    @Suite("Session Replay Remote Config Buffering", .serialized)
    class PostHogSessionReplayRemoteConfigBufferTests {
        let server: MockPostHogServer

        init() {
            server = MockPostHogServer()
            server.start()
        }

        deinit {
            server.stop()
        }

        /// - Parameters:
        ///   - flagActive: whether the seeded cached recording config evaluates the replay flag as
        ///     active (no linkedFlag) or inactive (an unmatched linkedFlag).
        ///   - minimumDurationMilliseconds: optional minimum-duration buffering threshold to seed.
        ///   - sampleRate: optional remote sample rate to seed (0 samples every session out).
        ///   - linkedFlag: if set, gate recording on this feature flag (instead of `flagActive`) and seed
        ///     its cached value to `cachedLinkedFlagValue`.
        ///   - cachedLinkedFlagValue: the cached value seeded for `linkedFlag` (drives the cold-start flag).
        ///   - preloadFeatureFlags: the `config.preloadFeatureFlags` value (gates the linkedFlag deferral).
        ///   - triggerGroups: if set, seed a v2 config with these groups next to the v1 fields, the way the server sends it.
        ///   - sessionReplay: the `config.sessionReplay` value (false leaves the integration uninstalled until a manual start).
        private func getSut(
            flagActive: Bool,
            minimumDurationMilliseconds: Int? = nil,
            sampleRate: Double? = nil,
            linkedFlag: String? = nil,
            cachedLinkedFlagValue: Bool = true,
            preloadFeatureFlags: Bool = false,
            triggerGroups: [[String: Any]]? = nil,
            sessionReplay: Bool = true,
            cachedSessionRecording: Any? = nil
        ) -> PostHogSDK {
            // Unique token per SUT so the disk-backed replay queue is isolated and this suite never
            // pollutes (or inherits) snapshots from the shared "test_project_token" used elsewhere.
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = sessionReplay
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.preloadFeatureFlags = preloadFeatureFlags
            // Keep the threshold above the handful of events migrated below so the migrate step doesn't
            // auto-flush them out of the persisted queue before the assertion reads its depth.
            config.flushAt = 1000
            // Drive the flag from the seeded cache, not the async /config. remoteConfigDidFetch stays
            // false, so the integration arms awaitingFirstRemoteConfig at install.
            config.disableRemoteConfigForTesting = true

            // Seed the recording config so preload reads the flag/minimum-duration up front.
            let storage = PostHogStorage(config)
            var sessionRecording: [String: Any] = ["endpoint": "/s/"]
            if let linkedFlag {
                sessionRecording["linkedFlag"] = linkedFlag
                storage.setDictionary(forKey: .enabledFeatureFlags, contents: [linkedFlag: cachedLinkedFlagValue])
            } else if !flagActive {
                sessionRecording["linkedFlag"] = "unmatched_replay_flag"
            }
            if let minimumDurationMilliseconds {
                sessionRecording["minimumDurationMilliseconds"] = minimumDurationMilliseconds
            }
            if let sampleRate {
                sessionRecording["sampleRate"] = sampleRate
            }
            if let triggerGroups {
                sessionRecording["version"] = 2
                sessionRecording["triggerGroups"] = triggerGroups
            }
            storage.setDictionary(forKey: .remoteConfig, contents: ["sessionRecording": cachedSessionRecording ?? sessionRecording])

            // Reset the static install flag a prior replay suite may have left set, so this SUT installs
            // a fresh integration rather than no-opping onto a stale one.
            PostHogReplayIntegration.clearInstalls()

            return PostHogSDK.with(config)
        }

        private func makeSut(
            flagActive: Bool,
            minimumDurationMilliseconds: Int? = nil,
            sampleRate: Double? = nil,
            linkedFlag: String? = nil,
            cachedLinkedFlagValue: Bool = true,
            preloadFeatureFlags: Bool = false,
            triggerGroups: [[String: Any]]? = nil
        ) throws -> (sut: PostHogSDK, integration: PostHogReplayIntegration, replayQueue: PostHogReplayQueue) {
            let sut = getSut(
                flagActive: flagActive,
                minimumDurationMilliseconds: minimumDurationMilliseconds,
                sampleRate: sampleRate,
                linkedFlag: linkedFlag,
                cachedLinkedFlagValue: cachedLinkedFlagValue,
                preloadFeatureFlags: preloadFeatureFlags,
                triggerGroups: triggerGroups
            )
            return (sut, try #require(sut.getReplayIntegration()), try #require(sut.replayQueue))
        }

        private func snapshotEvent(_ name: String = "snapshot") -> PostHogEvent {
            PostHogEvent(event: "$snapshot", distinctId: "test-user", properties: ["name": name])
        }

        @Test("snapshots route to the buffer while awaiting the first remote config")
        func snapshotsBufferWhileAwaiting() throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true)
            defer { sut.close() }

            #expect(integration.isBuffering == true)

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))

            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)
        }

        @Test("first remote config with flag on migrates the buffer to the persisted queue")
        func firstConfigFlagOnMigrates() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 2 }

            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 2)
            #expect(integration.isBuffering == false)
            #expect(integration.isActive() == true)
        }

        @Test("first remote config with flag off drops the buffer and nothing is persisted")
        func firstConfigFlagOffDropsBuffer() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: false)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 }

            // Buffer dropped, nothing migrated to the persisted queue, and the fresh flag is off so the
            // capturer self-gates (recording doesn't resume on its own).
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == false)
            #expect(sut.remoteConfig?.isSessionReplayFlagActive() == false)
            // isEnabled stays true here (the capturer self-gates on the flag), so the status must gate
            // on the flag too or it would report "active" while nothing records.
            #expect(integration.debugProperties()["$recording_status"] as? String == "disabled")
        }

        @Test("first remote config with flag on but session sampled out drops the buffer")
        func firstConfigFlagOnSampledOutDropsBuffer() async throws {
            // Flag stays on, but the fresh sample rate now excludes every session. The buffered opening
            // window recorded under the stale cache must be discarded, not migrated against the policy.
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, sampleRate: 0)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 }

            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == false)
            #expect(sut.remoteConfig?.isSessionReplayFlagActive() == true)
            #expect(integration.isActive() == false)
        }

        @Test("first remote config that introduces an event trigger drops the buffer")
        func firstConfigIntroducingEventTriggerDropsBuffer() async throws {
            // Cached config had no triggers, so the opening window was recorded and buffered. The fresh
            // config now gates recording behind an unfired event trigger, so the pre-trigger window must
            // be discarded — mirroring how `start()` won't record until the trigger fires.
            let (sut, integration, replayQueue) = try makeSut(flagActive: true)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            integration.applyRemoteConfig(remoteConfig: ["sessionRecording": ["eventTriggers": ["purchase_completed"]]])
            await waitUntil { replayQueue.bufferDepth == 0 }

            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == false)
            // Flag is still on — this is a trigger-gated drop, not a flag-off drop.
            #expect(sut.remoteConfig?.isSessionReplayFlagActive() == true)
        }

        // MARK: - explicit stop while awaiting the first remote config

        @Test("an explicit stop before the first remote config drops the buffered window (React Native v2 trigger groups)")
        func explicitStopBeforeFirstConfigDropsBufferReactNative() async throws {
            // JS stops native recording (the stop latch is set, blocking any automatic restart) while
            // the first /config is still pending. That config must drop the pre-stop opening window,
            // not migrate it — recording was asked to stop and nothing would gate the upload.
            let original = postHogSdkName
            postHogSdkName = "posthog-react-native"
            defer { postHogSdkName = original }

            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true,
                triggerGroups: [["id": "rn", "sampleRate": 1, "conditions": ["matchType": "any"]]]
            )
            defer { sut.close() }

            // Without a session id the sampling gate already drops the buffer, which would mask the bug.
            sut.sessionManager.setSessionId(UUID().uuidString)

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)

            sut.stopSessionRecording()
            integration.applyRemoteConfig(remoteConfig: nil)

            await waitUntil { replayQueue.bufferDepth == 0 }

            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == false)
            // The stop latch blocks the automatic restart the config would otherwise trigger.
            #expect(integration.isActive() == false)
        }

        @Test("an explicit stop before the first remote config drops the buffered window (native v1 config)")
        func explicitStopBeforeFirstConfigDropsBufferNative() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true)
            defer { sut.close() }

            // Without a session id the sampling gate already drops the buffer, which would mask the bug.
            sut.sessionManager.setSessionId(UUID().uuidString)

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            sut.stopSessionRecording()
            integration.applyRemoteConfig(remoteConfig: nil)

            await waitUntil { replayQueue.bufferDepth == 0 }

            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
        }

        @Test("minimum-duration elapsed does not migrate while awaiting the first remote config")
        func minimumDurationDoesNotMigrateWhileAwaiting() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 1)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            try await Task.sleep(nanoseconds: 20_000_000) // 20ms, well past the 1ms minimum duration
            replayQueue.add(snapshotEvent("2"))

            // The minimum duration has elapsed, but the awaiting gate must keep the buffer in place.
            #expect((replayQueue.bufferDuration ?? 0) > 0.001)
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)

            // Once the first remote config resolves (flag on) and the minimum duration is met, the
            // held buffer migrates.
            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 2 }
            #expect(replayQueue.depth == 2)
        }

        @Test("first remote config flag on with an unmet minimum duration keeps buffering")
        func firstConfigFlagOnUnderMinimumDurationKeepsBuffer() async throws {
            // A large minimum duration the freshly-buffered window cannot have spanned yet.
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            integration.applyRemoteConfig(remoteConfig: nil)

            // Flag is on but the minimum duration isn't met, so the opening window stays buffered (not
            // force-flushed to the persisted queue) and the min-duration gate takes over.
            #expect(replayQueue.depth == 0)
            #expect(replayQueue.bufferDepth == 2)
            #expect(integration.isBuffering == true)
        }

        // MARK: - resolveBufferFromFeatureFlags (post-reset and offline paths)

        @Test("a feature-flags reload before the first remote config does not resolve the buffer")
        func featureFlagsBeforeFirstConfigDoNotResolve() throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true)
            defer { sut.close() }

            #expect(integration.isBuffering == true)
            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            // No `/config` attempt has completed yet, so a flags reload must not resolve from the
            // pre-`/config` cache — the buffered window stays put.
            sut.remoteConfig?.onFeatureFlagsLoaded.invoke(nil)

            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == true)
        }

        @Test("a session rotation while the first remote config is still pending re-arms, then flags resolve")
        func rotationWhileAwaitingRearmsAndFlagsResolve() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true)
            defer { sut.close() }

            // Resolve the initial buffer.
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == false)

            // No `/config` has been fetched yet (disableRemoteConfigForTesting), so a session rotation
            // re-arms the buffer — modelling a rotation during the pre-first-config window. After a
            // `/config` has been fetched this would NOT re-arm (it survives reset, so the gate stays off).
            sut.sessionManager.setSessionId(UUID().uuidString)
            #expect(integration.isBuffering == true)

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)

            // A feature-flags reload then resolves the re-armed buffer.
            sut.remoteConfig?.onFeatureFlagsLoaded.invoke(nil)
            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 2 }
            #expect(replayQueue.depth == 2)
        }

        @Test("a failed first remote config still resolves the buffer via the next feature-flags reload")
        func offlineConfigFailureResolvesViaFeatureFlags() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            // Offline launch: the first `/config` attempt fails, so `onRemoteConfigLoaded` never fires
            // (applyRemoteConfig is skipped) but the attempt is recorded as completed.
            server.return500 = true
            sut.remoteConfig?.reloadRemoteConfig()
            await waitUntil { sut.remoteConfig?.hasFetchedRemoteConfig == true }
            #expect(integration.isBuffering == true) // still awaiting — applyRemoteConfig didn't run

            // The next flags reload now resolves the buffer from the cached flag (on → migrate).
            sut.remoteConfig?.onFeatureFlagsLoaded.invoke(nil)
            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 2 }
            #expect(replayQueue.depth == 2)
        }

        @Test("a feature-flags reload drops the buffer when the cached flag is on but sampled out")
        func featureFlagsResolveDropsWhenSampledOut() async throws {
            // The offline/feature-flags resolve path delegates to the same recordability gate, so a
            // cached flag-on session that the sample rate now excludes must drop, not migrate.
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, sampleRate: 0)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            server.return500 = true
            sut.remoteConfig?.reloadRemoteConfig()
            await waitUntil { sut.remoteConfig?.hasFetchedRemoteConfig == true }

            sut.remoteConfig?.onFeatureFlagsLoaded.invoke(nil)
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == false)
            // The flag is still on, so this is a sampling drop, not a flag-off drop.
            #expect(sut.remoteConfig?.isSessionReplayFlagActive() == true)
            #expect(integration.isActive() == false)
        }

        // MARK: - linkedFlag deferral (the flag value is only fresh after /flags, which follows /config)

        @Test("linkedFlag config defers the first-config resolve to /flags and drops when the flag is now off")
        func linkedFlagDefersToFlagsAndDropsWhenOff() async throws {
            // Returning user with a cached-on linked flag records and buffers the opening window. The
            // fresh config is linkedFlag-gated, so the buffer must NOT resolve on the stale cached flag
            // at /config — it waits for /flags, which reports the flag now off (the mock omits it) → drop.
            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: true, preloadFeatureFlags: true
            )
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            // First /config: linkedFlag-gated + preloadFeatureFlags → deferred, buffer stays armed.
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == true)
            #expect(replayQueue.bufferDepth == 2)

            // /flags lands without the linked flag → fresh flag off → buffer dropped, nothing sent.
            sut.reloadFeatureFlags()
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == false)
            #expect(sut.remoteConfig?.isSessionReplayFlagActive() == false)
        }

        @Test("linkedFlag config resolves at first /config when preloadFeatureFlags is off")
        func linkedFlagResolvesAtConfigWhenPreloadDisabled() async throws {
            // No /flags reload will follow (preloadFeatureFlags off), so the buffer must resolve at
            // /config against the cached flag rather than wait forever (which would buffer then drop the
            // session — the same data-loss class as the post-reset bug).
            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: true, preloadFeatureFlags: false
            )
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(integration.isBuffering == false)
            #expect(replayQueue.depth == 2)
        }

        @Test("boolean recording config resolves at first /config even with preloadFeatureFlags on")
        func booleanConfigDoesNotDeferWithPreload() async throws {
            // No linkedFlag → the recording flag is authoritative at /config, so there is nothing to
            // wait for; only linkedFlag-gated configs defer.
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, preloadFeatureFlags: true)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(integration.isBuffering == false)
            #expect(replayQueue.depth == 2)
        }

        // MARK: - v2 flag groups defer like the linkedFlag (the server still sends the v1 linkedFlag next to them)

        private static let flagGroup: [String: Any] = [
            "id": "flag-group",
            "sampleRate": 1,
            "conditions": ["matchType": "all", "flag": "replay_linked_flag"],
        ]

        @Test("a v2 flag group defers the first-config resolve to /flags and drops when the flag is now off")
        func flagGroupDefersToFlagsAndDropsWhenOff() async throws {
            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: true,
                preloadFeatureFlags: true, triggerGroups: [Self.flagGroup]
            )
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == true)
            #expect(replayQueue.depth == 0)
            #expect(replayQueue.bufferDepth == 2)

            // /flags lands without the flag → the group no longer allows this session → buffer dropped.
            sut.reloadFeatureFlags()
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(integration.isBuffering == false)
        }

        @Test("a v2 flag group defers the first-config resolve to /flags and migrates when the flag is still on")
        func flagGroupDefersToFlagsAndMigratesWhenOn() async throws {
            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: true,
                preloadFeatureFlags: true, triggerGroups: [Self.flagGroup]
            )
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))

            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == true)
            #expect(replayQueue.depth == 0)
            #expect(replayQueue.bufferDepth == 2)

            // /flags confirms the flag → the group allows this session → the held window is kept.
            server.featureFlags = ["replay_linked_flag": true]
            sut.reloadFeatureFlags()
            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 2 }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 2)
            #expect(integration.isBuffering == false)
        }

        @Test("a v2 flag group resolves at first /config when preloadFeatureFlags is off")
        func flagGroupResolvesAtConfigWhenPreloadDisabled() async throws {
            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: true,
                preloadFeatureFlags: false, triggerGroups: [Self.flagGroup]
            )
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(integration.isBuffering == false)
            #expect(replayQueue.depth == 2)
        }

        @Test("v2 groups without a flag condition resolve at first /config even with a v1 linkedFlag present")
        func flaglessGroupsDoNotDefer() async throws {
            let unconditional: [String: Any] = ["id": "all", "sampleRate": 1, "conditions": ["matchType": "all"]]
            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: true,
                preloadFeatureFlags: true, triggerGroups: [unconditional]
            )
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(integration.isBuffering == false)
            #expect(replayQueue.depth == 2)
        }

        @Test("under React Native a v2 flag group resolves at first /config: JS evaluates the flags")
        func flagGroupDoesNotDeferUnderReactNative() async throws {
            let original = postHogSdkName
            postHogSdkName = "posthog-react-native"
            defer { postHogSdkName = original }

            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: true,
                preloadFeatureFlags: true, triggerGroups: [Self.flagGroup]
            )
            defer { sut.close() }
            // Without a session id the sampling gate drops the buffer, which would hide a wrong deferral.
            sut.sessionManager.setSessionId(UUID().uuidString)

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))

            // Native never evaluates the groups under React Native, so there's no /flags to wait for.
            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(integration.isBuffering == false)
            #expect(replayQueue.depth == 2)
        }

        // MARK: - Mid-session re-evaluation (spec Req 4)

        @Test("subsequent remote config that turns the flag off stops the capturer mid-session")
        func subsequentConfigFlagOffStopsCapturer() async throws {
            // First delivery leaves the flag on and the capturer active. A later remote config that
            // evaluates the flag as off must stop immediately rather than wait for session rotation.
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            #expect(integration.isActive() == true)

            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isActive() == true)

            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(false)
            integration.applyRemoteConfig(remoteConfig: nil)

            #expect(integration.isActive() == false)
        }

        // MARK: - Lowered minimum duration releases the held window

        private static let holdGroups: [[String: Any]] = [
            ["id": "hold", "sampleRate": 1, "minDurationMs": 60000, "conditions": ["matchType": "any"]],
            [
                "id": "purchase", "sampleRate": 1, "minDurationMs": 0,
                "conditions": ["matchType": "any", "events": [["name": "purchase"]]],
            ],
        ]

        /// Resolves the first config and holds two opening snapshots under the 60s group minimum.
        private func holdingSut() async throws -> (sut: PostHogSDK, integration: PostHogReplayIntegration, replayQueue: PostHogReplayQueue) {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, triggerGroups: Self.holdGroups)
            // As in a running app: /config has been fetched, so a restart doesn't re-arm the first-config hold.
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.sessionManager.setSessionId(UUID().uuidString)
            integration.applyRemoteConfig(remoteConfig: nil)
            sut.startSessionRecording(resumeCurrent: true)
            #expect(integration.isActive())

            replayQueue.add(snapshotEvent("opening_meta"))
            replayQueue.add(snapshotEvent("opening_full"))
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)
            return (sut, integration, replayQueue)
        }

        @Test("under trigger groups the group minimum applies, not the v1 minimum")
        func groupMinimumReplacesV1Minimum() async throws {
            let (sut, integration, replayQueue) = try makeSut(
                flagActive: true,
                minimumDurationMilliseconds: 300,
                triggerGroups: [["id": "hold", "sampleRate": 1, "minDurationMs": 600_000, "conditions": ["matchType": "any"]]]
            )
            defer { sut.close() }
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.sessionManager.setSessionId(UUID().uuidString)
            integration.applyRemoteConfig(remoteConfig: nil)
            sut.startSessionRecording(resumeCurrent: true)
            #expect(integration.isActive())

            replayQueue.add(snapshotEvent("1"))
            try await Task.sleep(nanoseconds: 500_000_000)
            replayQueue.add(snapshotEvent("2"))

            // The window already spans the v1 300 ms, so only the group minimum holds it.
            #expect(integration.isBuffering == true)
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)
        }

        @Test("an event activating a group with no minimum releases the held opening window")
        func eventLoweringMinimumReleasesHeldWindow() async throws {
            let (sut, integration, replayQueue) = try await holdingSut()
            defer { sut.close() }

            sut.capture("purchase")
            await waitUntil { integration.isBuffering == false }
            replayQueue.add(snapshotEvent("later_incremental"))

            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 3 }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 3)
        }

        /// Unlike Android, a restart on iOS clears the pre-stop buffer (`claimRecording`), so nothing
        /// from before the stop may be left stranded once the resumed recording stops holding.
        @Test("an event that lowers the minimum and resumes a stopped recorder strands nothing")
        func eventLoweringMinimumAfterStopStrandsNothing() async throws {
            let (sut, integration, replayQueue) = try await holdingSut()
            defer { sut.close() }

            // An explicit stop holds against automatic restarts, so pause through the config instead.
            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(false)
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(!integration.isActive())
            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(true)

            sut.capture("purchase")
            await waitUntil { integration.isActive() }
            #expect(integration.isActive())
            replayQueue.add(snapshotEvent("later_incremental"))

            await waitUntil { replayQueue.bufferDepth == 0 }
            #expect(replayQueue.bufferDepth == 0)
        }

        @Test("a flags reload activating a flag group with no minimum releases the held window")
        func flagsReloadLoweringMinimumReleasesHeldWindow() async throws {
            let groups: [[String: Any]] = [
                ["id": "hold", "sampleRate": 1, "minDurationMs": 60000, "conditions": ["matchType": "any"]],
                [
                    "id": "late-flag", "sampleRate": 1, "minDurationMs": 0,
                    "conditions": ["matchType": "all", "flag": "replay_late_flag"],
                ],
            ]
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, triggerGroups: groups)
            defer { sut.close() }
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.sessionManager.setSessionId(UUID().uuidString)
            integration.applyRemoteConfig(remoteConfig: nil)
            sut.startSessionRecording(resumeCurrent: true)
            #expect(integration.isActive())

            replayQueue.add(snapshotEvent("opening_meta"))
            replayQueue.add(snapshotEvent("opening_full"))
            #expect(replayQueue.bufferDepth == 2)

            server.featureFlags = ["replay_late_flag": true]
            sut.reloadFeatureFlags()
            await waitUntil { integration.isBuffering == false }
            replayQueue.add(snapshotEvent("later_incremental"))

            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 3 }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 3)
        }

        @Test("a config reload lowering the minimum for a permitted session releases the held window")
        func reloadLoweringMinimumReleasesHeldWindow() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 600_000)
            defer { sut.close() }
            sut.sessionManager.setSessionId(UUID().uuidString)
            integration.applyRemoteConfig(remoteConfig: nil)
            replayQueue.add(snapshotEvent("opening_meta"))
            replayQueue.add(snapshotEvent("opening_full"))
            #expect(replayQueue.bufferDepth == 2)

            sut.remoteConfig?.setRecordingMinimumDurationForTesting(0)
            integration.applyRemoteConfig(remoteConfig: nil)
            replayQueue.add(snapshotEvent("later_incremental"))

            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 3 }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 3)
        }

        @Test("a config reload lowering the minimum and sampling the session out persists nothing")
        func reloadLoweringMinimumAndSamplingOutPersistsNothing() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 600_000)
            defer { sut.close() }
            sut.sessionManager.setSessionId(UUID().uuidString)
            integration.applyRemoteConfig(remoteConfig: nil)
            replayQueue.add(snapshotEvent("opening_meta"))
            replayQueue.add(snapshotEvent("opening_full"))

            sut.remoteConfig?.setRecordingMinimumDurationForTesting(0)
            sut.remoteConfig?.setRecordingSampleRateForTesting(0)
            integration.applyRemoteConfig(remoteConfig: nil)
            try await Task.sleep(nanoseconds: 50_000_000)

            #expect(!integration.isActive())
            #expect(replayQueue.depth == 0)
        }

        @Test("a session change does not restart a capturer the flag turned off")
        func sessionChangeAfterFlagOffKeepsCapturerStopped() async throws {
            // Session changes are watched for the whole install, so a stop caused by the flag
            // turning off must not be undone by the next session's sampling re-evaluation.
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(false)
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isActive() == false)

            sut.sessionManager.setSessionId(UUID().uuidString)

            #expect(integration.isActive() == false)
        }

        @Test("subsequent remote config that turns the flag back on resumes the capturer")
        func subsequentConfigFlagOnResumesCapturer() async throws {
            // After a prior remote config stopped the capturer for a flag-off, a later remote config
            // that satisfies the flag must resume the capturer for the current session.
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(false)
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isActive() == false)

            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(true)
            integration.applyRemoteConfig(remoteConfig: nil)

            #expect(integration.isActive() == true)
        }

        @Test("first remote config with flag off does not stop the capturer (linkedFlag race exemption)")
        func firstConfigFlagOffDoesNotStopCapturer() async throws {
            // Cached flag on → capturer recording. The very first /config evaluates the flag as off
            // (e.g. linkedFlag race — /flags hasn't merged it yet). Per spec Req 4, the first
            // delivery is exempt from stop(): the capturer keeps running and self-gates on the flag
            // so a subsequent /flags reload that satisfies the flag can resume without needing
            // start() to be called from elsewhere.
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            #expect(integration.isActive() == true)

            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(false)
            integration.applyRemoteConfig(remoteConfig: nil)

            #expect(integration.isActive() == true)
        }

        // MARK: - debugProperties()

        @Test("with no minimum duration configured, resolving the first remote config reports active, not stuck buffering")
        func noMinimumDurationConfiguredReportsActiveOnceResolved() async throws {
            // Regression: deriving "buffering" from !hasPassedMinimumDuration alone reported it forever
            // when no minimum duration was configured, since nothing ever flips that flag.
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            #expect(integration.isBuffering == true)
            var props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "buffering")

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { integration.isBuffering == false }

            props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "active")
            #expect(props["$sdk_debug_replay_flush_hold_reason"] == nil)
        }

        @Test("holding for remote config or minimum duration reports buffering with a hold reason, then active once resolved")
        func bufferingReportsHoldReasonThenActive() async throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 1)
            defer { sut.close() }

            var props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "buffering")
            #expect(props["$sdk_debug_replay_flush_hold_reason"] as? String == "awaiting_remote_config")
            #expect(props["$sdk_debug_replay_internal_buffer_length"] as? Int != nil)

            // bufferDuration is the span between the first and last buffered event, so the sleep must
            // sit between two adds (not after a single one) to actually exceed the 1ms minimum.
            replayQueue.add(snapshotEvent("1"))
            try await Task.sleep(nanoseconds: 20_000_000) // 20ms, well past the 1ms minimum duration
            replayQueue.add(snapshotEvent("2"))
            // While buffering the length is the held buffer, not the (still empty) persisted queue.
            #expect(integration.debugProperties()["$sdk_debug_replay_internal_buffer_length"] as? Int == 2)

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { integration.isBuffering == false }

            props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "active")
            #expect(props["$sdk_debug_replay_flush_hold_reason"] == nil)
        }

        @Test("stopping recording reports disabled and clears the hold reason")
        func stopClearsHoldReason() throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == true)

            var props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "buffering")
            #expect(props["$sdk_debug_replay_flush_hold_reason"] as? String == "below_minimum_duration")

            sut.stopSessionRecording()

            props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "disabled")
            #expect(props["$sdk_debug_replay_flush_hold_reason"] == nil)
            // An explicit stop is replay off: only the status survives.
            #expect(props["$sdk_debug_replay_capture_mode"] == nil)
            #expect(Set(props.keys) == ["$recording_status"])
        }

        @Test("uninstalling the replay integration reports disabled and clears the hold reason")
        func uninstallReportsDisabled() throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 600_000)

            replayQueue.add(snapshotEvent("1"))
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == true)

            var props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "buffering")
            #expect(props["$sdk_debug_replay_flush_hold_reason"] as? String == "below_minimum_duration")

            sut.close()

            props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "disabled")
            #expect(props["$sdk_debug_replay_flush_hold_reason"] == nil)
            // An uninstalled integration is replay off: only the status survives.
            #expect(props["$sdk_debug_replay_capture_mode"] == nil)
            #expect(Set(props.keys) == ["$recording_status"])
        }

        @Test("a cleared session reports disabled, matching isSessionReplayActive()")
        func clearedSessionReportsDisabled() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { integration.isBuffering == false }
            #expect(integration.debugProperties()["$recording_status"] as? String == "active")
            #expect(sut.isSessionReplayActive() == true)

            // Same state a backgrounded session timeout leaves: the session id is cleared while the
            // integration stays enabled, since the session-change handler ignores a nil id.
            sut.endSession()

            #expect(sut.isSessionReplayActive() == false)
            #expect(integration.debugProperties()["$recording_status"] as? String == "disabled")
        }

        @Test(
            "linked flag trigger status reflects whether a linkedFlag is configured and matched",
            arguments: [
                (linkedFlag: String?.none, flagActive: true, triggerStatus: "trigger_disabled", recordingStatus: "active"),
                (linkedFlag: "replay_linked_flag", flagActive: true, triggerStatus: "trigger_activated", recordingStatus: "active"),
                (linkedFlag: "replay_linked_flag", flagActive: false, triggerStatus: "trigger_pending", recordingStatus: "disabled"),
            ]
        )
        func linkedFlagTriggerStatus(linkedFlag: String?, flagActive: Bool, triggerStatus: String, recordingStatus: String) throws {
            let (sut, integration, _) = try makeSut(
                flagActive: flagActive, linkedFlag: linkedFlag, cachedLinkedFlagValue: flagActive
            )
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)

            let props = integration.debugProperties()
            #expect(props["$sdk_debug_replay_linked_flag_trigger_status"] as? String == triggerStatus)
            #expect(props["$recording_status"] as? String == recordingStatus)
        }

        @Test("crash context re-snapshots on recording transitions and omits point-in-time counters")
        func crashContextTracksRecordingStatus() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            let lock = NSLock()
            var latest: [String: Any]?
            let token = sut.onEventContextChanged.subscribe { context in
                lock.withLock { latest = context["event_properties"] as? [String: Any] }
            }
            func status() -> String? {
                lock.withLock { latest?["$recording_status"] as? String }
            }

            // Regression: the snapshot used to refresh only on identify/screen/register, so a crash
            // after the first /config resolved still reported the setup-time "buffering".
            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { status() == "active" }
            let active = try #require(lock.withLock { latest })
            #expect(active["$recording_status"] as? String == "active")
            #expect(active["$sdk_debug_session_start"] != nil)
            #expect(active["$sdk_debug_pending_queue_size"] == nil)
            #expect(active["$sdk_debug_replay_internal_buffer_length"] == nil)

            sut.stopSessionRecording()
            await waitUntil { status() == "disabled" }
            #expect(status() == "disabled")
            let stopped = try #require(lock.withLock { latest })
            #expect(Set(stopped.keys.filter { $0 == "$recording_status" || $0.hasPrefix("$sdk_debug_") }) == ["$recording_status"])

            withExtendedLifetime(token) {}
        }

        @Test("crash context re-snapshots after a lazy replay install via startSessionRecording()")
        func crashContextAfterLazyInstall() async throws {
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = false
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableRemoteConfigForTesting = true
            let storage = PostHogStorage(config)
            storage.setDictionary(forKey: .remoteConfig, contents: ["sessionRecording": ["endpoint": "/s/"]])
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            let lock = NSLock()
            var latest: [String: Any]?
            let token = sut.onEventContextChanged.subscribe { context in
                lock.withLock { latest = context["event_properties"] as? [String: Any] }
            }

            // Regression: install() ran start() (and its snapshot) before the SDK's `replayIntegration`
            // was assigned, so the persisted crash context stayed "disabled" after a lazy install.
            sut.startSessionRecording()
            await waitUntil { lock.withLock { latest?["$recording_status"] as? String } == "buffering" }
            #expect(lock.withLock { latest?["$recording_status"] as? String } == "buffering")

            withExtendedLifetime(token) {}
        }

        @Test("crash context re-snapshots when an event activates a group that lowers the minimum while recording")
        func crashContextAfterActivationWhileRecording() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true, triggerGroups: [
                ["id": "always", "sampleRate": 1, "minDurationMs": 600_000, "conditions": ["matchType": "any"]],
                ["id": "purchase", "sampleRate": 1, "minDurationMs": 0,
                 "conditions": ["matchType": "any", "events": [["name": "purchase"]]]],
            ])
            defer { sut.close() }

            let lock = NSLock()
            var latest: [String: Any]?
            let token = sut.onEventContextChanged.subscribe { context in
                lock.withLock { latest = context["event_properties"] as? [String: Any] }
            }
            func status() -> String? {
                lock.withLock { latest?["$recording_status"] as? String }
            }

            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isActive())
            #expect(integration.debugProperties()["$recording_status"] as? String != "active")
            await waitUntil { status() != nil }
            #expect(status() != "active")

            sut.capture("purchase")

            #expect(integration.debugProperties()["$recording_status"] as? String == "active")
            await waitUntil(timeout: 1) { status() == "active" }
            #expect(status() == "active")

            withExtendedLifetime(token) {}
        }

        // MARK: - sessionReplayDebugProperties() SPI

        @Test("sessionReplayDebugProperties() returns the same replay debug keys and values a captured event carries")
        func spiGetterMatchesCapturedEventReplayKeys() throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            // Hold in below_minimum_duration with one buffered snapshot so status, hold reason and
            // buffer length are all non-default and stable across the two reads.
            replayQueue.add(snapshotEvent("1"))
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == true)

            let lock = NSLock()
            var capturedProperties: [String: Any]?
            sut.config.setBeforeSend { event in
                lock.withLock { capturedProperties = event.properties }
                return event
            }
            // A custom event would carry only the required keys.
            sut.screen("test screen")

            let eventProperties = try #require(lock.withLock { capturedProperties })
            let eventReplayKeys = eventProperties.filter { key, _ in
                key == "$recording_status" || key.hasPrefix("$sdk_debug_replay_")
            }
            let spiProperties = sut.sessionReplayDebugProperties()

            #expect(spiProperties["$recording_status"] as? String == "buffering")
            #expect(spiProperties["$sdk_debug_replay_flush_hold_reason"] as? String == "below_minimum_duration")
            #expect(spiProperties["$sdk_debug_replay_internal_buffer_length"] as? Int == 1)
            #expect(NSDictionary(dictionary: spiProperties) == NSDictionary(dictionary: eventReplayKeys))
        }

        @Test("a custom event carries every required key from the installed integration, and none of the gated ones")
        func customEventCarriesRequiredKeysFromIntegration() throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            // Buffering with one held snapshot, so the required keys carry values the
            // no-integration fallback could not produce.
            replayQueue.add(snapshotEvent("1"))
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isBuffering == true)

            let lock = NSLock()
            var capturedProperties: [String: Any]?
            sut.config.setBeforeSend { event in
                lock.withLock { capturedProperties = event.properties }
                return event
            }
            sut.capture("custom event")

            let props = try #require(lock.withLock { capturedProperties })

            #expect(props["$recording_status"] as? String == "buffering")
            #expect(props["$sdk_debug_replay_internal_buffer_length"] as? Int == 1)
            #expect(props["$sdk_debug_replay_event_trigger_status"] as? String != nil)
            #expect(props["$sdk_debug_replay_linked_flag_trigger_status"] as? String != nil)
            #expect(props["$sdk_debug_pending_queue_size"] == nil)

            #expect(props["$sdk_debug_replay_flush_hold_reason"] == nil)
            #expect(props["$sdk_debug_replay_capture_mode"] == nil)
            #expect(props["$sdk_debug_replay_pending_trigger_conditions"] == nil)
            #expect(props["$sdk_debug_session_start"] == nil)
        }

        @Test("sessionReplayDebugProperties() returns an empty map when the replay integration is not installed")
        func spiGetterIsEmptyWithoutReplayIntegration() {
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = false
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableRemoteConfigForTesting = true
            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            #expect(sut.getReplayIntegration() == nil)
            #expect(sut.sessionReplayDebugProperties().isEmpty)
        }

        @Test("capturing debug properties concurrently with stop() and close() never produces a torn read")
        func concurrentStopWhileCapturing() throws {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: 1)

            replayQueue.add(snapshotEvent("1"))
            integration.applyRemoteConfig(remoteConfig: nil)

            let resultsLock = NSLock()
            var samples: [(status: String?, bufferLength: Int?)] = []

            let group = DispatchGroup()
            let captureQueue = DispatchQueue(label: "test.concurrent-debug-properties", attributes: .concurrent)
            let iterations = 200

            for _ in 0 ..< iterations {
                group.enter()
                captureQueue.async {
                    defer { group.leave() }
                    // The status comes from `bufferingLock` and the buffer length from the replay
                    // queue's own lock, so one call pairs two acquisitions — where a torn read would
                    // show up. Only the shape of each value is asserted: a concurrent stop() may
                    // legitimately land between the two reads, so asserting a relation between them
                    // would flake.
                    let props = integration.debugProperties()
                    let sample = (
                        status: props["$recording_status"] as? String,
                        bufferLength: props["$sdk_debug_replay_internal_buffer_length"] as? Int
                    )
                    resultsLock.withLock { samples.append(sample) }
                }
            }

            sut.stopSessionRecording()
            sut.close()

            group.wait()

            #expect(samples.count == iterations)
            #expect(samples.allSatisfy { $0.status == "active" || $0.status == "buffering" || $0.status == "disabled" })
            // The status and buffer length come from one gated read: replay off reports the status alone.
            #expect(samples.allSatisfy { $0.status == "disabled" || ($0.bufferLength ?? -1) >= 0 })
        }

        // MARK: - Replay off gating

        private func replayKeys(_ properties: [String: Any]) -> Set<String> {
            Set(properties.keys.filter { $0 == "$recording_status" || $0.hasPrefix("$sdk_debug_") })
        }

        private func expectOnlyRecordingStatus(_ properties: [String: Any], sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(properties["$recording_status"] as? String == "disabled", sourceLocation: sourceLocation)
            #expect(replayKeys(properties) == ["$recording_status"], sourceLocation: sourceLocation)
        }

        private func expectFullDebugKeys(_ properties: [String: Any], sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(properties["$recording_status"] != nil, sourceLocation: sourceLocation)
            #expect(properties["$sdk_debug_replay_capture_mode"] != nil, sourceLocation: sourceLocation)
            #expect(properties["$sdk_debug_replay_linked_flag_trigger_status"] != nil, sourceLocation: sourceLocation)
            #expect(properties["$sdk_debug_replay_event_trigger_status"] != nil, sourceLocation: sourceLocation)
            #expect(properties["$sdk_debug_replay_internal_buffer_length"] != nil, sourceLocation: sourceLocation)
        }

        private func fetchRemoteConfig(_ sut: PostHogSDK) async throws {
            let remoteConfig = try #require(sut.remoteConfig)
            await withCheckedContinuation { continuation in
                remoteConfig.reloadRemoteConfig { _ in continuation.resume() }
            }
        }

        private func captureProperties(_ sut: PostHogSDK, _ capture: () -> Void) -> [String: Any] {
            let lock = NSLock()
            var captured: [String: Any] = [:]
            sut.config.setBeforeSend { event in
                lock.withLock { captured = event.properties }
                return event
            }
            capture()
            return lock.withLock { captured }
        }

        @Test("an explicit stop reports only the recording status, and starting again restores every key")
        func explicitStopSendsOnlyStatusThenStartRestoresKeys() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { integration.isBuffering == false }
            expectFullDebugKeys(integration.debugProperties())

            sut.stopSessionRecording()
            expectOnlyRecordingStatus(integration.debugProperties())

            sut.startSessionRecording()
            await waitUntil { integration.isActive() }
            expectFullDebugKeys(integration.debugProperties())
        }

        @Test("an explicit stop of a manually started recording reports only the recording status")
        func explicitStopAfterManualStartSendsOnlyStatus() throws {
            let sut = getSut(flagActive: true, sessionReplay: false)
            defer { sut.close() }

            sut.startSessionRecording()
            let integration = try #require(sut.getReplayIntegration())
            expectFullDebugKeys(integration.debugProperties())

            sut.stopSessionRecording()
            expectOnlyRecordingStatus(integration.debugProperties())

            sut.startSessionRecording()
            expectFullDebugKeys(integration.debugProperties())
        }

        @Test("an internal stop from re-sampling keeps every key")
        func internalSamplingStopKeepsKeys() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { integration.isBuffering == false }
            #expect(integration.isActive() == true)

            sut.remoteConfig?.setRecordingSampleRateForTesting(0)
            integration.applyRemoteConfig(remoteConfig: nil)

            #expect(integration.isActive() == false)
            let props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "disabled")
            expectFullDebugKeys(props)
        }

        @Test("an internal stop from a session rotation keeps every key")
        func internalSessionRotationStopKeepsKeys() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { integration.isBuffering == false }
            #expect(integration.isActive() == true)

            sut.remoteConfig?.setRecordingSampleRateForTesting(0)
            sut.sessionManager.setSessionId(UUID().uuidString)
            await waitUntil { !integration.isActive() }

            #expect(integration.isActive() == false)
            let props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "disabled")
            expectFullDebugKeys(props)
        }

        @Test("a /config with sessionRecording false reports only the recording status, and true restores every key")
        func remoteSessionRecordingFalseSendsOnlyStatus() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            server.returnReplay = false
            try await fetchRemoteConfig(sut)
            expectOnlyRecordingStatus(integration.debugProperties())

            server.returnReplay = true
            try await fetchRemoteConfig(sut)
            expectFullDebugKeys(integration.debugProperties())
        }

        @Test("the mobile recordings quota limit reports only the recording status, other quota limits do not, lifting restores", arguments: [
            (["mobile_recordings"], true),
            (["feature_flags"], false),
        ] as [([String], Bool)])
        func quotaLimitedSendsOnlyStatus(quotaLimited: [String], expectedOff: Bool) async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            server.returnReplay = true
            server.remoteConfigQuotaLimited = quotaLimited
            try await fetchRemoteConfig(sut)

            if expectedOff {
                expectOnlyRecordingStatus(integration.debugProperties())
            } else {
                expectFullDebugKeys(integration.debugProperties())
            }

            server.remoteConfigQuotaLimited = nil
            try await fetchRemoteConfig(sut)
            expectFullDebugKeys(integration.debugProperties())
        }

        @Test("a sampled-out session keeps every key even after a /config has been fetched")
        func sampledOutKeepsTriggerKeys() throws {
            let (sut, integration, _) = try makeSut(flagActive: true, sampleRate: 0)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)

            let props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "disabled")
            #expect(integration.isActive() == false)
            expectFullDebugKeys(props)
        }

        @Test("a pending linked flag keeps every key")
        func linkedFlagPendingKeepsKeys() throws {
            let (sut, integration, _) = try makeSut(
                flagActive: false, linkedFlag: "replay_linked_flag", cachedLinkedFlagValue: false
            )
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)

            let props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "disabled")
            #expect(props["$sdk_debug_replay_linked_flag_trigger_status"] as? String == "trigger_pending")
            #expect(props["$sdk_debug_replay_pending_trigger_conditions"] as? [String] == ["linked_flag"])
            expectFullDebugKeys(props)
        }

        @Test("a pending event trigger keeps every key")
        func eventTriggerPendingKeepsKeys() throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: ["sessionRecording": ["eventTriggers": ["purchase_completed"]]])
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)

            let props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "disabled")
            #expect(props["$sdk_debug_replay_event_trigger_status"] as? String == "trigger_pending")
            #expect(props["$sdk_debug_replay_pending_trigger_conditions"] as? [String] == ["event_trigger"])
            expectFullDebugKeys(props)
        }

        @Test("awaiting the first remote config keeps every key")
        func awaitingFirstRemoteConfigKeepsKeys() throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            let props = integration.debugProperties()
            #expect(props["$recording_status"] as? String == "buffering")
            expectFullDebugKeys(props)
        }

        @Test("a failed first fetch with no cached config keeps every key")
        func failedFirstFetchWithNoCacheKeepsKeys() throws {
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = true
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableRemoteConfigForTesting = true
            PostHogStorage(config).reset()
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)

            let integration = try #require(sut.getReplayIntegration())
            expectFullDebugKeys(integration.debugProperties())
        }

        @Test("reset() on a replay-on project does not report replay as remotely off")
        func resetDoesNotReportRemoteOff() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            server.returnReplay = true
            try await fetchRemoteConfig(sut)
            integration.applyRemoteConfig(remoteConfig: nil)

            sut.reset()

            expectFullDebugKeys(integration.debugProperties())
        }

        @Test("the crash-context snapshot is gated while replay is off and restored when it is back on", arguments: [false, true])
        func crashContextSnapshotIsGatedWhileOff(sampledOut: Bool) async throws {
            let (sut, integration, _) = try makeSut(flagActive: true, sampleRate: sampledOut ? 0 : nil)
            defer { sut.close() }

            let lock = NSLock()
            var latest: [String: Any]?
            let token = sut.onEventContextChanged.subscribe { context in
                lock.withLock { latest = context["event_properties"] as? [String: Any] }
            }
            func snapshotKeys() -> Set<String>? {
                lock.withLock { latest }.map { replayKeys($0) }
            }

            integration.applyRemoteConfig(remoteConfig: nil)
            sut.register(["probe": 1])
            await waitUntil { snapshotKeys()?.contains("$sdk_debug_session_start") == true }
            let full = try #require(lock.withLock { latest })
            #expect(full["$sdk_debug_session_start"] != nil)
            #expect(full["$sdk_debug_replay_capture_mode"] != nil)
            #expect(full["$recording_status"] as? String == (sampledOut ? "disabled" : "active"))

            sut.stopSessionRecording()
            await waitUntil { snapshotKeys() == ["$recording_status"] }
            let stopped = try #require(lock.withLock { latest })
            #expect(stopped["$recording_status"] as? String == "disabled")
            #expect(replayKeys(stopped) == ["$recording_status"])

            sut.startSessionRecording()
            await waitUntil { snapshotKeys()?.contains("$sdk_debug_session_start") == true }
            let restarted = try #require(lock.withLock { latest })
            #expect(restarted["$sdk_debug_session_start"] != nil)
            #expect(restarted["$sdk_debug_replay_capture_mode"] != nil)

            withExtendedLifetime(token) {}
        }

        @Test("sessionReplayDebugProperties() returns only the recording status while replay is off, the full map when on")
        func spiDebugPropertiesAreGatedWhileOff() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            integration.applyRemoteConfig(remoteConfig: nil)
            await waitUntil { integration.isBuffering == false }
            let on = sut.sessionReplayDebugProperties()
            #expect(on["$recording_status"] as? String == "active")
            #expect(on["$sdk_debug_replay_capture_mode"] != nil)
            #expect(on["$sdk_debug_replay_internal_buffer_length"] != nil)

            sut.stopSessionRecording()
            #expect(NSDictionary(dictionary: sut.sessionReplayDebugProperties()) == ["$recording_status": "disabled"])

            sut.startSessionRecording()
            #expect(sut.sessionReplayDebugProperties()["$sdk_debug_replay_capture_mode"] != nil)

            server.returnReplay = false
            try await fetchRemoteConfig(sut)
            #expect(NSDictionary(dictionary: sut.sessionReplayDebugProperties()) == ["$recording_status": "disabled"])
        }

        @Test("a remote off keeps the replay keys while the recorder is still running, and drops them once it stops")
        func remoteOffKeepsKeysUntilRecorderStops() throws {
            let sut = getSut(flagActive: true, cachedSessionRecording: false)
            defer { sut.close() }
            let integration = try #require(sut.getReplayIntegration())

            integration.applyRemoteConfig(remoteConfig: nil)
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(true)
            #expect(integration.isActive() == true)

            #expect(sut.isSessionReplayActive() == true)
            let running = captureProperties(sut) { sut.screen("in the gap") }
            #expect(running["$recording_status"] as? String != "disabled")
            #expect(running["$sdk_debug_replay_capture_mode"] != nil)

            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(false)
            integration.applyRemoteConfig(remoteConfig: ["sessionRecording": false])
            #expect(integration.isActive() == false)

            #expect(sut.isSessionReplayActive() == false)
            let stopped = captureProperties(sut) { sut.screen("after stop") }
            #expect(stopped["$recording_status"] as? String == "disabled")
            #expect(stopped["$sdk_debug_replay_capture_mode"] == nil)
        }

        @Test("an event captured while replay is remotely off does not consume the optional bundle window")
        func remoteOffEventDoesNotConsumeBundleWindow() async throws {
            let (sut, integration, _) = try makeSut(flagActive: true)
            defer { sut.close() }

            server.returnReplay = false
            try await fetchRemoteConfig(sut)
            let whileOff = captureProperties(sut) { sut.screen("while off") }
            #expect(whileOff["$recording_status"] as? String == "disabled")
            #expect(replayKeys(whileOff) == ["$recording_status"])

            server.returnReplay = true
            try await fetchRemoteConfig(sut)
            await waitUntil { integration.isActive() }

            let props = captureProperties(sut) { sut.screen("after on") }
            expectFullDebugKeys(props)
            #expect(props["$sdk_debug_session_start"] != nil)
        }

        // MARK: - Minimum duration override (hybrid hosts)

        /// A running recorder past the first `/config`, holding on the remote config minimum.
        private func overrideSut(minimumDurationMilliseconds: Int) throws -> (sut: PostHogSDK, integration: PostHogReplayIntegration, replayQueue: PostHogReplayQueue) {
            let (sut, integration, replayQueue) = try makeSut(flagActive: true, minimumDurationMilliseconds: minimumDurationMilliseconds)
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.sessionManager.setSessionId(UUID().uuidString)
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isActive())
            return (sut, integration, replayQueue)
        }

        @Test("a minimum duration override above the remote config minimum keeps holding")
        func minimumDurationOverrideAboveRemoteKeepsHolding() async throws {
            let (sut, integration, replayQueue) = try overrideSut(minimumDurationMilliseconds: 300)
            defer { sut.close() }

            sut.setSessionReplayMinimumDuration(600_000)
            replayQueue.add(snapshotEvent("1"))
            try await Task.sleep(nanoseconds: 500_000_000)
            replayQueue.add(snapshotEvent("2"))

            // The window already spans the remote 300 ms, so only the override holds it.
            #expect(integration.isBuffering == true)
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)
        }

        @Test("lowering the minimum duration override releases the held window")
        func loweringMinimumDurationOverrideReleasesHeldWindow() throws {
            let (sut, integration, replayQueue) = try overrideSut(minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))
            #expect(replayQueue.bufferDepth == 2)

            sut.setSessionReplayMinimumDuration(0)

            #expect(integration.isBuffering == false)
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 2)
        }

        @Test("a minimum duration override of 0 holds nothing, across a session change")
        func zeroMinimumDurationOverrideHoldsNothing() async throws {
            let (sut, integration, replayQueue) = try overrideSut(minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            sut.setSessionReplayMinimumDuration(0)
            replayQueue.add(snapshotEvent("1"))
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 1)

            sut.sessionManager.setSessionId(UUID().uuidString)
            #expect(integration.isBuffering == false)
        }

        @Test("a minimum duration override set while close() runs does not survive into the next setup")
        func minimumDurationOverrideRacingCloseIsDropped() throws {
            let (sut, _, _) = try overrideSut(minimumDurationMilliseconds: 600_000)
            defer { sut.close() }
            let config = sut.config

            sut.onMinimumDurationCheckedForTesting = { sut.close() }
            sut.setSessionReplayMinimumDuration(5_000)
            sut.onMinimumDurationCheckedForTesting = nil
            #expect(sut.sessionReplayMinimumDurationOverride == nil)

            PostHogReplayIntegration.clearInstalls()
            sut.setup(config)
            #expect(sut.sessionReplayMinimumDurationOverride == nil)
        }

        @Test("a minimum raised after snapshots persisted directly holds nothing for the rest of the session")
        func minimumRaisedAfterDirectPersistHoldsNothing() throws {
            let (sut, integration, replayQueue) = try overrideSut(minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            sut.setSessionReplayMinimumDuration(0)
            replayQueue.add(snapshotEvent("1"))
            #expect(replayQueue.depth == 1)

            sut.setSessionReplayMinimumDuration(600_000)
            replayQueue.add(snapshotEvent("2"))

            #expect(integration.isBuffering == false)
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 2)

            sut.sessionManager.setSessionId(UUID().uuidString)
            #expect(replayQueue.depth == 2)
            #expect(integration.isBuffering == true)
        }

        @Test("a snapshot added while a direct write is in flight under a raised minimum is not stranded")
        func snapshotDuringInFlightDirectWriteIsNotStranded() throws {
            let (sut, integration, replayQueue) = try overrideSut(minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            sut.setSessionReplayMinimumDuration(0)
            let second = snapshotEvent("2")
            replayQueue.onDirectRouteForTesting = {
                replayQueue.onDirectRouteForTesting = nil
                sut.setSessionReplayMinimumDuration(600_000)
                replayQueue.add(second)
            }
            replayQueue.add(snapshotEvent("1"))

            #expect(integration.isBuffering == false)
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 2)

            sut.sessionManager.setSessionId(UUID().uuidString)
            #expect(replayQueue.depth == 2)
        }

        @Test("clearing the minimum duration override goes back to the remote config minimum")
        func clearingMinimumDurationOverrideRestoresRemote() throws {
            let (sut, integration, replayQueue) = try overrideSut(minimumDurationMilliseconds: 600_000)
            defer { sut.close() }

            sut.setSessionReplayMinimumDuration(0)
            #expect(integration.isBuffering == false)

            sut.setSessionReplayMinimumDuration(nil)
            #expect(integration.isBuffering == true)
            replayQueue.add(snapshotEvent("1"))
            #expect(replayQueue.bufferDepth == 1)
            #expect(replayQueue.depth == 0)
        }

        @Test("a cleared minimum duration override leaves native trigger groups in charge")
        func clearedMinimumDurationOverrideKeepsTriggerGroups() async throws {
            let (sut, integration, replayQueue) = try await holdingSut()
            defer { sut.close() }

            sut.setSessionReplayMinimumDuration(-1)
            sut.setSessionReplayMinimumDuration(600_000)
            sut.setSessionReplayMinimumDuration(nil)
            #expect(integration.isBuffering == true)
            #expect(replayQueue.bufferDepth == 2)

            sut.capture("purchase")
            await waitUntil { integration.isBuffering == false }
            replayQueue.add(snapshotEvent("later_incremental"))

            await waitUntil { replayQueue.bufferDepth == 0 && replayQueue.depth == 3 }
            #expect(replayQueue.depth == 3)
        }

        /// The override is set while replay is not installed yet; the first manual start installs it.
        private func lateInstallSut(
            minimumDurationMilliseconds: Int? = nil,
            setOverride: (PostHogSDK) -> Void
        ) throws -> (sut: PostHogSDK, integration: PostHogReplayIntegration, replayQueue: PostHogReplayQueue) {
            let sut = getSut(flagActive: true, minimumDurationMilliseconds: minimumDurationMilliseconds, sessionReplay: false)
            #expect(sut.getReplayIntegration() == nil)
            setOverride(sut)

            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.sessionManager.setSessionId(UUID().uuidString)
            sut.startSessionRecording()
            let integration = try #require(sut.getReplayIntegration())
            integration.applyRemoteConfig(remoteConfig: nil)
            #expect(integration.isActive())
            return (sut, integration, try #require(sut.replayQueue))
        }

        @Test("a minimum duration override set before replay is installed holds the buffer once it starts")
        func minimumDurationOverrideBeforeInstallHolds() throws {
            let (sut, integration, replayQueue) = try lateInstallSut { $0.setSessionReplayMinimumDuration(600_000) }
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))

            #expect(integration.isBuffering == true)
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)
        }

        @Test("a minimum duration override of 0 set before replay is installed beats the remote config minimum")
        func zeroMinimumDurationOverrideBeforeInstallHoldsNothing() throws {
            let (sut, integration, replayQueue) = try lateInstallSut(minimumDurationMilliseconds: 600_000) {
                $0.setSessionReplayMinimumDuration(0)
            }

            replayQueue.add(snapshotEvent("1"))

            #expect(integration.isBuffering == false)
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 1)

            sut.close()
            #expect(sut.sessionReplayMinimumDurationOverride == nil)
        }

        @Test("clearing the minimum duration override before replay is installed keeps the remote config minimum")
        func clearedMinimumDurationOverrideBeforeInstallRestoresRemote() throws {
            let (sut, integration, replayQueue) = try lateInstallSut(minimumDurationMilliseconds: 600_000) {
                $0.setSessionReplayMinimumDuration(0)
                $0.setSessionReplayMinimumDuration(nil)
            }
            defer { sut.close() }

            replayQueue.add(snapshotEvent("1"))

            #expect(integration.isBuffering == true)
            #expect(replayQueue.bufferDepth == 1)
            #expect(replayQueue.depth == 0)
        }

        @Test("a minimum duration override survives a replay uninstall and reinstall")
        func minimumDurationOverrideSurvivesReinstall() throws {
            let (sut, _, _) = try lateInstallSut(minimumDurationMilliseconds: 600_000) {
                $0.setSessionReplayMinimumDuration(0)
            }
            defer { sut.close() }

            sut.optOut()
            #expect(sut.getReplayIntegration() == nil)
            sut.optIn()

            let integration = try #require(sut.getReplayIntegration())
            integration.applyRemoteConfig(remoteConfig: nil)
            let replayQueue = try #require(sut.replayQueue)
            replayQueue.add(snapshotEvent("1"))

            #expect(integration.isBuffering == false)
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 1)
        }

        @Test("a screen seen before replay is installed counts when the first start installs it")
        func screenSeenBeforeInstallCountsAtFirstStart() throws {
            let checkoutGroup: [String: Any] = [
                "id": "checkout", "sampleRate": 1,
                "conditions": ["matchType": "any", "urls": [["url": "Checkout", "matching": "regex"]]],
            ]
            let sut = getSut(flagActive: true, triggerGroups: [checkoutGroup], sessionReplay: false)
            defer { sut.close() }
            #expect(sut.getReplayIntegration() == nil)

            sut.screen("Checkout")
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.startSessionRecording(resumeCurrent: true)

            let integration = try #require(sut.getReplayIntegration())
            #expect(integration.isActive())
        }

        @Test("a screen seen before replay is installed applies its group's minimum duration at the first start")
        func screenSeenBeforeInstallAppliesGroupMinimum() throws {
            let checkoutGroup: [String: Any] = [
                "id": "checkout", "sampleRate": 1, "minDurationMs": 600_000,
                "conditions": ["matchType": "any", "urls": [["url": "Checkout", "matching": "regex"]]],
            ]
            let sut = getSut(flagActive: true, triggerGroups: [checkoutGroup], sessionReplay: false)
            defer { sut.close() }

            sut.screen("Checkout")
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)
            sut.startSessionRecording(resumeCurrent: true)

            let integration = try #require(sut.getReplayIntegration())
            let replayQueue = try #require(sut.replayQueue)
            #expect(integration.isActive())

            replayQueue.add(snapshotEvent("1"))
            replayQueue.add(snapshotEvent("2"))

            #expect(integration.isBuffering == true)
            #expect(replayQueue.bufferDepth == 2)
            #expect(replayQueue.depth == 0)
        }
    }
#endif

#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @_spi(PostHogInternal) @testable import PostHog
    import Testing

    // https://github.com/PostHog/posthog-android/issues/1037
    @Suite("Session Replay after a failed first remote config", .serialized, .resetsGlobalState)
    final class PostHogSessionReplayFailedFirstRemoteConfigTests {
        let server = MockPostHogServer()
        let lifecycle = MockApplicationLifecyclePublisher()

        init() {
            DI.main.appLifecyclePublisher = lifecycle
            server.returnReplay = true
            server.start()
        }

        deinit {
            server.stop()
            DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared
        }

        @Test("replay starts when the app comes to the foreground after a failed first remote config")
        func replayStartsOnForeground() async {
            server.return500 = true
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = true
            #if !SWIFT_PACKAGE || Surveys
                config.surveys = false
            #endif
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            defer { sut.close() }
            await waitUntil { sut.remoteConfig?.hasRemoteConfigRetryPending == true }
            #expect(!sut.isSessionReplayActive())

            server.return500 = false
            lifecycle.simulateAppDidBecomeActive()
            await waitUntil { sut.isSessionReplayActive() }

            #expect(sut.isSessionReplayActive())
        }

        @Test("linked-flag replay starts when the app comes to the foreground after a failed first remote config")
        func replayStartsOnForegroundLinkedFlag() async {
            server.return500 = true
            server.returnReplayWithVariant = true
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = true
            #if !SWIFT_PACKAGE || Surveys
                config.surveys = false
            #endif
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            defer { sut.close() }
            await waitUntil { sut.remoteConfig?.hasRemoteConfigRetryPending == true }
            // setup() normally runs on the main thread, so replay hears the failed first load.
            sut.remoteConfig?.onFeatureFlagsLoaded.invoke(nil)
            #expect(!sut.isSessionReplayActive())

            server.return500 = false
            lifecycle.simulateAppDidBecomeActive()
            await waitUntil { sut.remoteConfig?.isSessionReplayFlagActive() == true }
            await waitUntil(timeout: 2) { sut.isSessionReplayActive() }

            #expect(sut.remoteConfig?.isSessionReplayFlagActive() == true)
            #expect(sut.isSessionReplayActive())
        }

        @Test("a second remote config before the flags load doesn't stop linked-flag replay")
        func secondRemoteConfigBeforeFlagsKeepsLinkedFlagReplay() async {
            server.return500 = true
            server.returnReplayWithVariant = true
            server.flagsResponseDelay = 0.5
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = true
            #if !SWIFT_PACKAGE || Surveys
                config.surveys = false
            #endif
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            defer { sut.close() }
            await waitUntil { sut.remoteConfig?.hasRemoteConfigRetryPending == true }
            sut.remoteConfig?.onFeatureFlagsLoaded.invoke(nil)

            server.return500 = false
            lifecycle.simulateAppDidBecomeActive()
            await waitUntil { sut.remoteConfig?.getRemoteConfig() != nil }
            await withCheckedContinuation { continuation in
                sut.remoteConfig?.reloadRemoteConfig { _ in continuation.resume() }
            }
            await waitUntil(timeout: 3) { sut.isSessionReplayActive() }

            #expect(sut.isSessionReplayActive())
        }

        @Test("a remote config after the flags load still stops linked-flag replay")
        func remoteConfigAfterFlagsStopsLinkedFlagReplay() async throws {
            server.returnReplayWithVariant = true
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = true
            #if !SWIFT_PACKAGE || Surveys
                config.surveys = false
            #endif
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            defer { sut.close() }
            await waitUntil { sut.isSessionReplayActive() && sut.remoteConfig?.getRemoteConfig() != nil }
            let integration = try #require(sut.getReplayIntegration())

            integration.applyRemoteConfig(remoteConfig: nil)
            sut.remoteConfig?.onFeatureFlagsLoaded.invoke(nil)
            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(false)
            integration.applyRemoteConfig(remoteConfig: nil)

            #expect(integration.isActive() == false)
        }
    }
#endif
