//
//  PostHogFlagsResponseV4Test.swift
//  PostHogTests
//

import CryptoKit
import Foundation
@testable import PostHog
import Testing

/// The fixtures are copied unchanged from posthog-sdk-test-harness; `fixture_flag_rules_v2_source.json` names the release.
@Suite("Test /flags?v=4 records")
struct PostHogFlagsResponseV4Test {
    private func parse(_ json: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
    }

    private func loadFixture(_ name: String) throws -> [String: Any] {
        let url = try #require(Bundle.test.url(forResource: "fixture_flag_rules_v2_\(name)", withExtension: "json"))
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// Compares as JSON text, so that a boolean doesn't equal `0` or `1`.
    private func isEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        let encoded = [lhs, rhs].map { try? JSONSerialization.data(withJSONObject: [$0 ?? NSNull()], options: .sortedKeys) }
        return encoded[0] != nil && encoded[0] == encoded[1]
    }

    private func readRecord(_ json: String) throws -> [String: Any] {
        let (flags, _) = try PostHogFlagsResponseV4.readFlags(["garden": parse(json)])
        return try #require(flags["garden"] as? [String: Any])
    }

    /// Sets or removes (`value == nil`) the member at a JSON pointer.
    private func apply(_ path: ArraySlice<String>, _ value: Any?, to object: [String: Any]) -> [String: Any] {
        guard let name = path.first else { return object }
        var object = object
        if path.count == 1 {
            object[name] = value
        } else {
            object[name] = apply(path.dropFirst(), value, to: object[name] as? [String: Any] ?? [:])
        }
        return object
    }

    /// Checks the older members that the getters read against a contract value and payload.
    private func expectLegacy(_ record: [String: Any], value: Any?, payload: Any?, _ id: String) throws {
        let legacyValue = record["variant"] as? String ?? record["enabled"]
        #expect(isEqual(legacyValue, value), "\(id)")
        let sent = (record["metadata"] as? [String: Any])?["payload"]
        let decoded = try (sent as? String).map(parse)
        #expect(isEqual(decoded, payload), "\(id)")
    }

    @Test("the fixtures are unchanged", arguments: ["readers", "value_evaluation"])
    func fixtureDigests(name: String) throws {
        let files = try #require(try loadFixture("source")["files"] as? [String: [String: String]])
        let file = try #require(files.first { $0.key.hasSuffix("\(name).json") })
        let url = try #require(Bundle.test.url(forResource: "fixture_flag_rules_v2_\(name)", withExtension: "json"))
        let digest = try SHA256.hash(data: Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == file.value["sha256"])
    }

    @Test("reads the contract's reader fixtures")
    func readerFixtures() throws {
        let fixture = try loadFixture("readers")
        let templates = try #require(fixture["templates"] as? [String: [String: Any]])
        let cases = try #require(fixture["cases"] as? [[String: Any]])
        #expect(!cases.isEmpty)

        for test in cases {
            let id = try #require(test["id"] as? String)
            var body = try #require(templates[test["template"] as? String ?? ""])
            for pointer in test["remove"] as? [String] ?? [] {
                body = apply(pointer.components(separatedBy: "/").dropFirst(), nil, to: body)
            }
            for (pointer, value) in test["set"] as? [String: Any] ?? [:] {
                body = apply(pointer.components(separatedBy: "/").dropFirst(), value, to: body)
            }
            let expected = try #require(test["reader"] as? [String: Any])
            let key = try #require(expected["requested_key"] as? String)
            let flags = PostHogFlagsResponseV4.readFlags(body["flags"] as? [String: Any] ?? [:]).flags
            let record = flags[key] as? [String: Any]

            switch expected["error_code"] as? String {
            case "FLAG_NOT_FOUND":
                #expect(record == nil, "\(id)")
            case "PARSE_ERROR":
                #expect(isEqual(record, ["key": key, "enabled": false]), "\(id)")
            case "GENERAL":
                #expect(record?["failed"] as? Bool == true, "\(id)")
                #expect(record?["value"] is NSNull, "\(id)")
                #expect((record?["metadata"] as? [String: Any])?["payload"] == nil, "\(id)")
            default:
                let record = try #require(record, "\(id)")
                #expect(record["failed"] == nil, "\(id)")
                try expectLegacy(record, value: expected["value"], payload: expected["legacy_payload"], id)
                if record["value"] != nil {
                    let configVersion = (record["metadata"] as? [String: Any])?["config_version"]
                    #expect(isEqual(configVersion, expected["config_version"]), "\(id)")
                }
            }
        }
    }

    @Test("derives the older members from every typed value of the contract corpus")
    func typedValueCorpus() throws {
        let cases = try #require(try loadFixture("value_evaluation")["cases"] as? [[String: Any]])
        var ran = 0
        for test in cases {
            let id = try #require(test["id"] as? String)
            let expected = try #require(test["expected"] as? [String: Any])
            guard expected["status"] as? String == "success" else { continue }
            let value = try #require(expected["value"])
            let legacy = try #require(test["legacy"] as? [String: Any])
            let sent: [String: Any] = [
                "key": "garden", "value": value,
                "metadata": ["id": 401, "version": 3, "config_version": 2, "payload": NSNull()] as [String: Any],
            ]
            let result = PostHogFlagsResponseV4.readFlags(["garden": sent])
            let record = try #require(result.flags["garden"] as? [String: Any])
            #expect(!result.hasUntypedRecords, "\(id)")
            #expect(isEqual(record["value"], value), "\(id)")
            try expectLegacy(record, value: legacy["value"], payload: legacy["payload"], id)
            ran += 1
        }
        #expect(ran > 0)
    }

    @Test("keeps the typed value, reason and rule metadata, and drops unknown fields")
    func keepsRecordContext() throws {
        let record = try readRecord("""
        {"key": "another-key", "value": "arm-value", "extra": 1,
         "reason": {"code": "experiment_split", "condition_index": 1.0, "description": "Assigned"},
         "metadata": {"id": 12, "version": 8, "config_version": 2, "description": null, "payload": "{\\"a\\":1}",
                      "has_experiment": true, "rule_type": "experiment", "rule_id": "rule-1", "variant_key": "test",
                      "forced_variant": true, "experiment_id": 9, "extra": []}}
        """)
        #expect(isEqual(record, try parse("""
        {"key": "garden", "value": "arm-value", "enabled": true, "variant": "arm-value",
         "reason": {"code": "experiment_split", "condition_index": 1, "description": "Assigned"},
         "metadata": {"id": 12, "version": 8, "config_version": 2, "payload": "{\\"a\\":1}",
                      "has_experiment": true, "rule_type": "experiment", "rule_id": "rule-1", "variant_key": "test",
                      "forced_variant": true}}
        """)))
    }

    @Test("a number or object value is its own payload", arguments: [
        ("1", "1"), ("0", "0"), ("1.5", "1.5"), ("{}", "{}"), (#"{"b":[1,true],"a":null}"#, #"{"a":null,"b":[1,true]}"#),
    ])
    func jsonValueIsItsPayload(value: String, payload: String) throws {
        let record = try readRecord(#"{"value": \#(value), "metadata": {"payload": "\"ignored\""}}"#)
        #expect(record["enabled"] as? Bool == true)
        #expect(record["variant"] == nil)
        #expect((record["metadata"] as? [String: Any])?["payload"] as? String == payload)
    }

    @Test("a wrongly typed field makes only its own record unreadable", arguments: [
        #""on""#, "null", "[]", #"{"value": [1]}"#, #"{"key": 1, "value": true}"#,
        #"{"value": true, "failed": "no"}"#, #"{"value": true, "failed": 1}"#,
        #"{"value": true, "reason": "text"}"#, #"{"value": true, "reason": {"code": 1}}"#,
        #"{"value": true, "reason": {"condition_index": 0.5}}"#, #"{"value": true, "reason": {"description": false}}"#,
        #"{"value": true, "metadata": []}"#, #"{"value": true, "metadata": {"id": "1"}}"#,
        #"{"value": true, "metadata": {"id": true}}"#, #"{"value": true, "metadata": {"version": 1.5}}"#,
        #"{"value": true, "metadata": {"description": 1}}"#, #"{"value": true, "metadata": {"has_experiment": 1}}"#,
        #"{"value": true, "metadata": {"config_version": "2"}}"#, #"{"value": true, "metadata": {"rule_type": 1}}"#,
        #"{"value": true, "metadata": {"rule_id": 1}}"#, #"{"value": true, "metadata": {"variant_key": 1}}"#,
        #"{"value": true, "metadata": {"forced_variant": "yes"}}"#, #"{"value": true, "metadata": {"experiment_id": "1"}}"#,
        #"{"value": [1], "failed": true}"#,
    ])
    func unreadableRecord(json: String) throws {
        let flags = try PostHogFlagsResponseV4.readFlags(["garden": parse(json), "sibling": parse(#"{"value": "blue"}"#)]).flags
        #expect(isEqual(flags["garden"], ["key": "garden", "enabled": false] as [String: Any]))
        #expect((flags["sibling"] as? [String: Any])?["variant"] as? String == "blue")
    }

    @Test("a failed record has no value and no payload")
    func failedRecord() throws {
        let record = try readRecord("""
        {"value": "blue", "failed": true, "reason": {"code": "missing_dependency"}, "metadata": {"id": 1, "payload": "1"}}
        """)
        #expect(isEqual(record, try parse("""
        {"key": "garden", "failed": true, "enabled": false, "value": null,
         "reason": {"code": "missing_dependency"}, "metadata": {"id": 1}}
        """)))
    }

    @Test("a record without a typed value is returned as sent")
    func olderRecord() throws {
        let sent = try #require(try parse("""
        {"enabled": true, "variant": "blue", "metadata": {"id": 1, "rule_type": 7, "payload": "1"}}
        """) as? [String: Any])
        let result = PostHogFlagsResponseV4.readFlags(["garden": sent])
        #expect(result.hasUntypedRecords)
        #expect(isEqual(result.flags["garden"], sent))
    }
}
