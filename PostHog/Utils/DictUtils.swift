//
//  DictUtils.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 27.10.23.
//

import CoreGraphics
import Foundation

func toJSONData(_ dict: [String: Any]?, options: JSONSerialization.WritingOptions = []) -> Data? {
    guard let sanitized = sanitizeDictionary(dict) else {
        return nil
    }
    do {
        return try JSONSerialization.data(withJSONObject: sanitized, options: options)
    } catch {
        hedgeLog("Failed to serialize dictionary to JSON: \(error)")
        return nil
    }
}

func toJSONData(_ dicts: [[String: Any]?], options: JSONSerialization.WritingOptions = []) -> Data? {
    let sanitized = dicts.compactMap { sanitizeDictionary($0) }
    do {
        return try JSONSerialization.data(withJSONObject: sanitized, options: options)
    } catch {
        hedgeLog("Failed to serialize array to JSON: \(error)")
        return nil
    }
}

func fromJSONData(_ data: Data, options: JSONSerialization.ReadingOptions = []) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: data, options: options) as? [String: Any]
}

/// Removes or converts values that cannot be serialized to JSON.
///
/// `URL` values are converted to absolute strings, `Date` values to ISO-8601 strings and
/// `Set`/`NSSet` values to arrays of their elements, including when they are nested inside
/// dictionaries or arrays. Other non-serializable values are dropped. A nested dictionary
/// is kept when it still has serializable values; if every nested value is dropped it
/// becomes `{}`, matching posthog-js. On the previous release the parent key was omitted
/// instead. A nested array whose items are all dropped is omitted entirely so identify does
/// not overwrite a person property with `[]`.
///
/// - Parameter dict: Dictionary to sanitize.
/// - Returns: A sanitized dictionary, or `nil` when the input is `nil` or empty.
func sanitizeDictionary(_ dict: [String: Any]?) -> [String: Any]? {
    if dict == nil || dict!.isEmpty {
        return nil
    }

    var newDict = dict!

    for (key, value) in newDict where !isValidObject(value) {
        if let sanitized = sanitizeInvalidValue(value) {
            newDict[key] = sanitized
            continue
        }

        newDict.removeValue(forKey: key)
        hedgeLog("property: \(key) isn't serializable, dropping the item")
    }

    return newDict
}

/// Converts one non-JSON value, or `nil` when it should be dropped.
/// Dictionaries and arrays are sanitized in place so one bad child does not discard its siblings.
private func sanitizeInvalidValue(_ value: Any) -> Any? {
    if let url = value as? URL {
        return url.absoluteString
    }
    if let date = value as? Date {
        return ISO8601DateFormatter().string(from: date)
    }
    if let nested = value as? [String: Any] {
        return sanitizeDictionary(nested) ?? [:]
    }
    if let nested = value as? [AnyHashable: Any] {
        return sanitizeDictionary(stringKeyed(nested)) ?? [:]
    }
    if let set = value as? NSSet {
        let sanitized = sanitizeArray(set.allObjects)
        return sanitized.isEmpty ? nil : sanitized
    }
    if let array = value as? [Any] {
        let sanitized = sanitizeArray(array)
        return sanitized.isEmpty ? nil : sanitized
    }
    return nil
}

/// Converts a key with a natural string form (number, boolean or `NSNull`) the way a JSON encoder
/// writes it, and drops only a key with no such form, so the rest of the dictionary is kept.
private func stringKeyed(_ dict: [AnyHashable: Any]) -> [String: Any] {
    var result: [String: Any] = [:]
    for (key, value) in dict {
        if let string = jsonKeyString(key.base) {
            result[string] = value
        }
    }
    return result
}

private func jsonKeyString(_ key: Any) -> String? {
    switch key {
    case let string as String:
        return string
    case let number as NSNumber:
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "true" : "false"
        }
        return number.stringValue
    case is NSNull:
        return "null"
    default:
        return nil
    }
}

private func sanitizeArray(_ array: [Any]) -> [Any] {
    var sanitized: [Any] = []
    sanitized.reserveCapacity(array.count)

    for value in array {
        if isValidObject(value) {
            sanitized.append(value)
            continue
        }
        if let converted = sanitizeInvalidValue(value) {
            sanitized.append(converted)
            continue
        }
        hedgeLog("array item isn't serializable, dropping the item")
    }

    return sanitized
}

/// Person and group property updates keep their null values: `$set: ["plan": NSNull()]` is how a
/// caller clears a person property, so these values are sent as given.
private let nullPreservingPropertyKeys: Set<String> = ["$set", "$set_once", "$group_set"]

/// Removes null-valued object members from event properties before they are written to the queue
/// or sent, as the sdk-specs capture requirement "Capture drops null-valued object properties" asks.
///
/// Recurses into nested dictionaries, including dictionaries inside arrays. Null array elements are
/// kept at their index, and a dictionary emptied by the cleanup stays `{}`. Other values (`false`,
/// `0`, `""`, `"null"`, empty containers) are unchanged. `$set`, `$set_once` and `$group_set` are
/// left as given.
///
/// - Parameter properties: Event properties, after `beforeSend`.
/// - Returns: The properties without null-valued object members.
func droppingNullProperties(_ properties: [String: Any]) -> [String: Any] {
    var result = properties
    for (key, value) in properties where !nullPreservingPropertyKeys.contains(key) {
        if let cleaned = droppingNulls(in: value) {
            result[key] = cleaned
        } else if isNullValue(value) {
            result.removeValue(forKey: key)
        }
    }
    return result
}

/// Returns `value` with null object members removed, or `nil` when it is not a container or has
/// nothing to remove, so unchanged containers are not copied.
private func droppingNulls(in value: Any) -> Any? {
    if let dict = value as? [String: Any] {
        return droppingNulls(inDictionary: dict)
    }
    // Number or boolean keys are stringified later by `sanitizeDictionary`, so clean these too.
    if let dict = value as? [AnyHashable: Any] {
        return droppingNulls(inDictionary: dict)
    }
    if let array = value as? [Any] {
        var result = array
        var changed = false
        for (index, element) in array.enumerated() {
            // Null elements stay at their index; only objects inside the array are cleaned.
            if let cleaned = droppingNulls(in: element) {
                result[index] = cleaned
                changed = true
            }
        }
        return changed ? result : nil
    }
    return nil
}

private func droppingNulls<Key: Hashable>(inDictionary dict: [Key: Any]) -> [Key: Any]? {
    var result = dict
    var changed = false
    for (key, member) in dict {
        if let cleaned = droppingNulls(in: member) {
            result[key] = cleaned
            changed = true
        } else if isNullValue(member) {
            result.removeValue(forKey: key)
            changed = true
        }
    }
    return changed ? result : nil
}

/// Whether a value is missing or serializes as JSON `null`: `nil`, `NSNull`, or a `nil` optional boxed in `Any`.
func isNullValue(_ value: Any?) -> Bool {
    guard let value else { return true }
    if value is NSNull { return true }
    let mirror = Mirror(reflecting: value)
    return mirror.displayStyle == .optional && mirror.children.isEmpty
}

private func isValidObject(_ object: Any) -> Bool {
    if object is String || object is Bool {
        return true
    }
    // Check for invalid floating point values (.infinity, NaN)
    if let double = object as? Double {
        return double.isFinite
    }
    if let float = object as? Float {
        return float.isFinite
    }
    if let cgFloat = object as? CGFloat {
        return cgFloat.isFinite
    }
    if object is any Numeric || object is NSNumber {
        return true
    }
    if object is [Any?] || object is [String: Any?] {
        return JSONSerialization.isValidJSONObject(object)
    }
    // workaround [object] since isValidJSONObject only accepts an Array or Dict
    return JSONSerialization.isValidJSONObject([object])
}
