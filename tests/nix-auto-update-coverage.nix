{
  lib,
  pkgs,
  nixosConfigurations,
}: let
  hosts =
    lib.mapAttrs (host: sys: {
      enable = sys.config.services.nixAutoUpdate.enable;
      flakeAttr = sys.config.services.nixAutoUpdate.flakeAttr;
      branch = sys.config.services.nixAutoUpdate.branch;
      ciEnable = sys.config.services.nixAutoUpdate.ci.enable;
      ciRequiredContexts = sys.config.services.nixAutoUpdate.ci.requiredContexts;
      onCalendar = sys.config.services.nixAutoUpdate.onCalendar;
      gotifyToken = sys.config.age.secrets.nix-auto-update-gotify-token.path or null;
      legacyAutoUpgrade = sys.config.system.autoUpgrade.enable;
      standaloneHome = sys.config.services.nixAutoUpdate.homeManager.enable;
    })
    nixosConfigurations;

  summaryJson = builtins.toJSON {
    inherit hosts;
    noteHome = let
      note = nixosConfigurations.note.config;
    in {
      activation = note.systemd.services ? home-manager-lotus;
      standaloneRevision = note.home-manager.users.lotus.services.nixAutoUpdate.enable;
    };
  };
in
  pkgs.runCommand "nix-auto-update-coverage-check" {
    nativeBuildInputs = [pkgs.jq];
    inherit summaryJson;
  } ''
    printf '%s\n' "$summaryJson" > summary.json

    # Every machine in the flake must enable nixAutoUpdate targeting its own flake attr.
    for host in note loem gce-automation rpi3; do
      jq -e --arg host "$host" '
        .hosts[$host].enable == true
        and .hosts[$host].flakeAttr == $host
        and .hosts[$host].branch == "main"
        and .hosts[$host].ciEnable == true
        and (.hosts[$host].ciRequiredContexts | length > 0)
        and (.hosts[$host].ciRequiredContexts | any(. == "Validate / Flake checks (x86_64-linux) (push)"))
        and .hosts[$host].onCalendar == "*:0/15"
        and (.hosts[$host].standaloneHome == false)
        and .hosts[$host].legacyAutoUpgrade == false
      ' summary.json
    done

    jq -e '.hosts.note.ciRequiredContexts | any(. == "Validate / NixOS note toplevel (push)") and (length == 2)' summary.json
    jq -e '.hosts.loem.ciRequiredContexts | any(. == "Validate / NixOS loem toplevel (push)")' summary.json
    jq -e '.hosts.rpi3.ciRequiredContexts | any(. == "Validate / rpi3 toplevel (push)")' summary.json

    for host in note loem rpi3; do
      jq -e --arg host "$host" '.hosts[$host].gotifyToken == "/run/agenix/nix-auto-update-gotify-token"' summary.json
    done

    jq -e '.noteHome.activation and (.noteHome.standaloneRevision == false)' summary.json

    touch "$out"
  ''
