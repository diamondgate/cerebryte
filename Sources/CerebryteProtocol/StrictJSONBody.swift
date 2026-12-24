import Foundation

/// Why a signed JSON body was refused. Raw values are stable and match the roster's reasons.
public enum StrictJSONBodyError: String, Error, Equatable, Sendable, CaseIterable {
  case malformedBody = "malformed_body"
  case duplicateMemberName = "duplicate_member_name"
  case nonASCIIMemberName = "non_ascii_member_name"
  case nonIntegerNumber = "non_integer_number"
  /// A member the model does not define, or a `null` where a member may only be omitted.
  case unknownField = "unknown_field"
}

/// Decodes a signed body under the rules the roster set for signed JSON (docs/spec/roster.md): I-JSON checked
/// on the exact bytes first, integer numbers only, ASCII member names, and no member the model does not
/// know, since an engine that ignored a newer sender's field could apply looser rules than intended. Value
/// ranges are the model's own checks.
public enum StrictJSONBody {
  /// What ``decode(_:from:unknownMembers:)`` does with a member the model does not define.
  public enum UnknownMembers: Sendable {
    /// Refused as `unknown_field`: every signed body but the session accept's.
    case refused
    /// Ignored, for a body whose spec makes every other member advisory (docs/spec/session.md, "The accept").
    /// The scan still covers them. Only for a model whose members are all required: the comparison skipped here
    /// is also what refuses a `null` in place of an omitted optional member.
    case ignored
  }

  public static func decode<T: Codable>(
    _ type: T.Type, from body: Data, unknownMembers: UnknownMembers = .refused
  ) throws(StrictJSONBodyError) -> T {
    do {
      try StrictJSON.validate(body)
    } catch .duplicateMemberName {
      throw .duplicateMemberName
    } catch .nonASCIIMemberName {
      throw .nonASCIIMemberName
    } catch .nonIntegerNumber {
      throw .nonIntegerNumber
    } catch {
      throw .malformedBody
    }
    let value: T
    do {
      value = try JSONDecoder().decode(T.self, from: body)
    } catch {
      throw .malformedBody
    }
    if unknownMembers == .ignored { return value }
    // Codable ignores unknown keys; compare against what the model can represent.
    guard let original = try? JSONSerialization.jsonObject(with: body),
      let encoded = try? JSONEncoder().encode(value),
      let known = try? JSONSerialization.jsonObject(with: encoded),
      keys(of: original, areWithin: known)
    else { throw .unknownField }
    return value
  }
}

/// Whether every object member in `value` also appears, at the same place, in `known`.
func keys(of value: Any, areWithin known: Any) -> Bool {
  if let object = value as? [String: Any] {
    guard let knownObject = known as? [String: Any] else { return false }
    return object.allSatisfy { key, child in knownObject[key].map { keys(of: child, areWithin: $0) } ?? false
    }
  }
  if let array = value as? [Any] {
    guard let knownArray = known as? [Any], array.count == knownArray.count else { return false }
    return zip(array, knownArray).allSatisfy { keys(of: $0, areWithin: $1) }
  }
  return true
}
