{
  config,
  pkgs,
  ...
}: {
  imports = [
    ./cubby.nix
  ];

  age.secrets.nix-access-tokens.rekeyFile = ../secrets/nix-access-tokens;

  age.secrets.nix-store-cache-token = {
    rekeyFile = ../secrets/nix-store-cache-token;
    mode = "0600";
    owner = "root";
    group = "root";
  };
  services.nixStoreCache.tokenFile = config.age.secrets.nix-store-cache-token.path;

  services.machineBackups.inventory.classifiedRegenerable = [
    {
      path = "/var/lib/nix-store-cache";
      reason = "Nix cache upload counters and pending upload queue are rebuildable package-cache metadata.";
    }
  ];

  nix.extraOptions = let
    secrets = config.age.secrets or {};
    secretInclude = pkgs.lib.optionalString (secrets ? nix-access-tokens) "!include ${secrets.nix-access-tokens.path}";
  in ''
    ${secretInclude}
  '';

  programs.nix-ld.enable = true;

  nix.settings = {
    trusted-users = ["@wheel"];

    experimental-features = [
      "nix-command"
      "flakes"
    ];

    auto-optimise-store = true;

    substituters = [
      "https://nix-shell.cachix.org"
      "https://nix-gaming.cachix.org"
      "https://nix-community.cachix.org"
      "https://nixpkgs.cachix.org"
      "https://fryuni.cachix.org"
      "https://zig-overlay.cachix.org"
      "https://cache.numtide.com"
      "https://vicinae.cachix.org"
    ];
    trusted-public-keys = [
      "nix-shell.cachix.org-1:kat3KoRVbilxA6TkXEtTN9IfD4JhsQp1TPUHg652Mwc="
      "nix-gaming.cachix.org-1:nbjlureqMbRAxR1gJ/f3hxemL9svXaZF/Ees8vCUUs4="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "nixpkgs.cachix.org-1:q91R6hxbwFvDqTSDKwDAV4T5PxqXGxswD8vhONFMeOE="
      "fryuni.cachix.org-1:YCNe73zqPG2YLIxxJkTXDz3/VFKcCiZAvHDIjEJIoDQ="
      "zig-overlay.cachix.org-1:MCS36+WBxE8vqfE4j5BnCAx0Gse9EnTLSukAvP8JwtA="
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
      "vicinae.cachix.org-1:1kDrfienkGHPYbkpNj1mWTr7Fm1+zcenzgTizIcI3oc="
    ];

    plugin-files = [];
  };

  nix.gc = {
    automatic = false;
    dates = "weekly";
    options = "--delete-older-than 7d";
  };

  programs.nh = {
    enable = true;
    clean = {
      enable = true;
      dates = "daily";
      extraArgs = "--keep-since 7d --optimise";
    };
  };
}
