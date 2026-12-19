{
  config,
  pkgs,
  ...
}: let
  domain = "bia-bot.fryuni.dev";
  stateDir = "/var/lib/bia-hermes";
  envSecret = ../../secrets/loem/bia-hermes-env;
  gateway = "172.30.91.1";
  address = "172.30.91.2";
  seed = (pkgs.formats.yaml {}).generate "bia-hermes.yaml" {
    webapp = {
      enabled = true;
      host = "0.0.0.0";
      port = 9120;
      public_url = "https://${domain}";
    };
    dashboard.trusted_proxies = [gateway];
  };
in {
  age.secrets.bia-hermes-env.rekeyFile = envSecret;

  # cloudflared connects directly from the host. No Docker port is published.
  services.cfTunnel.ingress.${domain} = "http://${address}:9120";

  virtualisation.oci-containers.containers.bia-hermes = {
    inherit (config.virtualisation.oci-containers.containers.hermes) image;
    cmd = ["gateway" "run"];
    volumes = ["${stateDir}:/opt/data"];
    environmentFiles = [config.age.secrets.bia-hermes-env.path];
    extraOptions = [
      "--network=bia-hermes"
      "--ip=${address}"
      "--dns=1.1.1.1"
      "--cap-drop=NET_RAW"
      "--security-opt=no-new-privileges"
    ];
  };

  services.machineBackups.directories = [
    {
      name = "bia-hermes";
      kind = "sqlite";
      paths = [stateDir];
      writerCoverageNote = "SQLite databases use consistent online exports. Sessions, memories, skills, credentials and configuration are read live while the gateway runs.";
    }
  ];

  systemd.services.docker-bia-hermes = {
    restartTriggers = [(builtins.hashFile "sha256" envSecret)];
    path = with pkgs; [docker nftables];
    preStart = ''
      # Install the policy atomically before Docker can start the agent.
      nft -f ${./bia-hermes.nft}
      if ! docker network inspect bia-hermes >/dev/null 2>&1; then
        docker network create --subnet=172.30.91.0/29 --gateway=${gateway} \
          --opt com.docker.network.bridge.name=bia-hermes bia-hermes
      fi
      test "$(docker network inspect -f '{{index .Options "com.docker.network.bridge.name"}}' bia-hermes)" = bia-hermes

      install -d -m 0700 -o 10000 -g 10000 ${stateDir}
      if [[ ! -e ${stateDir}/config.yaml && ! -L ${stateDir}/config.yaml ]]; then
        install -m 0600 -o 10000 -g 10000 ${seed} ${stateDir}/config.yaml
      fi
    '';
  };
}
