import 'dart:convert';

import 'local_draft_store.dart';

/// Canonical `local_metadata_entries` keys for Slice 4C-1 evidence GC,
/// lifetime path retirement, and redacted manual recovery audit.
abstract final class EvidenceGcMetadataKeys {
  /// Durable active GC tombstones & typed tickets (`PendingEvidenceGcV1`).
  static const String pendingEvidenceGcV1 = 'pending_evidence_gc_v1';

  /// Permanent, non-evicting retired-path ledger (`RetiredEvidencePathsV1`).
  static const String retiredEvidencePathsV1 = 'retired_evidence_paths_v1';

  /// Redacted 25-entry ring buffer of manual abandonment audits.
  static const String lastManualRecoveryAuditV1 =
      'last_manual_recovery_audit_v1';
}

/// Non-evicting capacity policy governing `retired_evidence_paths_v1` and
/// slot reservation across `pending_evidence_gc_v1` (`C1-I13`, `C1-I14`, `R44-05`).
///
/// Automatic age-based, TTL-based, count-based, or FIFO/LRU compaction is
/// strictly prohibited. When capacity is exhausted, GC fails closed with
/// `deferredCapacityBlocked`, evicts zero entries, and executes zero unlinks.
final class EvidenceGcLedgerPolicy {
  const EvidenceGcLedgerPolicy({
    this.maxRetiredEntries = defaultMaxRetiredEntries,
    this.maxRetiredPayloadBytes = defaultMaxRetiredPayloadBytes,
  }) : assert(maxRetiredEntries > 0),
       assert(maxRetiredPayloadBytes > 0);

  /// Production maximum distinct retired path identities (`docs/27 §5.3.3a`).
  static const int defaultMaxRetiredEntries = 5000;

  /// Production maximum UTF-8 JSON payload size (`2 MiB`, `docs/27 §5.3.3a`).
  static const int defaultMaxRetiredPayloadBytes = 2 * 1024 * 1024;

  final int maxRetiredEntries;
  final int maxRetiredPayloadBytes;
}

/// Thrown fail-closed when persisted GC or retired-path ledger JSON in
/// `local_metadata_entries` is corrupt or unreadable.
final class EvidenceGcLedgerCorruptException implements Exception {
  const EvidenceGcLedgerCorruptException(this.key, this.message);

  final String key;
  final String message;

  @override
  String toString() => 'EvidenceGcLedgerCorruptException($key): $message';
}

/// Normalized path identity used consistently across GC tickets, retired-path
/// ledger entries, reference counting, and draft writer fencing (`docs/27 §5.3.1`).
final class EvidencePathIdentity {
  const EvidencePathIdentity({
    required this.canonicalAbsolutePath,
    this.confinedRelativePath,
    this.resolvedAbsolutePath,
  });

  /// Normalized POSIX path relative to `draft_evidence/` when confined, or `null`.
  final String? confinedRelativePath;

  /// Lexically normalized path string (forward-slash canonicalized).
  final String canonicalAbsolutePath;

  /// Symlink-resolved canonical absolute path when verified on disk, or `null`.
  final String? resolvedAbsolutePath;

  /// Canonical deduplication key (case-folded for cross-platform safety).
  String get dedupKey {
    if (confinedRelativePath != null && confinedRelativePath!.isNotEmpty) {
      return 'rel:${confinedRelativePath!.toLowerCase()}';
    }
    if (resolvedAbsolutePath != null && resolvedAbsolutePath!.isNotEmpty) {
      return 'res:${resolvedAbsolutePath!.toLowerCase()}';
    }
    return 'abs:${canonicalAbsolutePath.toLowerCase()}';
  }

  /// Two path identities refer to the same managed evidence file iff ANY of
  /// their normalized `{confinedRelativePath, canonicalAbsolutePath, resolvedAbsolutePath}`
  /// components match (`docs/27 §5.3.1`).
  bool matches(EvidencePathIdentity other) {
    final relA = _normCmp(confinedRelativePath);
    final relB = _normCmp(other.confinedRelativePath);
    if (relA != null && relB != null && relA == relB) {
      return true;
    }

    final absA = _normCmp(canonicalAbsolutePath);
    final absB = _normCmp(other.canonicalAbsolutePath);
    final resA = _normCmp(resolvedAbsolutePath);
    final resB = _normCmp(other.resolvedAbsolutePath);

    final setA = <String>{?absA, ?resA};
    final setB = <String>{?absB, ?resB};
    for (final item in setA) {
      if (setB.contains(item)) {
        return true;
      }
    }
    return false;
  }

  static String? _normCmp(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    return trimmed.toLowerCase();
  }

  @override
  String toString() =>
      'EvidencePathIdentity(rel: $confinedRelativePath, abs: $canonicalAbsolutePath, res: $resolvedAbsolutePath)';
}

/// Pure-Dart path normalizer establishing identical path-identity comparisons
/// across `pending_evidence_gc_v1`, `retired_evidence_paths_v1`,
/// `countDraftReferencesToFile`, and all draft writers (`docs/27 §5.3.1`).
abstract final class EvidencePathNormalizer {
  static const String managedDirSegment = 'draft_evidence';

  /// Lexically normalizes [rawPath] using POSIX `/` separators, resolving `.`
  /// and `..` segments and normalizing Windows drive prefixes (`C:/...`).
  static String canonicalizeLexicalPath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return '';

    var normalized = trimmed.replaceAll(r'\', '/');

    // Detect Windows drive prefix (e.g. "C:/..." or "c:/...")
    String prefix = '';
    if (normalized.length >= 2 &&
        _isAsciiLetter(normalized.codeUnitAt(0)) &&
        normalized.codeUnitAt(1) == 0x3A /* ':' */ ) {
      final drive = normalized[0].toLowerCase();
      if (normalized.length >= 3 && normalized[2] == '/') {
        prefix = '$drive:/';
        normalized = normalized.substring(3);
      } else {
        prefix = '$drive:';
        normalized = normalized.substring(2);
      }
    } else if (normalized.startsWith('//')) {
      // UNC or double-slash root
      prefix = '//';
      normalized = normalized.replaceFirst(RegExp(r'^/+'), '');
    } else if (normalized.startsWith('/')) {
      prefix = '/';
      normalized = normalized.substring(1);
    }

    final isAbsolute = prefix.isNotEmpty;
    final segments = <String>[];
    for (final rawSeg in normalized.split('/')) {
      if (rawSeg.isEmpty || rawSeg == '.') {
        continue;
      }
      if (rawSeg == '..') {
        if (segments.isNotEmpty && segments.last != '..') {
          segments.removeLast();
        } else if (!isAbsolute) {
          segments.add('..');
        }
      } else {
        segments.add(rawSeg);
      }
    }

    if (segments.isEmpty) {
      if (prefix == '/') return '/';
      if (prefix.endsWith('/')) {
        return prefix.substring(0, prefix.length - 1);
      }
      return prefix;
    }

    return '$prefix${segments.join('/')}';
  }

  /// Extracts a strictly confined POSIX relative path inside `draft_evidence/`.
  ///
  /// When [evidenceDirectoryPath] is provided, [rawPath] MUST lexically lie
  /// strictly inside that directory. Otherwise, falls back to extracting the
  /// strictly confined subpath after the final `/draft_evidence/` segment.
  /// Returns `null` if the path escapes, is empty, or is not confined.
  static String? extractConfinedRelativePath(
    String rawPath, {
    String? evidenceDirectoryPath,
  }) {
    final canonicalFile = canonicalizeLexicalPath(rawPath);
    if (canonicalFile.isEmpty) return null;

    if (evidenceDirectoryPath != null &&
        evidenceDirectoryPath.trim().isNotEmpty) {
      final canonicalDir = canonicalizeLexicalPath(evidenceDirectoryPath);
      if (canonicalDir.isEmpty) return null;
      final dirLower = canonicalDir.toLowerCase();
      final fileLower = canonicalFile.toLowerCase();
      final prefixWithSlash = dirLower.endsWith('/') ? dirLower : '$dirLower/';
      if (!fileLower.startsWith(prefixWithSlash)) {
        return null;
      }
      final relative = canonicalFile.substring(prefixWithSlash.length);
      return _validateRelativeSubpath(relative);
    }

    const marker = '/$managedDirSegment/';
    final lower = canonicalFile.toLowerCase();
    final idx = lower.lastIndexOf(marker);
    if (idx >= 0) {
      final relative = canonicalFile.substring(idx + marker.length);
      return _validateRelativeSubpath(relative);
    }
    if (lower.startsWith('$managedDirSegment/')) {
      final relative = canonicalFile.substring(managedDirSegment.length + 1);
      return _validateRelativeSubpath(relative);
    }
    return null;
  }

  /// Produces a unified [EvidencePathIdentity] for [rawPath].
  static EvidencePathIdentity normalize(
    String rawPath, {
    String? evidenceDirectoryPath,
    String? resolvedAbsolutePath,
  }) {
    final canonical = canonicalizeLexicalPath(rawPath);
    final resolved =
        resolvedAbsolutePath != null && resolvedAbsolutePath.trim().isNotEmpty
        ? canonicalizeLexicalPath(resolvedAbsolutePath)
        : null;
    final relative =
        extractConfinedRelativePath(
          resolved ?? canonical,
          evidenceDirectoryPath: evidenceDirectoryPath,
        ) ??
        extractConfinedRelativePath(
          canonical,
          evidenceDirectoryPath: evidenceDirectoryPath,
        );
    return EvidencePathIdentity(
      canonicalAbsolutePath: canonical,
      confinedRelativePath: relative,
      resolvedAbsolutePath: resolved,
    );
  }

  /// Whether [pathA] and [pathB] refer to the same normalized evidence identity.
  static bool pathsMatch(
    String pathA,
    String pathB, {
    String? evidenceDirectoryPath,
  }) {
    if (pathA.trim().isEmpty || pathB.trim().isEmpty) return false;
    final idA = normalize(pathA, evidenceDirectoryPath: evidenceDirectoryPath);
    final idB = normalize(pathB, evidenceDirectoryPath: evidenceDirectoryPath);
    return idA.matches(idB);
  }

  static String? _validateRelativeSubpath(String relative) {
    final trimmed = relative.trim();
    if (trimmed.isEmpty || trimmed.startsWith('/') || trimmed.endsWith('/')) {
      return null;
    }
    for (final seg in trimmed.split('/')) {
      if (seg.isEmpty || seg == '.' || seg == '..') {
        return null;
      }
    }
    return trimmed;
  }

  static bool _isAsciiLetter(int codeUnit) =>
      (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
      (codeUnit >= 0x61 && codeUnit <= 0x7A);
}

/// Lifecycle state of a SQLite-persisted [EvidenceGcTicketV1] (`docs/27 §5.3.2`).
enum EvidenceGcTicketStatus {
  tombstonedPendingUnlink('tombstoned_pending_unlink'),
  unlinkingInProgress('unlinking_in_progress');

  const EvidenceGcTicketStatus(this.wireValue);
  final String wireValue;

  static EvidenceGcTicketStatus? tryFromString(String? value) {
    for (final status in EvidenceGcTicketStatus.values) {
      if (status.wireValue == value) return status;
    }
    return null;
  }
}

/// Durable typed GC ticket stored in `local_metadata_entries['pending_evidence_gc_v1']`
/// (`C1-I13`, `C1-I14`, `R44-01`, `R44-02`, `R44-05`, `R46-01`).
final class EvidenceGcTicketV1 {
  /// Default durable ownership lease duration for an `unlinking_in_progress`
  /// ticket claim (`R46-01`).
  static const Duration defaultClaimLeaseDuration = Duration(minutes: 5);

  const EvidenceGcTicketV1({
    required this.ticketId,
    required this.confinedRelativePath,
    required this.canonicalAbsolutePath,
    this.resolvedAbsolutePath,
    required this.sourceDraftId,
    required this.sourceFamilyId,
    required this.abandonedByActorUserId,
    required this.commitFenceEpoch,
    required this.abandonmentAuditId,
    required this.status,
    this.retirementSlotReserved = true,
    required this.createdAtUtc,
    this.attemptCount = 0,
    this.lastAttemptAtUtc,
    this.claimOwnerWorkerId,
    this.claimProcessBootId,
    this.claimLeaseToken,
    this.claimFencingEpoch = 0,
    this.claimExpiresAtUtc,
  });

  final String ticketId;
  final String confinedRelativePath;
  final String canonicalAbsolutePath;
  final String? resolvedAbsolutePath;
  final String sourceDraftId;
  final String sourceFamilyId;
  final String abandonedByActorUserId;
  final int commitFenceEpoch;
  final String abandonmentAuditId;
  final EvidenceGcTicketStatus status;
  final bool retirementSlotReserved;
  final DateTime createdAtUtc;
  final int attemptCount;
  final DateTime? lastAttemptAtUtc;

  /// Durable unique worker instance ID holding the active `unlinking_in_progress`
  /// claim (`R46-01`).
  final String? claimOwnerWorkerId;

  /// Durable process/runtime boot ID of the worker holding the claim (`R46-01`).
  final String? claimProcessBootId;

  /// Unique per-claim lease token paired with [claimFencingEpoch] (`R46-01`).
  final String? claimLeaseToken;

  /// Strictly monotonic fencing epoch incremented on every SQLite CAS claim or
  /// post-crash takeover (`R46-01`). Preserved monotonically across reverts.
  final int claimFencingEpoch;

  /// Durable UTC lease expiration timestamp for the active claim (`R46-01`).
  final DateTime? claimExpiresAtUtc;

  /// Whether this ticket carries complete, verifiable durable claim ownership
  /// metadata required to evaluate safe concurrency vs post-crash recovery.
  bool get hasCompleteClaimOwnership =>
      claimOwnerWorkerId != null &&
      claimOwnerWorkerId!.trim().isNotEmpty &&
      claimProcessBootId != null &&
      claimProcessBootId!.trim().isNotEmpty &&
      claimLeaseToken != null &&
      claimLeaseToken!.trim().isNotEmpty &&
      claimExpiresAtUtc != null &&
      claimFencingEpoch > 0;

  EvidencePathIdentity get pathIdentity => EvidencePathIdentity(
    confinedRelativePath: confinedRelativePath,
    canonicalAbsolutePath: canonicalAbsolutePath,
    resolvedAbsolutePath: resolvedAbsolutePath,
  );

  EvidenceGcTicketV1 copyWith({
    EvidenceGcTicketStatus? status,
    String? resolvedAbsolutePath,
    bool? retirementSlotReserved,
    int? attemptCount,
    DateTime? lastAttemptAtUtc,
    String? claimOwnerWorkerId,
    String? claimProcessBootId,
    String? claimLeaseToken,
    int? claimFencingEpoch,
    DateTime? claimExpiresAtUtc,
    bool clearClaimOwnership = false,
  }) {
    return EvidenceGcTicketV1(
      ticketId: ticketId,
      confinedRelativePath: confinedRelativePath,
      canonicalAbsolutePath: canonicalAbsolutePath,
      resolvedAbsolutePath: resolvedAbsolutePath ?? this.resolvedAbsolutePath,
      sourceDraftId: sourceDraftId,
      sourceFamilyId: sourceFamilyId,
      abandonedByActorUserId: abandonedByActorUserId,
      commitFenceEpoch: commitFenceEpoch,
      abandonmentAuditId: abandonmentAuditId,
      status: status ?? this.status,
      retirementSlotReserved:
          retirementSlotReserved ?? this.retirementSlotReserved,
      createdAtUtc: createdAtUtc,
      attemptCount: attemptCount ?? this.attemptCount,
      lastAttemptAtUtc: lastAttemptAtUtc ?? this.lastAttemptAtUtc,
      claimOwnerWorkerId: clearClaimOwnership
          ? null
          : (claimOwnerWorkerId ?? this.claimOwnerWorkerId),
      claimProcessBootId: clearClaimOwnership
          ? null
          : (claimProcessBootId ?? this.claimProcessBootId),
      claimLeaseToken: clearClaimOwnership
          ? null
          : (claimLeaseToken ?? this.claimLeaseToken),
      claimFencingEpoch: claimFencingEpoch ?? this.claimFencingEpoch,
      claimExpiresAtUtc: clearClaimOwnership
          ? null
          : (claimExpiresAtUtc ?? this.claimExpiresAtUtc),
    );
  }

  Map<String, dynamic> toJson() => {
    'ticketId': ticketId,
    'confinedRelativePath': confinedRelativePath,
    'canonicalAbsolutePath': canonicalAbsolutePath,
    'resolvedAbsolutePath': resolvedAbsolutePath,
    'sourceDraftId': sourceDraftId,
    'sourceFamilyId': sourceFamilyId,
    'abandonedByActorUserId': abandonedByActorUserId,
    'commitFenceEpoch': commitFenceEpoch,
    'abandonmentAuditId': abandonmentAuditId,
    'status': status.wireValue,
    'retirementSlotReserved': retirementSlotReserved,
    'createdAtUtc': createdAtUtc.toUtc().toIso8601String(),
    'attemptCount': attemptCount,
    'lastAttemptAtUtc': lastAttemptAtUtc?.toUtc().toIso8601String(),
    'claimOwnerWorkerId': claimOwnerWorkerId,
    'claimProcessBootId': claimProcessBootId,
    'claimLeaseToken': claimLeaseToken,
    'claimFencingEpoch': claimFencingEpoch,
    'claimExpiresAtUtc': claimExpiresAtUtc?.toUtc().toIso8601String(),
  };

  static EvidenceGcTicketV1 fromJson(Map<String, dynamic> json) {
    final ticketId = _requireNonEmptyString(json, 'ticketId');
    final confinedRelativePath = _requireNonEmptyString(
      json,
      'confinedRelativePath',
    );
    final canonicalAbsolutePath = _requireNonEmptyString(
      json,
      'canonicalAbsolutePath',
    );
    final resolvedRaw = json['resolvedAbsolutePath'];
    final resolvedAbsolutePath = resolvedRaw == null
        ? null
        : (resolvedRaw is String && resolvedRaw.trim().isNotEmpty
              ? EvidencePathNormalizer.canonicalizeLexicalPath(resolvedRaw)
              : null);
    final sourceDraftId = _requireNonEmptyString(json, 'sourceDraftId');
    final sourceFamilyId = _requireNonEmptyString(json, 'sourceFamilyId');
    final abandonedByActorUserId = _requireNonEmptyString(
      json,
      'abandonedByActorUserId',
    );
    final commitFenceEpoch = json['commitFenceEpoch'];
    if (commitFenceEpoch is! int) {
      throw const FormatException('commitFenceEpoch must be an integer.');
    }
    final abandonmentAuditId = _requireNonEmptyString(
      json,
      'abandonmentAuditId',
    );
    final status = EvidenceGcTicketStatus.tryFromString(
      json['status'] as String?,
    );
    if (status == null) {
      throw FormatException('Invalid GC ticket status: ${json['status']}');
    }
    final retirementSlotReserved = json['retirementSlotReserved'];
    if (retirementSlotReserved is! bool) {
      throw const FormatException('retirementSlotReserved must be a boolean.');
    }
    final createdAtUtc = DateTime.parse(
      _requireNonEmptyString(json, 'createdAtUtc'),
    ).toUtc();
    final attemptCount = json['attemptCount'];
    if (attemptCount is! int || attemptCount < 0) {
      throw const FormatException(
        'attemptCount must be a non-negative integer.',
      );
    }
    final lastAttemptRaw = json['lastAttemptAtUtc'];
    final lastAttemptAtUtc = lastAttemptRaw == null
        ? null
        : DateTime.parse(lastAttemptRaw as String).toUtc();

    final claimOwnerWorkerId = _optionalNonEmptyString(
      json,
      'claimOwnerWorkerId',
    );
    final claimProcessBootId = _optionalNonEmptyString(
      json,
      'claimProcessBootId',
    );
    final claimLeaseToken = _optionalNonEmptyString(json, 'claimLeaseToken');
    final claimFencingRaw = json['claimFencingEpoch'];
    final int claimFencingEpoch;
    if (claimFencingRaw == null) {
      claimFencingEpoch = 0;
    } else if (claimFencingRaw is int && claimFencingRaw >= 0) {
      claimFencingEpoch = claimFencingRaw;
    } else {
      throw const FormatException(
        'claimFencingEpoch must be a non-negative integer.',
      );
    }
    final claimExpiresRaw = json['claimExpiresAtUtc'];
    final DateTime? claimExpiresAtUtc;
    if (claimExpiresRaw == null) {
      claimExpiresAtUtc = null;
    } else if (claimExpiresRaw is String && claimExpiresRaw.trim().isNotEmpty) {
      claimExpiresAtUtc = DateTime.parse(claimExpiresRaw).toUtc();
    } else {
      throw const FormatException(
        'claimExpiresAtUtc must be an ISO-8601 string or null.',
      );
    }

    final validatedRelative =
        EvidencePathNormalizer.extractConfinedRelativePath(
          '/${EvidencePathNormalizer.managedDirSegment}/$confinedRelativePath',
        );
    if (validatedRelative == null) {
      throw FormatException(
        'Invalid confinedRelativePath in GC ticket: $confinedRelativePath',
      );
    }

    return EvidenceGcTicketV1(
      ticketId: ticketId,
      confinedRelativePath: validatedRelative,
      canonicalAbsolutePath: EvidencePathNormalizer.canonicalizeLexicalPath(
        canonicalAbsolutePath,
      ),
      resolvedAbsolutePath: resolvedAbsolutePath,
      sourceDraftId: sourceDraftId,
      sourceFamilyId: sourceFamilyId,
      abandonedByActorUserId: abandonedByActorUserId,
      commitFenceEpoch: commitFenceEpoch,
      abandonmentAuditId: abandonmentAuditId,
      status: status,
      retirementSlotReserved: retirementSlotReserved,
      createdAtUtc: createdAtUtc,
      attemptCount: attemptCount,
      lastAttemptAtUtc: lastAttemptAtUtc,
      claimOwnerWorkerId: claimOwnerWorkerId,
      claimProcessBootId: claimProcessBootId,
      claimLeaseToken: claimLeaseToken,
      claimFencingEpoch: claimFencingEpoch,
      claimExpiresAtUtc: claimExpiresAtUtc,
    );
  }
}

/// Persisted container for `local_metadata_entries['pending_evidence_gc_v1']`.
final class PendingEvidenceGcV1 {
  const PendingEvidenceGcV1({this.schemaVersion = 1, this.tickets = const []});

  final int schemaVersion;
  final List<EvidenceGcTicketV1> tickets;

  static const PendingEvidenceGcV1 empty = PendingEvidenceGcV1();

  /// Parses [raw] strictly, throwing [EvidenceGcLedgerCorruptException] on any
  /// malformed non-null payload so callers fail closed rather than bypassing
  /// active GC tombstones.
  static PendingEvidenceGcV1 parseOrEmpty(String? raw) {
    if (raw == null) return empty;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const EvidenceGcLedgerCorruptException(
        EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        'Empty non-null payload in pending_evidence_gc_v1.',
      );
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Root JSON must be an object.');
      }
      if (decoded['schemaVersion'] != 1) {
        throw FormatException(
          'Unsupported schemaVersion: ${decoded['schemaVersion']}',
        );
      }
      final rawTickets = decoded['tickets'];
      if (rawTickets is! List<dynamic>) {
        throw const FormatException('tickets must be a JSON array.');
      }
      final parsed = <EvidenceGcTicketV1>[];
      for (final item in rawTickets) {
        if (item is! Map<String, dynamic>) {
          throw const FormatException('Ticket entry must be a JSON object.');
        }
        parsed.add(EvidenceGcTicketV1.fromJson(item));
      }
      return PendingEvidenceGcV1(
        schemaVersion: 1,
        tickets: List.unmodifiable(parsed),
      );
    } catch (e) {
      if (e is EvidenceGcLedgerCorruptException) rethrow;
      throw EvidenceGcLedgerCorruptException(
        EvidenceGcMetadataKeys.pendingEvidenceGcV1,
        'Failed parsing pending_evidence_gc_v1: $e',
      );
    }
  }

  EvidenceGcTicketV1? findByTicketId(String ticketId) {
    for (final ticket in tickets) {
      if (ticket.ticketId == ticketId) return ticket;
    }
    return null;
  }

  EvidenceGcTicketV1? findMatchingIdentity(EvidencePathIdentity identity) {
    for (final ticket in tickets) {
      if (ticket.pathIdentity.matches(identity)) {
        return ticket;
      }
    }
    return null;
  }

  bool matchesIdentity(EvidencePathIdentity identity) =>
      findMatchingIdentity(identity) != null;

  PendingEvidenceGcV1 addTicket(EvidenceGcTicketV1 ticket) =>
      PendingEvidenceGcV1(
        schemaVersion: 1,
        tickets: List.unmodifiable([...tickets, ticket]),
      );

  PendingEvidenceGcV1 replaceTicket(EvidenceGcTicketV1 updated) =>
      PendingEvidenceGcV1(
        schemaVersion: 1,
        tickets: List.unmodifiable([
          for (final t in tickets)
            if (t.ticketId == updated.ticketId) updated else t,
        ]),
      );

  PendingEvidenceGcV1 removeTicket(String ticketId) => PendingEvidenceGcV1(
    schemaVersion: 1,
    tickets: List.unmodifiable([
      for (final t in tickets)
        if (t.ticketId != ticketId) t,
    ]),
  );

  String toJsonString() => jsonEncode({
    'schemaVersion': schemaVersion,
    'tickets': [for (final t in tickets) t.toJson()],
  });
}

/// Permanent retired-path identity stored in
/// `local_metadata_entries['retired_evidence_paths_v1']` (`C1-I13`, `R44-05`).
final class RetiredEvidencePathEntry {
  const RetiredEvidencePathEntry({
    required this.confinedRelativePath,
    required this.canonicalAbsolutePath,
    this.resolvedAbsolutePath,
    required this.retiredAtUtc,
    required this.sourceTicketId,
    required this.sourceDraftId,
  });

  final String confinedRelativePath;
  final String canonicalAbsolutePath;
  final String? resolvedAbsolutePath;
  final DateTime retiredAtUtc;
  final String sourceTicketId;
  final String sourceDraftId;

  EvidencePathIdentity get pathIdentity => EvidencePathIdentity(
    confinedRelativePath: confinedRelativePath,
    canonicalAbsolutePath: canonicalAbsolutePath,
    resolvedAbsolutePath: resolvedAbsolutePath,
  );

  Map<String, dynamic> toJson() => {
    'confinedRelativePath': confinedRelativePath,
    'canonicalAbsolutePath': canonicalAbsolutePath,
    'resolvedAbsolutePath': resolvedAbsolutePath,
    'retiredAtUtc': retiredAtUtc.toUtc().toIso8601String(),
    'sourceTicketId': sourceTicketId,
    'sourceDraftId': sourceDraftId,
  };

  static RetiredEvidencePathEntry fromJson(Map<String, dynamic> json) {
    final confinedRelativePath = _requireNonEmptyString(
      json,
      'confinedRelativePath',
    );
    final canonicalAbsolutePath = _requireNonEmptyString(
      json,
      'canonicalAbsolutePath',
    );
    final resolvedRaw = json['resolvedAbsolutePath'];
    final resolvedAbsolutePath = resolvedRaw == null
        ? null
        : (resolvedRaw is String && resolvedRaw.trim().isNotEmpty
              ? EvidencePathNormalizer.canonicalizeLexicalPath(resolvedRaw)
              : null);
    final retiredAtUtc = DateTime.parse(
      _requireNonEmptyString(json, 'retiredAtUtc'),
    ).toUtc();
    final sourceTicketId = _requireNonEmptyString(json, 'sourceTicketId');
    final sourceDraftId = _requireNonEmptyString(json, 'sourceDraftId');

    final validatedRelative =
        EvidencePathNormalizer.extractConfinedRelativePath(
          '/${EvidencePathNormalizer.managedDirSegment}/$confinedRelativePath',
        );
    if (validatedRelative == null) {
      throw FormatException(
        'Invalid confinedRelativePath in retired ledger: $confinedRelativePath',
      );
    }

    return RetiredEvidencePathEntry(
      confinedRelativePath: validatedRelative,
      canonicalAbsolutePath: EvidencePathNormalizer.canonicalizeLexicalPath(
        canonicalAbsolutePath,
      ),
      resolvedAbsolutePath: resolvedAbsolutePath,
      retiredAtUtc: retiredAtUtc,
      sourceTicketId: sourceTicketId,
      sourceDraftId: sourceDraftId,
    );
  }
}

/// Strictly non-evicting, installation-lifetime retired-path ledger stored in
/// `local_metadata_entries['retired_evidence_paths_v1']` (`C1-I13`, `R44-05`).
///
/// Entries are NEVER pruned, compacted, or evicted by age or entry count.
final class RetiredEvidencePathsV1 {
  const RetiredEvidencePathsV1({
    this.schemaVersion = 1,
    this.entries = const [],
  });

  final int schemaVersion;
  final List<RetiredEvidencePathEntry> entries;

  static const RetiredEvidencePathsV1 empty = RetiredEvidencePathsV1();

  /// Parses [raw] strictly, failing closed on corrupt non-null JSON.
  static RetiredEvidencePathsV1 parseOrEmpty(String? raw) {
    if (raw == null) return empty;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const EvidenceGcLedgerCorruptException(
        EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        'Empty non-null payload in retired_evidence_paths_v1.',
      );
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Root JSON must be an object.');
      }
      if (decoded['schemaVersion'] != 1) {
        throw FormatException(
          'Unsupported schemaVersion: ${decoded['schemaVersion']}',
        );
      }
      final rawEntries = decoded['entries'];
      if (rawEntries is! List<dynamic>) {
        throw const FormatException('entries must be a JSON array.');
      }
      final parsed = <RetiredEvidencePathEntry>[];
      for (final item in rawEntries) {
        if (item is! Map<String, dynamic>) {
          throw const FormatException('Retired entry must be a JSON object.');
        }
        parsed.add(RetiredEvidencePathEntry.fromJson(item));
      }
      return RetiredEvidencePathsV1(
        schemaVersion: 1,
        entries: List.unmodifiable(parsed),
      );
    } catch (e) {
      if (e is EvidenceGcLedgerCorruptException) rethrow;
      throw EvidenceGcLedgerCorruptException(
        EvidenceGcMetadataKeys.retiredEvidencePathsV1,
        'Failed parsing retired_evidence_paths_v1: $e',
      );
    }
  }

  bool matchesIdentity(EvidencePathIdentity identity) {
    for (final entry in entries) {
      if (entry.pathIdentity.matches(identity)) {
        return true;
      }
    }
    return false;
  }

  /// Appends [entry] if no existing entry already matches its normalized
  /// path identity. Never evicts or removes any historical entry.
  RetiredEvidencePathsV1 appendIfAbsent(RetiredEvidencePathEntry entry) {
    if (matchesIdentity(entry.pathIdentity)) {
      return this;
    }
    return RetiredEvidencePathsV1(
      schemaVersion: 1,
      entries: List.unmodifiable([...entries, entry]),
    );
  }

  String toJsonString() => jsonEncode({
    'schemaVersion': schemaVersion,
    'entries': [for (final e in entries) e.toJson()],
  });

  int encodedUtf8ByteLength() => utf8.encode(toJsonString()).length;
}

/// Pure, deterministic capacity-reservation evaluator enforcing the
/// `R + A <= maxRetiredEntries` and `projectedRetiredBytes <= maxRetiredPayloadBytes`
/// invariants across `L1` admission, `L2` pre-unlink guarantee, and `L3` finalization
/// (`docs/27 §5.3.3a`, `R44-05`).
abstract final class EvidenceGcCapacityEvaluator {
  static final DateTime _sampleTimestampUtc = DateTime.utc(
    2099,
    12,
    31,
    23,
    59,
    59,
    999,
  );
  static const String _sampleUuid = 'ffffffff-ffff-4fff-bfff-ffffffffffff';

  /// Counts distinct retired identities `R` + distinct unretired active ticket
  /// identities `A` and projects the resulting UTF-8 byte length of
  /// `retired_evidence_paths_v1` once all active tickets (and any optional
  /// [additionalCandidates]) finalize.
  static ({
    int retiredDistinctCount,
    int activeUnretiredDistinctCount,
    int totalReservedCount,
    int projectedPayloadBytes,
    bool withinCapacity,
  })
  evaluateCapacity({
    required RetiredEvidencePathsV1 retired,
    required PendingEvidenceGcV1 active,
    required EvidenceGcLedgerPolicy policy,
    List<
          ({
            EvidencePathIdentity identity,
            String sourceDraftId,
            String? ticketId,
          })
        >
        additionalCandidates =
        const [],
  }) {
    final projectedEntries = <RetiredEvidencePathEntry>[...retired.entries];
    final retiredDistinct = _countDistinctEntries(retired.entries);

    var activeUnretired = 0;
    for (final ticket in active.tickets) {
      if (_containsMatchingEntry(projectedEntries, ticket.pathIdentity)) {
        continue;
      }
      activeUnretired++;
      projectedEntries.add(
        RetiredEvidencePathEntry(
          confinedRelativePath: ticket.confinedRelativePath,
          canonicalAbsolutePath: ticket.canonicalAbsolutePath,
          resolvedAbsolutePath: ticket.resolvedAbsolutePath,
          retiredAtUtc: _sampleTimestampUtc,
          sourceTicketId: ticket.ticketId,
          sourceDraftId: ticket.sourceDraftId,
        ),
      );
    }

    var additionalUnretired = 0;
    for (final candidate in additionalCandidates) {
      if (_containsMatchingEntry(projectedEntries, candidate.identity)) {
        continue;
      }
      additionalUnretired++;
      final rel = candidate.identity.confinedRelativePath ?? '';
      projectedEntries.add(
        RetiredEvidencePathEntry(
          confinedRelativePath: rel,
          canonicalAbsolutePath: candidate.identity.canonicalAbsolutePath,
          resolvedAbsolutePath: candidate.identity.resolvedAbsolutePath,
          retiredAtUtc: _sampleTimestampUtc,
          sourceTicketId: candidate.ticketId ?? _sampleUuid,
          sourceDraftId: candidate.sourceDraftId,
        ),
      );
    }

    final totalReserved =
        retiredDistinct + activeUnretired + additionalUnretired;
    final projectedLedger = RetiredEvidencePathsV1(
      schemaVersion: 1,
      entries: projectedEntries,
    );
    final projectedBytes = projectedLedger.encodedUtf8ByteLength();
    final withinCapacity =
        totalReserved <= policy.maxRetiredEntries &&
        projectedBytes <= policy.maxRetiredPayloadBytes;

    return (
      retiredDistinctCount: retiredDistinct,
      activeUnretiredDistinctCount: activeUnretired,
      totalReservedCount: totalReserved,
      projectedPayloadBytes: projectedBytes,
      withinCapacity: withinCapacity,
    );
  }

  /// Checks at `L1` (`T_abandon`) whether [candidate] can reserve a permanent
  /// retirement slot without violating [policy].
  static bool canReserveSlotForNewPath({
    required RetiredEvidencePathsV1 retired,
    required PendingEvidenceGcV1 active,
    required EvidencePathIdentity candidate,
    required String sourceDraftId,
    required EvidenceGcLedgerPolicy policy,
    String? ticketId,
  }) {
    if (retired.matchesIdentity(candidate) ||
        active.matchesIdentity(candidate)) {
      return true;
    }
    final eval = evaluateCapacity(
      retired: retired,
      active: active,
      policy: policy,
      additionalCandidates: [
        (identity: candidate, sourceDraftId: sourceDraftId, ticketId: ticketId),
      ],
    );
    return eval.withinCapacity;
  }

  /// Checks at `L2` (`T_claim`) before `File.deleteSync()` whether durable
  /// retirement storage for [ticket] is guaranteed after unlink.
  static bool canGuaranteeRetirementForTicket({
    required RetiredEvidencePathsV1 retired,
    required PendingEvidenceGcV1 active,
    required EvidenceGcTicketV1 ticket,
    required EvidenceGcLedgerPolicy policy,
  }) {
    if (retired.matchesIdentity(ticket.pathIdentity)) {
      return true;
    }
    final eval = evaluateCapacity(
      retired: retired,
      active: active,
      policy: policy,
    );
    return eval.withinCapacity;
  }

  /// Checks at `L3` (`T_finalize`) whether appending [entry] to [retired]
  /// keeps `retired_evidence_paths_v1` within [policy] without evicting any
  /// existing entry.
  static bool canAppendRetiredEntry({
    required RetiredEvidencePathsV1 retired,
    required RetiredEvidencePathEntry entry,
    required EvidenceGcLedgerPolicy policy,
  }) {
    if (retired.matchesIdentity(entry.pathIdentity)) {
      return true;
    }
    final next = retired.appendIfAbsent(entry);
    final distinctCount = _countDistinctEntries(next.entries);
    if (distinctCount > policy.maxRetiredEntries) {
      return false;
    }
    return next.encodedUtf8ByteLength() <= policy.maxRetiredPayloadBytes;
  }

  static int _countDistinctEntries(List<RetiredEvidencePathEntry> entries) {
    final seen = <EvidencePathIdentity>[];
    for (final e in entries) {
      final id = e.pathIdentity;
      if (!seen.any((s) => s.matches(id))) {
        seen.add(id);
      }
    }
    return seen.length;
  }

  static bool _containsMatchingEntry(
    List<RetiredEvidencePathEntry> entries,
    EvidencePathIdentity target,
  ) {
    for (final e in entries) {
      if (e.pathIdentity.matches(target)) return true;
    }
    return false;
  }
}

/// Redacted local audit entry appended on every completed manual abandonment
/// (`C1-I16`). Contains ZERO child names, family names, photo paths, or tokens.
final class ManualRecoveryAuditEntry {
  const ManualRecoveryAuditEntry({
    required this.auditId,
    required this.recordType,
    required this.recordId,
    required this.familyId,
    required this.actorUserId,
    required this.reason,
    required this.commitFenceEpoch,
    required this.abandonedAtUtc,
    this.gcDisposition,
  });

  final String auditId;
  final String recordType; // 'draft' or 'command'
  final String recordId;
  final String familyId;
  final String actorUserId;
  final String reason;
  final int commitFenceEpoch;
  final DateTime abandonedAtUtc;
  final String? gcDisposition;

  Map<String, dynamic> toJson() => {
    'auditId': auditId,
    'recordType': recordType,
    'recordId': recordId,
    'familyId': familyId,
    'actorUserId': actorUserId,
    'reason': reason,
    'commitFenceEpoch': commitFenceEpoch,
    'abandonedAtUtc': abandonedAtUtc.toUtc().toIso8601String(),
    'gcDisposition': gcDisposition,
  };

  static ManualRecoveryAuditEntry? tryFromJson(Map<String, dynamic> json) {
    try {
      return ManualRecoveryAuditEntry(
        auditId: _requireNonEmptyString(json, 'auditId'),
        recordType: _requireNonEmptyString(json, 'recordType'),
        recordId: _requireNonEmptyString(json, 'recordId'),
        familyId: _requireNonEmptyString(json, 'familyId'),
        actorUserId: _requireNonEmptyString(json, 'actorUserId'),
        reason: _requireNonEmptyString(json, 'reason'),
        commitFenceEpoch: json['commitFenceEpoch'] as int,
        abandonedAtUtc: DateTime.parse(
          _requireNonEmptyString(json, 'abandonedAtUtc'),
        ).toUtc(),
        gcDisposition: json['gcDisposition'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Bounded 25-entry redacted ring buffer for
/// `local_metadata_entries['last_manual_recovery_audit_v1']` (`C1-I16`).
final class ManualRecoveryAuditLogV1 {
  const ManualRecoveryAuditLogV1({
    this.schemaVersion = 1,
    this.entries = const [],
  });

  static const int maxEntries = 25;

  final int schemaVersion;
  final List<ManualRecoveryAuditEntry> entries;

  static ManualRecoveryAuditLogV1 parseOrEmpty(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return const ManualRecoveryAuditLogV1();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return const ManualRecoveryAuditLogV1();
      }
      final rawEntries = decoded['entries'];
      if (rawEntries is! List<dynamic>) {
        return const ManualRecoveryAuditLogV1();
      }
      final parsed = <ManualRecoveryAuditEntry>[];
      for (final item in rawEntries) {
        if (item is Map<String, dynamic>) {
          final entry = ManualRecoveryAuditEntry.tryFromJson(item);
          if (entry != null) parsed.add(entry);
        }
      }
      return ManualRecoveryAuditLogV1(
        schemaVersion: 1,
        entries: List.unmodifiable(parsed),
      );
    } catch (_) {
      return const ManualRecoveryAuditLogV1();
    }
  }

  ManualRecoveryAuditLogV1 append(ManualRecoveryAuditEntry entry) {
    final next = [...entries, entry];
    final bounded = next.length > maxEntries
        ? next.sublist(next.length - maxEntries)
        : next;
    return ManualRecoveryAuditLogV1(
      schemaVersion: 1,
      entries: List.unmodifiable(bounded),
    );
  }

  String toJsonString() => jsonEncode({
    'schemaVersion': schemaVersion,
    'entries': [for (final e in entries) e.toJson()],
  });
}

/// Machine-readable rejection codes for writer-side evidence path and integrity
/// validation (`C1-I13`, `R44-01`, `R44-05`).
abstract final class LocalEvidenceReferenceInvalidCode {
  static const String evidencePathTombstonedForGc =
      'evidence_path_tombstoned_for_gc';
  static const String evidencePathRetiredAfterGc =
      'evidence_path_retired_after_gc';
  static const String evidencePathOutOfBoundsOrSymlink =
      'evidence_path_out_of_bounds_or_symlink';
  static const String evidenceFileMissingOnDisk =
      'evidence_file_missing_on_disk';
  static const String evidenceFileCorrupted = 'evidence_file_corrupted';
  static const String evidenceSha256Mismatch = 'evidence_sha256_mismatch';
  static const String evidenceValidatorUnavailable =
      'evidence_validator_unavailable';
}

/// Thrown by draft writers (`saveLocalDraft`) when an attached evidence path is
/// tombstoned, permanently retired, out-of-bounds/symlink, missing on disk,
/// corrupted, or fails canonical SHA-256 verification (`R44-01`, `R44-05`).
///
/// Extends [DraftWriteConflictException] so callers catching either type handle
/// it fail-closed cleanly.
final class LocalEvidenceReferenceInvalidException
    extends DraftWriteConflictException {
  const LocalEvidenceReferenceInvalidException({
    required super.localDraftId,
    required super.code,
    required super.message,
    this.redactedFileName,
  });

  final String? redactedFileName;

  @override
  String toString() =>
      'LocalEvidenceReferenceInvalidException($code, draftId: $localDraftId): $message';
}

/// Typed validation outcome from [EvidenceWriterIntegrityValidator].
final class EvidenceWriterValidationResult {
  const EvidenceWriterValidationResult.valid({
    this.originalIdentity,
    this.canonicalIdentity,
  }) : isValid = true,
       failureCode = null,
       reason = null;

  const EvidenceWriterValidationResult.invalid({
    required this.failureCode,
    required this.reason,
  }) : isValid = false,
       originalIdentity = null,
       canonicalIdentity = null;

  final bool isValid;
  final String? failureCode;
  final String? reason;
  final EvidencePathIdentity? originalIdentity;
  final EvidencePathIdentity? canonicalIdentity;
}

/// Writer-side on-disk evidence integrity & confinement validator injected into
/// `AppDatabase` (mandatory in production `apps/mobile` wiring and all 4C-1
/// file-backed suites) (`C1-I13`, `R44-05`).
abstract interface class EvidenceWriterIntegrityValidator {
  /// Validates every non-empty `localPhotoPath` and `localCompressedPhotoPath`
  /// on [draft] against directory confinement (`draft_evidence/`), non-symlink
  /// regular file existence, byte bounds (`0 < len <= 10 MiB`), JPEG/PNG magic
  /// bytes, and (for canonical snapshots) exact `draft.sha256Checksum` equality.
  Future<EvidenceWriterValidationResult> validateDraftEvidenceForWrite(
    LocalAssessmentDraft draft,
  );

  /// Inspects [filePath] against managed `draft_evidence/` confinement and
  /// returns its normalized [EvidencePathIdentity] (including symlink-resolved
  /// path if on disk), or `null` if out-of-bounds or a symlink escape.
  Future<EvidencePathIdentity?> inspectManagedPathForGc(String filePath);
}

String _requireNonEmptyString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('$key must be a non-empty string.');
  }
  return value.trim();
}

String? _optionalNonEmptyString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('$key must be a non-empty string or null.');
  }
  return value.trim();
}
