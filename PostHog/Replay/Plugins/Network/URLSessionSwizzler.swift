// swiftlint:disable nesting

/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

#if os(iOS)

    import Foundation
    internal import PostHogObjCExceptionSupport

    enum URLSessionUploadBodySource: Equatable {
        case none
        case data(Data)
        case uncapturable // fromFile:, withStreamedRequest:
    }

    final class URLSessionInstrumentation {
        typealias RequestModifier = (URLRequest) -> URLRequest
        typealias TaskCreatedHandler = (URLSessionTask, URLSession?) -> Void
        typealias TaskCompletedHandler = (URLSessionTask, Error?) -> Void
        typealias TaskCreatedWithContextHandler = (
            URLSessionTask,
            URLSession?,
            URLSessionUploadBodySource,
            _ hasCompletionHandler: Bool,
            _ isDownloadTask: Bool
        ) -> Void
        typealias TaskCompletedWithDataHandler = (
            URLSessionTask,
            Data?,
            Error?,
            _ isDownloadTask: Bool
        ) -> Void
        typealias TaskDataReceivedHandler = (URLSessionTask, Data) -> Void
        typealias TaskDelegateCompletedHandler = (URLSessionTask, Error?) -> Void
        typealias TaskResumedHandler = (URLSessionTask) -> Void

        static let shared = URLSessionInstrumentation()

        private static let requestModifiedKey = "com.posthog.URLSessionInstrumentation.requestModified"

        private struct Registration {
            let requestModifier: RequestModifier?
            let taskCreated: TaskCreatedHandler?
            let taskCompleted: TaskCompletedHandler?
            let taskCreatedWithContext: TaskCreatedWithContextHandler?
            let taskCompletedWithData: TaskCompletedWithDataHandler?
            let taskDataReceived: TaskDataReceivedHandler?
            let taskDelegateCompleted: TaskDelegateCompletedHandler?
            let onTaskResumed: TaskResumedHandler?
        }

        private let lock = NSLock()
        private var registrations: [UUID: Registration] = [:]
        private var swizzler: URLSessionSwizzler?

        private init() {}

        func register(
            requestModifier: RequestModifier? = nil,
            taskCreated: TaskCreatedHandler? = nil,
            taskCompleted: TaskCompletedHandler? = nil
        ) throws -> UUID {
            try register(
                Registration(
                    requestModifier: requestModifier,
                    taskCreated: taskCreated,
                    taskCompleted: taskCompleted,
                    taskCreatedWithContext: nil,
                    taskCompletedWithData: nil,
                    taskDataReceived: nil,
                    taskDelegateCompleted: nil,
                    onTaskResumed: nil
                )
            )
        }

        func register(
            taskCreatedWithContext: TaskCreatedWithContextHandler? = nil,
            taskCompletedWithData: TaskCompletedWithDataHandler? = nil,
            taskDataReceived: TaskDataReceivedHandler? = nil,
            taskDelegateCompleted: TaskDelegateCompletedHandler? = nil,
            onTaskResumed: TaskResumedHandler? = nil
        ) throws -> UUID {
            try register(
                Registration(
                    requestModifier: nil,
                    taskCreated: nil,
                    taskCompleted: nil,
                    taskCreatedWithContext: taskCreatedWithContext,
                    taskCompletedWithData: taskCompletedWithData,
                    taskDataReceived: taskDataReceived,
                    taskDelegateCompleted: taskDelegateCompleted,
                    onTaskResumed: onTaskResumed
                )
            )
        }

        private func register(_ registration: Registration) throws -> UUID {
            let id = UUID()

            let shouldInstallSwizzler = lock.withLock {
                let shouldInstall = registrations.isEmpty
                registrations[id] = registration
                return shouldInstall
            }

            guard shouldInstallSwizzler else {
                return id
            }

            do {
                let swizzler = try URLSessionSwizzler(
                    modifyRequest: { [weak self] request in
                        self?.modifyRequest(request) ?? request
                    },
                    onTaskCreated: { [weak self] task, session, uploadBody, hasCompletionHandler, isDownloadTask in
                        self?.notifyTaskCreated(
                            task: task,
                            session: session,
                            uploadBody: uploadBody,
                            hasCompletionHandler: hasCompletionHandler,
                            isDownloadTask: isDownloadTask
                        )
                    },
                    onTaskCompleted: { [weak self] task, data, error, isDownloadTask in
                        self?.notifyTaskCompleted(
                            task: task,
                            data: data,
                            error: error,
                            isDownloadTask: isDownloadTask
                        )
                    },
                    onTaskResumed: { [weak self] task in
                        self?.notifyTaskResumed(task: task)
                    }
                )
                swizzler.swizzle()
                lock.withLock {
                    self.swizzler = swizzler
                }
                return id
            } catch {
                lock.withLock {
                    _ = registrations.removeValue(forKey: id)
                }
                throw error
            }
        }

        func unregister(_ id: UUID) {
            var swizzlerToRemove: URLSessionSwizzler?

            lock.withLock {
                registrations.removeValue(forKey: id)
                if registrations.isEmpty {
                    swizzlerToRemove = swizzler
                    swizzler = nil
                }
            }

            swizzlerToRemove?.unswizzle()
        }

        func notifyTaskDataReceived(task: URLSessionTask, data: Data) {
            notifyHandlers(\.taskDataReceived) { handler in
                handler(task, data)
            }
        }

        func notifyTaskDelegateCompleted(task: URLSessionTask, error: Error?) {
            notifyHandlers(\.taskDelegateCompleted) { handler in
                handler(task, error)
            }
        }

        private func modifyRequest(_ request: URLRequest) -> URLRequest {
            guard URLProtocol.property(forKey: Self.requestModifiedKey, in: request) == nil else {
                return request
            }

            let modifiers = lock.withLock {
                registrations.values.compactMap(\.requestModifier)
            }

            guard !modifiers.isEmpty else {
                return request
            }

            let modifiedRequest = modifiers.reduce(request) { currentRequest, modifier in
                modifier(currentRequest)
            }

            guard let mutableRequest = (modifiedRequest as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
                return modifiedRequest
            }

            URLProtocol.setProperty(true, forKey: Self.requestModifiedKey, in: mutableRequest)
            return mutableRequest as URLRequest
        }

        private func notifyTaskCreated(
            task: URLSessionTask,
            session: URLSession?,
            uploadBody: URLSessionUploadBodySource,
            hasCompletionHandler: Bool,
            isDownloadTask: Bool
        ) {
            notifyHandlers(\.taskCreated) { handler in
                handler(task, session)
            }
            notifyHandlers(\.taskCreatedWithContext) { handler in
                handler(task, session, uploadBody, hasCompletionHandler, isDownloadTask)
            }
        }

        private func notifyTaskCompleted(
            task: URLSessionTask,
            data: Data?,
            error: Error?,
            isDownloadTask: Bool
        ) {
            notifyHandlers(\.taskCompleted) { handler in
                handler(task, error)
            }
            notifyHandlers(\.taskCompletedWithData) { handler in
                handler(task, data, error, isDownloadTask)
            }
        }

        private func notifyTaskResumed(task: URLSessionTask) {
            notifyHandlers(\.onTaskResumed) { handler in
                handler(task)
            }
        }

        private func notifyHandlers<Handler>(
            _ keyPath: KeyPath<Registration, Handler?>,
            invoke: (Handler) -> Void
        ) {
            let handlers = lock.withLock {
                registrations.values.compactMap { $0[keyPath: keyPath] }
            }

            for handler in handlers {
                invoke(handler)
            }
        }
    }

    class URLSessionSwizzler {
        typealias DataCompletionHandler = (Data?, URLResponse?, Error?) -> Void
        typealias DownloadCompletionHandler = (URL?, URLResponse?, Error?) -> Void
        typealias TaskCreatedCallback = (URLSessionTask, URLSession?, URLSessionUploadBodySource, Bool, Bool) -> Void
        typealias TaskCompletedCallback = (URLSessionTask, Data?, Error?, Bool) -> Void

        private let dataTaskWithURLRequestAndCompletion: DataTaskWithURLRequestAndCompletion
        private let dataTaskWithURLRequest: DataTaskWithURLRequest
        private let dataTaskWithURLAndCompletion: DataTaskWithURLAndCompletion
        private let dataTaskWithURL: DataTaskWithURL

        private let uploadTaskWithRequestAndDataAndCompletion: UploadTaskWithRequestAndDataAndCompletion
        private let uploadTaskWithRequestAndFileAndCompletion: UploadTaskWithRequestAndFileAndCompletion
        private let uploadTaskWithStreamedRequest: UploadTaskWithStreamedRequest
        private let uploadTaskWithRequestAndData: UploadTaskWithRequestAndData
        private let uploadTaskWithRequestAndFile: UploadTaskWithRequestAndFile

        private let downloadTaskWithRequestAndCompletion: DownloadTaskWithRequestAndCompletion
        private let downloadTaskWithURLAndCompletion: DownloadTaskWithURLAndCompletion
        private let downloadTaskWithRequest: DownloadTaskWithRequest
        private let downloadTaskWithURL: DownloadTaskWithURL
        private let taskResume: TaskResume

        private var hasSwizzled = false

        init(
            modifyRequest: @escaping (URLRequest) -> URLRequest,
            onTaskCreated: @escaping TaskCreatedCallback,
            onTaskCompleted: @escaping TaskCompletedCallback,
            onTaskResumed: ((URLSessionTask) -> Void)? = nil
        ) throws {
            dataTaskWithURLRequestAndCompletion = try DataTaskWithURLRequestAndCompletion.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated,
                onTaskCompleted: onTaskCompleted
            )
            dataTaskWithURLRequest = try DataTaskWithURLRequest.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated
            )
            dataTaskWithURLAndCompletion = try DataTaskWithURLAndCompletion.build(modifyRequest: modifyRequest)
            dataTaskWithURL = try DataTaskWithURL.build(modifyRequest: modifyRequest)

            uploadTaskWithRequestAndDataAndCompletion = try UploadTaskWithRequestAndDataAndCompletion.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated,
                onTaskCompleted: onTaskCompleted
            )
            uploadTaskWithRequestAndFileAndCompletion = try UploadTaskWithRequestAndFileAndCompletion.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated,
                onTaskCompleted: onTaskCompleted
            )
            uploadTaskWithStreamedRequest = try UploadTaskWithStreamedRequest.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated
            )
            uploadTaskWithRequestAndData = try UploadTaskWithRequestAndData.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated
            )
            uploadTaskWithRequestAndFile = try UploadTaskWithRequestAndFile.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated
            )

            downloadTaskWithRequestAndCompletion = try DownloadTaskWithRequestAndCompletion.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated,
                onTaskCompleted: onTaskCompleted
            )
            downloadTaskWithURLAndCompletion = try DownloadTaskWithURLAndCompletion.build(modifyRequest: modifyRequest)
            downloadTaskWithRequest = try DownloadTaskWithRequest.build(
                modifyRequest: modifyRequest,
                onTaskCreated: onTaskCreated
            )
            downloadTaskWithURL = try DownloadTaskWithURL.build(modifyRequest: modifyRequest)

            taskResume = try TaskResume.build(modifyRequest: modifyRequest, onTaskResumed: onTaskResumed)
        }

        func swizzle() {
            dataTaskWithURLRequestAndCompletion.swizzle()
            dataTaskWithURLRequest.swizzle()
            dataTaskWithURLAndCompletion.swizzle()
            dataTaskWithURL.swizzle()

            uploadTaskWithRequestAndDataAndCompletion.swizzle()
            uploadTaskWithRequestAndFileAndCompletion.swizzle()
            uploadTaskWithStreamedRequest.swizzle()
            uploadTaskWithRequestAndData.swizzle()
            uploadTaskWithRequestAndFile.swizzle()

            downloadTaskWithRequestAndCompletion.swizzle()
            downloadTaskWithURLAndCompletion.swizzle()
            downloadTaskWithRequest.swizzle()
            downloadTaskWithURL.swizzle()
            taskResume.swizzle()

            hasSwizzled = true
        }

        func unswizzle() {
            if !hasSwizzled {
                return
            }

            dataTaskWithURLRequestAndCompletion.unswizzle()
            dataTaskWithURLRequest.unswizzle()
            dataTaskWithURLAndCompletion.unswizzle()
            dataTaskWithURL.unswizzle()

            uploadTaskWithRequestAndDataAndCompletion.unswizzle()
            uploadTaskWithRequestAndFileAndCompletion.unswizzle()
            uploadTaskWithStreamedRequest.unswizzle()
            uploadTaskWithRequestAndData.unswizzle()
            uploadTaskWithRequestAndFile.unswizzle()

            downloadTaskWithRequestAndCompletion.unswizzle()
            downloadTaskWithURLAndCompletion.unswizzle()
            downloadTaskWithRequest.unswizzle()
            downloadTaskWithURL.unswizzle()
            taskResume.unswizzle()

            hasSwizzled = false
        }

        class TaskResume: MethodSwizzler<
            @convention(c) (URLSessionTask, Selector) -> Void,
            @convention(block) (URLSessionTask) -> Void
        > {
            private static let selector = #selector(URLSessionTask.resume)
            private static let currentRequestKey = "currentRequest"

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskResumed: ((URLSessionTask) -> Void)?

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskResumed: ((URLSessionTask) -> Void)? = nil
            ) throws -> TaskResume {
                try TaskResume(
                    selector: selector,
                    klass: URLSessionTask.self,
                    modifyRequest: modifyRequest,
                    onTaskResumed: onTaskResumed
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskResumed: ((URLSessionTask) -> Void)? = nil
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskResumed = onTaskResumed
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSessionTask) -> Void
                swizzle(method) { previousImplementation -> Signature in { task in
                    self.modifyTaskRequests(task)
                    self.onTaskResumed?(task)
                    previousImplementation(task, Self.selector)
                }
                }
            }

            // Internal, used for testing
            func modifyTaskRequests(_ task: URLSessionTask) {
                // Only rewrite `currentRequest` for the async/await fallback path.
                // This is the request closest to what will go over the wire and avoids
                // mutating `originalRequest` unnecessarily. Some task subclasses throw
                // on request access or mutation, so this path has to stay best-effort.
                guard let currentRequest = PHURLSessionTaskSafeAccess.currentRequest(from: task) as URLRequest? else {
                    hedgeLog("[Session Replay] Skipping request header injection for task \(NSStringFromClass(type(of: task))) because currentRequest is unavailable")
                    return
                }

                if !PHURLSessionTaskSafeAccess.setCurrentRequest(
                    modifyRequest(currentRequest),
                    on: task,
                    key: Self.currentRequestKey
                ) {
                    hedgeLog("[Session Replay] Failed to inject tracing headers into currentRequest for task \(NSStringFromClass(type(of: task)))")
                }
            }
        }

        // MARK: - Data tasks

        class DataTaskWithURLRequestAndCompletion: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest, DataCompletionHandler?) -> URLSessionDataTask,
            @convention(block) (URLSession, URLRequest, DataCompletionHandler?) -> URLSessionDataTask
        > {
            private static let selector = #selector(
                URLSession.dataTask(with:completionHandler:) as (URLSession) -> (URLRequest, @escaping DataCompletionHandler) -> URLSessionDataTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback
            private let onTaskCompleted: TaskCompletedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws -> DataTaskWithURLRequestAndCompletion {
                try DataTaskWithURLRequestAndCompletion(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated,
                    onTaskCompleted: onTaskCompleted
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                self.onTaskCompleted = onTaskCompleted
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest, DataCompletionHandler?) -> URLSessionDataTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest, completionHandler -> URLSessionDataTask in
                    let modifiedRequest = self.modifyRequest(urlRequest)
                    let task: URLSessionDataTask

                    if completionHandler != nil {
                        var taskReference: URLSessionDataTask?
                        let newCompletionHandler: DataCompletionHandler = { data, response, error in
                            if let task = taskReference {
                                self.onTaskCompleted(task, data, error, false)
                            }
                            completionHandler?(data, response, error)
                        }

                        task = previousImplementation(session, Self.selector, modifiedRequest, newCompletionHandler)
                        taskReference = task
                        self.onTaskCreated(task, session, .none, true, false)
                    } else {
                        task = previousImplementation(session, Self.selector, modifiedRequest, completionHandler)
                        self.onTaskCreated(task, session, .none, false, false)
                    }

                    return task
                }
                }
            }
        }

        class DataTaskWithURLRequest: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest) -> URLSessionDataTask,
            @convention(block) (URLSession, URLRequest) -> URLSessionDataTask
        > {
            private static let selector = #selector(
                URLSession.dataTask(with:) as (URLSession) -> (URLRequest) -> URLSessionDataTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws -> DataTaskWithURLRequest {
                try DataTaskWithURLRequest(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest) -> URLSessionDataTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest -> URLSessionDataTask in
                    let task = previousImplementation(session, Self.selector, self.modifyRequest(urlRequest))
                    self.onTaskCreated(task, session, .none, false, false)
                    return task
                }
                }
            }
        }

        class DataTaskWithURLAndCompletion: MethodSwizzler<
            @convention(c) (URLSession, Selector, URL, DataCompletionHandler?) -> URLSessionDataTask,
            @convention(block) (URLSession, URL, DataCompletionHandler?) -> URLSessionDataTask
        > {
            private static let selector = #selector(
                URLSession.dataTask(with:completionHandler:) as (URLSession) -> (URL, @escaping DataCompletionHandler) -> URLSessionDataTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest

            static func build(modifyRequest: @escaping (URLRequest) -> URLRequest) throws -> DataTaskWithURLAndCompletion {
                try DataTaskWithURLAndCompletion(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest
                )
            }

            private init(selector: Selector, klass: AnyClass, modifyRequest: @escaping (URLRequest) -> URLRequest) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URL, DataCompletionHandler?) -> URLSessionDataTask
                swizzle(method) { _ -> Signature in { session, url, completionHandler -> URLSessionDataTask in
                    let request = self.modifyRequest(URLRequest(url: url))
                    if let completionHandler {
                        return session.dataTask(with: request, completionHandler: completionHandler)
                    }
                    return session.dataTask(with: request)
                }
                }
            }
        }

        class DataTaskWithURL: MethodSwizzler<
            @convention(c) (URLSession, Selector, URL) -> URLSessionDataTask,
            @convention(block) (URLSession, URL) -> URLSessionDataTask
        > {
            private static let selector = #selector(
                URLSession.dataTask(with:) as (URLSession) -> (URL) -> URLSessionDataTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest

            static func build(modifyRequest: @escaping (URLRequest) -> URLRequest) throws -> DataTaskWithURL {
                try DataTaskWithURL(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest
                )
            }

            private init(selector: Selector, klass: AnyClass, modifyRequest: @escaping (URLRequest) -> URLRequest) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URL) -> URLSessionDataTask
                swizzle(method) { _ -> Signature in { session, url -> URLSessionDataTask in
                    session.dataTask(with: self.modifyRequest(URLRequest(url: url)))
                }
                }
            }
        }

        // MARK: - Upload tasks

        class UploadTaskWithRequestAndDataAndCompletion: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest, Data?, DataCompletionHandler?) -> URLSessionUploadTask,
            @convention(block) (URLSession, URLRequest, Data?, DataCompletionHandler?) -> URLSessionUploadTask
        > {
            private static let selector = #selector(
                URLSession.uploadTask(with:from:completionHandler:) as (URLSession) -> (URLRequest, Data?, @escaping DataCompletionHandler) -> URLSessionUploadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback
            private let onTaskCompleted: TaskCompletedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws -> UploadTaskWithRequestAndDataAndCompletion {
                try UploadTaskWithRequestAndDataAndCompletion(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated,
                    onTaskCompleted: onTaskCompleted
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                self.onTaskCompleted = onTaskCompleted
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest, Data?, DataCompletionHandler?) -> URLSessionUploadTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest, bodyData, completionHandler -> URLSessionUploadTask in
                    let modifiedRequest = self.modifyRequest(urlRequest)
                    let uploadBody: URLSessionUploadBodySource = bodyData.map(URLSessionUploadBodySource.data) ?? .none
                    let task: URLSessionUploadTask

                    if completionHandler != nil {
                        var taskReference: URLSessionUploadTask?
                        let newCompletionHandler: DataCompletionHandler = { data, response, error in
                            if let task = taskReference {
                                self.onTaskCompleted(task, data, error, false)
                            }
                            completionHandler?(data, response, error)
                        }

                        task = previousImplementation(session, Self.selector, modifiedRequest, bodyData, newCompletionHandler)
                        taskReference = task
                        self.onTaskCreated(task, session, uploadBody, true, false)
                    } else {
                        task = previousImplementation(session, Self.selector, modifiedRequest, bodyData, completionHandler)
                        self.onTaskCreated(task, session, uploadBody, false, false)
                    }

                    return task
                }
                }
            }
        }

        class UploadTaskWithRequestAndFileAndCompletion: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest, URL, DataCompletionHandler?) -> URLSessionUploadTask,
            @convention(block) (URLSession, URLRequest, URL, DataCompletionHandler?) -> URLSessionUploadTask
        > {
            private static let selector = #selector(
                URLSession.uploadTask(with:fromFile:completionHandler:) as (URLSession) -> (URLRequest, URL, @escaping DataCompletionHandler) -> URLSessionUploadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback
            private let onTaskCompleted: TaskCompletedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws -> UploadTaskWithRequestAndFileAndCompletion {
                try UploadTaskWithRequestAndFileAndCompletion(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated,
                    onTaskCompleted: onTaskCompleted
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                self.onTaskCompleted = onTaskCompleted
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest, URL, DataCompletionHandler?) -> URLSessionUploadTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest, fileURL, completionHandler -> URLSessionUploadTask in
                    let modifiedRequest = self.modifyRequest(urlRequest)
                    let task: URLSessionUploadTask

                    if completionHandler != nil {
                        var taskReference: URLSessionUploadTask?
                        let newCompletionHandler: DataCompletionHandler = { data, response, error in
                            if let task = taskReference {
                                self.onTaskCompleted(task, data, error, false)
                            }
                            completionHandler?(data, response, error)
                        }

                        task = previousImplementation(session, Self.selector, modifiedRequest, fileURL, newCompletionHandler)
                        taskReference = task
                        self.onTaskCreated(task, session, .uncapturable, true, false)
                    } else {
                        task = previousImplementation(session, Self.selector, modifiedRequest, fileURL, completionHandler)
                        self.onTaskCreated(task, session, .uncapturable, false, false)
                    }

                    return task
                }
                }
            }
        }

        class UploadTaskWithStreamedRequest: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest) -> URLSessionUploadTask,
            @convention(block) (URLSession, URLRequest) -> URLSessionUploadTask
        > {
            private static let selector = #selector(
                URLSession.uploadTask(withStreamedRequest:) as (URLSession) -> (URLRequest) -> URLSessionUploadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws -> UploadTaskWithStreamedRequest {
                try UploadTaskWithStreamedRequest(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest) -> URLSessionUploadTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest -> URLSessionUploadTask in
                    let task = previousImplementation(session, Self.selector, self.modifyRequest(urlRequest))
                    self.onTaskCreated(task, session, .uncapturable, false, false)
                    return task
                }
                }
            }
        }

        class UploadTaskWithRequestAndData: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest, Data) -> URLSessionUploadTask,
            @convention(block) (URLSession, URLRequest, Data) -> URLSessionUploadTask
        > {
            private static let selector = #selector(
                URLSession.uploadTask(with:from:) as (URLSession) -> (URLRequest, Data) -> URLSessionUploadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws -> UploadTaskWithRequestAndData {
                try UploadTaskWithRequestAndData(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest, Data) -> URLSessionUploadTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest, bodyData -> URLSessionUploadTask in
                    let task = previousImplementation(session, Self.selector, self.modifyRequest(urlRequest), bodyData)
                    self.onTaskCreated(task, session, .data(bodyData), false, false)
                    return task
                }
                }
            }
        }

        class UploadTaskWithRequestAndFile: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest, URL) -> URLSessionUploadTask,
            @convention(block) (URLSession, URLRequest, URL) -> URLSessionUploadTask
        > {
            private static let selector = #selector(
                URLSession.uploadTask(with:fromFile:) as (URLSession) -> (URLRequest, URL) -> URLSessionUploadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws -> UploadTaskWithRequestAndFile {
                try UploadTaskWithRequestAndFile(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest, URL) -> URLSessionUploadTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest, fileURL -> URLSessionUploadTask in
                    let task = previousImplementation(session, Self.selector, self.modifyRequest(urlRequest), fileURL)
                    self.onTaskCreated(task, session, .uncapturable, false, false)
                    return task
                }
                }
            }
        }

        // MARK: - Download tasks

        class DownloadTaskWithRequestAndCompletion: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest, DownloadCompletionHandler?) -> URLSessionDownloadTask,
            @convention(block) (URLSession, URLRequest, DownloadCompletionHandler?) -> URLSessionDownloadTask
        > {
            private static let selector = #selector(
                URLSession.downloadTask(with:completionHandler:) as (URLSession) -> (URLRequest, @escaping DownloadCompletionHandler) -> URLSessionDownloadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback
            private let onTaskCompleted: TaskCompletedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws -> DownloadTaskWithRequestAndCompletion {
                try DownloadTaskWithRequestAndCompletion(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated,
                    onTaskCompleted: onTaskCompleted
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback,
                onTaskCompleted: @escaping TaskCompletedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                self.onTaskCompleted = onTaskCompleted
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest, DownloadCompletionHandler?) -> URLSessionDownloadTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest, completionHandler -> URLSessionDownloadTask in
                    let modifiedRequest = self.modifyRequest(urlRequest)
                    let task: URLSessionDownloadTask

                    if completionHandler != nil {
                        var taskReference: URLSessionDownloadTask?
                        let newCompletionHandler: DownloadCompletionHandler = { url, response, error in
                            if let task = taskReference {
                                self.onTaskCompleted(task, nil, error, true)
                            }
                            completionHandler?(url, response, error)
                        }

                        task = previousImplementation(session, Self.selector, modifiedRequest, newCompletionHandler)
                        taskReference = task
                        self.onTaskCreated(task, session, .none, true, true)
                    } else {
                        task = previousImplementation(session, Self.selector, modifiedRequest, completionHandler)
                        self.onTaskCreated(task, session, .none, false, true)
                    }

                    return task
                }
                }
            }
        }

        class DownloadTaskWithURLAndCompletion: MethodSwizzler<
            @convention(c) (URLSession, Selector, URL, DownloadCompletionHandler?) -> URLSessionDownloadTask,
            @convention(block) (URLSession, URL, DownloadCompletionHandler?) -> URLSessionDownloadTask
        > {
            private static let selector = #selector(
                URLSession.downloadTask(with:completionHandler:) as (URLSession) -> (URL, @escaping DownloadCompletionHandler) -> URLSessionDownloadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest

            static func build(modifyRequest: @escaping (URLRequest) -> URLRequest) throws -> DownloadTaskWithURLAndCompletion {
                try DownloadTaskWithURLAndCompletion(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest
                )
            }

            private init(selector: Selector, klass: AnyClass, modifyRequest: @escaping (URLRequest) -> URLRequest) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URL, DownloadCompletionHandler?) -> URLSessionDownloadTask
                swizzle(method) { _ -> Signature in { session, url, completionHandler -> URLSessionDownloadTask in
                    let request = self.modifyRequest(URLRequest(url: url))
                    if let completionHandler {
                        return session.downloadTask(with: request, completionHandler: completionHandler)
                    }
                    return session.downloadTask(with: request)
                }
                }
            }
        }

        class DownloadTaskWithRequest: MethodSwizzler<
            @convention(c) (URLSession, Selector, URLRequest) -> URLSessionDownloadTask,
            @convention(block) (URLSession, URLRequest) -> URLSessionDownloadTask
        > {
            private static let selector = #selector(
                URLSession.downloadTask(with:) as (URLSession) -> (URLRequest) -> URLSessionDownloadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest
            private let onTaskCreated: TaskCreatedCallback

            static func build(
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws -> DownloadTaskWithRequest {
                try DownloadTaskWithRequest(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest,
                    onTaskCreated: onTaskCreated
                )
            }

            private init(
                selector: Selector,
                klass: AnyClass,
                modifyRequest: @escaping (URLRequest) -> URLRequest,
                onTaskCreated: @escaping TaskCreatedCallback
            ) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                self.onTaskCreated = onTaskCreated
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URLRequest) -> URLSessionDownloadTask
                swizzle(method) { previousImplementation -> Signature in { session, urlRequest -> URLSessionDownloadTask in
                    let task = previousImplementation(session, Self.selector, self.modifyRequest(urlRequest))
                    self.onTaskCreated(task, session, .none, false, true)
                    return task
                }
                }
            }
        }

        class DownloadTaskWithURL: MethodSwizzler<
            @convention(c) (URLSession, Selector, URL) -> URLSessionDownloadTask,
            @convention(block) (URLSession, URL) -> URLSessionDownloadTask
        > {
            private static let selector = #selector(
                URLSession.downloadTask(with:) as (URLSession) -> (URL) -> URLSessionDownloadTask
            )

            private let method: FoundMethod
            private let modifyRequest: (URLRequest) -> URLRequest

            static func build(modifyRequest: @escaping (URLRequest) -> URLRequest) throws -> DownloadTaskWithURL {
                try DownloadTaskWithURL(
                    selector: selector,
                    klass: URLSession.self,
                    modifyRequest: modifyRequest
                )
            }

            private init(selector: Selector, klass: AnyClass, modifyRequest: @escaping (URLRequest) -> URLRequest) throws {
                method = try Self.findMethod(with: selector, in: klass)
                self.modifyRequest = modifyRequest
                super.init()
            }

            func swizzle() {
                typealias Signature = @convention(block) (URLSession, URL) -> URLSessionDownloadTask
                swizzle(method) { _ -> Signature in { session, url -> URLSessionDownloadTask in
                    session.downloadTask(with: self.modifyRequest(URLRequest(url: url)))
                }
                }
            }
        }
    }

#endif

// swiftlint:enable nesting
