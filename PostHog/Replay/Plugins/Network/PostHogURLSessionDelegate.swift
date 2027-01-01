#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation

    /// A `URLSessionDataDelegate` base class that forwards response chunks and task completion
    /// to PostHog session replay so delegate-based requests can record network bodies and duration.
    ///
    /// Subclass this delegate and call `super` from `urlSession(_:dataTask:didReceive:)` and
    /// `urlSession(_:task:didCompleteWithError:)`, or call the static forwarding methods directly
    /// from an existing delegate or networking monitor.
    @objc(PostHogURLSessionDelegate) open class PostHogURLSessionDelegate: NSObject, URLSessionDataDelegate {
        private weak var postHog: PostHogSDK?
        private let hasExplicitTarget: Bool

        /// Creates a delegate that forwards events to all active session replay network plugins.
        @objc override public init() {
            postHog = nil
            hasExplicitTarget = false
            super.init()
        }

        /// Creates a delegate that forwards events to a specific `PostHogSDK` instance, or to all
        /// active session replay network plugins when `postHog` is `nil`.
        ///
        /// - Parameter postHog: The SDK instance to notify, or `nil` to notify all active instances.
        @objc public init(postHog: PostHogSDK?) {
            self.postHog = postHog
            hasExplicitTarget = postHog != nil
            super.init()
        }

        func targets(_ instance: PostHogSDK?) -> Bool {
            !hasExplicitTarget || (instance != nil && postHog === instance)
        }

        /// Forwards a received response body chunk for a delegate-based `URLSessionTask` to all
        /// active session replay network plugins.
        ///
        /// Thread-safe and safe to call for completion-handler, download, or untracked tasks (no-op).
        ///
        /// - Parameters:
        ///   - data: The response body chunk received for `task`.
        ///   - task: The `URLSessionTask` that received the data.
        @objc(didReceiveData:forTask:) public static func didReceive(data: Data, for task: URLSessionTask) {
            didReceive(data: data, for: task, postHog: nil)
        }

        /// Forwards a received response body chunk for a delegate-based `URLSessionTask` to the
        /// specified `PostHogSDK` instance, or to all active instances when `postHog` is `nil`.
        ///
        /// Thread-safe and safe to call for completion-handler, download, or untracked tasks (no-op).
        ///
        /// - Parameters:
        ///   - data: The response body chunk received for `task`.
        ///   - task: The `URLSessionTask` that received the data.
        ///   - postHog: The SDK instance to notify, or `nil` to notify all active instances.
        @objc(didReceiveData:forTask:postHog:) public static func didReceive(
            data: Data,
            for task: URLSessionTask,
            postHog: PostHogSDK?
        ) {
            if let postHog {
                postHog.sessionReplayNetworkPlugin()?.didReceive(data: data, for: task)
            } else {
                URLSessionInstrumentation.shared.notifyTaskDataReceived(task: task, data: data)
            }
        }

        /// Forwards completion of a delegate-based `URLSessionTask` to all active session replay
        /// network plugins.
        ///
        /// Thread-safe and safe to call for completion-handler, already-finished, or untracked tasks (no-op).
        ///
        /// - Parameters:
        ///   - task: The `URLSessionTask` that completed.
        ///   - error: The transport error, if the task failed.
        @objc(didCompleteTask:error:) public static func didComplete(task: URLSessionTask, error: Error?) {
            didComplete(task: task, error: error, postHog: nil)
        }

        /// Forwards completion of a delegate-based `URLSessionTask` to the specified `PostHogSDK`
        /// instance, or to all active instances when `postHog` is `nil`.
        ///
        /// Thread-safe and safe to call for completion-handler, already-finished, or untracked tasks (no-op).
        ///
        /// - Parameters:
        ///   - task: The `URLSessionTask` that completed.
        ///   - error: The transport error, if the task failed.
        ///   - postHog: The SDK instance to notify, or `nil` to notify all active instances.
        @objc(didCompleteTask:error:postHog:) public static func didComplete(
            task: URLSessionTask,
            error: Error?,
            postHog: PostHogSDK?
        ) {
            if let postHog {
                postHog.sessionReplayNetworkPlugin()?.didComplete(task: task, error: error)
            } else {
                URLSessionInstrumentation.shared.notifyTaskDelegateCompleted(task: task, error: error)
            }
        }

        /// Forwards received response data for a delegate-based `URLSessionDataTask` to session replay.
        ///
        /// - Parameters:
        ///   - session: The session containing the data task.
        ///   - dataTask: The data task that received bytes.
        ///   - data: The response body chunk received by the task.
        @objc open func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if hasExplicitTarget {
                guard let postHog else { return }
                Self.didReceive(data: data, for: dataTask, postHog: postHog)
            } else {
                Self.didReceive(data: data, for: dataTask, postHog: nil)
            }
        }

        /// Forwards task completion for a delegate-based `URLSessionTask` to session replay.
        ///
        /// - Parameters:
        ///   - session: The session containing the task.
        ///   - task: The task that finished executing.
        ///   - error: An error object indicating why the task failed, or `nil` if it succeeded.
        @objc open func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if hasExplicitTarget {
                guard let postHog else { return }
                Self.didComplete(task: task, error: error, postHog: postHog)
            } else {
                Self.didComplete(task: task, error: error, postHog: nil)
            }
        }
    }
#endif
