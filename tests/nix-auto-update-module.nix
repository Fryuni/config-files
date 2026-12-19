{
  lib,
  pkgs,
  nixAutoUpdateModule,
  homeAutoUpdateModule,
}: let
  sampleRev = "318e8d9117645b9fd0bc1deb11c638828e369dbe";

  evalSystem = extraModule:
    lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      inherit pkgs;
      modules = [
        nixAutoUpdateModule
        {
          options.services.machineBackups = import ../common/backups/options.nix {inherit lib;};
          options.age.secrets = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = {};
          };
        }
        {
          system.stateVersion = "26.05";
          networking.hostName = "fixture-host";
        }
        extraModule
      ];
    };

  disabled = evalSystem {
    services.nixAutoUpdate = {
      enable = false;
      sourceRevision = sampleRev;
    };
  };

  enabledClean = evalSystem {
    services.nixAutoUpdate = {
      enable = true;
      sourceRevision = sampleRev;
      flakeAttr = "loem";
    };
  };

  enabledNotebookDirty = evalSystem {
    users.users.lotus = {
      isNormalUser = true;
      uid = 1000;
      home = "/home/lotus";
    };
    services.nixAutoUpdate = {
      enable = true;
      sourceRevision = null;
      flakeAttr = "note";
      homeManager = {
        enable = true;
        user = "lotus";
        flakeAttr = "lotus@note";
      };
    };
  };

  evalHome = sourceRevision:
    (lib.evalModules {
      modules = [
        homeAutoUpdateModule
        {
          options = {
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.attrs;
              default = [];
            };
            xdg.configHome = lib.mkOption {
              type = lib.types.str;
              default = "/home/lotus/.config";
            };
            xdg.configFile = lib.mkOption {
              type = lib.types.attrsOf (lib.types.submodule {
                options.text = lib.mkOption {
                  type = lib.types.str;
                  default = "";
                };
              });
              default = {};
            };
          };
          config.services.nixAutoUpdate = {
            enable = true;
            inherit sourceRevision;
          };
        }
      ];
    }).config;

  homeClean = evalHome sampleRev;
  homeDirty = evalHome null;

  summaryJson = builtins.toJSON {
    disabled = {
      configurationRevision = disabled.config.system.configurationRevision;
      revisionFile = disabled.config.environment.etc."nix-auto-update/revision.json".text;
      hasService = disabled.config.systemd.services ? nix-auto-update;
      hasTimer = disabled.config.systemd.timers ? nix-auto-update;
    };
    enabledClean = {
      configurationRevision = enabledClean.config.system.configurationRevision;
      revisionFile = enabledClean.config.environment.etc."nix-auto-update/revision.json".text;
      configFile = builtins.readFile enabledClean.config.services.nixAutoUpdate.configFile;
      service = {
        inherit (enabledClean.config.systemd.services.nix-auto-update) restartIfChanged stopIfChanged after wants;
        inherit (enabledClean.config.systemd.services.nix-auto-update.serviceConfig) Type UMask;
      };
      timer = {
        inherit (enabledClean.config.systemd.timers.nix-auto-update) wantedBy timerConfig;
      };
      tmpfilesRules = enabledClean.config.systemd.tmpfiles.rules;
      regenerablePaths = map (entry: entry.path) enabledClean.config.services.machineBackups.inventory.classifiedRegenerable;
    };
    enabledNotebookDirty = {
      configurationRevision = enabledNotebookDirty.config.system.configurationRevision;
      revisionFile = enabledNotebookDirty.config.environment.etc."nix-auto-update/revision.json".text;
      configFile = builtins.readFile enabledNotebookDirty.config.services.nixAutoUpdate.configFile;
    };
    homeClean = {
      revisionFilePath = homeClean.services.nixAutoUpdate.revisionFile;
      revisionFile = homeClean.xdg.configFile."nix-auto-update/revision.json".text;
    };
    homeDirty = {
      revisionFilePath = homeDirty.services.nixAutoUpdate.revisionFile;
      revisionFile = homeDirty.xdg.configFile."nix-auto-update/revision.json".text;
    };
  };
in
  pkgs.runCommand "nix-auto-update-module-check" {
    nativeBuildInputs = [pkgs.jq];
    inherit summaryJson sampleRev;
  } ''
    printf '%s\n' "$summaryJson" > summary.json

    # Disabled module still embeds clean provenance without creating units.
    jq -e --arg rev "$sampleRev" '.disabled.configurationRevision == $rev' summary.json
    jq -e --arg rev "$sampleRev" '(.disabled.revisionFile | fromjson) == {rev: $rev, dirty: false}' summary.json
    jq -e '.disabled.hasService == false' summary.json
    jq -e '.disabled.hasTimer == false' summary.json

    # Enabled server module creates self-update-safe service, 15m jittered timer, and backup classification.
    jq -e --arg rev "$sampleRev" '.enabledClean.configurationRevision == $rev' summary.json
    jq -e --arg rev "$sampleRev" '(.enabledClean.revisionFile | fromjson) == {rev: $rev, dirty: false}' summary.json
    jq -e '.enabledClean.service.restartIfChanged == false' summary.json
    jq -e '.enabledClean.service.stopIfChanged == false' summary.json
    jq -e '.enabledClean.service.Type == "oneshot"' summary.json
    jq -e '.enabledClean.service.UMask == "0077"' summary.json
    jq -e '.enabledClean.timer.wantedBy == ["timers.target"]' summary.json
    jq -e '.enabledClean.timer.timerConfig.OnCalendar == "*:0/15"' summary.json
    jq -e '.enabledClean.timer.timerConfig.RandomizedDelaySec == "2min"' summary.json
    jq -e '.enabledClean.timer.timerConfig.Persistent == true' summary.json
    jq -e '.enabledClean.tmpfilesRules | any(. == "d /var/lib/nix-auto-update 0700 root root -")' summary.json
    jq -e '.enabledClean.regenerablePaths | any(. == "/var/lib/nix-auto-update")' summary.json

    jq -e '(.enabledClean.configFile | fromjson) | .flakeAttr == "loem" and .branch == "main" and .ci.enable == true and .homeManager == null' summary.json

    jq -e '(.enabledClean.configFile | fromjson).gotifyTokenFile == "/var/lib/nix-auto-update/gotify-token"' summary.json

    # Dirty notebook config marks dirty=true and wires standalone Home Manager details.
    jq -e '.enabledNotebookDirty.configurationRevision == null' summary.json
    jq -e '(.enabledNotebookDirty.revisionFile | fromjson) == {rev: null, dirty: true}' summary.json
    jq -e '(.enabledNotebookDirty.configFile | fromjson) | .flakeAttr == "note" and .homeManager.user == "lotus" and .homeManager.uid == 1000 and .homeManager.flakeAttr == "lotus@note" and .homeManager.revisionFile == "/home/lotus/.config/nix-auto-update/revision.json"' summary.json

    # Home Manager module writes clean/dirty revision metadata to the expected XDG config path.
    jq -e '.homeClean.revisionFilePath == "/home/lotus/.config/nix-auto-update/revision.json"' summary.json
    jq -e --arg rev "$sampleRev" '(.homeClean.revisionFile | fromjson) == {rev: $rev, dirty: false}' summary.json
    jq -e '(.homeDirty.revisionFile | fromjson) == {rev: null, dirty: true}' summary.json

    touch "$out"
  ''
