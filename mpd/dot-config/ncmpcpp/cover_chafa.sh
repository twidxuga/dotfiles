#!/usr/bin/env bash
# Album art for a tmux pane, drawn with chafa (sixel). Run it in its own pane:
#   ~/.config/ncmpcpp/cover_chafa.sh
#
# tmux understands sixel and tracks the image itself, so the art stays in its
# pane through splits, zooms and window switches. No overlay windows and no
# position arithmetic, so it does not depend on X11.
#
# It asks mpd for the art directly (embedded picture, then the folder's cover
# file) and does not need ncmpcpp's execute_on_song_change hook.
# Needs: chafa, mpc, file.

export MPD_HOST="${MPD_HOST:-/tmp/mpd-socket}"
MUSIC_DIR="${MUSIC_DIR:-$HOME/Audio/Music}"
DEFAULT_ART="${DEFAULT_ART:-$HOME/Pictures/default-album-art.png}"
ENCODER="$HOME/.config/ranger/sixel_encode.py" # optional; needs Pillow and numpy
LAST_ART="/tmp/album_cover.png" # written by cover_obs.sh; shown while stopped

for cmd in chafa mpc file; do
  command -v "$cmd" >/dev/null || { echo "$0: $cmd not found" >&2; exit 1; }
done

dir=$(mktemp -d "${TMPDIR:-/tmp}/cover_chafa.XXXXXX") || exit 1
art="$dir/art"
watcher=

cleanup() {
  trap - EXIT
  [ -n "$watcher" ] && { pkill -P "$watcher"; kill "$watcher"; } 2>/dev/null
  rm -rf "$dir"
  printf '\033[?25h\033[2J\033[H' # show the cursor, clear the pane
  exit
}
trap cleanup EXIT INT TERM HUP

# mpc exits 0 and writes a line of text when a song has no picture, so check the
# content, not the exit status.
is_image() {
  case "$(file -b --mime-type "$art" 2>/dev/null)" in image/*) return 0 ;; esac
  return 1
}

# Put the art for song $1 (a path relative to the music directory) in $art.
fetch_art() {
  local song=$1 found=
  if [ -n "$song" ]; then
    mpc readpicture "$song" >"$art" 2>/dev/null
    is_image && return
    mpc albumart "$song" >"$art" 2>/dev/null
    is_image && return
    case "$song" in
      *://*) ;; # a stream has no folder
      *) found=$(find "$MUSIC_DIR/$(dirname "$song")" -maxdepth 1 -type f 2>/dev/null |
           grep -iE '\.(jpe?g|png|gif|bmp|webp)$' | sort | head -n 1) ;;
    esac
  elif [ -s "$LAST_ART" ]; then
    found=$LAST_ART
  fi
  cp "${found:-$DEFAULT_ART}" "$art" 2>/dev/null || : >"$art"
}

draw() {
  local rows cols format=sixel
  [ -s "$art" ] || { printf '\033[2J\033[H'; return; }
  read -r rows cols < <(stty size)
  [ "${rows:-0}" -gt 2 ] && [ "${cols:-0}" -gt 2 ] || return
  # Fall back to coloured blocks if the attached terminal has no sixel.
  if [ -n "$TMUX" ]; then
    case "$(tmux display-message -pt "$TMUX_PANE" '#{client_termfeatures}' 2>/dev/null)" in
      '' | *sixel*) ;;
      *) format=symbols ;;
    esac
  fi
  # Leave the last row free: an image that touches it makes the pane scroll.
  # Render first, then clear and print in one go, to avoid flicker.
  # tmux silently drops an image over its input-buffer-size, so try less detailed
  # ones until one fits. The first has 1024 colours, chafa's have 256.
  local options scale limit=
  [ "$format" = sixel ] && [ -n "$TMUX" ] &&
    limit=$(tmux show -sv input-buffer-size 2>/dev/null || echo 1048576)
  fits() { [ -s "$dir/out" ] && { [ -z "$limit" ] || [ "$(wc -c <"$dir/out")" -lt $((limit - 1000)) ]; }; }
  : >"$dir/out"
  [ "$format" = sixel ] && [ -f "$ENCODER" ] &&
    python3 "$ENCODER" --upscale --center "$art" "$cols" "$((rows - 1))" >"$dir/out" 2>/dev/null
  fits || while read -r scale options; do
    # shellcheck disable=SC2086 # split into separate options
    chafa -f "$format" --probe off --animate off --align mid,mid $options \
      --view-size "${cols}x$((rows - 1))" \
      -s "$((cols * scale / 100))x$(((rows - 1) * scale / 100))" "$art" >"$dir/out" 2>/dev/null
    fits && break
  done <<'EOF'
100
100 --dither none
75 --dither none
50 --dither none
EOF
  { printf '\033[?25l\033[2J\033[H'; cat "$dir/out"; } >"$dir/frame"
  cat "$dir/frame"
}

# One line per player event; reconnects if mpd restarts.
mkfifo "$dir/events"
exec 3<>"$dir/events"
while :; do mpc idleloop player 2>/dev/null; echo reconnect; sleep 2; done >&3 &
watcher=$!

resized=
trap 'resized=1' WINCH

song=$(mpc -f '%file%' current 2>/dev/null)
fetch_art "$song"
draw
while :; do
  if read -r -t 1 -u 3 _; then
    new=$(mpc -f '%file%' current 2>/dev/null)
    # Pause and seek are events too; on stop, keep the last cover.
    if [ -n "$new" ] && [ "$new" != "$song" ]; then
      song=$new
      fetch_art "$song"
      draw
    fi
  fi
  if [ -n "$resized" ]; then
    resized=
    draw
    # A resize can leave part of the old image in a neighbouring pane; have tmux
    # repaint the clients that are looking at this window.
    [ -n "$TMUX" ] && tmux list-clients -t "$TMUX_PANE" -F '#{client_name}' 2>/dev/null |
      while read -r client; do tmux refresh-client -t "$client"; done
  fi
done
