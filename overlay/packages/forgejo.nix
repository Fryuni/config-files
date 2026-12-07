{
  callPackage,
  fetchFromGitea,
  lib,
  path,
}: let
  # Reuse nixpkgs' build recipe so the backend and frontend share the fork pin.
  package = import (path + "/pkgs/by-name/fo/forgejo/generic.nix") {
    version = "16.0.3-unstable-2026-12-02";
    rev = "45491f7ab314325742a93b176d0922e75ccbf2e2";
    hash = "sha256-1Jvia687MR9ooklSwIMxThLQNDaqXQ+h79rUXIjg9Ik=";
    npmDepsHash = "sha256-QRANXXDhyPkqa1LPLinRJQtoichN/QXHjCAosrx0K2g=";
    vendorHash = "sha256-O20sIXFaian8O/s4hPPNobAaldSe+2DES7VTa4eX1cU=";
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
