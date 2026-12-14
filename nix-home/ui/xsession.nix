{
  config,
  lib,
  pkgs,
  ...
}: let
  colors = {
    background = "#252a34";
    background-alt = "#3b4354";
    foreground = "#F1FAEE";
    primary = "#08D9D6";
    secondary = "#047672";
    alert = "#ff2e63";
    disabled = "#707880";
  };

  modifier = "Mod4";
  terminal = lib.getExe pkgs.ghostty;
  flameshot = lib.getExe pkgs.flameshot;
  i3lock = lib.getExe pkgs.i3lock;
  rofi = lib.getExe config.programs.rofi.package;
  copyq = lib.getExe pkgs.copyq;
  brightnessctl = lib.getExe pkgs.brightnessctl;
  pamixer = lib.getExe pkgs.pamixer;
  playerctl = lib.getExe pkgs.playerctl;
  t3CodeLaunchOrFocus = pkgs.writeShellApplication {
    name = "t3-code-launch-or-focus";
    runtimeInputs = [pkgs.i3 pkgs.jq];
    text = ''
      # Match both the runtime WM_CLASS and the desktop entry's StartupWMClass.
      if i3-msg '[class="(?i)^(com[.]t3tools[.])?t3code$"] focus' |
        jq -e 'any(.[]; .success)' >/dev/null; then
        exit 0
      fi

      exec ${lib.getExe pkgs.llm-agents.t3code-desktop}
    '';
  };
  findCursor = "${lib.getExe pkgs.find-cursor} --size 280 --distance 35 --line-width 6 --color ${lib.escapeShellArg colors.primary} --repeat 2 --grow";
  workspaceOutputsConfig = "${config.xdg.cacheHome}/i3/workspace-outputs.conf";
  generateWorkspaceOutputs = pkgs.writeShellApplication {
    name = "generate-i3-workspace-outputs";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.xrandr
    ];
    text = ''
      output_file=${lib.escapeShellArg workspaceOutputsConfig}
      mkdir -p "$(dirname "$output_file")"

      mapfile -t outputs < <(
        xrandr --listactivemonitors |
          awk '
            /^Monitors:/ { next }
            NF && match($3, /([+-][0-9]+)([+-][0-9]+)$/, position) {
              printf "%d\t%d\t%s\n", position[1], position[2], $NF
            }
          ' |
          sort -n -k1,1 -k2,2 -k3,3 |
          cut -f3
      )

      temporary="$(mktemp "$output_file.XXXXXX")"
      trap 'rm -f "$temporary"' EXIT

      if (( ''${#outputs[@]} > 0 )); then
        for workspace in {1..10}; do
          output_index=$(((workspace - 1) % ''${#outputs[@]}))
          printf 'workspace %d output %s\n' "$workspace" "''${outputs[$output_index]}" >>"$temporary"
        done
      fi

      if [[ ! -e "$output_file" ]] || ! cmp -s "$temporary" "$output_file"; then
        mv "$temporary" "$output_file"
      fi

      printf '%s\n' "$output_file"
    '';
  };
  seedAutorandrProfiles = pkgs.writeShellApplication {
    name = "seed-autorandr-profiles";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      config_root="''${XDG_CONFIG_HOME:-$HOME/.config}/autorandr"
      mkdir -p "$config_root"

      for profile in docked mobile; do
        source="/etc/xdg/autorandr/$profile"
        destination="$config_root/$profile"
        if [[ -d "$source" && ! -e "$destination" && ! -L "$destination" ]]; then
          temporary="$(mktemp -d --tmpdir="$config_root" ".$profile.XXXXXX")"
          cp -R "$source/." "$temporary/"
          chmod -R u+rwX "$temporary"
          if ! mv -T "$temporary" "$destination" 2>/dev/null; then
            rm -rf "$temporary"
          fi
        fi
      done
    '';
  };
  configureDisplays = pkgs.writeShellApplication {
    name = "configure-displays";
    runtimeInputs = [
      pkgs.arandr
      pkgs.autorandr
      pkgs.zenity
    ];
    text = ''
      ${lib.getExe seedAutorandrProfiles}
      arandr

      config_root="''${XDG_CONFIG_HOME:-$HOME/.config}/autorandr"
      while profile="$(zenity --entry \
        --title="Save display profile" \
        --text="Enter a new profile name for this display layout:" \
        --ok-label="Save")"; do
        if [[ ! "$profile" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
          zenity --error --title="Invalid profile name" \
            --text="Use letters, numbers, dots, underscores, or hyphens; start with a letter or number."
          continue
        fi
        if [[ -e "$config_root/$profile" || -L "$config_root/$profile" ]]; then
          zenity --error --title="Profile already exists" \
            --text="The profile ‘$profile’ already exists. Choose a different name."
          continue
        fi
        if autorandr --save "$profile" --match-edid; then
          zenity --info --title="Display profile saved" \
            --text="Saved the current layout as ‘$profile’."
          exit 0
        fi
        zenity --error --title="Could not save profile" \
          --text="autorandr could not save ‘$profile’."
      done
    '';
  };
  selectDisplayProfile = pkgs.writeShellApplication {
    name = "select-display-profile";
    runtimeInputs = [
      pkgs.autorandr
      pkgs.zenity
    ];
    text = ''
      ${lib.getExe seedAutorandrProfiles}
      mapfile -t profiles < <(autorandr --detected --match-edid)
      if (( ''${#profiles[@]} == 0 )); then
        zenity --info --title="No matching display profiles" \
          --text="No saved profiles match the currently connected displays."
        exit 0
      fi

      profile="$(printf '%s\n' "''${profiles[@]}" | zenity --list \
        --title="Select display profile" \
        --text="Profiles matching the connected displays:" \
        --column="Profile" \
        --hide-header)" || exit 0
      [[ -n "$profile" ]] || exit 0

      if ! autorandr --load "$profile" --match-edid; then
        zenity --error --title="Could not load profile" \
          --text="autorandr could not load ‘$profile’."
        exit 1
      fi
    '';
  };
  configureDisplaysDesktop = pkgs.makeDesktopItem {
    name = "configure-displays";
    desktopName = "Configure Displays";
    comment = "Arrange displays and save an autorandr profile";
    exec = lib.getExe configureDisplays;
    icon = "preferences-desktop-display";
    categories = ["Settings" "HardwareSettings"];
  };
  selectDisplayProfileDesktop = pkgs.makeDesktopItem {
    name = "select-display-profile";
    desktopName = "Select Display Profile";
    comment = "Load a profile matching the connected displays";
    exec = lib.getExe selectDisplayProfile;
    icon = "video-display";
    categories = ["Settings" "HardwareSettings"];
  };
  openwhisprI3Autostart = pkgs.writeShellApplication {
    name = "openwhispr-i3-autostart";
    runtimeInputs = [pkgs.systemd];
    text = ''
      systemctl --user start ydotoold.service
      exec ${lib.getExe pkgs.openwhispr}
    '';
  };
  i3FocusAndCenter = pkgs.writeShellApplication {
    name = "i3-focus-and-center";
    runtimeInputs = [
      pkgs.i3
      pkgs.xdotool
    ];
    text = ''
      i3-msg focus "$1" >/dev/null

      window="$(xdotool getwindowfocus)"
      WIDTH=0
      HEIGHT=0
      eval "$(xdotool getwindowgeometry --shell "$window")"
      xdotool mousemove --sync --window "$window" "$((WIDTH / 2))" "$((HEIGHT / 2))"
    '';
  };
  screenRecordActive = pkgs.writeShellApplication {
    name = "screen-record-active";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      [[ -n "''${XDG_RUNTIME_DIR:-}" ]] || exit 1
      pid_file="$XDG_RUNTIME_DIR/screen-recorder/pid"

      [[ -f "$pid_file" ]] || exit 1

      pid=""
      IFS= read -r pid <"$pid_file" || true

      [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/cmdline" ]] &&
        kill -0 "$pid" 2>/dev/null &&
        tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q 'gpu-screen-recorder'
    '';
  };
  screenRecordStatus = pkgs.writeShellApplication {
    name = "screen-record-status";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      [[ -n "''${XDG_RUNTIME_DIR:-}" ]] || exit 0
      started_file="$XDG_RUNTIME_DIR/screen-recorder/started_at"

      if ! ${lib.getExe screenRecordActive}; then
        exit 0
      fi

      started_at=""
      IFS= read -r started_at <"$started_file" 2>/dev/null || true

      if [[ "$started_at" =~ ^[0-9]+$ ]]; then
        now="$(date +%s)"
        elapsed=$((now - started_at))
        ((elapsed < 0)) && elapsed=0
        if ((elapsed >= 3600)); then
          printf '● REC %02d:%02d:%02d\n' $((elapsed / 3600)) $(((elapsed % 3600) / 60)) $((elapsed % 60))
        else
          printf '● REC %02d:%02d\n' $((elapsed / 60)) $((elapsed % 60))
        fi
      else
        printf '● REC\n'
      fi
    '';
  };
  screenRecordToggle = pkgs.writeShellApplication {
    name = "screen-record-toggle";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.copyq
      pkgs.gnugrep
      pkgs.gpu-screen-recorder
      pkgs.libnotify
      pkgs.slop
      pkgs.util-linux
      pkgs.xdg-utils
    ];
    text = ''
      notify() {
        local urgency="$1"
        local timeout="$2"
        local summary="$3"
        local body="$4"
        notify-send \
          -a "Screen Recorder" \
          -u "$urgency" \
          -t "$timeout" \
          -h string:x-dunst-stack-tag:screen-recorder \
          "$summary" \
          "$body" || true
      }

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
          notify critical 6000 "Recording interrupted" "Recorder did not exit cleanly after SIGINT; file at ''${output_file:-unknown} may be incomplete."
          exit 1
        fi

        if [[ -n "$output_file" && -s "$output_file" ]]; then
          if copyq copy \
            text/uri-list "file://''${output_file}"$'\r\n' \
            x-special/gnome-copied-files "copy"$'\n'"file://''${output_file}" \
            text/plain "$output_file" >/dev/null 2>&1; then
            saved_body="$(basename "$output_file") — copied to clipboard (click to open)"
          else
            saved_body="$output_file (clipboard copy failed — click to open)"
          fi

          # Release the lock before waiting for an optional notification click.
          flock -u 9
          exec 9>&-
          (
            action="$(
              notify-send \
                -a "Screen Recorder" \
                -u normal \
                -t 6000 \
                -h string:x-dunst-stack-tag:screen-recorder \
                -A "default=Open video" \
                "Recording saved" \
                "$saved_body" 2>/dev/null || true
            )"
            if [[ "$action" == "default" ]]; then
              exec xdg-open "$output_file" >/dev/null 2>&1
            fi
          ) </dev/null >/dev/null 2>&1 &
          notify_pid=$!
          disown "$notify_pid"
        else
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
          kill -0 "$slop_pid" 2>/dev/null &&
          tr '\0' ' ' <"/proc/$slop_pid/cmdline" 2>/dev/null | grep -q 'slop'; then
          kill "$slop_pid" 2>/dev/null || true
          rm -f "$slop_pid_file"
          exit 0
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
      output_file="$output_dir/recording_$(date +%Y-%m-%d_%H-%M-%S).mp4"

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
in {
  home.packages = [
    pkgs.autotiling
    pkgs.brightnessctl
    pkgs.copyq
    pkgs.dunst
    pkgs.flameshot
    pkgs.i3lock
    pkgs.libnotify
    pkgs.networkmanagerapplet
    pkgs.pavucontrol
    pkgs.pamixer
    pkgs.playerctl
    pkgs.slop
    configureDisplays
    selectDisplayProfile
    configureDisplaysDesktop
    selectDisplayProfileDesktop
    screenRecordToggle
  ];

  # Xorg derives 137 DPI from the combined displays; 96 DPI is 100% scale.
  xresources.properties."Xft.dpi" = 96;

  xsession = {
    enable = true;
    scriptPath = ".hm-xsession";

    windowManager.i3 = {
      enable = true;
      package = pkgs.i3;

      config = {
        inherit modifier terminal;

        fonts = {
          names = ["JetBrainsMono Nerd Font"];
          size = 16.0;
        };

        gaps = {
          inner = 3;
          outer = 6;
          smartBorders = "on";
        };

        floating = {
          inherit modifier;
          titlebar = false;
        };
        menu = "${rofi} -show drun";
        bars = [];

        startup = [
          {
            command = "xset r rate 200 30";
            always = true;
            notification = false;
          }
          {
            command = "${lib.getExe seedAutorandrProfiles} && ${lib.getExe pkgs.autorandr} --change --default horizontal --match-edid && ${lib.getExe pkgs.xrandr} --dpi 96 && ${pkgs.i3}/bin/i3-msg reload && ${pkgs.i3}/bin/i3-msg 'workspace number 1; workspace number 2; workspace number 1'";
            always = true;
            notification = false;
          }
          {
            command = "${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1";
            always = true;
            notification = false;
          }
          {
            command = lib.getExe pkgs.autotiling;
            always = true;
            notification = false;
          }
          {
            command = lib.getExe openwhisprI3Autostart;
            notification = false;
          }
        ];

        keybindings = {
          # Core applications and session controls.
          "${modifier}+Return" = "exec ${terminal}";
          "${modifier}+Shift+Return" = "exec ${terminal} -e herdr";
          "${modifier}+q" = "kill";
          "${modifier}+m" = "exit";
          "${modifier}+n" = "exec thunar";
          "${modifier}+Shift+n" = "exec ${pkgs.networkmanagerapplet}/bin/nm-connection-editor";
          "${modifier}+d" = "exec ${rofi} -show drun";
          "${modifier}+space" = "exec vicinae toggle";
          "${modifier}+t" = "exec --no-startup-id ${lib.getExe t3CodeLaunchOrFocus}";
          "${modifier}+b" = "exec ${lib.getExe config.programs.chromium.finalPackage}";
          "${modifier}+Shift+b" = "exec ${lib.getExe pkgs.master.google-chrome}";

          # Window state. i3's global fullscreen is the closest X11 equivalent
          # to a maximized fullscreen window that remains above the bar.
          "${modifier}+f" = "fullscreen toggle";
          "${modifier}+Shift+f" = "fullscreen toggle global";
          "${modifier}+v" = "floating toggle";
          "${modifier}+p" = "sticky toggle";

          # Rofi and clipboard utilities.
          "${modifier}+c" = "exec ${rofi} -show calc -modi calc -no-show-match -no-sort";
          "${modifier}+x" = "exec ${rofi} -show power-menu -modi power-menu:rofi-power-menu";
          "${modifier}+z" = "exec ${rofi} -modi emoji -show emoji";
          "${modifier}+Shift+v" = "exec ${copyq} menu";

          # Native X11 Flameshot commands own the X clipboard directly.
          "Print" = "exec ${flameshot} gui";
          "Shift+Print" = "exec ${flameshot} full -c";
          "${modifier}+Print" = "exec ${flameshot} screen -c";
          "--release ${modifier}+Shift+Print" = "exec --no-startup-id ${lib.getExe screenRecordToggle}";
          "${modifier}+l" = "exec ${i3lock} -c 252a34";
          "${modifier}+Pause" = "exec --no-startup-id ${findCursor}";

          # Keep keyboard-driven focus and the pointer on the same window.
          "${modifier}+Left" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} left";
          "${modifier}+Right" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} right";
          "${modifier}+Up" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} up";
          "${modifier}+Down" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} down";
          "${modifier}+h" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} left";
          "${modifier}+j" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} down";
          "${modifier}+k" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} up";
          "${modifier}+semicolon" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} right";
          "${modifier}+Tab" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} next";
          "${modifier}+Shift+Tab" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} prev";

          # Move focused containers with arrows or the HJKL cluster.
          "${modifier}+Shift+Left" = "move left";
          "${modifier}+Shift+Right" = "move right";
          "${modifier}+Shift+Up" = "move up";
          "${modifier}+Shift+Down" = "move down";
          "${modifier}+Shift+h" = "move left";
          "${modifier}+Shift+j" = "move down";
          "${modifier}+Shift+k" = "move up";
          "${modifier}+Shift+l" = "move right";

          # Tiling, tabbed groups, and pseudotile's floating equivalent.
          "${modifier}+s" = "layout toggle split";
          "${modifier}+e" = "floating toggle";
          "${modifier}+g" = "layout tabbed";
          "${modifier}+w" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} next";
          "${modifier}+Shift+w" = "exec --no-startup-id ${lib.getExe i3FocusAndCenter} prev";

          # Workspaces and moving containers to them.
          "${modifier}+1" = "workspace number 1";
          "${modifier}+2" = "workspace number 2";
          "${modifier}+3" = "workspace number 3";
          "${modifier}+4" = "workspace number 4";
          "${modifier}+5" = "workspace number 5";
          "${modifier}+6" = "workspace number 6";
          "${modifier}+7" = "workspace number 7";
          "${modifier}+8" = "workspace number 8";
          "${modifier}+9" = "workspace number 9";
          "${modifier}+0" = "workspace number 10";
          "${modifier}+bracketleft" = "workspace prev";
          "${modifier}+bracketright" = "workspace next";
          "${modifier}+a" = "workspace back_and_forth";
          "${modifier}+Shift+1" = "move container to workspace number 1; workspace number 1";
          "${modifier}+Shift+2" = "move container to workspace number 2; workspace number 2";
          "${modifier}+Shift+3" = "move container to workspace number 3; workspace number 3";
          "${modifier}+Shift+4" = "move container to workspace number 4; workspace number 4";
          "${modifier}+Shift+5" = "move container to workspace number 5; workspace number 5";
          "${modifier}+Shift+6" = "move container to workspace number 6; workspace number 6";
          "${modifier}+Shift+7" = "move container to workspace number 7; workspace number 7";
          "${modifier}+Shift+8" = "move container to workspace number 8; workspace number 8";
          "${modifier}+Shift+9" = "move container to workspace number 9; workspace number 9";
          "${modifier}+Shift+0" = "move container to workspace number 10; workspace number 10";
          "${modifier}+Control+Shift+1" = "move container to workspace number 1";
          "${modifier}+Control+Shift+2" = "move container to workspace number 2";
          "${modifier}+Control+Shift+3" = "move container to workspace number 3";
          "${modifier}+Control+Shift+4" = "move container to workspace number 4";
          "${modifier}+Control+Shift+5" = "move container to workspace number 5";
          "${modifier}+Control+Shift+6" = "move container to workspace number 6";
          "${modifier}+Control+Shift+7" = "move container to workspace number 7";
          "${modifier}+Control+Shift+8" = "move container to workspace number 8";
          "${modifier}+Control+Shift+9" = "move container to workspace number 9";
          "${modifier}+Control+Shift+0" = "move container to workspace number 10";

          # Scratchpad and workspace cycling.
          "${modifier}+minus" = "scratchpad show";
          "${modifier}+Shift+minus" = "move scratchpad";
          "${modifier}+button4" = "workspace prev";
          "${modifier}+button5" = "workspace next";

          # Resize mode and direct resizing retain the directional bindings.
          "${modifier}+r" = "mode resize";
          "${modifier}+Control+Left" = "resize shrink width 20 px or 20 ppt";
          "${modifier}+Control+Right" = "resize grow width 20 px or 20 ppt";
          "${modifier}+Control+Up" = "resize shrink height 20 px or 20 ppt";
          "${modifier}+Control+Down" = "resize grow height 20 px or 20 ppt";
          "${modifier}+Control+h" = "resize shrink width 20 px or 20 ppt";
          "${modifier}+Control+l" = "resize grow width 20 px or 20 ppt";
          "${modifier}+Control+k" = "resize shrink height 20 px or 20 ppt";
          "${modifier}+Control+j" = "resize grow height 20 px or 20 ppt";

          # Hardware media and brightness keys.
          "XF86AudioRaiseVolume" = "exec ${pamixer} -i 5";
          "XF86AudioLowerVolume" = "exec ${pamixer} -d 5";
          "XF86AudioMute" = "exec ${pamixer} -t";
          "XF86AudioPlay" = "exec ${playerctl} play-pause";
          "XF86AudioPrev" = "exec ${playerctl} previous";
          "XF86AudioNext" = "exec ${playerctl} next";
          "XF86MonBrightnessUp" = "exec ${brightnessctl} set +5%";
          "XF86MonBrightnessDown" = "exec ${brightnessctl} set 5%-";
        };

        modes.resize = {
          Left = "resize shrink width 20 px or 20 ppt";
          Right = "resize grow width 20 px or 20 ppt";
          Up = "resize shrink height 20 px or 20 ppt";
          Down = "resize grow height 20 px or 20 ppt";
          h = "resize shrink width 20 px or 20 ppt";
          j = "resize grow height 20 px or 20 ppt";
          k = "resize shrink height 20 px or 20 ppt";
          l = "resize grow width 20 px or 20 ppt";
          Return = "mode default";
          Escape = "mode default";
        };

        colors = {
          focused = {
            text = colors.primary;
            background = colors.background-alt;
            border = colors.primary;
            childBorder = colors.primary;
            indicator = colors.alert;
          };
          focusedInactive = {
            text = colors.foreground;
            background = colors.background-alt;
            border = colors.background-alt;
            childBorder = colors.secondary;
            indicator = colors.alert;
          };
          unfocused = {
            text = colors.foreground;
            inherit (colors) background;
            border = colors.background;
            childBorder = colors.background;
            indicator = colors.alert;
          };
        };

        window = {
          border = 2;
          titlebar = false;
        };
      };

      extraConfig = ''
        include `${lib.getExe generateWorkspaceOutputs}`

        for_window [class="(?i)^(org\.pulseaudio\.pavucontrol|pavucontrol)$"] floating enable
        for_window [class="(?i)^nm-connection-editor$"] floating enable
        for_window [class="(?i)^bitwarden$"] floating enable
        for_window [class="(?i)^(org\.gnome\.Calculator|gnome-calculator)$"] floating enable
        for_window [class="(?i)^(org\.gnome\.Nautilus|nautilus)$" title="(?i).*properties.*"] floating enable
        for_window [title="(?i)^picture-in-picture$"] floating enable, sticky enable
        for_window [class="(?i)^flameshot$"] floating enable, sticky enable
        for_window [title="(?i)^flameshot(-pin)?$"] floating enable, sticky enable
        no_focus [class="open-whispr" title="Voice Recorder"]
        for_window [class="open-whispr" title="Voice Recorder"] floating enable, border none
      '';
    };
  };

  xdg.configFile."autorandr/postswitch.d/50-reload-i3-workspaces" = {
    source = pkgs.writeShellScript "reload-i3-workspaces" ''
      ${pkgs.i3}/bin/i3-msg reload >/dev/null 2>&1 || true
    '';
    executable = true;
  };

  services.copyq.enable = true;

  services.dunst = {
    enable = true;
    settings.global = {
      dmenu = "${rofi} -dmenu -p dunst";
      frame_color = colors.primary;
      mouse_left_click = "do_action, close_current";
      separator_color = "frame";
    };
  };

  services.flameshot = {
    enable = true;
    package = pkgs.flameshot;
    settings.General = {
      showStartupLaunchMessage = false;
      useX11LegacyScreenshot = true;
    };
  };

  services.gnome-keyring = {
    enable = true;
    components = ["secrets"];
  };

  services.network-manager-applet.enable = true;

  services.picom = {
    enable = true;
    backend = "glx";
    vSync = true;
    settings = {
      unredir-if-possible = true;
      xrender-sync-fence = true;
      corner-radius = 4;
      round-borders = 1;
      # opacity-rule = [
      #   "80:!focused && !fullscreen && !I3_FLOATING_WINDOW@"
      # ];
      rounded-corners-exclude = [
        "window_type = 'dock'"
        "window_type = 'desktop'"
      ];
    };
  };

  services.polybar = {
    enable = true;
    package = pkgs.polybar.override {
      i3Support = true;
      pulseSupport = true;
      iwSupport = true;
    };
    config = {
      "bar/main" = {
        width = "100%";
        height = 40;
        inherit (colors) background;
        inherit (colors) foreground;
        line-size = 2;
        line-color = colors.primary;
        border-size = 0;
        padding = 0;
        module-margin = 1;
        font-0 = "JetBrainsMono Nerd Font:style=Regular:size=14;4";
        modules-left = "i3";
        modules-center = "xwindow";
        modules-right = "recording pulseaudio wlan battery date";
        tray-position = "right";
        tray-padding = 2;
        enable-ipc = true;
      };

      "module/i3" = {
        type = "internal/i3";
        pin-workspaces = false;
        enable-click = true;
        enable-scroll = false;
        label-focused = "%index%";
        label-focused-foreground = colors.primary;
        label-focused-background = colors.background-alt;
        label-focused-underline = colors.primary;
        label-focused-padding = 2;
        label-unfocused = "%index%";
        label-unfocused-padding = 2;
        label-visible = "%index%";
        label-visible-padding = 2;
        label-urgent = "%index%";
        label-urgent-foreground = colors.alert;
        label-urgent-padding = 2;
      };

      "module/xwindow" = {
        type = "internal/xwindow";
        label = "%title:0:40:...%";
        format = "<label>";
        format-prefix = "  ";
        format-prefix-foreground = colors.primary;
        label-empty = "NixOS";
      };

      "module/recording" = {
        type = "custom/script";
        interval = 1;
        exec-if = lib.getExe screenRecordActive;
        exec = lib.getExe screenRecordStatus;
        click-left = lib.getExe screenRecordToggle;
        format-foreground = colors.foreground;
        format-background = colors.alert;
        format-padding = 2;
      };

      "module/pulseaudio" = {
        type = "internal/pulseaudio";
        format-volume = "<ramp-volume> <label-volume>";
        label-volume = "%percentage%%";
        label-muted = " muted";
        label-muted-foreground = colors.disabled;
        ramp-volume-0 = "";
        ramp-volume-1 = "";
        ramp-volume-2 = "";
      };

      "module/wlan" = {
        type = "internal/network";
        interface = "wlp61s0";
        interval = 5;
        format-connected = "<label-connected>";
        format-disconnected = "<label-disconnected>";
        label-connected = "%essid%";
        label-disconnected = "Disconnected";
        format-connected-prefix = "直 ";
        format-connected-prefix-foreground = colors.primary;
        format-disconnected-prefix = "睊 ";
        format-disconnected-foreground = colors.disabled;
        format-disconnected-prefix-foreground = colors.disabled;
      };

      "module/battery" = {
        type = "internal/battery";
        battery = "BAT0";
        adapter = "AC";
        label-charging = "%percentage%%";
        label-discharging = "%percentage%%";
        label-full = "%percentage%%";
        format-charging = "<label-charging>";
        format-discharging = "<label-discharging>";
        format-full = "<label-full>";
        format-charging-prefix = " ";
        format-discharging-prefix = " ";
        format-full-prefix = " ";
        format-charging-prefix-foreground = colors.primary;
        format-discharging-prefix-foreground = colors.foreground;
        format-full-prefix-foreground = colors.primary;
      };

      "module/date" = {
        type = "internal/date";
        interval = 1;
        date = "%Y-%m-%d %H:%M";
        label = "%date%";
        format = "<label>";
        format-prefix = "";
        format-foreground = colors.background;
        format-background = colors.primary;
        format-padding = 2;
      };

      settings = {
        screenchange-reload = true;
        pseudo-transparency = true;
      };
    };
    script = ''
      polybar --reload main &
    '';
  };

  systemd.user.services = {
    copyq = {
      Unit.PartOf = lib.mkForce ["hm-graphical-session.target"];
      Install.WantedBy = lib.mkForce ["hm-graphical-session.target"];
    };

    dunst = {
      Unit.PartOf = lib.mkForce ["hm-graphical-session.target"];
      Install.WantedBy = lib.mkForce ["hm-graphical-session.target"];
    };

    flameshot = {
      Unit.PartOf = lib.mkForce ["hm-graphical-session.target"];
      Install.WantedBy = lib.mkForce ["hm-graphical-session.target"];
    };

    network-manager-applet = {
      Unit.PartOf = lib.mkForce ["hm-graphical-session.target"];
      Install.WantedBy = lib.mkForce ["hm-graphical-session.target"];
    };

    picom = {
      Unit.PartOf = lib.mkForce ["hm-graphical-session.target"];
      Install.WantedBy = lib.mkForce ["hm-graphical-session.target"];
    };

    polybar = {
      Unit.PartOf = lib.mkForce ["hm-graphical-session.target"];
      Install.WantedBy = lib.mkForce ["hm-graphical-session.target"];
    };

    # Polybar only embeds X11 tray icons; bridge StatusNotifierItem applications.
    snixembed = {
      Unit = {
        Description = "StatusNotifierItem bridge for Polybar";
        After = ["graphical-session-pre.target"];
        Before = ["vicinae.service"];
        PartOf = ["hm-graphical-session.target"];
      };
      Service = {
        Type = "dbus";
        BusName = "org.kde.StatusNotifierWatcher";
        ExecStart = "${pkgs.snixembed}/bin/snixembed";
        Environment = ["GDK_BACKEND=x11"];
        Restart = "on-failure";
      };
      Install.WantedBy = ["hm-graphical-session.target"];
    };

    # Wait for the bridge to own the watcher instead of Vicinae's fallback host.
    vicinae.Unit = {
      Requires = ["snixembed.service"];
      After = ["snixembed.service"];
    };

    ydotoold = {
      Unit = {
        Description = "ydotool daemon";
        Documentation = "man:ydotoold(8)";
        PartOf = ["graphical-session.target"];
      };
      Service = {
        ExecStart = "${pkgs.ydotool}/bin/ydotoold";
        Restart = "on-failure";
      };
      Install.WantedBy = ["graphical-session.target"];
    };
  };
}
