# Development Workflow

## Standard Flow

1. Capture the requirement or decision in repository docs.
2. Update or create a design/spec document in `docs/specs/` when the change is material.
3. Write an implementation plan in `docs/plans/`.
4. Review any relevant deferred work in `docs/deferred/` before finalizing the slice plan.
5. Create or switch to a branch before making implementation changes; do not develop directly on `main`.
   Branch names must follow the Conventional Branch pattern `<type>/<description>`, for example `feat/song-reader-search`, `fix/catalog-refresh-timeout`, or `chore/update-docs`.
6. Implement with tests first where behavior is introduced.
7. Run local verification, typically `./scripts/verify.sh --skip-migrations` for app-only/documentation-only slices and `./scripts/verify.sh` when backend-backed song reading, backend SQL write contracts, song-catalog refresh behavior, planning write behavior, or local Supabase workflow behavior changes.
8. Update documentation and ADRs if the change affects durable knowledge.
9. Open or update a pull request from that branch; changes reach `main` only through PR merge with green CI.

When a deferred item touches the same workflow, state machine, or backend contract as the new slice, treat it as priority work to close soon rather than optional polish.

## Spec And Plan Status Labels

- Every file under `docs/specs/` and `docs/plans/` should keep a short status note directly under the title.
- Use a small canonical vocabulary:
  - `Status: Draft`
  - `Status: In progress`
  - `Status: Implemented`
  - `Status: Abandoned`
- If a later repository document changes an earlier document's effective meaning, append exactly one of:
  - `; superseded by <repository path>`
  - `; partially superseded by <repository path>[, <repository path> ...]`
- Do not invent alternate relationship verbs such as `extended by`, `clarified by`, or `follow-up to` in the status line.
- When a status line references a later document, always name the concrete repository path rather than a vague category like "later plans".
- Update the status note in the same change whenever a slice is implemented, narrowed, abandoned, or superseded.
- Treat specs and plans as historical decision records once implementation moves on; the status note is what separates historical slice docs from the current canonical truth in `README.md`, `docs/product/vision.md`, `docs/architecture/`, `docs/architecture/decisions/`, `docs/domain/`, `docs/testing/`, and `docs/workflows/`.

## Local Tooling

- Install repository dependencies with `./scripts/bootstrap.sh`.
- If only Supabase tooling is needed, install it with `npm ci --prefix tooling/supabase`.
- `./scripts/bootstrap-supabase.sh` is the repository-owned shortcut for that Supabase-tooling-only install path.
- Supabase CLI is managed under `tooling/supabase/`, not at the repository root.
  - The `supabase` npm package (2.122.1 in the lock) delivers its binary as a per-platform optional dependency (`@supabase/cli-<os>-<arch>`) instead of a `postinstall` download, so it no longer depends on `tar`. Do not install the tooling with `--omit=optional`, or the CLI has no binary.
  - The lock in `tooling/supabase/package-lock.json` is watched by GitHub Dependabot alerts only; `./scripts/dependency-audit.sh` covers the Dart packages, not npm.
- Use `./scripts/supabase.sh ...` as the canonical interface for local Supabase commands.
- Use `./scripts/supabase-cleanup.sh` as the repository-owned convenience entrypoint for stopping the current local Supabase stack through the wrapper script.
- Use `./scripts/check-migrations.sh` as the canonical migration lint entrypoint; it starts or reuses local Supabase before calling `db lint`.
- Use `./scripts/backend-write-contracts.sh` as the canonical backend SQL write-contract gate for planning and song CRUD RPCs.
- Use `./scripts/run-ci-locally.sh` when you want the closest local equivalent of the current GitHub Actions job sequencing.
- Typical commands:
  - `./scripts/supabase.sh start`
  - `./scripts/supabase-cleanup.sh`
  - `./scripts/supabase.sh db reset`
  - `./scripts/supabase.sh migration list`
  - `./scripts/bootstrap-supabase.sh`
  - `./scripts/check-migrations.sh`
  - `./scripts/backend-write-contracts.sh`
  - `./scripts/run-ci-locally.sh`
  - `./scripts/run-ci-locally.sh verify`
  - `./scripts/run-ci-locally.sh backend-write-contracts`
  - `./scripts/run-ci-locally.sh migrations`
  - `./scripts/provision-local-demo-user.sh`
  - `./scripts/run-authenticated-app.sh`
  - `./scripts/manual-validation/setup-local-first.sh`
  - `./scripts/manual-validation/reset-validation-state.sh`
  - `./scripts/manual-validation/run-local-first-app.sh`
  - `./scripts/manual-validation/go-offline.sh`
  - `./scripts/manual-validation/go-online.sh`
  - `./scripts/manual-validation/print-checklist.sh`
- Repository scripts should call the wrapper rather than direct `supabase` or ad hoc `npx` commands.
- CI pulls the local Supabase images from Docker Hub (`SUPABASE_INTERNAL_IMAGE_REGISTRY: docker.io` in `.github/workflows/ci.yml`). The CLI's default registry, `public.ecr.aws`, has an anonymous data limit that the shared GitHub runner IPs exhaust (`toomanyrequests: Data limit exceeded`, 2026-10-21). Supabase mirrors the same tags to GHCR, but GHCR throttled both anonymous and authenticated pulls from the runners with `toomanyrequests` (2026-10-22, even after `docker/login-action`), so CI moved to Docker Hub. Locally the default registry stays; set the same variable if a local pull hits that limit.
  - Docker Hub limits (documented): unauthenticated 100 pulls / 6 h per IPv4 address (shared runner IPs), free authenticated account 200 pulls / 6 h per account, paid unlimited. One `supabase start` takes roughly 10-13 pulls and a CI run starts three stacks (`verify`, `backend_write_contracts`, `migrations`), so CI authenticates with a free Docker Hub account.
  - Required repository secrets: `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` (a free Docker Hub account and an access token with public read-only access). The `verify`, `backend_write_contracts`, and `migrations` jobs run the local composite action `.github/actions/docker-registry-auth` (`continue-on-error`, because it is an optimization, not a gate). Without the secrets (for example fork PRs) pulls stay anonymous and rely on the `supabase start` retry below.
  - The credentials are written by `scripts/docker-registry-auth.sh` under the key `docker.io` in a fresh Docker config (`DOCKER_CONFIG` is required, so a developer's `~/.docker` is never touched), not with `docker login`: the Supabase CLI looks credentials up by the literal registry string, and `docker login` for Docker Hub stores `https://index.docker.io/v1/`, which the CLI does not find, so its pulls would stay anonymous. Covered by `scripts/tests/docker-registry-auth-test.sh`, which `./scripts/verify.sh` runs.
  - `./scripts/supabase.sh start` retries when its output contains `toomanyrequests` and `SUPABASE_START_RETRIES` is a positive integer (CI sets 4). It waits `SUPABASE_START_RETRY_DELAY` seconds (default 30) times the attempt number between tries, and any other failure returns immediately with the CLI's own exit code. Off by default locally; every other command keeps the plain `exec` path. Covered by `scripts/tests/supabase-start-retry-test.sh`, which `./scripts/verify.sh` runs.
- Widget goldens are generated and compared on Linux only: `./scripts/update-goldens.sh` (Docker, `tooling/goldens/Dockerfile`); see `docs/testing/testing-strategy.md`.

## Hosted Migration Deployment

- No deploy pipeline exists. CI lints migrations and runs the contract suites
  against local Supabase only.
- Hosted migrations are applied by hand in the Supabase SQL editor.
  - Each migration file is wrapped in `begin;` ... `commit;`, so a failing
    statement leaves nothing half-applied.
  - Apply a migration before building a client that depends on it.
- **Never run `supabase db push` against the hosted project.** Its migration
  history does not match `supabase/migrations/`.
  - Checked on 2026-10-01 with `./scripts/supabase.sh migration list`: no
    local version is recorded remotely, and the remote holds 18 unrelated
    timestamp versions from 2026-05-16 and 2026-05-28.
  - `db push` would try to re-apply every migration from `202603210001`.
  - Repairing the history (`migration repair`) is a separate task. Do it only
    after a schema diff confirms that the hosted schema matches the local
    migrations.

## Manual Validation

For the local-first authenticated song-reader slice:

1. Run `./scripts/manual-validation/setup-local-first.sh`.
2. Launch the app on a native target with `FLUTTER_DEVICE=<native-device-id> ./scripts/manual-validation/run-local-first-app.sh`. Use the default Chrome target only for browser diagnostics, not native offline-relaunch acceptance.
3. Use `./scripts/manual-validation/print-checklist.sh` while validating online, offline, refresh-failed, and explicit sign-out behavior.
4. Use `./scripts/manual-validation/go-offline.sh` and `./scripts/manual-validation/go-online.sh` to switch backend connectivity during the walkthrough.
5. Use `./scripts/manual-validation/reset-validation-state.sh` when you need to restart from a clean local fixture.

The manual-validation launcher caches only the last known local Supabase status env (`API_URL` and `ANON_KEY`) so offline relaunch remains scriptable even when the backend is intentionally stopped and `./scripts/supabase.sh status -o env` is unavailable.
Use `./scripts/verify.sh` to prove persistent cache reopen behavior in automation, then use the manual-validation scripts on native Flutter targets for true offline-relaunch acceptance. Use browser-based offline relaunch checks as best-effort diagnostics only.
For the authenticated song-reader and backend planning/song write slices, pull requests are expected to pass the split CI gate: `./scripts/verify.sh --skip-backend-write-contracts` in the verify job, `./scripts/backend-write-contracts.sh` in the dedicated backend write-contract job, and `./scripts/check-migrations.sh` in the migration job. Use plain `./scripts/verify.sh` locally when you want the full repository-owned gate in one command.
For Android emulators, the launch scripts rewrite local host loopback Supabase URLs (`127.0.0.1` or `localhost`) to `10.0.2.2` before invoking Flutter so the app reaches the host machine's backend.
For ADB-managed Android devices, including wireless Flutter targets exposed as `adb-..._adb-tls-connect._tcp` and plain Android serials, the launch scripts run `adb reverse` for the Supabase port and keep the loopback URL unchanged so the app can reach the host machine through the reversed tunnel. This requires Android platform-tools `adb`, or an explicit `ADB_BIN` override.

## Commit Guidance

- Keep commits meaningful and reviewable.
- Keep active implementation work off `main`; branch first, then open a PR back to `main`.
- Name working branches with the Conventional Branch pattern `<type>/<description>` and use lowercase, concise, hyphenated descriptions.
- Pair schema changes with policy and documentation updates.
- Pair architecture changes with ADRs.
- Avoid tool-specific document locations for repository-critical knowledge.
- If a product slice changes reader behavior, song catalog shape, or parser policy, update the corresponding spec, plan, and repo docs in the same change.

## Definition Of Done

- Behavior implemented
- Tests added or updated
- Relevant docs updated
- CI expectations met
- No critical decision left only in chat or tools
