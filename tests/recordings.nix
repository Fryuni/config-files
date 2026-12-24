{
  pkgs,
  lib,
}: let
  fakeFfmpeg = pkgs.writeScriptBin "ffmpeg" ''
    #!${lib.getExe pkgs.python3}
    import os
    import signal
    import sys
    import time

    output_file = sys.argv[-1]
    if os.environ.get("FAKE_FFMPEG_FAIL") == "1":
        with open(output_file, "wb"):
            pass
        sys.stderr.write("simulated ffmpeg startup failure\n")
        sys.exit(1)

    running = True

    def handle_stop(signum, frame):
        global running
        running = False

    signal.signal(signal.SIGTERM, handle_stop)

    with open(output_file, "wb") as f:
        if os.environ.get("FAKE_FFMPEG_EMPTY") != "1":
            f.write(b"ID3fake-mp3-data")
            f.flush()
        while running:
            time.sleep(0.05)
    sys.exit(0)
  '';

  fakeGsr = pkgs.writeScriptBin "gpu-screen-recorder" ''
    #!${lib.getExe pkgs.python3}
    import os
    import signal
    import sys
    import time

    output_file = sys.argv[sys.argv.index("-o") + 1]
    running = True

    def handle_stop(signum, frame):
        global running
        running = False

    signal.signal(signal.SIGINT, handle_stop)
    signal.signal(signal.SIGTERM, handle_stop)

    with open(output_file, "wb") as f:
        f.write(b"ftypfake-mp4-data")
        f.flush()
        while running:
            time.sleep(0.05)
    sys.exit(0)
  '';

  fakeSlop = pkgs.writeShellScriptBin "slop" ''
    printf '641 481 10 20\n'
  '';

  fakeCopyq = pkgs.writeShellScriptBin "copyq" ''
    set -eu
    printf '%s\n' "$@" >"$TEST_COPYQ_LOG"
  '';

  fakeLibnotify = pkgs.writeShellScriptBin "notify-send" ''
    set -eu
    printf '%s\n' "$*" >>"$TEST_NOTIFY_LOG"
  '';

  fakeXdgUtils = pkgs.writeShellScriptBin "xdg-open" ''
    exit 0
  '';

  recordings = import ../nix-home/ui/recordings.nix {
    inherit lib;
    pkgs =
      pkgs
      // {
        ffmpeg = fakeFfmpeg;
        gpu-screen-recorder = fakeGsr;
        slop = fakeSlop;
        copyq = fakeCopyq;
        libnotify = fakeLibnotify;
        xdg-utils = fakeXdgUtils;
      };
  };
in
  pkgs.runCommand "recordings-check" {
    nativeBuildInputs = with pkgs; [
      bash
      coreutils
      findutils
    ];
  } ''
    set -euo pipefail

    assert_fails() {
      if "$@"; then
        printf 'Expected command to fail: %s\n' "$*" >&2
        exit 1
      fi
    }

    count_managed() {
      local dir="$1"
      local ext="$2"
      find "$dir" -maxdepth 1 -type f -regextype posix-extended \
        -regex ".*/recording_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}(_[0-9]+)?\.''${ext}" |
        wc -l
    }

    export HOME="$TMPDIR/home"
    export XDG_RUNTIME_DIR="$TMPDIR/runtime"
    export XDG_VIDEOS_DIR="$TMPDIR/My Videos"
    export XDG_MUSIC_DIR="$TMPDIR/My #Music"
    export TEST_COPYQ_LOG="$TMPDIR/copyq.log"
    export TEST_NOTIFY_LOG="$TMPDIR/notify.log"
    mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$XDG_VIDEOS_DIR/Recordings/sub" "$XDG_MUSIC_DIR/Recordings/sub"

    # Seed unrelated files (including manually named recording_* files) that must never be deleted by rotation.
    printf 'permanent video\n' >"$XDG_VIDEOS_DIR/keep.mp4"
    printf 'permanent audio\n' >"$XDG_MUSIC_DIR/keep.mp3"
    printf 'keep note\n' >"$XDG_VIDEOS_DIR/Recordings/notes.txt"
    printf 'keep interview video\n' >"$XDG_VIDEOS_DIR/Recordings/recording_interview.mp4"
    touch -d "2020-01-01 00:00:00 UTC" "$XDG_VIDEOS_DIR/Recordings/recording_interview.mp4"
    printf 'keep sub\n' >"$XDG_VIDEOS_DIR/Recordings/sub/recording_2020-01-01_00-00-00.mp4"
    printf 'keep note\n' >"$XDG_MUSIC_DIR/Recordings/notes.txt"
    printf 'keep interview audio\n' >"$XDG_MUSIC_DIR/Recordings/recording_interview.mp3"
    touch -d "2020-01-01 00:00:00 UTC" "$XDG_MUSIC_DIR/Recordings/recording_interview.mp3"
    printf 'keep sub\n' >"$XDG_MUSIC_DIR/Recordings/sub/recording_2020-01-01_00-00-00.mp3"

    # Seed 6 older recordings in each directory with distinct mtimes.
    for i in 1 2 3 4 5 6; do
      vfile="$XDG_VIDEOS_DIR/Recordings/recording_2026-01-0''${i}_00-00-00.mp4"
      afile="$XDG_MUSIC_DIR/Recordings/recording_2026-01-0''${i}_00-00-00.mp3"
      printf 'video %s\n' "$i" >"$vfile"
      printf 'audio %s\n' "$i" >"$afile"
      touch -d "2026-01-0''${i} 00:00:00 UTC" "$vfile" "$afile"
    done

    # Both recorders start inactive.
    assert_fails ${lib.getExe recordings.audioRecordActive}
    assert_fails ${lib.getExe recordings.screenRecordActive}
    test -z "$(${lib.getExe recordings.audioRecordStatus})"
    test -z "$(${lib.getExe recordings.screenRecordStatus})"

    # Start audio and video simultaneously; both report active with distinct icons.
    ${lib.getExe recordings.audioRecordToggle}
    ${lib.getExe recordings.screenRecordToggle}

    ${lib.getExe recordings.audioRecordActive}
    ${lib.getExe recordings.screenRecordActive}
    audio_status="$(${lib.getExe recordings.audioRecordStatus})"
    video_status="$(${lib.getExe recordings.screenRecordStatus})"
    [[ "$audio_status" =~ ^\ REC\ [0-9]{2}:[0-9]{2}$ ]]
    [[ "$video_status" =~ ^●\ REC\ [0-9]{2}:[0-9]{2}$ ]]

    # Stop audio recording: verify saved file, clipboard URI, and 5-file rotation.
    ${lib.getExe recordings.audioRecordToggle}
    assert_fails ${lib.getExe recordings.audioRecordActive}
    ${lib.getExe recordings.screenRecordActive}

    audio_count="$(count_managed "$XDG_MUSIC_DIR/Recordings" mp3)"
    test "$audio_count" -eq 5
    test ! -e "$XDG_MUSIC_DIR/Recordings/recording_2026-01-01_00-00-00.mp3"
    test ! -e "$XDG_MUSIC_DIR/Recordings/recording_2026-01-02_00-00-00.mp3"
    test -e "$XDG_MUSIC_DIR/Recordings/recording_2026-01-03_00-00-00.mp3"
    test -e "$XDG_MUSIC_DIR/Recordings/recording_2026-01-06_00-00-00.mp3"
    test -e "$XDG_MUSIC_DIR/Recordings/recording_interview.mp3"

    # Clipboard received text/uri-list (percent-encoded space and #), gnome-copied-files, and text/plain.
    grep -Fx "text/uri-list" "$TEST_COPYQ_LOG"
    grep -Fq "file://$TMPDIR/My%20%23Music/Recordings/recording_" "$TEST_COPYQ_LOG"
    grep -Fx "x-special/gnome-copied-files" "$TEST_COPYQ_LOG"
    grep -Fx "text/plain" "$TEST_COPYQ_LOG"

    # Video recordings were not rotated by audio recording.
    video_pre_count="$(count_managed "$XDG_VIDEOS_DIR/Recordings" mp4)"
    test "$video_pre_count" -eq 7

    # Stop video recording: verify saved file, clipboard URI, and 5-file rotation.
    ${lib.getExe recordings.screenRecordToggle}
    assert_fails ${lib.getExe recordings.screenRecordActive}

    video_count="$(count_managed "$XDG_VIDEOS_DIR/Recordings" mp4)"
    test "$video_count" -eq 5
    test ! -e "$XDG_VIDEOS_DIR/Recordings/recording_2026-01-01_00-00-00.mp4"
    test ! -e "$XDG_VIDEOS_DIR/Recordings/recording_2026-01-02_00-00-00.mp4"
    test -e "$XDG_VIDEOS_DIR/Recordings/recording_2026-01-03_00-00-00.mp4"
    test -e "$XDG_VIDEOS_DIR/Recordings/recording_2026-01-06_00-00-00.mp4"
    test -e "$XDG_VIDEOS_DIR/Recordings/recording_interview.mp4"
    grep -Fq "file://$TMPDIR/My%20Videos/Recordings/recording_" "$TEST_COPYQ_LOG"

    # Unrelated files and subdirectories remain intact.
    test -e "$XDG_VIDEOS_DIR/keep.mp4"
    test -e "$XDG_MUSIC_DIR/keep.mp3"
    test -e "$XDG_VIDEOS_DIR/Recordings/notes.txt"
    test -e "$XDG_VIDEOS_DIR/Recordings/sub/recording_2020-01-01_00-00-00.mp4"
    test -e "$XDG_MUSIC_DIR/Recordings/notes.txt"
    test -e "$XDG_MUSIC_DIR/Recordings/sub/recording_2020-01-01_00-00-00.mp3"

    # Empty/failed audio recording cleans up 0-byte file and preserves existing 5 files.
    FAKE_FFMPEG_EMPTY=1 ${lib.getExe recordings.audioRecordToggle}
    ${lib.getExe recordings.audioRecordToggle}
    audio_after_empty="$(count_managed "$XDG_MUSIC_DIR/Recordings" mp3)"
    test "$audio_after_empty" -eq 5
    test -e "$XDG_MUSIC_DIR/Recordings/recording_2026-01-03_00-00-00.mp3"

    # Startup failure cleans up 0-byte file and exits non-zero.
    assert_fails env FAKE_FFMPEG_FAIL=1 ${lib.getExe recordings.audioRecordToggle}
    audio_after_fail="$(count_managed "$XDG_MUSIC_DIR/Recordings" mp3)"
    test "$audio_after_fail" -eq 5

    # Rotation always protects the newly saved file even if its mtime is older.
    protected="$XDG_MUSIC_DIR/Recordings/recording_2026-01-00_00-00-00.mp3"
    printf 'protected\n' >"$protected"
    touch -d "2025-01-01 00:00:00 UTC" "$protected"
    ${lib.getExe recordings.rotateRecordings} "$XDG_MUSIC_DIR/Recordings" mp3 5 "$protected"
    test -e "$protected"
    test ! -e "$XDG_MUSIC_DIR/Recordings/recording_2026-01-03_00-00-00.mp3"
    test -e "$XDG_MUSIC_DIR/Recordings/recording_interview.mp3"
    test "$(count_managed "$XDG_MUSIC_DIR/Recordings" mp3)" -eq 5

    touch "$out"
  ''
