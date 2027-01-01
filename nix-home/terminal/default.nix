{
  pkgs,
  config,
  ...
}: {
  imports = [
    ./ai.nix
    ./cli.nix
    ./iamb.nix
    ./neovim.nix
    ./tmux.nix
  ];

  home.packages = with pkgs; [
    pfetch
    openssl
  ];

  programs.starship = {
    enable = true;
    enableBashIntegration = true;
    enableZshIntegration = true;
  };
  xdg.configFile."starship.toml".source = ../../common/rcfiles/starship.toml;

  programs.direnv = {
    enable = true;
    enableZshIntegration = true;
    nix-direnv.enable = true;

    config = {
      global = {
        load_dotenv = true;
      };
    };
  };

  programs.zoxide = {
    enable = true;
    enableZshIntegration = true;
  };

  home.sessionVariables = {
    _ZO_EXCLUDE_DIRS = "/tmp/*:$HOME/.treehouse/*";
  };

  programs.zsh = {
    enable = true;
    autosuggestion.enable = true;
    enableCompletion = true;
    autocd = true;

    initContent = pkgs.lib.mkBefore ''
      setopt cdable_vars

      function tmp() {
        local RETURN_DIR=$(pwd)
        local EPHEMERAL_DIR=$(realpath $(mktemp -d))
        cd "$EPHEMERAL_DIR"
        bash -c "exec $SHELL"
        local EXIT_CODE=$?
        rm -rf "$EPHEMERAL_DIR"
        zoxide remove "$EPHEMERAL_DIR" &> /dev/null || true
        exit $EXIT_CODE
      }
    '';

    dirHashes = {
      nix-system = "/run/current-system";
      nix-boot = "/nix/var/nix/profiles/system";
      nix-hm = "${config.xdg.stateHome}/home-manager/gcroots/current-home";

      syscfg = "$HOME/ZShutils";
      oss = "$HOME/IsoWorkspaces/OSS";
      reviews = "$HOME/IsoWorkspaces/reviews";

      ct = "$HOME/IsoWorkspaces/Croct";
      ct-meta = "$HOME/IsoWorkspaces/Croct/metas";
      ct-infra = "$HOME/IsoWorkspaces/Croct/infra";
      ct-tf = "$HOME/IsoWorkspaces/Croct/infra/terraformation";

      nvc = "$HOME/.config/nvim";
    };

    shellAliases = {
      ls = "ls --color=auto";
      ll = "eza -bghHliS --git";
      la = "eza -bghHliSa --git";
      lg = "lazygit";

      nv = "nvim";
      nivm = "nvim";

      et = "exec t";
      ttmp = "exec t \"$(mktemp -d)\"";
      tx = "t \"$(xplr)\"";
      etx = "exec t \"$(xplr)\"";
      etclone = "exec tclone";

      "refresh-gcloud-credentials" = "gcloud auth print-access-token > /dev/null";
      gselect = "gcloud config configurations activate";

      # Run code inside of a container with the full home context
      drun = "docker run -it --rm -v /run/user/$UID:/run/user/$UID -v /home/lotus:/home/lotus -w \"$(pwd)\" -u $UID:$GID -e HOME=$HOME";

      ns = "nix shell";
      nixc = "nix develop -c";
    };

    siteFunctions = {
      tclone = ''
        local origin="$1"
        local target="$2"

        if [[ -z "$origin" ]]; then
          echo "Usage: tclone <git-repository> [target-directory]"
          return 1
        fi
        if [[ -z "$target" ]]; then
          target="$(basename "$origin" .git)"
        fi

        git clone "$origin" "$target"
        t "$(realpath "$target")"
      '';
    };

    oh-my-zsh = {
      enable = true;
      plugins = [
        "git"
        # "dotenv"
        "gcloud"
        "docker"
        "node"
        "npm"
        "yarn"
        "rust"
        "command-not-found"
        "sudo"
        "systemd"
        "terraform"
        "encode64"
        "httpie"
      ];
    };
  };
}
