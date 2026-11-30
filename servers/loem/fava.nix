# Fava Beancount web interface, started on demand through the Tailnet proxy.
{
  config,
  lib,
  pkgs,
  ...
}: let
  alias = "fava";
  port = 5000;
  user = "lotus";
  userConfig = config.users.users.${user};
  financesDir = config.home-manager.users.${user}.services.git-sync.repositories.finances.path;
in {
  home-manager.users.${user}.finances.sync.enable = true;

  systemd.services.fava = {
    description = "Fava Beancount web interface";
    # Started on demand by lferraz-tailnet-on-demand; do not activate at boot.
    wantedBy = [];

    environment = {
      HOME = userConfig.home;
    };

    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.fava} --host 127.0.0.1 --port ${toString port} ${financesDir}/index.beancount";
      WorkingDirectory = financesDir;
      User = user;
      Group = userConfig.group;
      Restart = "no";

      ProtectSystem = "strict";
      ReadWritePaths = ["-${financesDir}"];
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
    };
  };

  services.lferrazTailnetAccess.proxy.aliases.${alias} = {
    inherit port;
    service = "fava.service";
    idleTimeout = 15 * 60;
  };
}
