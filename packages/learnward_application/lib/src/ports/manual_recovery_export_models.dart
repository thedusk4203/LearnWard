import 'export_share_port.dart';

/// Hard resource ceilings enforced by `ZipStoreBundleWriter` and
/// `UnsyncedWorkExportService` (`docs/27 §5.2`, `C1-I20`, `R44-04`).
final class ExportBundleLimits {
  const ExportBundleLimits({
    this.maxEvidenceEntryBytes = defaultMaxEvidenceEntryBytes,
    this.maxJsonEntryBytes = defaultMaxJsonEntryBytes,
    this.maxEntryCount = defaultMaxEntryCount,
    this.maxTotalBundleBytes = defaultMaxTotalBundleBytes,
    this.chunkSizeBytes = defaultChunkSizeBytes,
  }) : assert(maxEvidenceEntryBytes > 0),
       assert(maxJsonEntryBytes > 0),
       assert(maxEntryCount > 0),
       assert(maxTotalBundleBytes > 0),
       assert(chunkSizeBytes > 0);

  static const int defaultMaxEvidenceEntryBytes = 10 * 1024 * 1024; // 10 MiB
  static const int defaultMaxJsonEntryBytes = 5 * 1024 * 1024; // 5 MiB
  static const int defaultMaxEntryCount = 500;
  static const int defaultMaxTotalBundleBytes = 100 * 1024 * 1024; // 100 MiB
  static const int defaultChunkSizeBytes = 64 * 1024; // 64 KiB

  final int maxEvidenceEntryBytes;
  final int maxJsonEntryBytes;
  final int maxEntryCount;
  final int maxTotalBundleBytes;
  final int chunkSizeBytes;
}

/// Limit violation category reported by [ExportBundleLimitExceededException].
enum ExportBundleLimitKind {
  evidenceEntryBytes,
  jsonEntryBytes,
  entryCount,
  totalBundleBytes,
}

/// Thrown fail-closed whenever a streaming export archive exceeds configured
/// resource ceilings (`C1-I20`, `C1-35`, `R44-04`).
final class ExportBundleLimitExceededException implements Exception {
  const ExportBundleLimitExceededException({
    required this.limitKind,
    required this.actualValue,
    required this.maxAllowed,
    required this.message,
    this.entryPath,
  });

  final ExportBundleLimitKind limitKind;
  final int actualValue;
  final int maxAllowed;
  final String message;
  final String? entryPath;

  @override
  String toString() =>
      'ExportBundleLimitExceededException($limitKind: actual=$actualValue, max=$maxAllowed, entry=$entryPath): $message';
}

/// Thrown fail-closed when a ZIP archive entry path fails strict ZIP-slip,
/// ASCII, length, or case-insensitive uniqueness validation (`C1-I20`, `C1-34`).
final class ZipPathValidationException implements Exception {
  const ZipPathValidationException({
    required this.entryPath,
    required this.reason,
  });

  final String entryPath;
  final String reason;

  @override
  String toString() => 'ZipPathValidationException("$entryPath"): $reason';
}

/// Contract-defined evidence integrity statuses recorded in `manifest.json`
/// (`docs/27 §4.3, §5.2`, `C1-I06`, `C1-11`–`C1-13`).
enum EvidenceExportIntegrityStatus {
  includedVerified('included_verified'),
  includedUnverifiedOriginal('included_unverified_original'),
  missingOnDisk('missing_on_disk'),
  corruptedChecksumMismatch('corrupted_checksum_mismatch'),
  rejectedOutOfBounds('rejected_out_of_bounds'),
  oversizedOrEmpty('oversized_or_empty'),
  ioError('io_error');

  const EvidenceExportIntegrityStatus(this.wireValue);
  final String wireValue;

  bool get isIncludedInArchive =>
      this == EvidenceExportIntegrityStatus.includedVerified ||
      this == EvidenceExportIntegrityStatus.includedUnverifiedOriginal;

  bool get isWarning => !isIncludedInArchive;
}

/// Manifest record describing a single canonical or original evidence file
/// referenced by an exported draft.
final class ExportManifestEvidenceEntry {
  const ExportManifestEvidenceEntry({
    required this.localDraftId,
    required this.evidenceKind,
    required this.integrityStatus,
    this.archivePath,
    this.mediaType,
    this.byteLength,
    this.recordedSha256,
    this.actualSha256,
    this.redactedFileName,
    this.warning,
  });

  /// Original `localDraftId` stored exclusively in JSON metadata (never in ZIP paths).
  final String localDraftId;

  /// `'canonical'` or `'original'`.
  final String evidenceKind;

  final EvidenceExportIntegrityStatus integrityStatus;

  /// Opaque archive path (`evidence/item_NNNN/canonical.jpg`), or `null` when omitted.
  final String? archivePath;
  final String? mediaType;
  final int? byteLength;
  final String? recordedSha256;
  final String? actualSha256;
  final String? redactedFileName;
  final String? warning;

  Map<String, dynamic> toJson() => {
    'local_draft_id': localDraftId,
    'evidence_kind': evidenceKind,
    'integrity_status': integrityStatus.wireValue,
    'archive_path': archivePath,
    'media_type': mediaType,
    'byte_length': byteLength,
    'recorded_sha256': recordedSha256,
    'actual_sha256': actualSha256,
    'redacted_file_name': redactedFileName,
    'warning': warning,
  };
}

/// High-level export lifecycle outcome (`docs/27 §5.2`, `C1-I08`, `C1-I09`, `C1-I19`).
enum ExportOutcomeStatus {
  ready,
  shared,
  dismissed,
  abortedScopeChanged,
  blockedNotVerifiedParentMode,
  blockedOfflineOrUnverified,
  blockedMembershipRevoked,
  blockedFamilyMismatch,
  blockedRemotePolicyDenied,
  limitExceeded,
  failed,
}

/// Result returned by `UnsyncedWorkExportService.exportUnsyncedWork`.
final class ExportBundleResult {
  const ExportBundleResult({
    required this.status,
    this.exportId,
    this.filePath,
    this.fileName,
    this.mediaType = 'application/zip',
    this.byteLength,
    this.archiveSha256,
    this.draftCount = 0,
    this.commandCount = 0,
    this.includedEvidenceCount = 0,
    this.integrityWarningCount = 0,
    this.evidenceEntries = const [],
    this.shareResult,
    this.reason,
  });

  final ExportOutcomeStatus status;
  final String? exportId;
  final String? filePath;
  final String? fileName;
  final String mediaType;
  final int? byteLength;
  final String? archiveSha256;
  final int draftCount;
  final int commandCount;
  final int includedEvidenceCount;
  final int integrityWarningCount;
  final List<ExportManifestEvidenceEntry> evidenceEntries;
  final ExportShareResult? shareResult;
  final String? reason;

  bool get isPublished =>
      status == ExportOutcomeStatus.ready ||
      status == ExportOutcomeStatus.shared ||
      status == ExportOutcomeStatus.dismissed;

  @override
  String toString() =>
      'ExportBundleResult(status: $status, exportId: $exportId, fileName: $fileName, drafts: $draftCount, cmds: $commandCount, warnings: $integrityWarningCount, reason: $reason)';
}

/// Result returned by `UnsyncedWorkExportService.exportServerFamilyData`.
final class ServerFamilyExportResult {
  const ServerFamilyExportResult({
    required this.status,
    this.exportId,
    this.filePath,
    this.fileName,
    this.mediaType = 'application/json',
    this.byteLength,
    this.fileSha256,
    this.exportVersion,
    this.shareResult,
    this.reason,
  });

  final ExportOutcomeStatus status;
  final String? exportId;
  final String? filePath;
  final String? fileName;
  final String mediaType;
  final int? byteLength;
  final String? fileSha256;
  final int? exportVersion;
  final ExportShareResult? shareResult;
  final String? reason;

  bool get isPublished =>
      status == ExportOutcomeStatus.ready ||
      status == ExportOutcomeStatus.shared ||
      status == ExportOutcomeStatus.dismissed;

  @override
  String toString() =>
      'ServerFamilyExportResult(status: $status, exportId: $exportId, fileName: $fileName, version: $exportVersion, reason: $reason)';
}
