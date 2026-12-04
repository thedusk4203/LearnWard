/// Portable platform share seam for Slice 4C-1 exports (`docs/27 §6.5, §8.4`,
/// `Q3`, `C1-I19`, `R44-03`).
///
/// WP2 defines the portable contract and deterministic test doubles; WP3
/// implements the native Android `FileProvider` / iOS `UIActivityViewController`
/// `MethodChannel('com.learnward.app/recovery_export_share')` adapter.
enum ExportShareStatus {
  shared,
  dismissed,
  blockedScopeInvalidated,
  unsupported,
  failed,
}

/// Outcome of presenting a scoped local export file to the platform share sheet.
final class ExportShareResult {
  const ExportShareResult({
    required this.status,
    this.reason,
    this.externalCopyNotice = 'Copies saved to external apps or cloud storage cannot be revoked by LearnWard after sharing; local cached export files are cleared on sign-out, family switch, or app restart.',
  });

  final ExportShareStatus status;
  final String? reason;
  final String externalCopyNotice;

  bool get isCompleted =>
      status == ExportShareStatus.shared ||
      status == ExportShareStatus.dismissed;

  @override
  String toString() => 'ExportShareResult(status: $status, reason: $reason)';
}

/// Abstract platform share port for `cacheDir/exports/ready/` files (`Q3`).
abstract interface class ExportSharePort {
  /// Shares a verified file strictly located under `cacheDir/exports/ready/`.
  Future<ExportShareResult> shareExportFile({
    required String filePath,
    required String mimeType,
    required String subject,
  });

  /// Immediately revokes any active platform URI grants (Android
  /// `revokeUriPermission`) and dismisses any presented share sheet (iOS
  /// `UIActivityViewController`), then allows cache purge to proceed (`R44-03`).
  Future<void> revokeActiveGrantsAndPurge();
}

/// Default portable WP2 no-op share port used until WP3 attaches the native
/// Android/iOS `MethodChannel` implementation.
final class NoopExportSharePort implements ExportSharePort {
  const NoopExportSharePort();

  @override
  Future<ExportShareResult> shareExportFile({
    required String filePath,
    required String mimeType,
    required String subject,
  }) async {
    return const ExportShareResult(
      status: ExportShareStatus.unsupported,
      reason:
          'Native platform share sheet is pending WP3 MethodChannel wiring.',
    );
  }

  @override
  Future<void> revokeActiveGrantsAndPurge() async {}
}
