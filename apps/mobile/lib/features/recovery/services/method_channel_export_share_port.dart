import 'dart:io';

import 'package:flutter/services.dart';
import 'package:learnward_application/learnward_application.dart';

/// Production `MethodChannel` implementation of [ExportSharePort] bridging to
/// LearnWard's narrowly scoped Android `FileProvider` and iOS
/// `UIActivityViewController` native handlers (`docs/27 §5.2, §6.5, §8.4`,
/// `Q3`, `C1-I19`, `C1-32`, `R44-03`).
///
/// - On Android/iOS, delegates directly to
///   `MethodChannel('com.learnward.app/recovery_export_share')`.
/// - On non-mobile desktop host platforms (or when platform plugin is absent),
///   `shareExportFile` truthfully returns [ExportShareStatus.unsupported].
/// - On supported mobile platforms, [revokeActiveGrantsAndPurge] propagates
///   channel errors/timeouts so [ExportCacheManager] truthfully classifies the
///   purge outcome as `localCacheCleanShareRevokeDegraded` rather than masking
///   failed native grant revocation as `verifiedClean`.
final class MethodChannelExportSharePort implements ExportSharePort {
  MethodChannelExportSharePort({
    MethodChannel? channel,
    bool Function()? isSupportedPlatform,
  }) : _channel = channel ?? const MethodChannel(channelName),
       _isSupportedPlatform =
           isSupportedPlatform ?? (() => Platform.isAndroid || Platform.isIOS);

  static const String channelName = 'com.learnward.app/recovery_export_share';
  static const String methodShareExportFile = 'shareExportFile';
  static const String methodRevokeActiveGrantsAndPurge =
      'revokeActiveGrantsAndPurge';

  static const Set<String> _allowedMimeTypes = {
    'application/zip',
    'application/json',
  };

  final MethodChannel _channel;
  final bool Function() _isSupportedPlatform;

  @override
  Future<ExportShareResult> shareExportFile({
    required String filePath,
    required String mimeType,
    required String subject,
    ExportShareOriginRect? sharePositionOrigin,
  }) async {
    if (!_isSupportedPlatform()) {
      return const ExportShareResult(
        status: ExportShareStatus.unsupported,
        reason:
            'Native export share sheet is only available on Android and iOS.',
      );
    }

    final trimmedPath = filePath.trim();
    final trimmedMime = mimeType.trim();
    if (trimmedPath.isEmpty || !_allowedMimeTypes.contains(trimmedMime)) {
      return const ExportShareResult(
        status: ExportShareStatus.failed,
        reason: 'Invalid export file path or MIME type.',
      );
    }

    final args = <String, Object>{
      'filePath': trimmedPath,
      'mimeType': trimmedMime,
      'subject': subject.trim().isEmpty ? 'LearnWard Export' : subject.trim(),
      if (sharePositionOrigin != null && sharePositionOrigin.isValidNonZero)
        'sharePositionOrigin': sharePositionOrigin.toChannelMap(),
    };

    try {
      final response = await _channel.invokeMapMethod<String, dynamic>(
        methodShareExportFile,
        args,
      );
      final rawStatus = (response?['status'] as String?)?.trim();
      final rawReason = (response?['reason'] as String?)?.trim();
      return switch (rawStatus) {
        'shared' => ExportShareResult(
          status: ExportShareStatus.shared,
          reason: rawReason,
        ),
        'dismissed' => ExportShareResult(
          status: ExportShareStatus.dismissed,
          reason: rawReason,
        ),
        'blocked_scope_invalidated' => ExportShareResult(
          status: ExportShareStatus.blockedScopeInvalidated,
          reason:
              rawReason ?? 'Scope invalidated before or during export sharing.',
        ),
        'unsupported' => ExportShareResult(
          status: ExportShareStatus.unsupported,
          reason:
              rawReason ?? 'No compatible share target available on device.',
        ),
        _ => ExportShareResult(
          status: ExportShareStatus.failed,
          reason: rawReason ?? 'Platform share sheet returned an error.',
        ),
      };
    } on MissingPluginException {
      return const ExportShareResult(
        status: ExportShareStatus.unsupported,
        reason: 'Native recovery export share channel is not registered.',
      );
    } on PlatformException catch (e) {
      if (e.code == 'SCOPE_INVALIDATED' ||
          e.code == 'BLOCKED_SCOPE_INVALIDATED') {
        return ExportShareResult(
          status: ExportShareStatus.blockedScopeInvalidated,
          reason: e.message ?? 'Scope invalidated during export share.',
        );
      }
      return ExportShareResult(
        status: ExportShareStatus.failed,
        reason: e.message ?? 'Native share failed (${e.code}).',
      );
    }
  }

  @override
  Future<void> revokeActiveGrantsAndPurge() async {
    if (!_isSupportedPlatform()) {
      return;
    }
    final response = await _channel.invokeMethod<dynamic>(
      methodRevokeActiveGrantsAndPurge,
    );
    if (response is! Map) {
      throw PlatformException(
        code: 'REVOKE_INVALID_RESPONSE',
        message: 'Native share grant revocation returned null or malformed acknowledgement.',
      );
    }
    final okValue = response['ok'];
    if (okValue is! bool || !okValue) {
      final rawReason = response['reason'];
      final reason = rawReason is String && rawReason.trim().isNotEmpty
          ? rawReason.trim()
          : (okValue == false
                ? 'Native share grant revocation reported failure.'
                : 'Native share grant revocation returned missing or non-boolean ok acknowledgement.');
      throw PlatformException(
        code: okValue == false ? 'REVOKE_FAILED' : 'REVOKE_INVALID_RESPONSE',
        message: reason,
      );
    }
  }
}
