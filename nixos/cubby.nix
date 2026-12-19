{
  imports = [./modules/nix-store-cache.nix];

  services.nixStoreCache = {
    enable = true;
    endpoint = "https://nix-cache.fryuni.dev";
  };
  nix.settings.trusted-public-keys = [
    "cubby-17bc3f6008:JMUmCk66H+G5s8997FRIkFSBY3tHRrqdV443N7E++cA="
  ];
}
