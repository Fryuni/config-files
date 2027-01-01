{
  self,
  pkgs,
}: let
  noteHome = self.nixosConfigurations.note.config.home-manager.users.lotus;
  activeHome = ''"''${XDG_STATE_HOME:-$HOME/.local/state}/home-manager/gcroots/current-home/home-path"'';
  commands = let
    bins = builtins.mapAttrs (name: pkg: pkgs.lib.meta.getExe pkg) pkgs;
  in [
    # --- Home Environment ---
    {
      name = "ls-pkg";
      category = "Home";
      help = "List all packages installed in home-manager-path";
      command = ''
        set -o pipefail
        nix-store -q --references ${activeHome} | sed 's/[^-]*-//' | sort --ignore-case
      '';
    }
    {
      name = "ls-gen";
      category = "Home";
      help = "List NixOS generations including the home environment";
      command = ''
        nixos-rebuild list-generations
      '';
    }
    {
      name = "diff";
      category = "Home";
      help = "Compute the package difference that will be applied to home-manager on a switch";
      command = ''
        ${bins.nvd} diff \
          ${activeHome} \
          ${noteHome.home.path}
      '';
    }
    {
      name = "build";
      category = "Home";
      help = "Build home-manager configuration without applying it";
      command = ''
        ${bins.nix} build --no-link --print-out-paths .#nixosConfigurations.note.config.home-manager.users.lotus.home.activationPackage $@
      '';
    }
    {
      name = "update";
      category = "Home";
      help = "Update the flake lock file only";
      command = ''
        ${bins.nix} flake update $@
        ${bins.git} restore --staged .
        ${bins.git} add flake.lock
        ${bins.git} commit -m "chore: Update flake"
      '';
    }

    # NixOS
    {
      name = "os-switch";
      category = "NixOS";
      help = "Apply NixOS configuration and configure it as the default profile";
      command = ''
        sudo nixos-rebuild switch --flake '.#note' $@
      '';
    }
    {
      name = "os-test";
      category = "NixOS";
      help = "Apply NixOS configuration but don't set it on any boot entry";
      command = ''
        sudo nixos-rebuild test --flake '.#note' $@
      '';
    }
    {
      name = "os-diff";
      category = "NixOS";
      help = "Compute the package difference that will be applied to the system on a switch";
      command = ''
        ${bins.nvd} diff \
          /run/current-system \
          ${self.outputs.nixosConfigurations.note.config.system.build.toplevel}
      '';
    }
    {
      name = "os-build";
      category = "NixOS";
      help = "Build NixOS configuration without applying";
      command = ''
        echo "${self.outputs.nixosConfigurations.note.config.system.build.toplevel}"
      '';
    }
    {
      name = "os-boot";
      category = "NixOS";
      help = "Apply NixOS configuration as the default boot profile, but don't load it immediately";
      command = ''
        sudo nixos-rebuild boot --flake '.#note' $@
      '';
    }
    {
      name = "os-boot-offline";
      category = "NixOS";
      help = "Apply NixOS configuration as the default boot profile, but don't load it immediately";
      command = ''
        sudo nixos-rebuild boot --flake '.#note' --option substitute false $@
      '';
    }
    {
      name = "os-purge";
      category = "NixOS";
      help = "Drop a system profile and purges it from the bootloader";
      command = ''
        sudo rm -vrf /nix/var/nix/profiles/system-profiles/$1 /nix/var/nix/profiles/system-profiles/$1-*-link
        sudo /nix/var/nix/profiles/system/bin/switch-to-configuration switch
      '';
    }

    # Utility
    {
      name = "cache-push";
      category = "Utility";
      help = "Queue installable outputs or existing store paths for cache upload";
      command = ''
        exec ${pkgs.lib.getExe (import ./common/nix-store-cache.nix {inherit pkgs;}).command} "$@"
      '';
    }
    {
      name = "wallpaper";
      category = "Utility";
      help = "Assign new random wallpapers to all active monitors";
      command = ''
        ${builtins.head noteHome.systemd.user.services.random-background.Service.ExecStart}
      '';
    }
    {
      name = "clear";
      category = "Utility";
      help = "Clear build result";
      command = ''
        rm -rf ./result
      '';
    }
    {
      name = "fmt";
      category = "Utility";
      help = "Format nix files";
      command = ''
        ${bins.statix} fix
        ${bins.nix} fmt $@
      '';
    }
  ];
  commandToApp = cmd: {
    inherit (cmd) name;
    value = {
      type = "app";
      program = builtins.toString (pkgs.writeShellScript cmd.name cmd.command);
    };
  };
  appList = builtins.map commandToApp commands;
in
  builtins.listToAttrs appList
