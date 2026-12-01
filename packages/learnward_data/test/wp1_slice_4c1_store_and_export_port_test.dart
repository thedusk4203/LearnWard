import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:http/http.dart' as http;
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_data/learnward_data.dart';
import 'package:learnward_domain/learnward_domain.dart';
import 'package:learnward_test_support/learnward_test_support.dart';
import 'package:supabase/supabase.dart';
import 'package:test/test.dart';

void _ensureSqliteInitialized() {
  if (Platform.isWindows) {
    try {
      DynamicLibrary.open('sqlite3.dll');
    } catch (_) {
      for (final candidate in [
        File('.dart_tool/lib/sqlite3.dll'),
        File('../../.dart_tool/lib/sqlite3.dll'),
        File('../.dart_tool/lib/sqlite3.dll'),
      ]) {
        if (candidate.existsSync()) {
          try {
            DynamicLibrary.open(candidate.absolute.path);
            return;
          } catch (_) {}
        }
      }
    }
  }
}

LocalAssessmentDraft _draft({
  required String id,
  String familyId = 'fam-a',
  String childId = 'child-a',
  String? actorUserId = 'adult-a',
  String? actorRole = 'owner',
  CommandDispatchState dispatchState = CommandDispatchState.neverDispatched,
  DraftSubmissionStatus submissionStatus = DraftSubmissionStatus.draft,
  String? lastErrorMessage,
  String? serverAssessmentId,
  String? serverEvidenceId,
  String? localPhotoPath,
  String? localCompressedPhotoPath,
  String? sha256Checksum,
  String? leaseToken,
  DateTime? leaseExpiresAt,
  DateTime? updatedAt,
}) {
  final ts = (updatedAt ?? DateTime.utc(2026, 11, 30, 10, 0)).toUtc();
  return LocalAssessmentDraft(
    localDraftId: id,
    familyId: familyId,
    childId: childId,
    subjectKey: SubjectKey.math,
    subject: 'Math',
    title: 'Quiz $id',
    assessmentType: 'quiz',
    difficulty: 'medium',
    rawScore: 9,
    maxScore: 10,
    occurredAt: ts,
    updatedAt: ts,
    actorUserId: actorUserId,
    actorRole: actorRole,
    dispatchState: dispatchState,
    submissionStatus: submissionStatus,
    lastErrorMessage: lastErrorMessage,
    serverAssessmentId: serverAssessmentId,
    serverEvidenceId: serverEvidenceId,
    localPhotoPath: localPhotoPath,
    localCompressedPhotoPath: localCompressedPhotoPath,
    sha256Checksum: sha256Checksum,
    leaseToken: leaseToken,
    leaseExpiresAt: leaseExpiresAt,
  );
}

PendingRewardCommand _command({
  required String id,
  String familyId = 'fam-a',
  String? childId = 'child-a',
  String? actorUserId = 'adult-a',
  String? actorRole = 'owner',
  RewardCommandOperation operation = RewardCommandOperation.spinWheel,
  CommandRecoveryState recoveryState = CommandRecoveryState.terminalError,
  CommandDispatchState dispatchState = CommandDispatchState.neverDispatched,
  String? leaseToken,
  DateTime? leaseExpiresAt,
  DateTime? createdAt,
}) {
  return PendingRewardCommand(
    operation: operation,
    commandId: id,
    familyId: familyId,
    childId: childId,
    createdAt: (createdAt ?? DateTime.utc(2026, 11, 30, 10, 0)).toUtc(),
    actorUserId: actorUserId,
    actorRole: actorRole,
    recoveryState: recoveryState,
    dispatchState: dispatchState,
    leaseToken: leaseToken,
    leaseExpiresAt: leaseExpiresAt,
  );
}

final class _FakeExportHttpClient extends http.BaseClient {
  _FakeExportHttpClient({required this.handler});

  final Future<http.Response> Function(http.BaseRequest request, String body)
  handler;
  final List<({Uri url, String body})> recorded = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bytes = await request.finalize().toBytes();
    final body = utf8.decode(bytes);
    recorded.add((url: request.url, body: body));
    final resp = await handler(request, body);
    return http.StreamedResponse(
      Stream.value(resp.bodyBytes),
      resp.statusCode,
      headers: resp.headers,
      request: request,
    );
  }
}

void main() {
  setUpAll(() {
    _ensureSqliteInitialized();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  final nowUtc = DateTime.utc(2026, 11, 30, 12, 0);
  const validSha256 =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

  group('WP1 Part A: EvidencePathNormalizer, Ledgers & Capacity Evaluator', () {
    test(
      'normalizes POSIX/Windows/dot/symlink-resolved identities uniformly',
      () {
        final idPosix = EvidencePathNormalizer.normalize(
          '/var/mobile/app_flutter/draft_evidence/sub/../d1_canonical.jpg',
          resolvedAbsolutePath:
              '/private/var/mobile/app_flutter/draft_evidence/d1_canonical.jpg',
        );
        final idWin = EvidencePathNormalizer.normalize(
          r'C:\Users\Test\AppData\draft_evidence\D1_CANONICAL.JPG',
        );
        final idEscaped = EvidencePathNormalizer.normalize(
          '/var/mobile/app_flutter/draft_evidence/../../app.sqlite',
          evidenceDirectoryPath: '/var/mobile/app_flutter/draft_evidence',
        );

        expect(idPosix.confinedRelativePath, equals('d1_canonical.jpg'));
        expect(idWin.confinedRelativePath, equals('D1_CANONICAL.JPG'));
        expect(idPosix.matches(idWin), isTrue);
        expect(idEscaped.confinedRelativePath, isNull);
      },
    );

    test('fails closed on corrupt GC/retired ledger JSON (zero silent empty fallback)', () {
      expect(
        () => PendingEvidenceGcV1.parseOrEmpty('{bad json'),
        throwsA(isA<EvidenceGcLedgerCorruptException>()),
      );
      expect(
        () => RetiredEvidencePathsV1.parseOrEmpty('{"schemaVersion": 99}'),
        throwsA(isA<EvidenceGcLedgerCorruptException>()),
      );
      expect(
        () => PendingEvidenceGcV1.parseOrEmpty('   '),
        throwsA(isA<EvidenceGcLedgerCorruptException>()),
      );
      expect(PendingEvidenceGcV1.parseOrEmpty(null).tickets, isEmpty);
      expect(RetiredEvidencePathsV1.parseOrEmpty(null).entries, isEmpty);
    });

    test('capacity evaluator counts R + A against entry cap and 2 MiB byte cap without eviction', () {
      const smallEntryPolicy = EvidenceGcLedgerPolicy(
        maxRetiredEntries: 2,
        maxRetiredPayloadBytes: 2 * 1024 * 1024,
      );
      final retired = RetiredEvidencePathsV1(
        entries: [
          RetiredEvidencePathEntry(
            confinedRelativePath: 'p1.jpg',
            canonicalAbsolutePath: '/app/draft_evidence/p1.jpg',
            retiredAtUtc: nowUtc.subtract(const Duration(days: 400)),
            sourceTicketId: 't-1',
            sourceDraftId: 'd-1',
          ),
        ],
      );
      final active = PendingEvidenceGcV1(
        tickets: [
          EvidenceGcTicketV1(
            ticketId: 't-2',
            confinedRelativePath: 'p2.jpg',
            canonicalAbsolutePath: '/app/draft_evidence/p2.jpg',
            sourceDraftId: 'd-2',
            sourceFamilyId: 'fam-a',
            abandonedByActorUserId: 'adult-a',
            commitFenceEpoch: 1,
            abandonmentAuditId: 'a-2',
            status: EvidenceGcTicketStatus.tombstonedPendingUnlink,
            retirementSlotReserved: true,
            createdAtUtc: nowUtc,
          ),
        ],
      );

      // R46-01: Verify durable ownership/fencing fields roundtrip and validate strictly.
      final claimed = active.tickets.first.copyWith(
        status: EvidenceGcTicketStatus.unlinkingInProgress,
        claimOwnerWorkerId: 'gcw_boot1_1',
        claimProcessBootId: 'boot1',
        claimLeaseToken: 'gcl_tok1',
        claimFencingEpoch: 3,
        claimExpiresAtUtc: nowUtc.add(const Duration(minutes: 5)),
      );
      expect(claimed.hasCompleteClaimOwnership, isTrue);
      final parsedClaimed = EvidenceGcTicketV1.fromJson(claimed.toJson());
      expect(parsedClaimed.claimOwnerWorkerId, equals('gcw_boot1_1'));
      expect(parsedClaimed.claimProcessBootId, equals('boot1'));
      expect(parsedClaimed.claimLeaseToken, equals('gcl_tok1'));
      expect(parsedClaimed.claimFencingEpoch, equals(3));
      expect(
        parsedClaimed.claimExpiresAtUtc,
        equals(nowUtc.add(const Duration(minutes: 5))),
      );
      final cleared = parsedClaimed.copyWith(
        status: EvidenceGcTicketStatus.tombstonedPendingUnlink,
        clearClaimOwnership: true,
      );
      expect(cleared.hasCompleteClaimOwnership, isFalse);
      expect(cleared.claimOwnerWorkerId, isNull);
      expect(cleared.claimFencingEpoch, equals(3));
      expect(
        () => EvidenceGcTicketV1.fromJson({
          ...claimed.toJson(),
          'claimFencingEpoch': -1,
        }),
        throwsFormatException,
      );

      // R=1, A=1 => R+A=2 == maxRetiredEntries => active ticket t-2 is guaranteed,
      // but a 3rd candidate p3.jpg cannot reserve a slot.
      expect(
        EvidenceGcCapacityEvaluator.canGuaranteeRetirementForTicket(
          retired: retired,
          active: active,
          ticket: active.tickets.first,
          policy: smallEntryPolicy,
        ),
        isTrue,
      );
      expect(
        EvidenceGcCapacityEvaluator.canReserveSlotForNewPath(
          retired: retired,
          active: active,
          candidate: EvidencePathNormalizer.normalize(
            '/app/draft_evidence/p3.jpg',
          ),
          sourceDraftId: 'd-3',
          policy: smallEntryPolicy,
        ),
        isFalse,
      );

      // Byte ceiling enforcement even when entry count has headroom.
      const tinyBytePolicy = EvidenceGcLedgerPolicy(
        maxRetiredEntries: 5000,
        maxRetiredPayloadBytes: 260,
      );
      expect(
        EvidenceGcCapacityEvaluator.canReserveSlotForNewPath(
          retired: retired,
          active: PendingEvidenceGcV1.empty,
          candidate: EvidencePathNormalizer.normalize(
            '/app/draft_evidence/p2_very_long_filename_exceeding_byte_budget.jpg',
          ),
          sourceDraftId: 'd-2',
          policy: tinyBytePolicy,
        ),
        isFalse,
      );
    });
  });

  group(
    'WP1 Part C: SQLite Family Scoping, Full-Row CAS & Negative Matrix',
    () {
      late Directory tempDir;
      late AppDatabase db;

      setUp(() async {
        tempDir = await Directory.systemTemp.createTemp('lw_wp1_data_');
        db = AppDatabase(NativeDatabase(File('${tempDir.path}/wp1.sqlite')));
      });

      tearDown(() async {
        await db.close();
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      test('C1-02 & C1-03: listLocalDraftsForFamily enforces strict tenant isolation and discovers archived-child drafts', () async {
        await db.saveLocalDraft(
          _draft(
            id: 'd-famA-active',
            familyId: 'fam-a',
            childId: 'child-active',
            updatedAt: nowUtc,
          ),
        );
        await db.saveLocalDraft(
          _draft(
            id: 'd-famA-archived',
            familyId: 'fam-a',
            childId: 'child-archived-rls-hidden',
            dispatchState: CommandDispatchState.possiblyDispatched,
            submissionStatus: DraftSubmissionStatus.terminalError,
            lastErrorMessage: DraftRecoveryCode.format(
              DraftRecoveryCode.quarantinedUnknownOutcome,
              'ambiguous',
            ),
            updatedAt: nowUtc.add(const Duration(seconds: 5)),
          ),
        );
        await db.saveLocalDraft(
          _draft(
            id: 'd-famB',
            familyId: 'fam-b',
            childId: 'child-b',
            actorUserId: 'adult-b',
          ),
        );

        final famADrafts = await db.listLocalDraftsForFamily(familyId: 'fam-a');
        expect(
          famADrafts.map((d) => d.localDraftId).toList(),
          equals(['d-famA-archived', 'd-famA-active']),
        );

        final famBDrafts = await db.listLocalDraftsForFamily(familyId: 'fam-b');
        expect(
          famBDrafts.map((d) => d.localDraftId).toList(),
          equals(['d-famB']),
        );

        expect(await db.listLocalDraftsForFamily(familyId: ''), isEmpty);
        expect(await db.listLocalDraftsForFamily(familyId: '   '), isEmpty);

        // Family B cannot abandon Family A draft.
        final crossFamily = await db.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-famA-active',
          verifiedFamilyId: 'fam-b',
          authenticatedActorId: 'adult-b',
          expectedDraft: (await db.getLocalDraft('d-famA-active'))!,
          reason: DraftAbandonmentReason.editableDraftByOriginalActor,
          commitFenceEpoch: 1,
          now: nowUtc,
        );
        expect(
          crossFamily.status,
          equals(AbandonmentStatus.blockedFamilyMismatch),
        );
        expect(await db.getLocalDraft('d-famA-active'), isNotNull);

        // Archived-child quarantined draft remains strictly blocked from abandonment.
        final archivedQuarantined = await db.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-famA-archived',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedDraft: (await db.getLocalDraft('d-famA-archived'))!,
          reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
          commitFenceEpoch: 1,
          now: nowUtc,
        );
        expect(
          archivedQuarantined.status,
          equals(AbandonmentStatus.blockedIneligibleState),
        );
        expect(await db.getLocalDraft('d-famA-archived'), isNotNull);
      });

      test('C1-17, C1-18, C1-36: blocks ALL ineligible/quarantined/Q1/Q2 draft states and ineligible commands', () async {
        final blockedDrafts =
            <
              ({
                String label,
                LocalAssessmentDraft draft,
                DraftAbandonmentReason reason,
                AbandonmentStatus expectedStatus,
                String actor,
              })
            >[
              // Q1: ALL 5 quarantined* dispositions including pre-dispatch missing/corrupted snapshots
              (
                label: 'Q1 pre-dispatch quarantinedMissingSnapshot',
                draft: _draft(
                  id: 'd-q1-missing',
                  dispatchState: CommandDispatchState.neverDispatched,
                  submissionStatus: DraftSubmissionStatus.terminalError,
                  lastErrorMessage: DraftRecoveryCode.format(
                    DraftRecoveryCode.localSnapshotMissing,
                    'missing',
                  ),
                ),
                reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Q1 pre-dispatch quarantinedCorruptedSnapshot',
                draft: _draft(
                  id: 'd-q1-corrupt',
                  dispatchState: CommandDispatchState.neverDispatched,
                  submissionStatus: DraftSubmissionStatus.terminalError,
                  lastErrorMessage: DraftRecoveryCode.format(
                    DraftRecoveryCode.localSnapshotCorrupted,
                    'corrupt',
                  ),
                ),
                reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Q1 quarantinedConflict',
                draft: _draft(
                  id: 'd-q1-conflict',
                  dispatchState: CommandDispatchState.possiblyDispatched,
                  submissionStatus: DraftSubmissionStatus.terminalError,
                  lastErrorMessage: DraftRecoveryCode.format(
                    DraftRecoveryCode.storageContentConflict,
                    '409',
                  ),
                ),
                reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Q1 quarantinedUnknownOutcome (42501)',
                draft: _draft(
                  id: 'd-q1-42501',
                  dispatchState: CommandDispatchState.possiblyDispatched,
                  submissionStatus: DraftSubmissionStatus.terminalError,
                  lastErrorMessage: DraftRecoveryCode.format(
                    DraftRecoveryCode.ambiguous42501Outcome,
                    '42501',
                  ),
                ),
                reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Q1 quarantinedLegacyUnknown',
                draft: _draft(
                  id: 'd-q1-legacy',
                  dispatchState: CommandDispatchState.unknownLegacy,
                ),
                reason: DraftAbandonmentReason.editableDraftByOriginalActor,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Unbound actor draft',
                draft: _draft(id: 'd-unbound', actorUserId: null),
                reason: DraftAbandonmentReason.editableDraftByOriginalActor,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Waiting original actor draft',
                draft: _draft(
                  id: 'd-wait-actor',
                  lastErrorMessage: DraftRecoveryCode.format(
                    DraftRecoveryCode.waitingOriginalActor,
                    'paused',
                  ),
                ),
                reason: DraftAbandonmentReason.editableDraftByOriginalActor,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Active lease draft',
                draft: _draft(
                  id: 'd-leased',
                  leaseToken: 'lease-1',
                  leaseExpiresAt: nowUtc.add(const Duration(minutes: 5)),
                ),
                reason: DraftAbandonmentReason.editableDraftByOriginalActor,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Expired unreleased lease draft',
                draft: _draft(
                  id: 'd-expired-lease',
                  leaseToken: 'lease-old',
                  leaseExpiresAt: nowUtc.subtract(const Duration(minutes: 5)),
                ),
                reason: DraftAbandonmentReason.editableDraftByOriginalActor,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              (
                label: 'Possibly dispatched draft',
                draft: _draft(
                  id: 'd-possibly',
                  dispatchState: CommandDispatchState.possiblyDispatched,
                  submissionStatus: DraftSubmissionStatus.submittingAssessment,
                ),
                reason: DraftAbandonmentReason.editableDraftByOriginalActor,
                expectedStatus: AbandonmentStatus.blockedIneligibleState,
                actor: 'adult-a',
              ),
              // Q2: Adult A2 in same family cannot abandon Adult A1's editableDraft
              (
                label: 'Q2 Adult A2 attempting Adult A1 editableDraft',
                draft: _draft(id: 'd-q2-actor', actorUserId: 'adult-a1'),
                reason: DraftAbandonmentReason.editableDraftByOriginalActor,
                expectedStatus: AbandonmentStatus.blockedActorMismatch,
                actor: 'adult-a2',
              ),
            ];

        for (final tc in blockedDrafts) {
          await db.saveLocalDraft(tc.draft);
          final persisted = (await db.getLocalDraft(tc.draft.localDraftId))!;
          final outcome = await db.abandonDraftAtomicallyWithGc(
            localDraftId: tc.draft.localDraftId,
            verifiedFamilyId: 'fam-a',
            authenticatedActorId: tc.actor,
            expectedDraft: persisted,
            reason: tc.reason,
            commitFenceEpoch: 1,
            now: nowUtc,
          );
          expect(
            outcome.status,
            equals(tc.expectedStatus),
            reason: 'Failed case: ${tc.label}',
          );
          expect(
            await db.getLocalDraft(tc.draft.localDraftId),
            isNotNull,
            reason: 'Row must not be deleted for ${tc.label}',
          );
        }

        // Blocked reward commands: possiblyDispatched, unknownLegacy, quarantined,
        // pendingOriginalActor, active neverDispatched, leased, wrong family.
        final blockedCommands =
            <
              ({
                String label,
                PendingRewardCommand cmd,
                String familyId,
                AbandonmentStatus expected,
              })
            >[
              (
                label: 'possibly_dispatched command',
                cmd: _command(
                  id: 'cmd-possibly',
                  recoveryState: CommandRecoveryState.active,
                  dispatchState: CommandDispatchState.possiblyDispatched,
                ),
                familyId: 'fam-a',
                expected: AbandonmentStatus.blockedIneligibleState,
              ),
              (
                label: 'terminalError + possibly_dispatched command',
                cmd: _command(
                  id: 'cmd-term-possibly',
                  recoveryState: CommandRecoveryState.terminalError,
                  dispatchState: CommandDispatchState.possiblyDispatched,
                ),
                familyId: 'fam-a',
                expected: AbandonmentStatus.blockedIneligibleState,
              ),
              (
                label: 'quarantined_unknown_outcome command',
                cmd: _command(
                  id: 'cmd-quarantined',
                  recoveryState: CommandRecoveryState.quarantinedUnknownOutcome,
                  dispatchState: CommandDispatchState.possiblyDispatched,
                ),
                familyId: 'fam-a',
                expected: AbandonmentStatus.blockedIneligibleState,
              ),
              (
                label: 'pending_original_actor command',
                cmd: _command(
                  id: 'cmd-paused',
                  recoveryState: CommandRecoveryState.pendingOriginalActor,
                  dispatchState: CommandDispatchState.neverDispatched,
                ),
                familyId: 'fam-a',
                expected: AbandonmentStatus.blockedIneligibleState,
              ),
              (
                label: 'unknown_legacy command',
                cmd: _command(
                  id: 'cmd-legacy',
                  recoveryState: CommandRecoveryState.terminalError,
                  dispatchState: CommandDispatchState.unknownLegacy,
                ),
                familyId: 'fam-a',
                expected: AbandonmentStatus.blockedIneligibleState,
              ),
              (
                label: 'active neverDispatched command',
                cmd: _command(
                  id: 'cmd-active-never',
                  recoveryState: CommandRecoveryState.active,
                  dispatchState: CommandDispatchState.neverDispatched,
                ),
                familyId: 'fam-a',
                expected: AbandonmentStatus.blockedIneligibleState,
              ),
              (
                label: 'foreign family command',
                cmd: _command(id: 'cmd-foreign', familyId: 'fam-b'),
                familyId: 'fam-a',
                expected: AbandonmentStatus.blockedFamilyMismatch,
              ),
            ];

        for (final tc in blockedCommands) {
          await db.savePendingCommand(tc.cmd, now: nowUtc);
          final persisted = (await db.getPendingCommand(tc.cmd.commandId))!;
          final outcome = await db.abandonCommandAtomically(
            commandId: tc.cmd.commandId,
            verifiedFamilyId: tc.familyId,
            authenticatedActorId: 'adult-a',
            expectedCommand: persisted,
            commitFenceEpoch: 1,
            now: nowUtc,
          );
          expect(
            outcome.status,
            equals(tc.expected),
            reason: 'Failed command case: ${tc.label}',
          );
          expect(await db.getPendingCommand(tc.cmd.commandId), isNotNull);
        }
      });

      test('C1-20, C1-21, C1-22, C1-23: eligible abandonments, full-row CAS conflict, and redacted audit ring buffer', () async {
        // 1. Eligible pre-dispatch terminalPolicyDenial draft
        final deniedDraft = _draft(
          id: 'd-denied',
          dispatchState: CommandDispatchState.neverDispatched,
          submissionStatus: DraftSubmissionStatus.terminalError,
          lastErrorMessage: DraftRecoveryCode.format(
            DraftRecoveryCode.terminalPolicyDenial,
            '42501 before upload',
          ),
        );
        await db.saveLocalDraft(deniedDraft);
        final persistedDenied = (await db.getLocalDraft('d-denied'))!;

        // Modify a single column in expected -> full 30-col CAS conflict!
        final casMismatch = await db.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-denied',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedDraft: persistedDenied.copyWith(title: 'Stale Title'),
          reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
          commitFenceEpoch: 3,
          now: nowUtc,
        );
        expect(
          casMismatch.status,
          equals(AbandonmentStatus.concurrencyConflict),
        );
        expect(await db.getLocalDraft('d-denied'), isNotNull);

        // Exact match succeeds + writes redacted audit.
        final abandonedDenied = await db.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-denied',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedDraft: persistedDenied,
          reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
          commitFenceEpoch: 3,
          now: nowUtc,
        );
        expect(abandonedDenied.isAbandoned, isTrue);
        expect(await db.getLocalDraft('d-denied'), isNull);

        // 2. Eligible confirmedCommitted local cache draft
        final confirmedDraft = _draft(
          id: 'd-confirmed',
          dispatchState: CommandDispatchState.confirmedCommitted,
          submissionStatus: DraftSubmissionStatus.draft,
          serverAssessmentId: 'srv-assess-1',
          sha256Checksum: validSha256,
        );
        await db.saveLocalDraft(confirmedDraft);
        final persistedConfirmed = (await db.getLocalDraft('d-confirmed'))!;
        final abandonedConfirmed = await db.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-confirmed',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedDraft: persistedConfirmed,
          reason: DraftAbandonmentReason.confirmedSubmittedLocalCache,
          commitFenceEpoch: 4,
          now: nowUtc,
        );
        expect(abandonedConfirmed.isAbandoned, isTrue);
        expect(await db.getLocalDraft('d-confirmed'), isNull);

        // 3. Eligible pre-dispatch terminalError command + 19-col CAS conflict check
        final cmd = _command(
          id: 'cmd-term-ok',
          recoveryState: CommandRecoveryState.terminalError,
          dispatchState: CommandDispatchState.neverDispatched,
        );
        await db.savePendingCommand(cmd, now: nowUtc);
        final persistedCmd = (await db.getPendingCommand('cmd-term-ok'))!;

        final cmdCasConflict = await db.abandonCommandAtomically(
          commandId: 'cmd-term-ok',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedCommand: persistedCmd.copyWith(retryCount: 99),
          commitFenceEpoch: 5,
          now: nowUtc,
        );
        expect(
          cmdCasConflict.status,
          equals(AbandonmentStatus.concurrencyConflict),
        );
        expect(await db.getPendingCommand('cmd-term-ok'), isNotNull);

        final cmdAbandoned = await db.abandonCommandAtomically(
          commandId: 'cmd-term-ok',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedCommand: persistedCmd,
          commitFenceEpoch: 5,
          now: nowUtc,
        );
        expect(cmdAbandoned.isAbandoned, isTrue);
        expect(await db.getPendingCommand('cmd-term-ok'), isNull);

        // Verify redacted audit log contains all 3 entries and ZERO raw paths/tokens.
        final rawAudit = await db.readMetadata(
          EvidenceGcMetadataKeys.lastManualRecoveryAuditV1,
        );
        expect(rawAudit, isNotNull);
        final auditLog = ManualRecoveryAuditLogV1.parseOrEmpty(rawAudit);
        expect(auditLog.entries.length, equals(3));
        expect(auditLog.entries.map((e) => e.recordId), [
          'd-denied',
          'd-confirmed',
          'cmd-term-ok',
        ]);
        expect(rawAudit, isNot(contains('draft_evidence')));
      });

      test('In-memory TestLocalDraftStore & InMemoryPendingRewardCommandStore mirror WP1 rules', () async {
        final meta = InMemoryLocalMetadataStore();
        final draftStore = TestLocalDraftStore(metadataStore: meta);
        final cmdStore = InMemoryPendingRewardCommandStore(metadataStore: meta);

        final d = _draft(
          id: 'd-mem-1',
          familyId: 'fam-a',
          actorUserId: 'adult-a',
        );
        await draftStore.saveLocalDraft(d);
        expect(
          (await draftStore.listLocalDraftsForFamily(familyId: 'fam-a')).length,
          equals(1),
        );
        expect(
          await draftStore.listLocalDraftsForFamily(familyId: 'fam-b'),
          isEmpty,
        );

        final outcome = await draftStore.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-mem-1',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedDraft: d,
          reason: DraftAbandonmentReason.editableDraftByOriginalActor,
          commitFenceEpoch: 1,
          now: nowUtc,
        );
        expect(outcome.isAbandoned, isTrue);

        final cmd = _command(id: 'cmd-mem-1');
        await cmdStore.savePendingCommand(cmd, now: nowUtc);
        final persisted = (await cmdStore.getPendingCommand('cmd-mem-1'))!;
        final cmdOutcome = await cmdStore.abandonCommandAtomically(
          commandId: 'cmd-mem-1',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedCommand: persisted,
          commitFenceEpoch: 1,
          now: nowUtc,
        );
        expect(cmdOutcome.isAbandoned, isTrue);
      });
    },
  );

  group('WP1 Part D: Frozen export_family_data_json Client Adapter', () {
    test('calls public.export_family_data_json and validates export_version == 1 and family.id', () async {
      final httpClient = _FakeExportHttpClient(
        handler: (req, body) async {
          expect(
            req.url.path,
            endsWith('/rest/v1/rpc/export_family_data_json'),
          );
          expect(jsonDecode(body), equals({'p_family_id': 'fam-export-1'}));
          return http.Response(
            jsonEncode({
              'export_version': 1,
              'exported_at': '2026-11-30T12:00:00Z',
              'family': {'id': 'fam-export-1', 'name': 'Alpha Family'},
              'children': const <Object>[],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        },
      );
      final client = SupabaseClient(
        'https://test.supabase.co',
        'anon-key',
        httpClient: httpClient,
      );
      addTearDown(client.dispose);

      final repo = SupabaseFamilyRepository(client);
      final payload = await repo.exportFamilyDataJson(FamilyId('fam-export-1'));
      expect(payload['export_version'], equals(1));
      expect((payload['family'] as Map)['id'], equals('fam-export-1'));
      expect(httpClient.recorded.length, equals(1));
    });

    test(
      'fails closed on unexpected export_version or mismatched family.id',
      () async {
        final badFamilyClient = _FakeExportHttpClient(
          handler: (req, body) async => http.Response(
            jsonEncode({
              'export_version': 1,
              'family': {'id': 'fam-other-999'},
            }),
            200,
            headers: {'content-type': 'application/json'},
          ),
        );
        final supa1 = SupabaseClient(
          'https://test.supabase.co',
          'anon-key',
          httpClient: badFamilyClient,
        );
        addTearDown(supa1.dispose);
        final repo1 = SupabaseFamilyRepository(supa1);
        await expectLater(
          () => repo1.exportFamilyDataJson(FamilyId('fam-expected-1')),
          throwsStateError,
        );

        final badVersionClient = _FakeExportHttpClient(
          handler: (req, body) async => http.Response(
            jsonEncode({
              'export_version': 2,
              'family': {'id': 'fam-expected-1'},
            }),
            200,
            headers: {'content-type': 'application/json'},
          ),
        );
        final supa2 = SupabaseClient(
          'https://test.supabase.co',
          'anon-key',
          httpClient: badVersionClient,
        );
        addTearDown(supa2.dispose);
        final repo2 = SupabaseFamilyRepository(supa2);
        await expectLater(
          () => repo2.exportFamilyDataJson(FamilyId('fam-expected-1')),
          throwsFormatException,
        );
      },
    );
  });
}
