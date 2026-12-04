import 'command_lifecycle_states.dart';
import 'local_draft_store.dart';
import 'manual_recovery_models.dart';
import 'pending_reward_command_store.dart';

/// Semantic recovery category for Parent Recovery Dashboard presentation
/// (`docs/27 §8.2`). Never color-only; pairs with distinct icons & text in WP3.
enum ManualRecoveryItemCategory {
  confirmedFailure,
  queuedForRetry,
  waitingForOriginalAccount,
  quarantinedUnknownOutcome,
  confirmedOnServer,
  editableLocalDraft,
}

/// Read-only photo attachment summary for an inspected draft.
enum DraftPhotoInspectionSummary {
  noPhoto,
  canonicalRecorded,
  originalOnly,
  missingSnapshotQuarantined,
  corruptedSnapshotQuarantined,
}

/// Read-only inspected view of a single family-scoped [LocalAssessmentDraft]
/// (`docs/27 §4.2, §4.4, §4.6, §6.5`).
final class InspectedDraftRecoveryItem {
  const InspectedDraftRecoveryItem({
    required this.draft,
    required this.disposition,
    required this.category,
    required this.childDisplayLabel,
    required this.isArchivedChild,
    required this.isLegacyUnbound,
    required this.hasDuplicateSubmissionWarning,
    required this.canAbandon,
    this.abandonReason,
    this.abandonBlockedReason,
    required this.photoSummary,
  });

  final LocalAssessmentDraft draft;
  final DraftRecoveryDisposition disposition;
  final ManualRecoveryItemCategory category;
  final String childDisplayLabel;
  final bool isArchivedChild;
  final bool isLegacyUnbound;
  final bool hasDuplicateSubmissionWarning;
  final bool canAbandon;
  final DraftAbandonmentReason? abandonReason;
  final String? abandonBlockedReason;
  final DraftPhotoInspectionSummary photoSummary;

  bool get isQuarantined =>
      category == ManualRecoveryItemCategory.quarantinedUnknownOutcome;
}

/// Read-only inspected view of a single family-scoped [PendingRewardCommand]
/// (`docs/27 §4.1, §4.4, §4.6, §6.5`).
final class InspectedCommandRecoveryItem {
  const InspectedCommandRecoveryItem({
    required this.command,
    required this.category,
    required this.childDisplayLabel,
    required this.isArchivedChild,
    required this.isLegacyUnbound,
    required this.hasDuplicateChargeWarning,
    required this.canAbandon,
    this.abandonBlockedReason,
  });

  final PendingRewardCommand command;
  final ManualRecoveryItemCategory category;
  final String childDisplayLabel;
  final bool isArchivedChild;
  final bool isLegacyUnbound;
  final bool hasDuplicateChargeWarning;
  final bool canAbandon;
  final String? abandonBlockedReason;

  bool get isQuarantined =>
      category == ManualRecoveryItemCategory.quarantinedUnknownOutcome;
}

/// Read-only, strictly single-family snapshot produced by
/// `ManualRecoveryInspectionService` (`docs/27 §6.5`, `C1-I02`, `C1-I05`).
final class ParentRecoveryDashboardSnapshot {
  const ParentRecoveryDashboardSnapshot({
    required this.verifiedFamilyId,
    required this.verifiedActorUserId,
    required this.capturedAtUtc,
    required this.drafts,
    required this.commands,
  });

  final String verifiedFamilyId;
  final String verifiedActorUserId;
  final DateTime capturedAtUtc;
  final List<InspectedDraftRecoveryItem> drafts;
  final List<InspectedCommandRecoveryItem> commands;

  int get totalCount => drafts.length + commands.length;

  int get unresolvedCount =>
      drafts
          .where(
            (d) => d.category != ManualRecoveryItemCategory.confirmedOnServer,
          )
          .length +
      commands
          .where(
            (c) => c.category != ManualRecoveryItemCategory.confirmedOnServer,
          )
          .length;

  int get quarantinedCount =>
      drafts.where((d) => d.isQuarantined).length +
      commands.where((c) => c.isQuarantined).length;
}

/// Non-destructive, idempotent acknowledgement result for `Keep quarantined`
/// (`docs/27 §5.1`, `C1-I05`, `C1-08`).
final class KeepQuarantinedResult {
  const KeepQuarantinedResult({
    required this.itemId,
    required this.itemKind,
    required this.familyId,
    required this.recordedAtUtc,
    this.mutatedLocalStore = false,
    this.invokedRemoteRpc = false,
  });

  final String itemId;
  final String itemKind;
  final String familyId;
  final DateTime recordedAtUtc;
  final bool mutatedLocalStore;
  final bool invokedRemoteRpc;
}
