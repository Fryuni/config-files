# Hetzner Loem server configuration
{pkgs, ...}: {
  imports = [
    ../../nixos/modules/docker.nix
    ../../nixos/modules/jupyterhub.nix
    ../../nixos/modules/software-raid.nix
    ../../nixos/modules/t3code.nix

    ../common.nix
    ../remoteDev.nix

    ./bia-hermes.nix
    ./cpa-manager-plus.nix
    ./cli-proxy-api.nix
    ./disko.nix
    ./docker-registry.nix
    ./executor.nix
    ./fava.nix
    ./fj-bellows.nix
    ./forgejo.nix
    ./github-actions.nix
    ./hermes.nix
    ./matrix.nix
    ./metrics
    ./networking.nix
    ./novelmaker.nix
    ./postgresql.nix
    ./soft-serve.nix
  ];

  hardware.facter.reportPath = ./facter.json;

  # Ignore overlong pathnames when fscking fetched objects (large monorepos).
  programs.git = {
    enable = true;
    config.fetch.fsck.largePathname = "ignore";
  };

  environment.systemPackages = with pkgs; [
    postgresql
  ];

  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
    devices = ["/dev/sda" "/dev/sdb"];
  };

  # Let this x86_64 server execute common ARM Linux builders through QEMU.
  boot.binfmt.emulatedSystems = [
    "aarch64-linux"
    "armv6l-linux"
    "armv7l-linux"
  ];

  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBYY0uHuJGkwcZOsZLqUgdNw6FMxYkz5pY0YeUgmr8dw"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICphbHvsvJiWjPAV8+JlUZfMHZtXIcp9L+cxn6Y9pjBZ"
  ];

  nix = {
    distributedBuilds = true;
    settings = {
      cores = 3;
      max-jobs = 2;
    };
  };

  services.nixAutoUpdate.ci.requiredContexts = [
    "Validate / NixOS loem toplevel (push)"
    "Validate / Flake checks (x86_64-linux) (push)"
  ];
  services.nixStoreCache.uploadConcurrency = 4;
  services.machineBackups = {
    enable = true;
    peerHost = "note";
    maintenance.enable = true;
  };
}
