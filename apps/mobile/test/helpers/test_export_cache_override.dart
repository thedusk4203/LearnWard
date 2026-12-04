import 'dart:io';

import 'package:flutter_riverpod/misc.dart';
import 'package:learnward/app/bootstrap/app_providers.dart';
import 'package:learnward/features/recovery/services/export_cache_manager.dart';
import 'package:learnward_application/learnward_application.dart';

/// Creates an explicit test override for [exportCacheManagerProvider] backed by
/// an isolated temporary directory that is deleted when the container/scope is
/// disposed (`R47-01` #10 — avoids silent `FLUTTER_TEST` purge bypasses).
Override createTestExportCacheManagerOverride({
  ExportSharePort sharePort = const NoopExportSharePort(),
}) {
  return exportCacheManagerProvider.overrideWith((ref) {
    final tempDir = Directory.systemTemp.createTempSync(
      'learnward_test_export_cache_',
    );
    ref.onDispose(() {
      try {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      } catch (_) {}
    });
    return ExportCacheManager(
      baseCacheDirectory: tempDir,
      sharePort: sharePort,
    );
  });
}
