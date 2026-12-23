import CerebryteAgent
import CerebryteTerminal
import Synchronization

/// Asks the operator at the terminal: hands the call to the app, which draws its card and waits for a key, and
/// returns the answer. A cancelled call is declined.
struct TerminalApprover: Approver {
  let inbox: TuiInbox
  /// Whose key signs each change approved.
  let signer: OperatorIdentity

  func approve(_ request: ApprovalRequest) async -> ApprovalDecision {
    let answer = ApprovalAnswer()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard answer.wait(continuation) else { return }
        // An app that has stopped draws nothing more.
        if !inbox.post(.approval(PendingApproval(request: request, signer: signer, answer: answer))) {
          answer.give(.decline)
        }
      }
    } onCancel: {
      if answer.give(.decline) { inbox.post(.approvalWithdrawn(answer)) }
    }
  }
}

/// The operator's enrolled identity, as whoami names it: what signs a change.
struct OperatorIdentity: Sendable {
  var kind: String
  var deviceID: String
}

/// A call waiting at the app for the operator's answer.
struct PendingApproval: Sendable {
  let request: ApprovalRequest
  let signer: OperatorIdentity
  let answer: ApprovalAnswer
}

/// The answer to one approval, given once: by the operator's key, or as a decline when the call is cancelled or the
/// app stops.
final class ApprovalAnswer: Sendable {
  private enum State {
    case open(CheckedContinuation<ApprovalDecision, Never>?)
    case given(ApprovalDecision)
  }

  private let state = Mutex(State.open(nil))

  var given: ApprovalDecision? {
    state.withLock { state in
      if case .given(let decision) = state { decision } else { nil }
    }
  }

  /// Resumes `continuation` with the answer once there is one. False when it was given already, and so resumed.
  func wait(_ continuation: CheckedContinuation<ApprovalDecision, Never>) -> Bool {
    let given = state.withLock { state -> ApprovalDecision? in
      if case .given(let decision) = state { return decision }
      state = .open(continuation)
      return nil
    }
    guard let given else { return true }
    continuation.resume(returning: given)
    return false
  }

  /// Gives `decision` unless an answer was given already, and says whether it was this one.
  @discardableResult func give(_ decision: ApprovalDecision) -> Bool {
    let waiting = state.withLock { state -> CheckedContinuation<ApprovalDecision, Never>?? in
      guard case .open(let continuation) = state else { return .none }
      state = .given(decision)
      return .some(continuation)
    }
    guard let waiting else { return false }
    waiting?.resume(returning: decision)
    return true
  }
}

/// The approval card and the keys that answer it. The title, labels and choices are the program's own words; what
/// the model asked for appears only in field values, from the request's summary.
enum ApprovalPrompt {
  enum Choice: Equatable {
    case decide(ApprovalDecision)
    case show
  }

  /// Narrower, and the card's values break into too many short rows to read.
  static let minimumWidth = 40
  /// The field rows a card shows, so that long values cannot push its choices off the screen.
  static let maximumFieldRows = 12

  /// The card for `request`, with the program's own fields and as many of the arguments as fit in
  /// ``maximumFieldRows`` at `width`.
  static func card(for request: ApprovalRequest, signer: OperatorIdentity, width: Int) -> ApprovalCard {
    let own = ownFields(of: request, signer: signer).map { oneRow($0, width: width) }
    var rows = own.reduce(0) { $0 + rowCount(of: $1, width: width) }
    let arguments = argumentFields(of: request)
    var shown: [ApprovalField] = []
    for field in arguments {
      let fieldRows = rowCount(of: field, width: width)
      guard rows + fieldRows <= maximumFieldRows else { break }
      shown.append(field)
      rows += fieldRows
    }
    let hidden = arguments.count - shown.count
    let more = hidden > 0 ? ["… \(hidden) more (press s to show the exact request)"] : []
    return ApprovalCard(title: title(of: request), fields: own + shown, choices: more + choices(for: request))
  }

  /// The card with every field, as `s` shows it.
  static func exactRequest(for request: ApprovalRequest, signer: OperatorIdentity) -> ApprovalCard {
    ApprovalCard(
      title: title(of: request), fields: ownFields(of: request, signer: signer) + argumentFields(of: request),
      choices: choices(for: request))
  }

  /// What `character` chooses at the card for `request`, if anything. A tool whose authorization can require the
  /// operator's presence is never approved for the session: a rule must not stand in for the operator.
  static func choice(for character: Character, in request: ApprovalRequest) -> Choice? {
    let sessionAllowed = !request.definition.touchPossible
    return switch character {
    case "y": .decide(.once)
    case "a" where sessionAllowed: .decide(.session(exactArguments: true))
    case "t" where sessionAllowed: .decide(.session(exactArguments: false))
    case "n": .decide(.decline)
    case "s": .show
    default: nil
    }
  }

  /// What the operator is told they chose.
  static func describe(_ decision: ApprovalDecision) -> String {
    switch decision {
    case .once: "approved once"
    case .session(exactArguments: true): "approved for this session, with these arguments"
    case .session(exactArguments: false): "approved for this session, with any arguments"
    case .decline: "declined"
    }
  }

  private static func title(of request: ApprovalRequest) -> String {
    "Approve \(request.definition.name)?"
  }

  /// The tool, and for a change the operation it signs, the job a new one gets, and the identity that signs it.
  /// The job a request names is one of its arguments.
  private static func ownFields(of request: ApprovalRequest, signer: OperatorIdentity) -> [ApprovalField] {
    let tool = ApprovalField(label: "tool", value: request.definition.name)
    guard request.definition.effect == .signedChange else { return [tool] }
    var fields = [tool]
    if let signed = ChangeTools.signedRequests[request.definition.name] {
      fields.append(ApprovalField(label: "operation", value: signed.operation))
      if signed.makesJob { fields.append(ApprovalField(label: "job id", value: "assigned when signed")) }
    }
    let signs = SafeText.printable(signer.kind) + " " + SafeText.printable(signer.deviceID)
    return fields + [ApprovalField(label: "signs as", value: signs)]
  }

  /// `field`, its value cut short and ended in "..." if it takes more than one row: the signer's id is as long as
  /// the roster lets it be, and must not push the arguments out of the card. `s` shows it whole.
  private static func oneRow(_ field: ApprovalField, width: Int) -> ApprovalField {
    var value = field.value
    var shown = field
    while rowCount(of: shown, width: width) > 1, !value.isEmpty {
      value.removeLast()
      // ASCII, which the card shows as itself rather than as an escape.
      shown.value = value + "..."
    }
    return shown
  }

  private static func argumentFields(of request: ApprovalRequest) -> [ApprovalField] {
    request.summary.map { ApprovalField(label: "argument", value: SafeText.printable($0)) }
  }

  private static func choices(for request: ApprovalRequest) -> [String] {
    let session =
      request.definition.touchPossible
      ? []
      : [
        "a  approve for this session, with these arguments",
        "t  approve for this session, with any arguments",
      ]
    return ["y  approve once"] + session + ["n  decline", "s  show the exact request"]
  }

  /// The rows `field` takes in a card `width` columns wide: those of a card of it alone, less the frame and the
  /// one row of an empty title.
  private static func rowCount(of field: ApprovalField, width: Int) -> Int {
    let card = ApprovalCard(title: "", fields: [field], choices: [])
    return Renderer(width: width, color: false).render(.approval(card)).split(separator: "\n").count - 3
  }
}
