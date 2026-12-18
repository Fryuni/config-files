{
  config,
  lib,
  inputs ? {},
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.services.nixAutoUpdate;
  relativePath = "nix-auto-update/revision.json";
in {
  options.services.nixAutoUpdate = {
    enable = mkEnableOption "recording the applied flake revision for standalone Home Manager auto-updates";

    sourceRevision = mkOption {
      type = types.nullOr types.str;
      default = inputs.self.rev or null;
      defaultText = lib.literalExpression "inputs.self.rev or null";
      description = "Clean 40-character Git commit SHA embedded in this Home Manager generation, or null for dirty/non-Git evaluations.";
    };

    revisionFile = mkOption {
      type = types.str;
      readOnly = true;
      default = "${config.xdg.configHome}/${relativePath}";
      description = "Absolute path to the revision metadata file managed by Home Manager.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion =
          cfg.sourceRevision
          == null
          || builtins.match "[0-9a-f]{40}" cfg.sourceRevision != null;
        message = "services.nixAutoUpdate.sourceRevision must be null or a 40-character lowercase hex Git SHA";
      }
    ];

    xdg.configFile.${relativePath}.text = builtins.toJSON {
      rev = cfg.sourceRevision;
      dirty = cfg.sourceRevision == null;
    };
  };
}
