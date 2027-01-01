{
  callPackage,
  fetchFromGitea,
  lib,
  path,
}: let
  # Reuse nixpkgs' build recipe so the backend and frontend share the fork pin.
  package = import (path + "/pkgs/by-name/fo/forgejo/generic.nix") {
    version = "16.0.3-unstable-2026-12-30";
    rev = "a4b42f0d247a9930f6cae0a86669f87b3c8e79c5";
    hash = "sha256-clGAIMXpXoDWjZQTN3OEG+qSvzAJOnIaWWos8ObfrMw=";
    npmDepsHash = "sha256-LZs9r7/BZaKEMLDeAWEX+qiLQLUrzcpGuh/vHvMfsDQ=";
    vendorHash = "sha256-QIlcD5hPtvPtgdoIq3eiZmglPYLNABUlhv7VGbJJkgk=";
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
        # nix-update only discovers npmDeps on the package it updates.
        inherit (old.frontend) npmDeps;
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
