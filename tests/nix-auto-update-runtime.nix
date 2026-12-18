{pkgs}:
pkgs.runCommand "nix-auto-update-runtime-check" {
  nativeBuildInputs = with pkgs; [
    python3
    git
    which
  ];
} ''
  export HOME="$TMPDIR/home"
  mkdir -p "$HOME"
  python3 -B ${./nix-auto-update-runtime.py} ${../common/nix-auto-update/runner.py}
  touch "$out"
''
