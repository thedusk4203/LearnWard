import 'dart:async';
import 'dart:io';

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

/// Verifiable outcome status for [ExportCacheManager.purgeExportsAndRevokeGrants]
/// and [ExportCacheManager.purgeExportCacheOnColdStart] (`R47-01`, `C1-I19`, `C1-33`).
enum ExportCachePurgeStatus {
  /// Both `exports/ready/` and `exports/staging/` are affirmatively proven
  /// absent or empty on disk AND share-grant revocation succeeded.
  verifiedClean,

  /// Both `exports/ready/` and `exports/staging/` are affirmatively proven
  /// absent or empty on disk, while native share-grant revocation threw or
  /// timed out.
  localCacheCleanShareRevokeDegraded,

  /// Platform cache directory could not be resolved (fail-closed).
  cacheDirectoryUnavailable,

  /// Directory enumeration failed, one or more entries failed deletion, or
  /// post-delete re-enumeration found remaining entries in `ready/` or `staging/`.
  failedIncomplete,
}

/// Typed, verifiable purge outcome contract (`R47-01`, `C1-I19`, `C1-33`).
final class ExportCachePurgeResult {
  const ExportCachePurgeResult({
    required this.status,
    required this.reason,
    this.deletedEntryCount = 0,
    this.remainingReadyCount = 0,
    this.remainingStagingCount = 0,
    this.failedPaths = const [],
    this.shareRevocationSucceeded = true,
    this.errorSummary,
  });

  final ExportCachePurgeStatus status;
  final String reason;
  final int deletedEntryCount;
  final int remainingReadyCount;
  final int remainingStagingCount;
  final List<String> failedPaths;
  final bool shareRevocationSucceeded;
  final String? errorSummary;

  /// True ONLY when both controlled directories (`ready/`, `staging/`) are
  /// affirmatively proven empty/absent on disk with zero failed deletions.
  bool get isLocalCacheVerifiedEmpty =>
      (status == ExportCachePurgeStatus.verifiedClean ||
          status ==
              ExportCachePurgeStatus.localCacheCleanShareRevokeDegraded) &&
      remainingReadyCount == 0 &&
      remainingStagingCount == 0 &&
      failedPaths.isEmpty;

  /// True ONLY when local cache is proven empty AND native share revocation
  /// succeeded without timeout or error.
  bool get isFullyClean =>
      status == ExportCachePurgeStatus.verifiedClean &&
      isLocalCacheVerifiedEmpty &&
      shareRevocationSucceeded;

  @override
  String toString() =>
      'ExportCachePurgeResult(status: $status, reason: $reason, deleted: $deletedEntryCount, '
      'remainingReady: $remainingReadyCount, remainingStaging: $remainingStagingCount, '
      'shareOk: $shareRevocationSucceeded, error: $errorSummary)';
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
/// `C1-I08`, `C1-I09`, `C1-I19`, `C1-14`, `C1-15`, `C1-32`, `C1-33`, `R44-03`, `R47-01`).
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
    this.baseCacheDirectoryResolver,
    this.sharePort = const NoopExportSharePort(),
    this.shareRevokeTimeout = const Duration(seconds: 3),
    this.onBeforePurgeDeleteForTest,
    this.deleteEntityForTest,
    this.listDirectoryForTest,
  }) : _customBaseCacheDir = baseCacheDirectory;

  static const String exportsDirName = 'exports';
  static const String stagingDirName = 'staging';
  static const String readyDirName = 'ready';

  static final RegExp _safeOpaqueFileName = RegExp(r'^[a-zA-Z0-9._-]{1,120}$');

  final Directory? _customBaseCacheDir;
  final Future<Directory> Function()? baseCacheDirectoryResolver;
  final ExportSharePort sharePort;
  final Duration shareRevokeTimeout;
  final Future<void> Function()? onBeforePurgeDeleteForTest;
  final void Function(FileSystemEntity entity)? deleteEntityForTest;
  final List<FileSystemEntity> Function(Directory dir)? listDirectoryForTest;

  final _ExportCacheMutex _mutex = _ExportCacheMutex();
  int _latestInvalidatedEpoch = 0;
  int _purgeInvocationCount = 0;
  int _pendingPurgeCount = 0;
  ExportCachePurgeResult? _lastPurgeResult;
  bool _hasUnverifiedPurgeFailure = false;
  Future<ExportCachePurgeResult?> _pendingPurges =
      Future<ExportCachePurgeResult?>.value(null);

  int get latestInvalidatedEpoch => _latestInvalidatedEpoch;
  int get purgeInvocationCount => _purgeInvocationCount;
  ExportCachePurgeResult? get lastPurgeResult => _lastPurgeResult;
  bool get hasUnverifiedPurgeFailure => _hasUnverifiedPurgeFailure;

  /// True while at least one export cache purge is queued or executing (`R47-03`).
  bool get hasInFlightPurge => _pendingPurgeCount > 0;

  /// True ONLY when no export cache purge is queued/in-flight AND no prior
  /// purge ended in an unverified failure (`R47-03`).
  bool get isCacheBarrierClean =>
      !hasInFlightPurge && !_hasUnverifiedPurgeFailure;

  /// Synchronously (`0 await`) advances [_latestInvalidatedEpoch] so any
  /// in-flight export worker is fenced out of `ready/`, even if filesystem
  /// cleanup subsequently fails (`R47-01` #6).
  void advanceInvalidatedEpoch(int newEpoch) {
    if (newEpoch > _latestInvalidatedEpoch) {
      _latestInvalidatedEpoch = newEpoch;
    }
  }

  /// Resolves `<cacheDir>/exports/` fail-closed, returning `(dir: null, error: ...)`
  /// if platform cache resolution fails or the directory cannot be created.
  Future<({Directory? dir, String? error})> _resolveExportsRootDir({
    required bool create,
  }) async {
    final Directory base;
    final customResolver = baseCacheDirectoryResolver;
    if (_customBaseCacheDir != null) {
      base = _customBaseCacheDir;
    } else if (customResolver != null) {
      try {
        base = await customResolver();
      } on MissingPluginException catch (e) {
        return (dir: null, error: 'Cache directory plugin unavailable: $e');
      } on PlatformException catch (e) {
        return (dir: null, error: 'Cache directory platform failure: $e');
      } on FileSystemException catch (e) {
        return (dir: null, error: 'Cache directory filesystem failure: $e');
      } catch (e) {
        return (dir: null, error: 'Cache directory resolution failed: $e');
      }
    } else {
      try {
        base = await getTemporaryDirectory();
      } on MissingPluginException catch (e) {
        return (dir: null, error: 'Cache directory plugin unavailable: $e');
      } on PlatformException catch (e) {
        return (dir: null, error: 'Cache directory platform failure: $e');
      } on FileSystemException catch (e) {
        return (dir: null, error: 'Cache directory filesystem failure: $e');
      } catch (e) {
        return (dir: null, error: 'Cache directory resolution failed: $e');
      }
    }

    final exportsDir = Directory(p.join(base.path, exportsDirName));
    if (create) {
      try {
        if (!exportsDir.existsSync()) {
          exportsDir.createSync(recursive: true);
        }
      } catch (e) {
        return (
          dir: null,
          error: 'Failed to initialize exports cache directory: $e',
        );
      }
    }
    return (dir: exportsDir, error: null);
  }

  Future<({bool ok, String? error})> _invokeShareRevokeBounded() async {
    try {
      await sharePort.revokeActiveGrantsAndPurge().timeout(shareRevokeTimeout);
      return (ok: true, error: null);
    } on TimeoutException {
      return (
        ok: false,
        error:
            'Share-grant revocation timed out after ${shareRevokeTimeout.inMilliseconds}ms.',
      );
    } catch (e) {
      return (ok: false, error: 'Share-grant revocation failed: $e');
    }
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
    final resolved = await _resolveExportsRootDir(create: true);
    final root = resolved.dir;
    if (root == null) {
      throw StateError(
        resolved.error ?? 'Cannot allocate export staging directory without platform cache storage.',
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
  /// (`C1-I09`, `R44-03`, `R47-01`, `R47-03`).
  ///
  /// Immediately advances `_latestInvalidatedEpoch` and increments
  /// `_pendingPurgeCount` BEFORE any filesystem I/O so any in-flight export
  /// worker is fenced out of `ready/`, and queues an authoritative, verifiable
  /// purge + share-grant revocation under [_mutex].
  ///
  /// Returns the queued [Future<ExportCachePurgeResult>] so runtime transition
  /// barriers (e.g. `switchActiveFamily`, `enterChildMode`, actor switch) can
  /// await the exact same purge without scheduling duplicate work.
  Future<ExportCachePurgeResult> onScopeInvalidated({
    required int newEpoch,
    required String reason,
  }) {
    advanceInvalidatedEpoch(newEpoch);
    final future = purgeExportsAndRevokeGrants(reason: reason);
    final prev = _pendingPurges;
    _pendingPurges = () async {
      await prev;
      return await future;
    }();
    unawaited(future);
    return future;
  }

  /// Awaits all currently queued scope-invalidation purges deterministically and
  /// returns the verifiable [ExportCachePurgeResult] of the latest queued purge
  /// (NEVER masks incomplete cleanup or cache unavailability as success).
  Future<ExportCachePurgeResult?> waitForPendingPurges() => _pendingPurges;

  /// Cold-start export cache purge barrier executed during `Hydrating` before
  /// exposing ANY protected UI (`C1-I19`, `C1-33`, `R44-03`, `R47-01`).
  Future<ExportCachePurgeResult> purgeExportCacheOnColdStart() {
    return purgeExportsAndRevokeGrants(reason: 'cold_start_hydrating_purge');
  }

  void _recordPurgeResult(ExportCachePurgeResult result) {
    _lastPurgeResult = result;
    _hasUnverifiedPurgeFailure = !result.isLocalCacheVerifiedEmpty;
  }

  /// Authoritatively revokes active native share grants (bounded by
  /// [shareRevokeTimeout]) and deletes + post-verifies ALL files under
  /// `<cacheDir>/exports/staging/` and `<cacheDir>/exports/ready/` under
  /// [_mutex] without touching `draft_evidence/`, SQLite files, or unrelated files.
  ///
  /// Share-port revocation runs concurrently with local deletion resolution so a
  /// slow or throwing [ExportSharePort] NEVER leaves stale local files behind
  /// on disk or blocks local deletion (`R47-01` #7).
  Future<ExportCachePurgeResult> purgeExportsAndRevokeGrants({
    required String reason,
  }) {
    _pendingPurgeCount++;
    return _mutex.run(() async {
      try {
        _purgeInvocationCount++;
        try {
          if (onBeforePurgeDeleteForTest != null) {
            await onBeforePurgeDeleteForTest!();
          }
        } catch (e) {
          final res = ExportCachePurgeResult(
            status: ExportCachePurgeStatus.failedIncomplete,
            reason: reason,
            errorSummary: 'Pre-purge hook failed: $e',
          );
          _recordPurgeResult(res);
          return res;
        }

        // Start bounded share revocation immediately without awaiting it prior
        // to deleting local ready/staging artifacts (`R47-01` #7).
        final revokeFuture = _invokeShareRevokeBounded();

        final resolved = await _resolveExportsRootDir(create: false);
        final root = resolved.dir;
        if (root == null) {
          final revoke = await revokeFuture;
          final errorParts = <String>[
            if (resolved.error != null) resolved.error!,
            if (!revoke.ok && revoke.error != null) revoke.error!,
          ];
          final res = ExportCachePurgeResult(
            status: ExportCachePurgeStatus.cacheDirectoryUnavailable,
            reason: reason,
            shareRevocationSucceeded: revoke.ok,
            errorSummary: errorParts.isEmpty
                ? 'Cache directory unavailable.'
                : errorParts.join(' '),
          );
          _recordPurgeResult(res);
          return res;
        }

        final readyOutcome = _purgeAndVerifyChildDir(
          Directory(p.join(root.path, readyDirName)),
        );
        final stagingOutcome = _purgeAndVerifyChildDir(
          Directory(p.join(root.path, stagingDirName)),
        );

        final revoke = await revokeFuture;

        final combinedFailedPaths = List<String>.unmodifiable([
          ...readyOutcome.failedPaths,
          ...stagingOutcome.failedPaths,
        ]);
        final localHasFailure =
            combinedFailedPaths.isNotEmpty ||
            readyOutcome.remaining > 0 ||
            stagingOutcome.remaining > 0 ||
            readyOutcome.error != null ||
            stagingOutcome.error != null;

        final ExportCachePurgeStatus status;
        if (localHasFailure) {
          status = ExportCachePurgeStatus.failedIncomplete;
        } else if (!revoke.ok) {
          status = ExportCachePurgeStatus.localCacheCleanShareRevokeDegraded;
        } else {
          status = ExportCachePurgeStatus.verifiedClean;
        }

        final errorParts = <String>[
          if (readyOutcome.error != null) readyOutcome.error!,
          if (stagingOutcome.error != null) stagingOutcome.error!,
          if (!revoke.ok && revoke.error != null) revoke.error!,
        ];

        final res = ExportCachePurgeResult(
          status: status,
          reason: reason,
          deletedEntryCount: readyOutcome.deleted + stagingOutcome.deleted,
          remainingReadyCount: readyOutcome.remaining,
          remainingStagingCount: stagingOutcome.remaining,
          failedPaths: combinedFailedPaths,
          shareRevocationSucceeded: revoke.ok,
          errorSummary: errorParts.isEmpty ? null : errorParts.join(' | '),
        );
        _recordPurgeResult(res);
        return res;
      } finally {
        _pendingPurgeCount--;
      }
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

      final resolved = await _resolveExportsRootDir(create: true);
      final root = resolved.dir;
      if (root == null) {
        _deleteFileBestEffort(stagingTmpPath);
        return ExportCachePublishResult(
          status: ExportCachePublishStatus.failed,
          reason: resolved.error ?? 'Export cache directory unavailable.',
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
          _hasUnverifiedPurgeFailure ||
          _pendingPurgeCount > 0 ||
          !isScopeStillValid()) {
        _deleteFileBestEffort(canonicalStagingFile);
        return const ExportCachePublishResult(
          status: ExportCachePublishStatus.abortedScopeChanged,
          reason: 'Export scope, exportCacheEpoch, or runtime purge barrier invalidated before ready/ publication; staging file deleted.',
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
    final resolved = await _resolveExportsRootDir(create: false);
    final root = resolved.dir;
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
    final resolved = await _resolveExportsRootDir(create: false);
    final root = resolved.dir;
    if (root == null) return const [];
    final stagingDir = Directory(p.join(root.path, stagingDirName));
    if (!stagingDir.existsSync()) return const [];
    return stagingDir
        .listSync(followLinks: false)
        .whereType<File>()
        .toList(growable: false);
  }

  List<FileSystemEntity> _listDir(Directory dir) {
    if (listDirectoryForTest != null) {
      return listDirectoryForTest!(dir);
    }
    return dir.listSync(followLinks: false);
  }

  void _deleteEntity(FileSystemEntity entity) {
    if (deleteEntityForTest != null) {
      deleteEntityForTest!(entity);
      return;
    }
    if (entity is Link) {
      entity.deleteSync();
      return;
    }
    entity.deleteSync(recursive: true);
  }

  ({int deleted, int remaining, List<String> failedPaths, String? error})
  _purgeAndVerifyChildDir(Directory dir) {
    try {
      if (!dir.existsSync()) {
        return (deleted: 0, remaining: 0, failedPaths: const [], error: null);
      }
    } catch (e) {
      return (
        deleted: 0,
        remaining: 1,
        failedPaths: [dir.path],
        error: 'Failed checking directory ${dir.path}: $e',
      );
    }

    final List<FileSystemEntity> entities;
    try {
      entities = _listDir(dir);
    } catch (e) {
      return (
        deleted: 0,
        remaining: 1,
        failedPaths: [dir.path],
        error: 'Directory enumeration failed for ${dir.path}: $e',
      );
    }

    final canonicalDir = p.canonicalize(dir.path);
    var deleted = 0;
    final failedPaths = <String>[];
    final errors = <String>[];

    for (final entity in entities) {
      final entityPath = p.canonicalize(entity.path);
      if (!p.isWithin(canonicalDir, entityPath)) {
        failedPaths.add(entity.path);
        errors.add(
          'Skipped unconfined entry outside ${dir.path}: ${entity.path}',
        );
        continue;
      }
      try {
        _deleteEntity(entity);
        deleted++;
      } catch (e) {
        failedPaths.add(entity.path);
        errors.add('Failed to delete ${entity.path}: $e');
      }
    }

    // Post-delete verification pass: affirmatively prove the directory is empty.
    try {
      if (!dir.existsSync()) {
        return (
          deleted: deleted,
          remaining: failedPaths.length,
          failedPaths: failedPaths,
          error: errors.isEmpty ? null : errors.join('; '),
        );
      }
      final remainingEntities = _listDir(dir);
      for (final rem in remainingEntities) {
        if (!failedPaths.contains(rem.path)) {
          failedPaths.add(rem.path);
        }
      }
      if (remainingEntities.isNotEmpty && errors.isEmpty) {
        errors.add(
          '${remainingEntities.length} unremoved artifact(s) still present in ${dir.path}.',
        );
      }
      return (
        deleted: deleted,
        remaining: remainingEntities.length,
        failedPaths: failedPaths,
        error: errors.isEmpty ? null : errors.join('; '),
      );
    } catch (e) {
      if (!failedPaths.contains(dir.path)) {
        failedPaths.add(dir.path);
      }
      errors.add('Post-purge verification failed for ${dir.path}: $e');
      return (
        deleted: deleted,
        remaining: failedPaths.length,
        failedPaths: failedPaths,
        error: errors.join('; '),
      );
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
