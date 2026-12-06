import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learnward/app/bootstrap/in_memory_repositories.dart'
    as mobile_mem;
import 'package:learnward/features/assessments/services/local_evidence_file_store.dart';
import 'package:learnward/features/recovery/services/export_cache_manager.dart';
import 'package:learnward/features/recovery/services/method_channel_export_share_port.dart';
import 'package:learnward/features/recovery/services/unsynced_work_export_service.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_domain/learnward_domain.dart';
import 'package:learnward_test_support/learnward_test_support.dart';
import 'package:path/path.dart' as p;

final class _ScopeArbiterStub implements ManualRecoveryArbiterPort {
  _ScopeArbiterStub({
    required this.familyId,
    required this.actorUserId,
    required this.sessionGeneration,
    required this.cacheManager,
  });

  final String familyId;
  final String actorUserId;
  final String sessionGeneration;
  final ExportCacheManager cacheManager;

  int epoch = 1;
  bool verifiedParentMode = true;

  void invalidateScope(String reason) {
    epoch++;
    verifiedParentMode = false;
    cacheManager.onScopeInvalidated(newEpoch: epoch, reason: reason);
  }

  @override
  ExportScopeToken? captureVerifiedExportScope() {
    if (!verifiedParentMode) return null;
    return ExportScopeToken(
      actorUserId: actorUserId,
      sessionGeneration: sessionGeneration,
      verifiedFamilyId: familyId,
      containmentEpoch: epoch,
      sessionScopeEpoch: epoch,
      exportCacheEpoch: epoch,
      capturedAtUtc: DateTime.utc(2026, 12, 4, 12, 0),
    );
  }

  @override
  bool isExportScopeStillValid(ExportScopeToken token) {
    return verifiedParentMode &&
        token.verifiedFamilyId == familyId &&
        token.actorUserId == actorUserId &&
        token.sessionGeneration == sessionGeneration &&
        token.exportCacheEpoch == epoch;
  }

  @override
  Future<ManualAbandonmentResult> submitManualDraftAbandonment({
    required String localDraftId,
    required String targetFamilyId,
    required LocalAssessmentDraft expectedDraft,
    required DraftAbandonmentReason reason,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) => throw UnimplementedError();

  @override
  Future<ManualAbandonmentResult> submitManualCommandAbandonment({
    required String commandId,
    required String targetFamilyId,
    required PendingRewardCommand expectedCommand,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) => throw UnimplementedError();

  @override
  Future<GcSweepSummary> runPendingEvidenceGcSweep({
    Future<void> Function(EvidenceGcTicketV1 ticket)? onBeforeTicketForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)? onPreUnlinkForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)?
    onAfterUnlinkBeforeFinalizeForTest,
  }) => throw UnimplementedError();
}

final class _UnusedFamilyRepo implements FamilyRepository {
  @override
  Future<Family> createFamily({
    required String name,
    required String timezone,
    required String locale,
  }) => throw UnimplementedError();

  @override
  Future<Map<String, dynamic>> exportFamilyDataJson(FamilyId familyId) =>
      throw UnimplementedError();

  @override
  Future<List<Family>> listMyFamilies() async => const [];

  @override
  Future<FamilyMembership?> getMyMembership(FamilyId familyId) async => null;
}

final class _UnusedVerifier implements ContainmentAuthorizationVerifier {
  @override
  Future<ContainmentVerificationOutcome> verifySession({
    required ValidatedActorContext context,
    PersistedChildModeSession? persistedChildSession,
    FamilyId? preferredFamilyId,
    ChildId? targetChildId,
    FamilyId? targetFamilyId,
  }) => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(MethodChannelExportSharePort.channelName);

  group('WP3 MethodChannelExportSharePort Contract Tests (Q3, C1-I19, C1-32)', () {
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('Forwards confined path, MIME type, subject, and valid sharePositionOrigin rect; maps all truthful outcomes', () async {
      final recordedCalls = <MethodCall>[];
      var nextStatus = 'shared';

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            recordedCalls.add(call);
            if (call.method == 'shareExportFile') {
              return {'status': nextStatus};
            }
            if (call.method == 'revokeActiveGrantsAndPurge') {
              return {'ok': true, 'revokedCount': 1};
            }
            return null;
          });

      final port = MethodChannelExportSharePort(
        isSupportedPlatform: () => true,
      );

      final shared = await port.shareExportFile(
        filePath: '/cache/exports/ready/learnward-recovery-12345678.zip',
        mimeType: 'application/zip',
        subject: 'LearnWard Local Recovery Bundle',
        sharePositionOrigin: const ExportShareOriginRect(
          left: 24,
          top: 120,
          width: 180,
          height: 48,
        ),
      );
      expect(shared.status, equals(ExportShareStatus.shared));
      expect(shared.externalCopyNotice, contains('cannot be revoked'));
      expect(recordedCalls.length, equals(1));
      final args = Map<String, dynamic>.from(
        recordedCalls.first.arguments as Map,
      );
      expect(
        args['filePath'],
        equals('/cache/exports/ready/learnward-recovery-12345678.zip'),
      );
      expect(args['mimeType'], equals('application/zip'));
      expect(args['subject'], equals('LearnWard Local Recovery Bundle'));
      expect(args['sharePositionOrigin'], {
        'x': 24.0,
        'y': 120.0,
        'width': 180.0,
        'height': 48.0,
      });

      // Zero-size origin rect is omitted so iOS falls back to bounded center rect
      nextStatus = 'dismissed';
      final dismissed = await port.shareExportFile(
        filePath: '/cache/exports/ready/learnward-family-export-12345678.json',
        mimeType: 'application/json',
        subject: 'LearnWard Family Data Export (JSON)',
        sharePositionOrigin: const ExportShareOriginRect(
          left: 0,
          top: 0,
          width: 0,
          height: 0,
        ),
      );
      expect(dismissed.status, equals(ExportShareStatus.dismissed));
      final args2 = Map<String, dynamic>.from(
        recordedCalls[1].arguments as Map,
      );
      expect(args2.containsKey('sharePositionOrigin'), isFalse);

      nextStatus = 'blocked_scope_invalidated';
      final blocked = await port.shareExportFile(
        filePath: '/cache/exports/ready/bundle.zip',
        mimeType: 'application/zip',
        subject: 'LearnWard Export',
      );
      expect(blocked.status, equals(ExportShareStatus.blockedScopeInvalidated));

      nextStatus = 'unsupported';
      final unsupported = await port.shareExportFile(
        filePath: '/cache/exports/ready/bundle.zip',
        mimeType: 'application/zip',
        subject: 'LearnWard Export',
      );
      expect(unsupported.status, equals(ExportShareStatus.unsupported));

      nextStatus = 'unexpected_unknown_value';
      final failed = await port.shareExportFile(
        filePath: '/cache/exports/ready/bundle.zip',
        mimeType: 'application/zip',
        subject: 'LearnWard Export',
      );
      expect(failed.status, equals(ExportShareStatus.failed));
    });

    test('Fail-closed on disallowed MIME types, empty path, MissingPluginException, PlatformException & unsupported platform', () async {
      var channelInvocations = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            channelInvocations++;
            throw PlatformException(
              code: 'INVALID_EXPORT_PATH',
              message: 'Rejected symlink/out-of-bounds path.',
            );
          });

      final mobilePort = MethodChannelExportSharePort(
        isSupportedPlatform: () => true,
      );

      // Disallowed MIME type blocked before calling native channel
      final badMime = await mobilePort.shareExportFile(
        filePath: '/cache/exports/ready/file.txt',
        mimeType: 'text/plain',
        subject: 'Test',
      );
      expect(badMime.status, equals(ExportShareStatus.failed));
      expect(channelInvocations, equals(0));

      // PlatformException mapped cleanly to failed
      final nativeReject = await mobilePort.shareExportFile(
        filePath: '/cache/exports/ready/escape.zip',
        mimeType: 'application/zip',
        subject: 'Test',
      );
      expect(nativeReject.status, equals(ExportShareStatus.failed));
      expect(channelInvocations, equals(1));

      // MissingPluginException mapped cleanly to unsupported
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      final missing = await mobilePort.shareExportFile(
        filePath: '/cache/exports/ready/bundle.zip',
        mimeType: 'application/zip',
        subject: 'Test',
      );
      expect(missing.status, equals(ExportShareStatus.unsupported));

      // Unsupported desktop host returns unsupported on share & no-ops revoke
      final desktopPort = MethodChannelExportSharePort(
        isSupportedPlatform: () => false,
      );
      final desktopShare = await desktopPort.shareExportFile(
        filePath: '/cache/exports/ready/bundle.zip',
        mimeType: 'application/zip',
        subject: 'Test',
      );
      expect(desktopShare.status, equals(ExportShareStatus.unsupported));
      await expectLater(desktopPort.revokeActiveGrantsAndPurge(), completes);
    });

    test('R48-01 revokeActiveGrantsAndPurge requires explicit boolean ok == true; rejects ok:false, null, empty map, missing ok, malformed ok & native exceptions', () async {
      final mobilePort = MethodChannelExportSharePort(
        isSupportedPlatform: () => true,
      );

      // 1. {"ok": true} -> success
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            expect(call.method, equals('revokeActiveGrantsAndPurge'));
            return {
              'ok': true,
              'attemptedCount': 1,
              'revokedCount': 1,
              'failedCount': 0,
              'remainingTrackedCount': 0,
            };
          });
      await expectLater(mobilePort.revokeActiveGrantsAndPurge(), completes);

      // 2. {"ok": false} -> failure (REVOKE_FAILED)
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            return {
              'ok': false,
              'attemptedCount': 2,
              'revokedCount': 1,
              'failedCount': 1,
              'remainingTrackedCount': 1,
              'reason': 'Failed to revoke 1 of 2 active URI grant(s).',
            };
          });
      await expectLater(
        mobilePort.revokeActiveGrantsAndPurge(),
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', equals('REVOKE_FAILED'))
              .having((e) => e.message, 'message', contains('1 of 2')),
        ),
      );

      // 3. null response -> failure (REVOKE_INVALID_RESPONSE)
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
      await expectLater(
        mobilePort.revokeActiveGrantsAndPurge(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            equals('REVOKE_INVALID_RESPONSE'),
          ),
        ),
      );

      // 4. empty map {} -> failure
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (call) async => <String, Object>{},
          );
      await expectLater(
        mobilePort.revokeActiveGrantsAndPurge(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            equals('REVOKE_INVALID_RESPONSE'),
          ),
        ),
      );

      // 5. missing ok key -> failure
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (call) async => <String, Object>{'revokedCount': 2},
          );
      await expectLater(
        mobilePort.revokeActiveGrantsAndPurge(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            equals('REVOKE_INVALID_RESPONSE'),
          ),
        ),
      );

      // 6. malformed ok types (string, int, null, non-map) -> failure
      for (final malformed in <Object?>[
        {'ok': 'true'},
        {'ok': 1},
        {'ok': null},
        'ok',
        true,
      ]) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async => malformed);
        await expectLater(
          mobilePort.revokeActiveGrantsAndPurge(),
          throwsA(
            isA<PlatformException>().having(
              (e) => e.code,
              'code',
              equals('REVOKE_INVALID_RESPONSE'),
            ),
          ),
          reason: 'Malformed response $malformed must fail closed',
        );
      }

      // 7. Native PlatformException & MissingPluginException propagate fail-closed
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw PlatformException(
              code: 'NATIVE_CRASH',
              message: 'Simulated OS revocation exception',
            );
          });
      await expectLater(
        mobilePort.revokeActiveGrantsAndPurge(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            equals('NATIVE_CRASH'),
          ),
        ),
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await expectLater(
        mobilePort.revokeActiveGrantsAndPurge(),
        throwsA(isA<MissingPluginException>()),
      );
    });

    test('R48-01 Honest ExportCacheManager separation: verifiedClean on ok:true vs localCacheCleanShareRevokeDegraded on partial failure, ok:false, null, missing ok, or native exception (all ready & staging files still deleted)', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'learnward_wp3_revoke_sep_',
      );
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final readyDir = Directory(p.join(tempDir.path, 'exports', 'ready'))
        ..createSync(recursive: true);
      final stagingDir = Directory(p.join(tempDir.path, 'exports', 'staging'))
        ..createSync(recursive: true);

      // Case 1: Native revoke succeeds with explicit ok: true -> verifiedClean
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'revokeActiveGrantsAndPurge') {
              return {
                'ok': true,
                'attemptedCount': 1,
                'revokedCount': 1,
                'failedCount': 0,
                'remainingTrackedCount': 0,
              };
            }
            return null;
          });

      File(p.join(readyDir.path, 'bundle1.zip')).writeAsBytesSync([1, 2, 3]);
      File(p.join(stagingDir.path, 'exp_1.tmp')).writeAsBytesSync([7, 8, 9]);
      final sharePort = MethodChannelExportSharePort(
        isSupportedPlatform: () => true,
      );
      final cacheManager = ExportCacheManager(
        baseCacheDirectory: tempDir,
        sharePort: sharePort,
      );

      final cleanResult = await cacheManager.purgeExportsAndRevokeGrants(
        reason: 'sign_out',
      );
      expect(cleanResult.status, equals(ExportCachePurgeStatus.verifiedClean));
      expect(cleanResult.isFullyClean, isTrue);
      expect(cleanResult.shareRevocationSucceeded, isTrue);
      expect(await cacheManager.listReadyExportFiles(), isEmpty);
      expect(await cacheManager.listStagingExportFiles(), isEmpty);

      // Case 2: Partial native failure (1 revoked, 1 failed -> ok: false),
      // null response, missing ok, malformed ok, and PlatformException ALL
      // still delete ready/ & staging/ files and classify as
      // localCacheCleanShareRevokeDegraded!
      final failingHandlers =
          <(String label, Future<dynamic> Function(MethodCall) handler)>[
            (
              'partial_native_failure',
              (call) async => {
                'ok': false,
                'attemptedCount': 2,
                'revokedCount': 1,
                'failedCount': 1,
                'remainingTrackedCount': 1,
                'reason': 'Failed to revoke 1 of 2 active URI grant(s).',
              },
            ),
            ('null_ack', (call) async => null),
            ('empty_map', (call) async => <String, Object>{}),
            ('missing_ok', (call) async => {'revokedCount': 1}),
            ('malformed_ok', (call) async => {'ok': 'true'}),
            (
              'platform_exception',
              (call) async => throw PlatformException(
                code: 'REVOKE_ERROR',
                message: 'Native channel failure',
              ),
            ),
          ];

      for (final (label, handler) in failingHandlers) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, handler);

        File(p.join(readyDir.path, 'ready_$label.zip'))
            .writeAsBytesSync([4, 5, 6]);
        File(p.join(stagingDir.path, 'stage_$label.tmp'))
            .writeAsBytesSync([1, 2, 3]);

        final degradedResult = await cacheManager.purgeExportsAndRevokeGrants(
          reason: 'family_switch_$label',
        );
        expect(
          degradedResult.status,
          equals(ExportCachePurgeStatus.localCacheCleanShareRevokeDegraded),
          reason: 'Case $label must report localCacheCleanShareRevokeDegraded',
        );
        expect(degradedResult.isLocalCacheVerifiedEmpty, isTrue);
        expect(degradedResult.isFullyClean, isFalse);
        expect(degradedResult.shareRevocationSucceeded, isFalse);
        expect(
          await cacheManager.listReadyExportFiles(),
          isEmpty,
          reason: 'Local ready/ files must still be removed for $label',
        );
        expect(
          await cacheManager.listStagingExportFiles(),
          isEmpty,
          reason: 'Local staging/ files must still be removed for $label',
        );
      }
    });

    test('C1-32 End-to-end UnsyncedWorkExportService revalidates scope before native channel and revokes active share on scope change', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'learnward_wp3_e2e_share_',
      );
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final nowUtc = DateTime.utc(2026, 12, 4, 12, 0);
      final metaStore = mobile_mem.InMemoryMobileMetadataStore();
      final draftStore = mobile_mem.InMemoryLocalDraftStore(
        metadataStore: metaStore,
      );
      final cmdStore = mobile_mem.InMemoryPendingRewardCommandStore(
        metadataStore: metaStore,
      );
      final authPort = FakeAuthSessionPort()
        ..setContext(
          ValidatedActorContext(
            userId: 'adult-a',
            sessionGeneration: 'gen-1',
            observedAt: nowUtc,
            role: 'owner',
          ),
        );
      final evidenceStore = DefaultLocalEvidenceFileStore(
        baseDirectory: Directory(p.join(tempDir.path, 'docs')),
      );

      var shareCalls = 0;
      var revokeCalls = 0;
      final shareCompleter = Completer<Map<String, dynamic>>();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'shareExportFile') {
              shareCalls++;
              return shareCompleter.future;
            }
            if (call.method == 'revokeActiveGrantsAndPurge') {
              revokeCalls++;
              if (!shareCompleter.isCompleted) {
                shareCompleter.complete({
                  'status': 'blocked_scope_invalidated',
                  'reason': 'Native share dismissed on scope invalidation.',
                });
              }
              return {'ok': true, 'revokedCount': 1};
            }
            return null;
          });

      final sharePort = MethodChannelExportSharePort(
        isSupportedPlatform: () => true,
      );
      final cacheManager = ExportCacheManager(
        baseCacheDirectory: tempDir,
        sharePort: sharePort,
      );
      final arbiter = _ScopeArbiterStub(
        familyId: 'fam-a',
        actorUserId: 'adult-a',
        sessionGeneration: 'gen-1',
        cacheManager: cacheManager,
      );
      final exportService = UnsyncedWorkExportService(
        arbiterPort: arbiter,
        draftStore: draftStore,
        commandStore: cmdStore,
        evidenceFileStore: evidenceStore,
        familyRepository: _UnusedFamilyRepo(),
        authSessionPort: authPort,
        authorizationVerifier: _UnusedVerifier(),
        cacheManager: cacheManager,
        sharePort: sharePort,
        clock: () => nowUtc,
      );

      // Start export with share sheet; trigger scope invalidation while native share is active!
      final exportFuture = exportService.exportUnsyncedWork(
        invokeShareSheet: true,
        sharePositionOrigin: const ExportShareOriginRect(
          left: 10,
          top: 20,
          width: 100,
          height: 48,
        ),
      );

      // Wait until native shareExportFile has been invoked
      while (shareCalls == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      arbiter.invalidateScope('enter_child_mode');
      final result = await exportFuture;
      await cacheManager.waitForPendingPurges();

      expect(shareCalls, equals(1));
      expect(revokeCalls, greaterThanOrEqualTo(1));
      expect(result.status, equals(ExportOutcomeStatus.abortedScopeChanged));
      expect(await cacheManager.listReadyExportFiles(), isEmpty);
      expect(await cacheManager.listStagingExportFiles(), isEmpty);
    });
  });

  group(
    'WP3 Native Android & iOS Security Configuration Verification (Q3)',
    () {
      String resolveMobileRoot() {
        // Works whether `flutter test` runs from repo root or `apps/mobile`.
        if (Directory('android/app/src/main').existsSync()) {
          return Directory.current.path;
        }
        return p.join(Directory.current.path, 'apps', 'mobile');
      }

      test('Android FileProvider XML exposes ONLY cache-path exports/ready/ and Manifest has zero broad storage permissions', () {
        final mobileRoot = resolveMobileRoot();
        final pathsXml = File(
          p.join(
            mobileRoot,
            'android',
            'app',
            'src',
            'main',
            'res',
            'xml',
            'recovery_export_paths.xml',
          ),
        );
        expect(pathsXml.existsSync(), isTrue);
        final pathsContent = pathsXml.readAsStringSync();

        expect(pathsContent, contains('<cache-path'));
        expect(pathsContent, contains('name="recovery_exports"'));
        expect(pathsContent, contains('path="exports/ready/"'));
        // Must NEVER expose broader roots or external/app files directories
        expect(pathsContent, isNot(contains('<files-path')));
        expect(pathsContent, isNot(contains('<external-path')));
        expect(pathsContent, isNot(contains('<external-files-path')));
        expect(pathsContent, isNot(contains('<external-cache-path')));
        expect(pathsContent, isNot(contains('<root-path')));
        expect(
          RegExp(r'<cache-path\b').allMatches(pathsContent).length,
          equals(1),
        );

        final manifest = File(
          p.join(
            mobileRoot,
            'android',
            'app',
            'src',
            'main',
            'AndroidManifest.xml',
          ),
        );
        expect(manifest.existsSync(), isTrue);
        final manifestContent = manifest.readAsStringSync();

        expect(
          manifestContent,
          contains('android:name="androidx.core.content.FileProvider"'),
        );
        expect(
          manifestContent,
          contains(
            'android:authorities="\${applicationId}.recovery_export_provider"',
          ),
        );
        expect(manifestContent, contains('android:exported="false"'));
        expect(manifestContent, contains('android:grantUriPermissions="true"'));
        expect(
          manifestContent,
          contains('android:resource="@xml/recovery_export_paths"'),
        );

        // Zero broad storage permissions
        expect(manifestContent, isNot(contains('READ_EXTERNAL_STORAGE')));
        expect(manifestContent, isNot(contains('WRITE_EXTERNAL_STORAGE')));
        expect(manifestContent, isNot(contains('MANAGE_EXTERNAL_STORAGE')));
        expect(manifestContent, isNot(contains('READ_MEDIA_')));

        final kotlinHandler = File(
          p.join(
            mobileRoot,
            'android',
            'app',
            'src',
            'main',
            'kotlin',
            'com',
            'learnward',
            'app',
            'RecoveryExportShareHandler.kt',
          ),
        );
        expect(kotlinHandler.existsSync(), isTrue);
        final ktContent = kotlinHandler.readAsStringSync();
        expect(ktContent, contains('com.learnward.app/recovery_export_share'));
        expect(ktContent, contains('FLAG_GRANT_READ_URI_PERMISSION'));
        expect(ktContent, contains('revokeUriPermission'));
        expect(ktContent, contains('Intent.ACTION_SEND'));
        expect(ktContent, contains('Intent.createChooser'));
        expect(ktContent, contains('isSymbolicLink'));
      });

      test('iOS Info.plist does NOT enable UIFileSharingEnabled or LSSupportsOpeningDocumentsInPlace, and AppDelegate enforces confinement & iPad popover safety', () {
        final mobileRoot = resolveMobileRoot();
        final infoPlist = File(
          p.join(mobileRoot, 'ios', 'Runner', 'Info.plist'),
        );
        expect(infoPlist.existsSync(), isTrue);
        final plistContent = infoPlist.readAsStringSync();

        expect(plistContent, isNot(contains('UIFileSharingEnabled')));
        expect(
          plistContent,
          isNot(contains('LSSupportsOpeningDocumentsInPlace')),
        );

        final appDelegate = File(
          p.join(mobileRoot, 'ios', 'Runner', 'AppDelegate.swift'),
        );
        expect(appDelegate.existsSync(), isTrue);
        final swiftContent = appDelegate.readAsStringSync();

        expect(
          swiftContent,
          contains('com.learnward.app/recovery_export_share'),
        );
        expect(swiftContent, contains('NSTemporaryDirectory()'));
        expect(swiftContent, contains('isExcludedFromBackup = true'));
        expect(swiftContent, contains('UIActivityViewController'));
        expect(swiftContent, contains('popoverPresentationController'));
        expect(swiftContent, contains('sourceRect'));
        expect(swiftContent, contains('dismiss(animated: false'));
        expect(swiftContent, contains('didInitializeImplicitFlutterEngine'));
        expect(swiftContent, isNot(contains('documentDirectory')));
      });
    },
  );
}
