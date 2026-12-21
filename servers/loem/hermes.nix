# Hermes Agent messaging gateway and Webapp (https://hermesagent.com/docs/user-guide/docker)
{
  config,
  pkgs,
  ...
}: let
  stateDir = "/var/lib/hermes";
  # The image's unprivileged runtime user.
  uid = "10000";
  alias = "hermes";
  webappPort = 9120;
  caBundle = "/etc/ssl/certs/ca-certificates.crt";
  envSecret = ../../secrets/loem/hermes-env;
  seedConfigFile = (pkgs.formats.yaml {}).generate "hermes-config.yaml" {
    model = {
      provider = "custom";
      model = "claude-fable-5-2";
      base_url = "https://llm.loem.lferraz.dev/v1";
      # CLIProxyAPI accepts tailnet requests without a key; Hermes needs a non-empty value.
      api_key = "none";
    };
    webapp = {
      enabled = true;
      # The container's own loopback is unreachable through the published port.
      host = "0.0.0.0";
      port = webappPort;
      public_url = "https://${alias}.${config.services.lferrazTailnetAccess.baseHost}";
    };
    # Caddy arrives through the default bridge's gateway; trusting it lets
    # X-Forwarded-Proto mark the session cookies Secure.
    dashboard.trusted_proxies = ["172.17.0.1"];
  };
in {
  # Gateway and Webapp sign-in credentials as KEY=VALUE lines (Docker --env-file syntax).
  age.secrets.hermes-env.rekeyFile = envSecret;

  virtualisation.oci-containers.containers.hermes = {
    # Multi-arch index digest of :latest, re-pinned by `just update-images`.
    image = "nousresearch/hermes-agent@sha256:9e2becbb852d515be0261ae813bffbfc5bd0389446e90e7518f93b4d58be90a0";
    cmd = ["gateway" "run"];
    # Docker publishes ports past the NixOS firewall, so bind to loopback and
    # let Caddy be the only reachable entrypoint.
    ports = ["127.0.0.1:${toString webappPort}:${toString webappPort}"];
    volumes = [
      "${stateDir}:/opt/data"
      # loem's public roots plus the tailnet CA.
      "${config.security.pki.caBundle}:${caBundle}:ro"
    ];
    # Matrix as @claw; MATRIX_PASSWORD and MATRIX_RECOVERY_KEY come from the secret.
    environment = {
      # HTTPX, Requests and Node can bypass the image's system trust store.
      SSL_CERT_FILE = caBundle;
      REQUESTS_CA_BUNDLE = caBundle;
      NODE_EXTRA_CA_CERTS = caBundle;
      MATRIX_HOMESERVER = "https://matrix.lferraz.com";
      MATRIX_USER_ID = "@claw:lferraz.com";
      # The homeserver federates, so only the owner may reach the agent.
      MATRIX_ALLOWED_USERS = "@luiz:lferraz.com";
      MATRIX_E2EE_MODE = "required";
      # Password login runs on every start; without a fixed ID each one is a new
      # device with an empty crypto store.
      MATRIX_DEVICE_ID = "HERMES";
      # Answer every owner message, so threads the agent has not joined get replies too.
      MATRIX_REQUIRE_MENTION = "false";
      # Rooms already answer in a thread per message; direct chats only do when asked.
      MATRIX_DM_AUTO_THREAD = "true";
    };
    environmentFiles = [config.age.secrets.hermes-env.path];
    # Docker copies the host's resolvers when it creates the container; before
    # Tailscale is up that leaves public DNS, which cannot resolve the proxy name.
    extraOptions = ["--dns=100.100.100.100"];
  };

  systemd.services."${config.virtualisation.oci-containers.backend}-hermes" = {
    wants = ["cli-proxy-api.service"];
    after = ["cli-proxy-api.service"];
    # The decrypted path never changes, so restart when the credentials do.
    restartTriggers = [(builtins.hashFile "sha256" envSecret)];
    # Seed the configuration once; Hermes owns and rewrites it afterwards.
    preStart = ''
      install -d -m 0700 -o ${uid} -g ${uid} ${stateDir}
      if [[ ! -e ${stateDir}/config.yaml ]]; then
        install -m 0600 -o ${uid} -g ${uid} ${seedConfigFile} ${stateDir}/config.yaml
      fi
    '';
  };

  services.machineBackups.directories = [
    {
      name = "hermes";
      kind = "sqlite";
      paths = [stateDir];
      # Stopping the gateway would drop conversations and scheduled runs in progress.
      writerCoverageNote = "SQLite databases use consistent online exports. Sessions, memories, skills, credentials and configuration are read live while the gateway runs.";
    }
  ];

  # Preserve the browser's Host and Origin for the Webapp's allowlist checks.
  services.lferrazTailnetAccess.proxy.aliases.${alias} = ''
    reverse_proxy 127.0.0.1:${toString webappPort}
  '';
}
