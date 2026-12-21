#if os(iOS)
    import Foundation
    import QuartzCore

    /// Display-frame and run-loop-sleep callbacks for `PostHogFrameAlignedStarter`. Main-confined.
    protocol PostHogFrameSource: AnyObject {
        var onFrame: (() -> Void)? { get set }
        var onBeforeWaiting: (() -> Void)? { get set }
        /// A paused source delivers no frames.
        var isPaused: Bool { get set }
        func invalidate()
    }

    /// Starts work just after Core Animation commits a display frame, so main-thread work such as a
    /// replay capture gets as much of the frame interval as it can before the next frame is due.
    /// Main-confined, except `cancel()`.
    final class PostHogFrameAlignedStarter {
        /// A resumed display link gets no callback while the display does not update (app inactive,
        /// screen off), so work also runs after this delay, never later.
        static let fallbackDelay: TimeInterval = 0.1

        private let makeFrameSource: () -> PostHogFrameSource
        private let scheduleFallback: (DispatchWorkItem) -> Void
        private var source: PostHogFrameSource?
        private var pending: (() -> Void)?
        private var sawFrame = false
        private var fallback: DispatchWorkItem?
        private var handedOff: DispatchWorkItem?
        private var backgroundToken: RegistrationToken?

        init(makeFrameSource: @escaping () -> PostHogFrameSource = PostHogDisplayLinkFrameSource.init,
             scheduleFallback: @escaping (DispatchWorkItem) -> Void = {
                 DispatchQueue.main.asyncAfter(deadline: .now() + fallbackDelay, execute: $0)
             })
        {
            self.makeFrameSource = makeFrameSource
            self.scheduleFallback = scheduleFallback
            backgroundToken = DI.main.appLifecyclePublisher.onDidEnterBackground.subscribe { [weak self] in
                self?.cancel()
            }
        }

        deinit {
            fallback?.cancel()
            handedOff?.cancel()
        }

        /// Runs `work` on the main queue after the next frame's commit. Replaces work that has not started.
        func schedule(_ work: @escaping () -> Void) {
            pending = work
            (source ?? installSource()).isPaused = false
            guard fallback == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let work = self?.takePending() else { return }
                work()
            }
            fallback = item
            scheduleFallback(item)
        }

        /// Drops work that has not started and releases the display link. Callable from any thread.
        func cancel() {
            guard Thread.isMainThread else {
                DispatchQueue.main.async { self.cancel() }
                return
            }
            _ = takePending()
            handedOff?.cancel()
            handedOff = nil
            source?.invalidate()
            source = nil
        }

        private func installSource() -> PostHogFrameSource {
            let source = makeFrameSource()
            source.onFrame = { [weak self] in
                guard let self, pending != nil else { return }
                sawFrame = true
            }
            source.onBeforeWaiting = { [weak self] in self?.frameDidCommit() }
            self.source = source
            return source
        }

        private func frameDidCommit() {
            guard sawFrame, let work = takePending() else { return }
            // Out of the observer callout, so Core Animation's commit still runs after what the work leaves open.
            let item = DispatchWorkItem(block: work)
            handedOff = item
            DispatchQueue.main.async(execute: item)
        }

        private func takePending() -> (() -> Void)? {
            let work = pending
            pending = nil
            sawFrame = false
            source?.isPaused = true
            fallback?.cancel()
            fallback = nil
            return work
        }
    }

    /// A paused `CADisplayLink` for frames, and a `.beforeWaiting` observer ordered after Core Animation's commit.
    final class PostHogDisplayLinkFrameSource: PostHogFrameSource {
        var onFrame: (() -> Void)?
        var onBeforeWaiting: (() -> Void)?
        private var link: CADisplayLink?
        private var observer: CFRunLoopObserver?

        var isPaused: Bool {
            get { link?.isPaused ?? true }
            set { link?.isPaused = newValue }
        }

        init() {
            // CADisplayLink retains its target.
            let target = DisplayLinkTarget()
            let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.tick))
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            self.link = link
            target.source = self

            // Core Animation's commit observer sits at 2_000_000, and ApplicationRunLoopPublisher's at 2_100_000.
            // The order against another framework's observer is not a documented guarantee: only the
            // alignment depends on it, not whether the work runs.
            observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_200_000) { [weak self] _, _ in
                self?.onBeforeWaiting?()
            }
            if let observer {
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            } else {
                hedgeLog("[Session Replay] Could not create the frame-aligned capture observer - captures start after the fallback delay")
            }
        }

        deinit {
            invalidate()
        }

        func invalidate() {
            if let link {
                // Removes the link from the main run loop, which owns it; deinit can run off main.
                if Thread.isMainThread {
                    link.invalidate()
                } else {
                    DispatchQueue.main.async { link.invalidate() }
                }
            }
            link = nil
            if let observer {
                CFRunLoopObserverInvalidate(observer)
            }
            observer = nil
        }
    }

    private final class DisplayLinkTarget: NSObject {
        weak var source: PostHogDisplayLinkFrameSource?

        @objc func tick() {
            source?.onFrame?()
        }
    }
#endif
