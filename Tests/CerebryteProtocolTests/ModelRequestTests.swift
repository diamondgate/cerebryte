import CerebryteProtocol
import Crypto
import Foundation
import Testing

/// `long(object) || salt || body`, written from docs/spec/gateway.md independently of the parser.
func startBody(object: Data, salt: Data, body: Data) -> Data {
  withUnsafeBytes(of: UInt32(object.count).bigEndian) { Data($0) } + object + salt + body
}

/// `object` signed again over `body` under the body section salt `salt`, framed from docs/spec/signed-object.md: what
/// ``SignedObject/sign(header:body:signers:)`` makes with a salt of its own choosing.
func resigned(
  _ object: SignedObject, body: Data, salt: Data, by key: SoftwareCompositeSigningKey
) throws -> Data {
  let digest = Data(SHA256.hash(data: salt + body))
  let signature = try key.signature(
    for: object.encodedHeader + digest, context: context(for: object.header.objectType.name))
  func long(_ data: Data) -> Data { withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data }
  return long(object.encodedHeader) + digest + long(salt + body) + Data([1])
    + label(object.header.signer, .identity) + long(signature)
}

/// `SHA-256(short(label) || salt || body)`, written from docs/spec/gateway.md independently of the library.
func requestDigest(salt: Data, body: Data) -> Data {
  let label = Data("cerebryte/v1/model-request/body".utf8)
  return Data(SHA256.hash(data: Data([UInt8(label.count)]) + label + salt + body))
}

/// The laptop of the shared production fleet, asking gateway-1 for a route, and a verifier that keeps its replay
/// store.
private struct Requests {
  static let gateway = "gateway-1"
  static let provider = Data(#"{"model":"example-model","max_tokens":64,"messages":[]}"#.utf8)

  let fleet: RosterFixture
  let current: VerifiedRoster
  let store = InMemoryReplayStore()
  let verifier: ModelRequestVerifier

  init() throws {
    fleet = try RosterFixture()
    current = try fleet.productionGenesis()
    verifier = ModelRequestVerifier(gatewayID: Self.gateway, clock: fleet.clock, replayStore: store)
  }

  /// A request object by the laptop, with its presence signature too when `presence` is set.
  func object(
    route: String = "example-route", digest: Data, maxCost: Int64 = 50_000, body: Data? = nil,
    issuedAt: Int64 = Fixture.now, lifetime: Int64 = 120, audience: String = Requests.gateway,
    presence: Bool = false, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .modelRequest,
      fleetID: Fixture.fleet, uniqueID: uniqueID, issuedAt: issuedAt, expiresAt: issuedAt + lifetime,
      epoch: 1,
      rosterVersion: 1, signer: .rosterKey("laptop"), presenceSigner: presence ? .rosterKey("laptop") : nil,
      audience: audience)
    let body =
      try body
      ?? JSONEncoder().encode(
        ModelRequestObject.Body(route: route, bodyDigest: digest.base64EncodedString(), maxCost: maxCost))
    let signers: [ObjectSigner] =
      [.identity(.rosterKey("laptop"), fleet.operatorKey)]
      + (presence ? [.presence(.rosterKey("laptop"), fleet.operatorPresence)] : [])
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  /// A start body for `provider`, with a fresh salt and a request object bound to it.
  func start(
    provider: Data = Requests.provider, maxCost: Int64 = 50_000, issuedAt: Int64 = Fixture.now,
    audience: String = Requests.gateway, presence: Bool = false
  ) throws -> (start: Data, object: Data) {
    let salt = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
    let object = try object(
      digest: requestDigest(salt: salt, body: provider), maxCost: maxCost, issuedAt: issuedAt,
      audience: audience,
      presence: presence)
    return (startBody(object: object, salt: salt, body: provider), object)
  }

  func check(_ start: Data, peer: String = "laptop") throws(ModelRequestRejection) -> ModelRequestCheck {
    try verifier.check(start, peer: peer, current: current, highestEpochSeen: 1)
  }

  func new(_ start: Data, peer: String = "laptop") throws -> CheckedModelRequest {
    guard case .new(let checked) = try check(start, peer: peer) else {
      throw VectorError(description: "a repeat")
    }
    return checked
  }

  func repeated(_ start: Data, peer: String = "laptop") throws -> RepeatedModelRequest {
    guard case .repeat(let repeated) = try check(start, peer: peer) else {
      throw VectorError(description: "not a repeat")
    }
    return repeated
  }

  func rejection(_ start: Data, peer: String = "laptop") -> ModelRequestRejection? {
    do {
      _ = try check(start, peer: peer)
      return nil
    } catch {
      return error
    }
  }
}

@Suite(.timeLimit(.minutes(1)))
struct ModelRequestTests {
  @Test(.timeLimit(.minutes(1))) func theDigestIsTheLabeledHashOfTheSaltAndBody() {
    let salt = Data(repeating: 0xA5, count: 32)
    #expect(
      ModelRequestObject.bodyDigest(salt: salt, body: Requests.provider)
        == requestDigest(salt: salt, body: Requests.provider))
    #expect(
      ModelRequestObject.bodyDigest(salt: salt, body: Data())
        != ModelRequestObject.bodyDigest(salt: salt, body: Data([0])))
  }

  @Test(.timeLimit(.minutes(1))) func aStartBodyIsTheObjectTheSaltAndTheRest() throws {
    let salt = Data(repeating: 7, count: 32)
    let parsed = try ModelStart(parsing: startBody(object: Data([1, 2, 3]), salt: salt, body: Data([9, 9])))
    #expect(parsed.object == Data([1, 2, 3]))
    #expect(parsed.salt == salt)
    #expect(parsed.body == Data([9, 9]))
    #expect(try ModelStart(parsing: startBody(object: Data(), salt: salt, body: Data())).body.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func aStartBodyWithAShortSaltOrALengthPastItsEndIsMalformed() {
    let salt = Data(repeating: 7, count: 32)
    for bytes in [
      Data(), Data([0, 0, 0]), startBody(object: Data([1]), salt: salt.dropLast(), body: Data()),
      Data([0, 0, 0, 5, 1, 2, 3, 4]),
      withUnsafeBytes(of: UInt32.max.bigEndian) { Data($0) } + salt,
    ] {
      #expect(throws: ModelRequestRejection.body(.malformedBody)) { try ModelStart(parsing: bytes) }
    }
  }

  @Test(.timeLimit(.minutes(1))) func aStartBodyIsAtMostOneFrame() throws {
    let salt = Data(repeating: 7, count: 32)
    let filler = Data(repeating: 0x20, count: ModelRequestObject.maximumStartSize - 4 - 32)
    #expect(try ModelStart(parsing: startBody(object: Data(), salt: salt, body: filler)).body == filler)
    #expect(throws: ModelRequestRejection.bodyTooLarge) {
      try ModelStart(parsing: startBody(object: Data(), salt: salt, body: filler + Data([0x20])))
    }
  }

  @Test(.timeLimit(.minutes(1))) func aRequestBoundToItsBodyIsNewAndCommitsOnce() throws {
    let requests = try Requests()
    let (start, object) = try requests.start()
    let checked = try requests.new(start)
    #expect(checked.route == "example-route")
    #expect(checked.maxCost == 50_000)
    #expect(checked.body == Requests.provider)
    let verified = try requests.verifier.commit(checked, reservation: 50_000)
    #expect(verified.signer == "laptop")
    #expect(verified.object.encoded == object)
    #expect(!verified.acceptedUnderDevelopmentKey)
    #expect(requests.store.count == 1)
  }

  @Test(.timeLimit(.minutes(1))) func anExactResendIsARepeatAndNeverNew() throws {
    let requests = try Requests()
    let (start, object) = try requests.start()
    let verified = try requests.verifier.commit(try requests.new(start), reservation: 0)
    let repeated = try requests.repeated(start)
    #expect(repeated.signer == "laptop")
    #expect(repeated.route == "example-route")
    #expect(repeated.uniqueID == verified.object.header.uniqueID)
    #expect(repeated.contentHash == verified.object.contentHash)
    try repeated.confirm(againstRecorded: verified.object.contentHash)
    #expect(throws: ModelRequestRejection.object(.replayed)) { try repeated.confirm(againstRecorded: nil) }
    #expect(throws: ModelRequestRejection.object(.replayed)) {
      try repeated.confirm(againstRecorded: Data(repeating: 0, count: 32))
    }
    // A copy with the same object under another salt and body is no resend: its digest refuses it first.
    let otherSalt = Data(repeating: 1, count: 32)
    #expect(
      requests.rejection(startBody(object: object, salt: otherSalt, body: Requests.provider))
        == .requestDigestMismatch)
  }

  @Test(.timeLimit(.minutes(1))) func aResendFromAnotherPeerIsRefusedNotAnswered() throws {
    let requests = try Requests()
    let (start, _) = try requests.start()
    #expect(requests.rejection(start, peer: "worker-1") == .signerNotPeer)
    _ = try requests.verifier.commit(try requests.new(start), reservation: 0)
    #expect(requests.rejection(start, peer: "worker-1") == .signerNotPeer)
  }

  @Test(.timeLimit(.minutes(1))) func aReservationOverMaxCostIsRefusedAndRecordsNothing() throws {
    let requests = try Requests()
    let (start, _) = try requests.start(maxCost: 1_000)
    let checked = try requests.new(start)
    #expect(throws: ModelRequestRejection.maxCostExceeded(reservation: 1_001)) {
      try requests.verifier.commit(checked, reservation: 1_001)
    }
    #expect(requests.store.count == 0)
    try checked.checkReservation(1_000)
    _ = try requests.verifier.commit(try requests.new(start), reservation: 1_000)
  }

  @Test(.timeLimit(.minutes(1))) func aCommitRacedByAnotherCopyIsReplayedAndThenARepeat() throws {
    let requests = try Requests()
    let (start, _) = try requests.start()
    let first = try requests.new(start)
    let second = try requests.new(start)
    _ = try requests.verifier.commit(first, reservation: 0)
    #expect(throws: ModelRequestRejection.object(.replayed)) {
      try requests.verifier.commit(second, reservation: 0)
    }
    _ = try requests.repeated(start)
  }

  @Test(.timeLimit(.minutes(1))) func onlyTheVerifierThatCheckedARequestCommitsIt() throws {
    let requests = try Requests()
    let other = ModelRequestVerifier(
      gatewayID: Requests.gateway, clock: requests.fleet.clock, replayStore: requests.store)
    let (start, _) = try requests.start()
    #expect(throws: ModelRequestRejection.object(.checkedByAnotherVerifier)) {
      try other.commit(try requests.new(start), reservation: 0)
    }
  }

  @Test(.timeLimit(.minutes(1))) func aPresenceSignedRequestIsAccepted() throws {
    let requests = try Requests()
    let (start, _) = try requests.start(presence: true)
    let verified = try requests.verifier.commit(try requests.new(start), reservation: 0)
    #expect(verified.object.header.presenceSigner == .rosterKey("laptop"))
  }

  /// The digest is checked after the signatures and before freshness, the audience among it, and replay.
  @Test(.timeLimit(.minutes(1))) func theDigestIsCheckedAfterTheSignaturesAndBeforeFreshness() throws {
    let requests = try Requests()
    let salt = Data(repeating: 3, count: 32)
    let wrong = Data(repeating: 0, count: 32)
    func start(_ object: Data) -> Data { startBody(object: object, salt: salt, body: Requests.provider) }
    #expect(
      requests.rejection(start(try requests.object(digest: wrong, issuedAt: Fixture.now - 600)))
        == .requestDigestMismatch)
    #expect(
      requests.rejection(start(try requests.object(digest: wrong, audience: "coordinator")))
        == .requestDigestMismatch)
    let forged = try SignedObject(parsing: try requests.object(digest: wrong))
    let tampered = reframe(
      forged,
      signatures: [
        SignatureSlot(
          signer: .rosterKey("laptop"), role: .identity,
          signature: try requests.fleet.worker.signature(
            for: signatureInput(of: forged), context: context(for: "model-request")))
      ])
    #expect(requests.rejection(start(tampered)) == .object(.invalidSignature))
    #expect(
      requests.rejection(
        start(
          try requests.object(
            digest: requestDigest(salt: salt, body: Requests.provider),
            issuedAt: Fixture.now - 600))) == .object(.expired))
  }

  @Test(.timeLimit(.minutes(1))) func aRequestIsForTheGatewayForAtMost120Seconds() throws {
    let requests = try Requests()
    let salt = Data(repeating: 3, count: 32)
    let digest = requestDigest(salt: salt, body: Requests.provider)
    func start(_ object: Data) -> Data { startBody(object: object, salt: salt, body: Requests.provider) }
    #expect(requests.rejection(start(try requests.object(digest: digest, lifetime: 120))) == nil)
    #expect(
      requests.rejection(start(try requests.object(digest: digest, lifetime: 121)))
        == .object(.lifetimeTooLong))
    #expect(
      requests.rejection(start(try requests.object(digest: digest, audience: "coordinator")))
        == .object(.wrongAudience))
  }

  @Test(.timeLimit(.minutes(1))) func theBodyIsStrictAndItsValuesBounded() throws {
    let requests = try Requests()
    let salt = Data(repeating: 3, count: 32)
    let digest = requestDigest(salt: salt, body: Requests.provider)
    let encoded = digest.base64EncodedString()
    func refusal(_ text: String) throws -> ModelRequestRejection? {
      requests.rejection(
        startBody(
          object: try requests.object(digest: digest, body: Data(text.utf8)), salt: salt,
          body: Requests.provider))
    }
    func body(route: String = "example-route", digest: String = encoded, maxCost: String = "1") -> String {
      #"{"route":"\#(route)","body_digest":"\#(digest)","max_cost":\#(maxCost)}"#
    }
    #expect(try refusal(body()) == nil)
    #expect(try refusal(body(maxCost: "0")) == nil)
    #expect(try refusal(body(maxCost: "9007199254740991")) == nil)
    #expect(try refusal(body(route: "a/b:c.d-e_f")) == nil)
    for invalid in [
      body(route: "example-*"), body(route: "*"), body(route: "example route"), body(route: ""),
      body(route: #"example\u0020route"#), body(route: "caf\u{e9}"),
      body(maxCost: "-1"), body(maxCost: "9007199254740992"),
      body(digest: String(encoded.dropLast(2))), body(digest: Data(digest.dropLast()).base64EncodedString()),
      body(digest: (digest + Data([0])).base64EncodedString()), body(digest: "not base64"),
    ] {
      #expect(try refusal(invalid) == .invalidBody, "\(invalid)")
    }
    // Past 64 bits a value is no integer the decoder holds, as everywhere in the engine; within them, out of range.
    #expect(try refusal(body(maxCost: "9223372036854775807")) == .invalidBody)
    #expect(try refusal(body(maxCost: "9223372036854775808")) == .body(.malformedBody))
    #expect(try refusal(body(maxCost: "-9223372036854775809")) == .body(.malformedBody))
    #expect(try refusal(body(maxCost: "1.5")) == .body(.nonIntegerNumber))
    #expect(try refusal(body(maxCost: "1e3")) == .body(.nonIntegerNumber))
    #expect(try refusal(body(maxCost: #""1""#)) == .body(.malformedBody))
    #expect(
      try refusal(body(route: "x").replacingOccurrences(of: #""x""#, with: "null")) == .body(.malformedBody))
    #expect(try refusal(#"{"route":"example-route","body_digest":"\#(encoded)"}"#) == .body(.malformedBody))
    #expect(
      try refusal(#"{"route":"example-route","body_digest":"\#(encoded)","max_cost":1,"note":"x"}"#)
        == .body(.unknownField))
    #expect(
      try refusal(#"{"route":"a","route":"b","body_digest":"\#(encoded)","max_cost":1}"#)
        == .body(.duplicateMemberName))
  }

  @Test(.timeLimit(.minutes(1))) func theObjectsBodyIsAtMostOneKibibyte() throws {
    let requests = try Requests()
    let salt = Data(repeating: 3, count: 32)
    let digest = requestDigest(salt: salt, body: Requests.provider).base64EncodedString()
    func refusal(size: Int) throws -> ModelRequestRejection? {
      let text = #"{"route":"r","body_digest":"\#(digest)","max_cost":1"#
      let body = Data((text + String(repeating: " ", count: size - text.utf8.count - 1) + "}").utf8)
      #expect(body.count == size)
      return requests.rejection(
        startBody(
          object: try requests.object(digest: Data(), body: body), salt: salt, body: Requests.provider))
    }
    #expect(try refusal(size: ModelRequestObject.maximumBodySize) == nil)
    #expect(try refusal(size: ModelRequestObject.maximumBodySize + 1) == .bodyTooLarge)
  }

  /// The journal keeps the object, salt included, so a start body under the object's own salt is refused once its
  /// digest matches.
  @Test(.timeLimit(.minutes(1))) func aStartUnderTheObjectsOwnSaltIsRefused() throws {
    let requests = try Requests()
    let salt = Data(repeating: 9, count: 32)
    let digest = requestDigest(salt: salt, body: Requests.provider)
    let template = try SignedObject(parsing: try requests.object(digest: digest))
    let own = try resigned(template, body: template.body, salt: salt, by: requests.fleet.operatorKey)
    #expect(try SignedObject(parsing: own).salt == salt)
    #expect(requests.rejection(startBody(object: own, salt: salt, body: Requests.provider)) == .invalidBody)
    let other = Data(repeating: 8, count: 32)
    #expect(
      requests.rejection(startBody(object: own, salt: other, body: Requests.provider))
        == .requestDigestMismatch)
    #expect(
      requests.rejection(startBody(object: template.encoded, salt: salt, body: Requests.provider)) == nil)
  }

  /// Anyone knows an all-zero salt, so a start body under one is refused once its digest matches: after the
  /// signatures and the digest, before freshness, recording nothing.
  @Test(.timeLimit(.minutes(1))) func aStartUnderAnAllZeroSaltIsRefused() throws {
    let requests = try Requests()
    let zero = Data(repeating: 0, count: 32)
    let digest = requestDigest(salt: zero, body: Requests.provider)
    func start(_ object: Data, provider: Data = Requests.provider) -> Data {
      startBody(object: object, salt: zero, body: provider)
    }
    #expect(requests.rejection(start(try requests.object(digest: digest))) == .invalidBody)
    let expired = try requests.object(digest: digest, issuedAt: Fixture.now - 600)
    #expect(requests.rejection(start(expired)) == .invalidBody)
    let bound = try requests.object(digest: digest)
    let other = Requests.provider + Data([0x20])
    #expect(requests.rejection(start(bound, provider: other)) == .requestDigestMismatch)
    let forged = try SignedObject(parsing: try requests.object(digest: digest))
    let tampered = reframe(
      forged,
      signatures: [
        SignatureSlot(
          signer: .rosterKey("laptop"), role: .identity,
          signature: try requests.fleet.worker.signature(
            for: signatureInput(of: forged), context: context(for: "model-request")))
      ])
    #expect(requests.rejection(start(tampered)) == .object(.invalidSignature))
    #expect(requests.store.count == 0)
  }

  /// The all-zero rule is the start body's salt's. The object's own body section salt is the signed-object framing's,
  /// which sets no rule on its value, so an object under an all-zero one passes with another start salt.
  @Test(.timeLimit(.minutes(1))) func anObjectUnderAnAllZeroOwnSaltPassesWithAnotherStartSalt() throws {
    let requests = try Requests()
    let zero = Data(repeating: 0, count: 32)
    let salt = Data(repeating: 6, count: 32)
    let template = try SignedObject(
      parsing: try requests.object(digest: requestDigest(salt: salt, body: Requests.provider)))
    let ownZero = try resigned(template, body: template.body, salt: zero, by: requests.fleet.operatorKey)
    #expect(try SignedObject(parsing: ownZero).salt == zero)
    #expect(requests.rejection(startBody(object: ownZero, salt: salt, body: Requests.provider)) == nil)
  }

  /// A salt of one nonzero byte, wherever it is, is no all-zero salt.
  @Test(.timeLimit(.minutes(1))) func aSaltWithOneNonzeroByteIsAccepted() throws {
    let requests = try Requests()
    for index in 0..<32 {
      var salt = Data(repeating: 0, count: 32)
      salt[index] = 1
      let object = try requests.object(digest: requestDigest(salt: salt, body: Requests.provider))
      #expect(
        requests.rejection(startBody(object: object, salt: salt, body: Requests.provider)) == nil,
        "byte \(index)")
    }
  }

  /// `-0` is the integer 0 to the engine's shared strict I-JSON decoding, as for every signed body.
  @Test(.timeLimit(.minutes(1))) func maxCostZeroAdmitsOnlyAReservationOfZero() throws {
    let requests = try Requests()
    for text in ["0", "-0"] {
      let salt = Data(repeating: 4, count: 32)
      let digest = requestDigest(salt: salt, body: Requests.provider).base64EncodedString()
      let body = Data(#"{"route":"r","body_digest":"\#(digest)","max_cost":\#(text)}"#.utf8)
      let start = startBody(
        object: try requests.object(digest: Data(), body: body), salt: salt, body: Requests.provider)
      let checked = try requests.new(start)
      #expect(checked.maxCost == 0)
      #expect(throws: ModelRequestRejection.maxCostExceeded(reservation: 1)) {
        try requests.verifier.commit(checked, reservation: 1)
      }
      _ = try requests.verifier.commit(checked, reservation: 0)
    }
  }

  /// A clock that moves on every read: a request valid at the first read and expired at the second passes only when
  /// the verifier reads it once, as the signed-object checks do.
  @Test(.timeLimit(.minutes(1))) func theVerifierReadsTheClockOnce() throws {
    let requests = try Requests()
    let clock = SteppingClock(start: Fixture.now, step: 1_000)
    let verifier = ModelRequestVerifier(
      gatewayID: Requests.gateway, clock: clock, replayStore: InMemoryReplayStore())
    let (start, _) = try requests.start()
    _ = try verifier.check(start, peer: "laptop", current: requests.current, highestEpochSeen: 1)
    #expect(clock.reads == 1)
  }

  /// A non-canonical encoding of the right digest is refused, whatever a platform's base64 decoder makes of it.
  @Test(.timeLimit(.minutes(1))) func theDigestIsCanonicalBase64() throws {
    let requests = try Requests()
    let salt = Data(repeating: 3, count: 32)
    let digest = requestDigest(salt: salt, body: Requests.provider)
    var encoded = Array(digest.base64EncodedString().utf8)
    // The last character before the padding carries 2 unused bits; setting one keeps the decoded bytes for a lenient
    // decoder.
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    let index = encoded.count - 2
    let value = try #require(alphabet.firstIndex(of: encoded[index]))
    encoded[index] = alphabet[value ^ 1]
    let text = #"{"route":"r","body_digest":"\#(String(decoding: encoded, as: UTF8.self))","max_cost":1}"#
    #expect(
      requests.rejection(
        startBody(
          object: try requests.object(digest: digest, body: Data(text.utf8)), salt: salt,
          body: Requests.provider))
        == .invalidBody)
  }

  @Test(.timeLimit(.minutes(1))) func reasonsAreStable() {
    #expect(ModelRequestRejection.bodyTooLarge.reason == "body_too_large")
    #expect(ModelRequestRejection.requestDigestMismatch.reason == "request_digest_mismatch")
    #expect(ModelRequestRejection.signerNotPeer.reason == "signer_not_peer")
    #expect(ModelRequestRejection.maxCostExceeded(reservation: 7).reason == "max_cost_exceeded")
    #expect(ModelRequestRejection.invalidBody.reason == "invalid_body")
    #expect(ModelRequestRejection.object(.replayed).reason == "replayed")
    #expect(ModelRequestRejection.body(.unknownField).reason == "unknown_field")
    #expect(ObjectType.modelRequest.name == "model-request")
  }
}
