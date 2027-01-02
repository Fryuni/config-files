# ZShutils

ZShutils is a personal Nix flake that manages NixOS machines and the shared Home
Manager environment for the `lotus` user. It brings system configuration, user
tools, custom packages, and encrypted secrets into one versioned repository.

The primary target is the `note` notebook. Shared modules also support a
remote-development server and cloud and Raspberry Pi images.

## How it fits together

[flake.nix](flake.nix) selects the package inputs and overlays, then composes each
machine from reusable modules:

- [nixos/](nixos/) provides the workstation baseline and notebook configuration.
- [servers/](servers/) provides shared server layers and host-specific modules.
- [nix-home/](nix-home/) provides the user environment, with desktop, terminal,
  development, and gaming modules selected by each configuration.
- [overlay/](overlay/) provides custom packages and access to alternate nixpkgs
  channels.

Secrets use agenix and agenix-rekey. The Nix modules are the source of truth for
exact packages and service settings; the [architecture guide](docs/architecture.md)
explains the composition and flake outputs. On `loem`, [CPAMP](docs/ai-tools.md#cpamp-1x-cutover)
uses a systemd credential to connect to the separately managed CLIProxyAPI
during migration. Its v2 state and rollback bundle live under `/var/lib/cpamp`.

`note` and `loem` use the reusable [machine backup module](nixos/modules/machine-backups.nix)
for hourly service captures and home backups every six hours into a shared restic
repository on Hetzner over SFTP on port 22; capacity monitoring runs `df` over SSH
on port 23. The pinned [Restic fork](https://git.fryuni.dev/Fryuni/restic) marks
completed snapshots with `tag --keep-original --add complete` under a shared
lock, allowing uploads from other machines to continue. Maintenance removes
the original snapshots without `complete` once they are older than seven days.
Before backups, monitoring, maintenance, and restore rehearsals, the runner removes
stale repository locks with restic's normal `unlock`, preserving active locks.
Each service module registers its own state directories,
capture method, and exclusions; the backup module aggregates NixOS and Home Manager
registrations. A separate systemd recovery service restarts paused services if a
backup job is killed. Restic reads registered files directly using literal file
lists and scoped exclusions; staging holds native database exports, recovery
artifacts and, until upload ends, the state of services that had to be paused. CLIProxyAPI and T3 Code remain online, with consistent SQLite
exports for T3 and accepted live-file races for associated state and request
exchanges. Forgejo and its runners also stay online: Forgejo is frozen for the
seconds needed to export a database snapshot and hard-link its tree into staging,
then Git pushes and CI continue while the dump and upload read that instant. Other writers requiring pauses are stopped one at a time, only while their own state is
copied into staging, and run again before upload; each pause has a configurable one-hour limit. A daily job on `loem` moves AI exchanges
settled for two days into the permanent corpus archive: retention-exempt restore
points in the same repository. Each file is deleted locally only after the new
restore point records it, and scheduled runs wait for an operator-run first
archive. Selected locked flake source inputs support offline recovery evaluation; the backup module declares their configured
checkouts as safe Git directories for root's Nix capture. Package builds use normal
network access. The dedicated SSH identity, repository password, and backup
notification token use agenix and host rekeying.
Backup jobs push their persisted status directly to VictoriaMetrics through its
portable Tailnet service; a separate five-minute heartbeat also retries delivery
without contacting the backup repository or interrupting captures.
See the [backup and recovery guide](docs/backups.md) for coverage, notifications,
retention, and rollout checks. The `machine-backups-coverage` flake
check verifies registrations against each machine's actual Home Manager output,
including coordination of Node-RED's service and configured git-sync writer.

Loem hosts Grafana at `https://grafana.loem.lferraz.dev` through the private
Tailnet Caddy proxy. VictoriaMetrics ingestion retains its independent Tailscale
service name, `victoriametrics.rudd-agama.ts.net`, so collectors do not depend on
the storage host's identity. Versioned dashboards cover fleet health, Tailnet
traffic, ingestion and hosted services, automated backup freshness and recovery
evidence, bare-metal server thermals and hardware, notebook hardware, and the shared Nix
cache. Grafana automation credentials use agenix and host rekeying. See
[metrics operation](docs/services.md#metrics) and the [coverage audit](docs/metrics-audit.md).

Loem also hosts Hollama at `https://chat.loem.lferraz.dev` through the private
Tailnet proxy, connected directly to its local CLIProxyAPI for model testing.
It needs no sign-in or server database: chats and settings stay in each browser's
local storage. See [Hollama operation and validation](docs/ai-tools.md#hollama).

Loem hosts Novelmaker, a novel-writing app with AI drafting, on demand at
`https://novelmaker.loem.lferraz.dev` through the private Tailnet proxy. It has no
sign-in, so the Tailnet is its only access control. See
[Novelmaker operation](docs/ai-tools.md#novelmaker).

Loem runs the Hermes Agent messaging gateway in a Docker container, using its local
CLIProxyAPI for models, with the Hermes Webapp at `https://hermes.loem.lferraz.dev`
through the private Tailnet proxy behind a username and password. On Matrix it answers
its owner as `@claw:lferraz.com`. On `note`, `send-hermes-credentials` pushes selected
Bitwarden credentials into Hermes's vault over the authenticated Webapp gateway.
Bia's separate Docker instance at `https://bia-bot.fryuni.dev` uses Loem's Cloudflare
Tunnel, its own login, data and provider, and a bridge that blocks Tailnet access. See
[Hermes operation](docs/ai-tools.md#hermes).

Loem also serves Fava on demand at `https://fava.loem.lferraz.dev` from the
`~/IsoWorkspaces/finances` Beancount repository synced across `note` and `loem`. See
[Fava](docs/services.md#fava).

`note` and `loem` serve personal JupyterHub instances on demand at
`https://jup.note.lferraz.dev` and `https://jup.loem.lferraz.dev` through the private
Tailnet proxy as systemd user services for `lotus`, with Python 3 and Bun (`cdp-kernel`)
kernels (both with DuckDB preinstalled for local and remote Parquet analysis) and no
idle timeout so they stay running once started until stopped manually. They sign
directly into `lotus`'s server behind the Tailnet (with same-origin-only proxy rules).
See [JupyterHub](docs/services.md#jupyterhub).

The Pi also runs a [gost](https://gost.run) proxy on port 8888 that speaks both HTTP and
SOCKS5, bound only to its Tailnet addresses, so individual apps can send requests from the Pi
without making it an exit node (for example `HTTPS_PROXY=http://rpi3:8888` or
`curl -x socks5h://rpi3:8888 …`). Any Tailnet peer that can reach it also gets the Pi's LAN and
Tailnet reach. Only gost's direct connections to the Pi's loopback are blocked (except the DNS
stub); services the Pi publishes on its Tailnet address, such as those behind Caddy, stay reachable.

All machines (`note`, `loem`, `gce-automation`, and `rpi3`) run a periodic
[auto-update service](nixos/modules/nix-auto-update.nix) every fifteen minutes (with two-minute
jitter) that polls `main` on `git.fryuni.dev/Fryuni/nix-files` via a treeless bare mirror. Each
system closure embeds its clean Git commit (or dirty marker) in
`/etc/nix-auto-update/revision.json`. On `note` and `loem`, [Home Manager](nixos/modules/home-manager.nix)
activates with NixOS for `lotus`. See the [one-time notebook migration](docs/maintenance.md#notebook-migration).
A host updates only when both the active system and boot profile are clean ancestors
of `main` and Forgejo CI passes. A dirty build or unmerged branch pauses updates
until switched back to `main`. After activation, devices with a [configured Gotify token](docs/secrets.md#automatic-update-notifications)
send one alert with their name, the commit, and which configurations they applied.
See [automatic updates](docs/maintenance.md#automatic-updates).

## Configurations

| Configuration | Platform | Purpose |
| --- | --- | --- |
| `note` | `x86_64-linux` | Workstation and notebook |
| `loem` | `x86_64-linux` | Hosted services and remote development |
| `gce-automation` | `x86_64-linux` | Google Compute automation image |
| `rpi3` | `aarch64-linux` | Raspberry Pi 3 B SD image an HTTP/SOCKS5 proxy on the tailnet |

Personal Forgejo jobs run on single-use Google Cloud Spot VMs. The flake
exports `packages.<system>.fj-bellows-image` for `x86_64-linux` and
`aarch64-linux`. Both images include databases, browsers, Docker and
[language toolchains](servers/loem/forgejo-actions.md#host-tools) for host
jobs. CI validates both images on native workers for pull
requests and publishes changed images on `main`. Each worker gets a six-hour
Cubby token for Nix cache reads and uploads. CI and the Bellows controller
use separate keys for the same `croct-dev` service account. Raspberry Pi
validation runs on ARM64. See the
[runner labels and first deployment](servers/loem/forgejo-actions.md) for
cloud setup, credentials and initial image seeding. Codeberg and git.gay
still run locally on `loem`.

## Working with the configuration

Use Nix with flakes enabled and direnv; the repository's `.envrc` loads the flake
environment. From the repository root:

```bash
direnv allow
nix run .#build      # Build the notebook Home Manager configuration
nix run .#os-build   # Build the notebook NixOS configuration
nix run .#diff       # Inspect home environment changes
nix run .#os-diff    # Inspect system changes
```

These commands build or inspect changes without applying them. See
[maintenance and validation](docs/maintenance.md) for other hosts, checks,
formatting, and dependency updates.

The Bun scripts in [common/shellscripts/](common/shellscripts/) are installed in
`~/.local/bin` without their extensions. With `fj` and `gh` authenticated,
`fj-to-github <forgejo-host>/<owner>/<repo> <github-owner>/<repo>` configures an
SSH push mirror and a writable GitHub deploy key. `fj-fork [--square]
<github-owner>/<repo>|<gitlab-url> [forgejo-host]` creates an upstream pull mirror in the
`mirror` namespace and forks it under your Forgejo account; with `--square`, it
also forks upstream on GitHub and push-mirrors your Forgejo fork to your GitHub
fork. New forks on both hosts keep only the default branch. An `https` URL on any
host other than `github.com` is treated as a GitLab project and uses an
authenticated `glab` instead of `gh`; its `--square` fork gets a writable deploy
key and an unprotected default branch so the push mirror can update it.
The default Forgejo host is `git.fryuni.dev`; rerunning either script resumes a
partial setup. Push mirrors sync on commits and every eight hours.
Private sources require private targets, including existing upstream pull mirrors.

`nh` provides build progress and a package delta for the combined NixOS and home environment.
The `nix-output-monitor` flake check replays log events to verify compatibility
with Determinate Nix and preserve build and download reporting.
The `metrics-dashboards` check runs dashboard queries in a disposable VictoriaMetrics
instance to verify collection gaps and restore evidence from another machine.
The `recordings` check exercises the audio and screen recording toggle, status,
media pause/resume, clipboard, and 5-file rotation scripts using simulated capture and desktop tools.

## Project templates

Initialize a new project directly from this flake:

```bash
# Convex backend with a SvelteKit client on Cloudflare Workers, pnpm, and Nix
nix flake init -t git+https://git.fryuni.dev/Fryuni/nix-files#convex

# Rust SpacetimeDB module with the CLI and Rust WebAssembly toolchain
nix flake init -t git+https://git.fryuni.dev/Fryuni/nix-files#spacetimedb

# TypeScript SpacetimeDB module with a SvelteKit client on Cloudflare Workers
nix flake init -t git+https://git.fryuni.dev/Fryuni/nix-files#spacetimedb-sveltekit
```

All project templates include a flake, `.envrc`, Forgejo Actions for PR tests
and `main` deployment, and usage instructions. The SvelteKit templates
(`convex` and `spacetimedb-sveltekit`) also deploy their client to Cloudflare
Workers and create a backend and client preview for each PR, deleted when the
PR closes. The template READMEs document their required Forgejo
secrets. Dependency lockfiles and generated code are created on first use and
are not committed to this repository. The existing `basic` template remains
available as `#basic`.

## Documentation

| Topic | Guide |
| --- | --- |
| Module composition, machines, users, and flake outputs | [Architecture](docs/architecture.md) |
| Builds, checks, package updates, and CI | [Maintenance and validation](docs/maintenance.md) |
| Encryption, host identities, and rekeying | [Secrets](docs/secrets.md) |
| Backup policy, operation, service coverage, and recovery | [Backups and recovery](docs/backups.md) |
| Desktop sessions, shell display access, and tray icons | [Notebook desktop](docs/desktop.md) |
| Forgejo, Actions runners, Executor, metrics, and private networking | [Hosted services and Tailnet access](docs/services.md) |
| T3 Code, Hollama, Novelmaker, Hermes, Claude Code, and Herdr configuration | [AI tools](docs/ai-tools.md) |
| Cache authentication, upload queues, and telemetry | [Shared Nix cache](docs/nix-store-cache.md) |
