{
  callPackage,
  fetchFromGitea,
  lib,
  path,
}: let
  # Reuse nixpkgs' build recipe so the backend and frontend share the fork pin.
  package = import (path + "/pkgs/by-name/fo/forgejo/generic.nix") {
    version = "16.0.3-unstable-2026-12-16";
    rev = "26ff5c7b0b8409e9572537ea02e18012197d561d";
    hash = "sha256-dxW1JkL3UDzZJXo8KH9uFwTQDkY9IukdHNHxbDaP1gU=";
    npmDepsHash = "sha256-7O0Fr6xtEQWAaSp7sCHhdIZPGxKAdttS2Oa2C+aNVjA=";
    vendorHash = "sha256-4gg2c36BYKB3zLE8iYSyqbZncbz4s3Qd/szVV6FIr8s=";
  };
in
  (callPackage package {
    fetchFromCodeberg = args:
      fetchFromGitea (args
        // {
          domain = "git.fryuni.dev";
          owner = "Fryuni";
        });
  }).overrideAttrs (old: {
    # nixpkgs backports this upstream commit, which the fork branch already has.
    patches = lib.filter (patch: (patch.name or "") != "go_1_27.patch") old.patches;
    # This branch adds a test that makes real HTTP requests to example.com.
    checkFlags = map (flag: flag + "|^TestActivityPubMatchesList$") old.checkFlags;
    doCheck = false;
    passthru =
      old.passthru
      // {
        updateScript = [../update-fork.sh "forgejo" "forgejo" "overlay/packages/forgejo.nix" "--no-commit"];
      };
    meta =
      old.meta
      // {
        homepage = "https://git.fryuni.dev/Fryuni/forgejo";
        changelog = "https://git.fryuni.dev/Fryuni/forgejo/commits/branch/forgejo";
        maintainers = [lib.maintainers.fryuni];
      };
  })
