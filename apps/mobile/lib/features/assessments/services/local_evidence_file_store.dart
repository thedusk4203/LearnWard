import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:learnward_application/learnward_application.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../shared/utils/uuid_generator.dart';

/// Machine-readable outcome for confined evidence reads performed during export
/// (`docs/27 §6.4`, `C1-I06`, `AUDIT-4C1-04`).
enum ConfinedEvidenceExportReadStatus {
  ok,
  missingOnDisk,
  outOfBoundsOrSymlink,
  oversizedOrEmpty,
  corruptedOrUnsupportedMediaType,
  ioError,
}

/// Typed result of [LocalEvidenceFileStore.readConfinedEvidenceForExport].
final class ConfinedEvidenceExportRead {
  const ConfinedEvidenceExportRead._({
    required this.status,
    required this.redactedFileName,
    this.bytes,
    this.mediaType,
    this.fileExtension,
    this.byteLength,
    this.sha256Checksum,
    this.reason,
  });

  ConfinedEvidenceExportRead.ok({
    required List<int> bytes,
    required String mediaType,
    required String fileExtension,
    required int byteLength,
    required String sha256Checksum,
    required String redactedFileName,
  }) : this._(
         status: ConfinedEvidenceExportReadStatus.ok,
         redactedFileName: redactedFileName,
         bytes: Uint8List.fromList(bytes),
         mediaType: mediaType,
         fileExtension: fileExtension,
         byteLength: byteLength,
         sha256Checksum: sha256Checksum,
       );

  const ConfinedEvidenceExportRead.failure({
    required ConfinedEvidenceExportReadStatus status,
    required String redactedFileName,
    required String reason,
  }) : this._(
         status: status,
         redactedFileName: redactedFileName,
         reason: reason,
       );

  final ConfinedEvidenceExportReadStatus status;
  final String redactedFileName;
  final Uint8List? bytes;
  final String? mediaType;
  final String? fileExtension;
  final int? byteLength;
  final String? sha256Checksum;
  final String? reason;

  bool get isOk => status == ConfinedEvidenceExportReadStatus.ok;
}

/// Machine-readable classification for [EvidenceStorageException].
enum EvidenceStorageFailureKind {
  ioOrCollision,
  missingSnapshot,
  corruptedOrTamperedSnapshot,
  outOfBoundsOrSymlink,
  invalidInput,
}

/// Exception thrown when evidence file storage operations fail safely
/// without risking data loss, collision, or uncoordinated file destruction.
final class EvidenceStorageException implements Exception {
  const EvidenceStorageException(
    this.message, {
    this.cause,
    this.kind = EvidenceStorageFailureKind.ioOrCollision,
  });

  final String message;
  final Object? cause;
  final EvidenceStorageFailureKind kind;

  @override
  String toString() => 'EvidenceStorageException(${kind.name}): $message';
}

/// Status of an unreferenced evidence file deletion attempt.
enum EvidenceFileDeletionStatus {
  /// File was safely deleted from durable storage.
  /// (Deprecated in Slice 4B-0: retained for API compatibility, but physical unlinking is disabled).
  deleted,

  /// File was already absent from storage (idempotent success).
  alreadyAbsent,

  /// File was preserved because one or more drafts still reference it.
  preservedReferenced,

  /// File was preserved under Slice 4B-0 conservative evidence retention policy.
  /// Physical garbage collection is explicitly deferred pending an approved design.
  preservedConservative,

  /// Deletion was rejected because the path targets outside the managed evidence directory
  /// or attempts path traversal/symlink escape.
  rejectedOutOfBounds,

  /// Deletion failed due to a filesystem or I/O error.
  deletionFailed,
}

/// Explicit, typed result of [LocalEvidenceFileStore.deleteEvidenceIfUnreferenced].
final class EvidenceFileDeletionResult {
  const EvidenceFileDeletionResult({
    required this.status,
    required this.filePath,
    this.reason,
    this.referenceCount = 0,
  });

  final EvidenceFileDeletionStatus status;
  final String filePath;
  final String? reason;
  final int referenceCount;

  bool get isDeleted => status == EvidenceFileDeletionStatus.deleted;
  bool get isAlreadyAbsent =>
      status == EvidenceFileDeletionStatus.alreadyAbsent;
  bool get isPreserved =>
      status == EvidenceFileDeletionStatus.preservedReferenced ||
      status == EvidenceFileDeletionStatus.preservedConservative;
  bool get isRejectedOutOfBounds =>
      status == EvidenceFileDeletionStatus.rejectedOutOfBounds;
  bool get isFailed => status == EvidenceFileDeletionStatus.deletionFailed;

  @override
  String toString() =>
      'EvidenceFileDeletionResult(status: $status, path: $filePath, refs: $referenceCount, reason: $reason)';
}

/// Persistent app-private file store for offline evidence attachments.
///
/// Ensures evidence attached to local drafts survives process death and app restarts.
/// Under Slice 4B-0 conservative evidence retention policy, physical unlinking is
/// disabled across all cleanup paths to eliminate the risk of destroying unsynced
/// or unverified evidence. Physical garbage collection is explicitly deferred
/// pending an approved design.
abstract interface class LocalEvidenceFileStore
    implements CanonicalEvidenceSnapshotStore {
  /// Saves durable evidence attached to [localDraftId] using exclusive, non-overwriting creation.
  ///
  /// Throws [EvidenceStorageException] if [localDraftId] is invalid, if path traversal is attempted,
  /// or if all exclusive creation attempts collide without overwriting existing files.
  Future<String> saveDurableEvidence({
    required String localDraftId,
    required List<int> bytes,
    required String mediaType,
  });

  /// Saves evidence with [fileName] using exclusive, non-overwriting creation.
  ///
  /// Throws [EvidenceStorageException] if [fileName] is invalid, if path traversal is attempted,
  /// or if all exclusive creation attempts collide without overwriting existing files.
  Future<String> saveEvidence({
    required String fileName,
    required List<int> bytes,
  });

  Future<List<int>?> readEvidenceBytes(String filePath);

  Future<List<int>?> loadEvidence(String filePath);

  /// Disabled under Slice 4B-0 conservative evidence retention policy.
  ///
  /// Physical unlinking is a safe no-op. Physical garbage collection is explicitly
  /// deferred pending an approved design.
  Future<void> deleteDurableEvidence(String filePath);

  /// Disabled under Slice 4B-0 conservative evidence retention policy.
  ///
  /// Physical unlinking is a safe no-op. Physical garbage collection is explicitly
  /// deferred pending an approved design.
  Future<void> deleteEvidence(String filePath);

  /// Reference-aware evidence file cleanup.
  ///
  /// In Phase 6 Slice 4B-0, conservative evidence retention is strictly enforced.
  /// Physical unlinking is completely disabled to eliminate cross-connection
  /// reference-check-to-unlink gaps without risking destruction of unverified evidence.
  /// Physical garbage collection is explicitly deferred pending an approved design.
  ///
  /// Returns a typed [EvidenceFileDeletionResult] detailing the outcome.
  /// Fails closed and conservatively retains files on any error, ambiguity, or boundary violation.
  Future<EvidenceFileDeletionResult> deleteEvidenceIfUnreferenced({
    required String filePath,
    required LocalDraftStore draftStore,
  });

  /// Freezes an immutable canonical JPEG/PNG evidence snapshot for [localDraftId]
  /// using exclusive file creation, `RandomAccessFile` write + `flushSync` + `closeSync`,
  /// and mandatory disk re-read checksum verification.
  @override
  Future<CanonicalEvidenceSnapshot> saveCanonicalEvidenceSnapshot({
    required String localDraftId,
    required List<int> bytes,
  });

  /// Verifies an existing canonical snapshot file on disk against directory confinement,
  /// symlink safety, magic-byte MIME, optional length/mediaType, and lowercase SHA-256.
  Future<VerifiedCanonicalEvidence> verifyCanonicalEvidenceSnapshot({
    required String localDraftId,
    required String canonicalFilePath,
    required String expectedSha256,
    int? expectedByteLength,
    String? expectedMediaType,
    DateTime? frozenAt,
  });

  /// Reads and verifies ONLY the immutable `draft.localCompressedPhotoPath` using
  /// `draft.sha256Checksum`. Never falls back to mutable `draft.localPhotoPath`.
  @override
  Future<VerifiedCanonicalEvidence> readVerifiedCanonicalSnapshot({
    required LocalAssessmentDraft draft,
  });

  /// Reads an evidence file for local export strictly enforcing `draft_evidence/`
  /// path confinement, non-symlink regular file checks, `<= 10 MiB` bounds,
  /// JPEG/PNG magic-byte validation, and SHA-256 computation (`docs/27 §6.4`,
  /// `C1-I06`, `AUDIT-4C1-04`).
  Future<ConfinedEvidenceExportRead> readConfinedEvidenceForExport(
    String filePath,
  );

  /// Returns the canonical absolute path of the managed `draft_evidence/`
  /// directory for off-isolate export confinement checks, or `null` for
  /// non-disk/in-memory stores.
  Future<String?> resolveManagedEvidenceDirectoryPath();

  /// Executes physical evidence unlinking ONLY after loading and validating a
  /// durable SQLite `EvidenceGcTicketV1` directly from [metadataStore],
  /// verifying durable cross-connection ownership/fencing (`R46-01`), optional
  /// active family/actor scope guards (`R46-02`), path confinement, zero draft
  /// references, and guaranteed durable retirement capacity (`R + A <= C`),
  /// followed by atomic `L3` retirement into `retired_evidence_paths_v1`
  /// (`docs/27 §5.3, §6.4`, `C1-I13`, `C1-I14`).
  ///
  /// Zero caller boolean trust or takeover flags. Fails closed to
  /// `preservedConservative` if [draftStore.isEvidenceGcWriterFenceReady] is
  /// false or if an `unlinking_in_progress` ticket lacks verifiable durable
  /// ownership metadata; fails closed to `deferredCapacityBlocked` if durable
  /// retirement storage cannot be guaranteed.
  Future<EvidenceGcExecutionResult> executeCommittedGcTicket({
    required String ticketId,
    required LocalMetadataStore metadataStore,
    required LocalDraftStore draftStore,
    EvidenceGcLedgerPolicy ledgerPolicy = const EvidenceGcLedgerPolicy(),
    String? expectedSourceFamilyId,
    String? expectedActorUserId,
    bool Function()? preUnlinkAuthorizedGuard,
    Future<void> Function(EvidenceGcTicketV1 ticket)? onPreUnlinkForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)?
    onAfterUnlinkBeforeFinalizeForTest,
    Future<void> Function(String filePath)? unlinkFileOverrideForTest,
  });
}

/// Result of probing whether a previous GC claim owner's process is provably
/// dead (`R46-01`).
enum GcDeadBootProbeResult {
  liveInProcess,
  liveExternalProcessLockHeld,
  confirmedDeadViaUnlockedLockfile,
  noLockfileFound,
}

final class _DirBootLockState {
  _DirBootLockState({
    required this.raf,
    required this.lockFile,
    this.activeClaimCount = 0,
  });

  final RandomAccessFile raf;
  final File lockFile;
  int activeClaimCount;
}

/// Process-scoped GC worker runtime identity combining:
/// 1. Process-wide in-memory live boot/claim tracking across all
///    [DefaultLocalEvidenceFileStore] instances in the running VM, AND
/// 2. Per-boot exclusive OS lockfiles (`<baseDir>/gc_runtime_locks/boot_<id>.lock`)
///    held for the duration of active GC claims so genuine process crashes
///    (`SIGKILL` / power loss) release the kernel lock and can be proven dead
///    after restart while live sibling workers or live external processes are
///    never preempted (`R46-01`).
final class GcRuntimeSession {
  GcRuntimeSession._internal(this.bootId) {
    _liveBootIds.add(bootId);
  }

  /// Process-wide singleton shared by all default [DefaultLocalEvidenceFileStore]
  /// instances within one running OS process.
  static final GcRuntimeSession processDefault = GcRuntimeSession._internal(
    'boot_${generateUuid()}',
  );

  /// Creates an isolated runtime session representing an independent OS process
  /// or a genuine post-crash process restart in deterministic tests.
  static GcRuntimeSession createForSimulatedProcess({String? bootId}) {
    final normalized = (bootId ?? 'boot_${generateUuid()}').trim();
    if (normalized.isEmpty) {
      throw ArgumentError.value(bootId, 'bootId', 'Cannot be empty.');
    }
    return GcRuntimeSession._internal(normalized);
  }

  static final Set<String> _liveBootIds = <String>{};
  static final Set<String> _activeLeaseTokens = <String>{};

  final String bootId;
  bool _isDisposed = false;
  int _workerCounter = 0;
  final Map<String, _DirBootLockState> _heldLocksByBaseDir =
      <String, _DirBootLockState>{};
  final Set<String> _confirmedDeadBootIds = <String>{};

  bool get isDisposed => _isDisposed;

  String nextWorkerId() => 'gcw_${bootId}_${++_workerCounter}';

  static String _sanitizeBootId(String raw) =>
      raw.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  static File _bootLockFileFor({
    required Directory baseDir,
    required String bootId,
  }) {
    final locksDir = Directory(p.join(baseDir.path, 'gc_runtime_locks'));
    return File(p.join(locksDir.path, 'boot_${_sanitizeBootId(bootId)}.lock'));
  }

  /// Whether [ownerBootId] or [ownerLeaseToken] is provably live inside the
  /// current VM process.
  bool isClaimOrBootLiveInProcess({
    required String ownerBootId,
    required String ownerLeaseToken,
  }) {
    return _activeLeaseTokens.contains(ownerLeaseToken) ||
        _liveBootIds.contains(ownerBootId);
  }

  /// Acquires (or ref-counts) the exclusive OS lockfile for this boot session
  /// under [baseDir] and registers [leaseToken] as live BEFORE writing
  /// `unlinking_in_progress` to SQLite.
  void registerLiveClaim(String leaseToken, Directory baseDir) {
    if (_isDisposed) {
      throw StateError(
        'Cannot register GC claim on a disposed GcRuntimeSession.',
      );
    }
    final canonicalBase = p.canonicalize(baseDir.path);
    final existing = _heldLocksByBaseDir[canonicalBase];
    if (existing != null) {
      existing.activeClaimCount++;
      _activeLeaseTokens.add(leaseToken);
      return;
    }

    final lockFile = _bootLockFileFor(baseDir: baseDir, bootId: bootId);
    if (!lockFile.parent.existsSync()) {
      lockFile.parent.createSync(recursive: true);
    }
    final raf = lockFile.openSync(mode: FileMode.write);
    try {
      raf.lockSync(FileLock.exclusive);
      raf.writeStringSync('$bootId\n');
      raf.flushSync();
    } catch (_) {
      try {
        raf.closeSync();
      } catch (_) {}
      rethrow;
    }
    _heldLocksByBaseDir[canonicalBase] = _DirBootLockState(
      raf: raf,
      lockFile: lockFile,
      activeClaimCount: 1,
    );
    _activeLeaseTokens.add(leaseToken);
  }

  /// Releases [leaseToken] and unlocks/closes the OS lockfile when no claims
  /// remain for [baseDir]. On clean completion/revert, removes the lockfile;
  /// on simulated crash ([preserveLockArtifactForCrash] == true), leaves the
  /// unlocked lockfile on disk (matching OS `SIGKILL` semantics) with zero
  /// open handles.
  void releaseLiveClaim(
    String leaseToken,
    Directory baseDir, {
    required bool preserveLockArtifactForCrash,
  }) {
    _activeLeaseTokens.remove(leaseToken);
    final canonicalBase = p.canonicalize(baseDir.path);
    final state = _heldLocksByBaseDir[canonicalBase];
    if (state == null) return;
    state.activeClaimCount--;
    if (state.activeClaimCount > 0) return;

    _heldLocksByBaseDir.remove(canonicalBase);
    try {
      state.raf.unlockSync();
    } catch (_) {}
    try {
      state.raf.closeSync();
    } catch (_) {}
    if (!preserveLockArtifactForCrash) {
      try {
        if (state.lockFile.existsSync()) {
          state.lockFile.deleteSync();
        }
      } catch (_) {}
    }
  }

  /// Probes whether [ownerBootId] is provably dead by checking the in-process
  /// live registry first and then attempting a non-blocking exclusive OS lock
  /// on `<baseDir>/gc_runtime_locks/boot_<ownerBootId>.lock`.
  GcDeadBootProbeResult probeDeadBootProcess({
    required String ownerBootId,
    required Directory baseDir,
  }) {
    if (_liveBootIds.contains(ownerBootId)) {
      return GcDeadBootProbeResult.liveInProcess;
    }
    if (_confirmedDeadBootIds.contains(ownerBootId)) {
      return GcDeadBootProbeResult.confirmedDeadViaUnlockedLockfile;
    }
    final lockFile = _bootLockFileFor(baseDir: baseDir, bootId: ownerBootId);
    if (!lockFile.existsSync()) {
      return GcDeadBootProbeResult.noLockfileFound;
    }
    RandomAccessFile? probeRaf;
    try {
      probeRaf = lockFile.openSync(mode: FileMode.append);
      probeRaf.lockSync(FileLock.exclusive);
      try {
        probeRaf.unlockSync();
      } catch (_) {}
      _confirmedDeadBootIds.add(ownerBootId);
      return GcDeadBootProbeResult.confirmedDeadViaUnlockedLockfile;
    } on FileSystemException {
      return GcDeadBootProbeResult.liveExternalProcessLockHeld;
    } finally {
      try {
        probeRaf?.closeSync();
      } catch (_) {}
    }
  }

  /// Removes a confirmed-dead boot session's stale lockfile best-effort after
  /// SQLite CAS takeover commits.
  void deleteDeadBootLockFileBestEffort({
    required String ownerBootId,
    required Directory baseDir,
  }) {
    if (_liveBootIds.contains(ownerBootId)) return;
    final lockFile = _bootLockFileFor(baseDir: baseDir, bootId: ownerBootId);
    try {
      if (lockFile.existsSync()) {
        lockFile.deleteSync();
      }
    } catch (_) {}
  }

  /// Terminates this simulated process session, closing any open OS lock
  /// handles while preserving any crash lockfile artifacts on disk.
  void disposeForSimulatedProcessExit() {
    if (_isDisposed) return;
    _isDisposed = true;
    _liveBootIds.remove(bootId);
    for (final state in _heldLocksByBaseDir.values) {
      try {
        state.raf.unlockSync();
      } catch (_) {}
      try {
        state.raf.closeSync();
      } catch (_) {}
    }
    _heldLocksByBaseDir.clear();
  }
}

final class DefaultLocalEvidenceFileStore implements LocalEvidenceFileStore {
  DefaultLocalEvidenceFileStore({
    Directory? baseDirectory,
    this.onPreUnlink,
    this.onBeforeCanonicalVerify,
    String Function()? suffixGenerator,
    DateTime Function()? clock,
    GcRuntimeSession? gcRuntimeSession,
    this.claimLeaseDuration = EvidenceGcTicketV1.defaultClaimLeaseDuration,
  }) : _customBaseDir = baseDirectory,
       _suffixGenerator = suffixGenerator ?? generateUuid,
       _clock = clock ?? DateTime.now,
       _gcRuntimeSession = gcRuntimeSession ?? GcRuntimeSession.processDefault {
    _workerInstanceId = _gcRuntimeSession.nextWorkerId();
  }

  final Directory? _customBaseDir;

  /// Optional test seam invoked during reference checks.
  final Future<void> Function(String filePath)? onPreUnlink;

  /// Optional test seam invoked after closing the canonical file and before disk verification.
  final FutureOr<void> Function(String filePath)? onBeforeCanonicalVerify;

  /// Deterministic suffix generator seam for collision testing. Defaults to [generateUuid].
  final String Function() _suffixGenerator;

  /// Clock seam for deterministic timestamping. Defaults to [DateTime.now].
  final DateTime Function() _clock;

  /// Process-scoped GC runtime session for cross-connection live ownership and
  /// post-crash lockfile verification (`R46-01`).
  final GcRuntimeSession _gcRuntimeSession;

  /// Durable claim lease duration written into `EvidenceGcTicketV1.claimExpiresAtUtc`.
  final Duration claimLeaseDuration;

  /// Unique durable worker ID for this store instance.
  late final String _workerInstanceId;

  /// In-process guard preventing overlapping execution on the exact same
  /// `ticketId` within one store instance.
  final Set<String> _inFlightTicketIds = <String>{};

  Future<Directory> _getBaseDirectory() async {
    return _customBaseDir ?? await getApplicationDocumentsDirectory();
  }

  Future<Directory> _getEvidenceDirectory() async {
    final Directory base = await _getBaseDirectory();
    final dir = Directory('${base.path}/draft_evidence');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  void _validateSafeLocalDraftId(String localDraftId) {
    if (localDraftId.isEmpty ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(localDraftId)) {
      throw EvidenceStorageException(
        'Invalid localDraftId "$localDraftId": must contain only alphanumeric characters, dashes, and underscores.',
        kind: EvidenceStorageFailureKind.invalidInput,
      );
    }
  }

  Future<
    ({
      bool inBounds,
      bool isSymlinkEscape,
      String canonicalEvidenceDir,
      String resolvedEvidenceDir,
      String canonicalFilePath,
      String? resolvedFilePath,
      FileSystemEntityType entityType,
      String? errorReason,
    })
  >
  _inspectConfinedPath(String filePath) async {
    final Directory evidenceDir = await _getEvidenceDirectory();
    final canonicalEvidenceDir = p.canonicalize(evidenceDir.path);
    final resolvedEvidenceDir = evidenceDir.existsSync()
        ? p.canonicalize(evidenceDir.resolveSymbolicLinksSync())
        : canonicalEvidenceDir;
    final canonicalFilePath = p.canonicalize(filePath);

    if (filePath.isEmpty ||
        (!p.isWithin(canonicalEvidenceDir, canonicalFilePath) &&
            !p.isWithin(resolvedEvidenceDir, canonicalFilePath))) {
      return (
        inBounds: false,
        isSymlinkEscape: false,
        canonicalEvidenceDir: canonicalEvidenceDir,
        resolvedEvidenceDir: resolvedEvidenceDir,
        canonicalFilePath: canonicalFilePath,
        resolvedFilePath: null,
        entityType: FileSystemEntityType.notFound,
        errorReason:
            'Target path "$canonicalFilePath" is outside evidence directory "$canonicalEvidenceDir".',
      );
    }

    final linkAwareType = FileSystemEntity.typeSync(
      canonicalFilePath,
      followLinks: false,
    );
    if (linkAwareType == FileSystemEntityType.link) {
      return (
        inBounds: true,
        isSymlinkEscape: true,
        canonicalEvidenceDir: canonicalEvidenceDir,
        resolvedEvidenceDir: resolvedEvidenceDir,
        canonicalFilePath: canonicalFilePath,
        resolvedFilePath: null,
        entityType: FileSystemEntityType.link,
        errorReason: 'Symlinks are not permitted inside evidence storage.',
      );
    }
    if (linkAwareType == FileSystemEntityType.notFound) {
      return (
        inBounds: true,
        isSymlinkEscape: false,
        canonicalEvidenceDir: canonicalEvidenceDir,
        resolvedEvidenceDir: resolvedEvidenceDir,
        canonicalFilePath: canonicalFilePath,
        resolvedFilePath: null,
        entityType: FileSystemEntityType.notFound,
        errorReason: null,
      );
    }
    if (linkAwareType != FileSystemEntityType.file) {
      return (
        inBounds: true,
        isSymlinkEscape: false,
        canonicalEvidenceDir: canonicalEvidenceDir,
        resolvedEvidenceDir: resolvedEvidenceDir,
        canonicalFilePath: canonicalFilePath,
        resolvedFilePath: null,
        entityType: linkAwareType,
        errorReason: 'Target entity is not a regular file.',
      );
    }

    try {
      final resolved = p.canonicalize(
        File(canonicalFilePath).resolveSymbolicLinksSync(),
      );
      if (!p.isWithin(resolvedEvidenceDir, resolved) &&
          !p.isWithin(canonicalEvidenceDir, resolved)) {
        return (
          inBounds: true,
          isSymlinkEscape: true,
          canonicalEvidenceDir: canonicalEvidenceDir,
          resolvedEvidenceDir: resolvedEvidenceDir,
          canonicalFilePath: canonicalFilePath,
          resolvedFilePath: resolved,
          entityType: FileSystemEntityType.file,
          errorReason:
              'Target symlink resolves to "$resolved" outside evidence directory "$resolvedEvidenceDir".',
        );
      }
      return (
        inBounds: true,
        isSymlinkEscape: false,
        canonicalEvidenceDir: canonicalEvidenceDir,
        resolvedEvidenceDir: resolvedEvidenceDir,
        canonicalFilePath: canonicalFilePath,
        resolvedFilePath: resolved,
        entityType: FileSystemEntityType.file,
        errorReason: null,
      );
    } catch (e) {
      return (
        inBounds: true,
        isSymlinkEscape: true,
        canonicalEvidenceDir: canonicalEvidenceDir,
        resolvedEvidenceDir: resolvedEvidenceDir,
        canonicalFilePath: canonicalFilePath,
        resolvedFilePath: null,
        entityType: FileSystemEntityType.file,
        errorReason: 'Failed to resolve symbolic links safely: $e',
      );
    }
  }

  @override
  Future<CanonicalEvidenceSnapshot> saveCanonicalEvidenceSnapshot({
    required String localDraftId,
    required List<int> bytes,
  }) async {
    _validateSafeLocalDraftId(localDraftId);

    final InspectedEvidenceBytes inspected;
    try {
      inspected = inspectAndValidateEvidenceBytes(bytes);
    } on CanonicalEvidenceValidationException catch (e) {
      throw EvidenceStorageException(
        e.message,
        cause: e,
        kind: EvidenceStorageFailureKind.invalidInput,
      );
    }

    final dir = await _getEvidenceDirectory();
    final canonicalEvidenceDir = p.canonicalize(dir.path);
    final resolvedEvidenceDir = dir.existsSync()
        ? p.canonicalize(dir.resolveSymbolicLinksSync())
        : canonicalEvidenceDir;
    final timestamp = _clock().toUtc().millisecondsSinceEpoch;

    for (int attempt = 0; attempt < 5; attempt++) {
      final uniqueSuffix = _suffixGenerator();
      final targetPath = p.join(
        dir.path,
        '${localDraftId}_canonical_${timestamp}_$uniqueSuffix.${inspected.fileExtension}',
      );
      final canonicalFilePath = p.canonicalize(targetPath);
      if (!p.isWithin(canonicalEvidenceDir, canonicalFilePath) &&
          !p.isWithin(resolvedEvidenceDir, canonicalFilePath)) {
        throw const EvidenceStorageException(
          'Canonical snapshot target path escapes evidence storage directory.',
          kind: EvidenceStorageFailureKind.outOfBoundsOrSymlink,
        );
      }

      final File file;
      try {
        file = File(canonicalFilePath)..createSync(exclusive: true);
      } on PathExistsException {
        continue;
      } on FileSystemException catch (e) {
        if (File(canonicalFilePath).existsSync()) continue;
        throw EvidenceStorageException(
          'I/O failure allocating canonical snapshot for draft "$localDraftId".',
          cause: e,
          kind: EvidenceStorageFailureKind.ioOrCollision,
        );
      }

      try {
        final raf = file.openSync(mode: FileMode.writeOnly);
        try {
          raf.writeFromSync(inspected.bytes);
          raf.flushSync();
        } finally {
          raf.closeSync();
        }
      } on FileSystemException catch (e) {
        throw EvidenceStorageException(
          'Failed writing canonical evidence bytes for draft "$localDraftId".',
          cause: e,
          kind: EvidenceStorageFailureKind.ioOrCollision,
        );
      }

      if (onBeforeCanonicalVerify != null) {
        await onBeforeCanonicalVerify!(canonicalFilePath);
      }

      final verified = await verifyCanonicalEvidenceSnapshot(
        localDraftId: localDraftId,
        canonicalFilePath: canonicalFilePath,
        expectedSha256: inspected.sha256Checksum,
        expectedByteLength: inspected.byteLength,
        expectedMediaType: inspected.mediaType,
        frozenAt: _clock().toUtc(),
      );
      return verified.snapshot;
    }

    throw EvidenceStorageException(
      'Failed to exclusively create canonical evidence snapshot after 5 collision attempts for draft "$localDraftId".',
      kind: EvidenceStorageFailureKind.ioOrCollision,
    );
  }

  @override
  Future<VerifiedCanonicalEvidence> verifyCanonicalEvidenceSnapshot({
    required String localDraftId,
    required String canonicalFilePath,
    required String expectedSha256,
    int? expectedByteLength,
    String? expectedMediaType,
    DateTime? frozenAt,
  }) async {
    _validateSafeLocalDraftId(localDraftId);
    if (!isValidSha256Hex(expectedSha256)) {
      throw const EvidenceStorageException(
        'Canonical snapshot SHA-256 checksum must be a lowercase 64-character hex digest.',
        kind: EvidenceStorageFailureKind.invalidInput,
      );
    }

    final inspection = await _inspectConfinedPath(canonicalFilePath);
    if (!inspection.inBounds || inspection.isSymlinkEscape) {
      throw const EvidenceStorageException(
        'Canonical snapshot path rejected due to directory confinement or symlink policy.',
        kind: EvidenceStorageFailureKind.outOfBoundsOrSymlink,
      );
    }
    if (inspection.entityType == FileSystemEntityType.notFound) {
      throw EvidenceStorageException(
        'Canonical evidence snapshot file is missing: ${redactStoragePath(canonicalFilePath)}.',
        kind: EvidenceStorageFailureKind.missingSnapshot,
      );
    }
    if (inspection.entityType != FileSystemEntityType.file) {
      throw const EvidenceStorageException(
        'Canonical evidence snapshot target is not a regular file.',
        kind: EvidenceStorageFailureKind.corruptedOrTamperedSnapshot,
      );
    }

    final file = File(
      inspection.resolvedFilePath ?? inspection.canonicalFilePath,
    );
    final List<int> diskBytes;
    try {
      final length = file.lengthSync();
      if (length == 0 || length > AssessmentEvidenceStorage.maxFileSizeBytes) {
        throw EvidenceStorageException(
          'Canonical evidence snapshot has invalid byte length: $length.',
          kind: EvidenceStorageFailureKind.corruptedOrTamperedSnapshot,
        );
      }
      diskBytes = file.readAsBytesSync();
    } on FileSystemException catch (e) {
      throw EvidenceStorageException(
        'Failed reading canonical evidence snapshot ${redactStoragePath(canonicalFilePath)}.',
        cause: e,
        kind: EvidenceStorageFailureKind.ioOrCollision,
      );
    }

    final InspectedEvidenceBytes verified;
    try {
      verified = verifyCanonicalEvidenceBytes(
        bytes: diskBytes,
        expectedSha256: expectedSha256,
        expectedByteLength: expectedByteLength,
        expectedMediaType: expectedMediaType,
      );
    } on CanonicalEvidenceValidationException catch (e) {
      throw EvidenceStorageException(
        e.message,
        cause: e,
        kind: EvidenceStorageFailureKind.corruptedOrTamperedSnapshot,
      );
    }

    return VerifiedCanonicalEvidence(
      snapshot: CanonicalEvidenceSnapshot(
        localDraftId: localDraftId,
        filePath: inspection.canonicalFilePath,
        mediaType: verified.mediaType,
        fileExtension: verified.fileExtension,
        byteLength: verified.byteLength,
        sha256Checksum: verified.sha256Checksum,
        frozenAt: (frozenAt ?? _clock()).toUtc(),
      ),
      bytes: verified.bytes,
    );
  }

  @override
  Future<VerifiedCanonicalEvidence> readVerifiedCanonicalSnapshot({
    required LocalAssessmentDraft draft,
  }) async {
    final canonicalPath = draft.localCompressedPhotoPath;
    final expectedSha256 = draft.sha256Checksum;
    if (canonicalPath == null || canonicalPath.isEmpty) {
      throw const EvidenceStorageException(
        'Draft does not have a frozen canonical snapshot path; refusing fallback to mutable source path.',
        kind: EvidenceStorageFailureKind.missingSnapshot,
      );
    }
    if (!isValidSha256Hex(expectedSha256)) {
      throw const EvidenceStorageException(
        'Draft canonical SHA-256 checksum is missing or malformed.',
        kind: EvidenceStorageFailureKind.corruptedOrTamperedSnapshot,
      );
    }
    return verifyCanonicalEvidenceSnapshot(
      localDraftId: draft.localDraftId,
      canonicalFilePath: canonicalPath,
      expectedSha256: expectedSha256!,
      frozenAt: draft.updatedAt,
    );
  }

  @override
  Future<String> saveDurableEvidence({
    required String localDraftId,
    required List<int> bytes,
    required String mediaType,
  }) async {
    _validateSafeLocalDraftId(localDraftId);

    final dir = await _getEvidenceDirectory();
    final canonicalEvidenceDir = p.canonicalize(dir.path);
    final ext = mediaType == 'image/png' ? 'png' : 'jpg';
    final timestamp = _clock().millisecondsSinceEpoch;

    // Collision-resistant unique naming with non-overwriting exclusive creation semantics
    for (int attempt = 0; attempt < 5; attempt++) {
      final uniqueSuffix = _suffixGenerator();
      final targetPath = p.join(
        dir.path,
        '${localDraftId}_${timestamp}_$uniqueSuffix.$ext',
      );
      final canonicalFilePath = p.canonicalize(targetPath);
      if (!p.isWithin(canonicalEvidenceDir, canonicalFilePath)) {
        throw EvidenceStorageException(
          'Target file path "$canonicalFilePath" is outside evidence directory "$canonicalEvidenceDir".',
        );
      }

      final file = File(canonicalFilePath);
      try {
        file.createSync(exclusive: true);
        file.writeAsBytesSync(bytes, flush: true);
        return file.path;
      } on PathExistsException {
        continue;
      } on FileSystemException {
        if (file.existsSync()) continue;
        rethrow;
      }
    }

    // Eliminate fallback write without exclusive creation: fail closed
    throw EvidenceStorageException(
      'Failed to exclusively create durable evidence file after 5 collision attempts for draft "$localDraftId".',
    );
  }

  @override
  Future<String> saveEvidence({
    required String fileName,
    required List<int> bytes,
  }) async {
    final sanitizedBase = p
        .basename(fileName)
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    if (sanitizedBase.isEmpty ||
        sanitizedBase == '.' ||
        sanitizedBase == '..' ||
        sanitizedBase.replaceAll('_', '').isEmpty) {
      throw EvidenceStorageException(
        'Invalid fileName "$fileName": must contain valid filename characters.',
      );
    }

    final dir = await _getEvidenceDirectory();
    final canonicalEvidenceDir = p.canonicalize(dir.path);
    final timestamp = _clock().millisecondsSinceEpoch;

    // Collision-resistant unique naming with non-overwriting exclusive creation semantics
    for (int attempt = 0; attempt < 5; attempt++) {
      final uniqueSuffix = _suffixGenerator();
      final targetPath = p.join(
        dir.path,
        '${timestamp}_${uniqueSuffix}_$sanitizedBase',
      );
      final canonicalFilePath = p.canonicalize(targetPath);
      if (!p.isWithin(canonicalEvidenceDir, canonicalFilePath)) {
        throw EvidenceStorageException(
          'Target file path "$canonicalFilePath" is outside evidence directory "$canonicalEvidenceDir".',
        );
      }

      final file = File(canonicalFilePath);
      try {
        file.createSync(exclusive: true);
        file.writeAsBytesSync(bytes, flush: true);
        return file.path;
      } on PathExistsException {
        continue;
      } on FileSystemException {
        if (file.existsSync()) continue;
        rethrow;
      }
    }

    // Eliminate fallback write without exclusive creation: fail closed
    throw EvidenceStorageException(
      'Failed to exclusively create evidence file after 5 collision attempts for file "$fileName".',
    );
  }

  @override
  Future<List<int>?> readEvidenceBytes(String filePath) async {
    final file = File(filePath);
    if (file.existsSync()) {
      return file.readAsBytesSync();
    }
    return null;
  }

  @override
  Future<List<int>?> loadEvidence(String filePath) =>
      readEvidenceBytes(filePath);

  @override
  Future<void> deleteDurableEvidence(String filePath) async {
    // Under Slice 4B-0 conservative evidence retention policy, physical unlinking
    // is disabled across all cleanup paths to eliminate the risk of deleting
    // unsynced or unverified evidence.
    // Physical garbage collection is explicitly deferred pending an approved design.
    return;
  }

  @override
  Future<void> deleteEvidence(String filePath) =>
      deleteDurableEvidence(filePath);

  @override
  Future<EvidenceFileDeletionResult> deleteEvidenceIfUnreferenced({
    required String filePath,
    required LocalDraftStore draftStore,
  }) async {
    try {
      final inspection = await _inspectConfinedPath(filePath);
      final canonicalFilePath = inspection.canonicalFilePath;

      if (!inspection.inBounds || inspection.isSymlinkEscape) {
        return EvidenceFileDeletionResult(
          status: EvidenceFileDeletionStatus.rejectedOutOfBounds,
          filePath: filePath,
          reason: inspection.errorReason,
        );
      }
      if (inspection.entityType == FileSystemEntityType.notFound) {
        return EvidenceFileDeletionResult(
          status: EvidenceFileDeletionStatus.alreadyAbsent,
          filePath: filePath,
        );
      }
      if (inspection.entityType != FileSystemEntityType.file ||
          inspection.resolvedFilePath == null) {
        return EvidenceFileDeletionResult(
          status: EvidenceFileDeletionStatus.deletionFailed,
          filePath: filePath,
          reason:
              inspection.errorReason ?? 'Target entity is not a regular file.',
        );
      }

      final resolved = inspection.resolvedFilePath!;

      // 3. Initial reference count check in draftStore
      final initialCount = await draftStore.countDraftReferencesToFile(
        filePath,
      );
      final initialCanonicalCount = canonicalFilePath != filePath
          ? await draftStore.countDraftReferencesToFile(canonicalFilePath)
          : 0;
      final initialResolvedCount =
          (resolved != filePath && resolved != canonicalFilePath)
          ? await draftStore.countDraftReferencesToFile(resolved)
          : 0;
      final totalInitial =
          initialCount + initialCanonicalCount + initialResolvedCount;

      if (totalInitial > 0) {
        return EvidenceFileDeletionResult(
          status: EvidenceFileDeletionStatus.preservedReferenced,
          filePath: filePath,
          referenceCount: totalInitial,
          reason:
              'Preserved because $totalInitial active draft reference(s) exist.',
        );
      }

      // 4. Test seam hook (e.g. concurrent reference injection)
      if (onPreUnlink != null) {
        await onPreUnlink!(filePath);
      }

      // 5. Pre-unlink reference re-check: eliminate reference-check-to-unlink race gap
      final preUnlinkCount = await draftStore.countDraftReferencesToFile(
        filePath,
      );
      final preUnlinkCanonicalCount = canonicalFilePath != filePath
          ? await draftStore.countDraftReferencesToFile(canonicalFilePath)
          : 0;
      final preUnlinkResolvedCount =
          (resolved != filePath && resolved != canonicalFilePath)
          ? await draftStore.countDraftReferencesToFile(resolved)
          : 0;
      final totalPreUnlink =
          preUnlinkCount + preUnlinkCanonicalCount + preUnlinkResolvedCount;

      if (totalPreUnlink > 0) {
        return EvidenceFileDeletionResult(
          status: EvidenceFileDeletionStatus.preservedReferenced,
          filePath: filePath,
          referenceCount: totalPreUnlink,
          reason:
              'Preserved because $totalPreUnlink draft reference(s) appeared immediately prior to unlink.',
        );
      }

      // 6. Conservative retention enforcement (Phase 6 Slice 4B-0 R26-4-01):
      // In Phase 6 Slice 4B-0, conservative evidence retention is strictly enforced.
      // Physical unlinking is completely removed/disabled to eliminate cross-connection
      // reference-check-to-unlink gaps without risking destruction of unverified evidence.
      // Physical garbage collection is explicitly deferred pending an approved design.
      return EvidenceFileDeletionResult(
        status: EvidenceFileDeletionStatus.preservedConservative,
        filePath: filePath,
        reason: 'Preserved under Phase 6 Slice 4B-0 conservative evidence retention policy (physical garbage collection is deferred).',
      );
    } catch (e) {
      // Conservative retention: fail closed on any unexpected exception
      return EvidenceFileDeletionResult(
        status: EvidenceFileDeletionStatus.deletionFailed,
        filePath: filePath,
        reason: 'Unexpected error in deleteEvidenceIfUnreferenced: $e',
      );
    }
  }

  /// Inspects [filePath] against `draft_evidence/` confinement and returns a
  /// normalized [EvidencePathIdentity], or `null` if out-of-bounds or a symlink.
  Future<EvidencePathIdentity?> inspectManagedPathForGc(String filePath) async {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty) return null;
    final inspection = await _inspectConfinedPath(trimmed);
    if (!inspection.inBounds || inspection.isSymlinkEscape) {
      return null;
    }
    if (inspection.entityType != FileSystemEntityType.notFound &&
        inspection.entityType != FileSystemEntityType.file) {
      return null;
    }
    final relative =
        EvidencePathNormalizer.extractConfinedRelativePath(
          inspection.resolvedFilePath ?? inspection.canonicalFilePath,
          evidenceDirectoryPath: inspection.resolvedEvidenceDir,
        ) ??
        EvidencePathNormalizer.extractConfinedRelativePath(
          inspection.canonicalFilePath,
          evidenceDirectoryPath: inspection.canonicalEvidenceDir,
        );
    if (relative == null || relative.isEmpty) {
      return null;
    }
    return EvidencePathIdentity(
      confinedRelativePath: relative,
      canonicalAbsolutePath: EvidencePathNormalizer.canonicalizeLexicalPath(
        inspection.canonicalFilePath,
      ),
      resolvedAbsolutePath: inspection.resolvedFilePath == null
          ? null
          : EvidencePathNormalizer.canonicalizeLexicalPath(
              inspection.resolvedFilePath!,
            ),
    );
  }

  @override
  Future<String?> resolveManagedEvidenceDirectoryPath() async {
    final dir = await _getEvidenceDirectory();
    return p.canonicalize(dir.path);
  }

  @override
  Future<ConfinedEvidenceExportRead> readConfinedEvidenceForExport(
    String filePath,
  ) async {
    final redactedName = redactStoragePath(filePath);
    try {
      final inspection = await _inspectConfinedPath(filePath);
      if (!inspection.inBounds || inspection.isSymlinkEscape) {
        return ConfinedEvidenceExportRead.failure(
          status: ConfinedEvidenceExportReadStatus.outOfBoundsOrSymlink,
          redactedFileName: redactedName,
          reason: inspection.errorReason ?? 'Evidence path rejected due to directory confinement or symlink policy.',
        );
      }
      if (inspection.entityType == FileSystemEntityType.notFound) {
        return ConfinedEvidenceExportRead.failure(
          status: ConfinedEvidenceExportReadStatus.missingOnDisk,
          redactedFileName: redactedName,
          reason: 'Evidence file is missing on disk.',
        );
      }
      if (inspection.entityType != FileSystemEntityType.file ||
          inspection.resolvedFilePath == null) {
        return ConfinedEvidenceExportRead.failure(
          status: ConfinedEvidenceExportReadStatus.outOfBoundsOrSymlink,
          redactedFileName: redactedName,
          reason:
              inspection.errorReason ??
              'Evidence target is not a regular file.',
        );
      }

      final file = File(inspection.resolvedFilePath!);
      final length = file.lengthSync();
      if (length <= 0 || length > AssessmentEvidenceStorage.maxFileSizeBytes) {
        return ConfinedEvidenceExportRead.failure(
          status: ConfinedEvidenceExportReadStatus.oversizedOrEmpty,
          redactedFileName: redactedName,
          reason: 'Evidence file byte length $length is outside (0, 10 MiB].',
        );
      }
      final bytes = file.readAsBytesSync();
      final InspectedEvidenceBytes inspected;
      try {
        inspected = inspectAndValidateEvidenceBytes(bytes);
      } on CanonicalEvidenceValidationException catch (e) {
        return ConfinedEvidenceExportRead.failure(
          status:
              ConfinedEvidenceExportReadStatus.corruptedOrUnsupportedMediaType,
          redactedFileName: redactedName,
          reason: e.message,
        );
      }

      return ConfinedEvidenceExportRead.ok(
        bytes: inspected.bytes,
        mediaType: inspected.mediaType,
        fileExtension: inspected.fileExtension,
        byteLength: inspected.byteLength,
        sha256Checksum: inspected.sha256Checksum,
        redactedFileName: redactedName,
      );
    } on FileSystemException catch (e) {
      return ConfinedEvidenceExportRead.failure(
        status: ConfinedEvidenceExportReadStatus.ioError,
        redactedFileName: redactedName,
        reason: 'I/O error reading confined evidence file: ${e.message}',
      );
    } catch (e) {
      return ConfinedEvidenceExportRead.failure(
        status: ConfinedEvidenceExportReadStatus.ioError,
        redactedFileName: redactedName,
        reason: 'Unexpected error reading confined evidence file: $e',
      );
    }
  }

  Future<int> _countReferencesAcrossPathVariants({
    required LocalDraftStore draftStore,
    required EvidenceGcTicketV1 ticket,
    required String canonicalFilePath,
    required String? resolvedFilePath,
  }) async {
    final variants = <String>{
      canonicalFilePath,
      ticket.canonicalAbsolutePath,
      ?resolvedFilePath,
      ?ticket.resolvedAbsolutePath,
    };
    var maxCount = 0;
    for (final variant in variants) {
      final count = await draftStore.countDraftReferencesToFile(variant);
      if (count > maxCount) maxCount = count;
    }
    return maxCount;
  }

  @override
  Future<EvidenceGcExecutionResult> executeCommittedGcTicket({
    required String ticketId,
    required LocalMetadataStore metadataStore,
    required LocalDraftStore draftStore,
    EvidenceGcLedgerPolicy ledgerPolicy = const EvidenceGcLedgerPolicy(),
    String? expectedSourceFamilyId,
    String? expectedActorUserId,
    bool Function()? preUnlinkAuthorizedGuard,
    Future<void> Function(EvidenceGcTicketV1 ticket)? onPreUnlinkForTest,
    Future<void> Function(EvidenceGcTicketV1 ticket)?
    onAfterUnlinkBeforeFinalizeForTest,
    Future<void> Function(String filePath)? unlinkFileOverrideForTest,
  }) async {
    final trimmedTicketId = ticketId.trim();
    if (trimmedTicketId.isEmpty) {
      return EvidenceGcExecutionResult(
        status: EvidenceGcExecutionStatus.rejectedMissingOrInvalidTicket,
        ticketId: ticketId,
        reason: 'Ticket ID cannot be empty.',
      );
    }

    if (_gcRuntimeSession.isDisposed) {
      return EvidenceGcExecutionResult(
        status: EvidenceGcExecutionStatus.preservedConservative,
        ticketId: trimmedTicketId,
        reason: 'GC runtime session has terminated.',
      );
    }

    // Fail-closed safety clause (C1-I13, R44-01, R44-05):
    // Refuse physical unlinking unless universal draft writer fences + integrity
    // validation are active on the target draft store.
    if (!draftStore.isEvidenceGcWriterFenceReady) {
      return EvidenceGcExecutionResult(
        status: EvidenceGcExecutionStatus.preservedConservative,
        ticketId: trimmedTicketId,
        reason: 'Physical GC is disabled because EvidenceWriterIntegrityValidator is not active on draftStore.',
      );
    }

    // Defense-in-depth pre-execution scope check (`R46-02`).
    if (preUnlinkAuthorizedGuard != null && !preUnlinkAuthorizedGuard()) {
      return EvidenceGcExecutionResult(
        status: EvidenceGcExecutionStatus.deferredScopeInvalidated,
        ticketId: trimmedTicketId,
        reason: 'Active authorization/scope guard failed before claiming GC ticket.',
      );
    }

    if (!_inFlightTicketIds.add(trimmedTicketId)) {
      return EvidenceGcExecutionResult(
        status: EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
        ticketId: trimmedTicketId,
        reason: 'Ticket is already being executed in-process.',
      );
    }

    Directory? lockBaseDir;
    String? activeLeaseToken;
    var finalizedOrReverted = false;

    try {
      final baseDir = await _getBaseDirectory();
      lockBaseDir = baseDir;

      // -----------------------------------------------------------------------
      // L2: Load & validate SQLite ticket, check scope, confinement, 0 refs,
      //     guaranteed durable retirement capacity, and durable ownership /
      //     post-crash recovery proof (`R46-01`, `R46-02`), then CAS claim.
      // -----------------------------------------------------------------------
      EvidenceGcTicketV1? claimedTicket;
      String? targetDiskPath;
      String? targetCanonicalPath;
      String? targetResolvedPath;
      var wasAlreadyAbsent = false;
      var sawPendingOnInitialRead = false;

      for (var claimAttempt = 0; claimAttempt < 8; claimAttempt++) {
        if (preUnlinkAuthorizedGuard != null && !preUnlinkAuthorizedGuard()) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.deferredScopeInvalidated,
            ticketId: trimmedTicketId,
            reason: 'Active authorization/scope guard invalidated before SQLite claim.',
          );
        }

        final rawPending = await metadataStore.readMetadata(
          EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        );
        final rawRetired = await metadataStore.readMetadata(
          EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        );
        final PendingEvidenceGcV1 pendingGc;
        final RetiredEvidencePathsV1 retiredLedger;
        try {
          pendingGc = PendingEvidenceGcV1.parseOrEmpty(rawPending);
          retiredLedger = RetiredEvidencePathsV1.parseOrEmpty(rawRetired);
        } on EvidenceGcLedgerCorruptException catch (e) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.rejectedMissingOrInvalidTicket,
            ticketId: trimmedTicketId,
            reason: e.message,
          );
        }

        final ticket = pendingGc.findByTicketId(trimmedTicketId);
        if (ticket == null) {
          if (sawPendingOnInitialRead) {
            return EvidenceGcExecutionResult(
              status:
                  EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
              ticketId: trimmedTicketId,
              reason: 'Ticket was finalized concurrently by another GC worker.',
            );
          }
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.rejectedMissingOrInvalidTicket,
            ticketId: trimmedTicketId,
            reason:
                'No durable EvidenceGcTicketV1 found in pending_evidence_gc_v1 for $trimmedTicketId.',
          );
        }

        // Ticket-level family & actor scope binding (`R46-02`).
        if (expectedSourceFamilyId != null &&
            ticket.sourceFamilyId.trim() != expectedSourceFamilyId.trim()) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.deferredScopeInvalidated,
            ticketId: trimmedTicketId,
            filePath: ticket.canonicalAbsolutePath,
            reason: 'GC ticket belongs to a different family than the active verified scope.',
          );
        }
        if (expectedActorUserId != null &&
            ticket.abandonedByActorUserId.trim() !=
                expectedActorUserId.trim()) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.deferredScopeInvalidated,
            ticketId: trimmedTicketId,
            filePath: ticket.canonicalAbsolutePath,
            reason: 'GC ticket belongs to a different actor than the active verified session.',
          );
        }

        if (claimAttempt == 0 &&
            ticket.status == EvidenceGcTicketStatus.tombstonedPendingUnlink) {
          sawPendingOnInitialRead = true;
        }

        // Verify path confinement and ticket path-identity agreement.
        final evidenceDir = await _getEvidenceDirectory();
        final expectedPathFromRelative = p.join(
          evidenceDir.path,
          ticket.confinedRelativePath,
        );
        final inspection = await _inspectConfinedPath(
          ticket.canonicalAbsolutePath,
        );
        final relInspection = await _inspectConfinedPath(
          expectedPathFromRelative,
        );

        if (!inspection.inBounds ||
            inspection.isSymlinkEscape ||
            !relInspection.inBounds ||
            relInspection.isSymlinkEscape) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.rejectedOutOfBounds,
            ticketId: trimmedTicketId,
            filePath: ticket.canonicalAbsolutePath,
            reason: inspection.errorReason ?? relInspection.errorReason ?? 'GC ticket targets a path outside draft_evidence/ or a symlink.',
          );
        }

        final inspectedRelative =
            EvidencePathNormalizer.extractConfinedRelativePath(
              inspection.resolvedFilePath ?? inspection.canonicalFilePath,
              evidenceDirectoryPath: inspection.resolvedEvidenceDir,
            ) ??
            EvidencePathNormalizer.extractConfinedRelativePath(
              inspection.canonicalFilePath,
              evidenceDirectoryPath: inspection.canonicalEvidenceDir,
            );
        if (inspectedRelative == null ||
            inspectedRelative.toLowerCase() !=
                ticket.confinedRelativePath.toLowerCase()) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.rejectedTicketPathMismatch,
            ticketId: trimmedTicketId,
            filePath: ticket.canonicalAbsolutePath,
            reason: 'Ticket canonicalAbsolutePath does not match confinedRelativePath.',
          );
        }

        if (inspection.entityType != FileSystemEntityType.notFound &&
            inspection.entityType != FileSystemEntityType.file) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.rejectedOutOfBounds,
            ticketId: trimmedTicketId,
            filePath: inspection.canonicalFilePath,
            reason: 'GC target is not a regular file.',
          );
        }

        final refCount = await _countReferencesAcrossPathVariants(
          draftStore: draftStore,
          ticket: ticket,
          canonicalFilePath: inspection.canonicalFilePath,
          resolvedFilePath: inspection.resolvedFilePath,
        );
        if (refCount > 0) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.preservedReferenced,
            ticketId: trimmedTicketId,
            filePath: inspection.canonicalFilePath,
            referenceCount: refCount,
            reason:
                'Preserved because $refCount SQLite draft reference(s) still exist.',
          );
        }

        // Pre-unlink durable retirement capacity guarantee (R44-05):
        // Never unlink unless durable retirement storage is guaranteed.
        // Never drop an active ticket when capacity is exhausted.
        final capacityGuaranteed =
            EvidenceGcCapacityEvaluator.canGuaranteeRetirementForTicket(
              retired: retiredLedger,
              active: pendingGc,
              ticket: ticket,
              policy: ledgerPolicy,
            );
        if (!capacityGuaranteed) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.deferredCapacityBlocked,
            ticketId: trimmedTicketId,
            filePath: inspection.canonicalFilePath,
            reason: 'Retired-path ledger is at capacity; physical unlink deferred and active ticket retained blocking.',
          );
        }

        final nowUtc = _clock().toUtc();
        String? recoveredDeadBootId;

        if (ticket.status == EvidenceGcTicketStatus.unlinkingInProgress) {
          // R46-01: NEVER treat `unlinking_in_progress` alone as proof that the
          // previous worker has died. Require verifiable durable ownership AND
          // positive proof of post-crash death or non-live expired lease.
          if (!ticket.hasCompleteClaimOwnership) {
            return EvidenceGcExecutionResult(
              status: EvidenceGcExecutionStatus.preservedConservative,
              ticketId: trimmedTicketId,
              filePath: inspection.canonicalFilePath,
              reason: 'In-progress GC ticket lacks verifiable durable ownership metadata; preserving file and active ticket conservatively.',
            );
          }

          if (sawPendingOnInitialRead) {
            return EvidenceGcExecutionResult(
              status:
                  EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
              ticketId: trimmedTicketId,
              filePath: inspection.canonicalFilePath,
              reason: 'Ticket was claimed concurrently by another GC worker.',
            );
          }

          final ownerBootId = ticket.claimProcessBootId!;
          final ownerLeaseToken = ticket.claimLeaseToken!;
          final ownerExpiresAtUtc = ticket.claimExpiresAtUtc!;

          if (_gcRuntimeSession.isClaimOrBootLiveInProcess(
            ownerBootId: ownerBootId,
            ownerLeaseToken: ownerLeaseToken,
          )) {
            return EvidenceGcExecutionResult(
              status:
                  EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
              ticketId: trimmedTicketId,
              filePath: inspection.canonicalFilePath,
              reason:
                  'Ticket is actively owned by a live in-process GC worker.',
            );
          }

          final probe = _gcRuntimeSession.probeDeadBootProcess(
            ownerBootId: ownerBootId,
            baseDir: baseDir,
          );
          if (probe == GcDeadBootProbeResult.liveInProcess ||
              probe == GcDeadBootProbeResult.liveExternalProcessLockHeld) {
            return EvidenceGcExecutionResult(
              status:
                  EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
              ticketId: trimmedTicketId,
              filePath: inspection.canonicalFilePath,
              reason:
                  'Ticket owner process still holds its exclusive boot lock.',
            );
          }

          final confirmedDeadByProcessRestart =
              ownerBootId != _gcRuntimeSession.bootId &&
              probe == GcDeadBootProbeResult.confirmedDeadViaUnlockedLockfile;
          final confirmedStaleByLeaseExpiry =
              !nowUtc.isBefore(ownerExpiresAtUtc) &&
              (probe ==
                      GcDeadBootProbeResult.confirmedDeadViaUnlockedLockfile ||
                  probe == GcDeadBootProbeResult.noLockfileFound);

          if (!confirmedDeadByProcessRestart && !confirmedStaleByLeaseExpiry) {
            return EvidenceGcExecutionResult(
              status:
                  EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
              ticketId: trimmedTicketId,
              filePath: inspection.canonicalFilePath,
              reason: 'Cannot establish that prior GC owner has terminated and claim lease has not expired; preserving conservatively.',
            );
          }

          if (probe == GcDeadBootProbeResult.confirmedDeadViaUnlockedLockfile) {
            recoveredDeadBootId = ownerBootId;
          }
        }

        // Acquire exclusive boot lock & live-claim registration BEFORE writing
        // `unlinking_in_progress` to SQLite (`R46-01`).
        final candidateLeaseToken = 'gcl_${_suffixGenerator()}';
        final nextFencingEpoch = ticket.claimFencingEpoch + 1;
        final nextExpiresAtUtc = nowUtc.add(claimLeaseDuration);
        _gcRuntimeSession.registerLiveClaim(candidateLeaseToken, baseDir);

        final nextTicket = ticket.copyWith(
          status: EvidenceGcTicketStatus.unlinkingInProgress,
          resolvedAbsolutePath: inspection.resolvedFilePath == null
              ? ticket.resolvedAbsolutePath
              : EvidencePathNormalizer.canonicalizeLexicalPath(
                  inspection.resolvedFilePath!,
                ),
          attemptCount: ticket.attemptCount + 1,
          lastAttemptAtUtc: nowUtc,
          claimOwnerWorkerId: _workerInstanceId,
          claimProcessBootId: _gcRuntimeSession.bootId,
          claimLeaseToken: candidateLeaseToken,
          claimFencingEpoch: nextFencingEpoch,
          claimExpiresAtUtc: nextExpiresAtUtc,
        );
        final nextPending = pendingGc.replaceTicket(nextTicket);
        final bool casCommitted;
        try {
          casCommitted = await metadataStore.compareAndSwapMetadataBatch(
            expectedValues: {
              EvidenceGcMetadataKeys.pendingEvidenceGcV1: rawPending,
              EvidenceGcMetadataKeys.retiredEvidencePathsV1: rawRetired,
            },
            mutations: [
              MetadataMutation.upsert(
                key: EvidenceGcMetadataKeys.pendingEvidenceGcV1,
                value: nextPending.toJsonString(),
                updatedAt: nowUtc,
              ),
            ],
          );
        } catch (_) {
          _gcRuntimeSession.releaseLiveClaim(
            candidateLeaseToken,
            baseDir,
            preserveLockArtifactForCrash: false,
          );
          rethrow;
        }

        if (casCommitted) {
          activeLeaseToken = candidateLeaseToken;
          claimedTicket = nextTicket;
          targetCanonicalPath = inspection.canonicalFilePath;
          targetResolvedPath = inspection.resolvedFilePath;
          targetDiskPath =
              inspection.resolvedFilePath ?? inspection.canonicalFilePath;
          wasAlreadyAbsent =
              inspection.entityType == FileSystemEntityType.notFound;
          if (recoveredDeadBootId != null &&
              !nextPending.tickets.any(
                (t) => t.claimProcessBootId == recoveredDeadBootId,
              )) {
            _gcRuntimeSession.deleteDeadBootLockFileBestEffort(
              ownerBootId: recoveredDeadBootId,
              baseDir: baseDir,
            );
          }
          break;
        }

        _gcRuntimeSession.releaseLiveClaim(
          candidateLeaseToken,
          baseDir,
          preserveLockArtifactForCrash: false,
        );
      }

      if (claimedTicket == null ||
          activeLeaseToken == null ||
          targetDiskPath == null ||
          targetCanonicalPath == null) {
        return EvidenceGcExecutionResult(
          status: EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
          ticketId: trimmedTicketId,
          reason: 'Exceeded CAS retry attempts claiming GC ticket under contention.',
        );
      }

      final myLeaseToken = activeLeaseToken;
      final myFencingEpoch = claimedTicket.claimFencingEpoch;

      // -----------------------------------------------------------------------
      // Test seam after SQLite claim and immediately before physical unlink.
      // -----------------------------------------------------------------------
      if (onPreUnlinkForTest != null) {
        await onPreUnlinkForTest(claimedTicket);
      }

      // Defense-in-depth authorization/scope re-check immediately before
      // destructive unlink (`R46-02`).
      if (preUnlinkAuthorizedGuard != null && !preUnlinkAuthorizedGuard()) {
        await _revertTicketToPendingIfOwned(
          metadataStore: metadataStore,
          ticketId: trimmedTicketId,
          expectedLeaseToken: myLeaseToken,
          expectedFencingEpoch: myFencingEpoch,
        );
        finalizedOrReverted = true;
        return EvidenceGcExecutionResult(
          status: EvidenceGcExecutionStatus.deferredScopeInvalidated,
          ticketId: trimmedTicketId,
          filePath: targetCanonicalPath,
          reason: 'Authorization/scope invalidated immediately before physical unlink; ticket reverted and file preserved.',
        );
      }

      // Pre-unlink SQLite fencing re-verification (`R46-01`): prove this worker
      // STILL owns the monotonic fencing epoch & unexpired lease before unlink!
      final fenceStillOwned = await _verifyOwnClaimFenceInSqlite(
        metadataStore: metadataStore,
        ticketId: trimmedTicketId,
        expectedLeaseToken: myLeaseToken,
        expectedFencingEpoch: myFencingEpoch,
        nowUtc: _clock().toUtc(),
      );
      if (!fenceStillOwned) {
        finalizedOrReverted = true;
        return EvidenceGcExecutionResult(
          status: EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
          ticketId: trimmedTicketId,
          filePath: targetCanonicalPath,
          reason: 'GC claim lease expired or was superseded by a higher fencing epoch before physical unlink.',
        );
      }

      // Defense-in-depth reference re-check before physical unlink.
      final preUnlinkRefs = await _countReferencesAcrossPathVariants(
        draftStore: draftStore,
        ticket: claimedTicket,
        canonicalFilePath: targetCanonicalPath,
        resolvedFilePath: targetResolvedPath,
      );
      if (preUnlinkRefs > 0) {
        await _revertTicketToPendingIfOwned(
          metadataStore: metadataStore,
          ticketId: trimmedTicketId,
          expectedLeaseToken: myLeaseToken,
          expectedFencingEpoch: myFencingEpoch,
        );
        finalizedOrReverted = true;
        return EvidenceGcExecutionResult(
          status: EvidenceGcExecutionStatus.preservedReferenced,
          ticketId: trimmedTicketId,
          filePath: targetCanonicalPath,
          referenceCount: preUnlinkRefs,
          reason:
              'Preserved because $preUnlinkRefs draft reference(s) detected immediately before unlink.',
        );
      }

      // Final synchronous authorization/scope barrier (`R46-03`): re-evaluate
      // `preUnlinkAuthorizedGuard` AFTER `_verifyOwnClaimFenceInSqlite()` and
      // `_countReferencesAcrossPathVariants()` with ZERO intervening `await`
      // before physical disk unlink.
      if (preUnlinkAuthorizedGuard != null && !preUnlinkAuthorizedGuard()) {
        await _revertTicketToPendingIfOwned(
          metadataStore: metadataStore,
          ticketId: trimmedTicketId,
          expectedLeaseToken: myLeaseToken,
          expectedFencingEpoch: myFencingEpoch,
        );
        finalizedOrReverted = true;
        return EvidenceGcExecutionResult(
          status: EvidenceGcExecutionStatus.deferredScopeInvalidated,
          ticketId: trimmedTicketId,
          filePath: targetCanonicalPath,
          reason: 'Authorization/scope invalidated during async pre-unlink checks immediately before physical unlink; ticket reverted and file preserved.',
        );
      }

      // -----------------------------------------------------------------------
      // Physical disk unlink (`T_unlink`).
      // -----------------------------------------------------------------------
      if (!wasAlreadyAbsent) {
        try {
          if (unlinkFileOverrideForTest != null) {
            await unlinkFileOverrideForTest(targetDiskPath);
          } else {
            File(targetDiskPath).deleteSync();
          }
        } on PathNotFoundException {
          wasAlreadyAbsent = true;
        } catch (e) {
          await _revertTicketToPendingIfOwned(
            metadataStore: metadataStore,
            ticketId: trimmedTicketId,
            expectedLeaseToken: myLeaseToken,
            expectedFencingEpoch: myFencingEpoch,
          );
          finalizedOrReverted = true;
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.deletionFailed,
            ticketId: trimmedTicketId,
            filePath: targetCanonicalPath,
            reason: 'Physical unlink failed; ticket reverted to pending: $e',
          );
        }
      }

      // -----------------------------------------------------------------------
      // Test seam between physical unlink and L3 atomic finalization/retirement.
      // -----------------------------------------------------------------------
      if (onAfterUnlinkBeforeFinalizeForTest != null) {
        await onAfterUnlinkBeforeFinalizeForTest(claimedTicket);
      }

      // -----------------------------------------------------------------------
      // L3 (`T_finalize`): Atomic single-transaction SQLite CAS removing the
      //     active ticket from `pending_evidence_gc_v1` AND appending the
      //     permanent identity into `retired_evidence_paths_v1`.
      //     Never drops the active ticket if retirement cannot be persisted.
      // -----------------------------------------------------------------------
      for (var finAttempt = 0; finAttempt < 8; finAttempt++) {
        final rawPending = await metadataStore.readMetadata(
          EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        );
        final rawRetired = await metadataStore.readMetadata(
          EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        );
        final latestPending = PendingEvidenceGcV1.parseOrEmpty(rawPending);
        final latestRetired = RetiredEvidencePathsV1.parseOrEmpty(rawRetired);

        final currentTicket = latestPending.findByTicketId(trimmedTicketId);
        if (currentTicket == null) {
          finalizedOrReverted = true;
          final alreadyRetired = latestRetired.matchesIdentity(
            claimedTicket.pathIdentity,
          );
          return EvidenceGcExecutionResult(
            status: wasAlreadyAbsent
                ? EvidenceGcExecutionStatus.alreadyAbsent
                : EvidenceGcExecutionStatus.deleted,
            ticketId: trimmedTicketId,
            filePath: targetCanonicalPath,
            retired: alreadyRetired,
          );
        }

        // Fencing check at L3: never mutate or finalize a ticket superseded by
        // a higher fencing epoch (`R46-01`).
        if (currentTicket.claimLeaseToken != myLeaseToken ||
            currentTicket.claimFencingEpoch != myFencingEpoch) {
          finalizedOrReverted = true;
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.alreadyClaimedByConcurrentWorker,
            ticketId: trimmedTicketId,
            filePath: targetCanonicalPath,
            reason: 'Ticket ownership was superseded before L3 finalization.',
          );
        }

        final nowUtc = _clock().toUtc();
        final retiredEntry = RetiredEvidencePathEntry(
          confinedRelativePath: currentTicket.confinedRelativePath,
          canonicalAbsolutePath: currentTicket.canonicalAbsolutePath,
          resolvedAbsolutePath: targetResolvedPath == null
              ? currentTicket.resolvedAbsolutePath
              : EvidencePathNormalizer.canonicalizeLexicalPath(
                  targetResolvedPath,
                ),
          retiredAtUtc: nowUtc,
          sourceTicketId: currentTicket.ticketId,
          sourceDraftId: currentTicket.sourceDraftId,
        );

        // Final non-evicting capacity safety gate: NEVER evict historical
        // retired entries and NEVER drop the active ticket if capacity is full.
        if (!EvidenceGcCapacityEvaluator.canAppendRetiredEntry(
          retired: latestRetired,
          entry: retiredEntry,
          policy: ledgerPolicy,
        )) {
          return EvidenceGcExecutionResult(
            status: EvidenceGcExecutionStatus.deferredCapacityBlocked,
            ticketId: trimmedTicketId,
            filePath: targetCanonicalPath,
            retired: false,
            reason: 'Cannot append retired identity without exceeding ledger capacity; active ticket retained blocking.',
          );
        }

        final nextPending = latestPending.removeTicket(trimmedTicketId);
        final nextRetired = latestRetired.appendIfAbsent(retiredEntry);
        final finalized = await metadataStore.compareAndSwapMetadataBatch(
          expectedValues: {
            EvidenceGcMetadataKeys.pendingEvidenceGcV1: rawPending,
            EvidenceGcMetadataKeys.retiredEvidencePathsV1: rawRetired,
          },
          mutations: [
            MetadataMutation.upsert(
              key: EvidenceGcMetadataKeys.pendingEvidenceGcV1,
              value: nextPending.toJsonString(),
              updatedAt: nowUtc,
            ),
            MetadataMutation.upsert(
              key: EvidenceGcMetadataKeys.retiredEvidencePathsV1,
              value: nextRetired.toJsonString(),
              updatedAt: nowUtc,
            ),
          ],
        );

        if (finalized) {
          finalizedOrReverted = true;
          return EvidenceGcExecutionResult(
            status: wasAlreadyAbsent
                ? EvidenceGcExecutionStatus.alreadyAbsent
                : EvidenceGcExecutionStatus.deleted,
            ticketId: trimmedTicketId,
            filePath: targetCanonicalPath,
            retired: true,
          );
        }
      }

      return EvidenceGcExecutionResult(
        status: EvidenceGcExecutionStatus.deletionFailed,
        ticketId: trimmedTicketId,
        filePath: targetCanonicalPath,
        retired: false,
        reason: 'Failed finalizing GC ticket after contention; active ticket retained blocking.',
      );
    } catch (e) {
      return EvidenceGcExecutionResult(
        status: EvidenceGcExecutionStatus.deletionFailed,
        ticketId: trimmedTicketId,
        reason: 'Unexpected error in executeCommittedGcTicket: $e',
      );
    } finally {
      if (activeLeaseToken != null && lockBaseDir != null) {
        _gcRuntimeSession.releaseLiveClaim(
          activeLeaseToken,
          lockBaseDir,
          preserveLockArtifactForCrash: !finalizedOrReverted,
        );
      }
      _inFlightTicketIds.remove(trimmedTicketId);
    }
  }

  Future<bool> _verifyOwnClaimFenceInSqlite({
    required LocalMetadataStore metadataStore,
    required String ticketId,
    required String expectedLeaseToken,
    required int expectedFencingEpoch,
    required DateTime nowUtc,
  }) async {
    final rawPending = await metadataStore.readMetadata(
      EvidenceGcMetadataKeys.pendingEvidenceGcV1,
    );
    final pendingGc = PendingEvidenceGcV1.parseOrEmpty(rawPending);
    final current = pendingGc.findByTicketId(ticketId);
    if (current == null ||
        current.status != EvidenceGcTicketStatus.unlinkingInProgress ||
        current.claimOwnerWorkerId != _workerInstanceId ||
        current.claimProcessBootId != _gcRuntimeSession.bootId ||
        current.claimLeaseToken != expectedLeaseToken ||
        current.claimFencingEpoch != expectedFencingEpoch ||
        current.claimExpiresAtUtc == null) {
      return false;
    }
    return nowUtc.isBefore(current.claimExpiresAtUtc!);
  }

  Future<void> _revertTicketToPendingIfOwned({
    required LocalMetadataStore metadataStore,
    required String ticketId,
    required String expectedLeaseToken,
    required int expectedFencingEpoch,
  }) async {
    try {
      for (var attempt = 0; attempt < 4; attempt++) {
        final rawPending = await metadataStore.readMetadata(
          EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        );
        final pendingGc = PendingEvidenceGcV1.parseOrEmpty(rawPending);
        final current = pendingGc.findByTicketId(ticketId);
        if (current == null ||
            current.status != EvidenceGcTicketStatus.unlinkingInProgress ||
            current.claimLeaseToken != expectedLeaseToken ||
            current.claimFencingEpoch != expectedFencingEpoch) {
          return;
        }
        final reverted = pendingGc.replaceTicket(
          current.copyWith(
            status: EvidenceGcTicketStatus.tombstonedPendingUnlink,
            clearClaimOwnership: true,
          ),
        );
        final committed = await metadataStore.compareAndSwapMetadataBatch(
          expectedValues: {
            EvidenceGcMetadataKeys.pendingEvidenceGcV1: rawPending,
          },
          mutations: [
            MetadataMutation.upsert(
              key: EvidenceGcMetadataKeys.pendingEvidenceGcV1,
              value: reverted.toJsonString(),
              updatedAt: _clock().toUtc(),
            ),
          ],
        );
        if (committed) return;
      }
    } catch (_) {
      // Leave ticket durable in pending_evidence_gc_v1 (fail closed).
    }
  }
}

/// Production disk-backed [EvidenceWriterIntegrityValidator] bound to a
/// [DefaultLocalEvidenceFileStore] (`C1-I13`, `R44-05`).
final class FileBackedEvidenceWriterIntegrityValidator
    implements EvidenceWriterIntegrityValidator {
  FileBackedEvidenceWriterIntegrityValidator({required this.fileStore});

  final DefaultLocalEvidenceFileStore fileStore;

  @override
  Future<EvidencePathIdentity?> inspectManagedPathForGc(String filePath) {
    return fileStore.inspectManagedPathForGc(filePath);
  }

  @override
  Future<EvidenceWriterValidationResult> validateDraftEvidenceForWrite(
    LocalAssessmentDraft draft,
  ) async {
    EvidencePathIdentity? originalId;
    EvidencePathIdentity? canonicalId;

    final rawOriginal = draft.localPhotoPath?.trim();
    if (rawOriginal != null && rawOriginal.isNotEmpty) {
      final origValidation = await _validateSingleFile(
        rawPath: rawOriginal,
        expectedSha256: null,
      );
      if (!origValidation.isValid) {
        return origValidation;
      }
      originalId = origValidation.originalIdentity;
    }

    final rawCanonical = draft.localCompressedPhotoPath?.trim();
    if (rawCanonical != null && rawCanonical.isNotEmpty) {
      if (!isValidSha256Hex(draft.sha256Checksum)) {
        return const EvidenceWriterValidationResult.invalid(
          failureCode: LocalEvidenceReferenceInvalidCode.evidenceSha256Mismatch,
          reason: 'Canonical snapshot path requires a valid 64-character lowercase SHA-256 checksum.',
        );
      }
      final canonValidation = await _validateSingleFile(
        rawPath: rawCanonical,
        expectedSha256: draft.sha256Checksum,
      );
      if (!canonValidation.isValid) {
        return canonValidation;
      }
      canonicalId = canonValidation.originalIdentity;
    }

    return EvidenceWriterValidationResult.valid(
      originalIdentity: originalId,
      canonicalIdentity: canonicalId,
    );
  }

  Future<EvidenceWriterValidationResult> _validateSingleFile({
    required String rawPath,
    required String? expectedSha256,
  }) async {
    final inspection = await fileStore._inspectConfinedPath(rawPath);
    if (!inspection.inBounds || inspection.isSymlinkEscape) {
      return EvidenceWriterValidationResult.invalid(
        failureCode:
            LocalEvidenceReferenceInvalidCode.evidencePathOutOfBoundsOrSymlink,
        reason: inspection.errorReason ?? 'Evidence path rejected due to directory confinement or symlink policy.',
      );
    }
    if (inspection.entityType == FileSystemEntityType.notFound) {
      return const EvidenceWriterValidationResult.invalid(
        failureCode:
            LocalEvidenceReferenceInvalidCode.evidenceFileMissingOnDisk,
        reason: 'Referenced evidence file does not exist on disk.',
      );
    }
    if (inspection.entityType != FileSystemEntityType.file ||
        inspection.resolvedFilePath == null) {
      return EvidenceWriterValidationResult.invalid(
        failureCode:
            LocalEvidenceReferenceInvalidCode.evidencePathOutOfBoundsOrSymlink,
        reason:
            inspection.errorReason ??
            'Referenced evidence target is not a regular file.',
      );
    }

    final file = File(inspection.resolvedFilePath!);
    final List<int> bytes;
    try {
      final length = file.lengthSync();
      if (length <= 0 || length > AssessmentEvidenceStorage.maxFileSizeBytes) {
        return EvidenceWriterValidationResult.invalid(
          failureCode: LocalEvidenceReferenceInvalidCode.evidenceFileCorrupted,
          reason: 'Evidence file byte length $length is outside (0, 10 MiB].',
        );
      }
      bytes = file.readAsBytesSync();
    } on FileSystemException catch (e) {
      return EvidenceWriterValidationResult.invalid(
        failureCode: LocalEvidenceReferenceInvalidCode.evidenceFileCorrupted,
        reason: 'Unable to read referenced evidence file: ${e.message}',
      );
    }

    final InspectedEvidenceBytes inspected;
    try {
      inspected = inspectAndValidateEvidenceBytes(bytes);
    } on CanonicalEvidenceValidationException catch (e) {
      return EvidenceWriterValidationResult.invalid(
        failureCode: LocalEvidenceReferenceInvalidCode.evidenceFileCorrupted,
        reason: e.message,
      );
    }

    if (expectedSha256 != null && inspected.sha256Checksum != expectedSha256) {
      return const EvidenceWriterValidationResult.invalid(
        failureCode: LocalEvidenceReferenceInvalidCode.evidenceSha256Mismatch,
        reason: 'On-disk canonical evidence bytes do not match draft.sha256Checksum.',
      );
    }

    final identity = await fileStore.inspectManagedPathForGc(rawPath);
    if (identity == null) {
      return const EvidenceWriterValidationResult.invalid(
        failureCode:
            LocalEvidenceReferenceInvalidCode.evidencePathOutOfBoundsOrSymlink,
        reason: 'Evidence path could not be confined inside draft_evidence/.',
      );
    }
    return EvidenceWriterValidationResult.valid(originalIdentity: identity);
  }
}
