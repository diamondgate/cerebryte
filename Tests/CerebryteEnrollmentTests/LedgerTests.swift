import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment

// The authority's ledger: stored between operations, shared by copies of the authority, and swept.

extension AuthorityHarness {
  /// An authority over the same fleet and signer, given `ledger`: as the next process would start from storage.
  func reloaded(_ ledger: EnrollmentLedger) throws -> EnrollmentAuthority {
    try EnrollmentAuthority(
      trust: fleet.fleetTrust, signer: Self.signer(fleet), clock: fleet.clock, ledger: ledger)
  }
}

/// A stored ledger holds token hashes and claims, never a token or a private key, and an authority that loads it
/// refuses a token spent before and approves a request received before.
@Test(.timeLimit(.minutes(1))) func aStoredLedgerCarriesTheAuthorityOnWithoutSecrets() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let pending = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  _ = try harness.receive(pending)
  let stored = try JSONEncoder().encode(harness.authority.ledger)
  for secret in [bundle.token.bytes.base64EncodedString(), Base64URL.encode(bundle.token.bytes)] {
    #expect(stored.range(of: Data(secret.utf8)) == nil)
  }
  #expect(stored.range(of: Data("prekey".utf8)) == nil)

  let ledger = try JSONDecoder().decode(EnrollmentLedger.self, from: stored)
  #expect(ledger == harness.authority.ledger)
  harness.authority = try harness.reloaded(ledger)
  #expect(harness.receiving(pending).refusal == .tokenUsed)
  let approval = try harness.approve(pending)
  #expect(approval.roster.document.identities.last?.id == AuthorityFixture.deviceID)
  #expect(harness.approving(pending).refusal == .requestNotPending)
}

/// Copies of an authority are one authority: a token spent through one is spent through the other.
@Test(.timeLimit(.minutes(1))) func copiesOfAnAuthorityShareOneLedger() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let first = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  let second = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  let copy = harness.authority
  _ = try copy.receive(first.envelope.encoded, current: harness.fleet.roster)
  #expect(harness.receiving(second).refusal == .tokenUsed)
  #expect(harness.authority.ledger == copy.ledger)
}

/// Requests under one token arriving at once: one is received, and every other finds the token spent.
@Test(.timeLimit(.minutes(1))) func concurrentRequestsSpendATokenOnce() async throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let replyKey = try PrekeyPrivateKey()
  let envelopes = try (0..<6).map { _ in try harness.device(bundle, replyKey: replyKey).envelope.encoded }
  let authority = harness.authority
  let roster = harness.fleet.roster
  let results = await withTaskGroup(of: EnrollmentAuthorityError?.self) { group in
    for envelope in envelopes {
      group.addTask {
        do throws(EnrollmentAuthorityError) {
          _ = try authority.receive(envelope, current: roster)
          return nil
        } catch {
          return error
        }
      }
    }
    return await group.reduce(into: []) { $0.append($1) }
  }
  #expect(results.filter { $0 == nil }.count == 1)
  #expect(results.filter { $0 == EnrollmentAuthorityError.tokenUsed }.count == envelopes.count - 1)
}

/// Sweeping removes tokens past their lifetime and the requests under them, and keeps the rest.
@Test(.timeLimit(.minutes(1))) func sweepingRemovesWhatHasExpired() throws {
  var harness = try AuthorityHarness()
  let (spent, _, _) = try harness.pending()
  let unused = try harness.device(
    harness.issue(AuthorityFixture.grant(id: "mac-10")), replyKey: PrekeyPrivateKey())
  #expect(harness.authority.sweep() == 0)
  harness.fleet.clock.advance(by: 300)
  let late = try harness.issue(AuthorityFixture.grant(id: "mac-11"))
  harness.fleet.clock.advance(by: 301)
  #expect(harness.authority.sweep() == 3)
  let ledger = harness.authority.ledger
  #expect(ledger.tokens.map(\.id) == [late.token.id] && ledger.requests.isEmpty)
  #expect(harness.receiving(unused).refusal == .noOpenToken)
  #expect(harness.approving(spent).refusal == .unknownRequest)
}
