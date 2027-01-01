{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}: {
  imports = [
    "${modulesPath}/virtualisation/google-compute-image.nix"
    ../nixos/cubby.nix
  ];

  system.stateVersion = "26.05";
  virtualisation = {
    googleComputeImage = {
      efi = true;
      compressionLevel = 1;
    };
    diskSize = 12288;
    docker.enable = true;
  };
  # Spot workers have no nested KVM. vmTools' QEMU falls back to TCG.
  system.build.runnerImage = lib.overrideDerivation config.system.build.googleComputeImage (_: {
    requiredSystemFeatures = [];
  });

  boot.kernelModules = ["gve"];
  nix.settings.experimental-features = ["nix-command" "flakes"];
  services.nixStoreCache = {
    tokenFile = "/run/fj-bellows-cache-token";
    uploadConcurrency = 4;
    retryDelaySeconds = 15;
  };
  programs.nix-ld.enable = true;
  # Keep large offline manuals (notably Rust's) out of the worker image.
  documentation.doc.enable = false;
  nixpkgs.config.allowUnfreePackages = ["google-chrome"];
  fonts.packages = with pkgs; [liberation_ttf];
  environment.systemPackages = with pkgs; [
    forgejo-runner
    gitMinimal
    wget
    curl
    jq
    sqlite
    duckdb

    google-chrome
    (agent-browser.overrideAttrs (old:
      lib.optionalAttrs (stdenv.hostPlatform.isAarch64 && old.version == "0.45.0") {
        # The 0.45.0 installer rejects Linux ARM64 before it reads the CA file.
        checkFlags = old.checkFlags ++ ["--skip=install_rejects_an_invalid_explicit_ca_before_network_or_daemon"];
      }))
    firefox

    stdenv.cc
    rustc
    cargo
    rustfmt
    clippy
    go
    zig
    nodejs
    bun
    (python3.withPackages (ps: [ps.pip]))
  ];

  # Bellows appends the Forgejo tunnel address at dispatch time.
  environment.etc.hosts.mode = "0644";
  # IPv4LL routes on Docker interfaces divert GCE DNS and metadata at 169.254.169.254.
  networking.dhcpcd.denyInterfaces = ["veth*" "docker*" "br-*"];
  networking.firewall.enable = true;
  security.googleOsLogin.enable = lib.mkForce false;
  users = {
    mutableUsers = false;
    # The only authorized key arrives via instance metadata at boot.
    allowNoPasswordLogin = true;
    users.root.hashedPassword = "!";
  };
  services.openssh = {
    generateHostKeys = false;
    hostKeys = [
      {
        type = "ed25519";
        path = "/run/fj-host-key";
      }
    ];
    authorizedKeysFiles = lib.mkForce ["/run/fj-authorized-key"];
    settings.KbdInteractiveAuthentication = false;
  };
  systemd.services = {
    # Bellows starts these after delivering the per-job token.
    nix-store-cache-upload.wantedBy = lib.mkForce [];
    nix-daemon.unitConfig.ConditionPathExists = config.services.nixStoreCache.tokenFile;
    sshd = {
      wants = ["network-online.target"];
      requires = ["docker.service"];
      after = ["network-online.target" "docker.service"];
      preStart = ''
        umask 077
        for key in fj-host-key fj-authorized-key; do
          ${pkgs.curl}/bin/curl -fsS --retry 10 --retry-all-errors -H 'Metadata-Flavor: Google' \
            "http://169.254.169.254/computeMetadata/v1/instance/attributes/$key" -o "/run/$key"
        done
        touch /run/fj-bellows-ready
      '';
    };
  };
}
