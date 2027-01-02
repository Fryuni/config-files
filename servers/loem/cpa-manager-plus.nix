{pkgs, ...}: let
  legacyDir = "/var/lib/cpa-manager-plus";
  stateDir = "/var/lib/cpamp";
  inherit (pkgs) cpa-manager-plus;
  port = 18317;
  publicOrigin = "https://llm-manager.loem.lferraz.dev";
in {
  users.groups."cpa-manager-plus" = {};
  users.users."cpa-manager-plus" = {
    isSystemUser = true;
    group = "cpa-manager-plus";
  };

  systemd.services."cpa-manager-plus" = {
    description = "CPA Manager Plus service";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target" "cli-proxy-api.service"];
    after = ["network-online.target" "cli-proxy-api.service"];

    # Use the Nix binaries even after cpampctl copies a bundle into the instance.
    environment = {
      CPAMP_MANAGER_BIN = "${cpa-manager-plus}/bin/cpamp";
      CPAMP_INGRESS_BIN = "${cpa-manager-plus}/bin/cpamp-ingress";
    };

    path = with pkgs; [gawk procps];
    preStart = ''
      if [[ ! -f .cpamp-user-mode.json ]]; then
        options=(--user-mode --no-start --home ${stateDir}
          --http-addr 127.0.0.1:${toString port}
          --public-origin ${publicOrigin})
        if [[ -d ${legacyDir} ]]; then
          ${cpa-manager-plus}/cpampctl migrate-from-v1 "''${options[@]}" \
            --legacy ${legacyDir} --bundle ${stateDir}/backups/v1 \
            --cpa-base-url http://127.0.0.1:8317 \
            --management-key-file "$CREDENTIALS_DIRECTORY/management-password" --confirm
        else
          # v2.0.4 reads this unset variable when printing the --no-start setup link.
          UM_PUBLIC_ORIGIN=${publicOrigin} ${cpa-manager-plus}/cpampctl install "''${options[@]}" > setup.txt
        fi
      fi
      test -s data/usage.sqlite
      test -s data/data.key
    '';

    serviceConfig = {
      ExecStart = "${cpa-manager-plus}/bin/cpamp-launcher --mode=native-user --home=${stateDir}";
      LoadCredential = "management-password:/var/lib/cli-proxy-api/management-password";
      TimeoutStartSec = "infinity";
      TimeoutStopSec = 90;
      KillMode = "mixed";
      UMask = "0077";
      Restart = "on-failure";
      StateDirectory = "cpamp";
      StateDirectoryMode = "0700";
      User = "cpa-manager-plus";
      Group = "cpa-manager-plus";
      WorkingDirectory = stateDir;
    };
  };

  services.machineBackups.directories = [
    {
      name = "cpa-manager-plus";
      kind = "sqlite";
      paths = [stateDir];
      units = [{name = "cpa-manager-plus.service";}];
    }
  ];

  services.lferrazTailnetAccess.proxy.aliases.llm-manager = ''
    reverse_proxy 127.0.0.1:${toString port}
  '';
}
