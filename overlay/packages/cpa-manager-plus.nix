{
  stdenvNoCC,
  fetchurl,
}: let
  pname = "cpa-manager-plus";
  version = "2.0.4";
  sourceRoot = "cpamp-native-v2_v${version}_linux_amd64";
in
  stdenvNoCC.mkDerivation {
    inherit pname version sourceRoot;

    src = fetchurl {
      url = "https://github.com/cpamp-hq/cpamp/releases/download/v${version}/${sourceRoot}.tar.gz";
      hash = "sha256-BFGRV4JPCickuoPxFVr0EN1HjvsgkUiBdQsLhqJK7Bw=";
    };

    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      install -Dm755 cpampctl $out/cpampctl
      install -Dm755 -t $out/bin bin/{cpamp,cpamp-launcher,cpamp-ingress,cpamp-user-mode.sh}
    '';

    meta.mainProgram = "cpamp";
  }
