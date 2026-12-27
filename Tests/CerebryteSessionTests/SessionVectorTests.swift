import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteSession

// Session vectors (spec/vectors/session.json): one handshake and its frames, made with fixed X-Wing keys whose seeds
// are in the file, and the refusals of each step. The library checks every step. A second decoder, written from
// docs/spec/session.md and sharing none of the library's session code, checks the handshake and every step of the
// `requests` and `responses` cases: those that are accepted or opened.

@Test(.timeLimit(.minutes(1))) func sessionVectorsCheckAsSpecified() throws {
  let mismatches = try SessionVectorFile.load(SessionVectorFile.name).mismatches()
  #expect(mismatches.isEmpty, "\(mismatches)")
}

@Test(.timeLimit(.minutes(1))) func sessionVectorsOpenUnderASecondDecoder() throws {
  let mismatches = try SessionVectorFile.load(SessionVectorFile.name).decodedIndependently()
  #expect(mismatches.isEmpty, "\(mismatches)")
}

/// The generator writes the file's manifest, each plaintext digest and each drawn value's spelling included. The
/// writer leaves the file only when it does, and this pins every digest and spelling to the generator's whatever
/// base the manifest check compares with.
@Test(.timeLimit(.minutes(1))) func theGeneratorMakesTheSessionVectorsManifest() throws {
  #expect(try SessionVectorFile.load(SessionVectorFile.name).hasManifest(of: SessionVectorGenerator().file()))
}

/// An object given in place of another that the library refuses alike fails a check. The second decoder catches a
/// frame by its plaintext's digest, the type it opens as or its pinned ciphertext, as it does a frame that opens
/// given in place of one that does not, or one that does not in place of one that does; given the other frame's
/// members too, it passes and the generator's manifest does not. The generator's manifest catches an accept by its
/// key's spelling.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("accept-key-url-safe", "accept-key-unpadded", false),
    ("accept-key-line-break", "accept-key-unused-bits-set", false),
    ("accept-key-unused-bits-set", "accept-key-url-safe", false),
    ("response-status-99", "response-status-600", false),
    ("request-method-lowercase", "request-path-with-space", false),
    ("request-truncated", "request-not-whole-buckets", false),
    ("request-not-whole-buckets", "request-truncated", false),
    ("response-status-99", "response-status-600", true),
    ("request-method-lowercase", "request-path-with-space", true),
    ("request-truncated", "request-not-whole-buckets", true),
    ("close-forged", "request-retyped-as-close", false),
    ("request-retyped-as-close", "close-forged", false),
    ("close-forged", "request-retyped-as-close", true),
    ("request-retyped-as-close", "close-forged", true),
  ] as [(String, String, Bool)])
func anObjectInPlaceOfAnotherRefusedAlikeFailsACheck(name: String, other: String, withMembers: Bool) throws {
  var file = try SessionVectorFile.load(SessionVectorFile.name)
  file.objects[name] = file.objects[other]
  // Each object is the first step's of its own case, named alike.
  let index = try #require(file.cases.firstIndex { $0.name == name })
  if withMembers {
    let step = try #require(file.cases.first { $0.name == other }?.steps[0])
    file.cases[index].steps[0].plaintextSHA256 = step.plaintextSHA256
    file.cases[index].steps[0].opensAs = step.opensAs
    file.cases[index].steps[0].ciphertextSHA256 = step.ciphertextSHA256
  }
  let byDecoder = [.requests, .responses].contains(file.cases[index].side) && !withMembers
  #expect(try file.mismatches().isEmpty)
  let mismatches = try file.decodedIndependently()
  if byDecoder {
    let own = mismatches.allSatisfy { $0.hasPrefix("\(name) \(name): ") }
    #expect(!mismatches.isEmpty && own, "\(mismatches)")
  } else {
    #expect(mismatches.isEmpty, "\(mismatches)")
  }
  #expect(try file.hasManifest(of: SessionVectorGenerator().file()) == byDecoder)
}

/// The manifest reads a drawn value by its spelling alone, escapes resolved.
@Test(.timeLimit(.minutes(1))) func theManifestReadsADrawnValueBySpelling() throws {
  #expect(
    SessionVectorFile.spelling(of: "AR==\n")
      == "5 characters, standard, padding 2, whitespace [4:10], unused bits 1")
  #expect(SessionVectorFile.spelling(of: "-_8").contains("url-safe"))
  #expect(SessionVectorFile.spelling(of: "+_8=").contains("other"))
  #expect(SessionVectorFile.spelling(of: "").hasSuffix("unused bits none"))
  let file = try SessionVectorFile.load(SessionVectorFile.name)
  let lineBreak = SessionVectorFile.drawnSpellings(of: try #require(file.objects["accept-key-line-break"]))
  let key = "public_key: 1625 characters, standard, padding 2, whitespace [1620:10], unused bits 0"
  #expect(lineBreak.contains(key), "\(lineBreak)")
  #expect(SessionVectorFile.drawnSpellings(of: try #require(file.objects["request-1"])) == "")
}

/// A digest or an opening type on a step of a hello, accept or finish case is refused: no frame there gives one.
@Test(
  .timeLimit(.minutes(1)), arguments: ["hello", "accept", "finish"],
  ["plaintext digest", "opens as", "ciphertext digest"])
func aFrameMemberOutsideTheRequestAndResponseCasesIsRefused(name: String, member: String) throws {
  var file = try SessionVectorFile.load(SessionVectorFile.name)
  let index = try #require(file.cases.firstIndex { $0.name == name })
  let digest = String(repeating: "ab", count: 32)
  switch member {
  case "plaintext digest": file.cases[index].steps[0].plaintextSHA256 = digest
  case "opens as": file.cases[index].steps[0].opensAs = "request"
  default: file.cases[index].steps[0].ciphertextSHA256 = digest
  }
  let mismatches = try file.decodedIndependently()
  #expect(mismatches == ["\(name) \(name): \(member)"], "\(mismatches)")
}

/// The contexts' `info` and the transcript hash are deterministic, so the library's are compared byte for byte.
@Test(.timeLimit(.minutes(1))) func theLibraryBindsTheContextsAsTheVectorsDo() throws {
  let file = try SessionVectorFile.load(SessionVectorFile.name)
  let handshake = file.handshake
  let helloHash = try decodeHex(handshake.helloHash, "hello hash")
  let acceptHash = try decodeHex(handshake.acceptHash, "accept hash")
  let responderKey = try file.acceptKey().publicKey.rawRepresentation
  #expect(Transcript.r2iInfo(helloHash: helloHash, responderKey: responderKey).hex == handshake.r2iInfo)
  #expect(Transcript.i2rInfo(helloHash: helloHash, acceptHash: acceptHash).hex == handshake.i2rInfo)
  let finish = try Frame(parsing: file.object(handshake.finish))
  #expect(finish.header.sessionID.description == handshake.sessionID)
  #expect(SessionID(handshake.sessionID) == finish.header.sessionID)
  let encapsulation = try #require(finish.encapsulation)
  #expect(
    Transcript.finishHash(helloHash: helloHash, acceptHash: acceptHash, encapsulation: encapsulation).hex
      == handshake.transcriptHash)
}

/// Every refusal a vector can reach has one.
@Test(.timeLimit(.minutes(1))) func sessionVectorsCoverEveryReachableRefusal() throws {
  let expected = Set(
    try SessionVectorFile.load(SessionVectorFile.name).cases.flatMap { $0.steps.map(\.expect) })
  let handshake: [SessionRejection] = [
    .object(.replayed), .object(.expired), .object(.notYetValid), .object(.lifetimeTooLong),
    .object(.wrongAudience), .object(.unexpectedObjectType), .object(.unknownSigner), .object(.unknownSuite),
    .object(.invalidSignature), .object(.signerNotActive), .body(.unknownField), .body(.duplicateMemberName),
    .body(.malformedBody), .body(.nonIntegerNumber), .body(.nonASCIIMemberName),
    .signersNotAuthorized, .responderMismatch, .suiteMismatch,
    .responderNotRouting, .responderNotServing,
    .initiatorMismatch, .transcriptMismatch, .invalidPublicKey, .invalidEncapsulation, .pendingEnded,
  ]
  var reasons = handshake.map(\.reason)
  reasons += FrameRejection.allCases.map(\.rawValue)
  reasons += ["closed", "ended"]
  for reason in reasons { #expect(expected.contains(reason), "no vector for \(reason)") }
}

/// A case naming a service, a responder or an accept its side does not read is refused, not passed over.
@Test(.timeLimit(.minutes(1))) func aVectorCaseNamingWhatItsSideDoesNotReadIsRefused() throws {
  let refused: [SessionVectorCase] = [
    SessionVectorCase("a", "", .requests, service: .model, []),
    SessionVectorCase("b", "", .responses, service: .coordinator, []),
    SessionVectorCase("c", "", .accept, responder: SessionFleet.gateway, []),
    SessionVectorCase("d", "", .finish, responder: SessionFleet.gateway, []),
    SessionVectorCase("e", "", .hello, accept: "routed-accept", []),
    SessionVectorCase("f", "", .requests, accept: "routed-accept", []),
    SessionVectorCase("j", "", .responses, roster: "roster-3", []),
  ]
  for vectorCase in refused {
    #expect(throws: VectorError.self, "\(vectorCase.name)") { try vectorCase.checkedService() }
  }
  #expect(try SessionVectorCase("g", "", .requests, []).checkedService() == .coordinator)
  #expect(
    try SessionVectorCase("h", "", .hello, responder: SessionFleet.gateway, service: .model, [])
      .checkedService()
      == .model)
  #expect(
    try SessionVectorCase("i", "", .finish, accept: "routed-accept", service: .model, []).checkedService()
      == .model)
}

@Test(.timeLimit(.minutes(1)), .enabled(if: writesVectors)) func writeSessionVectors() throws {
  try SessionVectorGenerator().file().write(to: SessionVectorFile.name)
}

// MARK: - File format

struct SessionVectorFile: SessionVectorDocument {
  static let name = "session.json"

  var description: String
  var fleetID: UUID
  var now: Int64
  /// The development key the rosters are signed with, base64.
  var developmentPublicKey: String
  /// Names of roster objects, accepted in order under development trust: the last is both parties' roster.
  var rosters: [String]
  var initiator: String
  var responder: String
  /// The 32-byte X-Wing seed of Ki, the key in the hellos.
  var kiSeed: String
  /// The 32-byte X-Wing seed of Kr, the key in the handshake's accept.
  var krSeed: String
  var handshake: SessionVectorHandshake
  var objects: [String: String]
  var cases: [SessionVectorCase]

  enum CodingKeys: String, CodingKey {
    case description
    case fleetID = "fleet_id"
    case now
    case developmentPublicKey = "development_public_key"
    case rosters, initiator, responder
    case kiSeed = "ki_seed"
    case krSeed = "kr_seed"
    case handshake, objects, cases
  }

  var manifest: SessionVectorFile {
    var copy = self
    copy.developmentPublicKey = ""
    copy.kiSeed = ""
    copy.krSeed = ""
    copy.handshake = SessionVectorHandshake(
      hello: handshake.hello, accept: handshake.accept, finish: handshake.finish, sessionID: "",
      helloHash: "",
      acceptHash: "",
      transcriptHash: "", r2iInfo: "", i2rInfo: "")
    copy.objects = copy.objects.mapValues(Self.drawnSpellings)
    return copy
  }

  /// The members of a signed object's body that each generation draws afresh: keys, encapsulations, and hashes over
  /// drawn bytes.
  private static let drawnMembers = [
    "public_key", "encapsulation", "hello_hash", "transcript_hash", "previous_hash",
  ]

  /// How each drawn string member of `encoded`'s body is spelled, its bytes set aside, sorted, as the generator's
  /// member order is drawn too; empty for an object that is no signed object. A member is found by its name as
  /// written, so one whose name is escaped is passed over.
  static func drawnSpellings(of encoded: String) -> String {
    var cursor = Cursor(Data(base64Encoded: encoded) ?? Data())
    guard cursor.field(lengthCount: 4) != nil, cursor.take(32) != nil,
      let section = cursor.field(lengthCount: 4), section.count >= 32
    else { return "" }
    let body = String(decoding: section.dropFirst(32), as: UTF8.self)
    let member = #/"([a-z_]+)"\s*:\s*"((?:[^"\\]|\\.)*)"/#
    return body.matches(of: member).compactMap { match -> String? in
      let name = String(match.output.1)
      guard drawnMembers.contains(name) else { return nil }
      let written = String(match.output.2)
      let value = (try? JSONDecoder().decode(String.self, from: Data("\"\(written)\"".utf8))) ?? written
      return "\(name): \(spelling(of: value))"
    }.sorted().joined(separator: "; ")
  }

  /// How `value` is written as base64, its bytes set aside: its length, its alphabet (standard, url-safe or other,
  /// which lumps every other character together), its `=` padding, each whitespace character and where it is, and
  /// the unused low bits of its last character (docs/spec/signed-object.md, "Conventions").
  static func spelling(of value: String) -> String {
    let scalars = Array(value.unicodeScalars)
    let whitespace = scalars.indices.filter { scalars[$0].properties.isWhitespace }.map {
      "\($0):\(scalars[$0].value)"
    }
    var digits = scalars.filter { !$0.properties.isWhitespace }
    let count = digits.count
    while digits.last == "=" { digits.removeLast() }
    let standard = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".unicodeScalars)
    let marks = Set(digits).subtracting(standard.prefix(62))
    let alphabet =
      marks.isSubset(of: ["+", "/"]) ? "standard" : marks.isSubset(of: ["-", "_"]) ? "url-safe" : "other"
    let urlSafe: [Unicode.Scalar: Int] = ["-": 62, "_": 63]
    let last = digits.last.flatMap { standard.firstIndex(of: $0) ?? urlSafe[$0] }
    let unusedBits = last.map { "\($0 & ((1 << (6 * digits.count % 8)) - 1))" } ?? "none"
    return
      "\(scalars.count) characters, \(alphabet), padding \(count - digits.count), whitespace "
      + "[\(whitespace.joined(separator: ", "))], unused bits \(unusedBits)"
  }
}

/// The handshake every frame case starts from, and what it derives.
struct SessionVectorHandshake: Codable {
  var hello: String
  var accept: String
  var finish: String
  /// The session id's text form.
  var sessionID: String
  var helloHash: String
  var acceptHash: String
  var transcriptHash: String
  var r2iInfo: String
  var i2rInfo: String

  enum CodingKeys: String, CodingKey {
    case hello, accept, finish
    case sessionID = "session_id"
    case helloHash = "hello_hash"
    case acceptHash = "accept_hash"
    case transcriptHash = "transcript_hash"
    case r2iInfo = "r2i_info"
    case i2rInfo = "i2r_info"
  }
}

struct SessionVectorCase: Codable {
  enum Side: String, Codable {
    /// Each step is a hello the responder checks, with a replay store of its own for the case.
    case hello
    /// Each step is an accept, checked by the initiator that sent the case's hello with Ki.
    case accept
    /// Each step is a frame given to the responder's pending session from the handshake, holding Kr.
    case finish
    /// Each step is a frame given to the responder's session once the handshake's finish has opened it. Each
    /// request opened is answered before the next step.
    case requests
    /// Each step is a frame given to the initiator's session once it checked the handshake's accept, with a request
    /// in flight.
    case responses
  }

  var name: String
  var description: String
  var side: Side
  /// For `accept` and `finish` cases, the hello the initiator sent when it is not the handshake's.
  var hello: String?
  /// For `finish` cases, the accept the pending session signed when it is not the handshake's.
  var accept: String?
  /// For `hello` cases, the roster id of the responder that checks the steps when it is not the file's responder.
  var responder: String?
  /// The service the steps are checked for, a ``ResponderService`` raw value: `coordinator` when absent.
  var service: String?
  /// For `hello`, `accept` and `finish` cases, a roster accepted after the file's, which is then both parties'
  /// roster for the case.
  var roster: String?
  var steps: [SessionVectorStep]

  init(
    _ name: String, _ description: String, _ side: Side, hello: String? = nil, accept: String? = nil,
    responder: String? = nil, service: ResponderService? = nil, roster: String? = nil,
    _ steps: [SessionVectorStep]
  ) {
    self.name = name
    self.description = description
    self.side = side
    self.hello = hello
    self.accept = accept
    self.responder = responder
    self.service = service?.rawValue
    self.roster = roster
    self.steps = steps
  }

  /// The service the case names. Only hello, accept and finish cases name one, a hello case alone a responder and a
  /// finish case alone an accept: a case naming what its side does not read is refused, so it cannot seem to check
  /// what it does not.
  func checkedService() throws -> ResponderService {
    let unread = [
      ("service", service != nil && [.requests, .responses].contains(side)),
      ("roster", roster != nil && [.requests, .responses].contains(side)),
      ("responder", responder != nil && side != .hello), ("accept", accept != nil && side != .finish),
    ].filter(\.1).map(\.0)
    guard unread.isEmpty else { throw VectorError(description: "\(name): \(side) case names \(unread)") }
    guard let service else { return .coordinator }
    guard let named = ResponderService(rawValue: service) else {
      throw VectorError(description: "\(name): no service \(service)")
    }
    return named
  }
}

struct SessionVectorStep: Codable, Equatable {
  var object: String
  /// `accepted` (hello, accept), `opened` (finish, request, response), `closed`, `ended` when the session had
  /// ended before the step, or a refusal reason.
  var expect: String
  /// Hex of an opened request's or response's encoding.
  var message: String?
  var request: VectorRequest?
  var response: VectorResponse?
  /// The maximum age an accepted accept states, as the initiator reads it; absent when it states none.
  var maximumAgeSeconds: Int64?
  /// For a step of a `requests` or `responses` case whose frame opens in that side's context at the frame's counter,
  /// whatever the step expects, or opens there only as ``opensAs``, the SHA-256 of the frame's plaintext, padding
  /// included, in hex; absent for any other.
  var plaintextSHA256: String?
  /// For a step of a `requests` or `responses` case whose frame does not open there but would with one other type in
  /// its header, that type: `finish`, `request`, `response` or `close`; absent for any other.
  var opensAs: String?
  /// For a step whose frame's ciphertext is fixed rather than sealed, the SHA-256 of the ciphertext, in hex.
  var ciphertextSHA256: String?

  init(
    _ object: String, _ expect: String, message: String? = nil, request: VectorRequest? = nil,
    response: VectorResponse? = nil, maximumAgeSeconds: Int64? = nil
  ) {
    self.object = object
    self.expect = expect
    self.message = message
    self.request = request
    self.response = response
    self.maximumAgeSeconds = maximumAgeSeconds
  }

  enum CodingKeys: String, CodingKey {
    case object, expect, message, request, response
    case maximumAgeSeconds = "max_age_seconds"
    case plaintextSHA256 = "plaintext_sha256"
    case opensAs = "opens_as"
    case ciphertextSHA256 = "ciphertext_sha256"
  }
}

struct VectorRequest: Codable, Equatable {
  var method: String
  var path: String
  var contentType: String?
  /// Base64.
  var body: String

  enum CodingKeys: String, CodingKey {
    case method, path
    case contentType = "content_type"
    case body
  }

  init(_ request: SessionRequest) {
    method = request.method
    path = request.path
    contentType = request.contentType
    body = request.body.base64EncodedString()
  }
}

struct VectorResponse: Codable, Equatable {
  var status: Int
  var contentType: String?
  /// Base64.
  var body: String

  enum CodingKeys: String, CodingKey {
    case status
    case contentType = "content_type"
    case body
  }

  init(_ response: SessionResponse) {
    status = response.status
    contentType = response.contentType
    body = response.body.base64EncodedString()
  }
}

// MARK: - The library's check

extension SessionVectorFile {
  var clock: FixedClock { FixedClock(seconds: now) }

  func object(_ name: String) throws -> Data {
    guard let object = objects[name].flatMap({ Data(base64Encoded: $0) }) else {
      throw VectorError(description: "no object named \(name)")
    }
    return object
  }

  func helloKey() throws -> XWingMLKEM768X25519.PrivateKey {
    try XWingMLKEM768X25519.PrivateKey(
      seedRepresentation: decodeBase64(kiSeed, "hello seed"), publicKey: nil)
  }

  func acceptKey() throws -> XWingMLKEM768X25519.PrivateKey {
    try XWingMLKEM768X25519.PrivateKey(
      seedRepresentation: decodeBase64(krSeed, "accept seed"), publicKey: nil)
  }

  /// Both parties' roster: the rosters accepted in order under development trust, then `extra` if given.
  func roster(adding extra: String? = nil) throws -> VerifiedRoster {
    let verifier = RosterVerifier(
      fleetID: fleetID, audiences: [RosterVerifier.audience],
      trust: .insecureDevelopment(
        developmentKey: try CompositePublicKey(
          rawRepresentation: decodeBase64(developmentPublicKey, "development public key"))),
      consoleOnlyPermissions: ["roster.change"], clock: clock, replayStore: InMemoryReplayStore(),
      // A fixed engine version, so that the vectors do not depend on the version of the engine checking them.
      engineVersion: try #require(SemanticVersion("0.1.1")))
    var current: VerifiedRoster?
    for name in rosters + [extra].compactMap({ $0 }) {
      current = try verifier.verify(
        try object(name), current: current, highestEpochSeen: current?.document.epoch ?? 0)
    }
    guard let current else { throw VectorError(description: "no roster") }
    return current
  }

  func mismatches() throws -> [String] {
    var parties = [String?: VerifiedRoster]()
    var found: [String] = []
    for vectorCase in cases {
      let roster = try parties[vectorCase.roster] ?? roster(adding: vectorCase.roster)
      parties[vectorCase.roster] = roster
      let outcomes = try results(of: vectorCase, under: roster)
      for (index, (step, result)) in zip(vectorCase.steps, outcomes).enumerated() {
        // The library gives no plaintext or ciphertext: the second decoder checks these.
        var expected = step
        expected.plaintextSHA256 = nil
        expected.opensAs = nil
        expected.ciphertextSHA256 = nil
        guard expected != result else { continue }
        found.append("\(vectorCase.name) step \(index): expected \(step.expect), got \(result.expect)")
      }
    }
    return found
  }

  /// What the library makes of each step of `vectorCase`, in the steps' own shape.
  private func results(
    of vectorCase: SessionVectorCase, under roster: VerifiedRoster
  ) throws -> [SessionVectorStep] {
    var results: [SessionVectorStep] = []
    let service = try vectorCase.checkedService()
    switch vectorCase.side {
    case .hello:
      let checker = SessionResponder(
        identity: SessionIdentity(
          id: vectorCase.responder ?? responder, key: try SoftwareCompositeSigningKey()),
        service: service, roster: roster, highestEpochSeen: roster.document.epoch,
        clock: clock, signingClock: clock, replayStore: InMemoryReplayStore(), maximumAgeSeconds: nil)
      for step in vectorCase.steps {
        let hello = try object(step.object)
        do {
          _ = try checker.accept(hello)
          results.append(SessionVectorStep(step.object, "accepted"))
        } catch {
          results.append(SessionVectorStep(step.object, error.reason))
        }
      }
    case .accept:
      let sender = try initiator(
        sending: vectorCase.hello ?? handshake.hello, for: service, under: roster)
      for step in vectorCase.steps {
        let accept = try object(step.object)
        do {
          let session = try sender.accept(accept).session
          results.append(
            SessionVectorStep(step.object, "accepted", maximumAgeSeconds: session.maximumAgeSeconds))
        } catch {
          results.append(SessionVectorStep(step.object, error.reason))
        }
      }
    case .finish:
      let pending = try pendingSession(
        hello: vectorCase.hello ?? handshake.hello, accept: vectorCase.accept ?? handshake.accept,
        for: service, under: roster)
      for step in vectorCase.steps {
        let frame = try object(step.object)
        do {
          _ = try pending.finish(frame)
          results.append(SessionVectorStep(step.object, "opened"))
        } catch {
          results.append(SessionVectorStep(step.object, error.reason))
        }
      }
    case .requests:
      let session = try pendingSession(
        hello: handshake.hello, accept: handshake.accept, for: .coordinator, under: roster
      ).finish(object(handshake.finish))
      for step in vectorCase.steps {
        let frame = try object(step.object)
        do {
          switch try session.open(frame) {
          case .request(let request):
            results.append(
              SessionVectorStep(
                step.object, "opened", message: request.encoded?.hex, request: VectorRequest(request)))
            _ = try session.seal(SessionResponse(status: 204))
          case .closed:
            results.append(SessionVectorStep(step.object, "closed"))
          }
        } catch {
          results.append(SessionVectorStep(step.object, error.result))
        }
      }
    case .responses:
      let session = try initiator(sending: handshake.hello, for: .coordinator, under: roster)
        .accept(object(handshake.accept)).session
      for step in vectorCase.steps {
        let frame = try object(step.object)
        session.channel.withLock { $0.exchanging = true }
        do {
          switch try session.open(frame) {
          case .response(let response):
            results.append(
              SessionVectorStep(
                step.object, "opened", message: response.encoded?.hex, response: VectorResponse(response)))
          case .closed:
            results.append(SessionVectorStep(step.object, "closed"))
          }
        } catch {
          results.append(SessionVectorStep(step.object, error.result))
        }
      }
    }
    return results
  }

  /// The initiator that sent `hello` with Ki for `service`. It signs with a throwaway key: what it signs is not
  /// checked here.
  private func initiator(
    sending hello: String, for service: ResponderService, under roster: VerifiedRoster
  ) throws -> SessionInitiator {
    let signed = try SignedObject(parsing: object(hello))
    let body = try JSONDecoder().decode(SessionHelloBody.self, from: signed.body)
    return SessionInitiator(
      hello: signed, responder: body.responder, service: service,
      identity: SessionIdentity(id: initiator, key: try SoftwareCompositeSigningKey()),
      verifier: HandshakeVerifier(roster: roster, highestEpochSeen: roster.document.epoch, clock: clock),
      signingClock: clock, start: HandshakeStart(clock: clock, monotonic: ManualSleepClock()),
      ephemeral: try helloKey())
  }

  /// The responder's pending session from `hello` and `accept` for `service`, holding Kr.
  private func pendingSession(
    hello helloName: String, accept acceptName: String, for service: ResponderService,
    under roster: VerifiedRoster
  ) throws -> PendingSession {
    let hello = try SignedObject(parsing: object(helloName))
    let accept = try SignedObject(parsing: object(acceptName))
    let helloBody = try JSONDecoder().decode(SessionHelloBody.self, from: hello.body)
    let key = try acceptKey()
    let sender = try HPKE.Sender(
      recipientKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: helloBody.publicKey),
      ciphersuite: SealedBox.ciphersuite,
      info: Transcript.r2iInfo(helloHash: hello.contentHash, responderKey: key.publicKey.rawRepresentation))
    guard case .rosterKey(let initiator) = hello.header.signer else {
      throw VectorError(description: "signer")
    }
    return PendingSession(
      accept: accept.encoded, sessionID: Transcript.sessionID(of: hello), initiator: initiator,
      state: PendingSession.State(
        ephemeral: key, sender: sender, helloHash: hello.contentHash, acceptHash: accept.contentHash,
        verifier: HandshakeVerifier(roster: roster, highestEpochSeen: roster.document.epoch, clock: clock),
        audience: service.audience(for: helloBody.responder)))
  }
}

extension SessionFrameError {
  /// A step's expectation for the error.
  var result: String {
    switch self {
    case .rejected(let rejection): rejection.rawValue
    case .ended: "ended"
    case .outOfTurn: "out_of_turn"
    case .messageTooLarge: "message_too_large"
    case .invalidMessage: "invalid_message"
    }
  }
}

// MARK: - The second decoder

/// Reads the vectors from docs/spec/session.md alone: it parses frames, builds `info`, opens the contexts with
/// HPKE and unpads and parses messages by itself, using none of the library's session code. Signed objects are
/// checked with the signed-object verifier. It also opens the frame of every step of the `requests` and `responses`
/// cases, whatever the step expects, as it is or with one other type in its header, and checks the type it opens
/// as and its plaintext's digest, and that no other step has either; and checks each pinned ciphertext.
extension SessionVectorFile {
  func decodedIndependently() throws -> [String] {
    let parties = try roster()
    var found: [String] = []
    func expect(_ condition: Bool, _ what: String) { if !condition { found.append(what) } }
    func verify(_ encoded: Data, _ name: String, audience: String) throws -> SignedObject {
      let type = try ObjectType(name)
      let verifier = SignedObjectVerifier(
        policy: VerifierPolicy(
          fleetID: fleetID, audiences: [audience], minimumSuite: .compositeMLDSA65ECDSAP256,
          maximumLifetimes: [type: 120]),
        clock: clock, replayStore: InMemoryReplayStore())
      return try verifier.verify(
        encoded, expecting: type, signers: parties, highestEpochSeen: parties.document.epoch
      )
      .object
    }
    let ki = try helloKey()
    let kr = try acceptKey()

    let hello = try verify(try object(handshake.hello), "session-hello", audience: "coordinator")
    let helloBody = try jsonObject(hello.body)
    expect(hello.header.signer == .rosterKey(initiator), "hello: signer")
    expect(helloBody["responder"] as? String == responder, "hello: responder")
    expect(base64Field(helloBody, "public_key") == ki.publicKey.rawRepresentation, "hello: Ki")
    let helloHash = hello.contentHash
    expect(helloHash.hex == handshake.helloHash, "hello: hash")
    expect(Data(helloHash.prefix(16)).hex == handshake.sessionID, "session id")

    let accept = try verify(try object(handshake.accept), "session-accept", audience: initiator)
    let acceptBody = try jsonObject(accept.body)
    expect(accept.header.signer == .rosterKey(responder), "accept: signer")
    expect(base64Field(acceptBody, "hello_hash") == helloHash, "accept: hello hash")
    expect(base64Field(acceptBody, "public_key") == kr.publicKey.rawRepresentation, "accept: Kr")
    let acceptHash = accept.contentHash
    expect(acceptHash.hex == handshake.acceptHash, "accept: hash")
    let statedAge = cases.first { $0.name == "accept" }?.steps.first?.maximumAgeSeconds
    expect(
      (acceptBody["max_age_seconds"] as? NSNumber)?.int64Value == statedAge && statedAge != nil,
      "accept: max_age_seconds")

    var r2iInfo = Data([24]) + Data("cerebryte/v1/session/r2i".utf8)
    r2iInfo += helloHash
    r2iInfo += Data(SHA256.hash(data: kr.publicKey.rawRepresentation))
    var i2rInfo = Data([24]) + Data("cerebryte/v1/session/i2r".utf8)
    i2rInfo += helloHash
    i2rInfo += acceptHash
    expect(r2iInfo.hex == handshake.r2iInfo, "r2i info")
    expect(i2rInfo.hex == handshake.i2rInfo, "i2r info")

    let sessionID = Data(helloHash.prefix(16))
    let suite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256
    guard let finish = RawFrame(try object(handshake.finish)), let encapsulation = finish.encapsulation else {
      return found + ["finish: does not parse"]
    }
    expect(finish.type == 1 && finish.sessionID == sessionID && finish.counter == 0, "finish: header")
    var transcriptInput = helloHash
    transcriptInput += acceptHash
    transcriptInput += Data(SHA256.hash(data: encapsulation))
    let transcript = Data(SHA256.hash(data: transcriptInput))
    expect(transcript.hex == handshake.transcriptHash, "transcript hash")
    var i2r = try HPKE.Recipient(
      privateKey: kr, ciphersuite: suite, info: i2rInfo, encapsulatedKey: encapsulation)
    guard let finishObject = unpad(try i2r.open(finish.ciphertext, authenticating: finish.header)) else {
      return found + ["finish: padding"]
    }
    let verifiedFinish = try verify(finishObject, "session-finish", audience: "coordinator")
    expect(verifiedFinish.header.signer == .rosterKey(initiator), "finish: signer")
    expect(
      base64Field(try jsonObject(verifiedFinish.body), "transcript_hash") == transcript, "finish: transcript")

    var r2i = try HPKE.Recipient(
      privateKey: ki, ciphersuite: suite, info: r2iInfo,
      encapsulatedKey: base64Field(acceptBody, "encapsulation") ?? Data())
    // Each context as it is before the frame of each counter in its direction.
    var contexts: [Bool: [UInt32: HPKE.Recipient]] = [:]
    // The requests follow the finish in their direction; the responses are the first frames in theirs.
    for (name, byInitiator) in [("requests", true), ("responses", false)] {
      guard let vectorCase = cases.first(where: { $0.name == name }) else {
        return found + ["no case \(name)"]
      }
      var counter: UInt32 = byInitiator ? 1 : 0
      for step in vectorCase.steps {
        guard let frame = RawFrame(try object(step.object)), frame.sessionID == sessionID,
          frame.counter == counter
        else { return found + ["\(name) \(step.object): header"] }
        contexts[byInitiator, default: [:]][counter] = byInitiator ? i2r : r2i
        let opened: Data
        if byInitiator {
          opened = try i2r.open(frame.ciphertext, authenticating: frame.header)
        } else {
          opened = try r2i.open(frame.ciphertext, authenticating: frame.header)
        }
        guard let payload = unpad(opened) else { return found + ["\(name) \(step.object): padding"] }
        counter += 1
        switch step.expect {
        case "closed": expect(frame.type == 4 && payload.isEmpty, "\(name) \(step.object): close")
        case "opened":
          expect(payload.hex == step.message, "\(name) \(step.object): message bytes")
          if let request = step.request {
            expect(frame.type == 2 && parseRequest(payload) == request, "\(name) \(step.object): request")
          }
          if let response = step.response {
            expect(frame.type == 3 && parseResponse(payload) == response, "\(name) \(step.object): response")
          }
        default: found.append("\(name) \(step.object): unexpected \(step.expect)")
        }
      }
    }
    // A frame of a requests or responses case that opens there, as it is or with one other type in its header,
    // gives the type and its plaintext's digest, and no other step has either, so a frame that opens put in place of
    // another shows even where both are refused alike. A fixed ciphertext is pinned by its digest.
    for vectorCase in cases {
      let byInitiator = vectorCase.side == .requests
      let opens = [.requests, .responses].contains(vectorCase.side)
      for step in vectorCase.steps {
        let what = "\(vectorCase.name) \(step.object)"
        let frame = opens ? RawFrame(try object(step.object)) : nil
        /// The frame's plaintext, opened with `type` in its header in place of its own when given.
        func opened(as type: UInt8? = nil) -> Data? {
          guard let frame, frame.sessionID == sessionID, var context = contexts[byInitiator]?[frame.counter]
          else { return nil }
          var header = frame.header
          if let type { header[header.startIndex + 2] = type }
          return try? context.open(frame.ciphertext, authenticating: header)
        }
        var plaintext = opened()
        var opensAs: String?
        if plaintext == nil, let frame {
          let retyped = vectorFrameTypes.keys.sorted().filter { $0 != frame.type }.compactMap { type in
            opened(as: type).map { (type, $0) }
          }
          if retyped.count == 1 {
            opensAs = vectorFrameTypes[retyped[0].0]
            plaintext = retyped[0].1
          }
        }
        expect(opensAs == step.opensAs, "\(what): opens as")
        let digest = plaintext.map { Data(SHA256.hash(data: $0)).hex }
        expect(digest == step.plaintextSHA256, "\(what): plaintext digest")
        if let pinned = step.ciphertextSHA256 {
          let ciphertext = frame.map { Data(SHA256.hash(data: $0.ciphertext)).hex }
          expect(ciphertext == pinned, "\(what): ciphertext digest")
        }
      }
    }
    return found
  }
}

private func jsonObject(_ body: Data) throws -> [String: Any] {
  guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
    throw VectorError(description: "body is not an object")
  }
  return object
}

private func base64Field(_ object: [String: Any], _ name: String) -> Data? {
  (object[name] as? String).flatMap { Data(base64Encoded: $0) }
}

/// Reads big-endian integers and length-prefixed fields, from the spec's layout.
private struct Cursor {
  let bytes: [UInt8]
  var offset = 0

  init(_ data: Data) { bytes = [UInt8](data) }

  var isAtEnd: Bool { offset == bytes.count }

  mutating func take(_ count: Int) -> [UInt8]? {
    guard count >= 0, bytes.count - offset >= count else { return nil }
    defer { offset += count }
    return Array(bytes[offset..<offset + count])
  }

  mutating func integer(_ count: Int) -> UInt64? {
    take(count)?.reduce(0) { $0 << 8 | UInt64($1) }
  }

  mutating func field(lengthCount: Int) -> Data? {
    guard let count = integer(lengthCount) else { return nil }
    return take(Int(count)).map { Data($0) }
  }
}

/// The frame types by the byte that names them (docs/spec/session.md, "Frames").
private let vectorFrameTypes: [UInt8: String] = [1: "finish", 2: "request", 3: "response", 4: "close"]

/// `u16 version (1) || u8 type || 16-byte session id || u32 counter`, then `long(encapsulation)` on a finish, then
/// `long(ciphertext)`.
private struct RawFrame {
  let header: Data
  let type: UInt8
  let sessionID: Data
  let counter: UInt32
  let encapsulation: Data?
  let ciphertext: Data

  init?(_ data: Data) {
    var cursor = Cursor(data)
    guard cursor.integer(2) == 1, let type = cursor.integer(1), let session = cursor.take(16),
      let counter = cursor.integer(4)
    else { return nil }
    header = data.prefix(23)
    self.type = UInt8(type)
    sessionID = Data(session)
    self.counter = UInt32(counter)
    encapsulation = type == 1 ? cursor.field(lengthCount: 4) : nil
    guard let ciphertext = cursor.field(lengthCount: 4), cursor.isAtEnd else { return nil }
    self.ciphertext = ciphertext
  }
}

/// `u32 length || payload || zeros`, padded to the next multiple of 1024 bytes and no further.
private func unpad(_ plaintext: Data) -> Data? {
  var cursor = Cursor(plaintext)
  guard let length = cursor.integer(4), let payload = cursor.take(Int(length)) else { return nil }
  let unpadded = 4 + payload.count
  let expected = (unpadded + 1023) / 1024 * 1024
  guard plaintext.count == expected, let padding = cursor.take(expected - unpadded),
    padding.allSatisfy({ $0 == 0 })
  else { return nil }
  return Data(payload)
}

private func parseRequest(_ payload: Data) -> VectorRequest? {
  var cursor = Cursor(payload)
  guard let method = cursor.field(lengthCount: 1), let path = cursor.field(lengthCount: 4),
    let contentType = cursor.field(lengthCount: 1), let body = cursor.field(lengthCount: 4), cursor.isAtEnd
  else { return nil }
  return VectorRequest(
    SessionRequest(
      method: String(decoding: method, as: UTF8.self), path: String(decoding: path, as: UTF8.self),
      contentType: contentType.isEmpty ? nil : String(decoding: contentType, as: UTF8.self), body: body))
}

private func parseResponse(_ payload: Data) -> VectorResponse? {
  var cursor = Cursor(payload)
  guard let status = cursor.integer(2), let contentType = cursor.field(lengthCount: 1),
    let body = cursor.field(lengthCount: 4), cursor.isAtEnd
  else { return nil }
  return VectorResponse(
    SessionResponse(
      status: Int(status),
      contentType: contentType.isEmpty ? nil : String(decoding: contentType, as: UTF8.self),
      body: body))
}

// MARK: - Generator

/// Builds the session vectors with throwaway keys. The fleet's identity keys stay private; the X-Wing seeds of Ki and
/// Kr are written out so the frames can be opened.
struct SessionVectorGenerator {
  static let requests = [
    SessionRequest(method: "GET", path: "/jobs?state=queued&limit=5"),
    SessionRequest(
      method: "POST", path: "/jobs/0b5e3c1a-6f2d-4c8e-9a47-1d2b3c4d5e6f/cancel",
      contentType: "application/vnd.cerebryte.signed-object", body: Data(repeating: 0xA5, count: 1100)),
  ]
  static let responses = [
    SessionResponse(status: 200, contentType: "application/json", body: Data(#"{"jobs":[]}"#.utf8)),
    SessionResponse(status: 202),
  ]

  let fleet: SessionFleet
  /// The fleet of the routed cases, at roster 3.
  let servingFleet: SessionFleet
  let ki: XWingMLKEM768X25519.PrivateKey
  let kr: XWingMLKEM768X25519.PrivateKey

  init() throws {
    fleet = try SessionFleet()
    servingFleet = try SessionFleet(serving: true)
    ki = try XWingMLKEM768X25519.PrivateKey.generate()
    kr = try XWingMLKEM768X25519.PrivateKey.generate()
  }

  private var now: Int64 { fleet.clock.unixSeconds }

  /// A hello by the initiator to `responder` for `service` with Ki, under the roster of `fleet`, the base fleet's
  /// unless given.
  private func hello(
    to responder: String, for service: ResponderService = .coordinator, in fleet: SessionFleet? = nil
  ) throws -> SessionInitiator {
    let fleet = fleet ?? self.fleet
    let identity = fleet.identity(SessionFleet.initiator)
    let object = try identity.sign(
      .sessionHello,
      body: SessionHelloBody(responder: responder, publicKey: ki.publicKey.rawRepresentation),
      audience: service.audience(for: responder), roster: fleet.roster, clock: fleet.clock)
    return SessionInitiator(
      hello: object, responder: responder, service: service, identity: identity,
      verifier: HandshakeVerifier(roster: fleet.roster, highestEpochSeen: 1, clock: fleet.clock),
      signingClock: fleet.clock, start: HandshakeStart(clock: fleet.clock, monotonic: ManualSleepClock()),
      ephemeral: ki)
  }

  func file() throws -> SessionVectorFile {
    var objects: [String: String] = [:]
    var duplicates: [String] = []
    func add(_ name: String, _ data: Data) -> String {
      if objects.updateValue(data.base64EncodedString(), forKey: name) != nil { duplicates.append(name) }
      return name
    }
    for (index, roster) in [fleet.fleet.roster, fleet.roster].enumerated() {
      _ = add("roster-\(index + 1)", roster.encoded)
    }

    let initiator = try hello(to: SessionFleet.responder)
    let pending = try fleet.responder().accept(initiator.hello) { () throws(SessionRejection) in kr }
    let (initiatorSession, finish) = try initiator.accept(pending.accept)
    let responderSession = try pending.finish(finish)
    let helloHash = initiator.helloObject.contentHash
    let acceptHash = try SignedObject(parsing: pending.accept).contentHash

    // The main exchange: two requests and their responses, then a close each way.
    let beforeFirstRequest = initiatorSession.channel.withLock { $0 }
    let beforeFirstResponse = responderSession.channel.withLock { $0 }
    var requestFrames: [Data] = []
    var responseFrames: [Data] = []
    for (request, response) in zip(Self.requests, Self.responses) {
      requestFrames.append(try initiatorSession.seal(request))
      _ = try responderSession.open(requestFrames[requestFrames.count - 1])
      responseFrames.append(try responderSession.seal(response))
      _ = try initiatorSession.open(responseFrames[responseFrames.count - 1])
    }
    var responderChannel = responderSession.channel.withLock { $0 }
    guard let responderClose = responderChannel.close(), let initiatorClose = initiatorSession.close() else {
      throw VectorError(description: "close")
    }
    /// The plaintext of each frame sealed in the handshake's session, by the side whose cases are given it.
    var plaintexts: [SessionVectorCase.Side: [Data: Data]] = [:]

    /// A frame of `type` at the first request's counter whose plaintext is `plaintext` exactly.
    func crafted(_ plaintext: Data, type: FrameType = .request) throws -> Data {
      try sealed(plaintext, type: type, counter: 1, from: beforeFirstRequest, for: .requests)
    }
    /// A response frame at the first response's counter whose plaintext is `plaintext` exactly.
    func craftedResponse(_ plaintext: Data) throws -> Data {
      try sealed(plaintext, type: .response, counter: 0, from: beforeFirstResponse, for: .responses)
    }
    func sealed(
      _ plaintext: Data, type: FrameType, counter: UInt32, from start: SessionChannel,
      for side: SessionVectorCase.Side
    ) throws -> Data {
      var channel = start
      let header = FrameHeader(type: type, sessionID: channel.sessionID, counter: counter)
      var writer = ByteWriter()
      writer.append(header.encoded)
      writer.appendLong(try channel.sender.seal(plaintext, authenticating: header.encoded))
      plaintexts[side, default: [:]][writer.bytes] = plaintext
      return writer.bytes
    }
    func flippedLast(_ frame: Data) -> Data { with(frame, byte: frame.count - 1, frame[frame.count - 1] ^ 1) }

    // Another session of the same parties, for frames that belong elsewhere.
    let other = try fleet.initiator()
    let otherPending = try fleet.responder().accept(other.hello)
    let (otherSession, otherFinish) = try other.accept(otherPending.accept)
    let otherResponder = try otherPending.finish(otherFinish)
    let otherRequest = try otherSession.seal(Self.requests[0])
    _ = try otherResponder.open(otherRequest)
    let otherResponse = try otherResponder.seal(Self.responses[0])

    let encodedRequests = try Self.requests.map { request in
      guard let encoded = request.encoded else { throw VectorError(description: "request") }
      return encoded
    }
    let encodedResponses = try Self.responses.map { response in
      guard let encoded = response.encoded else { throw VectorError(description: "response") }
      return encoded
    }
    for (side, frames, payloads) in [
      (SessionVectorCase.Side.requests, requestFrames + [initiatorClose], encodedRequests + [Data()]),
      (.responses, responseFrames + [responderClose], encodedResponses + [Data()]),
    ] {
      for (frame, payload) in zip(frames, payloads) {
        guard let padded = SealedBox.padded(payload) else { throw VectorError(description: "padding") }
        plaintexts[side, default: [:]][frame] = padded
      }
    }
    guard let paddedFirst = SealedBox.padded(encodedRequests[0]),
      let paddedGarbage = SealedBox.padded(Data([0xFF])),
      let encodedFirstResponse = Self.responses[0].encoded,
      let paddedFirstResponse = SealedBox.padded(encodedFirstResponse)
    else { throw VectorError(description: "padding") }
    let nonzeroPadding = with(paddedFirst, byte: paddedFirst.count - 1, 1)
    /// What `message` makes of a request or response message's fields, padded: as no encoder would write it.
    func paddedMessage(_ message: (inout ByteWriter) -> Void) throws -> Data {
      var writer = ByteWriter()
      message(&writer)
      guard let padded = SealedBox.padded(writer.bytes) else { throw VectorError(description: "padding") }
      return padded
    }
    /// A request message with no content type or body.
    func requestMessage(method: String, path: String) throws -> Data {
      try paddedMessage {
        $0.appendShort(Data(method.utf8))
        $0.appendLong(Data(path.utf8))
        $0.appendShort(Data())
        $0.appendLong(Data())
      }
    }
    /// A response message with no content type.
    func responseMessage(status: UInt16, body: Data = Data()) throws -> Data {
      try paddedMessage {
        $0.append(status)
        $0.appendShort(Data())
        $0.appendLong(body)
      }
    }

    let helloName = add("hello", initiator.hello)
    let acceptName = add("accept", pending.accept)
    let finishName = add("finish", finish)
    let request1 = add("request-1", requestFrames[0])
    let request2 = add("request-2", requestFrames[1])
    let response1 = add("response-1", responseFrames[0])
    let response2 = add("response-2", responseFrames[1])
    let closeByInitiator = add("close-by-initiator", initiatorClose)
    let closeByResponder = add("close-by-responder", responderClose)
    func step(_ name: String, _ expect: String) -> SessionVectorStep { SessionVectorStep(name, expect) }
    func request(_ name: String, _ index: Int) -> SessionVectorStep {
      SessionVectorStep(
        name, "opened", message: encodedRequests[index].hex, request: VectorRequest(Self.requests[index]))
    }
    func response(_ name: String, _ index: Int) throws -> SessionVectorStep {
      guard let encoded = Self.responses[index].encoded else { throw VectorError(description: "response") }
      return SessionVectorStep(
        name, "opened", message: encoded.hex, response: VectorResponse(Self.responses[index]))
    }

    var forged = ByteWriter()
    let forgedCiphertext = Data(repeating: 0x5A, count: 1040)
    forged.append(with(requestFrames[0], byte: 2, 4).prefix(FrameHeader.count))
    forged.appendLong(forgedCiphertext)
    /// The ciphertext of each frame whose ciphertext is fixed rather than sealed.
    let fixedCiphertexts = [forged.bytes: forgedCiphertext]
    var cases = try helloCases(add, hello: helloName, accept: acceptName)
    cases += try acceptCases(add, initiator: initiator, accept: acceptName)
    cases += try finishCases(
      add, initiator: initiator, pending: pending, finish: (finishName, finish), otherFinish: otherFinish,
      request: request1)
    cases += [
      SessionVectorCase(
        "requests", "Two requests, each answered, then the initiator's close.", .requests,
        [request(request1, 0), request(request2, 1), step(closeByInitiator, "closed")]),
      SessionVectorCase(
        "request-replayed",
        "The first request twice, then the second: the copy is refused and changes nothing, so the second opens.",
        .requests,
        [request(request1, 0), step(request1, "counter_out_of_order"), request(request2, 1)]),
      SessionVectorCase(
        "request-skipped", "The second request first, then both in order: the refusal changes nothing.",
        .requests, [step(request2, "counter_out_of_order"), request(request1, 0), request(request2, 1)]),
      SessionVectorCase(
        "request-truncated", "The first request without its last byte, then the first request.", .requests,
        [
          step(add("request-truncated", requestFrames[0].dropLast()), "malformed_frame"),
          request(request1, 0),
        ]),
      SessionVectorCase(
        "request-version-2", "The first request with the frame version 2, then the first request.", .requests,
        [
          step(add("request-version-2", with(requestFrames[0], byte: 1, 2)), "malformed_frame"),
          request(request1, 0),
        ]
      ),
      SessionVectorCase(
        "request-retyped-as-close",
        "The first request with its header's type changed to close, then the first request.", .requests,
        [
          step(add("request-retyped-as-close", with(requestFrames[0], byte: 2, 4)), "frame_unseal_failed"),
          request(request1, 0),
        ]),
      SessionVectorCase(
        "request-flipped",
        "The first request with the last byte of its tag flipped, then the first request: a frame that does not open moves no counter.",
        .requests,
        [
          step(add("request-flipped", flippedLast(requestFrames[0])), "frame_unseal_failed"),
          request(request1, 0),
        ]),
      SessionVectorCase(
        "request-of-another-session",
        "The first request of another session of the same parties, then this session's first request.",
        .requests,
        [step(add("request-of-another-session", otherRequest), "wrong_session"), request(request1, 0)]),
      SessionVectorCase(
        "response-to-the-responder",
        "The first response, given back to the responder, then the first request.",
        .requests, [step(response1, "unexpected_frame_type"), request(request1, 0)]),
      SessionVectorCase(
        "request-not-whole-buckets", "A request whose plaintext is 1023 bytes, then the first request.",
        .requests,
        [
          step(add("request-not-whole-buckets", try crafted(Data(count: 1023))), "malformed_frame"),
          request(request1, 0),
        ]),
      SessionVectorCase(
        "request-between-buckets",
        "A request whose plaintext is 2047 bytes: more than a bucket, not two. Then the first request.",
        .requests,
        [
          step(add("request-between-buckets", try crafted(Data(count: 2047))), "malformed_frame"),
          request(request1, 0),
        ]),
      SessionVectorCase(
        "request-padding-not-zero",
        "The first request with its last padding byte 1: it opens, so it ends the session, and the first request is not opened.",
        .requests,
        [
          step(add("request-padding-not-zero", try crafted(nonzeroPadding)), "invalid_padding"),
          step(request1, "ended"),
        ]),
      SessionVectorCase(
        "request-not-a-request",
        "A request frame holding the one byte 0xFF: it opens, so it ends the session, and the first request is not opened.",
        .requests,
        [
          step(add("request-not-a-request", try crafted(paddedGarbage)), "invalid_message"),
          step(request1, "ended"),
        ]
      ),
      SessionVectorCase(
        "close-not-empty",
        "A close frame holding the first request's message: it opens, so it ends the session, and the first request is not opened.",
        .requests,
        [
          step(add("close-not-empty", try crafted(paddedFirst, type: .close)), "invalid_message"),
          step(request1, "ended"),
        ]),
      SessionVectorCase(
        "close-forged", "A close frame whose ciphertext is 1040 bytes of 0x5A, then the first request.",
        .requests,
        [step(add("close-forged", forged.bytes), "frame_unseal_failed"), request(request1, 0)]),
      SessionVectorCase(
        "responses", "Two responses, then the responder's close.", .responses,
        [try response(response1, 0), try response(response2, 1), step(closeByResponder, "closed")]),
      SessionVectorCase(
        "response-replayed", "The first response twice, then the second.", .responses,
        [try response(response1, 0), step(response1, "counter_out_of_order"), try response(response2, 1)]),
      SessionVectorCase(
        "response-skipped", "The second response first, then the first.", .responses,
        [step(response2, "counter_out_of_order"), try response(response1, 0)]),
      SessionVectorCase(
        "request-to-the-initiator", "The first request, reflected to the initiator, then the first response.",
        .responses, [step(request1, "unexpected_frame_type"), try response(response1, 0)]),
      SessionVectorCase(
        "response-flipped",
        "The first response with the last byte of its tag flipped, then the first response.", .responses,
        [
          step(add("response-flipped", flippedLast(responseFrames[0])), "frame_unseal_failed"),
          try response(response1, 0),
        ]
      ),
    ]
    cases += try laterAcceptCases(add, initiator: initiator, accept: acceptName)
    cases += [
      SessionVectorCase(
        "response-padding-not-zero",
        "The first response with its last padding byte 1: it opens, so it ends the session, and the first response is not opened.",
        .responses,
        [
          step(
            add(
              "response-padding-not-zero",
              try craftedResponse(with(paddedFirstResponse, byte: paddedFirstResponse.count - 1, 1))),
            "invalid_padding"),
          step(response1, "ended"),
        ]),
      SessionVectorCase(
        "response-not-a-response",
        "A response frame holding the one byte 0xFF: it opens, so it ends the session, and the first response is not opened.",
        .responses,
        [
          step(add("response-not-a-response", try craftedResponse(paddedGarbage)), "invalid_message"),
          step(response1, "ended"),
        ]),
      SessionVectorCase(
        "response-of-another-session",
        "The first response of another session of the same parties, then this session's first response.",
        .responses,
        [
          step(add("response-of-another-session", otherResponse), "wrong_session"),
          try response(response1, 0),
        ]),
      SessionVectorCase(
        "response-truncated", "The first response without its last byte, then the first response.",
        .responses,
        [
          step(add("response-truncated", responseFrames[0].dropLast()), "malformed_frame"),
          try response(response1, 0),
        ]),
      SessionVectorCase(
        "response-status-99",
        "A response frame whose message has the status 99, under 100: it opens, so it ends the session, and the first response is not opened.",
        .responses,
        [
          step(
            add("response-status-99", try craftedResponse(responseMessage(status: 99))), "invalid_message"),
          step(response1, "ended"),
        ]),
      SessionVectorCase(
        "response-status-600",
        "A response frame whose message has the status 600, over 599: it opens, so it ends the session, and the first response is not opened.",
        .responses,
        [
          step(
            add("response-status-600", try craftedResponse(responseMessage(status: 600))), "invalid_message"),
          step(response1, "ended"),
        ]),
      SessionVectorCase(
        "response-body-without-content-type",
        "A response frame whose message has an empty content type and the body {}: it opens, so it ends the session, and the first response is not opened.",
        .responses,
        [
          step(
            add(
              "response-body-without-content-type",
              try craftedResponse(responseMessage(status: 200, body: Data("{}".utf8)))),
            "invalid_message"),
          step(response1, "ended"),
        ]),
      SessionVectorCase(
        "request-method-lowercase",
        "A request frame whose message has the method get, not uppercase: it opens, so it ends the session, and the first request is not opened.",
        .requests,
        [
          step(
            add(
              "request-method-lowercase",
              try crafted(requestMessage(method: "get", path: "/jobs?state=queued&limit=5"))),
            "invalid_message"),
          step(request1, "ended"),
        ]),
      SessionVectorCase(
        "request-path-with-space",
        "A request frame whose message has the path /jobs?state=queued limit=5, which holds a space: it opens, so it ends the session, and the first request is not opened.",
        .requests,
        [
          step(
            add(
              "request-path-with-space",
              try crafted(requestMessage(method: "GET", path: "/jobs?state=queued limit=5"))),
            "invalid_message"),
          step(request1, "ended"),
        ]),
    ]
    cases += try routedCases(add, hello: helloName, initiator: initiator, pending: pending)
    // Each step of a requests or responses case whose frame was sealed for that side gives its plaintext's digest,
    // and, when it was sealed with one other type in its header, that type; one whose ciphertext is fixed gives the
    // ciphertext's digest.
    for (index, vectorCase) in cases.enumerated() {
      guard let sealedForSide = plaintexts[vectorCase.side] else { continue }
      for (stepIndex, step) in vectorCase.steps.enumerated() {
        guard let frame = objects[step.object].flatMap({ Data(base64Encoded: $0) }), frame.count > 2 else {
          continue
        }
        var plaintext = sealedForSide[frame]
        if plaintext == nil {
          let retyped = vectorFrameTypes.keys.sorted().filter { $0 != frame[2] }.compactMap { type in
            sealedForSide[with(frame, byte: 2, type)].map { (type, $0) }
          }
          if retyped.count == 1 {
            cases[index].steps[stepIndex].opensAs = vectorFrameTypes[retyped[0].0]
            plaintext = retyped[0].1
          }
        }
        cases[index].steps[stepIndex].plaintextSHA256 = plaintext.map { Data(SHA256.hash(data: $0)).hex }
        cases[index].steps[stepIndex].ciphertextSHA256 = fixedCiphertexts[frame].map {
          Data(SHA256.hash(data: $0)).hex
        }
      }
    }
    guard duplicates.isEmpty else { throw VectorError(description: "objects named twice: \(duplicates)") }

    return SessionVectorFile(
      description: [
        "Session vectors (docs/spec/session.md). Accept the rosters in order under development trust with the",
        "development key; the last is both parties' roster. Check every step at now. A hello case's steps go to",
        "the responder, with a replay store of its own for the case. An accept case's steps go to the initiator",
        "that sent the case's hello (the handshake's unless named) with the X-Wing key whose seed is",
        "ki_seed. Finish cases give frames to the responder's pending session for the handshake's hello",
        "and accept, holding the key whose seed is kr_seed. Request cases give frames to the responder's",
        "session once the handshake's finish has opened it, answering each request opened; response cases give",
        "frames to the initiator's session once it has checked the handshake's accept, with a request in flight.",
        "A frame refused before it opens changes nothing, so a later step's frame opens as if it had not come; one",
        "that opens and then breaks the rules ends the session.",
        "Expect accepted, opened (with the message's encoding in hex), closed, ended when the session had already",
        "ended, or a refusal reason. An accepted accept step that has max_age_seconds is the maximum age the accept",
        "states, which the initiator reads; one without it states none.",
        "A step of a request or response case whose frame opens in that side's context at the frame's counter,",
        "whatever the step expects, has plaintext_sha256, the SHA-256 of the frame's plaintext, padding included, in",
        "hex. One whose frame does not open there but would with one other type in its header has opens_as, that",
        "type (finish, request, response or close), and plaintext_sha256 for what it then opens to. No other step has",
        "either. A step whose frame's ciphertext is fixed rather than sealed has ciphertext_sha256, the SHA-256 of",
        "that ciphertext, in hex.",
        "A case's service, coordinator when absent, is the one its steps are checked for: model gives the hello and",
        "the finish the responder's roster id as their audience, and has the initiator require node.model.serve of",
        "the accept's signer instead of node.route. A hello case's responder, when given, is the roster id of the",
        "responder that checks its steps in place of the file's responder. A finish case's hello and accept, when",
        "given, are those of its pending session in place of the handshake's; its accept was made with the key",
        "whose seed is kr_seed too. A case's roster, when given, is accepted after the file's rosters and is then",
        "both parties' roster for the case. Request and response cases name none of these.",
        "Signing and encapsulation are randomized, so check an implementation by",
        "verifying and opening these, never by comparing what it makes; the info strings, hashes and message",
        "encodings are deterministic and given in hex. Keys are throwaway; only the X-Wing seeds are included.",
      ].joined(separator: " "),
      fleetID: Fleet.fleetID, now: now,
      developmentPublicKey: fleet.fleet.developmentKey.publicKey.rawRepresentation.base64EncodedString(),
      rosters: ["roster-1", "roster-2"], initiator: SessionFleet.initiator, responder: SessionFleet.responder,
      kiSeed: ki.seedRepresentation.base64EncodedString(),
      krSeed: kr.seedRepresentation.base64EncodedString(),
      handshake: SessionVectorHandshake(
        hello: helloName, accept: acceptName, finish: finishName,
        sessionID: initiator.sessionID.description, helloHash: helloHash.hex,
        acceptHash: acceptHash.hex,
        transcriptHash: Transcript.finishHash(
          helloHash: helloHash, acceptHash: acceptHash,
          encapsulation: try Frame(parsing: finish).encapsulation ?? Data()
        ).hex,
        r2iInfo: Transcript.r2iInfo(helloHash: helloHash, responderKey: kr.publicKey.rawRepresentation)
          .hex,
        i2rInfo: Transcript.i2rInfo(helloHash: helloHash, acceptHash: acceptHash).hex),
      objects: objects, cases: cases)
  }

  private func helloCases(
    _ add: (String, Data) -> String, hello helloName: String, accept: String
  ) throws -> [SessionVectorCase] {
    let genuine = SessionHelloBody(
      responder: SessionFleet.responder, publicKey: ki.publicKey.rawRepresentation)
    func signed(
      _ name: String, _ body: (any Encodable)? = nil, issuedAt: Int64? = nil, lifetime: Int64 = 120,
      audience: String = "coordinator", by signer: String = SessionFleet.initiator,
      signingKey: SoftwareCompositeSigningKey? = nil, suite: SignatureSuite = .compositeMLDSA65ECDSAP256,
      presenceKey: SoftwareCompositeSigningKey? = nil
    ) throws -> String {
      let chosen: any Encodable = body ?? genuine
      return add(
        name,
        try fleet.sign(
          .sessionHello, chosen, by: signer, audience: audience, issuedAt: issuedAt, lifetime: lifetime,
          signingKey: signingKey, suite: suite, presenceKey: presenceKey))
    }
    func refused(_ name: String, _ description: String, _ object: String, _ expect: String)
      -> SessionVectorCase
    {
      SessionVectorCase(name, description, .hello, [SessionVectorStep(object, expect)])
    }
    let toWorker = add("hello-to-worker", try hello(to: SessionFleet.worker).hello)
    let withExtra = [
      "responder": SessionFleet.responder,
      "public_key": ki.publicKey.rawRepresentation.base64EncodedString(),
      "resume": "yes",
    ]
    return [
      SessionVectorCase(
        "hello", "The handshake's hello.", .hello, [SessionVectorStep(helloName, "accepted")]),
      SessionVectorCase(
        "hello-replayed", "The handshake's hello twice.", .hello,
        [SessionVectorStep(helloName, "accepted"), SessionVectorStep(helloName, "replayed")]),
      refused("hello-to-another-responder", "A hello naming mac-1.", toWorker, "responder_mismatch"),
      refused(
        "hello-expired", "Issued 241 s before now.", try signed("hello-expired", issuedAt: now - 241),
        "expired"),
      refused(
        "hello-not-yet-valid", "Issued 121 s after now.",
        try signed("hello-not-yet-valid", issuedAt: now + 121),
        "not_yet_valid"),
      refused(
        "hello-too-long", "Valid for 121 s.", try signed("hello-too-long", lifetime: 121), "lifetime_too_long"
      ),
      refused(
        "hello-to-workers", "Addressed to workers.", try signed("hello-to-workers", audience: "workers"),
        "wrong_audience"),
      refused(
        "hello-of-another-type", "The handshake's accept, given as a hello.", accept, "unexpected_object_type"
      ),
      refused(
        "hello-key-refused", "Ki is 1216 zero bytes.",
        try signed(
          "hello-key-refused",
          SessionHelloBody(responder: SessionFleet.responder, publicKey: Data(count: 1216))),
        "invalid_public_key"),
      refused(
        "hello-unknown-field", "The body has a member resume.", try signed("hello-unknown-field", withExtra),
        "unknown_field"),
      refused(
        "hello-unknown-signer", "Signed by stranger, whom the roster does not list.",
        try signed("hello-unknown-signer", by: "stranger", signingKey: try SoftwareCompositeSigningKey()),
        "unknown_signer"),
      refused(
        "hello-suite-2", "Suite 2, unknown.", try signed("hello-suite-2", suite: SignatureSuite(rawValue: 2)),
        "unknown_suite"),
      refused(
        "hello-with-presence", "Also signed with laptop's presence key.",
        try signed("hello-with-presence", presenceKey: fleet.fleet.laptopPresenceKey),
        "signers_not_authorized"),
    ]
  }

  private func acceptCases(
    _ add: (String, Data) -> String, initiator: SessionInitiator, accept: String
  ) throws -> [SessionVectorCase] {
    let key = try XWingMLKEM768X25519.PrivateKey.generate()
    func signed(
      _ name: String, by signer: String = SessionFleet.responder, issuedAt: Int64? = nil,
      audience: String = SessionFleet.initiator, publicKey: Data? = nil,
      encapsulation: Data = Data(count: 1120), presenceKey: SoftwareCompositeSigningKey? = nil
    ) throws -> String {
      add(
        name,
        try fleet.sign(
          .sessionAccept,
          SessionAcceptBody(
            helloHash: initiator.helloObject.contentHash,
            publicKey: publicKey ?? key.publicKey.rawRepresentation,
            encapsulation: encapsulation),
          by: signer, audience: audience, issuedAt: issuedAt, presenceKey: presenceKey))
    }
    func refused(
      _ name: String, _ description: String, hello: String? = nil, _ object: String, _ expect: String
    ) -> SessionVectorCase {
      SessionVectorCase(name, description, .accept, hello: hello, [SessionVectorStep(object, expect)])
    }
    let otherHello = try hello(to: SessionFleet.responder)
    let toWorker = try hello(to: SessionFleet.worker)
    let opening = try openingAccept(for: initiator, kr: key)
    func written(_ name: String, _ body: Data) throws -> String { add(name, try writtenAccept(body)) }
    return [
      SessionVectorCase(
        "accept", "The handshake's accept, which states the session's maximum age.", .accept,
        [SessionVectorStep(accept, "accepted", maximumAgeSeconds: SessionFleet.maximumAgeSeconds)]),
      refused(
        "accept-for-another-hello", "The responder's accept for another hello of the initiator.",
        add("accept-for-another-hello", try fleet.responder().accept(otherHello.hello).accept),
        "transcript_mismatch"),
      refused(
        "accept-by-another-node", "Signed by linux-1, not the responder the hello names.",
        try signed("accept-by-another-node", by: Fleet.linux), "responder_mismatch"),
      refused(
        "accept-by-a-node-without-route", "The hello names mac-1, a node without node.route, which accepts.",
        hello: add("hello-to-mac-1", toWorker.helloObject.encoded),
        add("accept-by-mac-1", try fleet.responder(as: SessionFleet.worker).accept(toWorker.hello).accept),
        "responder_not_routing"),
      refused(
        "accept-expired", "Issued 241 s before now.", try signed("accept-expired", issuedAt: now - 241),
        "expired"),
      refused(
        "accept-to-the-coordinator", "Addressed to coordinator, not the initiator.",
        try signed("accept-to-the-coordinator", audience: "coordinator"), "wrong_audience"),
      refused(
        "accept-encapsulation-refused", "An encapsulation of 1119 bytes.",
        try signed("accept-encapsulation-refused", encapsulation: Data(count: 1119)), "invalid_encapsulation"),
      refused(
        "accept-key-refused", "Kr is 1216 zero bytes.",
        try signed("accept-key-refused", publicKey: Data(count: 1216)), "invalid_public_key"),
      refused(
        "accept-with-presence", "Also signed with mac-2's presence key.",
        try signed("accept-with-presence", presenceKey: SessionFleet.responderPresenceKey),
        "signers_not_authorized"),
      SessionVectorCase(
        "accept-with-an-unknown-member", "The body also has a member advice, which the initiator ignores.",
        .accept,
        [
          SessionVectorStep(
            try written(
              "accept-with-an-unknown-member",
              acceptJSON(opening, extra: [#""advice":{"max_age_seconds":3600}"#])),
            "accepted")
        ]),
      refused(
        "accept-member-twice", "The body has hello_hash twice.",
        try written(
          "accept-member-twice",
          acceptJSON(opening, extra: [#""hello_hash":"\#(opening.helloHash.base64EncodedString())""#])),
        "duplicate_member_name"),
      refused(
        "accept-member-missing", "The body has no encapsulation.",
        try written("accept-member-missing", acceptJSON(opening, dropping: ["encapsulation"])),
        "malformed_body"),
      // A member the initiator ignores is still scanned as strict I-JSON.
      refused(
        "accept-unknown-member-twice", "The body has the member advice twice.",
        try written("accept-unknown-member-twice", acceptJSON(opening, extra: [#""advice":1,"advice":2"#])),
        "duplicate_member_name"),
      refused(
        "accept-unknown-member-fraction", "The body has a member advice of 1.5.",
        try written("accept-unknown-member-fraction", acceptJSON(opening, extra: [#""advice":1.5"#])),
        "non_integer_number"),
      refused(
        "accept-unknown-member-exponent", "The body has a member advice holding 1e2.",
        try written(
          "accept-unknown-member-exponent", acceptJSON(opening, extra: [#""advice":{"depth":1e2}"#])),
        "non_integer_number"),
      refused(
        "accept-unknown-member-name-not-ascii", "The body has a member whose name, escaped, is advic\\u00e9.",
        try written("accept-unknown-member-name-not-ascii", acceptJSON(opening, extra: [#""advicé":1"#])),
        "non_ascii_member_name"),
      SessionVectorCase(
        "accept-with-max-age", "The body states a maximum age of 3600 s, which the initiator reads.", .accept,
        [
          SessionVectorStep(
            try written("accept-with-max-age", acceptJSON(opening, extra: [#""max_age_seconds":3600"#])),
            "accepted", maximumAgeSeconds: 3_600)
        ]),
      SessionVectorCase(
        "accept-without-max-age",
        "The body states no maximum age, as a responder of an older release writes it: the session has none.",
        .accept, [SessionVectorStep(try written("accept-without-max-age", acceptJSON(opening)), "accepted")]),
      refused(
        "accept-max-age-string", "The body has max_age_seconds as the string \"3600\".",
        try written("accept-max-age-string", acceptJSON(opening, extra: [#""max_age_seconds":"3600""#])),
        "malformed_body"),
      refused(
        "accept-max-age-null", "The body has max_age_seconds as null, where it may only be omitted.",
        try written("accept-max-age-null", acceptJSON(opening, extra: [#""max_age_seconds":null"#])),
        "unknown_field"),
      refused(
        "accept-max-age-fraction", "The body has max_age_seconds 1.5, which the strict scan refuses.",
        try written("accept-max-age-fraction", acceptJSON(opening, extra: [#""max_age_seconds":1.5"#])),
        "non_integer_number"),
      refused(
        "accept-max-age-0", "The body has max_age_seconds 0, under its range of 1 to 86400.",
        try written("accept-max-age-0", acceptJSON(opening, extra: [#""max_age_seconds":0"#])),
        "malformed_body"),
      refused(
        "accept-max-age-86401", "The body has max_age_seconds 86401, over its range of 1 to 86400.",
        try written("accept-max-age-86401", acceptJSON(opening, extra: [#""max_age_seconds":86401"#])),
        "malformed_body"),
      // The scan refuses fractions and exponents, never magnitudes, so the initiator takes an integer of any size
      // in a member it ignores.
      SessionVectorCase(
        "accept-with-a-large-integer-member",
        "The body also has a member advice holding a 4000-digit integer, which the initiator ignores.",
        .accept,
        [
          SessionVectorStep(
            try written(
              "accept-with-a-large-integer-member",
              acceptJSON(opening, extra: [#""advice":\#(String(repeating: "9", count: 4000))"#])),
            "accepted")
        ]),
    ]
  }

  /// An accept body for `initiator`'s hello that opens with Ki under `kr`, to be written as JSON text, so its members
  /// can be other than the responder writes.
  private func openingAccept(
    for initiator: SessionInitiator, kr: XWingMLKEM768X25519.PrivateKey
  ) throws -> SessionAcceptBody {
    SessionAcceptBody(
      helloHash: initiator.helloObject.contentHash, publicKey: kr.publicKey.rawRepresentation,
      encapsulation: try HPKE.Sender(
        recipientKey: ki.publicKey, ciphersuite: SealedBox.ciphersuite,
        info: Transcript.r2iInfo(
          helloHash: initiator.helloObject.contentHash, responderKey: kr.publicKey.rawRepresentation)
      ).encapsulatedKey)
  }

  /// The responder's accept whose body is `body` exactly.
  private func writtenAccept(_ body: Data) throws -> Data {
    try fleet.sign(
      .sessionAccept, encoded: body, by: SessionFleet.responder, audience: SessionFleet.initiator)
  }

  /// Accept cases after the frame cases, so that the file's earlier cases stay as they were.
  private func laterAcceptCases(
    _ add: (String, Data) -> String, initiator: SessionInitiator, accept: String
  ) throws -> [SessionVectorCase] {
    let opening = try openingAccept(for: initiator, kr: try XWingMLKEM768X25519.PrivateKey.generate())
    func written(_ name: String, _ body: Data) throws -> String { add(name, try writtenAccept(body)) }
    func refused(
      _ name: String, _ description: String, hello: String? = nil, _ object: String, _ expect: String
    ) -> SessionVectorCase {
      SessionVectorCase(name, description, .accept, hello: hello, [SessionVectorStep(object, expect)])
    }
    let canonicalKey = opening.publicKey.base64EncodedString()
    let toSuspended = try hello(to: SessionFleet.suspended)
    var cases = [
      refused(
        "accept-suite-mismatch",
        "The handshake's accept, under suite 1, for a hello the initiator signed under suite 2.",
        hello: "hello-suite-2", accept, "suite_mismatch"),
      SessionVectorCase(
        "accept-after-an-accept",
        "The handshake's accept, then another accept for the same hello: the initiator takes the first that passes.",
        .accept,
        [
          SessionVectorStep(accept, "accepted", maximumAgeSeconds: SessionFleet.maximumAgeSeconds),
          SessionVectorStep("accept-with-max-age", "pending_ended"),
        ]),
      SessionVectorCase(
        "accept-escaped-member-name",
        "The body has hello_hash under the name hello\\u005fhash, which is hello_hash with its escape resolved.",
        .accept,
        [
          SessionVectorStep(
            try written(
              "accept-escaped-member-name",
              Data(
                String(decoding: acceptJSON(opening), as: UTF8.self)
                  .replacingOccurrences(of: #""hello_hash""#, with: #""hello\u005fhash""#).utf8)),
            "accepted")
        ]),
      refused(
        "accept-max-age-null-escaped",
        "The body has max_age_seconds as null under the name max\\u005fage\\u005fseconds, which is no member to ignore.",
        try written(
          "accept-max-age-null-escaped", acceptJSON(opening, extra: [#""max\u005fage\u005fseconds":null"#])),
        "unknown_field"),
      refused(
        "accept-hello-hash-null", "The body has hello_hash as null.",
        try written(
          "accept-hello-hash-null",
          acceptJSON(opening, dropping: ["hello_hash"], extra: [#""hello_hash":null"#])),
        "malformed_body"),
      refused(
        "accept-key-a-number", "The body has public_key as the number 1216.",
        try written(
          "accept-key-a-number", acceptJSON(opening, dropping: ["public_key"], extra: [#""public_key":1216"#])
        ),
        "malformed_body"),
      refused(
        "accept-by-a-suspended-responder",
        "The hello names agent-2, whose roster entry is suspended, which accepts.",
        hello: add("hello-to-agent-2", toSuspended.helloObject.encoded),
        add(
          "accept-by-agent-2",
          try fleet.sign(
            .sessionAccept,
            SessionAcceptBody(
              helloHash: toSuspended.helloObject.contentHash, publicKey: opening.publicKey,
              encapsulation: opening.encapsulation),
            by: SessionFleet.suspended, audience: SessionFleet.initiator)),
        "signer_not_active"),
    ]
    // Byte members are canonical base64: the same Kr in any other spelling is refused.
    for form in NonCanonicalBase64.allCases {
      guard let spelling = form.spelling(of: opening.publicKey) else {
        throw VectorError(description: "no \(form.rawValue) spelling of Kr")
      }
      let body = String(decoding: acceptJSON(opening), as: UTF8.self).replacingOccurrences(
        of: canonicalKey, with: spelling.replacingOccurrences(of: "\n", with: #"\n"#))
      cases.append(
        refused(
          "accept-key-\(form.rawValue)", "The body has Kr in base64 \(Self.describe(form)).",
          try written("accept-key-\(form.rawValue)", Data(body.utf8)), "malformed_body"))
    }
    return cases
  }

  /// Sessions with a model gateway, linux-1, which roster 3 binds to `model-gateway`, each under roster 3: after every
  /// other case, so that the file's earlier cases and rosters stay as they were.
  private func routedCases(
    _ add: (String, Data) -> String, hello helloName: String, initiator: SessionInitiator,
    pending: PendingSession
  ) throws -> [SessionVectorCase] {
    let gateway = SessionFleet.gateway
    let fleet = servingFleet
    let roster = add("roster-3", fleet.roster.encoded)
    func hello(to responder: String, for service: ResponderService = .coordinator) throws -> SessionInitiator
    {
      try self.hello(to: responder, for: service, in: fleet)
    }
    func helloSigned(_ name: String, naming responder: String, audience: String) throws -> String {
      add(
        name,
        try fleet.sign(
          .sessionHello, SessionHelloBody(responder: responder, publicKey: ki.publicKey.rawRepresentation),
          by: SessionFleet.initiator, audience: audience))
    }
    func finishSigned(
      _ name: String, answering accept: Data, to hello: SessionInitiator, audience: String
    ) throws -> String {
      add(
        name,
        try fleet.finishFrame(answering: accept, to: hello) { transcript in
          try fleet.sign(
            .sessionFinish, SessionFinishBody(transcriptHash: transcript), by: SessionFleet.initiator,
            audience: audience)
        })
    }
    /// The accept `responder` makes for `service` of `hello`, with Kr.
    func accepted(_ hello: SessionInitiator, by responder: String, for service: ResponderService) throws
      -> PendingSession
    {
      try fleet.responder(as: responder, service: service).accept(hello.hello) {
        () throws(SessionRejection) in
        kr
      }
    }
    func helloCase(
      _ name: String, _ description: String, by responder: String = gateway,
      for service: ResponderService = .model, _ steps: [SessionVectorStep]
    ) -> SessionVectorCase {
      SessionVectorCase(name, description, .hello, responder: responder, service: service, steps)
    }
    func refusedAccept(
      _ name: String, _ description: String, hello: String, for service: ResponderService = .model,
      _ object: String, _ expect: String
    ) -> SessionVectorCase {
      SessionVectorCase(
        name, description, .accept, hello: hello, service: service, [SessionVectorStep(object, expect)])
    }

    let routed = try hello(to: gateway, for: .model)
    let routedHello = add("routed-hello", routed.hello)
    let toMac1 = try hello(to: SessionFleet.worker, for: .model)
    let toMac1Hello = add("routed-hello-to-mac-1", toMac1.hello)
    let toMac2 = try hello(to: SessionFleet.responder, for: .model)
    let toMac2Hello = add("routed-hello-to-mac-2", toMac2.hello)
    let toGatewayAsCoordinator = try hello(to: gateway)
    let coordinatorHelloToGateway = add("hello-to-linux-1", toGatewayAsCoordinator.hello)
    let routedPending = try accepted(routed, by: gateway, for: .model)
    let routedAccept = add("routed-accept", routedPending.accept)
    let routedFinish = add("routed-finish", try routed.accept(routedPending.accept).finish)
    let key = try XWingMLKEM768X25519.PrivateKey.generate()
    return [
      helloCase(
        "routed-hello", "A hello to linux-1 for the model service.",
        [SessionVectorStep(routedHello, "accepted")]),
      helloCase(
        "routed-hello-replayed", "The routed hello twice.",
        [SessionVectorStep(routedHello, "accepted"), SessionVectorStep(routedHello, "replayed")]),
      helloCase(
        "coordinator-hello-naming-the-gateway",
        "A hello naming linux-1, addressed to coordinator, given to linux-1 for the model service.",
        [SessionVectorStep(coordinatorHelloToGateway, "wrong_audience")]),
      helloCase(
        "routed-hello-to-another-node", "A routed hello to mac-1, given to linux-1.",
        [SessionVectorStep(toMac1Hello, "wrong_audience")]),
      helloCase(
        "routed-hello-responder-not-audience", "A hello addressed to linux-1 that names mac-2.",
        [
          SessionVectorStep(
            try helloSigned(
              "routed-hello-responder-not-audience", naming: SessionFleet.responder, audience: gateway),
            "responder_mismatch")
        ]),
      helloCase(
        "coordinator-hello-at-a-gateway", "The handshake's hello, given to linux-1 for the model service.",
        [SessionVectorStep(helloName, "wrong_audience")]),
      helloCase(
        "routed-hello-at-the-coordinator", "The routed hello, given to mac-2 for the coordinator.",
        by: SessionFleet.responder, for: .coordinator, [SessionVectorStep(routedHello, "wrong_audience")]),
      SessionVectorCase(
        "routed-accept", "linux-1's accept of the routed hello, which states the session's maximum age.",
        .accept,
        hello: routedHello, service: .model,
        [SessionVectorStep(routedAccept, "accepted", maximumAgeSeconds: SessionFleet.maximumAgeSeconds)]),
      refusedAccept(
        "routed-accept-by-a-node-not-serving",
        "The routed hello names mac-1, a node without node.model.serve, which accepts.", hello: toMac1Hello,
        add("routed-accept-by-mac-1", try accepted(toMac1, by: SessionFleet.worker, for: .model).accept),
        "responder_not_serving"),
      refusedAccept(
        "routed-accept-by-the-routing-node",
        "The routed hello names mac-2, which holds node.route but not node.model.serve, and accepts.",
        hello: toMac2Hello,
        add("routed-accept-by-mac-2", try accepted(toMac2, by: SessionFleet.responder, for: .model).accept),
        "responder_not_serving"),
      refusedAccept(
        "coordinator-accept-by-a-serving-node",
        "A hello to the coordinator naming linux-1, which holds node.model.serve but not node.route, and accepts.",
        hello: coordinatorHelloToGateway, for: .coordinator,
        add("accept-by-linux-1", try accepted(toGatewayAsCoordinator, by: gateway, for: .coordinator).accept),
        "responder_not_routing"),
      refusedAccept(
        "routed-accept-by-another-node", "An accept of the routed hello signed by mac-2, not linux-1.",
        hello: routedHello,
        add(
          "routed-accept-by-another-node",
          try fleet.sign(
            .sessionAccept,
            SessionAcceptBody(
              helloHash: routed.helloObject.contentHash, publicKey: key.publicKey.rawRepresentation,
              encapsulation: Data(count: 1120)),
            by: SessionFleet.responder, audience: SessionFleet.initiator)),
        "responder_mismatch"),
      SessionVectorCase(
        "routed-finish",
        "The routed hello's finish, given to linux-1's pending session for the routed accept.",
        .finish, hello: routedHello, accept: routedAccept, service: .model,
        [SessionVectorStep(routedFinish, "opened")]),
      SessionVectorCase(
        "routed-finish-to-the-coordinator-audience",
        "A finish for the routed accept whose session-finish is addressed to coordinator, not linux-1.",
        .finish,
        hello: routedHello, accept: routedAccept, service: .model,
        [
          SessionVectorStep(
            try finishSigned(
              "routed-finish-to-the-coordinator-audience", answering: routedPending.accept, to: routed,
              audience: "coordinator"),
            "wrong_audience")
        ]),
      SessionVectorCase(
        "finish-to-a-gateway-audience",
        "A finish for the handshake's accept whose session-finish is addressed to linux-1, not coordinator.",
        .finish,
        [
          SessionVectorStep(
            try finishSigned(
              "finish-to-a-gateway-audience", answering: pending.accept, to: initiator, audience: gateway),
            "wrong_audience")
        ]),
    ].map { routedCase in
      var routedCase = routedCase
      routedCase.roster = roster
      return routedCase
    }
  }

  /// How the vectors describe a spelling that is not canonical base64.
  private static func describe(_ form: NonCanonicalBase64) -> String {
    switch form {
    case .unusedBitsSet: "with an unused bit of its last character set, which only a lenient decoder reads"
    case .unpadded: "without its padding"
    case .lineBreak: "with a line break before its last four characters"
    case .urlSafe: "in the URL-safe alphabet"
    }
  }

  private func finishCases(
    _ add: (String, Data) -> String, initiator: SessionInitiator, pending: PendingSession,
    finish: (name: String, frame: Data), otherFinish: Data, request: String
  ) throws -> [SessionVectorCase] {
    func frame(
      _ name: String, transcript: Data? = nil, by signer: String = SessionFleet.initiator,
      signingKey: SoftwareCompositeSigningKey? = nil, issuedAt: Int64? = nil,
      presenceKey: SoftwareCompositeSigningKey? = nil
    ) throws -> String {
      let frame = try fleet.finishFrame(answering: pending.accept, to: initiator) { genuine in
        try fleet.sign(
          .sessionFinish, SessionFinishBody(transcriptHash: transcript ?? genuine), by: signer,
          audience: "coordinator", issuedAt: issuedAt, signingKey: signingKey, presenceKey: presenceKey)
      }
      return add(name, frame)
    }
    func refused(_ name: String, _ description: String, _ object: String, _ expect: String)
      -> SessionVectorCase
    {
      SessionVectorCase(name, description, .finish, [SessionVectorStep(object, expect)])
    }
    /// A finish frame in a fresh initiator-to-responder context, with `counter` in its header and, as its exact
    /// plaintext, what `plaintext` makes of the transcript hash a genuine finish in that frame would carry.
    func crafted(counter: UInt32, _ plaintext: (_ transcriptHash: Data) throws -> Data) throws -> Data {
      let accept = try SignedObject(parsing: pending.accept)
      let body = try JSONDecoder().decode(SessionAcceptBody.self, from: accept.body)
      let helloHash = initiator.helloObject.contentHash
      var sender = try HPKE.Sender(
        recipientKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: body.publicKey),
        ciphersuite: SealedBox.ciphersuite,
        info: Transcript.i2rInfo(helloHash: helloHash, acceptHash: accept.contentHash))
      let transcript = Transcript.finishHash(
        helloHash: helloHash, acceptHash: accept.contentHash, encapsulation: sender.encapsulatedKey)
      let header = FrameHeader(type: .finish, sessionID: initiator.sessionID, counter: counter)
      var writer = ByteWriter()
      writer.append(header.encoded)
      writer.appendLong(sender.encapsulatedKey)
      writer.appendLong(try sender.seal(plaintext(transcript), authenticating: header.encoded))
      return writer.bytes
    }
    func padded(_ payload: Data) throws -> Data {
      guard let plaintext = SealedBox.padded(payload) else { throw VectorError(description: "padding") }
      return plaintext
    }
    let genuine = finish.frame
    var zeroEncapsulation = genuine
    zeroEncapsulation.replaceSubrange(
      (FrameHeader.count + 4)..<(FrameHeader.count + 4 + SealedBox.encapsulationCount),
      with: Data(count: SealedBox.encapsulationCount))
    let counterOne = try crafted(counter: 1) { transcript in
      try padded(
        fleet.sign(
          .sessionFinish, SessionFinishBody(transcriptHash: transcript), by: SessionFleet.initiator,
          audience: "coordinator"))
    }
    let nonzeroPadding = try crafted(counter: 0) { _ in
      var plaintext = try padded(Data())
      plaintext[plaintext.count - 1] = 1
      return plaintext
    }
    return [
      SessionVectorCase(
        "finish", "The handshake's finish.", .finish, [SessionVectorStep(finish.name, "opened")]),
      SessionVectorCase(
        "finish-twice", "The handshake's finish twice: a pending session takes one.", .finish,
        [SessionVectorStep(finish.name, "opened"), SessionVectorStep(finish.name, "pending_ended")]),
      refused(
        "finish-flipped", "The last byte of its tag flipped.",
        add("finish-flipped", with(genuine, byte: genuine.count - 1, genuine[genuine.count - 1] ^ 1)),
        "frame_unseal_failed"),
      refused(
        "finish-truncated", "Without its last byte.", add("finish-truncated", genuine.dropLast()),
        "malformed_frame"),
      refused(
        "finish-counter-1", "A genuine finish in a frame whose counter is 1.",
        add("finish-counter-1", counterOne), "counter_out_of_order"),
      refused(
        "finish-encapsulation-refused",
        "The finish with an encapsulation of 1120 zero bytes, whose X25519 part is a low-order point.",
        add("finish-encapsulation-refused", zeroEncapsulation), "invalid_encapsulation"),
      refused(
        "finish-padding-not-zero",
        "A finish frame whose plaintext is an empty payload with its last padding byte 1.",
        add("finish-padding-not-zero", nonzeroPadding), "invalid_padding"),
      refused(
        "finish-of-another-session", "The finish of another session of the same parties.",
        add("finish-of-another-session", otherFinish), "wrong_session"),
      refused(
        "finish-a-request", "The first request, given as the finish.", request, "unexpected_frame_type"),
      refused(
        "finish-wrong-transcript", "Its transcript hash is the hello's content hash.",
        try frame("finish-wrong-transcript", transcript: initiator.helloObject.contentHash),
        "transcript_mismatch"),
      refused(
        "finish-by-another-identity", "Signed by agent-1.",
        try frame("finish-by-another-identity", by: Fleet.agent),
        "initiator_mismatch"),
      refused(
        "finish-signature-invalid", "Named as the initiator's but signed with agent-1's key.",
        try frame("finish-signature-invalid", signingKey: fleet.fleet.key(Fleet.agent)), "invalid_signature"),
      refused(
        "finish-expired", "Issued 241 s before now.", try frame("finish-expired", issuedAt: now - 241),
        "expired"),
      refused(
        "finish-with-presence", "Also signed with laptop's presence key.",
        try frame("finish-with-presence", presenceKey: fleet.fleet.laptopPresenceKey),
        "signers_not_authorized"),
    ]
  }
}

private func with(_ frame: Data, byte offset: Int, _ value: UInt8) -> Data {
  var copy = frame
  copy[offset] = value
  return copy
}
