import 'dart:math';

import 'package:learnward_application/learnward_application.dart';

/// In-memory implementation of [PendingRewardCommandStore] for fast unit/widget tests.
final class InMemoryPendingRewardCommandStore
    implements PendingRewardCommandStore {
  InMemoryPendingRewardCommandStore({this.metadataStore});

  final LocalMetadataStore? metadataStore;
  final Map<String, PendingRewardCommand> _commands = {};

  static String _generateLeaseToken() {
    final random = Random.secure();
    final values = List<int>.generate(16, (i) => random.nextInt(256));
    values[6] = (values[6] & 0x0f) | 0x40;
    values[8] = (values[8] & 0x3f) | 0x80;
    final hex = values.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20, 32)}';
  }

  bool _isLeaseAvailable(PendingRewardCommand cmd, DateTime effectiveNow) {
    final isUnclaimed = cmd.leaseToken == null && cmd.leaseExpiresAt == null;
    final isExpired =
        cmd.leaseToken != null &&
        cmd.leaseExpiresAt != null &&
        !cmd.leaseExpiresAt!.isAfter(effectiveNow);
    return isUnclaimed || isExpired;
  }

  /// Injects a raw command directly into the in-memory map for testing malformed records.
  void seedRawCommand(PendingRewardCommand command) {
    _commands[command.commandId] = command;
  }

  @override
  Future<RegisterFreshCommandResult> registerFreshCommand({
    required PendingRewardCommand command,
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    for (final existing in _commands.values) {
      final bool matchesTarget;
      if (command.operation == RewardCommandOperation.fulfillReward ||
          command.operation == RewardCommandOperation.cancelReward) {
        matchesTarget =
            existing.familyId == command.familyId &&
            existing.redemptionId == command.redemptionId &&
            (existing.operation == RewardCommandOperation.fulfillReward ||
                existing.operation == RewardCommandOperation.cancelReward);
      } else {
        matchesTarget =
            existing.familyId == command.familyId &&
            existing.operation == command.operation &&
            (command.childId == null || existing.childId == command.childId) &&
            (command.operation != RewardCommandOperation.redeemReward ||
                existing.rewardId == command.rewardId);
      }

      if (matchesTarget && existing.isUnresolved) {
        return PreexistingCommandFound(existing);
      }
    }

    _commands[command.commandId] = command.copyWith(
      createdAt: effectiveNow,
      nextAttemptAt: command.nextAttemptAt?.toUtc(),
      leaseToken: null,
      leaseExpiresAt: null,
    );
    return FreshCommandRegistered(command);
  }

  @override
  Future<void> savePendingCommand(
    PendingRewardCommand command, {
    DateTime? now,
  }) async {
    final hasPartialLease =
        (command.leaseToken != null && command.leaseExpiresAt == null) ||
        (command.leaseToken == null && command.leaseExpiresAt != null);
    if (hasPartialLease) {
      throw ArgumentError(
        'Cannot save pending command ${command.commandId}: partial lease metadata '
        '(leaseToken=${command.leaseToken}, leaseExpiresAt=${command.leaseExpiresAt})',
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final existing = _commands[command.commandId];

    if (existing == null) {
      _commands[command.commandId] = command.copyWith(
        createdAt: command.createdAt.toUtc(),
        nextAttemptAt: command.nextAttemptAt?.toUtc(),
        leaseToken: null,
        leaseExpiresAt: null,
      );
      return;
    }

    // HIGH 1: Existing command identity must be immutable
    final isSameIdentity =
        existing.operation == command.operation &&
        existing.familyId == command.familyId &&
        existing.childId == command.childId &&
        existing.rewardId == command.rewardId &&
        existing.redemptionId == command.redemptionId &&
        existing.cancellationReason == command.cancellationReason &&
        existing.actorUserId == command.actorUserId &&
        existing.actorRole == command.actorRole;

    if (!isSameIdentity) {
      throw StateError(
        'Cannot mutate immutable identity fields of existing pending command ${command.commandId}',
      );
    }

    // Active lease protection
    final hasActiveLease =
        existing.leaseToken != null &&
        existing.leaseExpiresAt != null &&
        existing.leaseExpiresAt!.isAfter(effectiveNow);
    if (hasActiveLease) {
      throw StateError(
        'Cannot overwrite pending command ${command.commandId}: held by an active lease',
      );
    }

    // MEDIUM: Malformed lease check (fail closed on malformed existing lease)
    final isMalformedLease =
        (existing.leaseToken != null && existing.leaseExpiresAt == null) ||
        (existing.leaseToken == null && existing.leaseExpiresAt != null);
    if (isMalformedLease) {
      throw StateError(
        'Cannot overwrite pending command ${command.commandId}: existing lease is malformed',
      );
    }

    // HIGH 2: Irreversible dispatch provenance & legacy quarantine checks
    if (existing.dispatchState == CommandDispatchState.unknownLegacy) {
      throw StateError(
        'Cannot overwrite pending command ${command.commandId}: record is quarantined as unknown_legacy',
      );
    }
    if (existing.dispatchState == CommandDispatchState.confirmedCommitted) {
      throw StateError(
        'Cannot overwrite pending command ${command.commandId}: record is already confirmed_committed',
      );
    }
    if (existing.recoveryState ==
        CommandRecoveryState.quarantinedUnknownOutcome) {
      throw StateError(
        'Cannot overwrite pending command ${command.commandId}: record is quarantined',
      );
    }
    if (existing.recoveryState == CommandRecoveryState.pendingOriginalActor) {
      throw StateError(
        'Cannot overwrite pending command ${command.commandId}: record is paused for original actor',
      );
    }
    if (existing.recoveryState == CommandRecoveryState.terminalError) {
      throw StateError(
        'Cannot overwrite pending command ${command.commandId}: record is in terminal_error',
      );
    }

    // Allowed forward transition:
    // If possibly_dispatched, never regress to never_dispatched.
    final updatedDispatchState =
        existing.dispatchState == CommandDispatchState.possiblyDispatched
        ? CommandDispatchState.possiblyDispatched
        : command.dispatchState;

    _commands[command.commandId] = existing.copyWith(
      dispatchState: updatedDispatchState,
      nextAttemptAt: command.nextAttemptAt?.toUtc() ?? existing.nextAttemptAt,
      lastErrorMessage: command.lastErrorMessage ?? existing.lastErrorMessage,
      leaseToken: null,
      leaseExpiresAt: null,
    );
  }

  @override
  Future<PendingRewardCommand?> getPendingCommand(String commandId) async {
    return _commands[commandId];
  }

  @override
  Future<PendingRewardCommand?> findPendingSpinCommand({
    required String familyId,
    required String childId,
    CommandRecoveryState? recoveryState = CommandRecoveryState.active,
    String? actorUserId,
  }) async {
    for (final cmd in _commands.values.toList().reversed) {
      if (cmd.operation == RewardCommandOperation.spinWheel &&
          cmd.familyId == familyId &&
          cmd.childId == childId &&
          (recoveryState == null || cmd.recoveryState == recoveryState) &&
          (actorUserId == null || cmd.actorUserId == actorUserId)) {
        return cmd;
      }
    }
    return null;
  }

  @override
  Future<PendingRewardCommand?> findPendingRedeemCommand({
    required String familyId,
    required String childId,
    required String rewardId,
    CommandRecoveryState? recoveryState = CommandRecoveryState.active,
    String? actorUserId,
  }) async {
    for (final cmd in _commands.values.toList().reversed) {
      if (cmd.operation == RewardCommandOperation.redeemReward &&
          cmd.familyId == familyId &&
          cmd.childId == childId &&
          cmd.rewardId == rewardId &&
          (recoveryState == null || cmd.recoveryState == recoveryState) &&
          (actorUserId == null || cmd.actorUserId == actorUserId)) {
        return cmd;
      }
    }
    return null;
  }

  @override
  Future<PendingRewardCommand?> findPendingRedemptionCommand({
    required RewardCommandOperation operation,
    required String redemptionId,
    CommandRecoveryState? recoveryState = CommandRecoveryState.active,
    String? actorUserId,
  }) async {
    for (final cmd in _commands.values.toList().reversed) {
      if (cmd.operation == operation &&
          cmd.redemptionId == redemptionId &&
          (recoveryState == null || cmd.recoveryState == recoveryState) &&
          (actorUserId == null || cmd.actorUserId == actorUserId)) {
        return cmd;
      }
    }
    return null;
  }

  @override
  Future<List<PendingRewardCommand>> listPendingCommands({
    String? familyId,
    String? childId,
    CommandRecoveryState? recoveryState,
    CommandDispatchState? dispatchState,
  }) async {
    final list = _commands.values.where((cmd) {
      if (familyId != null && cmd.familyId != familyId) return false;
      if (childId != null && cmd.childId != childId) return false;
      if (recoveryState != null && cmd.recoveryState != recoveryState) {
        return false;
      }
      if (dispatchState != null && cmd.dispatchState != dispatchState) {
        return false;
      }
      return true;
    }).toList();
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  @override
  Future<void> deletePendingCommand(String commandId) async {
    final cmd = _commands[commandId];
    if (cmd == null) return;
    if (cmd.leaseToken == null && cmd.leaseExpiresAt == null) {
      _commands.remove(commandId);
    }
  }

  // ---------------------------------------------------------------------------
  // PHASE 6 SLICE 4A-0: ATOMIC CAS STORE OPERATIONS & FENCING
  // ---------------------------------------------------------------------------

  static bool _isOperationEligible(PendingRewardCommand cmd) {
    if (cmd.operation == RewardCommandOperation.spinWheel ||
        cmd.operation == RewardCommandOperation.redeemReward) {
      return true;
    }
    if (cmd.operation == RewardCommandOperation.fulfillReward) {
      return cmd.childId != null &&
          cmd.childId!.trim().isNotEmpty &&
          cmd.redemptionId != null &&
          cmd.redemptionId!.trim().isNotEmpty &&
          cmd.cancellationReason == null &&
          (cmd.actorRole == 'owner' || cmd.actorRole == 'parent');
    }
    if (cmd.operation == RewardCommandOperation.cancelReward) {
      return cmd.childId != null &&
          cmd.childId!.trim().isNotEmpty &&
          cmd.redemptionId != null &&
          cmd.redemptionId!.trim().isNotEmpty &&
          cmd.cancellationReason != null &&
          cmd.cancellationReason!.trim().length >= 2 &&
          (cmd.actorRole == 'owner' || cmd.actorRole == 'parent');
    }
    return false;
  }

  @override
  Future<String?> acquireClaim({
    required String commandId,
    required String actorUserId,
    required Duration leaseDuration,
    DateTime? now,
    String? overrideLeaseToken,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final cmd = _commands[commandId];
    if (cmd == null) return null;

    if (cmd.actorUserId != actorUserId) return null;
    if (cmd.recoveryState != CommandRecoveryState.active) return null;
    if (!_isOperationEligible(cmd)) {
      return null;
    }
    if (cmd.dispatchState != CommandDispatchState.neverDispatched &&
        cmd.dispatchState != CommandDispatchState.possiblyDispatched &&
        cmd.dispatchState != CommandDispatchState.confirmedCommitted) {
      return null;
    }
    if (cmd.nextAttemptAt != null && cmd.nextAttemptAt!.isAfter(effectiveNow)) {
      return null;
    }
    if (!_isLeaseAvailable(cmd, effectiveNow)) {
      return null;
    }

    final newLeaseToken = overrideLeaseToken ?? _generateLeaseToken();
    final leaseExpiresAt = effectiveNow.add(leaseDuration);

    _commands[commandId] = cmd.copyWith(
      leaseToken: newLeaseToken,
      leaseExpiresAt: leaseExpiresAt,
    );
    return newLeaseToken;
  }

  @override
  Future<bool> releaseClaim({
    required String commandId,
    required String leaseToken,
    required DateTime nextAttemptAt,
    String? lastErrorMessage,
  }) async {
    final cmd = _commands[commandId];
    if (cmd == null) return false;
    if (cmd.leaseToken != leaseToken) return false;

    _commands[commandId] = cmd.copyWith(
      retryCount: cmd.retryCount + 1,
      nextAttemptAt: nextAttemptAt.toUtc(),
      lastErrorMessage: lastErrorMessage,
      leaseToken: null,
      leaseExpiresAt: null,
    );
    return true;
  }

  @override
  Future<bool> markPossiblyDispatched({
    required String commandId,
    required String leaseToken,
    required String authenticatedActorId,
    required DateTime now,
  }) async {
    final effectiveNow = now.toUtc();
    final cmd = _commands[commandId];
    if (cmd == null) return false;
    if (cmd.leaseToken != leaseToken) return false;
    if (cmd.leaseExpiresAt == null ||
        !cmd.leaseExpiresAt!.isAfter(effectiveNow)) {
      return false;
    }
    if (cmd.actorUserId != authenticatedActorId) return false;
    if (cmd.recoveryState != CommandRecoveryState.active) return false;
    if (!_isOperationEligible(cmd)) {
      return false;
    }
    if (cmd.dispatchState != CommandDispatchState.neverDispatched &&
        cmd.dispatchState != CommandDispatchState.possiblyDispatched) {
      return false;
    }

    final String? nextLastErrorMessage;
    if (cmd.lastErrorMessage != null &&
        cmd.lastErrorMessage!.startsWith('[UNVERIFIED_TARGET_MISS:')) {
      nextLastErrorMessage = null;
    } else {
      nextLastErrorMessage = cmd.lastErrorMessage;
    }

    _commands[commandId] = cmd.copyWith(
      dispatchState: CommandDispatchState.possiblyDispatched,
      lastErrorMessage: nextLastErrorMessage,
    );
    return true;
  }

  @override
  Future<bool> completeCommand({
    required String commandId,
    required String leaseToken,
  }) async {
    final cmd = _commands[commandId];
    if (cmd == null) return false;
    if (cmd.leaseToken != leaseToken) return false;

    _commands.remove(commandId);
    return true;
  }

  @override
  Future<bool> transitionRecoveryState({
    required String commandId,
    required String leaseToken,
    required CommandRecoveryState newState,
    String? lastErrorMessage,
  }) async {
    final cmd = _commands[commandId];
    if (cmd == null) return false;
    if (cmd.leaseToken != leaseToken) return false;

    _commands[commandId] = cmd.copyWith(
      recoveryState: newState,
      lastErrorMessage: lastErrorMessage,
      leaseToken: null,
      leaseExpiresAt: null,
    );
    return true;
  }

  @override
  Future<bool> pauseMismatchedActorCommand({
    required String commandId,
    required String familyId,
    required String authenticatedActorId,
    String? mismatchReason,
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final cmd = _commands[commandId];
    if (cmd == null) return false;

    if (cmd.familyId != familyId) return false;
    if (cmd.actorUserId == null || cmd.actorUserId == authenticatedActorId) {
      return false;
    }
    if (cmd.recoveryState != CommandRecoveryState.active) return false;
    if (!_isOperationEligible(cmd)) {
      return false;
    }
    if (cmd.dispatchState != CommandDispatchState.neverDispatched &&
        cmd.dispatchState != CommandDispatchState.possiblyDispatched &&
        cmd.dispatchState != CommandDispatchState.confirmedCommitted) {
      return false;
    }
    if (!_isLeaseAvailable(cmd, effectiveNow)) {
      return false;
    }

    _commands[commandId] = cmd.copyWith(
      recoveryState: CommandRecoveryState.pendingOriginalActor,
      lastErrorMessage: mismatchReason,
      leaseToken: null,
      leaseExpiresAt: null,
    );
    return true;
  }

  @override
  Future<bool> resumeOriginalActorCommand({
    required String commandId,
    required String familyId,
    required String authenticatedActorId,
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final cmd = _commands[commandId];
    if (cmd == null) return false;

    if (cmd.familyId != familyId) return false;
    if (cmd.actorUserId != authenticatedActorId) return false;
    if (cmd.recoveryState != CommandRecoveryState.pendingOriginalActor) {
      return false;
    }
    if (!_isOperationEligible(cmd)) {
      return false;
    }
    if (cmd.dispatchState != CommandDispatchState.neverDispatched &&
        cmd.dispatchState != CommandDispatchState.possiblyDispatched &&
        cmd.dispatchState != CommandDispatchState.confirmedCommitted) {
      return false;
    }
    if (!_isLeaseAvailable(cmd, effectiveNow)) {
      return false;
    }

    _commands[commandId] = cmd.copyWith(
      recoveryState: CommandRecoveryState.active,
      lastErrorMessage: null,
      leaseToken: null,
      leaseExpiresAt: null,
    );
    return true;
  }

  @override
  Future<List<PendingRewardCommand>> listClaimableCommands({
    required String actorUserId,
    required int limit,
    DateTime? now,
    String? familyId,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final list = _commands.values.where((cmd) {
      if (familyId != null && cmd.familyId != familyId) return false;
      if (cmd.actorUserId != actorUserId) return false;
      if (cmd.recoveryState != CommandRecoveryState.active) return false;
      if (!_isOperationEligible(cmd)) {
        return false;
      }
      if (cmd.dispatchState != CommandDispatchState.neverDispatched &&
          cmd.dispatchState != CommandDispatchState.possiblyDispatched &&
          cmd.dispatchState != CommandDispatchState.confirmedCommitted) {
        return false;
      }
      if (cmd.nextAttemptAt != null &&
          cmd.nextAttemptAt!.isAfter(effectiveNow)) {
        return false;
      }
      if (!_isLeaseAvailable(cmd, effectiveNow)) {
        return false;
      }
      return true;
    }).toList();

    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return list.take(limit).toList();
  }

  @override
  Future<List<PendingRewardCommand>> listMismatchedActiveCommands({
    required String familyId,
    required String authenticatedActorId,
    required int limit,
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final list = _commands.values.where((cmd) {
      if (cmd.familyId != familyId) return false;
      if (cmd.actorUserId == null || cmd.actorUserId == authenticatedActorId) {
        return false;
      }
      if (cmd.recoveryState != CommandRecoveryState.active) return false;
      if (!_isOperationEligible(cmd)) {
        return false;
      }
      if (cmd.dispatchState != CommandDispatchState.neverDispatched &&
          cmd.dispatchState != CommandDispatchState.possiblyDispatched &&
          cmd.dispatchState != CommandDispatchState.confirmedCommitted) {
        return false;
      }
      if (!_isLeaseAvailable(cmd, effectiveNow)) {
        return false;
      }
      return true;
    }).toList();

    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return list.take(limit).toList();
  }

  @override
  Future<List<PendingRewardCommand>> listPausedOriginalActorCommands({
    required String familyId,
    required String authenticatedActorId,
    required int limit,
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final list = _commands.values.where((cmd) {
      if (cmd.familyId != familyId) return false;
      if (cmd.actorUserId != authenticatedActorId) return false;
      if (cmd.recoveryState != CommandRecoveryState.pendingOriginalActor) {
        return false;
      }
      if (!_isOperationEligible(cmd)) {
        return false;
      }
      if (cmd.dispatchState != CommandDispatchState.neverDispatched &&
          cmd.dispatchState != CommandDispatchState.possiblyDispatched &&
          cmd.dispatchState != CommandDispatchState.confirmedCommitted) {
        return false;
      }
      if (!_isLeaseAvailable(cmd, effectiveNow)) {
        return false;
      }
      return true;
    }).toList();

    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return list.take(limit).toList();
  }

  @override
  Future<CommandAbandonmentOutcome> abandonCommandAtomically({
    required String commandId,
    required String verifiedFamilyId,
    required String authenticatedActorId,
    required PendingRewardCommand expectedCommand,
    required int commitFenceEpoch,
    required DateTime now,
    bool Function()? preCommitGuard,
    Future<void> Function()? onBeforePreCommitGuard,
    Future<void> Function()? onAfterGuardBeforeCommit,
  }) async {
    final effectiveNow = now.toUtc();
    final current = _commands[commandId];
    final blocked = evaluateCommandManualAbandonmentPreconditions(
      commandId: commandId,
      verifiedFamilyId: verifiedFamilyId,
      authenticatedActorId: authenticatedActorId,
      current: current,
      expectedCommand: expectedCommand,
    );
    if (blocked != null) return blocked;

    if (onBeforePreCommitGuard != null) {
      await onBeforePreCommitGuard();
    }
    if (preCommitGuard != null && !preCommitGuard()) {
      return CommandAbandonmentOutcome(
        status: AbandonmentStatus.abortedPreCommitGuard,
        commandId: commandId,
        reason: 'Command abandonment aborted by preCommitGuard.',
      );
    }

    final recheck = evaluateCommandManualAbandonmentPreconditions(
      commandId: commandId,
      verifiedFamilyId: verifiedFamilyId,
      authenticatedActorId: authenticatedActorId,
      current: _commands[commandId],
      expectedCommand: expectedCommand,
    );
    if (recheck != null) return recheck;

    final removed = _commands.remove(commandId)!;
    final auditId = _generateLeaseToken();
    final store = metadataStore;
    if (store != null) {
      final nextLog =
          ManualRecoveryAuditLogV1.parseOrEmpty(
            await store.readMetadata(
              EvidenceGcMetadataKeys.lastManualRecoveryAuditV1,
            ),
          ).append(
            ManualRecoveryAuditEntry(
              auditId: auditId,
              recordType: 'command',
              recordId: commandId,
              familyId: verifiedFamilyId,
              actorUserId: authenticatedActorId,
              reason:
                  removed.recoveryState == CommandRecoveryState.terminalError
                  ? 'pre_dispatch_terminal_error'
                  : 'confirmed_committed_local_cache',
              commitFenceEpoch: commitFenceEpoch,
              abandonedAtUtc: effectiveNow,
            ),
          );
      await store.writeMetadata(
        key: EvidenceGcMetadataKeys.lastManualRecoveryAuditV1,
        value: nextLog.toJsonString(),
        updatedAt: effectiveNow,
      );
    }

    if (onAfterGuardBeforeCommit != null) {
      await onAfterGuardBeforeCommit();
    }

    return CommandAbandonmentOutcome(
      status: AbandonmentStatus.abandoned,
      commandId: commandId,
      auditId: auditId,
    );
  }
}
