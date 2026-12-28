//
//  PostHogFlagsResponseV4.swift
//  PostHog
//

import Foundation

/// Reads the flag records of the `/flags?v=4` response.
///
/// A v4 record carries one typed `value` (boolean, string, number, object or null) instead of
/// `enabled` and `variant`, plus a structured reason and rule metadata. The rest of the SDK reads the
/// older members, so they are derived from `value` here: a boolean as is, a string as the variant,
/// `null` as `false`, and a number or object as `true` with the value as its JSON payload.
///
/// The typed value and the rule metadata stay in the record under their wire names, so they are
/// cached with the flag. They are internal: no public API returns a record.
enum PostHogFlagsResponseV4 {
    /// Thrown for a known field with the wrong JSON type. It makes only its own record unreadable.
    private struct UnreadableRecord: Error {}

    private typealias Fields = [(name: String, isValid: (Any) -> Bool)]

    // The known fields and the JSON type of each. Unknown fields are ignored.
    private static let recordFields: Fields = [
        // The flag key is the record's map key. A `key` that is not a string fails the record;
        // a string that differs from the map key is ignored.
        ("key", isString),
        ("failed", isBool),
    ]
    private static let reasonFields: Fields = [
        ("code", isString),
        ("condition_index", isInteger),
        ("description", isString),
    ]
    private static let metadataFields: Fields = [
        ("id", isInteger),
        ("version", isInteger),
        ("description", isString),
        ("has_experiment", isBool),
        ("config_version", isInteger),
        ("rule_type", isString),
        ("rule_id", isString),
        ("variant_key", isString),
        ("forced_variant", isBool),
        // Checked like every known field, but not kept.
        ("experiment_id", isInteger),
    ]

    /// Returns the records with every typed one replaced by its stored form. A record without `value`
    /// comes from a server that does not serve v4 and is returned as sent. A record that can't be read
    /// becomes a disabled flag, which doesn't affect the other records.
    ///
    /// `hasUntypedRecords` says whether any record came without a typed `value`.
    static func readFlags(_ flags: [String: Any]) -> (flags: [String: Any], hasUntypedRecords: Bool) {
        var hasUntypedRecords = false
        var records = [String: Any]()
        for (key, raw) in flags {
            if let record = raw as? [String: Any], record["value"] == nil {
                hasUntypedRecords = true
                records[key] = record
            } else {
                records[key] = (try? readRecord(key, raw)) ?? ["key": key, "enabled": false]
            }
        }
        return (records, hasUntypedRecords)
    }

    private static func readRecord(_ key: String, _ raw: Any) throws -> [String: Any] {
        guard let raw = raw as? [String: Any], let sentValue = raw["value"] else {
            throw UnreadableRecord()
        }
        let failed = try readFields(raw, recordFields)["failed"] as? Bool == true
        let reason = try readObject(raw["reason"], reasonFields)
        var metadata = try readObject(raw["metadata"], metadataFields)
        metadata?["experiment_id"] = nil
        // The value of a failed record is checked but not used.
        let valuePayload = try readValuePayload(sentValue)

        var record: [String: Any] = ["key": key]
        if failed {
            record["failed"] = true
            record["enabled"] = false
            record["value"] = NSNull()
        } else {
            let variant = sentValue as? String
            record["enabled"] = variant != nil || valuePayload != nil || (isBool(sentValue) && sentValue as? Bool == true)
            record["variant"] = variant
            record["value"] = sentValue
            // A number or object value is its own payload; one sent beside it is ignored.
            if let payload = valuePayload ?? (raw["metadata"] as? [String: Any])?["payload"] {
                metadata = metadata ?? [:]
                metadata?["payload"] = payload
            }
        }
        record["reason"] = reason
        record["metadata"] = metadata
        return record
    }

    /// The JSON payload of a number or object value, `nil` for a boolean, string or null. Any other value throws.
    private static func readValuePayload(_ value: Any) throws -> String? {
        if value is NSNull || isString(value) || isBool(value) {
            return nil
        }
        guard value is NSNumber || value is [String: Any],
              JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
              let payload = String(data: data, encoding: .utf8)
        else {
            throw UnreadableRecord()
        }
        return payload
    }

    /// The known fields of an optional object. A missing or null object reads as absent.
    private static func readObject(_ raw: Any?, _ fields: Fields) throws -> [String: Any]? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let object = raw as? [String: Any] else { throw UnreadableRecord() }
        return try readFields(object, fields)
    }

    /// The known fields that are present. A null field reads as absent.
    private static func readFields(_ object: [String: Any], _ fields: Fields) throws -> [String: Any] {
        var result = [String: Any]()
        for (name, isValid) in fields {
            guard let value = object[name], !(value is NSNull) else { continue }
            guard isValid(value) else { throw UnreadableRecord() }
            result[name] = value
        }
        return result
    }

    private static func isString(_ value: Any) -> Bool {
        value is String
    }

    // `is Bool` also accepts a JSON `1`, so check the CFBoolean type.
    private static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// JSON has one number type, so an integral number such as `2.0` is an integer.
    private static func isInteger(_ value: Any) -> Bool {
        guard let number = value as? NSNumber, !isBool(value) else { return false }
        return number.doubleValue.truncatingRemainder(dividingBy: 1) == 0
    }
}
