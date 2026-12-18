{pkgs, ...}: {
  imports = [
    ../common.nix
  ];

  services.nixAutoUpdate.ci.requiredContexts = [
    "Validate / Flake checks (x86_64-linux) (push)"
  ];

  fileSystems."/data" = {
    fsType = "ext4";
    device = "/dev/disk/by-id/google-data";
    autoResize = true;
  };

  environment.systemPackages = with pkgs; [
    tmux
    ripgrep
    twitch-dl
    twitch-cli
  ];

  environment.etc = {
    "downloader/download.sh".source = ./download.sh;
    "downloader/download-and-store.sh".source = ./download-and-store.sh;
  };
}
