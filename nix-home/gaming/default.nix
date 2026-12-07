{pkgs, ...}: {
  home.packages = with pkgs; [
    horizon-launcher
    # prismlauncher
  ];

  programs.obs-studio = {
    enable = true;
    package = pkgs.obs-studio.override {cudaSupport = true;};
  };
}
