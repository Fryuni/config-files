# Package registry: the authoritative seam for custom overlay packages.
#
# Each entry is keyed by its public overlay attribute name (or family name for
# specialized families). An entry may declare:
#
#   package - path to the package file exposed by the registry-driven overlay
#             (overlay/packages/default.nix) via callPackage. Entries without
#             `package` are exposed by their own overlay module (utils.nix,
#             patches/, or a specialized family directory).
#
#   isFamily - true for specialized updater families, which are excluded from
#              the flat flake packages export. All other entries export the
#              final overlaid package under their registry name.
#
#   update  - automatic update strategy. Omitted for entries that are
#             intentionally not automatically updateable:
#               { kind = "nix-update"; args = [...]; }
#                   invokes nix-update against packages.x86_64-linux.<name>
#                   using the short package name and the given extra arguments.
#               { kind = "command"; command = "<path> [args...]"; }
#                   delegates to a specialized updater script. The script
#                   owns its algorithm, generated data, staging, and commit
#                   behavior.
#
# The aggregate update command (`just update-overlays`) and single-package
# dispatch (`just update-package <name>` / `overlay/update.sh <name>`) are both
# derived from this file; do not hand-maintain package lists elsewhere.
#
# Adding an ordinary package = drop `<name>.nix` in overlay/packages/ plus one
# entry here. Nothing else.
{
  # --- Ordinary packages: registry-owned exposure + nix-update ---

  cdp-kernel = {
    package = ./packages/cdp-kernel.nix;
    update = {
      kind = "nix-update";
      args = [
        "--version-regex"
        ''^v?([0-9]+\.[0-9]+\.[0-9]+)$''
      ];
    };
  };

  # CPAMP 2.x changes the archive layout and requires a separate migration of Loem’s data.
  cpa-manager-plus = {
    package = ./packages/cpa-manager-plus.nix;
    update = {
      kind = "nix-update";
      args = [
        "--use-github-releases"
        "--version-regex"
        ''^v?(1\.[0-9]+\.[0-9]+)$''
      ];
    };
  };

  fj-bellows.package = ./packages/fj-bellows;

  # The fork carries upstream's backport tags, so nix-update's branch mode
  # would take the version prefix from whichever release line tagged last.
  forgejo = {
    package = ./packages/forgejo.nix;
    update = {
      kind = "command";
      command = "overlay/update-fork.sh forgejo forgejo overlay/packages/forgejo.nix";
    };
  };

  # Releases are served from GitHub or Horizon's mirror while GitHub hides the org.
  horizon-launcher = {
    package = ./packages/horizon-launcher.nix;
    update = {
      kind = "command";
      command = "overlay/packages/update-horizon-launcher.py";
    };
  };

  # Upstream publishes no tags or releases; follow the default branch.
  novelmaker = {
    package = ./packages/novelmaker.nix;
    update = {
      kind = "nix-update";
      args = ["--version=branch=main"];
    };
  };

  # Upstream tags hours before publishing the release; until then the tag is
  # in the ATOM feed but the AppImage 404s, so follow published releases only.
  openwhispr = {
    package = ./packages/openwhispr.nix;
    update = {
      kind = "nix-update";
      args = [
        "--use-github-releases"
        "--url"
        "https://github.com/OpenWhispr/openwhispr"
        "--version-regex"
        ''^v?(1\.[0-9]+\.[0-9]+)$''
        "--custom-dep"
        "appImage"
      ];
    };
  };

  # Binary and npm toolchain versions/hashes must be updated together.
  vite-plus = {
    package = ./packages/vite-plus.nix;
    update = {
      kind = "command";
      command = "overlay/packages/update-vite-plus.py";
    };
  };

  # --- Override entries: exposure owned by overlay/patches ---

  restic.update = {
    kind = "nix-update";
    args = ["--version=branch=master"];
  };

  t-smart-tmux-session-manager.update = {
    kind = "nix-update";
    args = ["--version=branch=main"];
  };

  # --- Specialized families: exposure + updater owned by the family dir ---

  pulumi = {
    isFamily = true;
    update = {
      kind = "command";
      command = "overlay/pulumi/update.sh";
    };
  };

  rustCrates = {
    isFamily = true;
    update = {
      kind = "command";
      command = "overlay/rustPackages/update.mjs";
    };
  };
}
