{
  buildGoModule,
  fetchFromGitea,
}:
buildGoModule {
  pname = "fj-bellows";
  version = "0-unstable-2026-12-19";
  src = fetchFromGitea {
    domain = "git.fryuni.dev";
    owner = "Fryuni";
    repo = "fj-bellows";
    rev = "bc532f25a1969912fa17cac18d6d7ba01beeb3ad";
    hash = "sha256-fFwf8HNFnAjsCmfPnOvtZK39SBzlvwGVhJx2r7aedIU=";
  };
  vendorHash = "sha256-V61pcbbfulVoz6JvtCdKkXE9K9q3D6KvF3G3fyBEQoc=";
  subPackages = ["cmd/fj-bellows"];
  postCheck = ''
    go test ./internal/provider/... ./internal/forgejo ./internal/orchestrator
  '';
}
