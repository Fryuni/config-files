{...}: {
  imports = [../nixos/modules/home-manager.nix];

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
    };
  };

  home-manager.users.lotus.imports = [../nix-home/terminal];
}
