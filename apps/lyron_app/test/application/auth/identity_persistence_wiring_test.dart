import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyron_app/src/application/active_organization_resolution.dart';
import 'package:lyron_app/src/application/auth/app_auth_controller.dart';
import 'package:lyron_app/src/application/auth/auth_repository.dart';
import 'package:lyron_app/src/application/auth/last_known_identity.dart';
import 'package:lyron_app/src/application/auth/pending_local_work_counter.dart';
import 'package:lyron_app/src/application/auth/reauth_prompt_controller.dart';
import 'package:lyron_app/src/application/planning/planning_mutation_sync_types.dart';
import 'package:lyron_app/src/application/providers.dart';
import 'package:lyron_app/src/application/storage/local_data_lifecycle.dart';
import 'package:lyron_app/src/domain/auth/app_auth_session.dart';
import 'package:lyron_app/src/domain/auth/app_auth_status.dart';
import 'package:lyron_app/src/domain/auth/sign_in_method.dart';
import 'package:lyron_app/src/domain/song/song_source.dart';
import 'package:lyron_app/src/domain/song/song_summary.dart';
import 'package:lyron_app/src/offline/planning/planning_local_database.dart';
import 'package:lyron_app/src/offline/planning/planning_local_store.dart';
import 'package:lyron_app/src/offline/song_catalog/song_catalog_database.dart';
import 'package:lyron_app/src/offline/song_catalog/song_catalog_store.dart';

import '../../support/drift_test_setup.dart';

void main() {
  suppressDriftMultipleDatabaseWarnings();

  late _RecordingLastKnownIdentityStore identityStore;
  late _FakeAuthRepository authRepository;
  late AppAuthController authController;

  setUp(() async {
    identityStore = _RecordingLastKnownIdentityStore();
    authRepository = _FakeAuthRepository();
    addTearDown(authRepository.dispose);
    authController = AppAuthController(authRepository);
  });

  test(
    'signedIn writes the active organization and signedOut clears the identity',
    () async {
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async =>
                const ActiveOrganizationResolution.selected('org-selected'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-1');
      expect(identityStore.writes.single.email, 'user@example.com');
      expect(identityStore.writes.single.organizationId, 'org-selected');
      expect(identityStore.clearCount, 0);

      await authController.signOut();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.clearCount, 1);
      expect(authController.state.status, AppAuthStatus.signedOut);
    },
  );

  test(
    'signedOut with no observed current user clears nothing (SO4)',
    () async {
      // SO4 (docs/specs/2026-10-07-sign-out-pending-work-guard.md): the
      // sign-out clear takes the user who signed out. This controller has no
      // identity store, so the null restored session maps to signedOut
      // without any current user ever being observed; the row on file
      // belongs to nobody this provider acted for, and an unknown
      // signing-out user never authorises a clear.
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-2',
          email: 'other@example.com',
          organizationId: 'org-2',
        ),
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(authController.state.status, AppAuthStatus.signedOut);
      expect(identityStore.clearCount, 0);
      expect((await identityStore.read())?.userId, 'user-2');
    },
  );

  test(
    'signedIn falls back to the cached organization when active lookup is unavailable',
    () async {
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      final cachedDatabase = SongCatalogDatabase.inMemory();
      final cachedStore = DriftSongCatalogStore(cachedDatabase);
      await cachedStore.replaceActiveSnapshot(
        userId: 'user-1',
        organizationId: 'org-cached',
        summaries: const [SongSummary(id: 'song-1', title: 'Cached Song')],
        sources: const [
          SongSource(id: 'song-1', source: '{title: Cached Song}'),
        ],
        refreshedAt: DateTime.utc(2026, 6, 28, 12),
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogStoreProvider.overrideWithValue(cachedStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async =>
                const ActiveOrganizationResolution.unknownConnectivityFailure(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await cachedDatabase.close();
      });

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.organizationId, 'org-cached');
      expect(identityStore.clearCount, 0);
    },
  );

  test(
    // YELLOW 4 (final whole-branch review, D5.2): membershipResolutionProvider
    // is resolveWithCachedFallback, so an UnknownConnectivityFailure with a
    // cached organization id arrives at persistIdentity's signedIn branch
    // as an ordinary ActiveOrganizationSelected -- indistinguishable, from
    // that branch's point of view, from a genuine fresh non-empty
    // resolution. D5.2 forbids a connectivity failure from moving the
    // marker in EITHER direction; a cached-fallback Selected must leave an
    // existing marker exactly as it found it.
    'signedIn falling back to a cached organization after a connectivity '
    'failure leaves an existing membership-revocation marker set',
    () async {
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user@example.com',
          organizationId: 'org-cached',
        ),
        membershipRevokedAt: DateTime.utc(2026, 8, 20, 12),
      );
      final cachedDatabase = SongCatalogDatabase.inMemory();
      final cachedStore = DriftSongCatalogStore(cachedDatabase);
      await cachedStore.replaceActiveSnapshot(
        userId: 'user-1',
        organizationId: 'org-cached',
        summaries: const [SongSummary(id: 'song-1', title: 'Cached Song')],
        sources: const [
          SongSource(id: 'song-1', source: '{title: Cached Song}'),
        ],
        refreshedAt: DateTime.utc(2026, 6, 28, 12),
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogStoreProvider.overrideWithValue(cachedStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async =>
                const ActiveOrganizationResolution.unknownConnectivityFailure(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await cachedDatabase.close();
      });

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.organizationId, 'org-cached');
      expect(
        identityStore.membershipRevokedAt,
        isNotNull,
        reason:
            'a connectivity failure -- even one resolved to a usable '
            'organization id through the cached fallback -- must never '
            'clear an outstanding membership-revocation marker (D5.2)',
      );
    },
  );

  // F-D (docs/specs/2026-09-28-offline-catalog-local-first-visibility.md,
  // Task 2.4): persistNewIdentity's unknown/unresolvable-membership branch
  // must not clobber a previously-known, good organizationId with null on
  // an ordinary same-user signedIn re-edge (token refresh, foreground
  // resume, re-sign-in) -- that starves the local-first context path.
  group('F-D: unknown-resolution branch preserves organizationId', () {
    test('same-user connectivity-failure resolution preserves the prior '
        'organizationId instead of overwriting it with null', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user@example.com',
          organizationId: 'org-known',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async =>
                const ActiveOrganizationResolution.unknownConnectivityFailure(),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-1');
      expect(identityStore.writes.single.organizationId, 'org-known');
    });

    test('same-user unresolvable (non-connectivity, resolution == null) '
        'preserves the prior organizationId instead of overwriting it with '
        'null', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user@example.com',
          organizationId: 'org-known',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          // Throwing here makes membershipResolutionDetailedProvider's
          // await propagate out of resolveRaw(), which the listener's
          // own try/catch turns into `resolution = null` -- the "an
          // uninitialized backend" branch called out at auth_providers
          // .dart:221-227.
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => throw StateError('backend unavailable'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-1');
      expect(identityStore.writes.single.organizationId, 'org-known');
    });

    test('regression guard: a genuinely new user (no prior identity row) with '
        'an unknown resolution still gets organizationId: null', () async {
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async =>
                const ActiveOrganizationResolution.unknownConnectivityFailure(),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-1');
      expect(identityStore.writes.single.organizationId, isNull);
    });
  });

  test(
    'stale signedIn persistence does not rewrite after signedOut clears identity',
    () async {
      final membershipLookup = Completer<ActiveOrganizationResolution>();
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () => membershipLookup.future,
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);

      await authController.signOut();
      await Future<void>.delayed(Duration.zero);
      membershipLookup.complete(
        const ActiveOrganizationResolution.selected('org-selected'),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, isEmpty);
      // SO4 (docs/specs/2026-10-07-sign-out-pending-work-guard.md,
      // intentional change 4): user-1's identity was never written, so the
      // sign-out clear, scoped to user-1, finds no row of user-1 and clears
      // nothing. The subject of this test, no rewrite after the sign-out, is
      // unchanged.
      expect(identityStore.clearCount, 0);
      expect(authController.state.status, AppAuthStatus.signedOut);
    },
  );

  test(
    'stale signedIn persistence does not write after sessionExpired',
    () async {
      final membershipLookup = Completer<ActiveOrganizationResolution>();
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user@example.com',
      );
      // See the D2-rule comment in the 'sessionExpired does not clear the
      // stored identity' test above: the controller needs its own seeded
      // identity for the null event below to land on sessionExpired rather
      // than signedOut.
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user@example.com',
          organizationId: 'org-1',
        ),
      );
      authController = AppAuthController(
        authRepository,
        lastKnownIdentityStore: identityStore,
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () => membershipLookup.future,
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await Future<void>.delayed(Duration.zero);

      authRepository.emit(null);
      await Future<void>.delayed(Duration.zero);
      membershipLookup.complete(
        const ActiveOrganizationResolution.selected('org-selected'),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(identityStore.writes, isEmpty);
      expect(identityStore.clearCount, 0);
      expect(authController.state.status, AppAuthStatus.sessionExpired);
    },
  );

  // D5 (docs/specs/2026-08-19-local-data-durability-contract.md, ADR-035
  // Phase 4, Task 4.1 -- Step 1 of 2): VerifiedEmptyMembershipCleanupCoordinator
  // used to purge the identity row (and catalog/planning data) on a SINGLE
  // verified-empty resolution -- exactly the single-confirmation purge D5
  // exists to prevent. These three tests used to prove properties of that
  // purge (an epoch bump that discarded a stale concurrent write, a
  // synchronous controller-cache clear, and a durable-clear failure leaving
  // the cache untouched); they now prove the opposite invariant Step 1
  // requires -- that a single resolution deletes nothing at all -- per the
  // task instructions that explicitly call out this call site.
  test('a single verified-empty resolution records the marker and does not '
      'clear the identity, so a concurrent legitimate resolution is not '
      'discarded', () async {
    final membershipLookup = Completer<ActiveOrganizationResolution>();
    authRepository.currentSession = const AppAuthSession(
      userId: 'user-1',
      email: 'user@example.com',
    );
    final planningDatabase = PlanningLocalDatabase.inMemory();
    final songDatabase = SongCatalogDatabase.inMemory();
    final container = ProviderContainer(
      overrides: [
        appAuthControllerProvider.overrideWith((_) => authController),
        lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
        planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
        songCatalogDatabaseProvider.overrideWithValue(songDatabase),
        activeOrganizationResolutionProvider.overrideWithValue(
          () => membershipLookup.future,
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await planningDatabase.close();
      await songDatabase.close();
    });

    container.read(appAuthListenableProvider);
    await authController.restoreSession();
    await Future<void>.delayed(Duration.zero);

    await container
        .read(verifiedEmptyMembershipCleanupCoordinatorProvider)
        .handleVerifiedEmptyMembership(userId: 'user-1');
    membershipLookup.complete(
      const ActiveOrganizationResolution.selected('org-selected'),
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    // Nothing was deleted -- the marker was recorded (a first
    // confirmation), and the concurrent org-selected resolution wrote
    // normally, unimpeded.
    expect(identityStore.clearCount, 0);
    expect(identityStore.writes, hasLength(1));
    expect(identityStore.writes.single.organizationId, 'org-selected');
    expect(authController.state.status, AppAuthStatus.signedIn);
  });

  test('a single verified-empty resolution does not clear the controller '
      'cache -- a later null session still maps to sessionExpired, exactly '
      'as it would with no marker at all', () async {
    // Seed the controller with a prior identity, the same way
    // 'sessionExpired does not clear the stored identity' does.
    identityStore.seed(
      const LastKnownIdentity(
        userId: 'user-1',
        email: 'user@example.com',
        organizationId: 'org-1',
      ),
    );
    authController = AppAuthController(
      authRepository,
      lastKnownIdentityStore: identityStore,
    );
    authRepository.currentSession = const AppAuthSession(
      userId: 'user-1',
      email: 'user@example.com',
    );
    final planningDatabase = PlanningLocalDatabase.inMemory();
    final songDatabase = SongCatalogDatabase.inMemory();
    final container = ProviderContainer(
      overrides: [
        appAuthControllerProvider.overrideWith((_) => authController),
        lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
        planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
        songCatalogDatabaseProvider.overrideWithValue(songDatabase),
        activeOrganizationResolutionProvider.overrideWithValue(
          () async => const ActiveOrganizationResolution.selected('org-1'),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await planningDatabase.close();
      await songDatabase.close();
    });

    container.read(appAuthListenableProvider);
    await authController.restoreSession();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(authController.lastKnownIdentity, isNotNull);

    await container
        .read(verifiedEmptyMembershipCleanupCoordinatorProvider)
        .handleVerifiedEmptyMembership(userId: 'user-1');
    await Future<void>.delayed(Duration.zero);

    // Step 1: a single resolution deletes nothing at all -- the identity
    // row, and therefore the controller's cache of it, is untouched.
    expect(identityStore.clearCount, 0);
    expect(authController.lastKnownIdentity, isNotNull);

    authRepository.emit(null);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    // The identity was never cleared, so this is the offline-authenticated
    // path (D2/D3), not a genuine sign-out.
    expect(authController.state.status, AppAuthStatus.sessionExpired);
  });

  test('a resolveEmptyMembership storage failure propagates and leaves the '
      'controller cache untouched -- mirrors PR #73 review finding 2 for '
      "the gate's own atomic operation: a failure must never look like it "
      'committed', () async {
    identityStore.seed(
      const LastKnownIdentity(
        userId: 'user-1',
        email: 'user@example.com',
        organizationId: 'org-1',
      ),
    );
    authController = AppAuthController(
      authRepository,
      lastKnownIdentityStore: identityStore,
    );
    authRepository.currentSession = const AppAuthSession(
      userId: 'user-1',
      email: 'user@example.com',
    );
    final planningDatabase = PlanningLocalDatabase.inMemory();
    final songDatabase = SongCatalogDatabase.inMemory();
    final container = ProviderContainer(
      overrides: [
        appAuthControllerProvider.overrideWith((_) => authController),
        lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
        planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
        songCatalogDatabaseProvider.overrideWithValue(songDatabase),
        activeOrganizationResolutionProvider.overrideWithValue(
          () async => const ActiveOrganizationResolution.selected('org-1'),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await planningDatabase.close();
      await songDatabase.close();
    });

    container.read(appAuthListenableProvider);
    await authController.restoreSession();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(authController.lastKnownIdentity, isNotNull);

    identityStore.throwOnResolveEmptyMembership = true;
    await expectLater(
      container
          .read(verifiedEmptyMembershipCleanupCoordinatorProvider)
          .handleVerifiedEmptyMembership(userId: 'user-1'),
      throwsStateError,
    );

    expect(identityStore.clearCount, 0);
    expect(authController.lastKnownIdentity, isNotNull);
    expect(authController.lastKnownIdentity?.userId, 'user-1');
  });

  test('sessionExpired does not clear the stored identity', () async {
    authRepository.currentSession = const AppAuthSession(
      userId: 'user-1',
      email: 'user@example.com',
    );
    // Under the D2 rule, a null session only stays offline-authenticated
    // (sessionExpired) when AppAuthController's own identity cache has
    // something to protect. Seed it directly (bypassing write/clearCount
    // recording) to model an identity already persisted from a prior
    // session, and rebuild the controller wired to this store -- the
    // default from setUp has none wired at all.
    identityStore.seed(
      const LastKnownIdentity(
        userId: 'user-1',
        email: 'user@example.com',
        organizationId: 'org-1',
      ),
    );
    authController = AppAuthController(
      authRepository,
      lastKnownIdentityStore: identityStore,
    );
    final container = ProviderContainer(
      overrides: [
        appAuthControllerProvider.overrideWith((_) => authController),
        lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
        activeOrganizationResolutionProvider.overrideWithValue(
          () async => const ActiveOrganizationResolution.selected('org-1'),
        ),
      ],
    );
    addTearDown(container.dispose);

    container.read(appAuthListenableProvider);
    await authController.restoreSession();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    authRepository.emit(null);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(identityStore.writes, hasLength(1));
    expect(identityStore.clearCount, 0);
    expect(authController.state.status, AppAuthStatus.sessionExpired);
  });

  group('different-user reauth resolution on the live signedIn edge', () {
    // Several awaits separate the signedIn edge firing from the resolution
    // settling (identity read, membership resolution, the pending-work
    // count, and -- on the confirm path -- the dialog answer). A single
    // `delayed(Duration.zero)` is not always enough to drain them all.
    Future<void> pump([int times = 6]) async {
      for (var i = 0; i < times; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    late SongCatalogDatabase songDatabase;
    late DriftSongCatalogStore songStore;
    late PlanningLocalDatabase planningDatabase;
    late DriftPlanningLocalStore planningStore;

    setUp(() {
      songDatabase = SongCatalogDatabase.inMemory();
      songStore = DriftSongCatalogStore(songDatabase);
      planningDatabase = PlanningLocalDatabase.inMemory();
      planningStore = DriftPlanningLocalStore(planningDatabase);
    });

    tearDown(() async {
      await songDatabase.close();
      await planningDatabase.close();
    });

    Future<void> seedPriorUserData({
      String userId = 'user-1',
      String organizationId = 'org-1',
    }) async {
      await songStore.replaceActiveSnapshot(
        userId: userId,
        organizationId: organizationId,
        summaries: const [SongSummary(id: 'song-1', title: "Prior's Song")],
        sources: const [
          SongSource(id: 'song-1', source: "{title: Prior's Song}"),
        ],
        refreshedAt: DateTime.utc(2026, 7, 1),
      );
      await planningStore.replaceActiveProjection(
        userId: userId,
        organizationId: organizationId,
        plans: [
          CachedPlanRecord(
            id: 'plan-1',
            name: "Prior's Plan",
            description: null,
            scheduledFor: null,
            updatedAt: DateTime.utc(2026, 7, 1),
          ),
        ],
        sessions: const [],
        items: const [],
        refreshedAt: DateTime.utc(2026, 7, 1),
      );
    }

    Future<bool> priorSongsStillPresent({
      String userId = 'user-1',
      String organizationId = 'org-1',
    }) async {
      final songs = await songStore.readActiveSummaries(
        userId: userId,
        organizationId: organizationId,
      );
      return songs.isNotEmpty;
    }

    Future<bool> priorPlanningProjectionStillPresent({
      String userId = 'user-1',
      String organizationId = 'org-1',
    }) {
      return planningStore.hasProjection(
        userId: userId,
        organizationId: organizationId,
      );
    }

    Future<void> expectUserWideWorkRequiresConfirmation(
      Future<void> Function() seedWork,
    ) async {
      await seedPriorUserData();
      await seedWork();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      expect(
        identityStore.clearCount,
        0,
        reason: 'user-wide local work must not be wiped before confirmation',
      );
      expect(await priorSongsStillPresent(), isTrue);
      expect(await priorPlanningProjectionStillPresent(), isTrue);
      final prompt = container.read(reauthPromptControllerProvider);
      expect(prompt.pending, isNotNull);
      expect(
        (prompt.pending! as ReauthDifferentUserPrompt).email,
        'user1@example.com',
      );

      prompt.answer(false);
      await pump();
    }

    test(
      'non-pending planning work prevents silent wipe before confirmation',
      () async {
        await expectUserWideWorkRequiresConfirmation(() {
          return planningDatabase
              .into(planningDatabase.cachedPlanningMutations)
              .insert(
                CachedPlanningMutationsCompanion.insert(
                  userId: 'user-1',
                  organizationId: 'org-1',
                  aggregateType: 'plan',
                  aggregateId: 'accepted-plan',
                  mutationKind: PlanningMutationKind.planEdit.value,
                  syncStatus: PlanningMutationSyncStatus.accepted.value,
                  orderKey: 1,
                  updatedAt: DateTime.utc(2026, 8, 2),
                ),
              );
        });
      },
    );

    test(
      'planning work in a second organization prevents silent wipe before confirmation',
      () async {
        await expectUserWideWorkRequiresConfirmation(() {
          return planningDatabase
              .into(planningDatabase.cachedPlanningMutations)
              .insert(
                CachedPlanningMutationsCompanion.insert(
                  userId: 'user-1',
                  organizationId: 'org-2',
                  aggregateType: 'plan',
                  aggregateId: 'second-org-plan',
                  mutationKind: PlanningMutationKind.planEdit.value,
                  syncStatus: PlanningMutationSyncStatus.pending.value,
                  orderKey: 1,
                  updatedAt: DateTime.utc(2026, 8, 2),
                ),
              );
        });
      },
    );

    test(
      'song work in a second organization prevents silent wipe before confirmation',
      () async {
        await expectUserWideWorkRequiresConfirmation(() {
          return songDatabase
              .into(songDatabase.cachedCatalogSongMutations)
              .insert(
                CachedCatalogSongMutationsCompanion.insert(
                  userId: 'user-1',
                  organizationId: 'org-2',
                  songId: 'second-org-song',
                  slug: 'second-org-song',
                  title: 'Second org song',
                  source: '{title: Second org song}',
                  version: 2,
                  syncStatus: SongSyncStatus.pendingUpdate.value,
                ),
              );
        });
      },
    );

    test('outcome 1: same user flushes -- nothing wiped, no dialog', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user1@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-1'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-1');
      expect(identityStore.clearCount, 0);
      expect(container.read(reauthPromptControllerProvider).pending, isNull);
    });

    test('outcome 2: different user with zero pending wipes the prior user '
        'and proceeds without a dialog', () async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      // The default (non-overridden) pendingLocalWorkCounterProvider is
      // used here deliberately: against the fresh, empty mutation tables
      // in these in-memory databases it naturally counts zero, so this
      // test also exercises the real provider wiring end to end, not
      // just a stubbed count.
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      expect(container.read(reauthPromptControllerProvider).pending, isNull);
      expect(identityStore.clearCount, 1);
      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-2');
      expect(await priorSongsStillPresent(), isFalse);
      expect(await priorPlanningProjectionStillPresent(), isFalse);
      expect(authController.state.status, AppAuthStatus.signedIn);
      expect(authController.state.session?.userId, 'user-2');
    });

    // F-D regression guard: persistNewIdentity IS reached on the
    // different-user wipe path too (wipePriorAndProceedFor calls it
    // directly after the prior user's data and identity ROW are cleared --
    // see auth_providers.dart:464). What makes the fix still correct here
    // is that the closure's captured `priorIdentity` local is the STALE
    // prior (different) user, unaffected by the store clear, so
    // `priorIdentity.userId == session.userId` is false and the branch
    // still writes organizationId: null for the new user, same as before
    // this fix.
    test('different-user wipe-and-proceed with an unknown resolution still '
        'writes organizationId: null for the new user', () async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async =>
                const ActiveOrganizationResolution.unknownConnectivityFailure(),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      expect(container.read(reauthPromptControllerProvider).pending, isNull);
      expect(identityStore.clearCount, 1);
      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-2');
      expect(identityStore.writes.single.organizationId, isNull);
    });

    test('outcome 3: different user with pending work is confirmed first; on '
        'confirm the prior catalog, planning data and identity are wiped and '
        'the new session proceeds', () async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      String? seenUserId;
      final counter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) async {
          seenUserId = userId;
          return 0;
        },
        readSongPendingWorkCount: ({required userId}) async => 3,
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          pendingLocalWorkCounterProvider.overrideWithValue(counter),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      final prompt = container.read(reauthPromptControllerProvider);
      expect(prompt.pending, isNotNull);
      expect(
        (prompt.pending! as ReauthDifferentUserPrompt).email,
        'user1@example.com',
      );
      expect((prompt.pending! as ReauthDifferentUserPrompt).pendingCount, 3);
      expect(seenUserId, 'user-1');
      // Nothing destroyed yet -- confirmation has not resolved.
      expect(identityStore.clearCount, 0);
      expect(await priorSongsStillPresent(), isTrue);
      expect(await priorPlanningProjectionStillPresent(), isTrue);

      prompt.answer(true);
      await pump();

      expect(identityStore.clearCount, 1);
      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-2');
      expect(await priorSongsStillPresent(), isFalse);
      expect(await priorPlanningProjectionStillPresent(), isFalse);
      expect(authController.state.status, AppAuthStatus.signedIn);
      expect(authController.state.session?.userId, 'user-2');
    });

    // RW2/RW4: the wipe recounts right before deleting. [songReads] and
    // [planningReads] answer call by call (an Object that is an int is
    // returned, anything else is thrown); the last entry repeats.
    Future<ProviderContainer> startDifferentUserEdge({
      required List<Object> songReads,
      required List<Object> planningReads,
      Completer<void>? holdSecondSongRead,
      void Function()? onSecondSongRead,
      String? importRunningForUserId,
    }) async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      Future<int> next(List<Object> reads, int call) async {
        final answer = reads[call < reads.length ? call : reads.length - 1];
        if (answer is int) return answer;
        throw StateError('count unreadable');
      }

      var songCalls = 0;
      var planningCalls = 0;
      final counter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) =>
            next(planningReads, planningCalls++),
        readSongPendingWorkCount: ({required userId}) {
          final call = songCalls++;
          if (call == 1) onSecondSongRead?.call();
          return call == 1 && holdSecondSongRead != null
              ? holdSecondSongRead.future.then((_) => next(songReads, 1))
              : next(songReads, call);
        },
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          pendingLocalWorkCounterProvider.overrideWithValue(counter),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);
      if (importRunningForUserId != null) {
        container
            .read(importRunTrackerProvider)
            .report(Object(), userId: importRunningForUserId, running: true);
      }
      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();
      return container;
    }

    void expectNothingDeletedAndBackAsPriorUser() {
      expect(identityStore.clearCount, 0);
      expect(identityStore.writes, isEmpty);
      expect(authRepository.signOutCalls, 1);
      expect(authController.state.status, AppAuthStatus.sessionExpired);
      expect(authController.state.lastKnownSession?.userId, 'user-1');
    }

    test('RW2: a recount lower than the confirmed count still wipes', () async {
      final container = await startDifferentUserEdge(
        songReads: [3, 2],
        planningReads: [0],
      );
      final prompt = container.read(reauthPromptControllerProvider);
      expect((prompt.pending! as ReauthDifferentUserPrompt).pendingCount, 3);

      prompt.answer(true);
      await pump();

      expect(await priorSongsStillPresent(), isFalse);
      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-2');
      expect(authController.state.status, AppAuthStatus.signedIn);
      expect(authController.state.session?.userId, 'user-2');
    });

    test('RW2/RW4: a recount higher than the confirmed count deletes nothing '
        'and returns to the prior user', () async {
      final container = await startDifferentUserEdge(
        songReads: [3, 4],
        planningReads: [0],
      );
      container.read(reauthPromptControllerProvider).answer(true);
      await pump();

      expect(await priorSongsStillPresent(), isTrue);
      expectNothingDeletedAndBackAsPriorUser();
    });

    test('RW2/RW4: an unreadable recount of a known count deletes nothing and '
        'returns to the prior user', () async {
      final container = await startDifferentUserEdge(
        songReads: [3, StateError('x')],
        planningReads: [0],
      );
      container.read(reauthPromptControllerProvider).answer(true);
      await pump();

      expect(await priorSongsStillPresent(), isTrue);
      expectNothingDeletedAndBackAsPriorUser();
    });

    test('RW4: a newer signedIn edge superseding during the recount deletes '
        'nothing and does not cancel', () async {
      final recountHeld = Completer<void>();
      final container = await startDifferentUserEdge(
        songReads: [3, 3],
        planningReads: [0],
        holdSecondSongRead: recountHeld,
      );
      container.read(reauthPromptControllerProvider).answer(true);
      await pump();

      final newerEdgeObserved = Completer<void>();
      void observeNewerEdge() {
        if (authController.state.session?.userId == 'user-3' &&
            !newerEdgeObserved.isCompleted) {
          newerEdgeObserved.complete();
        }
      }

      authController.addListener(observeNewerEdge);
      addTearDown(() => authController.removeListener(observeNewerEdge));
      authRepository.emit(
        const AppAuthSession(userId: 'user-3', email: 'user3@example.com'),
      );
      await newerEdgeObserved.future;

      recountHeld.complete();
      await pump();

      expect(authRepository.signOutCalls, 0);
      expect(identityStore.clearCount, 0);
      expect(await priorSongsStillPresent(), isTrue);
      expect(await priorPlanningProjectionStillPresent(), isTrue);
    });

    test('RW3 check 1: an import running when the user confirms declines '
        'before any recount', () async {
      final owner = Object();
      final recountHeld = Completer<void>();
      late ProviderContainer container;
      var recounted = false;
      container = await startDifferentUserEdge(
        songReads: [3, 3],
        planningReads: [0],
        holdSecondSongRead: recountHeld,
        // With check 1 no recount starts; if one does, the import has ended
        // and the count is unchanged, so only check 1 can decline.
        onSecondSongRead: () {
          recounted = true;
          container
              .read(importRunTrackerProvider)
              .report(owner, userId: 'user-1', running: false);
          recountHeld.complete();
        },
      );
      final prompt = container.read(reauthPromptControllerProvider);
      expect((prompt.pending! as ReauthDifferentUserPrompt).pendingCount, 3);
      container
          .read(importRunTrackerProvider)
          .report(owner, userId: 'user-1', running: true);

      prompt.answer(true);
      await pump();

      expect(recounted, isFalse);
      expect(await priorSongsStillPresent(), isTrue);
      expect(await priorPlanningProjectionStillPresent(), isTrue);
      expectNothingDeletedAndBackAsPriorUser();
    });

    test('RW3 check 2: an import starting during the recount declines '
        'right before the deletion', () async {
      final owner = Object();
      final recountHeld = Completer<void>();
      final container = await startDifferentUserEdge(
        songReads: [3, 3],
        planningReads: [0],
        holdSecondSongRead: recountHeld,
      );
      final prompt = container.read(reauthPromptControllerProvider);
      expect((prompt.pending! as ReauthDifferentUserPrompt).pendingCount, 3);
      expect(
        container.read(importRunTrackerProvider).isRunningFor('user-1'),
        isFalse,
      );

      prompt.answer(true);
      await pump();
      container
          .read(importRunTrackerProvider)
          .report(owner, userId: 'user-1', running: true);
      recountHeld.complete();
      await pump();

      expect(await priorSongsStillPresent(), isTrue);
      expect(await priorPlanningProjectionStillPresent(), isTrue);
      expectNothingDeletedAndBackAsPriorUser();
    });

    test('RW3 per user: an import running for the NEW user does not decline '
        'a zero-count different-user resolution', () async {
      await startDifferentUserEdge(
        songReads: [0],
        planningReads: [0],
        importRunningForUserId: 'user-2',
      );

      expect(await priorSongsStillPresent(), isFalse);
      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-2');
      expect(authController.state.status, AppAuthStatus.signedIn);
      expect(authController.state.session?.userId, 'user-2');
      expect(authRepository.signOutCalls, 0);
    });

    test('RW2: a confirmed unknown count is not recounted and wipes', () async {
      final container = await startDifferentUserEdge(
        songReads: [3],
        planningReads: [StateError('x')],
      );
      final prompt = container.read(reauthPromptControllerProvider);
      expect(
        (prompt.pending! as ReauthDifferentUserPrompt).pendingCount,
        isNull,
      );

      prompt.answer(true);
      await pump();

      expect(await priorSongsStillPresent(), isFalse);
      expect(identityStore.writes, hasLength(1));
      expect(identityStore.writes.single.userId, 'user-2');
      expect(authController.state.status, AppAuthStatus.signedIn);
      expect(authController.state.session?.userId, 'user-2');
    });

    test('RW2/RW4: work appearing after a zero count (no prompt shown) '
        'deletes nothing and returns to the prior user', () async {
      final container = await startDifferentUserEdge(
        songReads: [0, 1],
        planningReads: [0],
      );

      expect(container.read(reauthPromptControllerProvider).pending, isNull);
      expect(await priorSongsStillPresent(), isTrue);
      expectNothingDeletedAndBackAsPriorUser();
    });

    test('a wipe whose song deletion throws falls back to cancel instead of '
        'stranding the prior data while presenting as the new user -- '
        'Finding 1, PR #64 review', () async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      final failingSongStore = _FailingDeleteSongCatalogStore(songStore)
        ..failDeleteCatalogsForUser = true;
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogStoreProvider.overrideWithValue(failingSongStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      final reportedErrors = <Object>[];
      final originalOnError = FlutterError.onError;
      FlutterError.onError = (details) => reportedErrors.add(details.exception);
      addTearDown(() => FlutterError.onError = originalOnError);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      // The device must not be left presenting as the new user (user-2)
      // while the prior user's data sits stranded with no signal: the
      // failed wipe falls back to exactly the state an explicit cancel
      // produces.
      expect(authController.state.status, AppAuthStatus.sessionExpired);
      expect(authController.state.lastKnownSession?.userId, 'user-1');
      expect(authController.state.session, isNull);
      // The identity store must still name the PRIOR user so a later
      // signedIn edge retries the wipe -- not cleared, not overwritten
      // with the new user, as a half-finished wipe would otherwise do.
      expect(identityStore.clearCount, 0);
      expect(identityStore.writes, isEmpty);
      final stillStored = await identityStore.read();
      expect(stillStored?.userId, 'user-1');
      // The failure must be observable, not silently dropped in release.
      expect(reportedErrors, isNotEmpty);
      // No prompt was ever needed for this path (zero pending count):
      // confirm the failure is in the direct-wipe branch, not the
      // confirm-dialog branch.
      expect(container.read(reauthPromptControllerProvider).pending, isNull);
    });

    test('a wipe whose deletions and clear succeed but the new-identity write '
        'throws leaves the store empty and does NOT misrepresent the app as '
        'the prior user -- Finding A, 2026-08-06 remediation round', () async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      // Zero pending count (default, real reader against empty tables, as
      // in outcome 2 above): the wipe runs directly, no confirm dialog.
      identityStore.throwOnWrite = true;
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      final reportedErrors = <Object>[];
      final originalOnError = FlutterError.onError;
      FlutterError.onError = (details) => reportedErrors.add(details.exception);
      addTearDown(() => FlutterError.onError = originalOnError);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      // The deletions and the clear genuinely succeeded: the prior user's
      // local data is really gone, and the identity store was really
      // cleared.
      expect(await priorSongsStillPresent(), isFalse);
      expect(await priorPlanningProjectionStillPresent(), isFalse);
      expect(identityStore.clearCount, 1);
      // The terminal write for the NEW identity never landed (it threw),
      // and -- unlike a failure in the destructive part above -- nothing
      // here re-writes the PRIOR identity back either: the store is left
      // genuinely empty, honestly reflecting that neither identity is
      // currently persisted, rather than resurrecting a prior-user row
      // that no longer has any data behind it.
      expect(identityStore.writes, isEmpty);
      final stillStored = await identityStore.read();
      expect(stillStored, isNull);
      // The failure must still be observable, not silently dropped.
      expect(reportedErrors, isNotEmpty);
      // The live app state is untouched by this failure: it was already
      // signedIn as user-2 (the real, live backend session) before this
      // listener ran, and stays that way. The OLD behavior -- routing
      // this failure through the same fallback as a destructive-part
      // failure -- would have forced sessionExpired/user-1 here, which is
      // exactly the misleading outcome this test exists to rule out: the
      // prior user's data is actually gone, so presenting the app as
      // "offline-authenticated as user-1" would be a lie, and a cold
      // restart in this state reads a null identity and yields
      // signedOut anyway, never user-1 -- there is nothing for the
      // fallback's implied "next signedIn edge retries the wipe" to
      // detect.
      expect(authController.state.status, AppAuthStatus.signedIn);
      expect(authController.state.session?.userId, 'user-2');
      expect(container.read(reauthPromptControllerProvider).pending, isNull);
    });

    test('outcome 4: cancel signs the new session out, deletes nothing, and '
        'leaves the app offline-authenticated as the prior user', () async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      final counter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) async => 0,
        readSongPendingWorkCount: ({required userId}) async => 1,
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          pendingLocalWorkCounterProvider.overrideWithValue(counter),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      final prompt = container.read(reauthPromptControllerProvider);
      expect(prompt.pending, isNotNull);

      prompt.answer(false);
      await pump();

      expect(identityStore.clearCount, 0);
      expect(identityStore.writes, isEmpty);
      expect(await priorSongsStillPresent(), isTrue);
      expect(await priorPlanningProjectionStillPresent(), isTrue);
      expect(authController.state.status, AppAuthStatus.sessionExpired);
      expect(authController.state.lastKnownSession?.userId, 'user-1');
      expect(authController.state.session, isNull);
      // The store must still hold the PRIOR user's identity, not have
      // been cleared or overwritten.
      final stillStored = await identityStore.read();
      expect(stillStored?.userId, 'user-1');
    });

    test('hazard: the prior identity is read before anything on this edge can '
        'overwrite it -- fails if a write ever precedes the read', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      // The very first call this signedIn transition makes to the store
      // must be the read that observes the prior user -- if a write ever
      // lands first, the prior identity is gone before the different-user
      // check can see it, and this assertion catches that directly.
      expect(identityStore.callLog.first, 'read:user-1');
      // And the read must have been ACTED on correctly: a real
      // different-user wipe happened (proving the read actually returned
      // user-1, not null / an already-overwritten user-2).
      expect(identityStore.clearCount, 1);
      expect(identityStore.writes.last.userId, 'user-2');
    });

    test(
      'hazard: a failure counting prior pending work takes the confirm '
      'path, never the wipe path -- uncertainty must never authorise a wipe',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'user-1',
            email: 'user1@example.com',
            organizationId: 'org-1',
          ),
        );
        authRepository.currentSession = const AppAuthSession(
          userId: 'user-2',
          email: 'user2@example.com',
        );
        final throwingCounter = PendingLocalWorkCounter(
          readPlanningPendingWorkCount: ({required userId}) async =>
              throw StateError('storage failure'),
          readSongPendingWorkCount: ({required userId}) async => 0,
        );
        final container = ProviderContainer(
          overrides: [
            appAuthControllerProvider.overrideWith((_) => authController),
            lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
            songCatalogDatabaseProvider.overrideWithValue(songDatabase),
            planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
            pendingLocalWorkCounterProvider.overrideWithValue(throwingCounter),
            activeOrganizationResolutionProvider.overrideWithValue(
              () async => const ActiveOrganizationResolution.selected('org-2'),
            ),
          ],
        );
        addTearDown(container.dispose);

        container.read(appAuthListenableProvider);
        await authController.restoreSession();
        await pump();

        final prompt = container.read(reauthPromptControllerProvider);
        // Uncertainty took the confirm path...
        expect(prompt.pending, isNotNull);
        // ...as an honest unknown, never a fabricated number...
        expect(
          (prompt.pending! as ReauthDifferentUserPrompt).pendingCount,
          isNull,
        );
        // ...never the silent-wipe path.
        expect(identityStore.clearCount, 0);
        expect(identityStore.writes, isEmpty);

        prompt.answer(false);
        await pump();
      },
    );

    test('a newer signedIn edge supersedes the stale prompt without input and '
        'resolves against the still-durable prior identity', () async {
      await seedPriorUserData(userId: 'user-0', organizationId: 'org-0');
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-0',
          email: 'user0@example.com',
          organizationId: 'org-0',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user1@example.com',
      );
      // Always nonzero regardless of which user is asked about, so
      // every different-user edge in this test takes the confirm path.
      final alwaysPendingCounter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) async => 0,
        readSongPendingWorkCount: ({required userId}) async => 2,
      );
      final promptController = _RecordingReauthPromptController();
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          pendingLocalWorkCounterProvider.overrideWithValue(
            alwaysPendingCounter,
          ),
          reauthPromptControllerProvider.overrideWith((_) => promptController),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-1'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      expect(promptController.pending, isNotNull);
      expect(
        (promptController.pending! as ReauthDifferentUserPrompt).email,
        'user0@example.com',
      );
      final staleRequestId = promptController.pending!.requestId;

      authRepository.emit(
        const AppAuthSession(userId: 'user-2', email: 'user2@example.com'),
      );
      await pump();

      expect(promptController.results, [ReauthPromptResult.superseded]);
      expect(identityStore.clearCount, 0);
      expect(
        identityStore.writes.where((identity) => identity.userId == 'user-1'),
        isEmpty,
      );
      expect(
        await priorSongsStillPresent(userId: 'user-0', organizationId: 'org-0'),
        isTrue,
      );
      expect(
        await priorPlanningProjectionStillPresent(
          userId: 'user-0',
          organizationId: 'org-0',
        ),
        isTrue,
      );
      expect(promptController.pending?.requestId, isNot(staleRequestId));
      expect(
        (promptController.pending as ReauthDifferentUserPrompt?)?.email,
        'user0@example.com',
      );
    });

    test('supersession while the pending-work count is blocked prevents a '
        'stale zero-count wipe', () async {
      await seedPriorUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      final firstCount = Completer<int>();
      final latestCount = Completer<int>();
      var planningCalls = 0;
      final counter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) {
          planningCalls += 1;
          return planningCalls == 1 ? firstCount.future : latestCount.future;
        },
        readSongPendingWorkCount: ({required userId}) async => 0,
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          pendingLocalWorkCounterProvider.overrideWithValue(counter),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();
      expect(planningCalls, 1);

      authRepository.emit(
        const AppAuthSession(userId: 'user-3', email: 'user3@example.com'),
      );
      await pump(2);
      firstCount.complete(0);
      await pump();

      expect(identityStore.clearCount, 0);
      expect(identityStore.writes, isEmpty);
      expect(await priorSongsStillPresent(), isTrue);
      expect(await priorPlanningProjectionStillPresent(), isTrue);
    });

    test("resolveReauth's ReauthSuperseded outcome is consumed and logged, not "
        'silently dropped, when a resolution is superseded before it can act '
        '-- Finding 3, PR #64 review', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-2',
        email: 'user2@example.com',
      );
      final blockedCount = Completer<int>();
      final counter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) =>
            blockedCount.future,
        readSongPendingWorkCount: ({required userId}) async => 0,
      );
      final container = ProviderContainer(
        overrides: [
          appAuthControllerProvider.overrideWith((_) => authController),
          lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
          songCatalogDatabaseProvider.overrideWithValue(songDatabase),
          planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
          pendingLocalWorkCounterProvider.overrideWithValue(counter),
          activeOrganizationResolutionProvider.overrideWithValue(
            () async => const ActiveOrganizationResolution.selected('org-2'),
          ),
        ],
      );
      addTearDown(container.dispose);

      final messages = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        messages.add(message ?? '');
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      // A newer signedIn edge supersedes this resolution before its
      // pending-count read (still blocked on blockedCount) can resolve.
      authRepository.emit(
        const AppAuthSession(userId: 'user-3', email: 'user3@example.com'),
      );
      await pump(2);
      blockedCount.complete(0);
      await pump();

      // resolveReauth's outcome must be consumed, not just awaited and
      // discarded: the superseded resolution's outcome is observable
      // here as a logged trace, proving the return value had a real
      // effect in production rather than only being read by tests.
      expect(
        messages.any((message) => message.contains('superseded')),
        isTrue,
        reason:
            'a superseded resolution outcome must be consumed and '
            'logged, not silently dropped',
      );
    });

    test(
      'supersession immediately before cancel prevents backend sign-out',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'user-1',
            email: 'user1@example.com',
            organizationId: 'org-1',
          ),
        );
        authRepository.currentSession = const AppAuthSession(
          userId: 'user-2',
          email: 'user2@example.com',
        );
        final counter = PendingLocalWorkCounter(
          readPlanningPendingWorkCount: ({required userId}) async => 1,
          readSongPendingWorkCount: ({required userId}) async => 0,
        );
        final container = ProviderContainer(
          overrides: [
            appAuthControllerProvider.overrideWith((_) => authController),
            lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
            pendingLocalWorkCounterProvider.overrideWithValue(counter),
            activeOrganizationResolutionProvider.overrideWithValue(
              () async => const ActiveOrganizationResolution.selected('org-2'),
            ),
          ],
        );
        addTearDown(container.dispose);

        container.read(appAuthListenableProvider);
        await authController.restoreSession();
        await pump();
        final prompt = container.read(reauthPromptControllerProvider);
        final requestId = prompt.pending!.requestId;
        final newerEdgeObserved = Completer<void>();
        void observeNewerEdge() {
          if (authController.state.session?.userId == 'user-3' &&
              !newerEdgeObserved.isCompleted) {
            newerEdgeObserved.complete();
          }
        }

        authController.addListener(observeNewerEdge);
        addTearDown(() => authController.removeListener(observeNewerEdge));

        authRepository.emit(
          const AppAuthSession(userId: 'user-3', email: 'user3@example.com'),
        );
        await newerEdgeObserved.future;
        expect(authController.state.session?.userId, 'user-3');

        prompt.answer(false, requestId: requestId);
        await pump();

        expect(authRepository.signOutCalls, 0);
        expect(prompt.pending?.requestId, isNot(requestId));
      },
    );

    test(
      'supersession while same-user membership is blocked prevents a stale write',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'user-1',
            email: 'user1@example.com',
            organizationId: 'org-1',
          ),
        );
        authRepository.currentSession = const AppAuthSession(
          userId: 'user-1',
          email: 'user1@example.com',
        );
        final firstMembership = Completer<ActiveOrganizationResolution>();
        final latestMembership = Completer<ActiveOrganizationResolution>();
        var membershipCalls = 0;
        final container = ProviderContainer(
          overrides: [
            appAuthControllerProvider.overrideWith((_) => authController),
            lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
            activeOrganizationResolutionProvider.overrideWithValue(() {
              membershipCalls += 1;
              return membershipCalls == 1
                  ? firstMembership.future
                  : latestMembership.future;
            }),
          ],
        );
        addTearDown(container.dispose);

        container.read(appAuthListenableProvider);
        await authController.restoreSession();
        await pump();
        authRepository.emit(
          const AppAuthSession(userId: 'user-2', email: 'user2@example.com'),
        );
        await pump(2);
        firstMembership.complete(
          const ActiveOrganizationResolution.selected('org-1'),
        );
        await pump();

        expect(identityStore.writes, isEmpty);
      },
    );

    test(
      'supersession during the post-wipe clear prevents stale identity persistence',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'user-1',
            email: 'user1@example.com',
            organizationId: 'org-1',
          ),
        );
        identityStore.blockNextClear();
        authRepository.currentSession = const AppAuthSession(
          userId: 'user-2',
          email: 'user2@example.com',
        );
        final latestMembership = Completer<ActiveOrganizationResolution>();
        var membershipCalls = 0;
        final counter = PendingLocalWorkCounter(
          readPlanningPendingWorkCount: ({required userId}) async => 0,
          readSongPendingWorkCount: ({required userId}) async => 0,
        );
        final container = ProviderContainer(
          overrides: [
            appAuthControllerProvider.overrideWith((_) => authController),
            lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
            songCatalogDatabaseProvider.overrideWithValue(songDatabase),
            planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
            pendingLocalWorkCounterProvider.overrideWithValue(counter),
            activeOrganizationResolutionProvider.overrideWithValue(() {
              membershipCalls += 1;
              return membershipCalls == 1
                  ? Future.value(
                      const ActiveOrganizationResolution.selected('org-2'),
                    )
                  : latestMembership.future;
            }),
          ],
        );
        addTearDown(container.dispose);

        container.read(appAuthListenableProvider);
        await authController.restoreSession();
        await identityStore.clearStarted;

        authRepository.emit(
          const AppAuthSession(userId: 'user-3', email: 'user3@example.com'),
        );
        await pump(2);
        identityStore.releaseClear();
        await pump();

        expect(
          identityStore.writes.where((identity) => identity.userId == 'user-2'),
          isEmpty,
        );
      },
    );
  });

  // Task B (post-review): the Step-1-era tests above call
  // verifiedEmptyMembershipCleanupCoordinatorProvider directly. These prove
  // the RECONCILED path: persistNewIdentity's ActiveOrganizationVerifiedEmpty
  // case, reached from the real signedIn edge, through the real coordinator
  // and the real reauthPromptControllerProvider, actually purges (or
  // correctly doesn't).
  group('membership-revocation purge reached from the live signedIn edge '
      '(D5.4/D5.5, ADR-035 Phase 4, Task 4.2)', () {
    Future<void> pump([int times = 8]) async {
      for (var i = 0; i < times; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    late SongCatalogDatabase songDatabase;
    late DriftSongCatalogStore songStore;
    late PlanningLocalDatabase planningDatabase;
    late DriftPlanningLocalStore planningStore;
    // D5.3's cooldown is measured on LocalDataLifecycle's injectable
    // monotonic clock, never DateTime.now() -- this is that clock,
    // overridden below alongside the store databases so the test can
    // cross the 60s gap without a real wait.
    late Duration monotonicElapsed;

    setUp(() {
      songDatabase = SongCatalogDatabase.inMemory();
      songStore = DriftSongCatalogStore(songDatabase);
      planningDatabase = PlanningLocalDatabase.inMemory();
      planningStore = DriftPlanningLocalStore(planningDatabase);
      monotonicElapsed = Duration.zero;
    });

    tearDown(() async {
      await songDatabase.close();
      await planningDatabase.close();
    });

    Future<void> seedUserData({
      String userId = 'user-1',
      String organizationId = 'org-1',
    }) async {
      await songStore.replaceActiveSnapshot(
        userId: userId,
        organizationId: organizationId,
        summaries: const [SongSummary(id: 'song-1', title: 'A Song')],
        sources: const [SongSource(id: 'song-1', source: '{title: A Song}')],
        refreshedAt: DateTime.utc(2026, 7, 1),
      );
      await planningStore.replaceActiveProjection(
        userId: userId,
        organizationId: organizationId,
        plans: [
          CachedPlanRecord(
            id: 'plan-1',
            name: 'A Plan',
            description: null,
            scheduledFor: null,
            updatedAt: DateTime.utc(2026, 7, 1),
          ),
        ],
        sessions: const [],
        items: const [],
        refreshedAt: DateTime.utc(2026, 7, 1),
      );
    }

    Future<bool> songsStillPresent({
      String userId = 'user-1',
      String organizationId = 'org-1',
    }) async {
      final songs = await songStore.readActiveSummaries(
        userId: userId,
        organizationId: organizationId,
      );
      return songs.isNotEmpty;
    }

    Future<bool> planningStillPresent({
      String userId = 'user-1',
      String organizationId = 'org-1',
    }) {
      return planningStore.hasProjection(
        userId: userId,
        organizationId: organizationId,
      );
    }

    List<Override> baseOverrides(PendingLocalWorkCounter counter) => [
      appAuthControllerProvider.overrideWith((_) => authController),
      lastKnownIdentityStoreProvider.overrideWithValue(identityStore),
      songCatalogDatabaseProvider.overrideWithValue(songDatabase),
      planningLocalDatabaseProvider.overrideWithValue(planningDatabase),
      pendingLocalWorkCounterProvider.overrideWithValue(counter),
      activeOrganizationResolutionProvider.overrideWithValue(
        () async => const ActiveOrganizationResolution.verifiedEmpty(),
      ),
      // Same shape as the real localDataLifecycleProvider
      // (auth_providers.dart), plus the controllable monotonic clock the
      // D5.3 cooldown needs.
      localDataLifecycleProvider.overrideWith((ref) {
        return LocalDataLifecycle(
          songCatalogStore: ref.watch(songCatalogStoreProvider),
          planningLocalStore: ref.watch(planningLocalStoreProvider),
          identityStore: ref.watch(lastKnownIdentityStoreProvider),
          noteLastKnownIdentity: (identity) => ref
              .read(appAuthControllerProvider)
              .noteLastKnownIdentity(identity),
          eventsRecorder: ref.watch(localDataEventsRecorderProvider),
          monotonicNow: () => monotonicElapsed,
        );
      }),
    ];

    test('two cooldown-separated confirmations with pending work: the dialog '
        'is required and names the count, and confirming it purges the '
        'catalog, planning data and identity row', () async {
      await seedUserData();
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      authController = AppAuthController(
        authRepository,
        lastKnownIdentityStore: identityStore,
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user1@example.com',
      );
      final counter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) async => 1,
        readSongPendingWorkCount: ({required userId}) async => 0,
      );
      final container = ProviderContainer(overrides: baseOverrides(counter));
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      // First, fresh, online, authenticated confirmation: the marker is
      // recorded. Nothing deleted, no dialog.
      expect(identityStore.clearCount, 0);
      expect(container.read(reauthPromptControllerProvider).pending, isNull);
      expect(await songsStillPresent(), isTrue);
      expect(await planningStillPresent(), isTrue);

      // A second, independent signedIn edge, cooldown-separated on the
      // monotonic clock. Routed through an intervening sessionExpired
      // (a null-session tick) so AppAuthController's own state-equality
      // guard does not collapse it into a no-op notification -- this
      // models a real second RPC round trip, e.g. a foreground resume,
      // not a re-delivery of the same edge.
      authRepository.emit(null);
      await pump();
      monotonicElapsed = const Duration(seconds: 60);
      authRepository.emit(
        const AppAuthSession(userId: 'user-1', email: 'user1@example.com'),
      );
      await pump();

      final prompt = container.read(reauthPromptControllerProvider);
      expect(prompt.pending, isA<MembershipRevocationPurgePrompt>());
      expect(
        (prompt.pending! as MembershipRevocationPurgePrompt).pendingCount,
        1,
      );
      // The dialog is open; nothing is deleted until it is answered.
      expect(identityStore.clearCount, 0);
      expect(await songsStillPresent(), isTrue);
      expect(await planningStillPresent(), isTrue);

      prompt.answer(true);
      await pump();

      expect(identityStore.clearCount, 1);
      expect(await songsStillPresent(), isFalse);
      expect(await planningStillPresent(), isFalse);
    });

    test('a single verified-empty resolution at the signed-in edge deletes '
        'nothing -- reading and editing stay unchanged (ADR-020)', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-1',
          email: 'user1@example.com',
          organizationId: 'org-1',
        ),
      );
      await seedUserData();
      authController = AppAuthController(
        authRepository,
        lastKnownIdentityStore: identityStore,
      );
      authRepository.currentSession = const AppAuthSession(
        userId: 'user-1',
        email: 'user1@example.com',
      );
      final counter = PendingLocalWorkCounter(
        readPlanningPendingWorkCount: ({required userId}) async => 0,
        readSongPendingWorkCount: ({required userId}) async => 0,
      );
      final container = ProviderContainer(overrides: baseOverrides(counter));
      addTearDown(container.dispose);

      container.read(appAuthListenableProvider);
      await authController.restoreSession();
      await pump();

      expect(identityStore.clearCount, 0);
      expect(container.read(reauthPromptControllerProvider).pending, isNull);
      expect(await songsStillPresent(), isTrue);
      expect(await planningStillPresent(), isTrue);
    });
  });
}

class _RecordingLastKnownIdentityStore implements LastKnownIdentityStore {
  LastKnownIdentity? _current;
  DateTime? _membershipRevokedAt;
  final List<LastKnownIdentity> writes = <LastKnownIdentity>[];
  int clearCount = 0;
  Completer<void>? _clearStarted;
  Completer<void>? _clearGate;

  /// Finding A (2026-08-06 remediation round): makes the NEXT [write] throw
  /// instead of applying, to model a storage failure that hits only the
  /// terminal identity write -- after a wipe's deletions and
  /// [identityStore.clear] have already succeeded. Thrown before touching
  /// [writes]/[_current], so a throwing write leaves both exactly as [clear]
  /// left them (empty), never recorded as if it had applied.
  bool throwOnWrite = false;

  /// Makes the NEXT [clear] throw instead of applying, to model a storage
  /// failure on a verified-empty-membership purge -- see PR #73 review
  /// finding 2. Thrown before touching [clearCount]/[_current], so a
  /// throwing clear leaves both exactly as they were, never recorded as if
  /// it had applied.
  bool throwOnClear = false;

  /// Makes the NEXT [resolveEmptyMembership] throw instead of applying, to
  /// model a storage failure on the D5 gate's own atomic read-and-decide
  /// operation.
  bool throwOnResolveEmptyMembership = false;

  Future<void> get clearStarted => _clearStarted!.future;

  void blockNextClear() {
    _clearStarted = Completer<void>();
    _clearGate = Completer<void>();
  }

  void releaseClear() => _clearGate!.complete();

  /// Log of every store call in the order it happened, e.g. `read:user-1`,
  /// `write:user-2`, `clear`. Used to prove the prior identity is read
  /// before it can be overwritten -- an assertion on the outcome alone
  /// ("was there a wipe") can't distinguish "read first, correctly" from
  /// "read second, by luck of the current implementation".
  final List<String> callLog = <String>[];

  /// Seeds the store's current value directly (bypassing [write], so it
  /// does not show up in [writes] or [callLog]) -- models a
  /// LastKnownIdentity row already persisted from a PRIOR app session,
  /// before the transition under test begins.
  void seed(LastKnownIdentity identity, {DateTime? membershipRevokedAt}) {
    _current = identity;
    _membershipRevokedAt = membershipRevokedAt;
  }

  DateTime? get membershipRevokedAt => _membershipRevokedAt;

  @override
  Future<LastKnownIdentity?> read() async {
    callLog.add('read:${_current?.userId}');
    return _current;
  }

  @override
  Future<void> write(LastKnownIdentity identity) async {
    if (throwOnWrite) {
      throw StateError('storage failure: write');
    }
    callLog.add('write:${identity.userId}');
    writes.add(identity);
    if (_current?.userId != identity.userId) {
      _membershipRevokedAt = null;
    }
    _current = identity;
  }

  @override
  Future<void> clear() async {
    if (throwOnClear) {
      throw StateError('storage failure: clear');
    }
    final started = _clearStarted;
    final gate = _clearGate;
    if (started != null && gate != null) {
      started.complete();
      await gate.future;
      _clearStarted = null;
      _clearGate = null;
    }
    callLog.add('clear');
    clearCount += 1;
    _current = null;
    _membershipRevokedAt = null;
  }

  @override
  Future<EmptyMembershipResolutionOutcome> resolveEmptyMembership({
    required String userId,
  }) async {
    if (throwOnResolveEmptyMembership) {
      throw StateError('storage failure: resolveEmptyMembership');
    }
    final current = _current;
    if (current == null || current.userId != userId) {
      return const EmptyMembershipResolutionIgnored();
    }
    final existingMarker = _membershipRevokedAt;
    if (existingMarker != null) {
      return EmptyMembershipResolutionSecondConfirmationAvailable(
        markedAt: existingMarker,
      );
    }
    final markedAt = DateTime.now().toUtc();
    _membershipRevokedAt = markedAt;
    return EmptyMembershipResolutionMarkerRecorded(markedAt: markedAt);
  }

  @override
  Future<bool> clearMembershipRevocation({required String userId}) async {
    final current = _current;
    if (current == null ||
        current.userId != userId ||
        _membershipRevokedAt == null) {
      return false;
    }
    _membershipRevokedAt = null;
    return true;
  }

  @override
  Future<bool> hasCurrentMembershipRevocationMarker({
    required String userId,
    required DateTime markedAt,
  }) async {
    final current = _current;
    if (current == null || current.userId != userId) {
      return false;
    }
    final marker = _membershipRevokedAt;
    return marker != null && marker.isAtSameMomentAs(markedAt);
  }
}

class _FakeAuthRepository implements AuthRepository {
  final _controller = StreamController<AppAuthSession?>.broadcast();
  AppAuthSession? currentSession;
  int signOutCalls = 0;

  void dispose() {
    _controller.close();
  }

  @override
  Future<AppAuthSession?> restoreSession() async => currentSession;

  @override
  Stream<AppAuthSession?> watchSession() => _controller.stream;

  @override
  Future<void> signInWithOAuth(
    SignInMethod method, {
    required String redirectTo,
  }) async {}

  @override
  Future<void> sendMagicLink({
    required String email,
    required String redirectTo,
  }) async {}

  @override
  Future<void> signOut() async {
    signOutCalls += 1;
  }

  @override
  Future<void> deleteAccount() async {}

  void emit(AppAuthSession? session) => _controller.add(session);
}

class _RecordingReauthPromptController extends ReauthPromptController {
  final List<ReauthPromptResult> results = <ReauthPromptResult>[];

  @override
  Future<ReauthPromptResult> requestConfirmation({
    required String email,
    required int? pendingCount,
  }) {
    final future = super.requestConfirmation(
      email: email,
      pendingCount: pendingCount,
    );
    unawaited(future.then(results.add));
    return future;
  }
}

/// Forwards every call to a real [DriftSongCatalogStore] except
/// [deleteCatalogsForUser], which can be made to fail on demand -- models a
/// storage failure partway through `wipePriorAndProceed` (Finding 1, PR #64
/// review) without hand-rolling every other method on the interface. The
/// failure surfaces as a rejected Future (the method is `async`), matching
/// how a real Drift query failure would actually propagate, rather than a
/// synchronous throw that would prevent the concurrent planning deletion
/// from ever starting.
class _FailingDeleteSongCatalogStore implements SongCatalogStore {
  _FailingDeleteSongCatalogStore(this._inner);

  final SongCatalogStore _inner;
  bool failDeleteCatalogsForUser = false;

  @override
  Future<void> deleteCatalogsForUser({required String userId}) async {
    if (failDeleteCatalogsForUser) {
      throw StateError('storage failure: deleteCatalogsForUser');
    }
    return _inner.deleteCatalogsForUser(userId: userId);
  }

  @override
  Future<void> replaceActiveSnapshot({
    required String userId,
    required String organizationId,
    required List<SongSummary> summaries,
    required List<SongSource> sources,
    required DateTime refreshedAt,
  }) => _inner.replaceActiveSnapshot(
    userId: userId,
    organizationId: organizationId,
    summaries: summaries,
    sources: sources,
    refreshedAt: refreshedAt,
  );

  @override
  Future<EmptySnapshotResolution> resolveEmptySnapshot({
    required String userId,
    required String organizationId,
  }) => _inner.resolveEmptySnapshot(
    userId: userId,
    organizationId: organizationId,
  );

  @override
  Future<List<SongSummary>> readActiveSummaries({
    required String userId,
    required String organizationId,
  }) => _inner.readActiveSummaries(
    userId: userId,
    organizationId: organizationId,
  );

  @override
  Future<SongSummary?> readActiveSummaryBySlug({
    required String userId,
    required String organizationId,
    required String songSlug,
  }) => _inner.readActiveSummaryBySlug(
    userId: userId,
    organizationId: organizationId,
    songSlug: songSlug,
  );

  @override
  Future<SongSummary?> readActiveSummaryById({
    required String userId,
    required String organizationId,
    required String songId,
  }) => _inner.readActiveSummaryById(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
  );

  @override
  Future<SongSource?> readActiveSource({
    required String userId,
    required String organizationId,
    required String songId,
  }) => _inner.readActiveSource(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
  );

  @override
  Future<String?> readLatestCachedOrganizationId({required String userId}) =>
      _inner.readLatestCachedOrganizationId(userId: userId);

  @override
  Future<void> saveSongMutation(SongCatalogMutationDraft mutation) =>
      _inner.saveSongMutation(mutation);

  @override
  Future<bool> hasUnsyncedSongMutations({required String userId}) =>
      _inner.hasUnsyncedSongMutations(userId: userId);

  @override
  Future<List<CachedCatalogSongMutation>> readSongMutations({
    required String userId,
    required String organizationId,
    List<SongSyncStatus>? syncStatuses,
  }) => _inner.readSongMutations(
    userId: userId,
    organizationId: organizationId,
    syncStatuses: syncStatuses,
  );

  @override
  Future<CachedCatalogSongMutation?> readSongMutationBySongId({
    required String userId,
    required String organizationId,
    required String songId,
  }) => _inner.readSongMutationBySongId(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
  );

  @override
  Future<CachedCatalogSongMutation?> readSongMutationBySlug({
    required String userId,
    required String organizationId,
    required String songSlug,
  }) => _inner.readSongMutationBySlug(
    userId: userId,
    organizationId: organizationId,
    songSlug: songSlug,
  );

  @override
  Future<bool> hasVisibleSongSlug({
    required String userId,
    required String organizationId,
    required String songSlug,
  }) => _inner.hasVisibleSongSlug(
    userId: userId,
    organizationId: organizationId,
    songSlug: songSlug,
  );

  @override
  Future<String> allocateAvailableSongSlug({
    required String userId,
    required String organizationId,
    required String title,
  }) => _inner.allocateAvailableSongSlug(
    userId: userId,
    organizationId: organizationId,
    title: title,
  );

  @override
  Future<void> deleteSong({
    required String userId,
    required String organizationId,
    required String songId,
  }) => _inner.deleteSong(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
  );

  @override
  Future<bool> reconcileSyncedSong({
    required String userId,
    required String organizationId,
    required SongSummary summary,
    required SongSource source,
    int? expectedRevision,
  }) => _inner.reconcileSyncedSong(
    userId: userId,
    organizationId: organizationId,
    summary: summary,
    source: source,
    expectedRevision: expectedRevision,
  );

  @override
  Future<void> clearSongMutation({
    required String userId,
    required String organizationId,
    required String songId,
  }) => _inner.clearSongMutation(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
  );

  @override
  Future<int?> markSongCreateSending({
    required String userId,
    required String organizationId,
    required String songId,
    required int expectedRevision,
  }) => _inner.markSongCreateSending(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
    expectedRevision: expectedRevision,
  );

  @override
  Future<int?> saveSongMutationStatus({
    required String userId,
    required String organizationId,
    required String songId,
    required String syncStatus,
    String? syncErrorContext,
    int? expectedRevision,
  }) => _inner.saveSongMutationStatus(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
    syncStatus: syncStatus,
    syncErrorContext: syncErrorContext,
    expectedRevision: expectedRevision,
  );

  @override
  Future<bool> resolveCancelledSongCreate({
    required String userId,
    required String organizationId,
    required String songId,
    required bool created,
    int? acceptedVersion,
  }) => _inner.resolveCancelledSongCreate(
    userId: userId,
    organizationId: organizationId,
    songId: songId,
    created: created,
    acceptedVersion: acceptedVersion,
  );

  @override
  Future<void> deleteCatalog({
    required String userId,
    required String organizationId,
  }) => _inner.deleteCatalog(userId: userId, organizationId: organizationId);
}
