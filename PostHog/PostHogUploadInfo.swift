//
//  PostHogUploadInfo.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 13.10.23.
//

import Foundation

struct PostHogUploadInfo {
    let statusCode: Int?
    let error: Error?
    let retryAfter: TimeInterval?
    /// Record IDs a 2xx response asked to retry (capture V1 per-event results).
    /// The rest of the batch is delivered. `nil` or empty means the whole batch
    /// shares `statusCode`'s outcome.
    let retryRecordIds: Set<String>?
    /// Record IDs the server refused for their size, which still hold content to remove. The queue
    /// removes it and resends them once; they aren't counted as failures.
    let sizeRefusedRecordIds: Set<String>?

    init(statusCode: Int?, error: Error?, retryAfter: TimeInterval? = nil, retryRecordIds: Set<String>? = nil,
         sizeRefusedRecordIds: Set<String>? = nil)
    {
        self.statusCode = statusCode
        self.error = error
        self.retryAfter = retryAfter
        self.retryRecordIds = retryRecordIds
        self.sizeRefusedRecordIds = sizeRefusedRecordIds
    }
}
