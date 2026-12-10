{
  pkgs,
  lib,
  config,
  ...
}: {
  home.packages = with pkgs; [
    gh # GitHub CLI
    glab # GitLab CLI
    forgejo-cli # Forgejo CLI
    lazygit
  ];

  programs.git = {
    enable = true;

    signing = {
      key = "~/.ssh/id_ed25519.pub";
      signByDefault = true;
    };

    lfs.enable = true;

    includes = [
      {
        condition = "gitdir:~/IsoWorkspaces/Croct/";
        path = "${../../common/rcfiles/gitconfig_croct}";
      }
    ];

    settings = {
      user.name = "Luiz Ferraz";
      user.email = "luiz@lferraz.com";

      url = {
        "ssh://git@github.com/" = {insteadOf = "https://github.com/";};
        "ssh://git@gitlab.com/" = {insteadOf = "https://gitlab.com/";};
        "ssh://git@codeberg.org/" = {insteadOf = "https://codeberg.org/";};
        "ssh://git@git.gay/" = {insteadOf = "https://git.gay/";};
        "ssh://git@git.rudd-agama.ts.net/" = {insteadOf = "https://git.fryuni.dev/";};
      };

      core.excludesfile = "${../../common/rcfiles/gitignore}";

      alias = {
        # Worktree
        wt = "worktree";
        wtl = "worktree list";
        wta = "worktree add";
        wtp = "worktree prune";
      };

      init.defaultBranch = "main";
      tag.gpgSign = true;
      gpg.format = "ssh";

      branch.autoSetupMerge = "simple";
      push = {
        default = "simple";
        autoSetupRemote = true;
      };
    };
  };

  programs.delta = {
    enable = true;
    enableGitIntegration = true;
    options = {
      features = "side-by-side line-numbers";
      navigate = true;
      dark = true;
    };
  };

  programs.zsh.shellAliases = {
    gcpr = "gh pr list | cut -f1,2 | gum filter --height=10 --limit=1 --select-if-one | cut -f1 | xargs gh pr checkout";
  };

  programs.zsh.initContent = lib.mkOrder 200 ''
    source <(${pkgs.glab}/bin/glab completion -s zsh)
  '';

  home.activation."fixGitMaintenance" = lib.hm.dag.entryAfter ["linkGeneration"] ''
    if [[ -f ${lib.escapeShellArg "${config.xdg.configHome}/systemd/user/git-maintenance@.service"} ]]; then
      run ${lib.escapeShellArgs [
      "${pkgs.sd}/bin/sd"
      "/nix/store/[^/]+-git-[^/]+/bin/git\\b"
      "${config.home.profileDirectory}/bin/git"
      "${config.xdg.configHome}/systemd/user/git-maintenance@.service"
    ]}
      run ${pkgs.systemd}/bin/systemctl --user daemon-reload || true
    fi
  '';
}
