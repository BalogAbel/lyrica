import 'package:lyron_app/src/application/planning/planning_sync_payload.dart';

abstract interface class PlanningRemoteRefreshRepository {
  Future<PlanningSyncPayload> fetchPlanningSyncPayload({
    required String organizationId,
    bool Function()? shouldContinue,
  });
}

/// The organization was not in `current_organization_ids()` after the child
/// streams were read; an expected outcome, never reported (MG12). Carries no
/// ids (ADR-036).
class PlanningMembershipChangedException implements Exception {
  const PlanningMembershipChangedException();

  @override
  String toString() => 'PlanningMembershipChangedException()';
}
