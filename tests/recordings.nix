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

    def log_event(event):
        log_path = os.environ.get("TEST_EVENT_LOG")
        if log_path:
            with open(log_path, "a", encoding="utf-8") as log:
                log.write(f"{event}\n")

    output_file = sys.argv[-1]
    if os.environ.get("FAKE_FFMPEG_FAIL") == "1":
        log_event("ffmpeg-fail")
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
        log_event("ffmpeg-start")
        while running:
            time.sleep(0.05)
    log_event("ffmpeg-stop")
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

  fakePlayerctl = pkgs.writeShellScriptBin "playerctl" ''
    set -eu
    if [[ "''${1:-}" == "-s" ]]; then
      shift
    fi

    if [[ "''${1:-}" == "-l" ]]; then
      if [[ -z "''${TEST_PLAYERCTL_LIST:-}" ]]; then
        exit 1
      fi
      printf '%s\n' "$TEST_PLAYERCTL_LIST"
      exit 0
    fi

    if [[ "''${1:-}" == "-p" ]]; then
      player="$2"
      shift 2
      cmd="''${1:-}"
      state_file="$TEST_PLAYERCTL_DIR/$player"
      case "$cmd" in
        status)
          [[ -f "$state_file" ]] || exit 1
          cat "$state_file"
          ;;
        pause)
          printf 'pause %s\n' "$player" >>"$TEST_EVENT_LOG"
          if [[ -e "$state_file.fail_pause" ]]; then
            exit 1
          fi
          printf 'Paused\n' >"$state_file"
          ;;
        play)
          printf 'play %s\n' "$player" >>"$TEST_EVENT_LOG"
          if [[ -e "$state_file.fail_play" ]]; then
            exit 1
          fi
          printf 'Playing\n' >"$state_file"
          ;;
        *)
          printf 'unexpected %s %s\n' "$cmd" "$player" >>"$TEST_EVENT_LOG"
          exit 99
          ;;
      esac
      exit 0
    fi

    printf 'unexpected args %s\n' "$*" >>"$TEST_EVENT_LOG"
    exit 99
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
        playerctl = fakePlayerctl;
        xdg-utils = fakeXdgUtils;
      };
  };
in
  pkgs.runCommand "recordings-check" {
    nativeBuildInputs = with pkgs; [
      bash
      coreutils
      findutils
      gawk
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
    export TEST_EVENT_LOG="$TMPDIR/events.log"
    export TEST_PLAYERCTL_DIR="$TMPDIR/playerctl"
    mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$XDG_VIDEOS_DIR/Recordings/sub" "$XDG_MUSIC_DIR/Recordings/sub" "$TEST_PLAYERCTL_DIR"
    : >"$TEST_EVENT_LOG"

    export TEST_PLAYERCTL_LIST=$'spotify\nspotify\nbrave.instance123\nvlc\nmpv.instance456\nflaky.player'
    printf 'Playing\n' >"$TEST_PLAYERCTL_DIR/spotify"
    printf 'Playing\n' >"$TEST_PLAYERCTL_DIR/brave.instance123"
    printf 'Paused\n' >"$TEST_PLAYERCTL_DIR/vlc"
    printf 'Stopped\n' >"$TEST_PLAYERCTL_DIR/mpv.instance456"
    printf 'Playing\n' >"$TEST_PLAYERCTL_DIR/flaky.player"
    touch "$TEST_PLAYERCTL_DIR/flaky.player.fail_pause"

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

    # Only playing players were paused (once each), before ffmpeg started; screen recording did not touch playback.
    test "$(grep -Fxc 'pause spotify' "$TEST_EVENT_LOG")" -eq 1
    test "$(grep -Fxc 'pause brave.instance123' "$TEST_EVENT_LOG")" -eq 1
    test "$(grep -Fxc 'pause flaky.player' "$TEST_EVENT_LOG")" -eq 1
    assert_fails grep -Fq 'pause vlc' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'pause mpv.instance456' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'play ' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'unexpected' "$TEST_EVENT_LOG"
    test "$(cat "$TEST_PLAYERCTL_DIR/spotify")" = "Paused"
    test "$(cat "$TEST_PLAYERCTL_DIR/brave.instance123")" = "Paused"
    test "$(cat "$TEST_PLAYERCTL_DIR/vlc")" = "Paused"
    test "$(cat "$TEST_PLAYERCTL_DIR/mpv.instance456")" = "Stopped"
    awk '
      $0 == "pause spotify" { ps = NR }
      $0 == "pause brave.instance123" { pb = NR }
      $0 == "ffmpeg-start" { fs = NR }
      END { exit !(ps > 0 && pb > 0 && fs > ps && fs > pb) }
    ' "$TEST_EVENT_LOG"

    # Simulate spotify disappearing before stop; brave must still resume.
    touch "$TEST_PLAYERCTL_DIR/spotify.fail_play"

    # Stop audio recording: verify saved file, clipboard URI, and 5-file rotation.
    ${lib.getExe recordings.audioRecordToggle}
    assert_fails ${lib.getExe recordings.audioRecordActive}
    ${lib.getExe recordings.screenRecordActive}

    # Only players acknowledged as paused on start were resumed, after ffmpeg stopped.
    test ! -e "$XDG_RUNTIME_DIR/audio-recorder/paused_players"
    test "$(grep -Fxc 'play spotify' "$TEST_EVENT_LOG")" -eq 1
    test "$(grep -Fxc 'play brave.instance123' "$TEST_EVENT_LOG")" -eq 1
    assert_fails grep -Fq 'play vlc' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'play mpv.instance456' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'play flaky.player' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'unexpected' "$TEST_EVENT_LOG"
    test "$(cat "$TEST_PLAYERCTL_DIR/brave.instance123")" = "Playing"
    test "$(cat "$TEST_PLAYERCTL_DIR/vlc")" = "Paused"
    test "$(cat "$TEST_PLAYERCTL_DIR/mpv.instance456")" = "Stopped"
    awk '
      $0 == "ffmpeg-stop" { fe = NR }
      $0 == "play spotify" { rs = NR }
      $0 == "play brave.instance123" { rb = NR }
      END { exit !(fe > 0 && rs > fe && rb > fe) }
    ' "$TEST_EVENT_LOG"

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

    # Empty/failed audio recording cleans up 0-byte file, preserves existing 5 files, and resumes media.
    rm -f "$TEST_PLAYERCTL_DIR/spotify.fail_play"
    export TEST_PLAYERCTL_LIST="spotify"
    printf 'Playing\n' >"$TEST_PLAYERCTL_DIR/spotify"
    : >"$TEST_EVENT_LOG"
    FAKE_FFMPEG_EMPTY=1 ${lib.getExe recordings.audioRecordToggle}
    ${lib.getExe recordings.audioRecordToggle}
    audio_after_empty="$(count_managed "$XDG_MUSIC_DIR/Recordings" mp3)"
    test "$audio_after_empty" -eq 5
    test -e "$XDG_MUSIC_DIR/Recordings/recording_2026-01-03_00-00-00.mp3"
    test ! -e "$XDG_RUNTIME_DIR/audio-recorder/paused_players"
    test "$(cat "$TEST_PLAYERCTL_DIR/spotify")" = "Playing"
    awk '
      $0 == "pause spotify" { p = NR }
      $0 == "ffmpeg-start" { fs = NR }
      $0 == "ffmpeg-stop" { fe = NR }
      $0 == "play spotify" { r = NR }
      END { exit !(p > 0 && fs > p && fe > fs && r > fe) }
    ' "$TEST_EVENT_LOG"

    # Startup failure cleans up 0-byte file, resumes media, and exits non-zero.
    : >"$TEST_EVENT_LOG"
    assert_fails env FAKE_FFMPEG_FAIL=1 ${lib.getExe recordings.audioRecordToggle}
    audio_after_fail="$(count_managed "$XDG_MUSIC_DIR/Recordings" mp3)"
    test "$audio_after_fail" -eq 5
    test ! -e "$XDG_RUNTIME_DIR/audio-recorder/paused_players"
    test "$(cat "$TEST_PLAYERCTL_DIR/spotify")" = "Playing"
    awk '
      $0 == "pause spotify" { p = NR }
      $0 == "ffmpeg-fail" { ff = NR }
      $0 == "play spotify" { r = NR }
      END { exit !(p > 0 && ff > p && r > ff) }
    ' "$TEST_EVENT_LOG"

    # No playing media and a stale paused_players file do not pause or resume anything.
    export TEST_PLAYERCTL_LIST=$'vlc\nmpv.instance456'
    printf 'Paused\n' >"$TEST_PLAYERCTL_DIR/vlc"
    printf 'Stopped\n' >"$TEST_PLAYERCTL_DIR/mpv.instance456"
    printf 'brave.instance123\n' >"$XDG_RUNTIME_DIR/audio-recorder/paused_players"
    : >"$TEST_EVENT_LOG"
    ${lib.getExe recordings.audioRecordToggle}
    ${lib.getExe recordings.audioRecordToggle}
    test ! -e "$XDG_RUNTIME_DIR/audio-recorder/paused_players"
    assert_fails grep -Fq 'pause ' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'play ' "$TEST_EVENT_LOG"
    assert_fails grep -Fq 'unexpected' "$TEST_EVENT_LOG"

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
