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
/// on the exact bytes first, integer numbers only, ASCII member names, byte members in canonical base64, and, for
/// every signed body but the session accept, no member the model does not know, since an engine that ignored a
/// newer sender's field could apply looser rules than intended. Value ranges are the model's own checks.
public enum StrictJSONBody {
  /// What ``decode(_:from:unknownMembers:)`` does with a member the model does not define.
  package enum UnknownMembers: Sendable {
    /// Refused as `unknown_field`: every signed body but the session accept's.
    case refused
    /// A top-level member whose name is none of `knownMembers`, the model's own member names, is ignored, for a
    /// body whose spec makes every such member advisory (docs/spec/session.md, "The accept"). The scan still
    /// covers it, and it never reaches `JSONSerialization`, so an integer of any size in it is taken. A member of
    /// those names, its name escaped or not, is compared as under ``refused``, so a `null` in place of an omitted
    /// optional member, or a member nested in it that the model does not define, is still `unknown_field`.
    case ignored(knownMembers: Set<String>)
  }

  public static func decode<T: Codable>(_ type: T.Type, from body: Data) throws(StrictJSONBodyError) -> T {
    try decode(type, from: body, unknownMembers: .refused)
  }

  package static func decode<T: Codable>(
    _ type: T.Type, from body: Data, unknownMembers: UnknownMembers
  ) throws(StrictJSONBodyError) -> T {
    let members: [StrictJSON.Member]?
    do {
      members = try StrictJSON.validate(body)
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
      value = try decoder().decode(T.self, from: body)
    } catch {
      throw .malformedBody
    }
    // Codable ignores unknown keys; compare against what the model can represent.
    guard let original = try? JSONSerialization.jsonObject(with: compared(body, members, unknownMembers)),
      let encoded = try? JSONEncoder().encode(value),
      let known = try? JSONSerialization.jsonObject(with: encoded),
      keys(of: original, areWithin: known)
    else { throw .unknownField }
    return value
  }

  /// The value of `body`, to be read where it stands, once the whole of it is scanned under the rules a signed body's
  /// bytes are checked by, but with numbers of any form and stricter member names: JSON text, one value, valid
  /// UTF-8, member names of printable ASCII, no two in one object the same ignoring case, and nesting at most
  /// ``StrictJSON/maximumDepth`` deep. For a body the engine carries but does not sign, such as a model provider's
  /// request, whose numbers are the provider's to read. Nothing of it is built: reading it costs no memory beyond
  /// the values read.
  package static func view(_ body: Data) throws(StrictJSONViewError) -> StrictJSONView {
    do {
      return try StrictJSON.view(body)
    } catch .duplicateMemberName {
      throw .duplicateMemberName
    } catch .nonASCIIMemberName {
      throw .nonASCIIMemberName
    } catch .controlInMemberName {
      throw .controlInMemberName
    } catch {
      throw .malformedBody
    }
  }

  /// The bytes `text` spells as a byte member of a signed JSON body: canonical base64 (docs/spec/signed-object.md,
  /// "Conventions"), the standard alphabet, padded, with zero unused bits and no whitespace. Nil for any other
  /// spelling. `Data(base64Encoded:)` alone also takes one whose unused bits are not zero, such as `AR==` for the
  /// byte 1, so the bytes must re-encode to `text` exactly.
  package static func bytes(base64 text: String) -> Data? {
    guard let bytes = Data(base64Encoded: text), bytes.base64EncodedString() == text else { return nil }
    return bytes
  }

  /// A decoder whose `Data` members are read by ``bytes(base64:)``, so a member in any other spelling does not
  /// decode.
  static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dataDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      guard let bytes = bytes(base64: try container.decode(String.self)) else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "not canonical base64")
      }
      return bytes
    }
    return decoder
  }

  /// What is compared with the model: `body`, or under ``UnknownMembers/ignored(knownMembers:)`` an object of
  /// only the members it names, cut from the body's own bytes by the scanner's spans.
  private static func compared(
    _ body: Data, _ members: [StrictJSON.Member]?, _ unknownMembers: UnknownMembers
  ) -> Data {
    guard case .ignored(let knownMembers) = unknownMembers, let members else { return body }
    let bytes = [UInt8](body)
    let kept = members.filter { knownMembers.contains(String(decoding: $0.name, as: UTF8.self)) }
    var object: [UInt8] = [UInt8(ascii: "{")]
    for (index, member) in kept.enumerated() {
      if index > 0 { object.append(UInt8(ascii: ",")) }
      object += bytes[member.span]
    }
    object.append(UInt8(ascii: "}"))
    return Data(object)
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

/// Why ``StrictJSONBody/view(_:)`` refused a body. Raw values are stable tokens, the first three a signed body's.
package enum StrictJSONViewError: String, Error, Equatable, Sendable {
  case malformedBody = "malformed_body"
  /// Two members of one object have names the same ignoring case.
  case duplicateMemberName = "duplicate_member_name"
  case nonASCIIMemberName = "non_ascii_member_name"
  /// A member name has a control byte, below `0x20` or `0x7F`.
  case controlInMemberName = "control_member_name"
}
