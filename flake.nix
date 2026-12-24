{
  description = "Fryuni's NixOS configuration";

  inputs = {
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0.1";
    nixpkgs-stable.url = "https://flakehub.com/f/NixOS/nixpkgs/*";
    nixpkgs-master.url = "github:NixOS/nixpkgs/master";
    nixos-hardware.url = "github:NixOS/nixos-hardware";
    cargo2nix.url = "github:AstroForge-Incorporated/cargo2nix";

    treehouse = {
      url = "github:kunchenguid/treehouse";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    tmux-treehouse.url = "git+https://git.fryuni.dev/Fryuni/tmux-treehouse";
    herdr-treehouse = {
      url = "git+https://git.fryuni.dev/Fryuni/herdr-treehouse?ref=main";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.treehouse.follows = "treehouse";
    };
    forgejo-cli = {
      url = "git+https://git.fryuni.dev/Fryuni/forgejo-cli.git?ref=main";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.utils.follows = "flake-utils";
    };
    nur. url = "github:nix-community/NUR";
    polymc = {
      url = "github:Fryuni/PolyMC/develop";
      inputs.nixpkgs.follows = "nixpkgs-stable";
      inputs.flake-compat.follows = "flake-compat";
    };
    vicinae = {
      url = "github:vicinaehq/vicinae";
      inputs.systems.follows = "systems";
      # Don't follow nixpkgs — use their pinned version for cachix cache hits.
      # Vicinae is a standalone C++ app with no ABI coupling to the rest of the system.
    };
    vicinae-extensions = {
      url = "github:vicinaehq/extensions";
      inputs.vicinae.follows = "vicinae";
      inputs.systems.follows = "systems";
      # inputs.nixpkgs.follows = "nixpkgs";
    };

    determinate = {
      url = "https://flakehub.com/f/DeterminateSystems/determinate/*";
      # inputs.nixpkgs.follows = "nixpkgs";
    };

    systems.url = "github:nix-systems/default";
    nixos-facter.url = "github:nix-community/nixos-facter";
    flake-compat.url = "https://flakehub.com/f/edolstra/flake-compat/1";
    flake-utils = {
      url = "https://flakehub.com/f/numtide/flake-utils/0.1";
      inputs.systems.follows = "systems";
    };
    gomod2nix = {
      url = "github:nix-community/gomod2nix";
      # inputs.nixpkgs.follows = "nixpkgs-master";
      # inputs.flake-utils.follows = "flake-utils";
    };

    agenix = {
      url = "github:ryantm/agenix";
      # inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix-rekey = {
      url = "github:oddlama/agenix-rekey";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    llm-agents = {
      # url = "github:numtide/llm-agents.nix";
      url = "git+https://git.fryuni.dev/Fryuni/llm-agents.nix?ref=main";
      # inputs.nixpkgs.follows = "nixpkgs";
    };
    fenix = {
      url = "https://flakehub.com/f/nix-community/fenix/0.1";
      # inputs.nixpkgs.follows = "nixpkgs-stable";
    };
    zig = {
      url = "https://flakehub.com/f/Fryuni/zig-overlay/0.1";
      # inputs.nixpkgs.follows = "nixpkgs-stable";
      # inputs.flake-compat.follows = "flake-compat";
    };
    home-manager = {
      url = "https://flakehub.com/f/nix-community/home-manager/0.1";
      # inputs.nixpkgs.follows = "nixpkgs";
    };
    direnv = {
      url = "github:direnv/direnv";
      # inputs.nixpkgs.follows = "nixpkgs-master";
      inputs.gomod2nix.follows = "gomod2nix";
      inputs.systems.follows = "systems";
    };
    nix-alien = {
      url = "https://flakehub.com/f/thiagokokada/nix-alien/0.1";
      # inputs.nixpkgs.follows = "nixpkgs-stable";
      inputs.flake-compat.follows = "flake-compat";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    self,
    nixpkgs,
    home-manager,
    flake-utils,
    agenix,
    ...
  } @ attrs: let
    nixpkgsConfig = {
      allowUnfree = true;
      permittedInsecurePackages = [
      ];
      doCheckByDefault = false;
    };

    # Overlay providing pkgs.master and pkgs.stable channel access.
    # Detects cross-compilation from stdenv and adjusts channel imports.
    channelOverlays = final: _: let
      isCross = final.stdenv.buildPlatform.system != final.stdenv.hostPlatform.system;
      channelArgs =
        {config = nixpkgsConfig;}
        // (
          if isCross
          then {
            localSystem = final.stdenv.buildPlatform.system;
            crossSystem = final.stdenv.hostPlatform.system;
          }
          else {
            inherit (final.stdenv.hostPlatform) system;
          }
        );
    in {
      master = import attrs.nixpkgs-master (channelArgs
        // {
          overlays =
            [
              (_: _: {
                unstable = final;
                inherit (final) stable;
              })
            ]
            ++ (import ./overlay/master.nix attrs);
        });
      stable = import attrs.nixpkgs-stable (channelArgs
        // {
          overlays =
            [
              (_: _: {
                unstable = final;
                inherit (final) master;
              })
            ]
            ++ (import ./overlay/stable.nix attrs);
        });
    };

    pkgsFun = system:
      import nixpkgs {
        inherit system;
        config = nixpkgsConfig;

        overlays =
          [channelOverlays]
          ++ (import ./overlay attrs);
      };

    nixosModules = [
      {
        system = flake-utils.lib.system.x86_64-linux;
        boxes = {
          note = [
            ./nixos
            ./nixos/notebook
          ];
          gce-automation = [
            "${nixpkgs}/nixos/modules/virtualisation/google-compute-image.nix"
            ./servers/gce-automation
          ];
          loem = [
            attrs.disko.nixosModules.disko
            ./servers/loem
          ];
        };
      }
      {
        system = flake-utils.lib.system.aarch64-linux;
        boxes = {
          rpi3 = [
            ./servers/rpi3
          ];
        };
      }
    ];

    agenix-rekey = attrs.agenix-rekey.configure {
      userFlake = self;
      nixosConfigurations = builtins.filterAttrs (_: x: x.config ? age) self.nixosConfigurations;
      darwinConfigurations = self.darwinConfigurations or {};
      homeConfigurations = {};
      collectHomeManagerConfigurations = false;
    };

    globalConfig = {
      inherit agenix-rekey;

      templates = import ./templates attrs;

      nixosConfigurations =
        builtins.foldl' (
          acc: entry: let
            buildSystem =
              builtins.currentSystem or flake-utils.lib.system.x86_64-linux;
            isCross = entry.system != buildSystem;
          in
            acc
            // builtins.mapAttrs (hostName: modules:
              nixpkgs.lib.nixosSystem (
                {
                  modules =
                    [
                      agenix.nixosModules.age
                      attrs.agenix-rekey.nixosModules.default
                      ./agenix-rekey.nix
                      ./nixos/modules/machine-backups.nix
                      ./nixos/modules/nix-auto-update.nix
                      {
                        services.nixAutoUpdate.flakeAttr = nixpkgs.lib.mkDefault hostName;
                      }
                    ]
                    ++ modules
                    ++ nixpkgs.lib.optionals (!isCross) [
                      attrs.determinate.nixosModules.default
                    ]
                    ++ nixpkgs.lib.optionals isCross [
                      {
                        nixpkgs.hostPlatform = entry.system;
                        nixpkgs.buildPlatform = buildSystem;
                        nixpkgs.config = nixpkgsConfig;
                        nixpkgs.overlays = [channelOverlays] ++ (import ./overlay attrs);
                      }
                    ];
                  specialArgs = {
                    inputs =
                      attrs
                      // {
                        inherit agenix-rekey;
                      };
                  };
                }
                // nixpkgs.lib.optionalAttrs (!isCross) {
                  inherit (entry) system;
                  pkgs = pkgsFun entry.system;
                }
              ))
            entry.boxes
        ) {}
        nixosModules;

      homeConfigurations."lotus@note" = home-manager.lib.homeManagerConfiguration {
        pkgs = pkgsFun flake-utils.lib.system.x86_64-linux;
        extraSpecialArgs = {
          inputs = attrs;
        };

        modules = [
          agenix.homeManagerModules.age
          ./nix-home
          ./nix-home/notebook.nix
        ];
      };
    };

    perSystemConfig = flake-utils.lib.eachSystem ["aarch64-linux" "x86_64-linux" "aarch64-darwin"] (system: let
      pkgs = pkgsFun system;
      registry = import ./overlay/registry.nix;
      # Family entries dispatch updates but do not name individual packages.
      packageEntries = nixpkgs.lib.filterAttrs (_: entry: !(entry.isFamily or false)) registry;
    in {
      packages =
        builtins.mapAttrs (name: _: pkgs.${name}) packageEntries
        // nixpkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          # Native images have no host secrets or workstation overlays.
          fj-bellows-image =
            (nixpkgs.lib.nixosSystem {
              inherit system;
              modules = [./servers/fj-bellows-image.nix];
            }).config.system.build.runnerImage;
        };
      legacyPackages = pkgs;

      formatter = pkgs.alejandra;

      devShells.default = pkgs.mkShell {
        packages = [];
      };

      checks =
        nixpkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          runner-image-publisher = pkgs.runCommand "runner-image-publisher-check" {} ''
            bash ${./tests/publish-runner-image.sh} ${./.forgejo/publish-runner-image.sh}
            touch $out
          '';
          nix-output-monitor = let
            # A readable derivation for nom, without importing a full build closure.
            buildFixture = builtins.derivation {
              name = "progress-replay";
              inherit system;
              builder = "/bin/sh";
              args = [];
            };
          in
            pkgs.runCommand "nix-output-monitor-check" {
              nativeBuildInputs = [pkgs.python3 pkgs.nix];
            } ''
              export XDG_CACHE_HOME="$TMPDIR/cache"
              export NIX_REMOTE=dummy://
              python3 -B ${./tests/nix-output-monitor.py} ${pkgs.lib.getExe pkgs.nix-output-monitor} \
                ${builtins.unsafeDiscardOutputDependency buildFixture.drvPath}
              touch $out
            '';
          vite-plus-updater =
            pkgs.runCommand "vite-plus-updater-check" {
              nativeBuildInputs = [pkgs.python3];
            } ''
              mkdir -p tests overlay/packages
              cp ${./tests/vite-plus-updater.py} tests/vite-plus-updater.py
              cp ${./overlay/packages/update-vite-plus.py} overlay/packages/update-vite-plus.py
              cp ${./overlay/packages/vite-plus.nix} overlay/packages/vite-plus.nix
              cp -r ${./overlay/packages/vite-plus} overlay/packages/vite-plus
              python3 -B tests/vite-plus-updater.py
              touch $out
            '';
          cloudflare-tunnel-module = import ./tests/cloudflare-tunnel-module.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            cloudflareTunnelModule = ./nixos/modules/networking/cloudflare-tunnel.nix;
          };
          tailnet-access-module = import ./tests/tailnet-access-module.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            tailnetAccessModule = ./nixos/modules/networking/tailnet-access.nix;
          };
          tailscale-file-inbox-module = import ./tests/tailscale-file-inbox-module.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            tailscaleFileInboxModule = ./nixos/modules/networking/tailscale-file-inbox.nix;
          };
          nix-store-cache-module = import ./tests/nix-store-cache-module.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            nixStoreCacheModule = ./nixos/modules/nix-store-cache.nix;
          };
          nix-store-cache-command = import ./tests/nix-store-cache-command.nix {
            inherit pkgs;
          };
          nix-auto-update-module = import ./tests/nix-auto-update-module.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            nixAutoUpdateModule = ./nixos/modules/nix-auto-update.nix;
            homeAutoUpdateModule = ./nix-home/modules/nix-auto-update.nix;
          };
          nix-auto-update-runtime = import ./tests/nix-auto-update-runtime.nix {
            inherit pkgs;
          };
          machine-backups-module = import ./tests/machine-backups-module.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            machineBackupsModule = ./nixos/modules/machine-backups.nix;
          };
          machine-backups-runtime = import ./tests/machine-backups-runtime.nix {
            inherit pkgs;
          };
          metrics-dashboards = import ./tests/metrics-dashboards.nix {
            inherit pkgs;
          };
          recordings = import ./tests/recordings.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
          };
          send-hermes-credentials =
            pkgs.runCommand "send-hermes-credentials-check" {
              nativeBuildInputs = [pkgs.bun];
            } ''
              export HOME="$TMPDIR"
              mkdir -p common/scripts tests
              cp ${./common/scripts/send-hermes-credentials.mts} common/scripts/send-hermes-credentials.mts
              cp ${./tests/send-hermes-credentials.test.ts} tests/send-hermes-credentials.test.ts
              bun test tests/send-hermes-credentials.test.ts
              touch $out
            '';
        }
        // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
          nix-auto-update-coverage = import ./tests/nix-auto-update-coverage.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            inherit (self) nixosConfigurations;
            noteHome = self.homeConfigurations."lotus@note";
          };
          machine-backups-coverage = import ./tests/machine-backups-coverage.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
            profiles = {
              note = {
                machine = self.nixosConfigurations.note.config;
                home = self.homeConfigurations."lotus@note".config;
              };
              loem = {
                machine = self.nixosConfigurations.loem.config;
                home = self.nixosConfigurations.loem.config.home-manager.users.lotus;
              };
            };
          };
        };

      apps = import ./commands.nix {
        inherit self pkgs;
        homeManagerBin = "${home-manager.packages.${system}.home-manager}/bin/home-manager";
      };
    });
  in
    globalConfig // perSystemConfig;
}
