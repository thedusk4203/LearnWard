import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_domain/learnward_domain.dart';

/// In-memory fake implementation of [FamilyRepository] for deterministic testing.
final class FakeFamilyRepository implements FamilyRepository {
  FakeFamilyRepository({
    this.currentUserId = 'user-owner-1',
    List<Family>? families,
    List<FamilyMembership>? memberships,
  }) : families = families ?? [],
       memberships = memberships ?? [];

  String currentUserId;
  final List<Family> families;
  final List<FamilyMembership> memberships;

  int _nextId = 1;

  @override
  Future<Family> createFamily({
    required String name,
    required String timezone,
    required String locale,
  }) async {
    final family = Family(
      id: FamilyId('fake-fam-${_nextId++}'),
      name: name,
      timezone: timezone,
      locale: locale,
      createdByUserId: currentUserId,
      createdAt: DateTime.now().toUtc(),
    );
    families.add(family);

    memberships.add(
      FamilyMembership(
        familyId: family.id,
        authUserId: currentUserId,
        role: FamilyRole.owner,
        status: MembershipStatus.active,
        joinedAt: family.createdAt,
      ),
    );

    return family;
  }

  @override
  Future<List<Family>> listMyFamilies() async {
    final activeFamilyIds = memberships
        .where((m) => m.authUserId == currentUserId && m.isActive)
        .map((m) => m.familyId)
        .toSet();

    return families.where((f) => activeFamilyIds.contains(f.id)).toList();
  }

  @override
  Future<FamilyMembership?> getMyMembership(FamilyId familyId) async {
    return memberships
        .where((m) => m.familyId == familyId && m.authUserId == currentUserId)
        .firstOrNull;
  }

  /// Optional custom export payload responder for deterministic testing.
  Future<Map<String, dynamic>> Function(FamilyId familyId)?
  onExportFamilyDataJson;

  @override
  Future<Map<String, dynamic>> exportFamilyDataJson(FamilyId familyId) async {
    if (onExportFamilyDataJson != null) {
      return onExportFamilyDataJson!(familyId);
    }
    final family = families.where((f) => f.id == familyId).firstOrNull;
    if (family == null) {
      throw StateError('Family not found: ${familyId.value}');
    }
    final membership = await getMyMembership(familyId);
    if (membership == null || !membership.isActive) {
      throw StateError(
        'Insufficient permission to export family ${familyId.value}.',
      );
    }
    return {
      'export_version': 1,
      'exported_at': DateTime.now().toUtc().toIso8601String(),
      'family': {
        'id': family.id.value,
        'name': family.name,
        'timezone': family.timezone,
        'locale': family.locale,
      },
      'children': const <Map<String, dynamic>>[],
      'child_balances': const <Map<String, dynamic>>[],
      'assessments': const <Map<String, dynamic>>[],
      'assessment_evidence': const <Map<String, dynamic>>[],
      'verified_learning_events': const <Map<String, dynamic>>[],
      'mastery_states': const <Map<String, dynamic>>[],
      'growth_events': const <Map<String, dynamic>>[],
      'xp_ledger': const <Map<String, dynamic>>[],
      'rp_ledger': const <Map<String, dynamic>>[],
      'reward_redemptions': const <Map<String, dynamic>>[],
      'wheel_spins': const <Map<String, dynamic>>[],
    };
  }
}
