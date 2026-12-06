import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_domain/learnward_domain.dart';
import 'package:path/path.dart' as p;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../assessments/services/local_evidence_file_store.dart';
import 'export_cache_manager.dart';

/// Top-level immutable isolate request payload (only isolate-sendable primitives,
/// lists, and maps) for streaming PKZIP export assembly (`docs/27 §5.2`,
/// `C1-I08`, `C1-I20`, `R44-03`, `R44-04`).
final class _IsolateZipExportRequest {
  const _IsolateZipExportRequest({
    required this.stagingTmpPath,
    required this.evidenceDirPath,
    required this.exportId,
    required this.exportedAtIsoUtc,
    required this.verifiedFamilyId,
    required this.exportedByActorUserId,
    required this.containmentFenceEpoch,
    required this.draftRecords,
    required this.commandRecords,
    required this.evidenceTasks,
    required this.maxEvidenceEntryBytes,
    required this.maxJsonEntryBytes,
    required this.maxEntryCount,
    required this.maxTotalBundleBytes,
    required this.chunkSizeBytes,
    required this.simulateStagingFailureForTest,
  });

  final String stagingTmpPath;
  final String? evidenceDirPath;
  final String exportId;
  final String exportedAtIsoUtc;
  final String verifiedFamilyId;
  final String exportedByActorUserId;
  final int containmentFenceEpoch;
  final List<Map<String, dynamic>> draftRecords;
  final List<Map<String, dynamic>> commandRecords;
  final List<_IsolateEvidenceTask> evidenceTasks;
  final int maxEvidenceEntryBytes;
  final int maxJsonEntryBytes;
  final int maxEntryCount;
  final int maxTotalBundleBytes;
  final int chunkSizeBytes;
  final bool simulateStagingFailureForTest;
}

final class _IsolateEvidenceTask {
  const _IsolateEvidenceTask({
    required this.itemIndex,
    required this.draftIndex,
    required this.localDraftId,
    required this.evidenceKind,
    required this.rawFilePath,
    this.recordedSha256,
  });

  final int itemIndex;
  final int draftIndex;
  final String localDraftId;
  final String evidenceKind; // 'canonical' or 'original'
  final String rawFilePath;
  final String? recordedSha256;
}

final class _IsolateZipExportOutcome {
  const _IsolateZipExportOutcome({
    required this.archiveByteLength,
    required this.archiveSha256,
    required this.includedEvidenceCount,
    required this.integrityWarningCount,
    required this.evidenceManifestMaps,
  });

  final int archiveByteLength;
  final String archiveSha256;
  final int includedEvidenceCount;
  final int integrityWarningCount;
  final List<Map<String, dynamic>> evidenceManifestMaps;
}

final class _SingleDigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) {
    digest = data;
  }

  @override
  void close() {}
}

/// Top-level worker isolate entry point executing streaming evidence verification,
/// two-pass open-fd 64 KiB chunked SHA-256/CRC-32 hashing, `ZipStoreBundleWriter`
/// staging, `flushSync()`, and independent `ZipStoreArchiveVerifier.verifyFile()`
/// off the Flutter UI isolate (`C1-I08`, `C1-I20`, `R44-03`, `R44-04`).
_IsolateZipExportOutcome _runStreamingZipExportInIsolate(
  _IsolateZipExportRequest req,
) {
  final limits = ExportBundleLimits(
    maxEvidenceEntryBytes: req.maxEvidenceEntryBytes,
    maxJsonEntryBytes: req.maxJsonEntryBytes,
    maxEntryCount: req.maxEntryCount,
    maxTotalBundleBytes: req.maxTotalBundleBytes,
    chunkSizeBytes: req.chunkSizeBytes,
  );
  final exportedAtUtc = DateTime.parse(req.exportedAtIsoUtc).toUtc();

  final writer = ZipStoreBundleWriter.create(
    outputPath: req.stagingTmpPath,
    limits: limits,
    modifiedAtUtc: exportedAtUtc,
  );

  try {
    final evidenceEntriesJson = <Map<String, dynamic>>[];
    final archiveEntryShas = <String, String>{};
    var includedEvidenceCount = 0;
    var warningCount = 0;

    // Clone draft record maps so we can populate opaque `archive_*_path` fields
    // strictly inside JSON metadata without mutating caller lists.
    final mutableDrafts = req.draftRecords
        .map((m) => Map<String, dynamic>.from(m))
        .toList(growable: false);

    final String? canonicalEvidenceDir = req.evidenceDirPath == null
        ? null
        : p.canonicalize(req.evidenceDirPath!);
    final String? resolvedEvidenceDir =
        (canonicalEvidenceDir != null &&
            Directory(canonicalEvidenceDir).existsSync())
        ? p.canonicalize(
            Directory(canonicalEvidenceDir).resolveSymbolicLinksSync(),
          )
        : canonicalEvidenceDir;

    // 1. Stream verified canonical & confined original evidence photos directly
    //    into the staging ZIP in 64 KiB chunks (two-pass open-fd verification).
    for (final task in req.evidenceTasks) {
      final inspected = _streamSingleEvidenceTaskIntoZip(
        task: task,
        writer: writer,
        limits: limits,
        canonicalEvidenceDir: canonicalEvidenceDir,
        resolvedEvidenceDir: resolvedEvidenceDir,
      );
      evidenceEntriesJson.add(inspected.manifestMap);
      if (inspected.includedArchivePath != null &&
          inspected.writtenEntrySha256 != null) {
        includedEvidenceCount++;
        archiveEntryShas[inspected.includedArchivePath!] =
            inspected.writtenEntrySha256!;
        final draftMap = mutableDrafts[task.draftIndex];
        if (task.evidenceKind == 'canonical') {
          draftMap['archive_canonical_path'] = inspected.includedArchivePath;
        } else {
          draftMap['archive_original_path'] = inspected.includedArchivePath;
        }
      } else {
        warningCount++;
      }
    }

    // 2. Write redacted JSON record tables (`records/*.json`).
    final draftsPayload = utf8.encode(
      const JsonEncoder.withIndent('  ').convert({
        'export_schema_version': 1,
        'family_id': req.verifiedFamilyId,
        'record_count': mutableDrafts.length,
        'records': mutableDrafts,
      }),
    );
    final draftsWritten = writer.addJsonOrTextEntry(
      entryPath: 'records/local_assessment_drafts.json',
      bytes: draftsPayload,
    );
    archiveEntryShas[draftsWritten.entryPath] = draftsWritten.sha256Hex;

    final commandsPayload = utf8.encode(
      const JsonEncoder.withIndent('  ').convert({
        'export_schema_version': 1,
        'family_id': req.verifiedFamilyId,
        'record_count': req.commandRecords.length,
        'records': req.commandRecords,
      }),
    );
    final commandsWritten = writer.addJsonOrTextEntry(
      entryPath: 'records/pending_reward_commands.json',
      bytes: commandsPayload,
    );
    archiveEntryShas[commandsWritten.entryPath] = commandsWritten.sha256Hex;

    // 3. Write human-readable README.txt explaining archive layout & non-mutation.
    final readmeBytes = utf8.encode(
      'LearnWard Local Unsynced Recovery Bundle (learnward_local_export_v1)\n'
      '====================================================================\n\n'
      'Export ID: ${req.exportId}\n'
      'Exported At (UTC): ${req.exportedAtIsoUtc}\n'
      'Family ID: ${req.verifiedFamilyId}\n\n'
      'Contents:\n'
      '- manifest.json: Integrity manifest, SHA-256 digests, and per-photo statuses.\n'
      '- records/local_assessment_drafts.json: Local assessment drafts (redacted).\n'
      '- records/pending_reward_commands.json: Pending reward/wheel commands (redacted).\n'
      '- evidence/item_NNNN/canonical.<jpg|png>: Verified canonical evidence snapshots.\n'
      '- evidence/item_NNNN/original.<jpg|png>: Confined original photos (unverified).\n\n'
      'Important Notice:\n'
      '- Exporting this bundle is strictly read-only and did NOT modify local drafts,\n'
      '  pending commands, local evidence files, or remote server records.\n'
      '- Corrupted or missing canonical snapshots are never silently substituted with\n'
      '  mutable original photos; inspect manifest.json for exact integrity statuses.\n'
      '- Copies saved to external apps or cloud services cannot be revoked by LearnWard.\n',
    );
    final readmeWritten = writer.addJsonOrTextEntry(
      entryPath: 'README.txt',
      bytes: readmeBytes,
    );
    archiveEntryShas[readmeWritten.entryPath] = readmeWritten.sha256Hex;

    if (req.simulateStagingFailureForTest) {
      throw const FileSystemException(
        'Simulated mid-staging write fault (C1-14).',
      );
    }

    // 4. Write integrity manifest (`manifest.json`).
    final manifestMap = <String, dynamic>{
      'export_schema_version': 1,
      'export_format': 'learnward_local_export_v1',
      'export_kind': 'local_unsynced_recovery_bundle',
      'export_id': req.exportId,
      'exported_at_utc': req.exportedAtIsoUtc,
      'family_id': req.verifiedFamilyId,
      'exported_by_actor_user_id': req.exportedByActorUserId,
      'containment_fence_epoch': req.containmentFenceEpoch,
      'record_counts': {
        'local_assessment_drafts': mutableDrafts.length,
        'pending_reward_commands': req.commandRecords.length,
        'evidence_entries_total': evidenceEntriesJson.length,
        'evidence_files_included': includedEvidenceCount,
        'evidence_integrity_warnings': warningCount,
      },
      'evidence_files': evidenceEntriesJson,
      'archive_entries_sha256': archiveEntryShas,
      'non_mutation_notice': 'Read-only local recovery export. Zero SQLite rows, local evidence files, or remote server records were modified.',
    };
    final manifestBytes = utf8.encode(
      const JsonEncoder.withIndent('  ').convert(manifestMap),
    );
    writer.addJsonOrTextEntry(entryPath: 'manifest.json', bytes: manifestBytes);

    // 5. Finalize PKZIP Central Directory + EOCD + flushSync() + close.
    writer.finalize();

    // 6. Independent streaming PKZIP re-read verification before leaving isolate.
    final verified = ZipStoreArchiveVerifier.verifyFile(
      req.stagingTmpPath,
      chunkSizeBytes: req.chunkSizeBytes,
    );

    return _IsolateZipExportOutcome(
      archiveByteLength: verified.archiveByteLength,
      archiveSha256: verified.archiveSha256Hex,
      includedEvidenceCount: includedEvidenceCount,
      integrityWarningCount: warningCount,
      evidenceManifestMaps: evidenceEntriesJson,
    );
  } catch (_) {
    writer.abortAndDelete();
    rethrow;
  }
}

({
  Map<String, dynamic> manifestMap,
  String? includedArchivePath,
  String? writtenEntrySha256,
})
_streamSingleEvidenceTaskIntoZip({
  required _IsolateEvidenceTask task,
  required ZipStoreBundleWriter writer,
  required ExportBundleLimits limits,
  required String? canonicalEvidenceDir,
  required String? resolvedEvidenceDir,
}) {
  final redactedName = redactStoragePath(task.rawFilePath);

  Map<String, dynamic> buildOmitted({
    required EvidenceExportIntegrityStatus status,
    String? actualSha256,
    int? byteLength,
    String? mediaType,
    required String warning,
  }) {
    return ExportManifestEvidenceEntry(
      localDraftId: task.localDraftId,
      evidenceKind: task.evidenceKind,
      integrityStatus: status,
      archivePath: null,
      mediaType: mediaType,
      byteLength: byteLength,
      recordedSha256: task.recordedSha256,
      actualSha256: actualSha256,
      redactedFileName: redactedName,
      warning: warning,
    ).toJson();
  }

  if (canonicalEvidenceDir == null || resolvedEvidenceDir == null) {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.missingOnDisk,
        warning: 'Disk evidence directory is unavailable.',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  }

  // Real-time confinement & symlink verification inside isolate (`C1-I06`, `C1-13`).
  final rawTrimmed = task.rawFilePath.trim();
  final canonicalFilePath = p.canonicalize(rawTrimmed);
  if (rawTrimmed.isEmpty ||
      (!p.isWithin(canonicalEvidenceDir, canonicalFilePath) &&
          !p.isWithin(resolvedEvidenceDir, canonicalFilePath))) {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.rejectedOutOfBounds,
        warning: 'Evidence path is outside draft_evidence/ confinement.',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  }

  final entityType = FileSystemEntity.typeSync(
    canonicalFilePath,
    followLinks: false,
  );
  if (entityType == FileSystemEntityType.notFound) {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.missingOnDisk,
        warning: 'Evidence file does not exist on disk.',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  }
  if (entityType == FileSystemEntityType.link ||
      entityType != FileSystemEntityType.file) {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.rejectedOutOfBounds,
        warning: 'Evidence path is a symlink or non-regular file.',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  }

  final String resolvedFilePath;
  try {
    resolvedFilePath = p.canonicalize(
      File(canonicalFilePath).resolveSymbolicLinksSync(),
    );
  } on FileSystemException {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.rejectedOutOfBounds,
        warning: 'Failed to resolve evidence file path safely.',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  }

  if (!p.isWithin(resolvedEvidenceDir, resolvedFilePath)) {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.rejectedOutOfBounds,
        warning: 'Resolved evidence path escapes draft_evidence/ confinement.',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  }

  // Also verify parent directory path confinement against path-swap TOCTOU.
  final resolvedParent = p.canonicalize(File(resolvedFilePath).parent.path);
  if (resolvedParent != resolvedEvidenceDir &&
      !p.isWithin(resolvedEvidenceDir, resolvedParent)) {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.rejectedOutOfBounds,
        warning:
            'Resolved parent directory escapes draft_evidence/ confinement.',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  }

  // Open single RandomAccessFile handle pinned to the target inode for BOTH
  // Pass 1 (64 KiB streaming verification) and Pass 2 (64 KiB streaming ZIP write).
  RandomAccessFile? raf;
  try {
    raf = File(resolvedFilePath).openSync(mode: FileMode.read);
    final length = raf.lengthSync();
    if (length > limits.maxEvidenceEntryBytes) {
      // Resource ceiling violation (`C1-I20`, `C1-35`): abort entire export fail-closed!
      throw ExportBundleLimitExceededException(
        limitKind: ExportBundleLimitKind.evidenceEntryBytes,
        actualValue: length,
        maxAllowed: limits.maxEvidenceEntryBytes,
        entryPath:
            'evidence/item_${task.itemIndex.toString().padLeft(4, '0')}/${task.evidenceKind}',
        message:
            'Evidence file exceeds maxEvidenceEntryBytes (${limits.maxEvidenceEntryBytes}).',
      );
    }
    if (length <= 0) {
      return (
        manifestMap: buildOmitted(
          status: EvidenceExportIntegrityStatus.oversizedOrEmpty,
          byteLength: length,
          warning: 'Evidence file is empty (0 bytes).',
        ),
        includedArchivePath: null,
        writtenEntrySha256: null,
      );
    }

    // Pass 1: Bounded 64 KiB streaming magic-byte & SHA-256 verification.
    final chunkBuf = Uint8List(limits.chunkSizeBytes);
    final shaSink = _SingleDigestSink();
    final shaConv = sha256.startChunkedConversion(shaSink);
    final headerProbe = <int>[];
    var totalRead = 0;

    raf.setPositionSync(0);
    while (true) {
      final n = raf.readIntoSync(chunkBuf, 0, chunkBuf.length);
      if (n <= 0) break;
      totalRead += n;
      if (totalRead > limits.maxEvidenceEntryBytes) {
        throw ExportBundleLimitExceededException(
          limitKind: ExportBundleLimitKind.evidenceEntryBytes,
          actualValue: totalRead,
          maxAllowed: limits.maxEvidenceEntryBytes,
          message:
              'Evidence file grew past maxEvidenceEntryBytes while reading.',
        );
      }
      if (headerProbe.length < 16) {
        final take = (16 - headerProbe.length) < n
            ? (16 - headerProbe.length)
            : n;
        for (var i = 0; i < take; i++) {
          headerProbe.add(chunkBuf[i]);
        }
      }
      shaConv.add(Uint8List.sublistView(chunkBuf, 0, n));
    }
    shaConv.close();
    final actualSha = shaSink.digest!.toString();

    final ({String mediaType, String fileExtension}) detected;
    try {
      detected = detectEvidenceMagicBytes(headerProbe);
    } on CanonicalEvidenceValidationException {
      return (
        manifestMap: buildOmitted(
          status: EvidenceExportIntegrityStatus.corruptedChecksumMismatch,
          actualSha256: actualSha,
          byteLength: totalRead,
          warning: 'Evidence bytes do not match JPEG or PNG file signatures.',
        ),
        includedArchivePath: null,
        writtenEntrySha256: null,
      );
    }

    if (task.evidenceKind == 'canonical') {
      if (!isValidSha256Hex(task.recordedSha256) ||
          actualSha != task.recordedSha256) {
        return (
          manifestMap: buildOmitted(
            status: EvidenceExportIntegrityStatus.corruptedChecksumMismatch,
            actualSha256: actualSha,
            byteLength: totalRead,
            mediaType: detected.mediaType,
            warning: 'Canonical snapshot SHA-256 mismatch (never substituted with mutable original).',
          ),
          includedArchivePath: null,
          writtenEntrySha256: null,
        );
      }
    }

    // Opaque deterministic archive path — ZERO untrusted IDs or filenames (`C1-I20`, `C1-34`)!
    final itemNum = task.itemIndex.toString().padLeft(4, '0');
    final opaqueArchivePath =
        'evidence/item_$itemNum/${task.evidenceKind}.${detected.fileExtension}';

    // Pass 2: Stream the EXACT SAME open file descriptor into ZipStoreBundleWriter!
    // Fails closed if contents or length mutated concurrently between Pass 1 and Pass 2.
    final written = writer.addStreamedFileEntry(
      entryPath: opaqueArchivePath,
      sourceRaf: raf,
      expectedByteLength: totalRead,
      expectedSha256Hex: actualSha,
    );

    final status = task.evidenceKind == 'canonical'
        ? EvidenceExportIntegrityStatus.includedVerified
        : EvidenceExportIntegrityStatus.includedUnverifiedOriginal;

    return (
      manifestMap: ExportManifestEvidenceEntry(
        localDraftId: task.localDraftId,
        evidenceKind: task.evidenceKind,
        integrityStatus: status,
        archivePath: written.entryPath,
        mediaType: detected.mediaType,
        byteLength: written.byteLength,
        recordedSha256: task.recordedSha256,
        actualSha256: written.sha256Hex,
        redactedFileName: redactedName,
      ).toJson(),
      includedArchivePath: written.entryPath,
      writtenEntrySha256: written.sha256Hex,
    );
  } on ExportBundleLimitExceededException {
    rethrow;
  } on ZipPathValidationException {
    rethrow;
  } on FileSystemException catch (e) {
    return (
      manifestMap: buildOmitted(
        status: EvidenceExportIntegrityStatus.ioError,
        warning: 'I/O error inspecting evidence file: ${e.message}',
      ),
      includedArchivePath: null,
      writtenEntrySha256: null,
    );
  } finally {
    try {
      raf?.closeSync();
    } catch (_) {}
  }
}

/// Off-isolate streaming local export & online server family data export service
/// (`docs/27 §5.2, §6.3, §6.5`, `C1-I05`–`C1-I09`, `C1-I19`, `C1-I20`,
/// `C1-11`–`C1-16`, `C1-32`–`C1-35`).
///
/// Strictly read-only w.r.t. SQLite journals and `draft_evidence/`.
final class UnsyncedWorkExportService {
  UnsyncedWorkExportService({
    required this.arbiterPort,
    required this.draftStore,
    required this.commandStore,
    required this.evidenceFileStore,
    required this.familyRepository,
    required this.authSessionPort,
    required this.authorizationVerifier,
    required this.cacheManager,
    required this.sharePort,
    this.onRemotePolicyDeniedRehydrate,
    DateTime Function()? clock,
    String Function()? idGenerator,
    this.limits = const ExportBundleLimits(),
  }) : _clock = clock ?? (() => DateTime.now().toUtc()),
       _idGenerator = idGenerator ?? _defaultOpaqueIdGenerator;

  final ManualRecoveryArbiterPort arbiterPort;
  final LocalDraftStore draftStore;
  final PendingRewardCommandStore commandStore;
  final LocalEvidenceFileStore evidenceFileStore;
  final FamilyRepository familyRepository;
  final AuthSessionPort authSessionPort;
  final ContainmentAuthorizationVerifier authorizationVerifier;
  final ExportCacheManager cacheManager;
  final ExportSharePort sharePort;
  final Future<void> Function()? onRemotePolicyDeniedRehydrate;
  final DateTime Function() _clock;
  final String Function() _idGenerator;
  final ExportBundleLimits limits;

  static final Random _secureRandom = Random.secure();

  static Future<_IsolateZipExportOutcome> _dispatchToWorkerIsolate(
    _IsolateZipExportRequest request,
  ) {
    return Isolate.run(() => _runStreamingZipExportInIsolate(request));
  }

  static String _defaultOpaqueIdGenerator() {
    final buf = StringBuffer();
    for (var i = 0; i < 8; i++) {
      buf.write(_secureRandom.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  /// Exports strictly family-scoped unsynced/quarantined local drafts, pending
  /// reward commands, and confined local evidence photos into an atomic,
  /// off-isolate streaming PKZIP archive (`learnward_local_export_v1`).
  ///
  /// When [invokeShareSheet] is `true`, revalidates [ExportScopeToken]
  /// immediately before invoking [ExportSharePort.shareExportFile].
  Future<ExportBundleResult> exportUnsyncedWork({
    bool invokeShareSheet = false,
    ExportShareOriginRect? sharePositionOrigin,
    ExportBundleLimits? limitsOverride,
    Future<void> Function()? onAfterSqlReadBeforeIsolateForTest,
    Future<void> Function()? onBeforePublishForTest,
    Future<void> Function()? onInsidePublishMutexBeforeRenameForTest,
    Future<void> Function(String readyFilePath)?
    onAfterPublishBeforeShareForTest,
    bool simulateStagingFailureForTest = false,
  }) async {
    final effectiveLimits = limitsOverride ?? limits;

    // Checkpoint 1: Capture immutable ExportScopeToken & validate live auth.
    final token = arbiterPort.captureVerifiedExportScope();
    if (token == null) {
      return const ExportBundleResult(
        status: ExportOutcomeStatus.blockedNotVerifiedParentMode,
        reason: 'Local export requires positively verified Parent Mode.',
      );
    }

    final liveActor = await authSessionPort.validateForMutation();
    final nowUtc = _clock().toUtc();
    if (liveActor == null ||
        !liveActor.isValidAt(nowUtc) ||
        liveActor.isAnonymous ||
        liveActor.userId != token.actorUserId ||
        liveActor.sessionGeneration != token.sessionGeneration ||
        !arbiterPort.isExportScopeStillValid(token)) {
      return const ExportBundleResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        reason: 'Session or family scope changed during export precheck.',
      );
    }

    // Strict single-household read-only queries (`C1-I02`, `C1-I05`, `R47-02`).
    final verifiedFamilyId = token.verifiedFamilyId.trim();
    if (verifiedFamilyId.isEmpty) {
      return const ExportBundleResult(
        status: ExportOutcomeStatus.blockedFamilyMismatch,
        reason: 'Verified family ID is empty.',
      );
    }
    final rawDrafts = await draftStore.listLocalDraftsForFamily(
      familyId: verifiedFamilyId,
    );
    final rawCommands = await commandStore.listPendingCommands(
      familyId: verifiedFamilyId,
    );

    // Checkpoint 2: Revalidate ExportScopeToken after SQLite reads.
    if (!arbiterPort.isExportScopeStillValid(token)) {
      return const ExportBundleResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        reason: 'Scope invalidated while reading local recovery records.',
      );
    }

    // Filter defensively against empty/corrupt/foreign familyId rows and sort
    // deterministically (`docs/27 §5.2`: updatedAt DESC, localDraftId ASC).
    final drafts =
        rawDrafts
            .where((d) => d.familyId.trim() == verifiedFamilyId)
            .toList(growable: false)
          ..sort((a, b) {
            final cmp = b.updatedAt.toUtc().compareTo(a.updatedAt.toUtc());
            if (cmp != 0) return cmp;
            return a.localDraftId.compareTo(b.localDraftId);
          });

    final commands =
        rawCommands
            .where((c) => c.familyId.trim() == verifiedFamilyId)
            .toList(growable: false)
          ..sort((a, b) {
            final cmp = b.createdAt.toUtc().compareTo(a.createdAt.toUtc());
            if (cmp != 0) return cmp;
            return a.commandId.compareTo(b.commandId);
          });

    final evidenceDirPath = await evidenceFileStore
        .resolveManagedEvidenceDirectoryPath();
    if (!arbiterPort.isExportScopeStillValid(token)) {
      return const ExportBundleResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        reason: 'Scope invalidated before worker isolate staging.',
      );
    }

    if (onAfterSqlReadBeforeIsolateForTest != null) {
      await onAfterSqlReadBeforeIsolateForTest();
      if (!arbiterPort.isExportScopeStillValid(token)) {
        return const ExportBundleResult(
          status: ExportOutcomeStatus.abortedScopeChanged,
          reason: 'Scope invalidated before launching export worker isolate.',
        );
      }
    }

    // Build redacted JSON metadata & opaque evidence tasks.
    final draftMaps = <Map<String, dynamic>>[];
    final evidenceTasks = <_IsolateEvidenceTask>[];

    for (var i = 0; i < drafts.length; i++) {
      final d = drafts[i];
      final itemIndex = i + 1;
      draftMaps.add(_redactDraftForExport(d, nowUtc: nowUtc));

      final canonPath = d.localCompressedPhotoPath?.trim();
      if (canonPath != null && canonPath.isNotEmpty) {
        evidenceTasks.add(
          _IsolateEvidenceTask(
            itemIndex: itemIndex,
            draftIndex: i,
            localDraftId: d.localDraftId,
            evidenceKind: 'canonical',
            rawFilePath: canonPath,
            recordedSha256: d.sha256Checksum,
          ),
        );
      }

      final origPath = d.localPhotoPath?.trim();
      if (origPath != null && origPath.isNotEmpty) {
        evidenceTasks.add(
          _IsolateEvidenceTask(
            itemIndex: itemIndex,
            draftIndex: i,
            localDraftId: d.localDraftId,
            evidenceKind: 'original',
            rawFilePath: origPath,
            recordedSha256: null,
          ),
        );
      }
    }

    final commandMaps = commands
        .map((c) => _redactCommandForExport(c, nowUtc: nowUtc))
        .toList(growable: false);

    final opaqueExportId = _opaqueShortToken(_idGenerator());
    final famHash8 = _shortFamilyHash(verifiedFamilyId);
    final utcStamp = _compactUtcTimestamp(nowUtc);
    final readyFileName =
        'learnward-recovery-$famHash8-$utcStamp-$opaqueExportId.zip';

    final String stagingTmpPath;
    try {
      stagingTmpPath = await cacheManager.allocateStagingFilePath(
        opaqueExportId: 'exp_$opaqueExportId',
      );
    } catch (e) {
      return ExportBundleResult(
        status: ExportOutcomeStatus.failed,
        exportId: opaqueExportId,
        reason: 'Unable to allocate export staging file: $e',
      );
    }

    final isolateRequest = _IsolateZipExportRequest(
      stagingTmpPath: stagingTmpPath,
      evidenceDirPath: evidenceDirPath,
      exportId: opaqueExportId,
      exportedAtIsoUtc: nowUtc.toIso8601String(),
      verifiedFamilyId: verifiedFamilyId,
      exportedByActorUserId: token.actorUserId,
      containmentFenceEpoch: token.containmentEpoch,
      draftRecords: draftMaps,
      commandRecords: commandMaps,
      evidenceTasks: evidenceTasks,
      maxEvidenceEntryBytes: effectiveLimits.maxEvidenceEntryBytes,
      maxJsonEntryBytes: effectiveLimits.maxJsonEntryBytes,
      maxEntryCount: effectiveLimits.maxEntryCount,
      maxTotalBundleBytes: effectiveLimits.maxTotalBundleBytes,
      chunkSizeBytes: effectiveLimits.chunkSizeBytes,
      simulateStagingFailureForTest: simulateStagingFailureForTest,
    );

    final _IsolateZipExportOutcome isolateOutcome;
    try {
      isolateOutcome = await _dispatchToWorkerIsolate(isolateRequest);
    } on ExportBundleLimitExceededException catch (e) {
      await cacheManager.deleteStagingFileBestEffort(stagingTmpPath);
      return ExportBundleResult(
        status: ExportOutcomeStatus.limitExceeded,
        exportId: opaqueExportId,
        draftCount: drafts.length,
        commandCount: commands.length,
        reason: e.message,
      );
    } catch (e) {
      await cacheManager.deleteStagingFileBestEffort(stagingTmpPath);
      return ExportBundleResult(
        status: ExportOutcomeStatus.failed,
        exportId: opaqueExportId,
        draftCount: drafts.length,
        commandCount: commands.length,
        reason: 'Off-isolate export assembly failed: $e',
      );
    }

    if (onBeforePublishForTest != null) {
      await onBeforePublishForTest();
    }

    // Checkpoint 3: Revalidate scope before acquiring publication mutex.
    if (!arbiterPort.isExportScopeStillValid(token)) {
      await cacheManager.deleteStagingFileBestEffort(stagingTmpPath);
      return ExportBundleResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        exportId: opaqueExportId,
        reason: 'Scope changed while worker isolate assembled export archive.',
      );
    }

    // Checkpoint 4: Atomic publication under ExportCacheManager's single mutex.
    final publish = await cacheManager.publishStagedFileAtomically(
      stagingTmpPath: stagingTmpPath,
      readyFileName: readyFileName,
      scopeToken: token,
      isScopeStillValid: () => arbiterPort.isExportScopeStillValid(token),
      onInsideMutexBeforeRenameForTest: onInsidePublishMutexBeforeRenameForTest,
    );

    if (publish.status == ExportCachePublishStatus.abortedScopeChanged) {
      return ExportBundleResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        exportId: opaqueExportId,
        reason: publish.reason,
      );
    }
    if (!publish.isPublished || publish.readyFilePath == null) {
      return ExportBundleResult(
        status: ExportOutcomeStatus.failed,
        exportId: opaqueExportId,
        reason: publish.reason ?? 'Failed publishing verified export archive.',
      );
    }

    final readyPath = publish.readyFilePath!;
    final manifestEntries = isolateOutcome.evidenceManifestMaps
        .map(_manifestEntryFromMap)
        .toList(growable: false);

    if (onAfterPublishBeforeShareForTest != null) {
      await onAfterPublishBeforeShareForTest(readyPath);
    }

    if (!invokeShareSheet) {
      if (!arbiterPort.isExportScopeStillValid(token)) {
        await cacheManager.purgeExportsAndRevokeGrants(
          reason: 'post_publish_scope_invalidated',
        );
        return ExportBundleResult(
          status: ExportOutcomeStatus.abortedScopeChanged,
          exportId: opaqueExportId,
          reason: 'Scope invalidated immediately after export publication.',
        );
      }
      return ExportBundleResult(
        status: ExportOutcomeStatus.ready,
        exportId: opaqueExportId,
        filePath: readyPath,
        fileName: readyFileName,
        byteLength: isolateOutcome.archiveByteLength,
        archiveSha256: isolateOutcome.archiveSha256,
        draftCount: drafts.length,
        commandCount: commands.length,
        includedEvidenceCount: isolateOutcome.includedEvidenceCount,
        integrityWarningCount: isolateOutcome.integrityWarningCount,
        evidenceEntries: List.unmodifiable(manifestEntries),
      );
    }

    // Checkpoint 5: Revalidate scope immediately BEFORE invoking ExportSharePort (`C1-32(c)`).
    if (!arbiterPort.isExportScopeStillValid(token)) {
      await cacheManager.purgeExportsAndRevokeGrants(
        reason: 'pre_share_scope_invalidated',
      );
      return ExportBundleResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        exportId: opaqueExportId,
        reason:
            'Scope invalidated before share sheet invocation; cache purged.',
      );
    }

    final shareResult = await sharePort.shareExportFile(
      filePath: readyPath,
      mimeType: 'application/zip',
      subject: 'LearnWard Local Recovery Bundle',
      sharePositionOrigin: sharePositionOrigin,
    );

    if (!arbiterPort.isExportScopeStillValid(token)) {
      await cacheManager.purgeExportsAndRevokeGrants(
        reason: 'post_share_scope_invalidated',
      );
      return ExportBundleResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        exportId: opaqueExportId,
        shareResult: shareResult,
        reason: 'Scope changed while share sheet was active; grants revoked and cache purged.',
      );
    }

    final finalStatus = switch (shareResult.status) {
      ExportShareStatus.shared => ExportOutcomeStatus.shared,
      ExportShareStatus.dismissed => ExportOutcomeStatus.dismissed,
      ExportShareStatus.blockedScopeInvalidated =>
        ExportOutcomeStatus.abortedScopeChanged,
      ExportShareStatus.unsupported => ExportOutcomeStatus.ready,
      ExportShareStatus.failed => ExportOutcomeStatus.failed,
    };

    return ExportBundleResult(
      status: finalStatus,
      exportId: opaqueExportId,
      filePath: readyPath,
      fileName: readyFileName,
      byteLength: isolateOutcome.archiveByteLength,
      archiveSha256: isolateOutcome.archiveSha256,
      draftCount: drafts.length,
      commandCount: commands.length,
      includedEvidenceCount: isolateOutcome.includedEvidenceCount,
      integrityWarningCount: isolateOutcome.integrityWarningCount,
      evidenceEntries: List.unmodifiable(manifestEntries),
      shareResult: shareResult,
      reason: shareResult.reason,
    );
  }

  /// Exports authoritative server family data via WP1's frozen
  /// [FamilyRepository.exportFamilyDataJson] RPC (`public.export_family_data_json`)
  /// through the identical scope-safe staging & publication gate (`docs/27 §5.2`,
  /// `C1-I04`, `C1-I05`, `C1-16`).
  Future<ServerFamilyExportResult> exportServerFamilyData({
    bool invokeShareSheet = false,
    ExportShareOriginRect? sharePositionOrigin,
    Future<void> Function()? onAfterRpcBeforePublishForTest,
    Future<void> Function(String readyFilePath)?
    onAfterPublishBeforeShareForTest,
  }) async {
    // 1. Capture ExportScopeToken and verify live adult session.
    final token = arbiterPort.captureVerifiedExportScope();
    if (token == null) {
      return const ServerFamilyExportResult(
        status: ExportOutcomeStatus.blockedNotVerifiedParentMode,
        reason:
            'Server family export requires positively verified Parent Mode.',
      );
    }

    final liveActor = await authSessionPort.validateForMutation();
    final nowUtc = _clock().toUtc();
    if (liveActor == null ||
        !liveActor.isValidAt(nowUtc) ||
        liveActor.isAnonymous ||
        liveActor.userId != token.actorUserId ||
        liveActor.sessionGeneration != token.sessionGeneration ||
        !arbiterPort.isExportScopeStillValid(token)) {
      return const ServerFamilyExportResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        reason:
            'Session expired or changed before server export authorization.',
      );
    }

    // 2. Fresh online active-adult authorization check for verifiedFamilyId.
    final authz = await authorizationVerifier.verifySession(
      context: liveActor,
      preferredFamilyId: FamilyId(token.verifiedFamilyId),
    );
    switch (authz) {
      case AuthorizedActiveAdult(:final verifiedFamilies):
      case AuthorizedAdultChildUnavailable(:final verifiedFamilies):
        if (!verifiedFamilies.any(
          (f) => f.id.value == token.verifiedFamilyId,
        )) {
          return const ServerFamilyExportResult(
            status: ExportOutcomeStatus.blockedFamilyMismatch,
            reason: 'Verified adult does not hold active membership in the selected family.',
          );
        }
      case ConfirmedAdultMembershipRevoked(:final reason):
        await cacheManager.purgeExportsAndRevokeGrants(
          reason: 'server_export_membership_revoked',
        );
        final rehydrate = onRemotePolicyDeniedRehydrate;
        if (rehydrate != null) {
          unawaited(rehydrate());
        }
        return ServerFamilyExportResult(
          status: ExportOutcomeStatus.blockedMembershipRevoked,
          reason: reason,
        );
      case SessionAuthorizationUnverified(:final reason):
        return ServerFamilyExportResult(
          status: ExportOutcomeStatus.blockedOfflineOrUnverified,
          reason: reason,
        );
      case AuthorizedPairedChild():
      case ConfirmedPairedChildGrantRevoked():
      case PairedChildUnverified():
      case NoActiveFamilyMembershipObserved():
        return const ServerFamilyExportResult(
          status: ExportOutcomeStatus.blockedNotVerifiedParentMode,
          reason: 'Fresh online verification did not confirm active adult authority.',
        );
    }

    // 3. Revalidate scope immediately BEFORE remote RPC.
    if (!arbiterPort.isExportScopeStillValid(token)) {
      return const ServerFamilyExportResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        reason: 'Scope changed while online verification completed.',
      );
    }

    // 4. Invoke frozen read-only `public.export_family_data_json(p_family_id)`.
    final Map<String, dynamic> serverPayload;
    try {
      serverPayload = await familyRepository.exportFamilyDataJson(
        FamilyId(token.verifiedFamilyId),
      );
    } catch (e) {
      if (_isPolicyDenied42501(e)) {
        await cacheManager.purgeExportsAndRevokeGrants(
          reason: 'server_export_rpc_42501',
        );
        final rehydrate = onRemotePolicyDeniedRehydrate;
        if (rehydrate != null) {
          await rehydrate();
        }
        return const ServerFamilyExportResult(
          status: ExportOutcomeStatus.blockedRemotePolicyDenied,
          reason: 'Server denied family data export (42501); rehydrating containment state.',
        );
      }
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.failed,
        reason: 'Server family export RPC failed: $e',
      );
    }

    // 5. Revalidate scope AFTER remote RPC returns.
    if (!arbiterPort.isExportScopeStillValid(token)) {
      return const ServerFamilyExportResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        reason: 'Scope changed while server family export RPC was in flight.',
      );
    }

    // Defense-in-depth payload validation (mirrors WP1 adapter validation).
    final exportVersion = serverPayload['export_version'];
    final familyNode = serverPayload['family'];
    final payloadFamilyId = familyNode is Map ? familyNode['id'] : null;
    if (exportVersion != 1 || payloadFamilyId != token.verifiedFamilyId) {
      return const ServerFamilyExportResult(
        status: ExportOutcomeStatus.failed,
        reason: 'Server family export payload failed version or family-id validation.',
      );
    }

    final jsonBytes = utf8.encode(
      const JsonEncoder.withIndent('  ').convert(serverPayload),
    );
    if (jsonBytes.length > limits.maxJsonEntryBytes) {
      return const ServerFamilyExportResult(
        status: ExportOutcomeStatus.limitExceeded,
        reason: 'Server family export JSON exceeded maxJsonEntryBytes.',
      );
    }
    final fileSha256 = sha256.convert(jsonBytes).toString();

    final opaqueExportId = _opaqueShortToken(_idGenerator());
    final famHash8 = _shortFamilyHash(token.verifiedFamilyId);
    final utcStamp = _compactUtcTimestamp(nowUtc);
    final readyFileName =
        'learnward-family-export-$famHash8-$utcStamp-$opaqueExportId.json';

    final String stagingTmpPath;
    try {
      stagingTmpPath = await cacheManager.allocateStagingFilePath(
        opaqueExportId: 'srv_$opaqueExportId',
      );
    } catch (e) {
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.failed,
        exportId: opaqueExportId,
        reason: 'Unable to allocate server export staging file: $e',
      );
    }

    try {
      final file = File(stagingTmpPath);
      file.createSync(exclusive: true);
      final raf = file.openSync(mode: FileMode.write);
      try {
        raf.writeFromSync(jsonBytes);
        raf.flushSync();
      } finally {
        raf.closeSync();
      }
    } catch (e) {
      await cacheManager.deleteStagingFileBestEffort(stagingTmpPath);
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.failed,
        exportId: opaqueExportId,
        reason: 'Failed writing server export staging file: $e',
      );
    }

    if (onAfterRpcBeforePublishForTest != null) {
      await onAfterRpcBeforePublishForTest();
    }

    // 6. Publish through the identical ExportCacheManager publication mutex!
    final publish = await cacheManager.publishStagedFileAtomically(
      stagingTmpPath: stagingTmpPath,
      readyFileName: readyFileName,
      scopeToken: token,
      isScopeStillValid: () => arbiterPort.isExportScopeStillValid(token),
    );

    if (publish.status == ExportCachePublishStatus.abortedScopeChanged) {
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        exportId: opaqueExportId,
        reason: publish.reason,
      );
    }
    if (!publish.isPublished || publish.readyFilePath == null) {
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.failed,
        exportId: opaqueExportId,
        reason:
            publish.reason ?? 'Failed publishing server family export JSON.',
      );
    }

    final readyPath = publish.readyFilePath!;
    if (onAfterPublishBeforeShareForTest != null) {
      await onAfterPublishBeforeShareForTest(readyPath);
    }

    if (!invokeShareSheet) {
      if (!arbiterPort.isExportScopeStillValid(token)) {
        await cacheManager.purgeExportsAndRevokeGrants(
          reason: 'server_export_post_publish_scope_invalidated',
        );
        return ServerFamilyExportResult(
          status: ExportOutcomeStatus.abortedScopeChanged,
          exportId: opaqueExportId,
          reason:
              'Scope invalidated immediately after server export publication.',
        );
      }
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.ready,
        exportId: opaqueExportId,
        filePath: readyPath,
        fileName: readyFileName,
        byteLength: jsonBytes.length,
        fileSha256: fileSha256,
        exportVersion: 1,
      );
    }

    if (!arbiterPort.isExportScopeStillValid(token)) {
      await cacheManager.purgeExportsAndRevokeGrants(
        reason: 'server_export_pre_share_scope_invalidated',
      );
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        exportId: opaqueExportId,
        reason: 'Scope invalidated before sharing server export; cache purged.',
      );
    }

    final shareResult = await sharePort.shareExportFile(
      filePath: readyPath,
      mimeType: 'application/json',
      subject: 'LearnWard Family Data Export (JSON)',
      sharePositionOrigin: sharePositionOrigin,
    );

    if (!arbiterPort.isExportScopeStillValid(token)) {
      await cacheManager.purgeExportsAndRevokeGrants(
        reason: 'server_export_post_share_scope_invalidated',
      );
      return ServerFamilyExportResult(
        status: ExportOutcomeStatus.abortedScopeChanged,
        exportId: opaqueExportId,
        shareResult: shareResult,
        reason: 'Scope invalidated during server export share; cache purged.',
      );
    }

    final finalStatus = switch (shareResult.status) {
      ExportShareStatus.shared => ExportOutcomeStatus.shared,
      ExportShareStatus.dismissed => ExportOutcomeStatus.dismissed,
      ExportShareStatus.blockedScopeInvalidated =>
        ExportOutcomeStatus.abortedScopeChanged,
      ExportShareStatus.unsupported => ExportOutcomeStatus.ready,
      ExportShareStatus.failed => ExportOutcomeStatus.failed,
    };

    return ServerFamilyExportResult(
      status: finalStatus,
      exportId: opaqueExportId,
      filePath: readyPath,
      fileName: readyFileName,
      byteLength: jsonBytes.length,
      fileSha256: fileSha256,
      exportVersion: 1,
      shareResult: shareResult,
      reason: shareResult.reason,
    );
  }

  static Map<String, dynamic> _redactDraftForExport(
    LocalAssessmentDraft d, {
    required DateTime nowUtc,
  }) {
    final isLegacyUnbound = d.isLegacyUnknown || d.hasUnboundActor;
    return {
      'local_draft_id': d.localDraftId,
      'family_id': d.familyId,
      'child_id': d.childId,
      'provenance': isLegacyUnbound ? 'unbound_legacy' : 'actor_bound',
      'actor_user_id': d.actorUserId,
      'actor_role': d.actorRole,
      'create_command_id': d.createCommandId,
      'submit_command_id': d.submitCommandId,
      'evidence_id': d.evidenceId,
      'server_assessment_id': d.serverAssessmentId,
      'server_evidence_id': d.serverEvidenceId,
      'subject_key': d.subjectKey.value,
      'subject': d.subject,
      'title': d.title,
      'assessment_type': d.assessmentType,
      'difficulty': d.difficulty,
      'raw_score': d.rawScore,
      'max_score': d.maxScore,
      'entry_context': d.entryContext.value,
      'occurred_at_utc': d.occurredAt.toUtc().toIso8601String(),
      'updated_at_utc': d.updatedAt.toUtc().toIso8601String(),
      'submission_status': d.submissionStatus.wireValue,
      'dispatch_state': d.dispatchState.wireValue,
      'recovery_disposition': d.recoveryDispositionAt(now: nowUtc).name,
      'recovery_code': d.recoveryCode,
      'retry_count': d.retryCount,
      'next_attempt_at_utc': d.nextAttemptAt?.toUtc().toIso8601String(),
      // Lease token redacted (`C1-I07`, `C1-11`): boolean + expiry only!
      'has_active_lease': d.hasActiveLease(now: nowUtc),
      'has_lease_metadata': d.leaseToken != null || d.leaseExpiresAt != null,
      'lease_expires_at_utc': d.leaseExpiresAt?.toUtc().toIso8601String(),
      // Raw absolute device paths redacted (`C1-I07`, `C1-11`): opaque paths only!
      'has_local_photo':
          d.localPhotoPath != null && d.localPhotoPath!.trim().isNotEmpty,
      'has_canonical_snapshot':
          d.localCompressedPhotoPath != null &&
          d.localCompressedPhotoPath!.trim().isNotEmpty,
      'canonical_sha256': d.sha256Checksum,
      'archive_canonical_path': null,
      'archive_original_path': null,
    };
  }

  static Map<String, dynamic> _redactCommandForExport(
    PendingRewardCommand c, {
    required DateTime nowUtc,
  }) {
    final isLegacyUnbound =
        c.dispatchState == CommandDispatchState.unknownLegacy ||
        c.actorUserId == null ||
        c.actorUserId!.trim().isEmpty;
    return {
      'command_id': c.commandId,
      'family_id': c.familyId,
      'child_id': c.childId,
      'operation': c.operation.wireValue,
      'provenance': isLegacyUnbound ? 'unbound_legacy' : 'actor_bound',
      'actor_user_id': c.actorUserId,
      'actor_role': c.actorRole,
      'reward_id': c.rewardId,
      'redemption_id': c.redemptionId,
      'schema_version': c.schemaVersion,
      'recovery_state': c.recoveryState.wireValue,
      'dispatch_state': c.dispatchState.wireValue,
      'retry_count': c.retryCount,
      'created_at_utc': c.createdAt.toUtc().toIso8601String(),
      'next_attempt_at_utc': c.nextAttemptAt?.toUtc().toIso8601String(),
      // Lease token redacted (`C1-I07`, `C1-11`): boolean + expiry only!
      'has_active_lease':
          c.leaseToken != null &&
          c.leaseExpiresAt != null &&
          c.leaseExpiresAt!.isAfter(nowUtc),
      'has_lease_metadata': c.leaseToken != null || c.leaseExpiresAt != null,
      'lease_expires_at_utc': c.leaseExpiresAt?.toUtc().toIso8601String(),
    };
  }

  static ExportManifestEvidenceEntry _manifestEntryFromMap(
    Map<String, dynamic> m,
  ) {
    final statusWire = m['integrity_status'] as String?;
    final status = EvidenceExportIntegrityStatus.values.firstWhere(
      (s) => s.wireValue == statusWire,
      orElse: () => EvidenceExportIntegrityStatus.ioError,
    );
    return ExportManifestEvidenceEntry(
      localDraftId: m['local_draft_id'] as String,
      evidenceKind: m['evidence_kind'] as String,
      integrityStatus: status,
      archivePath: m['archive_path'] as String?,
      mediaType: m['media_type'] as String?,
      byteLength: m['byte_length'] as int?,
      recordedSha256: m['recorded_sha256'] as String?,
      actualSha256: m['actual_sha256'] as String?,
      redactedFileName: m['redacted_file_name'] as String?,
      warning: m['warning'] as String?,
    );
  }

  static bool _isPolicyDenied42501(Object error) {
    if (error is PostgrestException) {
      return error.code == '42501';
    }
    final text = error.toString().toLowerCase();
    return text.contains('42501') || text.contains('insufficient_privilege');
  }

  static String _shortFamilyHash(String familyId) {
    final digest = sha256.convert(utf8.encode(familyId)).toString();
    return digest.substring(0, 8);
  }

  static String _opaqueShortToken(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '').toLowerCase();
    if (cleaned.length >= 8) return cleaned.substring(0, 8);
    return sha256.convert(utf8.encode(raw)).toString().substring(0, 8);
  }

  static String _compactUtcTimestamp(DateTime utc) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}'
        '${two(utc.month)}${two(utc.day)}T'
        '${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
  }
}
