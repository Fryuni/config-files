{
  lib,
  pkgs,
  ...
}: let
  alias = "novelmaker";
  stateDir = "/var/lib/novelmaker";
  # Upstream's default, 3000, belongs to Grafana.
  port = 3210;
in {
  users.groups.novelmaker = {};
  users.users.novelmaker = {
    isSystemUser = true;
    group = "novelmaker";
  };

  systemd.services.novelmaker = {
    description = "Novelmaker writing app";
    # wantedBy = ["multi-user.target"];
    wantedBy = lib.mkForce [];

    environment = {
      HOST = "127.0.0.1";
      PORT = toString port;
      NOVELMAKER_DATA = stateDir;
    };

    serviceConfig = {
      ExecStart = lib.getExe pkgs.novelmaker;
      # "Quit Novelmaker" in the interface exits cleanly; bring it back.
      Restart = "always";
      StateDirectory = "novelmaker";
      StateDirectoryMode = "0700";
      User = "novelmaker";
      Group = "novelmaker";

      # The interface has no sign-in and can point the database and backup
      # folders at any path, so confine what the service can reach.
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
    };
  };

  services.machineBackups.directories = [
    {
      name = "novelmaker";
      kind = "sqlite";
      paths = [stateDir];
      # Stopping the server would drop the editor's autosaves, so it stays online.
      writerCoverageNote = "The manuscript database and Novelmaker's own backup copies use consistent online exports. config.json is read live.";
    }
  ];

  services.lferrazTailnetAccess.proxy.aliases.${alias} = {
    inherit port;
    service = "novelmaker.service";
  };
}
