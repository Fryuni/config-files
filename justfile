homeRoot := ".#homeConfigurations.lotus@note.activationPackage"
sysRoot := ".#nixosConfigurations.note.config.system.build.toplevel"

default:
  nix flake metadata

yeet:
  git add .
  omp commit
  workmux merge --keep --no-verify
  workmux remove --force

yeet-verify:
  git add .
  omp commit
  workmux merge --keep
  workmux remove --force

why-home dependency *args:
  @env NIXPKGS_ALLOW_INSECURE=1 nix why-depends --impure --derivation "{{homeRoot}}" ".#{{dependency}}" {{args}}

why-home-closure dependency *args:
  @env NIXPKGS_ALLOW_INSECURE=1 nix why-depends --impure "{{homeRoot}}" ".#{{dependency}}" {{args}}

why-home-raw *args:
  @env NIXPKGS_ALLOW_INSECURE=1 nix why-depends --impure --derivation "{{homeRoot}}" {{args}}

why-sys dependency *args:
  @env NIXPKGS_ALLOW_INSECURE=1 nix why-depends --impure --derivation "{{sysRoot}}" ".#{{dependency}}" {{args}}

why-sys-closure dependency *args:
  @env NIXPKGS_ALLOW_INSECURE=1 nix why-depends --impure "{{sysRoot}}" ".#{{dependency}}" {{args}}

tree-home:
  nix-tree --derivation "{{homeRoot}}"

tree-sys:
  nix-tree --derivation "{{sysRoot}}"

update: update-flake update-overlays update-images

update-llm:
  nix flake update llm-agents
  @git add flake.lock
  git commit -m 'chore: update LLM tools' -- flake.lock

update-flake-master:
  nix flake update nixpkgs-master
  git add flake.lock
  git commit -m "chore: Update flake" -- flake.lock

update-flake:
  nix flake update
  git add flake.lock
  git diff --cached --quiet -- flake.lock || git commit -m "chore: Update flake" -- flake.lock

# Update every overlay package registered in overlay/registry.nix.
# Membership and updater commands are derived from the registry — do not add
# per-package recipes here.
update-overlays:
  overlay/update.sh
  git add overlay
  git diff --cached --quiet -- overlay || git commit -m "chore: Update overlays" -- overlay


# Re-pin container images that follow a registry tag; each updater commits its own change.
update-images:
  servers/update-image-pin.sh servers/loem/hermes.nix latest

# Update a single package or family from overlay/registry.nix
# (e.g. `just update-package pulumi`).
update-package name:
  overlay/update.sh {{name}}

apply-reload:
  home-manager switch --flake .
  sudo nixos-rebuild switch --flake .
  systemctl reboot

build-sd-image config:
  nix build --impure --no-link --print-out-paths ".#nixosConfigurations.{{config}}.config.system.build.sdImage"

# Write a raw, flashable image to `out`, with the host's SSH key from
# secrets/<config>/ssh-host-ed25519-key so it can decrypt its agenix secrets.
# The output then holds that private key in plaintext; keep it private.
sd-image config out:
  common/sd-image/prepare.sh "{{config}}" "{{out}}"

flash-sd-image config device:
  #!/usr/bin/env bash
  set -euo pipefail
  # dd would happily create a regular (world-readable) file holding the host key.
  [[ -b "{{device}}" ]] || { echo "{{device}} is not a block device" >&2; exit 1; }
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  just sd-image "{{config}}" "$dir/image.img"
  echo "Flashing {{config}} to {{device}}"
  sudo dd if="$dir/image.img" of="{{device}}" bs=4M status=progress conv=fsync,nocreat

# Boot the flashable image in an emulated aarch64 VM and check it over SSH.
test-sd-image config="rpi3":
  common/sd-image/vm-test.sh "{{config}}"

deploy config host="":
  #!/usr/bin/env bash
  DEPLOY_HOST="{{host}}"
  : ${DEPLOY_HOST:="{{config}}"}
  nh os switch -H "{{config}}" . --target-host "$DEPLOY_HOST" --use-substitutes --elevation-strategy passwordless

deploy-reboot config host="":
  #!/usr/bin/env bash
  DEPLOY_HOST="{{host}}"
  : ${DEPLOY_HOST:="{{config}}"}
  nh os boot -H "{{config}}" . --target-host "$DEPLOY_HOST" --use-substitutes --elevation-strategy passwordless
  ssh "$DEPLOY_HOST" "sudo systemctl reboot"

remote-switch config host="":
  #!/usr/bin/env bash
  DEPLOY_HOST="{{host}}"
  : ${DEPLOY_HOST:="{{config}}"}
  ssh "$DEPLOY_HOST" "sudo nixos-rebuild switch --flake gitlab:Fryuni/ZShtuils#{{config}}"

hostkey config host:
  #!/usr/bin/env bash
  set -euo pipefail

  mkdir -p secrets/host-keys
  target="secrets/host-keys/{{config}}.pub"
  tmp="$(mktemp)"
  scan="$(mktemp)"
  trap 'rm -f "$tmp" "$scan"' EXIT
  ssh-keyscan -t ed25519 "{{host}}" > "$scan" || true
  awk -v host="{{host}}" '
    $2 == "ssh-ed25519" { keys[$2 " " $3] = 1 }
    END {
      for (key in keys) { line = key; count++ }
      if (count == 0) {
        print "No ed25519 host key found for " host > "/dev/stderr"
        exit 1
      }
      if (count > 1) {
        print "Multiple distinct ed25519 host keys found for " host > "/dev/stderr"
        exit 1
      }
      print line
    }
  ' "$scan" > "$tmp"
  mv "$tmp" "$target"
  trap - EXIT
  git add "$target"
  printf '%s\n' "$target"

rekey *args:
  #!/usr/bin/env bash
  set -euo pipefail

  system="$(nix eval --raw --impure --expr builtins.currentSystem)"
  nix run ".#agenix-rekey.${system}.rekey" -- {{args}}

build-all:
  #!/usr/bin/env bun
  import { $ } from 'bun';

  const hostSystem = await $`nix eval --raw .#pkgs.stdenv.hostPlatform.system`.text();
  const {inventory: flakeInfo} = await $`nix flake show --json`.json();
  const nixosConfigs = Object.entries(flakeInfo.nixosConfigurations.output.children)
    .filter(([,config]) => config.forSystems?.includes(hostSystem))
    .map(([name]) => name);
  const homeConfigs = Object.entries(flakeInfo.homeConfigurations.output.children)
    .filter(([,config]) => config.forSystems?.includes(hostSystem))
    .map(([name]) => name);

  for (const systemConfig of nixosConfigs) {
    console.log(`Building system configuration ${systemConfig}...`);
    await $`nh os build --hostname ${systemConfig} .`;
  }

  for (const homeConfig of homeConfigs) {
    console.log(`Building home configuration ${homeConfig}...`);
    await $`nh home build --configuration ${homeConfig} .`;
  }
