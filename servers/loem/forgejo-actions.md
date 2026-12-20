# Forgejo Actions runners

## Personal Forgejo on loem

[The six Bellows services](fj-bellows.nix) follow the instance-wide queue at
`git.fryuni.dev`. Each pool scales from zero to eight single-use VMs, for up
to 48 across all pools. Each job gets its own VM. Jobs beyond a pool's limit
wait for capacity in that pool. Choose a `runs-on` label for the NixOS host.

| Cores | x86-64 (Tau T2D) | ARM64 (Tau T2A) |
| --- | --- | --- |
| 8 | `gce-x86-8` | `gce-arm64-8` |
| 16 | `gce-x86-16` | `gce-arm64-16` |
| 32 | `gce-x86-32` | `gce-arm64-32` |

Both [Tau series](https://cloud.google.com/compute/docs/general-purpose-machines)
provide one core per vCPU in [us-central1-a](https://cloud.google.com/compute/docs/regions-zones).
The 8-core x86 pool also accepts `nix` for host jobs and `docker` and
`ubuntu-latest` for Ubuntu 24.04 containers. Workflow code has root access to
its disposable VM, including Docker. Restrict who can submit jobs to this
instance because they can spend GCE quota.

[The pinned fork](../../overlay/packages/fj-bellows) uses its
[GCE provider](https://git.fryuni.dev/Fryuni/fj-bellows/src/branch/main/internal/provider/gce)
to call the Compute Engine API directly. Bellows drains each worker after
one dispatch attempt or failed readiness. On restart it deletes workers
owned by the pool. Keep the six pool tags exclusive to this deployment.
[Spot VMs](https://cloud.google.com/compute/docs/instances/create-use-spot)
can disappear mid-job. Retry interrupted jobs. Each VM has a 100 GB
auto-deleting boot disk and a [six-hour runtime limit](https://cloud.google.com/compute/docs/instances/limit-vm-runtime)
including boot time.

### Host tools

Host jobs (`gce-*` on both architectures and `nix` on x86-64) have these
tools on `PATH`:

- SQLite (`sqlite3`), DuckDB (`duckdb`) and Docker with a running daemon
- Google Chrome (`google-chrome`), Agent Browser (`agent-browser`) and Firefox
- Rust (rustc, Cargo, rustfmt and Clippy), a C compiler and linker, Go and Zig
- Node.js with npm, Bun and Python 3 with pip and venv

Agent Browser finds the installed Chrome without `agent-browser install`.
The `docker` and `ubuntu-latest` labels use the container's own tools instead.

### Google Cloud access

The publisher and controller share `fj-bellows@croct-dev.iam.gserviceaccount.com`.
Each uses its own JSON key. Rotate them independently and revoke the old key
after verifying its replacement. Both keys can publish images and provision
VMs. Keep the account off the workers and secrets out of project metadata.

The `fjBellows` project role grants creation, listing and operation access.
The `fjBellowsResources` binding scopes individual VM and image operations
to `fj-bellows-` names in `us-central1-a` and the project's global images.
Network User access is limited to the `fj-bellows` subnet in `us-central1`.
The account has Storage Object User access on the private staging bucket.
The Compute Engine service agent has Storage Object Viewer access there.

The Forgejo repository variables are `GCE_PROJECT=croct-dev` and
`GCE_IMAGE_BUCKET=croct-dev-fj-bellows-images`. The repository secret
`GCE_IMAGE_CREDENTIALS` holds the CI key. The controller key is encrypted
in `secrets/loem/fj-bellows-gce` and rekeyed for loem with `just rekey`.

### Worker cache

Each Bellows service receives loem's Cubby write token as a systemd credential.
Before each dispatch, `worker.controller_script` requests a six-hour write
token and Bellows transfers it over SSH. A failed request or transfer skips
the job. The permanent token stays on loem.

The worker installs the temporary token under `/run` and starts the Nix
daemon and [upload service](../../docs/nix-store-cache.md#upload-queue).
Host Nix builds use Cubby and queue locally built outputs. The end hook waits
up to four minutes for uploads, then removes the credential files. Spot
preemption or a timeout can leave outputs unpublished.

Only run trusted workflows. Root access lets a job copy the temporary
token and publish to the shared cache until expiry, even after VM deletion.
Rotating the permanent token invalidates outstanding tokens.

### First deployment

1. The `fj-bellows-ssh-from-loem` firewall rule in the `fj-bellows` VPC
   allows TCP 22 from loem's public IPv4 address to the `fj-bellows` tag.
   If loem's egress address changes, replace the rule's single `/32` source.
2. Both image families must exist **before** replacing the old runner. The
   [publisher workflow](../../.forgejo/workflows/runner-images.yml) builds on
   the matching architecture and needs those images to start. To reseed from this
   checkout, with gcloud authenticated as the publisher and
   `CLOUDSDK_CORE_PROJECT` and `GCE_IMAGE_BUCKET` exported, run each command
   on a builder for the corresponding Linux architecture.

   ```sh
   bash .forgejo/publish-runner-image.sh x86
   bash .forgejo/publish-runner-image.sh arm64
   ```

   On pushes to `main` or manual runs on `main`, CI compares the Nix output
   path hash with the newest ready image's `nix_hash` label. Changes publish
   a new member of `fj-bellows-x86` or `fj-bellows-arm64`. New VMs follow
   the family. Older images remain available for rollback and incur storage
   charges. A one-day bucket lifecycle rule cleans up interrupted uploads.
3. Bellows uses Fryuni's `fj-bellows-loem` token with `write:admin` for
   `/api/v1/admin/actions/runners` and its jobs endpoint. To rotate it,
   encrypt the replacement token in `secrets/loem/fj-bellows-forgejo`,
   run `just rekey` and stage both encrypted files. Revoke the old token
   after verifying the new deployment. This scope grants site-wide
   administrative access, so keep the token on the controller.
4. After deploying loem, inspect `journalctl -u 'fj-bellows-*'`. Test a
   job on each architecture with `uname -m` and `nproc`, then confirm the
   worker and boot disk disappear. Retire the old self runner registration
   in Forgejo after cutover.

Systemd loads the Forgejo, Google Cloud and Cubby credentials privately.
Changing any encrypted source restarts all six pools on deployment. Drain
active jobs first and verify the replacement before revoking the old credential.
Each service generates a dispatch
key in its runtime directory. The [worker image](../fj-bellows-image.nix)
fetches only the dispatch public key and its own per-VM SSH host key from
metadata before accepting SSH. Bellows pins that host key and supplies a
single-job registration. Its SSH dispatcher adds the Forgejo hostname to
`/etc/hosts` at job start to route traffic through the tunnel, even for
public endpoints. The image contains no loem credentials or persistent
runner state.

## Codeberg and git.gay

The loem runners are configured through the first-party nixpkgs
`services.forgejo-runner` NixOS module. Forgejo Runner v12+ needs both values
copied from the Forgejo runner UI:

- the runner UUID, committed in `servers/loem/forgejo.nix`; and
- the raw runner token, decrypted from the age secret source at
  `secrets/loem/codeberg-forgejo-actions-runner-token`.

The decrypted token file is passed to systemd as a credential and must contain
only the raw token bytes:

```text
<raw-runner-token>
```

Each instance declares `secrets.server.connections.<name>.token_url` pointing at
its agenix token path. The module loads it as a systemd `LoadCredential` named
`server__connections__<name>__token_url` and writes
`token_url: file:$CREDENTIALS_DIRECTORY/server__connections__<name>__token_url`
into the generated runner YAML. Runner units run as per-unit `DynamicUser`
services (`forgejo-runner-codeberg`,
`forgejo-runner-gitgay`) with state under `/var/lib/forgejo-runner/<name>`; the
old `/var/lib/forgejo-runner-<name>` directories from the previous custom module
are orphaned after the migration and can be removed manually.

Docker builds run against the host Docker daemon via the mounted Docker socket.
Only run trusted workflows on this runner because those jobs can control the host
Docker daemon.

Both runners also expose `nix:host`. Workflows select it with
`runs-on: nix` and execute directly as the unprivileged `DynamicUser` of the
corresponding `forgejo-runner-<name>` unit. Each runner uses the same explicit
`hostPackages` list, which includes the host Nix client in its PATH, so
flake builds use the host Nix daemon and its existing `/nix/store` instead of
creating a second store in a container. The runner is not a Nix trusted user.

Only grant the `nix` target to trusted repositories: host jobs run arbitrary
commands outside a container, can write their runner state directory, and can
ask the Nix daemon to build or copy store paths. Cache credentials must still be
provided by each workflow through Forgejo Actions secrets.

Each runner process accepts one job at a time.

For the instance-wide runner, open the Codeberg/Forgejo runner settings page and
choose **Create new runner**. Copy both the UUID and token from Forgejo; this is
not a user access token.

Scope-specific runners use the same **Actions -> Runners -> Create new runner**
flow from a narrower settings page:

- Organization: `/org/{org}/settings/actions/runners`
- User: `/user/settings/actions/runners`
- Repository: `/{owner}/{repository}/settings/actions/runners`

When rotating credentials, update the UUID in `servers/loem/forgejo.nix` and
replace the raw token encrypted in the age secret. Both values must come from
the same Forgejo runner UI entry.

To rotate the token, encrypt the new raw token for the recipients in
`secrets.nix`:

```sh
printf '<raw-runner-token>\n' \
  | nix run nixpkgs#rage -- \
      -r 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDWC3o9JGhJTmLg8q/NBVbaN1yXR9MVHln2xHO6WDlHp' \
      -r 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBYY0uHuJGkwcZOsZLqUgdNw6FMxYkz5pY0YeUgmr8dw' \
      -r 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN4weIfIxf3RMmhSII89HEGPqToqNKlwdYFW79CaBqCQ' \
      -r 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPZwBNlYpC3tigLKDxyU6+6jik0J63IIqT6DiFk7Dekc' \
      -o secrets/loem/codeberg-forgejo-actions-runner-token
```

Then run `just rekey` to refresh the repository's agenix-rekey outputs, and stage:

```sh
git add secrets/loem/codeberg-forgejo-actions-runner-token secrets/rekeyed/loem
```
