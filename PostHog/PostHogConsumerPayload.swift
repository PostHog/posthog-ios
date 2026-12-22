//
//  PostHogConsumerPayload.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 13.10.23.
//

import Foundation

/// Payload handed from `PostHogQueue.take` to the send pipeline. Generic over
/// the record type so the same queue infrastructure can ship `PostHogEvent`
/// (events / replay snapshots) and `PostHogLogRecord` (logs).
struct PostHogConsumerPayload<Record> {
    let records: [Record]
    let completion: (Bool) -> Void
    /// Removes every record except those whose `QueueEndpoint.recordId` is in
    /// the given set, then ends the flush so the kept records wait for backoff.
    /// The second argument maps a kept record ID to the encoded record that replaces its stored one.
    let completeKeeping: (Set<String>, [String: Data]) -> Void
    /// Like `completeKeeping`, but sends the kept records right away as the next request of the same
    /// flush, which then goes on with the records after them.
    let resendKeeping: (Set<String>, [String: Data]) -> Void
    /// Keeps every record and ends the flush. The next flush resends exactly
    /// these records first, as another attempt of the same request.
    let completeRetrying: () -> Void
}
