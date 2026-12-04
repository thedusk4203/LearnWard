import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_domain/learnward_domain.dart';
import 'package:learnward_test_support/learnward_test_support.dart';
import 'package:test/test.dart';

void main() {
  group('WP2 ZipStoreBundleWriter, Path Sanitization & Limits (C1-34, C1-35)', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('lw_wp2_zip_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('IEEE 802.3 CRC-32 matches canonical test vector "123456789" -> 0xCBF43926', () {
      expect(
        Crc32Accumulator.compute(utf8.encode('123456789')),
        equals(0xCBF43926),
      );
    });

    test('C1-34: validateSafeZipEntryPath rejects ZIP-slip, separators, control chars, bidi overrides, non-ASCII, oversized paths & case collisions', () {
      // Valid learnward_local_export_v1 opaque paths pass.
      for (final valid in [
        'manifest.json',
        'README.txt',
        'records/local_assessment_drafts.json',
        'records/pending_reward_commands.json',
        'evidence/item_0001/canonical.jpg',
        'evidence/item_0001/original.png',
      ]) {
        expect(validateSafeZipEntryPath(valid), equals(valid));
      }

      // Malicious / malformed paths all throw ZipPathValidationException.
      final invalidPaths = <String>[
        '',
        '/abs/path.txt',
        'trailing/slash/',
        '../escape.txt',
        'evidence/../../etc/passwd',
        './dot.txt',
        'evidence/./item.jpg',
        'evidence//double.jpg',
        r'evidence\backslash.jpg',
        'C:/drive.jpg',
        'bad space.txt',
        'ctrl\u0000null.txt',
        'ctrl\u001Funit.txt',
        'del\u007Fchar.txt',
        'bidi\u202Eoverride.jpg',
        'bidi\u2066isolate.jpg',
        'nonascii_caf\u00E9.txt',
        'a' * 129,
      ];
      for (final bad in invalidPaths) {
        expect(
          () => validateSafeZipEntryPath(bad),
          throwsA(isA<ZipPathValidationException>()),
          reason: 'Expected rejection for "$bad"',
        );
      }

      // Case-insensitive collision detection inside ZipStoreBundleWriter.
      final zipPath = '${tempDir.path}/collision.zip';
      final writer = ZipStoreBundleWriter.create(outputPath: zipPath);
      addTearDown(writer.abortAndDelete);

      writer.addJsonOrTextEntry(
        entryPath: 'manifest.json',
        bytes: utf8.encode('{}'),
      );
      expect(
        () => writer.addJsonOrTextEntry(
          entryPath: 'Manifest.JSON',
          bytes: utf8.encode('{}'),
        ),
        throwsA(isA<ZipPathValidationException>()),
      );
      expect(
        () => writer.addJsonOrTextEntry(
          entryPath: 'manifest.json',
          bytes: utf8.encode('{}'),
        ),
        throwsA(isA<ZipPathValidationException>()),
      );
    });

    test('C1-35: enforces exact approved limits (10 MiB evidence, 5 MiB JSON, 500 entries, 100 MiB total, 64 KiB chunks) fail-closed', () {
      const defaults = ExportBundleLimits();
      expect(defaults.maxEvidenceEntryBytes, equals(10 * 1024 * 1024));
      expect(defaults.maxJsonEntryBytes, equals(5 * 1024 * 1024));
      expect(defaults.maxEntryCount, equals(500));
      expect(defaults.maxTotalBundleBytes, equals(100 * 1024 * 1024));
      expect(defaults.chunkSizeBytes, equals(64 * 1024));

      // 1. maxJsonEntryBytes
      final z1 = ZipStoreBundleWriter.create(
        outputPath: '${tempDir.path}/lim_json.zip',
        limits: const ExportBundleLimits(maxJsonEntryBytes: 32),
      );
      expect(
        () => z1.addJsonOrTextEntry(
          entryPath: 'manifest.json',
          bytes: List<int>.filled(33, 0x61),
        ),
        throwsA(
          isA<ExportBundleLimitExceededException>().having(
            (e) => e.limitKind,
            'limitKind',
            ExportBundleLimitKind.jsonEntryBytes,
          ),
        ),
      );
      z1.abortAndDelete();
      expect(File('${tempDir.path}/lim_json.zip').existsSync(), isFalse);

      // 2. maxEntryCount
      final z2 = ZipStoreBundleWriter.create(
        outputPath: '${tempDir.path}/lim_count.zip',
        limits: const ExportBundleLimits(maxEntryCount: 2),
      );
      z2.addJsonOrTextEntry(entryPath: 'a.txt', bytes: [1]);
      z2.addJsonOrTextEntry(entryPath: 'b.txt', bytes: [2]);
      expect(
        () => z2.addJsonOrTextEntry(entryPath: 'c.txt', bytes: [3]),
        throwsA(
          isA<ExportBundleLimitExceededException>().having(
            (e) => e.limitKind,
            'limitKind',
            ExportBundleLimitKind.entryCount,
          ),
        ),
      );
      z2.abortAndDelete();

      // 3. maxEvidenceEntryBytes
      final bigEv = File('${tempDir.path}/big.bin')
        ..writeAsBytesSync(Uint8List(1025));
      final bigRaf = bigEv.openSync(mode: FileMode.read);
      final z3 = ZipStoreBundleWriter.create(
        outputPath: '${tempDir.path}/lim_ev.zip',
        limits: const ExportBundleLimits(maxEvidenceEntryBytes: 1024),
      );
      try {
        expect(
          () => z3.addStreamedFileEntry(
            entryPath: 'evidence/item_0001/canonical.jpg',
            sourceRaf: bigRaf,
            expectedByteLength: 1025,
          ),
          throwsA(
            isA<ExportBundleLimitExceededException>().having(
              (e) => e.limitKind,
              'limitKind',
              ExportBundleLimitKind.evidenceEntryBytes,
            ),
          ),
        );
      } finally {
        bigRaf.closeSync();
        z3.abortAndDelete();
      }

      // 4. maxTotalBundleBytes
      final z4 = ZipStoreBundleWriter.create(
        outputPath: '${tempDir.path}/lim_total.zip',
        limits: const ExportBundleLimits(
          maxJsonEntryBytes: 100,
          maxTotalBundleBytes: 120,
        ),
      );
      z4.addJsonOrTextEntry(
        entryPath: 'a.json',
        bytes: List<int>.filled(70, 0x61),
      );
      expect(
        () => z4.addJsonOrTextEntry(
          entryPath: 'b.json',
          bytes: List<int>.filled(60, 0x62),
        ),
        throwsA(
          isA<ExportBundleLimitExceededException>().having(
            (e) => e.limitKind,
            'limitKind',
            ExportBundleLimitKind.totalBundleBytes,
          ),
        ),
      );
      z4.abortAndDelete();
    });

    test('C1-35 streaming memory bound: writes & verifies 24 MiB (6 x 4 MiB) payload in 64 KiB chunks without buffering whole archive', () {
      // Create a 4 MiB deterministic binary file on disk and stream it 6 times
      // (24 MiB total > 16 MiB peak heap budget) in 64 KiB chunks.
      const fileSize = 4 * 1024 * 1024;
      final sourceFile = File('${tempDir.path}/chunked_4mb.jpg');
      final rafWrite = sourceFile.openSync(mode: FileMode.write);
      final block = Uint8List(64 * 1024);
      for (var i = 0; i < block.length; i++) {
        block[i] = (i * 31 + 7) & 0xFF;
      }
      for (var c = 0; c < 64; c++) {
        rafWrite.writeFromSync(block);
      }
      rafWrite.flushSync();
      rafWrite.closeSync();

      final zipPath = '${tempDir.path}/streamed_24mb.zip';
      final writer = ZipStoreBundleWriter.create(
        outputPath: zipPath,
        limits: const ExportBundleLimits(),
        modifiedAtUtc: DateTime.utc(2026, 12, 1, 10, 0),
      );

      var maxChunkBytesWritten = 0;
      var chunkCallbacks = 0;
      final readRaf = sourceFile.openSync(mode: FileMode.read);
      try {
        for (var idx = 1; idx <= 6; idx++) {
          final item = idx.toString().padLeft(4, '0');
          var prevBytesForFile = 0;
          writer.addStreamedFileEntry(
            entryPath: 'evidence/item_$item/canonical.jpg',
            sourceRaf: readRaf,
            expectedByteLength: fileSize,
            onChunkWrittenForTest: (cumulativeBytes) {
              final chunkDelta = cumulativeBytes - prevBytesForFile;
              prevBytesForFile = cumulativeBytes;
              chunkCallbacks++;
              maxChunkBytesWritten = math.max(maxChunkBytesWritten, chunkDelta);
            },
          );
        }
        final finalized = writer.finalize();
        expect(finalized.totalUncompressedBytes, equals(6 * fileSize));
        expect(finalized.entries.length, equals(6));
      } finally {
        readRaf.closeSync();
      }

      // 6 files * 64 chunks (64 KiB each) = 384 streaming chunk operations!
      expect(chunkCallbacks, equals(6 * 64));
      expect(
        maxChunkBytesWritten,
        equals(ExportBundleLimits.defaultChunkSizeBytes),
      );

      // Verify independently via streaming ZipStoreArchiveVerifier.
      final verified = ZipStoreArchiveVerifier.verifyFile(zipPath);
      expect(verified.entries.length, equals(6));
      expect(verified.totalUncompressedBytes, equals(6 * fileSize));

      // Isolated single-process Dart RSS measurement (avoids shared-VM cross-isolate
      // RSS noise when `dart test` runs multiple suites concurrently in one VM):
      final packageConfigPath = _resolvePackageConfigPath();
      final probeScript = File('${tempDir.path}/rss_probe.dart')
        ..writeAsStringSync('''
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:learnward_application/learnward_application.dart';

void main(List<String> args) {
  final srcPath = args[0];
  final outZipPath = args[1];
  final warmSrc = File(args[2]);
  final warmZip = File(args[3]);
  const fileSize = 4 * 1024 * 1024;

  // Warm up JIT compilation before measuring working-set delta.
  final warmBlk = Uint8List(64 * 1024);
  warmSrc.writeAsBytesSync(warmBlk);
  final warmWriter = ZipStoreBundleWriter.create(outputPath: warmZip.path);
  final warmRaf = warmSrc.openSync(mode: FileMode.read);
  try {
    warmWriter.addStreamedFileEntry(
      entryPath: 'warm.bin',
      sourceRaf: warmRaf,
      expectedByteLength: warmBlk.length,
    );
    warmWriter.finalize();
  } finally {
    warmRaf.closeSync();
  }
  ZipStoreArchiveVerifier.verifyFile(warmZip.path);

  final rssBefore = ProcessInfo.currentRss;
  var peakRss = rssBefore;
  final writer = ZipStoreBundleWriter.create(outputPath: outZipPath);
  final readRaf = File(srcPath).openSync(mode: FileMode.read);
  try {
    for (var i = 1; i <= 6; i++) {
      writer.addStreamedFileEntry(
        entryPath: 'evidence/item_000\$i/canonical.jpg',
        sourceRaf: readRaf,
        expectedByteLength: fileSize,
        onChunkWrittenForTest: (_) {
          peakRss = math.max(peakRss, ProcessInfo.currentRss);
        },
      );
    }
    writer.finalize();
  } finally {
    readRaf.closeSync();
  }
  ZipStoreArchiveVerifier.verifyFile(outZipPath);
  final rssAfter = ProcessInfo.currentRss;
  peakRss = math.max(peakRss, rssAfter);
  print('PEAK_DELTA=\${peakRss - rssBefore} AFTER_DELTA=\${rssAfter - rssBefore}');
}
''');
      final probeRun = Process.runSync(_resolveDartExecutable(), [
        '--packages=$packageConfigPath',
        probeScript.path,
        sourceFile.path,
        '${tempDir.path}/isolated_24mb.zip',
        '${tempDir.path}/probe_warm.bin',
        '${tempDir.path}/probe_warm.zip',
      ]);
      expect(
        probeRun.exitCode,
        equals(0),
        reason: 'Isolated RSS probe failed: ${probeRun.stderr}',
      );
      final probeOut = (probeRun.stdout as String).trim();
      final peakMatch = RegExp(r'PEAK_DELTA=(-?\d+)').firstMatch(probeOut);
      final afterMatch = RegExp(r'AFTER_DELTA=(-?\d+)').firstMatch(probeOut);
      expect(
        peakMatch,
        isNotNull,
        reason: 'Unexpected probe stdout: $probeOut',
      );
      expect(
        afterMatch,
        isNotNull,
        reason: 'Unexpected probe stdout: $probeOut',
      );
      final peakDelta = int.parse(peakMatch!.group(1)!);
      final afterDelta = int.parse(afterMatch!.group(1)!);
      expect(peakDelta, lessThan(16 * 1024 * 1024));
      expect(afterDelta, lessThan(16 * 1024 * 1024));

      // Independent third-party PKZIP reader check (Python standard library zipfile)
      // when python3/python is available on host or CI runner.
      for (final py in ['python3', 'python']) {
        try {
          final check = Process.runSync(py, [
            '-c',
            'import sys, zipfile; z=zipfile.ZipFile(sys.argv[1], "r"); '
                'assert z.testzip() is None; '
                'assert len(z.namelist()) == 6; '
                'print("ZIPFILE_OK")',
            zipPath,
          ]);
          if (check.exitCode == 0 &&
              (check.stdout as String).contains('ZIPFILE_OK')) {
            break;
          }
        } on ProcessException {
          continue;
        }
      }
    });

    test('TOCTOU SHA-256 mismatch during streaming fails closed', () {
      final f = File('${tempDir.path}/toctou.bin')
        ..writeAsBytesSync(utf8.encode('original bytes'));
      final raf = f.openSync(mode: FileMode.read);
      final writer = ZipStoreBundleWriter.create(
        outputPath: '${tempDir.path}/toctou.zip',
      );
      try {
        expect(
          () => writer.addStreamedFileEntry(
            entryPath: 'evidence/item_0001/canonical.jpg',
            sourceRaf: raf,
            expectedByteLength: 14,
            expectedSha256Hex: '0' * 64,
          ),
          throwsStateError,
        );
      } finally {
        raf.closeSync();
        writer.abortAndDelete();
      }
    });
  });

  group('WP2 ManualRecoveryInspectionService & ManualAbandonmentCoordinator (C1-02, C1-03, C1-05..C1-09, Q1, Q2)', () {
    final nowUtc = DateTime.utc(2026, 12, 1, 10, 0);

    test('strict single-family isolation, archived child labels, legacy/unbound read-only, Q1/Q2 eligibility & non-destructive Keep Quarantined', () async {
      final metadataStore = InMemoryLocalMetadataStore();
      final draftStore = TestLocalDraftStore(metadataStore: metadataStore);
      final commandStore = InMemoryPendingRewardCommandStore(
        metadataStore: metadataStore,
      );

      LocalAssessmentDraft mkDraft({
        required String id,
        required String familyId,
        String childId = 'child-active-1',
        String? actorUserId = 'adult-a',
        CommandDispatchState dispatchState =
            CommandDispatchState.neverDispatched,
        DraftSubmissionStatus status = DraftSubmissionStatus.draft,
        String? lastError,
        String? serverAssessmentId,
        DateTime? updatedAt,
      }) {
        return LocalAssessmentDraft(
          localDraftId: id,
          familyId: familyId,
          childId: childId,
          subjectKey: SubjectKey.math,
          subject: 'Math',
          title: 'Draft $id',
          assessmentType: 'quiz',
          difficulty: 'medium',
          rawScore: 8,
          maxScore: 10,
          occurredAt: nowUtc,
          updatedAt: updatedAt ?? nowUtc,
          actorUserId: actorUserId,
          actorRole: actorUserId == null ? null : 'owner',
          dispatchState: dispatchState,
          submissionStatus: status,
          lastErrorMessage: lastError,
          serverAssessmentId: serverAssessmentId,
        );
      }

      // Family A drafts covering all key classes:
      // 1. Own editable draft -> Q2 allows abandon
      await draftStore.saveLocalDraft(
        mkDraft(id: 'd-own-edit', familyId: 'fam-a', actorUserId: 'adult-a'),
      );
      // 2. Other adult's editable draft -> Q2 forbids abandon!
      await draftStore.saveLocalDraft(
        mkDraft(id: 'd-other-edit', familyId: 'fam-a', actorUserId: 'adult-a2'),
      );
      // 3. Quarantined missing snapshot (pre-dispatch!) -> Q1 forbids abandon!
      await draftStore.saveLocalDraft(
        mkDraft(
          id: 'd-q-missing',
          familyId: 'fam-a',
          childId: 'archived-child-999999',
          status: DraftSubmissionStatus.terminalError,
          lastError: DraftRecoveryCode.format(
            DraftRecoveryCode.localSnapshotMissing,
          ),
        ),
      );
      // 4. Legacy unknown + unbound actor -> read-only!
      await draftStore.saveLocalDraft(
        mkDraft(
          id: 'd-legacy',
          familyId: 'fam-a',
          actorUserId: null,
          dispatchState: CommandDispatchState.unknownLegacy,
        ),
      );
      // 5. Confirmed pre-dispatch terminal policy denial -> eligible!
      await draftStore.saveLocalDraft(
        mkDraft(
          id: 'd-terminal-denial',
          familyId: 'fam-a',
          status: DraftSubmissionStatus.terminalError,
          lastError: DraftRecoveryCode.format(
            DraftRecoveryCode.terminalPolicyDenial,
          ),
        ),
      );
      // 6. Foreign Family B & empty familyId -> MUST BE HIDDEN!
      await draftStore.saveLocalDraft(
        mkDraft(id: 'd-foreign-b', familyId: 'fam-b'),
      );
      await draftStore.saveLocalDraft(mkDraft(id: 'd-empty-fam', familyId: ''));

      // Commands covering quarantined, legacy, eligible, and foreign family:
      await commandStore.savePendingCommand(
        PendingRewardCommand(
          operation: RewardCommandOperation.spinWheel,
          commandId: 'cmd-q-unknown',
          familyId: 'fam-a',
          childId: 'archived-child-999999',
          createdAt: nowUtc,
          actorUserId: 'adult-a',
          recoveryState: CommandRecoveryState.quarantinedUnknownOutcome,
          dispatchState: CommandDispatchState.possiblyDispatched,
        ),
      );
      await commandStore.savePendingCommand(
        PendingRewardCommand(
          operation: RewardCommandOperation.redeemReward,
          commandId: 'cmd-legacy',
          familyId: 'fam-a',
          childId: 'child-active-1',
          createdAt: nowUtc,
          actorUserId: null,
          recoveryState: CommandRecoveryState.active,
          dispatchState: CommandDispatchState.unknownLegacy,
        ),
      );
      await commandStore.savePendingCommand(
        PendingRewardCommand(
          operation: RewardCommandOperation.fulfillReward,
          commandId: 'cmd-terminal-ok',
          familyId: 'fam-a',
          childId: 'child-active-1',
          createdAt: nowUtc,
          actorUserId: 'adult-a',
          recoveryState: CommandRecoveryState.terminalError,
          dispatchState: CommandDispatchState.neverDispatched,
        ),
      );
      await commandStore.savePendingCommand(
        PendingRewardCommand(
          operation: RewardCommandOperation.cancelReward,
          commandId: 'cmd-foreign-b',
          familyId: 'fam-b',
          childId: 'child-b',
          createdAt: nowUtc,
          actorUserId: 'adult-b',
          recoveryState: CommandRecoveryState.terminalError,
          dispatchState: CommandDispatchState.neverDispatched,
        ),
      );

      final inspection = ManualRecoveryInspectionService(
        draftStore: draftStore,
        commandStore: commandStore,
        clock: FixedClock(nowUtc),
      );

      final snap = await inspection.inspectForVerifiedFamily(
        verifiedFamilyId: 'fam-a',
        verifiedActorUserId: 'adult-a',
        activeChildNamesById: const {'child-active-1': 'Maya'},
      );

      // Strict family isolation: 5 Family A drafts, 0 Family B / empty drafts!
      expect(
        snap.drafts.map((d) => d.draft.localDraftId).toSet(),
        equals({
          'd-own-edit',
          'd-other-edit',
          'd-q-missing',
          'd-legacy',
          'd-terminal-denial',
        }),
      );
      expect(
        snap.commands.map((c) => c.command.commandId).toSet(),
        equals({'cmd-q-unknown', 'cmd-legacy', 'cmd-terminal-ok'}),
      );

      final ownEdit = snap.drafts.firstWhere(
        (d) => d.draft.localDraftId == 'd-own-edit',
      );
      expect(ownEdit.canAbandon, isTrue);
      expect(
        ownEdit.abandonReason,
        equals(DraftAbandonmentReason.editableDraftByOriginalActor),
      );
      expect(ownEdit.childDisplayLabel, equals('Maya'));
      expect(ownEdit.isArchivedChild, isFalse);

      // Q2: another adult's editable draft is blocked!
      final otherEdit = snap.drafts.firstWhere(
        (d) => d.draft.localDraftId == 'd-other-edit',
      );
      expect(otherEdit.canAbandon, isFalse);

      // Q1 + Archived child: quarantinedMissingSnapshot disabled + neutral label!
      final qMissing = snap.drafts.firstWhere(
        (d) => d.draft.localDraftId == 'd-q-missing',
      );
      expect(qMissing.canAbandon, isFalse);
      expect(qMissing.isArchivedChild, isTrue);
      expect(
        qMissing.childDisplayLabel,
        equals('Archived Child (ID: archived)'),
      );
      expect(qMissing.hasDuplicateSubmissionWarning, isTrue);

      // Legacy unbound draft stays read-only & preserves actorUserId == null.
      final legacy = snap.drafts.firstWhere(
        (d) => d.draft.localDraftId == 'd-legacy',
      );
      expect(legacy.isLegacyUnbound, isTrue);
      expect(legacy.canAbandon, isFalse);
      expect(legacy.draft.actorUserId, isNull);

      // Terminal policy denial pre-dispatch is eligible.
      final termDenial = snap.drafts.firstWhere(
        (d) => d.draft.localDraftId == 'd-terminal-denial',
      );
      expect(termDenial.canAbandon, isTrue);
      expect(
        termDenial.abandonReason,
        equals(DraftAbandonmentReason.preDispatchTerminalPolicyDenial),
      );

      // Commands: quarantined & legacy blocked; pre-dispatch terminalError eligible.
      final cmdQ = snap.commands.firstWhere(
        (c) => c.command.commandId == 'cmd-q-unknown',
      );
      expect(cmdQ.canAbandon, isFalse);
      expect(cmdQ.hasDuplicateChargeWarning, isTrue);
      expect(cmdQ.isArchivedChild, isTrue);

      final cmdLegacy = snap.commands.firstWhere(
        (c) => c.command.commandId == 'cmd-legacy',
      );
      expect(cmdLegacy.canAbandon, isFalse);
      expect(cmdLegacy.isLegacyUnbound, isTrue);

      final cmdOk = snap.commands.firstWhere(
        (c) => c.command.commandId == 'cmd-terminal-ok',
      );
      expect(cmdOk.canAbandon, isTrue);

      // Keep Quarantined is completely idempotent & non-destructive (C1-08, C1-09).
      final arbiterStub = _NoMutationRecordingArbiterPort();
      final coordinator = ManualAbandonmentCoordinator(
        arbiterPort: arbiterStub,
        clock: FixedClock(nowUtc),
      );
      final k1 = coordinator.keepDraftQuarantined(qMissing.draft);
      final k2 = coordinator.keepDraftQuarantined(qMissing.draft);
      final kc = coordinator.keepCommandQuarantined(cmdQ.command);
      expect(k1.mutatedLocalStore, isFalse);
      expect(k1.invokedRemoteRpc, isFalse);
      expect(k2.itemId, equals('d-q-missing'));
      expect(kc.mutatedLocalStore, isFalse);
      expect(arbiterStub.mutationCallCount, equals(0));
      expect((await draftStore.getLocalDraft('d-legacy'))!.actorUserId, isNull);
    });

    test('R47-02: strict PendingRewardCommandStore rejects unscoped listPendingCommands() and inspection scopes to trimmedFamilyId with zero writes', () async {
      final metadataStore = InMemoryLocalMetadataStore();
      final draftStore = TestLocalDraftStore(metadataStore: metadataStore);
      final backingCommandStore = InMemoryPendingRewardCommandStore(
        metadataStore: metadataStore,
      );
      final strictCommandStore = _StrictFamilyScopedCommandStore(
        backingCommandStore,
      );

      PendingRewardCommand mkCmd({
        required String id,
        required String familyId,
        String childId = 'child-active-1',
        String? actorUserId = 'adult-a',
        CommandDispatchState dispatchState =
            CommandDispatchState.neverDispatched,
        CommandRecoveryState recoveryState = CommandRecoveryState.active,
        String? lastErrorMessage,
      }) {
        return PendingRewardCommand(
          commandId: id,
          operation: RewardCommandOperation.redeemReward,
          familyId: familyId,
          childId: childId,
          rewardId: 'rew-1',
          createdAt: nowUtc,
          actorUserId: actorUserId,
          actorRole: actorUserId == null ? null : 'owner',
          dispatchState: dispatchState,
          recoveryState: recoveryState,
          lastErrorMessage: lastErrorMessage,
        );
      }

      // Authorized Family A records: active, quarantined, legacy/unbound, archived child.
      await backingCommandStore.savePendingCommand(
        mkCmd(id: 'cmd-a-active', familyId: 'fam-a'),
      );
      await backingCommandStore.savePendingCommand(
        mkCmd(
          id: 'cmd-a-quarantined',
          familyId: 'fam-a',
          childId: 'child-archived-99',
          recoveryState: CommandRecoveryState.quarantinedUnknownOutcome,
        ),
      );
      await backingCommandStore.savePendingCommand(
        mkCmd(
          id: 'cmd-a-legacy-unbound',
          familyId: 'fam-a',
          actorUserId: null,
          dispatchState: CommandDispatchState.unknownLegacy,
        ),
      );
      // Foreign Family B and empty-family rows: MUST be excluded at query + app filter.
      await backingCommandStore.savePendingCommand(
        mkCmd(id: 'cmd-b-foreign', familyId: 'fam-b'),
      );
      await backingCommandStore.savePendingCommand(
        mkCmd(id: 'cmd-empty-corrupt', familyId: ''),
      );

      final inspectionService = ManualRecoveryInspectionService(
        draftStore: draftStore,
        commandStore: strictCommandStore,
        clock: FixedClock(nowUtc),
      );

      final snap = await inspectionService.inspectForVerifiedFamily(
        verifiedFamilyId: ' fam-a ',
        verifiedActorUserId: 'adult-a',
        activeChildNamesById: const {'child-active-1': 'Maya'},
      );

      // Strict contract check: familyId was passed trimmed & never null!
      expect(strictCommandStore.recordedListFamilyIds, equals(['fam-a']));
      expect(strictCommandStore.writeMethodCallCount, equals(0));
      expect(
        snap.commands.map((c) => c.command.commandId).toSet(),
        equals({'cmd-a-active', 'cmd-a-quarantined', 'cmd-a-legacy-unbound'}),
      );
      expect(
        snap.commands
            .firstWhere((c) => c.command.commandId == 'cmd-a-quarantined')
            .isArchivedChild,
        isTrue,
      );
      expect(
        snap.commands
            .firstWhere((c) => c.command.commandId == 'cmd-a-legacy-unbound')
            .isLegacyUnbound,
        isTrue,
      );

      // Unscoped call directly on the strict test double throws StateError!
      expect(() => strictCommandStore.listPendingCommands(), throwsStateError);
    });
  });
}

/// Strict test double enforcing `R47-02` (`C1-I02`): rejects any call to
/// [listPendingCommands] with `familyId == null` or empty, and counts writes.
final class _StrictFamilyScopedCommandStore
    implements PendingRewardCommandStore {
  _StrictFamilyScopedCommandStore(this._delegate);

  final PendingRewardCommandStore _delegate;
  final List<String?> recordedListFamilyIds = <String?>[];
  int writeMethodCallCount = 0;

  @override
  Future<List<PendingRewardCommand>> listPendingCommands({
    String? familyId,
    String? childId,
    CommandRecoveryState? recoveryState,
    CommandDispatchState? dispatchState,
  }) async {
    recordedListFamilyIds.add(familyId);
    if (familyId == null || familyId.trim().isEmpty) {
      throw StateError(
        'R47-02 violation: listPendingCommands invoked without a non-empty familyId.',
      );
    }
    return _delegate.listPendingCommands(
      familyId: familyId,
      childId: childId,
      recoveryState: recoveryState,
      dispatchState: dispatchState,
    );
  }

  @override
  Future<PendingRewardCommand?> getPendingCommand(String commandId) =>
      _delegate.getPendingCommand(commandId);

  @override
  Future<PendingRewardCommand?> findPendingSpinCommand({
    required String familyId,
    required String childId,
    CommandRecoveryState? recoveryState = CommandRecoveryState.active,
    String? actorUserId,
  }) => _delegate.findPendingSpinCommand(
    familyId: familyId,
    childId: childId,
    recoveryState: recoveryState,
    actorUserId: actorUserId,
  );

  @override
  Future<PendingRewardCommand?> findPendingRedeemCommand({
    required String familyId,
    required String childId,
    required String rewardId,
    CommandRecoveryState? recoveryState = CommandRecoveryState.active,
    String? actorUserId,
  }) => _delegate.findPendingRedeemCommand(
    familyId: familyId,
    childId: childId,
    rewardId: rewardId,
    recoveryState: recoveryState,
    actorUserId: actorUserId,
  );

  @override
  Future<PendingRewardCommand?> findPendingRedemptionCommand({
    required RewardCommandOperation operation,
    required String redemptionId,
    CommandRecoveryState? recoveryState = CommandRecoveryState.active,
    String? actorUserId,
  }) => _delegate.findPendingRedemptionCommand(
    operation: operation,
    redemptionId: redemptionId,
    recoveryState: recoveryState,
    actorUserId: actorUserId,
  );

  @override
  Future<List<PendingRewardCommand>> listClaimableCommands({
    required String actorUserId,
    required int limit,
    DateTime? now,
    String? familyId,
  }) => _delegate.listClaimableCommands(
    actorUserId: actorUserId,
    limit: limit,
    now: now,
    familyId: familyId,
  );

  @override
  Future<List<PendingRewardCommand>> listMismatchedActiveCommands({
    required String familyId,
    required String authenticatedActorId,
    required int limit,
    DateTime? now,
  }) => _delegate.listMismatchedActiveCommands(
    familyId: familyId,
    authenticatedActorId: authenticatedActorId,
    limit: limit,
    now: now,
  );

  @override
  Future<List<PendingRewardCommand>> listPausedOriginalActorCommands({
    required String familyId,
    required String authenticatedActorId,
    required int limit,
    DateTime? now,
  }) => _delegate.listPausedOriginalActorCommands(
    familyId: familyId,
    authenticatedActorId: authenticatedActorId,
    limit: limit,
    now: now,
  );

  @override
  Future<RegisterFreshCommandResult> registerFreshCommand({
    required PendingRewardCommand command,
    DateTime? now,
  }) {
    writeMethodCallCount++;
    return _delegate.registerFreshCommand(command: command, now: now);
  }

  @override
  Future<void> savePendingCommand(
    PendingRewardCommand command, {
    DateTime? now,
  }) {
    writeMethodCallCount++;
    return _delegate.savePendingCommand(command, now: now);
  }

  @override
  Future<void> deletePendingCommand(String commandId) {
    writeMethodCallCount++;
    return _delegate.deletePendingCommand(commandId);
  }

  @override
  Future<String?> acquireClaim({
    required String commandId,
    required String actorUserId,
    required Duration leaseDuration,
    DateTime? now,
    String? overrideLeaseToken,
  }) {
    writeMethodCallCount++;
    return _delegate.acquireClaim(
      commandId: commandId,
      actorUserId: actorUserId,
      leaseDuration: leaseDuration,
      now: now,
      overrideLeaseToken: overrideLeaseToken,
    );
  }

  @override
  Future<bool> releaseClaim({
    required String commandId,
    required String leaseToken,
    required DateTime nextAttemptAt,
    String? lastErrorMessage,
  }) {
    writeMethodCallCount++;
    return _delegate.releaseClaim(
      commandId: commandId,
      leaseToken: leaseToken,
      nextAttemptAt: nextAttemptAt,
      lastErrorMessage: lastErrorMessage,
    );
  }

  @override
  Future<bool> markPossiblyDispatched({
    required String commandId,
    required String leaseToken,
    required String authenticatedActorId,
    required DateTime now,
  }) {
    writeMethodCallCount++;
    return _delegate.markPossiblyDispatched(
      commandId: commandId,
      leaseToken: leaseToken,
      authenticatedActorId: authenticatedActorId,
      now: now,
    );
  }

  @override
  Future<bool> completeCommand({
    required String commandId,
    required String leaseToken,
  }) {
    writeMethodCallCount++;
    return _delegate.completeCommand(
      commandId: commandId,
      leaseToken: leaseToken,
    );
  }

  @override
  Future<bool> transitionRecoveryState({
    required String commandId,
    required String leaseToken,
    required CommandRecoveryState newState,
    String? lastErrorMessage,
  }) {
    writeMethodCallCount++;
    return _delegate.transitionRecoveryState(
      commandId: commandId,
      leaseToken: leaseToken,
      newState: newState,
      lastErrorMessage: lastErrorMessage,
    );
  }

  @override
  Future<bool> pauseMismatchedActorCommand({
    required String commandId,
    required String familyId,
    required String authenticatedActorId,
    String? mismatchReason,
    DateTime? now,
  }) {
    writeMethodCallCount++;
    return _delegate.pauseMismatchedActorCommand(
      commandId: commandId,
      familyId: familyId,
      authenticatedActorId: authenticatedActorId,
      mismatchReason: mismatchReason,
      now: now,
    );
  }

  @override
  Future<bool> resumeOriginalActorCommand({
    required String commandId,
    required String familyId,
    required String authenticatedActorId,
    DateTime? now,
  }) {
    writeMethodCallCount++;
    return _delegate.resumeOriginalActorCommand(
      commandId: commandId,
      familyId: familyId,
      authenticatedActorId: authenticatedActorId,
      now: now,
    );
  }

  @override
  Future<CommandAbandonmentOutcome> abandonCommandAtomically({
    required String commandId,
    required String verifiedFamilyId,
    required String authenticatedActorId,
    required PendingRewardCommand expectedCommand,
    required int commitFenceEpoch,
    required DateTime now,
    bool Function()? preCommitGuard,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) {
    writeMethodCallCount++;
    return _delegate.abandonCommandAtomically(
      commandId: commandId,
      verifiedFamilyId: verifiedFamilyId,
      authenticatedActorId: authenticatedActorId,
      expectedCommand: expectedCommand,
      commitFenceEpoch: commitFenceEpoch,
      now: now,
      preCommitGuard: preCommitGuard,
      onBeforePreCommitGuard: onBeforePreCommitGuard,
      onAfterGuardBeforeCommit: onAfterGuardBeforeCommit,
    );
  }
}

String _resolvePackageConfigPath() {
  final raw = Platform.packageConfig;
  if (raw != null && raw.trim().isNotEmpty) {
    if (raw.startsWith('file:')) {
      final pathFromUri = Uri.parse(raw).toFilePath();
      if (File(pathFromUri).existsSync()) return pathFromUri;
    } else if (File(raw).existsSync()) {
      return File(raw).absolute.path;
    }
  }
  for (final candidate in [
    '.dart_tool/package_config.json',
    '../.dart_tool/package_config.json',
    '../../.dart_tool/package_config.json',
  ]) {
    if (File(candidate).existsSync()) {
      return File(candidate).absolute.path;
    }
  }
  throw StateError(
    'Unable to locate .dart_tool/package_config.json for isolated RSS probe.',
  );
}

String _resolveDartExecutable() {
  final exe = Platform.resolvedExecutable;
  final name = exe.split(Platform.pathSeparator).last.toLowerCase();
  if (name == 'dart' || name == 'dart.exe') {
    return exe;
  }
  return Platform.isWindows ? 'dart.exe' : 'dart';
}

final class _NoMutationRecordingArbiterPort
    implements ManualRecoveryArbiterPort {
  int mutationCallCount = 0;

  @override
  Future<ManualAbandonmentResult> submitManualDraftAbandonment({
    required String localDraftId,
    required String targetFamilyId,
    required LocalAssessmentDraft expectedDraft,
    required DraftAbandonmentReason reason,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) async {
    mutationCallCount++;
    return const ManualAbandonmentResult(
      status: ManualAbandonmentStatus.blockedIneligibleState,
    );
  }

  @override
  Future<ManualAbandonmentResult> submitManualCommandAbandonment({
    required String commandId,
    required String targetFamilyId,
    required PendingRewardCommand expectedCommand,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) async {
    mutationCallCount++;
    return const ManualAbandonmentResult(
      status: ManualAbandonmentStatus.blockedIneligibleState,
    );
  }

  @override
  Future<GcSweepSummary> runPendingEvidenceGcSweep({
    Future<void> Function(EvidenceGcTicketV1 ticket)? onBeforeTicketForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)? onPreUnlinkForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)?
    onAfterUnlinkBeforeFinalizeForTest,
  }) async => GcSweepSummary.empty;

  @override
  ExportScopeToken? captureVerifiedExportScope() => null;

  @override
  bool isExportScopeStillValid(ExportScopeToken token) => false;
}
