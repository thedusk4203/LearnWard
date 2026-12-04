import '../ports/clock.dart';
import '../ports/command_lifecycle_states.dart';
import '../ports/local_draft_store.dart';
import '../ports/manual_recovery_inspection_models.dart';
import '../ports/manual_recovery_models.dart';
import '../ports/pending_reward_command_store.dart';

/// Read-only, strictly single-family recovery inspection projection
/// (`docs/27 §4, §6.5, §8.2`, `C1-I02`, `C1-I03`, `C1-I05`, `Q1`, `Q2`).
///
/// Performs ZERO SQLite writes, ZERO file mutations, and ZERO mutating RPCs.
/// Reuses WP1's authoritative [LocalAssessmentDraft.recoveryDisposition],
/// [evaluateDraftManualAbandonmentPreconditions], and
/// [evaluateCommandManualAbandonmentPreconditions] so eligibility matches
/// SQLite CAS enforcement without duplication.
final class ManualRecoveryInspectionService {
  const ManualRecoveryInspectionService({
    required this.draftStore,
    required this.commandStore,
    this.clock = const SystemClock(),
  });

  final LocalDraftStore draftStore;
  final PendingRewardCommandStore commandStore;
  final Clock clock;

  /// Builds a deterministic, strictly family-scoped recovery dashboard snapshot
  /// for [verifiedFamilyId] and [verifiedActorUserId].
  ///
  /// [activeChildNamesById] optionally maps active `childId -> displayName`;
  /// any record referencing an archived or absent child resolves to the neutral
  /// label `Archived Child (ID: <short8>)` (`C1-03`).
  Future<ParentRecoveryDashboardSnapshot> inspectForVerifiedFamily({
    required String verifiedFamilyId,
    required String verifiedActorUserId,
    Map<String, String> activeChildNamesById = const {},
  }) async {
    final trimmedFamilyId = verifiedFamilyId.trim();
    final trimmedActorId = verifiedActorUserId.trim();
    final nowUtc = clock.now().toUtc();
    if (trimmedFamilyId.isEmpty || trimmedActorId.isEmpty) {
      return ParentRecoveryDashboardSnapshot(
        verifiedFamilyId: trimmedFamilyId,
        verifiedActorUserId: trimmedActorId,
        capturedAtUtc: nowUtc,
        drafts: const [],
        commands: const [],
      );
    }

    // Strict family-scoped read-only queries (`C1-I02`, `AUDIT-4C1-01`).
    final rawDrafts = await draftStore.listLocalDraftsForFamily(
      familyId: trimmedFamilyId,
    );
    final rawCommands = await commandStore.listPendingCommands(
      familyId: trimmedFamilyId,
    );

    final familyDrafts =
        rawDrafts
            .where((d) => d.familyId.trim() == trimmedFamilyId)
            .toList(growable: false)
          ..sort((a, b) {
            final cmp = b.updatedAt.toUtc().compareTo(a.updatedAt.toUtc());
            if (cmp != 0) return cmp;
            return a.localDraftId.compareTo(b.localDraftId);
          });

    final familyCommands =
        rawCommands
            .where((c) => c.familyId.trim() == trimmedFamilyId)
            .toList(growable: false)
          ..sort((a, b) {
            final cmp = b.createdAt.toUtc().compareTo(a.createdAt.toUtc());
            if (cmp != 0) return cmp;
            return a.commandId.compareTo(b.commandId);
          });

    final inspectedDrafts = familyDrafts
        .map(
          (draft) => _inspectDraft(
            draft: draft,
            verifiedFamilyId: trimmedFamilyId,
            verifiedActorId: trimmedActorId,
            activeChildNamesById: activeChildNamesById,
            nowUtc: nowUtc,
          ),
        )
        .toList(growable: false);

    final inspectedCommands = familyCommands
        .map(
          (cmd) => _inspectCommand(
            command: cmd,
            verifiedFamilyId: trimmedFamilyId,
            verifiedActorId: trimmedActorId,
            activeChildNamesById: activeChildNamesById,
          ),
        )
        .toList(growable: false);

    return ParentRecoveryDashboardSnapshot(
      verifiedFamilyId: trimmedFamilyId,
      verifiedActorUserId: trimmedActorId,
      capturedAtUtc: nowUtc,
      drafts: List.unmodifiable(inspectedDrafts),
      commands: List.unmodifiable(inspectedCommands),
    );
  }

  static InspectedDraftRecoveryItem _inspectDraft({
    required LocalAssessmentDraft draft,
    required String verifiedFamilyId,
    required String verifiedActorId,
    required Map<String, String> activeChildNamesById,
    required DateTime nowUtc,
  }) {
    final disposition = draft.recoveryDispositionAt(now: nowUtc);
    final isLegacyUnbound = draft.isLegacyUnknown || draft.hasUnboundActor;

    final category = switch (disposition) {
      DraftRecoveryDisposition.editableDraft =>
        ManualRecoveryItemCategory.editableLocalDraft,
      DraftRecoveryDisposition.terminalPolicyDenial =>
        ManualRecoveryItemCategory.confirmedFailure,
      DraftRecoveryDisposition.inProgressSameSession ||
      DraftRecoveryDisposition.retryScheduled ||
      DraftRecoveryDisposition.verificationPending =>
        ManualRecoveryItemCategory.queuedForRetry,
      DraftRecoveryDisposition.waitingOriginalActor =>
        ManualRecoveryItemCategory.waitingForOriginalAccount,
      DraftRecoveryDisposition.confirmedSubmitted =>
        ManualRecoveryItemCategory.confirmedOnServer,
      DraftRecoveryDisposition.quarantinedUnknownOutcome ||
      DraftRecoveryDisposition.quarantinedMissingSnapshot ||
      DraftRecoveryDisposition.quarantinedCorruptedSnapshot ||
      DraftRecoveryDisposition.quarantinedConflict ||
      DraftRecoveryDisposition.quarantinedLegacyUnknown =>
        ManualRecoveryItemCategory.quarantinedUnknownOutcome,
    };

    final hasDuplicateSubmissionWarning =
        category == ManualRecoveryItemCategory.quarantinedUnknownOutcome ||
        draft.dispatchState == CommandDispatchState.possiblyDispatched ||
        draft.dispatchState == CommandDispatchState.unknownLegacy;

    // Derive candidate abandonment reason and verify using WP1's authoritative
    // Q1/Q2 precondition evaluator so UI/inspection and SQLite CAS never drift.
    final DraftAbandonmentReason? candidateReason = switch (disposition) {
      DraftRecoveryDisposition.editableDraft =>
        DraftAbandonmentReason.editableDraftByOriginalActor,
      DraftRecoveryDisposition.terminalPolicyDenial =>
        DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
      DraftRecoveryDisposition.confirmedSubmitted =>
        DraftAbandonmentReason.confirmedSubmittedLocalCache,
      _ => null,
    };

    bool canAbandon = false;
    DraftAbandonmentReason? approvedReason;
    String? blockedReason;

    if (candidateReason == null) {
      blockedReason = _blockedDraftReasonForDisposition(disposition);
    } else {
      final evaluation = evaluateDraftManualAbandonmentPreconditions(
        localDraftId: draft.localDraftId,
        verifiedFamilyId: verifiedFamilyId,
        authenticatedActorId: verifiedActorId,
        current: draft,
        expectedDraft: draft,
        reason: candidateReason,
        now: nowUtc,
      );
      if (evaluation == null) {
        canAbandon = true;
        approvedReason = candidateReason;
      } else {
        blockedReason = evaluation.reason;
      }
    }

    final photoSummary = _classifyPhotoSummary(draft, disposition);
    final childLabel = _resolveChildLabel(draft.childId, activeChildNamesById);

    return InspectedDraftRecoveryItem(
      draft: draft,
      disposition: disposition,
      category: category,
      childDisplayLabel: childLabel.label,
      isArchivedChild: childLabel.isArchived,
      isLegacyUnbound: isLegacyUnbound,
      hasDuplicateSubmissionWarning: hasDuplicateSubmissionWarning,
      canAbandon: canAbandon,
      abandonReason: approvedReason,
      abandonBlockedReason: blockedReason,
      photoSummary: photoSummary,
    );
  }

  static InspectedCommandRecoveryItem _inspectCommand({
    required PendingRewardCommand command,
    required String verifiedFamilyId,
    required String verifiedActorId,
    required Map<String, String> activeChildNamesById,
  }) {
    final isLegacyUnbound =
        command.dispatchState == CommandDispatchState.unknownLegacy ||
        command.actorUserId == null ||
        command.actorUserId!.trim().isEmpty;

    final ManualRecoveryItemCategory category;
    if (isLegacyUnbound ||
        command.recoveryState ==
            CommandRecoveryState.quarantinedUnknownOutcome) {
      category = ManualRecoveryItemCategory.quarantinedUnknownOutcome;
    } else if (command.recoveryState ==
        CommandRecoveryState.pendingOriginalActor) {
      category = ManualRecoveryItemCategory.waitingForOriginalAccount;
    } else if (command.recoveryState == CommandRecoveryState.terminalError &&
        command.dispatchState == CommandDispatchState.neverDispatched) {
      category = ManualRecoveryItemCategory.confirmedFailure;
    } else if (command.recoveryState == CommandRecoveryState.active &&
        command.dispatchState == CommandDispatchState.confirmedCommitted) {
      category = ManualRecoveryItemCategory.confirmedOnServer;
    } else if (command.recoveryState == CommandRecoveryState.terminalError) {
      category = ManualRecoveryItemCategory.quarantinedUnknownOutcome;
    } else {
      category = ManualRecoveryItemCategory.queuedForRetry;
    }

    final hasDuplicateChargeWarning =
        category == ManualRecoveryItemCategory.quarantinedUnknownOutcome ||
        command.dispatchState == CommandDispatchState.possiblyDispatched ||
        command.dispatchState == CommandDispatchState.unknownLegacy;

    final evaluation = evaluateCommandManualAbandonmentPreconditions(
      commandId: command.commandId,
      verifiedFamilyId: verifiedFamilyId,
      authenticatedActorId: verifiedActorId,
      current: command,
      expectedCommand: command,
    );

    final childLabel = _resolveChildLabel(
      command.childId,
      activeChildNamesById,
    );

    return InspectedCommandRecoveryItem(
      command: command,
      category: category,
      childDisplayLabel: childLabel.label,
      isArchivedChild: childLabel.isArchived,
      isLegacyUnbound: isLegacyUnbound,
      hasDuplicateChargeWarning: hasDuplicateChargeWarning,
      canAbandon: evaluation == null,
      abandonBlockedReason: evaluation?.reason,
    );
  }

  static DraftPhotoInspectionSummary _classifyPhotoSummary(
    LocalAssessmentDraft draft,
    DraftRecoveryDisposition disposition,
  ) {
    if (disposition == DraftRecoveryDisposition.quarantinedMissingSnapshot) {
      return DraftPhotoInspectionSummary.missingSnapshotQuarantined;
    }
    if (disposition == DraftRecoveryDisposition.quarantinedCorruptedSnapshot) {
      return DraftPhotoInspectionSummary.corruptedSnapshotQuarantined;
    }
    final hasCanon =
        draft.localCompressedPhotoPath != null &&
        draft.localCompressedPhotoPath!.trim().isNotEmpty;
    final hasOrig =
        draft.localPhotoPath != null && draft.localPhotoPath!.trim().isNotEmpty;
    if (hasCanon) return DraftPhotoInspectionSummary.canonicalRecorded;
    if (hasOrig) return DraftPhotoInspectionSummary.originalOnly;
    return DraftPhotoInspectionSummary.noPhoto;
  }

  static String _blockedDraftReasonForDisposition(
    DraftRecoveryDisposition disposition,
  ) {
    return switch (disposition) {
      DraftRecoveryDisposition.inProgressSameSession =>
        'Draft has an active sync lease in progress.',
      DraftRecoveryDisposition.retryScheduled =>
        'Draft is queued for retry and cannot be abandoned while pending.',
      DraftRecoveryDisposition.verificationPending => 'Draft may already have been submitted to the server; keep quarantined or export.',
      DraftRecoveryDisposition.waitingOriginalActor => 'Draft belongs to another household member and is waiting for the original account.',
      DraftRecoveryDisposition.quarantinedMissingSnapshot ||
      DraftRecoveryDisposition.quarantinedCorruptedSnapshot ||
      DraftRecoveryDisposition.quarantinedUnknownOutcome ||
      DraftRecoveryDisposition.quarantinedConflict ||
      DraftRecoveryDisposition.quarantinedLegacyUnknown => 'Quarantined items are read-only and cannot be abandoned (Q1); keep quarantined or export.',
      DraftRecoveryDisposition.editableDraft ||
      DraftRecoveryDisposition.terminalPolicyDenial ||
      DraftRecoveryDisposition.confirmedSubmitted =>
        'Draft is ineligible for abandonment.',
    };
  }

  static ({String label, bool isArchived}) _resolveChildLabel(
    String? childId,
    Map<String, String> activeChildNamesById,
  ) {
    final trimmed = childId?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return (label: 'Household Record', isArchived: false);
    }
    final activeName = activeChildNamesById[trimmed];
    if (activeName != null && activeName.trim().isNotEmpty) {
      return (label: activeName.trim(), isArchived: false);
    }
    final short8 = trimmed.length <= 8 ? trimmed : trimmed.substring(0, 8);
    return (label: 'Archived Child (ID: $short8)', isArchived: true);
  }
}
