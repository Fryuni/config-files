{
  callPackage,
  fetchFromGitea,
  lib,
  path,
}: let
  # Reuse nixpkgs' build recipe so the backend and frontend share the fork pin.
  package = import (path + "/pkgs/by-name/fo/forgejo/generic.nix") {
    version = "16.0.3-unstable-2026-11-25";
    rev = "0c531c6c1fb85db76acd3b6a96984595e5ac1934";
    hash = "sha256-P9WzZxzmBr88gFnB+mdyNdXbYDvGRtGIvjgLU0NUdWc=";
    npmDepsHash = "sha256-IjWhDYewobHG57taeJLKjhm/6/YKH5uiEse1nos3g3I=";
    vendorHash = "sha256-4pjrHK4akKjEzV2QBIcTu1XDF6jFarT8tZDAdy9xZuA=";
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
