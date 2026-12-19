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
    rev = "bc34c2f13b67bb675a0813ef805b34ac6cfaebcf";
    hash = "sha256-48o2Q1c/5pwNxocOlM5juYytFuvgSA2Pi+pc053w60Y=";
  };
  vendorHash = "sha256-V61pcbbfulVoz6JvtCdKkXE9K9q3D6KvF3G3fyBEQoc=";
  subPackages = ["cmd/fj-bellows"];
  postCheck = ''
    go test ./internal/provider/... ./internal/forgejo ./internal/orchestrator
  '';
}
