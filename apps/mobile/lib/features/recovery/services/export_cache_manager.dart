import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// FIFO async mutual-exclusion lock ensuring export publication and export
/// cache purges execute under ONE authoritative synchronization boundary
/// (`docs/27 §5.2`, `C1-I09`, `C1-I19`, `R44-03`).
final class _ExportCacheMutex {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final prev = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return () async {
      await prev;
      try {
        return await action();
      } finally {
        if (!done.isCompleted) {
          done.complete();
        }
      }
    }();
  }
}

/// Outcome of publishing a staged export file into `cacheDir/exports/ready/`.
enum ExportCachePublishStatus { published, abortedScopeChanged, failed }

/// Result of [ExportCacheManager.publishStagedFileAtomically].
final class ExportCachePublishResult {
  const ExportCachePublishResult({
    required this.status,
    this.readyFilePath,
    this.reason,
  });

  final ExportCachePublishStatus status;
  final String? readyFilePath;
  final String? reason;

  bool get isPublished => status == ExportCachePublishStatus.published;
}

/// Authoritative export cache lifecycle manager (`docs/27 §5.2, §6.5`,
/// `C1-I08`, `C1-I09`, `C1-I19`, `C1-14`, `C1-15`, `C1-32`, `C1-33`, `R44-03`).
///
/// Manages ONLY `<cacheDir>/exports/staging/` and `<cacheDir>/exports/ready/`.
/// NEVER touches `draft_evidence/`, SQLite databases, or unrelated app files.
///
/// Uses a single [_ExportCacheMutex] and a synchronously incremented
/// `_latestInvalidatedEpoch` so a stale isolate worker finishing after
/// sign-out, actor switch, family switch, revocation, or Child Mode entry can
/// NEVER recreate a file inside `ready/`.
final class ExportCacheManager {
  ExportCacheManager({
    Directory? baseCacheDirectory,
    this.sharePort = const NoopExportSharePort(),
    this.onBeforePurgeDeleteForTest,
  }) : _customBaseCacheDir = baseCacheDirectory;

  static const String exportsDirName = 'exports';
  static const String stagingDirName = 'staging';
  static const String readyDirName = 'ready';

  static final RegExp _safeOpaqueFileName = RegExp(r'^[a-zA-Z0-9._-]{1,120}$');

  final Directory? _customBaseCacheDir;
  final ExportSharePort sharePort;
  final Future<void> Function()? onBeforePurgeDeleteForTest;

  final _ExportCacheMutex _mutex = _ExportCacheMutex();
  int _latestInvalidatedEpoch = 0;
  int _purgeInvocationCount = 0;
  Future<void> _pendingPurges = Future<void>.value();

  int get latestInvalidatedEpoch => _latestInvalidatedEpoch;
  int get purgeInvocationCount => _purgeInvocationCount;

  /// Resolves `<cacheDir>/exports/`, returning `null` only when running in a
  /// headless `flutter test` without an explicit `baseCacheDirectory` (where
  /// unmocked `path_provider` MethodChannel calls would stall `FakeAsync`), or
  /// if `path_provider` throws [MissingPluginException].
  ///
  /// The `FLUTTER_TEST` check is gated behind [kDebugMode] so release/profile
  /// builds ALWAYS resolve the platform cache directory unconditionally.
  Future<Directory?> _resolveExportsRootDir({required bool create}) async {
    final Directory base;
    if (_customBaseCacheDir != null) {
      base = _customBaseCacheDir;
    } else if (kDebugMode && Platform.environment['FLUTTER_TEST'] == 'true') {
      return null;
    } else {
      try {
        base = await getTemporaryDirectory();
      } on MissingPluginException {
        return null;
      }
    }
    final exportsDir = Directory(p.join(base.path, exportsDirName));
    if (create && !exportsDir.existsSync()) {
      exportsDir.createSync(recursive: true);
    }
    return exportsDir;
  }

  /// Resolves `<cacheDir>/exports/staging/` and allocates an exclusive staging
  /// path `<stagingDir>/<opaqueExportId>.tmp`.
  Future<String> allocateStagingFilePath({
    required String opaqueExportId,
  }) async {
    final safeId = opaqueExportId.trim();
    if (!_safeOpaqueFileName.hasMatch(safeId) ||
        safeId.contains('..') ||
        safeId.startsWith('.')) {
      throw ArgumentError.value(
        opaqueExportId,
        'opaqueExportId',
        'Staging export ID must be a safe opaque ASCII filename token.',
      );
    }
    final root = await _resolveExportsRootDir(create: true);
    if (root == null) {
      throw StateError(
        'Cannot allocate export staging directory without platform cache storage.',
      );
    }
    final stagingDir = Directory(p.join(root.path, stagingDirName));
    if (!stagingDir.existsSync()) {
      stagingDir.createSync(recursive: true);
    }
    final targetPath = p.canonicalize(p.join(stagingDir.path, '$safeId.tmp'));
    final canonicalStaging = p.canonicalize(stagingDir.path);
    if (!p.isWithin(canonicalStaging, targetPath)) {
      throw StateError('Staging path escaped exports/staging/ confinement.');
    }
    return targetPath;
  }

  /// Synchronous (`0 await`) hook called by `SessionLifecycleController` on
  /// sign-out, actor switch, family switch, revocation, or Child Mode entry
  /// (`C1-I09`, `R44-03`).
  ///
  /// Immediately advances `_latestInvalidatedEpoch` so any in-flight export
  /// worker is fenced out of `ready/`, and queues an authoritative purge +
  /// native share-grant revocation under [_mutex].
  void onScopeInvalidated({required int newEpoch, required String reason}) {
    if (newEpoch > _latestInvalidatedEpoch) {
      _latestInvalidatedEpoch = newEpoch;
    }
    final future = purgeExportsAndRevokeGrants(reason: reason);
    _pendingPurges = _pendingPurges.then((_) => future).catchError((_) {});
    unawaited(future);
  }

  /// Awaits all currently queued scope-invalidation purges deterministically
  /// (for tests and lifecycle boundaries; zero arbitrary sleeps).
  Future<void> waitForPendingPurges() => _pendingPurges;

  /// Cold-start export cache purge barrier executed during `Hydrating` before
  /// exposing ANY protected UI (`C1-I19`, `C1-33`, `R44-03`).
  Future<void> purgeExportCacheOnColdStart() {
    return purgeExportsAndRevokeGrants(reason: 'cold_start_hydrating_purge');
  }

  /// Authoritatively revokes active native share grants and deletes ALL files
  /// under `<cacheDir>/exports/staging/` and `<cacheDir>/exports/ready/` under
  /// [_mutex] without touching `draft_evidence/` or unrelated files.
  Future<void> purgeExportsAndRevokeGrants({required String reason}) {
    return _mutex.run(() async {
      _purgeInvocationCount++;
      try {
        await sharePort.revokeActiveGrantsAndPurge();
      } catch (_) {
        // Best-effort revocation must never prevent local cache deletion.
      }
      if (onBeforePurgeDeleteForTest != null) {
        await onBeforePurgeDeleteForTest!();
      }
      final root = await _resolveExportsRootDir(create: false);
      if (root == null || !root.existsSync()) {
        return;
      }
      _purgeChildDir(Directory(p.join(root.path, readyDirName)));
      _purgeChildDir(Directory(p.join(root.path, stagingDirName)));
    });
  }

  /// Atomically publishes [stagingTmpPath] into `cacheDir/exports/ready/[readyFileName]`
  /// strictly inside [_mutex] after verifying BOTH [isScopeStillValid] AND
  /// `scopeToken.exportCacheEpoch >= _latestInvalidatedEpoch` with ZERO
  /// intervening `await` before `renameSync()` (`C1-I08`, `C1-I09`, `C1-32`).
  Future<ExportCachePublishResult> publishStagedFileAtomically({
    required String stagingTmpPath,
    required String readyFileName,
    required ExportScopeToken scopeToken,
    required bool Function() isScopeStillValid,
    Future<void> Function()? onInsideMutexBeforeRenameForTest,
  }) {
    return _mutex.run(() async {
      final safeName = readyFileName.trim();
      if (!_safeOpaqueFileName.hasMatch(safeName) ||
          safeName.contains('..') ||
          safeName.startsWith('.')) {
        _deleteFileBestEffort(stagingTmpPath);
        return const ExportCachePublishResult(
          status: ExportCachePublishStatus.failed,
          reason: 'Rejected unsafe export filename.',
        );
      }

      final root = await _resolveExportsRootDir(create: true);
      if (root == null) {
        _deleteFileBestEffort(stagingTmpPath);
        return const ExportCachePublishResult(
          status: ExportCachePublishStatus.failed,
          reason: 'Export cache directory unavailable.',
        );
      }

      final canonicalStagingDir = p.canonicalize(
        p.join(root.path, stagingDirName),
      );
      final canonicalStagingFile = p.canonicalize(stagingTmpPath);
      if (!p.isWithin(canonicalStagingDir, canonicalStagingFile)) {
        return const ExportCachePublishResult(
          status: ExportCachePublishStatus.failed,
          reason: 'Staged file path is outside exports/staging/ confinement.',
        );
      }

      if (onInsideMutexBeforeRenameForTest != null) {
        await onInsideMutexBeforeRenameForTest();
      }

      // FINAL SYNCHRONOUS PUBLICATION GATE (ZERO intervening `await` before renameSync!):
      if (scopeToken.exportCacheEpoch < _latestInvalidatedEpoch ||
          !isScopeStillValid()) {
        _deleteFileBestEffort(canonicalStagingFile);
        return const ExportCachePublishResult(
          status: ExportCachePublishStatus.abortedScopeChanged,
          reason: 'Export scope or exportCacheEpoch invalidated before ready/ publication; staging file deleted.',
        );
      }

      final stagingFile = File(canonicalStagingFile);
      if (!stagingFile.existsSync()) {
        return const ExportCachePublishResult(
          status: ExportCachePublishStatus.abortedScopeChanged,
          reason: 'Staging file was purged before publication.',
        );
      }

      final readyDir = Directory(p.join(root.path, readyDirName));
      if (!readyDir.existsSync()) {
        readyDir.createSync(recursive: true);
      }
      final canonicalReadyDir = p.canonicalize(readyDir.path);
      final readyTargetPath = p.canonicalize(p.join(readyDir.path, safeName));
      if (!p.isWithin(canonicalReadyDir, readyTargetPath)) {
        _deleteFileBestEffort(canonicalStagingFile);
        return const ExportCachePublishResult(
          status: ExportCachePublishStatus.failed,
          reason: 'Ready export path escaped exports/ready/ confinement.',
        );
      }

      try {
        stagingFile.renameSync(readyTargetPath);
      } catch (e) {
        _deleteFileBestEffort(canonicalStagingFile);
        return ExportCachePublishResult(
          status: ExportCachePublishStatus.failed,
          reason: 'Atomic rename to exports/ready/ failed: $e',
        );
      }

      return ExportCachePublishResult(
        status: ExportCachePublishStatus.published,
        readyFilePath: readyTargetPath,
      );
    });
  }

  /// Removes a specific staging `.tmp` file best-effort without touching `ready/`.
  Future<void> deleteStagingFileBestEffort(String stagingTmpPath) async {
    _deleteFileBestEffort(stagingTmpPath);
  }

  /// Returns current files inside `exports/ready/` (for diagnostics & tests).
  Future<List<File>> listReadyExportFiles() async {
    final root = await _resolveExportsRootDir(create: false);
    if (root == null) return const [];
    final readyDir = Directory(p.join(root.path, readyDirName));
    if (!readyDir.existsSync()) return const [];
    return readyDir
        .listSync(followLinks: false)
        .whereType<File>()
        .toList(growable: false);
  }

  /// Returns current files inside `exports/staging/` (for diagnostics & tests).
  Future<List<File>> listStagingExportFiles() async {
    final root = await _resolveExportsRootDir(create: false);
    if (root == null) return const [];
    final stagingDir = Directory(p.join(root.path, stagingDirName));
    if (!stagingDir.existsSync()) return const [];
    return stagingDir
        .listSync(followLinks: false)
        .whereType<File>()
        .toList(growable: false);
  }

  static void _purgeChildDir(Directory dir) {
    if (!dir.existsSync()) return;
    final canonicalDir = p.canonicalize(dir.path);
    for (final entity in dir.listSync(followLinks: false)) {
      final entityPath = p.canonicalize(entity.path);
      if (!p.isWithin(canonicalDir, entityPath)) continue;
      try {
        entity.deleteSync(recursive: true);
      } catch (_) {
        // Best-effort cleanup of individual stale entries.
      }
    }
  }

  static void _deleteFileBestEffort(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) {
        f.deleteSync();
      }
    } catch (_) {}
  }
}
