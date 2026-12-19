{
  config,
  lib,
  pkgs,
  ...
}: let
  credentials = ["fj-bellows-forgejo" "fj-bellows-gce"];
  source = name: ../../secrets/loem + "/${name}";
  cache = config.services.nixStoreCache;
  inherit (import ../../common/nix-store-cache.nix {inherit pkgs;}) queueDirectory;

  pool = arch: series: cores: let
    label = "gce-${arch}-${toString cores}";
    name = "fj-bellows-${arch}-${toString cores}";
    ubuntu = "docker://ghcr.io/catthehacker/ubuntu:act-24.04";
    settings = pkgs.writeText "${name}.json" (builtins.toJSON {
      tag = name;
      provider = "gce";
      provider_config = {
        zone = "us-central1-a";
        spot = true;
        machine = "${series}-standard-${toString cores}";
        family = "fj-bellows-${arch}";
      };
      forgejo = {
        url = config.services.forgejo.settings.server.ROOT_URL;
        scope = "admin";
        labels =
          ["${label}:host"]
          ++ lib.optionals (label == "gce-x86-8") [
            "nix:host"
            "docker:${ubuntu}"
            "ubuntu-latest:${ubuntu}"
          ];
      };
      scale.max = 1;
      ssh.private_key_file = "/run/${name}/id_ed25519";
      worker = {
        controller_script = ''
          set -o pipefail
          jq -Rr '"Authorization: Bearer " + .' "$CREDENTIALS_DIRECTORY/cubby" |
            curl -fsS --max-time 30 --retry 2 -X POST -H @- '${cache.endpoint}/api/v1/token?duration=21600' |
            jq -er '
              select(.access == "write" and (.expiresAt | type == "number"))
              | select(.expiresAt > now and .expiresAt <= now + 21660)
              | .token | strings | select(length > 0)
            ' > "$BELLOWS_OUTPUT"
        '';
        start_script = ''
          mv "$BELLOWS_OUTPUT" /run/fj-bellows-cache-token
          systemctl start nix-daemon nix-store-cache-upload
          test -s /run/nix-store-cache/netrc
        '';
        end_script = ''
          # Leave time for cleanup within Bellows' five-minute deadline.
          trap 'rm -f /run/fj-bellows-cache-token /run/nix-store-cache/netrc; systemctl stop --no-block nix-store-cache-upload' EXIT
          timeout 240 sh -ec '
            while find ${queueDirectory} -maxdepth 1 -type l -print -quit | grep -q .; do
              systemctl is-active --quiet nix-store-cache-upload
              sleep 2
            done
          '
        '';
      };
    });
  in
    lib.nameValuePair name {
      description = "Forgejo Actions Spot workers for ${label}";
      wantedBy = ["multi-user.target"];
      requires = ["forgejo.service"];
      wants = ["network-online.target"];
      after = ["forgejo.service" "network-online.target"];
      path = with pkgs; [bash curl jq openssh];
      # systemd snapshots credentials when the pool starts.
      restartTriggers =
        map (key: builtins.hashFile "sha256" config.age.secrets.${key}.rekeyFile)
        (credentials ++ ["nix-store-cache-token"]);
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = name;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = "/run/${name}";
        UMask = "0077";
        LoadCredential = map (key: "${key}:${config.age.secrets.${key}.path}") credentials ++ ["cubby:${cache.tokenFile}"];
        Restart = "on-failure";
        RestartSec = 30;
        KillMode = "mixed";
        TimeoutStopSec = "10min";
      };
      script = ''
        export CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="$CREDENTIALS_DIRECTORY/fj-bellows-gce"
        CLOUDSDK_CORE_PROJECT=$(jq -er '.project_id | strings | select(length > 0)' "$CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE")
        export CLOUDSDK_CORE_PROJECT
        ssh-keygen -q -t ed25519 -N "" -f id_ed25519
        jq --rawfile token "$CREDENTIALS_DIRECTORY/fj-bellows-forgejo" \
          '.forgejo.token = ($token | trim)' ${settings} > config.json
        exec ${pkgs.fj-bellows}/bin/fj-bellows -config config.json -lock bellows.lock \
          -control-listen= -destroy-on-exit -drain-timeout=7m
      '';
    };
in {
  age.secrets = lib.genAttrs credentials (name: {
    rekeyFile = source name;
    mode = "0400";
  });

  systemd.services = builtins.listToAttrs (
    map (pool "x86" "t2d") [8 16 32]
    ++ map (pool "arm64" "t2a") [8 16 32]
  );
}
