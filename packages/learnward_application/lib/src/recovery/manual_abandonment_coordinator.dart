import '../ports/clock.dart';
import '../ports/evidence_gc_models.dart';
import '../ports/local_draft_store.dart';
import '../ports/manual_recovery_inspection_models.dart';
import '../ports/manual_recovery_models.dart';
import '../ports/pending_reward_command_store.dart';

/// Production coordination facade for manual recovery actions
/// (`docs/27 §5.1, §5.3, §6.5`, `C1-I04`, `C1-I05`, `C1-I10`–`C1-I14`).
///
/// - `Keep quarantined`: strictly non-destructive, zero SQLite writes, zero
///   file mutations, zero remote RPCs (`C1-08`, `C1-09`).
/// - `Abandon local copy` & pending GC sweeps: delegates EXCLUSIVELY through
///   WP1's production [ManualRecoveryArbiterPort] (`SessionLifecycleController`),
///   introducing ZERO alternative arbiters and ZERO unguarded delete paths.
final class ManualAbandonmentCoordinator {
  const ManualAbandonmentCoordinator({
    required this.arbiterPort,
    this.clock = const SystemClock(),
  });

  final ManualRecoveryArbiterPort arbiterPort;
  final Clock clock;

  /// Explicitly acknowledges keeping a draft quarantined (`C1-08`).
  ///
  /// Strictly idempotent and non-destructive: mutates 0 SQLite rows, 0 files,
  /// and fires 0 remote RPCs.
  KeepQuarantinedResult keepDraftQuarantined(LocalAssessmentDraft draft) {
    return KeepQuarantinedResult(
      itemId: draft.localDraftId,
      itemKind: 'local_assessment_draft',
      familyId: draft.familyId,
      recordedAtUtc: clock.now().toUtc(),
    );
  }

  /// Explicitly acknowledges keeping a pending reward command quarantined (`C1-08`).
  ///
  /// Strictly idempotent and non-destructive: mutates 0 SQLite rows, 0 files,
  /// and fires 0 remote RPCs.
  KeepQuarantinedResult keepCommandQuarantined(PendingRewardCommand command) {
    return KeepQuarantinedResult(
      itemId: command.commandId,
      itemKind: 'pending_reward_command',
      familyId: command.familyId,
      recordedAtUtc: clock.now().toUtc(),
    );
  }

  /// Delegates eligible draft abandonment strictly through WP1's production
  /// [ManualRecoveryArbiterPort] (fresh online verification, Barrier 1/2,
  /// 30-column CAS, Q1/Q2, atomic GC tombstone reservation, fenced GC).
  Future<ManualAbandonmentResult> abandonDraft({
    required LocalAssessmentDraft expectedDraft,
    required DraftAbandonmentReason reason,
    required String targetFamilyId,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) {
    return arbiterPort.submitManualDraftAbandonment(
      localDraftId: expectedDraft.localDraftId,
      targetFamilyId: targetFamilyId,
      expectedDraft: expectedDraft,
      reason: reason,
      onBeforePreCommitGuard: onBeforePreCommitGuard,
      onAfterGuardBeforeCommit: onAfterGuardBeforeCommit,
    );
  }

  /// Delegates eligible reward command abandonment strictly through WP1's
  /// production [ManualRecoveryArbiterPort] (fresh online verification,
  /// Barrier 1/2, 19-column CAS, redacted audit).
  Future<ManualAbandonmentResult> abandonCommand({
    required PendingRewardCommand expectedCommand,
    required String targetFamilyId,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) {
    return arbiterPort.submitManualCommandAbandonment(
      commandId: expectedCommand.commandId,
      targetFamilyId: targetFamilyId,
      expectedCommand: expectedCommand,
      onBeforePreCommitGuard: onBeforePreCommitGuard,
      onAfterGuardBeforeCommit: onAfterGuardBeforeCommit,
    );
  }

  /// Delegates authorized, family- and actor-scoped pending GC ticket sweeping
  /// through WP1's production [ManualRecoveryArbiterPort].
  Future<GcSweepSummary> runAuthorizedPendingGcSweep({
    Future<void> Function(EvidenceGcTicketV1 ticket)? onBeforeTicketForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)? onPreUnlinkForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)?
    onAfterUnlinkBeforeFinalizeForTest,
  }) {
    return arbiterPort.runPendingEvidenceGcSweep(
      onBeforeTicketForTest: onBeforeTicketForTest,
      onPreUnlinkForTest: onPreUnlinkForTest,
      onAfterUnlinkBeforeFinalizeForTest: onAfterUnlinkBeforeFinalizeForTest,
    );
  }
}
