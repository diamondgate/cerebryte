import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// What the client makes of a node's metrics report as the coordinator serves it: the node's own signed totals, or
/// why it is not that.
public enum ReportVerdict: Equatable, Sendable {
  /// Signed by the node asked about, an active node of the client's roster holding `node.heartbeat` when it signed,
  /// at `signedAt`.
  case verified(NodeMetricsBody, signedAt: Int64)
  /// The stable reason it does not verify.
  case unverified(String)
}

/// Checks a node's `node-metrics` (docs/spec/metrics.md, "Worker reports") against the client's own roster, with the
/// verifier every signed object passes. The coordinator relays reports and holds no authority over them: it can
/// withhold one, or serve an older genuine one, never forge one. A report is held until its node's next, however
/// long that is, so it is judged as of when it was signed, as a result is (``ResultCheck``): a signer suspended or
/// revoked since, or an epoch the roster has left, leaves it unverified.
public enum ReportCheck {
  public static func verdict(on report: Data, of node: String, under held: HeldRoster) -> ReportVerdict {
    do throws(ResultRefusal) {
      let signedAt = try ResultCheck.parsed(report).header.issuedAt
      let object = try ResultCheck.checked(report, as: .nodeMetrics, at: signedAt, under: held).object
      guard case .rosterKey(let signer) = object.header.signer, signer == node else {
        throw .reason("report_node_mismatch")
      }
      let roster = held.head
      guard roster.document.identities.first(where: { $0.id == signer })?.kind == .node else {
        throw .reason("wrong_identity_kind")
      }
      if case .denied(let denial) = GrantEvaluator(roster: roster).holds(
        .nodeHeartbeat, by: signer, evidence: .none, at: signedAt)
      {
        throw .reason(denial.rawValue)
      }
      return .verified(try body(object.body, signedAt: signedAt), signedAt: signedAt)
    } catch {
      return .unverified(error.reason)
    }
  }

  private static func body(_ body: Data, signedAt: Int64) throws(ResultRefusal) -> NodeMetricsBody {
    let decoded = try strictlyDecoded(body)
    do {
      try decoded.validated(issuedAt: signedAt)
    } catch {
      throw .reason(error.reason)
    }
    return decoded
  }

  // One return per helper: no `let` assigned in a `do` with a pattern `catch`, which a Swift 6.3 optimizer pass
  // crashes on.
  private static func strictlyDecoded(_ body: Data) throws(ResultRefusal) -> NodeMetricsBody {
    do {
      return try StrictJSONBody.decode(NodeMetricsBody.self, from: body)
    } catch {
      throw .reason(error.rawValue)
    }
  }
}
