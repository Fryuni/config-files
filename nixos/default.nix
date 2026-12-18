{
  config,
  lib,
  pkgs,
  ...
}: {
  imports = [
    # Include the results of the hardware scan.
    ./nix-settings.nix
    ./modules/networking
    ./modules/i3.nix
    ./users.nix
    ./audio.nix
    ./registries.nix
    ./sshHosts.nix
  ];

  # Set your time zone.
  time.timeZone = "America/Sao_Paulo";
  services.machineBackups.inventory.classifiedRegenerable = [
    {
      path = "/var/lib/systemd/timesync";
      reason = "NTP clock synchronization state is rebuilt from network time; it is not application data.";
    }
  ];

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT = "en_US.UTF-8";
    LC_MONETARY = "en_US.UTF-8";
    LC_NAME = "en_US.UTF-8";
    LC_NUMERIC = "en_US.UTF-8";
    LC_PAPER = "en_US.UTF-8";
    LC_TELEPHONE = "en_US.UTF-8";
    LC_TIME = "en_US.UTF-8";
  };

  # Enable the X11 windowing system.
  services.xserver.enable = true;

  # Display manager - SDDM on X11
  services.displayManager.sddm = {
    enable = true;
    wayland.enable = false;
  };
  # Default to Home Manager's i3 X11 session (Plasma and plain i3 remain selectable in SDDM).
  services.displayManager.defaultSession = "home-manager-i3";

  # Keep Plasma available as an alternative
  services.desktopManager.plasma6.enable = true;

  # Plasma enables the Orca screen reader by default, but its executable
  # conflicts with the Orca AI orchestrator.
  services.orca.enable = false;

  # DrKonqi's systemd-coredump integration is currently crashing on GUI login
  # while replaying coredumps accumulated before the graphical session starts.
  # Keep systemd-coredump storage available, but stop the Plasma notification
  # bridge from picking up and launching notifications for those dumps.
  systemd.services."drkonqi-coredump-processor@".enable = false;
  systemd.user.services = {
    "drkonqi-coredump-launcher@".enable = false;
    drkonqi-coredump-pickup.enable = false;
  };
  systemd.user.sockets.drkonqi-coredump-launcher.enable = false;

  # services.xserver.desktopManager.xfce.enable = true;
  programs.thunar = {
    enable = true;
    plugins = with pkgs; [
      thunar-archive-plugin
      thunar-volman
    ];
  };
  services.gvfs.enable = true; # Enable automounting for removable media
  services.tumbler.enable = true;

  # Configure keymap in X11
  services.xserver.xkb = {
    layout = "us";
    variant = "alt-intl";
  };

  # Configure console keymap
  console.keyMap = "us";

  # Restrict ptrace to descendants and declared tracers. Wine's
  # ReadProcessMemory needs this: each Wine process declares its wineserver as
  # tracer (PR_SET_PTRACER), which scope 2 or 3 would refuse. CVE-2026-46333,
  # which motivated scope 3, is fixed since kernel 6.18.31.
  boot.kernel.sysctl."kernel.yama.ptrace_scope" = 1;

  # Enable CUPS to print documents.
  services.printing.enable = false;

  services.libinput = {
    enable = true;
    touchpad = {
      naturalScrolling = true;
      tapping = true;
      disableWhileTyping = true;
    };
  };

  environment.systemPackages = with pkgs; [
    curl
    wget
    git
    dig
    htop
    btop
    gnumake
    xarchiver
    cachix
    agenix
    bubblewrap
    socat
  ];

  # xdg.portal.enable = true;
  # services.flatpak.enable = true;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  system.stateVersion = "26.05";
  services.nixAutoUpdate.enable = lib.mkDefault true;
}
