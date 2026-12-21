{
  buildFHSEnv,
  fetchurl,
  lib,
  makeDesktopItem,
  stdenvNoCC,
}: let
  pname = "horizon-launcher";
  version = "0.2.111";

  # Upstream ships dynamically linked Linux binaries, and the launcher downloads
  # Horizon game builds, Mojang's Java runtime (for one-time asset preparation),
  # and native mod build tools at runtime. Running inside an FHS environment lets
  # both the launcher and everything it spawns resolve /lib64/ld-linux-x86-64.so.2
  # along with graphics, audio, keyring, and native mod build libraries.
  unwrapped = stdenvNoCC.mkDerivation {
    pname = "${pname}-unwrapped";
    inherit version;

    src = fetchurl {
      url = "https://github.com/horizon-rust/horizon/releases/download/launcher%400.2.111/horizon-launcher-linux-x86_64.tar.gz";
      hash = "sha256-h9hGuApIF+aFSCNNfMGUS4j78foRxyQ+svtbmY7TmyE=";
    };

    sourceRoot = ".";
    dontConfigure = true;
    dontBuild = true;
    dontStrip = true;
    dontPatchELF = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 horizon-launcher $out/bin/horizon-launcher
      runHook postInstall
    '';
  };

  desktopItem = makeDesktopItem {
    name = pname;
    desktopName = "Horizon";
    genericName = "Game launcher";
    comment = "Install, prepare and play Horizon, Minecraft: Java Edition rewritten in Rust";
    exec = pname;
    icon = "horizon";
    categories = ["Game"];
    startupWMClass = "horizon-launcher";
  };
in
  buildFHSEnv {
    inherit pname version;

    targetPkgs = pkgs:
      with pkgs; [
        # Windowing, graphics, Vulkan, Wayland, X11 (winit + wgpu + GPUI)
        vulkan-loader
        libglvnd
        wayland
        libxkbcommon
        libx11
        libxcb
        libxcursor
        libxext
        libxi
        libxrandr
        libxrender
        libxxf86vm

        # Audio, input, and development headers for native mod builds
        udev
        udev.dev
        alsa-lib
        alsa-lib.dev

        # Desktop integration, fonts, keyring, links, process checks
        fontconfig
        freetype
        dbus
        xdg-utils
        procps

        # Mojang Java runtime dependencies for one-time asset preparation
        zlib
        libxtst

        # Optional GameMode integration
        gamemode

        # Build environment for compiling native mods
        gcc
        glibc.dev
        pkg-config
      ];

    runScript = "${unwrapped}/bin/horizon-launcher";

    # Nix manages launcher updates, so disable in-place self-replacement and
    # keep launcher-generated instance shortcuts pointing at the wrapper on PATH.
    profile = ''
      export HORIZON_LAUNCHER_NO_SELF_UPDATE=1
      export HORIZON_LAUNCHER_DESKTOP_EXEC="''${HORIZON_LAUNCHER_DESKTOP_EXEC:-${pname}}"
      export PKG_CONFIG_PATH="/usr/lib/pkgconfig:/usr/share/pkgconfig:''${PKG_CONFIG_PATH:-}"
    '';

    extraInstallCommands = ''
      install -Dm444 ${desktopItem}/share/applications/${pname}.desktop -t $out/share/applications
      install -Dm444 ${./horizon-launcher/horizon.svg} $out/share/icons/hicolor/scalable/apps/horizon.svg
    '';

    passthru = {
      inherit unwrapped;
    };

    meta = {
      description = "Launcher for Horizon, Minecraft: Java Edition rewritten in Rust";
      homepage = "https://playhorizon.dev";
      license = lib.licenses.lgpl3Plus;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
      platforms = ["x86_64-linux"];
      mainProgram = pname;
    };
  }
