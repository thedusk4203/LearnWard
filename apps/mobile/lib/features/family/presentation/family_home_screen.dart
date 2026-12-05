import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_design_system/learnward_design_system.dart';
import 'package:learnward_domain/learnward_domain.dart';

import '../../../app/bootstrap/app_providers.dart';
import '../../../app/bootstrap/cold_start_containment_bootstrap.dart';
import '../../../app/routing/app_routes.dart';
import '../../shared_device/domain/parent_gate_models.dart';
import '../../shared_device/presentation/parent_pin_settings_dialog.dart';
import '../../shared_device/presentation/parent_pin_setup_dialog.dart';

/// Parent/Guardian home dashboard.
///
/// Displays family overview, pending assessment review queue,
/// registered children, and access to verified learning records.
class FamilyHomeScreen extends ConsumerStatefulWidget {
  const FamilyHomeScreen({super.key});

  @override
  ConsumerState<FamilyHomeScreen> createState() => _FamilyHomeScreenState();
}

class _FamilyHomeScreenState extends ConsumerState<FamilyHomeScreen> {
  bool _isLoading = false;
  String? _errorMessage;
  List<ChildProfile> _children = [];
  List<Assessment> _pendingAssessments = [];
  Map<String, ChildBalance> _childBalances = {};
  int _pendingRedemptionsCount = 0;
  int _recoveryUnresolvedCount = 0;
  int _recoveryQuarantinedCount = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_loadData());
      }
    });
  }

  Future<void> _loadData() async {
    if (!mounted) return;
    final initialContainment = ref.read(coldStartContainmentProvider);
    if (initialContainment.status !=
        ColdStartContainmentStatus.verifiedParentMode) {
      return;
    }
    final capturedScopeEpoch = initialContainment.sessionScopeEpoch;
    final capturedActorUserId = initialContainment.actorContext?.userId;

    bool isStillAuthorizedParentScope() {
      if (!mounted) return false;
      final live = ref.read(coldStartContainmentProvider);
      return live.status == ColdStartContainmentStatus.verifiedParentMode &&
          live.sessionScopeEpoch == capturedScopeEpoch &&
          live.actorContext?.userId == capturedActorUserId;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final familyRepo = ref.read(familyRepositoryProvider);
      final listFamilies = ListMyFamilies(familyRepo);
      final families = await listFamilies();
      if (!isStillAuthorizedParentScope()) return;

      if (families.isEmpty) {
        ref.read(activeFamilyProvider.notifier).selectFamily(null);
        setState(() {
          _children = [];
          _pendingAssessments = [];
          _isLoading = false;
        });
        return;
      }

      final preferredFamily =
          ref.read(activeFamilyProvider) ??
          ref.read(coldStartContainmentProvider).verifiedFamily;
      final currentActive = preferredFamily != null
          ? (families.where((f) => f.id == preferredFamily.id).firstOrNull ??
                families.first)
          : families.first;
      ref.read(activeFamilyProvider.notifier).selectFamily(currentActive);

      final childRepo = ref.read(childProfileRepositoryProvider);
      final listChildren = ListFamilyChildren(childRepo);
      final children = await listChildren(currentActive.id);
      if (!isStillAuthorizedParentScope()) return;

      final assessmentRepo = ref.read(assessmentRepositoryProvider);
      final pendingUseCase = ListPendingAssessments(assessmentRepo);
      final pending = await pendingUseCase.forFamily(currentActive.id);
      if (!isStillAuthorizedParentScope()) return;

      final growthRepo = ref.read(growthRepositoryProvider);
      try {
        await growthRepo.catchUpUnprocessedGrowth(currentActive.id);
      } catch (_) {}
      if (!isStillAuthorizedParentScope()) return;
      final getBalance = GetChildBalance(growthRepo);
      int pendingRedemptionsCount = 0;
      try {
        final rewardRepo = ref.read(rewardRepositoryProvider);
        final listRedemptions = ListRewardRedemptions(rewardRepo);
        final redemptions = await listRedemptions(
          familyId: currentActive.id,
          status: RewardRedemptionStatus.pendingFulfillment,
        );
        pendingRedemptionsCount = redemptions.length;
      } catch (_) {}
      if (!isStillAuthorizedParentScope()) return;

      final balances = <String, ChildBalance>{};
      for (final c in children) {
        try {
          final b = await getBalance(c.id);
          if (b != null) balances[c.id.value] = b;
        } catch (_) {}
      }
      if (!isStillAuthorizedParentScope()) return;

      // Read-only family-scoped recovery badge counts (`docs/27 §8.1`).
      int recoveryUnresolvedCount = 0;
      int recoveryQuarantinedCount = 0;
      try {
        final inspectionService = ref.read(
          manualRecoveryInspectionServiceProvider,
        );
        final recoverySnapshot = await inspectionService
            .inspectForVerifiedFamily(
              verifiedFamilyId: currentActive.id.value,
              verifiedActorUserId: capturedActorUserId ?? '',
              activeChildNamesById: {
                for (final c in children) c.id.value: c.displayName,
              },
            );
        recoveryUnresolvedCount = recoverySnapshot.unresolvedCount;
        recoveryQuarantinedCount = recoverySnapshot.quarantinedCount;
      } catch (_) {}
      if (!isStillAuthorizedParentScope()) return;
      final liveVerifiedFamily = ref
          .read(coldStartContainmentProvider)
          .verifiedFamily;
      if (liveVerifiedFamily != null &&
          liveVerifiedFamily.id != currentActive.id) {
        return;
      }

      setState(() {
        _children = children;
        _pendingAssessments = pending;
        _childBalances = balances;
        _pendingRedemptionsCount = pendingRedemptionsCount;
        _recoveryUnresolvedCount = recoveryUnresolvedCount;
        _recoveryQuarantinedCount = recoveryQuarantinedCount;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = 'Failed to load family data: ${e.toString()}';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final activeFamily = ref.watch(activeFamilyProvider);
    final theme = Theme.of(context);

    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(title: const Text('Family Dashboard')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    if (_errorMessage != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Family Dashboard')),
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.error_outline,
                  size: 48,
                  color: theme.colorScheme.error,
                ),
                const SizedBox(height: AppSpacing.md),
                Text(_errorMessage!, textAlign: TextAlign.center),
                const SizedBox(height: AppSpacing.md),
                FilledButton(onPressed: _loadData, child: const Text('Retry')),
              ],
            ),
          ),
        ),
      );
    }

    // No family created yet
    if (activeFamily == null) {
      return Scaffold(
        appBar: AppBar(
          title: const Text('LearnWard'),
          actions: [
            IconButton(
              icon: const Icon(Icons.login),
              tooltip: 'Sign In',
              onPressed: () => context.go(AppRoutes.auth),
            ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.family_restroom,
                      size: 64,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: AppSpacing.md),
                    Text('No Family Found', style: theme.textTheme.titleLarge),
                    const SizedBox(height: AppSpacing.sm),
                    Text(
                      'You must create a family household before creating child profiles and tracking learning results.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    FilledButton(
                      key: const Key('create_family_button'),
                      onPressed: () => context.go(AppRoutes.createFamily),
                      child: const Text('Create Family'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final containment = ref.watch(coldStartContainmentProvider);
    final controller = ref.read(coldStartContainmentProvider.notifier);
    final verifiedFamilies = containment.verifiedFamilies;

    Future<void> openPinSettingsDialog() async {
      final gateService = ref.read(parentGateServiceProvider);
      final inspection = await gateService.inspectCredential();
      if (!context.mounted) return;
      await ParentPinSettingsDialog.show(
        context,
        credentialStatus: inspection.status,
        pinOwnerFamilyId: inspection.v2?.ownerFamilyId,
        activeFamilyId: activeFamily.id.value,
        isPostSignOutFreshAdultAuth: containment.isPostSignOutFreshAdultAuth,
        onInitialSetup: (newPin) async {
          await controller.submitInitialPinSetup(newPin);
        },
        onChangePin: (currentPin, newPin) => controller.submitParentPinChange(
          currentPin: currentPin,
          newPin: newPin,
        ),
        onReassignCrossFamily: (newPin) async {
          await controller.submitCrossFamilyPinReassignment(newPin: newPin);
        },
        onForgottenReset: containment.isPostSignOutFreshAdultAuth
            ? (newPin) async {
                await controller.submitForgottenPinReset(newPin: newPin);
              }
            : null,
        onRecoverCorrupt: (newPin) async {
          await controller.submitCorruptPinRecovery(newPin: newPin);
        },
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(activeFamily.name),
        actions: [
          if (verifiedFamilies.length > 1)
            PopupMenuButton<Family>(
              key: const Key('family_switcher_button'),
              icon: const Icon(Icons.swap_horiz),
              tooltip: 'Switch Family',
              onSelected: (selected) async {
                try {
                  await controller.switchActiveFamily(selected);
                } catch (e) {
                  if (!context.mounted) return;
                  final current = ref.read(coldStartContainmentProvider);
                  if (current.status ==
                      ColdStartContainmentStatus.verifiedParentMode) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Unable to switch family right now: $e'),
                      ),
                    );
                  }
                }
              },
              itemBuilder: (context) => verifiedFamilies
                  .map(
                    (f) => PopupMenuItem<Family>(
                      key: Key('switch_family_${f.id.value}'),
                      value: f,
                      child: Text(f.name),
                    ),
                  )
                  .toList(growable: false),
            ),
          IconButton(
            key: const Key('parent_pin_settings_button'),
            icon: const Icon(Icons.pin_outlined),
            tooltip: 'Parent PIN Settings',
            onPressed: openPinSettingsDialog,
          ),
          IconButton(
            icon: const Icon(Icons.add),
            tooltip: 'Add Child',
            onPressed: () => context.go(AppRoutes.createChild),
          ),
          IconButton(
            key: const Key('parent_sign_out_button'),
            icon: const Icon(Icons.logout),
            tooltip: 'Sign Out',
            onPressed: () async {
              try {
                await controller.signOutNormal();
              } catch (e) {
                if (!context.mounted) return;
                final current = ref.read(coldStartContainmentProvider);
                if (current.allowsProtectedUi) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Unable to complete sign out: $e')),
                  );
                }
              }
            },
          ),
        ],
      ),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _loadData,
          child: ListView(
            padding: const EdgeInsets.all(AppSpacing.md),
            children: [
              Card(
                elevation: 0,
                color: theme.colorScheme.surfaceContainerHighest,
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Row(
                    children: [
                      const Icon(Icons.shield_outlined),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Parent Mode',
                              style: theme.textTheme.titleMedium,
                            ),
                            Text(
                              'Timezone: ${activeFamily.timezone} • Locale: ${activeFamily.locale}',
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),

              // Reward Management Section
              Card(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(color: theme.colorScheme.outlineVariant),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.card_giftcard,
                                color: theme.colorScheme.primary,
                                size: 20,
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              Text(
                                'Family Rewards',
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                          if (_pendingRedemptionsCount > 0)
                            Badge.count(
                              count: _pendingRedemptionsCount,
                              backgroundColor: theme.colorScheme.error,
                            ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const Key('parent_reward_catalog_button'),
                              icon: const Icon(Icons.storefront, size: 18),
                              label: const Text('Reward Catalog'),
                              onPressed: () async {
                                await context.push(AppRoutes.parentRewards);
                                if (mounted) unawaited(_loadData());
                              },
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: FilledButton.tonalIcon(
                              key: const Key('parent_fulfillment_inbox_button'),
                              icon: const Icon(
                                Icons.inventory_2_outlined,
                                size: 18,
                              ),
                              label: Text(
                                _pendingRedemptionsCount > 0
                                    ? 'Inbox ($_pendingRedemptionsCount)'
                                    : 'Fulfillment Inbox',
                              ),
                              onPressed: () async {
                                await context.push(
                                  AppRoutes.parentFulfillmentInbox,
                                );
                                if (mounted) unawaited(_loadData());
                              },
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),

              // Pending Reviews Section
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      Text(
                        'Pending Reviews',
                        style: theme.textTheme.titleLarge,
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      if (_pendingAssessments.isNotEmpty)
                        Badge.count(
                          count: _pendingAssessments.length,
                          backgroundColor: theme.colorScheme.error,
                        ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              if (_pendingAssessments.isEmpty)
                Card(
                  elevation: 0,
                  color: theme.colorScheme.surfaceContainerHighest.withValues(
                    alpha: 0.5,
                  ),
                  child: const Padding(
                    padding: EdgeInsets.all(AppSpacing.md),
                    child: Row(
                      children: [
                        Icon(Icons.check_circle_outline, color: Colors.green),
                        SizedBox(width: AppSpacing.sm),
                        Text('All caught up! No pending submissions.'),
                      ],
                    ),
                  ),
                )
              else
                ..._pendingAssessments.map(
                  (assessment) => Card(
                    key: Key('pending_card_${assessment.id.value}'),
                    margin: const EdgeInsets.only(bottom: AppSpacing.sm),
                    child: ListTile(
                      leading: const CircleAvatar(
                        child: Icon(Icons.rate_review_outlined),
                      ),
                      title: Text(assessment.title),
                      subtitle: Text(
                        '${assessment.subject} • Score: ${assessment.score.rawScore} / ${assessment.score.maxScore} (${assessment.score.serverNormalizedScore}/10)',
                      ),
                      trailing: FilledButton(
                        key: Key('review_button_${assessment.id.value}'),
                        onPressed: () async {
                          final result = await context.push<bool>(
                            AppRoutes.parentReviewAssessment,
                            extra: assessment,
                          );
                          if (result == true) {
                            unawaited(_loadData());
                          }
                        },
                        child: const Text('Review'),
                      ),
                    ),
                  ),
                ),

              const SizedBox(height: AppSpacing.lg),

              // Child Profiles Section
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('Child Profiles', style: theme.textTheme.titleLarge),
                  TextButton.icon(
                    key: const Key('add_child_button'),
                    icon: const Icon(Icons.add),
                    label: const Text('Add Child'),
                    onPressed: () => context.go(AppRoutes.createChild),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              if (_children.isEmpty)
                Card(
                  elevation: 0,
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.lg),
                    child: Column(
                      children: [
                        const Icon(Icons.child_care, size: 48),
                        const SizedBox(height: AppSpacing.sm),
                        const Text('No child profiles yet.'),
                        const SizedBox(height: AppSpacing.xs),
                        const Text(
                          'Add a child profile to enable shared-device child mode and track learning progress.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: AppSpacing.md),
                        FilledButton(
                          onPressed: () => context.go(AppRoutes.createChild),
                          child: const Text('Add First Child'),
                        ),
                      ],
                    ),
                  ),
                )
              else
                ..._children.map(
                  (child) => Card(
                    key: Key('child_card_${child.id.value}'),
                    margin: const EdgeInsets.only(bottom: AppSpacing.sm),
                    child: Column(
                      children: [
                        ListTile(
                          leading: CircleAvatar(
                            child: Text(
                              child.displayName.isNotEmpty
                                  ? child.displayName[0].toUpperCase()
                                  : 'C',
                            ),
                          ),
                          title: Text(child.displayName),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                [
                                  if (child.schoolGrade != null)
                                    'Grade ${child.schoolGrade}',
                                  if (child.birthYear != null)
                                    'Born ${child.birthYear}',
                                  'Status: ${child.status.wireName}',
                                ].join(' • '),
                              ),
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  Icon(
                                    Icons.bolt,
                                    size: 14,
                                    color: theme.colorScheme.secondary,
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    '${_childBalances[child.id.value]?.xpTotal.value ?? 0} XP',
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 12,
                                      color: theme.colorScheme.secondary,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Icon(
                                    Icons.stars,
                                    size: 14,
                                    color: theme.colorScheme.primary,
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    '${_childBalances[child.id.value]?.rpBalanceMinor.formatRp() ?? "0.00"} RP',
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 12,
                                      color: theme.colorScheme.primary,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          trailing: FilledButton.tonal(
                            key: Key('enter_child_mode_${child.id.value}'),
                            onPressed: () async {
                              final gateService = ref.read(
                                parentGateServiceProvider,
                              );
                              final controller = ref.read(
                                coldStartContainmentProvider.notifier,
                              );
                              final inspection = await gateService
                                  .inspectCredential();
                              if (!context.mounted) return;

                              if (inspection.status ==
                                  ParentGateCredentialStatus.missing) {
                                final pinConfigured =
                                    await ParentPinSetupDialog.show(
                                      context,
                                      onSavePin: (pin) async {
                                        await controller.submitInitialPinSetup(
                                          pin,
                                        );
                                      },
                                    );
                                if (!pinConfigured || !context.mounted) {
                                  return;
                                }
                              } else if (inspection.status ==
                                      ParentGateCredentialStatus.corrupt ||
                                  (inspection.status ==
                                          ParentGateCredentialStatus.validV2 &&
                                      inspection.v2?.ownerFamilyId != null &&
                                      inspection.v2!.ownerFamilyId !=
                                          child.familyId.value)) {
                                final updated =
                                    await ParentPinSettingsDialog.show(
                                      context,
                                      credentialStatus: inspection.status,
                                      pinOwnerFamilyId:
                                          inspection.v2?.ownerFamilyId,
                                      activeFamilyId: child.familyId.value,
                                      isPostSignOutFreshAdultAuth: ref
                                          .read(coldStartContainmentProvider)
                                          .isPostSignOutFreshAdultAuth,
                                      onReassignCrossFamily: (newPin) async {
                                        await controller
                                            .submitCrossFamilyPinReassignment(
                                              newPin: newPin,
                                            );
                                      },
                                      onRecoverCorrupt: (newPin) async {
                                        await controller
                                            .submitCorruptPinRecovery(
                                              newPin: newPin,
                                            );
                                      },
                                    );
                                if (!updated || !context.mounted) {
                                  return;
                                }
                              }

                              await controller.enterChildMode(child);
                              if (context.mounted) {
                                context.go(AppRoutes.childMode);
                              }
                            },
                            child: const Text('Child Mode'),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(
                            left: AppSpacing.md,
                            right: AppSpacing.md,
                            bottom: AppSpacing.sm,
                          ),
                          child: Wrap(
                            alignment: WrapAlignment.end,
                            spacing: AppSpacing.xs,
                            children: [
                              TextButton.icon(
                                key: Key(
                                  'view_learning_overview_${child.id.value}',
                                ),
                                icon: const Icon(
                                  Icons.account_tree_outlined,
                                  size: 18,
                                ),
                                label: const Text('Learning Overview'),
                                onPressed: () {
                                  context.push(
                                    AppRoutes.parentLearningOverview,
                                    extra: {
                                      'childId': child.id,
                                      'childDisplayName': child.displayName,
                                    },
                                  );
                                },
                              ),
                              TextButton.icon(
                                key: Key('view_history_${child.id.value}'),
                                icon: const Icon(Icons.history, size: 18),
                                label: const Text('Verified History'),
                                onPressed: () {
                                  context.push(
                                    AppRoutes.parentVerifiedHistory,
                                    extra: {
                                      'childId': child.id,
                                      'childDisplayName': child.displayName,
                                    },
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

              const SizedBox(height: AppSpacing.lg),

              // Recovery & Export Entry Tile (strictly family-scoped, read-only badge)
              Card(
                key: const Key('parent_recovery_entry_card'),
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(color: theme.colorScheme.outlineVariant),
                ),
                child: Semantics(
                  button: true,
                  label: _recoveryUnresolvedCount > 0
                      ? 'Recovery and Export, $_recoveryUnresolvedCount unresolved items'
                            '${_recoveryQuarantinedCount > 0 ? ', $_recoveryQuarantinedCount quarantined' : ''}'
                      : 'Recovery and Export, no unresolved items',
                  hint: 'Inspect unsynced local work, export recovery bundles, or export family server data.',
                  child: InkWell(
                    key: const Key('parent_recovery_entry_button'),
                    borderRadius: BorderRadius.circular(12),
                    onTap: () async {
                      await context.push(AppRoutes.parentRecovery);
                      if (mounted) unawaited(_loadData());
                    },
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 56),
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.md),
                        child: Row(
                          children: [
                            Icon(
                              Icons.restore_page_outlined,
                              color: theme.colorScheme.primary,
                            ),
                            const SizedBox(width: AppSpacing.sm),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Recovery & Export',
                                    style: theme.textTheme.titleMedium
                                        ?.copyWith(fontWeight: FontWeight.bold),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    _recoveryUnresolvedCount > 0
                                        ? '$_recoveryUnresolvedCount unresolved local item(s)'
                                              '${_recoveryQuarantinedCount > 0 ? ' • $_recoveryQuarantinedCount quarantined' : ''}'
                                        : 'Inspect unsynced local work & export family data',
                                    style: theme.textTheme.bodySmall,
                                  ),
                                ],
                              ),
                            ),
                            if (_recoveryUnresolvedCount > 0) ...[
                              const SizedBox(width: AppSpacing.xs),
                              Container(
                                key: const Key('parent_recovery_badge'),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: AppSpacing.sm,
                                  vertical: AppSpacing.xs,
                                ),
                                decoration: BoxDecoration(
                                  color: _recoveryQuarantinedCount > 0
                                      ? theme.colorScheme.tertiaryContainer
                                      : theme.colorScheme.secondaryContainer,
                                  borderRadius: BorderRadius.circular(
                                    AppRadius.pill,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      _recoveryQuarantinedCount > 0
                                          ? Icons.warning_amber_rounded
                                          : Icons.pending_actions_outlined,
                                      size: 14,
                                      color: _recoveryQuarantinedCount > 0
                                          ? theme
                                                .colorScheme
                                                .onTertiaryContainer
                                          : theme
                                                .colorScheme
                                                .onSecondaryContainer,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      '$_recoveryUnresolvedCount',
                                      style: theme.textTheme.labelMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.bold,
                                            color: _recoveryQuarantinedCount > 0
                                                ? theme
                                                      .colorScheme
                                                      .onTertiaryContainer
                                                : theme
                                                      .colorScheme
                                                      .onSecondaryContainer,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            const SizedBox(width: AppSpacing.xs),
                            const Icon(Icons.chevron_right),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
