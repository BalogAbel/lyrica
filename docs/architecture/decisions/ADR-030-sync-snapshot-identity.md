# ADR-030: Sync Snapshot Identity via Local Revision

- Status: Accepted
- Date: 2026-08-05
- Spec: `docs/specs/2026-08-05-sync-snapshot-identity.md`,
  `docs/specs/2026-08-06-in-flight-create-cancellation.md`
- Relates to: ADR-019 (exactly-once planning mutation sync)
- Scope: both halves of the spec — planning (`PlanningMutationSyncController`)
  and song/catalog (`SongMutationSyncController`/`reconcileSyncedSong`) — plus
  the fold-status follow-up flagged when this ADR was first written and
  resolved in a later change on the same branch, and the in-flight create
  cancellation follow-up (the `sending` marker, the `cancelling` tombstone,
  the accepted-window case, and D4) resolved in a later change still.
- Amended: 2026-08-06 — PR #64 human review findings M2/M3 (commit
  `b6796c5`): `saveSyncAttemptResult`'s new-revision computation made atomic
  inside the storage boundary, and a stale `errorCode`/`errorMessage` no
  longer surviving an unrelated status write. See "Atomic Revision Write and
  Stale-Error Clearing Follow-Up (resolved)" below.
- Amended: 2026-08-06 — a second PR #64 review round, Finding B: the
  failure-status writes in `PlanningMutationSyncController._run` (both the
  remote-exception catch and the `ReconcileFieldError` catch) and
  `SongMutationSyncController._runSync`'s remote-exception catch are now
  revision-gated, narrowing the "not gated" Non-Goal below. Closed by
  commits `d298013`/`659c1a6`. See "Failure-Status Write Gating
  Follow-Up (resolved)" below.
- Amended: 2026-08-07 — a third PR #64 review round, findings N1/N3/N5:
  `DriftSongCatalogStore.saveSongMutation`'s read-check-write is now atomic
  and refuses to overwrite a `cancelling` tombstone;
  `resolveCancelledSongCreate` now goes through the storage-recovery
  boundary and writes conditionally; `PlanningMutationStore.retryMutation`
  now takes its failure signal from the sync loop rather than a post-hoc
  re-read that a concurrent fold can invalidate. Closed by commits
  `963fb1a`/`9264a59` (N3), `96e3b28`/`8516511` (N1, N5). See "Third Review
  Round: Tombstone Write-Path Atomicity and Retry Signal (resolved)" below.
- Amended: 2026-08-07 — a fourth PR #64 review round: `retryMutation` no
  longer coalesces onto a run started in the window its in-flight wait
  leaves open; `_run` reports its abandoned candidates when a connectivity
  failure ends the pass early; `keepMine`'s failure-status write is gated
  like its success write. Closed by commits `1d42904`/`947ee71`. See "Fourth
  Review Round: Retry Silent-Success Gaps (resolved)" below.
- Amended: 2026-08-07 — a fifth PR #64 review round confirmed every
  fourth-round fix and raised no blocker. Four asymmetries were recorded as
  deliberate rather than changed (commit `186fc3e`, comment-only). See
  "Fifth Review Round: Recorded Asymmetries (no code change)" below.

## Context

The PR #64 re-review found the most serious class of defect in the offline
durability phase: a silent loss of unsynced user intent on the sync path,
reachable in ordinary use — edit a plan, go online, keep typing while the
sync runs.

`PlanningMutationSyncController._run` reads a snapshot of pending mutations,
sends one to the backend, and awaits the remote round trip. On success it
writes `saveSyncAttemptResult(..., accepted)` and later `clearMutation`, both
keyed only by `aggregateType`/`aggregateId` — never checking that the local
row is still the one that was sent.

`CachedPlanningMutations` holds one row per aggregate, and `recordPlanEdit`
folds a new edit into that same row (this is deliberate — see the squash
correctness work behind ADR-028's D-series). During the remote wait, the user
can edit the same aggregate; the newer intent lands in the very row the sync
is about to mark accepted and delete. Before this change, both post-sync
writes were unconditional: `saveSyncAttemptResult` would overwrite the row's
status to `accepted` regardless of what it now contained, and the
`clearMutation` that follows would delete it outright. The backend ends up
with version *n*; the user's later edit is gone, and nothing was ever sent
for it. No error, no conflict, no trace — confirmed by a test that watched
this exact loss happen against the pre-fix code (the mutation was found
`null` — deleted — after the race, not merely stale).

The song/catalog half of the same PR #64 finding has the identical shape.
`SongMutationSyncController._runSync` snapshots a pending song, sends it, and
awaits the backend; on success it calls `reconcileSyncedSong`, keyed only by
song identity, which unconditionally both deleted the mutation row and
upserted the reconciled summary/source into the cached snapshot. A local
edit to the same song during that remote wait was destroyed the same way —
confirmed by the same style of test, gated on a `Completer` and driven
against the real `DriftSongCatalogStore`/`DriftSongMutationStore`, not a
hand-rolled fake.

The per-context write queue `BudgetedPlanningMutationStore` already
serializes (`ADR-028` D9) does not close this window and must not: the
remote wait is deliberately outside that queue, because holding a local
write lock across a network call would block every local edit for the
duration of a sync.

## Decision

### D1 — Every local mutation row carries a monotonic local revision

`CachedPlanningMutations` gains a `localRevision` integer column
(schemaVersion 5 → 6), incremented by the store on **every** local write to
that row: every `record*` call (including a fold, such as `recordPlanEdit`
landing on a still-pending `planCreate`), `retryMutation`, and
`saveSyncAttemptResult`. It identifies the exact content that was handed to
a sync attempt.

**This is not OCC, and it never leaves the device.** `baseVersion` (and the
projection's `version`) track the *server's* view of the aggregate, feed
optimistic-concurrency checks on the backend RPCs, and are exactly the
mechanism ADR-019 already relies on. `localRevision` tracks only "has
anything local written to this row since I last looked," is never read by
the backend, and is never part of a conflict decision. The two columns sit
next to each other in the same table and are easy to conflate; they answer
different questions for different parties (the device asking about itself,
versus the device and backend agreeing about the aggregate).

**Why not reuse `updatedAt`.** Two local writes inside the same millisecond
produce the same timestamp, and LF-T6 already documents that the device
clock is unanchored and can step backwards. A guarantee that a write
happened *after* another one cannot rest on a clock the codebase already
distrusts for exactly that reason. A counter the store owns is monotonic by
construction, independent of wall-clock behavior.

This crosses a boundary the LF-T3/LF-T4 remediation plan (ADR-028) stated it
would not: it adds a schema migration. That trade was made deliberately —
the alternative is a correctness guarantee for the most serious defect in
this phase resting on exactly the untrustworthy clock LF-T6 already flags.

`CachedCatalogSongMutations` gains the identical column (schemaVersion
2 → 3), incremented by `DriftSongCatalogStore._saveSongMutation` — the
store's one write path for the mutation table's content, shared by every
local writer of a song mutation row, including the status write
`DriftSongMutationStore.saveSyncAttemptResult` makes through it. Where
planning has several distinct `record*` writers each needing their own
increment, song funnels through this single upsert, so "every local write
bumps it" reduces to one call site.

### D2 — Post-sync writes are conditional on the revision that was sent

The sync captures a mutation's `localRevision` when it snapshots the
candidate list, before the remote call, and passes it back into the writes
that conclude the exchange:

| write | condition |
|---|---|
| `saveSyncAttemptResult(accepted)` | applies only if the row's revision still equals the one captured at snapshot time |
| `clearMutation` after a successful refresh or reconcile | deletes only if the row's revision still equals the value the accept-write itself just landed (not the pre-send snapshot — the accept-write is itself a local write, so it advances the revision too) |

Both `saveSyncAttemptResult` and `clearMutation` gained an optional
`expectedRevision` parameter. **The condition is expressed inside the
storage boundary, as a `WHERE localRevision = ?` clause on the same `UPDATE`
or `DELETE` statement that performs the write** — not as a preceding
`SELECT` compared in Dart. A read-then-decide in application code would
reopen the exact window this decision closes: the row could change between
the read and the write. Because the actual gating value (`expectedRevision`)
is the one the *caller* captured before the remote round trip, a store-side
`SELECT` used only to raise "record not found" (never used to decide the
write) does not reintroduce that race — the WHERE clause is still the sole
arbiter of whether the write applies.

This requirement could not be met by extending `_upsertRecord` (the
`INSERT ... ON CONFLICT DO UPDATE` every other `record*` write uses):
Drift's typed `Companion` writes hold literal values, not an atomic
compare-and-set condition, and an upsert has no WHERE clause to attach one
to. `saveSyncAttemptResult` and `clearMutation` were rewritten as targeted,
typed `UPDATE`/`DELETE` statements instead — a deliberate, narrow deviation
from the store's established upsert shape, confined to exactly the two
writes D2 conditions.

Only the accepted-status write and the clears that follow it are gated. The
failure-status writes in the same controller (marking `failedAuthorization`,
`conflict`, etc. after a remote error, and the `failedDependency` write for
a corrupt reconcile) are out of this contract's original scope: they never
claim the backend accepted anything, so they cannot manufacture the specific
*deletion* this ADR closes (D1-D3's defect: the row vanishes outright).
Widening the gate to every status write was flagged here as "a plausible
future hardening, not something this change claims" -- that hardening was
done by a PR #64 review Finding B (2026-08-06); see "Failure-Status Write
Gating Follow-Up (resolved)" below for why "never claims acceptance" turned
out not to be the same property as "cannot lose content": a failure status
excluded from the candidate filter buries newer content just as effectively
as a deletion would, only less visibly.

### D2 (song/catalog) — one combined write, gated as a whole

The song/catalog half has no separate "accepted" status write the way
planning's `saveSyncAttemptResult` is one write and `clearMutation` is
another: `SongMutationSyncController._applySuccessfulSync` calls
`DriftSongCatalogStore.reconcileSyncedSong` as a single combined operation
that both deletes the song's mutation row and upserts the reconciled
summary/source into the cached snapshot tables. `reconcileSyncedSong` gained
an optional `expectedRevision` parameter, gated the same way as D2 above —
inside the storage boundary, as the `WHERE localRevision = ?` clause on the
mutation row's own `DELETE` statement, never a preceding `SELECT` compared in
Dart. When that `DELETE` removes zero rows, the **entire** reconcile is
skipped, not merely the delete: the snapshot upsert never runs either,
because the backend response being reconciled describes content a newer
local edit has already superseded, and nothing from that stale response
should land in the cache.

`reconcileSyncedSong` returns `Future<bool>` rather than planning's
`Future<int?>`. Songs have no separate durable-accept write whose new
revision a caller would need reported back — planning's `int?` return
carries the accept-write's own post-write revision forward so `clearMutation`
can gate against *that* value rather than the pre-send snapshot (D2's table
above). Song's reconcile is the accept-write and the clear in one
transaction, so there is no intermediate revision to report; `bool` (did it
apply) is the complete answer, the same shape planning's `clearMutation`
already returns. `SongMutationSyncController._applySuccessfulSync` captures
the song's `localRevision` from the pre-send read — either the sync's
pending-songs snapshot, or `keepMine`'s own read before it sends — and
threads it through as `expectedRevision`.

Unconditional, deliberately, on the song side: `clearSongMutation` (the
discard path — there is no remote round trip for a local discard to race)
and the `pendingDelete` → `deleteSong` branch in `_applySuccessfulSync` (a
converged delete has no "newer content" for a fold to preserve; the row is
gone either way, sent or not). Both mirror the planning-side scope boundary
above: only the write that concludes a remote-accepted content sync is
gated; a write that never claims server confirmation, or that has no
content a stale revision could lose, is not.

### D3 — A stale conclusion is not an error

Discovering that a row's revision moved is an ordinary outcome, not a
failure. `saveSyncAttemptResult` returns the row's new revision (an `int`)
when the write applied, or `null` when it did not; `clearMutation` returns
`bool`. Neither throws for a stale condition, marks a conflict, or retries
the remote call. The sync controller checks the return value and, on a
miss, simply moves on to the next candidate — no logging, no status change,
nothing. The already-accepted remote write is not undone (it happened), and
the row is already exactly where it needs to be: every local write
(including the fold that caused the staleness) resets `syncStatus` back to
`pending`, so the newer content is picked up by the very next sync run
without any special handling. `reconcileSyncedSong` reports the same outcome
through its `bool` return (`false` = stale) instead of a nullable int, for
the reason given in D2 (song/catalog) above; `SongMutationSyncController`
checks it the same way — no logging, no status change, nothing beyond
moving on.

## Non-Goals

- Changing OCC or `baseVersion` semantics. `localRevision` is local
  bookkeeping and never leaves the device.
- Holding the per-context write queue across the remote call.
- Any change to what the backend authorizes.
- ~~Gating the failure-status writes in `PlanningMutationSyncController._run`
  or `SongMutationSyncController._applySuccessfulSync` by revision (see D2
  and D2 (song/catalog)).~~ Narrowed by a PR #64 review Finding B
  (2026-08-06): see "Failure-Status Write Gating Follow-Up (resolved)"
  below. The two writes that DO conclude a remote-accepted content sync
  (`saveSyncAttemptResult(accepted)`/`clearMutation`,
  `reconcileSyncedSong`) were always gated (D2 above); this follow-up
  extends gating to the writes that report a remote-REJECTED attempt
  instead, which this Non-Goal originally exempted. The reasoning for
  exempting them ("they never claim the backend accepted anything") turned
  out to prove less than it was read to prove -- see the follow-up for why.
- Riverpod 3, web offline E2E, or any Phase 5 item.

## Fold-Status Follow-Up (resolved)

While implementing D1, a related but distinct gap surfaced: `recordPlanEdit`
folding onto a `planCreate` row copied forward whatever `syncStatus` that
row currently had (`existing.copyWith(...)` never touched `syncStatus` on
that branch), rather than resetting it to `pending`. In the narrow window
where a `planCreate` mutation is `accepted` but not yet cleared — reachable
per ADR-019's own LF-1 scenario (a crash between accept and clear) — an edit
landing in that window kept the row `accepted` with newer, never-sent
content. The `localRevision` gate on `clearMutation` still protected the row
itself from being deleted (a mismatched revision leaves it pending... in
this case, still marked `accepted`, not `pending`), but a *subsequent* sync
run's durable-marker branch (`syncStatus == accepted` skips the remote send
entirely) would then reconcile and clear that row using the unsent edited
content as if the backend had already confirmed it — silently diverging the
local projection from server truth. This is a different mechanism than the
defect D1-D3 close: it is not caused by an unconditional post-sync write; it
is caused by a local write not resetting status on an already-concluded row.
The `localRevision` gate limited the damage but did not fix it — the
reconcile still wrote unsent local content as server-confirmed.

Fixed on the same branch (`a98c496`/`8f45988`), by resetting `syncStatus` to
`pending` and clearing any stale `errorCode`/`errorMessage` in every
`DriftPlanningMutationStore` write that folds new user content onto an
existing row via `copyWith`: `recordPlanEdit` onto a pending `planCreate`,
`recordSessionRename` onto a pending `sessionCreate`, and both reorder-trim
folds, `_removeSessionFromPendingReorder` and
`_removeSessionItemFromPendingReorder`, which drop a deleted sibling's id
out of an in-flight `session_order`/`session_item_order` row. New local
intent is unsent by definition, so a content fold cannot leave the row
labelled with an outcome that content never received.

This does not weaken ADR-019's durable marker: the marker prevents a resend
after a *crash* between acceptance and clear; a deliberate user edit after
acceptance is a new change on top of what the server already has and must
be sent. The line between a content fold and a bookkeeping write:
`saveSyncAttemptResult` and `retryMutation` compute `syncStatus` as their
entire purpose and are untouched by this fix; only writes that carry new
user content through `existing.copyWith(...)` reset it.

The song side has no equivalent defect, verified rather than assumed:
`SongSyncStatus` (`pendingCreate`, `pendingUpdate`, `pendingDelete`,
`synced`, `conflict`) has no two-phase accepted-but-not-cleared marker the
way planning's `PlanningMutationSyncStatus.accepted` does, so the window
this follow-up closes does not exist on the song/catalog side — there is no
status a song mutation row can hold that means "the backend confirmed this,
but the local row has not been cleared yet."

## In-Flight Create Cancellation Follow-Up (resolved)

Spec: `docs/specs/2026-08-06-in-flight-create-cancellation.md`.

D1-D3's `localRevision` gate protects an edit against a concurrent sync by
assuming that newer local intent arriving during a remote round trip always
leaves a **higher-revision pending row**. That holds for an edit. It does not
hold for a delete of a still-pending create: ADR-028 D10 deliberately admits
physically collapsing a still-pending create's row on delete, which *removes*
the row instead of bumping its revision. If the create's own remote send was
in flight at the exact moment of that delete, the collapse destroyed the only
local record of the delete's intent before the create's outcome was known --
if the create then succeeded, the object existed on the server and nothing
would ever delete it.

### The `sending` marker

The sync now writes a durable `sending` marker to a candidate's mutation row
immediately **before** the remote call, the mirror of the `accepted` marker
D1-D3 above already write immediately **after** it. `sending` reuses the
existing free-text `syncStatus` column -- the same choice this ADR made for
`accepted` -- so no schema migration is needed. The write is gated on the
pre-send `localRevision`, exactly like every other conditional write D2
established: a local edit or delete that already landed on the row before the
send even started leaves it unmarked and the send does not proceed.

**Why this does not weaken exactly-once.** A record left `sending` by a crash
carries the identical uncertainty the `accepted` marker exists to bound: it
may or may not have reached the backend before the crash. The two markers
resolve that uncertainty in opposite, and both correct, directions --
`accepted` means the backend confirmed receipt, so a resend is skipped (this
ADR's D2/D3 decision); `sending` means the backend's answer is unknown, so the
record is treated as pending and resent on the next pass
(`PlanningMutationSyncController._run`'s candidate filter now includes
`sending` alongside `pending`/`accepted`, and the song side's
`readPendingSongs` does the same). Resending on unresolved crash uncertainty
is the direction this ADR already accepts for a crash before acceptance;
`sending` narrows the window in which that ambiguity is invisible (a durable
in-flight signal now exists where none did before) rather than widening any
window this ADR closed.

### The cancellation tombstone and its resolution

Deleting a `sending` `sessionCreate`/`sessionItemCreateSong` (planning) or
`pendingCreate` song no longer physically collapses the row (ADR-028 D10's
collapse still applies, unchanged, to every other state). It rewrites the row
to a `cancelling` tombstone at a bumped revision instead -- the user's delete
intent, held until the in-flight create's fate is known. `cancelling` is
excluded from every actionable/merged read (`readActionableMutations`, the
song catalog's merged visible-row computation) and from the sync candidate
filter, so the tombstone disappears from the UI immediately, before its
create's outcome is even known, and is never itself sent to the backend.

`DriftPlanningMutationStore.resolveCancelledCreate` /
`DriftSongCatalogStore.resolveCancelledSongCreate` resolve the tombstone in
one atomic read-check-write once the in-flight create's remote call
concludes, called from the sync controller on both outcomes:

- **create succeeded** -- the object now exists on the server, so the
  tombstone becomes a real pending delete (`kind` flips to the matching
  `*Delete` kind; `baseVersion` is rebased on the backend-assigned version
  returned in the create's own RPC response), and the very next sync sends
  it. The already-accepted remote create is never undone; the delete is
  expressed as a subsequent operation, which is what the user actually asked
  for.
- **create failed** -- the object never existed remotely, so the tombstone is
  discarded outright, with no further backend call -- exactly the physical
  collapse a plain, not-in-flight delete would have performed.

Both controllers resolve the tombstone **before** the unconditional
failure-status write that follows a failed remote call. Wiring this found an
ordering bug: that failure-status write is deliberately ungated by revision
(it never claims backend acceptance, so it stays out of D2's
snapshot-identity scope), and an ungated write landing after tombstone
resolution would clobber the `cancelling` status with a failure status,
stranding the tombstone forever (`resolveCancelledCreate`/
`resolveCancelledSongCreate` only act on a row still marked `cancelling`).
Resolving the tombstone first closes that trap.

A session's (or session item's) pending item and item-order mutations are
still dropped in every branch that deletes the parent -- tombstone, physical
collapse, or the accepted-window real delete below -- because the session is
going away one way or another and they have no reachable destination: sent to
a session that doesn't exist yet, or sent to one about to be deleted.

### The accepted-but-uncleared window (planning only)

The same defect exists one state over, and closing it needed no tombstone.
`accepted` is this ADR's own durable-marker window (D2/D3 above; the
crash-between-accept-and-clear scenario the Fold-Status Follow-Up below also
documents): the backend has *already confirmed* the create, only the local
clear has not run yet. Unlike `sending`, there is no live remote call to race
-- the create's fate is already known -- so `recordSessionDelete`/
`recordSessionItemDelete` convert an `accepted` row straight into a real
pending delete, with no tombstone and no `resolveCancelledCreate` step.

`baseVersion` for that delete uses `existing.baseVersion ?? draft.baseVersion`
-- the same fallback every other delete path in `DriftPlanningMutationStore`
already uses. This is a deliberate choice, not an oversight left for later:
`existing.baseVersion` was captured for the *create's* own OCC check and is
never updated by the accept write (`saveSyncAttemptResult` only ever touches
`syncStatus`/`errorCode`/`errorMessage`/`localRevision`), so it is not
guaranteed to carry the version the backend assigned as a side effect of
accepting the create -- confirmed against `create_song_session_item`, which
bumps the session's version and returns the new value only in the RPC
response, never persisted back onto the row. Rather than invent that number,
the code reuses the pre-accept value and lets the backend's own version guard
(`delete_empty_session`/`delete_session_item`) reject a wrong precondition
into a visible, recoverable `conflict` instead of silently deleting against
the wrong version or guessing one. That is the honest fail-safe choice this
decision makes deliberately.

This window does not exist on the song side -- verified, not assumed, the
same way the Fold-Status Follow-Up below verified song has no
`accepted`-but-uncleared status at all: `reconcileSyncedSong` is one atomic
delete-plus-upsert, so "backend confirmed but not locally cleared" is not a
representable state for a song mutation row. Song's tombstone path above is
therefore the complete fix on that side, with no second branch.

### A vanished record is not a programming error (D4)

`DriftPlanningMutationStore.saveSyncAttemptResult`/`retryMutation` and
`DriftSongMutationStore.saveSyncAttemptResult` used to throw `StateError`
when the row a sync attempt was concluding had disappeared. With the
tombstone above in place that row is normally still there, but a genuinely
vanished record -- collapsed by an ordinary, not-in-flight delete racing
something else -- is an ordinary concurrent-world outcome, not a defect.
Because `Error` is rethrown untouched by the storage-recovery boundary (by
design: `Error` signals a programming defect the boundary should not paper
over), a thrown `StateError` here escaped
`PlanningMutationSyncController._run`/`SongMutationSyncController._runSync`
uncaught and **killed the entire sync pass**, discarding every unrelated
mutation or song queued behind the vanished one.

These now report "did not apply" in the vocabulary D3 above already
established for a stale revision: `saveSyncAttemptResult` returns
`null`/`false` instead of throwing; `retryMutation` returns `Future<bool>`
(`true` = reset, `false` = row gone) instead of `Future<void>`. The existing
`if (newRevision == null) continue;` in `PlanningMutationSyncController._run`
(D3) covers this case for free; the song controller's failure branch already
discarded the return value, so it needed no logic change either, only updated
comments. No new user-facing signal is raised: the row is already gone from
every list the sync overview reads, exactly the state a user-initiated delete
asked for.

**Deliberately out of scope.** `SongLibraryService.deleteSong`/`updateSong`
and `SongMutationSyncController._requireSong` (the single-record lookup
behind `keepMine`/discard-style calls) throw the same-looking `StateError`
for a target absent from local storage entirely, and keep doing so. Those are
single-record, user-initiated calls with no sync loop and no queued sibling
work behind them to protect -- converting them would not close any
silent-failure window the way D4 closes one for the two sync controllers.
Pinned by regression tests in `song_library_service_test.dart` so a future
change does not silently widen D4's scope to cover them.

### Domain shape difference: why song's `sending` marker is create-only

Planning's `sending` marker is written before every mutation kind's send.
Song's `markSongCreateSending` is deliberately scoped to `pendingCreate` rows
only: the song domain has no separate `kind` field the way planning does --
the sync status *is* the operation type -- and only a create can be raced by
a physical row collapse (`SongLibraryService.deleteSong`'s `pendingCreate`
branch). A delete of an already-synced song racing its own in-flight
`pendingUpdate`/`pendingDelete` send is already race-safe via
`reconcileSyncedSong`'s pre-existing `localRevision` gate (D2 (song/catalog)
above): those kinds never physically collapse the row, so an unconditional
overwrite plus that gate is sufficient, and no in-flight marker is needed for
them.

### Known limitation: `SongLibraryService.updateSong` does not fold onto `sending`

`updateSong`'s status ternary
(`existing.syncStatus == SongSyncStatus.pendingCreate ? pendingCreate :
pendingUpdate`) does not treat `sending` as create-like the way it treats
`pendingCreate`. An edit landing on a song during its create's `sending`
window becomes `pendingUpdate` rather than folding into the create. This is
traced, not merely suspected, and is **not** data loss: `resolveCancelledSongCreate`
no-ops on a row that is not a tombstone, so the edited content survives
untouched and syncs on the next round. The cost is purely an extra
create-then-update round trip, where planning's content-fold handling (the
Fold-Status Follow-Up below) would have carried the edited content in a
single create. Deliberately left out of
`docs/specs/2026-08-06-in-flight-create-cancellation.md`'s scope; recorded
here so it is not mistaken for an oversight later.

## Atomic Revision Write and Stale-Error Clearing Follow-Up (resolved)

Found and closed during a human review of PR #64, commit `b6796c5`. No
dedicated spec — a review finding against D2's own implementation, not a new
scenario.

D2 states the post-sync writes are gated by a `WHERE localRevision = ?`
clause on the same statement that performs the write. What D2's original
text did not scrutinize closely enough was how the *new* revision value
being written was computed: `DriftPlanningMutationStore.saveSyncAttemptResult`
read the row's `localRevision` in Dart via a preceding `SELECT`, then wrote
`existing.localRevision + 1` in a separate `UPDATE`. Two concurrent,
**unguarded** callers of that method — exactly the shape
`PlanningMutationSyncController._run`'s failure-status write uses, with no
`expectedRevision` at all — could both read the same pre-write revision and
each independently apply their own `+ 1`, losing one increment (or, on an
unlucky interleaving, having the second write's `+ 1` land on top of the
first's already-written value and silently absorb it) to a classic
lost-update race. `BudgetedPlanningMutationStore`'s per-context write queue
(ADR-028 D9) serialises every call to this method in production, but
`DriftPlanningMutationStore` is a plain `PlanningMutationStore`, usable
directly as a delegate with no queue above it — D1's monotonic-counter
guarantee cannot depend on a caller that is not guaranteed to sit in front of
it (M2).

**Fix.** The increment is now computed inside the statement itself —
`local_revision + 1` in SQL — via a single `UPDATE ... RETURNING`, replacing
the preceding `SELECT` entirely. D3's "stale revision" case and D4's "row is
gone" case (see the In-Flight Create Cancellation Follow-Up's D4 above)
already returned `null` identically before this change, so removing the
`SELECT` needed no separate existence check to preserve that behavior.
`RETURNING` dispatches through Drift's `runSelect` rather than `runUpdate` —
a `QueryExecutor` can only return rows from a SELECT-shaped call — which the
fault-injection executors in `budgeted_planning_mutation_store_test.dart`
account for by also failing an `UPDATE ... RETURNING` routed through
`runSelect`, on the same shared, call-numbered script used for every other
guarded write.

The same statement closes a second, independent gap (M3): `errorCode`/
`errorMessage` used to be written as `Value.absent()` whenever the caller
passed `null`, and `Value.absent()` means "leave the stored value
untouched," not "clear it." A record that failed once — carrying a
conflict's `errorCode`/`errorMessage` — and was later retried and accepted
(the exact shape `PlanningMutationSyncController._run`'s accepted-marker
write uses, which never passes an error argument) kept the stale error
forever, even though `syncStatus` correctly moved to `accepted`. This was
inconsistent with the `clearErrorCode`/`clearErrorMessage` semantics
`copyWith`'s content-fold paths already use for exactly the same reason (see
the Fold-Status Follow-Up above — a record must not carry a stale outcome
signal forward once the row has moved past it). `errorCode`/`errorMessage`
are now always written — `Constant(errorCode?.name)`/`Constant(errorMessage)`
inside the `UPDATE ... RETURNING`'s custom companion — so a `null` argument
clears the column instead of leaving it untouched.

Both are behavioral changes, each pinned by a red-before-green test: M2 by
two concurrent, unguarded `saveSyncAttemptResult` calls against a freshly
created row landing on revision 2 before the fix (one increment lost to the
race) and 3 after; M3 by a test that writes a `conflict` status carrying an
error, then an unrelated `accepted` status with no error argument and no
content fold in between, asserting the stored `errorCode`/`errorMessage` are
`null` afterward.

`saveSyncAttemptResult`'s `Future<int?>` return-value contract, and every
existing caller of it, are unchanged by either fix — D2 and D3 above still
describe the contract accurately. Only how the new revision is computed, and
how a `null` error argument is interpreted, changed.

## Failure-Status Write Gating Follow-Up (resolved)

Found and closed during a human review of PR #64, commit `b6796c5`'s own
successors — a second review round after the Atomic Revision Write follow-up
above had already landed. No dedicated spec — a review finding against D2's
original scoping decision, not a new scenario.

D2 above states the failure-status writes are deliberately ungated: "they
never claim the backend accepted anything, so they cannot manufacture the
specific silent loss this ADR closes." That reasoning conflated two
different failure modes. D1-D3's defect is the row being *deleted* outright
by an unconditional `clearMutation`/`reconcileSyncedSong` after a successful
accept — content gone, full stop. An ungated *failure*-status write cannot
do that (it does not delete anything). But it can do something adjacent and
just as effective at losing the content: `PlanningMutationSyncController
._run`'s candidate filter (`pending || accepted || sending`) and the song
side's `readPendingSongs` filter (`pendingCreate || pendingUpdate ||
pendingDelete || sending`) both exclude the terminal failure statuses
(`conflict`, `failedAuthorization`, `failedDependency`, `failedRemoteDelete`
for planning; `conflict` for song). A row is never deleted by these writes,
but if one lands on top of newer, never-sent content that a concurrent local
edit folded in during the remote round trip, the row is left in a status the
next sync will never pick up — buried, not deleted. Milder than D1-D3's
defect (the row is still visible in the sync UI, and — for the statuses that
support it — manually retryable), but the same shape one door over, and
still a silent loss of the specific edit that raced the remote call.

**The scenario.** Both controllers durably mark a row `sending` before the
remote send (the In-Flight Create Cancellation Follow-Up's D1 above), gated
on the pre-send revision the caller captured at snapshot time. That capture
value is available at every call site that can reach a failure-status write.
The sequence: `sending` write lands at revision R+1; the remote call is
awaited (no queue turn held across it, by design — see the Context section
above); a local edit folds onto the same row during that wait, resetting
`syncStatus` to a pending-family status at revision R+2 (ADR-030's own
fold rule, established above); the remote call returns a rejection
(`conflict`, `authorizationDenied`, ...); the failure-status write — keyed
only by aggregate/song identity, same shape D1-D3 already diagnosed for the
accept-write — stamps the failure status onto that row regardless of which
content it currently holds.

**Fix.** Gate the failure-status writes on the exact revision the `sending`
write reported (`sendingRevision` for planning's `PlanningMutationSyncException`
catch; the local `expectedRevision` — `sendingRevision` for a create,
the pre-send snapshot for a non-create — for song's `SongMutationSyncException`
catch), the same `WHERE localRevision = ?` discipline D2 already established
for the accept-write, never a preceding SELECT compared in Dart. When the
write does not apply (the revision moved), the row is left exactly as the
fold left it — pending, with the newer content — and the next sync sends it,
identically to how D3 already describes the accept-write's stale-revision
outcome. When nothing edited the row, gating changes nothing: the write
applies exactly as it always did (pinned by a dedicated regression test
alongside each new one below).

Planning's `ReconcileFieldError` catch (the LF-8 corrupt-reconcile path,
inside the *accepted*-records loop, not the remote-exception loop) gets the
same treatment, gated on `clearRevision` — the same value `clearMutation`
immediately below it is already gated on, being the accept-write's own
reported post-write revision. There is no tombstone concept to protect on
this path (a row only reaches it once already `accepted`, and `accepted`
never becomes a `cancelling` tombstone — see the "accepted-but-uncleared
window" section above), so gating here has no tombstone-clobber trap to
reintroduce.

**Why gating does not reopen the tombstone-clobber trap the original
ungating was protecting against.** The In-Flight Create Cancellation
Follow-Up above records that `resolveCancelledCreate`/
`resolveCancelledSongCreate` must run — and, since that follow-up landed,
does run — *before* the failure-status write, specifically so an ungated
write cannot clobber a `cancelling` tombstone's status. That ordering is
unchanged by this follow-up. Gating the write that runs after tombstone
resolution cannot reintroduce a clobber the resolution step already
prevented: either the row was a tombstone (already resolved, this write is
already skipped by the existing `if (!resolvedTombstone)` guard, gated or
not) or it was not (nothing to reintroduce). What gating protects against is
a *different* concurrent writer — an ordinary content edit, not a delete —
which the tombstone-resolution step was never meant to guard against in the
first place.

**Song side, verified rather than assumed.** `SongMutationSyncController
._runSync`'s `SongMutationSyncException` catch has the identical shape to
planning's, and shares the bug: it stamps `conflict` (excluded from
`readPendingSongs`) unconditionally. Unlike planning, `SongMutationStore
.saveSyncAttemptResult` had no `expectedRevision` parameter at all before
this follow-up — every prior caller (`keepMine`'s own unconditional failure
write, deliberately left out of this follow-up's scope: it operates on a
single song with no pre-send snapshot revision to gate against, the same
reason the D1 `sending` marker is scoped to creates only) had never needed
one. Closing the gap required a new storage-layer primitive,
`SongCatalogStore.saveSongMutationStatus`, gated the same way
`markSongCreateSending`/`reconcileSyncedSong` already are — a single
`UPDATE ... RETURNING`, the new revision computed as `local_revision + 1`
inside the statement (not a literal `expectedRevision + 1` the way
`markSongCreateSending` computes it, because `saveSongMutationStatus` must
also support the ungated `expectedRevision: null` shape `keepMine` uses,
which has no prior literal value to add 1 to in Dart). `DriftSongMutationStore
.saveSyncAttemptResult` still performs a read first, but — the same carve-out
D2 above already makes for a SELECT used only to raise "record not found" —
that read is used only to compute the write's *content*
(`conflictSourceSyncStatus`, folded into the encoded `syncErrorContext`
string song packs error state into, unlike planning's separate columns),
never to decide whether the write applies. If the row's revision moved
between that read and the gated write, the write's own `WHERE` clause
matches nothing and the computed content is never persisted, so a stale read
here cannot reopen the race D2 closes.

**Tests.** Each finding needed a test that failed against the pre-fix code,
driven against the real store (not a hand-rolled fake), per this ADR's own
established practice:

- `apps/lyron_app/test/offline/adversarial/planning_sync_snapshot_identity_test.dart`
  — a `sending` create's remote call gated, a `recordPlanEdit` folded onto
  the same row while the gate is held, the remote call released returning a
  `conflict`: watched failing pre-fix with the row landing on `conflict`
  (excluded from the candidate filter, the edit buried); passing after the
  fix (`pending`, the edited content, no stale `errorCode`, and an actual
  resend on the next sync). A companion "unchanged conflict case" test pins
  that an ordinary, non-concurrent conflict still stamps the failure status
  exactly as before.
- `apps/lyron_app/test/offline/adversarial/song_sync_snapshot_identity_test.dart`
  — the song/catalog mirror: a `pendingCreate`'s remote call gated, a
  concurrent `upsertSong` landing while the gate is held, the remote call
  released returning a `conflict`. Same failing-then-passing shape, plus the
  same unchanged-case companion test.
- `apps/lyron_app/test/offline/song_catalog/song_catalog_store_test.dart`
  (`SongCatalogStore.localRevision` group) — a conditional
  `saveSyncAttemptResult` at the store level: a matching `expectedRevision`
  applies and reports the new revision; a stale one reports `false` and
  leaves the row's status, content, and error context all untouched — the
  store-level counterpart to `reconcileSyncedSong`'s existing test in the
  same group, proving the new `UPDATE ... RETURNING` gate directly rather
  than only through the controller.

## Third Review Round: Tombstone Write-Path Atomicity and Retry Signal (resolved)

A third human review round of PR #64 raised five findings, N1–N5. Three
needed code (N1, N3, N5 — the last of which resolved to a justification
rather than a change), two were stale comments corrected in `71ee9f0`
(N2, N4). No dedicated spec: review findings against this ADR's own
implementation and the in-flight cancellation follow-up above, not new
scenarios.

### N1 — verified first, and it did not say what the code did

The finding read: `DriftSongCatalogStore._resolveCancelledSongCreate` reads
the row and then writes it back "with no transaction and no guard", losing a
`localRevision` increment.

Checked against the code before acting, per this branch's practice. The
literal claim does not hold. `resolveCancelledSongCreate` — the public method
— has wrapped that entire private read-check-write in
`_database.transaction()` since `baf3c23`, the commit that introduced the
tombstone. Re-read alongside the planning twin
(`DriftPlanningMutationStore.resolveCancelledCreate`) to be sure the
comparison the finding drew was the right one: the planning transaction
covers the read, the `created: false` delete, and the `created: true` upsert
— every write, not part of one — and the song transaction covers exactly the
same three things. The "The cancellation tombstone and its resolution"
section above, which calls both resolutions "one atomic read-check-write",
was accurate as written.

Two real gaps sat next to it, and the more serious of the two is one the
finding's own framing *understates*:

**N1a — `saveSongMutation` was neither atomic nor tombstone-aware.**
`saveSongMutation` is the store's one write path for a mutation row's
content. It read the existing row and wrote the row back as two separate
top-level statements with no transaction spanning them — the exact shape D2
above already proved lets an unrelated write for the same row interleave in
the gap — and it had no awareness of `cancelling` at all. The consequence is
not a lost counter: an ordinary edit reaching a tombstoned `songId` (a
`SongLibraryService.updateSong` call from a screen opened before the delete —
a stale UI reference, no concurrency required) silently rewrote the whole row
to a normal `pendingUpdate`. That destroys the user's already-confirmed
delete intent with no error and no trace, and `resolveCancelledSongCreate`
then no-ops because the row is no longer `cancelling` — so the song the
backend is about to confirm is never deleted by anything, ever. Same
silent-loss family as D1–D3, one door further along, and the losing party is
the user's explicit delete rather than a later edit.

Planning does not have this hazard for a structural reason worth stating:
`BudgetedPlanningMutationStore._enqueue` serialises every write for a
`(userId, organizationId)` context, so a planning write cannot interleave
with another planning write in the first place. The song catalog has no such
queue — its writes only pass through the non-serialising `_guarded` recovery
boundary — so the safety net "production serialises it anyway" does not
exist on this side.

Closed by moving `saveSongMutation`'s read-check-write inside
`_database.transaction()` and adding a guard: a write whose own status is not
`cancelling` onto a row that currently *is* `cancelling` is refused with
`LocalSongTombstoneConflictException`, a `LocalStorageDomainRejection`
(rethrown untouched by the recovery boundary — retrying would fail
identically and eviction would change nothing, the same treatment
`LocalSongSlugConflictException` already gets). Only
`resolveCancelledSongCreate` may move a row off `cancelling`. The
transaction is what makes the guard trustworthy: Drift serialises every
statement against the single connection while a transaction is open, so the
value the guard tests is still current when the write lands. Refusing loudly
is the deliberate choice over silently folding or silently dropping — the
row is hidden from every actionable read, so any caller reaching it is
working from a reference that is already wrong, and that is worth surfacing.

**N1b — `resolveCancelledSongCreate` skipped the recovery boundary.** It did
not go through `_guarded`, unlike every other growing write in the class and
unlike the planning twin (wrapped by
`BudgetedPlanningMutationStore._recoveredWrite`, which is `_enqueue` +
`_recovery.guard`). A storage-pressure failure on its `created: true` write
escaped as a raw exception rather than the typed `LocalStorageWriteFailure`
callers have a contract for. Closed by wrapping it in `_guarded`.

Two smaller changes came with N1b. The `created: true` write is now a
targeted `UPDATE ... WHERE syncStatus = cancelling` instead of a full-row
upsert rebuilt from the Dart-side read: the transition only ever changes
status/`baseVersion`/error/revision, so the content columns are left
untouched rather than written back from a snapshot, and the WHERE clause —
not a preceding `SELECT` compared in Dart — is the sole arbiter of whether
the write applies, matching the discipline D2 established. `rowsUpdated == 0`
is unreachable while the enclosing transaction holds; it reports "did not
apply" (D3's vocabulary) rather than reopening the race if that boundary is
ever weakened. And the `_onStorageFootprintChanged` callback now fires after
`await _database.transaction(...)` returns and only when something actually
changed — never from inside a callback that may still roll back. The
`created: false` branch is unchanged: a key-scoped `DELETE` with nothing to
lose.

### N3 — a retry's failure signal must come from the run that failed

`PlanningMutationStore.retryMutation` decided whether to throw
`connectivityFailure` by re-reading the record's `errorCode` *after*
`syncPendingMutations` returned. If a local edit lands on the same aggregate
during the retry's own remote round trip, the Failure-Status Write Gating
follow-up above makes the failure write no-op — correctly, leaving the row
`pending` with the newer content and no `errorCode` — so the post-hoc read
reports "no failure" for a call that genuinely got one, and the retry returns
as if it had worked. Closed by `PlanningMutationFailureObserver`, an optional
callback threaded through `syncPendingMutations`/`_run` and invoked the
moment `_run` catches the exception for a candidate, before the gated write
decides anything. The retry reads its own run's outcome instead of the
store's later state. Backward compatible: the callback defaults to `null`,
and a coalesced call simply never invokes it — the same "no signal"
`retryMutation` already tolerated.

### N5 — `.single` left as-is, deliberately

`updated.single.localRevision` in `saveSyncAttemptResult` throws a
`StateError` if more than one row matched. Left as `.single` rather than made
total: the `WHERE` clause always carries the full composite primary key
(`userId`, `organizationId`, `songId`), so more than one match is not a
reachable runtime state — it is a schema-invariant violation, exactly the
class of defect `Error` subtypes exist to signal, and exactly what
`LocalStorageWriteRecovery.guard`'s documented policy says must propagate
rather than be papered over as storage pressure. Making it `.first` would
convert a broken schema into a plausible-looking wrong answer. Recorded in a
comment at the call site.

### Validation (third round)

Both N1 tests were watched failing against the pre-fix store, and falsified
individually — each half of the fix was reverted on its own and the matching
test re-run, so neither passes for the other half's reason:

- `apps/lyron_app/test/offline/adversarial/song_tombstone_resolution_atomicity_test.dart`
  — N1a: a `cancelling` tombstone is seeded, then an ordinary
  `pendingUpdate` `saveSongMutation` is issued against the same `songId`.
  Pre-fix it returned normally ("emitted `<null>`" where a rejection was
  expected) and the tombstone was gone; post-fix it throws
  `LocalSongTombstoneConflictException`, the row is still `cancelling` with
  its original source, and the tombstone's own resolution afterwards still
  reaches a real `pendingDelete`. Deliberately sequential, no `Completer`
  gate: this needs no concurrency to reproduce, which is the point. A
  companion test pins that an ordinary edit onto a non-`cancelling` row is
  unaffected — the guard is scoped to tombstones only.
- The same file — N1b: a `QueryExecutor` that fails every `UPDATE` (an
  `UPDATE`-failing sibling of `test/support/insert_failing_executor.dart`,
  needed because the `created: true` write is no longer an insert) drives
  `resolveCancelledSongCreate`. With `_guarded` removed, the raw
  `StorageQuotaSimulatedException` escapes; with it in place, droppable
  catalog sources are evicted exactly once and the failure surfaces as a
  typed `LocalStorageWriteFailure` carrying the original cause.
- N3 —
  `apps/lyron_app/test/offline/adversarial/planning_retry_mutation_failure_observer_test.dart`:
  a retry's remote call gated on a `Completer`, a `recordPlanEdit` folded
  onto the same aggregate while the gate is held, then a
  `connectivityFailure` released. Pre-fix `retryMutation` emitted `null`
  instead of throwing; post-fix it throws. The no-concurrent-edit case
  passes in both.

## Fourth Review Round: Retry Silent-Success Gaps (resolved)

A fourth review round confirmed N2, N3 and N4, accepted N5, re-raised N1, and
found one new item. Three findings needed code; all three are the same shape
as N3 itself — a caller learning "it worked" when nothing was sent.

### N1, re-raised on a stale copy — not changed again

The round re-stated N1 against the same pre-fix text, and the code it quoted
does not exist at `5af671c`: the `insertOnConflictUpdate` rebuilding the row
from the Dart-side read was replaced by a targeted `UPDATE ... WHERE
syncStatus = cancelling` in `8516511`. The freshness anchor the round used —
`reauth_resolution.dart` carrying the N2 text — only proves a copy at or
after `71ee9f0`, which is precisely the commit *before* the N1 fix, so that
anchor cannot distinguish the two states. The distinguishing anchor is
`LocalSongTombstoneConflictException` in `song_catalog_store.dart`: present
only from `8516511`.

Two points from the re-statement are worth keeping regardless of the stale
read, because they are correct and are now recorded here rather than left to
be rediscovered. First, reading `_resolveCancelledSongCreate` on its own does
make the read look untransacted — it is the *public* `resolveCancelledSongCreate`
that opens the transaction, and the private method is only ever called from
inside it. Second, the observation that the song store has no per-context
write queue, only `_guarded`, is exactly right, and it is why the fix had to
put the transaction on `saveSongMutation` rather than rely on serialisation
that does not exist on that side.

### The in-flight wait was not a guarantee

`retryMutation` resets the row, then waits out any in-flight run before
calling `syncPendingMutations`, so that the run it triggers snapshots its
candidates *after* the reset. A comment claimed this also meant retryMutation
could never reach the coalescing branch. It did not: awaiting the run this
method happened to observe says nothing about a run another trigger (a
concurrent write's `_scheduleSync`) installs while it is suspended on that
await. Coalescing onto that run is wrong twice over — it snapshotted its own
candidates before the reset too, so it cannot resend the record either, and
it carries no observer, so the retry's only failure signal is dropped and it
returns as if it had worked.

Closed by re-checking in a loop and proceeding only from a
synchronously-observed empty slot. The exit is not "the slot looked empty at
some point": there is no `await` between reading `null` and
`syncPendingMutations` reading `_inFlight` and installing its own run, and
this is a single-threaded isolate, so nothing can interleave between the two.
The overstated comment is corrected, not restated.

### An abandoned candidate is a failure the caller must hear about

`_run` breaks out of its candidate loop on the first `connectivityFailure`.
Every remaining candidate is then abandoned — never sent, and not otherwise
touched by the pass. The observer only fired for the record that actually
failed, so an explicit retry of any record *after* the break point returned
normally while never reaching the network. With no network — the single most
common reason to press retry — the first candidate breaks the loop and every
other one lands in this case, so this was the likely path, not the exotic
one.

Closed by reporting the same failure to the observer for each abandoned
candidate. That is literally true of them: the pass ended, on connectivity,
without concluding them. One skip stays deliberately unreported and the
typedef now says so — `sendingRevision == null`, where the row was
concurrently edited (it is `pending` with newer content the next ordinary
sync sends) or vanished entirely (D4). Neither is a failed attempt, and in
both the intent the caller cares about is already queued or already gone.

### `keepMine`'s failure write, gated for consistency rather than for a bug

`SongMutationSyncController.keepMine` gated its success write on the pre-send
`record.localRevision` and left its failure write ungated — the same
asymmetry the Failure-Status Write Gating follow-up closed everywhere else,
with no reason stated for the difference. It is now gated on the same value.

Stated plainly rather than overclaimed: **no application path can reach the
burial today.** `keepMine`'s only caller is the conflict row's "keep mine"
action, so the row is `conflict`, and `SongLibraryService.updateSong` and
`deleteSong` both refuse a `conflict` row outright with
`SongConflictResolutionRequiredException` — the user cannot produce the
concurrent edit that would be buried. The change is consistency and defense
in depth: the invariant would otherwise rest on a guard two layers up in a
different file, and `keepMine`'s own doc records that it deliberately sits
outside the context lease and can interleave with other song writes. Gating
costs nothing when the revision has not moved — the write applies exactly as
it always did.

### Validation (fourth round)

Each of the three fixes was reverted individually and its test re-run, so
none passes for another's reason.

- `apps/lyron_app/test/offline/adversarial/planning_retry_mutation_failure_observer_test.dart`
  — two new tests. The abandoned-candidate case seeds two pending plans and
  retries the second one against an always-failing remote, asserting both
  that the retry throws and that the retried aggregate was genuinely never
  attempted, so it cannot pass vacuously; watched failing with `emitted
  <null>`. The coalescing case starts a gated background run, registers a
  listener that installs a second, observer-less run the moment the first
  completes — landing exactly in the window the single wait leaves open —
  and confirms the retry still throws; watched failing with `emitted
  <null>`.
- `apps/lyron_app/test/offline/adversarial/song_keep_mine_failure_gating_test.dart`
  — `keepMine`'s remote call gated, a local write landing on the same song
  while it is held, and the row confirmed still `pendingUpdate` with the
  newer content afterwards rather than stamped `conflict` (which
  `readPendingSongs` excludes). Written through the store directly, because
  the service layer refuses to edit a `conflict` row; the test header says
  so, and says the suite is a store-level contract test rather than a
  reproduction of a user-reachable defect. Watched failing with `conflict`.

## Fifth Review Round: Recorded Asymmetries (no code change)

The fifth round re-verified every fourth-round fix at a pinned commit rather
than a branch ref, confirmed each, and raised no blocker. It also withdrew
the re-raised N1 on its own analysis: the `created: true` write's `WHERE
syncStatus = cancelling` predicate does the same work a revision predicate
would, because every writer that could reach a `cancelling` row between the
read and the write is either refused
(`LocalSongTombstoneConflictException`) or moves the row off `cancelling`,
in which case this UPDATE matches nothing and reports "did not apply". Two
concurrent `resolveCancelledSongCreate` calls resolve the same way: the
second no-ops.

Four remaining observations were all asymmetries between a hardened path and
its sibling. None was changed; all four are now stated at the code, because
each is currently correct for a reason that lives somewhere else and would
otherwise read as an oversight.

- **`SongMutationSyncController._runSync`'s connectivity `break` reports no
  abandoned candidates**, where planning's now does. It needs no observer,
  and the reason is a property of the callers rather than of the loop:
  `syncPendingSongs` has exactly one caller, a bulk "sync now" trigger that
  claims nothing about any individual song, and there is no song
  counterpart to `retryMutation` — the unified sync UI's per-record retry
  action is planning-only, and `keepMine`, the one user-initiated song
  operation with a remote call, runs that call itself and rethrows instead
  of going through this loop. The comment records what must change if a
  per-song retry is ever added.
- **`keepMine` discards `_applySuccessfulSync`'s `bool`** where `_runSync`
  pairs it with `if (!applied && isCreate) resolveCancelledSongCreate(...)`.
  That follow-up exists solely to resolve a D2 tombstone, and no tombstone
  can form under `keepMine`: only `deleteSong`'s `sending` branch writes
  one, `keepMine` never marks the row `sending`, and `deleteSong` refuses a
  `conflict` row. `false` here can only mean an ordinary local write raced
  the overwrite, which needs no follow-up — that row is already `pending`
  with the newer content. The mirroring call would be dead code, not
  symmetry.
- **`SongLibraryService.deleteSong` has no `cancelling` branch.** Such a row
  falls through to the ordinary delete and the store refuses it (N1) rather
  than burying the tombstone under a `pendingDelete` that
  `resolveCancelledSongCreate` would then no-op on. Unreachable today —
  `cancelling` is excluded from every local-first read, so no surface can
  offer the delete — and left to fail loudly rather than given a quiet early
  return: a silent no-op would look identical to success from the caller's
  side, so if a future change makes this reachable, the rejection is what
  surfaces it.
- **`retryMutation`'s re-check loop can in principle be starved** by an
  unbroken stream of background triggers. Left as is. It is not a spin —
  every iteration awaits a real run's future — and the triggers are
  event-driven rather than timed, so starving it needs writes produced
  faster than a full sync pass completes, indefinitely. A bound would have
  to choose between abandoning the retry silently (the exact failure this
  whole thread of findings is about) and coalescing onto a run that cannot
  resend the record anyway.

No test accompanies this round: nothing behavioural changed, the diff is
purely additive comments, and a test asserting an unreachable path is
unreachable would pin the reasoning in the wrong place.

## Validation

Watched failing before the fix, against the real `DriftPlanningMutationStore`
(not a hand-rolled fake, since the fix lives inside the storage boundary): a
sync gated on a `Completer`, with a `recordPlanEdit` applied to the same
aggregate while the gate is held, resulted in the mutation being read back as
`null` — deleted outright by the unconditional `clearMutation` — after the
gate released and the sync completed.

- `apps/lyron_app/test/offline/adversarial/planning_sync_snapshot_identity_test.dart`
  — the gated-remote-call race described above (now passes: the row survives,
  pending, with the newer content, and a second sync sends it) and the
  unchanged-case regression check (no concurrent edit still accepts and
  clears exactly as before).
- `apps/lyron_app/test/offline/planning/planning_mutation_store_test.dart`
  (`PlanningMutationStore.localRevision` group) — the revision advances by
  exactly one on every local write path, including the fold this ADR's
  Context section names and a status write; a matching `expectedRevision`
  applies and reports the new revision, a stale one reports `null`/`false`
  and leaves the row untouched.
- `apps/lyron_app/test/offline/planning/planning_mutation_store_test.dart`
  (2026-08-06, M2/M3 follow-up above) — two concurrent, unguarded
  `saveSyncAttemptResult` calls against the same freshly created row do not
  lose an increment to a stale Dart-side read: watched failing pre-fix at
  revision 2, passing at revision 3. A second test writes a `conflict`
  status carrying an error, then an unrelated `accepted` status with no
  error argument, and confirms the stored `errorCode`/`errorMessage` are
  `null` afterward — matching the `clearErrorCode`/`clearErrorMessage`
  semantics the fold paths already use.
- `apps/lyron_app/test/offline/adversarial/planning_migration_test.dart` — a
  genuine pre-migration (schemaVersion 5) database, built by hand against the
  exact schema Drift generated before this column existed, gains
  `localRevision` on open with a sane starting value and keeps its pending
  row intact.

Song/catalog half (D2 (song/catalog)), watched failing the same way, against
the real `DriftSongCatalogStore`/`DriftSongMutationStore`: a sync gated on a
`Completer`, with a further local edit to the same song applied while the
gate is held, resulted in the mutation being read back as `null` after the
gate released — `reconcileSyncedSong` had deleted it outright.

- `apps/lyron_app/test/offline/adversarial/song_sync_snapshot_identity_test.dart`
  — the gated-remote-call race for `reconcileSyncedSong` (now passes: the row
  survives, `pendingCreate`, with the newer content, and a second sync sends
  it) and the unchanged-case regression check (no concurrent edit still
  reconciles and clears exactly as before).
- `apps/lyron_app/test/offline/song_catalog/song_catalog_store_test.dart`
  (`SongCatalogStore.localRevision` group) — the revision advances by
  exactly one on every local write path through `saveSongMutation`,
  including a fold onto a still-pending row and the status write
  `DriftSongMutationStore.saveSyncAttemptResult` makes; a `reconcileSyncedSong`
  call whose `expectedRevision` still matches applies and returns `true`, a
  stale one returns `false` and leaves both the mutation row and the
  snapshot tables untouched (proving the skip covers the snapshot upsert,
  not only the delete).
- `apps/lyron_app/test/offline/adversarial/song_catalog_migration_test.dart`
  — a genuine pre-migration (schemaVersion 2) database, built by hand via raw
  `sqlite3` against the exact `CREATE TABLE` text Drift generated before
  `localRevision` existed (not through `SongCatalogDatabase`, which would
  build the current schema directly via `onCreate` and never exercise
  `onUpgrade`), gains the column on open with a sane starting value (1) and
  keeps its pending row intact.

Fold-status follow-up, watched failing against the current fold logic before
the fix (`a98c496`), fixed by it (`8f45988`):

- `apps/lyron_app/test/offline/planning/planning_mutation_store_test.dart`
  (`PlanningMutationStore content folds reset status (ADR-030 follow-up)`
  group) — each of the four fold paths (`recordPlanEdit` onto an
  accepted-but-uncleared `planCreate`, `recordSessionRename` onto an
  accepted-but-uncleared `sessionCreate`, and both reorder-trim folds against
  an accepted-but-uncleared `session_order`/`session_item_order` row) resets
  `syncStatus` to `pending` and carries the new content; a fifth test proves
  a stale `errorCode`/`errorMessage` left by a prior failed attempt does not
  survive a content fold either.
- `apps/lyron_app/test/offline/adversarial/planning_sync_snapshot_identity_test.dart`
  — a controller-level test: a `recordPlanEdit` folded onto an
  accepted-but-uncleared `planCreate` is confirmed actually sent on the next
  sync (`remote.syncedDescriptions` carries the edited content), proving the
  durable-marker shortcut in `PlanningMutationSyncController._run` no longer
  skips it.

In-flight create cancellation (`docs/specs/2026-08-06-in-flight-create-cancellation.md`),
watched failing before each fix, against the real Drift stores throughout (never a
hand-rolled fake, for the same reason as the suites above):

- `apps/lyron_app/test/offline/adversarial/planning_in_flight_create_cancellation_test.dart`
  — session and session-item variants of: deleting a `sending` create survives as a
  `cancelling` tombstone and, once the gated remote call is released with the create
  **succeeding**, converts to a real pending delete that a following sync actually sends
  (watched failing pre-fix with the row lost entirely — expected a pending delete, got
  `null`); the same setup with the create **failing** instead resolves the tombstone
  locally with no delete ever sent; a no-regression check that deleting a pending create
  with no sync in flight still physically collapses, with no tombstone and no backend
  call (ADR-028 D10 unchanged); the accepted-but-uncleared window converts straight to a
  real pending delete with no tombstone, and a following sync sends it; a session's
  pending item and item-order mutations are dropped under both the `sending`-tombstone
  and the accepted-window branches; and crash recovery — a record left `sending` is
  treated as pending on a fresh pass and resent.
- `apps/lyron_app/test/offline/adversarial/song_in_flight_create_cancellation_test.dart`
  — the song/catalog mirror: deleting a `pendingCreate` song while its create is in
  flight survives as a `cancelling` tombstone and converts to a real `pendingDelete` once
  the create succeeds; the create-fails case resolves the tombstone locally with no
  delete sent; a no-regression check that deleting a `pendingCreate` song with no sync in
  flight still collapses exactly as before; and crash recovery for a `sending` song row.
  Song has no accepted-but-uncleared case to cover (see the ADR text above).
- `apps/lyron_app/test/offline/adversarial/planning_vanished_record_sync_test.dart` and
  `apps/lyron_app/test/offline/adversarial/song_vanished_record_sync_test.dart` — D4:
  several pending records/songs queued, the first one's remote call gated, the row
  deleted directly through the store mid-flight (simulating the collapse), then the gate
  released. Watched failing pre-fix with exactly the predicted `StateError` (`Bad state:
  Planning mutation record not found: plan-1` /
  `Bad state: Song mutation record not found: song-1`) escaping the sync loop; passing
  after the fix, with the records/songs queued behind the vanished one still synced.
- `apps/lyron_app/test/offline/planning/planning_mutation_store_test.dart` and
  `apps/lyron_app/test/offline/song_catalog/song_catalog_store_test.dart` — store-level
  D4 coverage: a `saveSyncAttemptResult`/`retryMutation` call against a row that does not
  exist returns `null`/`false` rather than throwing, and the existing-record path behaves
  exactly as before the signature change.
- `apps/lyron_app/test/application/song_library/song_library_service_test.dart` — pins
  the deliberate D4 scope boundary: `updateSong`/`deleteSong` against a song absent from
  local storage entirely still throw `StateError`, so a future change does not silently
  widen D4 to cover these single-record, user-initiated calls.

## Stranded Tombstone Follow-Up (2026-10-21, S5b)

**Status:** Accepted (2026-10-22, S5b design gate); implemented by S5b PR 2
(#99, `46c5bbe`).
**Spec:** `docs/specs/2026-10-21-planning-mutation-gaps.md` (MG6, MG7).

The in-flight create cancellation follow-up above resolves a `cancelling`
tombstone only in the run that sent its create. If that run never reaches
`resolveCancelledCreate` / `resolveCancelledSongCreate` (an app kill, an
exception from the accept-marker write, an `Error`), nothing revisits the
row (the deferred entry `2026-09-30-stranded-create-tombstones.md`, resolved and removed by S5b PR 2).

- **Every run starts by converting its context's `cancelling` rows into
  pending deletes.** Under the per-context single-flight no call of that
  context is in flight when a run starts, so every `cancelling` row it sees
  is stale. Option (b), resending the create, is rejected: today's create
  RPCs are not idempotent.
- **Planning bases are the values the client's own create produces:** plan
  `(1, 1)`, session 1, and for a session item `b + 1`, where `b` is the create
  row's session base (`create_song_session_item` moves the session `b → b + 1`
  under OCC, and `delete_session_item` checks the session version before it
  looks for the item). A delete with these bases succeeds only if the object
  exists, which means the client's create committed, and nobody wrote to it
  since; so no foreign write is absorbed (I3 of the plan-delete spec).
- **A converted planning row is marked tombstone-origin**
  (`CachedPlanningMutations.resolvesCancelledCreate`, planning schema 9). A
  `*_not_found` answer closes it and purges its orphaned child rows, because
  the create never committed. A user-recorded delete keeps the visible
  `failedRemoteDelete`. A conflict stays visible and Keep mine resolves it; a
  connectivity failure keeps the delete pending.
  The close purges the child rows first, then clears the row gated on the
  `sending` revision (ADR-030 D2/D3); if the purge failed, the row is reset
  to `pending` rather than cleared, so the delete is never lost without a
  visible state.
- **Song tombstones become `pendingDelete` with version 1** (`create_song`
  inserts version 1). No marker is needed: a `remoteDeleted` answer to a
  `pendingDelete` already deletes the local row.
- The conversion rewrites one row as one row: it joins the per-context write
  queue and is never budget-admitted (ADR-028 D3/D9).
- **The conversion is best-effort.** `PlanningMutationSyncController._run`
  and `SongMutationSyncController._runSync` wrap the conversion in
  `try { … } on Exception { }` (an `Error` still propagates). A failed
  conversion leaves the rows `cancelling` and the next run retries it. It
  never stops the run: the conversion has no recovery boundary, and an
  exception escaping `_run` would reach `PlanningWriteService` through the
  scheduler (try/finally, no catch), so an unrelated new write would report
  failure; on the song side the outbox would stop.
