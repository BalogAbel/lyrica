import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyron_app/src/application/auth/last_known_identity.dart';
import 'package:lyron_app/src/application/auth/reauth_prompt_controller.dart';
import 'package:lyron_app/src/application/storage/local_data_lifecycle.dart';
import 'package:lyron_app/src/domain/planning/plan_detail.dart';
import 'package:lyron_app/src/domain/planning/plan_summary.dart';
import 'package:lyron_app/src/domain/song/song_source.dart';
import 'package:lyron_app/src/domain/song/song_summary.dart';
import 'package:lyron_app/src/offline/planning/planning_local_store.dart';
import 'package:lyron_app/src/offline/song_catalog/song_catalog_database.dart';
import 'package:lyron_app/src/offline/song_catalog/song_catalog_store.dart';

void main() {
  late _RecordingSongCatalogStore songCatalogStore;
  late _RecordingPlanningLocalStore planningLocalStore;
  late _RecordingLastKnownIdentityStore identityStore;
  late _RecordingLocalDataEventsRecorder eventsRecorder;
  late List<LastKnownIdentity?> notedIdentities;
  late LocalDataLifecycle lifecycle;
  // A controllable stand-in for D5.3's monotonic clock -- tests advance
  // this directly instead of sleeping for a real 60 seconds. Never wired to
  // wall-clock time, matching the constraint the cooldown itself has to
  // satisfy.
  late Duration monotonicElapsed;

  setUp(() {
    songCatalogStore = _RecordingSongCatalogStore();
    planningLocalStore = _RecordingPlanningLocalStore();
    identityStore = _RecordingLastKnownIdentityStore();
    eventsRecorder = _RecordingLocalDataEventsRecorder();
    notedIdentities = <LastKnownIdentity?>[];
    monotonicElapsed = Duration.zero;
    lifecycle = LocalDataLifecycle(
      songCatalogStore: songCatalogStore,
      planningLocalStore: planningLocalStore,
      identityStore: identityStore,
      noteLastKnownIdentity: notedIdentities.add,
      eventsRecorder: eventsRecorder,
      monotonicNow: () => monotonicElapsed,
    );
  });

  group('purgeSongCatalog', () {
    test(
      'deletes for the userId then records exactly one audit event',
      () async {
        await lifecycle.purgeSongCatalog(
          userId: 'user-1',
          reason: PurgeReason.userSignOut,
        );

        expect(songCatalogStore.deleteCalls, ['user-1']);
        expect(eventsRecorder.purgeCalls, hasLength(1));
        final recorded = eventsRecorder.purgeCalls.single;
        expect(recorded.target, PurgeTarget.songCatalog);
        expect(recorded.reason, PurgeReason.userSignOut);
        expect(recorded.userId, 'user-1');
        expect(recorded.rowsAffected, isNull);
      },
    );

    test('when the store throws, the exception propagates and no audit event '
        'is recorded', () async {
      songCatalogStore.throwOnDelete = true;

      await expectLater(
        () => lifecycle.purgeSongCatalog(
          userId: 'user-1',
          reason: PurgeReason.accountDeleted,
        ),
        throwsA(isA<StateError>()),
      );

      expect(eventsRecorder.purgeCalls, isEmpty);
    });

    test('when the audit recorder throws, the deletion that already committed '
        'is NOT reported as a failure -- the method completes without '
        'throwing', () async {
      eventsRecorder.throwOnRecord = true;

      await lifecycle.purgeSongCatalog(
        userId: 'user-1',
        reason: PurgeReason.userSignOut,
      );

      expect(songCatalogStore.deleteCalls, ['user-1']);
    });
  });

  group('purgePlanningData', () {
    test('deletes for the userId (passing shouldContinue through) then records '
        'exactly one audit event', () async {
      bool shouldContinue() => true;

      await lifecycle.purgePlanningData(
        userId: 'user-2',
        reason: PurgeReason.differentUserSignIn,
        shouldContinue: shouldContinue,
      );

      expect(planningLocalStore.deleteCalls, hasLength(1));
      expect(planningLocalStore.deleteCalls.single.userId, 'user-2');
      expect(
        planningLocalStore.deleteCalls.single.shouldContinue,
        same(shouldContinue),
      );
      expect(eventsRecorder.purgeCalls, hasLength(1));
      final recorded = eventsRecorder.purgeCalls.single;
      expect(recorded.target, PurgeTarget.planningData);
      expect(recorded.reason, PurgeReason.differentUserSignIn);
      expect(recorded.userId, 'user-2');
      expect(recorded.rowsAffected, isNull);
    });

    test('when the store throws, the exception propagates and no audit event '
        'is recorded', () async {
      planningLocalStore.throwOnDelete = true;

      await expectLater(
        () => lifecycle.purgePlanningData(
          userId: 'user-2',
          reason: PurgeReason.membershipRevokedConfirmed,
        ),
        throwsA(isA<StateError>()),
      );

      expect(eventsRecorder.purgeCalls, isEmpty);
    });

    test('a PlanningProjectionAbortedException from the store propagates '
        'unchanged and uncaught', () async {
      planningLocalStore.abortOnDelete = true;

      await expectLater(
        () => lifecycle.purgePlanningData(
          userId: 'user-2',
          reason: PurgeReason.userSignOut,
        ),
        throwsA(isA<PlanningProjectionAbortedException>()),
      );

      expect(eventsRecorder.purgeCalls, isEmpty);
    });

    test('when the audit recorder throws, the deletion that already committed '
        'is NOT reported as a failure -- the method completes without '
        'throwing', () async {
      eventsRecorder.throwOnRecord = true;

      await lifecycle.purgePlanningData(
        userId: 'user-2',
        reason: PurgeReason.userSignOut,
      );

      expect(planningLocalStore.deleteCalls, hasLength(1));
    });
  });

  group('clearIdentity', () {
    // D5.5 rule 5 / closeout finding 4: clearIdentity with a non-null
    // userId now checks ownership first (reads, then clears only if the
    // stored row belongs to that userId), which is why every test that
    // supplies a userId now seeds a matching row first. The old
    // "no internal identity read" behaviour was exactly the bug closeout
    // finding 4 describes -- see local_data_lifecycle.dart's clearIdentity
    // doc for why that invariant was deliberately dropped, not preserved.
    test('clears, notes null, and records the caller-supplied userId on the '
        'audit row, when the stored row is owned by that userId', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-3',
          email: 'user3@example.com',
          organizationId: 'org-3',
        ),
      );

      await lifecycle.clearIdentity(
        reason: PurgeReason.accountDeleted,
        userId: 'user-3',
      );

      expect(identityStore.callLog, ['read', 'clear']);
      expect(notedIdentities, [null]);
      expect(eventsRecorder.purgeCalls, hasLength(1));
      final recorded = eventsRecorder.purgeCalls.single;
      expect(recorded.target, PurgeTarget.identity);
      expect(recorded.reason, PurgeReason.accountDeleted);
      expect(recorded.userId, 'user-3');
      expect(recorded.rowsAffected, isNull);
    });

    test(
      'a userId that does not own the stored row -- no write of any kind',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'owner',
            email: 'owner@example.com',
            organizationId: 'org-3',
          ),
        );

        await lifecycle.clearIdentity(
          reason: PurgeReason.accountDeleted,
          userId: 'someone-else',
        );

        expect(identityStore.callLog, ['read']);
        expect(notedIdentities, isEmpty);
        expect(eventsRecorder.purgeCalls, isEmpty);
      },
    );

    test(
      'a userId with no stored row at all -- no write of any kind',
      () async {
        await lifecycle.clearIdentity(
          reason: PurgeReason.accountDeleted,
          userId: 'user-3',
        );

        expect(identityStore.callLog, ['read']);
        expect(notedIdentities, isEmpty);
        expect(eventsRecorder.purgeCalls, isEmpty);
      },
    );

    test('when the caller has no userId to supply, clears unconditionally '
        'and records a null userId (explicit sign-out; no owner to check '
        'against)', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-3',
          email: 'user3@example.com',
          organizationId: 'org-3',
        ),
      );

      await lifecycle.clearIdentity(reason: PurgeReason.userSignOut);

      expect(identityStore.callLog, ['clear']);
      expect(eventsRecorder.purgeCalls, hasLength(1));
      expect(eventsRecorder.purgeCalls.single.userId, isNull);
    });

    test('when clear throws, the exception propagates and neither note nor '
        'record happen', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-4',
          email: 'user4@example.com',
          organizationId: 'org-4',
        ),
      );
      identityStore.throwOnClear = true;

      await expectLater(
        () => lifecycle.clearIdentity(
          reason: PurgeReason.membershipRevokedConfirmed,
          userId: 'user-4',
        ),
        throwsA(isA<StateError>()),
      );

      expect(identityStore.callLog, ['read', 'clear']);
      expect(notedIdentities, isEmpty);
      expect(eventsRecorder.purgeCalls, isEmpty);
    });

    test('when the audit recorder throws, the clear and the note already '
        'committed are NOT undone or reported as a failure -- the method '
        'completes without throwing', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'user-5',
          email: 'user5@example.com',
          organizationId: 'org-5',
        ),
      );
      eventsRecorder.throwOnRecord = true;

      await lifecycle.clearIdentity(
        reason: PurgeReason.userSignOut,
        userId: 'user-5',
      );

      expect(identityStore.callLog, ['read', 'clear']);
      expect(notedIdentities, [null]);
    });
  });

  group('writeIdentity', () {
    test('writes then notes, without writing any audit record', () async {
      const identity = LastKnownIdentity(
        userId: 'user-5',
        email: 'e5@x',
        organizationId: 'org-5',
      );

      await lifecycle.writeIdentity(identity);

      expect(identityStore.callLog, ['write']);
      expect(identityStore.writes, [identity]);
      expect(notedIdentities, [identity]);
      expect(eventsRecorder.purgeCalls, isEmpty);
    });
  });

  // D5 (docs/specs/2026-08-19-local-data-durability-contract.md) Step 1
  // (docs/plans/2026-08-19-local-data-durability-contract.md, Task 4.1):
  // the required negative tests. Every one of these asserts NOTHING is
  // deleted -- Step 1 adds no new deletion at all, membership revocation
  // purges nothing after Step 1, and these tests exist to make sure that
  // stays true even as Step 2 later wires a real purge onto
  // MembershipRevocationPurgeAuthorized.
  group('resolveVerifiedEmptyMembership', () {
    test('1. one verifiedEmpty resolution -> nothing deleted, marker recorded, '
        'catalog and planning still fully readable', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );

      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );

      expect(decision, isA<MembershipRevocationMarkerRecorded>());
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.read(), completion(isNotNull));
      expect(eventsRecorder.membershipRevocationMarkedCalls, ['u1']);
      expect(eventsRecorder.purgeCalls, isEmpty);
    });

    test('2. a second verifiedEmpty inside the cooldown -> nothing deleted, '
        'marker unchanged', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      await lifecycle.resolveVerifiedEmptyMembership(userId: 'u1');
      final markedAt = identityStore.membershipRevokedAt;

      monotonicElapsed = const Duration(seconds: 59);
      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );

      expect(
        decision,
        equals(
          const MembershipRevocationIgnored(
            MembershipRevocationIgnoredReason.insideCooldown,
          ),
        ),
      );
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.membershipRevokedAt, markedAt);
      // Only the first confirmation's marked-edge is audited -- the
      // inside-cooldown no-op writes no audit record of its own.
      expect(eventsRecorder.membershipRevocationMarkedCalls, ['u1']);
    });

    test('3. advancing the WALL clock past the cooldown does not satisfy it '
        '(the injected monotonic source has not advanced)', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      await lifecycle.resolveVerifiedEmptyMembership(userId: 'u1');
      // monotonicElapsed is deliberately left at Duration.zero -- only
      // wall-clock time (which this store's DateTime.now() calls still
      // advance through) has "passed".

      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );

      expect(
        decision,
        equals(
          const MembershipRevocationIgnored(
            MembershipRevocationIgnoredReason.insideCooldown,
          ),
        ),
      );
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
    });

    test('4. marker set, then a fresh non-empty resolution clears it, then a '
        'verifiedEmpty -> nothing deleted (this is a first confirmation '
        'again, not a second)', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      await lifecycle.resolveVerifiedEmptyMembership(userId: 'u1');

      await lifecycle.clearMembershipRevocation(userId: 'u1');

      // Even past the cooldown, the very next verifiedEmpty is a FIRST
      // confirmation, not a second -- the marker was genuinely cleared.
      monotonicElapsed = const Duration(seconds: 120);
      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );

      expect(decision, isA<MembershipRevocationMarkerRecorded>());
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(eventsRecorder.membershipRevocationClearedCalls, ['u1']);
    });

    test('5. marker set for user A, user B signs in -> B\'s row carries no '
        'marker; a verifiedEmpty for B is B\'s first confirmation', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'A',
          email: 'a@x',
          organizationId: null,
        ),
      );
      await lifecycle.resolveVerifiedEmptyMembership(userId: 'A');

      await lifecycle.writeIdentity(
        const LastKnownIdentity(
          userId: 'B',
          email: 'b@x',
          organizationId: null,
        ),
      );

      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'B',
      );

      expect(decision, isA<MembershipRevocationMarkerRecorded>());
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
    });

    test(
      "5b. a different-user identity write that FAILS leaves user A's marker "
      'and its cooldown intact -- a failed write must not turn A\'s next '
      'resolution into an uncooled second confirmation',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'A',
            email: 'a@x',
            organizationId: null,
          ),
        );
        await lifecycle.resolveVerifiedEmptyMembership(userId: 'A');

        identityStore.throwOnWrite = true;
        await expectLater(
          lifecycle.writeIdentity(
            const LastKnownIdentity(
              userId: 'B',
              email: 'b@x',
              organizationId: null,
            ),
          ),
          throwsA(isA<StateError>()),
        );
        identityStore.throwOnWrite = false;

        // The store rolled the write back, so A still owns the row and A's
        // marker is still the one this process recorded. The cooldown must
        // still apply to it.
        final decision = await lifecycle.resolveVerifiedEmptyMembership(
          userId: 'A',
        );

        expect(
          decision,
          equals(
            const MembershipRevocationIgnored(
              MembershipRevocationIgnoredReason.insideCooldown,
            ),
          ),
        );
        expect(songCatalogStore.deleteCalls, isEmpty);
        expect(planningLocalStore.deleteCalls, isEmpty);
      },
    );

    test('6. a resolution for a user who does not own the stored row -> no '
        'write of any kind', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'owner',
          email: 'o@x',
          organizationId: null,
        ),
      );

      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'someone-else',
      );

      expect(
        decision,
        equals(
          const MembershipRevocationIgnored(
            MembershipRevocationIgnoredReason.notThisUser,
          ),
        ),
      );
      expect(identityStore.writes, isEmpty);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(eventsRecorder.membershipRevocationMarkedCalls, isEmpty);
      expect(eventsRecorder.membershipRevocationClearedCalls, isEmpty);
    });

    test(
      '6b. a resolution with no stored row at all -> ignored as noRow',
      () async {
        final decision = await lifecycle.resolveVerifiedEmptyMembership(
          userId: 'nobody-yet',
        );

        expect(
          decision,
          equals(
            const MembershipRevocationIgnored(
              MembershipRevocationIgnoredReason.noRow,
            ),
          ),
        );
        expect(songCatalogStore.deleteCalls, isEmpty);
        expect(planningLocalStore.deleteCalls, isEmpty);
      },
    );

    test('8. the marker survives a process restart (a new LocalDataLifecycle '
        'over the same store) and does not by itself become a second '
        'confirmation', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      await lifecycle.resolveVerifiedEmptyMembership(userId: 'u1');

      // A fresh LocalDataLifecycle over the SAME identityStore -- models
      // a process restart. Its own in-process tracking starts empty, so
      // it did not record the marker itself.
      final restarted = LocalDataLifecycle(
        songCatalogStore: songCatalogStore,
        planningLocalStore: planningLocalStore,
        identityStore: identityStore,
        noteLastKnownIdentity: notedIdentities.add,
        eventsRecorder: eventsRecorder,
        monotonicNow: () => Duration.zero,
      );

      // Per D5.3, a resolution from a separate launch is an independent
      // event -- no cooldown check applies, so this is the genuine
      // second, cooldown-independent confirmation.
      final decision = await restarted.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );

      expect(decision, isA<MembershipRevocationPurgeAuthorized>());
      // Step 1: even the second, cooldown-independent confirmation
      // deletes nothing yet -- Step 2 wires the actual purge onto this
      // outcome.
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.callLog, isNot(contains('clear')));
    });

    test('a second confirmation past the cooldown, in the SAME process, '
        'authorizes a purge decision but Step 1 deletes nothing', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final first = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );
      expect(first, isA<MembershipRevocationMarkerRecorded>());

      monotonicElapsed = const Duration(seconds: 60);
      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );

      expect(decision, isA<MembershipRevocationPurgeAuthorized>());
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.writes, isEmpty);
    });
  });

  group('clearMembershipRevocation', () {
    test('7. offline/connectivity-failure/unknown-failure/expired-session '
        'resolutions never call this -- clearing only ever runs for a '
        'genuinely owned, marked row, and is a no-op with no audit record '
        'otherwise', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      // No marker was ever set -- an ordinary sign-in must not write a
      // spurious audit row.
      await lifecycle.clearMembershipRevocation(userId: 'u1');

      expect(eventsRecorder.membershipRevocationClearedCalls, isEmpty);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
    });

    test('clears a genuinely set marker and writes exactly one audit '
        'record', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      await lifecycle.resolveVerifiedEmptyMembership(userId: 'u1');

      await lifecycle.clearMembershipRevocation(userId: 'u1');

      expect(identityStore.membershipRevokedAt, isNull);
      expect(eventsRecorder.membershipRevocationClearedCalls, ['u1']);
    });

    test('a userId that does not own the marked row -> no clear, no audit '
        'record', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'owner',
          email: 'o@x',
          organizationId: null,
        ),
      );
      await lifecycle.resolveVerifiedEmptyMembership(userId: 'owner');

      await lifecycle.clearMembershipRevocation(userId: 'someone-else');

      expect(identityStore.membershipRevokedAt, isNotNull);
      expect(eventsRecorder.membershipRevocationClearedCalls, isEmpty);
    });
  });

  test('every PurgeReason value works through a destructive method', () async {
    for (final reason in PurgeReason.values) {
      eventsRecorder.purgeCalls.clear();
      await lifecycle.purgeSongCatalog(userId: 'user-x', reason: reason);
      expect(eventsRecorder.purgeCalls.single.reason, reason);
    }
  });

  // D5.4/D5.5 (docs/specs/2026-08-19-local-data-durability-contract.md,
  // ADR-035 Phase 4, Task 4.2): maybePurgeForMembershipRevocation.
  group('maybePurgeForMembershipRevocation', () {
    // Drives a userId to a MembershipRevocationPurgeAuthorized decision --
    // two counted confirmations, cooldown-separated, in the same process --
    // and returns the markedAt token that decision carries.
    Future<DateTime> authorizeTwoConfirmations(String userId) async {
      final first = await lifecycle.resolveVerifiedEmptyMembership(
        userId: userId,
      );
      expect(first, isA<MembershipRevocationMarkerRecorded>());
      monotonicElapsed = const Duration(seconds: 60);
      final second = await lifecycle.resolveVerifiedEmptyMembership(
        userId: userId,
      );
      expect(second, isA<MembershipRevocationPurgeAuthorized>());
      return (second as MembershipRevocationPurgeAuthorized).markedAt;
    }

    test('1. a non-empty resolution arriving while the confirmation dialog is '
        'open cancels the purge', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => 2,
        requestConfirmation: ({required pendingCount}) async {
          // A concurrent listener's fresh, online, non-empty resolution
          // lands while this dialog is still open.
          await lifecycle.clearMembershipRevocation(userId: 'u1');
          return ReauthPromptResult.confirmed;
        },
      );

      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.callLog, isNot(contains('clear')));
    });

    test('2. pending work appearing while the dialog is open aborts the '
        'purge rather than discarding it implicitly', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      var calls = 0;
      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async {
          calls += 1;
          // Named 2 at decision time; grown to 5 by the time the purge
          // re-validates, after the dialog closed.
          return calls == 1 ? 2 : 5;
        },
        requestConfirmation: ({required pendingCount}) async {
          expect(pendingCount, 2);
          return ReauthPromptResult.confirmed;
        },
      );

      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.membershipRevokedAt, isNotNull);
    });

    test(
      '3. the dialog cancelled -> nothing deleted, the marker stays set',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'u1',
            email: 'e@x',
            organizationId: null,
          ),
        );
        final markedAt = await authorizeTwoConfirmations('u1');

        final purged = await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async => 3,
          requestConfirmation: ({required pendingCount}) async =>
              ReauthPromptResult.cancelled,
        );

        expect(purged, isFalse);
        expect(songCatalogStore.deleteCalls, isEmpty);
        expect(planningLocalStore.deleteCalls, isEmpty);
        expect(identityStore.callLog, isNot(contains('clear')));
        expect(identityStore.membershipRevokedAt, isNotNull);
      },
    );

    test('3b. the dialog dismissed (also reported as cancelled by the host) '
        '-> nothing deleted, the marker stays set -- a later counted '
        'confirmation may ask again', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => null,
        requestConfirmation: ({required pendingCount}) async {
          expect(pendingCount, isNull);
          return ReauthPromptResult.cancelled;
        },
      );

      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.membershipRevokedAt, isNotNull);
    });

    test('4. a StateError from requestConfirmation (a different prompt already '
        'pending) aborts without deleting anything and without an exception '
        'escaping', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => 4,
        requestConfirmation: ({required pendingCount}) async =>
            throw StateError(
              'A reauth prompt is already pending; cannot request a '
              'second one before the first is answered.',
            ),
      );

      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.membershipRevokedAt, isNotNull);
    });

    test('5. ReauthPromptResult.superseded -> nothing deleted', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => 1,
        requestConfirmation: ({required pendingCount}) async =>
            ReauthPromptResult.superseded,
      );

      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
    });

    test('6. a session/organization change (a different-user identity write) '
        'between the two resolutions -> no purge', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      // A different user signs in on this device before the purge is
      // applied -- the stored row no longer belongs to u1.
      await lifecycle.writeIdentity(
        const LastKnownIdentity(
          userId: 'u2',
          email: 'b@x',
          organizationId: null,
        ),
      );

      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => 0,
        requestConfirmation: ({required pendingCount}) async =>
            ReauthPromptResult.confirmed,
      );

      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
    });

    test('7. across a process restart, a single confirmation recorded on an '
        'earlier launch does not by itself purge anything without a further '
        'resolution', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final decision = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );
      expect(decision, isA<MembershipRevocationMarkerRecorded>());

      // Models a process restart: a fresh LocalDataLifecycle over the
      // same store, with no in-process tracking and -- critically -- no
      // further resolution or purge call ever made against it.
      LocalDataLifecycle(
        songCatalogStore: songCatalogStore,
        planningLocalStore: planningLocalStore,
        identityStore: identityStore,
        noteLastKnownIdentity: notedIdentities.add,
        eventsRecorder: eventsRecorder,
        monotonicNow: () => Duration.zero,
      );

      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(identityStore.callLog, isNot(contains('clear')));
    });

    test('8. after a confirmed purge, a further verified-empty resolution does '
        'not purge again and does not recreate the identity row', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => 0,
        requestConfirmation: ({required pendingCount}) async =>
            ReauthPromptResult.confirmed,
      );
      expect(purged, isTrue);
      expect(identityStore.callLog, contains('clear'));

      eventsRecorder.purgeCalls.clear();
      songCatalogStore.deleteCalls.clear();
      planningLocalStore.deleteCalls.clear();
      identityStore.writes.clear();

      final again = await lifecycle.resolveVerifiedEmptyMembership(
        userId: 'u1',
      );

      expect(
        again,
        equals(
          const MembershipRevocationIgnored(
            MembershipRevocationIgnoredReason.noRow,
          ),
        ),
      );
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      // The identity row was never recreated by the second resolution.
      expect(identityStore.writes, isEmpty);
    });

    test('Acceptance 5 (first half): two counted confirmations with no '
        'pending work purge WITHOUT a dialog and write '
        'membershipRevokedConfirmed audit rows for catalog, planning and '
        'identity', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      var dialogShown = false;
      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => 0,
        requestConfirmation: ({required pendingCount}) async {
          dialogShown = true;
          return ReauthPromptResult.confirmed;
        },
      );

      expect(purged, isTrue);
      expect(dialogShown, isFalse);
      expect(songCatalogStore.deleteCalls, ['u1']);
      expect(planningLocalStore.deleteCalls, hasLength(1));
      expect(planningLocalStore.deleteCalls.single.userId, 'u1');
      expect(identityStore.callLog, contains('clear'));

      final reasons = eventsRecorder.purgeCalls
          .map((call) => call.reason)
          .toSet();
      expect(reasons, {PurgeReason.membershipRevokedConfirmed});
      final targets = eventsRecorder.purgeCalls
          .map((call) => call.target)
          .toSet();
      expect(targets, {
        PurgeTarget.songCatalog,
        PurgeTarget.planningData,
        PurgeTarget.identity,
      });
    });

    test('Acceptance 5 (second half): two counted confirmations with pending '
        'work wait for the user\'s confirmation, and the confirmation names '
        'what is lost', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');

      int? namedCount;
      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        isImportRunning: () => false,
        userId: 'u1',
        markedAt: markedAt,
        countPendingWork: () async => 7,
        requestConfirmation: ({required pendingCount}) async {
          namedCount = pendingCount;
          return ReauthPromptResult.confirmed;
        },
      );

      expect(namedCount, 7);
      expect(purged, isTrue);
      expect(songCatalogStore.deleteCalls, ['u1']);
    });

    test(
      'an unknown (null) pending-work count is named honestly to the '
      'dialog, never fabricated as a number, and still purges on confirm',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'u1',
            email: 'e@x',
            organizationId: null,
          ),
        );
        final markedAt = await authorizeTwoConfirmations('u1');

        int? namedCount = -1;
        final purged = await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async => null,
          requestConfirmation: ({required pendingCount}) async {
            namedCount = pendingCount;
            return ReauthPromptResult.confirmed;
          },
        );

        expect(namedCount, isNull);
        expect(purged, isTrue);
        expect(songCatalogStore.deleteCalls, ['u1']);
      },
    );

    test('a mid-purge throw (planning delete fails after the catalog delete '
        'already committed) does not rethrow, reports itself, and leaves the '
        'marker set for a later retry', () async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      final markedAt = await authorizeTwoConfirmations('u1');
      planningLocalStore.throwOnDelete = true;

      final reportedErrors = <FlutterErrorDetails>[];
      final previousOnError = FlutterError.onError;
      FlutterError.onError = reportedErrors.add;
      bool purged;
      try {
        purged = await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async => 0,
          requestConfirmation: ({required pendingCount}) async =>
              ReauthPromptResult.confirmed,
        );
      } finally {
        FlutterError.onError = previousOnError;
      }

      expect(purged, isFalse);
      // The catalog delete committed before the throw; the identity clear
      // never ran.
      expect(songCatalogStore.deleteCalls, ['u1']);
      expect(identityStore.callLog, isNot(contains('clear')));
      expect(identityStore.membershipRevokedAt, isNotNull);
      expect(reportedErrors, hasLength(1));
      expect(reportedErrors.single.exception, isA<StateError>());
    });

    // MG11 (S5b PR 3): a purge must not delete while an import for the user
    // runs (RW3 applied to D5.4). Check 1 is the method's first statement,
    // check 2 is the last statement before the deletion.
    Future<DateTime> authorizeUserOne() async {
      identityStore.seed(
        const LastKnownIdentity(
          userId: 'u1',
          email: 'e@x',
          organizationId: null,
        ),
      );
      return authorizeTwoConfirmations('u1');
    }

    test('an import running at check 1 declines before any count or prompt '
        '(MG11)', () async {
      final markedAt = await authorizeUserOne();

      var countCalls = 0;
      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        userId: 'u1',
        markedAt: markedAt,
        isImportRunning: () => true,
        countPendingWork: () async {
          countCalls += 1;
          return 1;
        },
        requestConfirmation: ({required pendingCount}) async =>
            throw StateError('the prompt must not open while an import runs'),
      );
      await Future<void>.delayed(Duration.zero);

      expect(purged, isFalse);
      expect(countCalls, 0);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(
        await identityStore.hasCurrentMembershipRevocationMarker(
          userId: 'u1',
          markedAt: markedAt,
        ),
        isTrue,
      );
      expect(
        eventsRecorder.purgeDeclinedCalls.single.reason,
        MembershipRevocationPurgeDeclineReason.importRunning,
      );
    });

    test('an import starting during the recount declines right before the '
        'deletion (MG11 check 2)', () async {
      final markedAt = await authorizeUserOne();

      var importRunning = false;
      var countCalls = 0;
      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        userId: 'u1',
        markedAt: markedAt,
        isImportRunning: () => importRunning,
        countPendingWork: () async {
          countCalls += 1;
          if (countCalls == 2) importRunning = true;
          return 1;
        },
        requestConfirmation: ({required pendingCount}) async =>
            ReauthPromptResult.confirmed,
      );
      await Future<void>.delayed(Duration.zero);

      expect(countCalls, 2);
      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(
        await identityStore.hasCurrentMembershipRevocationMarker(
          userId: 'u1',
          markedAt: markedAt,
        ),
        isTrue,
      );
      expect(
        eventsRecorder.purgeDeclinedCalls.single.reason,
        MembershipRevocationPurgeDeclineReason.importRunning,
      );
    });

    test('an import starting while an unknown count is confirmed declines at '
        'check 2 (MG11)', () async {
      final markedAt = await authorizeUserOne();

      var importRunning = false;
      final purged = await lifecycle.maybePurgeForMembershipRevocation(
        userId: 'u1',
        markedAt: markedAt,
        isImportRunning: () => importRunning,
        countPendingWork: () async => null,
        requestConfirmation: ({required pendingCount}) async {
          importRunning = true;
          return ReauthPromptResult.confirmed;
        },
      );
      await Future<void>.delayed(Duration.zero);

      expect(purged, isFalse);
      expect(songCatalogStore.deleteCalls, isEmpty);
      expect(planningLocalStore.deleteCalls, isEmpty);
      expect(
        await identityStore.hasCurrentMembershipRevocationMarker(
          userId: 'u1',
          markedAt: markedAt,
        ),
        isTrue,
      );
      expect(
        eventsRecorder.purgeDeclinedCalls.single.reason,
        MembershipRevocationPurgeDeclineReason.importRunning,
      );
    });

    test('a purge declined for a running import is retried by a later '
        'counted confirmation (MG11)', () async {
      final markedAt = await authorizeUserOne();

      final first = await lifecycle.maybePurgeForMembershipRevocation(
        userId: 'u1',
        markedAt: markedAt,
        isImportRunning: () => true,
        countPendingWork: () async => 0,
        requestConfirmation: ({required pendingCount}) async =>
            ReauthPromptResult.confirmed,
      );
      expect(first, isFalse);

      final second = await lifecycle.maybePurgeForMembershipRevocation(
        userId: 'u1',
        markedAt: markedAt,
        isImportRunning: () => false,
        countPendingWork: () async => 0,
        requestConfirmation: ({required pendingCount}) async =>
            ReauthPromptResult.confirmed,
      );

      expect(second, isTrue);
      expect(songCatalogStore.deleteCalls, ['u1']);
    });

    // YELLOW 3 (final whole-branch review, D5.4): "Cancelled or dismissed
    // -> nothing is deleted, the marker stays set, an audit record is
    // written." Every path that declines an authorized purge must write
    // one, distinguishing why.
    test(
      'writes a membership-revocation-purge-declined audit record naming '
      'the reason for every way an authorized purge can be declined',
      () async {
        identityStore.seed(
          const LastKnownIdentity(
            userId: 'u1',
            email: 'e@x',
            organizationId: null,
          ),
        );

        // Each decline path below leaves the marker set (D5.4), so re-drive
        // a fresh two-confirmation cycle for the next path by explicitly
        // clearing first -- a no-op the one time (markerChanged) the
        // previous path already cleared it itself. The monotonic clock is
        // advanced by a fresh 60s each time rather than reset, matching
        // D5.3's "never operand in a duration comparison against wall
        // time" contract this suite already follows elsewhere.
        Future<DateTime> authorizeFreshCycle() async {
          await lifecycle.clearMembershipRevocation(userId: 'u1');
          final first = await lifecycle.resolveVerifiedEmptyMembership(
            userId: 'u1',
          );
          expect(first, isA<MembershipRevocationMarkerRecorded>());
          monotonicElapsed += const Duration(seconds: 60);
          final second = await lifecycle.resolveVerifiedEmptyMembership(
            userId: 'u1',
          );
          expect(second, isA<MembershipRevocationPurgeAuthorized>());
          return (second as MembershipRevocationPurgeAuthorized).markedAt;
        }

        // cancelled
        var markedAt = await authorizeFreshCycle();
        await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async => 1,
          requestConfirmation: ({required pendingCount}) async =>
              ReauthPromptResult.cancelled,
        );

        // superseded
        markedAt = await authorizeFreshCycle();
        await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async => 1,
          requestConfirmation: ({required pendingCount}) async =>
              ReauthPromptResult.superseded,
        );

        // promptUnavailable (StateError from requestConfirmation)
        markedAt = await authorizeFreshCycle();
        await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async => 1,
          requestConfirmation: ({required pendingCount}) async =>
              throw StateError('a different prompt is already pending'),
        );

        // markerChanged (premise mismatch on re-entry) -- countPendingWork
        // must be nonzero so the confirmation dialog actually opens (D5.4:
        // a zero count purges without a dialog at all, which would skip
        // the concurrent-clear this scenario simulates).
        markedAt = await authorizeFreshCycle();
        await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async => 1,
          requestConfirmation: ({required pendingCount}) async {
            await lifecycle.clearMembershipRevocation(userId: 'u1');
            return ReauthPromptResult.confirmed;
          },
        );

        // pendingWorkIncreased (count grew past what was named to the user)
        markedAt = await authorizeFreshCycle();
        var calls = 0;
        await lifecycle.maybePurgeForMembershipRevocation(
          isImportRunning: () => false,
          userId: 'u1',
          markedAt: markedAt,
          countPendingWork: () async {
            calls += 1;
            return calls == 1 ? 2 : 5;
          },
          requestConfirmation: ({required pendingCount}) async =>
              ReauthPromptResult.confirmed,
        );

        final reasons = eventsRecorder.purgeDeclinedCalls
            .map((call) => call.reason)
            .toList();
        expect(reasons, [
          MembershipRevocationPurgeDeclineReason.cancelled,
          MembershipRevocationPurgeDeclineReason.superseded,
          MembershipRevocationPurgeDeclineReason.promptUnavailable,
          MembershipRevocationPurgeDeclineReason.markerChanged,
          MembershipRevocationPurgeDeclineReason.pendingWorkIncreased,
        ]);
        expect(
          eventsRecorder.purgeDeclinedCalls.every(
            (call) => call.userId == 'u1',
          ),
          isTrue,
        );
      },
    );
  });
}

class _RecordingSongCatalogStore implements SongCatalogStore {
  final List<String> deleteCalls = <String>[];
  bool throwOnDelete = false;

  @override
  Future<void> deleteCatalogsForUser({required String userId}) async {
    if (throwOnDelete) {
      throw StateError('simulated deleteCatalogsForUser failure');
    }
    deleteCalls.add(userId);
  }

  @override
  Future<void> deleteCatalog({
    required String userId,
    required String organizationId,
  }) => throw UnimplementedError();

  @override
  Future<EmptySnapshotResolution> resolveEmptySnapshot({
    required String userId,
    required String organizationId,
  }) => throw UnimplementedError();

  @override
  Future<void> replaceActiveSnapshot({
    required String userId,
    required String organizationId,
    required List<SongSummary> summaries,
    required List<SongSource> sources,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

  @override
  Future<List<SongSummary>> readActiveSummaries({
    required String userId,
    required String organizationId,
  }) => throw UnimplementedError();

  @override
  Future<SongSummary?> readActiveSummaryBySlug({
    required String userId,
    required String organizationId,
    required String songSlug,
  }) => throw UnimplementedError();

  @override
  Future<SongSummary?> readActiveSummaryById({
    required String userId,
    required String organizationId,
    required String songId,
  }) => throw UnimplementedError();

  @override
  Future<SongSource?> readActiveSource({
    required String userId,
    required String organizationId,
    required String songId,
  }) => throw UnimplementedError();

  @override
  Future<String?> readLatestCachedOrganizationId({required String userId}) =>
      throw UnimplementedError();

  @override
  Future<void> saveSongMutation(SongCatalogMutationDraft mutation) =>
      throw UnimplementedError();

  @override
  Future<bool> hasUnsyncedSongMutations({required String userId}) =>
      throw UnimplementedError();

  @override
  Future<List<CachedCatalogSongMutation>> readSongMutations({
    required String userId,
    required String organizationId,
    List<SongSyncStatus>? syncStatuses,
  }) => throw UnimplementedError();

  @override
  Future<CachedCatalogSongMutation?> readSongMutationBySongId({
    required String userId,
    required String organizationId,
    required String songId,
  }) => throw UnimplementedError();

  @override
  Future<CachedCatalogSongMutation?> readSongMutationBySlug({
    required String userId,
    required String organizationId,
    required String songSlug,
  }) => throw UnimplementedError();

  @override
  Future<bool> hasVisibleSongSlug({
    required String userId,
    required String organizationId,
    required String songSlug,
  }) => throw UnimplementedError();

  @override
  Future<String> allocateAvailableSongSlug({
    required String userId,
    required String organizationId,
    required String title,
  }) => throw UnimplementedError();

  @override
  Future<void> deleteSong({
    required String userId,
    required String organizationId,
    required String songId,
  }) => throw UnimplementedError();

  @override
  Future<bool> reconcileSyncedSong({
    required String userId,
    required String organizationId,
    required SongSummary summary,
    required SongSource source,
    int? expectedRevision,
  }) => throw UnimplementedError();

  @override
  Future<void> clearSongMutation({
    required String userId,
    required String organizationId,
    required String songId,
  }) => throw UnimplementedError();

  @override
  Future<int?> markSongCreateSending({
    required String userId,
    required String organizationId,
    required String songId,
    required int expectedRevision,
  }) => throw UnimplementedError();

  @override
  Future<bool> resolveCancelledSongCreate({
    required String userId,
    required String organizationId,
    required String songId,
    required bool created,
    int? acceptedVersion,
  }) => throw UnimplementedError();

  @override
  Future<int?> saveSongMutationStatus({
    required String userId,
    required String organizationId,
    required String songId,
    required String syncStatus,
    String? syncErrorContext,
    int? expectedRevision,
  }) => throw UnimplementedError();
}

class _PlanningDeleteCall {
  const _PlanningDeleteCall({required this.userId, this.shouldContinue});

  final String userId;
  final bool Function()? shouldContinue;
}

class _RecordingPlanningLocalStore implements PlanningLocalStore {
  final List<_PlanningDeleteCall> deleteCalls = <_PlanningDeleteCall>[];
  bool throwOnDelete = false;
  bool abortOnDelete = false;

  @override
  Future<void> deletePlanningDataForUser({
    required String userId,
    bool Function()? shouldContinue,
  }) async {
    if (abortOnDelete) {
      throw const PlanningProjectionAbortedException();
    }
    if (throwOnDelete) {
      throw StateError('simulated deletePlanningDataForUser failure');
    }
    deleteCalls.add(
      _PlanningDeleteCall(userId: userId, shouldContinue: shouldContinue),
    );
  }

  @override
  Future<void> replaceActiveProjection({
    required String userId,
    required String organizationId,
    required List<CachedPlanRecord> plans,
    required List<CachedSessionRecord> sessions,
    required List<CachedSessionItemRecord> items,
    required DateTime refreshedAt,
    bool Function()? shouldContinue,
  }) => throw UnimplementedError();

  @override
  Future<List<PlanSummary>> readPlanSummaries({
    required String userId,
    required String organizationId,
  }) => throw UnimplementedError();

  @override
  Future<PlanSummary?> readPlanSummaryBySlug({
    required String userId,
    required String organizationId,
    required String planSlug,
  }) => throw UnimplementedError();

  @override
  Future<PlanDetail?> readPlanDetail({
    required String userId,
    required String organizationId,
    required String planId,
  }) => throw UnimplementedError();

  @override
  Future<PlanDetail?> readPlanDetailBySlug({
    required String userId,
    required String organizationId,
    required String planSlug,
  }) => throw UnimplementedError();

  @override
  Future<bool> hasProjection({
    required String userId,
    required String organizationId,
  }) => throw UnimplementedError();

  @override
  Future<int> countSongReferences({
    required String userId,
    required String organizationId,
    required String songId,
  }) => throw UnimplementedError();

  @override
  Future<String?> readLatestCachedOrganizationId({required String userId}) =>
      throw UnimplementedError();

  @override
  Future<void> upsertSyncedPlan({
    required String userId,
    required String organizationId,
    required CachedPlanRecord plan,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

  @override
  Future<void> upsertSyncedSession({
    required String userId,
    required String organizationId,
    required CachedSessionRecord session,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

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
  }) => throw UnimplementedError();

  @override
  Future<void> deleteSyncedSession({
    required String userId,
    required String organizationId,
    required String sessionId,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

  @override
  Future<void> replaceSyncedSessionOrder({
    required String userId,
    required String organizationId,
    required String planId,
    required List<String> orderedSessionIds,
    List<int>? orderedSessionPositions,
    required int planVersion,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

  @override
  Future<void> upsertSyncedSessionItem({
    required String userId,
    required String organizationId,
    required CachedSessionItemRecord item,
    required int sessionVersion,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

  @override
  Future<void> applySyncedSessionItemKey({
    required String userId,
    required String organizationId,
    required String sessionItemId,
    required int version,
    required int? transpose,
    required int? capo,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

  @override
  Future<void> deleteSyncedSessionItem({
    required String userId,
    required String organizationId,
    required String sessionId,
    required String sessionItemId,
    required int sessionVersion,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();

  @override
  Future<void> replaceSyncedSessionItemOrder({
    required String userId,
    required String organizationId,
    required String sessionId,
    required List<String> orderedSessionItemIds,
    List<int>? orderedSessionItemPositions,
    required int sessionVersion,
    required DateTime refreshedAt,
  }) => throw UnimplementedError();
}

class _RecordingLastKnownIdentityStore implements LastKnownIdentityStore {
  LastKnownIdentity? _current;
  DateTime? _membershipRevokedAt;
  final List<LastKnownIdentity> writes = <LastKnownIdentity>[];
  final List<String> callLog = <String>[];
  bool throwOnClear = false;
  bool throwOnWrite = false;

  void seed(LastKnownIdentity identity, {DateTime? membershipRevokedAt}) {
    _current = identity;
    _membershipRevokedAt = membershipRevokedAt;
  }

  DateTime? get membershipRevokedAt => _membershipRevokedAt;

  @override
  Future<LastKnownIdentity?> read() async {
    callLog.add('read');
    return _current;
  }

  @override
  Future<void> write(LastKnownIdentity identity) async {
    callLog.add('write');
    if (throwOnWrite) {
      throw StateError('simulated write failure');
    }
    writes.add(identity);
    // Mirrors DriftLastKnownIdentityStore.write()'s marker contract: the
    // marker survives a same-user write, and is reset for a different user
    // (or when no row previously existed).
    if (_current?.userId != identity.userId) {
      _membershipRevokedAt = null;
    }
    _current = identity;
  }

  @override
  Future<void> clear() async {
    callLog.add('clear');
    if (throwOnClear) {
      throw StateError('simulated clear failure');
    }
    _current = null;
    _membershipRevokedAt = null;
  }

  @override
  Future<EmptyMembershipResolutionOutcome> resolveEmptyMembership({
    required String userId,
  }) async {
    callLog.add('resolveEmptyMembership:$userId');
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
    callLog.add('clearMembershipRevocation:$userId');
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
    callLog.add('hasCurrentMembershipRevocationMarker:$userId');
    final current = _current;
    if (current == null || current.userId != userId) {
      return false;
    }
    final marker = _membershipRevokedAt;
    return marker != null && marker.isAtSameMomentAs(markedAt);
  }
}

class _RecordedPurgeCall {
  const _RecordedPurgeCall({
    required this.target,
    required this.reason,
    this.userId,
    this.rowsAffected,
  });

  final PurgeTarget target;
  final PurgeReason reason;
  final String? userId;
  final int? rowsAffected;
}

class _RecordingLocalDataEventsRecorder implements LocalDataEventsRecorder {
  final List<_RecordedPurgeCall> purgeCalls = <_RecordedPurgeCall>[];
  final List<String> membershipRevocationMarkedCalls = <String>[];
  final List<String> membershipRevocationClearedCalls = <String>[];
  bool throwOnRecord = false;
  bool throwOnMembershipRevocationMarked = false;
  bool throwOnMembershipRevocationCleared = false;

  @override
  Future<void> recordPurge({
    required PurgeTarget target,
    required PurgeReason reason,
    String? userId,
    int? rowsAffected,
  }) async {
    if (throwOnRecord) {
      throw StateError('simulated recordPurge failure');
    }
    purgeCalls.add(
      _RecordedPurgeCall(
        target: target,
        reason: reason,
        userId: userId,
        rowsAffected: rowsAffected,
      ),
    );
  }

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
  }) async {
    if (throwOnMembershipRevocationMarked) {
      throw StateError('simulated recordMembershipRevocationMarked failure');
    }
    membershipRevocationMarkedCalls.add(userId);
  }

  @override
  Future<void> recordMembershipRevocationCleared({
    required String userId,
  }) async {
    if (throwOnMembershipRevocationCleared) {
      throw StateError('simulated recordMembershipRevocationCleared failure');
    }
    membershipRevocationClearedCalls.add(userId);
  }

  final List<_RecordedPurgeDeclineCall> purgeDeclinedCalls =
      <_RecordedPurgeDeclineCall>[];

  @override
  Future<void> recordMembershipRevocationPurgeDeclined({
    required String userId,
    required MembershipRevocationPurgeDeclineReason reason,
  }) async {
    purgeDeclinedCalls.add(
      _RecordedPurgeDeclineCall(userId: userId, reason: reason),
    );
  }
}

class _RecordedPurgeDeclineCall {
  const _RecordedPurgeDeclineCall({required this.userId, required this.reason});

  final String userId;
  final MembershipRevocationPurgeDeclineReason reason;
}
