# Testing Strategy

## Principles

1. TDD is mandatory for behavior changes and new implementation work.
2. The repository must describe the intended test pyramid and quality gates.
3. All tests must be green before merge.
4. Critical offline, authorization, and sync behavior must be covered explicitly.
5. Song-reader slices must cover the supported ChordPro subset and recoverable parser warnings explicitly.

## Test Layers

### Unit Tests

Cover:

- Domain invariants
- Capability mapping behavior in pure application logic
- Sync orchestration decisions
- Authenticated catalog snapshot selection and refresh-state mapping
- ChordPro parsing and metadata mapping rules
- Song repository boundary behavior and backend summary/source mapping
- Song CRUD orchestration behavior, including authorization-failure handling, OCC conflict branching, slug reconciliation, and `pending_delete` filtering
- Song CRUD remote-delete convergence behavior, including persisted remote-deletion classification, same-id recreate routing, and delete-sourced accepted convergence
- Song CRUD offline-discard behavior (LF-7): `discardMine` never calls the backend before touching local storage; a pending create or a remote-deleted conflict deletes the local song, any other state (pending update, pending delete, conflict) clears the mutation so the read falls back to the cached catalog snapshot, discard never writes `SongSyncStatus.conflict`, and a best-effort post-discard catalog refresh that throws does not undo the already-completed discard. The acceptance boundary is the durable local clear/delete, with no compensating remote write and no requirement that refresh succeed
- Song sync/discard ownership regression coverage: ownership is keyed by both user and organization; sync and discard are mutually exclusive only within that context; discard during owned sync immediately returns typed `SongDiscardResult.syncInProgress`, performs no local read/change/refresh, and another organization can still proceed; the discard lease is acquired before the record snapshot and held through best-effort refresh; concurrent sync calls coalesce both during an active sync and while queued behind discard, wait for lease release before reading pending work, and never send the discarded mutation
- Unified **Discard All** ownership coverage: it acquires the song-context lease before invoking either domain; same-context sync yields typed `UnifiedDiscardResult.syncInProgress` and neither song nor planning discard starts; an admitted operation releases its lease even after failure. Tests must assert atomic admission rejection without claiming rollback or a transaction across song and planning stores
- Planning repository boundary behavior, including plan ordering, plan-detail mapping, and slug resolution (LF-9): `getPlanSummaryBySlug`/`getPlanDetailBySlug` read the actionable mutation set exactly once per call, resolve the slug against pending `planCreate` mutations before falling back to the store's indexed slug lookup so a plan created offline (whose slug exists only in its pending mutation) stays findable, and never fall back to a full plan listing. This path currently has no live caller, so the coverage establishes repository-interface correctness rather than a measured performance win
- Planning write orchestration behavior, including optimistic-concurrency base-version capture, provisional slug allocation, retryable failed mutations, empty-session delete enforcement, and session/session-item collection-edit compaction
- Planning sync-correctness regression coverage: exactly-once accepted-marker (already-accepted mutation reconciled/cleared, not re-sent), single-flight coalescing of concurrent `syncPendingMutations`, one batch refresh for N mutations (and zero refresh when none accepted), offline discard/retry of stuck mutations, actionable-merge keeping failed/conflict planEdits visible without blanking unset fields, `PlanningMutationReconciler` characterization tests across all mutation kinds, and an explicit user-initiated retry (LF-7) that surfaces a connectivity failure to the caller when the backend is unreachable instead of returning as if the retry had run, while background `syncPendingMutations` keeps swallowing connectivity failures as routine
- Slug-routing boundary behavior for route resolution, including explicit not-found surfaces for missing song, plan, and session slugs
- Slug-routing boundary behavior for scoped reader song resolution within a session, including the assumption that a song appears at most once per session
- Slug-routing boundary behavior for route generation, including canonical slug URLs and no id-based fallback when the canonical song slug is unavailable at the presentation edge
- Parser diagnostics and warning policy for the supported ChordPro subset
- Observability foundation (ADR-036): zone-based span propagation, the PII scrub policy, `traceparent` injection, `initObservability`/`runBootstrapGuarded`, and the instrumented catalog refresh, as listed in `docs/specs/2026-08-28-observability-foundation.md` ("Testing strategy"). **Tests that initialise the Sentry SDK must be offline:** the SDK swaps `NoOpTransport` for a real `HttpTransport` as soon as a DSN is set, so such tests install a recording `options.transport` and a global `HttpOverrides` guard that fails on any HTTP attempt. **Tests that wait for a Sentry transaction/event to be delivered must wait on a condition** (poll with real timers under a deadline, like `pumpUntil` in `sentry_observability_test.dart`, or a `Completer` fired from `beforeSendTransaction`), never a fixed number of event-loop hops: the latter flaked in CI (`report_uncaught_zone_error_sentry_test.dart`, `sentry_observability_test.dart` and the catalog instrumentation test all follow this; a negative assertion such as `isEmpty` cannot wait on a condition and keeps a real delay of at least 100 ms instead). The PII scrub also has a committed seeded property fuzzer (`sentry_pii_scrub_fuzz_test.dart`: a planted secret (URL userinfo/query/fragment, JWT, `sb_secret_`, credential key/value text in snake_case, camelCase, `_`-prefixed, quoted and spaced forms) never survives, benign text is unchanged, idempotent, never throws; opt-in `--dart-define=SCRUB_FUZZ_CASES=2000000` for a local sweep).

Current foundation baseline:

- capability code stability tests in Flutter
- offline policy tests in Flutter

Unified sync coverage includes:

- `UnifiedSyncOverview` aggregator unit tests for header status precedence (red wins over yellow wins over green), mapping to the domain reasons (`UnifiedSyncReasonCode`; names as in `docs/domain/domain-vocabulary.md`: `pending_local`, `sync_failed`, `conflict`, `authorization_denied`, `dependency_blocked`, `remote_missing`, plus unknown), including that a rejected plan delete (`failedRemoteDelete`) and an error code `remoteMissing` are one `remote_missing` reason with conflict severity, and plan-level grouping including failed plan creates, orphan session-item fallback rows, and the `planTitles` → mutation name → slug → origin snapshot title precedence chain.
- `UnifiedManualSyncController` unit tests for in-order song-sync → catalog-refresh → planning-sync → planning-refresh execution, single-flight semantics with a coalesced queued rerun, and step-isolated failure reporting via `UnifiedManualSyncRunResult`.
- Song-only, planning-only, and mixed-queue unified sync tests for the manual command.
- `OnlineTransitionDetector` unit tests for catalog and planning offline-to-online transitions, including `triggerWhenClean=false` suppression when no unsynced work exists.
- `ForegroundSyncListener` unit test for resume-only firing.
- Header sync control widget tests for green/yellow/red label and color, and popup widget tests for empty state, song row + plan conflict row rendering, `Sync now` button, and the specific reason chip of each domain reason (`conflict`, `authorization_denied`, `dependency_blocked`, `remote_missing`, `sync_failed`, `pending_local`, unknown). The domain names are internal vocabulary; the chip shows a phrase for each.
- Popup recovery widget tests for the typed sync/discard contention path: per-row discard and **Discard All** show the dedicated “Sync is in progress. Try again after it finishes.” guidance, leave the expected path out of generic exception/failure messaging, and preserve both domains unchanged when Discard All admission is rejected.
- Sign-out warning decided by `SignOutCommand` from the signing-out user's user-wide pending count (unit tests for zero, nonzero, unknown, cancel, superseded, a second run, a failing sequence and a throwing confirmation, which gives `failed`, not `cancelled`), not from the active context.
- Reason chip phrases (S6a, `docs/specs/2026-10-12-sync-and-account-feedback.md`; group `reason chip copy (S6a)` in `unified_sync_status_popup_test.dart`):
  - each of the seven reasons renders its literal phrase, written as a literal in the test and not read from the constant, so a copy regression is visible;
  - no chip matches `^[a-z]+(_[a-z]+)+$` and none is a bare `unknown` or `conflict`;
  - a plan row built by `computeUnifiedSyncOverview` from a `planDelete` record with `failedRemoteDelete` shows the remote-missing phrase (`unified_sync_overview_test.dart` pins the underlying mapping);
  - at a 412 px viewport the longest chips raise no overflow. The test scales text by 0.55 because the test font is about twice as wide as a real glyph. It is a width model, not a device measurement; the 360 px case is recorded in `docs/deferred/2026-10-12-sync-popup-narrow-layout.md`.
- Sign-out feedback (S6a, FB6 and FB7; `sign_out_flow_test.dart` groups `feedback per outcome (FB7)` and `signOutFeedbackMessage (FB7)`, plus the song list and Account screen tests): an import running gives `blockedByImport` and its snackbar before the command runs; a failing sequence and a superseded sign-out each show their message; the user's own Cancel and a barrier dismiss, a completed sign-out, a second tap and an unmounted context show nothing; the message still shows when the screen was replaced while the sequence ran (the messenger is captured before the first `await`); the song list menu no longer returns silently. Under the real router (`sign_out_dialog_lost_test.dart`, SF9, FB16), a user switch or a null session while the discard dialog is open tears the dialog down: the user sees `signOutFailedMessage`, the command lock is free and the next Sign out asks again, and a dialog the user answered is never reported lost (`showUnsyncedSignOutDialog` unit tests in `sign_out_flow_test.dart` pin the same ordering: an answered dialog is never reported, settled or torn down mid-transition).
- Delete account failure (S6a, FB9 and FB10; `account_screen_test.dart` and the `deleteAccount failing` group of `app_auth_controller_sign_out_test.dart`): a throwing `deleteAccount()` shows the failure snackbar, resets the spinner and leaves the tile usable; a non-connectivity error is reported once with a static context and a connectivity error is not reported but still shows the message; the user's own Cancel and a barrier dismiss show nothing and delete nothing; a user switch while the confirmation is open deletes nothing and says so; at the controller, a failing RPC rethrows, leaves the same user `signedIn`, emits no `signedOut` and resets the signing-out mode. A session lost during the call is deliberately not pinned (`docs/deferred/2026-10-12-delete-account-session-loss-purge.md`).
- UI language guard (S6a, FB14 and FB15): `test/shared/app_strings_language_test.dart` reads `lib/src/shared/app_strings.dart` and fails on any of `[áéíóöőúüűÁÉÍÓÖŐÚÜŰ]`; it covers `AppStrings` only, not song data (`asset_song_repository.dart` titles, the accent map in `song_catalog_store.dart`). The two deletion-confirmation dialogs (different-user reauth, membership-revocation purge) render the exact English strings for a known count, a count of one and an unknown count, with English button labels.
- Refresh-failure preservation test confirming a failed catalog refresh keeps the header green and surfaces `stale` freshness without changing the primary header color.
- `UnifiedRowRecoveryController` unit tests driving the controller directly through its provider, with no widget in the picture: `keepMine` and `discardMine` complete their mutation and their `songMutationEntriesProvider`/`songLibraryListProvider` invalidations even when the caller that started them is gone, and `applyToGroup` performs all of its post-work — the `planningDataRevisionProvider` bump (asserted explicitly, since it is the only thing that reaches the three planning slug/detail *family* providers, which are never invalidated directly) plus the `planningMutationEntriesProvider`/`planningPlanListProvider` invalidations. These fail against the prior `context.mounted`-guarded popup code.

Active local-first regression coverage includes:

- Song session-expiry cache policy regression coverage for active catalog context clearing, cached read blocking, persisted cache row retention, and re-sign-in restoration.
- Provider/local-store accepted-write fallback regression coverage for planning mutations when remote refresh fails.
- Song pending mutation persistence across Drift reopen for pending create, pending update, pending delete, and overlay replay behavior.

Reauth prompt and different-user resolution coverage (ADR-029) includes:

- `PendingLocalWorkCounter` and Drift-reader unit tests: the two required user-wide integer readers sum all actionable planning statuses and every unsynced/conflict song status across organizations for the prior user, exclude synced and other-user rows, and propagate either reader's failure rather than silently counting it as zero, since an undercount would understate what a user-wide wipe destroys.
- `ReauthPromptController` unit tests: `requestConfirmation` publishes a prompt with a stable request id, prior email, and known or `null` pending count; current-token answers produce typed confirmed/cancelled results; obsolete-token answers cannot complete a newer request; and synchronous `supersedePending` clears the prompt and completes the displaced future with the typed superseded result.
- `ReauthPromptHost` widget tests: renders its child unchanged with no prompt pending; `listenManual(..., fireImmediately: true)` captures a prompt already current at host attachment and post-frame delivery presents it exactly once across rebuilds; current dialogs answer by request id; obsolete dialog completion cannot answer a newer request; and cancel or barrier dismissal remains non-confirming.
- `resolveReauth` unit tests cover the user-visible outcomes plus typed `ReauthSuperseded` as a pure, UI-agnostic coordinator. They pin that a superseded prompt or failed side-effect currentness report invokes no destructive or cancel callback and never claims an effect that did not occur; a `null` pending count is never treated as zero; and `wipePriorAndProceed` is never called before a current confirmation resolves true.
- `showReauthDifferentUserDialog` widget tests for confirm, cancel, and barrier-dismissal-returns-`false`, the known-count message, and the unknown-count message shown when `pendingCount` is `null` (cancel still returns `false` in the unknown case).
- `identity_persistence_wiring_test.dart` covers the live `signedIn` edge: same-user flush; user-wide work in the active or another retained organization preventing silent cleanup; confirmed different-user cleanup; and cancel preserving the prior user's offline-authenticated state. Supersession regressions require every notification to synchronously claim its generation and supersede the old prompt before queueing, require currentness to include generation plus live signed-in `userId`/`email`, and prove that stale work cannot delete song/planning data, sign out the backend session, clear identity, or write identity after user-controlled waits.
- The ordering-hazard regression test: the prior identity's read is the first call the resolution's store call log records on the `signedIn` edge, and that read is proven to have actually driven a real different-user wipe rather than merely having happened before some unrelated write — this fails if `lastKnownIdentityPersistenceProvider`'s prior overwrite-first behavior ever regresses.
- The uncertain-count hazard regression test: a pending-work count that fails to read takes the confirm path, never the wipe path.
- `AppAuthController.cancelReauthToPriorSession` unit tests: it returns `sessionExpired` carrying the *prior* user's session (not `signedOut`, not the cancelled new user), and it converges on that same state even when the auth stream also emits `null` as a side effect of the sign-out call, so the outcome does not depend on which of the two arrives first.

PR #64 human-review remediation on the same destructive path (2026-08-06), after the coverage above already existed:

- `app_auth_controller_test.dart` — Finding 2: when the backend `signOut()` call inside `cancelReauthToPriorSession` throws, the state still converges to `sessionExpired` carrying the prior user's session (not left `signedIn` as the would-be new user) and the failure is reported via `FlutterError.reportError`, exactly as the success path already required; a companion test proves a later, unrelated `null` session event after that failure is a true no-op — no listener notification fires — rather than misapplying the lingering pending-cancel record. Both fail against the pre-fix code, where the uncaught `signOut()` error stopped the convergence block below it from ever running.
- `identity_persistence_wiring_test.dart` — Finding 1: a wipe whose song deletion throws (via a `SongCatalogStore` decorator that forwards every call except a scriptable-failure `deleteCatalogsForUser`) falls back to `cancelToPriorUserFor` instead of stranding the prior user's data while presenting as the new user: state converges to `sessionExpired` carrying the prior session, the identity store is confirmed still naming the prior user (not cleared, not overwritten), and the failure is reported via `FlutterError.reportError`. Finding 3: a resolution superseded before its pending-count read can resolve (blocked on a `Completer`, released after a newer `signedIn` edge supersedes it) is confirmed to log a `kDebugMode` trace containing "superseded" — proving `resolveReauth`'s returned outcome now has a real, observable effect at its call site instead of being discarded. Both fail against the pre-fix code.

### Adversarial Offline/Sync Validation

The local-first-validation slice (`docs/specs/2026-06-29-local-first-validation.md`,
`docs/plans/2026-06-29-local-first-validation.md`) added a dedicated adversarial suite under
`apps/lyron_app/test/offline/adversarial/` plus two skip-gated integration suites, targeting
the correctness/robustness findings in `docs/architecture/repository-review-2026-06-22.md`
(`LF-1` through `LF-8`, `LF-T4`, `LF-T6`, `LF-T7`). Each suite proves or characterizes a
specific finding:

- `planning_fault_injection_test.dart` — `LF-1` (crash between backend acceptance and local
  clear does not re-send an already-accepted mutation) and `LF-2` (a partial-RPC-success
  batch followed by a failed refresh still reconciles correctly on the next run). Both were
  already shipped by ADR-019 and are validated, not newly fixed, by this suite.
- `song_single_flight_test.dart` — `LF-3` for the song sync path. Added a single-flight guard
  to `SongMutationSyncController.syncPendingSongs` (mirroring the existing planning guard from
  ADR-019) so concurrent sync triggers coalesce into one in-flight run instead of double-sending.
- `planning_merge_visibility_test.dart` — `LF-4` (a conflicted edit stays visible in the merged
  read instead of silently reverting) and `LF-5` (a partial edit preserves untouched fields
  instead of blanking them), both validating existing ADR-019 behavior; and `LF-6` (the merge
  now dedups a duplicate offline song-add by `songId`, a fix, not just a validation).
- `planning_reconcile_nullfield_test.dart` — `LF-8`. The reconciler now throws a typed
  `ReconcileFieldError` for a null required-on-create field instead of silently coercing it to
  `''`/`0`, replacing the prior silent-corruption path with an explicit, testable failure.
- `planning_migration_test.dart` — `LF-T7` (planning half): a pending planning mutation
  survives a Drift database close/reopen. Validates existing behavior. Also covers `D1`
  (`docs/specs/2026-08-05-sync-snapshot-identity.md`, ADR-030): a genuine pre-migration
  (schemaVersion 5) database, built by hand via raw sqlite3 against the exact `CREATE TABLE`
  text Drift generated before `localRevision` existed (not through `PlanningLocalDatabase`,
  which would build the current schema directly via `onCreate` and never exercise
  `onUpgrade`), gains the column on open with a sane starting value (1) and keeps its
  pending row intact; a further local write against the migrated row bumps it, proving the
  column is usable, not just present.
- `planning_sync_snapshot_identity_test.dart` — the PR #64 re-review finding this spec
  closes (ADR-030, D1-D3): `PlanningMutationSyncController._run` sends a pending mutation's
  snapshot and awaits the backend outside the per-context write queue; a local edit landing
  on the same aggregate during that wait must survive. Drives the real
  `DriftPlanningMutationStore` (not a hand-rolled fake, since the fix lives inside the
  storage boundary a fake could too easily paper over) with the remote call gated on a
  `Completer`: an edit applied while the gate is held is confirmed present, and the mutation
  is confirmed still `pending` with the newer content after the gate releases and the sync
  completes — watched failing before the fix, when `saveSyncAttemptResult`/`clearMutation`
  wrote unconditionally, the mutation was found deleted outright, the edit destroyed with no
  trace. A second sync is confirmed to send the newer content. A companion test pins that the
  unchanged (no concurrent edit) case still accepts-then-clears exactly as before.
  `planning_mutation_store_test.dart`'s `PlanningMutationStore.localRevision` group covers
  the store contract directly: the revision advances by exactly one on every local write
  path, including a fold (`planEdit` onto a still-pending `planCreate`, the exact fold the
  spec's problem statement names) and a status write; a `saveSyncAttemptResult`/
  `clearMutation` call whose `expectedRevision` still matches the row applies and reports the
  new revision, while a stale one reports `null`/`false` and leaves the row untouched (D3: a
  stale conclusion is not an error, so this is never a thrown exception).
- `song_sync_snapshot_identity_test.dart` — the song/catalog half of the same finding (ADR-030,
  D2 (song/catalog)/D3): `SongMutationSyncController._runSync` sends a pending song's snapshot
  and awaits the backend; a local edit landing on the same song during that wait must survive.
  Drives the real `DriftSongCatalogStore`/`DriftSongMutationStore` (not a fake, for the same
  reason as the planning suite) with the remote call gated on a `Completer`: the edited song is
  confirmed still `pendingCreate` with the newer content after the gate releases, and a second
  sync is confirmed to resend it — watched failing before the fix, when `reconcileSyncedSong`
  wrote unconditionally, the mutation was found deleted outright. A companion test pins that the
  unchanged (no concurrent edit) case still reconciles-then-clears exactly as before.
  `song_catalog_store_test.dart`'s `SongCatalogStore.localRevision` group covers the store
  contract directly: the revision advances by exactly one on every local write through the
  single `saveSongMutation` path (a fold onto a still-pending row, and the status write
  `DriftSongMutationStore.saveSyncAttemptResult` makes through it); a `reconcileSyncedSong` call
  whose `expectedRevision` still matches applies and returns `true`, while a stale one returns
  `false` and leaves both the mutation row and the snapshot tables untouched — proving the skip
  covers the summary/source upsert too, not only the mutation-row delete.
- `planning_mutation_store_test.dart`'s `PlanningMutationStore content folds reset status
  (ADR-030 follow-up)` group and `planning_sync_snapshot_identity_test.dart`'s controller-level
  companion test — the fold-status defect ADR-030 flagged as a known follow-up and then closed
  (`a98c496`/`8f45988`): a fold that carries an existing mutation row forward with `copyWith`
  must not carry the row's current `syncStatus` along with it, or a row `accepted` but not yet
  cleared (the ADR-019 durable-marker window, e.g. LF-1's crash-between-accept-and-clear) stays
  labelled `accepted` after new, unsent content lands in it. Store-level tests cover all four
  fold paths that carry a row forward — `recordPlanEdit` onto a pending `planCreate`,
  `recordSessionRename` onto a pending `sessionCreate`, and both reorder-trim folds
  (`_removeSessionFromPendingReorder`/`_removeSessionItemFromPendingReorder`) — resetting to
  `pending` with the new content, plus that a stale `errorCode`/`errorMessage` from a prior
  failed attempt does not survive a content fold either. The controller-level test proves the
  practical consequence: an edit folded onto an accepted-but-uncleared row is actually sent on
  the next sync rather than silently skipped by the durable-marker shortcut. `retryMutation` and
  `saveSyncAttemptResult` are deliberately untouched and uncovered by this group — they compute
  `syncStatus` as their own purpose, not a side effect of carrying content forward.
- `planning_mutation_store_test.dart` (2026-08-06, PR #64 review M2/M3, ADR-030's "Atomic
  Revision Write and Stale-Error Clearing Follow-Up") — two concurrent, unguarded
  `saveSyncAttemptResult` calls (no `expectedRevision`, the shape the sync controller's
  failure-status write uses) against the same freshly created row do not lose an increment to a
  stale Dart-side read: the fix computes `local_revision + 1` inside a single
  `UPDATE ... RETURNING` rather than a preceding `SELECT` plus a separate `UPDATE` — watched
  failing at revision 2, passing at revision 3 (M2). A second test writes a `conflict` status
  carrying an `errorCode`/`errorMessage`, then an unrelated `accepted` status with no error
  argument and no content fold in between, and confirms the stored error fields are `null`
  afterward — matching the `clearErrorCode`/`clearErrorMessage` semantics `copyWith`'s fold paths
  already use, rather than the prior `Value.absent()` behavior that left a stale error in place
  (M3). Because the `UPDATE ... RETURNING` Drift generates dispatches through `runSelect` rather
  than `runUpdate`, the fault-injection executors in `budgeted_planning_mutation_store_test.dart`
  were extended to fail that statement shape too, on the same shared, call-numbered script.
- `song_catalog_migration_test.dart` — `LF-T7` (catalog half): `SongCatalogDatabase` now
  declares an explicit `MigrationStrategy` (previously `schemaVersion 2` with none) and a
  pending song mutation is confirmed to survive close/reopen. This is a hardening fix, not
  just a validation. Also covers `D1` (ADR-030, song/catalog half): a genuine pre-migration
  (schemaVersion 2) database, built by hand via raw `sqlite3` against the exact `CREATE TABLE`
  text Drift generated before `localRevision` existed (not through `SongCatalogDatabase`, which
  would build the current schema directly via `onCreate` and never exercise `onUpgrade`), gains
  the column on open with a sane starting value (1) and keeps its pending row intact.
- `planning_in_flight_create_cancellation_test.dart` and
  `song_in_flight_create_cancellation_test.dart` —
  `docs/specs/2026-08-06-in-flight-create-cancellation.md` D1-D3: the
  `localRevision` gate above assumes newer intent during a remote round trip
  leaves a pending row at a *higher* revision, which holds for an edit but not
  for a delete of a still-pending create, since ADR-028 D10's collapse
  physically removes the row instead. Driven against the real
  `DriftPlanningMutationStore`/`DriftSongCatalogStore` with the remote call
  gated on a `Completer`, for both the session and session-item shapes on the
  planning side and the equivalent song shape: deleting a `sending`
  create keeps a `cancelling` tombstone instead of collapsing the row —
  watched failing pre-fix with the row lost entirely (expected a pending
  delete after the create succeeded, got `null`, the exact loss the spec
  names); releasing the gate with the create **succeeding** converts the
  tombstone to a real pending delete that a following sync actually sends;
  releasing it with the create **failing** resolves the tombstone locally
  with no delete ever sent; a no-regression case confirms deleting a pending
  create with no sync in flight still physically collapses, with no
  tombstone and no backend call (ADR-028 D10 unchanged); and a record left
  `sending` by a crash is confirmed treated as pending and resent on a fresh
  pass. The planning suite additionally covers the accepted-but-uncleared
  window unique to that domain (see ADR-030): deleting a session/session-item
  whose create is `accepted` but not yet locally cleared converts straight to
  a real pending delete with no tombstone, a following sync sends it, and a
  session's pending item/item-order mutations are dropped under this branch
  the same as under the tombstone and physical-collapse branches.
- `planning_vanished_record_sync_test.dart` and
  `song_vanished_record_sync_test.dart` — D4 of the same spec: several
  pending records/songs queued, the first one's remote call gated, that row
  deleted directly through the store mid-flight (simulating the collapse
  above happening to a *different*, not-in-flight record), then the gate
  released. Watched failing pre-fix with exactly the predicted `StateError`
  (`DriftPlanningMutationStore`/`DriftSongMutationStore`
  `saveSyncAttemptResult`) escaping `PlanningMutationSyncController._run`/
  `SongMutationSyncController._runSync` uncaught and aborting the pass before
  it reached the records/songs queued behind the vanished one; passing after
  the fix, with those later records/songs confirmed synced. Store-level
  companion coverage lives in `planning_mutation_store_test.dart` and
  `song_catalog_store_test.dart`: a `saveSyncAttemptResult`/`retryMutation`
  call against a row that no longer exists returns `null`/`false` instead of
  throwing, and the existing-record path is unchanged by the signature
  change. `song_library_service_test.dart` pins the deliberate scope boundary
  on the other side of D4: `SongLibraryService.updateSong`/`deleteSong`
  against a song absent from local storage entirely still throw
  `StateError`, since those are single-record, user-initiated calls with no
  sync loop and no queued sibling work to protect — not the vanished-record
  case D4 closes.
- `song_tombstone_resolution_atomicity_test.dart` — finding N1 of the third PR #64 human
  review round (ADR-030, "Third Review Round: Tombstone Write-Path Atomicity and Retry
  Signal"). The finding as written — no transaction around
  `_resolveCancelledSongCreate`'s read and write — was checked against the code and does
  not hold (`resolveCancelledSongCreate` has wrapped that read-check-write in
  `_database.transaction()` since `baf3c23`); the file's header records that verification
  so the next reader does not re-derive it. What the finding *did* surface, and understated:
  `saveSongMutation`, the store's one content-write path, was neither transactional nor
  aware of `cancelling`, so an ordinary edit reaching a tombstoned `songId` — a stale UI
  reference, **no concurrency needed** — silently replaced the user's confirmed delete
  intent with a `pendingUpdate`, after which nothing would ever delete the song the backend
  was about to confirm. Watched failing pre-fix ("emitted `<null>`" where a rejection was
  expected, tombstone gone); passing after, with the row still `cancelling`, its source
  untouched, and its own resolution afterwards still reaching a real `pendingDelete`. A
  companion test pins that a non-`cancelling` row is unaffected — the guard is scoped to
  tombstones. The second group covers N1b: an `UPDATE`-failing `QueryExecutor` (a sibling of
  `test/support/insert_failing_executor.dart`, needed because the `created: true` write is
  no longer an insert) proves `resolveCancelledSongCreate` now goes through the
  storage-recovery boundary — droppable sources evicted exactly once, a typed
  `LocalStorageWriteFailure` carrying the original cause — where pre-fix a raw
  `StorageQuotaSimulatedException` escaped. Both halves of the fix were reverted
  individually and the matching test re-run, so neither passes for the other's reason.
- `planning_retry_mutation_failure_observer_test.dart` — finding N3 of the same round.
  `retryMutation` decided whether to throw `connectivityFailure` by re-reading the record's
  `errorCode` after `syncPendingMutations` returned; a local edit folding onto the same
  aggregate during the retry's own remote round trip makes the (revision-gated)
  failure-status write no-op, clearing `errorCode`, so the re-read reported "no failure" for
  a call that genuinely got one and the retry returned as if it had worked. The remote call
  is gated on a `Completer`, a `recordPlanEdit` applied while the gate is held, and a
  `connectivityFailure` released: watched failing pre-fix with `retryMutation` emitting
  `null` instead of throwing. The unchanged (no concurrent edit) case passes in both
  directions. The fourth review round added two more tests to the same file for the
  remaining silent-success gaps (ADR-030, "Fourth Review Round: Retry Silent-Success
  Gaps"): a connectivity failure on an *earlier* candidate breaks `_run`'s loop, so the
  retried aggregate is never sent at all — the test asserts both that the retry throws
  and that the aggregate was genuinely never attempted, so it cannot pass vacuously; and
  a competing, observer-less run installed in the window `retryMutation`'s single
  in-flight wait leaves open, which the retry used to coalesce onto, dropping its only
  failure signal. Both watched failing with `emitted <null>`, and each fix reverted
  individually so neither test passes for the other's reason.
- `song_keep_mine_failure_gating_test.dart` — the fourth round's one new finding.
  `SongMutationSyncController.keepMine` gated its success write on the pre-send
  `localRevision` and left its failure write ungated, the same asymmetry the
  failure-status gating work closed everywhere else. The remote call is gated on a
  `Completer`, a local write lands on the song while it is held, and the row is
  confirmed still `pendingUpdate` with the newer content rather than stamped `conflict`
  (excluded from `readPendingSongs`, so never resent) — watched failing with `conflict`.
  The write is made through the store directly because `SongLibraryService` refuses to
  edit a `conflict` row at all: **no application path reaches this burial today**, so
  this is a store-level contract test pinning an invariant that would otherwise rest on
  a guard two layers up in a different file, not a reproduction of a live defect. The
  test header and the ADR both say so rather than letting the suite imply otherwise.
- `storage_pressure_contract_test.dart` — `LF-T4`, promoted from characterization probe
  (`storage_pressure_probe_test.dart`) to enforced contract now that the mutation budget
  and eviction policy have landed (ADR-028). Drives the full chain against a
  `QueryExecutor` decorator that fails every INSERT: storage failure → droppable catalog
  sources evicted → one retry → a typed `LocalStorageWriteFailure` propagates; the failed
  mutation is confirmed absent from a subsequent read, ruling out a partial commit.
- `planning_squash_contract_test.dart` — `LF-T3`. Pins that folding repeated intent into
  one row per aggregate preserves exactly-once sync (ADR-019) and OCC base-version
  semantics: a squashed record keeps the base version and origin snapshot captured by the
  *first* local edit, not a later one (fixing a prior inconsistency where the reorder paths
  already did this but `planEdit`/`sessionRename`/`sessionDelete`/`sessionItemDelete` let a
  later draft rebase the stored base version, which would have silently suppressed a real
  conflict). Also pins that collapsing a still-pending `sessionCreate` deletes that
  session's pending `session_item` and `session_item_order` mutations in the same
  transaction, so nothing is left behind that could only ever fail `dependencyBlocked`.
- `planning_run_boundary_test.dart` — S5b PR 1 (MG4, MG5,
  `docs/specs/2026-10-21-planning-mutation-gaps.md`): against the real Drift stores and the
  real sync controllers with a scripted backend, a context switch before the batch end leaves
  the old projection behind its content (rule 1a runs only after the same record's reconcile,
  never ahead of the write), a reconcile failure does the same, a plan created and given a
  child in one batch still reaches its final content version, a sign-out purge inside a run
  writes nothing back, and an after-write refresh never counts a pull that started before the
  write. It also pins, with the real stores, that a create deleted while the run sits between
  the `sending` write and the C2 check is collapsed and nothing is sent (C2), that a create
  tombstoned during a call that fails after the context moved has its tombstone resolved
  (C6), and that the previous organization's pending row and projection survive a switch and
  sync when it is active again (MG1). The stop checks of
  `PlanningMutationSyncController._run` are spread over three places: the `a run stops when its
  context moves (MG2)` group of
  `test/application/planning/planning_mutation_sync_controller_test.dart` pins C1, C2, C6 and
  the retry observer; `planning_run_boundary_test.dart` pins C3 and C5; C4 is pinned in the
  `refreshPlanningAfterWrite (MG5)` group of
  `test/application/planning/planning_sync_controller_test.dart`. An offline cold start after
  a switch is pinned in the same file, both for an identity naming the new organization
  (shows nothing of the previous one) and for an identity with no organization (falls back to
  the latest cached organization, known behavior).
- `song_run_boundary_test.dart` — S5b PR 1 (MG3): a song sync run belongs to one catalog
  context. When the active catalog context moves, the run stops before the next song, and a
  failure answered after the move is not written as that song's verdict (no `conflict`); real
  Drift stores, remote double gated on a `Completer`.
- `apps/lyron_app/test/offline/adversarial/planning_content_version_ahead_test.dart` — the content-version-ahead race (F1): a pull stored between the run's context check and the reconcile makes the gated `applyAcceptedWrite` skip both the reconcile and the advance. Un-skipped by S5b PR 2.
- `planning_stranded_tombstone_test.dart`, `song_stranded_tombstone_test.dart` and `planning_retry_rebase_test.dart` (under `apps/lyron_app/test/offline/adversarial/`) — S5b PR 2 (MG6–MG9): a `cancelling` create tombstone left by an aborted run is converted to a pending delete at the next run start and resolved, for plan, session and item (planning) and for a song, with committed and uncommitted creates, `*_not_found`, conflict and connectivity answers; a failed conversion does not stop the run; a Retry rebases only from a visible `conflict`; discarding a create removes its dependents unless it is in flight. Real Drift stores, remote double gated on a `Completer`.
- `test/application/storage/local_storage_budget_test.dart`,
  `planning_storage_accountant_test.dart`, `local_storage_monitor_test.dart` — the
  content-derived footprint and pressure-classification contracts behind ADR-028: bytes
  grow with mutation/projection content and shrink on `clearMutation`, pressure classifies
  `ok`/`warning`/`critical` at the mutation and total thresholds independently, and
  measurement is scoped per `(userId, organizationId)`.
- `test/application/storage/song_catalog_evictor_test.dart` — the eviction protection
  contracts: droppable sources (no pending song mutation) are freed and the freed byte
  estimate matches the before/after delta; a source backing a pending song mutation is
  never dropped; summaries and pending song mutations are never dropped; eviction is
  idempotent (a second pass frees nothing); and the multi-tenant case — a different
  `(userId, organizationId)` owner's droppable source is evicted independently of another
  owner's protected one, so eviction cannot cross tenant boundaries.
- `test/application/planning/budgeted_planning_mutation_store_test.dart` — the enforcement
  decorator: writes below the refuse threshold succeed; a write at or above it is refused
  with `PlanningMutationBudgetExceededException` and triggers no eviction (catalog eviction
  cannot relieve the mutation budget); a refusal leaves existing pending mutations untouched
  and `clearMutation` still drains a full store; a refused **fold** — an edit that would
  have merged into an already-pending aggregate — leaves that pending aggregate completely
  intact rather than partially applying or destroying it; a domain rejection
  (`LocalPlanningSlugConflictException`) propagates without eviction or retry. Eviction is
  triggered only from this write-failure branch: `LocalStorageMonitor` (exercised by
  `local_storage_monitor_test.dart`) holds no reference to `SongCatalogEvictor` at all, so a
  critical measured pressure cannot call the evictor even in principle — it can only change
  the classification the sync overview displays (ADR-028 D1/D6).
- `test/application/storage/local_storage_write_recovery_test.dart` (ADR-028
  D8) — unit tests of the shared `LocalStorageWriteRecovery.guard` boundary
  itself, independent of any concrete store: success returns without
  touching the evictor; a `LocalStorageDomainRejection` and an `Error` both
  rethrow untouched with no eviction or retry attempted; a plain
  `Exception` evicts droppable catalog sources once and retries the write
  once, returning the retry result; a second failure wraps as
  `LocalStorageWriteFailure` carrying the retry error and the freed byte
  count; and when eviction itself throws, the write is never retried and
  the *original* write error is the failure's cause with
  `bytesFreedByEviction: 0`.
- `test/offline/planning/planning_local_store_test.dart` (`DriftPlanningLocalStore
  storage recovery (D1)` group) and `test/offline/song_catalog/song_catalog_store_test.dart`
  (`DriftSongCatalogStore storage recovery (D1)` group) (ADR-028 D8) — the
  recovery boundary widened past the planning-mutation path to every other
  local write that can grow stored bytes. Reuses the fault-injection shape
  `storage_pressure_contract_test.dart` pioneered (extracted to
  `test/support/insert_failing_executor.dart`), driven against a second,
  unwrapped `SongCatalogDatabase` backing the evictor so eviction
  reads/deletes never contend with the failing guarded database. Covers a
  failed `replaceActiveProjection`, `upsertSyncedPlan`, `upsertSyncedSession`,
  and `upsertSyncedSessionItem` (planning) and failed `saveSongMutation`,
  `replaceActiveSnapshot`, and `reconcileSyncedSong` (catalog): evict
  droppable sources, retry once, surface a typed `LocalStorageWriteFailure`,
  and confirm the failed write never landed on a subsequent read.
  `replaceActiveProjection` and `saveSongMutation` are each also covered for
  the retry-succeeds case, and `PlanningProjectionAbortedException` (a
  cooperative-cancellation signal from a superseded refresh, not a failure)
  and a song slug-conflict domain rejection are each confirmed to pass
  through untouched with zero evictions — pinning that both implement
  `LocalStorageDomainRejection`. Every write path guarded by D1 now has a
  dedicated fault-injection recovery test here.
- `test/application/planning/budgeted_planning_mutation_store_test.dart`
  (ADR-028 D9/D10 additions) — the budget-admission concurrency and
  collapse contracts: three concurrent `record*` calls for different
  aggregates in the same context, against a budget that admits only one,
  land exactly one success and two refusals (this test fails against the
  pre-amendment unserialised guard, which lands all three); concurrent
  writes for two different `(userId, organizationId)` contexts do not block
  each other, shaped with a `Completer` so it would deadlock forever if
  serialisation were keyed globally instead of per context; at an
  exhausted budget, `recordSessionDelete` against a pending `sessionCreate`
  succeeds and removes the session plus its pending item and item-order
  rows, and `recordSessionItemDelete` against a pending
  `sessionItemCreateSong` succeeds and removes it; and `recordSessionDelete`
  against a session that is **not** a pending create is still refused at an
  exhausted budget, proving the admission decision is read from store
  state rather than inferred from the method name.
- `test/application/planning/budgeted_planning_mutation_store_test.dart`
  (ADR-028 D3/D8/D9, second PR #64 re-review round, commits `ba62067`,
  `dc6a401`, `2b84978`, `39da44f`) — four contracts a more targeted
  re-review found missing from the D8/D9 coverage above:
  - `saveSyncAttemptResult` is never refused for budget reasons even with
    the budget exhausted, and its written status is confirmed to actually
    persist — the ADR-019 "already accepted" marker must survive a full
    store.
  - A `saveSyncAttemptResult` recovery group, driven by a scripted
    insert-failure executor (`_ScriptedInsertExecutor`/
    `_ScriptedInsertTransactionExecutor`) that fails by 0-indexed call
    number rather than a countdown, so a seed write can succeed before the
    write under test fails: a storage failure on the status write evicts
    droppable catalog sources, retries once, and surfaces a typed
    `LocalStorageWriteFailure` when the retry also fails; a transient
    failure on the same write recovers on the retry, with the record
    carrying the new status afterwards. Since the sync-snapshot-identity
    change (ADR-030) rewrote `saveSyncAttemptResult` as a targeted,
    revision-guarded `UPDATE` rather than the `INSERT ... ON CONFLICT DO
    UPDATE` upsert every other `record*` write uses, this executor's
    `runUpdate` fails on the same shared, 0-indexed script as `runInsert`
    now too — otherwise the injected failure would silently never trigger
    for the statement kind the write under test actually issues.
  - "The collapse race" test: a fake delegate (Completer-gated, not real
    Drift, so the interleaving is deterministic) pauses `recordSessionDelete`
    between the decorator's own collapse decision and the delegate's
    internal re-check of the same aggregate, then issues a concurrent
    `clearMutation` for that aggregate while it is paused — reproducing what
    `PlanningMutationSyncController` does immediately after a mutation is
    accepted. Watched failing before the fix: the resumed write landed a
    brand-new `sessionDelete` row that had never passed a budget check.
    After the fix (queuing `clearMutation` behind the same per-context turn
    as `recordSessionDelete`), the outcome is always the collapse, never a
    grown row.
  - `retryMutation` and `clearMutation` are not separately recovery-tested
    (D3: neither can grow the store, so there is nothing for D8 to recover
    from) — only their queue ordering is covered, via the collapse-race test
    above.
- `test/application/storage/footprint_production_wiring_test.dart` (2026-08-06, ADR-028 D8, PR
  #64 review M1) — `planningMutationStoreProvider`'s store calls through the exact
  `localStorageWriteRecoveryProvider` instance the provider graph supplies, not one it builds for
  itself: a counting subclass of `LocalStorageWriteRecovery` is installed via a provider override
  and confirmed to observe a `recordPlanCreate` write. Fails against the pre-fix code, which built
  its own `LocalStorageWriteRecovery` internally from an injected evictor and never called the
  provider-supplied instance — the count stays 0. This closes the gap between ADR-028 D8's "one
  shared boundary" claim and what production wiring actually did for the planning mutation path.
- Committed-storage revision coverage (ADR-028 D7), spread across
  `test/application/sync/unified_sync_providers_test.dart`,
  `test/application/storage/song_catalog_evictor_test.dart`,
  `test/offline/planning/planning_local_store_test.dart`,
  `test/offline/song_catalog/song_catalog_store_test.dart`,
  `test/offline/planning/planning_mutation_store_test.dart`, and
  `storage_pressure_contract_test.dart`: a mounted `localStorageFootprintProvider`
  remeasures and its classification changes once the shared revision provider advances;
  every concrete storage commit path (planning mutation record/retry/result/clear,
  planning projection replace/upsert/delete/order/cleanup, catalog snapshot
  replace/mutation-save/delete/reconcile/clear/cleanup, and a droppable-source eviction
  that actually removed rows) invokes its injected callback after its own commit, never
  before it, never after a throw, and never for a persisted-payload-identical upsert;
  delete/clear paths key the callback off affected-row counts; eviction still advances the
  revision when the guarded write's later retry fails, and rows an outer batch already
  committed still advance the revision when a later operation in that batch fails.
- `clock_skew_probe_test.dart` — `LF-T6` probe. Adds an injectable clock seam to
  `PlanningMutationReconciler` (default wall-clock behavior unchanged) and confirms an
  injected skewed clock flows straight through into reconciled timestamps uncorrected. A
  server-clock anchor remains deferred (`docs/deferred/2026-06-29-server-clock-anchor-lf-t6.md`).
- `apps/lyron_app/test/integration/offline_edit_relaunch_sync_flow_test.dart` — `LF-T1`
  scenario: offline edit → relaunch → reconnect → sync, skip-gated on a live local Supabase
  stack. Verified passing against a running stack.
- `apps/lyron_app/test/integration/two_device_conflict_matrix_test.dart` — two-device
  concurrent-edit conflict matrix, skip-gated. Rename-vs-rename, reorder-vs-reorder,
  add-same-song-twice, edit-vs-remote-delete, and partial-edit-vs-full-edit pairs are all
  fully wired and verified passing against a running stack; the edit-vs-remote-delete and
  partial-edit-vs-full-edit error-code/semantics contracts are now pinned (see Backend
  Verification below).

#### Offline soak pattern (local-first visibility)

`docs/specs/2026-09-28-offline-catalog-local-first-visibility.md`,
`docs/plans/2026-09-28-offline-catalog-local-first-visibility.md`. Added
`apps/lyron_app/test/integration/offline_soak_local_first_visibility_test.dart`
as the acceptance gate for that slice's invariant ("the catalog context shown
to the user comes from local data, and only four things may change it").
Reusable pattern for future slices proving a similar never-hidden-while-data-
exists guarantee:

- Real `ProviderContainer` wiring of the actual provider graph under test
  (`songCatalogControllerProvider`, `songLibraryListProvider`,
  `appAuthControllerProvider`, `unifiedManualSyncControllerProvider`,
  `foregroundSyncListenerProvider`), not hand-rolled stand-in fakes for the
  whole system. Only the true I/O boundaries are faked: the network client
  (a controllable `Completer`-based double, deliberately left unresolved for
  a real portion of the test — a fake that answers immediately cannot catch
  a bug that only shows up while a request is genuinely in flight), the
  foreground-state stream, and the clock.
- `fake_async` pins real time and makes microtask draining deterministic
  (`flushMicrotasks()`), rather than fast-forwarding simulated timers —
  useful for proving a periodic refresh never fires mid-test and for
  ordering assertions against async work without real delays.
- Single-flight/coalescing internals (e.g. `UnifiedManualSyncController`'s
  in-flight-plus-one-queued-rerun shape) must be explicitly drained and the
  drain asserted (e.g. `controller.isRunning == false`) before moving to the
  next phase of a multi-phase soak test — otherwise a later phase's call can
  silently alias a stale in-flight `Future` from an earlier phase instead of
  exercising fresh behavior, and the test can pass "by luck".
- Both relevant states (here: `signedIn` and `sessionExpired`) are exercised
  in one continuous run, via a real auth-stream emission, not two independent
  tests each touching one state — an invariant broken only by a *transition*
  is otherwise invisible.
- The one legitimate exception to the invariant (here: a D1 purge) is
  exercised too, in the same file, asserting the guaranteed property holds
  everywhere else and is asserted to break — visibly and only — at that one
  point, using the real purge machinery (`LocalDataLifecycle`,
  `VerifiedEmptyMembershipCleanupCoordinator`), not a stubbed-through shortcut.
- A first adversarial review of this test found a real gap (a drain
  assumption asserted only in a comment, not enforced) — see
  `docs/specs/2026-09-28-offline-catalog-local-first-visibility.md`'s
  Step 2 review notes. Soak tests of this shape should expect at least one
  review round hardening exactly this kind of "passes today, not provably
  robust" gap.

#### Cross-user ownership pattern

`apps/lyron_app/test/integration/cross_user_local_first_leak_test.dart`
(`docs/specs/2026-10-06-cross-user-local-first-ownership.md`) is the
regression gate for "a user never sees or loses another user's songs or
plans through a local-first path". Rules for extending it:

- Drive user changes through the real `AppAuthController` and its session
  stream, with the real different-user reauth providers mounted
  (`appAuthListenableProvider`, `membershipRefreshEffectProvider`). A
  controller-level test with a live session for the new user misses every
  path that goes through `sessionExpired` or through a listener that ignores
  `signedIn`.
- Hold the three context holders alive together (catalog, planning sync,
  active planning). Several leaks only appear when two holders disagree (for
  example the catalog has no songs for the prior user but planning has plans).
- Assert on what the user sees (`songLibraryListProvider`,
  `planningPlanListProvider`, `planningMutationEntriesProvider`), not only on
  controller fields, and assert that the prior user's local rows still exist
  when only a confirmed wipe may delete them. For a sign-out, assert both
  sides: the signing-out user's rows are gone and every other user's remain.
- Check the way out with the real gate and banner widgets
  (`testWidgets` + `tester.runAsync` for the Drift and auth work, then
  `UncontrolledProviderScope` over the same container).
- To pin an interleaving, pause the real Drift read for one user
  (`_ReadGate`), never replace the store.
- Answer a duplicate dialog the way the host does
  (`fixture.resolveDuplicates`), after the user changed, and assert on the
  pending rows and on what a sync pass sends
  (`docs/specs/2026-10-11-import-run-ownership.md`). The fixture helpers are
  `resolveDuplicates`, `syncSongs` (a pass over a recording stand-in for the
  backend), `startImport(holdPickerUntil:)` (keeps the picker open, so a
  run can be started before and finished after a user change) and
  `catalogReadGate` (pauses the analysis's catalog read, so the user can change
  while the run is in `ImportAnalysing`).

#### Sign-out pattern

`apps/lyron_app/test/integration/sign_out_pending_work_guard_test.dart`
(`docs/specs/2026-10-07-sign-out-pending-work-guard.md`) pins every sign-out
control against the whole app (`LyronApp`) with the real gotrue client. The
network is a hanging client, or a failing one that fails auth requests and
every non-GET request at once and leaves GET/HEAD open (PostgREST retries a
failed GET with real back-off timers that would outlive the test under fake
time). A persisted, still valid session makes the sign-out call the backend;
both fakes count `/auth/v1/logout` so a skipped revocation cannot pass.
Extend it when a sign-out control is added. A widget test that signs out
through the real command must give `planningLocalDatabaseProvider` an
in-memory database: the file-backed default never opens under fake time.

#### Real auth client rule (offline startup)

A fake that answers instantly does not prove an offline path: the 10–15 s
startup wait fixed by ADR-040 hid behind exactly such fakes for months.
Every offline startup path keeps at least one test that uses the real
`SupabaseClient` and `GoTrueClient` with an expired persisted session
(`test/integration/offline_first_startup_gate_test.dart` is the template).

- Use an HTTP client whose requests never complete. Under widget-test fake
  time gotrue's refresh retry loop measures elapsed time with the real
  `DateTime.now()` while its back-off delays are fake timers, so a failing
  client makes the loop endless and leaves timers pending.
- Teardown: `client.auth.stopAutoRefresh()`, unmount the tree, then close
  the databases. Never call `client.dispose()` inside the test: it completes
  the hung refresh with an error and app code resumes after its providers
  are disposed.
- Concurrency in the gate controller is covered by a seeded interleaving
  test (`test/application/auth/active_membership_controller_interleaving_test.dart`)
  with fixed seeds.

### Widget Tests

Cover:

- Route-level screens
- Empty, loading, and failure states
- Capability-driven UX affordances
- Offline indicators and conflict surfaces
- Song CRUD flows, including delete-blocked messaging for referenced songs and sign-out warnings for unsynced mutations
- Persistent song-catalog status surfaces for online, offline, refreshing, and refresh-failed modes
- Song list and reader controls, including view mode, transposition, font scaling, and warning surfaces
- Reader zoom gesture coverage: two-pointer pinch increases font scale while single-finger drag still scrolls (verified via scroll-position assertion, not only callback absence); double-tap fit-to-screen and restore cycle; full-width scrollbar layout confirming the scroll view spans the full viewport width at any content width
- Reader zoom seed-on-open: store provider overridden with an in-memory fake; `readerUserIdProvider` overridden with a test identity; font size on rendered text asserted to reflect the seeded value
- Reader chrome goldens (`matchesGoldenFile`): they pin the reader chrome only (today the song key controls in both layouts: source labels and chip colors, Reset and Save to plan, light and dark), never song content or fit and layout geometry, which stay assertion-based. They render the widget alone on a fixed-size surface at a device pixel ratio of 1 in the default test font (no font loading), so labels and icons render as boxes and the words and icons themselves stay asserted in the widget tests. The goldens pin colors, sources and rough placement; one compact icon changing between enabled and disabled differs by about 0.3% of the image, below the tolerance, so the enabled or disabled state stays pinned by the rail and tools panel widget tests (`onPressed` null or non-null). Goldens are generated and compared on Linux/amd64 only, the platform the CI runner uses: macOS anti-aliases a little differently (PNGs made on macOS differed by 0.9–1.6% on CI, 2026-10-21), so a golden test file skips itself off Linux (`skip:` on its groups, `Platform.isLinux`). Generate them with `./scripts/update-goldens.sh` (Docker: `tooling/goldens/Dockerfile`, Ubuntu with the CI's Flutter version from the official tarball; on an arm64 host it runs under amd64 emulation); `--check` compares without writing. They are compared through `TolerantGoldenComparator` (`test/support/tolerant_golden_comparator.dart`), set per test file in `setUpAll` with `maxDiffPercent: 0.005` (0.5%) and never globally or above 1%; the tolerance only absorbs renderer noise between a native and an emulated amd64 host. A mismatch beyond it is a real change to investigate, not a reason to raise it. Review the changed PNGs as images in the pull request
- Local key-value preference stores (shared_preferences): unit-tested via `SharedPreferences.setMockInitialValues` for read/write roundtrip, per-key isolation, and null-on-miss; production stores exposed behind a Riverpod interface for override in widget tests
- Planning list/detail loading, empty, and failure states plus signed-in navigation affordances into planning
- Planning create/edit, session create/rename/delete/reorder, and song-backed session-item add/delete/reorder flows, including failed-mutation review surfaces and sign-out warnings when planning mutations remain unsynced
- Test environment stability via mandatory persistence stubbing in all `ProviderScope` overrides to prevent real Drift database instantiation and associated CI race conditions.
- Async safety verification via post-await `context.mounted` checks in all repository-interacting widgets.
- Route-level slug resolution behavior for songs, plans, and session-scoped reader entry, including canonical slug URLs and explicit not-found behavior
- Session-scoped reader tombstone behavior, including preserved planning title precedence and deleted-song copy when the canonical song row is gone

### Integration Tests

Cover:

- App bootstrap and routing
- Local-first flows
- Sync queue lifecycle
- Offline song create, update, delete, sync, and conflict-resolution flows
- Remote delete versus local pending update/delete convergence flows plus session-scoped reader tombstone behavior after canonical song removal
- Auth session bootstrap against test doubles or integration backends
- Authenticated backend song reads against the local Supabase stack, including organization-scope isolation
- Authenticated backend planning reads against the local Supabase stack, including ordered plan/session expansion and hidden-organization isolation
- Persistent cache reopen from the latest authenticated cached catalog in automation, plus cache removal on explicit sign-out
- Persistent planning-cache reopen for the active organization in automation, plus cache removal on explicit sign-out and refresh-failure offline reuse
- Local-first planning write persistence across database reopen, merged local planning write visibility for session and session-item collection edits, and explicit sign-out cleanup for both planning projection and planning mutations

### Backend Verification

Cover:

- Migration validity
- Migration application in a local Supabase stack through `./scripts/supabase.sh`
- Slug-column backfill and uniqueness verification for songs, plans, and sessions
- SQL function behavior
- RLS policy expectations
- Song write authorization enforcement for `canEditSongs`
- Planning write authorization enforcement for plan create/edit, session create/rename/delete/reorder, and song-backed session-item add/delete/reorder RPCs
- Planning optimistic-concurrency checks for plan/session update, delete, and collection-reorder RPCs
- Planning empty-session delete rejection when `session_items` still exist
- Planning duplicate-song rejection for session-item add and active-organization song-visibility enforcement for song-backed session-item creation
- Delete rejection while `session_items` still reference the song, plus attachment cleanup after accepted song deletion
- Song remote-delete backend behavior, including same-id recreate authorization/output and accepted delete convergence when the target row is already gone
- Seed script idempotency where applicable
- Local demo auth provisioning through `./scripts/provision-local-demo-user.sh`
- Regression coverage for repeated local demo auth provisioning where workflow scripts depend on idempotency
- Migration regression coverage for repair paths that must succeed on previously duplicated local membership data
- Overflow-safe slug-suffix numbering for plan/session names: a name ending in a number at or above 2^31 still creates successfully and keeps its full text slug, with collision numbering falling back to the slug root (e.g. `set-2`), verified in `scripts/tests/planning-write-contract-test.sh`
- Unique-song-per-session enforcement (SEC-5) at the database layer through the partial index `session_items_unique_song_per_session`: a direct duplicate insert is rejected with SQLSTATE 23505, and the `create_song_session_item` RPC re-raises it as `duplicate_song_in_session_blocked` (P0001)
- Pinned RPC error-code contracts for planning edits: editing a remotely-deleted plan raises `plan_not_found` (P0002, mapped to remoteMissing on the client), and `update_plan_fields` performs a full overwrite rather than a field-level merge, so a name-only edit also clears `description` and `scheduled_for`
- Invitation redemption outcome matrix (SEC-1): hybrid email binding, caller-keyed rate limiting on suspicious outcomes, and an audit trail (`public.invitation_redemption_attempts`) whose repeated
  terminal outcomes collapse to one row per caller, token and window for `redeem_invitation`'s full `redeemed | not_found | expired | already_redeemed | already_member | email_mismatch | rate_limited` status contract, verified in `scripts/tests/invitation-redemption-contract-test.sh`
- `public.slugify` output parity across accented characters, punctuation runs, leading/trailing separators, and the empty result, pinned before and unchanged after the `unaccent` extension's relocation out of `public`, verified in `scripts/tests/slug-parity-contract-test.sh`
- Backend-derived song shadow metadata: the ChordPro directive-scanner grammar including its two structural gates (tab-block inertness, affecting every field, and the key window governing `key_signature`), each of the five per-field extractors (`title`/`t`, `artist`, `key`, `tempo`, `tags`/`tag`) including last-occurrence-wins, invalid-value handling, and Unicode-whitespace trimming, the one accepted divergence in the key window (SQL's window closes on `start_of_*` (including `start_of_tab`) and `end_of_*`, the Dart base region of S2 closes only on a lyric line or non-empty tab content, so a `start_of_*`, an `end_of_*` or an empty tab environment before `{key}` derives no key in SQL while the Dart parser reads it; a tab with content before `{key}` is parity; ADR-027) pinned on both sides rather than left to drift: the contract-test checks labelled `ACCEPTED DIVERGENCE` / `PARITY` for SQL, and the Dart group `ADR-027 key-window parity fixture` in `chordpro_parser_test.dart` for the parser, `create_song`'s and `song_write_update_common`'s title-fallback chain, re-derivation on an update that carries no new source, and the `create_song`/`update_song`/`overwrite_song_update`/`song_write_update_common` signature and grant contract after parameter removal, verified in `scripts/tests/song-derived-metadata-contract-test.sh`
- RPC-only writes (ADR-039): `anon` and `authenticated` hold no write privilege of any kind on any `public` relation and no privilege on any `public` sequence, `postgres` owns every `public` object and every `public` table has RLS enabled (each guard with a negative control), no policy in `public` permits a write, `postgres`'s default privileges in `public` grant nothing to `anon`, `authenticated` or `service_role` (pinned with a probe table, sequence and function), and no `security definer` function is executable by `anon`; as a capable member, every direct `insert`, `update`, `delete` and `truncate` on the six formerly writable tables fails on the grant, and still fails on RLS when a grant is re-added; per-user read visibility equals the select policies, compared as row sets (count plus an md5 of the sorted ids), for a member, a read-only member, an admin and a group member; `get_my_capabilities` and `delete_account` work as `authenticated`, verified in `scripts/tests/direct-table-dml-contract-test.sh`. The structural guards enumerate the catalog, so they also cover every table and function a later migration adds

## Pre-Merge Quality Gates

- `dart format --set-exit-if-changed`
- `flutter analyze`
- `flutter test --coverage`
- `./scripts/coverage-gate.sh` — line-coverage ratchet. The threshold is the value
  measured when the gate landed (72%); raise it as coverage improves, never lower
  it to make a red build green. It evaluates the report the test run already
  produced, so the suite is not executed twice.
- `./scripts/dependency-audit.sh` — fails on a published advisory, a retracted or
  discontinued package (transitive included), or a declared dependency whose
  locked version is behind its own constraint. Deliberately silent about majors
  the constraints do not allow, since those need a migration rather than a gate.
  It audits the Dart packages of `apps/lyron_app` only; the npm lock of the
  Supabase CLI tooling (`tooling/supabase/package-lock.json`) has no CI gate and
  relies on GitHub Dependabot alerts.
- `./scripts/check-migrations.sh`
- `flutter build web --release` in CI (`web_build` job). Compile gate only; the
  web offline/IndexedDB e2e suite remains deferred in
  `docs/deferred/2026-06-29-web-offline-e2e.md`.
- local Supabase reset and demo auth provisioning when backend-backed slices change
- authenticated backend integration coverage for real Supabase song reads
- authenticated backend integration coverage for real Supabase planning reads when the planning slice changes
- local-first authenticated reader integration coverage for persistent cache reopen, hard replace, periodic refresh failure cache preservation, and explicit sign-out
- local-first authenticated planning integration coverage for persistent cache reopen, ordered detail reuse, refresh-failure cache preservation, organization-boundary invalidation, and explicit sign-out
- local-first planning write integration coverage for persisted pending mutations, merged local plan/session/session-item writes, and explicit sign-out cleanup

`./scripts/check-migrations.sh` is the canonical migration lint entrypoint for both local development and CI. It starts or reuses local Supabase through the repository-managed wrapper before invoking `db lint`, so migration verification does not depend on hidden workflow-specific database bootstrap steps.

The slug-routing slice adds a dedicated backend regression script under `scripts/tests/` that resets local Supabase and verifies the new slug columns, backfilled seed values, and scoped uniqueness constraints against the running database. Keep that style of verification close to the migration slice so route changes do not silently drift from database reality.

`./scripts/backend-write-contracts.sh` is the canonical backend SQL write-contract regression gate. It bootstraps one local Supabase fixture, then runs the planning and song CRUD contract suites serially so authorization, optimistic concurrency, dependency rejection, duplicate handling, and delete semantics stay merge-gated.

A contract suite that calls RPCs as a user sets `set local role authenticated` in addition to the `request.jwt.claim.*` settings. The suites connect as `postgres`, which owns the tables and bypasses RLS, so claims alone prove nothing about the grants the real role holds (fixed for every suite on `fix/direct-dml-write-rpc-bypass`). Fixture writes and out-of-band changes, such as a simulated remote delete, run as `postgres` without claims, because `authenticated` cannot write tables directly.

`./scripts/verify.sh` is the preferred local entrypoint because it runs the Flutter checks first, delegates migration lint bootstrap to `./scripts/check-migrations.sh`, runs `./scripts/backend-write-contracts.sh` unless explicitly told to skip that block, then resets the local database and runs the manual-validation script contract test plus the authenticated backend song-reading, local-first authenticated reader, authenticated planning read, and local-first planning read integration tests with repository-discovered `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and `SERVICE_ROLE_KEY` values where required. The backend-backed gate now proves SQL write contracts, manual refresh and periodic refresh against the real local Supabase stack, the planning read path against the same local stack, persistent cache reopen behavior plus periodic refresh failure cache preservation and explicit sign-out cleanup after database close/reopen for both song and planning reads. Native manual validation still covers true offline relaunch acceptance. Use `./scripts/verify.sh --skip-migrations` only when the change is confined to app and documentation work and does not affect backend-backed song reading, backend-backed planning reads, local-first planning reads, planning write contracts, or local Supabase workflow behavior. `--skip-backend-write-contracts` is reserved for CI split-job parity and should not replace the full local gate.

## AI-Assisted Development Rules

- AI may accelerate implementation, but it does not replace tests.
- If a new behavior is introduced, at least one test must demonstrate the intended behavior.
- Repository documentation must be updated when tests reveal changed assumptions.
- If backend tooling is unavailable locally, CI must still keep the corresponding verification path enforced, and pull requests must not bypass the backend-backed `./scripts/verify.sh` gate for the authenticated song-reader and local-first planning read slices.
