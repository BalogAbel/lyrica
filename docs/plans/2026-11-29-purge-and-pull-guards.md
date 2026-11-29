# Planning Mutation Gaps, PR 3 (Purge and Pull Guards) Implementation Plan

> Status: Implemented (2026-11-29, design gate approved the same day), all
> 5 tasks; whole-diff review done (fixes in "Execution Notes"); PR #102 open,
> merge pending. Covers PR 3 of `docs/specs/2026-10-21-planning-mutation-gaps.md`
> only: MG10–MG12 and their MG13 row. PR 1 (#97) and PR 2 (#99) are merged.
> Branch: `fix/purge-and-pull-guards`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use
> superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use
> checkbox (`- [ ]`) syntax for tracking.

**Goal:** A completed D5 purge resets only the current user's planning state,
the membership-revocation purge never deletes while an import may be writing
that user's work, and a planning pull never stores data read after the
membership ended.

**Architecture:** MG10 adds a `CurrentUserOwnership.allows` check in front of
the two planning D5 resets and pins the song catalog's existing generation
guard with the same held-purge test. MG11 gives
`LocalDataLifecycle.maybePurgeForMembershipRevocation` a synchronous
`isImportRunning` predicate checked before the first count and again right
before the deletion; the coordinator answers it per user from
`ImportRunTracker.isRunningFor`. MG12 ends
`SupabasePlanningRepository.fetchPlanningSyncPayload` with a
`current_organization_ids()` round trip and throws a typed exception when the
organization is gone.

**Tech Stack:** Flutter/Dart, Riverpod 3.4.3, supabase 2.16.5 /
postgrest 2.9.1 (`client.rpc` POSTs `/rest/v1/rpc/<fn>`; a `setof uuid`
function decodes to a `List` of strings, as
`resolveActiveOrganizationResolution` already relies on), Drift (no schema
change). No backend change.

**Spec:** `docs/specs/2026-10-21-planning-mutation-gaps.md` (MG10, MG11,
MG12, MG13, MG14, "PR Boundaries / PR 3", "Deferred Entries"). Also ADR-035
(Phase 4 D5 decisions, "The concurrency model is part of the decision", the
2026-10-21 amendment items 2 and 3), ADR-041 (decisions 2, 3, 5), ADR-036
(no ids in observability), `docs/specs/2026-10-11-reauth-wipe-recount.md`
(RW3, the per-user import check this applies to D5), and the deferred
entries `2026-10-05-gate-cross-user-leaks.md` (O3),
`2026-10-11-membership-purge-import-gap.md`,
`2026-10-12-paged-pull-residuals.md` (R2). Lessons: the "Execution Notes" of
`docs/plans/2026-10-22-planning-run-boundaries.md` and
`docs/plans/2026-10-27-planning-unresolved-rows.md` (STOP rules, guard
proofs, a guard with two layers needs both relaxed, mechanical double
migrations, a pin that is green on old code is not a STOP).

## Design Gate Rulings (2026-11-29, user)

- **G1. Graph.** `graphify-out/` was built by #98 (after PR 1, before PR 2).
  PR 2 touched only `planning_providers.dart` (4 lines) of this PR's files, so
  the plan uses it as is. The graph is refreshed after this PR merges, as a
  separate chore PR (like #98).
- **G2. MG12 re-checks on every pull, an empty one included.** A pull after a
  full revocation (RLS returns empty pages for all three streams) now fails
  with `PlanningMembershipChangedException` instead of replacing the
  projection with an empty one. The plans stay readable, the refresh reads
  `failed`, until the D5 purge (two confirmations) removes them. This is
  ADR-020/ADR-035 D5 applied to the pull: local data stays until a purge
  reason runs.
- **G3. The song catalog held-purge test is expected green.** If it is red,
  that is STOP 3: the implementer reports and does not add a fix.

## Verified Against the Code (2026-11-29)

- MG10: `active_planning_context_controller.dart:136-138` (`if (purged)
  _setState(null)`) and `planning_sync_controller.dart:460-467` (the O3
  entry still cites `412-420`; the code moved) reset without an ownership
  check. Both holders already own a `CurrentUserOwnership` (`_ownership`)
  fed by `handleCurrentUser`. Same-user resets are pinned by
  `active_planning_context_controller_test.dart` ('keeps cached fallback
  blocked after verified empty membership clears the planning boundary') and
  `planning_sync_controller_test.dart` ('verified empty membership clears the
  planning boundary without …'); neither calls `handleCurrentUser`, so
  `allows` (true before the first observation) keeps them green.
- MG10 song side: `SongCatalogController.handleCurrentUser` bumps
  `_refreshGeneration` on a user change; the reset after the handler is
  behind `if (_isStale(generation)) return;` **and** `_setStateIfCurrent`
  (`song_catalog_controller.dart:394-410`). A held purge therefore cannot
  reset B's state: two layers, so the guard proof relaxes both.
- MG11: `local_data_lifecycle.dart:541-650` matches the spec's shape: an
  initial count in one chain link, the dialog outside the chain, and a final
  link with the premises check, a recount only when the initial count is
  known (`initialCount != null`, so a zero count is recounted too), then
  `purgeSongCatalog`, `purgePlanningData`, `_clearIdentityLocked`. The decline
  reason is persisted as `reason.name` (`drift_local_data_events_store.dart:195`),
  so a new enum value needs no schema change; no `switch` over the enum
  exists in `lib`. `maybePurgeForMembershipRevocation` has one production
  caller (`planning_providers.dart:88`) and 21 test call sites.
- MG11 tracker: `ImportRunTracker.isRunning` has no production reader
  (`unified_sync_providers.dart:127` reads the manual-sync controller's own
  `isRunning`, not the tracker). Test readers:
  `import_run_tracker_test.dart` (2), `chordpro_import_controller_test.dart`
  (18), `cross_user_local_first_leak_test.dart` (2),
  `identity_persistence_wiring_test.dart` (1). The coordinator is built in
  `planning_providers.dart:124` and in four tests
  (`planning_providers_test.dart`, `membership_gate_purge_test.dart` ×2,
  `offline_soak_local_first_visibility_test.dart`).
- MG12: `public.current_organization_ids()` exists (`security definer`,
  `search_path = public`, `202603210001` / `20260323220000`), EXECUTE is
  revoked from `public, anon` and granted to `authenticated`
  (`202605160007_auth_boundary_hardening.sql:25-35`), nothing later revokes
  it, and the client already calls it (`auth_providers.dart:53`). Any signed-in
  member can call it; it returns that caller's active memberships.
- MG12: the planning refresh reports only `PagedReadContractException`
  (`planning_sync_controller.dart:382`); any other error fails the refresh
  without a report and keeps the projection. So "not reported" needs no
  controller change, only a pin.
- MG12 spec gap: the two production-query tests in
  `supabase_planning_repository_test.dart` ('each stream is an org-scoped
  id.asc keyset query', 'the production queries resume after the cursor with
  gt') answer every URL with `[]` and count exactly 3 and 6 requests. The RPC
  makes them fail, so Task 4 rewrites them (named below). The spec does not
  mention them.
- MG12 coverage: CI runs `./scripts/verify.sh --skip-backend-write-contracts`
  (`.github/workflows/ci.yml:67`), which runs the backend integration suites
  (`local_first_planning_read_flow_test`, `offline_edit_relaunch_sync_flow_test`,
  `two_device_conflict_matrix_test`, `plan_and_session_flow_test`) against
  local Supabase, so the real RPC is exercised there. The local
  `--skip-migrations` run stops before them.
- Riverpod 3: a `Ref` used after its provider is disposed throws
  `UnmountedRefException` (3.0 migration notes). The check-2 predicate runs
  after several awaits, so the coordinator receives the `ImportRunTracker`
  instance, not a closure over `ref` (the RW3 wipe captures it the same way,
  `auth_providers.dart:149`).
- MG13: no key-edit-specific behavior (the pull already maps `version`,
  `transpose`, `capo`).

## Global Constraints

- Branch: `fix/purge-and-pull-guards` (exists; holds this plan). Never commit
  to `main`. Never merge the PR.
- No backend change, no Supabase migration, no hosted deploy, no Drift schema
  change.
- Interfaces (exact names; every task uses these):
  - `ActivePlanningContextController.refresh`: the post-purge reset becomes
    `if (purged && _ownership.allows(session.userId)) { _setState(null); }`;
    the `return` after it is unchanged.
  - `PlanningSyncController.handleVerifiedEmptyMembership({required String userId})`:
    its first statement is `if (!_ownership.allows(userId)) return;`, before
    `_advanceBoundaryGeneration()` and `_invalidateRefreshGeneration()`.
  - `LocalDataLifecycle.maybePurgeForMembershipRevocation({required String userId, required DateTime markedAt, required Future<int?> Function() countPendingWork, required Future<ReauthPromptResult> Function({required int? pendingCount}) requestConfirmation, required bool Function() isImportRunning}) → Future<bool>`.
  - `MembershipRevocationPurgeDeclineReason.importRunning`, appended after
    `pendingWorkIncreased`.
  - `VerifiedEmptyMembershipCleanupCoordinator({…, required ImportRunTracker importRunTracker})`;
    it passes `isImportRunning: () => _importRunTracker.isRunningFor(userId)`.
    `verifiedEmptyMembershipCleanupCoordinatorProvider` passes
    `importRunTracker: ref.watch(importRunTrackerProvider)`.
  - Removed: `ImportRunTracker.isRunning`.
  - `planning_remote_refresh_repository.dart`:
    `class PlanningMembershipChangedException implements Exception { const PlanningMembershipChangedException(); }`
    with `toString() => 'PlanningMembershipChangedException()'` (no ids,
    ADR-036).
  - `supabase_planning_repository.dart`:
    `typedef PlanningOrganizationIdsReader = Future<List<String>> Function();`
    and a new `required PlanningOrganizationIdsReader fetchOrganizationIds`
    parameter of `SupabasePlanningRepository.testing`.
- Existing tests pass unmodified, except: (a) mechanical migrations forced by
  the interfaces above, changing nothing else in such a file: every
  `maybePurgeForMembershipRevocation(` call in a test gets
  `isImportRunning: () => false`; every test-built coordinator gets
  `importRunTracker: ImportRunTracker()`; every `.isRunning` read of the
  tracker becomes `.isRunningFor('<id>')` with the user id the run in that
  test reports (for a `report(…, userId: null, …)` run any id holds); the
  `_repository` helper of `supabase_planning_repository_test.dart` gains the
  parameters Task 4 names; (b) the two production-query tests Task 4 names,
  with the named rewrite.
- Every task's verification: `cd apps/lyron_app && flutter analyze && flutter test`
  (the full suite, never a subdirectory). A focused run while iterating is
  fine; a task is done only on the full run.
- A STOP means: stop, report what you found, and wait. Never resolve a STOP
  yourself (no extra test, no workaround). Reviewers re-run every "prove the
  guard can fail" step themselves (scratch edit, run, restore) and quote the
  failure message.
- A test that is red only because it does not compile yet counts as red. A
  pin that is green on the old code is not a STOP (PR 2 ruling E3); its
  guard proof is its red.
- Code, comments, commits and docs in English. Subagent reports in caveman
  ultra (terse; identifiers, file:line and code exact).

## Model and Effort per Task

| Task | Implementer | Task reviewer |
|---|---|---|
| 1 MG10 resets | Sonnet, medium | Sonnet, medium |
| 2 MG11 purge checks | Sonnet, high | Opus, high |
| 3 MG11 wiring, `isRunning` removed | Sonnet, medium | Sonnet, medium |
| 4 MG12 membership re-check | Sonnet, medium | Sonnet, high |
| 5 Docs, verification, PR | Sonnet, medium | final whole-diff review: Opus, xhigh |

Read-only lookups during execution: Haiku, low.

## Review Focus

Inputs a naive implementation gets wrong; each has a pinning test in the
named task.

1. A purge for A completing while B's refresh is in flight: guarding only
   the `_setState` but still advancing the generations cancels B's refresh
   (Task 1).
2. An import that starts while an unknown (`null`) count is being confirmed:
   there is no recount on that path, so check 2 must sit after the recount
   block, not inside it (Task 2).
3. An import of another user while A's purge runs: the coordinator must
   decline only for the purged user (`isRunningFor(userId)`), never for any
   run (Task 3).
4. A declined purge must leave the marker set, so a later counted
   confirmation still purges (Task 2).
5. A pull whose context goes stale between the `session_items` stream and
   the re-check: it aborts as `PagedReadAbortedException` and never calls the
   RPC (Task 4).

## STOP-and-report Conditions

1. An existing test fails for a reason other than (a)/(b) of the Global
   Constraints, in particular one that observes planning or catalog state
   after a D5 purge, a decline reason list, or the request list of a pull.
2. A "prove the guard can fail" step does not fail.
3. The song catalog held-purge test (Task 1) is red, or B's catalog context
   cannot be established while A's refresh is held (G3).
4. Check 2 cannot be placed with no `await` between it and the
   `purgeSongCatalog` call.
5. A step seems to need a backend, RPC, migration or Drift schema change, or
   a production reader of `ImportRunTracker.isRunning` appears.
6. CI's backend integration suites fail on the new RPC call.
7. The full suite fails in an area this plan does not touch, or
   `flutter analyze` reports a warning you cannot fix locally.

## File Structure

- `apps/lyron_app/lib/src/application/planning/active_planning_context_controller.dart`,
  `planning_sync_controller.dart`: MG10 guards.
- `apps/lyron_app/lib/src/application/storage/local_data_lifecycle.dart`:
  `isImportRunning`, checks 1 and 2, the enum value.
- `apps/lyron_app/lib/src/application/planning_providers.dart`: coordinator
  field and provider wiring.
- `apps/lyron_app/lib/src/application/song_library/import_run_tracker.dart`:
  `isRunning` removed.
- `apps/lyron_app/lib/src/application/planning/planning_remote_refresh_repository.dart`:
  the exception.
- `apps/lyron_app/lib/src/infrastructure/planning/supabase_planning_repository.dart`:
  the reader and the re-check.
- Tests (existing files only):
  `test/application/planning/active_planning_context_controller_test.dart`,
  `test/application/planning/planning_sync_controller_test.dart`,
  `test/application/song_library/song_catalog_controller_test.dart`,
  `test/application/storage/local_data_lifecycle_test.dart`,
  `test/application/planning_providers_test.dart`,
  `test/infrastructure/planning/supabase_planning_repository_test.dart`, plus
  the mechanical migrations named in the Global Constraints.

---

### Task 1: The D5 purge resets act only for the current user (MG10)

**Files:**
- Modify: `apps/lyron_app/lib/src/application/planning/active_planning_context_controller.dart:136-138`
- Modify: `apps/lyron_app/lib/src/application/planning/planning_sync_controller.dart:460-467`
- Test: `test/application/planning/active_planning_context_controller_test.dart`,
  `test/application/planning/planning_sync_controller_test.dart`,
  `test/application/song_library/song_catalog_controller_test.dart`

**Interfaces:**
- Consumes: `CurrentUserOwnership` (`_ownership` in each holder).
- Produces: the two guards of the Global Constraints; no signature change.

- [ ] **Step 1: Write the failing tests.**
  - `active_planning_context_controller_test.dart`:
    `'a D5 purge for the previous user that completes after a switch leaves the new user\'s planning context (MG10)'`.
    Mutable session reader (user-1, then user-2); `organizationReader:
    () async => null`; `onVerifiedEmptyMembership` completes a
    `handlerEntered` completer and returns a held `Completer<bool>`.
    `handleCurrentUser('user-1')`; start `refresh()` without awaiting; await
    `handlerEntered`; switch the session to user-2;
    `handleCurrentUser('user-2')`;
    `syncToCatalogContext(const ActiveCatalogContext(userId: 'user-2', organizationId: 'org-2'))`;
    complete the held purge with `true`; await the refresh.
    `expect(controller.state, const ActivePlanningReadContext(userId: 'user-2', organizationId: 'org-2'))`.
  - `planning_sync_controller_test.dart`:
    `'a D5 purge reset for the previous user leaves the new user\'s sync state and refresh alone (MG10)'`.
    `handleCurrentUser('user-1')`, then `handleCurrentUser('user-2')`; the
    session reader returns user-2; the fake remote's `nextPayload` is a held
    `Completer<PlanningSyncPayload>`; start
    `handleActiveContextChanged(const ActivePlanningReadContext(userId: 'user-2', organizationId: 'org-1'))`
    without awaiting and wait until `remote.fetchCallCount == 1`; then
    `await controller.handleVerifiedEmptyMembership(userId: 'user-1')`.
    Expect `state.userId == 'user-2'`, `state.organizationId == 'org-1'`,
    `state.refreshStatus == PlanningRefreshStatus.refreshing`. Complete the
    payload, await the change; expect `refreshStatus == idle` and
    `lastRefreshedAt` non-null (B's refresh was not invalidated).
  - `song_catalog_controller_test.dart` (expected green, G3):
    `'a D5 purge for the previous user that completes after a switch leaves the new user\'s catalog context (MG10)'`.
    A user-2/org-2 snapshot in the store; mutable session reader;
    `lastKnownIdentityReader` returns the user-2/org-2 identity;
    `organizationReader: () async => null`; `onVerifiedEmptyMembership`
    returns a held `Completer<bool>`. `handleCurrentUser('user-1')`; start
    `refreshCatalog()` without awaiting and wait for the handler; switch the
    session to null (offline) and call `handleCurrentUser('user-2')`;
    `await handleOfflineAuthenticated()`; expect `state.context ==
    const ActiveCatalogContext(userId: 'user-2', organizationId: 'org-2')`;
    complete the purge with `true`, await the refresh; expect the same
    context.
- [ ] **Step 2: Run them.** The planning tests fail (state null / reset to
  initial); the song test passes. A red song test is STOP 3.
- [ ] **Step 3: Add the two guards** exactly as the Global Constraints state.
  Comment each with "MG10 (O3)" and why: a purge for another user completed;
  this holder's state belongs to the current user.
- [ ] **Step 4: Run the full suite.** Expected: all green.
- [ ] **Step 5: Prove the guards can fail** (scratch edit, run, restore):
  (i) drop the `allows` check in `refresh` → the planning-context test fails;
  (ii) in `handleVerifiedEmptyMembership`, guard only the `_setState` and
  leave the two generation calls unguarded → the sync test fails on `idle`;
  (iii) drop the check entirely → it fails on `userId`; (iv) song: remove the
  `if (_isStale(generation)) return;` after the handler **and** replace that
  branch's `_setStateIfCurrent(generation, …initial…)` with `_setState(…)` →
  the song test fails (one layer alone does not fail it).
- [ ] **Step 6: Commit.**
  `fix(planning): D5 purge resets act only for the current user (MG10, O3)`

### Task 2: The membership purge declines while an import runs (MG11)

**Files:**
- Modify: `apps/lyron_app/lib/src/application/storage/local_data_lifecycle.dart:81-108` (enum), `:541-650`
- Test: `test/application/storage/local_data_lifecycle_test.dart`; mechanical:
  the `maybePurgeForMembershipRevocation(` calls in that file,
  `active_planning_context_controller_test.dart:271`,
  `song_catalog_controller_test.dart:458`;
  `apps/lyron_app/lib/src/application/planning_providers.dart:88` passes
  `isImportRunning: () => false` in this task only (Task 3 wires it)

**Interfaces:**
- Produces: the `maybePurgeForMembershipRevocation` signature and
  `MembershipRevocationPurgeDeclineReason.importRunning` of the Global
  Constraints.

- [ ] **Step 1: Write the failing tests** (in the file's
  `maybePurgeForMembershipRevocation` group, with its real identity store,
  recording song store and events recorder; each authorizes a fresh cycle the
  way the neighbouring tests do):
  - `'an import running at check 1 declines before any count or prompt (MG11)'`:
    `isImportRunning: () => true`, `countPendingWork` counts calls and
    returns 1, `requestConfirmation` throws if called. Expect `false`, 0
    count calls, `songCatalogStore.deleteCalls` and
    `planningLocalStore.deleteCalls` empty, the marker still current
    (`identityStore.hasCurrentMembershipRevocationMarker(userId: 'u1', markedAt: markedAt)`
    is true), `purgeDeclinedCalls.single.reason ==
    MembershipRevocationPurgeDeclineReason.importRunning`.
  - `'an import starting during the recount declines right before the deletion (MG11 check 2)'`:
    `var importRunning = false`; `countPendingWork` sets it on its second
    call and returns 1 both times; confirmed prompt;
    `isImportRunning: () => importRunning`. Expect `false`, nothing deleted,
    marker current, reason `importRunning`.
  - `'an import starting while an unknown count is confirmed declines at check 2 (MG11)'`:
    `countPendingWork` returns `null`; `requestConfirmation` sets
    `importRunning = true` and returns `confirmed`. Expect `false`, nothing
    deleted, reason `importRunning`.
  - `'a purge declined for a running import is retried by a later counted confirmation (MG11)'`:
    first call with `isImportRunning: () => true` → `false`; second call,
    same `markedAt`, `isImportRunning: () => false`, count 0 → `true`, the
    song store deleted `u1`.
- [ ] **Step 2: Run them.** Expected: compile failure (no parameter, no enum
  value) = red.
- [ ] **Step 3: Implement.** Add the enum value (doc: "an import run for this
  user may be writing work no count has seen (MG11, RW3 applied to D5.4)").
  Add the parameter. Check 1 is the method's first statement, before the
  initial-count chain link: when true, record the decline with
  `_recordMembershipRevocationPurgeDeclinedBestEffort` (unawaited, like the
  other declines) and return `false`. Check 2 is in the final chain link,
  after the premises check and the recount block, as the last statement
  before the `try` that calls `purgeSongCatalog`; same decline. No `await`
  between check 2 and `purgeSongCatalog`, else STOP 4. Update the method's
  doc comment (steps 1 and 3 name the checks). Migrate the call sites.
- [ ] **Step 4: Run the full suite.** Expected: all green.
- [ ] **Step 5: Prove the guards can fail:** (i) remove check 1 → the check-1
  test fails on the count calls; (ii) remove check 2 → both check-2 tests
  fail (the purge runs); (iii) move check 2 above the recount → the recount
  test fails; (iv) in the check-1 decline branch, `await
  clearMembershipRevocation(userId: userId)` before returning → the retry
  test fails (its second call meets `markerChanged`).
- [ ] **Step 6: Commit.**
  `fix(storage): membership purge declines while an import runs (MG11)`

### Task 3: The coordinator passes the per-user import check (MG11)

**Files:**
- Modify: `apps/lyron_app/lib/src/application/planning_providers.dart:35-56`, `:88`, `:122-140`
- Modify: `apps/lyron_app/lib/src/application/song_library/import_run_tracker.dart:19`
- Test: `test/application/planning_providers_test.dart`; mechanical: the
  coordinator constructions and `isRunning` reads listed in the Global
  Constraints and "Verified Against the Code"

**Interfaces:**
- Consumes: Task 2's `isImportRunning` parameter.
- Produces: `VerifiedEmptyMembershipCleanupCoordinator.importRunTracker`;
  `ImportRunTracker` without `isRunning`.

- [ ] **Step 1: Write the failing test** in `planning_providers_test.dart`:
  `'the coordinator declines the purge only for an import of the purged user (MG11)'`.
  The test builds its own coordinator over the setUp's `lifecycle` with an
  `ImportRunTracker` it holds. A run reported for `user-1`: two
  `handleVerifiedEmptyMembership(userId: 'user-1')` calls (cooldown zero, as
  in setUp) → the second returns `false` and the identity row still exists.
  Then that run is removed and one is reported for `user-2`: a third call
  (the marker is still set) returns `true`.
- [ ] **Step 2: Run it.** Expected: compile failure = red.
- [ ] **Step 3: Implement** the coordinator field, the closure
  `() => _importRunTracker.isRunningFor(userId)` and the provider argument
  `importRunTracker: ref.watch(importRunTrackerProvider)` (comment: an
  instance, not a `ref` closure, because the predicate runs after awaits and
  a disposed `Ref` throws `UnmountedRefException` in Riverpod 3). Remove
  `ImportRunTracker.isRunning` and its doc line in the class comment; migrate
  the test reads (in `import_run_tracker_test.dart` delete the two
  `isRunning` expectations: each sits next to an `isRunningFor` expectation
  that already covers it).
- [ ] **Step 4: Run the full suite.** Expected: all green.
- [ ] **Step 5: Prove the guard can fail:** (i) pass `() => false` → the
  decline half fails; (ii) pass `() => true` → the user-2 half fails.
- [ ] **Step 6: Commit.**
  `refactor(storage): pass the per-user import check to the D5 purge; drop ImportRunTracker.isRunning (MG11)`

### Task 4: The planning pull re-checks membership after the child streams (MG12)

**Files:**
- Modify: `apps/lyron_app/lib/src/application/planning/planning_remote_refresh_repository.dart`
- Modify: `apps/lyron_app/lib/src/infrastructure/planning/supabase_planning_repository.dart:14-50`, `:92-124`
- Test: `test/infrastructure/planning/supabase_planning_repository_test.dart`,
  `test/application/planning/planning_sync_controller_test.dart`

**Interfaces:**
- Produces: `PlanningMembershipChangedException`,
  `PlanningOrganizationIdsReader`, the `.testing` parameter
  `fetchOrganizationIds` (Global Constraints).

- [ ] **Step 1: Extend the test helper and write the failing tests.**
  `_repository` gains `List<String> organizationIds = const [_org]` and
  `void Function()? onOrganizationIdsRead`; its reader calls the callback and
  returns the list. It never writes to `log` (P7 and the page-size test
  assert every `log` entry is a stream page). New tests in the `paged
  streams (PG5)` group:
  - `'M1 a re-check that no longer lists the organization fails the pull'`:
    one plan, session and item, `organizationIds: const ['org-2']` →
    `throwsA(isA<PlanningMembershipChangedException>())`.
  - `'M2 the re-check runs after the session_items stream'`: the callback
    snapshots `log.map((c) => c.stream).toList()`; expect its last element
    `'session_items'` and all three streams in it.
  - `'M3 an empty pull for an organization the user lost fails (G2)'`: no
    rows, `organizationIds: const []` → throws
    `PlanningMembershipChangedException`.
  - `'M4 a pull that goes stale after the streams aborts before the re-check'`:
    first a full pull with a counting `shouldContinue` (always true) gives N
    calls; a second pull whose `shouldContinue` returns false on its N-th call
    throws `PagedReadAbortedException` with `stream == 'membership'`, and the
    callback was never called.
  - `'production: the re-check is a current_organization_ids RPC after the three streams'`
    and `'production: a re-check without the organization throws'` in the
    `production queries` group (below).
  Rewrite (b): `'each stream is an org-scoped id.asc keyset query'` answers
  `/rest/v1/rpc/current_organization_ids` with `["org-1"]`, expects 4
  requests, runs its per-stream loop over the first 3, and expects
  `requests.last.path == '/rest/v1/rpc/current_organization_ids'`;
  `'the production queries resume after the cursor with gt'` answers the RPC
  with `["org-1"]` and expects 7 requests, the last one the RPC. The new
  production test with `[]` for the RPC expects
  `PlanningMembershipChangedException`.
  `planning_sync_controller_test.dart`, PC group:
  `'a membership change during the pull fails the refresh, keeps the projection and is not reported (MG12)'`:
  a first refresh stores the default payload; then `remote.error = const
  PlanningMembershipChangedException()` and a second refresh. Expect
  `refreshStatus == failed`, `recorder.captured` empty, the plan summaries
  still readable, and no second `replaceActiveProjection` call.
- [ ] **Step 2: Run them.** Expected: compile failure = red.
- [ ] **Step 3: Implement.** The exception class with a doc comment ("the
  organization was not in `current_organization_ids()` after the child
  streams; an expected outcome, never reported; MG12"). In the repository:
  the typedef, the required `.testing` field, and a production reader
  `client.rpc('current_organization_ids')` that throws `StateError` (no ids
  in the message) when the response is not a `List`, else
  `List<String>.from(response)`. In `fetchPlanningSyncPayload`, after the
  `session_items` stream: `if (shouldContinue != null && !shouldContinue())
  throw const PagedReadAbortedException(stream: 'membership');`, then read
  the ids and throw `const PlanningMembershipChangedException()` unless they
  contain `organizationId`. Extend the I7 comment: the re-check closes R2
  (children read after a revocation) and, by G2, an empty pull after a full
  revocation. No controller change.
- [ ] **Step 4: Run the full suite.** Expected: all green.
- [ ] **Step 5: Prove the guards can fail:** (i) skip the `contains` check →
  M1, M3 and the production `[]` test fail; (ii) remove the `shouldContinue`
  check → M4 fails on `stream`; (iii) move the re-check before the
  `session_items` stream → M2 fails; (iv) add
  `PlanningMembershipChangedException` to the controller's report branch →
  the controller test fails on `captured`.
- [ ] **Step 6: Commit.**
  `fix(planning): re-check membership after the planning pull streams (MG12, R2)`

### Task 5: Documentation, final verification, review, PR

**Files:**
- Modify: `docs/specs/2026-10-21-planning-mutation-gaps.md`: status note (PR 3
  implemented, PR number; S5b complete once merged); MG12 gains the G2
  sentence (an empty pull for a lost organization fails too); MG10's song
  bullet records that the test was green (the generation guard holds).
- Modify: `docs/architecture/decisions/ADR-035-local-data-purge-contract.md`
  (2026-10-21 amendment status: items 2 and 3 implemented by PR 3; item 2
  names check 1 at the method start and check 2 after the recount, and that
  the coordinator holds the `ImportRunTracker`).
- Modify: `docs/architecture/decisions/ADR-041-keyset-paged-full-pulls.md`:
  a short amendment (2026-11-29, S5b PR 3): the planning pull ends with a
  `current_organization_ids()` re-check; a missing organization fails the
  refresh with `PlanningMembershipChangedException`, not reported, the stored
  projection kept (decision 3), an empty pull included (G2); residual: a
  revocation and a restore inside one pull still pass.
- Modify: `docs/architecture/architecture.md`: line 113 (the planning pull's
  re-check) and the D5 sentence at line 224 (the purge declines while an
  import runs for that user; a completed purge resets only the current
  user's planning state).
- Modify: `docs/plans/2026-10-01-delivery-roadmap.md` (status note and S5b
  row: PR 3 state; next slice S4).
- Delete: `docs/deferred/2026-10-11-membership-purge-import-gap.md`.
- Modify: `docs/deferred/2026-10-05-gate-cross-user-leaks.md` (O3 section
  removed; title, status and trigger lines name C4, F5, N1, N2, O2 only);
  `docs/deferred/2026-10-12-paged-pull-residuals.md` (R2 section removed;
  roadmap and spec lines updated: R1, R3, R4 stay).
- Modify: any living doc that
  `grep -rn "membership-purge-import-gap\|ImportRunTracker.isRunning\b\|O3" docs apps/lyron_app/lib`
  still points at (historical specs and plans keep their text).
- Modify: this plan's status note.

- [ ] **Step 1: Write the doc changes above.**
- [ ] **Step 2: Final verification.**
  `./scripts/verify.sh --skip-migrations --skip-backend-write-contracts` and
  `cd apps/lyron_app && flutter analyze && flutter test`. Expected: all green.
  The backend integration suites run in CI only (see "Verified Against the
  Code"); a CI failure there is STOP 6.
- [ ] **Step 3: Whole-diff adversarial review** (one fresh reviewer, Opus,
  effort xhigh, caveman ultra) of `git diff main...HEAD`, asked to disprove:
  "After this diff, no interleaving of user switches, organization switches,
  imports starting or ending, purge confirmations, membership changes and
  refresh timing can (1) reset another user's planning context or sync
  state, or invalidate their refresh, because a D5 purge for a different
  user completed; (2) let the D5 purge delete a user's song or planning rows
  while an import that may write that user's work runs, or decline because of
  another user's import; (3) let a declined purge clear or change the
  revocation marker; (4) store a planning projection from a pull whose
  organization was not in `current_organization_ids()` after the child
  streams, or report that outcome to observability; (5) break a same-user D5
  reset, the RW3 wipe check, or a holder that never observed a user." The
  reviewer re-runs every "prove the guard can fail" step of Tasks 1–4 and
  quotes the failures. Spot-check the reviewer's file:line citations against
  the live files before acting. Fix substantive findings with a red test
  first; re-run the full suite.
- [ ] **Step 4: Commit the docs.**
  `docs(s5b): record PR 3 (purge and pull guards) in the spec, ADRs and deferred entries`
- [ ] **Step 5: Push and open the PR** to `main` titled
  `fix(planning): purge and pull guards (S5b PR 3)`, the body listing MG10–MG12,
  rulings G1–G3, the MG12 residual (a revocation and a restore inside one
  pull), "no backend change; the pull adds one call per refresh to the
  existing `current_organization_ids()`", and that the graph refresh follows
  as a chore PR (G1); end it with the attribution line. Bind it with the PR
  tools, wait for green CI, and leave the merge to the user.

## Observed, Not Changed

- `ActivePlanningContextController._verifiedEmptyMembershipSeen` is not reset
  by `handleCurrentUser` when the held state is already null, so A's flag can
  survive a switch to B and block B's cached-fallback read once. Harmless
  today: `syncToCatalogContext` resets it as soon as the catalog mirrors B's
  context. Not in MG10's scope; revisit if a field report shows a blank
  planning list after a user switch.

## Execution Notes

Deviations ruled during execution go here; the code and the spec are
authoritative where they differ from the plan text.

- **2026-11-29, `main` is red from an upstream Riverpod release, fixed
  outside this slice.** The `verify` job on `main` (run 46264683523, after
  #99) fails only on `scripts/dependency-audit.sh`: `flutter_riverpod` 3.5.0
  was released within `^3.4.2` while the lock held 3.4.3. The user ruled a
  separate PR, #100 (`chore/refresh-riverpod-lock`), which refreshes the lock
  to 3.5.0. Rebase this branch on `main` once #100 has merged; until then this
  branch's `verify` job fails the same gate. Riverpod 3.5.0 deprecates
  `ProviderContainer.exists`, and `flutter analyze` fails on the resulting
  infos, so a test written in this slice checks mounting with
  `container.read(<provider>.exists)`. The listenable getter is `exists`,
  although the 3.5.0 changelog and deprecation text say `exist`. 3.5.0 also
  makes `provider.future` complete with `ProviderDisposedException` instead
  of a `StateError` when the provider is disposed before emitting.

### Standing rulings for execution (2026-11-29, user)

Carried into every implementer and reviewer dispatch; every classification
made under them is listed in the final "Rulings" list of this section.

- **P1 (mechanical doubles).** A test double that uses `noSuchMethod` and is
  reached by a changed path, or a double the plan's list misses (a compile
  error in the full suite), gets the minimal Global Constraints (a)
  migration; nothing else changes in that file; the report lists it.
- **P2 (plan-text drift).** A test path, helper name or seed value that
  differs in the code is adapted minimally, its intent kept, and recorded
  here as a deviation. Not a STOP. A behavior difference stays a STOP per the
  plan's list.
- **P3 (equivalent mutant).** A guard proof whose scratch edit cannot change
  behavior because a second layer still guards (PR 2 E5) is STOP 2: it is
  reported with the second layer's file:line and a recommended proof form.
- **P4 (findings vs STOPs).** A review finding that matches none of the
  plan's 7 STOP conditions enters the normal fix loop (red test first); one
  that matches is a STOP. When unsure, it is treated as a STOP.

### Execution record (2026-11-29)

Commits after the rebase on `main` 1a04c62 (#100 Riverpod lock 3.5.0, #101
Supabase CLI 2.122.1): 521f262 rulings P1-P4; 6799701 Task 1; 1b19b3c Task 2;
5696733 Task 3; 009fea0 and 25ce5d6 Task 4.

- **Task 1 (MG10).** Tests were red as planned (planning context `Actual:
  <null>`, sync `userId` `Actual: <null>`); the song catalog held-purge test
  was green on the old code (G3: the generation guard holds; no song change).
  Guard proofs (i)-(iv) failed as planned. Proof (iv): relaxing only
  `if (_isStale(generation)) return;` keeps the song test green (the
  `_setStateIfCurrent` layer); relaxing both fails it (`Expected: <Instance
  of 'ActiveCatalogContext'> Actual: <null>`).
- **Task 2 (MG11 checks).** Check 1 is the method's first statement; check 2
  is the last statement before the `try` that calls `purgeSongCatalog`, after
  the premises check and the recount block, no `await` between (no STOP 4).
  19 test call sites were migrated mechanically (17 in
  `local_data_lifecycle_test.dart`, 1 each in
  `active_planning_context_controller_test.dart` and
  `song_catalog_controller_test.dart`), not the 21 the plan counted; the full
  suite compiles, so none was missed (P2 drift). Ruling (P4, Minor): the
  existing test that lists the decline reasons of an authorized purge names
  five reasons and not `importRunning`; it is unchanged because the Global
  Constraints allow only mechanical edits to existing tests, and each new MG11
  test asserts the `importRunning` reason. Commit 1b19b3c carries a
  `Co-Authored-By: Claude Sonnet 5.5` trailer (the Sonnet implementer's
  accurate attribution); kept.
- **Task 3 (MG11 wiring).** Mechanical migrations: coordinator constructions
  in `planning_providers_test.dart` (setUp), `membership_gate_purge_test.dart`
  x2 and `offline_soak_local_first_visibility_test.dart`; `.isRunning` became
  `.isRunningFor(id)` in `chordpro_import_controller_test.dart` (18: `'user-1'`
  where the run reports user-1 or a null user, `'user-a'` in the IR1/IR2
  group), `cross_user_local_first_leak_test.dart` (2, `'user-a'`) and
  `identity_persistence_wiring_test.dart` (1, `'user-1'`); the two `isRunning`
  expectations in `import_run_tracker_test.dart` were deleted. `dart format`
  reflowed two of these files (format only). No P1 case and no production
  reader of `isRunning` (no STOP 5). `importRunTrackerProvider` is a
  non-autoDispose `Provider` without dependencies, so the coordinator never
  holds a stale tracker.
- **Task 4 (MG12).** No other caller of `SupabasePlanningRepository.testing`
  exists; no migration. Guard proof (iv): the plan's form (add the exception
  to the existing report condition with `||`) does not compile (`error.stream`
  on `Object`), so the proof used a separate `if (error is
  PlanningMembershipChangedException)` report branch; the controller test
  failed on `captured` (P2 form deviation, same intent). Fix round 1: the I7
  comment extension was missing after the first commit; added in 25ce5d6
  (comment only). context7 has no supabase 2.16.5 docs (current docs show a
  newer typed `rpc` API); the production reader mirrors the existing
  `client.rpc('current_organization_ids')` call in `auth_providers.dart`.
  Minor, deferred to the final review: the production `[]` test's URL handler
  has identical ternary branches, and no test pins that a non-List or failed
  RPC response is not mapped to `PlanningMembershipChangedException` (by
  construction it is not).
- **Rebase (user ruling 2026-11-29).** The branch was rebased on `main`
  1a04c62 after Task 4. One conflict, `chordpro_import_controller_test.dart`
  (2 hunks): #100's `container.read(probeProvider.exists)` and this slice's
  `isRunningFor('user-1')`, both kept. The full suite and analyze were re-run
  on Riverpod 3.5.0 after the rebase.
- **Environment note.** Before the rebase the local
  `.dart_tool/package_config.json` still resolved Riverpod 3.5.0 while the
  branch lock held 3.4.3, so `flutter analyze` reported `exists` deprecation
  infos in an untouched file; `flutter pub get` resynced it. Not a code issue.
- **Order deviation.** The docs commit (Task 5 Step 4) lands before the
  whole-diff review (Step 3) so the review covers the docs too.
- **Final review (2026-11-29).** Opus xhigh whole-diff review: all 7 clauses
  held and all 14 guard proofs were re-run and failed. STOP-1/STOP-6 were
  predicted for `plan_and_session_flow_test.dart` 'demo user cannot read
  hidden-organization plans' (the demo user belongs to
  `11111111-...-111` only, so after MG12 the pull of `...112` throws
  `PlanningMembershipChangedException`, as G2 intends); the user ruled
  rewrite A: the RLS assertion is kept as direct `plans`/`sessions`/
  `session_items` reads filtered by `organization_id` (all three tables have
  the column), and `readBackendPlanningPayload`/`readBackendPlanDetail` for
  the hidden organization now expect `PlanningMembershipChangedException`
  (`readBackendPlanDetail` doc comment updated). That suite is skipped
  without `SUPABASE_URL` and cannot run locally; it compiles and analyzes
  clean, and CI's backend integration run is its real check.
  - M1 (clause 7): new test 'the coordinator reads the import state when the
    purge is about to run, not when it starts (MG11)' in
    `planning_providers_test.dart`. Mutant `final runningAtStart =
    _importRunTracker.isRunningFor(userId);` + `isImportRunning: () =>
    runningAtStart` failed it (`Expected: false  Actual: <true>`,
    `planning_providers_test.dart:205`); green on the real code (E3: its red
    is the mutant).
  - M2 (clause 6): two pins in `supabase_planning_repository_test.dart`, a
    reader that throws `StateError('x')` and a production RPC answering `{}`,
    both expect `StateError`. Mutant "catch any error from the ids read and
    throw `PlanningMembershipChangedException`" failed both (`Which: threw
    PlanningMembershipChangedException:<PlanningMembershipChangedException()>`);
    green on the real code.
  - M3: the identical-branch ternary in 'production: a re-check without the
    organization throws' is now `'[]'`. M4: the missing period in
    `docs/deferred/2026-10-05-gate-cross-user-leaks.md` (Trigger paragraph).
  - M5 (not changed): the pre-existing `$userId` in the audit-write failure
    report (`local_data_lifecycle.dart`, ~765) is a pseudonymized UUID,
    allowed by ADR-036.
