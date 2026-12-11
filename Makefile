.PHONY: testSurveyUI build buildSdk buildExamples format swiftLint swiftFormat swiftLintCheck swiftFormatCheck installSwiftLint installSwiftFormat test testUploadSymbols recordEventShapeSnapshots testDowngradeCompatibility checkTestRegistration checkLibwebpSymbolPrefix testOniOSSimulator testOnMacSimulator maskSnapshots recordMaskSnapshots gpuMaskSnapshots recordGPUMaskSnapshots gpuMaskBenchmarks checkMaskSnapshotRuntime lint bootstrap api apiCheck apiUpdate buildIOS buildSdkSpm buildSdkSpmNoTraits buildTestsSpmTraitsIOS testNoTraits

build: buildSdk buildExamples

buildIOS:
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHog -destination generic/platform=ios | xcpretty #ios

buildSdk:
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHog -destination generic/platform=ios | xcpretty #ios
	$(MAKE) buildSdkSpm #macOS
	$(MAKE) buildSdkSpmNoTraits #macOS + iOS, package traits off
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHog -destination generic/platform=macos | xcpretty #macOS
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHog -destination 'platform=macOS,variant=Mac Catalyst' | xcpretty #Mac Catalyst
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHog -destination generic/platform=tvos | xcpretty #tvOS
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHog -destination generic/platform=watchos | xcpretty #watchOS
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHog -destination generic/platform=xros | xcpretty #visionOS

buildSdkSpm:
	set -o pipefail && xcrun swift build --arch arm64

# Builds with every package trait off, so libwebp and PLCrashReporter are not compiled or linked.
# The iOS build covers the WebP gate, which macOS compiles out.
buildSdkSpmNoTraits:
	set -o pipefail && xcrun swift build --target PostHog --arch arm64 --disable-default-traits #macOS
	set -o pipefail && xcrun swift build --target PostHog --disable-default-traits --triple arm64-apple-ios15.0 --sdk "$$(xcrun --sdk iphoneos --show-sdk-path)" #iOS

# Compiles the iOS test target with traits off and with each trait on its own, so trait-gated SDK code and
# the tests that use it stay in sync. `make test` runs on macOS, which compiles out the iOS-only code.
buildTestsSpmTraitsIOS:
	set -o pipefail && xcrun swift build --build-tests --disable-default-traits --triple arm64-apple-ios15.0-simulator --sdk "$$(xcrun --sdk iphonesimulator --show-sdk-path)" -Xswiftc -DTESTING
	set -o pipefail && xcrun swift build --build-tests --traits CrashReporting --triple arm64-apple-ios15.0-simulator --sdk "$$(xcrun --sdk iphonesimulator --show-sdk-path)" -Xswiftc -DTESTING
	set -o pipefail && xcrun swift build --build-tests --traits SessionReplay --triple arm64-apple-ios15.0-simulator --sdk "$$(xcrun --sdk iphonesimulator --show-sdk-path)" -Xswiftc -DTESTING
	set -o pipefail && xcrun swift build --build-tests --traits Surveys --triple arm64-apple-ios15.0-simulator --sdk "$$(xcrun --sdk iphonesimulator --show-sdk-path)" -Xswiftc -DTESTING

buildExamples: \
	buildExamplesPlatforms \
	buildExampleXCFramework \

buildExamplesPlatforms:
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExample -destination generic/platform=ios | xcpretty #ios
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExampleVisionOS -destination generic/platform=xros | xcpretty #visionOS
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogObjCExample -destination generic/platform=ios | xcpretty #ObjC
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExampleMacOS -destination generic/platform=macos | xcpretty #macOS
	set -o pipefail && xcrun xcodebuild clean build -scheme 'PostHogExampleWatchOS Watch App' -destination generic/platform=watchos | xcpretty #watchOS
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExampleTvOS -destination generic/platform=tvos | xcpretty #watchOS
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExampleWithSPM -destination generic/platform=ios | xcpretty #SPM
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExampleAutocapture -destination generic/platform=ios | xcpretty #Autocapture
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExampleStoryboard -destination generic/platform=ios | xcpretty #Storyboard
	set -o pipefail && xcrun xcodebuild clean build -scheme PostHogExampleWithSPM -destination 'platform=macOS,variant=Mac Catalyst' | xcpretty #Mac Catalyst SPM

buildExampleXCFramework:
	./PostHogExampleExternalSDK/build_xcframework.sh
	set -o pipefail && xcrun xcodebuild clean build \
		-project ./PostHogExampleExternalSDK/SDKClient/PostHogExampleExternalSDKClient.xcodeproj \
		-scheme ExternalSDKClient \
		-destination "generic/platform=iOS Simulator" | xcpretty

format: swiftLint swiftFormat

installSwiftLint:
	@if ! command -v swiftlint >/dev/null 2>&1; then \
		brew install swiftlint; \
	fi

installSwiftFormat:
	@if ! command -v swiftformat >/dev/null 2>&1; then \
		brew install swiftformat; \
	fi

swiftLint: installSwiftLint
	swiftlint --fix

swiftFormat: installSwiftFormat
	swiftformat . --swiftversion 5.3

swiftLintCheck: installSwiftLint
	swiftlint

swiftFormatCheck: installSwiftFormat
	swiftformat . --lint --swiftversion 5.3

# use -only-testing:PostHogTests/PostHogQueueTest to run only a specific test
# Runs the suite once, then reruns only failed XCTest cases in a fresh process. Swift Testing
# failures are never retried, since rerunning those suites reinstalls irreversible swizzles.
testOniOSSimulator:
	scripts/test-ios-simulator.sh xcodebuild-ios.log

# Mounted interaction tests use a small test host and the SDK's real survey views.
# Override SURVEY_UI_DESTINATION to select an installed simulator explicitly.
# Boots the simulator and warms up the test host once before running the suite.
testSurveyUI:
	@set -euo pipefail; \
	udid="$$(scripts/boot-ios-simulator.sh "$(SURVEY_UI_DESTINATION)")"; \
	dest="$${udid:+platform=iOS Simulator,id=$$udid}"; \
	dest="$${dest:-$(SURVEY_UI_DESTINATION)}"; \
	xcrun xcodebuild build-for-testing -project PostHog.xcodeproj -scheme PostHogSurveyUI \
	  -destination "$$dest" -parallel-testing-enabled NO 2>&1 | tee survey-ui-tests.log | xcpretty; \
	echo "Warming up the survey test host"; \
	xcrun xcodebuild test-without-building -project PostHog.xcodeproj -scheme PostHogSurveyUI \
	  -destination "$$dest" -parallel-testing-enabled NO \
	  -only-testing:PostHogSurveyUITests/SurveyAutoSubmitUITests/testCustomSkipButtonText 2>&1 | xcpretty || true; \
	xcrun xcodebuild test-without-building -project PostHog.xcodeproj -scheme PostHogSurveyUI \
	  -destination "$$dest" -parallel-testing-enabled NO \
	  $(SURVEY_UI_XCODEBUILD_ARGS) 2>&1 | tee -a survey-ui-tests.log | xcpretty
	@grep -qE "Test Case .*SurveyAutoSubmitUITests.* passed" survey-ui-tests.log || { \
	  echo "error: no survey UI tests executed."; exit 1; }

.PHONY: testPresentationMasks

# UIKit presentation needs an app host. Keep the rest of the suite hostless: it relies on
# xctest's bundle identity and app-group entitlements. Override the destination for a specific OS.
testPresentationMasks:
	@set -euo pipefail; \
	udid="$$(scripts/boot-ios-simulator.sh "$(PRESENTATION_TEST_DESTINATION)")"; \
	dest="$${udid:+platform=iOS Simulator,id=$$udid}"; \
	dest="$${dest:-$(PRESENTATION_TEST_DESTINATION)}"; \
	xcrun xcodebuild test -project PostHog.xcodeproj -scheme PostHog \
	  -destination "$$dest" \
	  -parallel-testing-enabled NO \
	  POSTHOG_PRESENTATION_TEST_HOST='$$(BUILT_PRODUCTS_DIR)/PostHogExample.app/PostHogExample' \
	  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) TEST_PRESENTATION_MASKS' \
	  -only-testing:PostHogTests/PostHogMaskPresentationTest \
	  -only-testing:PostHogTests/PostHogMaskPresentationPrivacyTest \
	  -only-testing:PostHogTests/PostHogReplayLayoutCaptureTest \
	  -only-testing:PostHogTests/PostHogReplayWindowLayerPresentedCoverTests \
	  -only-testing:PostHogTests/PostHogMaskOcclusionFidelityTest \
	  2>&1 | tee presentation-masks.log | xcpretty
	@grep -q 'Suite "Replay masking behind a cover" passed' presentation-masks.log
	@grep -q 'Suite "Replay presentation privacy" passed' presentation-masks.log
	@grep -q 'Suite "Replay layout-driven capture" passed' presentation-masks.log
	@grep -q 'Suite "Replay window layers: presented cover" passed' presentation-masks.log
	@grep -q 'Suite "Replay mask occlusion in a hosted window" passed' presentation-masks.log

.PHONY: testCameraReplay

# Opt-in system camera regression; requires an app host and a camera-capable runtime.
# Pass CAMERA_REPLAY_DESTINATION to select the simulator/device and CAMERA_REPLAY_XCODEBUILD_ARGS
# for local build overrides. Regular controller-exclusion tests also run in the normal suite.
testCameraReplay:
	set -o pipefail && xcrun xcodebuild test -project PostHog.xcodeproj -scheme PostHog \
	  -destination "$(CAMERA_REPLAY_DESTINATION)" -parallel-testing-enabled NO \
	  POSTHOG_PRESENTATION_TEST_HOST='$$(BUILT_PRODUCTS_DIR)/PostHogExample.app/PostHogExample' \
	  INFOPLIST_KEY_NSCameraUsageDescription='Test replay capture while the camera is open.' \
	  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) TEST_CAMERA_REPLAY' \
	  -only-testing:PostHogTests/PostHogReplayCameraTest \
	  -only-testing:PostHogTests/PostHogSystemCameraReplayTest \
	  $(CAMERA_REPLAY_XCODEBUILD_ARGS) 2>&1 | tee camera-replay.log | xcpretty
	@grep -q 'Suite "System camera replay regression" passed' camera-replay.log
	@grep -q 'Suite "Replay camera exclusion" passed' camera-replay.log

testOnMacSimulator:
	set -o pipefail && xcrun xcodebuild test -scheme PostHog -destination 'platform=macOS' | xcpretty

# Golden-image masking snapshots (PostHogMaskSnapshotTest). The test forces the render
# environment (see forceDeviceIndependentEnvironment), so any iPhone on the pinned OS
# produces identical output — the OS version is the only pin. If the runner's runtime
# rotates or a masking change is intentional: make recordMaskSnapshots, review, commit.
MASK_SNAPSHOT_OS ?= 26.2
# Pinned alongside the OS: latest-stable can bump the compiler/SDK while the sim OS stays
# fixed, and the goldens are byte-sensitive. Bump this with MASK_SNAPSHOT_OS and re-record.
MASK_SNAPSHOT_XCODE ?= 26.3
# First available iPhone on the pinned runtime, by UDID (any iPhone renders identically).
MASK_SNAPSHOT_UDID = $$(xcrun simctl list devices available | awk '/-- iOS $(MASK_SNAPSHOT_OS) --/{f=1;next} /^--/{f=0} f && /iPhone/' | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')

checkMaskSnapshotRuntime:
	@xcrun simctl list runtimes | grep -q "iOS $(MASK_SNAPSHOT_OS)" || { \
	  echo "error: pinned iOS $(MASK_SNAPSHOT_OS) simulator runtime is not installed (CI runner image likely rotated)."; \
	  echo "Fix: bump MASK_SNAPSHOT_OS in the Makefile, run 'make recordMaskSnapshots', then review + commit the refreshed goldens."; \
	  exit 1; }
	@[ -n "$(MASK_SNAPSHOT_UDID)" ] || { \
	  echo "error: no available iPhone simulator on the iOS $(MASK_SNAPSHOT_OS) runtime; create one via Xcode or 'xcrun simctl create'."; \
	  exit 1; }
	@xcodebuild -version | grep -q "Xcode $(MASK_SNAPSHOT_XCODE)" || { \
	  echo "error: pinned Xcode $(MASK_SNAPSHOT_XCODE) is not selected (found: $$(xcodebuild -version | head -1)); goldens are byte-sensitive to the compiler/SDK."; \
	  echo "Fix: select Xcode $(MASK_SNAPSHOT_XCODE), or bump MASK_SNAPSHOT_XCODE alongside MASK_SNAPSHOT_OS and re-record."; \
	  exit 1; }

# xcpretty collapses a Swift Testing run to a summary that reads green even at 0 tests, so a
# broken compile gate or -only-testing selector could pass silently. Tee the raw log and
# assert verifyGoldens() actually ran.
maskSnapshots: checkMaskSnapshotRuntime
	set -o pipefail && xcrun xcodebuild test -scheme PostHog \
	  -destination "platform=iOS Simulator,id=$(MASK_SNAPSHOT_UDID)" \
	  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) TEST_MASK_SNAPSHOTS' \
	  "-only-testing:PostHogTests/PostHogMaskSnapshotTest/verifyGoldens()" 2>&1 | tee mask-snapshots.log | xcpretty
	@grep -qE 'Test "[^"]+" passed' mask-snapshots.log || { \
	  echo "error: no masking snapshot test executed (0-test run); the TEST_MASK_SNAPSHOTS gate or -only-testing selector likely broke."; \
	  exit 1; }

recordMaskSnapshots: checkMaskSnapshotRuntime
	set -o pipefail && xcrun xcodebuild test -scheme PostHog \
	  -destination "platform=iOS Simulator,id=$(MASK_SNAPSHOT_UDID)" \
	  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) TEST_MASK_SNAPSHOTS RECORD_MASK_SNAPSHOTS' \
	  "-only-testing:PostHogTests/PostHogMaskSnapshotTest/recordGoldens()" | xcpretty

# The same scenarios, plus GPU-only ones, through the GPU capture path (__GPUMaskSnapshots__/).
gpuMaskSnapshots: checkMaskSnapshotRuntime
	set -o pipefail && xcrun xcodebuild test -scheme PostHog \
	  -destination "platform=iOS Simulator,id=$(MASK_SNAPSHOT_UDID)" \
	  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) TEST_MASK_SNAPSHOTS' \
	  "-only-testing:PostHogTests/PostHogMaskSnapshotTest/verifyGPUGoldens()" 2>&1 | tee gpu-mask-snapshots.log | xcpretty
	@grep -qE 'Test "[^"]+" passed' gpu-mask-snapshots.log || { \
	  echo "error: no GPU masking snapshot test executed (0-test run); the TEST_MASK_SNAPSHOTS gate or -only-testing selector likely broke."; \
	  exit 1; }

recordGPUMaskSnapshots: checkMaskSnapshotRuntime
	set -o pipefail && xcrun xcodebuild test -scheme PostHog \
	  -destination "platform=iOS Simulator,id=$(MASK_SNAPSHOT_UDID)" \
	  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) TEST_MASK_SNAPSHOTS RECORD_MASK_SNAPSHOTS' \
	  "-only-testing:PostHogTests/PostHogMaskSnapshotTest/recordGPUGoldens()" | xcpretty

# Prints-only GPU masking cost benchmarks; compile-gated so CI and `make test` skip them.
# Override GPU_MASK_BENCHMARKS_DESTINATION to select a simulator or device.
GPU_MASK_BENCHMARKS_DESTINATION ?= platform=iOS Simulator,name=$$(xcrun simctl list devices available | grep -E '^[[:space:]]*iPhone' | head -1 | sed -E 's/^[[:space:]]*//; s/ \(.*//')
gpuMaskBenchmarks:
	set -o pipefail && xcrun xcodebuild test -scheme PostHog \
	  -destination "$(GPU_MASK_BENCHMARKS_DESTINATION)" \
	  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) GPU_MASK_BENCHMARKS' \
	  "-only-testing:PostHogTests/PostHogGPUInlineMaskTest/photoGridCost()" \
	  "-only-testing:PostHogTests/PostHogGPUInlineMaskTest/turnOneCost()" \
	  "-only-testing:PostHogTests/PostHogGPUInlineMaskTest/noCaptureCardsCost()" \
	  "-only-testing:PostHogTests/PostHogGPUSwiftUIMaskTest/turnOneExtentCost()" \
	  "-only-testing:PostHogTests/PostHogGPUCaptureTest/pinnedBackingStoreCost()" 2>&1 | tee gpu-mask-benchmarks.log | xcpretty
	@for prefix in PHOTO INLINE NOCAPTURE EXTENT PIN; do \
	  grep -q "^$$prefix-COST" gpu-mask-benchmarks.log || { \
	    echo "error: no $$prefix-COST line printed; the GPU_MASK_BENCHMARKS gate or an -only-testing selector likely broke."; \
	    exit 1; }; \
	done
	@grep -E '^[A-Z]+-COST' gpu-mask-benchmarks.log

# Usage: make test filter=<pattern>
# Examples:
#   make test                              						# Run all tests
#   make test filter=PostHogPropertiesSerializationTests        # Run specific test suite, class or method
testUploadSymbols:
	build-tools/upload-symbols.test.sh

.PHONY: testIOSResultParser
testIOSResultParser:
	bash scripts/check-ios-test-result.test.sh

.PHONY: testLibwebpSymbolPrefixCheck
testLibwebpSymbolPrefixCheck:
	bash scripts/check-libwebp-symbol-prefix.test.sh

test: testUploadSymbols testIOSResultParser testLibwebpSymbolPrefixCheck
	set -o pipefail && swift test --no-parallel -Xswiftc -DTESTING $(if $(filter),--filter $(filter))

# PostHogAI needs Swift 6.4 (Xcode 27). With an older toolchain it builds empty and no test runs,
# so fail unless the suite actually ran.
.PHONY: testAI
testAI:
	mkdir -p .build
	set -o pipefail && swift test --no-parallel -Xswiftc -DTESTING --filter PostHogAITests 2>&1 | tee .build/ai-tests.log
	@grep -Eq 'Test run with [1-9][0-9]* tests? .*passed' .build/ai-tests.log || { echo "No PostHogAI tests ran: they need Xcode 27 (Swift 6.4)."; exit 1; }

testNoTraits:
	set -o pipefail && swift test --no-parallel --disable-default-traits -Xswiftc -DTESTING $(if $(filter),--filter $(filter))

recordEventShapeSnapshots:
	UPDATE_EVENT_SHAPE_SNAPSHOTS=1 $(MAKE) test filter=PostHogEventSnapshotTests

testDowngradeCompatibility:
	DOWNGRADE_REF="$${DOWNGRADE_REF:-3.48.0}" ./scripts/test-downgrade-compatibility.sh

checkTestRegistration:
	scripts/check-test-registration.sh

# Compiles vendored libwebp for x86_64 and arm64 and fails on any exported symbol without the PH prefix.
checkLibwebpSymbolPrefix:
	scripts/check-libwebp-symbol-prefix.sh


lint: swiftFormatCheck swiftLintCheck

# periphery scan --setup
# TODO: add periphery to the CI/commit prehooks
api:
	periphery scan

# Checks both public API snapshots: the default build, and the Swift Package Manager build with every
# package trait off (api/posthog-ios.public-api.no-traits.txt), where trait-gated public API is removed.
apiCheck:
	scripts/check-public-api.sh
	scripts/check-public-api.sh --no-traits

apiUpdate:
	scripts/check-public-api.sh --update
	scripts/check-public-api.sh --update --no-traits

# requires gem and brew
# xcpretty needs 'export LANG=en_US.UTF-8'
bootstrap:
	gem install xcpretty
	brew install swiftlint
	brew install swiftformat
	brew install peripheryapp/periphery/periphery
	brew install prek
	prek install
