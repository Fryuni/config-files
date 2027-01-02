{
  lib,
  pkgs,
  ...
}: let
  stateDir = "/var/lib/cli-proxy-api";
  port = 8317;
  seedConfigFile = (pkgs.formats.yaml {}).generate "cli-proxy-api.yaml" {
    host = "127.0.0.1";
    inherit port;
    "auth-dir" = "${stateDir}/auth";
    "remote-management" = {
      "allow-remote" = true;
    };
  };
  configFile = "${stateDir}/config.yaml";
  managementPasswordFile = "${stateDir}/management-password";
  # CPAMP checks the version header. This fork revision tracks upstream v8.1.38.
  proxy = pkgs.llm-agents.cli-proxy-api.overrideAttrs (old: let
    version = "8.1.38";
  in
    assert lib.assertMsg (old.src.rev == "e1d9270f0861795f46dc56cfd36c2392088f5b11") "Check the CLIProxyAPI fork's upstream version for CPAMP"; {
      __intentionallyOverridingVersion = true;
      inherit version;
      ldflags =
        map (flag:
          if flag == "-X main.Version=${old.version}"
          then "-X main.Version=${version}"
          else flag)
        old.ldflags;
    });
  cliProxyApi = pkgs.writeShellScriptBin "cli-proxy-api" ''
    export MANAGEMENT_PASSWORD="$(<${managementPasswordFile})"
    exec ${lib.getExe proxy} "$@"
  '';
in {
  users.groups."cli-proxy-api" = {};
  users.users."cli-proxy-api" = {
    isSystemUser = true;
    group = "cli-proxy-api";
  };

  systemd.services."cli-proxy-api" = {
    description = "CLIProxyAPI service";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target"];
    after = ["network-online.target"];

    environment.WRITABLE_PATH = stateDir;

    preStart = ''
      ${pkgs.coreutils}/bin/install -d -m 0750 ${stateDir}/auth ${stateDir}/static
      if [[ ! -e ${configFile} ]]; then
        ${pkgs.coreutils}/bin/install -m 0640 ${seedConfigFile} ${configFile}
      fi
      if [[ ! -e ${managementPasswordFile} ]]; then
        umask 0077
        ${pkgs.openssl}/bin/openssl rand -base64 32 > ${managementPasswordFile}
      fi
    '';

    serviceConfig = {
      ExecStart = "${lib.getExe cliProxyApi} -config ${configFile}";
      Restart = "on-failure";
      StateDirectory = "cli-proxy-api";
      StateDirectoryMode = "0750";
      User = "cli-proxy-api";
      Group = "cli-proxy-api";
      WorkingDirectory = stateDir;
    };
  };

  services.machineBackups = {
    directories = [
      {
        name = "cli-proxy-api";
        paths = [stateDir];
        # Keep multi-hour request streams running throughout the backup.
        writerCoverageNote = "State and the AI exchange corpus are read live. Completed exchanges are renamed into place, but in-flight temporary parts may be incomplete and rotating credentials may need manual recovery; these races are accepted to avoid disrupting requests.";
        # Request/response exchanges are retained; only diagnostic logs are disposable.
        excludes = ["/logs/main.log" "/logs/main-*.log"];
      }
    ];
    # Settled exchanges leave this low-end server for the permanent corpus archive.
    archives.ai-exchange-corpus = {
      directory = "${stateDir}/logs";
      # Request and error exchange names; rotated main logs use a different timestamp format.
      namePattern = ".+-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}(_[0-9]+)?-.+\\.log";
      contentPrefix = "=== REQUEST INFO ===\n";
      minAgeSeconds = 2 * 86400;
    };
  };

  services.lferrazTailnetAccess.proxy.aliases.llm = port;
}
