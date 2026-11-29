#!/usr/bin/env bash
# tui.sh — drive a real gori TUI inside tmux and save what it draws. Source it:
#
#   source .github/skills/release-film/capture/tui.sh
#   film_init "$WORK" "$WORK/gori"      # isolated GORI_HOME under $WORK; never touches ~/.gori
#   film_project acme                   # a fresh project (replaces the one of that name under $WORK)
#   film_override shop.acme.test 127.0.0.1:18081
#   film_tui 96 24                      # 96x24 → 874x442 frames; 96x36 → 874x658
#   k 3; k Enter; shot l-all            # send keys, save a frame as $WORK/ansi/l-all.ansi
#   k /; typ l-type- 'llm:true'         # one frame per typed character: l-type-00 … l-type-07
#   cursor                              # where the terminal cursor is, and whether it is shown
#   film_stop
#
# Frames are truecolor ANSI (`tmux capture-pane -e`); frames.py turns them into SVG.

FILM_SESSION="${FILM_SESSION:-gorifilm}"
FILM_PORT="${FILM_PORT:-18999}"          # not 8070: a real gori may be listening there

film_init() {
  FILM_WORK="$1"; FILM_GORI="$2"
  export GORI_HOME="$FILM_WORK/home"
  mkdir -p "$GORI_HOME" "$FILM_WORK/ansi"
  film_settings
}

# A settings.json skips the first-run wizard. The mascot is off: she would sit in a corner of every frame.
film_settings() {
  cat > "$GORI_HOME/settings.json" <<JSON
{"theme":"goridark","mouse":true,"pretty_bodies":true,"companion":{"enabled":false},
 "network":{"bind_host":"127.0.0.1","bind_port":$FILM_PORT,"upstream_proxy":""}}
JSON
}

film_project() {
  FILM_PROJECT="$1"
  [ -d "$GORI_HOME/projects/$1" ] && rm -r "$GORI_HOME/projects/$1"
  "$FILM_GORI" run project create "$1" >/dev/null
  FILM_DB="$GORI_HOME/projects/$1/gori.db"
}

film_override() { "$FILM_GORI" run project host-override add "$2" "$1" --project "$FILM_PROJECT" >/dev/null; }

film_tui() {
  tmux kill-session -t "$FILM_SESSION" 2>/dev/null
  TERM=xterm-256color tmux new-session -d -s "$FILM_SESSION" -x "$1" -y "$2"
  tmux send-keys -t "$FILM_SESSION" \
    "cd '$FILM_WORK' && clear && GORI_HOME='$GORI_HOME' TERM=xterm-256color '$FILM_GORI' tui --db '$FILM_DB' -p $FILM_PORT --ca-dir '$FILM_WORK/ca' 2>/dev/null" C-m
  sleep 3.5
}

film_resize() { tmux resize-window -t "$FILM_SESSION" -x "$1" -y "$2"; sleep 0.8; }
film_stop()   { tmux send-keys -t "$FILM_SESSION" Escape 2>/dev/null; tmux kill-session -t "$FILM_SESSION" 2>/dev/null; }

# k sends tmux key names (Enter, Escape, Down, C-p, Space). A capital letter is not a key name: use lit.
k()   { tmux send-keys -t "$FILM_SESSION" "$@"; sleep 0.4; }
# lit sends text exactly; k would split it at spaces and read some words as key names.
lit() { tmux send-keys -t "$FILM_SESSION" -l "$1"; sleep 0.4; }
shot() { sleep 0.45; tmux capture-pane -t "$FILM_SESSION" -e -p > "$FILM_WORK/ansi/$1.ansi"; }
typ() { local pre="$1" s="$2" i; for ((i = 0; i < ${#s}; i++)); do tmux send-keys -t "$FILM_SESSION" -l "${s:$i:1}"; shot "$pre$(printf %02d "$i")"; done; }
# text of the screen, for checking a step landed before the next key
peek() { tmux capture-pane -t "$FILM_SESSION" -p; }
# capture-pane does not draw the terminal's own cursor. If this says visible=1 on an editor cell,
# pass that frame to `frames.py --cursor` so the glyph under it is not swallowed ("OST /login").
cursor() { tmux display -p -t "$FILM_SESSION" 'x=#{cursor_x} y=#{cursor_y} visible=#{cursor_flag}'; }
# traffic through the proxy, with the headers that would wrap a Repeater pane left out
via() { curl -s -x "http://127.0.0.1:$FILM_PORT" -o /dev/null -A 'acme-web/2.3.1' -H 'Proxy-Connection:' -H 'Accept: application/json' "$@"; sleep 0.9; }
