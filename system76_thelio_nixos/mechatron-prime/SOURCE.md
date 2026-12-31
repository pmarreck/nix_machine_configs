# Mechatron Prime vendored source

The vendored runtime files enumerated by `../test-mechatron-prime-integration`
under `nixos/`, `scripts/`, `ops/`, and `assets/mechatron-prime/`
are copied byte-for-byte from
`pmarreck/mechatron-prime` commit
`76235ec`.

The scheduler, runtime-budget helpers, control/queue CLI, shared package
definitions, operations-page changes and the probe module they depend on are
updated from source commit
`541496e3aa14` (worker startup, coordinator start limit and legacy-migration busy
timeout fixes on top of `ad0f565d5d7f8996bf03c8fd4d5fd0620a904410`). Unrelated receiver, probe and asset
files retain the baseline above. The integration check records each file's
actual digest so this scoped update does not imply a complete source refresh.

The activation change policy (`stopIfChanged = false` on the webhook receiver,
badge server, ops console, operator route and provisioner) is updated from
source commit `44eb1c1` so an interrupted switch cannot leave those services
stopped; the receiver file keeps its baseline badge MIME-type divergence and
the provisioner copy under `../mechatron-prime-provision/` carries the same hunk.

The operator control script (`scripts/mechatron-prime-control`) is updated from
source commit `a2201be8b2a9`, which adds `retry --project P --commit SHA` for
commits whose run stopped before the source was fetched; the pinned digest
follows that commit.

The worker and its policy library (`scripts/worker.bash`, `scripts/policy.bash`)
are updated from source commit `c3877d05f3d1`, which retries a source fetch
once after its own hang bound fires and logs lane stall snapshots for each
failed attempt; both pinned digests follow that commit.
The worker is then updated from source commit `af9784a`, which keeps a garbage-
collection root on the newest green output of each repository, branch and
target; its pinned digest follows that commit.

The worker, policy library and worker module are then updated from source
commit `e2cbfe4`, which repacks the worker's ref-less Nix fetcher cache with
`git repack --geometric=2 -d` between jobs once it holds 50 packs, under a
lease that keeps a repack from running under another lane's fetch. The
module names the cache directory, which enables the maintenance.

The worker, ledger library, history CLI and ops ledger projection and renderer
are then updated from source commit `7a26eb4`. Each CI run reports its targets
with their own outcomes in `/ops/ci-log.json`, the CI projection's recent runs
and `mechatron-ci log`; targets after a failed or stopped one are recorded as
`skipped` (ledger schema version 3, a table rebuild on the worker's first
start); and each run log ends with a result block.

The ops process adapter, policy library and worker are then updated from
source commit `378eeb7`. The adapter reports a command's real exit status
(LuaJIT's default mode returned success from every popen close, so failed ops
actions showed as done), and a commit with no target manifest, or one listing
no targets, publishes a gray `UNCONFIGURED` badge instead of `FAILING`.

The queue claim library is then updated from source commit `abaa153`: a lane's
claim takes the superseded commits of the build it selects (same repository
and branch) into the same batch, ahead of the build, so their verdicts no
longer wait behind every later build of a frequently pushed branch.

The queue claim library and policy library are then updated from source commit
`64c2cfd`: the queue keeps arrival order and stores no superseded marks, so a
claim can no longer read a branch's moved-up newest commit as its oldest and
supersede it, which had left a branch's newest commit unbuilt.

Run `../test-mechatron-prime-integration` from this directory (or
`./system76_thelio_nixos/test-mechatron-prime-integration` from the repository
root) before committing an integration update. The check pins every vendored
runtime file's SHA-256 digest and the three stable module-import wrappers.
It does NOT pin file modes: a clobbered executable bit passes every hash.

The worker, queue and control components, package definition and associated
provenance and cache-policy scripts are updated from source commit `5cb169f`.
The direct build-budget admission helper matches the worker's admission helper;
both use the new root-owned admission directory. The integration test checks
their equality. The historical receiver MIME-type divergence remains intact.
This source update is not evidence that any host configuration was activated.

Update the source repository first, obtain a green source commit, then update
all vendored files and their recorded digests together. Do not patch the vendored
implementation independently; that would split the source of truth.

The worker, ledger, ops module, package set, and runtime-approval CLI
(`nix/packages.nix`, `nixos/worker.nix`, `nixos/ops.nix`, `scripts/worker.bash`,
`scripts/status_store.bash`, `scripts/mechatron-runtime.bash`,
`scripts/runtime_approvals_edit.bash`, `scripts/resource_accounting.bash`,
`scripts/resource_pmu.c`) are updated from exact-commit CI-green source commit
`5424f0a982b9` (ledger commit verification and mirror-hole reconciliation,
legacy Herdr TUI user-service retirement, 4096 shared CI slice `TasksMax`,
`mechatron-runtime` CLI, and default-off observe-only CI lane resource
accounting). The baseline receiver MIME-type divergence remains intact.

- `5c51eac2e0e5f05ae68358d5b7699397b978af3a` (2026-12-25): batched single-eval multi-target CI worker (`scripts/target_batch.bash`, `scripts/worker.bash`, `nix/packages.nix`).
- `1d67a7c00a56` / `cbfd7863780d` / `1bf1b7aecd61` / `79cfeec15afc` (2026-12-29): CI slice `CPUQuota=800%`, `MECHATRON_PREFETCH_TIMEOUT_SECONDS=300`, `restartIfChanged=false` on `mechatron-prime-worker` coordinator and lanes (`nixos/worker.nix`, `scripts/worker.bash`), SQL-pushed CI history filters and `sqlite3 -bail -cmd '.timeout 4000'` busy timeout for ops ledger reads (`ops/app.lua`, `ops/router.lua`, `ops/server.lua`, `ops/system.lua`), and `fsearch-update` throttling/pause + healthy-when-disabled ops classification (`nixos/ops.nix`, `ops/live.lua`). The baseline receiver MIME-type divergence remains intact.
- `94a06818f64f` (2026-12-31): raise `mechatron-prime-ci.slice` limits for the dedicated 128-thread CI host (`CPUQuota=6400%`, `MemoryHigh=12G`, `MemoryMax=16G`, `TasksMax=8192` in `nixos/worker.nix`). The baseline receiver MIME-type divergence remains intact.
