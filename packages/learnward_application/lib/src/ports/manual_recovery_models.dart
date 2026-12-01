import 'command_lifecycle_states.dart';
import 'evidence_gc_models.dart';
import 'local_draft_store.dart';
import 'pending_reward_command_store.dart';

/// Explicit parent-authorized reason for abandoning an eligible local draft
/// (`docs/27 §4.2, §4.5, §6.1`).
enum DraftAbandonmentReason {
  /// Ordinary `editableDraft` (`neverDispatched`, `draft`, no frozen snapshot
  /// or server IDs), permitted ONLY when `actorUserId == liveActor.userId` (`Q2`).
  editableDraftByOriginalActor('editable_draft_by_original_actor'),

  /// Confirmed pre-dispatch `LW4B1:TERMINAL_POLICY_DENIAL` with `neverDispatched`
  /// and zero server IDs (`B1-17`).
  preDispatchTerminalPolicyDenial('pre_dispatch_terminal_policy_denial'),

  /// Local cache cleanup for an already `confirmedCommitted` draft with
  /// non-empty `serverAssessmentId` (server record & remote Storage untouched).
  confirmedSubmittedLocalCache('confirmed_submitted_local_cache');

  const DraftAbandonmentReason(this.wireValue);
  final String wireValue;
}

/// GC admission disposition returned from [LocalDraftStore.abandonDraftAtomicallyWithGc].
enum EvidenceGcDisposition {
  noEvidence,
  ticketsMinted,
  preservedReferenced,
  preservedConservative,
  deferredCapacityBlocked,
  partialTicketsAndDeferredCapacityBlocked,
}

/// Atomic SQLite abandonment status returned by store-level abandonment methods.
enum AbandonmentStatus {
  abandoned,
  notFound,
  blockedFamilyMismatch,
  blockedActorMismatch,
  blockedIneligibleState,
  concurrencyConflict,
  abortedPreCommitGuard,
}

/// Outcome of [LocalDraftStore.abandonDraftAtomicallyWithGc].
final class DraftAbandonmentOutcome {
  const DraftAbandonmentOutcome({
    required this.status,
    required this.localDraftId,
    this.mintedTicketIds = const [],
    this.gcDisposition = EvidenceGcDisposition.noEvidence,
    this.deferredCapacityBlockedCount = 0,
    this.auditId,
    this.reason,
    this.currentDraft,
  });

  final AbandonmentStatus status;
  final String localDraftId;
  final List<String> mintedTicketIds;
  final EvidenceGcDisposition gcDisposition;
  final int deferredCapacityBlockedCount;
  final String? auditId;
  final String? reason;
  final LocalAssessmentDraft? currentDraft;

  bool get isAbandoned => status == AbandonmentStatus.abandoned;

  @override
  String toString() =>
      'DraftAbandonmentOutcome(status: $status, draftId: $localDraftId, tickets: ${mintedTicketIds.length}, gc: $gcDisposition, deferredCap: $deferredCapacityBlockedCount, reason: $reason)';
}

/// Outcome of [PendingRewardCommandStore.abandonCommandAtomically].
final class CommandAbandonmentOutcome {
  const CommandAbandonmentOutcome({
    required this.status,
    required this.commandId,
    this.auditId,
    this.reason,
    this.currentCommand,
  });

  final AbandonmentStatus status;
  final String commandId;
  final String? auditId;
  final String? reason;
  final PendingRewardCommand? currentCommand;

  bool get isAbandoned => status == AbandonmentStatus.abandoned;

  @override
  String toString() =>
      'CommandAbandonmentOutcome(status: $status, commandId: $commandId, reason: $reason)';
}

/// Execution outcome for SQLite-verified ticketed physical evidence GC
/// (`docs/27 §5.3, §6.4`, `C1-I14`, `R44-02`, `R44-05`, `R46-01`, `R46-02`).
enum EvidenceGcExecutionStatus {
  deleted,
  alreadyAbsent,
  preservedReferenced,
  preservedConservative,
  deferredCapacityBlocked,
  deferredScopeInvalidated,
  rejectedMissingOrInvalidTicket,
  rejectedTicketPathMismatch,
  rejectedOutOfBounds,
  alreadyClaimedByConcurrentWorker,
  deletionFailed,
}

/// Typed result from executing a single SQLite-backed `EvidenceGcTicketV1`.
final class EvidenceGcExecutionResult {
  const EvidenceGcExecutionResult({
    required this.status,
    required this.ticketId,
    this.filePath,
    this.retired = false,
    this.referenceCount = 0,
    this.reason,
  });

  final EvidenceGcExecutionStatus status;
  final String ticketId;
  final String? filePath;
  final bool retired;
  final int referenceCount;
  final String? reason;

  bool get isUnlinkedOrAbsent =>
      status == EvidenceGcExecutionStatus.deleted ||
      status == EvidenceGcExecutionStatus.alreadyAbsent;

  @override
  String toString() =>
      'EvidenceGcExecutionResult(status: $status, ticketId: $ticketId, retired: $retired, refs: $referenceCount, reason: $reason)';
}

/// Auditable authorization & scope gate outcome for physical GC sweeps (`R46-02`).
enum GcSweepGateStatus {
  executed,
  blockedNotVerifiedParentMode,
  blockedOfflineOrUnverified,
  blockedMembershipRevoked,
  blockedScopeInvalidated,
  abortedMidSweepScopeInvalidated,
  blockedCorruptLedger,
}

/// Aggregate result of sweeping pending GC tickets from `pending_evidence_gc_v1`.
final class GcSweepSummary {
  const GcSweepSummary({
    required this.results,
    this.gateStatus = GcSweepGateStatus.executed,
    this.authorizedFamilyId,
    this.authorizedActorUserId,
    this.ticketsProcessed = 0,
    this.deletedCount = 0,
    this.alreadyAbsentCount = 0,
    this.deferredCapacityBlockedCount = 0,
    this.deferredScopeInvalidatedCount = 0,
    this.skippedScopeMismatchCount = 0,
    this.alreadyClaimedByConcurrentWorkerCount = 0,
    this.preservedConservativeCount = 0,
    this.failedCount = 0,
    this.reason,
  });

  static const GcSweepSummary empty = GcSweepSummary(results: []);

  final List<EvidenceGcExecutionResult> results;
  final GcSweepGateStatus gateStatus;
  final String? authorizedFamilyId;
  final String? authorizedActorUserId;
  final int ticketsProcessed;
  final int deletedCount;
  final int alreadyAbsentCount;
  final int deferredCapacityBlockedCount;
  final int deferredScopeInvalidatedCount;
  final int skippedScopeMismatchCount;
  final int alreadyClaimedByConcurrentWorkerCount;
  final int preservedConservativeCount;
  final int failedCount;
  final String? reason;
}

/// Immutable scope token captured synchronously from `SessionLifecycleController`
/// and revalidated across export/share boundaries (`C1-I09`, `C1-I19`, `R44-03`).
final class ExportScopeToken {
  const ExportScopeToken({
    required this.actorUserId,
    required this.sessionGeneration,
    required this.verifiedFamilyId,
    required this.containmentEpoch,
    required this.sessionScopeEpoch,
    required this.exportCacheEpoch,
    required this.capturedAtUtc,
  });

  final String actorUserId;
  final String sessionGeneration;
  final String verifiedFamilyId;
  final int containmentEpoch;
  final int sessionScopeEpoch;
  final int exportCacheEpoch;
  final DateTime capturedAtUtc;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ExportScopeToken &&
          actorUserId == other.actorUserId &&
          sessionGeneration == other.sessionGeneration &&
          verifiedFamilyId == other.verifiedFamilyId &&
          containmentEpoch == other.containmentEpoch &&
          sessionScopeEpoch == other.sessionScopeEpoch &&
          exportCacheEpoch == other.exportCacheEpoch &&
          capturedAtUtc.isAtSameMomentAs(other.capturedAtUtc);

  @override
  int get hashCode => Object.hash(
    actorUserId,
    sessionGeneration,
    verifiedFamilyId,
    containmentEpoch,
    sessionScopeEpoch,
    exportCacheEpoch,
    capturedAtUtc.toUtc().millisecondsSinceEpoch,
  );
}

/// End-to-end outcome returned by [ManualRecoveryArbiterPort].
enum ManualAbandonmentStatus {
  completed,
  committedDeferredOnScopeChange,
  abortedBarrier1,
  blockedNotVerifiedParentMode,
  blockedOfflineOrUnverified,
  blockedMembershipRevoked,
  blockedFamilyMismatch,
  blockedActorMismatch,
  blockedIneligibleState,
  concurrencyConflict,
  notFound,
}

/// Result returned by production arbiter abandonment methods (`docs/27 §6.5`).
final class ManualAbandonmentResult {
  const ManualAbandonmentResult({
    required this.status,
    this.draftOutcome,
    this.commandOutcome,
    this.gcResults = const [],
    this.reason,
  });

  final ManualAbandonmentStatus status;
  final DraftAbandonmentOutcome? draftOutcome;
  final CommandAbandonmentOutcome? commandOutcome;
  final List<EvidenceGcExecutionResult> gcResults;
  final String? reason;

  int get deferredCapacityBlockedCount {
    final fromOutcome = draftOutcome?.deferredCapacityBlockedCount ?? 0;
    final fromGc = gcResults
        .where(
          (r) => r.status == EvidenceGcExecutionStatus.deferredCapacityBlocked,
        )
        .length;
    return fromOutcome + fromGc;
  }

  bool get isCommitted =>
      status == ManualAbandonmentStatus.completed ||
      status == ManualAbandonmentStatus.committedDeferredOnScopeChange;

  @override
  String toString() =>
      'ManualAbandonmentResult(status: $status, gcCount: ${gcResults.length}, reason: $reason)';
}

/// Production arbiter port implemented directly by `SessionLifecycleController`
/// using its internal `_arbiter` (zero `runSerializedForTest()` in production!)
/// (`C1-I04`, `C1-I12`, `C1-I19`, `R44-02`, `R44-03`).
abstract interface class ManualRecoveryArbiterPort {
  Future<ManualAbandonmentResult> submitManualDraftAbandonment({
    required String localDraftId,
    required String targetFamilyId,
    required LocalAssessmentDraft expectedDraft,
    required DraftAbandonmentReason reason,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  });

  Future<ManualAbandonmentResult> submitManualCommandAbandonment({
    required String commandId,
    required String targetFamilyId,
    required PendingRewardCommand expectedCommand,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  });

  Future<GcSweepSummary> runPendingEvidenceGcSweep({
    Future<void> Function(EvidenceGcTicketV1 ticket)? onBeforeTicketForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)? onPreUnlinkForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)?
    onAfterUnlinkBeforeFinalizeForTest,
  });

  ExportScopeToken? captureVerifiedExportScope();

  bool isExportScopeStillValid(ExportScopeToken token);
}

// -----------------------------------------------------------------------------
// SHARED PURE ELIGIBILITY & FULL-COLUMN CAS EVALUATORS (`docs/27 §4, §6.1, §6.2`)
// -----------------------------------------------------------------------------

bool _timestampsEqual(
  DateTime? a,
  DateTime? b, {
  required bool secondPrecision,
}) {
  if (a == null && b == null) return true;
  if (a == null || b == null) return false;
  final aMs = a.toUtc().millisecondsSinceEpoch;
  final bMs = b.toUtc().millisecondsSinceEpoch;
  if (secondPrecision) {
    final aSec = aMs >= 0 ? aMs ~/ 1000 : (aMs - 999) ~/ 1000;
    final bSec = bMs >= 0 ? bMs ~/ 1000 : (bMs - 999) ~/ 1000;
    return aSec == bSec;
  }
  return aMs == bMs;
}

/// Exact 30-column equality check for [LocalAssessmentDraft] manual abandonment
/// CAS (`C1-I12`, `AUDIT-4C1-03`).
bool draftEqualsFull30Columns(
  LocalAssessmentDraft current,
  LocalAssessmentDraft expected, {
  bool secondPrecisionTimestamps = false,
}) {
  return current.localDraftId == expected.localDraftId &&
      current.familyId == expected.familyId &&
      current.childId == expected.childId &&
      current.createCommandId == expected.createCommandId &&
      current.submitCommandId == expected.submitCommandId &&
      current.evidenceId == expected.evidenceId &&
      current.serverAssessmentId == expected.serverAssessmentId &&
      current.subjectKey == expected.subjectKey &&
      current.subject == expected.subject &&
      current.title == expected.title &&
      current.assessmentType == expected.assessmentType &&
      current.difficulty == expected.difficulty &&
      current.rawScore == expected.rawScore &&
      current.maxScore == expected.maxScore &&
      current.localPhotoPath == expected.localPhotoPath &&
      current.entryContext == expected.entryContext &&
      _timestampsEqual(
        current.occurredAt,
        expected.occurredAt,
        secondPrecision: secondPrecisionTimestamps,
      ) &&
      _timestampsEqual(
        current.updatedAt,
        expected.updatedAt,
        secondPrecision: secondPrecisionTimestamps,
      ) &&
      current.serverEvidenceId == expected.serverEvidenceId &&
      current.sha256Checksum == expected.sha256Checksum &&
      current.localCompressedPhotoPath == expected.localCompressedPhotoPath &&
      current.submissionStatus == expected.submissionStatus &&
      current.retryCount == expected.retryCount &&
      current.dispatchState == expected.dispatchState &&
      current.lastErrorMessage == expected.lastErrorMessage &&
      current.actorUserId == expected.actorUserId &&
      current.actorRole == expected.actorRole &&
      _timestampsEqual(
        current.nextAttemptAt,
        expected.nextAttemptAt,
        secondPrecision: secondPrecisionTimestamps,
      ) &&
      current.leaseToken == expected.leaseToken &&
      _timestampsEqual(
        current.leaseExpiresAt,
        expected.leaseExpiresAt,
        secondPrecision: secondPrecisionTimestamps,
      );
}

/// Evaluates all fail-closed Slice 4C-1 preconditions (`C1-I02`, `C1-I03`,
/// `C1-I10`, `C1-I11`, `C1-I12`, `Q1`, `Q2`) for manual draft abandonment.
///
/// Returns `null` when [current] is strictly eligible and matches [expectedDraft]
/// across all 30 columns; otherwise returns the exact blocking outcome.
DraftAbandonmentOutcome? evaluateDraftManualAbandonmentPreconditions({
  required String localDraftId,
  required String verifiedFamilyId,
  required String authenticatedActorId,
  required LocalAssessmentDraft? current,
  required LocalAssessmentDraft expectedDraft,
  required DraftAbandonmentReason reason,
  required DateTime now,
  bool secondPrecisionTimestamps = false,
}) {
  if (verifiedFamilyId.trim().isEmpty || authenticatedActorId.trim().isEmpty) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      localDraftId: localDraftId,
      reason: 'Abandonment requires non-empty verifiedFamilyId and authenticatedActorId.',
      currentDraft: current,
    );
  }
  if (current == null) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.notFound,
      localDraftId: localDraftId,
      reason: 'Draft not found in local store.',
    );
  }
  if (current.familyId.trim().isEmpty ||
      current.familyId != verifiedFamilyId ||
      expectedDraft.familyId != verifiedFamilyId) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.blockedFamilyMismatch,
      localDraftId: localDraftId,
      reason: 'Draft does not belong to the verified active family.',
      currentDraft: current,
    );
  }

  // Leases (active, expired, or malformed) always block abandonment (C1-I11).
  if (current.hasMalformedLease ||
      current.leaseToken != null ||
      current.leaseExpiresAt != null ||
      current.hasActiveLease(now: now)) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      localDraftId: localDraftId,
      reason: 'Cannot abandon draft while lease metadata is present.',
      currentDraft: current,
    );
  }

  // Legacy unknown & unbound actor provenance are permanently read-only (C1-I03, C1-I10).
  if (current.isLegacyUnknown || current.hasUnboundActor) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      localDraftId: localDraftId,
      reason: 'Legacy unknown and unbound-actor drafts are permanently read-only and cannot be abandoned.',
      currentDraft: current,
    );
  }

  final disposition = current.recoveryDispositionAt(now: now);

  // Q1 / C1-I10: ALL 5 quarantined* dispositions strictly forbid abandonment.
  if (current.isReadOnlyQuarantined ||
      disposition == DraftRecoveryDisposition.quarantinedUnknownOutcome ||
      disposition == DraftRecoveryDisposition.quarantinedConflict ||
      disposition == DraftRecoveryDisposition.quarantinedMissingSnapshot ||
      disposition == DraftRecoveryDisposition.quarantinedCorruptedSnapshot ||
      disposition == DraftRecoveryDisposition.quarantinedLegacyUnknown) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      localDraftId: localDraftId,
      reason: 'Abandon local copy is disabled for all quarantined draft dispositions (Q1).',
      currentDraft: current,
    );
  }

  // Active, retry-scheduled, verification-pending, and waiting-original-actor
  // drafts strictly forbid abandonment (C1-I10, C1-I11).
  if (disposition == DraftRecoveryDisposition.inProgressSameSession ||
      disposition == DraftRecoveryDisposition.retryScheduled ||
      disposition == DraftRecoveryDisposition.verificationPending ||
      disposition == DraftRecoveryDisposition.waitingOriginalActor) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      localDraftId: localDraftId,
      reason:
          'Draft disposition ${disposition.name} is ineligible for abandonment.',
      currentDraft: current,
    );
  }

  // Verify the exact eligible subclass & match against requested reason.
  switch (disposition) {
    case DraftRecoveryDisposition.editableDraft:
      if (reason != DraftAbandonmentReason.editableDraftByOriginalActor) {
        return DraftAbandonmentOutcome(
          status: AbandonmentStatus.blockedIneligibleState,
          localDraftId: localDraftId,
          reason:
              'Abandonment reason ${reason.wireValue} does not match editableDraft disposition.',
          currentDraft: current,
        );
      }
      if (current.dispatchState != CommandDispatchState.neverDispatched ||
          current.submissionStatus != DraftSubmissionStatus.draft ||
          current.hasRecoveryMarker ||
          (current.serverAssessmentId != null &&
              current.serverAssessmentId!.isNotEmpty) ||
          (current.serverEvidenceId != null &&
              current.serverEvidenceId!.isNotEmpty) ||
          (current.localCompressedPhotoPath != null &&
              current.localCompressedPhotoPath!.isNotEmpty) ||
          (current.sha256Checksum != null &&
              current.sha256Checksum!.isNotEmpty)) {
        return DraftAbandonmentOutcome(
          status: AbandonmentStatus.blockedIneligibleState,
          localDraftId: localDraftId,
          reason: 'Editable draft carries dispatched, frozen-snapshot, or server-linked metadata.',
          currentDraft: current,
        );
      }
      // Q2 / C1-I11: Exact original-actor ownership required for editable drafts.
      if (current.actorUserId != authenticatedActorId) {
        return DraftAbandonmentOutcome(
          status: AbandonmentStatus.blockedActorMismatch,
          localDraftId: localDraftId,
          reason: 'Abandoning an editable draft requires the exact original actor (Q2).',
          currentDraft: current,
        );
      }

    case DraftRecoveryDisposition.terminalPolicyDenial:
      if (reason != DraftAbandonmentReason.preDispatchTerminalPolicyDenial) {
        return DraftAbandonmentOutcome(
          status: AbandonmentStatus.blockedIneligibleState,
          localDraftId: localDraftId,
          reason:
              'Abandonment reason ${reason.wireValue} does not match terminalPolicyDenial disposition.',
          currentDraft: current,
        );
      }
      if (current.recoveryCode != DraftRecoveryCode.terminalPolicyDenial ||
          current.dispatchState != CommandDispatchState.neverDispatched ||
          (current.serverAssessmentId != null &&
              current.serverAssessmentId!.isNotEmpty) ||
          (current.serverEvidenceId != null &&
              current.serverEvidenceId!.isNotEmpty)) {
        return DraftAbandonmentOutcome(
          status: AbandonmentStatus.blockedIneligibleState,
          localDraftId: localDraftId,
          reason: 'Terminal policy denial draft is not strictly pre-dispatch with zero server IDs.',
          currentDraft: current,
        );
      }

    case DraftRecoveryDisposition.confirmedSubmitted:
      if (reason != DraftAbandonmentReason.confirmedSubmittedLocalCache) {
        return DraftAbandonmentOutcome(
          status: AbandonmentStatus.blockedIneligibleState,
          localDraftId: localDraftId,
          reason:
              'Abandonment reason ${reason.wireValue} does not match confirmedSubmitted disposition.',
          currentDraft: current,
        );
      }
      if (current.dispatchState != CommandDispatchState.confirmedCommitted ||
          current.serverAssessmentId == null ||
          current.serverAssessmentId!.trim().isEmpty) {
        return DraftAbandonmentOutcome(
          status: AbandonmentStatus.blockedIneligibleState,
          localDraftId: localDraftId,
          reason: 'Confirmed submitted draft must be confirmedCommitted with non-empty serverAssessmentId.',
          currentDraft: current,
        );
      }

    case DraftRecoveryDisposition.inProgressSameSession:
    case DraftRecoveryDisposition.retryScheduled:
    case DraftRecoveryDisposition.verificationPending:
    case DraftRecoveryDisposition.waitingOriginalActor:
    case DraftRecoveryDisposition.quarantinedUnknownOutcome:
    case DraftRecoveryDisposition.quarantinedMissingSnapshot:
    case DraftRecoveryDisposition.quarantinedCorruptedSnapshot:
    case DraftRecoveryDisposition.quarantinedConflict:
    case DraftRecoveryDisposition.quarantinedLegacyUnknown:
      return DraftAbandonmentOutcome(
        status: AbandonmentStatus.blockedIneligibleState,
        localDraftId: localDraftId,
        reason: 'Draft disposition ${disposition.name} cannot be abandoned.',
        currentDraft: current,
      );
  }

  // Full 30-column CAS check (C1-I12).
  if (!draftEqualsFull30Columns(
    current,
    expectedDraft,
    secondPrecisionTimestamps: secondPrecisionTimestamps,
  )) {
    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.concurrencyConflict,
      localDraftId: localDraftId,
      reason: 'Draft changed concurrently before abandonment could commit.',
      currentDraft: current,
    );
  }

  return null;
}

/// Exact 19-column equality check for [PendingRewardCommand] manual abandonment
/// CAS (`C1-I12`, `AUDIT-4C1-02`).
bool commandEqualsFull19Columns(
  PendingRewardCommand current,
  PendingRewardCommand expected, {
  bool secondPrecisionTimestamps = false,
}) {
  final idMatches = expected.id == null || current.id == expected.id;
  return idMatches &&
      current.operation == expected.operation &&
      current.commandId == expected.commandId &&
      current.familyId == expected.familyId &&
      current.childId == expected.childId &&
      current.rewardId == expected.rewardId &&
      current.redemptionId == expected.redemptionId &&
      current.cancellationReason == expected.cancellationReason &&
      _timestampsEqual(
        current.createdAt,
        expected.createdAt,
        secondPrecision: secondPrecisionTimestamps,
      ) &&
      current.actorUserId == expected.actorUserId &&
      current.actorRole == expected.actorRole &&
      current.schemaVersion == expected.schemaVersion &&
      current.recoveryState == expected.recoveryState &&
      current.dispatchState == expected.dispatchState &&
      current.retryCount == expected.retryCount &&
      _timestampsEqual(
        current.nextAttemptAt,
        expected.nextAttemptAt,
        secondPrecision: secondPrecisionTimestamps,
      ) &&
      current.lastErrorMessage == expected.lastErrorMessage &&
      current.leaseToken == expected.leaseToken &&
      _timestampsEqual(
        current.leaseExpiresAt,
        expected.leaseExpiresAt,
        secondPrecision: secondPrecisionTimestamps,
      );
}

/// Evaluates all fail-closed Slice 4C-1 preconditions (`C1-I02`, `C1-I03`,
/// `C1-I10`, `C1-I11`, `C1-I12`) for manual reward command abandonment.
///
/// Returns `null` when [current] is strictly eligible and matches
/// [expectedCommand] across all 19 columns.
CommandAbandonmentOutcome? evaluateCommandManualAbandonmentPreconditions({
  required String commandId,
  required String verifiedFamilyId,
  required String authenticatedActorId,
  required PendingRewardCommand? current,
  required PendingRewardCommand expectedCommand,
  bool secondPrecisionTimestamps = false,
}) {
  if (verifiedFamilyId.trim().isEmpty || authenticatedActorId.trim().isEmpty) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      commandId: commandId,
      reason: 'Abandonment requires non-empty verifiedFamilyId and authenticatedActorId.',
      currentCommand: current,
    );
  }
  if (current == null) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.notFound,
      commandId: commandId,
      reason: 'Pending reward command not found in local store.',
    );
  }
  if (current.familyId.trim().isEmpty ||
      current.familyId != verifiedFamilyId ||
      expectedCommand.familyId != verifiedFamilyId) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.blockedFamilyMismatch,
      commandId: commandId,
      reason: 'Pending reward command does not belong to the verified family.',
      currentCommand: current,
    );
  }
  if (current.leaseToken != null || current.leaseExpiresAt != null) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      commandId: commandId,
      reason: 'Cannot abandon command while lease metadata is present.',
      currentCommand: current,
    );
  }
  if (current.dispatchState == CommandDispatchState.unknownLegacy ||
      current.actorUserId == null ||
      current.actorUserId!.trim().isEmpty) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      commandId: commandId,
      reason: 'Legacy unknown and unbound-actor commands are permanently read-only.',
      currentCommand: current,
    );
  }
  if (current.recoveryState == CommandRecoveryState.quarantinedUnknownOutcome ||
      current.recoveryState == CommandRecoveryState.pendingOriginalActor) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      commandId: commandId,
      reason: 'Quarantined and pending-original-actor commands cannot be abandoned.',
      currentCommand: current,
    );
  }

  final isConfirmedPreDispatchFailure =
      current.recoveryState == CommandRecoveryState.terminalError &&
      current.dispatchState == CommandDispatchState.neverDispatched;
  final isConfirmedCommittedCleanup =
      current.recoveryState == CommandRecoveryState.active &&
      current.dispatchState == CommandDispatchState.confirmedCommitted;

  if (!isConfirmedPreDispatchFailure && !isConfirmedCommittedCleanup) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.blockedIneligibleState,
      commandId: commandId,
      reason: 'Only pre-dispatch terminalError or active confirmedCommitted commands may be abandoned.',
      currentCommand: current,
    );
  }

  if (!commandEqualsFull19Columns(
    current,
    expectedCommand,
    secondPrecisionTimestamps: secondPrecisionTimestamps,
  )) {
    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.concurrencyConflict,
      commandId: commandId,
      reason: 'Command changed concurrently before abandonment could commit.',
      currentCommand: current,
    );
  }

  return null;
}
