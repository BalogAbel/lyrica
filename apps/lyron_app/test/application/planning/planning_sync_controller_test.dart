import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lyron_app/src/application/auth/last_known_identity.dart';
import 'package:lyron_app/src/application/observability/observability.dart';
import 'package:lyron_app/src/application/planning/drift_planning_mutation_store.dart';
import 'package:lyron_app/src/application/planning/planning_local_read_repository.dart';
import 'package:lyron_app/src/application/planning/planning_mutation_sync_types.dart';
import 'package:lyron_app/src/application/planning/planning_remote_refresh_repository.dart';
import 'package:lyron_app/src/application/planning/planning_sync_controller.dart';
import 'package:lyron_app/src/application/planning/planning_sync_payload.dart';
import 'package:lyron_app/src/application/planning/planning_sync_state.dart';
import 'package:lyron_app/src/application/storage/local_data_lifecycle.dart';
import 'package:lyron_app/src/domain/auth/app_auth_session.dart';
import 'package:lyron_app/src/domain/planning/plan_detail.dart';
import 'package:lyron_app/src/domain/planning/plan_summary.dart';
import 'package:lyron_app/src/offline/auth/drift_pending_local_work_reader.dart';
import 'package:lyron_app/src/offline/planning/planning_local_database.dart';
import 'package:lyron_app/src/offline/planning/planning_local_store.dart';
import 'package:lyron_app/src/offline/song_catalog/song_catalog_database.dart';
import 'package:lyron_app/src/offline/song_catalog/song_catalog_store.dart';
import 'package:lyron_app/src/shared/keyset_paging.dart';

import '../../support/drift_test_setup.dart';

// Builds a LocalDataLifecycle wrapping the given planning store, with a
// trivial (never-invoked-by-PlanningSyncController) song catalog store and
// identity store, for tests that only exercise the planning purge path.
LocalDataLifecycle _lifecycleFor(PlanningLocalStore planningLocalStore) {
  return LocalDataLifecycle(
    songCatalogStore: _NoopSongCatalogStore(),
    planningLocalStore: planningLocalStore,
    identityStore: _NoopLastKnownIdentityStore(),
    noteLastKnownIdentity: (_) {},
    eventsRecorder: _NoopLocalDataEventsRecorder(),
  );
}

void main() {
  suppressDriftMultipleDatabaseWarnings();

  group('PlanningSyncController', () {
    late PlanningLocalDatabase database;
    late DriftPlanningLocalStore store;
    late DriftPlanningMutationStore mutationStore;
    late _FakePlanningRemoteRefreshRepository remoteRepository;
    late AppAuthSession? session;
    late LocalDataLifecycle lifecycle;

    setUp(() {
      database = PlanningLocalDatabase.inMemory();
      store = DriftPlanningLocalStore(database);
      mutationStore = DriftPlanningMutationStore(
        database: database,
        localStore: store,
      );
      remoteRepository = _FakePlanningRemoteRefreshRepository();
      session = const AppAuthSession(
        userId: 'user-1',
        email: 'demo@lyron.local',
      );
      lifecycle = _lifecycleFor(store);
    });

    tearDown(() async {
      await database.close();
    });

    test(
      'eager refresh starts when signed-in active context becomes available',
      () async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
        );

        expect(controller.state.accessStatus, PlanningAccessStatus.signedIn);
        expect(controller.state.userId, 'user-1');
        expect(controller.state.organizationId, 'org-1');
        expect(controller.state.refreshStatus, PlanningRefreshStatus.idle);
        expect(controller.state.hasLocalPlanningData, isTrue);
        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          hasLength(1),
        );
      },
    );

    test(
      'keeps the previous local planning state when refresh fails',
      () async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
        );
        remoteRepository.error = Exception('offline');

        await controller.refreshPlanning();

        expect(controller.state.refreshStatus, PlanningRefreshStatus.failed);
        expect(controller.state.hasLocalPlanningData, isTrue);
        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          hasLength(1),
        );
      },
    );

    test(
      // I3 analog (Opus adversarial review of the whole branch diff,
      // docs/specs/2026-09-28-offline-catalog-local-first-visibility.md,
      // Invariant cause 4): _refreshPlanning never compares _state.userId
      // against the CURRENT session's userId before reusing it. Scenario:
      // user A's planning context is established, then user B signs in on
      // the same device (this call path is new since Task 2.7). Fails
      // against old code: state.userId stays 'user-A', and -- without the
      // guard -- _refreshPlanning goes on to fetch org-A's payload (using
      // user B's live session token, since that's the only session the
      // controller has) and write it into the store keyed by the stale
      // captured userId 'user-A', overwriting A's local projection out
      // from under the confirmation dialog still pending on the
      // different-user sign-in flow. The remote fetch
      // deliberately succeeds here (no forced offline error) so a missing
      // guard is caught by both the fetch-call-count and the
      // replaceActiveProjection-call-count assertions below, not only by
      // the end-state assertion.
      'a different user signing in before a refresh clears the prior '
      'user\'s stale planning context',
      () async {
        final countingStore = _CallCountingPlanningLocalStore(database);
        final countingLifecycle = _lifecycleFor(countingStore);
        session = const AppAuthSession(
          userId: 'user-A',
          email: 'a@lyron.local',
        );
        final controller = PlanningSyncController(
          localStore: () => countingStore,
          localDataLifecycle: countingLifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-A',
            organizationId: 'org-A',
          ),
        );
        expect(controller.state.userId, 'user-A');
        expect(remoteRepository.fetchCallsByOrganizationId, ['org-A']);
        expect(countingStore.replaceActiveProjectionCallCount, 1);
        expect(countingStore.replaceActiveProjectionOrganizationIds, ['org-A']);

        // User B signs in on the same device. No local snapshot exists for
        // user B, so a correctly-guarded refresh must never reach the
        // network or the store on org A's behalf.
        session = const AppAuthSession(
          userId: 'user-B',
          email: 'b@lyron.local',
        );

        await controller.refreshPlanning();

        expect(
          controller.state.userId,
          isNot('user-A'),
          reason:
              'user A\'s stale planning context must never surface once '
              'user B has signed in',
        );
        expect(
          remoteRepository.fetchCallsByOrganizationId,
          ['org-A'],
          reason:
              'org A must never be re-fetched once user B has signed in; '
              'a missing guard would append a second org-A fetch here',
        );
        expect(
          countingStore.replaceActiveProjectionCallCount,
          1,
          reason:
              'the local store must never be written to again for org A '
              'under user B\'s session; a missing guard would push this '
              'past 1',
        );
        expect(countingStore.replaceActiveProjectionOrganizationIds, ['org-A']);
      },
    );

    test(
      // R2 (PR #79 review). Same scenario as above, but with the production
      // wiring: planning_providers.dart always injects a
      // lastKnownIdentityReader. The test above builds the controller
      // WITHOUT one, so it never reaches this path: the I3 guard resets the
      // stale state, then _tryEstablishLocalFirstContext -- which used
      // identity.userId with no comparison against the live session --
      // re-established user A's context from LastKnownIdentity, and the
      // refresh went on to fetch org A with user B's token and overwrite A's
      // projection.
      'a different user signing in does not re-establish the prior user\'s '
      'context from LastKnownIdentity, fetch org A, or overwrite its '
      'projection',
      () async {
        final countingStore = _CallCountingPlanningLocalStore(database);
        final countingLifecycle = _lifecycleFor(countingStore);
        session = const AppAuthSession(
          userId: 'user-A',
          email: 'a@lyron.local',
        );
        final controller = PlanningSyncController(
          localStore: () => countingStore,
          localDataLifecycle: countingLifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
          lastKnownIdentityReader: () =>
              (userId: 'user-A', organizationId: 'org-A'),
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-A',
            organizationId: 'org-A',
          ),
        );
        expect(controller.state.userId, 'user-A');
        expect(remoteRepository.fetchCallsByOrganizationId, ['org-A']);
        expect(countingStore.replaceActiveProjectionCallCount, 1);

        // User B signs in while A's LastKnownIdentity (the confirmation
        // dialog for the different-user flow is still pending) and A's
        // projection are still on the device.
        session = const AppAuthSession(
          userId: 'user-B',
          email: 'b@lyron.local',
        );

        await controller.refreshPlanning();

        expect(
          controller.state.userId,
          isNot('user-A'),
          reason:
              'LastKnownIdentity names user A, but the live session is user '
              'B: A\'s context must not be re-established under B\'s session',
        );
        expect(
          remoteRepository.fetchCallsByOrganizationId,
          ['org-A'],
          reason: 'org A must never be re-fetched with user B\'s token',
        );
        expect(
          countingStore.replaceActiveProjectionCallCount,
          1,
          reason:
              'user A\'s projection must never be overwritten by B\'s '
              'refresh',
        );
        expect(countingStore.replaceActiveProjectionOrganizationIds, ['org-A']);
      },
    );

    test('overlapping refreshes do not run concurrently', () async {
      final firstRefresh = Completer<PlanningSyncPayload>();
      remoteRepository.nextPayload = firstRefresh.future;
      final controller = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => session,
      );
      await controller.handleActiveContextChanged(
        const ActivePlanningReadContext(
          userId: 'user-1',
          organizationId: 'org-1',
        ),
        refresh: false,
      );

      final refreshA = controller.refreshPlanning();
      final refreshB = controller.refreshPlanning();
      await Future<void>.delayed(Duration.zero);

      expect(remoteRepository.fetchCallCount, 1);
      expect(controller.state.refreshStatus, PlanningRefreshStatus.refreshing);

      firstRefresh.complete(_payloadFor('org-1'));
      await Future.wait([refreshA, refreshB]);

      expect(remoteRepository.fetchCallCount, 1);
      expect(controller.state.refreshStatus, PlanningRefreshStatus.idle);
    });

    group('refreshPlanningAfterWrite (MG5)', () {
      const ctx1 = ActivePlanningReadContext(
        userId: 'user-1',
        organizationId: 'org-1',
      );

      Future<PlanningSyncController> establishedController() async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );
        await controller.handleActiveContextChanged(ctx1, refresh: false);
        return controller;
      }

      test('an after-write refresh never coalesces onto a pull that started '
          'before it', () async {
        final blocked = Completer<PlanningSyncPayload>();
        remoteRepository.nextPayload = blocked.future;
        final controller = await establishedController();

        final first = controller.refreshPlanning();
        final afterWrite = controller.refreshPlanningAfterWrite(ctx1);
        blocked.complete(_payloadFor('org-1', planId: 'plan-1'));

        expect(await afterWrite, isTrue);
        await first;
        expect(remoteRepository.fetchCallCount, 2);
      });

      test('an after-write refresh whose queued pull never ran is not '
          'reported as refreshed', () async {
        final blocked = Completer<PlanningSyncPayload>();
        remoteRepository.nextPayload = blocked.future;
        final controller = await establishedController();

        final first = controller.refreshPlanning();
        final afterWrite = controller.refreshPlanningAfterWrite(ctx1);
        controller.handleCurrentUser('user-2');
        blocked.complete(_payloadFor('org-1', planId: 'plan-1'));

        expect(await afterWrite, isFalse);
        await first;
      });

      test('a pull stored for another context does not count for the '
          'requester', () async {
        final blocked = Completer<PlanningSyncPayload>();
        remoteRepository.nextPayload = blocked.future;
        final controller = await establishedController();

        final first = controller.refreshPlanning();
        final afterWrite = controller.refreshPlanningAfterWrite(ctx1);
        await Future<void>.delayed(Duration.zero);
        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-2',
          ),
          refresh: false,
        );
        blocked.complete(_payloadFor('org-1', planId: 'plan-1'));

        expect(await afterWrite, isFalse);
        await first;
      });

      test('an after-write refresh with no refresh in flight runs one pull '
          'and reports it', () async {
        final controller = await establishedController();

        expect(await controller.refreshPlanningAfterWrite(ctx1), isTrue);
        expect(remoteRepository.fetchCallCount, 1);
      });
    });

    test(
      'sign-out during an in-flight refresh prevents stale repopulation',
      () async {
        final inFlightRefresh = Completer<PlanningSyncPayload>();
        remoteRepository.nextPayload = inFlightRefresh.future;
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );
        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          refresh: false,
        );

        final refreshFuture = controller.refreshPlanning();
        session = null;
        await controller.handleExplicitSignOut();

        inFlightRefresh.complete(_payloadFor('org-1'));
        await refreshFuture;

        expect(controller.state.accessStatus, PlanningAccessStatus.signedOut);
        expect(controller.state.organizationId, isNull);
        expect(controller.state.hasLocalPlanningData, isFalse);
        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          isEmpty,
        );
      },
    );

    test(
      'sign-out during a blocked local commit prevents stale repopulation',
      () async {
        final inFlightRefresh = Completer<PlanningSyncPayload>();
        remoteRepository.nextPayload = inFlightRefresh.future;
        final replaceStarted = Completer<void>();
        final commitGate = Completer<void>();
        final localStore = _BlockingPlanningLocalStore(
          replaceStarted: replaceStarted,
          commitGate: commitGate,
        );
        final blockingLifecycle = _lifecycleFor(localStore);
        final controller = PlanningSyncController(
          localStore: () => localStore,
          localDataLifecycle: blockingLifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );
        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          refresh: false,
        );

        final refreshFuture = controller.refreshPlanning();
        inFlightRefresh.complete(_payloadFor('org-1'));
        await replaceStarted.future;

        session = null;
        await controller.handleExplicitSignOut();
        commitGate.complete();
        await refreshFuture;

        expect(controller.state.accessStatus, PlanningAccessStatus.signedOut);
        expect(
          await localStore.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          isEmpty,
        );
      },
    );

    test(
      'explicit sign-out still deletes planning data after active context has already been cleared',
      () async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
        );

        await mutationStore.recordPlanEdit(
          context: const PlanningMutationContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          draft: const PlanningPlanEditMutationDraft(
            planId: 'plan-1',
            name: 'Weekend Service',
          ),
        );

        session = null;
        await controller.handleVerifiedEmptyMembership(userId: 'user-1');
        await controller.handleExplicitSignOut();

        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          isEmpty,
        );
        expect(
          await mutationStore.hasUnsyncedMutations(userId: 'user-1'),
          isFalse,
        );
      },
    );

    test(
      // D5.4/D5.5 (docs/specs/2026-08-19-local-data-durability-contract.md,
      // ADR-035 Phase 4): this method is now registered as a
      // VerifiedEmptyMembershipCleanupHandler on
      // VerifiedEmptyMembershipCleanupCoordinator (planning_providers.dart),
      // which invokes registered handlers ONLY after
      // LocalDataLifecycle.maybePurgeForMembershipRevocation has already
      // genuinely purged the data -- so this method's own job, called in
      // isolation here, is purely to reset the boundary/state; it must NOT
      // delete anything itself (that would be the single-confirmation purge
      // F4 describes). Data deletion under the real two-confirmation gate is
      // covered by local_data_lifecycle_test.dart.
      'verified empty membership clears the planning boundary without '
      'deleting planning data itself (deletion is the caller\'s job, gated '
      'on a genuine two-confirmation purge)',
      () async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
        );

        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          hasLength(1),
        );

        await controller.handleVerifiedEmptyMembership(userId: 'user-1');

        expect(controller.state.accessStatus, PlanningAccessStatus.signedIn);
        expect(controller.state.userId, isNull);
        expect(controller.state.organizationId, isNull);
        expect(controller.state.hasLocalPlanningData, isFalse);
        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          hasLength(1),
        );
      },
    );

    test('a D5 purge reset for the previous user leaves the new user\'s sync '
        'state and refresh alone (MG10)', () async {
      final controller = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => session,
      );

      controller.handleCurrentUser('user-1');
      controller.handleCurrentUser('user-2');
      session = const AppAuthSession(
        userId: 'user-2',
        email: 'other@lyron.local',
      );
      final held = Completer<PlanningSyncPayload>();
      remoteRepository.nextPayload = held.future;

      final change = controller.handleActiveContextChanged(
        const ActivePlanningReadContext(
          userId: 'user-2',
          organizationId: 'org-1',
        ),
      );
      while (remoteRepository.fetchCallCount < 1) {
        await Future<void>.delayed(Duration.zero);
      }

      await controller.handleVerifiedEmptyMembership(userId: 'user-1');

      expect(controller.state.userId, 'user-2');
      expect(controller.state.organizationId, 'org-1');
      expect(controller.state.refreshStatus, PlanningRefreshStatus.refreshing);

      held.complete(_payloadFor('org-1'));
      await change;

      expect(controller.state.refreshStatus, PlanningRefreshStatus.idle);
      expect(controller.state.lastRefreshedAt, isNotNull);
    });

    test(
      // I2 (b) fix (Opus adversarial review, docs/specs/2026-09-28-offline
      // -catalog-local-first-visibility.md): handleSessionExpired() used to
      // unconditionally reset to PlanningSyncState.initial(), wiping
      // userId/organizationId/hasLocalPlanningData even when planning
      // already had an established, valid context for this identity. That
      // is an auth-outcome-driven destructive reset, not one of the 4
      // invariant purge causes -- it must be status-only here, mirroring
      // the catalog controller's handleSessionExpired (which only flips
      // sessionStatus and never clears context). Fails against the old
      // code: state.userId/organizationId were reset to null.
      'session expiry keeps the established planning context, not just '
      'the persisted data and pending mutations',
      () async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
        );

        await mutationStore.recordPlanEdit(
          context: const PlanningMutationContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          draft: const PlanningPlanEditMutationDraft(
            planId: 'plan-1',
            name: 'Weekend Service',
          ),
        );

        session = null;
        await controller.handleSessionExpired();

        expect(controller.state.accessStatus, PlanningAccessStatus.signedIn);
        expect(
          controller.state.userId,
          'user-1',
          reason:
              'an already-established planning context must survive a '
              'sessionExpired notification -- status-only, not a reset',
        );
        expect(controller.state.organizationId, 'org-1');
        expect(controller.state.hasLocalPlanningData, isTrue);
        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          hasLength(1),
        );
        expect(
          await mutationStore.hasUnsyncedMutations(userId: 'user-1'),
          isTrue,
        );
      },
    );

    test(
      // I2 (a) fix, the reviewer's own repro shape: catalog's local-first
      // (this branch's earlier work) sets context under sessionExpired,
      // which propagates through ActivePlanningContextController into
      // activePlanningContextProvider -> handleActiveContextChanged(ctx)
      // with session still null. That call used to hard-reset planning to
      // initial()/signedOut even when planning had ALREADY established
      // (and could re-establish) valid state for the exact same identity
      // the incoming context names -- an auth-outcome-driven destructive
      // reset, not one of the 4 invariant purge causes. Fails against the
      // old code: state.userId/organizationId are wiped to null and
      // accessStatus flips to signedOut.
      'handleActiveContextChanged with a null session and an incoming '
      'context for the SAME identity already established via local-first '
      'does not destroy the established planning state',
      () async {
        await store.replaceActiveProjection(
          userId: 'user-1',
          organizationId: 'org-1',
          plans: [
            CachedPlanRecord(
              id: 'plan-1',
              slug: 'plan-org-1',
              name: 'Plan org-1',
              description: 'Description org-1',
              scheduledFor: DateTime.utc(2026, 4, 5, 9),
              updatedAt: DateTime.utc(2026, 4, 3, 12),
              version: 1,
            ),
          ],
          sessions: const [],
          items: const [],
          refreshedAt: DateTime.utc(2026, 4, 3, 12),
        );
        remoteRepository.error = StateError('network unreachable');

        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => null,
          lastKnownIdentityReader: () =>
              (userId: 'user-1', organizationId: 'org-1'),
        );

        await controller.handleSessionExpired();
        await controller.handleOfflineAuthenticated();
        expect(controller.state.userId, 'user-1');
        expect(controller.state.organizationId, 'org-1');
        expect(controller.state.hasLocalPlanningData, isTrue);

        // Catalog side propagates its own local-first context for the SAME
        // identity while the session is still expired (step 3 of the
        // reviewer's repro chain).
        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          refresh: false,
        );

        expect(
          controller.state.userId,
          'user-1',
          reason:
              'planning context must survive a sessionExpired re-notify '
              'for the same identity it already established',
        );
        expect(controller.state.organizationId, 'org-1');
        expect(controller.state.hasLocalPlanningData, isTrue);
        expect(controller.state.accessStatus, PlanningAccessStatus.signedIn);
      },
    );

    test(
      // Item 3 (store fallback): identity.organizationId can be null (e.g.
      // membership resolution never completed before the device went
      // offline) while the local store still has a cached projection for
      // this user from an earlier session. Mirrors
      // SongCatalogStore.readLatestCachedOrganizationId's role in
      // SongCatalogController._tryEstablishLocalFirstContext -- planning's
      // equivalent helper had no such fallback and silently gave up.
      'handleOfflineAuthenticated falls back to the store\'s last cached '
      'organization id when the last-known identity has none',
      () async {
        await store.replaceActiveProjection(
          userId: 'user-1',
          organizationId: 'org-1',
          plans: [
            CachedPlanRecord(
              id: 'plan-1',
              slug: 'plan-org-1',
              name: 'Plan org-1',
              description: 'Description org-1',
              scheduledFor: DateTime.utc(2026, 4, 5, 9),
              updatedAt: DateTime.utc(2026, 4, 3, 12),
              version: 1,
            ),
          ],
          sessions: const [],
          items: const [],
          refreshedAt: DateTime.utc(2026, 4, 3, 12),
        );
        remoteRepository.error = StateError('network unreachable');

        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => null,
          lastKnownIdentityReader: () =>
              (userId: 'user-1', organizationId: null),
        );

        await controller.handleSessionExpired();
        await controller.handleOfflineAuthenticated();

        expect(controller.state.userId, 'user-1');
        expect(controller.state.organizationId, 'org-1');
        expect(controller.state.hasLocalPlanningData, isTrue);
        expect(remoteRepository.fetchCallCount, 0);
      },
    );

    test(
      'explicit sign-out after session expiry still deletes planning data',
      () async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
        );
        await mutationStore.recordPlanEdit(
          context: const PlanningMutationContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          draft: const PlanningPlanEditMutationDraft(
            planId: 'plan-1',
            name: 'Weekend Service',
          ),
        );

        session = null;
        await controller.handleSessionExpired();
        await controller.handleExplicitSignOut();

        expect(controller.state.accessStatus, PlanningAccessStatus.signedOut);
        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          isEmpty,
        );
        expect(
          await mutationStore.hasUnsyncedMutations(userId: 'user-1'),
          isFalse,
        );
      },
    );

    test(
      'stale refresh completions are discarded after the active organization changes',
      () async {
        final org1Refresh = Completer<PlanningSyncPayload>();
        final org2Refresh = Completer<PlanningSyncPayload>();
        remoteRepository.payloadsByOrganizationId['org-1'] = org1Refresh.future;
        remoteRepository.payloadsByOrganizationId['org-2'] = org2Refresh.future;

        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );
        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          refresh: false,
        );
        final firstRefresh = controller.refreshPlanning();

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-2',
          ),
          refresh: false,
        );
        final secondRefresh = controller.refreshPlanning();

        org2Refresh.complete(_payloadFor('org-2', planId: 'plan-2'));
        await secondRefresh;
        org1Refresh.complete(_payloadFor('org-1', planId: 'plan-1'));
        await firstRefresh;

        expect(controller.state.organizationId, 'org-2');
        expect(
          await store.readPlanDetail(
            userId: 'user-1',
            organizationId: 'org-1',
            planId: 'plan-1',
          ),
          isNull,
        );
        expect(
          await store.readPlanDetail(
            userId: 'user-1',
            organizationId: 'org-2',
            planId: 'plan-2',
          ),
          isNotNull,
        );
      },
    );

    test(
      'organization change while a refresh is in flight still triggers a refresh for the new generation',
      () async {
        final org1Refresh = Completer<PlanningSyncPayload>();
        remoteRepository.payloadsByOrganizationId['org-1'] = org1Refresh.future;

        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );
        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          refresh: false,
        );

        final firstRefresh = controller.refreshPlanning();
        await Future<void>.delayed(Duration.zero);

        remoteRepository.payloadsByOrganizationId['org-2'] = Future.value(
          _payloadFor('org-2', planId: 'plan-2'),
        );
        final secondRefreshFuture = controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-2',
          ),
        );

        org1Refresh.complete(_payloadFor('org-1', planId: 'plan-1'));
        await firstRefresh;
        await secondRefreshFuture;

        expect(remoteRepository.fetchCallCount, 2);
        expect(controller.state.organizationId, 'org-2');
        expect(
          await store.readPlanDetail(
            userId: 'user-1',
            organizationId: 'org-2',
            planId: 'plan-2',
          ),
          isNotNull,
        );
      },
    );

    test('handleOfflineAuthenticated establishes a read context and cached '
        'planning data from a local snapshot when the session is expired, '
        'without touching the network', () async {
      await store.replaceActiveProjection(
        userId: 'user-1',
        organizationId: 'org-1',
        plans: [
          CachedPlanRecord(
            id: 'plan-1',
            slug: 'plan-org-1',
            name: 'Plan org-1',
            description: 'Description org-1',
            scheduledFor: DateTime.utc(2026, 4, 5, 9),
            updatedAt: DateTime.utc(2026, 4, 3, 12),
            version: 1,
          ),
        ],
        sessions: const [],
        items: const [],
        refreshedAt: DateTime.utc(2026, 4, 3, 12),
      );
      remoteRepository.error = StateError('network unreachable');

      final controller = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => null,
        lastKnownIdentityReader: () =>
            (userId: 'user-1', organizationId: 'org-1'),
      );

      await controller.handleSessionExpired();
      await controller.handleOfflineAuthenticated();

      expect(controller.state.userId, 'user-1');
      expect(controller.state.organizationId, 'org-1');
      expect(controller.state.accessStatus, PlanningAccessStatus.signedIn);
      expect(controller.state.refreshStatus, PlanningRefreshStatus.idle);
      expect(controller.state.hasLocalPlanningData, isTrue);
      expect(remoteRepository.fetchCallCount, 0);
    });

    test('handleOfflineAuthenticated is a no-op when no local snapshot exists '
        'for the last known identity', () async {
      final controller = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => null,
        lastKnownIdentityReader: () =>
            (userId: 'user-1', organizationId: 'org-1'),
      );

      await controller.handleSessionExpired();
      await controller.handleOfflineAuthenticated();

      expect(controller.state.userId, isNull);
      expect(controller.state.organizationId, isNull);
      expect(controller.state.hasLocalPlanningData, isFalse);
      expect(remoteRepository.fetchCallCount, 0);
    });

    test('handleOfflineAuthenticated never clobbers an already-established '
        'read context', () async {
      final controller = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => session,
        lastKnownIdentityReader: () =>
            (userId: 'user-1', organizationId: 'org-1'),
      );

      await controller.handleActiveContextChanged(
        const ActivePlanningReadContext(
          userId: 'user-1',
          organizationId: 'org-1',
        ),
      );
      expect(controller.state.organizationId, 'org-1');
      final fetchCallCountBefore = remoteRepository.fetchCallCount;

      await controller.handleOfflineAuthenticated();

      expect(controller.state.userId, 'user-1');
      expect(controller.state.organizationId, 'org-1');
      expect(remoteRepository.fetchCallCount, fetchCallCountBefore);
    });

    test('refreshPlanning establishes local-first context on every refresh '
        'attempt with a null-session boundary, not only at the '
        'sessionExpired transition', () async {
      await store.replaceActiveProjection(
        userId: 'user-1',
        organizationId: 'org-1',
        plans: [
          CachedPlanRecord(
            id: 'plan-1',
            slug: 'plan-org-1',
            name: 'Plan org-1',
            description: 'Description org-1',
            scheduledFor: DateTime.utc(2026, 4, 5, 9),
            updatedAt: DateTime.utc(2026, 4, 3, 12),
            version: 1,
          ),
        ],
        sessions: const [],
        items: const [],
        refreshedAt: DateTime.utc(2026, 4, 3, 12),
      );
      remoteRepository.error = StateError('network unreachable');

      final controller = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => null,
        lastKnownIdentityReader: () =>
            (userId: 'user-1', organizationId: 'org-1'),
      );

      await controller.handleSessionExpired();
      // NOTE: handleOfflineAuthenticated() is deliberately NOT called
      // here. refreshPlanning() alone, on a later refresh attempt (e.g. a
      // foreground resume), must be able to establish local-first
      // context on its own.
      await controller.refreshPlanning();

      expect(controller.state.userId, 'user-1');
      expect(controller.state.organizationId, 'org-1');
      expect(controller.state.accessStatus, PlanningAccessStatus.signedIn);
      expect(controller.state.hasLocalPlanningData, isTrue);
      expect(remoteRepository.fetchCallCount, 0);
    });

    test(
      'switching to a new active organization that fails to refresh shows nothing of the previous organization and keeps its data',
      () async {
        final controller = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => session,
        );

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
        );
        remoteRepository.payloadsByOrganizationId['org-2'] =
            Future<PlanningSyncPayload>(() => throw Exception('offline'));

        await controller.handleActiveContextChanged(
          const ActivePlanningReadContext(
            userId: 'user-1',
            organizationId: 'org-2',
          ),
        );

        expect(controller.state.organizationId, 'org-2');
        expect(controller.state.refreshStatus, PlanningRefreshStatus.failed);
        expect(controller.state.hasLocalPlanningData, isFalse);
        expect(
          await store.readPlanSummaries(
            userId: 'user-1',
            organizationId: 'org-1',
          ),
          isNotEmpty,
        );
      },
    );

    Future<PlanningSyncController> switchedAwayFromUnsyncedOrgB() async {
      final controller = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => session,
      );
      const orgB = ActivePlanningReadContext(
        userId: 'user-1',
        organizationId: 'org-b',
      );
      const orgA = ActivePlanningReadContext(
        userId: 'user-1',
        organizationId: 'org-a',
      );
      await controller.handleActiveContextChanged(orgB); // default payload
      await mutationStore.recordPlanEdit(
        context: const PlanningMutationContext(
          userId: 'user-1',
          organizationId: 'org-b',
        ),
        draft: const PlanningPlanEditMutationDraft(
          planId: 'plan-1',
          name: 'Unsynced rename',
        ),
      );
      remoteRepository.payloadsByOrganizationId['org-a'] =
          Future<PlanningSyncPayload>(() => throw Exception('offline'));

      await controller.handleActiveContextChanged(orgA);
      return controller;
    }

    test('an organization switch keeps the previous organization pending '
        'mutations and projection (MG1)', () async {
      final controller = await switchedAwayFromUnsyncedOrgB();

      expect(controller.state.organizationId, 'org-a');
      expect(controller.state.hasLocalPlanningData, isFalse);
      expect(
        await mutationStore.readAllMutations(
          userId: 'user-1',
          organizationId: 'org-b',
        ),
        hasLength(1),
      );
      expect(
        await store.readPlanSummaries(
          userId: 'user-1',
          organizationId: 'org-b',
        ),
        isNotEmpty,
      );
      expect(
        await store.readPlanSummaries(
          userId: 'user-1',
          organizationId: 'org-a',
        ),
        isEmpty,
      );
    });

    test('previous organization rows still count for the sign-out warning '
        'after a switch', () async {
      await switchedAwayFromUnsyncedOrgB();
      final songDatabase = SongCatalogDatabase.inMemory();
      addTearDown(songDatabase.close);

      final count = await DriftPendingLocalWorkReader(
        planningDatabase: database,
        songDatabase: songDatabase,
      ).countPlanningPendingWork(userId: 'user-1');

      expect(count, 1);
    });

    test('an offline cold start after a switch shows nothing of the previous '
        'organization', () async {
      await switchedAwayFromUnsyncedOrgB();
      final controller2 = PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remoteRepository,
        authSessionReader: () => null,
        lastKnownIdentityReader: () =>
            (userId: 'user-1', organizationId: 'org-a'),
      );

      await controller2.handleOfflineAuthenticated();

      // org-a has no projection, so no context is established; in particular
      // the previous organization (org-b) is never exposed.
      expect(controller2.state.organizationId, isNull);
      expect(controller2.state.organizationId, isNot('org-b'));
    });

    // Known behavior, pinned (MG1): when the last known identity carries NO
    // organization, the offline cold start falls back to the store's latest
    // cached organization for the user (readLatestCachedOrganizationId), the
    // same fallback the song side has. After a switch whose first pull failed
    // that is the previous organization: cached data may outlive the user's
    // revocation, and nothing is exposed that this device did not already
    // hold for this user. Recorded in
    // docs/deferred/2026-10-22-other-organization-pending-work.md.
    test(
      'an offline cold start with no identity organization after a switch '
      'falls back to the latest cached organization (known behavior)',
      () async {
        await switchedAwayFromUnsyncedOrgB();
        final controller2 = PlanningSyncController(
          localStore: () => store,
          localDataLifecycle: lifecycle,
          remoteRepository: () => remoteRepository,
          authSessionReader: () => null,
          lastKnownIdentityReader: () =>
              (userId: 'user-1', organizationId: null),
        );

        await controller2.handleOfflineAuthenticated();

        expect(controller2.state.organizationId, 'org-b');
        expect(
          await store.readLatestCachedOrganizationId(userId: 'user-1'),
          'org-b',
        );
      },
    );
  });

  group('PlanningSyncController paged pull (PG6-PG8)', () {
    late PlanningLocalDatabase database;
    late _CallCountingPlanningLocalStore store;
    late _PagedPlanningRemoteRefreshRepository remote;
    late _RecordingObservability recorder;
    late AppAuthSession? session;
    late LocalDataLifecycle lifecycle;

    const context = ActivePlanningReadContext(
      userId: 'user-1',
      organizationId: 'org-1',
    );

    setUp(() {
      database = PlanningLocalDatabase.inMemory();
      store = _CallCountingPlanningLocalStore(database);
      remote = _PagedPlanningRemoteRefreshRepository();
      recorder = _RecordingObservability();
      session = const AppAuthSession(
        userId: 'user-1',
        email: 'demo@lyron.local',
      );
      lifecycle = _lifecycleFor(store);
    });

    tearDown(() async {
      await database.close();
    });

    PlanningSyncController buildController() {
      return PlanningSyncController(
        localStore: () => store,
        localDataLifecycle: lifecycle,
        remoteRepository: () => remote,
        authSessionReader: () => session,
        observability: recorder,
      );
    }

    // PC1
    test('a page failure fails the refresh and leaves the projection '
        'unchanged', () async {
      final controller = buildController();
      await controller.handleActiveContextChanged(context);
      expect(store.replaceActiveProjectionCallCount, 1);

      remote.failAtPage = 1;
      await controller.refreshPlanning();

      expect(controller.state.refreshStatus, PlanningRefreshStatus.failed);
      expect(controller.state.hasLocalPlanningData, isTrue);
      expect(store.replaceActiveProjectionCallCount, 1);
      expect(
        await store.readPlanSummaries(
          userId: 'user-1',
          organizationId: 'org-1',
        ),
        hasLength(1),
      );
      expect(recorder.captured, isEmpty);
    });

    // PC2
    test('a generation change between pages stops the pull and writes '
        'nothing', () async {
      final controller = buildController();
      await controller.handleActiveContextChanged(context, refresh: false);

      remote.beforePage = (pageIndex) async {
        if (pageIndex == 1) {
          session = null;
          await controller.handleExplicitSignOut();
        }
      };
      await controller.refreshPlanning();

      // Pages 0 and 1 were fetched; the stale check after page 1 stopped the
      // read before the empty terminating page was requested.
      expect(remote.pagesFetched, 2);
      expect(store.replaceActiveProjectionCallCount, 0);
      expect(controller.state.accessStatus, PlanningAccessStatus.signedOut);
      expect(recorder.captured, isEmpty);
    });

    // PC3
    test('a paging contract violation is reported with stream, reason and '
        'page index only', () async {
      remote.error = const PagedReadContractException(
        stream: 'plans',
        pageIndex: 2,
        reason: PagedReadContractViolation.keyNotIncreasing,
      );
      final controller = buildController();

      await controller.handleActiveContextChanged(context);

      expect(controller.state.refreshStatus, PlanningRefreshStatus.failed);
      expect(recorder.captured, hasLength(1));
      expect(recorder.captured.single.error, isA<PagedReadContractException>());
      expect(recorder.captured.single.extra, {
        'stream': 'plans',
        'reason': 'keyNotIncreasing',
        'pageIndex': 2,
      });
    });

    test('a membership change during the pull fails the refresh, keeps the '
        'projection and is not reported (MG12)', () async {
      final controller = buildController();
      await controller.handleActiveContextChanged(context);
      expect(store.replaceActiveProjectionCallCount, 1);

      remote.error = const PlanningMembershipChangedException();
      await controller.refreshPlanning();

      expect(controller.state.refreshStatus, PlanningRefreshStatus.failed);
      expect(recorder.captured, isEmpty);
      expect(
        await store.readPlanSummaries(
          userId: 'user-1',
          organizationId: 'org-1',
        ),
        hasLength(1),
      );
      expect(store.replaceActiveProjectionCallCount, 1);
    });

    test('an aborted read is not reported', () async {
      remote.error = const PagedReadAbortedException(stream: 'plans');
      final controller = buildController();

      await controller.handleActiveContextChanged(context);

      expect(recorder.captured, isEmpty);
    });
  });
}

PlanningSyncPayload _payloadFor(
  String organizationId, {
  String planId = 'plan-1',
}) {
  return PlanningSyncPayload(
    plans: [
      PlanningSyncPlan(
        id: planId,
        slug: 'plan-$organizationId',
        name: 'Plan $organizationId',
        description: 'Description $organizationId',
        scheduledFor: DateTime.utc(2026, 4, 5, 9),
        updatedAt: DateTime.utc(2026, 4, 3, 12),
        version: 1,
      ),
    ],
    sessions: [
      PlanningSyncSession(
        id: 'session-$organizationId',
        planId: planId,
        slug: 'session-$organizationId',
        position: 10,
        name: 'Session $organizationId',
        version: 1,
      ),
    ],
    items: [
      PlanningSyncSessionItem(
        id: 'item-$organizationId',
        planId: planId,
        sessionId: 'session-$organizationId',
        position: 10,
        songId: 'song-$organizationId',
        songTitle: 'Song $organizationId',
      ),
    ],
  );
}

class _FakePlanningRemoteRefreshRepository
    implements PlanningRemoteRefreshRepository {
  int fetchCallCount = 0;
  final List<String> fetchCallsByOrganizationId = [];
  Object? error;
  Future<PlanningSyncPayload>? nextPayload;
  final Map<String, Future<PlanningSyncPayload>> payloadsByOrganizationId = {};

  @override
  Future<PlanningSyncPayload> fetchPlanningSyncPayload({
    required String organizationId,
    bool Function()? shouldContinue,
  }) async {
    fetchCallCount += 1;
    fetchCallsByOrganizationId.add(organizationId);

    if (error != null) {
      throw error!;
    }

    final deferredPayload = nextPayload;
    if (deferredPayload != null) {
      nextPayload = null;
      return deferredPayload;
    }

    final payload = payloadsByOrganizationId[organizationId];
    if (payload != null) {
      return payload;
    }

    return _payloadFor(organizationId);
  }
}

// Runs the real readAllKeysetPages over three pages (one row, one row, empty)
// with the shouldContinue the controller passes, so a stale-generation abort
// is observable as the number of pages actually fetched.
class _PagedPlanningRemoteRefreshRepository
    implements PlanningRemoteRefreshRepository {
  Object? error;
  int? failAtPage;
  Future<void> Function(int pageIndex)? beforePage;
  int pagesFetched = 0;

  @override
  Future<PlanningSyncPayload> fetchPlanningSyncPayload({
    required String organizationId,
    bool Function()? shouldContinue,
  }) async {
    final fixedError = error;
    if (fixedError != null) {
      throw fixedError;
    }
    var pageIndex = 0;
    await readAllKeysetPages<String, String>(
      fetchPage: ({required String? after, required int limit}) async {
        final index = pageIndex++;
        await beforePage?.call(index);
        pagesFetched += 1;
        if (failAtPage == index) {
          throw Exception('page $index failed');
        }
        return switch (index) {
          0 => ['a'],
          1 => ['b'],
          _ => <String>[],
        };
      },
      keyOf: (row) => row,
      compareKeys: (a, b) => a.compareTo(b),
      pageSize: 10,
      shouldContinue: shouldContinue,
      stream: 'plans',
    );
    return _payloadFor(organizationId);
  }
}

class _RecordingObservability extends NoopObservability {
  final List<({Object error, Map<String, Object?>? extra})> captured = [];

  @override
  void captureException(
    Object error,
    StackTrace stackTrace, {
    Map<String, Object?>? extra,
  }) {
    captured.add((error: error, extra: extra));
  }
}

// Thin DriftPlanningLocalStore subclass that counts calls to
// replaceActiveProjection (and records which organization each call wrote
// for), mirroring _CallCountingSongCatalogStore in
// song_catalog_controller_test.dart. Lets a test prove a guard actually
// prevented a write, rather than only asserting the resulting state.
class _CallCountingPlanningLocalStore extends DriftPlanningLocalStore {
  _CallCountingPlanningLocalStore(super.database);

  int replaceActiveProjectionCallCount = 0;
  final List<String> replaceActiveProjectionOrganizationIds = [];

  @override
  Future<void> replaceActiveProjection({
    required String userId,
    required String organizationId,
    required List<CachedPlanRecord> plans,
    required List<CachedSessionRecord> sessions,
    required List<CachedSessionItemRecord> items,
    required DateTime refreshedAt,
    bool Function()? shouldContinue,
  }) {
    replaceActiveProjectionCallCount += 1;
    replaceActiveProjectionOrganizationIds.add(organizationId);
    return super.replaceActiveProjection(
      userId: userId,
      organizationId: organizationId,
      plans: plans,
      sessions: sessions,
      items: items,
      refreshedAt: refreshedAt,
      shouldContinue: shouldContinue,
    );
  }
}

class _NoopSongCatalogStore implements SongCatalogStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopLastKnownIdentityStore implements LastKnownIdentityStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopLocalDataEventsRecorder implements LocalDataEventsRecorder {
  @override
  Future<void> recordPurge({
    required PurgeTarget target,
    required PurgeReason reason,
    String? userId,
    int? rowsAffected,
  }) async {}

  @override
  Future<void> recordEviction({
    required String target,
    String? userId,
    int? rowsAffected,
  }) async {}

  @override
  Future<void> recordRejectedEmptySnapshot({
    required String userId,
    required String organizationId,
  }) async {}

  @override
  Future<void> recordStorageWriteFailure({String? userId}) async {}

  @override
  Future<void> recordMembershipRevocationMarked({
    required String userId,
  }) async {}

  @override
  Future<void> recordMembershipRevocationCleared({
    required String userId,
  }) async {}

  @override
  Future<void> recordMembershipRevocationPurgeDeclined({
    required String userId,
    required MembershipRevocationPurgeDeclineReason reason,
  }) async {}
}

class _BlockingPlanningLocalStore implements PlanningLocalStore {
  _BlockingPlanningLocalStore({
    required this.replaceStarted,
    required this.commitGate,
  });

  final Completer<void> replaceStarted;
  final Completer<void> commitGate;
  final Map<String, Map<String, PlanDetail>> _detailsByOrg = {};

  @override
  Future<void> replaceActiveProjection({
    required String userId,
    required String organizationId,
    required List<CachedPlanRecord> plans,
    required List<CachedSessionRecord> sessions,
    required List<CachedSessionItemRecord> items,
    required DateTime refreshedAt,
    bool Function()? shouldContinue,
  }) async {
    replaceStarted.complete();
    await commitGate.future;
    if (shouldContinue != null && !shouldContinue()) {
      throw const PlanningProjectionAbortedException();
    }

    _detailsByOrg[organizationId] = {
      for (final plan in plans)
        plan.id: PlanDetail(
          plan: PlanSummary(
            id: plan.id,
            slug: plan.slug,
            name: plan.name,
            description: plan.description,
            scheduledFor: plan.scheduledFor,
            updatedAt: plan.updatedAt,
          ),
          sessions: const [],
        ),
    };
  }

  @override
  Future<List<PlanSummary>> readPlanSummaries({
    required String userId,
    required String organizationId,
  }) async {
    return _detailsByOrg[organizationId]?.values
            .map((detail) => detail.plan)
            .toList(growable: false) ??
        const [];
  }

  @override
  Future<PlanDetail?> readPlanDetail({
    required String userId,
    required String organizationId,
    required String planId,
  }) async {
    return _detailsByOrg[organizationId]?[planId];
  }

  @override
  Future<PlanSummary?> readPlanSummaryBySlug({
    required String userId,
    required String organizationId,
    required String planSlug,
  }) async {
    final details = _detailsByOrg[organizationId]?.values;
    if (details == null) {
      return null;
    }

    for (final detail in details) {
      if (detail.plan.slug == planSlug) {
        return detail.plan;
      }
    }
    return null;
  }

  @override
  Future<PlanDetail?> readPlanDetailBySlug({
    required String userId,
    required String organizationId,
    required String planSlug,
  }) async {
    final details = _detailsByOrg[organizationId]?.values;
    if (details == null) {
      return null;
    }

    for (final detail in details) {
      if (detail.plan.slug == planSlug) {
        return detail;
      }
    }
    return null;
  }

  @override
  Future<bool> hasProjection({
    required String userId,
    required String organizationId,
  }) async {
    return _detailsByOrg.containsKey(organizationId);
  }

  @override
  Future<int> countSongReferences({
    required String userId,
    required String organizationId,
    required String songId,
  }) async {
    return 0;
  }

  @override
  Future<String?> readLatestCachedOrganizationId({
    required String userId,
  }) async {
    return _detailsByOrg.keys.isEmpty ? null : _detailsByOrg.keys.first;
  }

  @override
  Future<void> deletePlanningDataForUser({
    required String userId,
    bool Function()? shouldContinue,
  }) async {
    _detailsByOrg.clear();
  }

  @override
  Future<void> applyAcceptedWrite({
    required String userId,
    required String organizationId,
    required PlanningAcceptedWriteGate gate,
    required Future<void> Function() apply,
  }) => apply();

  @override
  Future<void> deleteSyncedPlan({
    required String userId,
    required String organizationId,
    required String planId,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> deleteSyncedSession({
    required String userId,
    required String organizationId,
    required String sessionId,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> applySyncedSessionItemKey({
    required String userId,
    required String organizationId,
    required String sessionItemId,
    required int version,
    required int? transpose,
    required int? capo,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> deleteSyncedSessionItem({
    required String userId,
    required String organizationId,
    required String sessionId,
    required String sessionItemId,
    required int sessionVersion,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> upsertSyncedPlan({
    required String userId,
    required String organizationId,
    required CachedPlanRecord plan,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> upsertSyncedSession({
    required String userId,
    required String organizationId,
    required CachedSessionRecord session,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> replaceSyncedSessionOrder({
    required String userId,
    required String organizationId,
    required String planId,
    required List<String> orderedSessionIds,
    List<int>? orderedSessionPositions,
    required int planVersion,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> upsertSyncedSessionItem({
    required String userId,
    required String organizationId,
    required CachedSessionItemRecord item,
    required int sessionVersion,
    required DateTime refreshedAt,
  }) async {}

  @override
  Future<void> replaceSyncedSessionItemOrder({
    required String userId,
    required String organizationId,
    required String sessionId,
    required List<String> orderedSessionItemIds,
    List<int>? orderedSessionItemPositions,
    required int sessionVersion,
    required DateTime refreshedAt,
  }) async {}
}
