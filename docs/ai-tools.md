# AI tools

[Project overview](../README.md) · [Architecture](architecture.md)

The shared terminal AI configuration lives in `nix-home/terminal/ai.nix` and is used by
the notebook and interactive-server Home Manager layers. The tools come from the pinned
`llm-agents` flake input, with local wrappers and configuration where needed.

## T3 Code

The notebook's Home Manager UI module installs `llm-agents.t3code-desktop` from the same
pinned `llm-agents.nix` flake as the CLI and backend.

In the notebook's i3 session, `Super+T` focuses an existing T3 Code Desktop window
on any workspace, or launches the desktop app when no matching window is open.

`note` and `loem` import `nixos/modules/t3code.nix`. It runs `llm-agents.t3code`'s
`t3 serve` as `lotus`, restarting on exit. On hosts with X enabled (`note`), it is a
systemd user service attached to `graphical-session.target`: it starts with the desktop,
inherits its display and authentication environment, and stops at graphical logout. T3
and its tools therefore have local desktop access even when the client connects
remotely. A new graphical login starts it with fresh credentials. On headless hosts
(`loem`), it remains a boot-enabled system service without requiring a login session.
Both forms use `/home/lotus` for their working directory and home, retaining T3's
default per-user state and provider credentials; PATH includes the user's Nix profiles
and system tools.

The backend binds only to `127.0.0.1:3773`. The existing tailnet DNS, certificates, and
Caddy proxy expose the `t3` alias at `https://t3.note.lferraz.dev` and
`https://t3.loem.lferraz.dev` with `cors = false` (omitting Caddy's custom CORS headers
and preflight shortcut); no public backend port or separate Tailscale Serve
configuration is added. T3's own pairing/authentication remains enabled. Inspect startup
and pairing details with `journalctl --user -u t3code.service` on `note`, or
`journalctl -u t3code.service` on `loem`. After applying the configuration, the user
service starts on the next graphical login, or with
`systemctl --user start t3code.service` from the active desktop.

## CLIProxyAPI

`servers/loem/cli-proxy-api.nix` runs CLIProxyAPI on `127.0.0.1:8317`, and
`servers/loem/cpa-manager-plus.nix` runs CPA Manager Plus on `127.0.0.1:18317`.
The private Tailnet Caddy proxy publishes each on its own hostname, without
path-specific routing: `https://llm.loem.lferraz.dev` is the API only, and
`https://llm-manager.loem.lferraz.dev/cpamp-admin` opens the migrated CPAMP
console. CPAMP runs its native user-mode manager and ingress under the existing
service account. CLIProxyAPI stays external on loopback. Its fork must report
the upstream release in the management version header. Check the upstream tag
when changing the fork revision in `servers/loem/cli-proxy-api.nix`.

### CPAMP 1.x cutover

Confirm a recent machine backup and allow space for the full history copy,
rollback bundle and scratch files. The first start stops at any failed check.
With the old manager stopped, `cpampctl migrate-from-v1` copies
`/var/lib/cpa-manager-plus` into `/var/lib/cpamp/data`, reconciles history,
then checks the external CPA using its systemd management credential. Keep
CLIProxyAPI running with a working client key and model. Requests during the
migration can outlive the usage queue retention window.

Machine backups now cover `/var/lib/cpamp`, including the instance configuration,
`data.key` and `backups/v1`. Keep the original directory intact. If migration
fails, inspect `journalctl -u cpa-manager-plus` and correct the reported problem
before restarting. Never run both collectors together. Before reverting after
v2 has started, stop the manager and check for v2-only usage as the service user.

```sh
cd /var/lib/cpamp
bin/cpamp upgrade rollback-check --legacy /var/lib/cpa-manager-plus --target "$PWD/data" --bundle "$PWD/backups/v1"
```

Preserve the complete v2 state before reverting to the old generation and its
original 1.x directory. On a fresh machine without a legacy directory, the
private `/var/lib/cpamp/setup.txt` contains the first-run handoff link.

## Hollama

`servers/loem/hollama.nix` runs [Hollama](https://github.com/fmaclen/hollama)
0.36.0 from its upstream container image, pinned by multi-architecture digest.
The container listens on `127.0.0.1:3080` through Docker's loopback port binding;
the private Tailnet Caddy proxy publishes it at `https://chat.loem.lferraz.dev`.
It has no sign-in, database, or persistent volumes and runs with a read-only
container filesystem. Conversations, connection settings, and preferences live
in each browser's `localStorage`, surviving page reloads and container restarts.
Clearing site data removes that browser's history; use Hollama's import/export
controls to keep or move it.

The root page in `common/hollama/index.html` seeds a CLIProxyAPI connection on
first visit and verifies model discovery before opening the chat interface.
It preserves existing browser connection settings. Browser requests to `/v1/*`
are proxied directly to `http://127.0.0.1:8317`, including `/v1/models`. This
keeps the API on the same origin as the UI without CORS configuration. CLIProxyAPI currently
needs no client key; Hollama supplies its non-secret SDK placeholder. No model
filter is configured, so all proxy models can be selected, including newly added
ones after model discovery refreshes.

Hollama supports text, vision, and streamed reasoning responses. Its OpenAI-compatible
chat path sends the selected model and message history with streaming enabled;
advanced sampling controls are currently specific to Ollama. It provides no
function/tool-calling workflow. The interface is suited to quick conversational
proxy checks rather than exhaustive endpoint conformance tests.

There is no Hollama state to register for machine backups. CLIProxyAPI's separate
request/exchange retention remains governed by its own configuration. Any old
`/var/lib/open-webui` data is left untouched; the OpenWebUI service is no longer
part of the host configuration.

Build before the separate user activation step:

```bash
nix build .#nixosConfigurations.loem.config.system.build.toplevel --no-link
```

After activation, validate on `loem`:

```bash
systemctl is-active cli-proxy-api.service docker-hollama.service
curl --fail http://127.0.0.1:3080/api/metadata
curl --fail https://chat.loem.lferraz.dev/v1/models
journalctl -u docker-hollama.service -u cli-proxy-api.service --since '10 minutes ago'
```

From a Tailnet-connected browser, open the chat URL and check that it goes straight
to the interface without sign-in. Select a model and send a short prompt. Verify
that its response streams and the exchange appears in CPA Manager Plus at
`https://llm-manager.loem.lferraz.dev`. Reload the page and confirm the
conversation remains in that browser. Start a new chat after adding a proxy model to refresh discovery.
Model discovery alone does not prove inference works.

## Novelmaker

`servers/loem/novelmaker.nix` runs [Novelmaker](https://github.com/maniesoft/Novelmaker-public),
a novel-writing app with AI drafting inside the manuscript, as an on-demand `novelmaker`
system service on `loem`. It listens on `127.0.0.1:3210` (Grafana owns upstream's
default port 3000) and the private Tailnet Caddy proxy publishes it at
`https://novelmaker.loem.lferraz.dev`, starting `novelmaker.service` on the first
request and stopping it after 15 minutes of inactivity.

Novelmaker is built for one person on localhost: it has no sign-in, and its
database stores AI provider API keys in plain text. Anyone who can reach the
Tailnet hostname can read and change the manuscripts and those keys, so access
control is the Tailnet's. The service runs as its own user with a read-only
system and no access to home directories, because the interface can point the
database and backup folders at any path. "Data → Quit Novelmaker" stops the
service until the next request starts it again.

The package (`overlay/packages/novelmaker.nix`) follows upstream's `main` branch,
which has no releases, and runs upstream's tests during the build. It uses
Node.js 22: better-sqlite3 aborts on Node.js 24.

Everything lives in `/var/lib/novelmaker`: the SQLite database, upstream's own
backup copies, and `config.json`. The service backup captures the directory with
online SQLite exports while the service keeps running, so the editor's autosaves
are not interrupted. Provider keys and models are configured in the app
(Settings → AI providers), not in this repository.

The in-app translation editor cannot save: it writes into the read-only program folder.

## Hermes

### Bia’s public Webapp

Loem runs `bia-hermes` from the same pinned image with only `/var/lib/bia-hermes`
mounted. It starts without Matrix or model credentials. Sign in as `bia` at
`https://bia-bot.fryuni.dev` and configure a public model provider in the Webapp.
Retrieve just the password with
`agenix -d secrets/loem/bia-hermes-env | grep '^HERMES_DASHBOARD_BASIC_AUTH_PASSWORD='`.
Keep the signing secret private. Rotate credentials using the rekey procedure below
with `bia-hermes-env`. Loem’s service backup captures `/var/lib/bia-hermes`
separately as `bia-hermes`, using online SQLite exports while the gateway runs.
The backup includes Bia’s conversations and provider credentials.

Pulumi attaches the proxied DNS record to Loem's existing tunnel. Cloudflared
connects to `172.30.91.2:9120` directly from the bridge gateway. Docker publishes
no port. Before each start, `docker-bia-hermes.service` installs
`servers/loem/bia-hermes.nft`. It allows replies to the host and outbound public
IPv4 via `enp0s31f6`. The bridge blocks connections to the host, private networks,
other containers and Tailnet routes. Run `tests/bia-hermes-network.sh` as root
with nft, ip, ping and util-linux available to exercise the policy in disposable
network namespaces.

### Personal gateway

`servers/loem/hermes.nix` runs the [Hermes Agent](https://hermesagent.com/docs/user-guide/docker)
messaging gateway (`gateway run`) on `loem` as the `hermes` Docker container through
`virtualisation.oci-containers`, pinned by the multi-arch index digest of `:latest`.
`just update-images`, part of `just update` and so of the weekly update workflow,
moves the pin to the current digest.

The gateway serves the Webapp on container port 9120, published only on
`127.0.0.1:9120`. The private Tailnet Caddy proxy exposes it at
`https://hermes.loem.lferraz.dev`, keeping the browser's Host and Origin, which the
Webapp checks against `webapp.public_url`. Caddy reaches the container from the default
bridge's gateway, `172.17.0.1`, listed in `dashboard.trusted_proxies` so that its
forwarded protocol and client address are trusted. A Webapp reachable beyond the
container's loopback refuses to start without a sign-in provider, so it uses the
username and password in the environment secret below. Anyone who signs in acts as the
single owner, with the agent's terminal and file tools inside the container.

Everything lives in `/var/lib/hermes`, mounted at `/opt/data` and owned by the image's
runtime user (UID 10000): `config.yaml`, sessions, memories, skills and the SQLite
databases. On the first start the service seeds `config.yaml` with the Webapp settings
above, a custom provider at `https://llm.loem.lferraz.dev/v1` (CLIProxyAPI) and the
model `claude-fable-5-2`.
Hermes owns the file afterwards, so later changes are made in place, for example with
`sudo docker exec -it hermes hermes model`; the seed is not applied again. The
container uses Tailscale's resolver (`--dns=100.100.100.100`), which answers the proxy
name and public names alike, whether or not Tailscale was up when it was created.
The container mounts `loem`'s CA bundle read-only so HTTPX, Requests and Node trust
both public and tailnet services. For an existing installation, change `model.base_url`
in `/var/lib/hermes/config.yaml` to the HTTPS URL above and restart `docker-hermes.service`.

Gateway credentials and the Webapp sign-in are environment variables from the agenix
secret `secrets/loem/hermes-env`, passed to the container as a Docker env file: one
`KEY=VALUE` per line, no quoting. The sign-in is `HERMES_DASHBOARD_BASIC_AUTH_USERNAME`,
`_PASSWORD` and the session signing key `_SECRET`; read the generated password with
`agenix -d secrets/loem/hermes-env`. To add or rotate a value, such as
`TELEGRAM_BOT_TOKEN`:

```bash
agenix -e secrets/loem/hermes-env
just rekey
git add -A secrets/loem/hermes-env secrets/rekeyed/loem
```

Deploying the change restarts the container. Environment variables take precedence
over `/var/lib/hermes/.env`.

On Matrix the gateway signs in as `@claw:lferraz.com` on `https://matrix.lferraz.com`
with `MATRIX_PASSWORD` from the secret, which also holds `MATRIX_RECOVERY_KEY`. The
other Matrix settings are not secret and sit in the container's `environment` in
`servers/loem/hermes.nix`. The homeserver federates, so only `@luiz:lferraz.com` can
message or invite the agent.

- **Replies:** the agent answers every message from the owner, in a thread. A message
  outside a thread starts one (`MATRIX_DM_AUTO_THREAD` in a direct chat, Hermes's
  default elsewhere), and a message inside a thread is answered there.
- **Sessions:** each thread is its own session, so a new top-level message is a new
  conversation and follow-ups belong inside its thread.
- **Rooms with more than two members:** `MATRIX_REQUIRE_MENTION=false` drops the
  @mention Hermes otherwise wants there, including in threads it has not joined.
- **Encryption:** required. `MATRIX_RECOVERY_KEY` in the secret, the account's Secure
  Backup key, cross-signs the device on every start. `MATRIX_DEVICE_ID` keeps the
  password logins on one device, so the keys under
  `/var/lib/hermes/platforms/matrix` stay valid. Hermes does not restore backed-up
  room keys: messages from before the device first signed in, or from before a lost
  key store, stay unreadable to it.

Every connection attempt is a password login, the gateway's own reconnects included,
and Tuwunel allows one account five in a row, then one every five and a half minutes.
Repeated failures therefore end in `M_LIMIT_EXCEEDED` until the allowance refills.

The service backup captures `/var/lib/hermes` with online SQLite exports while the
gateway keeps running, so conversations and scheduled runs are not interrupted.

On `note`, `send-hermes-credentials` (`common/scripts/send-hermes-credentials.mts`,
packaged in `nix-home/notebook.nix`) syncs selected Bitwarden credentials (logins with
optional TOTP seeds, payment cards, and addresses) into Hermes's encrypted local vault.
It unlocks Bitwarden via `bw` if needed, lets you fuzzy-search and multi-select entries
with `gum filter --no-limit`, looks up the Bitwarden login for
`https://hermes.loem.lferraz.dev`, signs into the Hermes Webapp (`/auth/password-login`),
mints a gateway WebSocket ticket (`/api/webapp/socket-ticket?socket=gateway`), and calls
`vault.add` or `vault.update` over `/api/ws` before logging out. Pass `--dry-run`,
`--no-sync`, `--hermes-url <url>`, or `--hermes-item <id|name>` as needed.

```bash
systemctl is-active docker-hermes.service
journalctl -u docker-hermes.service --since '10 minutes ago'
sudo docker exec -it hermes hermes chat -Q -q 'Reply with OK'
# The journal only carries warnings. Expect "cross-signing verified via recovery key"
# and "E2EE enabled".
sudo grep Matrix: /var/lib/hermes/logs/gateway.log | tail
curl -s https://hermes.loem.lferraz.dev/api/status | jq '.auth_required, .auth_providers'
```

## Claude Code

The shared terminal AI module installs `llm-agents.claude-code` with a wrapper that
routes requests to `https://llm.loem.lferraz.dev`, including when launched by T3. The
base URL omits `/v1` because the Anthropic client adds it. Loem currently requires no
client API key; the wrapper supplies a non-secret placeholder auth token to satisfy
Claude Code's client-side authentication check and clears `ANTHROPIC_API_KEY`.
Nonessential Claude Code traffic is disabled. The wrapper leaves Claude's user settings
and session files writable.

## Herdr

The shared terminal AI module imports `nix-home/terminal/herdr/` on notebook and
interactive-server Home Manager configurations. It owns Herdr's `config.toml` and
`plugins.json`; session files, logs, and plugin state remain writable and unmanaged.
Change settings and the installed plugin set in the flake rather than through Herdr's
settings or plugin-management commands.

`nix-home/terminal/herdr/plugins/` defines store-backed plugin packages. The current
Treehouse integration comes from the locked `herdr-treehouse` flake input; its upstream
flake provides only development shells, so the local package definition installs its
manifest and scripts with store paths for Python, Git, Gum, and Treehouse. Add
repository-local custom plugins in this directory; Git-backed plugins should use pinned
flake inputs (`flake = false` for repositories without a flake).

For the first activation on a machine with a manual setup, back up
`~/.config/herdr/config.toml` and `~/.config/herdr/plugins.json` before replacing them
with Home Manager's links, or use Home Manager's backup option. Existing files are not
force-overwritten. The adopted configuration currently enables only
`local.herdr-treehouse`; historical plugin state is not an installation source. Reload
or restart Herdr after applying the generation.

For shell access to the local display, see
[Notebook desktop](desktop.md#desktop-access-from-shells).
