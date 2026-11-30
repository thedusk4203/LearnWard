import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learnward/app/bootstrap/app_config.dart';
import 'package:learnward/app/bootstrap/app_providers.dart';
import 'package:learnward/app/bootstrap/cold_start_containment_bootstrap.dart';
import 'package:learnward/app/bootstrap/in_memory_repositories.dart'
    as mobile_mem;
import 'package:learnward/features/assessments/services/local_evidence_file_store.dart';
import 'package:learnward/features/shared_device/domain/parent_gate_service.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_data/learnward_data.dart';
import 'package:learnward_domain/learnward_domain.dart';
import 'package:learnward_test_support/learnward_test_support.dart';
import 'package:path/path.dart' as p;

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

/// Minimal valid JPEG bytes (starts with FF D8 FF E0).
List<int> _jpegBytes(int tag) => <int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
  0x49,
  0x46,
  tag & 0xFF,
  (tag >> 8) & 0xFF,
  0xFF,
  0xD9,
];

/// Minimal valid PNG bytes (starts with 89 50 4E 47 0D 0A 1A 0A).
List<int> _pngBytes(int tag) => <int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  tag & 0xFF,
  (tag >> 8) & 0xFF,
];

AppDatabase _openHardenedDb(
  File sqliteFile,
  DefaultLocalEvidenceFileStore fileStore, {
  EvidenceGcLedgerPolicy gcLedgerPolicy = const EvidenceGcLedgerPolicy(),
}) {
  return AppDatabase(
    NativeDatabase(sqliteFile),
    evidenceIntegrityValidator: FileBackedEvidenceWriterIntegrityValidator(
      fileStore: fileStore,
    ),
    requireEvidenceIntegrityValidator: true,
    gcLedgerPolicy: gcLedgerPolicy,
  );
}

LocalAssessmentDraft _buildDraft({
  required String id,
  required DateTime nowUtc,
  String familyId = 'fam-a',
  String childId = 'child-a',
  String actorUserId = 'adult-a',
  String? localPhotoPath,
  String? localCompressedPhotoPath,
  String? sha256Checksum,
  CommandDispatchState dispatchState = CommandDispatchState.neverDispatched,
  DraftSubmissionStatus submissionStatus = DraftSubmissionStatus.draft,
  String? lastErrorMessage,
  String? serverAssessmentId,
}) {
  return LocalAssessmentDraft(
    localDraftId: id,
    familyId: familyId,
    childId: childId,
    createCommandId: 'cmd-create-$id',
    submitCommandId: 'cmd-submit-$id',
    evidenceId: localCompressedPhotoPath != null ? 'ev-$id' : null,
    subjectKey: SubjectKey.math,
    subject: 'Math',
    title: 'Worksheet $id',
    assessmentType: 'homework',
    difficulty: 'medium',
    rawScore: 10,
    maxScore: 10,
    occurredAt: nowUtc,
    updatedAt: nowUtc,
    actorUserId: actorUserId,
    actorRole: 'owner',
    localPhotoPath: localPhotoPath,
    localCompressedPhotoPath: localCompressedPhotoPath,
    sha256Checksum: sha256Checksum,
    dispatchState: dispatchState,
    submissionStatus: submissionStatus,
    lastErrorMessage: lastErrorMessage,
    serverAssessmentId: serverAssessmentId,
  );
}

void main() {
  setUpAll(() {
    _ensureSqliteInitialized();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  final nowUtc = DateTime.utc(2026, 11, 30, 12, 0);

  group(
    'WP1 Confined Export Reader & Legacy 4B-0 Preservation (C1-13, C1-27)',
    () {
      late Directory tempDir;
      late DefaultLocalEvidenceFileStore fileStore;

      setUp(() async {
        tempDir = await Directory.systemTemp.createTemp('lw_wp1_confined_');
        fileStore = DefaultLocalEvidenceFileStore(
          baseDirectory: tempDir,
          clock: () => nowUtc,
        );
      });

      tearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      test('C1-13: readConfinedEvidenceForExport validates JPEG/PNG inside draft_evidence/ and rejects traversal, symlinks, missing, and corrupt files', () async {
        final jpgPath = await fileStore.saveDurableEvidence(
          localDraftId: 'd-jpg',
          bytes: _jpegBytes(1),
          mediaType: 'image/jpeg',
        );
        final pngPath = await fileStore.saveDurableEvidence(
          localDraftId: 'd-png',
          bytes: _pngBytes(2),
          mediaType: 'image/png',
        );

        final jpgRead = await fileStore.readConfinedEvidenceForExport(jpgPath);
        expect(jpgRead.isOk, isTrue);
        expect(jpgRead.mediaType, equals('image/jpeg'));
        expect(jpgRead.sha256Checksum, equals(computeSha256Hex(_jpegBytes(1))));

        final pngRead = await fileStore.readConfinedEvidenceForExport(pngPath);
        expect(pngRead.isOk, isTrue);
        expect(pngRead.mediaType, equals('image/png'));

        // Outside draft_evidence/ traversal rejected with zero external bytes read.
        final secretFile = File(p.join(tempDir.path, 'app.sqlite'))
          ..writeAsBytesSync(_jpegBytes(99));
        final traversalRead = await fileStore.readConfinedEvidenceForExport(
          p.join(tempDir.path, 'draft_evidence', '..', 'app.sqlite'),
        );
        expect(
          traversalRead.status,
          equals(ConfinedEvidenceExportReadStatus.outOfBoundsOrSymlink),
        );
        expect(traversalRead.bytes, isNull);

        // Direct outside file rejected.
        final outsideRead = await fileStore.readConfinedEvidenceForExport(
          secretFile.path,
        );
        expect(
          outsideRead.status,
          equals(ConfinedEvidenceExportReadStatus.outOfBoundsOrSymlink),
        );

        // Missing confined file returns missingOnDisk.
        final missingRead = await fileStore.readConfinedEvidenceForExport(
          p.join(tempDir.path, 'draft_evidence', 'does_not_exist.jpg'),
        );
        expect(
          missingRead.status,
          equals(ConfinedEvidenceExportReadStatus.missingOnDisk),
        );

        // Corrupt non-image file inside draft_evidence/ rejected.
        final corruptFile = File(
          p.join(tempDir.path, 'draft_evidence', 'not_an_image.jpg'),
        )..writeAsStringSync('plain-text-not-jpeg');
        final corruptRead = await fileStore.readConfinedEvidenceForExport(
          corruptFile.path,
        );
        expect(
          corruptRead.status,
          equals(
            ConfinedEvidenceExportReadStatus.corruptedOrUnsupportedMediaType,
          ),
        );

        // Symlink escape rejected when platform permits symlink creation.
        final linkPath = p.join(
          tempDir.path,
          'draft_evidence',
          'escape_link.jpg',
        );
        var symlinkCreated = false;
        try {
          Link(linkPath).createSync(secretFile.path);
          symlinkCreated = true;
        } on FileSystemException {
          symlinkCreated = false;
        }
        if (symlinkCreated) {
          final linkRead = await fileStore.readConfinedEvidenceForExport(
            linkPath,
          );
          expect(
            linkRead.status,
            equals(ConfinedEvidenceExportReadStatus.outOfBoundsOrSymlink),
          );
          expect(linkRead.bytes, isNull);
        }
      });

      test('C1-27: legacy 4B-0 delete* remain preservedConservative and GC fails closed when writer fence is inactive', () async {
        final jpgPath = await fileStore.saveDurableEvidence(
          localDraftId: 'd-legacy-4b0',
          bytes: _jpegBytes(7),
          mediaType: 'image/jpeg',
        );
        final unhardenedDb = AppDatabase(
          NativeDatabase(File(p.join(tempDir.path, 'unhardened.sqlite'))),
        );
        addTearDown(unhardenedDb.close);

        await fileStore.deleteDurableEvidence(jpgPath);
        await fileStore.deleteEvidence(jpgPath);
        final legacyResult = await fileStore.deleteEvidenceIfUnreferenced(
          filePath: jpgPath,
          draftStore: unhardenedDb,
        );
        expect(
          legacyResult.status,
          equals(EvidenceFileDeletionStatus.preservedConservative),
        );
        expect(File(jpgPath).existsSync(), isTrue);

        // Even with a minted ticket, executeCommittedGcTicket fails closed to
        // preservedConservative when draftStore lacks EvidenceWriterIntegrityValidator.
        final gcRes = await fileStore.executeCommittedGcTicket(
          ticketId: 'any-ticket',
          metadataStore: unhardenedDb,
          draftStore: unhardenedDb,
        );
        expect(
          gcRes.status,
          equals(EvidenceGcExecutionStatus.preservedConservative),
        );
        expect(File(jpgPath).existsSync(), isTrue);
      });
    },
  );

  group('WP1 Two-Connection SQLite Tombstone, Retirement, Crash & Capacity Suite (C1-25, C1-26, C1-31, C1-37..C1-41)', () {
    late Directory tempDir;
    late File sqliteFile;
    late DefaultLocalEvidenceFileStore fileStore;
    late List<AppDatabase> openDbs;

    AppDatabase trackDb(AppDatabase db) {
      openDbs.add(db);
      return db;
    }

    setUp(() async {
      openDbs = [];
      tempDir = await Directory.systemTemp.createTemp('lw_wp1_sqlite_gc_');
      sqliteFile = File(p.join(tempDir.path, 'learnward_wp1.sqlite'));
      fileStore = DefaultLocalEvidenceFileStore(
        baseDirectory: tempDir,
        clock: () => nowUtc,
      );
    });

    tearDown(() async {
      for (final d in openDbs) {
        try {
          await d.close();
        } catch (_) {}
      }
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('C1-26: cross-connection concurrent writer (saveLocalDraft & registerOrUpdateDraftIfUnchanged) vs physical GC', () async {
      final db1 = trackDb(_openHardenedDb(sqliteFile, fileStore));
      final db2 = trackDb(_openHardenedDb(sqliteFile, fileStore));

      // (a) Post-ref-check / pre-unlink race: db2 tries to reference P_orig and P_canon
      //     from an independent connection during onPreUnlinkForTest -> REJECTED!
      final origPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-c126',
        bytes: _jpegBytes(11),
        mediaType: 'image/jpeg',
      );
      final canonSnap = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-c126',
        bytes: _pngBytes(12),
      );
      final d1 = _buildDraft(
        id: 'd-c126',
        nowUtc: nowUtc,
        localPhotoPath: origPath,
        localCompressedPhotoPath: canonSnap.filePath,
        sha256Checksum: canonSnap.sha256Checksum,
        dispatchState: CommandDispatchState.confirmedCommitted,
        serverAssessmentId: 'srv-c126',
      );
      await db1.saveLocalDraft(d1);

      final persisted = (await db1.getLocalDraft('d-c126'))!;
      final abandon = await db1.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-c126',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: persisted,
        reason: DraftAbandonmentReason.confirmedSubmittedLocalCache,
        commitFenceEpoch: 1,
        now: nowUtc,
      );
      expect(abandon.isAbandoned, isTrue);
      expect(abandon.mintedTicketIds.length, equals(2));

      var saveRejectedInPreUnlink = false;
      var casRejectedInPreUnlink = false;
      for (final ticketId in abandon.mintedTicketIds) {
        final gcRes = await fileStore.executeCommittedGcTicket(
          ticketId: ticketId,
          metadataStore: db1,
          draftStore: db1,
          onPreUnlinkForTest: (ticket) async {
            final competingOrig = _buildDraft(
              id: 'd-racer-save-${ticket.ticketId}',
              nowUtc: nowUtc,
              localPhotoPath: ticket.canonicalAbsolutePath,
            );
            try {
              await db2.saveLocalDraft(competingOrig);
            } on LocalEvidenceReferenceInvalidException catch (e) {
              expect(
                e.code,
                equals(
                  LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
                ),
              );
              saveRejectedInPreUnlink = true;
            }
            final casRes = await db2.registerOrUpdateDraftIfUnchanged(
              expected: null,
              desired: _buildDraft(
                id: 'd-racer-cas-${ticket.ticketId}',
                nowUtc: nowUtc,
                localPhotoPath: ticket.canonicalAbsolutePath,
              ),
              now: nowUtc,
            );
            expect(casRes.isSuccess, isFalse);
            expect(
              casRes.reason,
              equals(
                LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
              ),
            );
            casRejectedInPreUnlink = true;
          },
        );
        expect(gcRes.status, equals(EvidenceGcExecutionStatus.deleted));
        expect(gcRes.retired, isTrue);
      }
      expect(saveRejectedInPreUnlink, isTrue);
      expect(casRejectedInPreUnlink, isTrue);
      expect(File(origPath).existsSync(), isFalse);
      expect(File(canonSnap.filePath).existsSync(), isFalse);

      // (b) Pre-abandonment reference on db2 -> db1 sees count == 1, mints 0 tickets, preserves file!
      final sharedPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-shared',
        bytes: _jpegBytes(13),
        mediaType: 'image/jpeg',
      );
      final dShared1 = _buildDraft(
        id: 'd-shared-1',
        nowUtc: nowUtc,
        localPhotoPath: sharedPath,
      );
      final dShared2 = _buildDraft(
        id: 'd-shared-2',
        nowUtc: nowUtc,
        localPhotoPath: sharedPath,
      );
      await db1.saveLocalDraft(dShared1);
      await db2.saveLocalDraft(dShared2);

      final abandonShared = await db1.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-shared-1',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: (await db1.getLocalDraft('d-shared-1'))!,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        commitFenceEpoch: 2,
        now: nowUtc,
      );
      expect(abandonShared.isAbandoned, isTrue);
      expect(abandonShared.mintedTicketIds, isEmpty);
      expect(
        abandonShared.gcDisposition,
        equals(EvidenceGcDisposition.preservedReferenced),
      );
      expect(File(sharedPath).existsSync(), isTrue);
    });

    test('C1-25 & C1-31: unlink I/O failure reverts ticket; forged/mismatched/concurrent sweeps & crash-between-unlink-and-finalize resolve idempotently', () async {
      final db1 = trackDb(_openHardenedDb(sqliteFile, fileStore));
      final db2 = trackDb(_openHardenedDb(sqliteFile, fileStore));
      final fileStore2 = DefaultLocalEvidenceFileStore(
        baseDirectory: tempDir,
        clock: () => nowUtc,
      );

      // 1. Forged / non-existent ticketId -> rejectedMissingOrInvalidTicket
      final forged = await fileStore.executeCommittedGcTicket(
        ticketId: 'non-existent-ticket-id',
        metadataStore: db1,
        draftStore: db1,
      );
      expect(
        forged.status,
        equals(EvidenceGcExecutionStatus.rejectedMissingOrInvalidTicket),
      );

      // 2. C1-25: Unlink I/O error reverts ticket to tombstoned_pending_unlink (still blocking!), then succeeds on retry.
      final ioPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-c125',
        bytes: _jpegBytes(25),
        mediaType: 'image/jpeg',
      );
      final dIo = _buildDraft(
        id: 'd-c125',
        nowUtc: nowUtc,
        localPhotoPath: ioPath,
      );
      await db1.saveLocalDraft(dIo);
      final abandonIo = await db1.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-c125',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: (await db1.getLocalDraft('d-c125'))!,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        commitFenceEpoch: 1,
        now: nowUtc,
      );
      final ioTicketId = abandonIo.mintedTicketIds.single;

      final failRes = await fileStore.executeCommittedGcTicket(
        ticketId: ioTicketId,
        metadataStore: db1,
        draftStore: db1,
        unlinkFileOverrideForTest: (_) async =>
            throw const FileSystemException('Simulated EIO'),
      );
      expect(failRes.status, equals(EvidenceGcExecutionStatus.deletionFailed));
      expect(File(ioPath).existsSync(), isTrue);

      final pendingAfterIo = PendingEvidenceGcV1.parseOrEmpty(
        await db1.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
      );
      expect(
        pendingAfterIo.findByTicketId(ioTicketId)?.status,
        equals(EvidenceGcTicketStatus.tombstonedPendingUnlink),
      );
      expect(
        pendingAfterIo.findByTicketId(ioTicketId)?.attemptCount,
        equals(1),
      );
      // Writer STILL blocked while reverted ticket exists!
      await expectLater(
        () => db2.saveLocalDraft(
          _buildDraft(
            id: 'd-c125-reattach',
            nowUtc: nowUtc,
            localPhotoPath: ioPath,
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
          ),
        ),
      );

      // Retry unlinks cleanly and retires path.
      final retryOk = await fileStore.executeCommittedGcTicket(
        ticketId: ioTicketId,
        metadataStore: db1,
        draftStore: db1,
      );
      expect(retryOk.status, equals(EvidenceGcExecutionStatus.deleted));
      expect(retryOk.retired, isTrue);
      expect(File(ioPath).existsSync(), isFalse);

      // Consumed ticket rejected.
      final consumed = await fileStore.executeCommittedGcTicket(
        ticketId: ioTicketId,
        metadataStore: db1,
        draftStore: db1,
      );
      expect(
        consumed.status,
        equals(EvidenceGcExecutionStatus.rejectedMissingOrInvalidTicket),
      );

      // 3. Path-mismatched ticket rejected (0 unlink).
      final mismatchPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-mismatch',
        bytes: _jpegBytes(31),
        mediaType: 'image/jpeg',
      );
      final badTicket = EvidenceGcTicketV1(
        ticketId: 't-path-mismatch',
        confinedRelativePath: 'some_other_file.jpg',
        canonicalAbsolutePath: EvidencePathNormalizer.canonicalizeLexicalPath(
          mismatchPath,
        ),
        sourceDraftId: 'd-mismatch',
        sourceFamilyId: 'fam-a',
        abandonedByActorUserId: 'adult-a',
        commitFenceEpoch: 1,
        abandonmentAuditId: 'audit-bad',
        status: EvidenceGcTicketStatus.tombstonedPendingUnlink,
        retirementSlotReserved: true,
        createdAtUtc: nowUtc,
      );
      await db1.writeMetadata(
        key: EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        value: PendingEvidenceGcV1(tickets: [badTicket]).toJsonString(),
        updatedAt: nowUtc,
      );
      final mismatchRes = await fileStore.executeCommittedGcTicket(
        ticketId: 't-path-mismatch',
        metadataStore: db1,
        draftStore: db1,
      );
      expect(
        mismatchRes.status,
        equals(EvidenceGcExecutionStatus.rejectedTicketPathMismatch),
      );
      expect(File(mismatchPath).existsSync(), isTrue);

      // Clear synthetic bad ticket before next sub-case.
      await db1.writeMetadata(
        key: EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        value: PendingEvidenceGcV1.empty.toJsonString(),
        updatedAt: nowUtc,
      );

      // 4. Overlapping concurrent sweeps on SAME ticket -> single CAS winner.
      final racePath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-race-same',
        bytes: _jpegBytes(32),
        mediaType: 'image/jpeg',
      );
      await db1.saveLocalDraft(
        _buildDraft(
          id: 'd-race-same',
          nowUtc: nowUtc,
          localPhotoPath: racePath,
        ),
      );
      final abandonRace = await db1.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-race-same',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: (await db1.getLocalDraft('d-race-same'))!,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        commitFenceEpoch: 1,
        now: nowUtc,
      );
      final raceTicketId = abandonRace.mintedTicketIds.single;

      final w1Claimed = Completer<void>();
      final releaseW1 = Completer<void>();
      final w1Future = fileStore.executeCommittedGcTicket(
        ticketId: raceTicketId,
        metadataStore: db1,
        draftStore: db1,
        onPreUnlinkForTest: (_) async {
          w1Claimed.complete();
          await releaseW1.future;
        },
      );
      await w1Claimed.future;

      final w2Res = await fileStore2.executeCommittedGcTicket(
        ticketId: raceTicketId,
        metadataStore: db2,
        draftStore: db2,
      );
      releaseW1.complete();
      final w1Res = await w1Future;

      expect(w1Res.status, equals(EvidenceGcExecutionStatus.deleted));
      expect(
        w2Res.status,
        equals(EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker),
      );
      expect(File(racePath).existsSync(), isFalse);

      // 5. Simulated process crash BETWEEN File.deleteSync() and L3 finalization + DB reopen!
      final crashPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-crash-l3',
        bytes: _jpegBytes(33),
        mediaType: 'image/jpeg',
      );
      await db1.saveLocalDraft(
        _buildDraft(
          id: 'd-crash-l3',
          nowUtc: nowUtc,
          localPhotoPath: crashPath,
        ),
      );
      final abandonCrash = await db1.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-crash-l3',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: (await db1.getLocalDraft('d-crash-l3'))!,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        commitFenceEpoch: 1,
        now: nowUtc,
      );
      final crashTicketId = abandonCrash.mintedTicketIds.single;

      final crashRes = await fileStore.executeCommittedGcTicket(
        ticketId: crashTicketId,
        metadataStore: db1,
        draftStore: db1,
        onAfterUnlinkBeforeFinalizeForTest: (_) async {
          throw StateError('Simulated process kill after unlink before L3!');
        },
      );
      expect(crashRes.status, equals(EvidenceGcExecutionStatus.deletionFailed));
      expect(File(crashPath).existsSync(), isFalse);

      // Close both DB connections to simulate full process death & restart.
      await db1.close();
      await db2.close();

      final reopened = trackDb(_openHardenedDb(sqliteFile, fileStore));

      // Ticket MUST remain unlinking_in_progress blocking writers after restart!
      final pendingAfterRestart = PendingEvidenceGcV1.parseOrEmpty(
        await reopened.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
      );
      expect(
        pendingAfterRestart.findByTicketId(crashTicketId)?.status,
        equals(EvidenceGcTicketStatus.unlinkingInProgress),
      );
      await expectLater(
        () => reopened.saveLocalDraft(
          _buildDraft(
            id: 'd-crash-reattach',
            nowUtc: nowUtc,
            localPhotoPath: crashPath,
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
          ),
        ),
      );

      // Restart recovery executes ticket idempotently -> alreadyAbsent + retired!
      final recovered = await fileStore.executeCommittedGcTicket(
        ticketId: crashTicketId,
        metadataStore: reopened,
        draftStore: reopened,
        allowResumeInProgress: true,
      );
      expect(recovered.status, equals(EvidenceGcExecutionStatus.alreadyAbsent));
      expect(recovered.retired, isTrue);

      final pendingFinal = PendingEvidenceGcV1.parseOrEmpty(
        await reopened.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
      );
      expect(pendingFinal.findByTicketId(crashTicketId), isNull);

      final retiredFinal = RetiredEvidencePathsV1.parseOrEmpty(
        await reopened.readMetadata(
          EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        ),
      );
      expect(
        retiredFinal.matchesIdentity(
          EvidencePathNormalizer.normalize(crashPath),
        ),
        isTrue,
      );
    });

    test('C1-37, C1-38, C1-39: post-GC stale reattachment, SQLite reopen, concurrent T_unlink->T_finalize writers, same-path recreation & writer file integrity', () async {
      final db1 = trackDb(_openHardenedDb(sqliteFile, fileStore));
      final db2 = trackDb(_openHardenedDb(sqliteFile, fileStore));

      final origPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-c137',
        bytes: _jpegBytes(37),
        mediaType: 'image/jpeg',
      );
      final canonSnap = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-c137',
        bytes: _pngBytes(38),
      );
      final d1 = _buildDraft(
        id: 'd-c137',
        nowUtc: nowUtc,
        localPhotoPath: origPath,
        localCompressedPhotoPath: canonSnap.filePath,
        sha256Checksum: canonSnap.sha256Checksum,
        dispatchState: CommandDispatchState.confirmedCommitted,
        serverAssessmentId: 'srv-c137',
      );
      await db1.saveLocalDraft(d1);
      final staleD1Snapshot = (await db1.getLocalDraft('d-c137'))!;

      final abandon = await db1.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-c137',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: staleD1Snapshot,
        reason: DraftAbandonmentReason.confirmedSubmittedLocalCache,
        commitFenceEpoch: 1,
        now: nowUtc,
      );
      expect(abandon.mintedTicketIds.length, equals(2));

      // C1-38: Fire concurrent writers on db2 at BOTH onPreUnlinkForTest AND
      // onAfterUnlinkBeforeFinalizeForTest AND immediately post-L3.
      for (final ticketId in abandon.mintedTicketIds) {
        final res = await fileStore.executeCommittedGcTicket(
          ticketId: ticketId,
          metadataStore: db1,
          draftStore: db1,
          onPreUnlinkForTest: (t) async {
            final casPre = await db2.registerOrUpdateDraftIfUnchanged(
              expected: null,
              desired: _buildDraft(
                id: 'd-pre-${t.ticketId}',
                nowUtc: nowUtc,
                localPhotoPath: t.canonicalAbsolutePath,
              ),
              now: nowUtc,
            );
            expect(casPre.isSuccess, isFalse);
            expect(
              casPre.reason,
              equals(
                LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
              ),
            );
          },
          onAfterUnlinkBeforeFinalizeForTest: (t) async {
            final casMid = await db2.registerOrUpdateDraftIfUnchanged(
              expected: null,
              desired: _buildDraft(
                id: 'd-mid-${t.ticketId}',
                nowUtc: nowUtc,
                localPhotoPath: t.canonicalAbsolutePath,
              ),
              now: nowUtc,
            );
            expect(casMid.isSuccess, isFalse);
            expect(
              casMid.reason,
              equals(
                LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
              ),
            );
          },
        );
        expect(res.status, equals(EvidenceGcExecutionStatus.deleted));
        expect(res.retired, isTrue);
      }

      // Close and reopen file-backed SQLite (C1-37).
      await db1.close();
      await db2.close();
      final reopened = trackDb(_openHardenedDb(sqliteFile, fileStore));

      // C1-37(a): Reattaching retired P_orig or P_canon fails closed on both writers.
      for (final path in [origPath, canonSnap.filePath]) {
        await expectLater(
          () => reopened.saveLocalDraft(
            _buildDraft(
              id: 'd-reattach-save',
              nowUtc: nowUtc,
              localPhotoPath: path,
            ),
          ),
          throwsA(
            isA<LocalEvidenceReferenceInvalidException>().having(
              (e) => e.code,
              'code',
              LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc,
            ),
          ),
        );
        final casPost = await reopened.registerOrUpdateDraftIfUnchanged(
          expected: null,
          desired: _buildDraft(
            id: 'd-reattach-cas',
            nowUtc: nowUtc,
            localPhotoPath: path,
          ),
          now: nowUtc,
        );
        expect(casPost.isSuccess, isFalse);
        expect(
          casPost.reason,
          equals(LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc),
        );
      }

      // C1-37(b): Stale editor holding pre-abandonment editable draft fails CAS (notFound)
      //           and stale confirmed draft fails saveLocalDraft (evidence_path_retired_after_gc).
      final staleEditableView = _buildDraft(
        id: 'd-c137',
        nowUtc: nowUtc,
        localPhotoPath: origPath,
      );
      final staleCas = await reopened.registerOrUpdateDraftIfUnchanged(
        expected: staleEditableView,
        desired: staleEditableView.copyWith(title: 'Edited Stale'),
        now: nowUtc,
      );
      expect(staleCas.status, equals(DraftCasStatus.notFound));
      await expectLater(
        () => reopened.saveLocalDraft(staleD1Snapshot),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc,
          ),
        ),
      );
      expect(
        await reopened.listLocalDraftsForFamily(familyId: 'fam-a'),
        isEmpty,
      );

      // C1-39(a): Externally recreating valid JPEG/PNG at retired P_orig AND P_canon STILL rejected!
      File(origPath).writeAsBytesSync(_jpegBytes(90));
      File(canonSnap.filePath).writeAsBytesSync(_pngBytes(91));
      await expectLater(
        () => reopened.saveLocalDraft(
          _buildDraft(
            id: 'd-recreated-orig',
            nowUtc: nowUtc,
            localPhotoPath: origPath,
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc,
          ),
        ),
      );
      final recreatedCanonCas = await reopened.registerOrUpdateDraftIfUnchanged(
        expected: null,
        desired: _buildDraft(
          id: 'd-recreated-canon',
          nowUtc: nowUtc,
          localCompressedPhotoPath: canonSnap.filePath,
          sha256Checksum: computeSha256Hex(_pngBytes(91)),
        ),
        now: nowUtc,
      );
      expect(recreatedCanonCas.isSuccess, isFalse);
      expect(
        recreatedCanonCas.reason,
        equals(LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc),
      );

      // C1-39(b): Unretired missing, corrupt, out-of-bounds, and SHA-256-mismatched files rejected!
      final missingPath = p.join(
        tempDir.path,
        'draft_evidence',
        'never_created_missing.jpg',
      );
      await expectLater(
        () => reopened.saveLocalDraft(
          _buildDraft(
            id: 'd-missing-disk',
            nowUtc: nowUtc,
            localPhotoPath: missingPath,
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidenceFileMissingOnDisk,
          ),
        ),
      );

      final badBytesFile = File(
        p.join(tempDir.path, 'draft_evidence', 'corrupt_magic.jpg'),
      )..writeAsStringSync('not-an-image');
      final corruptCas = await reopened.registerOrUpdateDraftIfUnchanged(
        expected: null,
        desired: _buildDraft(
          id: 'd-corrupt-magic',
          nowUtc: nowUtc,
          localPhotoPath: badBytesFile.path,
        ),
        now: nowUtc,
      );
      expect(corruptCas.isSuccess, isFalse);
      expect(
        corruptCas.reason,
        equals(LocalEvidenceReferenceInvalidCode.evidenceFileCorrupted),
      );

      final validCanon = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-sha-mismatch',
        bytes: _jpegBytes(44),
      );
      const wrongSha =
          'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      await expectLater(
        () => reopened.saveLocalDraft(
          _buildDraft(
            id: 'd-sha-mismatch',
            nowUtc: nowUtc,
            localCompressedPhotoPath: validCanon.filePath,
            sha256Checksum: wrongSha,
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidenceSha256Mismatch,
          ),
        ),
      );
      expect(
        await reopened.listLocalDraftsForFamily(familyId: 'fam-a'),
        isEmpty,
      );
    });

    test('C1-40: permanent lifetime no-compaction beyond 180 days & >2,000 entries for both original and canonical paths', () async {
      final db = trackDb(_openHardenedDb(sqliteFile, fileStore));
      final evidenceDir = Directory(p.join(tempDir.path, 'draft_evidence'))
        ..createSync(recursive: true);

      // Seed 2,005 historical retired entries (> 2,000) including entries 400 days old (> 180d)
      // covering BOTH original and canonical evidence paths.
      final ancientUtc = nowUtc.subtract(const Duration(days: 400));
      final ancientOrigPath = p.join(evidenceDir.path, 'hist_orig_0000.jpg');
      final ancientCanonPath = p.join(evidenceDir.path, 'hist_canon_0001.png');
      final seededEntries = <RetiredEvidencePathEntry>[
        RetiredEvidencePathEntry(
          confinedRelativePath: 'hist_orig_0000.jpg',
          canonicalAbsolutePath: EvidencePathNormalizer.canonicalizeLexicalPath(
            ancientOrigPath,
          ),
          retiredAtUtc: ancientUtc,
          sourceTicketId: 'hist-t-0',
          sourceDraftId: 'hist-d-0',
        ),
        RetiredEvidencePathEntry(
          confinedRelativePath: 'hist_canon_0001.png',
          canonicalAbsolutePath: EvidencePathNormalizer.canonicalizeLexicalPath(
            ancientCanonPath,
          ),
          retiredAtUtc: ancientUtc,
          sourceTicketId: 'hist-t-1',
          sourceDraftId: 'hist-d-1',
        ),
      ];
      for (var i = 2; i < 2005; i++) {
        final name = 'hist_item_$i.jpg';
        seededEntries.add(
          RetiredEvidencePathEntry(
            confinedRelativePath: name,
            canonicalAbsolutePath:
                EvidencePathNormalizer.canonicalizeLexicalPath(
                  p.join(evidenceDir.path, name),
                ),
            retiredAtUtc: ancientUtc.add(Duration(minutes: i)),
            sourceTicketId: 'hist-t-$i',
            sourceDraftId: 'hist-d-$i',
          ),
        );
      }
      await db.writeMetadata(
        key: EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        value: RetiredEvidencePathsV1(entries: seededEntries).toJsonString(),
        updatedAt: nowUtc,
      );

      // Execute new eligible abandonment + GC finalization (original + canonical).
      final newOrig = await fileStore.saveDurableEvidence(
        localDraftId: 'd-c140-new',
        bytes: _jpegBytes(140),
        mediaType: 'image/jpeg',
      );
      final newCanon = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-c140-new',
        bytes: _pngBytes(141),
      );
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-c140-new',
          nowUtc: nowUtc,
          localPhotoPath: newOrig,
          localCompressedPhotoPath: newCanon.filePath,
          sha256Checksum: newCanon.sha256Checksum,
          dispatchState: CommandDispatchState.confirmedCommitted,
          serverAssessmentId: 'srv-c140',
        ),
      );
      final abandon = await db.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-c140-new',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: (await db.getLocalDraft('d-c140-new'))!,
        reason: DraftAbandonmentReason.confirmedSubmittedLocalCache,
        commitFenceEpoch: 1,
        now: nowUtc,
      );
      expect(abandon.mintedTicketIds.length, equals(2));
      for (final tid in abandon.mintedTicketIds) {
        final gcRes = await fileStore.executeCommittedGcTicket(
          ticketId: tid,
          metadataStore: db,
          draftStore: db,
        );
        expect(gcRes.status, equals(EvidenceGcExecutionStatus.deleted));
        expect(gcRes.retired, isTrue);
      }

      // Close & reopen SQLite.
      await db.close();
      final reopened = trackDb(_openHardenedDb(sqliteFile, fileStore));

      // Assert ZERO historical entries were evicted (2005 + 2 = 2007)!
      final retiredAfter = RetiredEvidencePathsV1.parseOrEmpty(
        await reopened.readMetadata(
          EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        ),
      );
      expect(retiredAfter.entries.length, equals(2007));

      // Attempt same-path recreation of a valid JPEG and PNG at the 400-day-old
      // original & canonical retired paths -> STILL permanently rejected!
      File(ancientOrigPath).writeAsBytesSync(_jpegBytes(200));
      File(ancientCanonPath).writeAsBytesSync(_pngBytes(201));

      await expectLater(
        () => reopened.saveLocalDraft(
          _buildDraft(
            id: 'd-ancient-orig-save',
            nowUtc: nowUtc,
            localPhotoPath: ancientOrigPath,
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc,
          ),
        ),
      );
      final origCas = await reopened.registerOrUpdateDraftIfUnchanged(
        expected: null,
        desired: _buildDraft(
          id: 'd-ancient-orig-cas',
          nowUtc: nowUtc,
          localPhotoPath: ancientOrigPath,
        ),
        now: nowUtc,
      );
      expect(origCas.isSuccess, isFalse);
      expect(
        origCas.reason,
        equals(LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc),
      );

      await expectLater(
        () => reopened.saveLocalDraft(
          _buildDraft(
            id: 'd-ancient-canon-save',
            nowUtc: nowUtc,
            localCompressedPhotoPath: ancientCanonPath,
            sha256Checksum: computeSha256Hex(_pngBytes(201)),
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc,
          ),
        ),
      );
      final canonCas = await reopened.registerOrUpdateDraftIfUnchanged(
        expected: null,
        desired: _buildDraft(
          id: 'd-ancient-canon-cas',
          nowUtc: nowUtc,
          localCompressedPhotoPath: ancientCanonPath,
          sha256Checksum: computeSha256Hex(_pngBytes(201)),
        ),
        now: nowUtc,
      );
      expect(canonCas.isSuccess, isFalse);
      expect(
        canonCas.reason,
        equals(LocalEvidenceReferenceInvalidCode.evidencePathRetiredAfterGc),
      );
    });

    test('C1-41: capacity exhaustion fail-closed, concurrent GC workers approaching capacity, and active-ticket durability across restart', () async {
      // Use deterministic small capacity cap (3) for crisp boundary verification.
      const capPolicy = EvidenceGcLedgerPolicy(
        maxRetiredEntries: 3,
        maxRetiredPayloadBytes: 2 * 1024 * 1024,
      );
      final evidenceDir = Directory(p.join(tempDir.path, 'draft_evidence'))
        ..createSync(recursive: true);

      // (a) Full capacity (3/3): abandon draft with BOTH original + canonical ->
      //     draft delete commits cleanly, 0 eviction, 0 unlink, deferredCapacityBlocked!
      final db1 = trackDb(
        _openHardenedDb(sqliteFile, fileStore, gcLedgerPolicy: capPolicy),
      );
      final seededFull = RetiredEvidencePathsV1(
        entries: [
          for (var i = 0; i < 3; i++)
            RetiredEvidencePathEntry(
              confinedRelativePath: 'cap_full_$i.jpg',
              canonicalAbsolutePath:
                  EvidencePathNormalizer.canonicalizeLexicalPath(
                    p.join(evidenceDir.path, 'cap_full_$i.jpg'),
                  ),
              retiredAtUtc: nowUtc.subtract(Duration(days: 200 + i)),
              sourceTicketId: 'cap-t-$i',
              sourceDraftId: 'cap-d-$i',
            ),
        ],
      );
      await db1.writeMetadata(
        key: EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        value: seededFull.toJsonString(),
        updatedAt: nowUtc,
      );

      final fullOrig = await fileStore.saveDurableEvidence(
        localDraftId: 'd-full-cap',
        bytes: _jpegBytes(41),
        mediaType: 'image/jpeg',
      );
      final fullCanon = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-full-cap',
        bytes: _pngBytes(42),
      );
      await db1.saveLocalDraft(
        _buildDraft(
          id: 'd-full-cap',
          nowUtc: nowUtc,
          localPhotoPath: fullOrig,
          localCompressedPhotoPath: fullCanon.filePath,
          sha256Checksum: fullCanon.sha256Checksum,
          dispatchState: CommandDispatchState.confirmedCommitted,
          serverAssessmentId: 'srv-full-cap',
        ),
      );
      final fullAbandon = await db1.abandonDraftAtomicallyWithGc(
        localDraftId: 'd-full-cap',
        verifiedFamilyId: 'fam-a',
        authenticatedActorId: 'adult-a',
        expectedDraft: (await db1.getLocalDraft('d-full-cap'))!,
        reason: DraftAbandonmentReason.confirmedSubmittedLocalCache,
        commitFenceEpoch: 1,
        now: nowUtc,
      );
      expect(fullAbandon.isAbandoned, isTrue);
      expect(fullAbandon.mintedTicketIds, isEmpty);
      expect(
        fullAbandon.gcDisposition,
        equals(EvidenceGcDisposition.deferredCapacityBlocked),
      );
      expect(fullAbandon.deferredCapacityBlockedCount, equals(2));
      expect(File(fullOrig).existsSync(), isTrue);
      expect(File(fullCanon.filePath).existsSync(), isTrue);
      expect(
        RetiredEvidencePathsV1.parseOrEmpty(
          await db1.readMetadata(EvidenceGcMetadataKeys.retiredEvidencePathsV1),
        ).entries.length,
        equals(3),
      );

      // (b) Concurrent GC workers approaching capacity (R=2, C=3 => strictly 1 slot left!)
      //     Two independent connections db1 & db2 race to abandon + GC P1 and P2.
      final db2 = trackDb(
        _openHardenedDb(sqliteFile, fileStore, gcLedgerPolicy: capPolicy),
      );
      await db1.writeMetadata(
        key: EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        value: RetiredEvidencePathsV1(entries: seededFull.entries.sublist(0, 2))
            .toJsonString(),
        updatedAt: nowUtc,
      );

      final p1 = await fileStore.saveDurableEvidence(
        localDraftId: 'd-race-cap-1',
        bytes: _jpegBytes(51),
        mediaType: 'image/jpeg',
      );
      final p2 = await fileStore.saveDurableEvidence(
        localDraftId: 'd-race-cap-2',
        bytes: _jpegBytes(52),
        mediaType: 'image/jpeg',
      );
      await db1.saveLocalDraft(
        _buildDraft(id: 'd-race-cap-1', nowUtc: nowUtc, localPhotoPath: p1),
      );
      await db2.saveLocalDraft(
        _buildDraft(id: 'd-race-cap-2', nowUtc: nowUtc, localPhotoPath: p2),
      );
      final exp1 = (await db1.getLocalDraft('d-race-cap-1'))!;
      final exp2 = (await db2.getLocalDraft('d-race-cap-2'))!;

      final raceAbandons = await Future.wait([
        db1.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-race-cap-1',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedDraft: exp1,
          reason: DraftAbandonmentReason.editableDraftByOriginalActor,
          commitFenceEpoch: 2,
          now: nowUtc,
        ),
        db2.abandonDraftAtomicallyWithGc(
          localDraftId: 'd-race-cap-2',
          verifiedFamilyId: 'fam-a',
          authenticatedActorId: 'adult-a',
          expectedDraft: exp2,
          reason: DraftAbandonmentReason.editableDraftByOriginalActor,
          commitFenceEpoch: 2,
          now: nowUtc,
        ),
      ]);

      final totalMinted =
          raceAbandons[0].mintedTicketIds.length +
          raceAbandons[1].mintedTicketIds.length;
      final totalDeferred =
          raceAbandons[0].deferredCapacityBlockedCount +
          raceAbandons[1].deferredCapacityBlockedCount;
      expect(totalMinted, equals(1));
      expect(totalDeferred, equals(1));

      final winningTicketId = raceAbandons[0].mintedTicketIds.isNotEmpty
          ? raceAbandons[0].mintedTicketIds.single
          : raceAbandons[1].mintedTicketIds.single;
      final winnerPath = raceAbandons[0].mintedTicketIds.isNotEmpty ? p1 : p2;
      final loserPath = raceAbandons[0].mintedTicketIds.isNotEmpty ? p2 : p1;

      final winGc = await fileStore.executeCommittedGcTicket(
        ticketId: winningTicketId,
        metadataStore: db1,
        draftStore: db1,
        ledgerPolicy: capPolicy,
      );
      expect(winGc.status, equals(EvidenceGcExecutionStatus.deleted));
      expect(winGc.retired, isTrue);
      expect(File(winnerPath).existsSync(), isFalse);
      expect(File(loserPath).existsSync(), isTrue);
      expect(
        RetiredEvidencePathsV1.parseOrEmpty(
          await db1.readMetadata(EvidenceGcMetadataKeys.retiredEvidencePathsV1),
        ).entries.length,
        equals(3),
      );

      // (c) Pre-existing active ticket at full capacity + SQLite close/reopen (restart):
      //     active ticket MUST NEVER be removed, 0 unlinks occur, and writers stay blocked!
      final stuckPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-stuck-cap',
        bytes: _jpegBytes(61),
        mediaType: 'image/jpeg',
      );
      final stuckIdentity = (await fileStore.inspectManagedPathForGc(
        stuckPath,
      ))!;
      final stuckTicket = EvidenceGcTicketV1(
        ticketId: 't-stuck-at-cap',
        confinedRelativePath: stuckIdentity.confinedRelativePath!,
        canonicalAbsolutePath: stuckIdentity.canonicalAbsolutePath,
        resolvedAbsolutePath: stuckIdentity.resolvedAbsolutePath,
        sourceDraftId: 'd-stuck-cap',
        sourceFamilyId: 'fam-a',
        abandonedByActorUserId: 'adult-a',
        commitFenceEpoch: 3,
        abandonmentAuditId: 'audit-stuck',
        status: EvidenceGcTicketStatus.tombstonedPendingUnlink,
        retirementSlotReserved: true,
        createdAtUtc: nowUtc,
      );
      await db1.writeMetadata(
        key: EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        value: PendingEvidenceGcV1(tickets: [stuckTicket]).toJsonString(),
        updatedAt: nowUtc,
      );

      final blockedGc = await fileStore.executeCommittedGcTicket(
        ticketId: 't-stuck-at-cap',
        metadataStore: db1,
        draftStore: db1,
        ledgerPolicy: capPolicy,
      );
      expect(
        blockedGc.status,
        equals(EvidenceGcExecutionStatus.deferredCapacityBlocked),
      );
      expect(File(stuckPath).existsSync(), isTrue);

      // Close both DB connections and reopen to simulate process restart at capacity.
      await db1.close();
      await db2.close();
      final restarted = trackDb(
        _openHardenedDb(sqliteFile, fileStore, gcLedgerPolicy: capPolicy),
      );

      final pendingRestart = PendingEvidenceGcV1.parseOrEmpty(
        await restarted.readMetadata(
          EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        ),
      );
      expect(pendingRestart.findByTicketId('t-stuck-at-cap'), isNotNull);

      final retiredRestart = RetiredEvidencePathsV1.parseOrEmpty(
        await restarted.readMetadata(
          EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        ),
      );
      expect(retiredRestart.entries.length, equals(3));

      // Draft writer MUST stay blocked by durable active ticket after restart!
      await expectLater(
        () => restarted.saveLocalDraft(
          _buildDraft(
            id: 'd-stuck-reattach',
            nowUtc: nowUtc,
            localPhotoPath: stuckPath,
          ),
        ),
        throwsA(
          isA<LocalEvidenceReferenceInvalidException>().having(
            (e) => e.code,
            'code',
            LocalEvidenceReferenceInvalidCode.evidencePathTombstonedForGc,
          ),
        ),
      );

      // Re-running GC after restart still reports deferredCapacityBlocked with 0 unlinks & 0 ticket loss.
      final postRestartGc = await fileStore.executeCommittedGcTicket(
        ticketId: 't-stuck-at-cap',
        metadataStore: restarted,
        draftStore: restarted,
        ledgerPolicy: capPolicy,
      );
      expect(
        postRestartGc.status,
        equals(EvidenceGcExecutionStatus.deferredCapacityBlocked),
      );
      expect(File(stuckPath).existsSync(), isTrue);
      expect(
        PendingEvidenceGcV1.parseOrEmpty(
          await restarted.readMetadata(
            EvidenceGcMetadataKeys.pendingEvidenceGcV1,
          ),
        ).findByTicketId('t-stuck-at-cap'),
        isNotNull,
      );
    });
  });

  group('WP1 Part E: Production SessionLifecycleController ManualRecoveryArbiterPort (C1-19..C1-22, C1-24)', () {
    late Directory tempDir;
    late File sqliteFile;
    late DefaultLocalEvidenceFileStore fileStore;
    late AppDatabase db;

    final familyA = Family(
      id: FamilyId('fam-a'),
      name: 'Alpha Family',
      timezone: 'UTC',
      locale: 'en_US',
      createdByUserId: 'adult-a',
      createdAt: DateTime.utc(2026, 10, 31),
    );
    final familyB = Family(
      id: FamilyId('fam-b'),
      name: 'Bravo Family',
      timezone: 'UTC',
      locale: 'en_US',
      createdByUserId: 'adult-a',
      createdAt: DateTime.utc(2026, 10, 31),
    );

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('lw_wp1_arbiter_');
      sqliteFile = File(p.join(tempDir.path, 'arbiter.sqlite'));
      fileStore = DefaultLocalEvidenceFileStore(
        baseDirectory: tempDir,
        clock: () => nowUtc,
      );
      db = _openHardenedDb(sqliteFile, fileStore);
    });

    tearDown(() async {
      await db.close();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<
      ({
        ProviderContainer container,
        SessionLifecycleController controller,
        FakeAuthSessionPort authPort,
        void Function(ContainmentVerificationOutcome outcome) setVerifyOutcome,
      })
    >
    bootParentMode() async {
      final authPort = FakeAuthSessionPort(
        clock: FixedClock(nowUtc),
        initialContext: ValidatedActorContext(
          userId: 'adult-a',
          sessionGeneration: 'adult-a:1',
          observedAt: nowUtc,
          role: 'owner',
        ),
      );
      ContainmentVerificationOutcome nextOutcome = AuthorizedActiveAdult(
        verifiedRole: VerifiedAdultRole.owner,
        verifiedFamily: familyA,
        verifiedFamilies: [familyA, familyB],
        verifiedRolesByFamilyId: {
          familyA.id.value: VerifiedAdultRole.owner,
          familyB.id.value: VerifiedAdultRole.owner,
        },
      );

      final verifier = FakeContainmentAuthorizationVerifier(
        onVerify: (_) async => nextOutcome,
      );

      final container = ProviderContainer(
        overrides: [
          appClockProvider.overrideWithValue(() => nowUtc),
          appConfigProvider.overrideWithValue(
            const AppConfig(
              environment: AppEnvironment.production,
              supabaseUrl: 'https://test.supabase.co',
              supabasePublishableKey: 'anon-key',
            ),
          ),
          authSessionStateProvider.overrideWith((ref) {
            final gen = authPort.currentSessionGeneration;
            if (gen == null) {
              return const AuthSessionState(isFailClosedInvalidated: true);
            }
            return AuthSessionState(
              actorUserId: 'adult-a',
              sessionGeneration: gen,
            );
          }),
          localEvidenceFileStoreProvider.overrideWithValue(fileStore),
          localMetadataStoreProvider.overrideWithValue(db),
          localDraftStoreProvider.overrideWithValue(db),
          pendingRewardCommandStoreProvider.overrideWithValue(db),
          authSessionPortProvider.overrideWithValue(authPort),
          containmentAuthorizationVerifierProvider.overrideWithValue(verifier),
          growthRepositoryProvider.overrideWithValue(
            mobile_mem.InMemoryGrowthRepository(),
          ),
          rewardRepositoryProvider.overrideWithValue(
            mobile_mem.InMemoryRewardRepository(),
          ),
          parentGateServiceProvider.overrideWithValue(
            ParentGateService(
              db,
              clock: FixedClock(nowUtc),
              minIterations: 1000,
              configuredIterations: 1000,
              runInIsolate: false,
            ),
          ),
        ],
      );

      final controller = container.read(sessionContainmentProvider.notifier);
      await controller.rehydrate();
      expect(
        container.read(sessionContainmentProvider).status,
        equals(ColdStartContainmentStatus.verifiedParentMode),
      );
      return (
        container: container,
        controller: controller,
        authPort: authPort,
        setVerifyOutcome: (ContainmentVerificationOutcome o) => nextOutcome = o,
      );
    }

    test('C1-19, C1-20, C1-22: blocks offline/revoked; commits eligible draft+GC and command abandonment via production arbiter; invalidates ExportScopeToken on scope change', () async {
      final harness = await bootParentMode();
      addTearDown(harness.container.dispose);

      // ExportScopeToken valid in verifiedParentMode.
      final token = harness.controller.captureVerifiedExportScope();
      expect(token, isNotNull);
      expect(harness.controller.isExportScopeStillValid(token!), isTrue);

      final photoPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-arbiter-1',
        bytes: _jpegBytes(70),
        mediaType: 'image/jpeg',
      );
      final draft = _buildDraft(
        id: 'd-arbiter-1',
        nowUtc: nowUtc,
        localPhotoPath: photoPath,
        dispatchState: CommandDispatchState.neverDispatched,
        submissionStatus: DraftSubmissionStatus.terminalError,
        lastErrorMessage: DraftRecoveryCode.format(
          DraftRecoveryCode.terminalPolicyDenial,
          '42501 pre-dispatch',
        ),
      );
      await db.saveLocalDraft(draft);
      final persisted = (await db.getLocalDraft('d-arbiter-1'))!;

      // C1-19(a): Offline / unverified blocks fail-closed with 0 writes.
      harness.setVerifyOutcome(
        const SessionAuthorizationUnverified(reason: 'offline'),
      );
      final offlineRes = await harness.controller.submitManualDraftAbandonment(
        localDraftId: 'd-arbiter-1',
        targetFamilyId: 'fam-a',
        expectedDraft: persisted,
        reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
      );
      expect(
        offlineRes.status,
        equals(ManualAbandonmentStatus.blockedOfflineOrUnverified),
      );
      expect(await db.getLocalDraft('d-arbiter-1'), isNotNull);
      expect(File(photoPath).existsSync(), isTrue);

      // C1-19(b): Revoked membership blocks fail-closed with 0 writes.
      harness.setVerifyOutcome(
        const ConfirmedAdultMembershipRevoked(reason: 'revoked'),
      );
      final revokedRes = await harness.controller.submitManualDraftAbandonment(
        localDraftId: 'd-arbiter-1',
        targetFamilyId: 'fam-a',
        expectedDraft: persisted,
        reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
      );
      expect(
        revokedRes.status,
        equals(ManualAbandonmentStatus.blockedMembershipRevoked),
      );
      expect(await db.getLocalDraft('d-arbiter-1'), isNotNull);

      // Restore active adult and rehydrate back to verifiedParentMode.
      harness.setVerifyOutcome(
        AuthorizedActiveAdult(
          verifiedRole: VerifiedAdultRole.owner,
          verifiedFamily: familyA,
          verifiedFamilies: [familyA, familyB],
          verifiedRolesByFamilyId: {
            familyA.id.value: VerifiedAdultRole.owner,
            familyB.id.value: VerifiedAdultRole.owner,
          },
        ),
      );
      await harness.controller.rehydrate();

      // C1-20: Fresh online AuthorizedActiveAdult commits draft abandonment + unlinks + retires!
      final okDraft = await harness.controller.submitManualDraftAbandonment(
        localDraftId: 'd-arbiter-1',
        targetFamilyId: 'fam-a',
        expectedDraft: persisted,
        reason: DraftAbandonmentReason.preDispatchTerminalPolicyDenial,
      );
      expect(okDraft.status, equals(ManualAbandonmentStatus.completed));
      expect(
        okDraft.gcResults.single.status,
        equals(EvidenceGcExecutionStatus.deleted),
      );
      expect(okDraft.gcResults.single.retired, isTrue);
      expect(await db.getLocalDraft('d-arbiter-1'), isNull);
      expect(File(photoPath).existsSync(), isFalse);

      // C1-22: Eligible pre-dispatch terminalError command commits cleanly.
      final cmd = PendingRewardCommand(
        operation: RewardCommandOperation.spinWheel,
        commandId: 'cmd-arbiter-1',
        familyId: 'fam-a',
        childId: 'child-a',
        createdAt: nowUtc,
        actorUserId: 'adult-a',
        actorRole: 'owner',
        recoveryState: CommandRecoveryState.terminalError,
        dispatchState: CommandDispatchState.neverDispatched,
      );
      await db.savePendingCommand(cmd, now: nowUtc);
      final persistedCmd = (await db.getPendingCommand('cmd-arbiter-1'))!;
      final okCmd = await harness.controller.submitManualCommandAbandonment(
        commandId: 'cmd-arbiter-1',
        targetFamilyId: 'fam-a',
        expectedCommand: persistedCmd,
      );
      expect(okCmd.status, equals(ManualAbandonmentStatus.completed));
      expect(await db.getPendingCommand('cmd-arbiter-1'), isNull);

      // Scope change invalidates ExportScopeToken synchronously.
      final freshToken = harness.controller.captureVerifiedExportScope()!;
      expect(harness.controller.isExportScopeStillValid(freshToken), isTrue);
      harness.controller.applyContainmentInvalidation(
        targetStatus: ColdStartContainmentStatus.unauthenticated,
        reason: 'signed_out_test',
      );
      expect(harness.controller.isExportScopeStillValid(freshToken), isFalse);
      expect(harness.controller.captureVerifiedExportScope(), isNull);
    });

    test('C1-24: Barrier 1 rollback (0 deletes, 0 tickets, 0 unlinks) and Barrier 2 commit-wins with deferred GC sweep', () async {
      // --- Barrier 1 ---
      final h1 = await bootParentMode();
      addTearDown(h1.container.dispose);

      final b1Photo = await fileStore.saveDurableEvidence(
        localDraftId: 'd-b1',
        bytes: _jpegBytes(81),
        mediaType: 'image/jpeg',
      );
      await db.saveLocalDraft(
        _buildDraft(id: 'd-b1', nowUtc: nowUtc, localPhotoPath: b1Photo),
      );
      final b1Expected = (await db.getLocalDraft('d-b1'))!;

      final b1Result = await h1.controller.submitManualDraftAbandonment(
        localDraftId: 'd-b1',
        targetFamilyId: 'fam-a',
        expectedDraft: b1Expected,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        onBeforePreCommitGuard: () async {
          h1.controller.applyContainmentInvalidation(
            targetStatus: ColdStartContainmentStatus.unauthenticated,
            reason: 'barrier1_sign_out',
          );
        },
      );
      expect(b1Result.status, equals(ManualAbandonmentStatus.abortedBarrier1));
      expect(await db.getLocalDraft('d-b1'), isNotNull);
      expect(File(b1Photo).existsSync(), isTrue);
      expect(
        PendingEvidenceGcV1.parseOrEmpty(
          await db.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
        ).tickets,
        isEmpty,
      );

      // --- Barrier 2 ---
      final h2 = await bootParentMode();
      addTearDown(h2.container.dispose);

      final b2Photo = await fileStore.saveDurableEvidence(
        localDraftId: 'd-b2',
        bytes: _jpegBytes(82),
        mediaType: 'image/jpeg',
      );
      await db.saveLocalDraft(
        _buildDraft(id: 'd-b2', nowUtc: nowUtc, localPhotoPath: b2Photo),
      );
      final b2Expected = (await db.getLocalDraft('d-b2'))!;

      final b2Result = await h2.controller.submitManualDraftAbandonment(
        localDraftId: 'd-b2',
        targetFamilyId: 'fam-a',
        expectedDraft: b2Expected,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        onAfterGuardBeforeCommit: () async {
          h2.controller.applyContainmentInvalidation(
            targetStatus: ColdStartContainmentStatus.unauthenticated,
            reason: 'barrier2_sign_out',
          );
        },
      );
      expect(
        b2Result.status,
        equals(ManualAbandonmentStatus.committedDeferredOnScopeChange),
      );
      // Commit succeeded (t_commit < t_event, zero compensating re-insert),
      // physical unlink deferred while ticket stays durable in SQLite!
      expect(await db.getLocalDraft('d-b2'), isNull);
      expect(File(b2Photo).existsSync(), isTrue);
      expect(
        PendingEvidenceGcV1.parseOrEmpty(
          await db.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
        ).tickets.length,
        equals(1),
      );

      // Next safe GC sweep executes the durable ticket cleanly and retires path.
      final sweep = await h2.controller.runPendingEvidenceGcSweep();
      expect(sweep.deletedCount, equals(1));
      expect(File(b2Photo).existsSync(), isFalse);
      expect(
        PendingEvidenceGcV1.parseOrEmpty(
          await db.readMetadata(EvidenceGcMetadataKeys.pendingEvidenceGcV1),
        ).tickets,
        isEmpty,
      );
      expect(
        RetiredEvidencePathsV1.parseOrEmpty(
          await db.readMetadata(EvidenceGcMetadataKeys.retiredEvidencePathsV1),
        ).matchesIdentity(EvidencePathNormalizer.normalize(b2Photo)),
        isTrue,
      );
    });
  });
}
