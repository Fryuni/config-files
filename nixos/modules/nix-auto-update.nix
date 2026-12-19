{
  config,
  lib,
  pkgs,
  inputs ? {},
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;

  cfg = config.services.nixAutoUpdate;
  stateDirectory = "/var/lib/nix-auto-update";

  gotifySource = ../../secrets + "/nix-auto-update-gotify-token";
  hostKey = ../../secrets/host-keys + "/${config.networking.hostName}.pub";

  nixPkg = config.nix.package;

  runtimePath = lib.makeBinPath (with pkgs; [
    nixPkg
    git
    systemd
    coreutils
    gnutar
    gzip
    xz
    openssh
  ]);

  hmUserCfg =
    if cfg.homeManager.enable && (config.users.users ? ${cfg.homeManager.user})
    then config.users.users.${cfg.homeManager.user}
    else null;

  configData = {
    inherit (cfg) repoUrl branch flakeAttr;
    stateDir = stateDirectory;
    gotifyUrl = "https://gotify.vps1.fryuni.dev";
    gotifyTokenFile = config.age.secrets.nix-auto-update-gotify-token.path or "${stateDirectory}/gotify-token";
    systemCurrentRevisionFile = "/run/current-system/etc/nix-auto-update/revision.json";
    systemProfileRevisionFile = "/nix/var/nix/profiles/system/etc/nix-auto-update/revision.json";
    systemProfilePath = "/nix/var/nix/profiles/system";
    ci = {
      inherit (cfg.ci) enable statusApiUrlTemplate requiredContexts timeoutSeconds;
    };
    homeManager =
      if cfg.homeManager.enable && hmUserCfg != null
      then {
        inherit (cfg.homeManager) user flakeAttr revisionFile;
        inherit (hmUserCfg) uid;
        homeDir = hmUserCfg.home;
      }
      else null;
    commands = {
      git = "${pkgs.git}/bin/git";
      nix = "${nixPkg}/bin/nix";
      nixEnv = "${nixPkg}/bin/nix-env";
      runuser = "${pkgs.util-linux}/bin/runuser";
      env = "${pkgs.coreutils}/bin/env";
      systemdRun = "${pkgs.systemd}/bin/systemd-run";
      runtimePath = "${runtimePath}:/run/current-system/sw/bin";
    };
  };

  configFile = pkgs.writeText "nix-auto-update-config.json" (builtins.toJSON configData);
in {
  options.services.nixAutoUpdate = {
    enable = mkEnableOption "periodic automatic updates from clean main-branch commits";

    repoUrl = mkOption {
      type = types.str;
      default = "https://git.fryuni.dev/Fryuni/nix-files.git";
      description = "Git repository URL polled for updates and used to fetch pinned flake revisions.";
    };

    branch = mkOption {
      type = types.str;
      default = "main";
      description = "Upstream Git branch tracked by automatic updates.";
    };

    flakeAttr = mkOption {
      type = types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "Attribute name under `nixosConfigurations` for this machine.";
    };

    sourceRevision = mkOption {
      type = types.nullOr types.str;
      default = inputs.self.rev or null;
      defaultText = lib.literalExpression "inputs.self.rev or null";
      description = "Clean 40-character Git commit SHA embedded into this system closure, or null for dirty/non-Git evaluations.";
    };

    onCalendar = mkOption {
      type = types.str;
      default = "*:0/15";
      description = "systemd OnCalendar schedule for checking upstream updates.";
    };

    randomizedDelaySec = mkOption {
      type = types.str;
      default = "2min";
      description = "Random jitter added to timer triggers so hosts do not poll simultaneously.";
    };

    ci = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Require a passing Forgejo commit status on the target commit before building or applying.";
      };

      statusApiUrlTemplate = mkOption {
        type = types.str;
        default = "https://git.fryuni.dev/api/v1/repos/Fryuni/nix-files/commits/{rev}/status";
        description = "Forgejo combined commit-status API URL template containing `{rev}`.";
      };

      requiredContexts = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Optional list of specific CI status contexts that must report `success` in addition to the combined status.";
      };

      timeoutSeconds = mkOption {
        type = types.ints.positive;
        default = 30;
        description = "HTTP timeout in seconds when querying the CI status endpoint.";
      };
    };

    homeManager = {
      enable = mkEnableOption "coupled automatic updates for a standalone Home Manager configuration";

      user = mkOption {
        type = types.str;
        default = "lotus";
        description = "Local user owning the standalone Home Manager configuration.";
      };

      flakeAttr = mkOption {
        type = types.str;
        default = "";
        example = "lotus@note";
        description = "Attribute name under `homeConfigurations` to update alongside NixOS.";
      };

      revisionFile = mkOption {
        type = types.str;
        default =
          if config.users.users ? ${cfg.homeManager.user}
          then "${config.users.users.${cfg.homeManager.user}.home}/.config/nix-auto-update/revision.json"
          else "/home/${cfg.homeManager.user}/.config/nix-auto-update/revision.json";
        defaultText = lib.literalExpression ''
          "''${config.users.users.''${cfg.homeManager.user}.home}/.config/nix-auto-update/revision.json"
        '';
        description = "Path to the Home Manager-managed revision metadata file checked alongside the NixOS revisions.";
      };
    };

    configFile = mkOption {
      type = types.path;
      readOnly = true;
      internal = true;
      default = configFile;
      description = "Generated JSON configuration passed to the auto-update runner.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion =
            cfg.sourceRevision
            == null
            || builtins.match "[0-9a-f]{40}" cfg.sourceRevision != null;
          message = "services.nixAutoUpdate.sourceRevision must be null or a 40-character lowercase hex Git SHA";
        }
      ];

      # Record applied revision metadata unconditionally so toggling auto-update
      # off and back on still sees accurate provenance for the active closure.
      system.configurationRevision = lib.mkDefault cfg.sourceRevision;

      environment.etc."nix-auto-update/revision.json".text = builtins.toJSON {
        rev = cfg.sourceRevision;
        dirty = cfg.sourceRevision == null;
      };
    }

    (mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.flakeAttr != "";
          message = "services.nixAutoUpdate.flakeAttr must be non-empty when services.nixAutoUpdate.enable is true";
        }
        {
          assertion = cfg.repoUrl != "";
          message = "services.nixAutoUpdate.repoUrl must be non-empty when services.nixAutoUpdate.enable is true";
        }
        {
          assertion = cfg.branch != "";
          message = "services.nixAutoUpdate.branch must be non-empty when services.nixAutoUpdate.enable is true";
        }
        {
          assertion = !cfg.ci.enable || lib.hasInfix "{rev}" cfg.ci.statusApiUrlTemplate;
          message = "services.nixAutoUpdate.ci.statusApiUrlTemplate must contain `{rev}` when CI gating is enabled";
        }
        {
          assertion = !cfg.homeManager.enable || cfg.homeManager.flakeAttr != "";
          message = "services.nixAutoUpdate.homeManager.flakeAttr must be set when homeManager auto-updates are enabled";
        }
        {
          assertion = !cfg.homeManager.enable || (config.users.users ? ${cfg.homeManager.user});
          message = "services.nixAutoUpdate.homeManager.user (${cfg.homeManager.user}) must exist in users.users";
        }
        {
          assertion = !cfg.homeManager.enable || (hmUserCfg != null && hmUserCfg.uid != null);
          message = "services.nixAutoUpdate.homeManager.user (${cfg.homeManager.user}) must have an explicit numeric uid";
        }
      ];

      age.secrets.nix-auto-update-gotify-token =
        mkIf
        (builtins.pathExists gotifySource && builtins.pathExists hostKey)
        {rekeyFile = gotifySource;};

      services.machineBackups.inventory.classifiedRegenerable = [
        {
          path = stateDirectory;
          reason = "Auto-update treeless Git commit-graph cache and lock file are rebuilt from the upstream repository.";
        }
      ];

      systemd = {
        tmpfiles.rules = [
          "d ${stateDirectory} 0700 root root -"
        ];

        services.nix-auto-update = {
          description = "Automatically update system from ${cfg.branch} when running a clean main-branch commit";
          wants = ["network-online.target"];
          after = ["network-online.target" "nix-daemon.service"];
          restartIfChanged = false;
          stopIfChanged = false;
          environment = {
            SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
            NIX_SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
          };
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.python3}/bin/python3 ${../../common/nix-auto-update/runner.py} --config ${configFile}";
            UMask = "0077";
            Nice = 10;
            IOSchedulingClass = "idle";
          };
        };

        timers.nix-auto-update = {
          description = "Periodic check for ${cfg.branch} NixOS auto-updates";
          wantedBy = ["timers.target"];
          timerConfig = {
            OnCalendar = cfg.onCalendar;
            RandomizedDelaySec = cfg.randomizedDelaySec;
            Persistent = true;
            Unit = "nix-auto-update.service";
          };
        };
      };
    })
  ];
}
