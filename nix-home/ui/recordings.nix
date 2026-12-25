{
  lib,
  pkgs,
}: let
  keepCount = "5";

  rotateRecordings = pkgs.writeShellApplication {
    name = "rotate-recordings";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
    ];
    text = ''
      dir="$1"
      ext="$2"
      keep="$3"
      newest="''${4:-}"

      [[ -d "$dir" ]] || exit 0
      [[ "$ext" =~ ^[A-Za-z0-9]+$ ]] || exit 1
      [[ "$keep" =~ ^[0-9]+$ ]] || exit 1

      name_regex="^recording_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}(_[0-9]+)?\.''${ext}$"

      kept=0
      if [[ -n "$newest" && -e "$newest" ]]; then
        kept=1
      fi

      while IFS= read -r -d "" entry; do
        path="''${entry#* }"
        base="$(basename "$path")"
        [[ "$base" =~ $name_regex ]] || continue
        if [[ -n "$newest" && "$path" -ef "$newest" ]]; then
          continue
        fi
        if ((kept < keep)); then
          kept=$((kept + 1))
        else
          rm -f -- "$path"
        fi
      done < <(
        find "$dir" -maxdepth 1 -type f -name "recording_*.''${ext}" -printf '%T@ %p\0' |
          LC_ALL=C sort -z -t ' ' -k1,1nr -k2r
      )
    '';
  };

  mkRecordStatus = {
    name,
    stateSubdir,
    activeScript,
    icon,
  }:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = with pkgs; [coreutils];
      text = ''
        [[ -n "''${XDG_RUNTIME_DIR:-}" ]] || exit 0
        started_file="$XDG_RUNTIME_DIR/${stateSubdir}/started_at"

        if ! ${lib.getExe activeScript}; then
          exit 0
        fi

        started_at=""
        IFS= read -r started_at <"$started_file" 2>/dev/null || true

        if [[ "$started_at" =~ ^[0-9]+$ ]]; then
          now="$(date +%s)"
          elapsed=$((now - started_at))
          ((elapsed < 0)) && elapsed=0
          if ((elapsed >= 3600)); then
            printf '${icon} REC %02d:%02d:%02d\n' $((elapsed / 3600)) $(((elapsed % 3600) / 60)) $((elapsed % 60))
          else
            printf '${icon} REC %02d:%02d\n' $((elapsed / 60)) $((elapsed % 60))
          fi
        else
          printf '${icon} REC\n'
        fi
      '';
    };

  commonShellHelpers = {
    appName,
    stackTag,
  }: ''
    notify() {
      local urgency="$1"
      local timeout="$2"
      local summary="$3"
      local body="$4"
      notify-send \
        -a ${lib.escapeShellArg appName} \
        -u "$urgency" \
        -t "$timeout" \
        -h string:x-dunst-stack-tag:${stackTag} \
        "$summary" \
        "$body" || true
    }

    write_atomic() {
      local target="$1"
      local content="$2"
      local tmp
      tmp="$(mktemp "$state_dir/.tmp.XXXXXX")"
      printf '%s\n' "$content" >"$tmp"
      mv -f "$tmp" "$target"
    }

    wait_exit() {
      local target_pid="$1"
      local ticks="$2"
      for _ in $(seq 1 "$ticks"); do
        if ! kill -0 "$target_pid" 2>/dev/null; then
          return 0
        fi
        sleep 0.1
      done
      return 1
    }

    unique_output_path() {
      local dir="$1"
      local ext="$2"
      local timestamp candidate suffix
      timestamp="$(date +%Y-%m-%d_%H-%M-%S)"
      candidate="$dir/recording_''${timestamp}.''${ext}"
      suffix=1
      while [[ -e "$candidate" ]]; do
        candidate="$dir/recording_''${timestamp}_''${suffix}.''${ext}"
        suffix=$((suffix + 1))
      done
      printf '%s\n' "$candidate"
    }

    copy_and_notify_saved() {
      local file="$1"
      local open_label="$2"
      local saved_title="$3"
      local file_uri saved_body notify_pid

      file_uri="file://''${file//%/%25}"
      file_uri="''${file_uri// /%20}"
      file_uri="''${file_uri//#/%23}"
      file_uri="''${file_uri//\?/%3F}"
      if copyq copy \
        text/uri-list "''${file_uri}"$'\r\n' \
        x-special/gnome-copied-files "copy"$'\n'"''${file_uri}" \
        text/plain "$file" >/dev/null 2>&1; then
        saved_body="$(basename "$file") — copied to clipboard (click to open)"
      else
        saved_body="$file (clipboard copy failed — click to open)"
      fi

      # Release the lock before waiting for an optional notification click.
      flock -u 9
      exec 9>&-
      (
        action="$(
          notify-send \
            -a ${lib.escapeShellArg appName} \
            -u normal \
            -t 6000 \
            -h string:x-dunst-stack-tag:${stackTag} \
            -A "default=$open_label" \
            "$saved_title" \
            "$saved_body" 2>/dev/null || true
        )"
        if [[ "$action" == "default" ]]; then
          exec xdg-open "$file" >/dev/null 2>&1
        fi
      ) </dev/null >/dev/null 2>&1 &
      notify_pid=$!
      disown "$notify_pid"
    }
  '';

  screenRecordActive = pkgs.writeShellApplication {
    name = "screen-record-active";
    runtimeInputs = with pkgs; [coreutils];
    text = ''
      [[ -n "''${XDG_RUNTIME_DIR:-}" ]] || exit 1
      pid_file="$XDG_RUNTIME_DIR/screen-recorder/pid"

      [[ -f "$pid_file" ]] || exit 1

      pid=""
      IFS= read -r pid <"$pid_file" || true

      [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/cmdline" ]] || exit 1
      kill -0 "$pid" 2>/dev/null || exit 1

      cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
      [[ "$cmdline" == *gpu-screen-recorder* ]]
    '';
  };

  screenRecordStatus = mkRecordStatus {
    name = "screen-record-status";
    stateSubdir = "screen-recorder";
    activeScript = screenRecordActive;
    icon = "●";
  };

  screenRecordToggle = pkgs.writeShellApplication {
    name = "screen-record-toggle";
    runtimeInputs = with pkgs; [
      coreutils
      copyq
      gpu-screen-recorder
      libnotify
      slop
      util-linux
      xdg-utils
    ];
    text = ''
      ${commonShellHelpers {
        appName = "Screen Recorder";
        stackTag = "screen-recorder";
      }}

      if [[ -z "''${XDG_RUNTIME_DIR:-}" || ! -d "$XDG_RUNTIME_DIR" ]]; then
        notify critical 6000 "Screen Recorder unavailable" "XDG_RUNTIME_DIR is not set."
        exit 1
      fi

      state_dir="$XDG_RUNTIME_DIR/screen-recorder"
      pid_file="$state_dir/pid"
      slop_pid_file="$state_dir/slop.pid"
      started_file="$state_dir/started_at"
      output_record="$state_dir/output"
      log_file="$state_dir/log"
      lock_file="$state_dir/lock"

      mkdir -p "$state_dir"
      chmod 700 "$state_dir"

      claim_slop_pid() {
        local expected_pid="$1"
        local current_pid=""
        [[ -f "$slop_pid_file" ]] || return 1
        IFS= read -r current_pid <"$slop_pid_file" || true
        if [[ "$current_pid" == "$expected_pid" ]]; then
          rm -f "$slop_pid_file"
          return 0
        fi
        return 1
      }

      exec 9>"$lock_file"
      flock 9

      # Stop an active recording.
      if ${lib.getExe screenRecordActive}; then
        pid=""
        output_file=""
        IFS= read -r pid <"$pid_file" || true
        IFS= read -r output_file <"$output_record" 2>/dev/null || true

        kill -INT "$pid" 2>/dev/null || true

        stopped_gracefully=0
        if wait_exit "$pid" 150; then
          stopped_gracefully=1
        fi

        stopped="$stopped_gracefully"
        if ((stopped == 0)); then
          kill -TERM "$pid" 2>/dev/null || true
          if wait_exit "$pid" 50; then
            stopped=1
          fi
        fi

        if ((stopped == 0)); then
          notify critical 6000 "Could not stop recording" "gpu-screen-recorder (PID $pid) is still running."
          exit 1
        fi

        rm -f "$pid_file" "$started_file" "$output_record"

        if ((stopped_gracefully == 0)); then
          if [[ -n "$output_file" && -s "$output_file" ]]; then
            ${lib.getExe rotateRecordings} "$(dirname "$output_file")" mp4 ${keepCount} "$output_file" || true
          elif [[ -n "$output_file" && -e "$output_file" ]]; then
            rm -f -- "$output_file"
          fi
          notify critical 6000 "Recording interrupted" "Recorder did not exit cleanly after SIGINT; file at ''${output_file:-unknown} may be incomplete."
          exit 1
        fi

        if [[ -n "$output_file" && -s "$output_file" ]]; then
          ${lib.getExe rotateRecordings} "$(dirname "$output_file")" mp4 ${keepCount} "$output_file" || true
          copy_and_notify_saved "$output_file" "Open video" "Recording saved"
        else
          if [[ -n "$output_file" && -e "$output_file" && ! -s "$output_file" ]]; then
            rm -f -- "$output_file"
          fi
          err_line="$(tail -n 1 "$log_file" 2>/dev/null || true)"
          notify critical 6000 "Recording failed" "''${err_line:-No video file was saved. See $log_file}"
        fi
        exit 0
      fi

      # Clean up stale recording state while holding the lock.
      rm -f "$pid_file" "$started_file" "$output_record"

      # Cancel an in-progress region selection if the hotkey is pressed again.
      if [[ -f "$slop_pid_file" ]]; then
        slop_pid=""
        IFS= read -r slop_pid <"$slop_pid_file" || true
        if [[ "$slop_pid" =~ ^[0-9]+$ && -r "/proc/$slop_pid/cmdline" ]] &&
          kill -0 "$slop_pid" 2>/dev/null; then
          slop_cmdline="$(tr '\0' ' ' <"/proc/$slop_pid/cmdline" 2>/dev/null || true)"
          if [[ "$slop_cmdline" == *slop* ]]; then
            kill "$slop_pid" 2>/dev/null || true
            rm -f "$slop_pid_file"
            exit 0
          fi
        fi
        rm -f "$slop_pid_file"
      fi

      # Select a screen region (or click a window); Esc, right-click, or pressing the hotkey again cancels.
      # Release the lock while waiting for slop so a second press can cancel it.
      slop_tmp="$(mktemp "$state_dir/slop.XXXXXX")"
      slop -q -b 3 -c 1.0,0.18,0.39,0.9 -f '%w %h %x %y' >"$slop_tmp" 2>/dev/null 9>&- &
      slop_pid=$!
      write_atomic "$slop_pid_file" "$slop_pid"
      flock -u 9

      if ! wait "$slop_pid"; then
        flock 9
        claim_slop_pid "$slop_pid" || true
        rm -f "$slop_tmp"
        exit 0
      fi

      flock 9
      if ! claim_slop_pid "$slop_pid"; then
        rm -f "$slop_tmp"
        exit 0
      fi

      w=""
      h=""
      x=""
      y=""
      read -r w h x y <"$slop_tmp" || true
      rm -f "$slop_tmp"

      if [[ -z "$w" || -z "$h" || -z "$x" || -z "$y" ]] || ((w < 2 || h < 2)); then
        exit 0
      fi

      # Re-check under the lock in case another recording started while selecting.
      if ${lib.getExe screenRecordActive}; then
        exit 0
      fi

      # H.264 with yuv420 requires even width and height.
      w=$((w - w % 2))
      h=$((h - h % 2))
      region="''${w}x''${h}+''${x}+''${y}"

      output_dir="''${XDG_VIDEOS_DIR:-$HOME/Videos}/Recordings"
      mkdir -p "$output_dir"
      output_file="$(unique_output_path "$output_dir" mp4)"

      gsr_pid=""
      cleanup_unregistered_recorder() {
        if [[ -n "$gsr_pid" ]]; then
          local exited=1
          if kill -0 "$gsr_pid" 2>/dev/null; then
            exited=0
            kill -INT "$gsr_pid" 2>/dev/null || true
            if wait_exit "$gsr_pid" 50; then
              exited=1
            else
              kill -TERM "$gsr_pid" 2>/dev/null || true
              if wait_exit "$gsr_pid" 50; then
                exited=1
              else
                kill -KILL "$gsr_pid" 2>/dev/null || true
                if wait_exit "$gsr_pid" 20; then
                  exited=1
                fi
              fi
            fi
          fi
          rm -f "$pid_file" "$started_file" "$output_record"
          if ((exited == 1)); then
            wait "$gsr_pid" 2>/dev/null || true
            notify critical 6000 "Recording failed to start" "Could not persist recorder state in $state_dir."
          else
            notify critical 6000 "Recording failed to start" "Could not persist state and gpu-screen-recorder (PID $gsr_pid) did not exit."
          fi
        fi
      }
      trap cleanup_unregistered_recorder EXIT

      gpu-screen-recorder \
        -w region \
        -region "$region" \
        -f 60 \
        -k h264 \
        -ac aac \
        -pixfmt yuv420 \
        -cr limited \
        -q high \
        -cursor yes \
        -a "default_output|default_input" \
        -o "$output_file" \
        </dev/null >"$log_file" 2>&1 9>&- &
      gsr_pid=$!

      started_at="$(date +%s)"
      sleep 0.4
      if ! kill -0 "$gsr_pid" 2>/dev/null; then
        trap - EXIT
        wait "$gsr_pid" 2>/dev/null || true
        if [[ -e "$output_file" && ! -s "$output_file" ]]; then
          rm -f -- "$output_file"
        fi
        err_line="$(tail -n 1 "$log_file" 2>/dev/null || true)"
        notify critical 6000 "Recording failed to start" "''${err_line:-See $log_file}"
        exit 1
      fi

      # Write metadata before atomically publishing the PID file for Polybar.
      write_atomic "$started_file" "$started_at"
      write_atomic "$output_record" "$output_file"
      write_atomic "$pid_file" "$gsr_pid"
      trap - EXIT
      disown "$gsr_pid"

      notify normal 2000 "Recording started" "Press Super+Shift+Print to stop"
    '';
  };

  audioRecordActive = pkgs.writeShellApplication {
    name = "audio-record-active";
    runtimeInputs = with pkgs; [coreutils];
    text = ''
      [[ -n "''${XDG_RUNTIME_DIR:-}" ]] || exit 1
      pid_file="$XDG_RUNTIME_DIR/audio-recorder/pid"

      [[ -f "$pid_file" ]] || exit 1

      pid=""
      IFS= read -r pid <"$pid_file" || true

      [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/cmdline" ]] || exit 1
      kill -0 "$pid" 2>/dev/null || exit 1

      cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
      [[ "$cmdline" == *ffmpeg* && "$cmdline" == *"-f pulse"* ]]
    '';
  };

  audioRecordStatus = mkRecordStatus {
    name = "audio-record-status";
    stateSubdir = "audio-recorder";
    activeScript = audioRecordActive;
    icon = "";
  };

  audioRecordToggle = pkgs.writeShellApplication {
    name = "audio-record-toggle";
    runtimeInputs = with pkgs; [
      coreutils
      copyq
      ffmpeg
      libnotify
      playerctl
      util-linux
      xdg-utils
    ];
    text = ''
      ${commonShellHelpers {
        appName = "Audio Recorder";
        stackTag = "audio-recorder";
      }}

      if [[ -z "''${XDG_RUNTIME_DIR:-}" || ! -d "$XDG_RUNTIME_DIR" ]]; then
        notify critical 6000 "Audio Recorder unavailable" "XDG_RUNTIME_DIR is not set."
        exit 1
      fi

      state_dir="$XDG_RUNTIME_DIR/audio-recorder"
      pid_file="$state_dir/pid"
      started_file="$state_dir/started_at"
      output_record="$state_dir/output"
      paused_players_file="$state_dir/paused_players"
      log_file="$state_dir/log"
      lock_file="$state_dir/lock"

      mkdir -p "$state_dir"
      chmod 700 "$state_dir"

      pause_playing_media() {
        local player status
        local -A seen=()
        local -a players=()

        paused_players=()
        mapfile -t players < <(timeout 2 playerctl -s -l </dev/null 2>/dev/null 9>&- || true)
        for player in "''${players[@]}"; do
          [[ -n "$player" ]] || continue
          [[ -z "''${seen[$player]+x}" ]] || continue
          seen[$player]=1

          status="$(timeout 2 playerctl -s -p "$player" status </dev/null 2>/dev/null 9>&- || true)"
          [[ "$status" == "Playing" ]] || continue

          if timeout 2 playerctl -s -p "$player" pause </dev/null >/dev/null 2>&1 9>&-; then
            paused_players+=("$player")
          fi
        done
      }

      resume_media_players() {
        local player pid
        local -a pids=()

        for player in "$@"; do
          [[ -n "$player" ]] || continue
          timeout 2 playerctl -s -p "$player" play </dev/null >/dev/null 2>&1 9>&- &
          pids+=("$!")
        done
        for pid in "''${pids[@]}"; do
          wait "$pid" 2>/dev/null || true
        done
      }

      exec 9>"$lock_file"
      flock 9

      # Stop an active recording. Use SIGTERM directly: ffmpeg maps SIGTERM to
      # the same graceful flush handler as SIGINT, and background jobs in
      # non-interactive bash start with SIGINT ignored until ffmpeg installs its handler.
      if ${lib.getExe audioRecordActive}; then
        pid=""
        output_file=""
        IFS= read -r pid <"$pid_file" || true
        IFS= read -r output_file <"$output_record" 2>/dev/null || true

        kill -TERM "$pid" 2>/dev/null || true

        stopped_gracefully=0
        if wait_exit "$pid" 150; then
          stopped_gracefully=1
        fi

        stopped="$stopped_gracefully"
        if ((stopped == 0)); then
          kill -KILL "$pid" 2>/dev/null || true
          if wait_exit "$pid" 20; then
            stopped=1
          fi
        fi

        if ((stopped == 0)); then
          notify critical 6000 "Could not stop audio recording" "ffmpeg (PID $pid) is still running."
          exit 1
        fi

        paused_players=()
        if [[ -f "$paused_players_file" ]]; then
          mapfile -t paused_players <"$paused_players_file" 2>/dev/null || true
        fi

        rm -f "$pid_file" "$started_file" "$output_record" "$paused_players_file"

        if (( ''${#paused_players[@]} > 0 )); then
          resume_media_players "''${paused_players[@]}"
        fi

        if ((stopped_gracefully == 0)); then
          if [[ -n "$output_file" && -s "$output_file" ]]; then
            ${lib.getExe rotateRecordings} "$(dirname "$output_file")" mp3 ${keepCount} "$output_file" || true
          elif [[ -n "$output_file" && -e "$output_file" ]]; then
            rm -f -- "$output_file"
          fi
          notify critical 6000 "Audio recording interrupted" "Recorder did not exit cleanly after SIGTERM; file at ''${output_file:-unknown} may be incomplete."
          exit 1
        fi

        if [[ -n "$output_file" && -s "$output_file" ]]; then
          ${lib.getExe rotateRecordings} "$(dirname "$output_file")" mp3 ${keepCount} "$output_file" || true
          copy_and_notify_saved "$output_file" "Open audio" "Audio recording saved"
        else
          if [[ -n "$output_file" && -e "$output_file" && ! -s "$output_file" ]]; then
            rm -f -- "$output_file"
          fi
          err_line="$(tail -n 1 "$log_file" 2>/dev/null || true)"
          notify critical 6000 "Audio recording failed" "''${err_line:-No audio file was saved. See $log_file}"
        fi
        exit 0
      fi

      # Clean up stale recording state while holding the lock.
      rm -f "$pid_file" "$started_file" "$output_record" "$paused_players_file"

      output_dir="''${XDG_MUSIC_DIR:-$HOME/Music}/Recordings"
      mkdir -p "$output_dir"
      output_file="$(unique_output_path "$output_dir" mp3)"

      ffmpeg_pid=""
      paused_players=()
      cleanup_unregistered_recorder() {
        local exited=1
        local state_failed=0
        if [[ -n "$ffmpeg_pid" ]]; then
          state_failed=1
          if kill -0 "$ffmpeg_pid" 2>/dev/null; then
            exited=0
            kill -TERM "$ffmpeg_pid" 2>/dev/null || true
            if wait_exit "$ffmpeg_pid" 50; then
              exited=1
            else
              kill -KILL "$ffmpeg_pid" 2>/dev/null || true
              if wait_exit "$ffmpeg_pid" 20; then
                exited=1
              fi
            fi
          fi
          rm -f "$pid_file" "$started_file" "$output_record" "$paused_players_file"
          if ((exited == 1)); then
            wait "$ffmpeg_pid" 2>/dev/null || true
          fi
        else
          rm -f "$paused_players_file"
        fi

        if (( ''${#paused_players[@]} > 0 )); then
          resume_media_players "''${paused_players[@]}"
          paused_players=()
        fi

        if ((state_failed == 1)); then
          if ((exited == 1)); then
            notify critical 6000 "Audio recording failed to start" "Could not persist recorder state in $state_dir."
          else
            notify critical 6000 "Audio recording failed to start" "Could not persist state and ffmpeg (PID $ffmpeg_pid) did not exit."
          fi
        fi
      }
      trap cleanup_unregistered_recorder EXIT

      pause_playing_media

      ffmpeg \
        -hide_banner \
        -loglevel error \
        -nostdin \
        -f pulse \
        -i default \
        -vn \
        -ac 2 \
        -ar 48000 \
        -c:a libmp3lame \
        -q:a 2 \
        "$output_file" \
        </dev/null >"$log_file" 2>&1 9>&- &
      ffmpeg_pid=$!

      started_at="$(date +%s)"
      sleep 0.4
      if ! kill -0 "$ffmpeg_pid" 2>/dev/null; then
        trap - EXIT
        wait "$ffmpeg_pid" 2>/dev/null || true
        if [[ -e "$output_file" && ! -s "$output_file" ]]; then
          rm -f -- "$output_file"
        fi
        if (( ''${#paused_players[@]} > 0 )); then
          resume_media_players "''${paused_players[@]}"
        fi
        err_line="$(tail -n 1 "$log_file" 2>/dev/null || true)"
        notify critical 6000 "Audio recording failed to start" "''${err_line:-See $log_file}"
        exit 1
      fi

      # Write metadata before atomically publishing the PID file for Polybar.
      if (( ''${#paused_players[@]} > 0 )); then
        write_atomic "$paused_players_file" "$(printf '%s\n' "''${paused_players[@]}")"
      fi
      write_atomic "$started_file" "$started_at"
      write_atomic "$output_record" "$output_file"
      write_atomic "$pid_file" "$ffmpeg_pid"
      trap - EXIT
      disown "$ffmpeg_pid"

      notify normal 2000 "Audio recording started" "Press Super+Shift+M to stop"
    '';
  };
in {
  inherit
    rotateRecordings
    screenRecordActive
    screenRecordStatus
    screenRecordToggle
    audioRecordActive
    audioRecordStatus
    audioRecordToggle
    ;
}
