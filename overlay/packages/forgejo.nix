{
  callPackage,
  fetchFromGitea,
  lib,
  path,
}: let
  # Reuse nixpkgs' build recipe so the backend and frontend share the fork pin.
  package = import (path + "/pkgs/by-name/fo/forgejo/generic.nix") {
    version = "16.0.3-unstable-2026-12-20";
    rev = "4540a5b1d4da69f345e70bf056f7c557aca61c8f";
    hash = "sha256-UCVmiMtLJmzpZ21iUrInUDe/Au5zoer1wa1oASvcuDQ=";
    npmDepsHash = "sha256-7O0Fr6xtEQWAaSp7sCHhdIZPGxKAdttS2Oa2C+aNVjA=";
    vendorHash = "sha256-X5Gn6mLSwB7IeEb6eWlP5IDM7xKCfLKqxWI/+/ZV/xY=";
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
