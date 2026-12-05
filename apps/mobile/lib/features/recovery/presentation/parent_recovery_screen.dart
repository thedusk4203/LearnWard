import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_design_system/learnward_design_system.dart';

import '../../../app/bootstrap/app_providers.dart';
import '../../../app/bootstrap/cold_start_containment_bootstrap.dart';
import 'manual_abandonment_confirmation_dialog.dart';

/// Containment-safe Parent Recovery & Export Dashboard (`docs/27 §8`,
/// `C1-I01`–`C1-I20`, `Q1`–`Q4`).
///
/// - Mounts and renders ONLY inside positively verified `verifiedParentMode`.
/// - Opening, refreshing, and switching tabs are strictly read-only: ZERO
///   SQLite writes, ZERO file mutations, ZERO mutating RPCs, and ZERO
///   automatic retries.
/// - Immediately dismisses any active confirmation dialog and clears local
///   state whenever scope, family, actor, or containment status changes.
class ParentRecoveryScreen extends ConsumerStatefulWidget {
  const ParentRecoveryScreen({super.key});

  @override
  ConsumerState<ParentRecoveryScreen> createState() =>
      _ParentRecoveryScreenState();
}

class _ParentRecoveryScreenState extends ConsumerState<ParentRecoveryScreen>
    with SingleTickerProviderStateMixin {
  static const String externalCopyDisclosureText =
      'Copies saved to external apps or cloud storage cannot be revoked by '
      'LearnWard after sharing. Local cached export files are cleared on '
      'sign-out, family switch, Child Mode entry, or app restart.';

  late final TabController _tabController;
  final GlobalKey _localExportButtonKey = GlobalKey();
  final GlobalKey _serverExportButtonKey = GlobalKey();

  bool _isLoading = true;
  bool _isExportingLocal = false;
  bool _isExportingServer = false;
  bool _isAbandoning = false;
  bool _isDialogOpen = false;
  String? _loadError;
  _RecoveryStatusBanner? _statusBanner;
  ParentRecoveryDashboardSnapshot? _snapshot;

  int? _boundScopeEpoch;
  String? _boundActorUserId;
  String? _boundFamilyId;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(_onTabChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_loadSnapshot());
      }
    });
  }

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  void _onTabChanged() {
    if (!mounted) return;
    // Strictly read-only tab switch; rebuild to display selected tab items.
    setState(() {});
  }

  bool _isStillAuthorizedScope({
    required int capturedEpoch,
    required String capturedActorUserId,
    required String capturedFamilyId,
  }) {
    if (!mounted) return false;
    final live = ref.read(coldStartContainmentProvider);
    return live.status == ColdStartContainmentStatus.verifiedParentMode &&
        live.sessionScopeEpoch == capturedEpoch &&
        live.actorContext?.userId == capturedActorUserId &&
        live.verifiedFamily?.id.value == capturedFamilyId;
  }

  void _handleContainmentScopeTransition(
    ColdStartContainmentState? previous,
    ColdStartContainmentState next,
  ) {
    final scopeInvalidated =
        next.status != ColdStartContainmentStatus.verifiedParentMode ||
        (_boundScopeEpoch != null &&
            next.sessionScopeEpoch != _boundScopeEpoch) ||
        (_boundActorUserId != null &&
            next.actorContext?.userId != _boundActorUserId) ||
        (_boundFamilyId != null &&
            next.verifiedFamily?.id.value != _boundFamilyId);

    if (!scopeInvalidated) return;

    if (_isDialogOpen && mounted) {
      _isDialogOpen = false;
      Navigator.of(context, rootNavigator: true).maybePop();
    }

    if (mounted) {
      setState(() {
        _snapshot = null;
        _statusBanner = null;
        _loadError = null;
        _isLoading = false;
        _isExportingLocal = false;
        _isExportingServer = false;
        _isAbandoning = false;
      });
    }
  }

  Future<void> _announce(String message) async {
    if (!mounted) return;
    try {
      await SemanticsService.sendAnnouncement(
        View.of(context),
        message,
        Directionality.of(context),
      );
    } catch (_) {
      // Non-fatal in headless tests where accessibility channel is unbound.
    }
  }

  ExportShareOriginRect? _captureOriginRect(GlobalKey? key) {
    return _captureOriginRectFromContext(key?.currentContext);
  }

  ExportShareOriginRect? _captureOriginRectFromContext(BuildContext? ctx) {
    final renderObject = ctx?.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return null;
    }
    final offset = renderObject.localToGlobal(Offset.zero);
    final size = renderObject.size;
    final rect = ExportShareOriginRect(
      left: offset.dx,
      top: offset.dy,
      width: size.width,
      height: size.height,
    );
    return rect.isValidNonZero ? rect : null;
  }

  Future<void> _loadSnapshot({bool announceRefresh = false}) async {
    if (!mounted) return;
    final containment = ref.read(coldStartContainmentProvider);
    final family = containment.verifiedFamily;
    final actorId = containment.actorContext?.userId;
    if (containment.status != ColdStartContainmentStatus.verifiedParentMode ||
        family == null ||
        actorId == null ||
        actorId.trim().isEmpty) {
      setState(() {
        _isLoading = false;
        _snapshot = null;
      });
      return;
    }

    final capturedEpoch = containment.sessionScopeEpoch;
    final capturedActor = actorId;
    final capturedFamilyId = family.id.value;
    _boundScopeEpoch = capturedEpoch;
    _boundActorUserId = capturedActor;
    _boundFamilyId = capturedFamilyId;

    setState(() {
      _isLoading = true;
      _loadError = null;
    });

    try {
      // Best-effort read-only active child display names; falls back cleanly
      // to neutral archived child labels when offline or unavailable.
      final activeChildNamesById = <String, String>{};
      try {
        final childRepo = ref.read(childProfileRepositoryProvider);
        final children = await ListFamilyChildren(childRepo)(family.id);
        for (final child in children) {
          if (child.familyId.value == capturedFamilyId) {
            activeChildNamesById[child.id.value] = child.displayName;
          }
        }
      } catch (_) {
        // Offline or read failure must never block local read-only inspection.
      }

      if (!_isStillAuthorizedScope(
        capturedEpoch: capturedEpoch,
        capturedActorUserId: capturedActor,
        capturedFamilyId: capturedFamilyId,
      )) {
        return;
      }

      final inspectionService = ref.read(
        manualRecoveryInspectionServiceProvider,
      );
      final snapshot = await inspectionService.inspectForVerifiedFamily(
        verifiedFamilyId: capturedFamilyId,
        verifiedActorUserId: capturedActor,
        activeChildNamesById: activeChildNamesById,
      );

      if (!_isStillAuthorizedScope(
        capturedEpoch: capturedEpoch,
        capturedActorUserId: capturedActor,
        capturedFamilyId: capturedFamilyId,
      )) {
        return;
      }

      setState(() {
        _snapshot = snapshot;
        _isLoading = false;
      });

      if (announceRefresh) {
        await _announce(
          'Recovery dashboard refreshed. ${snapshot.drafts.length} drafts and '
          '${snapshot.commands.length} reward or wheel commands found.',
        );
      }
    } catch (e) {
      if (!_isStillAuthorizedScope(
        capturedEpoch: capturedEpoch,
        capturedActorUserId: capturedActor,
        capturedFamilyId: capturedFamilyId,
      )) {
        return;
      }
      setState(() {
        _loadError = 'Unable to inspect local recovery items: $e';
        _isLoading = false;
      });
    }
  }

  Future<String> _runLocalUnsyncedExport({
    ExportShareOriginRect? sharePositionOrigin,
  }) async {
    final containment = ref.read(coldStartContainmentProvider);
    final family = containment.verifiedFamily;
    final actorId = containment.actorContext?.userId;
    if (containment.status != ColdStartContainmentStatus.verifiedParentMode ||
        family == null ||
        actorId == null) {
      return 'Local export requires verified Parent Mode.';
    }

    final capturedEpoch = containment.sessionScopeEpoch;
    final capturedActor = actorId;
    final capturedFamilyId = family.id.value;

    setState(() {
      _isExportingLocal = true;
    });

    try {
      final exportService = ref.read(unsyncedWorkExportServiceProvider);
      final result = await exportService.exportUnsyncedWork(
        invokeShareSheet: true,
        sharePositionOrigin: sharePositionOrigin,
      );

      if (!_isStillAuthorizedScope(
        capturedEpoch: capturedEpoch,
        capturedActorUserId: capturedActor,
        capturedFamilyId: capturedFamilyId,
      )) {
        return 'Session or family scope changed; local export was cancelled and cleared.';
      }

      final banner = _bannerForLocalExportResult(result);
      setState(() {
        _statusBanner = banner;
      });
      await _announce(banner.message);
      return banner.message;
    } finally {
      if (mounted) {
        setState(() {
          _isExportingLocal = false;
        });
      }
    }
  }

  Future<void> _runServerFamilyExport({
    ExportShareOriginRect? sharePositionOrigin,
  }) async {
    final containment = ref.read(coldStartContainmentProvider);
    final family = containment.verifiedFamily;
    final actorId = containment.actorContext?.userId;
    if (containment.status != ColdStartContainmentStatus.verifiedParentMode ||
        family == null ||
        actorId == null) {
      return;
    }
    if (!containment.hasPositiveActiveAdultMembership) {
      const banner = _RecoveryStatusBanner(
        severity: _BannerSeverity.warning,
        message: 'Online active-adult verification is required to export family server data.',
      );
      setState(() {
        _statusBanner = banner;
      });
      await _announce(banner.message);
      return;
    }

    final capturedEpoch = containment.sessionScopeEpoch;
    final capturedActor = actorId;
    final capturedFamilyId = family.id.value;

    setState(() {
      _isExportingServer = true;
    });

    try {
      final exportService = ref.read(unsyncedWorkExportServiceProvider);
      final result = await exportService.exportServerFamilyData(
        invokeShareSheet: true,
        sharePositionOrigin: sharePositionOrigin,
      );

      if (!_isStillAuthorizedScope(
        capturedEpoch: capturedEpoch,
        capturedActorUserId: capturedActor,
        capturedFamilyId: capturedFamilyId,
      )) {
        return;
      }

      final banner = _bannerForServerExportResult(result);
      setState(() {
        _statusBanner = banner;
      });
      await _announce(banner.message);
    } finally {
      if (mounted) {
        setState(() {
          _isExportingServer = false;
        });
      }
    }
  }

  Future<void> _handleKeepDraftQuarantined(
    InspectedDraftRecoveryItem item,
  ) async {
    final coordinator = ref.read(manualAbandonmentCoordinatorProvider);
    coordinator.keepDraftQuarantined(item.draft);
    final label = item.isQuarantined
        ? 'Kept "${item.draft.title}" quarantined on this device. No local or server records were changed.'
        : 'Kept local copy "${item.draft.title}" unchanged on this device.';
    setState(() {
      _statusBanner = _RecoveryStatusBanner(
        severity: _BannerSeverity.info,
        message: label,
      );
    });
    await _announce(label);
  }

  Future<void> _handleKeepCommandQuarantined(
    InspectedCommandRecoveryItem item,
  ) async {
    final coordinator = ref.read(manualAbandonmentCoordinatorProvider);
    coordinator.keepCommandQuarantined(item.command);
    final opLabel = _operationDisplayLabel(item.command.operation);
    final label = item.isQuarantined
        ? 'Kept "$opLabel" quarantined on this device. No local or server records were changed.'
        : 'Kept local command "$opLabel" unchanged on this device.';
    setState(() {
      _statusBanner = _RecoveryStatusBanner(
        severity: _BannerSeverity.info,
        message: label,
      );
    });
    await _announce(label);
  }

  Future<void> _handleAbandonDraft(InspectedDraftRecoveryItem item) async {
    if (!item.canAbandon || item.abandonReason == null || _isAbandoning) {
      return;
    }
    final containment = ref.read(coldStartContainmentProvider);
    final family = containment.verifiedFamily;
    final actorId = containment.actorContext?.userId;
    if (containment.status != ColdStartContainmentStatus.verifiedParentMode ||
        family == null ||
        actorId == null) {
      return;
    }

    final capturedEpoch = containment.sessionScopeEpoch;
    final capturedActor = actorId;
    final capturedFamilyId = family.id.value;

    final remoteWarning =
        item.abandonReason ==
            DraftAbandonmentReason.confirmedSubmittedLocalCache
        ? 'This assessment is already confirmed on LearnWard servers. Abandoning clears only the local copy on this device.'
        : null;

    _isDialogOpen = true;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => ManualAbandonmentConfirmationDialog(
        itemTypeLabel: 'Assessment Draft',
        itemTitle: item.draft.title,
        childDisplayLabel: item.childDisplayLabel,
        statusLabel: _categoryPresentation(item.category).label,
        timestampLabel: _formatUtcTimestamp(item.draft.updatedAt),
        photoSummaryLabel: _photoSummaryPresentation(item.photoSummary).label,
        remoteEffectWarning: remoteWarning,
        onExportBeforeAbandoning: (originRect) =>
            _runLocalUnsyncedExport(sharePositionOrigin: originRect),
      ),
    );
    _isDialogOpen = false;

    if (confirmed != true) return;

    // Revalidate live scope before executing destructive arbiter path.
    if (!_isStillAuthorizedScope(
      capturedEpoch: capturedEpoch,
      capturedActorUserId: capturedActor,
      capturedFamilyId: capturedFamilyId,
    )) {
      return;
    }

    setState(() {
      _isAbandoning = true;
    });

    try {
      final coordinator = ref.read(manualAbandonmentCoordinatorProvider);
      final result = await coordinator.abandonDraft(
        expectedDraft: item.draft,
        reason: item.abandonReason!,
        targetFamilyId: capturedFamilyId,
      );

      if (!_isStillAuthorizedScope(
        capturedEpoch: capturedEpoch,
        capturedActorUserId: capturedActor,
        capturedFamilyId: capturedFamilyId,
      )) {
        return;
      }

      // Never delete optimistically: always reload authoritative read-only state.
      final banner = _bannerForAbandonmentResult(
        itemLabel: item.draft.title,
        result: result,
      );
      setState(() {
        _statusBanner = banner;
      });
      await _loadSnapshot();
      await _announce(banner.message);
    } finally {
      if (mounted) {
        setState(() {
          _isAbandoning = false;
        });
      }
    }
  }

  Future<void> _handleAbandonCommand(InspectedCommandRecoveryItem item) async {
    if (!item.canAbandon || _isAbandoning) {
      return;
    }
    final containment = ref.read(coldStartContainmentProvider);
    final family = containment.verifiedFamily;
    final actorId = containment.actorContext?.userId;
    if (containment.status != ColdStartContainmentStatus.verifiedParentMode ||
        family == null ||
        actorId == null) {
      return;
    }

    final capturedEpoch = containment.sessionScopeEpoch;
    final capturedActor = actorId;
    final capturedFamilyId = family.id.value;
    final opLabel = _operationDisplayLabel(item.command.operation);

    final remoteWarning =
        item.command.dispatchState == CommandDispatchState.confirmedCommitted
        ? 'This operation is already confirmed on LearnWard servers. Abandoning clears only the local record on this device.'
        : null;

    _isDialogOpen = true;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => ManualAbandonmentConfirmationDialog(
        itemTypeLabel: 'Reward / Wheel Command',
        itemTitle: opLabel,
        childDisplayLabel: item.childDisplayLabel,
        statusLabel: _categoryPresentation(item.category).label,
        timestampLabel: _formatUtcTimestamp(item.command.createdAt),
        remoteEffectWarning: remoteWarning,
        onExportBeforeAbandoning: (originRect) =>
            _runLocalUnsyncedExport(sharePositionOrigin: originRect),
      ),
    );
    _isDialogOpen = false;

    if (confirmed != true) return;

    if (!_isStillAuthorizedScope(
      capturedEpoch: capturedEpoch,
      capturedActorUserId: capturedActor,
      capturedFamilyId: capturedFamilyId,
    )) {
      return;
    }

    setState(() {
      _isAbandoning = true;
    });

    try {
      final coordinator = ref.read(manualAbandonmentCoordinatorProvider);
      final result = await coordinator.abandonCommand(
        expectedCommand: item.command,
        targetFamilyId: capturedFamilyId,
      );

      if (!_isStillAuthorizedScope(
        capturedEpoch: capturedEpoch,
        capturedActorUserId: capturedActor,
        capturedFamilyId: capturedFamilyId,
      )) {
        return;
      }

      final banner = _bannerForAbandonmentResult(
        itemLabel: opLabel,
        result: result,
      );
      setState(() {
        _statusBanner = banner;
      });
      await _loadSnapshot();
      await _announce(banner.message);
    } finally {
      if (mounted) {
        setState(() {
          _isAbandoning = false;
        });
      }
    }
  }

  _RecoveryStatusBanner _bannerForLocalExportResult(ExportBundleResult result) {
    final warningSuffix = result.integrityWarningCount > 0
        ? ' (${result.integrityWarningCount} photo integrity warning(s) noted in manifest.json.)'
        : '';
    return switch (result.status) {
      ExportOutcomeStatus.shared => _RecoveryStatusBanner(
        severity: _BannerSeverity.success,
        message:
            'Local recovery bundle shared (${result.draftCount} drafts, ${result.commandCount} commands).$warningSuffix $externalCopyDisclosureText',
      ),
      ExportOutcomeStatus.dismissed => _RecoveryStatusBanner(
        severity: _BannerSeverity.info,
        message:
            'Share sheet closed without completing a handoff.${warningSuffix.isNotEmpty ? warningSuffix : ''} $externalCopyDisclosureText',
      ),
      ExportOutcomeStatus.ready => _RecoveryStatusBanner(
        severity: _BannerSeverity.info,
        message:
            'Local recovery bundle prepared (${result.draftCount} drafts, ${result.commandCount} commands), but native sharing is unavailable on this platform.$warningSuffix',
      ),
      ExportOutcomeStatus.abortedScopeChanged => const _RecoveryStatusBanner(
        severity: _BannerSeverity.warning,
        message: 'Export cancelled because session or family scope changed; temporary export cache was cleared.',
      ),
      ExportOutcomeStatus.limitExceeded => _RecoveryStatusBanner(
        severity: _BannerSeverity.error,
        message:
            result.reason ??
            'Local recovery bundle exceeded safety size limits.',
      ),
      ExportOutcomeStatus.blockedNotVerifiedParentMode ||
      ExportOutcomeStatus.blockedOfflineOrUnverified ||
      ExportOutcomeStatus.blockedMembershipRevoked ||
      ExportOutcomeStatus.blockedFamilyMismatch ||
      ExportOutcomeStatus.blockedRemotePolicyDenied => _RecoveryStatusBanner(
        severity: _BannerSeverity.error,
        message: result.reason ?? 'Export blocked because verified parent authority could not be confirmed.',
      ),
      ExportOutcomeStatus.failed => _RecoveryStatusBanner(
        severity: _BannerSeverity.error,
        message: result.reason ?? 'Local recovery export failed.',
      ),
    };
  }

  _RecoveryStatusBanner _bannerForServerExportResult(
    ServerFamilyExportResult result,
  ) {
    return switch (result.status) {
      ExportOutcomeStatus.shared => const _RecoveryStatusBanner(
        severity: _BannerSeverity.success,
        message: 'Family server data JSON shared. $externalCopyDisclosureText',
      ),
      ExportOutcomeStatus.dismissed => const _RecoveryStatusBanner(
        severity: _BannerSeverity.info,
        message:
            'Server family data share sheet closed. $externalCopyDisclosureText',
      ),
      ExportOutcomeStatus.ready => const _RecoveryStatusBanner(
        severity: _BannerSeverity.info,
        message: 'Family server data JSON prepared, but native sharing is unavailable on this platform.',
      ),
      ExportOutcomeStatus.blockedOfflineOrUnverified => _RecoveryStatusBanner(
        severity: _BannerSeverity.warning,
        message:
            result.reason ??
            'Server family data export requires an active online connection.',
      ),
      ExportOutcomeStatus.blockedMembershipRevoked ||
      ExportOutcomeStatus.blockedRemotePolicyDenied => _RecoveryStatusBanner(
        severity: _BannerSeverity.error,
        message:
            result.reason ??
            'Server denied family data export. Verifying account access.',
      ),
      ExportOutcomeStatus.abortedScopeChanged => const _RecoveryStatusBanner(
        severity: _BannerSeverity.warning,
        message:
            'Server export cancelled because session or family scope changed.',
      ),
      ExportOutcomeStatus.blockedNotVerifiedParentMode ||
      ExportOutcomeStatus.blockedFamilyMismatch ||
      ExportOutcomeStatus.limitExceeded ||
      ExportOutcomeStatus.failed => _RecoveryStatusBanner(
        severity: _BannerSeverity.error,
        message: result.reason ?? 'Server family data export failed.',
      ),
    };
  }

  _RecoveryStatusBanner _bannerForAbandonmentResult({
    required String itemLabel,
    required ManualAbandonmentResult result,
  }) {
    return switch (result.status) {
      ManualAbandonmentStatus.completed => _RecoveryStatusBanner(
        severity: _BannerSeverity.success,
        message:
            'Abandoned local copy "$itemLabel". Server records were not modified.',
      ),
      ManualAbandonmentStatus.committedDeferredOnScopeChange =>
        _RecoveryStatusBanner(
          severity: _BannerSeverity.info,
          message:
              'Abandoned local copy "$itemLabel". Remaining local file cleanup was safely deferred.',
        ),
      ManualAbandonmentStatus.concurrencyConflict => _RecoveryStatusBanner(
        severity: _BannerSeverity.warning,
        message:
            'Could not abandon "$itemLabel" because its local state changed before confirmation completed. The list has been refreshed.',
      ),
      ManualAbandonmentStatus.blockedOfflineOrUnverified =>
        _RecoveryStatusBanner(
          severity: _BannerSeverity.warning,
          message:
              result.reason ??
              'Abandoning local items requires fresh online verification.',
        ),
      ManualAbandonmentStatus.blockedIneligibleState ||
      ManualAbandonmentStatus.blockedActorMismatch ||
      ManualAbandonmentStatus.blockedFamilyMismatch ||
      ManualAbandonmentStatus.blockedMembershipRevoked ||
      ManualAbandonmentStatus.blockedNotVerifiedParentMode ||
      ManualAbandonmentStatus.abortedBarrier1 ||
      ManualAbandonmentStatus.notFound => _RecoveryStatusBanner(
        severity: _BannerSeverity.error,
        message: result.reason ?? 'Abandonment was blocked to protect your data. The list has been refreshed.',
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<ColdStartContainmentState>(
      coldStartContainmentProvider,
      _handleContainmentScopeTransition,
    );

    final containment = ref.watch(coldStartContainmentProvider);
    final family = containment.verifiedFamily;
    final actor = containment.actorContext;

    // Independent fail-closed guard inside the screen (`C1-I01`, `C1-28`):
    // render nothing if containment leaves verifiedParentMode.
    if (containment.status != ColdStartContainmentStatus.verifiedParentMode ||
        family == null ||
        actor == null) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final isOnlineVerified = containment.hasPositiveActiveAdultMembership;
    final isBusy = _isExportingLocal || _isExportingServer || _isAbandoning;
    final drafts = _snapshot?.drafts ?? const <InspectedDraftRecoveryItem>[];
    final commands =
        _snapshot?.commands ?? const <InspectedCommandRecoveryItem>[];

    return FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: Scaffold(
        key: const Key('parent_recovery_screen'),
        appBar: AppBar(
          title: const Text('Recovery & Export'),
          actions: [
            Semantics(
              button: true,
              enabled: !_isLoading && !isBusy,
              label: 'Refresh recovery items',
              hint: 'Re-reads local drafts and pending commands without retrying or modifying data.',
              child: IconButton(
                key: const Key('recovery_refresh_button'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                tooltip: 'Refresh (read-only)',
                icon: const Icon(Icons.refresh),
                onPressed: (_isLoading || isBusy)
                    ? null
                    : () => unawaited(_loadSnapshot(announceRefresh: true)),
              ),
            ),
          ],
        ),
        body: SafeArea(
          child: RefreshIndicator(
            onRefresh: () => _loadSnapshot(announceRefresh: true),
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.md),
              children: [
                // Verified scope header card
                _buildHeaderCard(
                  theme: theme,
                  familyName: family.name,
                  familyId: family.id.value,
                  isOnlineVerified: isOnlineVerified,
                  isBusy: isBusy,
                ),
                const SizedBox(height: AppSpacing.md),

                // Live status feedback banner
                if (_statusBanner != null) ...[
                  _buildStatusBanner(theme, _statusBanner!),
                  const SizedBox(height: AppSpacing.md),
                ],

                if (_loadError != null) ...[
                  _buildStatusBanner(
                    theme,
                    _RecoveryStatusBanner(
                      severity: _BannerSeverity.error,
                      message: _loadError!,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],

                // Two-tab switcher (scrollable so 320px + 2.0x text never overflows)
                Material(
                  color: theme.colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: TabBar(
                    controller: _tabController,
                    isScrollable: true,
                    tabAlignment: TabAlignment.start,
                    tabs: [
                      Tab(
                        key: const Key('recovery_tab_drafts'),
                        height: 48,
                        child: Text('Assessment Drafts (${drafts.length})'),
                      ),
                      Tab(
                        key: const Key('recovery_tab_commands'),
                        height: 48,
                        child: Text(
                          'Reward & Wheel Commands (${commands.length})',
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                if (_isLoading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: AppSpacing.xl),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (_tabController.index == 0)
                  _buildDraftsSection(
                    theme: theme,
                    drafts: drafts,
                    actorUserId: actor.userId,
                    isBusy: isBusy,
                  )
                else
                  _buildCommandsSection(
                    theme: theme,
                    commands: commands,
                    actorUserId: actor.userId,
                    isBusy: isBusy,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeaderCard({
    required ThemeData theme,
    required String familyName,
    required String familyId,
    required bool isOnlineVerified,
    required bool isBusy,
  }) {
    final shortFamilyId = familyId.length <= 8
        ? familyId
        : familyId.substring(0, 8);
    final serverExportEnabled = isOnlineVerified && !isBusy;

    return Card(
      key: const Key('recovery_header_card'),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Icon(
                  Icons.verified_user_outlined,
                  color: theme.colorScheme.primary,
                ),
                Text(
                  familyName,
                  key: const Key('recovery_verified_family_name'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  'Family scope: $shortFamilyId',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),

            // Online/offline verification indicator (icon + text, never color-only)
            Semantics(
              label: isOnlineVerified
                  ? 'Verification status: Online verified parent session'
                  : 'Verification status: Offline or unverified session',
              child: Container(
                key: const Key('recovery_verification_status_badge'),
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: AppSpacing.xs,
                ),
                decoration: BoxDecoration(
                  color: isOnlineVerified
                      ? theme.colorScheme.primaryContainer
                      : theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      isOnlineVerified
                          ? Icons.cloud_done_outlined
                          : Icons.cloud_off_outlined,
                      size: 18,
                      color: isOnlineVerified
                          ? theme.colorScheme.onPrimaryContainer
                          : theme.colorScheme.onErrorContainer,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Expanded(
                      child: Text(
                        isOnlineVerified
                            ? 'Online Verified Parent Mode — Local & server exports available'
                            : 'Offline / Unverified — Local inspection & local export only',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: isOnlineVerified
                              ? theme.colorScheme.onPrimaryContainer
                              : theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: AppSpacing.md),

            // Primary read-only export actions (responsive Wrap for 320px + 2.0x text)
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: [
                Semantics(
                  button: true,
                  enabled: !isBusy,
                  label: 'Export Unsynced Work Local Bundle',
                  hint: 'Creates a read-only ZIP archive of this family\'s unsynced local drafts, commands, and evidence photos.',
                  child: FilledButton.icon(
                    key: _localExportButtonKey,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: isBusy
                        ? null
                        : () => unawaited(
                            _runLocalUnsyncedExport(
                              sharePositionOrigin: _captureOriginRect(
                                _localExportButtonKey,
                              ),
                            ),
                          ),
                    icon: _isExportingLocal
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.archive_outlined, size: 18),
                    label: Text(
                      key: const Key('export_unsynced_work_button'),
                      _isExportingLocal
                          ? 'Preparing Local Bundle...'
                          : 'Export Unsynced Work (Local Bundle)',
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  enabled: serverExportEnabled,
                  label: 'Export Family Server Data JSON',
                  hint: serverExportEnabled
                      ? 'Downloads and shares authoritative server family data as JSON.'
                      : 'Disabled while offline or unverified. Connect online in Parent Mode to export server data.',
                  child: OutlinedButton.icon(
                    key: _serverExportButtonKey,
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: serverExportEnabled
                        ? () => unawaited(
                            _runServerFamilyExport(
                              sharePositionOrigin: _captureOriginRect(
                                _serverExportButtonKey,
                              ),
                            ),
                          )
                        : null,
                    icon: _isExportingServer
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.cloud_download_outlined, size: 18),
                    label: Text(
                      key: const Key('export_server_family_data_button'),
                      _isExportingServer
                          ? 'Exporting Server Data...'
                          : 'Export Family Server Data (JSON)',
                    ),
                  ),
                ),
              ],
            ),

            if (!isOnlineVerified) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                'Export Family Server Data (JSON) is disabled while offline or unverified.',
                key: const Key('server_export_disabled_reason'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],

            const SizedBox(height: AppSpacing.md),

            // External-copy privacy disclosure
            Container(
              key: const Key('external_copy_privacy_disclosure'),
              padding: const EdgeInsets.all(AppSpacing.sm),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.privacy_tip_outlined,
                    size: 18,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      externalCopyDisclosureText,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusBanner(ThemeData theme, _RecoveryStatusBanner banner) {
    final (bgColor, fgColor, icon) = switch (banner.severity) {
      _BannerSeverity.success => (
        theme.colorScheme.primaryContainer,
        theme.colorScheme.onPrimaryContainer,
        Icons.check_circle_outline,
      ),
      _BannerSeverity.info => (
        theme.colorScheme.secondaryContainer,
        theme.colorScheme.onSecondaryContainer,
        Icons.info_outline,
      ),
      _BannerSeverity.warning => (
        theme.colorScheme.tertiaryContainer,
        theme.colorScheme.onTertiaryContainer,
        Icons.warning_amber_rounded,
      ),
      _BannerSeverity.error => (
        theme.colorScheme.errorContainer,
        theme.colorScheme.onErrorContainer,
        Icons.error_outline,
      ),
    };

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('recovery_status_banner'),
        padding: const EdgeInsets.all(AppSpacing.sm),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 20, color: fgColor),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                banner.message,
                style: theme.textTheme.bodyMedium?.copyWith(color: fgColor),
              ),
            ),
            IconButton(
              key: const Key('recovery_dismiss_banner_button'),
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              tooltip: 'Dismiss message',
              icon: Icon(Icons.close, size: 18, color: fgColor),
              onPressed: () => setState(() => _statusBanner = null),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDraftsSection({
    required ThemeData theme,
    required List<InspectedDraftRecoveryItem> drafts,
    required String actorUserId,
    required bool isBusy,
  }) {
    if (drafts.isEmpty) {
      return _buildEmptyStateCard(
        theme: theme,
        key: const Key('recovery_empty_drafts'),
        icon: Icons.check_circle_outline,
        title: 'No local assessment drafts for this family.',
        subtitle: 'Unsynced or quarantined drafts saved on this device will appear here for inspection and export.',
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: drafts
          .map(
            (item) => Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: _buildDraftCard(
                theme: theme,
                item: item,
                actorUserId: actorUserId,
                isBusy: isBusy,
              ),
            ),
          )
          .toList(growable: false),
    );
  }

  Widget _buildDraftCard({
    required ThemeData theme,
    required InspectedDraftRecoveryItem item,
    required String actorUserId,
    required bool isBusy,
  }) {
    final draft = item.draft;
    final categoryInfo = _categoryPresentation(item.category);
    final photoInfo = _photoSummaryPresentation(item.photoSummary);
    final provenanceLabel = item.isLegacyUnbound
        ? 'Legacy / Unbound account (read-only)'
        : draft.actorUserId == actorUserId
        ? 'Created by current account'
        : 'Created by another household member';
    final canAbandon = item.canAbandon && item.abandonReason != null && !isBusy;

    return Card(
      key: Key('recovery_draft_card_${draft.localDraftId}'),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  draft.title,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                _RecoveryStatusChip(
                  category: item.category,
                  presentation: categoryInfo,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              'Child: ${item.childDisplayLabel}',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              'Subject: ${draft.subject} • Score: ${draft.rawScore}/${draft.maxScore}',
              style: theme.textTheme.bodySmall,
            ),
            Text(
              'Occurred: ${_formatUtcTimestamp(draft.occurredAt)} • Updated: ${_formatUtcTimestamp(draft.updatedAt)}',
              style: theme.textTheme.bodySmall,
            ),
            Text(
              'State: ${draft.submissionStatus.wireValue} / ${draft.dispatchState.wireValue} • Retries: ${draft.retryCount}'
              '${draft.nextAttemptAt != null ? ' • Next attempt: ${_formatUtcTimestamp(draft.nextAttemptAt!)}' : ''}',
              style: theme.textTheme.bodySmall,
            ),
            if (draft.recoveryCode != null && draft.recoveryCode!.isNotEmpty)
              Text(
                'Recovery code: ${draft.recoveryCode}',
                style: theme.textTheme.bodySmall,
              ),
            Text(
              'Provenance: $provenanceLabel',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: AppSpacing.xs),

            // Photo integrity status (icon + text)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  photoInfo.icon,
                  size: 16,
                  color: photoInfo.isWarning
                      ? theme.colorScheme.error
                      : theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    'Photo status: ${photoInfo.label}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: photoInfo.isWarning
                          ? theme.colorScheme.error
                          : theme.colorScheme.onSurfaceVariant,
                      fontWeight: photoInfo.isWarning ? FontWeight.w600 : null,
                    ),
                  ),
                ),
              ],
            ),

            if (item.hasDuplicateSubmissionWarning) ...[
              const SizedBox(height: AppSpacing.sm),
              Container(
                key: Key('duplicate_submission_warning_${draft.localDraftId}'),
                padding: const EdgeInsets.all(AppSpacing.sm),
                decoration: BoxDecoration(
                  color: theme.colorScheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: theme.colorScheme.onTertiaryContainer,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Expanded(
                      child: Text(
                        'Duplicate submission warning: This draft may already have reached the server. Keep quarantined or export before taking further action.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onTertiaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            const SizedBox(height: AppSpacing.md),

            // Non-destructive action hierarchy (1. Keep -> 2. Export -> 3. Gated Abandon)
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: [
                Semantics(
                  button: true,
                  enabled: !isBusy,
                  label: item.isQuarantined
                      ? 'Keep Quarantined'
                      : 'Keep Local Copy',
                  hint: 'Safe default. Leaves this local draft unchanged on the device.',
                  child: FilledButton.tonalIcon(
                    key: Key('keep_draft_${draft.localDraftId}'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: isBusy
                        ? null
                        : () => unawaited(_handleKeepDraftQuarantined(item)),
                    icon: const Icon(Icons.shield_outlined, size: 18),
                    label: Text(
                      item.isQuarantined
                          ? 'Keep Quarantined'
                          : 'Keep Local Copy',
                    ),
                  ),
                ),
                Builder(
                  builder: (btnContext) => Semantics(
                    button: true,
                    enabled: !isBusy,
                    label: 'Export Unsynced Work',
                    hint: 'Creates a read-only local backup archive containing this family\'s unsynced work.',
                    child: OutlinedButton.icon(
                      key: Key('export_from_draft_${draft.localDraftId}'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                      ),
                      onPressed: isBusy
                          ? null
                          : () => unawaited(
                              _runLocalUnsyncedExport(
                                sharePositionOrigin:
                                    _captureOriginRectFromContext(btnContext),
                              ),
                            ),
                      icon: const Icon(Icons.archive_outlined, size: 18),
                      label: const Text('Export Unsynced Work'),
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  enabled: canAbandon,
                  label: 'Abandon Local Copy',
                  hint: canAbandon
                      ? 'Opens permanent local deletion confirmation dialog.'
                      : (item.abandonBlockedReason ??
                            'Abandon Local Copy is disabled for this draft.'),
                  child: TextButton.icon(
                    key: Key('abandon_draft_${draft.localDraftId}'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      foregroundColor: theme.colorScheme.error,
                    ),
                    onPressed: canAbandon
                        ? () => unawaited(_handleAbandonDraft(item))
                        : null,
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('Abandon Local Copy'),
                  ),
                ),
              ],
            ),

            if (!item.canAbandon && item.abandonBlockedReason != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                item.abandonBlockedReason!,
                key: Key('abandon_blocked_draft_${draft.localDraftId}'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCommandsSection({
    required ThemeData theme,
    required List<InspectedCommandRecoveryItem> commands,
    required String actorUserId,
    required bool isBusy,
  }) {
    if (commands.isEmpty) {
      return _buildEmptyStateCard(
        theme: theme,
        key: const Key('recovery_empty_commands'),
        icon: Icons.check_circle_outline,
        title: 'No pending reward or wheel commands for this family.',
        subtitle: 'Unsynced or quarantined reward redemptions and wheel spins will appear here for inspection and export.',
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: commands
          .map(
            (item) => Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: _buildCommandCard(
                theme: theme,
                item: item,
                actorUserId: actorUserId,
                isBusy: isBusy,
              ),
            ),
          )
          .toList(growable: false),
    );
  }

  Widget _buildCommandCard({
    required ThemeData theme,
    required InspectedCommandRecoveryItem item,
    required String actorUserId,
    required bool isBusy,
  }) {
    final cmd = item.command;
    final categoryInfo = _categoryPresentation(item.category);
    final opLabel = _operationDisplayLabel(cmd.operation);
    final provenanceLabel = item.isLegacyUnbound
        ? 'Legacy / Unbound account (read-only)'
        : cmd.actorUserId == actorUserId
        ? 'Created by current account'
        : 'Created by another household member';
    final canAbandon = item.canAbandon && !isBusy;

    return Card(
      key: Key('recovery_command_card_${cmd.commandId}'),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  opLabel,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                _RecoveryStatusChip(
                  category: item.category,
                  presentation: categoryInfo,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              'Child: ${item.childDisplayLabel}',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              'Command ID: ${cmd.commandId}',
              style: theme.textTheme.bodySmall,
            ),
            Text(
              'Created: ${_formatUtcTimestamp(cmd.createdAt)} • Retries: ${cmd.retryCount}'
              '${cmd.nextAttemptAt != null ? ' • Next attempt: ${_formatUtcTimestamp(cmd.nextAttemptAt!)}' : ''}',
              style: theme.textTheme.bodySmall,
            ),
            Text(
              'State: ${cmd.recoveryState.wireValue} / ${cmd.dispatchState.wireValue}',
              style: theme.textTheme.bodySmall,
            ),
            Text(
              'Provenance: $provenanceLabel',
              style: theme.textTheme.bodySmall,
            ),

            if (item.hasDuplicateChargeWarning) ...[
              const SizedBox(height: AppSpacing.sm),
              Container(
                key: Key('duplicate_charge_warning_${cmd.commandId}'),
                padding: const EdgeInsets.all(AppSpacing.sm),
                decoration: BoxDecoration(
                  color: theme.colorScheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: theme.colorScheme.onTertiaryContainer,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Expanded(
                      child: Text(
                        'Duplicate charge / spin warning: This reward or wheel action may already have been processed on the server. Keep quarantined or export first.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onTertiaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            const SizedBox(height: AppSpacing.md),

            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: [
                Semantics(
                  button: true,
                  enabled: !isBusy,
                  label: item.isQuarantined
                      ? 'Keep Quarantined'
                      : 'Keep Local Copy',
                  hint: 'Safe default. Leaves this pending command unchanged on the device.',
                  child: FilledButton.tonalIcon(
                    key: Key('keep_command_${cmd.commandId}'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: isBusy
                        ? null
                        : () => unawaited(_handleKeepCommandQuarantined(item)),
                    icon: const Icon(Icons.shield_outlined, size: 18),
                    label: Text(
                      item.isQuarantined
                          ? 'Keep Quarantined'
                          : 'Keep Local Copy',
                    ),
                  ),
                ),
                Builder(
                  builder: (btnContext) => Semantics(
                    button: true,
                    enabled: !isBusy,
                    label: 'Export Unsynced Work',
                    hint: 'Creates a read-only local backup archive containing this family\'s unsynced work.',
                    child: OutlinedButton.icon(
                      key: Key('export_from_command_${cmd.commandId}'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                      ),
                      onPressed: isBusy
                          ? null
                          : () => unawaited(
                              _runLocalUnsyncedExport(
                                sharePositionOrigin:
                                    _captureOriginRectFromContext(btnContext),
                              ),
                            ),
                      icon: const Icon(Icons.archive_outlined, size: 18),
                      label: const Text('Export Unsynced Work'),
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  enabled: canAbandon,
                  label: 'Abandon Local Copy',
                  hint: canAbandon
                      ? 'Opens permanent local deletion confirmation dialog.'
                      : (item.abandonBlockedReason ??
                            'Abandon Local Copy is disabled for this command.'),
                  child: TextButton.icon(
                    key: Key('abandon_command_${cmd.commandId}'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      foregroundColor: theme.colorScheme.error,
                    ),
                    onPressed: canAbandon
                        ? () => unawaited(_handleAbandonCommand(item))
                        : null,
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('Abandon Local Copy'),
                  ),
                ),
              ],
            ),

            if (!item.canAbandon && item.abandonBlockedReason != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                item.abandonBlockedReason!,
                key: Key('abandon_blocked_command_${cmd.commandId}'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyStateCard({
    required ThemeData theme,
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    return Card(
      key: key,
      elevation: 0,
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: Column(
          children: [
            Icon(icon, size: 36, color: theme.colorScheme.primary),
            const SizedBox(height: AppSpacing.sm),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  static String _operationDisplayLabel(RewardCommandOperation op) {
    return switch (op) {
      RewardCommandOperation.redeemReward => 'Redeem Reward',
      RewardCommandOperation.fulfillReward => 'Fulfill Redemption',
      RewardCommandOperation.cancelReward => 'Cancel Redemption',
      RewardCommandOperation.spinWheel => 'Spin Celebration Wheel',
    };
  }

  static String _formatUtcTimestamp(DateTime dt) {
    final u = dt.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year}-${two(u.month)}-${two(u.day)} '
        '${two(u.hour)}:${two(u.minute)} UTC';
  }

  static _CategoryPresentation _categoryPresentation(
    ManualRecoveryItemCategory category,
  ) {
    return switch (category) {
      ManualRecoveryItemCategory.confirmedFailure =>
        const _CategoryPresentation(
          label: 'Confirmed Failure',
          icon: Icons.error_outline,
          tone: _StatusTone.error,
        ),
      ManualRecoveryItemCategory.queuedForRetry => const _CategoryPresentation(
        label: 'Queued for Retry',
        icon: Icons.schedule,
        tone: _StatusTone.neutral,
      ),
      ManualRecoveryItemCategory.waitingForOriginalAccount =>
        const _CategoryPresentation(
          label: 'Waiting for Original Account',
          icon: Icons.person_outline,
          tone: _StatusTone.secondary,
        ),
      ManualRecoveryItemCategory.quarantinedUnknownOutcome =>
        const _CategoryPresentation(
          label: 'Quarantined — Unknown Outcome',
          icon: Icons.warning_amber_rounded,
          tone: _StatusTone.warning,
        ),
      ManualRecoveryItemCategory.confirmedOnServer =>
        const _CategoryPresentation(
          label: 'Confirmed on Server',
          icon: Icons.check_circle_outline,
          tone: _StatusTone.success,
        ),
      ManualRecoveryItemCategory.editableLocalDraft =>
        const _CategoryPresentation(
          label: 'Editable Local Draft',
          icon: Icons.edit_note,
          tone: _StatusTone.secondary,
        ),
    };
  }

  static ({String label, IconData icon, bool isWarning})
  _photoSummaryPresentation(DraftPhotoInspectionSummary summary) {
    return switch (summary) {
      DraftPhotoInspectionSummary.noPhoto => (
        label: 'No photo attached',
        icon: Icons.hide_image_outlined,
        isWarning: false,
      ),
      DraftPhotoInspectionSummary.canonicalRecorded => (
        label: 'Canonical photo snapshot recorded',
        icon: Icons.verified_outlined,
        isWarning: false,
      ),
      DraftPhotoInspectionSummary.originalOnly => (
        label: 'Original photo only (not yet frozen)',
        icon: Icons.photo_outlined,
        isWarning: false,
      ),
      DraftPhotoInspectionSummary.missingSnapshotQuarantined => (
        label: 'Canonical photo missing — quarantined',
        icon: Icons.broken_image_outlined,
        isWarning: true,
      ),
      DraftPhotoInspectionSummary.corruptedSnapshotQuarantined => (
        label: 'Canonical photo corrupted — quarantined',
        icon: Icons.report_problem_outlined,
        isWarning: true,
      ),
    };
  }
}

enum _BannerSeverity { success, info, warning, error }

final class _RecoveryStatusBanner {
  const _RecoveryStatusBanner({required this.severity, required this.message});

  final _BannerSeverity severity;
  final String message;
}

enum _StatusTone { error, warning, success, secondary, neutral }

final class _CategoryPresentation {
  const _CategoryPresentation({
    required this.label,
    required this.icon,
    required this.tone,
  });

  final String label;
  final IconData icon;
  final _StatusTone tone;
}

/// High-contrast, non-color-only status chip pairing a distinct icon, explicit
/// text label, and semantic announcement (`docs/27 §8.2`, `C1-29`).
class _RecoveryStatusChip extends StatelessWidget {
  const _RecoveryStatusChip({
    required this.category,
    required this.presentation,
  });

  final ManualRecoveryItemCategory category;
  final _CategoryPresentation presentation;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (bg, fg) = switch (presentation.tone) {
      _StatusTone.error => (
        theme.colorScheme.errorContainer,
        theme.colorScheme.onErrorContainer,
      ),
      _StatusTone.warning => (
        theme.colorScheme.tertiaryContainer,
        theme.colorScheme.onTertiaryContainer,
      ),
      _StatusTone.success => (
        theme.colorScheme.primaryContainer,
        theme.colorScheme.onPrimaryContainer,
      ),
      _StatusTone.secondary => (
        theme.colorScheme.secondaryContainer,
        theme.colorScheme.onSecondaryContainer,
      ),
      _StatusTone.neutral => (
        theme.colorScheme.surfaceContainerHighest,
        theme.colorScheme.onSurfaceVariant,
      ),
    };

    return Semantics(
      label: 'Status: ${presentation.label}',
      child: Container(
        key: Key('status_chip_${category.name}'),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          border: Border.all(color: fg.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(presentation.icon, size: 16, color: fg),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(
                presentation.label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
