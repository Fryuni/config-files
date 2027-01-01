# Maintenance and validation

[Project overview](../README.md) · [Architecture](architecture.md)

Run local commands from the repository root. The `.envrc` enables nix-direnv; allow it
with `direnv allow`, or prefix a command with `direnv exec .` to use the flake
environment.

## Build and inspect changes

The apps in `commands.nix` provide local build and diff helpers:

```bash
nix run .#build      # Build the embedded home for note
nix run .#os-build   # Build NixOS for note
nix run .#diff       # Compare the notebook home environment
nix run .#os-diff    # Compare the notebook system
```

These commands do not activate a configuration. Build another host by selecting its
flake output, for example:

```bash
nix build .#nixosConfigurations.loem.config.system.build.toplevel --no-link
```

New files must be staged with `git add <file>` before Nix flake commands can see them.
Build and inspect the affected output before applying changes; activation is a separate
user step.

## Notebook migration

The old updater waits for a separate Home Manager CI job that no longer runs.
Make the first change manually on `note` as `lotus`, from a clean checkout of
the green `main` commit. Keep a terminal open and save work before testing.

You can drive the full process step by step with
`common/scripts/migrate-note-home-manager.sh`, run repeatedly from the
repository root on `note`. It stores state outside the repo at
`${XDG_STATE_HOME:-$HOME/.local/state}/note-home-manager-migration/state.env`
so progress persists across i3 re-login and reboots:

```bash
common/scripts/migrate-note-home-manager.sh          # advance one step
common/scripts/migrate-note-home-manager.sh status   # inspect current state
common/scripts/migrate-note-home-manager.sh rollback # guide/run rollback
```

The manual steps performed by the script are:

1. Pause automatic updates using a runtime drop-in condition on
   `nix-auto-update.service` (which stays active across `os-test`/`os-switch`
   reloads, unlike a runtime mask under `/run/systemd/system` that is shadowed
   by `/etc/systemd/system`), stop the timer, and wait for any active update to
   finish. Run `nix run .#os-diff` and `nix run .#diff`, confirm a recent
   backup, check `home-manager generations`, record the current system
   generation, and pin the home generation for rollback.

   ```bash
   sudo install -D -m 644 /dev/stdin /run/systemd/system/nix-auto-update.service.d/99-migration-pause.conf <<'EOF'
   [Unit]
   ConditionPathExists=!/run/note-home-manager-migration.pause
   EOF
   sudo touch /run/note-home-manager-migration.pause
   sudo systemctl daemon-reload
   unit_path="$(busctl call --json=short org.freedesktop.systemd1 /org/freedesktop/systemd1 \
     org.freedesktop.systemd1.Manager LoadUnit s nix-auto-update.service | jq -er '.data[0]')"
   busctl get-property --json=short org.freedesktop.systemd1 "$unit_path" \
     org.freedesktop.systemd1.Unit Conditions | jq -e 'any(.data[]; .[0] == "ConditionPathExists" and .[2] == true and .[3] == "/run/note-home-manager-migration.pause")'
   sudo systemctl stop nix-auto-update.timer
   systemctl is-active nix-auto-update.service  # wait for inactive
   nixos-rebuild list-generations
   nix-store --add-root "$HOME/note-home-before" --realise \
     "$(realpath -e "${XDG_STATE_HOME:-$HOME/.local/state}/home-manager/gcroots/current-home")"
   test -x "$HOME/note-home-before/activate"
   ```

2. Stop if the pin failed or points to the wrong generation. Run
   `nix run .#os-test`. This changes live services and home files while keeping
   the boot default. Home Manager moves packages to `/etc/profiles/per-user/lotus`
   and removes the old `home-manager-path` package. Leave the user profile and
   standalone generations intact. If activation reports a file collision, inspect
   and back up that file before retrying.

   ```bash
   systemctl status home-manager-lotus.service
   journalctl -b -u home-manager-lotus.service
   test -x ~/.hm-xsession
   test -r ~/.config/agenix/nix-access-tokens
   systemctl --user status syncthing.service node-red.service
   systemctl --user --failed
   ```

3. If healthy, run `nix run .#os-switch` from the same commit. Check the service
   again and log back into i3 to refresh the session environment. Resume updates
   by removing the runtime pause marker and drop-in, reloading systemd, and
   starting the timer:

   ```bash
   sudo rm -f /run/note-home-manager-migration.pause \
     /run/systemd/system/nix-auto-update.service.d/99-migration-pause.conf
   sudo systemctl daemon-reload
   sudo systemctl start nix-auto-update.timer
   ```

   Verify the timer and a fresh boot before removing the rollback link with
   `unlink ~/note-home-before`. Future changes use `os-test` and `os-switch`
   for both layers. The standalone `switch` and `activate/note` apps are retired.

**Rollback across the migration boundary.** After a test only, reboot into the
unchanged default. After a switch, restore the recorded pre-migration
generation `<gen>` as both the live system and boot default:

```bash
sudo nix-env -p /nix/var/nix/profiles/system --switch-generation <gen>
sudo /nix/var/nix/profiles/system/bin/switch-to-configuration switch
```

If you instead booted generation `<gen>` from the boot menu, run
`sudo nix-env -p /nix/var/nix/profiles/system --switch-generation <gen>` and
`sudo /nix/var/nix/profiles/system/bin/switch-to-configuration boot` so the
next boot does not reactivate embedded Home Manager. Once the old system and boot default are active, run
`~/note-home-before/activate` as `lotus` from a TTY before starting i3. The old
system alone cannot restore the standalone home. Check the user services again.
Any runtime pause files under `/run` clear on reboot; if you rolled back without
rebooting, remove `/run/note-home-manager-migration.pause` and
`/run/systemd/system/nix-auto-update.service.d/99-migration-pause.conf`, run
`sudo systemctl daemon-reload`, and restore `nix-auto-update.timer` to its
pre-migration state (stop it first if it was originally inactive).

## Formatting

```bash
nix fmt .           # Format Nix files with alejandra
nix run .#fmt       # Run statix fix, then alejandra
```

## Dependency updates

```bash
just update                 # Update flake inputs, overlay packages, and container image pins
just update-flake           # Update flake.lock only
just update-overlays        # Update registered overlay packages
just update-images          # Re-pin container images that follow a registry tag
just update-package <name>  # Update one package or family
```

The update recipes and package updaters can stage files and create commits. Use the
no-commit updater commands below when reviewing candidate package changes.

### Package registry and updaters

All custom overlay package updates derive from `overlay/registry.nix`; there is no
hand-maintained package list anywhere else:

- `just update-overlays` dispatches every registry entry that declares an update
  strategy, in deterministic name order, aborting on the first failure.
- `just update-package <name>` (or `overlay/update.sh <name>`) dispatches a single entry
  for targeted maintenance or diagnosis.
- Registry entries pick one of three strategies: ordinary `nix-update` against
  `packages.x86_64-linux` using short package names (full argument flexibility), a
  specialized family updater (`overlay/pulumi/update.sh`,
  `overlay/rustPackages/update.mjs`), or no automatic updater for intentionally pinned
  packages. Short names also become the update commit subjects, without rewriting
  commits.
- Adding an ordinary package means dropping `<name>.nix` into `overlay/packages/` and
  adding one registry entry; exposure and update dispatch follow automatically.
- `just update-package forgejo` and `just update-package restic` pin each fork on
  `git.fryuni.dev` to the latest commit of its tracked branch (`forgejo` and `master`),
  then refresh the source and dependency hashes. They do not select release tags.
  restic uses nix-update's branch mode. forgejo goes through `overlay/update-fork.sh`,
  which keeps the existing version prefix: the fork carries upstream's backport tags,
  and nix-update would take the prefix from whichever release line tagged last. Run
  `overlay/update-fork.sh <name> <branch> <file> --no-commit` (arguments as in the
  registry entry) to update a pin without committing.
- `just update-package vite-plus` selects the latest stable GitHub release, refreshes
  all supported binary hashes and the npm lockfile/dependency hash, and builds the
  candidate before replacing the package files and committing them as
  `vite-plus: {old} -> {new}`. If GitHub's latest release has a prerelease tag (even
  when marked stable), the updater searches paginated release history for a stable tag,
  excluding drafts and prereleases. Unchanged releases are skipped. It also runs through
  `just update`; use `overlay/packages/update-vite-plus.py --no-commit` to review an
  update without staging or committing it.

### Container image pins

`just update-images` runs `servers/update-image-pin.sh <file> <tag>` for each image
that follows a registry tag: it reads the single `<image>@sha256:...` reference in that
file, resolves the tag's current digest, rewrites the reference and commits the change.
Only Hermes is enrolled; an image joins by adding its line to the recipe. Images pinned
to a chosen release, such as Hollama, stay out.

### Package inputs

- `gws` (Google Workspace CLI) and `fh` (FlakeHub CLI) come from nixpkgs rather than
  their upstream flakes, whose package definitions use deprecated `stdenv.isLinux` /
  `stdenv.isDarwin` aliases and emit evaluation warnings.
- The shared Tailscale module uses `pkgs.master.tailscale`; update it through the
  `nixpkgs-master` flake input.

## Continuous integration

Forgejo Actions automate maintenance on ephemeral NixOS runners. The workflows live
in `.forgejo/workflows/`.

- `runner-images.yml` checks both [runner image families](../servers/loem/forgejo-actions.md)
  on every push to `main` and publishes only changed Nix outputs. The
  `runner-image-publisher` flake check exercises publication and cleanup offline.

- Pull requests and pushes to `main` build the `rpi3` NixOS toplevel on
  `gce-arm64-16`. The `gce-x86-16` pool builds the `note` and `loem` NixOS configurations
  including Home Manager, and all `x86_64-linux` flake checks,
  including reusable-module checks and offline Vite+ updater regression tests. The
  workflow currently omits `gce-automation`.
- On pull requests, the `loem` and `rpi3` jobs also build the native worker image
  and verify that the archive contains `disk.raw` without using GCP credentials.
- On pull requests, each configuration job also builds the same output from the current
  tip of the base branch (fetched shallowly by revision, like `actions/checkout`, so the
  paths match the branch's own CI builds) and keeps one PR comment per configuration up to date. The
  comment, rendered by `.forgejo/closure-diff.sh`, has the `dix` package diff (added,
  removed, updated, and changed packages) and a unified diff of the text files in the
  output with store hashes masked; package environments (`sw`, `etc/profiles`,
  `home-path`), firmware, and kernel modules are left to `dix`. Each section is truncated
  at 50,000 characters. Comments use the job's automatic token, so fork PRs, which get a
  read-only token, fail this step without failing the job.
- A weekly and manually dispatched update workflow runs `just update` from `main`.
  Serialized runs force-push the existing update PR branch, or create
  `automation/update-dependencies` and a PR when needed. It reuses branches from the
  previous per-run naming scheme, closes duplicate update PRs, and closes stale update
  PRs when there are no changes.
- Update PRs are then scheduled for a rebase-then-fast-forward auto-merge (the `rebase`
  style) that lands once every check succeeds, deleting the branch afterwards. That
  style creates no commit of its own, so no merge title or body is sent. The workflow
  first waits for the pushed head to leave the conflict-checking state and for its
  commit statuses to appear, because the Forgejo fork treats a commit with no workflow
  runs as ready to merge; scheduling earlier could merge before CI starts. An
  already-scheduled PR is not an error, and the workflow fails rather than leaving a PR
  unscheduled.
- Publication uses a short-lived OIDC JWT for Git and API authentication, following the
  [Authorized Application example](https://git.fryuni.dev/Fryuni/llm-agents.nix/src/branch/main/.forgejo/workflows/update.yml).
  The repository Actions variable `TOKEN_AUDIENCE` identifies the application audience.
  The application must allow this repository, `.forgejo/workflows/update.yml`,
  `refs/heads/main`, and the `schedule` and `workflow_dispatch` events, with repository
  and pull-request write access. Checkout persists no credentials, and the publication
  JWT is minted after the updaters finish; `UPDATE_FORGEJO_TOKEN` is no longer used. The
  update step receives the `READ_ONLY_GITHUB_TOKEN` Actions secret as `GITHUB_TOKEN` for
  authenticated GitHub API requests to reduce rate limiting.

## Automatic updates

Every managed machine (`note`, `loem`, `gce-automation`, and `rpi3`) runs
`nix-auto-update.timer` every fifteen minutes (`*:0/15` with `RandomizedDelaySec = "2min"`
and `Persistent = true`).

- Each NixOS closure embeds its applied commit in `/etc/nix-auto-update/revision.json`
  (and `system.configurationRevision`), marking dirty or non-Git builds as `dirty: true`.
- On each tick, `common/nix-auto-update/runner.py` checks both `/run/current-system`
  and `/nix/var/nix/profiles/system`.
  If any tracked target is missing, dirty, or not an ancestor of `origin/main` in the
  treeless Git mirror (`/var/lib/nix-auto-update/repo.git`), the run skips all updates so
  local `nixos-rebuild test`/`boot`/`switch` experiments are never
  overwritten.
- Before building, the runner queries the Forgejo combined commit-status endpoint for the
  target `main` commit and defers until `state == "success"` with at least one status and
  every host-specific `Validate` push context (`services.nixAutoUpdate.ci.requiredContexts`)
  reporting `success`.
- Builds use `git+https://git.fryuni.dev/Fryuni/nix-files.git?rev=<sha>&shallow=1` to
  match `.forgejo/workflows/validate.yml` shallow checkouts and maximize binary cache hits
  from `https://nix-cache.fryuni.dev`. On both interactive hosts, Home Manager is part of the system build.
- Each NixOS activation sends one Gotify notification with the device name,
  branch, short commit SHA, and successful activation. Delivery failures are
  logged without retrying or failing the update. See [Gotify setup](secrets.md#automatic-update-notifications).
- Inspect status or run manually with:

```bash
systemctl list-timers nix-auto-update.timer
journalctl -u nix-auto-update.service
sudo systemctl start nix-auto-update.service
```

## Choosing validation

Prefer the narrow output that matches the change:

- Evaluate or build `nixosConfigurations.<machine>.config.home-manager.users.lotus.home.activationPackage` for Home Manager-only
  changes.
- Evaluate or build the affected `nixosConfigurations.<machine>` output for host
  changes.
- Run the relevant `checks` entry when changing a reusable module covered by `tests/`.
- Run `nix build .#checks.x86_64-linux.metrics-dashboards` for current-status
  freshness and cross-host restore evidence queries in isolated VictoriaMetrics.
- Run `nix build .#checks.x86_64-linux.nix-output-monitor` for `nh` progress
  compatibility. The overlay backports upstream handling of unknown activity and
  result types from [nom PR #321](https://github.com/maralorn/nix-output-monitor/pull/321)
  until the fix reaches nixpkgs. The replay also verifies build logs and download
  reporting, and that malformed known events still produce errors.
  The override asserts version `2.2.0`, so an upstream version change requires
  reviewing whether the patch is still needed before updating or removing the assertion.
- Run `nix build .#checks.x86_64-linux.vite-plus-updater` for the Vite+ updater, or
  `python3 -B tests/vite-plus-updater.py` for a fast offline replay without Nix.
- Run `nix build .#checks.x86_64-linux.nix-auto-update-module`,
  `nix build .#checks.x86_64-linux.nix-auto-update-coverage`, and
  `nix build .#checks.x86_64-linux.nix-auto-update-runtime` to verify the auto-update
  module options, fleet wiring, and isolated runtime gating (Git ancestry, dirty/branch
  skips, coupled Home Manager gating, CI status gating, and pre-build abort behavior).
- Run `nix build .#checks.x86_64-linux.machine-backups-module` for evaluated backup
  module behavior, `nix build .#checks.x86_64-linux.machine-backups-coverage` for
  actual `note`/`loem` registrations (including embedded Home Manager),
  and `nix build .#checks.x86_64-linux.machine-backups-runtime` for isolated capture, database recovery and restic operations. See the
  [backup guide](backups.md) for production rollout checks.
- Use the diff helpers to inspect prospective system or Home Manager changes before
  applying them.

## Documentation

Keep the [README](../README.md) overview current when machine definitions, users, module
composition, flake outputs, secrets, or validation workflows change. Put
feature-specific settings and operational detail in the relevant topic guide, and use
the Nix modules as the source of truth for exact configuration.
