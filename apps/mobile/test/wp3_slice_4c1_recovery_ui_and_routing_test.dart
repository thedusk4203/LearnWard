import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learnward/app/app.dart';
import 'package:learnward/app/bootstrap/app_providers.dart';
import 'package:learnward/app/bootstrap/cold_start_containment_bootstrap.dart';
import 'package:learnward/app/bootstrap/in_memory_repositories.dart'
    as mobile_mem;
import 'package:learnward/app/routing/app_router.dart';
import 'package:learnward/app/routing/app_routes.dart';
import 'package:learnward/features/assessments/services/local_evidence_file_store.dart';
import 'package:learnward/features/family/presentation/family_home_screen.dart';
import 'package:learnward/features/recovery/presentation/manual_abandonment_confirmation_dialog.dart';
import 'package:learnward/features/recovery/presentation/parent_recovery_screen.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_design_system/learnward_design_system.dart';
import 'package:learnward_domain/learnward_domain.dart';
import 'package:learnward_test_support/learnward_test_support.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'helpers/test_export_cache_override.dart';

/// Controllable containment notifier for deterministic WP3 route, guard,
/// scope-change dismissal, and offline/online UI tests.
final class _ControlledContainmentNotifier extends SessionLifecycleController {
  _ControlledContainmentNotifier(this._initialState);

  final ColdStartContainmentState _initialState;
  int draftAbandonCalls = 0;
  int commandAbandonCalls = 0;
  Future<ManualAbandonmentResult> Function(LocalAssessmentDraft expectedDraft)?
  onDraftAbandon;
  Future<ManualAbandonmentResult> Function(
    PendingRewardCommand expectedCommand,
  )?
  onCommandAbandon;

  @override
  ColdStartContainmentState build() => _initialState;

  void setContainmentState(ColdStartContainmentState next) {
    state = next;
  }

  @override
  Future<void> rehydrate() async {}

  @override
  ExportScopeToken? captureVerifiedExportScope() {
    if (state.status != ColdStartContainmentStatus.verifiedParentMode ||
        state.verifiedFamily == null ||
        state.actorContext == null) {
      return null;
    }
    return ExportScopeToken(
      actorUserId: state.actorContext!.userId,
      sessionGeneration: state.actorContext!.sessionGeneration,
      verifiedFamilyId: state.verifiedFamily!.id.value,
      containmentEpoch: state.sessionScopeEpoch,
      sessionScopeEpoch: state.sessionScopeEpoch,
      exportCacheEpoch: state.sessionScopeEpoch,
      capturedAtUtc: DateTime.utc(2026, 12, 4, 12, 0),
    );
  }

  @override
  bool isExportScopeStillValid(ExportScopeToken token) {
    return state.status == ColdStartContainmentStatus.verifiedParentMode &&
        state.verifiedFamily?.id.value == token.verifiedFamilyId &&
        state.actorContext?.userId == token.actorUserId &&
        state.actorContext?.sessionGeneration == token.sessionGeneration &&
        state.sessionScopeEpoch == token.sessionScopeEpoch;
  }

  @override
  Future<ManualAbandonmentResult> submitManualDraftAbandonment({
    required String localDraftId,
    required String targetFamilyId,
    required LocalAssessmentDraft expectedDraft,
    required DraftAbandonmentReason reason,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) async {
    draftAbandonCalls++;
    if (onDraftAbandon != null) {
      return onDraftAbandon!(expectedDraft);
    }
    final store = ref.read(localDraftStoreProvider);
    final outcome = await store.abandonDraftAtomicallyWithGc(
      localDraftId: localDraftId,
      verifiedFamilyId: targetFamilyId,
      authenticatedActorId: state.actorContext!.userId,
      expectedDraft: expectedDraft,
      reason: reason,
      commitFenceEpoch: state.sessionScopeEpoch,
      now: ref.read(appClockProvider)(),
    );
    return switch (outcome.status) {
      AbandonmentStatus.abandoned => ManualAbandonmentResult(
        status: ManualAbandonmentStatus.completed,
        draftOutcome: outcome,
      ),
      AbandonmentStatus.concurrencyConflict => ManualAbandonmentResult(
        status: ManualAbandonmentStatus.concurrencyConflict,
        draftOutcome: outcome,
        reason: outcome.reason,
      ),
      _ => ManualAbandonmentResult(
        status: ManualAbandonmentStatus.blockedIneligibleState,
        draftOutcome: outcome,
        reason: outcome.reason,
      ),
    };
  }

  @override
  Future<ManualAbandonmentResult> submitManualCommandAbandonment({
    required String commandId,
    required String targetFamilyId,
    required PendingRewardCommand expectedCommand,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) async {
    commandAbandonCalls++;
    if (onCommandAbandon != null) {
      return onCommandAbandon!(expectedCommand);
    }
    final store = ref.read(pendingRewardCommandStoreProvider);
    final outcome = await store.abandonCommandAtomically(
      commandId: commandId,
      verifiedFamilyId: targetFamilyId,
      authenticatedActorId: state.actorContext!.userId,
      expectedCommand: expectedCommand,
      commitFenceEpoch: state.sessionScopeEpoch,
      now: ref.read(appClockProvider)(),
    );
    return switch (outcome.status) {
      AbandonmentStatus.abandoned => ManualAbandonmentResult(
        status: ManualAbandonmentStatus.completed,
        commandOutcome: outcome,
      ),
      AbandonmentStatus.concurrencyConflict => ManualAbandonmentResult(
        status: ManualAbandonmentStatus.concurrencyConflict,
        commandOutcome: outcome,
        reason: outcome.reason,
      ),
      _ => ManualAbandonmentResult(
        status: ManualAbandonmentStatus.blockedIneligibleState,
        commandOutcome: outcome,
        reason: outcome.reason,
      ),
    };
  }
}

final class _SpySharePort implements ExportSharePort {
  int shareCalls = 0;
  int revokeCalls = 0;
  ExportShareOriginRect? lastOriginRect;
  ExportShareResult nextResult = const ExportShareResult(
    status: ExportShareStatus.shared,
  );

  @override
  Future<ExportShareResult> shareExportFile({
    required String filePath,
    required String mimeType,
    required String subject,
    ExportShareOriginRect? sharePositionOrigin,
  }) async {
    shareCalls++;
    lastOriginRect = sharePositionOrigin;
    return nextResult;
  }

  @override
  Future<void> revokeActiveGrantsAndPurge() async {
    revokeCalls++;
  }
}

/// Counts any accidental remote mutations across read-only UI operations (`C1-04`).
final class _ReadOnlySpyFamilyRepository implements FamilyRepository {
  _ReadOnlySpyFamilyRepository(this._families);

  final List<Family> _families;
  int exportRpcCalls = 0;
  int mutatingCalls = 0;

  @override
  Future<List<Family>> listMyFamilies() async => _families;

  @override
  Future<FamilyMembership?> getMyMembership(FamilyId familyId) async => null;

  @override
  Future<Family> createFamily({
    required String name,
    required String timezone,
    required String locale,
  }) async {
    mutatingCalls++;
    throw UnsupportedError('Unexpected mutating call');
  }

  @override
  Future<Map<String, dynamic>> exportFamilyDataJson(FamilyId familyId) async {
    exportRpcCalls++;
    return {
      'export_version': 1,
      'exported_at': '2026-12-04T12:00:00Z',
      'family': {'id': familyId.value, 'name': 'Alpha Family'},
    };
  }
}

final class _ReadOnlySpyChildRepository implements ChildProfileRepository {
  _ReadOnlySpyChildRepository(this._children);

  final List<ChildProfile> _children;
  int mutatingCalls = 0;

  @override
  Future<List<ChildProfile>> listChildren(FamilyId familyId) async {
    return _children.where((c) => c.familyId == familyId).toList();
  }

  @override
  Future<ChildProfile> createChildProfile({
    required FamilyId familyId,
    required String displayName,
    int? birthYear,
    int? schoolGrade,
    String? avatarKey,
  }) async {
    mutatingCalls++;
    throw UnsupportedError('Unexpected mutating call');
  }

  @override
  Future<void> archiveChildProfile({
    required ChildId childId,
    required FamilyId familyId,
  }) async {
    mutatingCalls++;
    throw UnsupportedError('Unexpected mutating call');
  }
}

final class _StaticVerifier implements ContainmentAuthorizationVerifier {
  const _StaticVerifier(this.outcome);
  final ContainmentVerificationOutcome outcome;

  @override
  Future<ContainmentVerificationOutcome> verifySession({
    required ValidatedActorContext context,
    PersistedChildModeSession? persistedChildSession,
    FamilyId? preferredFamilyId,
    ChildId? targetChildId,
    FamilyId? targetFamilyId,
  }) async {
    return outcome;
  }
}

LocalAssessmentDraft _makeDraft({
  required String id,
  required String familyId,
  required String childId,
  required String title,
  required DateTime now,
  String? actorUserId = 'adult-a',
  DraftSubmissionStatus submissionStatus = DraftSubmissionStatus.draft,
  CommandDispatchState dispatchState = CommandDispatchState.neverDispatched,
  String? lastErrorMessage,
  String? serverAssessmentId,
  String? localPhotoPath,
  String? localCompressedPhotoPath,
  String? sha256Checksum,
  String? leaseToken,
  DateTime? leaseExpiresAt,
  int retryCount = 0,
}) {
  return LocalAssessmentDraft(
    localDraftId: id,
    familyId: familyId,
    childId: childId,
    createCommandId: 'cmd-create-$id',
    submitCommandId: 'cmd-submit-$id',
    evidenceId: 'ev-$id',
    serverAssessmentId: serverAssessmentId,
    subjectKey: SubjectKey.math,
    subject: 'Mathematics',
    title: title,
    assessmentType: 'quiz',
    difficulty: 'medium',
    rawScore: 8,
    maxScore: 10,
    localPhotoPath: localPhotoPath,
    localCompressedPhotoPath: localCompressedPhotoPath,
    sha256Checksum: sha256Checksum,
    entryContext: EntryContext.sharedChild,
    occurredAt: now.subtract(const Duration(hours: 2)),
    updatedAt: now.subtract(const Duration(minutes: 10)),
    submissionStatus: submissionStatus,
    retryCount: retryCount,
    dispatchState: dispatchState,
    lastErrorMessage: lastErrorMessage,
    actorUserId: actorUserId,
    actorRole: actorUserId == null ? null : 'owner',
    leaseToken: leaseToken,
    leaseExpiresAt: leaseExpiresAt,
  );
}

PendingRewardCommand _makeCommand({
  required String id,
  required String familyId,
  required String childId,
  required DateTime now,
  RewardCommandOperation operation = RewardCommandOperation.redeemReward,
  String? actorUserId = 'adult-a',
  CommandRecoveryState recoveryState = CommandRecoveryState.active,
  CommandDispatchState dispatchState = CommandDispatchState.neverDispatched,
  String? leaseToken,
  DateTime? leaseExpiresAt,
  int retryCount = 0,
}) {
  return PendingRewardCommand(
    id: id.hashCode.abs(),
    operation: operation,
    commandId: id,
    familyId: familyId,
    childId: childId,
    rewardId: 'reward-1',
    createdAt: now.subtract(const Duration(hours: 1)),
    actorUserId: actorUserId,
    actorRole: actorUserId == null ? null : 'owner',
    recoveryState: recoveryState,
    dispatchState: dispatchState,
    retryCount: retryCount,
    leaseToken: leaseToken,
    leaseExpiresAt: leaseExpiresAt,
  );
}

void main() {
  final nowUtc = DateTime.utc(2026, 12, 4, 12, 0);

  final familyA = Family(
    id: FamilyId('fam-a-11112222'),
    name: 'Alpha Family',
    timezone: 'UTC',
    locale: 'en_US',
    createdByUserId: 'adult-a',
    createdAt: DateTime.utc(2026, 10, 1),
  );
  final familyB = Family(
    id: FamilyId('fam-b-99998888'),
    name: 'Bravo Family',
    timezone: 'UTC',
    locale: 'en_US',
    createdByUserId: 'adult-b',
    createdAt: DateTime.utc(2026, 10, 1),
  );
  final childA = ChildProfile(
    id: ChildId('child-a-active'),
    familyId: familyA.id,
    displayName: 'Aria Alpha',
    schoolGrade: 4,
    birthYear: 2016,
    avatarKey: 'avatar-owl',
    createdAt: DateTime.utc(2026, 10, 1),
  );
  final actorA = ValidatedActorContext(
    userId: 'adult-a',
    sessionGeneration: 'gen-a-1',
    observedAt: nowUtc,
    role: 'owner',
  );

  ColdStartContainmentState verifiedParentState({
    Family? family,
    ValidatedActorContext? actor,
    int epoch = 1,
    bool onlineVerified = true,
  }) {
    final targetFamily = family ?? familyA;
    final targetActor = actor ?? actorA;
    return ColdStartContainmentState(
      status: ColdStartContainmentStatus.verifiedParentMode,
      actorContext: targetActor,
      verifiedFamily: targetFamily,
      verifiedFamilies: [targetFamily],
      verificationOutcome: onlineVerified
          ? AuthorizedActiveAdult(
              verifiedRole: VerifiedAdultRole.owner,
              verifiedFamily: targetFamily,
              verifiedFamilies: [targetFamily],
              verifiedRolesByFamilyId: {
                targetFamily.id.value: VerifiedAdultRole.owner,
              },
            )
          : const SessionAuthorizationUnverified(
              reason: 'Offline network unavailable',
            ),
      sessionScopeEpoch: epoch,
    );
  }

  group(
    'WP3 Route & Containment Guards (C1-01, C1-17, C1-18, C1-19, C1-28)',
    () {
      for (final entry in <(String, ColdStartContainmentState, String)>[
        (
          'C1-17 unauthenticated redirects to /auth',
          const ColdStartContainmentState(
            status: ColdStartContainmentStatus.unauthenticated,
          ),
          AppRoutes.auth,
        ),
        (
          'hydrating redirects to /containment-loading',
          const ColdStartContainmentState(
            status: ColdStartContainmentStatus.hydrating,
          ),
          AppRoutes.containmentLoading,
        ),
        (
          'C1-01/C1-18 verifiedChildMode redirects to /child',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.verifiedChildMode,
            actorContext: actorA,
            verifiedFamily: familyA,
            verifiedChild: childA,
            sessionScopeEpoch: 2,
          ),
          AppRoutes.childMode,
        ),
        (
          'C1-18 offlineContainedChildMode redirects to /child',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.offlineContainedChildMode,
            actorContext: actorA,
            verifiedFamily: familyA,
            verifiedChild: childA,
            sessionScopeEpoch: 2,
          ),
          AppRoutes.childMode,
        ),
        (
          'C1-19 pairedChildRevoked redirects to /child/revoked',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.pairedChildRevoked,
            actorContext: actorA,
            sessionScopeEpoch: 3,
          ),
          AppRoutes.childRevoked,
        ),
        (
          'C1-19 pairedChildUnverified redirects to /child/unverified',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.pairedChildUnverified,
            actorContext: actorA,
            sessionScopeEpoch: 3,
          ),
          AppRoutes.childUnverified,
        ),
        (
          'C1-19 containmentLocked redirects to /child/containment-locked',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.containmentLocked,
            actorContext: actorA,
            sessionScopeEpoch: 3,
          ),
          AppRoutes.childContainmentLocked,
        ),
        (
          'C1-19 authorizationUnverified redirects to /account/unverified',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.authorizationUnverified,
            actorContext: actorA,
            sessionScopeEpoch: 3,
          ),
          AppRoutes.accountUnverified,
        ),
        (
          'C1-19 adultAccessRestricted redirects to /account/access-restricted',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.adultAccessRestricted,
            actorContext: actorA,
            sessionScopeEpoch: 3,
          ),
          AppRoutes.accountAccessRestricted,
        ),
        (
          'C1-19 noActiveFamilyMembership redirects to /family/onboarding',
          ColdStartContainmentState(
            status: ColdStartContainmentStatus.noActiveFamilyMembership,
            actorContext: actorA,
            sessionScopeEpoch: 3,
          ),
          AppRoutes.familyOnboarding,
        ),
      ]) {
        testWidgets('Deep link /parent/recovery blocked when ${entry.$1}', (
          tester,
        ) async {
          final notifier = _ControlledContainmentNotifier(entry.$2);
          final authPort = FakeAuthSessionPort();
          if (entry.$2.actorContext != null) {
            authPort.setContext(entry.$2.actorContext!);
          }

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                appClockProvider.overrideWithValue(() => nowUtc),
                authSessionPortProvider.overrideWithValue(authPort),
                authStateProvider.overrideWith((ref) => const Stream.empty()),
                coldStartContainmentProvider.overrideWith(() => notifier),
                createTestExportCacheManagerOverride(),
              ],
              child: const LearnWardApp(),
            ),
          );
          if (entry.$2.isHydrating) {
            await tester.pump(const Duration(milliseconds: 200));
          } else {
            await tester.pumpAndSettle();
          }

          final element = tester.element(find.byType(MaterialApp));
          final container = ProviderScope.containerOf(element);
          final router = container.read(routerProvider);
          router.go(AppRoutes.parentRecovery);
          if (entry.$2.isHydrating) {
            await tester.pump(const Duration(milliseconds: 200));
          } else {
            await tester.pumpAndSettle();
          }

          expect(find.byType(ParentRecoveryScreen), findsNothing);
          expect(find.byKey(const Key('parent_recovery_screen')), findsNothing);
          expect(
            router.routerDelegate.currentConfiguration.uri.path,
            equals(entry.$3),
          );
        });
      }

      testWidgets(
        'Independent ParentRecoveryScreen guard renders SizedBox.shrink outside verifiedParentMode',
        (tester) async {
          final notifier = _ControlledContainmentNotifier(
            ColdStartContainmentState(
              status: ColdStartContainmentStatus.verifiedChildMode,
              actorContext: actorA,
              verifiedFamily: familyA,
              verifiedChild: childA,
            ),
          );

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                appClockProvider.overrideWithValue(() => nowUtc),
                coldStartContainmentProvider.overrideWith(() => notifier),
                createTestExportCacheManagerOverride(),
              ],
              child: MaterialApp(
                theme: AppTheme.light,
                home: const ParentRecoveryScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byKey(const Key('parent_recovery_screen')), findsNothing);
          expect(find.text('Recovery & Export'), findsNothing);
        },
      );

      testWidgets(
        'FamilyHomeScreen shows family-scoped Recovery & Export badge and opens /parent/recovery',
        (tester) async {
          final metaStore = mobile_mem.InMemoryMobileMetadataStore();
          final draftStore = mobile_mem.InMemoryLocalDraftStore(
            metadataStore: metaStore,
          );
          final cmdStore = mobile_mem.InMemoryPendingRewardCommandStore(
            metadataStore: metaStore,
          );

          // Family A: 1 quarantined draft + 1 editable draft = 2 unresolved
          await draftStore.saveLocalDraft(
            _makeDraft(
              id: 'draft-a-quarantined',
              familyId: familyA.id.value,
              childId: childA.id.value,
              title: 'Alpha Quarantined Quiz',
              now: nowUtc,
              submissionStatus: DraftSubmissionStatus.terminalError,
              dispatchState: CommandDispatchState.possiblyDispatched,
              lastErrorMessage:
                  '${DraftRecoveryCode.quarantinedUnknownOutcome}: timeout',
            ),
          );
          await draftStore.saveLocalDraft(
            _makeDraft(
              id: 'draft-a-editable',
              familyId: familyA.id.value,
              childId: childA.id.value,
              title: 'Alpha Editable Draft',
              now: nowUtc,
            ),
          );
          // Family B: must NEVER be included in Family A badge or screen!
          await draftStore.saveLocalDraft(
            _makeDraft(
              id: 'draft-b-foreign',
              familyId: familyB.id.value,
              childId: 'child-b-foreign',
              title: 'Bravo Secret Draft',
              now: nowUtc,
              actorUserId: 'adult-b',
            ),
          );
          await cmdStore.savePendingCommand(
            _makeCommand(
              id: 'cmd-b-foreign',
              familyId: familyB.id.value,
              childId: 'child-b-foreign',
              now: nowUtc,
              actorUserId: 'adult-b',
            ),
          );

          final notifier = _ControlledContainmentNotifier(
            verifiedParentState(),
          );
          final authPort = FakeAuthSessionPort()..setContext(actorA);
          final familyRepo = _ReadOnlySpyFamilyRepository([familyA]);
          final childRepo = _ReadOnlySpyChildRepository([childA]);

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                appClockProvider.overrideWithValue(() => nowUtc),
                authSessionPortProvider.overrideWithValue(authPort),
                authStateProvider.overrideWith(
                  (ref) => Stream.value(
                    AuthState(
                      AuthChangeEvent.signedIn,
                      Session(
                        accessToken: 'tok',
                        tokenType: 'bearer',
                        user: User(
                          id: actorA.userId,
                          appMetadata: const {},
                          userMetadata: const {},
                          aud: 'authenticated',
                          createdAt: nowUtc.toIso8601String(),
                        ),
                      ),
                    ),
                  ),
                ),
                coldStartContainmentProvider.overrideWith(() => notifier),
                familyRepositoryProvider.overrideWithValue(familyRepo),
                childProfileRepositoryProvider.overrideWithValue(childRepo),
                localMetadataStoreProvider.overrideWithValue(metaStore),
                localDraftStoreProvider.overrideWithValue(draftStore),
                pendingRewardCommandStoreProvider.overrideWithValue(cmdStore),
                createTestExportCacheManagerOverride(),
              ],
              child: const LearnWardApp(),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(FamilyHomeScreen), findsOneWidget);
          final recoveryEntryCard = find.byKey(
            const Key('parent_recovery_entry_card'),
          );
          await tester.scrollUntilVisible(
            recoveryEntryCard,
            200,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          expect(recoveryEntryCard, findsOneWidget);
          expect(find.text('Recovery & Export'), findsOneWidget);
          // Badge shows 2 (Family A only — never 4 with Family B!)
          expect(
            find.descendant(
              of: find.byKey(const Key('parent_recovery_badge')),
              matching: find.text('2'),
            ),
            findsOneWidget,
          );
          expect(find.textContaining('1 quarantined'), findsOneWidget);

          // Tap Recovery & Export -> opens /parent/recovery
          await tester.tap(
            find.byKey(const Key('parent_recovery_entry_button')),
          );
          await tester.pumpAndSettle();

          expect(find.byType(ParentRecoveryScreen), findsOneWidget);
          expect(find.text('Alpha Quarantined Quiz'), findsOneWidget);
          expect(find.text('Alpha Editable Draft'), findsOneWidget);
          expect(find.text('Bravo Secret Draft'), findsNothing);
        },
      );

      testWidgets(
        'C1-28 Active abandonment dialog immediately dismisses and clears state on scope change',
        (tester) async {
          final metaStore = mobile_mem.InMemoryMobileMetadataStore();
          final draftStore = mobile_mem.InMemoryLocalDraftStore(
            metadataStore: metaStore,
          );
          final cmdStore = mobile_mem.InMemoryPendingRewardCommandStore(
            metadataStore: metaStore,
          );
          await draftStore.saveLocalDraft(
            _makeDraft(
              id: 'draft-dismiss-test',
              familyId: familyA.id.value,
              childId: childA.id.value,
              title: 'Draft Before Scope Change',
              now: nowUtc,
            ),
          );

          final notifier = _ControlledContainmentNotifier(
            verifiedParentState(),
          );
          final childRepo = _ReadOnlySpyChildRepository([childA]);

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                appClockProvider.overrideWithValue(() => nowUtc),
                coldStartContainmentProvider.overrideWith(() => notifier),
                childProfileRepositoryProvider.overrideWithValue(childRepo),
                localMetadataStoreProvider.overrideWithValue(metaStore),
                localDraftStoreProvider.overrideWithValue(draftStore),
                pendingRewardCommandStoreProvider.overrideWithValue(cmdStore),
                createTestExportCacheManagerOverride(),
              ],
              child: MaterialApp(
                theme: AppTheme.light,
                home: const ParentRecoveryScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Open confirmation dialog on eligible editable draft
          final dismissBtn = find.byKey(
            const Key('abandon_draft_draft-dismiss-test'),
          );
          await tester.scrollUntilVisible(
            dismissBtn,
            200,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          await tester.tap(dismissBtn);
          await tester.pumpAndSettle();

          expect(
            find.byType(ManualAbandonmentConfirmationDialog),
            findsOneWidget,
          );

          // Trigger scope change: enter Child Mode
          notifier.setContainmentState(
            ColdStartContainmentState(
              status: ColdStartContainmentStatus.verifiedChildMode,
              actorContext: actorA,
              verifiedFamily: familyA,
              verifiedChild: childA,
              sessionScopeEpoch: 2,
            ),
          );
          await tester.pumpAndSettle();

          // Dialog is immediately dismissed and screen renders nothing!
          expect(
            find.byType(ManualAbandonmentConfirmationDialog),
            findsNothing,
          );
          expect(find.byKey(const Key('parent_recovery_screen')), findsNothing);
          expect(find.text('Draft Before Scope Change'), findsNothing);
          expect(notifier.draftAbandonCalls, equals(0));
        },
      );
    },
  );

  group('WP3 Read-Only Inspection, Action Hierarchy, Dialog & CAS (C1-04, C1-10, C1-20..C1-24)', () {
    testWidgets(
      'C1-04/C1-10/C1-20/C1-22/C1-23/C1-24 Read-only open/refresh/tab switch, Q1/Q2 gating, archived child & offline server export',
      (tester) async {
        final metaStore = mobile_mem.InMemoryMobileMetadataStore();
        final draftStore = mobile_mem.InMemoryLocalDraftStore(
          metadataStore: metaStore,
        );
        final cmdStore = mobile_mem.InMemoryPendingRewardCommandStore(
          metadataStore: metaStore,
        );

        // 1. Quarantined unknown outcome (Q1 -> Abandon DISABLED + duplicate warning)
        await draftStore.saveLocalDraft(
          _makeDraft(
            id: 'draft-q1-unknown',
            familyId: familyA.id.value,
            childId: 'archived-child-99990000',
            title: 'Quarantined Science Test',
            now: nowUtc,
            submissionStatus: DraftSubmissionStatus.terminalError,
            dispatchState: CommandDispatchState.possiblyDispatched,
            lastErrorMessage:
                '${DraftRecoveryCode.quarantinedUnknownOutcome}: uncertain',
          ),
        );
        // 2. Editable draft by OTHER household member (Q2 -> Abandon DISABLED)
        await draftStore.saveLocalDraft(
          _makeDraft(
            id: 'draft-q2-other-actor',
            familyId: familyA.id.value,
            childId: childA.id.value,
            title: 'Partner Editable Draft',
            now: nowUtc,
            actorUserId: 'adult-partner',
          ),
        );
        // 3. Corrupted snapshot quarantined draft (Q1 -> photo warning + Abandon DISABLED)
        await draftStore.saveLocalDraft(
          _makeDraft(
            id: 'draft-q1-corrupt-photo',
            familyId: familyA.id.value,
            childId: childA.id.value,
            title: 'Corrupt Photo Draft',
            now: nowUtc,
            submissionStatus: DraftSubmissionStatus.terminalError,
            dispatchState: CommandDispatchState.neverDispatched,
            localCompressedPhotoPath: '/tmp/corrupt.jpg',
            lastErrorMessage:
                '${DraftRecoveryCode.localSnapshotCorrupted}: sha mismatch',
          ),
        );
        // 4. Eligible editable draft by EXACT original actor (Abandon ENABLED)
        await draftStore.saveLocalDraft(
          _makeDraft(
            id: 'draft-eligible-editable',
            familyId: familyA.id.value,
            childId: childA.id.value,
            title: 'My Own Editable Draft',
            now: nowUtc,
            actorUserId: actorA.userId,
          ),
        );
        // 5. Foreign family draft (must NOT appear)
        await draftStore.saveLocalDraft(
          _makeDraft(
            id: 'draft-foreign-fam-b',
            familyId: familyB.id.value,
            childId: 'child-b',
            title: 'Foreign Family B Draft',
            now: nowUtc,
            actorUserId: 'adult-b',
          ),
        );

        // Commands:
        // 1. Quarantined command (Abandon DISABLED + duplicate-charge warning)
        await cmdStore.savePendingCommand(
          _makeCommand(
            id: 'cmd-quarantined',
            familyId: familyA.id.value,
            childId: 'archived-child-99990000',
            now: nowUtc,
            operation: RewardCommandOperation.spinWheel,
            recoveryState: CommandRecoveryState.quarantinedUnknownOutcome,
            dispatchState: CommandDispatchState.possiblyDispatched,
          ),
        );
        // 2. Eligible pre-dispatch terminalError command (Abandon ENABLED)
        await cmdStore.savePendingCommand(
          _makeCommand(
            id: 'cmd-eligible-terminal',
            familyId: familyA.id.value,
            childId: childA.id.value,
            now: nowUtc,
            operation: RewardCommandOperation.redeemReward,
            recoveryState: CommandRecoveryState.terminalError,
            dispatchState: CommandDispatchState.neverDispatched,
          ),
        );

        final familyRepo = _ReadOnlySpyFamilyRepository([familyA]);
        final childRepo = _ReadOnlySpyChildRepository([childA]);
        final sharePort = _SpySharePort();
        // Start offline/unverified to verify C1-24 server export disabled!
        final notifier = _ControlledContainmentNotifier(
          verifiedParentState(onlineVerified: false),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appClockProvider.overrideWithValue(() => nowUtc),
              coldStartContainmentProvider.overrideWith(() => notifier),
              familyRepositoryProvider.overrideWithValue(familyRepo),
              childProfileRepositoryProvider.overrideWithValue(childRepo),
              localMetadataStoreProvider.overrideWithValue(metaStore),
              localDraftStoreProvider.overrideWithValue(draftStore),
              pendingRewardCommandStoreProvider.overrideWithValue(cmdStore),
              exportSharePortProvider.overrideWithValue(sharePort),
              createTestExportCacheManagerOverride(sharePort: sharePort),
            ],
            child: MaterialApp(
              theme: AppTheme.light,
              home: const ParentRecoveryScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // C1-24: External-copy disclosure visible & Server Export disabled offline
        expect(
          find.byKey(const Key('external_copy_privacy_disclosure')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('server_export_disabled_reason')),
          findsOneWidget,
        );
        final serverBtn = tester.widget<OutlinedButton>(
          find.ancestor(
            of: find.byKey(const Key('export_server_family_data_button')),
            matching: find.byType(OutlinedButton),
          ),
        );
        expect(serverBtn.onPressed, isNull);

        // Foreign family draft is absent
        expect(find.text('Foreign Family B Draft'), findsNothing);

        // Archived child neutral label rendered
        expect(
          find.textContaining('Archived Child (ID: archived)'),
          findsOneWidget,
        );

        // Duplicate submission warning rendered on quarantined draft
        expect(
          find.byKey(
            const Key('duplicate_submission_warning_draft-q1-unknown'),
          ),
          findsOneWidget,
        );

        // Photo integrity warning rendered on corrupted snapshot draft
        expect(
          find.textContaining('Canonical photo corrupted — quarantined'),
          findsOneWidget,
        );

        // Q1 quarantined draft: Abandon button DISABLED with explicit reason
        final q1AbandonBtn = tester.widget<TextButton>(
          find.byKey(const Key('abandon_draft_draft-q1-unknown')),
        );
        expect(q1AbandonBtn.onPressed, isNull);
        expect(
          find.byKey(const Key('abandon_blocked_draft_draft-q1-unknown')),
          findsOneWidget,
        );

        // Q2 other-actor editable draft: Abandon button DISABLED with explicit reason
        final q2AbandonBtn = tester.widget<TextButton>(
          find.byKey(const Key('abandon_draft_draft-q2-other-actor')),
        );
        expect(q2AbandonBtn.onPressed, isNull);
        expect(
          find.byKey(const Key('abandon_blocked_draft_draft-q2-other-actor')),
          findsOneWidget,
        );

        // Eligible editable draft by exact original actor: Abandon button ENABLED
        final eligibleAbandonBtn = tester.widget<TextButton>(
          find.byKey(const Key('abandon_draft_draft-eligible-editable')),
        );
        expect(eligibleAbandonBtn.onPressed, isNotNull);

        // Keep Quarantined is non-destructive (0 mutations, 0 RPCs)
        final keepQ1Btn = find.byKey(const Key('keep_draft_draft-q1-unknown'));
        await tester.scrollUntilVisible(
          keepQ1Btn,
          250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(keepQ1Btn);
        await tester.pumpAndSettle();
        // Scroll back up to verify status banner & tabs
        await tester.scrollUntilVisible(
          find.byKey(const Key('recovery_status_banner')),
          -250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('recovery_status_banner')), findsOneWidget);
        expect(
          (await draftStore.listLocalDraftsForFamily(
            familyId: familyA.id.value,
          )).length,
          equals(4),
        );

        // Read-only Refresh executes zero mutating RPCs
        await tester.tap(find.byKey(const Key('recovery_refresh_button')));
        await tester.pumpAndSettle();

        // Switch to Reward & Wheel Commands tab (read-only)
        final commandsTab = find.byKey(const Key('recovery_tab_commands'));
        await tester.scrollUntilVisible(
          commandsTab,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(commandsTab);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('recovery_command_card_cmd-quarantined')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('duplicate_charge_warning_cmd-quarantined')),
          findsOneWidget,
        );
        final qCmdAbandonBtn = tester.widget<TextButton>(
          find.byKey(const Key('abandon_command_cmd-quarantined')),
        );
        expect(qCmdAbandonBtn.onPressed, isNull);

        final eligibleCmdAbandonBtn = tester.widget<TextButton>(
          find.byKey(const Key('abandon_command_cmd-eligible-terminal')),
        );
        expect(eligibleCmdAbandonBtn.onPressed, isNotNull);

        // C1-04: Zero mutating RPCs or abandon calls on open, refresh, keep, tab switch
        expect(familyRepo.mutatingCalls, equals(0));
        expect(familyRepo.exportRpcCalls, equals(0));
        expect(childRepo.mutatingCalls, equals(0));
        expect(notifier.draftAbandonCalls, equals(0));
        expect(notifier.commandAbandonCalls, equals(0));
      },
    );

    testWidgets(
      'C1-21 High-friction dialog: safe focus, checkbox gate, Export Before Abandoning, CAS conflict fail-closed & confirmed abandonment',
      (tester) async {
        final metaStore = mobile_mem.InMemoryMobileMetadataStore();
        final draftStore = mobile_mem.InMemoryLocalDraftStore(
          metadataStore: metaStore,
        );
        final cmdStore = mobile_mem.InMemoryPendingRewardCommandStore(
          metadataStore: metaStore,
        );
        final draft = _makeDraft(
          id: 'draft-cas-and-delete',
          familyId: familyA.id.value,
          childId: childA.id.value,
          title: 'Fraction Quiz Draft',
          now: nowUtc,
          actorUserId: actorA.userId,
        );
        await draftStore.saveLocalDraft(draft);

        final evidenceTempDir = Directory.systemTemp.createTempSync(
          'learnward_wp3_c1_21_evidence_',
        );
        addTearDown(() {
          if (evidenceTempDir.existsSync()) {
            evidenceTempDir.deleteSync(recursive: true);
          }
        });
        final evidenceStore = DefaultLocalEvidenceFileStore(
          baseDirectory: evidenceTempDir,
        );

        final authPort = FakeAuthSessionPort()..setContext(actorA);
        final sharePort = _SpySharePort();
        final familyRepo = _ReadOnlySpyFamilyRepository([familyA]);
        final childRepo = _ReadOnlySpyChildRepository([childA]);
        final notifier = _ControlledContainmentNotifier(verifiedParentState());

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appClockProvider.overrideWithValue(() => nowUtc),
              authSessionPortProvider.overrideWithValue(authPort),
              containmentAuthorizationVerifierProvider.overrideWithValue(
                _StaticVerifier(
                  AuthorizedActiveAdult(
                    verifiedRole: VerifiedAdultRole.owner,
                    verifiedFamily: familyA,
                    verifiedFamilies: [familyA],
                    verifiedRolesByFamilyId: {
                      familyA.id.value: VerifiedAdultRole.owner,
                    },
                  ),
                ),
              ),
              coldStartContainmentProvider.overrideWith(() => notifier),
              familyRepositoryProvider.overrideWithValue(familyRepo),
              childProfileRepositoryProvider.overrideWithValue(childRepo),
              localMetadataStoreProvider.overrideWithValue(metaStore),
              localDraftStoreProvider.overrideWithValue(draftStore),
              pendingRewardCommandStoreProvider.overrideWithValue(cmdStore),
              localEvidenceFileStoreProvider.overrideWithValue(evidenceStore),
              exportSharePortProvider.overrideWithValue(sharePort),
              createTestExportCacheManagerOverride(sharePort: sharePort),
            ],
            child: MaterialApp(
              theme: AppTheme.light,
              home: const ParentRecoveryScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open confirmation dialog
        final abandonDraftBtn = find.byKey(
          const Key('abandon_draft_draft-cas-and-delete'),
        );
        await tester.scrollUntilVisible(
          abandonDraftBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(abandonDraftBtn);
        await tester.pumpAndSettle();

        expect(
          find.byType(ManualAbandonmentConfirmationDialog),
          findsOneWidget,
        );
        // Safe default focus rests on Keep Local Copy (Cancel)
        final cancelButton = tester.widget<FilledButton>(
          find.byKey(const Key('abandon_dialog_cancel_button')),
        );
        expect(cancelButton.autofocus, isTrue);

        // Confirm button disabled while checkbox unchecked
        final confirmDisabled = tester.widget<FilledButton>(
          find.byKey(const Key('abandon_dialog_confirm_button')),
        );
        expect(confirmDisabled.onPressed, isNull);

        // Export Before Abandoning shortcut runs read-only local export without closing/deleting.
        // Real Isolate.run + disk staging executes in real async zone via runAsync.
        await tester.tap(find.byKey(const Key('abandon_dialog_export_button')));
        await tester.pump();
        await tester.runAsync(() async {
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (sharePort.shareCalls == 0 &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pumpAndSettle();
        expect(sharePort.shareCalls, equals(1));
        expect(sharePort.lastOriginRect?.isValidNonZero, isTrue);
        expect(
          find.byKey(const Key('abandon_dialog_export_feedback')),
          findsOneWidget,
        );
        expect(
          find.byType(ManualAbandonmentConfirmationDialog),
          findsOneWidget,
        );

        // Simulate CAS concurrency conflict: mutate the draft in SQLite/store while dialog is open!
        await draftStore.saveLocalDraft(
          draft.copyWith(
            title: 'Fraction Quiz Draft (Updated Concurrently)',
            updatedAt: nowUtc.add(const Duration(seconds: 5)),
          ),
        );

        // Tick checkbox and confirm -> MUST fail closed on CAS conflict, zero deletion!
        final confirmCheckbox = find.byKey(
          const Key('abandon_confirm_checkbox'),
        );
        await tester.ensureVisible(confirmCheckbox);
        await tester.pumpAndSettle();
        await tester.tap(confirmCheckbox);
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('abandon_dialog_confirm_button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('abandon_dialog_confirm_button')),
        );
        await tester.pumpAndSettle();

        expect(notifier.draftAbandonCalls, equals(1));
        expect(
          find.textContaining('Fraction Quiz Draft (Updated Concurrently)'),
          findsOneWidget,
        );
        expect(
          find.textContaining('local state changed before confirmation'),
          findsOneWidget,
        );

        // Now re-open dialog on the refreshed current draft and confirm abandonment cleanly
        await tester.scrollUntilVisible(
          abandonDraftBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(abandonDraftBtn);
        await tester.pumpAndSettle();
        await tester.ensureVisible(confirmCheckbox);
        await tester.pumpAndSettle();
        await tester.tap(confirmCheckbox);
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('abandon_dialog_confirm_button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('abandon_dialog_confirm_button')),
        );
        await tester.pumpAndSettle();

        expect(notifier.draftAbandonCalls, equals(2));
        expect(
          find.byKey(const Key('recovery_draft_card_draft-cas-and-delete')),
          findsNothing,
        );
        expect(find.byKey(const Key('recovery_empty_drafts')), findsOneWidget);
      },
    );
  });

  group('WP3 Accessibility & Responsive Layout (C1-29)', () {
    testWidgets(
      'C1-29 Tap targets >= 48x48dp, Semantics announcements, and zero RenderFlex overflow at 320px width + 2.0x text scale',
      (tester) async {
        final announcements = <String>[];
        tester.binding.defaultBinaryMessenger
            .setMockDecodedMessageHandler<dynamic>(
              SystemChannels.accessibility,
              (dynamic message) async {
                if (message is Map && message['type'] == 'announce') {
                  final data = message['data'];
                  if (data is Map && data['message'] is String) {
                    announcements.add(data['message'] as String);
                  }
                }
                return null;
              },
            );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger
              .setMockDecodedMessageHandler<dynamic>(
                SystemChannels.accessibility,
                null,
              );
        });

        final metaStore = mobile_mem.InMemoryMobileMetadataStore();
        final draftStore = mobile_mem.InMemoryLocalDraftStore(
          metadataStore: metaStore,
        );
        final cmdStore = mobile_mem.InMemoryPendingRewardCommandStore(
          metadataStore: metaStore,
        );
        await draftStore.saveLocalDraft(
          _makeDraft(
            id: 'draft-a11y-1',
            familyId: familyA.id.value,
            childId: childA.id.value,
            title:
                'Long Assessment Title For Accessibility And Narrow Viewport',
            now: nowUtc,
            actorUserId: actorA.userId,
          ),
        );
        await cmdStore.savePendingCommand(
          _makeCommand(
            id: 'cmd-a11y-1',
            familyId: familyA.id.value,
            childId: childA.id.value,
            now: nowUtc,
            recoveryState: CommandRecoveryState.quarantinedUnknownOutcome,
            dispatchState: CommandDispatchState.possiblyDispatched,
          ),
        );

        final notifier = _ControlledContainmentNotifier(verifiedParentState());
        final childRepo = _ReadOnlySpyChildRepository([childA]);

        // Set narrow 320x568 physical viewport with 1.0 DPR + 2.0x textScaler!
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appClockProvider.overrideWithValue(() => nowUtc),
              coldStartContainmentProvider.overrideWith(() => notifier),
              childProfileRepositoryProvider.overrideWithValue(childRepo),
              localMetadataStoreProvider.overrideWithValue(metaStore),
              localDraftStoreProvider.overrideWithValue(draftStore),
              pendingRewardCommandStoreProvider.overrideWithValue(cmdStore),
              createTestExportCacheManagerOverride(),
            ],
            child: MaterialApp(
              theme: AppTheme.light,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(2.0)),
                child: child!,
              ),
              home: const ParentRecoveryScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Zero RenderFlex overflow exceptions at 320px width + 2.0x text scale!
        expect(tester.takeException(), isNull);

        // Verify >= 48x48dp tap targets on key interactive controls
        for (final finder in [
          find.byKey(const Key('recovery_refresh_button')),
          find.ancestor(
            of: find.byKey(const Key('export_unsynced_work_button')),
            matching: find.byType(FilledButton),
          ),
          find.ancestor(
            of: find.byKey(const Key('export_server_family_data_button')),
            matching: find.byType(OutlinedButton),
          ),
          find.byKey(const Key('recovery_tab_drafts')),
          find.byKey(const Key('recovery_tab_commands')),
        ]) {
          if (finder.evaluate().isEmpty) {
            await tester.scrollUntilVisible(
              finder,
              200,
              scrollable: find.byType(Scrollable).first,
            );
            await tester.pumpAndSettle();
          }
          final size = tester.getSize(finder);
          expect(
            size.width,
            greaterThanOrEqualTo(48.0),
            reason: 'Tap target width must be >= 48dp for $finder',
          );
          expect(
            size.height,
            greaterThanOrEqualTo(48.0),
            reason: 'Tap target height must be >= 48dp for $finder',
          );
        }

        // Scroll to card actions & verify >= 48x48dp tap targets + live announcement
        final keepA11yBtn = find.byKey(const Key('keep_draft_draft-a11y-1'));
        await tester.scrollUntilVisible(
          keepA11yBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(tester.getSize(keepA11yBtn).height, greaterThanOrEqualTo(48.0));
        await tester.tap(keepA11yBtn);
        await tester.pumpAndSettle();
        expect(announcements, isNotEmpty);

        // Open confirmation dialog at 320px + 2.0x text scale -> zero overflow!
        final abandonA11yBtn = find.byKey(
          const Key('abandon_draft_draft-a11y-1'),
        );
        await tester.scrollUntilVisible(
          abandonA11yBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(abandonA11yBtn);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester
              .getSize(find.byKey(const Key('abandon_dialog_cancel_button')))
              .height,
          greaterThanOrEqualTo(48.0),
        );
        expect(
          tester
              .getSize(find.byKey(const Key('abandon_dialog_confirm_button')))
              .height,
          greaterThanOrEqualTo(48.0),
        );

        // Close dialog & verify commands tab at 320px + 2.0x text scale -> zero overflow!
        await tester.ensureVisible(
          find.byKey(const Key('abandon_dialog_cancel_button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('abandon_dialog_cancel_button')));
        await tester.pumpAndSettle();

        final commandsTab = find.byKey(const Key('recovery_tab_commands'));
        await tester.scrollUntilVisible(
          commandsTab,
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.drag(find.byType(TabBar), const Offset(-260, 0));
        await tester.pumpAndSettle();
        await tester.tap(commandsTab);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  });
}
