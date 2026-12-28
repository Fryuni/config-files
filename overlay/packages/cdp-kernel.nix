{
  buildNpmPackage,
  bun,
  fetchFromGitHub,
  lib,
  makeWrapper,
  nodejs,
  stdenv,
}:
buildNpmPackage rec {
  pname = "cdp-kernel";
  version = "0.20.1";

  src = fetchFromGitHub {
    owner = "tlockney";
    repo = "cdp-kernel";
    tag = "v${version}";
    hash = "sha256-Kc7HOijjcFtmdBH9Kv6WRBms/Yf2WNej/uRsbmRpGBQ=";
  };

  npmDepsHash = "sha256-NPVASstSo/Wnx4wT8PGfMHF6C+jQ9MguxdZl7yJuSUs=";

  nativeBuildInputs = [makeWrapper];

  # Only compile the Node CLI/kernel bundle; the browser worker bundle is unused.
  buildPhase = ''
    runHook preBuild
    ./node_modules/.bin/tsc -p tsconfig.build.json
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    npm prune --omit=dev
    find node_modules -type d -empty -delete

    mkdir -p $out/lib/cdp-kernel
    cp -r package.json dist runtime node_modules $out/lib/cdp-kernel/

    makeWrapper ${lib.getExe nodejs} $out/bin/cdp-kernel \
      --add-flags "$out/lib/cdp-kernel/dist/main.js" \
      --suffix PATH : "${lib.makeBinPath [bun nodejs]}" \
      --suffix LD_LIBRARY_PATH : "${lib.makeLibraryPath [stdenv.cc.cc.lib]}"

    runHook postInstall
  '';

  meta = {
    description = "Jupyter kernel for TypeScript and JavaScript supporting Bun, Node, and Deno runtimes";
    homepage = "https://github.com/tlockney/cdp-kernel";
    license = lib.licenses.mit;
    mainProgram = "cdp-kernel";
    platforms = lib.platforms.linux;
  };
}
