import CerebryteCore
import CerebryteEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession

// Every refusal the coordinator can give, and a model gateway's refusals of a model request, one value of each case,
// for the tests that hold the metric labels to their sources. Each list has an exhaustive switch beside it,
// `caseName`, so a new case stops the build until the switch names it. Nothing checks that the list holds it: add it
// to the list by hand, beside its name.

let everyRosterRejection: [RosterRejection] = [
  .object(.expired), .notBasedOnCurrentRoster, .signersNotAuthorized, .trustModeMismatch, .genesisNotAnchored,
  .anchorMismatch, .anchorNotActive, .malformedBody, .duplicateMemberName, .nonASCIIMemberName,
  .nonIntegerNumber, .unknownField, .integerOutOfRange, .headerMismatch, .epochRegressed, .invalidGenesis,
  .versionNotIncreasing, .chainBroken, .issuedBeforePredecessor, .unsupportedMinimumSuite,
  .invalidEngineVersion, .engineTooOld(minimum: "2.0.0", engine: "1.0.0"), .invalidName, .duplicateName,
  .unknownRole, .unknownTier, .invalidPattern, .emptyScopeList, .invalidScope,
  .scopeNotAllowed, .conditionNotAllowed, .invalidBuiltinRole, .malformedKey, .duplicateKey,
  .invalidVaultNode, .consoleOnlyPermissionBoundRemotely, .nodeOnlyPermissionBoundToNonNode,
  .deviceOnlyPermissionBoundToNonDevice, .routeAndServeShared, .vaultNodeServes, .missingCapacityCaps,
  .invalidCapacityCaps, .invalidSchedulingBounds, .invalidRelay, .invalidRelayUse,
  .noActiveVaultNode,
  .noActiveConsole, .reservedName,
]

let everyCheckpointRejection: [RosterCheckpointRejection] = [
  .object(.expired), .trustModeMismatch, .signersNotAuthorized, .body(.malformedBody), .invalidRosterHash,
  .rosterNotCurrent, .rosterMismatch,
]

let everyRelayAdmissionRejection: [RelayAdmissionRejection] = [
  .object(.expired), .trustModeMismatch, .noRelay, .signersNotAuthorized, .bodyTooLarge,
  .body(.malformedBody), .tooManyIdentities, .invalidName, .duplicateName, .identitiesNotSorted,
  .malformedKey, .invalidRelayUse, .rosterNotCurrent, .rosterMismatch, .admissionMismatch, .admissionConflict,
  .staleAdmission,
]

let everyGatewaySignInRejection: [GatewaySignInRejection] = [
  .object(.expired), .signersNotAuthorized, .bodyTooLarge, .body(.malformedBody), .invalidBody,
  .wrongIdentityKind, .vaultNodeServes, .permissionDenied(.permissionNotGranted),
]

let everyClockResetRejection: [ClockResetRejection] = [
  .object(.expired), .trustModeMismatch, .signersNotAuthorized, .body(.malformedBody), .invalidBody,
]

let everyPrekeyRejection: [PrekeyRejection] = [
  .object(.expired), .signersNotAuthorized, .body(.malformedBody), .invalidPublicKey,
]

let everyAuthorityRejection: [AuthorityRejection] = [
  .authorityKeyMismatch, .object(.expired), .signersNotAuthorized, .body(.malformedBody), .invalidPublicKey,
  .invalidConsole,
]

let everyEnrollmentRequestRejection: [EnrollmentRequestRejection] = [
  .invalidRequest, .box(.invalidSealedPayload), .tokenMismatch, .requestMismatch, .grantMismatch, .invalidKey,
  .invalidProof,
]

let everyPayloadSealRejection: [PayloadSealRejection] = [.notSealed, .box(.invalidSealedPayload)]

let everyModelRequestRejection: [ModelRequestRejection] = [
  .bodyTooLarge, .object(.expired), .body(.malformedBody), .invalidBody,
  .requestDigestMismatch,
  .signerNotPeer, .maxCostExceeded(reservation: 1),
]

let everySessionRejection: [SessionRejection] = [
  .object(.expired), .signersNotAuthorized, .body(.malformedBody), .responderMismatch, .responderNotRouting,
  .responderNotServing, .initiatorMismatch, .suiteMismatch, .transcriptMismatch, .invalidPublicKey,
  .invalidEncapsulation,
  .frame(.malformed), .pendingEnded, .keyGenerationFailed, .signingFailed, .sealingFailed,
]

let everyQueueRejection: [QueueRejection] = [
  .object(.expired), .body(.malformedBody), .invalidBody("x"), .pathBodyMismatch, .bandNotAllowed,
  .quotaExceeded, .wrongIdentityKind, .permissionDenied(.permissionNotGranted), .overCapacity,
  .rosterCapExceeded, .notOwn, .notFound, .conflictingResubmission, .alreadyTerminal, .staleAttempt,
  .offerExpired, .jobExpired, .outcomeNotAllowed, .heartbeatRequired, .staleHeartbeat, .signedBeforeReset,
  .staleReport, .rosterUnavailable,
  .storeUnavailable, .invalidQuery("x"), .settingNotTunable("x"), .tuningOutOfBounds("x"),
  .invalidTuning("x"),
  .tuningChainBroken, .rosterChanged(checked: 1, current: 2), .roster(.chainBroken),
  .rosterOutOfOrder(basedOn: 1, current: 2), .checkpoint(.rosterMismatch), .relayAdmission(.staleAdmission),
  .prekey(.invalidPublicKey),
  .sealedPayload(.notSealed), .signersNotAuthorized, .enrollmentPrekey(.invalidConsole),
  .enrollmentRequest(.invalidProof), .tokenNotOpen, .tokenUsed, .clockReset(.invalidBody),
  .resetPredatesCoordinatorReset, .rateLimited(retryAfterSeconds: 1), .verificationBusy,
  .clockOffsetExceeded(
    ClockOffsetFigures(
      ClockOffsetReading(lowestMicroseconds: 6_000_000, highestMicroseconds: nil), estimate: nil,
      limits: ClockOffsetLimitSettings.defaults.limits(vaultNode: false))),
]

/// A name for each case of each list's enum, from a switch with no default.
func caseName(_ value: QueueRejection) -> String {
  switch value {
  case .object: "object"
  case .body: "body"
  case .invalidBody: "invalidBody"
  case .pathBodyMismatch: "pathBodyMismatch"
  case .bandNotAllowed: "bandNotAllowed"
  case .quotaExceeded: "quotaExceeded"
  case .wrongIdentityKind: "wrongIdentityKind"
  case .permissionDenied: "permissionDenied"
  case .overCapacity: "overCapacity"
  case .rosterCapExceeded: "rosterCapExceeded"
  case .notOwn: "notOwn"
  case .notFound: "notFound"
  case .conflictingResubmission: "conflictingResubmission"
  case .alreadyTerminal: "alreadyTerminal"
  case .staleAttempt: "staleAttempt"
  case .offerExpired: "offerExpired"
  case .jobExpired: "jobExpired"
  case .outcomeNotAllowed: "outcomeNotAllowed"
  case .heartbeatRequired: "heartbeatRequired"
  case .clockOffsetExceeded: "clockOffsetExceeded"
  case .staleHeartbeat: "staleHeartbeat"
  case .signedBeforeReset: "signedBeforeReset"
  case .staleReport: "staleReport"
  case .rosterUnavailable: "rosterUnavailable"
  case .storeUnavailable: "storeUnavailable"
  case .invalidQuery: "invalidQuery"
  case .settingNotTunable: "settingNotTunable"
  case .tuningOutOfBounds: "tuningOutOfBounds"
  case .invalidTuning: "invalidTuning"
  case .tuningChainBroken: "tuningChainBroken"
  case .rosterChanged: "rosterChanged"
  case .roster: "roster"
  case .rosterOutOfOrder: "rosterOutOfOrder"
  case .checkpoint: "checkpoint"
  case .relayAdmission: "relayAdmission"
  case .prekey: "prekey"
  case .sealedPayload: "sealedPayload"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .enrollmentPrekey: "enrollmentPrekey"
  case .enrollmentRequest: "enrollmentRequest"
  case .tokenNotOpen: "tokenNotOpen"
  case .tokenUsed: "tokenUsed"
  case .clockReset: "clockReset"
  case .resetPredatesCoordinatorReset: "resetPredatesCoordinatorReset"
  case .rateLimited: "rateLimited"
  case .verificationBusy: "verificationBusy"
  }
}

func caseName(_ value: RosterRejection) -> String {
  switch value {
  case .object: "object"
  case .notBasedOnCurrentRoster: "notBasedOnCurrentRoster"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .trustModeMismatch: "trustModeMismatch"
  case .genesisNotAnchored: "genesisNotAnchored"
  case .anchorMismatch: "anchorMismatch"
  case .anchorNotActive: "anchorNotActive"
  case .malformedBody: "malformedBody"
  case .duplicateMemberName: "duplicateMemberName"
  case .nonASCIIMemberName: "nonASCIIMemberName"
  case .nonIntegerNumber: "nonIntegerNumber"
  case .unknownField: "unknownField"
  case .integerOutOfRange: "integerOutOfRange"
  case .headerMismatch: "headerMismatch"
  case .epochRegressed: "epochRegressed"
  case .invalidGenesis: "invalidGenesis"
  case .versionNotIncreasing: "versionNotIncreasing"
  case .chainBroken: "chainBroken"
  case .issuedBeforePredecessor: "issuedBeforePredecessor"
  case .unsupportedMinimumSuite: "unsupportedMinimumSuite"
  case .invalidEngineVersion: "invalidEngineVersion"
  case .engineTooOld: "engineTooOld"
  case .invalidName: "invalidName"
  case .duplicateName: "duplicateName"
  case .unknownRole: "unknownRole"
  case .unknownTier: "unknownTier"
  case .invalidPattern: "invalidPattern"
  case .emptyScopeList: "emptyScopeList"
  case .invalidScope: "invalidScope"
  case .scopeNotAllowed: "scopeNotAllowed"
  case .conditionNotAllowed: "conditionNotAllowed"
  case .invalidBuiltinRole: "invalidBuiltinRole"
  case .malformedKey: "malformedKey"
  case .duplicateKey: "duplicateKey"
  case .invalidVaultNode: "invalidVaultNode"
  case .consoleOnlyPermissionBoundRemotely: "consoleOnlyPermissionBoundRemotely"
  case .nodeOnlyPermissionBoundToNonNode: "nodeOnlyPermissionBoundToNonNode"
  case .deviceOnlyPermissionBoundToNonDevice: "deviceOnlyPermissionBoundToNonDevice"
  case .routeAndServeShared: "routeAndServeShared"
  case .vaultNodeServes: "vaultNodeServes"
  case .missingCapacityCaps: "missingCapacityCaps"
  case .invalidCapacityCaps: "invalidCapacityCaps"
  case .invalidSchedulingBounds: "invalidSchedulingBounds"
  case .invalidRelay: "invalidRelay"
  case .invalidRelayUse: "invalidRelayUse"
  case .noActiveVaultNode: "noActiveVaultNode"
  case .noActiveConsole: "noActiveConsole"
  case .reservedName: "reservedName"
  }
}

func caseName(_ value: RosterCheckpointRejection) -> String {
  switch value {
  case .object: "object"
  case .trustModeMismatch: "trustModeMismatch"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .body: "body"
  case .invalidRosterHash: "invalidRosterHash"
  case .rosterNotCurrent: "rosterNotCurrent"
  case .rosterMismatch: "rosterMismatch"
  }
}

func caseName(_ value: RelayAdmissionRejection) -> String {
  switch value {
  case .object: "object"
  case .trustModeMismatch: "trustModeMismatch"
  case .noRelay: "noRelay"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .bodyTooLarge: "bodyTooLarge"
  case .body: "body"
  case .tooManyIdentities: "tooManyIdentities"
  case .invalidName: "invalidName"
  case .duplicateName: "duplicateName"
  case .identitiesNotSorted: "identitiesNotSorted"
  case .malformedKey: "malformedKey"
  case .invalidRelayUse: "invalidRelayUse"
  case .rosterNotCurrent: "rosterNotCurrent"
  case .rosterMismatch: "rosterMismatch"
  case .admissionMismatch: "admissionMismatch"
  case .admissionConflict: "admissionConflict"
  case .staleAdmission: "staleAdmission"
  }
}

func caseName(_ value: ClockResetRejection) -> String {
  switch value {
  case .object: "object"
  case .trustModeMismatch: "trustModeMismatch"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .body: "body"
  case .invalidBody: "invalidBody"
  }
}

func caseName(_ value: PrekeyRejection) -> String {
  switch value {
  case .object: "object"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .body: "body"
  case .invalidPublicKey: "invalidPublicKey"
  }
}

func caseName(_ value: AuthorityRejection) -> String {
  switch value {
  case .authorityKeyMismatch: "authorityKeyMismatch"
  case .object: "object"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .body: "body"
  case .invalidPublicKey: "invalidPublicKey"
  case .invalidConsole: "invalidConsole"
  }
}

func caseName(_ value: EnrollmentRequestRejection) -> String {
  switch value {
  case .invalidRequest: "invalidRequest"
  case .box: "box"
  case .tokenMismatch: "tokenMismatch"
  case .requestMismatch: "requestMismatch"
  case .grantMismatch: "grantMismatch"
  case .invalidKey: "invalidKey"
  case .invalidProof: "invalidProof"
  }
}

func caseName(_ value: PayloadSealRejection) -> String {
  switch value {
  case .notSealed: "notSealed"
  case .box: "box"
  }
}

func caseName(_ value: SessionRejection) -> String {
  switch value {
  case .object: "object"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .body: "body"
  case .responderMismatch: "responderMismatch"
  case .responderNotRouting: "responderNotRouting"
  case .responderNotServing: "responderNotServing"
  case .initiatorMismatch: "initiatorMismatch"
  case .suiteMismatch: "suiteMismatch"
  case .transcriptMismatch: "transcriptMismatch"
  case .invalidPublicKey: "invalidPublicKey"
  case .invalidEncapsulation: "invalidEncapsulation"
  case .frame: "frame"
  case .pendingEnded: "pendingEnded"
  case .keyGenerationFailed: "keyGenerationFailed"
  case .signingFailed: "signingFailed"
  case .sealingFailed: "sealingFailed"
  }
}

func caseName(_ value: GatewaySignInRejection) -> String {
  switch value {
  case .object: "object"
  case .signersNotAuthorized: "signersNotAuthorized"
  case .bodyTooLarge: "bodyTooLarge"
  case .body: "body"
  case .invalidBody: "invalidBody"
  case .wrongIdentityKind: "wrongIdentityKind"
  case .vaultNodeServes: "vaultNodeServes"
  case .permissionDenied: "permissionDenied"
  }
}

func caseName(_ value: ModelRequestRejection) -> String {
  switch value {
  case .bodyTooLarge: "bodyTooLarge"
  case .object: "object"
  case .body: "body"
  case .invalidBody: "invalidBody"
  case .requestDigestMismatch: "requestDigestMismatch"
  case .signerNotPeer: "signerNotPeer"
  case .maxCostExceeded: "maxCostExceeded"
  }
}
