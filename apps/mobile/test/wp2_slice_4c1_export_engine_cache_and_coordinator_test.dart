import 'dart:async';
import 'dart:convert';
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
import 'package:learnward/features/recovery/services/export_cache_manager.dart';
import 'package:learnward/features/recovery/services/unsynced_work_export_service.dart';
import 'package:learnward/features/shared_device/domain/parent_gate_service.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_data/learnward_data.dart';
import 'package:learnward_domain/learnward_domain.dart';
import 'package:learnward_test_support/learnward_test_support.dart';
import 'package:path/path.dart' as p;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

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

List<int> _pngBytes(int tag) => <int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  tag & 0xFF,
  (tag >> 8) & 0xFF,
];

AppDatabase _openHardenedDb(
  File sqliteFile,
  DefaultLocalEvidenceFileStore fileStore,
) {
  return AppDatabase(
    NativeDatabase(sqliteFile),
    evidenceIntegrityValidator: FileBackedEvidenceWriterIntegrityValidator(
      fileStore: fileStore,
    ),
    requireEvidenceIntegrityValidator: true,
  );
}

LocalAssessmentDraft _buildDraft({
  required String id,
  required DateTime nowUtc,
  String familyId = 'fam-a',
  String childId = 'child-a',
  String? actorUserId = 'adult-a',
  String? localPhotoPath,
  String? localCompressedPhotoPath,
  String? sha256Checksum,
  CommandDispatchState dispatchState = CommandDispatchState.neverDispatched,
  DraftSubmissionStatus submissionStatus = DraftSubmissionStatus.draft,
  String? lastErrorMessage,
  String? serverAssessmentId,
  String? leaseToken,
  DateTime? leaseExpiresAt,
  DateTime? updatedAt,
}) {
  return LocalAssessmentDraft(
    localDraftId: id,
    familyId: familyId,
    childId: childId,
    createCommandId: 'create-$id',
    submitCommandId: 'submit-$id',
    evidenceId: 'ev-$id',
    subjectKey: SubjectKey.math,
    subject: 'Math',
    title: 'Assessment $id',
    assessmentType: 'quiz',
    difficulty: 'medium',
    rawScore: 9,
    maxScore: 10,
    localPhotoPath: localPhotoPath,
    localCompressedPhotoPath: localCompressedPhotoPath,
    sha256Checksum: sha256Checksum,
    occurredAt: nowUtc,
    updatedAt: updatedAt ?? nowUtc,
    submissionStatus: submissionStatus,
    dispatchState: dispatchState,
    lastErrorMessage: lastErrorMessage,
    serverAssessmentId: serverAssessmentId,
    actorUserId: actorUserId,
    actorRole: actorUserId == null ? null : 'owner',
    leaseToken: leaseToken,
    leaseExpiresAt: leaseExpiresAt,
  );
}

/// Deterministic recording [ExportSharePort] test double for WP2 (`C1-32`).
final class _RecordingExportSharePort implements ExportSharePort {
  _RecordingExportSharePort({this.onShare});

  final Future<ExportShareResult> Function(
    String filePath,
    String mimeType,
    String subject,
  )?
  onShare;

  int shareCallCount = 0;
  int revokeCallCount = 0;
  final List<String> sharedPaths = <String>[];

  @override
  Future<ExportShareResult> shareExportFile({
    required String filePath,
    required String mimeType,
    required String subject,
  }) async {
    shareCallCount++;
    sharedPaths.add(filePath);
    if (onShare != null) {
      return onShare!(filePath, mimeType, subject);
    }
    return const ExportShareResult(status: ExportShareStatus.shared);
  }

  @override
  Future<void> revokeActiveGrantsAndPurge() async {
    revokeCallCount++;
  }
}

/// Configurable [FamilyRepository] test double for `C1-16` server family export.
final class _ConfigurableExportFamilyRepository implements FamilyRepository {
  _ConfigurableExportFamilyRepository({
    this.onExportFamilyDataJson,
    this.initialFamilies = const [],
  });

  final List<Family> initialFamilies;
  final Future<Map<String, dynamic>> Function(FamilyId familyId)?
  onExportFamilyDataJson;
  int exportRpcCallCount = 0;

  @override
  Future<Family> createFamily({
    required String name,
    required String timezone,
    required String locale,
  }) => throw UnimplementedError();

  @override
  Future<List<Family>> listMyFamilies() async => initialFamilies;

  @override
  Future<FamilyMembership?> getMyMembership(FamilyId familyId) async => null;

  @override
  Future<Map<String, dynamic>> exportFamilyDataJson(FamilyId familyId) async {
    exportRpcCallCount++;
    if (onExportFamilyDataJson != null) {
      return onExportFamilyDataJson!(familyId);
    }
    return {
      'export_version': 1,
      'exported_at': DateTime.utc(2026, 12, 1, 12, 0).toIso8601String(),
      'family': {'id': familyId.value},
    };
  }
}

void main() {
  final nowUtc = DateTime.utc(2026, 12, 1, 12, 0);

  final familyA = Family(
    id: FamilyId('fam-a'),
    name: 'SecretAlphaHousehold',
    timezone: 'UTC',
    locale: 'en_US',
    createdByUserId: 'adult-a',
    createdAt: DateTime.utc(2026, 10, 31),
  );
  final familyB = Family(
    id: FamilyId('fam-b'),
    name: 'SecretBravoHousehold',
    timezone: 'UTC',
    locale: 'en_US',
    createdByUserId: 'adult-a',
    createdAt: DateTime.utc(2026, 10, 31),
  );
  final childA = ChildProfile(
    id: ChildId('child-a'),
    familyId: familyA.id,
    displayName: 'SecretChildMaya',
    createdAt: DateTime.utc(2026, 10, 31),
  );

  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    _ensureSqliteInitialized();
  });

  group('WP2 Off-Isolate Export Engine, Cache Lifecycle & Recovery Coordination (C1-05..C1-16, C1-32..C1-35)', () {
    late Directory tempDir;
    late Directory cacheDir;
    late File sqliteFile;
    late DefaultLocalEvidenceFileStore fileStore;
    late AppDatabase db;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('lw_wp2_export_');
      cacheDir = Directory(p.join(tempDir.path, 'app_cache'))
        ..createSync(recursive: true);
      sqliteFile = File(p.join(tempDir.path, 'wp2.sqlite'));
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
        ExportCacheManager cacheManager,
        _RecordingExportSharePort sharePort,
        UnsyncedWorkExportService exportService,
        ManualRecoveryInspectionService inspectionService,
        ManualAbandonmentCoordinator coordinator,
        _ConfigurableExportFamilyRepository familyRepo,
        void Function(ContainmentVerificationOutcome outcome) setVerifyOutcome,
        void Function() refreshAuthState,
      })
    >
    bootHarness({
      AppDatabase? overrideDb,
      _RecordingExportSharePort? overrideSharePort,
      _ConfigurableExportFamilyRepository? overrideFamilyRepo,
      ExportBundleLimits limits = const ExportBundleLimits(),
      bool runRehydrate = true,
    }) async {
      final effectiveDb = overrideDb ?? db;
      final sharePort = overrideSharePort ?? _RecordingExportSharePort();
      final cacheManager = ExportCacheManager(
        baseCacheDirectory: cacheDir,
        sharePort: sharePort,
      );
      final familyRepo =
          overrideFamilyRepo ??
          _ConfigurableExportFamilyRepository(
            initialFamilies: [familyA, familyB],
          );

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
        verifiedChild: childA,
        verifiedFamilies: [familyA, familyB],
        verifiedRolesByFamilyId: {
          familyA.id.value: VerifiedAdultRole.owner,
          familyB.id.value: VerifiedAdultRole.owner,
        },
      );
      final verifier = FakeContainmentAuthorizationVerifier(
        onVerify: (_) async => nextOutcome,
      );

      var idSeq = 0;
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
            final ctx = authPort.currentContext;
            if (ctx == null) {
              return const AuthSessionState(isFailClosedInvalidated: true);
            }
            return AuthSessionState(
              actorUserId: ctx.userId,
              sessionGeneration: ctx.sessionGeneration,
            );
          }),
          localEvidenceFileStoreProvider.overrideWithValue(fileStore),
          localMetadataStoreProvider.overrideWithValue(effectiveDb),
          localDraftStoreProvider.overrideWithValue(effectiveDb),
          pendingRewardCommandStoreProvider.overrideWithValue(effectiveDb),
          familyRepositoryProvider.overrideWithValue(familyRepo),
          authSessionPortProvider.overrideWithValue(authPort),
          containmentAuthorizationVerifierProvider.overrideWithValue(verifier),
          exportSharePortProvider.overrideWithValue(sharePort),
          exportCacheManagerProvider.overrideWithValue(cacheManager),
          unsyncedWorkExportServiceProvider.overrideWith((ref) {
            return UnsyncedWorkExportService(
              arbiterPort: ref.read(sessionContainmentProvider.notifier),
              draftStore: effectiveDb,
              commandStore: effectiveDb,
              evidenceFileStore: fileStore,
              familyRepository: familyRepo,
              authSessionPort: authPort,
              authorizationVerifier: verifier,
              cacheManager: cacheManager,
              sharePort: sharePort,
              onRemotePolicyDeniedRehydrate: () =>
                  ref.read(sessionContainmentProvider.notifier).rehydrate(),
              clock: () => nowUtc,
              idGenerator: () => 'exp${(++idSeq).toString().padLeft(5, '0')}',
              limits: limits,
            );
          }),
          growthRepositoryProvider.overrideWithValue(
            mobile_mem.InMemoryGrowthRepository(),
          ),
          rewardRepositoryProvider.overrideWithValue(
            mobile_mem.InMemoryRewardRepository(),
          ),
          parentGateServiceProvider.overrideWithValue(
            ParentGateService(
              effectiveDb,
              clock: FixedClock(nowUtc),
              minIterations: 1000,
              configuredIterations: 1000,
              runInIsolate: false,
            ),
          ),
        ],
      );

      final controller = container.read(sessionContainmentProvider.notifier);
      if (runRehydrate) {
        await controller.rehydrate();
        expect(
          container.read(sessionContainmentProvider).status,
          equals(ColdStartContainmentStatus.verifiedParentMode),
        );
      }

      return (
        container: container,
        controller: controller,
        authPort: authPort,
        cacheManager: cacheManager,
        sharePort: sharePort,
        exportService: container.read(unsyncedWorkExportServiceProvider),
        inspectionService: container.read(
          manualRecoveryInspectionServiceProvider,
        ),
        coordinator: container.read(manualAbandonmentCoordinatorProvider),
        familyRepo: familyRepo,
        setVerifyOutcome: (ContainmentVerificationOutcome o) => nextOutcome = o,
        refreshAuthState: () => container.invalidate(authSessionStateProvider),
      );
    }

    test('C1-05, C1-06, C1-07, C1-11, C1-15, C1-34: off-isolate streaming ZIP exports byte-exact JPEG+PNG, opaque safe paths, redacted metadata, legacy/unbound provenance, tenant isolation & zero DB/file mutations', () async {
      final h = await bootHarness();
      addTearDown(h.container.dispose);

      // Seed JPEG canonical + original photo for Draft 1 (with active leaseToken to prove redaction).
      final jpegOrigBytes = _jpegBytes(11);
      final jpegCanonBytes = _jpegBytes(12);
      final origPath1 = await fileStore.saveDurableEvidence(
        localDraftId: 'd-jpeg-1',
        bytes: jpegOrigBytes,
        mediaType: 'image/jpeg',
      );
      final canonSnap1 = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-jpeg-1',
        bytes: jpegCanonBytes,
      );
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-jpeg-1',
          nowUtc: nowUtc,
          localPhotoPath: origPath1,
          localCompressedPhotoPath: canonSnap1.filePath,
          sha256Checksum: canonSnap1.sha256Checksum,
          leaseToken: 'SUPER-SECRET-LEASE-TOKEN-XYZ',
          leaseExpiresAt: nowUtc.add(const Duration(minutes: 5)),
          updatedAt: nowUtc.add(const Duration(seconds: 20)),
        ),
      );

      // Seed PNG canonical snapshot for Draft 2 with hostile/malformed localDraftId (C1-34) + archived child!
      final pngCanonBytes = _pngBytes(22);
      final pngCanonSnap = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd_png_safe_file',
        bytes: pngCanonBytes,
      );
      const hostileDraftId = '../../etc/passwd\u202E bad:id';
      await db.saveLocalDraft(
        _buildDraft(
          id: hostileDraftId,
          nowUtc: nowUtc,
          childId: 'archived-child-888',
          localCompressedPhotoPath: pngCanonSnap.filePath,
          sha256Checksum: pngCanonSnap.sha256Checksum,
          updatedAt: nowUtc.add(const Duration(seconds: 10)),
        ),
      );

      // Seed legacy unknown & unbound actor records in Family A (C1-05, C1-06).
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-legacy-unbound',
          nowUtc: nowUtc,
          actorUserId: null,
          dispatchState: CommandDispatchState.unknownLegacy,
          updatedAt: nowUtc,
        ),
      );
      await db.savePendingCommand(
        PendingRewardCommand(
          operation: RewardCommandOperation.spinWheel,
          commandId: 'cmd-legacy-a',
          familyId: 'fam-a',
          childId: 'archived-child-888',
          createdAt: nowUtc,
          actorUserId: null,
          recoveryState: CommandRecoveryState.quarantinedUnknownOutcome,
          dispatchState: CommandDispatchState.unknownLegacy,
          leaseToken: 'CMD-SECRET-LEASE-999',
          leaseExpiresAt: nowUtc.add(const Duration(minutes: 5)),
        ),
        now: nowUtc,
      );

      // Seed Family B & empty familyId records -> MUST NOT appear anywhere in export!
      await db.saveLocalDraft(
        _buildDraft(id: 'd-foreign-fam-b', familyId: 'fam-b', nowUtc: nowUtc),
      );
      await db.saveLocalDraft(
        _buildDraft(id: 'd-empty-fam', familyId: '', nowUtc: nowUtc),
      );
      await db.savePendingCommand(
        PendingRewardCommand(
          operation: RewardCommandOperation.redeemReward,
          commandId: 'cmd-foreign-b',
          familyId: 'fam-b',
          childId: 'child-b',
          createdAt: nowUtc,
          actorUserId: 'adult-b',
        ),
        now: nowUtc,
      );

      final result = await h.exportService.exportUnsyncedWork();
      expect(result.status, equals(ExportOutcomeStatus.ready));
      expect(result.filePath, isNotNull);
      expect(result.draftCount, equals(3));
      expect(result.commandCount, equals(1));
      expect(result.includedEvidenceCount, equals(3));
      expect(result.integrityWarningCount, equals(0));

      // Opaque filename contains zero child/family names or tokens (C1-15).
      expect(result.fileName, isNotNull);
      expect(result.fileName!.contains('SecretAlphaHousehold'), isFalse);
      expect(result.fileName!.contains('SecretChildMaya'), isFalse);
      expect(result.fileName!.contains('fam-a'), isFalse);
      expect(result.fileName!.endsWith('.zip'), isTrue);

      // Staging dir is empty; ready dir has the single published ZIP.
      expect(await h.cacheManager.listStagingExportFiles(), isEmpty);
      expect((await h.cacheManager.listReadyExportFiles()).length, equals(1));

      // Independent PKZIP extraction & verification!
      final verified = ZipStoreArchiveVerifier.verifyFile(result.filePath!);
      expect(verified.archiveSha256Hex, equals(result.archiveSha256));

      final entryPaths = verified.entries.map((e) => e.entryPath).toSet();
      expect(
        entryPaths,
        equals({
          'manifest.json',
          'README.txt',
          'records/local_assessment_drafts.json',
          'records/pending_reward_commands.json',
          'evidence/item_0001/canonical.jpg',
          'evidence/item_0001/original.jpg',
          'evidence/item_0002/canonical.png',
        }),
      );

      // Byte-exact extraction of JPEG canonical, JPEG original, and PNG canonical!
      expect(
        ZipStoreArchiveVerifier.readEntryBytes(
          result.filePath!,
          'evidence/item_0001/canonical.jpg',
        ),
        equals(jpegCanonBytes),
      );
      expect(
        ZipStoreArchiveVerifier.readEntryBytes(
          result.filePath!,
          'evidence/item_0001/original.jpg',
        ),
        equals(jpegOrigBytes),
      );
      expect(
        ZipStoreArchiveVerifier.readEntryBytes(
          result.filePath!,
          'evidence/item_0002/canonical.png',
        ),
        equals(pngCanonBytes),
      );

      // Inspect manifest.json & records/*.json for exact provenance, IDs & redaction!
      final manifestStr = utf8.decode(
        ZipStoreArchiveVerifier.readEntryBytes(
          result.filePath!,
          'manifest.json',
        ),
      );
      final draftsStr = utf8.decode(
        ZipStoreArchiveVerifier.readEntryBytes(
          result.filePath!,
          'records/local_assessment_drafts.json',
        ),
      );
      final cmdsStr = utf8.decode(
        ZipStoreArchiveVerifier.readEntryBytes(
          result.filePath!,
          'records/pending_reward_commands.json',
        ),
      );

      // Zero raw lease tokens, zero raw device paths, zero Family B records!
      for (final blob in [manifestStr, draftsStr, cmdsStr]) {
        expect(blob.contains('SUPER-SECRET-LEASE-TOKEN-XYZ'), isFalse);
        expect(blob.contains('CMD-SECRET-LEASE-999'), isFalse);
        expect(blob.contains(tempDir.path), isFalse);
        expect(blob.contains('d-foreign-fam-b'), isFalse);
        expect(blob.contains('d-empty-fam'), isFalse);
        expect(blob.contains('cmd-foreign-b'), isFalse);
      }

      final manifest = jsonDecode(manifestStr) as Map<String, dynamic>;
      expect(manifest['export_schema_version'], equals(1));
      expect(manifest['export_format'], equals('learnward_local_export_v1'));
      expect(manifest['family_id'], equals('fam-a'));
      expect(manifest['non_mutation_notice'], isA<String>());

      final draftsJson =
          (jsonDecode(draftsStr) as Map<String, dynamic>)['records']
              as List<dynamic>;
      expect(draftsJson.length, equals(3));
      // Hostile localDraftId preserved ONLY inside JSON metadata, never in ZIP path!
      expect(
        draftsJson.any((r) => (r as Map)['local_draft_id'] == hostileDraftId),
        isTrue,
      );
      // Draft 1 leaseToken redacted (`has_active_lease: true`, zero raw token!).
      final jpegExport = draftsJson.firstWhere(
        (r) => (r as Map)['local_draft_id'] == 'd-jpeg-1',
      ) as Map<String, dynamic>;
      expect(jpegExport['has_active_lease'], isTrue);
      expect(jpegExport['has_lease_metadata'], isTrue);

      // Legacy unbound draft tagged `unbound_legacy` with `actor_user_id: null`!
      final legacyExport = draftsJson.firstWhere(
        (r) => (r as Map)['local_draft_id'] == 'd-legacy-unbound',
      ) as Map<String, dynamic>;
      expect(legacyExport['provenance'], equals('unbound_legacy'));
      expect(legacyExport['actor_user_id'], isNull);

      final cmdsJson =
          (jsonDecode(cmdsStr) as Map<String, dynamic>)['records']
              as List<dynamic>;
      expect(cmdsJson.length, equals(1));
      final cmdExport = cmdsJson.single as Map<String, dynamic>;
      expect(cmdExport['provenance'], equals('unbound_legacy'));
      expect(cmdExport['actor_user_id'], isNull);
      expect(cmdExport['has_lease_metadata'], isFalse);

      // Zero SQLite / evidence file mutations across export!
      expect((await db.getLocalDraft('d-legacy-unbound'))!.actorUserId, isNull);
      expect(File(origPath1).readAsBytesSync(), equals(jpegOrigBytes));
      expect(
        File(canonSnap1.filePath).readAsBytesSync(),
        equals(jpegCanonBytes),
      );
      expect(
        File(pngCanonSnap.filePath).readAsBytesSync(),
        equals(pngCanonBytes),
      );
    });

    test('C1-12 & C1-13: missing canonical, corrupted canonical (never substituted with mutable original), and out-of-bounds/symlink evidence are flagged honestly in manifest.json', () async {
      final h = await bootHarness();
      addTearDown(h.container.dispose);

      // Draft 1: canonical exists at save time, then externally deleted -> missing_on_disk!
      final missingCanonSnap = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-miss-1',
        bytes: _jpegBytes(31),
      );
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-miss-1',
          nowUtc: nowUtc,
          localCompressedPhotoPath: missingCanonSnap.filePath,
          sha256Checksum: missingCanonSnap.sha256Checksum,
          updatedAt: nowUtc.add(const Duration(seconds: 30)),
        ),
      );
      File(missingCanonSnap.filePath).deleteSync();

      // Draft 2: canonical mutated by 1 byte while valid mutable original exists ->
      // canonical MUST be omitted & flagged corrupted_checksum_mismatch;
      // original exported ONLY as separate `included_unverified_original`!
      final origValidBytes = _jpegBytes(32);
      final origValidPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-corrupt-2',
        bytes: origValidBytes,
        mediaType: 'image/jpeg',
      );
      final corruptCanonSnap = await fileStore.saveCanonicalEvidenceSnapshot(
        localDraftId: 'd-corrupt-2',
        bytes: _jpegBytes(33),
      );
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-corrupt-2',
          nowUtc: nowUtc,
          localPhotoPath: origValidPath,
          localCompressedPhotoPath: corruptCanonSnap.filePath,
          sha256Checksum: corruptCanonSnap.sha256Checksum,
          updatedAt: nowUtc.add(const Duration(seconds: 20)),
        ),
      );
      // Tamper 1 byte inside canonical file AFTER saving draft!
      final tamperedBytes = List<int>.from(_jpegBytes(33))..[10] ^= 0xFF;
      File(corruptCanonSnap.filePath).writeAsBytesSync(tamperedBytes);

      // Draft 3: tampered SQLite path pointing outside draft_evidence/ (e.g. sqliteFile)!
      // Insert directly via unhardened SQLite connection to simulate DB tampering (C1-13).
      final outsideSecret = File(p.join(tempDir.path, 'outside_secret.jpg'))
        ..writeAsBytesSync(_jpegBytes(99));
      final rawDb = AppDatabase(NativeDatabase(sqliteFile));
      addTearDown(rawDb.close);
      await rawDb.saveLocalDraft(
        _buildDraft(
          id: 'd-escape-3',
          nowUtc: nowUtc,
          localPhotoPath: outsideSecret.path,
          updatedAt: nowUtc.add(const Duration(seconds: 10)),
        ),
      );

      final result = await h.exportService.exportUnsyncedWork();
      expect(result.status, equals(ExportOutcomeStatus.ready));
      expect(
        result.includedEvidenceCount,
        equals(1),
      ); // ONLY Draft 2's confined original!
      expect(result.integrityWarningCount, equals(3));

      final verified = ZipStoreArchiveVerifier.verifyFile(result.filePath!);
      final paths = verified.entries.map((e) => e.entryPath).toSet();
      expect(paths.contains('evidence/item_0001/canonical.jpg'), isFalse);
      expect(paths.contains('evidence/item_0002/canonical.jpg'), isFalse);
      expect(paths.contains('evidence/item_0002/original.jpg'), isTrue);
      expect(paths.contains('evidence/item_0003/original.jpg'), isFalse);

      // Verify manifest statuses & recorded vs actual SHA-256 on corrupted canonical!
      final manifest = jsonDecode(
        utf8.decode(
          ZipStoreArchiveVerifier.readEntryBytes(
            result.filePath!,
            'manifest.json',
          ),
        ),
      ) as Map<String, dynamic>;
      final evList = (manifest['evidence_files'] as List<dynamic>)
          .cast<Map<String, dynamic>>();

      final eMiss = evList.firstWhere((e) => e['local_draft_id'] == 'd-miss-1');
      expect(eMiss['integrity_status'], equals('missing_on_disk'));
      expect(eMiss['archive_path'], isNull);

      final eCorruptCanon = evList.firstWhere(
        (e) =>
            e['local_draft_id'] == 'd-corrupt-2' &&
            e['evidence_kind'] == 'canonical',
      );
      expect(
        eCorruptCanon['integrity_status'],
        equals('corrupted_checksum_mismatch'),
      );
      expect(eCorruptCanon['archive_path'], isNull);
      expect(
        eCorruptCanon['recorded_sha256'],
        equals(corruptCanonSnap.sha256Checksum),
      );
      expect(
        eCorruptCanon['actual_sha256'],
        equals(computeSha256Hex(tamperedBytes)),
      );

      final eOrig2 = evList.firstWhere(
        (e) =>
            e['local_draft_id'] == 'd-corrupt-2' &&
            e['evidence_kind'] == 'original',
      );
      expect(
        eOrig2['integrity_status'],
        equals('included_unverified_original'),
      );
      expect(eOrig2['archive_path'], equals('evidence/item_0002/original.jpg'));

      final eEscape = evList.firstWhere(
        (e) => e['local_draft_id'] == 'd-escape-3',
      );
      expect(eEscape['integrity_status'], equals('rejected_out_of_bounds'));
      expect(eEscape['archive_path'], isNull);
    });

    test('C1-14, C1-33, C1-35: staging crash leaves ready/ empty, limit exceeded cleans up staging, and cold-start Hydrating purges stale cache without touching draft_evidence/', () async {
      // Seed a durable evidence photo that MUST NEVER be deleted by cache purges!
      final durablePhoto = await fileStore.saveDurableEvidence(
        localDraftId: 'd-keep-safe',
        bytes: _jpegBytes(41),
        mediaType: 'image/jpeg',
      );

      // Pre-seed stale staging & ready files BEFORE cold start (C1-33)!
      final staleReady =
          File(
              p.join(cacheDir.path, 'exports', 'ready', 'stale_prior_user.zip'),
            )
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('stale-zip');
      final staleTmp =
          File(p.join(cacheDir.path, 'exports', 'staging', 'partial_crash.tmp'))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('partial-tmp');

      // Cold start: rehydrate() executes purgeExportCacheOnColdStart() while in Hydrating!
      final h = await bootHarness();
      addTearDown(h.container.dispose);

      expect(staleReady.existsSync(), isFalse);
      expect(staleTmp.existsSync(), isFalse);
      expect(h.sharePort.revokeCallCount, greaterThanOrEqualTo(1));
      expect(File(durablePhoto).existsSync(), isTrue);

      // C1-14: Fault injected mid-staging deletes .tmp and leaves ready/ empty!
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-crash-stage',
          nowUtc: nowUtc,
          localPhotoPath: durablePhoto,
        ),
      );
      final faultRes = await h.exportService.exportUnsyncedWork(
        simulateStagingFailureForTest: true,
      );
      expect(faultRes.status, equals(ExportOutcomeStatus.failed));
      expect(await h.cacheManager.listStagingExportFiles(), isEmpty);
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);
      expect(File(durablePhoto).existsSync(), isTrue);

      // C1-35: Resource limit exceeded deletes .tmp and leaves ready/ empty!
      final limitRes = await h.exportService.exportUnsyncedWork(
        limitsOverride: const ExportBundleLimits(maxEvidenceEntryBytes: 5),
      );
      expect(limitRes.status, equals(ExportOutcomeStatus.limitExceeded));
      expect(await h.cacheManager.listStagingExportFiles(), isEmpty);
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);
      expect(File(durablePhoto).existsSync(), isTrue);
    });

    test('C1-32: scope invalidation races during isolate, inside publication mutex before rename, after rename before share, and while share sheet is open', () async {
      final h = await bootHarness();
      addTearDown(h.container.dispose);

      await db.saveLocalDraft(_buildDraft(id: 'd-race-1', nowUtc: nowUtc));

      // (a) Sign-out while worker isolate assembled archive -> aborted, 0 ready/ files!
      final raceA = await h.exportService.exportUnsyncedWork(
        onBeforePublishForTest: () async {
          h.authPort.signOut();
          h.refreshAuthState();
          h.controller.applyContainmentInvalidation(
            targetStatus: ColdStartContainmentStatus.unauthenticated,
            reason: 'c1_32a_sign_out_during_isolate',
          );
        },
      );
      expect(raceA.status, equals(ExportOutcomeStatus.abortedScopeChanged));
      await h.cacheManager.waitForPendingPurges();
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);
      expect(await h.cacheManager.listStagingExportFiles(), isEmpty);
      expect(h.sharePort.shareCallCount, equals(0));

      // Re-auth Adult A in Family A.
      h.authPort.setContext(
        ValidatedActorContext(
          userId: 'adult-a',
          sessionGeneration: 'adult-a:2',
          observedAt: nowUtc,
          role: 'owner',
        ),
      );
      h.refreshAuthState();
      await h.controller.rehydrate();

      // (b) Family switch (A -> B) inside _ExportCacheMutex right BEFORE renameSync ->
      //     synchronous exportCacheEpoch check prevents stale ready/ recreation!
      final raceB = await h.exportService.exportUnsyncedWork(
        onInsidePublishMutexBeforeRenameForTest: () async {
          await h.controller.switchActiveFamily(familyB);
        },
      );
      expect(raceB.status, equals(ExportOutcomeStatus.abortedScopeChanged));
      await h.cacheManager.waitForPendingPurges();
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);
      expect(await h.cacheManager.listStagingExportFiles(), isEmpty);
      expect(h.sharePort.shareCallCount, equals(0));

      // Switch back to Family A.
      await h.controller.switchActiveFamily(familyA);
      await h.cacheManager.waitForPendingPurges();

      // (c) Sign-out AFTER rename into ready/ and BEFORE share sheet invocation ->
      //     ExportSharePort.shareExportFile is NEVER called, ready/ purged!
      final raceC = await h.exportService.exportUnsyncedWork(
        invokeShareSheet: true,
        onAfterPublishBeforeShareForTest: (readyPath) async {
          expect(File(readyPath).existsSync(), isTrue);
          h.authPort.signOut();
          h.refreshAuthState();
          h.controller.applyContainmentInvalidation(
            targetStatus: ColdStartContainmentStatus.unauthenticated,
            reason: 'c1_32c_sign_out_before_share',
          );
        },
      );
      expect(raceC.status, equals(ExportOutcomeStatus.abortedScopeChanged));
      await h.cacheManager.waitForPendingPurges();
      expect(h.sharePort.shareCallCount, equals(0));
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);

      // (d) Sign-out WHILE share sheet is open -> revokeActiveGrantsAndPurge invoked
      //     and ready/ purged immediately!
      final openShareCompleter = Completer<void>();
      final releaseShare = Completer<void>();
      final blockingSharePort = _RecordingExportSharePort(
        onShare: (_, _, _) async {
          openShareCompleter.complete();
          await releaseShare.future;
          return const ExportShareResult(status: ExportShareStatus.dismissed);
        },
      );
      final hD = await bootHarness(overrideSharePort: blockingSharePort);
      addTearDown(hD.container.dispose);

      final shareFuture = hD.exportService.exportUnsyncedWork(
        invokeShareSheet: true,
      );
      await openShareCompleter.future;

      final revokesBefore = blockingSharePort.revokeCallCount;
      hD.authPort.signOut();
      hD.refreshAuthState();
      hD.controller.applyContainmentInvalidation(
        targetStatus: ColdStartContainmentStatus.unauthenticated,
        reason: 'c1_32d_sign_out_during_share_sheet',
      );
      await hD.cacheManager.waitForPendingPurges();
      expect(blockingSharePort.revokeCallCount, greaterThan(revokesBefore));
      expect(await hD.cacheManager.listReadyExportFiles(), isEmpty);

      releaseShare.complete();
      final raceD = await shareFuture;
      expect(raceD.status, equals(ExportOutcomeStatus.abortedScopeChanged));
      expect(await hD.cacheManager.listReadyExportFiles(), isEmpty);
      await hD.controller.rehydrate();
      hD.container.dispose();
      h.container.dispose();

      // (e) Publication mutex concurrency proof: purge holds `_ExportCacheMutex`
      //     while a stale worker attempts `publishStagedFileAtomically`; after
      //     purge finishes, stale worker enters mutex, sees invalidated epoch,
      //     deletes its `.tmp`, and NEVER recreates a file in `ready/`.
      final purgeEntered = Completer<void>();
      final releasePurge = Completer<void>();
      final mutexCache = ExportCacheManager(
        baseCacheDirectory: cacheDir,
        onBeforePurgeDeleteForTest: () async {
          if (!purgeEntered.isCompleted) {
            purgeEntered.complete();
          }
          await releasePurge.future;
        },
      );
      final staleToken = ExportScopeToken(
        actorUserId: 'adult-a',
        sessionGeneration: 'adult-a:1',
        verifiedFamilyId: 'fam-a',
        containmentEpoch: 1,
        sessionScopeEpoch: 1,
        exportCacheEpoch: 1,
        capturedAtUtc: nowUtc,
      );
      final stagedTmp = await mutexCache.allocateStagingFilePath(
        opaqueExportId: 'stale_worker_race',
      );
      File(stagedTmp).writeAsStringSync('stale-archive-bytes');

      // Engage synchronous invalidation (epoch 1 -> 2), which acquires `_mutex` and pauses!
      mutexCache.onScopeInvalidated(newEpoch: 2, reason: 'concurrent_sign_out');
      await purgeEntered.future;

      // Stale worker queues publication behind the in-flight purge!
      final stalePublishFuture = mutexCache.publishStagedFileAtomically(
        stagingTmpPath: stagedTmp,
        readyFileName: 'learnward-recovery-stale.zip',
        scopeToken: staleToken,
        isScopeStillValid: () =>
            true, // Even if caller predicate were stale, epoch check blocks!
      );

      releasePurge.complete();
      final stalePublishRes = await stalePublishFuture;
      await mutexCache.waitForPendingPurges();

      expect(
        stalePublishRes.status,
        equals(ExportCachePublishStatus.abortedScopeChanged),
      );
      expect(File(stagedTmp).existsSync(), isFalse);
      expect(await mutexCache.listReadyExportFiles(), isEmpty);
    });

    test('C1-16: online server family data export publishes via frozen export_family_data_json and fails closed with 0 files on offline, revoked, Child Mode, 42501, and scope change', () async {
      var rpcMode = 'ok';
      final customRepo = _ConfigurableExportFamilyRepository(
        initialFamilies: [familyA, familyB],
        onExportFamilyDataJson: (familyId) async {
          if (rpcMode == '42501') {
            throw const PostgrestException(
              message: 'permission denied for function export_family_data_json',
              code: '42501',
            );
          }
          return {
            'export_version': 1,
            'exported_at': nowUtc.toIso8601String(),
            'family': {'id': familyId.value, 'name': familyA.name},
            'children': const <Map<String, Object?>>[],
          };
        },
      );

      final h = await bootHarness(overrideFamilyRepo: customRepo);
      addTearDown(h.container.dispose);

      // 1. Offline -> blockedOfflineOrUnverified, 0 RPC, 0 files!
      h.setVerifyOutcome(
        const SessionAuthorizationUnverified(reason: 'offline'),
      );
      final offlineRes = await h.exportService.exportServerFamilyData();
      expect(
        offlineRes.status,
        equals(ExportOutcomeStatus.blockedOfflineOrUnverified),
      );
      expect(customRepo.exportRpcCallCount, equals(0));
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);

      // 2. Revoked membership -> blockedMembershipRevoked, 0 RPC, 0 files!
      h.setVerifyOutcome(
        const ConfirmedAdultMembershipRevoked(reason: 'revoked'),
      );
      final revokedRes = await h.exportService.exportServerFamilyData();
      expect(
        revokedRes.status,
        equals(ExportOutcomeStatus.blockedMembershipRevoked),
      );
      expect(customRepo.exportRpcCallCount, equals(0));
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);

      // Restore verified active adult.
      h.setVerifyOutcome(
        AuthorizedActiveAdult(
          verifiedRole: VerifiedAdultRole.owner,
          verifiedFamily: familyA,
          verifiedChild: childA,
          verifiedFamilies: [familyA, familyB],
          verifiedRolesByFamilyId: {
            familyA.id.value: VerifiedAdultRole.owner,
            familyB.id.value: VerifiedAdultRole.owner,
          },
        ),
      );
      await h.controller.rehydrate();

      // 3. RPC 42501 -> blockedRemotePolicyDenied, 0 files written, cache purged!
      rpcMode = '42501';
      final deniedRes = await h.exportService.exportServerFamilyData();
      expect(
        deniedRes.status,
        equals(ExportOutcomeStatus.blockedRemotePolicyDenied),
      );
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);
      expect(await h.cacheManager.listStagingExportFiles(), isEmpty);

      // 4. Child Mode -> blockedNotVerifiedParentMode, 0 files!
      rpcMode = 'ok';
      await h.controller.submitInitialPinSetup('1234');
      await h.controller.enterChildMode(childA);
      final childRes = await h.exportService.exportServerFamilyData();
      expect(
        childRes.status,
        equals(ExportOutcomeStatus.blockedNotVerifiedParentMode),
      );
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);

      // Exit Child Mode back to verified Parent Mode.
      await h.controller.submitParentGateUnlock('1234');

      // 5. Scope switch after RPC before publication -> abortedScopeChanged, 0 ready/ files!
      final raceRes = await h.exportService.exportServerFamilyData(
        onAfterRpcBeforePublishForTest: () async {
          await h.controller.switchActiveFamily(familyB);
        },
      );
      expect(raceRes.status, equals(ExportOutcomeStatus.abortedScopeChanged));
      await h.cacheManager.waitForPendingPurges();
      expect(await h.cacheManager.listReadyExportFiles(), isEmpty);

      // Switch back to Family A and succeed cleanly!
      await h.controller.switchActiveFamily(familyA);
      await h.cacheManager.waitForPendingPurges();

      final okRes = await h.exportService.exportServerFamilyData();
      expect(okRes.status, equals(ExportOutcomeStatus.ready));
      expect(okRes.exportVersion, equals(1));
      expect(okRes.filePath, isNotNull);
      expect(okRes.fileName!.endsWith('.json'), isTrue);
      expect(okRes.fileName!.contains('SecretAlphaHousehold'), isFalse);

      final parsedJson = jsonDecode(
        File(okRes.filePath!).readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(parsedJson['export_version'], equals(1));
      expect((parsedJson['family'] as Map)['id'], equals('fam-a'));
    });

    test('ManualAbandonmentCoordinator delegates exclusively to WP1 production arbiter (Q1 blocked, eligible committed + GC retired)', () async {
      final h = await bootHarness();
      addTearDown(h.container.dispose);

      // Quarantined draft stays blocked via coordinator -> WP1 arbiter!
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-coord-q',
          nowUtc: nowUtc,
          submissionStatus: DraftSubmissionStatus.terminalError,
          lastErrorMessage: DraftRecoveryCode.format(
            DraftRecoveryCode.quarantinedUnknownOutcome,
          ),
        ),
      );
      final qDraft = (await db.getLocalDraft('d-coord-q'))!;
      final qBlocked = await h.coordinator.abandonDraft(
        expectedDraft: qDraft,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        targetFamilyId: 'fam-a',
      );
      expect(
        qBlocked.status,
        equals(ManualAbandonmentStatus.blockedIneligibleState),
      );
      expect(await db.getLocalDraft('d-coord-q'), isNotNull);

      // Eligible own editable draft with photo commits & retires cleanly via WP1 arbiter!
      final photoPath = await fileStore.saveDurableEvidence(
        localDraftId: 'd-coord-ok',
        bytes: _jpegBytes(77),
        mediaType: 'image/jpeg',
      );
      await db.saveLocalDraft(
        _buildDraft(
          id: 'd-coord-ok',
          nowUtc: nowUtc,
          localPhotoPath: photoPath,
        ),
      );
      final okDraft = (await db.getLocalDraft('d-coord-ok'))!;
      final okRes = await h.coordinator.abandonDraft(
        expectedDraft: okDraft,
        reason: DraftAbandonmentReason.editableDraftByOriginalActor,
        targetFamilyId: 'fam-a',
      );
      expect(okRes.status, equals(ManualAbandonmentStatus.completed));
      expect(await db.getLocalDraft('d-coord-ok'), isNull);
      expect(File(photoPath).existsSync(), isFalse);
      expect(
        RetiredEvidencePathsV1.parseOrEmpty(
          await db.readMetadata(EvidenceGcMetadataKeys.retiredEvidencePathsV1),
        ).matchesIdentity(EvidencePathNormalizer.normalize(photoPath)),
        isTrue,
      );
    });
  });
}
