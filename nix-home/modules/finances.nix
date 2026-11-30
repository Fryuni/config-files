{
  config,
  lib,
  ...
}: {
  options.finances.sync.enable = lib.mkEnableOption "git-sync for the finances Beancount repository";

  config = lib.mkIf config.finances.sync.enable {
    services.git-sync = {
      enable = true;
      repositories.finances = {
        path = "${config.home.homeDirectory}/IsoWorkspaces/finances";
        uri = "https://git.fryuni.dev/Fryuni/finances.git";
      };
    };
  };
}
