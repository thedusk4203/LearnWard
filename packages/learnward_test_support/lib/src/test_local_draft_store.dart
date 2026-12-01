import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_domain/learnward_domain.dart';

/// Shared in-memory [LocalDraftStore] for unit, parity, and crash-simulation tests.
///
/// Mirrors [AppDatabase] Slice 4B-1 CAS, lease-fencing, fail-closed wire status
/// decoding, and legacy compatibility rules via shared evaluators in `learnward_application`.
final class TestLocalDraftStore implements LocalDraftStore {
  TestLocalDraftStore({
    this.metadataStore,
    this.evidenceIntegrityValidator,
    this.requireEvidenceIntegrityValidator = false,
    this.gcLedgerPolicy = const EvidenceGcLedgerPolicy(),
  });

  final LocalMetadataStore? metadataStore;
  final EvidenceWriterIntegrityValidator? evidenceIntegrityValidator;
  final bool requireEvidenceIntegrityValidator;
  final EvidenceGcLedgerPolicy gcLedgerPolicy;

  final Map<String, LocalAssessmentDraft> drafts = {};
  final Map<String, String> _rawSubmissionStatuses = {};

  @override
  bool get isEvidenceGcWriterFenceReady =>
      metadataStore != null && evidenceIntegrityValidator != null;

  /// Optional async hook invoked right before persisting in [saveLocalDraft].
  Future<void> Function(LocalAssessmentDraft draft)? onSaveLocalDraft;

  /// Optional async hook invoked inside [markDraftStageAndDispatch] after applying the stage change.
  Future<void> Function(String localDraftId, DraftCasResult result)?
  onMarkDraftStageAndDispatch;

  /// Optional test overrides that return a simulated [DraftCasResult] (or throw) before mutating state.
  Future<DraftCasResult?> Function(
    LocalAssessmentDraft? expected,
    LocalAssessmentDraft desired,
  )?
  onRegisterOrUpdateDraftIfUnchangedOverride;
  Future<DraftCasResult?> Function(String localDraftId)?
  onAcquireDraftClaimOverride;
  Future<DraftCasResult?> Function(
    String localDraftId,
    DraftSubmissionStatus targetStage,
  )?
  onMarkDraftStageOverride;
  Future<DraftCasResult?> Function(
    String localDraftId,
    String serverAssessmentId,
  )?
  onPersistServerAssessmentIdOverride;
  Future<DraftCasResult?> Function(
    String localDraftId,
    String serverEvidenceId,
  )?
  onPersistServerEvidenceIdOverride;
  Future<DraftCasResult?> Function(
    String localDraftId,
    String serverAssessmentId,
  )?
  onCompleteDraftSubmissionOverride;
  Future<DraftCasResult?> Function(String localDraftId)?
  onReleaseDraftClaimOverride;

  int deleteLocalDraftCallCount = 0;

  /// Seeds a raw draft bypassing [saveLocalDraft] validation for malformed-state tests.
  void seedRawDraft(LocalAssessmentDraft draft, {String? rawSubmissionStatus}) {
    drafts[draft.localDraftId] = draft;
    if (rawSubmissionStatus != null) {
      _rawSubmissionStatuses[draft.localDraftId] = rawSubmissionStatus;
    } else {
      _rawSubmissionStatuses.remove(draft.localDraftId);
    }
  }

  /// Returns the raw persisted submission status string without fail-closed decoding.
  String? rawPersistedSubmissionStatus(String localDraftId) {
    return _rawSubmissionStatuses[localDraftId] ??
        drafts[localDraftId]?.submissionStatus.wireValue;
  }

  LocalAssessmentDraft? _decodeDraft(String localDraftId) {
    final stored = drafts[localDraftId];
    if (stored == null) return null;
    final rawStatus = _rawSubmissionStatuses[localDraftId];
    if (rawStatus == null) return stored;
    final parsed = DraftSubmissionStatus.tryFromString(rawStatus);
    if (parsed != null) return stored;
    return stored.copyWith(
      submissionStatus: DraftSubmissionStatus.terminalError,
      lastErrorMessage: DraftRecoveryCode.format(
        DraftRecoveryCode.unknownWireStatus,
        rawStatus.isEmpty ? '<empty>' : rawStatus,
      ),
    );
  }

  DraftCasResult _applyCas(
    String localDraftId,
    DraftCasResult Function(LocalAssessmentDraft? current) evaluate,
  ) {
    final current = _decodeDraft(localDraftId);
    final result = evaluate(current);
    if (result.isSuccess && result.draft != null) {
      drafts[result.draft!.localDraftId] = result.draft!;
      _rawSubmissionStatuses.remove(result.draft!.localDraftId);
    }
    return result;
  }

  Future<void> _enforceEvidenceWriteFences(LocalAssessmentDraft draft) async {
    final rawPaths = <String>[
      if (draft.localPhotoPath != null &&
          draft.localPhotoPath!.trim().isNotEmpty)
        draft.localPhotoPath!.trim(),
      if (draft.localCompressedPhotoPath != null &&
          draft.localCompressedPhotoPath!.trim().isNotEmpty)
        draft.localCompressedPhotoPath!.trim(),
    ];
    if (rawPaths.isEmpty) return;

    final store = metadataStore;
    if (store != null) {
      final pendingGc = PendingEvidenceGcV1.parseOrEmpty(
        await store.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
      );
      final retiredLedger = RetiredEvidencePathsV1.parseOrEmpty(
        await store.readMetadata(EvidenceGcMetadataKeys.retiredEvidencePathsV1),
      );
      for (final rawPath in rawPaths) {
        final lexicalId = EvidencePathNormalizer.normalize(rawPath);
        final managedId = evidenceIntegrityValidator != null
            ? await evidenceIntegrityValidator!.inspectManagedPathForGc(rawPath)
            : null;
        if (pendingGc.matchesIdentity(lexicalId) ||
            (managedId != null && pendingGc.matchesIdentity(managedId))) {
          throw LocalEvidenceReferenceInvalidException(
            localDraftId: draft.localDraftId,
            code: LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
            message:
                'Cannot persist draft ${draft.localDraftId}: evidence path is tombstoned for GC.',
            redactedFileName: redactStoragePath(rawPath),
          );
        }
        if (retiredLedger.matchesIdentity(lexicalId) ||
            (managedId != null && retiredLedger.matchesIdentity(managedId))) {
          throw LocalEvidenceReferenceInvalidException(
            localDraftId: draft.localDraftId,
            code: LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc,
            message:
                'Cannot persist draft ${draft.localDraftId}: evidence path was permanently retired after GC.',
            redactedFileName: redactStoragePath(rawPath),
          );
        }
      }
    }

    if (evidenceIntegrityValidator != null) {
      final validation = await evidenceIntegrityValidator!
          .validateDraftEvidenceForWrite(draft);
      if (!validation.isValid) {
        throw LocalEvidenceReferenceInvalidException(
          localDraftId: draft.localDraftId,
          code:
              validation.failureCode ??
              LocalEvidenceReferenceInvalidCode.evidenceFileCorrupted,
          message:
              validation.reason ??
              'Draft evidence failed writer integrity validation.',
        );
      }
    } else if (requireEvidenceIntegrityValidator) {
      throw LocalEvidenceReferenceInvalidException(
        localDraftId: draft.localDraftId,
        code: LocalEvidenceReferenceInvalidCode.evidenceValidatorUnavailable,
        message: 'EvidenceWriterIntegrityValidator is required.',
      );
    }
  }

  @override
  Future<void> saveLocalDraft(LocalAssessmentDraft draft) async {
    await onSaveLocalDraft?.call(draft);
    final existing = _decodeDraft(draft.localDraftId);
    validateLegacySaveLocalDraft(existing: existing, desired: draft);
    await _enforceEvidenceWriteFences(draft);
    drafts[draft.localDraftId] = draft;
    _rawSubmissionStatuses.remove(draft.localDraftId);
  }

  @override
  Future<LocalAssessmentDraft?> getLocalDraft(String localDraftId) async {
    return _decodeDraft(localDraftId);
  }

  @override
  Future<List<LocalAssessmentDraft>> listLocalDrafts(ChildId childId) async {
    final list = drafts.values
        .where((d) => d.childId == childId.value)
        .map((d) => _decodeDraft(d.localDraftId)!)
        .toList();
    list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list;
  }

  @override
  Future<List<LocalAssessmentDraft>> listLocalDraftsForFamily({
    required String familyId,
  }) async {
    final trimmed = familyId.trim();
    if (trimmed.isEmpty) return const [];
    final list = drafts.values
        .where((d) => d.familyId == trimmed)
        .map((d) => _decodeDraft(d.localDraftId)!)
        .toList();
    list.sort((a, b) {
      final cmp = b.updatedAt.compareTo(a.updatedAt);
      return cmp != 0 ? cmp : a.localDraftId.compareTo(b.localDraftId);
    });
    return list;
  }

  @override
  Future<DraftAbandonmentOutcome> abandonDraftAtomicallyWithGc({
    required String localDraftId,
    required String verifiedFamilyId,
    required String authenticatedActorId,
    required LocalAssessmentDraft expectedDraft,
    required DraftAbandonmentReason reason,
    required int commitFenceEpoch,
    required DateTime now,
    bool Function()? preCommitGuard,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) async {
    final effectiveNow = now.toUtc();
    final current = _decodeDraft(localDraftId);
    final blocked = evaluateDraftManualAbandonmentPreconditions(
      localDraftId: localDraftId,
      verifiedFamilyId: verifiedFamilyId,
      authenticatedActorId: authenticatedActorId,
      current: current,
      expectedDraft: expectedDraft,
      reason: reason,
      now: effectiveNow,
    );
    if (blocked != null) return blocked;

    if (onBeforePreCommitGuard != null) {
      await onBeforePreCommitGuard();
    }
    if (preCommitGuard != null && !preCommitGuard()) {
      return DraftAbandonmentOutcome(
        status: AbandonmentStatus.abortedPreCommitGuard,
        localDraftId: localDraftId,
        reason: 'Draft abandonment aborted by preCommitGuard.',
      );
    }

    final latest = _decodeDraft(localDraftId);
    final recheck = evaluateDraftManualAbandonmentPreconditions(
      localDraftId: localDraftId,
      verifiedFamilyId: verifiedFamilyId,
      authenticatedActorId: authenticatedActorId,
      current: latest,
      expectedDraft: expectedDraft,
      reason: reason,
      now: effectiveNow,
    );
    if (recheck != null) return recheck;

    drafts.remove(localDraftId);
    _rawSubmissionStatuses.remove(localDraftId);

    final auditId = generateDraftLeaseToken();
    final mintedTicketIds = <String>[];
    var referencedCount = 0;
    var conservativeCount = 0;
    var deferredCapacityCount = 0;
    final candidateRawPaths = <String>[
      if (latest!.localPhotoPath != null &&
          latest.localPhotoPath!.trim().isNotEmpty)
        latest.localPhotoPath!.trim(),
      if (latest.localCompressedPhotoPath != null &&
          latest.localCompressedPhotoPath!.trim().isNotEmpty)
        latest.localCompressedPhotoPath!.trim(),
    ];

    final store = metadataStore;
    if (store != null && candidateRawPaths.isNotEmpty) {
      var pendingGc = PendingEvidenceGcV1.parseOrEmpty(
        await store.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
      );
      final retiredLedger = RetiredEvidencePathsV1.parseOrEmpty(
        await store.readMetadata(EvidenceGcMetadataKeys.retiredEvidencePathsV1),
      );
      final seen = <EvidencePathIdentity>[];
      var pendingModified = false;

      for (final rawPath in candidateRawPaths) {
        final identity = evidenceIntegrityValidator != null
            ? await evidenceIntegrityValidator!.inspectManagedPathForGc(rawPath)
            : EvidencePathNormalizer.normalize(rawPath);
        if (identity == null ||
            identity.confinedRelativePath == null ||
            identity.confinedRelativePath!.isEmpty) {
          conservativeCount++;
          continue;
        }
        if (seen.any((s) => s.matches(identity))) continue;
        seen.add(identity);

        final refs = await countDraftReferencesToFile(rawPath);
        if (refs > 0) {
          referencedCount++;
          continue;
        }
        final existing = pendingGc.findMatchingIdentity(identity);
        if (existing != null) {
          mintedTicketIds.add(existing.ticketId);
          continue;
        }
        if (retiredLedger.matchesIdentity(identity)) continue;

        final ticketId = generateDraftLeaseToken();
        if (!EvidenceGcCapacityEvaluator.canReserveSlotForNewPath(
          retired: retiredLedger,
          active: pendingGc,
          candidate: identity,
          sourceDraftId: localDraftId,
          policy: gcLedgerPolicy,
          ticketId: ticketId,
        )) {
          deferredCapacityCount++;
          continue;
        }
        pendingGc = pendingGc.addTicket(
          EvidenceGcTicketV1(
            ticketId: ticketId,
            confinedRelativePath: identity.confinedRelativePath!,
            canonicalAbsolutePath: identity.canonicalAbsolutePath,
            resolvedAbsolutePath: identity.resolvedAbsolutePath,
            sourceDraftId: localDraftId,
            sourceFamilyId: verifiedFamilyId,
            abandonedByActorUserId: authenticatedActorId,
            commitFenceEpoch: commitFenceEpoch,
            abandonmentAuditId: auditId,
            status: EvidenceGcTicketStatus.tombstonedPendingUnlink,
            retirementSlotReserved: true,
            createdAtUtc: effectiveNow,
          ),
        );
        pendingModified = true;
        mintedTicketIds.add(ticketId);
      }

      if (pendingModified) {
        await store.writeMetadata(
          key: EvidenceGcMetadataKeys.pendingEvidenceGcV1,
          value: pendingGc.toJsonString(),
          updatedAt: effectiveNow,
        );
      }
    } else if (candidateRawPaths.isNotEmpty) {
      conservativeCount = candidateRawPaths.length;
    }

    final EvidenceGcDisposition gcDisposition;
    if (candidateRawPaths.isEmpty) {
      gcDisposition = EvidenceGcDisposition.noEvidence;
    } else if (mintedTicketIds.isNotEmpty && deferredCapacityCount > 0) {
      gcDisposition =
          EvidenceGcDisposition.partialTicketsAndDeferredCapacityBlocked;
    } else if (deferredCapacityCount > 0) {
      gcDisposition = EvidenceGcDisposition.deferredCapacityBlocked;
    } else if (mintedTicketIds.isNotEmpty) {
      gcDisposition = EvidenceGcDisposition.ticketsMinted;
    } else if (referencedCount > 0) {
      gcDisposition = EvidenceGcDisposition.preservedReferenced;
    } else if (conservativeCount > 0) {
      gcDisposition = EvidenceGcDisposition.preservedConservative;
    } else {
      gcDisposition = EvidenceGcDisposition.noEvidence;
    }

    if (store != null) {
      final auditLog =
          ManualRecoveryAuditLogV1.parseOrEmpty(
            await store.readMetadata(
              EvidenceGcMetadataKeys.lastManualRecoveryAuditV1,
            ),
          ).append(
            ManualRecoveryAuditEntry(
              auditId: auditId,
              recordType: 'draft',
              recordId: localDraftId,
              familyId: verifiedFamilyId,
              actorUserId: authenticatedActorId,
              reason: reason.wireValue,
              commitFenceEpoch: commitFenceEpoch,
              abandonedAtUtc: effectiveNow,
              gcDisposition: gcDisposition.name,
            ),
          );
      await store.writeMetadata(
        key: EvidenceGcMetadataKeys.lastManualRecoveryAuditV1,
        value: auditLog.toJsonString(),
        updatedAt: effectiveNow,
      );
    }

    if (onAfterGuardBeforeCommit != null) {
      await onAfterGuardBeforeCommit();
    }

    return DraftAbandonmentOutcome(
      status: AbandonmentStatus.abandoned,
      localDraftId: localDraftId,
      mintedTicketIds: List.unmodifiable(mintedTicketIds),
      gcDisposition: gcDisposition,
      deferredCapacityBlockedCount: deferredCapacityCount,
      auditId: auditId,
    );
  }

  @override
  Future<void> deleteLocalDraft(String localDraftId) async {
    deleteLocalDraftCallCount++;
    final existing = _decodeDraft(localDraftId);
    if (existing == null) return;
    validateRawLocalDraftDelete(existing);
    drafts.remove(localDraftId);
    _rawSubmissionStatuses.remove(localDraftId);
  }

  @override
  Future<DraftDeletionOutcome> deleteDraftSafely({
    required String localDraftId,
    required LocalAssessmentDraft expectedDraft,
    DateTime? now,
  }) async {
    final current = _decodeDraft(localDraftId);
    final blockedOutcome = evaluateDeleteDraftSafelyPreconditions(
      localDraftId: localDraftId,
      current: current,
      expectedDraft: expectedDraft,
      now: now,
    );
    if (blockedOutcome != null) {
      return blockedOutcome;
    }
    drafts.remove(localDraftId);
    _rawSubmissionStatuses.remove(localDraftId);
    return DraftDeletionOutcome(
      status: DraftDeletionStatus.deleted,
      localDraftId: localDraftId,
    );
  }

  @override
  Future<bool> hasDraftReferenceToFile(String filePath) async {
    return (await countDraftReferencesToFile(filePath)) > 0;
  }

  @override
  Future<int> countDraftReferencesToFile(String filePath) async {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty) return 0;
    final canonicalTarget = EvidencePathNormalizer.canonicalizeLexicalPath(
      trimmed,
    );
    var count = 0;
    for (final d in drafts.values) {
      final photoMatch =
          d.localPhotoPath != null &&
          d.localPhotoPath!.trim().isNotEmpty &&
          (d.localPhotoPath == trimmed ||
              EvidencePathNormalizer.canonicalizeLexicalPath(
                    d.localPhotoPath!,
                  ) ==
                  canonicalTarget);
      final canonMatch =
          d.localCompressedPhotoPath != null &&
          d.localCompressedPhotoPath!.trim().isNotEmpty &&
          (d.localCompressedPhotoPath == trimmed ||
              EvidencePathNormalizer.canonicalizeLexicalPath(
                    d.localCompressedPhotoPath!,
                  ) ==
                  canonicalTarget);
      if (photoMatch || canonMatch) count++;
    }
    return count;
  }

  @override
  Future<DraftCasResult> registerOrUpdateDraftIfUnchanged({
    required LocalAssessmentDraft? expected,
    required LocalAssessmentDraft desired,
    DateTime? now,
  }) async {
    final override = await onRegisterOrUpdateDraftIfUnchangedOverride?.call(
      expected,
      desired,
    );
    if (override != null) return override;
    final current = _decodeDraft(desired.localDraftId);
    final eval = evaluateDraftRegistrationCas(
      existing: current,
      expected: expected,
      desired: desired,
      now: now,
    );
    if (!eval.isSuccess || eval.draft == null) {
      return eval;
    }
    try {
      await _enforceEvidenceWriteFences(eval.draft!);
    } on LocalEvidenceReferenceInvalidException catch (e) {
      final isTombstoneOrRetired =
          e.code ==
              LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc ||
          e.code ==
              LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc;
      return DraftCasResult(
        status: isTombstoneOrRetired
            ? DraftCasStatus.casConflict
            : DraftCasStatus.invalidInput,
        draft: current,
        reason: e.code,
      );
    }
    drafts[eval.draft!.localDraftId] = eval.draft!;
    _rawSubmissionStatuses.remove(eval.draft!.localDraftId);
    return eval;
  }

  @override
  Future<DraftCasResult> acquireDraftClaim({
    required String localDraftId,
    required String actorUserId,
    required String familyId,
    required String childId,
    required Duration leaseDuration,
    DateTime? now,
    String? overrideLeaseToken,
    bool ignoreRetryBackoff = false,
  }) async {
    final override = await onAcquireDraftClaimOverride?.call(localDraftId);
    if (override != null) return override;
    return _applyCas(
      localDraftId,
      (current) => evaluateDraftClaim(
        existing: current,
        localDraftId: localDraftId,
        actorUserId: actorUserId,
        familyId: familyId,
        childId: childId,
        leaseDuration: leaseDuration,
        expectingExpiredLease: false,
        now: now,
        overrideLeaseToken: overrideLeaseToken,
        ignoreRetryBackoff: ignoreRetryBackoff,
      ),
    );
  }

  @override
  Future<DraftCasResult> resumeDraftClaimAfterExpiry({
    required String localDraftId,
    required String actorUserId,
    required String familyId,
    required String childId,
    required Duration leaseDuration,
    required DateTime now,
    String? overrideLeaseToken,
    bool ignoreRetryBackoff = false,
  }) async => _applyCas(
    localDraftId,
    (current) => evaluateDraftClaim(
      existing: current,
      localDraftId: localDraftId,
      actorUserId: actorUserId,
      familyId: familyId,
      childId: childId,
      leaseDuration: leaseDuration,
      expectingExpiredLease: true,
      now: now,
      overrideLeaseToken: overrideLeaseToken,
      ignoreRetryBackoff: ignoreRetryBackoff,
    ),
  );

  @override
  Future<DraftCasResult> markDraftStageAndDispatch({
    required String localDraftId,
    required String leaseToken,
    required String authenticatedActorId,
    required DraftSubmissionStatus targetStage,
    required DateTime now,
  }) async {
    final override = await onMarkDraftStageOverride?.call(
      localDraftId,
      targetStage,
    );
    if (override != null) return override;
    final result = _applyCas(
      localDraftId,
      (current) => evaluateMarkDraftStageAndDispatch(
        existing: current,
        localDraftId: localDraftId,
        leaseToken: leaseToken,
        authenticatedActorId: authenticatedActorId,
        targetStage: targetStage,
        now: now,
      ),
    );
    await onMarkDraftStageAndDispatch?.call(localDraftId, result);
    return result;
  }

  @override
  Future<DraftCasResult> persistServerAssessmentId({
    required String localDraftId,
    required String leaseToken,
    required String authenticatedActorId,
    required String serverAssessmentId,
    required DateTime now,
  }) async {
    final override = await onPersistServerAssessmentIdOverride?.call(
      localDraftId,
      serverAssessmentId,
    );
    if (override != null) return override;
    return _applyCas(
      localDraftId,
      (current) => evaluatePersistServerAssessmentId(
        existing: current,
        localDraftId: localDraftId,
        leaseToken: leaseToken,
        authenticatedActorId: authenticatedActorId,
        serverAssessmentId: serverAssessmentId,
        now: now,
      ),
    );
  }

  @override
  Future<DraftCasResult> persistServerEvidenceId({
    required String localDraftId,
    required String leaseToken,
    required String authenticatedActorId,
    required String serverEvidenceId,
    required String expectedEvidenceId,
    required String expectedSha256Checksum,
    required DateTime now,
  }) async {
    final override = await onPersistServerEvidenceIdOverride?.call(
      localDraftId,
      serverEvidenceId,
    );
    if (override != null) return override;
    return _applyCas(
      localDraftId,
      (current) => evaluatePersistServerEvidenceId(
        existing: current,
        localDraftId: localDraftId,
        leaseToken: leaseToken,
        authenticatedActorId: authenticatedActorId,
        serverEvidenceId: serverEvidenceId,
        expectedEvidenceId: expectedEvidenceId,
        expectedSha256Checksum: expectedSha256Checksum,
        now: now,
      ),
    );
  }

  @override
  Future<DraftCasResult> scheduleDraftRetry({
    required String localDraftId,
    required String leaseToken,
    required String authenticatedActorId,
    required DateTime nextAttemptAt,
    required String recoveryCode,
    required String errorMessage,
    DateTime? now,
  }) async => _applyCas(
    localDraftId,
    (current) => evaluateScheduleDraftRetry(
      existing: current,
      localDraftId: localDraftId,
      leaseToken: leaseToken,
      authenticatedActorId: authenticatedActorId,
      nextAttemptAt: nextAttemptAt,
      recoveryCode: recoveryCode,
      errorMessage: errorMessage,
      now: now,
    ),
  );

  @override
  Future<DraftCasResult> quarantineDraftOutcome({
    required String localDraftId,
    required String leaseToken,
    required String authenticatedActorId,
    required String recoveryCode,
    required String errorMessage,
    DateTime? now,
  }) async => _applyCas(
    localDraftId,
    (current) => evaluateQuarantineDraftOutcome(
      existing: current,
      localDraftId: localDraftId,
      leaseToken: leaseToken,
      authenticatedActorId: authenticatedActorId,
      recoveryCode: recoveryCode,
      errorMessage: errorMessage,
      now: now,
    ),
  );

  @override
  Future<DraftCasResult> completeDraftSubmission({
    required String localDraftId,
    required String leaseToken,
    required String authenticatedActorId,
    required String serverAssessmentId,
    required DateTime now,
    String? serverEvidenceId,
  }) async {
    final override = await onCompleteDraftSubmissionOverride?.call(
      localDraftId,
      serverAssessmentId,
    );
    if (override != null) return override;
    return _applyCas(
      localDraftId,
      (current) => evaluateCompleteDraftSubmission(
        existing: current,
        localDraftId: localDraftId,
        leaseToken: leaseToken,
        authenticatedActorId: authenticatedActorId,
        serverAssessmentId: serverAssessmentId,
        now: now,
        serverEvidenceId: serverEvidenceId,
      ),
    );
  }

  @override
  Future<DraftCasResult> releaseDraftClaim({
    required String localDraftId,
    required String leaseToken,
    required String authenticatedActorId,
    DateTime? now,
  }) async {
    final override = await onReleaseDraftClaimOverride?.call(localDraftId);
    if (override != null) return override;
    return _applyCas(
      localDraftId,
      (current) => evaluateReleaseDraftClaim(
        existing: current,
        localDraftId: localDraftId,
        leaseToken: leaseToken,
        authenticatedActorId: authenticatedActorId,
        now: now,
      ),
    );
  }

  @override
  Future<DraftCasResult> pauseMismatchedActorDraft({
    required String localDraftId,
    required String familyId,
    required String authenticatedActorId,
    String? mismatchReason,
    DateTime? now,
  }) async => _applyCas(
    localDraftId,
    (current) => evaluatePauseMismatchedActorDraft(
      existing: current,
      localDraftId: localDraftId,
      familyId: familyId,
      authenticatedActorId: authenticatedActorId,
      mismatchReason: mismatchReason,
      now: now,
    ),
  );

  @override
  Future<DraftCasResult> resumeOriginalActorDraft({
    required String localDraftId,
    required String familyId,
    required String authenticatedActorId,
    DateTime? now,
  }) async => _applyCas(
    localDraftId,
    (current) => evaluateResumeOriginalActorDraft(
      existing: current,
      localDraftId: localDraftId,
      familyId: familyId,
      authenticatedActorId: authenticatedActorId,
      now: now,
    ),
  );
}
