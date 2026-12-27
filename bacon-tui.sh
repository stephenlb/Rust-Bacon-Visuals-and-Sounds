#!/bin/bash
# bacon-tui.sh — animated terminal dashboard for bacon
#
#   ./bacon-tui.sh [job]        # job defaults to `check`
#   ./bacon-tui.sh --list-scenes        # every scene name, by state
#   ./bacon-tui.sh --scene carousel     # preview one scene, no bacon needed
#   ./bacon-tui.sh --holiday            # seasonal scenes (=christmas|hanukkah)
#
# It runs `bacon --headless` for you, telling bacon to auto-export a machine
# readable report after every mission (`[exports.json_report]`), and tails
# bacon's own output into a log file. The report drives the animation:
#
#   errors / test failures  ->  one of twenty-seven fail scenes, at random
#                               (red pulse · thunderstorm · signal glitch ·
#                                lava · matrix rain · alarm klaxon ·
#                                crumbling wall · vortex · ember storm ·
#                                shattered glass · bug swarm · meltdown ·
#                                earthquake · corrosion · deep freeze ·
#                                flood · cut cables · sandstorm ·
#                                seized gears · tar pit · derailment ·
#                                avalanche · black hole · locust plague ·
#                                sinking ship · swamp · creeping rot)
#   clean                   ->  one of twenty-seven success scenes, at random
#                               (sunny meadow · starry night · fireworks ·
#                                aurora · sunrise at sea · balloons ·
#                                rainbow · coral reef · confetti ·
#                                cherry blossom · ringed planet · ripples ·
#                                sky lanterns · fireflies · zen garden ·
#                                wheat field · sunlit forest · summit ·
#                                waterfall · hearth · steam train ·
#                                lighthouse · kites · carousel ·
#                                snowy village · desert meteors ·
#                                rainy window with a storm going by)
#   compiling               ->  amber shimmer
#
# A fresh variant is drawn each time the state flips, and never the same one
# twice in a row.
#
# --holiday[=christmas|hanukkah] swaps in seasonal scenes (a decorated tree,
# a sleigh over the rooftops, a snowman, a menorah; shorting lights, a melting
# snowman, candles in a draft). In December they are mixed into the regular
# rotation automatically; --no-holiday opts out.
#
# Keys: q quit · 1-4 switch job · r rerun · l cycle log view · p pause anim
#       --scene mode: q quit · n/N next/prev scene · p pause anim
#
# Requires a truecolor terminal (iTerm2, WezTerm, Ghostty, Kitty, tmux with
# `set -g allow-passthrough`/24-bit color, modern Terminal.app fallback ok).
#
# Rendering notes (why this stays flicker-free at ~14fps in bash 3.2):
#   * every frame is one write bracketed in DEC mode 2026 (synchronized
#     output), so the terminal swaps a finished frame instead of showing our
#     paint order. Terminals without 2026 ignore the private mode.
#   * nothing clears the screen mid-loop; a clear is folded into the frame.
#   * anything that does not change per frame (gradient fill strings, per-row
#     styles, the hill ridge, block-font banners, the pulsing backdrops) is
#     computed once and replayed from cache.
#   * forks are kept off the render path: no `date`/`sleep`-per-draw, the
#     report poll and log tail are throttled, and identical frames are not
#     rewritten at all.

set -u

# ---------------------------------------------------------------- setup ------

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
cd "$SCRIPT_DIR" || exit 1

case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *UTF-8*|*utf8*) : ;;
    *) export LC_ALL=en_US.UTF-8 ;;   # substring math on block glyphs
esac

JOBS=(check check-all clippy test)
JOB=check
REPORT=.bacon-report.json
LOG=.bacon-tui.log
FRAME_SLEEP=0.07
POLL_EVERY=7          # frames between report/source polls  (~0.5s)
LOG_EVERY=6           # frames between log tails            (~0.4s)
OK_DELAY_MS=800       # hold the building scene this long after a pass, so the
                      # success sound has time to play before the scene flips
                      # to grass and sky
FRAME_OVERHEAD_MS=30  # render + poll + drain per frame, on top of FRAME_SLEEP;
                      # measured ~30ms, so a frame costs ~100ms not 70ms

BACON_CONFIG='
[exports.json_report]
auto = true
exporter = "json_report"
path = ".bacon-report.json"
'

# ------------------------------------------------------------------- args ----

# SCENE_ONLY pins one variant and runs the loop without bacon, so a scene can be
# looked at on its own. The variant tables live further down (they name functions
# defined between here and there), so --scene only records the request; it is
# resolved in main, once the tables exist.
SCENE_ONLY=""
LIST_SCENES=0
# --holiday swaps the scene tables for the seasonal ones (see the holiday
# section below the regular scenes). Off unless asked for on the command line.
# In December the holiday scenes also join the regular rotation on their own
# (mixed in, not replacing anything); --no-holiday keeps them out.
HOLIDAY=0
HOLIDAY_THEME=""
HOLIDAY_BADGE=""
NO_HOLIDAY=0

usage() {
    cat <<'EOF'
usage: bacon-tui.sh [job] [options]

  job                  bacon job to run: check (default), check-all, clippy, test

  --scene NAME         skip bacon and show one scene on a loop, for previewing.
                       NAME is a variant from --list-scenes, with or without its
                       scene_ok_ / scene_fail_ prefix ("carousel", "fail:lava").
                       Fail scenes are shown with a sample failure list.
                       "building" previews the compiling scene.
  --holiday[=THEME]    seasonal scenes instead of the regular ones. THEME is
                       christmas, hanukkah or all (the default: every holiday
                       scene). The holiday set has its own pass and fail scenes.
                       In December they are mixed into the regular rotation
                       anyway, without the flag.
  --no-holiday         keep the holiday scenes out, December included
  --list-scenes        print every scene name, grouped by state, and exit
  -h, --help           this message

keys: q quit · 1-4 switch job · r rerun · l cycle log view · p pause anim
      in --scene mode: n/N step to the next/previous scene of that state
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --scene)
            [ $# -ge 2 ] || { echo "--scene needs a scene name" >&2; exit 2; }
            SCENE_ONLY=$2; shift 2 ;;
        --scene=*)   SCENE_ONLY=${1#*=}; shift ;;
        --list-scenes) LIST_SCENES=1; shift ;;
        --holiday)   HOLIDAY=1; HOLIDAY_THEME=all; shift ;;
        --no-holiday) NO_HOLIDAY=1; shift ;;
        --holiday=*) HOLIDAY=1; HOLIDAY_THEME=${1#*=}; shift
                     case "$HOLIDAY_THEME" in
                         christmas|xmas) HOLIDAY_THEME=christmas ;;
                         hanukkah|chanukah) HOLIDAY_THEME=hanukkah ;;
                         all|"") HOLIDAY_THEME=all ;;
                         *) echo "unknown holiday theme: $HOLIDAY_THEME" \
                                 "(christmas, hanukkah, all)" >&2; exit 2 ;;
                     esac ;;
        -h|--help)   usage; exit 0 ;;
        -*)          echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)           JOB=$1; shift ;;
    esac
done

# --scene and --list-scenes never shell out to bacon, so they work anywhere
if [ -z "$SCENE_ONLY" ] && (( ! LIST_SCENES )); then
    command -v bacon >/dev/null 2>&1 ||
        { echo "bacon not found in PATH" >&2; exit 1; }
fi

# sine lookup, 60 steps, scaled 0..999 (no floating point in bash)
SIN=($(awk 'BEGIN{for(i=0;i<60;i++)printf "%d ",500+499*sin(6.28318530718*i/60)}'))

# 5x5 block font, only the letters the banners need. Written straight in block
# glyphs: the half blocks round the bowls and corners and give N a smooth
# diagonal, so the banners read as lettering rather than a pixel grid.
F_A=("▄███▄" "█   █" "█████" "█   █" "█   █")
F_B=("████▄" "█  ▄▀" "████▄" "█   █" "████▀")
F_D=("████▄" "█   █" "█   █" "█   █" "████▀")
F_E=("█████" "█    " "████ " "█    " "█████")
F_F=("█████" "█    " "████ " "█    " "█    ")
F_G=("▄███▄" "█    " "█  ▄▄" "█   █" "▀███▀")
F_I=("█████" "  █  " "  █  " "  █  " "█████")
F_L=("█    " "█    " "█    " "█    " "█████")
F_N=("█▄  █" "█▀▄ █" "█ ▀▄█" "█  ▀█" "█   █")
F_O=("▄███▄" "█   █" "█   █" "█   █" "▀███▀")
F_U=("█   █" "█   █" "█   █" "█   █" "▀███▀")
F_SP=("     " "     " "     " "     " "     ")

# ------------------------------------------------------------- terminal ------

term_size() {
    local sz
    sz=$(stty size 2>/dev/null <"$TTY")
    H=${sz% *}; W=${sz#* }
    [ -n "${H:-}" ] || H=24
    [ -n "${W:-}" ] || W=80
    (( H < 8 )) && H=8
    (( W < 30 )) && W=30
    # exactly W wide, so fills and padding never need re-slicing
    printf -v SPACES "%${W}s" ""
    DASHES=${SPACES// /─}
    ZEROS=${SPACES// /0}; ONES=${SPACES// /1}   # atom_holes' cover masks
    ACK=(); ASEEN=()   # cached atom cells are per width
    SCENE_H=0          # invalidate the cached palette / scene geometry
    LOG_DIRTY=1
}

RESIZED=0
on_winch() { RESIZED=1; }

stop_bacon() {
    # never `kill 0` — that signals our whole process group, us included
    [ -n "${BACON_PID:-}" ] && [ "$BACON_PID" -gt 0 ] 2>/dev/null &&
        kill "$BACON_PID" 2>/dev/null
    BACON_PID=""
    return 0
}

cleanup() {
    trap - EXIT INT TERM
    stop_bacon
    [ -n "${READER_PID:-}" ] && [ "$READER_PID" -gt 0 ] 2>/dev/null &&
        kill "$READER_PID" 2>/dev/null
    [ -n "${KEYFILE:-}" ] && rm -f "$KEYFILE"
    [ -n "${SAVED_STTY:-}" ] && stty "$SAVED_STTY" <"$TTY" 2>/dev/null
    printf '\033[?2026l\033[?25h\033[0m\033[?1049l'
    exit 0
}

# bash's `read -n1` forces VMIN=1, so it blocks however the tty is configured.
# A background reader keeps the blocking read off the render loop: it drops each
# keystroke into a file the loop drains without ever waiting.
start_reader() {
    KEYFILE=${TMPDIR:-/tmp}/bacon-tui-keys.$$
    : > "$KEYFILE"
    (
        while IFS= read -rn1 k <"$TTY"; do
            [ -n "$k" ] && printf '%s' "$k" >>"$KEYFILE"
        done
    ) &
    READER_PID=$!
}

# KEYS = everything typed since the last frame (usually empty)
drain_keys() {
    KEYS=""
    [ -s "$KEYFILE" ] || return
    IFS= read -rd '' KEYS <"$KEYFILE" 2>/dev/null
    : > "$KEYFILE"
}

# ---------------------------------------------------------------- bacon ------

start_bacon() {
    local old=${BACON_PID:-}
    stop_bacon
    [ -n "$old" ] && wait "$old" 2>/dev/null
    rm -f "$REPORT"
    : > "$LOG"
    bacon --headless -j "$JOB" --config-toml "$BACON_CONFIG" >>"$LOG" 2>&1 &
    BACON_PID=$!
    REPORT_MTIME=0
    BUILD_START=$(now)
    LOG_DIRTY=1
}

# stats from the exported report; leaves previous values on a partial read
read_stats() {
    local out e w t
    out=$(awk '
        /"stats"/          {f=1}
        f && /"errors"/    {s=$0; gsub(/[^0-9]/,"",s); e=s}
        f && /"warnings"/  {s=$0; gsub(/[^0-9]/,"",s); w=s}
        f && /"test_fails"/{s=$0; gsub(/[^0-9]/,"",s); t=s}
        END{ if(e=="")e=0; if(w=="")w=0; if(t=="")t=0; printf "%s %s %s", e, w, t }
    ' "$REPORT" 2>/dev/null)
    set -- $out
    [ $# -eq 3 ] || return
    ERRORS=$1; WARNINGS=$2; TEST_FAILS=$3
    CMD_ERROR=0
    grep -q '"error_code": *[0-9]' "$REPORT" 2>/dev/null && CMD_ERROR=1
}

# the failing items, one display line each (title, then its location)
read_items() {
    ITEMS=()
    local line
    while IFS= read -r line; do
        ITEMS[${#ITEMS[@]}]=$line
    done < <(awk '
        function val(s) {
            sub(/^[[:space:]]*"raw": "/, "", s)
            sub(/",?$/, "", s)
            gsub(/\\"/, "\"", s); gsub(/\\\\/, "\\", s); gsub(/\\n/, " ", s)
            return s
        }
        /"item_idx"/                     { if (keep && txt != "") print txt; txt=""; keep=0; next }
        /"Title": "(Error|TestFail)"/    { keep=1; err=1; next }
        /"line_type": "Location"/        { if (err) keep=1; next }
        /"Title": "Warning"/             { err=0; next }
        /"raw": "help"/                  { if (err) keep=1 }
        /"raw":/                         { if (keep) txt = txt val($0) }
        END                              { if (keep && txt != "") print txt }
    ' "$REPORT" 2>/dev/null | head -n 14)
}

# ----------------------------------------------------------------- clock -----

# `date` is a fork; SECONDS is a builtin. One fork at startup covers the rest.
read -r EPOCH0 MONTH < <(date '+%s %m')
now() { printf '%s' $(( EPOCH0 + SECONDS )); }

# ---------------------------------------------------------------- colors -----

# Channels are clamped to 0..255. Pulsing colors (200 + pulse/12 and the like)
# overshoot at the top of their swing, and a terminal drops a 38;2/48;2 code
# with a channel over 255 entirely: the text keeps whatever color came
# before, which is how the BUILDING banner went dark with a lime bottom row.
# One bitwise test spots any out-of-range channel; only those pay for clamping.
sty() { # fg r g b, bg r g b -> STY
    if (( ($1 | $2 | $3 | $4 | $5 | $6) & ~255 )); then
        local -a c=("$1" "$2" "$3" "$4" "$5" "$6"); local i
        for i in 0 1 2 3 4 5; do
            (( c[i] > 255 )) && c[i]=255
            (( c[i] < 0 )) && c[i]=0
        done
        STY=$'\033[38;2;'"${c[0]};${c[1]};${c[2]}"$'m\033[48;2;'"${c[3]};${c[4]};${c[5]}"m
        return
    fi
    STY=$'\033[38;2;'"$1;$2;$3"$'m\033[48;2;'"$4;$5;$6"m
}

# BG_KIND selects how sty_row resolves the backdrop under an overlay. Using
# \033[49m instead would punch default-background holes in the scene.
#   1 fail pulse (formula)  2 building pulse (formula)  3 sky/hill
#   4 per-row table (BGROW_*, filled by the scene)  0 flat
#   5 window pane (PANE_*, filled by the window scene's frame rasterizer)
BG_KIND=0
BG_LVL=0
bg_at() { # row -> BGR BGG BGB
    local t
    case $BG_KIND in
        1) t=$(( BG_LVL * (620 + 380 * $1 / H) / 1000 ))
           BGR=$(( 12 + 210 * t / 1000 ))
           BGG=$(( 6  + 26  * t / 1000 ))
           BGB=$(( 8  + 30  * t / 1000 )) ;;
        2) # a deep forge glow: dark enough at its brightest that the pale
           # banner still stands well clear of it
           t=$(( BG_LVL * (400 + 600 * $1 / H) / 1000 ))
           BGR=$(( 30 + 96 * t / 1000 ))
           BGG=$(( 18 + 56 * t / 1000 ))
           BGB=$(( 8  + 12 * t / 1000 )) ;;
        3) if (( $1 < HZ )); then
               BGR=${SKY_R[$1]}; BGG=${SKY_G[$1]}; BGB=${SKY_B[$1]}
           else
               BGR=${HILL_R[$1]:-0}; BGG=${HILL_G[$1]:-0}; BGB=${HILL_B[$1]:-0}
           fi ;;
        4) BGR=${BGROW_R[$1]:-12}; BGG=${BGROW_G[$1]:-12}; BGB=${BGROW_B[$1]:-16} ;;
        5) if [ -n "${PANE_R[$1]:-}" ]; then
               BGR=${PANE_R[$1]}; BGG=${PANE_G[$1]}; BGB=${PANE_B[$1]}
           else
               BGR=${BGROW_R[$1]:-12}; BGG=${BGROW_G[$1]:-12}; BGB=${BGROW_B[$1]:-16}
           fi ;;
        *) BGR=12; BGG=12; BGB=16 ;;
    esac
}

sty_row() { # fg r g b, row
    bg_at "$4"
    sty "$1" "$2" "$3" "$BGR" "$BGG" "$BGB"
}

# Per-row gradients plus every string derived from them. Called once per
# distinct scene height (resize or view change), not per frame.
palette() {
    HZ=$(( H * 62 / 100 ))          # horizon row
    (( HZ < 4 )) && HZ=4
    (( HZ > H-3 )) && HZ=$((H-3))
    local r t g

    SKY_R=(); SKY_G=(); SKY_B=(); SKY_FILL=(); CLOUD_STY=(); BIRD_STY=()
    for (( r=1; r<=HZ+2; r++ )); do
        t=$(( (r-1)*1000 / HZ ))
        SKY_R[$r]=$(( 30  + (172*t)/1000 ))
        SKY_G[$r]=$(( 104 + (114*t)/1000 ))
        SKY_B[$r]=$(( 196 + (52*t)/1000 ))
        SKY_FILL[$r]=$'\033['"$r;1H"$'\033[39m\033[48;2;'"${SKY_R[$r]};${SKY_G[$r]};${SKY_B[$r]}"m"$SPACES"
        sty 252 253 255 "${SKY_R[$r]}" "${SKY_G[$r]}" "${SKY_B[$r]}"; CLOUD_STY[$r]=$STY
        sty 35 42 58    "${SKY_R[$r]}" "${SKY_G[$r]}" "${SKY_B[$r]}"; BIRD_STY[$r]=$STY
    done

    HILL_R=(); HILL_G=(); HILL_B=(); HILL_FILL=()
    FLW_A=(); FLW_B=(); FLW_C=(); FLW_D=()
    local span=$(( H - HZ ))
    (( span < 1 )) && span=1
    for (( r=HZ; r<=H; r++ )); do
        t=$(( (r-HZ)*1000 / span ))
        HILL_R[$r]=$(( 124 - (98*t)/1000 ))
        HILL_G[$r]=$(( 202 - (94*t)/1000 ))
        HILL_B[$r]=$(( 96  - (48*t)/1000 ))
        HILL_FILL[$r]=$'\033['"$r;1H"$'\033[39m\033[48;2;'"${HILL_R[$r]};${HILL_G[$r]};${HILL_B[$r]}"m"$SPACES"
        sty 250 236 120 "${HILL_R[$r]}" "${HILL_G[$r]}" "${HILL_B[$r]}"; FLW_A[$r]=$STY
        sty 252 200 224 "${HILL_R[$r]}" "${HILL_G[$r]}" "${HILL_B[$r]}"; FLW_B[$r]=$STY
        sty 250 250 250 "${HILL_R[$r]}" "${HILL_G[$r]}" "${HILL_B[$r]}"; FLW_C[$r]=$STY
        g=$(( ${HILL_G[$r]} + 46 )); (( g > 255 )) && g=255
        sty $(( ${HILL_R[$r]} + 20 )) "$g" "${HILL_B[$r]}" \
            "${HILL_R[$r]}" "${HILL_G[$r]}" "${HILL_B[$r]}"; FLW_D[$r]=$STY
    done

    # the cat's feet row: mid-meadow, never on the status bar
    CAT_BASE=$(( HZ + 3 + (H - HZ - 4) / 2 ))
    (( CAT_BASE > H-1 )) && CAT_BASE=$(( H - 1 ))
    (( CAT_BASE < HZ + 3 )) && CAT_BASE=$(( HZ + 3 ))

    build_ridge
    FAILBG=(); BLDBG=()             # pulsing backdrops depend on H
    SCENE_H=$H
}

# ------------------------------------------------------------- primitives ----

OUT=""

# Scenes that need a backdrop the per-row formulas in bg_at() cannot express
# (night gradients, storm slate, glitch bands) fill this table instead: one
# rgb triple plus one ready-to-write fill string per row, rebuilt only when
# BG_KEY changes (scene name + height), then replayed like the cached pulses.
BG_KEY=""
BGROW_R=(); BGROW_G=(); BGROW_B=(); BGFILL=()

bgtable_reset() { BGROW_R=(); BGROW_G=(); BGROW_B=(); BGFILL=(); PX_ON=0; }

bgtable_row() { # row r g b
    BGROW_R[$1]=$2; BGROW_G[$1]=$3; BGROW_B[$1]=$4
    BGFILL[$1]=$'\033['"$1;1H"$'\033[39m\033[48;2;'"$2;$3;$4"m"$SPACES"
}

bgtable_paint() {
    local r
    if (( PX_ON )); then            # a painting is a base layer, see px_row
        for (( r=1; r<=H-1; r++ )); do OUT+=$'\033['"$r;1H"$'\034'; done
        return
    fi
    for (( r=1; r<=H-1; r++ )); do OUT+=${BGFILL[$r]}; done
}


put() { # row col style text  (clipped to the screen)
    local r=$1 c=$2 st=$3 t=$4 len cut
    (( r < 1 || r > H )) && return
    if (( c < 1 )); then
        cut=$(( 1 - c ))
        t=${t:cut}
        c=1
    fi
    len=${#t}
    (( len == 0 )) && return
    (( c > W )) && return
    (( c + len - 1 > W )) && t=${t:0:W-c+1}
    [ -n "$t" ] || return
    OUT+=$'\033['"$r;${c}H${st}$t"
}

fill_row() { # row r g b
    OUT+=$'\033['"$1;1H"$'\033[39m\033[48;2;'"$2;$3;$4"m"$SPACES"
}

# OUT is painted back to front: sky fills first, sprites and text on top much
# later. Terminals that honour mode 2026 swap the finished frame, but tmux
# (3.5 at least) ignores 2026 inside a pane and redraws whatever it has read
# so far. A fill followed by the sprite that sits on it therefore shows, for a
# moment, the bare fill: the cream top row of the BUILDING banner blinked.
#
# compose_frame resolves the layers before anything is written. Every OUT
# segment is `ESC[row;colH` + SGR + text; segments are grouped by row, each
# later one clips whatever it covers, and the survivors are sent so each cell
# is written once, with its final look. Rows identical to what is already on
# screen are not sent at all.
#   OUT -> FRAME_OUT (may be empty: nothing changed)
PREV_ROW=()
SEG_STRIDE=1024                      # segment slots per row
SC=(); SE=(); SS=(); ST=(); SA=(); NSEG=(); COV=()  # start col, end col (excl.), style,
                                            # text, atomic flag

# put_atom row col width text: one segment carrying several styles. A segment
# per style change is what compose_frame normally makes, and its clipping is
# quadratic in segments per row; a banner row cut into strokes and shadow
# cells would be ~40 of them. Here the styles stay inside the text, with ESC
# spelled \036 so the frame split does not see them, behind a \035width\035
# header (the escapes make ${#text} useless as a width). The caller keeps it
# on screen; an atomic segment clips what is under it but is never cut itself.
put_atom() {
    OUT+=$'\033['"$1;$2H"$'\035'"$3"$'\035'"$4"
}

# add the segment (r c sty txt) to its row, clipping what it paints over.
# Reads the caller's locals (bash dynamic scope).
seg_add() {
    [ -n "$txt" ] && [ -n "$r" ] || return 0
    [ "$txt" = $'\034' ] && { PXROW[r]=1; NSEG[r]=0; return 0; }
    local e k n b sc se t atom=0
    if [[ $txt == $'\035'* ]]; then       # atomic: see put_atom
        t=${txt#$'\035'}; e=$(( c + ${t%%$'\035'*} )); atom=1
    else
        e=$(( c + ${#txt} ))
    fi
    b=$(( r * SEG_STRIDE )); n=${NSEG[r]:-0}
    for (( k=b; k<b+n; k++ )); do
        # dead, entirely to the left, or entirely to the right: one arithmetic
        # test, since this loop is the hottest code in the whole render
        (( SE[k] <= c || SC[k] >= e )) && continue
        # an atomic segment is never cut here, but sending it whole and then
        # painting over it writes those cells twice, which tmux (no mode
        # 2026) shows as flicker. Note the span; atom_holes skips it on send.
        if (( SA[k] )); then COV[k]+="$c:$e "; continue; fi
        se=${SE[k]}; sc=${SC[k]}; t=${ST[k]}
        if (( sc < c )); then
            if (( se > e )); then            # new one sits inside: keep both ends
                SC[b+n]=$e; SE[b+n]=$se; SS[b+n]=${SS[k]}; ST[b+n]=${t:e-sc}
                SA[b+n]=0; n=$(( n + 1 ))
            fi
            ST[k]=${t:0:c-sc}; SE[k]=$c
        elif (( se > e )); then
            SC[k]=$e; ST[k]=${t:e-sc}
        else
            SE[k]=0                          # fully covered
        fi
    done
    SC[b+n]=$c; SE[b+n]=$e; SS[b+n]=$sty; ST[b+n]=$txt; SA[b+n]=$atom
    NSEG[r]=$(( n + 1 ))
}

# atom_holes: atomic segment k of row r as it is sent, minus the columns that
# later segments cover (COV[k], "start:end " spans), so no cell is written
# twice. Covered columns become 1s in a 0/1 mask, so finding the visible runs
# is pattern trimming, not a loop per column.
#   txt (the body) -> HOLE_S
#
# A static raster row (flatten_raster) is a couple of hundred escapes long
# and the same every frame, so walking it each time is too slow. The second
# time a row's body is seen it is cut into one cell per column (AC_<slot>,
# with AF_<slot> the full style in force there), and from then on each
# visible run is a single array slice. Each slot is its own small array: a
# slice of one big sparse array costs ~0.4ms in bash 3.2, of a small one 9us. Bodies that change every frame (a banner's sheen) are
# small, and are walked directly by atom_walk.
ACK=(); ASEEN=(); ANEXT=()
atom_holes() {
    local IFS=' ' m=$ZEROS iv a z w c0=${SC[k]} sl=$(( r * 2 )) slot=-1 sub o v run
    for iv in ${COV[k]}; do
        a=$(( ${iv%%:*} - 1 )); z=$(( ${iv#*:} - 1 ))
        (( a < 0 )) && a=0; (( z > W )) && z=$W
        (( z > a )) && m=${m:0:a}${ONES:0:z-a}${m:z}
    done
    w=${ST[k]#$'\035'}; w=${w%%$'\035'*}
    if [ "${ACK[sl]:-}" = "$txt" ]; then slot=$sl
    elif [ "${ACK[sl+1]:-}" = "$txt" ]; then slot=$(( sl + 1 ))
    elif [ "${ASEEN[r]:-}" = "$txt" ]; then
        slot=$(( sl + ${ANEXT[r]:-0} )); ANEXT[r]=$(( 1 - ${ANEXT[r]:-0} ))
        atom_cells "$slot" "$w" || slot=-1
    else
        ASEEN[r]=$txt
    fi
    (( slot < 0 )) && { atom_walk; return; }
    sub=${m:c0-1:w}
    while (( ${#sub} < w )); do sub+=${ZEROS:0:w-${#sub}}; done   # off the edge
    HOLE_S=""; o=0
    IFS=
    while (( o < w )); do
        v=${sub:o}; v=${v%%1*}; v=${#v}            # visible run
        if (( v )); then
            # slice in place: copying the slot out costs ~0.4ms, this ~20us.
            # Quoted, or bash 3.2 joins the [*] with spaces whatever IFS is.
            eval "run=\"\${AF_$slot[o]}\${AC_$slot[*]:o:v}\""
            HOLE_S+=$'\033[0m\033['"$r;$(( c0 + o ))H$run"
            o=$(( o + v ))
        fi
        (( o < w )) || break
        v=${sub:o}; v=${v%%0*}; o=$(( o + ${#v} ))  # covered run
    done
}

# split atomic body txt into AC_/AF_ for cache slot $1 (width $2); fails,
# leaving the slot empty, if the body does not paint every column it spans
atom_cells() {
    local c0=${SC[k]} w=$2 col=${SC[k]} st="" sf="" sb="" so="" prev p tx hd fin l i
    local -a pcs fs ch cl fl
    IFS=$'\036'; set -f; pcs=($txt); set +f; IFS=' '
    for (( p=0; p<${#pcs[@]}; p++ )); do
        tx=${pcs[p]}
        if (( p )); then
            hd=${tx%%[A-Za-z]*}              # "[38;2;1;2;3"
            tx=${tx:${#hd}}; fin=${tx:0:1}; tx=${tx:1}
            case $fin$hd in
                H*)     col=${hd##*;}; [ "$col" = "$hd" ] && col=1 ;;
                m\[|m\[0) st=""; sf=""; sb=""; so="" ;;
                # a color replaces the last one of its kind; piling them up
                # made every cell carry the whole row's history
                m\[38*) sf=$'\033'"$hd$fin"; st=$so$sf$sb ;;
                m\[48*) sb=$'\033'"$hd$fin"; st=$so$sf$sb ;;
                *)      so+=$'\033'"$hd$fin"; st=$so$sf$sb ;;
            esac
        fi
        l=${#tx}
        for (( i=0; i<l; i++ )); do
            fs[col]=$st; ch[col]=${tx:i:1}; col=$(( col + 1 ))
        done
    done
    prev=$'\001'
    for (( col=c0; col<c0+w; col++ )); do
        [ -n "${ch[col]+x}" ] || { ACK[$1]=""; return 1; }
        if [ "${fs[col]}" != "$prev" ]; then
            cl[col-c0]=$'\033[0m'"${fs[col]}${ch[col]}"; prev=${fs[col]}
        else
            cl[col-c0]=${ch[col]}
        fi
        fl[col-c0]=${fs[col]}
    done
    eval "AC_$1=(\"\${cl[@]}\"); AF_$1=(\"\${fl[@]}\")"
    ACK[$1]=$txt
}

# the uncached path: walk the body piece by piece. Every style escape is
# kept, since styles carry forward; cursor moves in the body only set the
# column, and a move is sent wherever the text resumes after a hole.
# Uses atom_holes' mask m.
atom_walk() {
    local col=${SC[k]} oc=-1 p hd fin tx l mm o v x
    local -a pcs
    HOLE_S=$'\033[0m'
    IFS=$'\036'; set -f; pcs=($txt); set +f; IFS=' '
    for (( p=0; p<${#pcs[@]}; p++ )); do
        tx=${pcs[p]}
        if (( p )); then
            hd=${tx%%[A-Za-z]*}
            tx=${tx:${#hd}}; fin=${tx:0:1}; tx=${tx:1}
            if [ "$fin" = H ]; then
                col=${hd##*;}; [ "$col" = "$hd" ] && col=1
            else
                HOLE_S+=$'\033'"$hd$fin"
            fi
        fi
        l=${#tx}
        (( l )) || continue
        mm=${m:col-1:l}
        while (( ${#mm} < l )); do mm+=${ZEROS:0:l-${#mm}}; done
        o=0
        while (( o < l )); do
            v=${mm:o}; v=${v%%1*}; v=${#v}
            if (( v )); then
                x=$(( col + o ))
                (( x != oc )) && HOLE_S+=$'\033['"$r;${x}H"
                HOLE_S+=${tx:o:v}; oc=$(( x + v )); o=$(( o + v ))
            fi
            (( o < l )) || break
            v=${mm:o}; v=${v%%0*}; o=$(( o + ${#v} ))
        done
        col=$(( col + l ))
    done
}

# Scene transitions. When what is on screen changes (state flip, a new
# variant, n/N in preview) the outgoing frame is kept, row by row, from
# PREV_ROW, and the incoming scene wipes down over it behind a lit seam,
# eased out over TRANS_N frames. compose_frame does the substitution, so
# scenes know nothing about it. A resize or view change just redraws.
TRANS_N=12
TRANS_K=-1          # frames into the wipe, -1 when idle
TRANS_EDGE=0        # seam row, 0 when idle
TRANS_STY=""; TRANS_BEAM=""
TRANS_FLUSH=0       # the wipe just ended: compose once more even if OUT is
                    # unchanged (paused), so the last outgoing rows are replaced
OLD_ROW=()

trans_start() { # incoming state
    local r
    OLD_ROW=()
    (( ${#PREV_ROW[@]} )) || return 0      # nothing on screen yet
    for r in "${!PREV_ROW[@]}"; do OLD_ROW[r]=${PREV_ROW[r]}; done
    case $1 in
        ok)   sty 190 255 214 40 120 74 ;;
        fail) sty 255 150 150 120 26 32 ;;
        *)    sty 255 214 140 120 76 14 ;;
    esac
    TRANS_STY=$STY; TRANS_BEAM=${SPACES// /▀}
    TRANS_K=0
}

trans_step() {
    local u
    (( TRANS_K < 0 )) && { TRANS_EDGE=0; return; }
    TRANS_K=$(( TRANS_K + 1 ))
    if (( TRANS_K >= TRANS_N )); then
        TRANS_K=-1; TRANS_EDGE=0; OLD_ROW=(); TRANS_FLUSH=1; return
    fi
    u=$(( TRANS_N - TRANS_K ))              # ease-out cubic
    TRANS_EDGE=$(( 1 + (H - 1) - (H - 1) * u * u * u / (TRANS_N * TRANS_N * TRANS_N) ))
    # the cubic tail crawls; once the seam reaches the status bar, finish
    (( TRANS_EDGE >= H - 1 )) && { TRANS_K=-1; TRANS_EDGE=0; OLD_ROW=(); TRANS_FLUSH=1; }
}

# flatten_raster VAR: a cached static raster (an OUT fragment built once per
# window size) is resolved over the backdrop table once, and each row it
# touches becomes a single full-width atomic segment. A skyline of a dozen
# houses is otherwise a dozen segments on every row it covers, every frame.
# Only valid over a fixed backdrop (BG_KIND 4), which is where rasters live.
COMPOSE_COLLECT=0; ROWSTR=()
flatten_raster() { # varname
    local _name=$1 _frag _r _out="" _save=$OUT _s
    local -a _rows _pc
    eval "_frag=\$$_name"
    OUT=$_frag; ROWSTR=(); COMPOSE_COLLECT=1; compose_frame
    (( ${#ROWSTR[@]} )) || { COMPOSE_COLLECT=0; OUT=$_save; return 0; }
    _rows=("${!ROWSTR[@]}")
    OUT=""
    for _r in "${_rows[@]}"; do OUT+=${BGFILL[$_r]:-}; done
    OUT+=$_frag; ROWSTR=(); compose_frame
    COMPOSE_COLLECT=0
    for _r in "${_rows[@]}"; do
        [ -n "${BGFILL[$_r]:-}" ] && (( _r >= 1 && _r < H )) || continue
        _s=${ROWSTR[$_r]}
        local IFS=$'\033'; set -f; _pc=($_s); set +f; IFS=$'\036'
        _out+=$'\033['"$_r;1H"$'\035'"$W"$'\035'"${_pc[*]}"
        unset IFS
    done
    eval "$_name=\$_out"
    OUT=$_save
}

# px_row: a row whose base layer is a painting (px_scene). The painting does
# not change, so once it is on screen a frame only sends the sprites on the row
# and repaints the cells they have just moved off. Resending the row whole
# costs several KB for every row a snowflake crosses.
#   s (the row's sprites, composed), its segments, r -> FRAME_OUT, PREV_ROW
PXROW=(); PX_SHOWN=(); PX_SPAN=()
px_row() {
    local IFS=' ' cur="" iv a z m o=0 v k b=$(( r * SEG_STRIDE )) n=${NSEG[r]} full=0
    [ -n "${PREV_ROW[r]:-}" ] && [ "${PX_SHOWN[r]:-}" = "$BG_KEY" ] || full=1
    (( full )) || [ "${PREV_ROW[r]}" != " $s" ] || return 0
    for (( k=b; k<b+n; k++ )); do
        (( SE[k] > 0 )) && cur+="${SC[k]}:${SE[k]} "
    done
    if (( full )); then m=$ONES
    else
        m=$ZEROS
        for iv in ${PX_SPAN[r]:-}; do
            a=$(( ${iv%%:*} - 1 )); z=$(( ${iv#*:} - 1 ))
            (( z > W )) && z=$W
            (( z > a )) && m=${m:0:a}${ONES:0:z-a}${m:z}
        done
    fi
    for iv in $cur; do
        a=$(( ${iv%%:*} - 1 )); z=$(( ${iv#*:} - 1 ))
        (( z > W )) && z=$W
        (( z > a )) && m=${m:0:a}${ZEROS:0:z-a}${m:z}
    done
    while (( o < W )); do
        v=${m:o}; v=${v%%1*}; o=$(( o + ${#v} ))
        (( o < W )) || break
        v=${m:o}; v=${v%%0*}; v=${#v}
        px_cells "$r" $(( o + 1 )) "$v"
        FRAME_OUT+=$'\033[0m\033['"$r;$(( o + 1 ))H$PX_GAP"
        o=$(( o + v ))
    done
    FRAME_OUT+=$s
    # the leading blank keeps an empty row distinct from one never drawn
    PREV_ROW[r]=" $s"; PX_SPAN[r]=$cur; PX_SHOWN[r]=$BG_KEY
}

compose_frame() {
    # split on the bare ESC byte via IFS: `${OUT//$'\033['/...}` would be
    # quadratic on UTF-8 text in bash 3.2 (over a second per frame)
    local IFS=$'\033' part i hd pre sg mv r="" c=0 sty="" txt="" s k b
    local -a parts ap
    NSEG=(); COV=(); PXROW=()
    set -f
    parts=($OUT)
    set +f
    FRAME_OUT=${parts[0]:-}          # anything ahead of the first escape
    for (( i=1; i<${#parts[@]}; i++ )); do
        part=${parts[i]}             # "[row;colH", "[38;2;…m<text>", "[2J"
        sg=0
        case $part in
            \[*m*) pre=${part%%m*}; pre=${pre#\[}
                   case $pre in *[!0-9\;]*) : ;; *) sg=1 ;; esac ;;
        esac
        if (( sg )); then
            if [ -n "$txt" ]; then       # style change mid-text: split there
                seg_add; c=$(( c + ${#txt} )); txt=""
            fi
            sty+=$'\033'"${part%%m*}m"; txt=${part#*m}
            continue
        fi
        mv=0
        case $part in
            *H*) hd=${part%%H*}; hd=${hd#\[}
                 case $hd in *[!0-9\;]*|'') : ;; *\;*) mv=1 ;; esac ;;
        esac
        if (( mv )); then
            seg_add
            r=${hd%%;*}; c=${hd#*;}; sty=""; txt=${part#*H}
        else
            FRAME_OUT+=$'\033'"$part"    # ESC[2J and friends
        fi
    done
    seg_add
    (( ${#NSEG[@]} )) || return 0     # bash 3.2 + set -u: empty "${!a[@]}" errors
    for r in "${!NSEG[@]}"; do
        s=""; b=$(( r * SEG_STRIDE ))
        for (( k=b; k<b+NSEG[r]; k++ )); do
            (( SE[k] > 0 )) || continue
            if (( SA[k] )); then
                # \036 -> ESC by split and join: ${txt//…/…} on UTF-8
                # text costs ~10ms a row in bash 3.2
                txt=${ST[k]#$'\035'*$'\035'}
                if [ -n "${COV[k]:-}" ]; then
                    atom_holes; s+=$HOLE_S
                    continue
                fi
                IFS=$'\036'; set -f; ap=($txt); set +f; IFS=$'\033'
                s+=$'\033[0m\033['"$r;${SC[k]}H${ap[*]}"
            else
                s+=$'\033[0m\033['"$r;${SC[k]}H${SS[k]}${ST[k]}"
            fi
        done
        (( COMPOSE_COLLECT )) && { ROWSTR[r]=$s; continue; }   # flatten_raster
        if [ -n "${PXROW[r]:-}" ]; then
            if (( TRANS_EDGE && r >= TRANS_EDGE && r < H )); then
                if (( r > TRANS_EDGE )); then
                    [ -n "${OLD_ROW[r]:-}" ] || px_row
                    continue
                fi
            else
                px_row; continue
            fi
        fi
        # mid-transition: rows under the seam still show the outgoing frame
        if (( TRANS_EDGE && r < H )); then
            if (( r == TRANS_EDGE )); then
                s=$'\033[0m\033['"$r;1H$TRANS_STY$TRANS_BEAM"
            elif (( r > TRANS_EDGE )) && [ -n "${OLD_ROW[r]:-}" ]; then
                s=${OLD_ROW[r]}
            fi
        fi
        if [ "$s" != "${PREV_ROW[r]:-}" ]; then
            FRAME_OUT+=$s
            PREV_ROW[r]=$s; PX_SHOWN[r]=""
        fi
    done
}

center() { # -> COL for a string length
    COL=$(( (W - $1) / 2 + 1 ))
    (( COL < 1 )) && COL=1
}

# BIG[] = 5 rows of block text for the given word, BIGRUN[] the same rows as
# "offset:glyphs" runs with the blanks dropped. Painting runs instead of whole
# rows keeps the gaps between strokes transparent: the drop shadow and the
# scene behind both show through, rather than the row's spaces wiping them.
bigtext() {
    local word=$1 i n c row var run off
    BIG=("" "" "" "" ""); BIGRUN=("" "" "" "" "")
    for (( n=0; n<${#word}; n++ )); do
        c=${word:n:1}
        [ "$c" = " " ] && var=F_SP || var=F_$c
        for (( i=0; i<5; i++ )); do
            eval "row=\${$var[$i]}"
            BIG[$i]="${BIG[$i]}${row} "
        done
    done
    for (( i=0; i<5; i++ )); do
        row=${BIG[$i]}; run=""; off=0
        for (( n=0; n<=${#row}; n++ )); do
            c=${row:n:1}
            if [ -n "$c" ] && [ "$c" != " " ]; then
                [ -n "$run" ] || off=$n
                run+=$c
            elif [ -n "$run" ]; then
                BIGRUN[$i]+="$off:$run "; run=""
            fi
        done
    done
    BIG_W=$(( ${#BIG[0]} - 1 ))       # the trailing letter gap is not ink
}

# --------------------------------------------------------- painted backdrops --
#
# The static part of a scene (sky, hills, buildings, light) is painted once per
# window size by awk into a W x 2(H-1) pixel canvas: half blocks make a pixel
# about square, and awk has the floating point that smooth shading, soft edges
# and noise need. The result lands in the backdrop table, one atomic segment
# per row, and compose_frame treats it as a base layer (px_row). BGROW_* holds each
# row's mean color, which keeps sty_row, bgtable_sty and the fail card working.
#
# Alongside, per row r: PXC_<r> is every cell's mean color ("r;g;b") and
# PXG_<r> every cell ready to print. px_put reads the first, so a sprite takes
# on whatever is really behind it; px_row reads the second to repair the
# painting where a sprite has moved on.
#
#   px_scene NAME "$ART_NAME"      paint (or reuse) and install the backdrop
#   px_put row col "r;g;b" text    text over it; blanks are transparent
#   px_caption row "r;g;b" text    the same, centered
#
# Art programs see W (columns), P (pixel rows), rows top-down from 0, and:
#   px(x,y, r,g,b, a)              blend one pixel, a = 0..1
#   grad(y0,y1, r,g,b, r2,g2,b2)   vertical gradient, full width
#   rect(x0,y0,x1,y1, r,g,b, a)    inclusive, clipped
#   disc(cx,cy,rx,ry, r,g,b, a)    ellipse with a soft edge
#   ball(cx,cy,rx,ry, r,g,b, lx,ly)  the same, lit from direction lx,ly
#   glow(cx,cy,rx,ry, r,g,b, a)    additive light, fading to nothing at rx,ry
#   line(x0,y0,x1,y1, w, r,g,b, a) w pixels wide
#   tri(x0,y0,x1,y1,x2,y2, r,g,b, a)
#   below(x,y, r,g,b, y1)          column x from y (fractional) down to y1
#   h(n) hash 0..1   vn(x,y) value noise 0..1   fbm(x,y) three octaves
#   mix(a,b,t)  clamp(v,lo,hi)  min max
PX_ON=0
PX_LIB='
function min(a,b) { return a<b?a:b }
function max(a,b) { return a>b?a:b }
function clamp(v,a,b) { return v<a?a:(v>b?b:v) }
function mix(a,b,t) { return a+(b-a)*t }
function fl(v,  i) { i=int(v); return i>v?i-1:i }
function h(n,  s) { s=sin(n*12.9898+4.1414)*43758.5453; return s-fl(s) }
function vn(x,y,  i,j,u,v,a,b) {
    i=fl(x); j=fl(y); u=x-i; v=y-j; u=u*u*(3-2*u); v=v*v*(3-2*v)
    a=h(i+j*57); b=h(i+j*57+57)
    a+=(h(i+1+j*57)-a)*u; b+=(h(i+1+j*57+57)-b)*u
    return a+(b-a)*v
}
function fbm(x,y) { return vn(x,y)*.57+vn(x*2+9,y*2+3)*.29+vn(x*4+5,y*4+7)*.14 }
function px(x,y,r,g,b,a,  i) {
    x=int(x); y=int(y)
    if (x<0||x>=W||y<0||y>=P||a<=0) return
    i=y*W+x
    if (a>=1) { R[i]=r; G[i]=g; B[i]=b; return }
    R[i]+=(r-R[i])*a; G[i]+=(g-G[i])*a; B[i]+=(b-B[i])*a
}
function grad(y0,y1,r,g,b,r2,g2,b2,  x,y,t,i,q,s,u) {
    y0=int(y0); y1=int(y1)
    for (y=max(0,y0); y<=y1&&y<P; y++) {
        t=(y1>y0)?(y-y0)/(y1-y0):0; q=mix(r,r2,t); s=mix(g,g2,t); u=mix(b,b2,t)
        i=y*W; for (x=0;x<W;x++) { R[i]=q; G[i]=s; B[i]=u; i++ }
    }
}
function rect(x0,y0,x1,y1,r,g,b,a,  x,y) {
    x0=max(0,int(x0)); y0=max(0,int(y0)); x1=min(W-1,int(x1)); y1=min(P-1,int(y1))
    for (y=y0;y<=y1;y++) for (x=x0;x<=x1;x++) px(x,y,r,g,b,a)
}
function disc(cx,cy,rx,ry,r,g,b,a,  x,y,u,v,d,m,x1,y1) {
    if (rx<=0||ry<=0) return
    m=min(rx,ry); x1=min(W-1,int(cx+rx+1)); y1=min(P-1,int(cy+ry+1))
    for (y=max(0,int(cy-ry-1));y<=y1;y++) for (x=max(0,int(cx-rx-1));x<=x1;x++) {
        u=(x-cx)/rx; v=(y-cy)/ry; d=(1-sqrt(u*u+v*v))*m+.5
        if (d>0) px(x,y,r,g,b,a*(d<1?d:1))
    }
}
function ball(cx,cy,rx,ry,r,g,b,lx,ly,  x,y,u,v,d,m,k,q,x1,y1) {
    if (rx<=0||ry<=0) return
    m=min(rx,ry); q=sqrt(lx*lx+ly*ly); if (q>0) { lx/=q; ly/=q }
    x1=min(W-1,int(cx+rx+1)); y1=min(P-1,int(cy+ry+1))
    for (y=max(0,int(cy-ry-1));y<=y1;y++) for (x=max(0,int(cx-rx-1));x<=x1;x++) {
        u=(x-cx)/rx; v=(y-cy)/ry; q=u*u+v*v; d=(1-sqrt(q))*m+.5
        if (d<=0) continue
        k=.62+.5*(u*lx+v*ly)+.25*(q<1?sqrt(1-q):0)
        px(x,y,min(255,r*k),min(255,g*k),min(255,b*k),d<1?d:1)
    }
}
function glow(cx,cy,rx,ry,r,g,b,a,  x,y,u,v,d,i,x1,y1) {
    if (rx<=0||ry<=0) return
    x1=min(W-1,int(cx+rx)); y1=min(P-1,int(cy+ry))
    for (y=max(0,int(cy-ry));y<=y1;y++) for (x=max(0,int(cx-rx));x<=x1;x++) {
        u=(x-cx)/rx; v=(y-cy)/ry; d=1-sqrt(u*u+v*v); if (d<=0) continue
        d=d*d*a; i=y*W+x; R[i]+=r*d; G[i]+=g*d; B[i]+=b*d
    }
}
function line(x0,y0,x1,y1,w,r,g,b,a,  n,i,t,x,y,j) {
    n=int(max(max(x1-x0,x0-x1),max(y1-y0,y0-y1)))+1
    for (i=0;i<=n;i++) {
        t=i/n; x=mix(x0,x1,t); y=mix(y0,y1,t)
        if (w<=1) { px(x+.5,y+.5,r,g,b,a); continue }
        if ((x1-x0)*(x1-x0)>(y1-y0)*(y1-y0)) for (j=0;j<w;j++) px(x+.5,y-w/2+j+.5,r,g,b,a)
        else for (j=0;j<w;j++) px(x-w/2+j+.5,y+.5,r,g,b,a)
    }
}
function tri(ax,ay,bx,by,cx,cy,r,g,b,a,  t,y,u,v,x,y1) {
    if (by<ay) { t=ax;ax=bx;bx=t; t=ay;ay=by;by=t }
    if (cy<ay) { t=ax;ax=cx;cx=t; t=ay;ay=cy;cy=t }
    if (cy<by) { t=bx;bx=cx;cx=t; t=by;by=cy;cy=t }
    y1=min(P-1,int(cy))
    for (y=max(0,int(ay));y<=y1;y++) {
        u=(cy>ay)?mix(ax,cx,clamp((y-ay)/(cy-ay),0,1)):ax
        if (y<by) v=(by>ay)?mix(ax,bx,clamp((y-ay)/(by-ay),0,1)):bx
        else v=(cy>by)?mix(bx,cx,clamp((y-by)/(cy-by),0,1)):bx
        if (u>v) { t=u;u=v;v=t }
        for (x=max(0,int(u+.5));x<=v+.5&&x<W;x++) px(x,y,r,g,b,a)
    }
}
function below(x,y,r,g,b,y1,  i) {
    i=fl(y); px(x,i,r,g,b,1-(y-i))
    for (i=max(0,i+1);i<=y1&&i<P;i++) px(x,i,r,g,b,1)
}
function q3(v) { v=int(v/3+.5)*3; return v<0?0:(v>255?255:v) }
function emit(  r,x,i,j,a,b,o,lt,lb,ca,cb,cc,s,sg,sb,line2,line3) {
    for (r=0;r<P/2;r++) {
        o=line2=line3=""; lt=lb="-"; s=sg=sb=0
        for (x=0;x<W;x++) {
            i=2*r*W+x; j=i+W
            a=q3(R[i])";"q3(G[i])";"q3(B[i]); b=q3(R[j])";"q3(G[j])";"q3(B[j])
            ca=q3((R[i]+R[j])/2); cb=q3((G[i]+G[j])/2); cc=q3((B[i]+B[j])/2)
            s+=ca; sg+=cb; sb+=cc
            line2=line2 ca";"cb";"cc" "
            if (a==b) {
                if (b!=lb) o=o E "[48;2;" b "m"
                o=o " "; line3=line3 X "[48;2;" b "m \037"
            } else {
                if (a!=lt) o=o E "[38;2;" a "m"
                if (b!=lb) o=o E "[48;2;" b "m"
                o=o "▀"; lt=a; line3=line3 X "[38;2;" a "m" X "[48;2;" b "m▀\037"
            }
            lb=b
        }
        print int(s/W), int(sg/W), int(sb/W); print o; print line2; print line3
    }
}
'

px_scene() { # name art
    local key="px:$1:$W:$H" raw r i n IFS
    BG_KIND=4
    [ "$BG_KEY" = "$key" ] && { bgtable_paint; return; }
    bgtable_reset
    raw=$(LC_ALL=C awk -v W="$W" -v P=$(( 2 * (H - 1) )) -v E=$'\036' -v X=$'\033' \
          "$PX_LIB BEGIN { PI=3.14159265; $2
          emit() }" </dev/null)
    local -a ln c
    IFS=$'\n'; set -f; ln=($raw); IFS=' '
    n=$(( ${#ln[@]} / 4 ))
    for (( r=1; r<=n; r++ )); do
        i=$(( (r - 1) * 4 ))
        c=(${ln[i]}); BGROW_R[r]=${c[0]}; BGROW_G[r]=${c[1]}; BGROW_B[r]=${c[2]}
        BGFILL[r]=$'\033['"$r;1H"$'\035'"$W"$'\035'"${ln[i+1]}"
        eval "PXC_$r=(\${ln[i+2]})"
        IFS=$'\037'; eval "PXG_$r=(\${ln[i+3]})"; IFS=' '
    done
    set +f
    if (( n >= H - 1 )); then PX_ON=1
    else                            # awk failed: a plain backdrop, not a crash
        for (( r=1; r<=H-1; r++ )); do bgtable_row "$r" 20 22 30; done
    fi
    BG_KEY=$key
    bgtable_paint
}

px_put() { # row col "r;g;b" text
    local r=$1 c=$2 fg=$3 t=$4 n i ch bg last="" body="" at=0 w=0
    (( r < 1 || r >= H || c > W )) && return
    (( c < 1 )) && { t=${t:1-c}; c=1; }
    n=${#t}
    (( c + n - 1 > W )) && n=$(( W - c + 1 ))
    (( n > 0 )) || return
    if (( ! PX_ON )); then
        put "$r" "$c" $'\033[38;2;'"$fg"$'m\033[48;2;'"${BGROW_R[r]:-12};${BGROW_G[r]:-12};${BGROW_B[r]:-16}m" "$t"
        return
    fi
    if (( n == 1 )); then
        [ "$t" = " " ] && return
        eval "bg=\${PXC_$r[c-1]}"
        OUT+=$'\033['"$r;${c}H"$'\033[38;2;'"$fg"$'m\033[48;2;'"${bg}m${t:0:1}"
        return
    fi
    for (( i=0; i<n; i++ )); do
        ch=${t:i:1}
        if [ "$ch" = " " ]; then
            (( w )) && put_atom "$r" $(( c + at )) "$w" $'\036[38;2;'"${fg}m$body"
            body=""; w=0; last=""
            continue
        fi
        (( w )) || at=$i
        eval "bg=\${PXC_$r[c-1+i]}"
        [ "$bg" = "$last" ] || { body+=$'\036[48;2;'"${bg}m"; last=$bg; }
        body+=$ch; w=$(( w + 1 ))
    done
    (( w )) && put_atom "$r" $(( c + at )) "$w" $'\036[38;2;'"${fg}m$body"
}

px_caption() { # row "r;g;b" text
    center ${#3}
    px_put "$1" "$COL" "$2" "$3"
}

# the painted cells of row $1, columns $2.. ($3 of them), ready to send -> PX_GAP
px_cells() {
    local g
    local IFS=
    eval "g=\"\${PXG_$1[*]:$2-1:$3}\""
    PX_GAP=$g
}

# The banner where the backdrop is painted, or a one-line fallback when the
# window is too small for it. NEXT_ROW is the first free row below.
px_banner() { # top array "r g b" "shadow r g b" fallback
    if [ -n "$2" ] && (( H >= 18 && W >= 60 )); then
        draw_big "$1" "$2" $3 $4; NEXT_ROW=$(( $1 + 6 ))
    else
        px_caption "$1" "${3// /;}" "$5"; NEXT_ROW=$(( $1 + 2 ))
    fi
}

# The three banners never change; rasterize them once instead of per frame.
bigtext "ALL GOOD";     BANNER_OK=("${BIG[@]}");   BANNER_OK_RUN=("${BIGRUN[@]}");   BANNER_OK_W=$BIG_W
bigtext "BUILD FAILED"; BANNER_FAIL=("${BIG[@]}"); BANNER_FAIL_RUN=("${BIGRUN[@]}"); BANNER_FAIL_W=$BIG_W
bigtext "BUILDING";     BANNER_BLD=("${BIG[@]}");  BANNER_BLD_RUN=("${BIGRUN[@]}");  BANNER_BLD_W=$BIG_W

# Face shading, top row to bottom: + lifts toward white, - sinks toward black,
# in 1/1000ths. Reads as light falling on the letters from above.
BIG_SHADE=(110 50 0 -45 -100)
BIG_SHEEN_W=5                    # columns in the light sweep
# The shadow sits one column right on the same row. A cell is about twice as
# tall as it is wide, so a row-down offset would land a whole stroke-height
# below the face and fill the letter counters (A reads as R). With that
# offset the face hides every shadow cell except the one just past the end of
# each run, so only those are drawn: one cell per run instead of a second copy
# of the word, which keeps the per-row segment count (compose_frame's cost)
# close to what a flat banner costs.

# mix one channel: c by p/1000 toward white (p>0) or black (p<0) -> MIX
mixc() {
    if (( $2 >= 0 )); then MIX=$(( $1 + (255 - $1) * $2 / 1000 ))
    else MIX=$(( $1 * (1000 + $2) / 1000 )); fi
}

# draw_big <top> <banner array name> <fr fg fb> <sr sg sb>
# The face is graded top-lit, and a slanted sheen sweeps across it every ~7s
# (driven by FRAME, so it holds still when the animation is paused).
draw_big() {
    local top=$1 arr=$2 fr=$3 fg=$4 fb=$5 sr=${6:-} sg=${7:-} sb=${8:-}
    local i row w runs tok off txt len a z p cr cg cb sx lum face hi shd x fast=0
    eval "w=\${${arr}_W}"
    center "$w"
    (( COL >= 1 && COL + w + 1 <= W )) && fast=1   # whole banner on screen
    local painted=$(( BG_KIND == 4 && PX_ON ))      # gaps show the painting
    # dark lettering (on pale scenes) gets a softer grade and sheen
    lum=$(( (fr * 3 + fg * 6 + fb) / 10 ))
    sx=$(( (FRAME * 3) % (w + 150) - BIG_SHEEN_W - 5 ))
    for (( i=0; i<5; i++ )); do
        row=$(( top + i ))
        (( row > H-2 )) && break
        bg_at "$row"
        p=${BIG_SHADE[$i]}
        (( lum < 110 )) && p=$(( p / 2 ))
        mixc "$fr" "$p"; cr=$MIX; mixc "$fg" "$p"; cg=$MIX; mixc "$fb" "$p"; cb=$MIX
        sty "$cr" "$cg" "$cb" "$BGR" "$BGG" "$BGB"; face=$STY
        p=$(( lum < 110 ? 380 : 700 ))
        mixc "$cr" "$p"; a=$MIX; mixc "$cg" "$p"; z=$MIX; mixc "$cb" "$p"
        sty "$a" "$z" "$MIX" "$BGR" "$BGG" "$BGB"; hi=$STY
        shd=""
        if [ -n "$sr" ]; then
            # half-blended into the backdrop: depth, not a second word
            sty $(( (sr + BGR) / 2 )) $(( (sg + BGG) / 2 )) $(( (sb + BGB) / 2 )) \
                "$BGR" "$BGG" "$BGB"; shd=$STY
        fi
        eval "runs=\${${arr}_RUN[$i]}"
        if (( fast )); then
            # the whole row as one atomic segment: gaps are painted with the
            # backdrop (as the old opaque banner was), strokes and shadow
            # cells keep their own colors inside it
            face=${face//$'\033'/$'\036'}; hi=${hi//$'\033'/$'\036'}
            shd=${shd//$'\033'/$'\036'}
            local body="" pos=-1 first=-1
            for tok in $runs; do
                off=${tok%%:*}; txt=${tok#*:}; len=${#txt}
                (( first < 0 )) && { first=$off; pos=$off; }
                if (( painted )); then
                    (( pos > first )) && put_atom "$row" $(( COL + first )) $(( pos - first )) "$body"
                    body=""; first=$off
                    eval "z=\${PXC_$row[COL+off-1]}"; z=$'\036[48;2;'"$z"m
                    face="${face%$'\036'*}$z"; hi="${hi%$'\036'*}$z"
                    [ -n "$shd" ] && shd="${shd%$'\036'*}$z"
                elif (( off > pos )); then
                    body+="$face${SPACES:0:off-pos}"
                fi
                a=$(( sx + (4 - i) - off )); z=$(( a + BIG_SHEEN_W ))
                if (( z <= 0 || a >= len )); then
                    body+="$face$txt"
                else
                    (( a < 0 )) && a=0
                    (( z > len )) && z=$len
                    body+="$face${txt:0:a}$hi${txt:a:z-a}$face${txt:z}"
                fi
                pos=$(( off + len ))
                [ -n "$shd" ] && { body+="$shd${txt:len-1}"; pos=$(( pos + 1 )); }
            done
            (( first >= 0 )) && put_atom "$row" $(( COL + first )) $(( pos - first )) "$body"
            continue
        fi
        for tok in $runs; do
            off=${tok%%:*}; txt=${tok#*:}; len=${#txt}; x=$(( COL + off ))
            # sheen columns inside this run, slanted one column per row
            a=$(( sx + (4 - i) - off )); z=$(( a + BIG_SHEEN_W ))
            if (( z <= 0 || a >= len )); then
                put "$row" "$x" "$face" "$txt"
            else
                (( a < 0 )) && a=0
                (( z > len )) && z=$len
                (( a > 0 )) && put "$row" "$x" "$face" "${txt:0:a}"
                put "$row" $(( x + a )) "$hi" "${txt:a:z-a}"
                (( z < len )) && put "$row" $(( x + z )) "$face" "${txt:z}"
            fi
            [ -n "$shd" ] && put "$row" $(( x + len )) "$shd" "${txt:len-1}"
        done
    done
}

# ------------------------------------------------------------- happy scene ---

CLOUD1=("   ▁▄▄▄▁   " " ▄█████████▄ " "▗█████████████▖")
CLOUD2=("  ▁▄▄▁  " "▄████████▄" "▗██████████▖")
CLOUD3=(" ▁▄▁ " "▄█████▄")


# The ridge is static for a given width: rasterize the two crest rows once.
# ~2.5 slow waves across the width, plus a smaller ripple, so the ridge rolls
# instead of buzzing. One style per row keeps this to two writes.
build_ridge() {
    local c blend crest top="" bot="" row
    for (( c=1; c<=W; c++ )); do
        # blend two waves to 0..999, then split the 2-row band at the midpoint
        blend=$(( ( ${SIN[$(( (c * 150 / W) % 60 ))]} * 3
                  + ${SIN[$(( (c * 380 / W) % 60 ))]} ) / 4 ))
        crest=$(( blend > 500 ? HZ : HZ + 1 ))
        if (( crest == HZ )); then
            top+="▄"; bot+="█"
        else
            top+=" "; bot+="▄"
        fi
    done
    sty "${HILL_R[$HZ]}" "${HILL_G[$HZ]}" "${HILL_B[$HZ]}" \
        "${SKY_R[$HZ]}" "${SKY_G[$HZ]}" "${SKY_B[$HZ]}"
    RIDGE_TOP=$'\033['"$HZ;1H${STY}$top"
    row=$(( HZ + 1 ))
    sty "${HILL_R[$row]}" "${HILL_G[$row]}" "${HILL_B[$row]}" \
        "${SKY_R[$row]}" "${SKY_G[$row]}" "${SKY_B[$row]}"
    RIDGE_BOT=$'\033['"$row;1H${STY}$bot"
}


# ---------------------------------------------------------------- the cat ----

CAT_PAUSE=18                    # ticks spent sitting at each stop


# Rolling hills under a high sun: three ridges fading into the haze, an oak
# with a lit side and a shadow, a path, and grass that lightens on the crests.
ART_MEADOW='
hz=int(P*.62); sx=W/7+1; sy=max(9,int(P*.17))
grad(0,hz+4, 38,112,204, 206,228,250)
glow(sx,sy,W*.42,P*.5, 120,96,40,.8)
for (y=int(hz*.5);y<hz;y++) for (x=0;x<W;x++) {      # high thin cloud
    n=fbm(x/22,y/3+4); if (n>.56) px(x,y,255,255,255,(n-.56)*1.7*(y/hz)) }
for (k=0;k<3;k++) for (x=0;x<W;x++) {
    a=hz-7+k*4+sin(x*6.28/W*(1.4+k*.5)+k*2.1)*(4-k*.7)+sin(x*6.28/W*(4.1+k)+k)*1.1
    if (k==0) below(x,a,132,176,196,P)
    if (k==1) below(x,a,118,184,128,P)
    if (k==2) { top[x]=a; for (y=int(a);y<P;y++) {
        t=(y-a)/(P-a+1); n=fbm(x/9,y/3)*.24+.86; if (y<a+2) n+=.14
        px(x,y,mix(142,30,t)*n,mix(210,112,t)*n,mix(92,50,t)*n,y<a?1-(a-y):1) } }
}
for (i=0;i<W/3;i++) {                                # far treeline
    x=h(i+3)*W; y=hz-3+4*0+sin(x*6.28/W*1.9+2.1)*3.3+sin(x*6.28/W*5.1+1)*1.1
    disc(x,y-1,1.6+h(i)*1.6,1.3+h(i+9),74,140,98,.8) }
for (y=int(hz+3);y<P;y++) {                          # path to the crest
    t=(y-hz-3)/(P-hz-3); c=W*.40+sin(t*4.2)*W*.07; w=.6+t*t*7
    for (x=int(c-w);x<=c+w;x++) if (y>top[int(clamp(x,0,W-1))]) px(x,y,214,192,140,.5+.2*h(x*7+y)) }
tx=W-W/6; ty=hz+7; s=min(1,P/60)
disc(tx-9*s,ty+1,13*s,2.2*s,24,84,40,.55)
line(tx,ty-9*s,tx,ty,max(2,3*s),104,72,44,1); line(tx+1,ty-9*s,tx+1,ty,1,74,48,30,1)
line(tx,ty-6*s,tx+4*s,ty-10*s,1,92,62,38,1)
n=split("0 -15 7 6 -6 -12 5 4 6 -12 5 4 -3 -18 5 4 4 -18 4 4",lv," ")
for (i=1;i<n;i+=4) ball(tx+lv[i]*s,ty+lv[i+1]*s,lv[i+2]*s,lv[i+3]*s,60,152,62,-1,-1)
for (i=0;i<46;i++) { a=h(i)*6.28; u=h(i+50); px(tx+cos(a)*9*s*u,ty-15*s+sin(a)*6*s*u,h(i+7)>.5?120:28,h(i+7)>.5?196:104,60,.6) }
'

# The ginger cat again, solid this time: a striped back, a pale muzzle, legs
# that cross as it trots, a tail that curls. Same walk as draw_cat: four
# stretches with a sit between them, all derived from the frame number.
meadow_cat() { # frame
    local f=$1 row=$CAT_BASE tick seg i rem x sit=0 sf=0 k eye fur="236;150;72" dark="196;104;44"
    local bg=$'m\033[48;2;236;150;72m'
    (( row > H-1 )) && row=$(( H - 1 )); (( row < 4 )) && return
    seg=$(( (W + 22) / 4 )); (( seg < 8 )) && seg=8
    tick=$(( (f / 3) % (4 * seg + 4 * CAT_PAUSE) ))
    i=$(( tick / (seg + CAT_PAUSE) )); rem=$(( tick % (seg + CAT_PAUSE) ))
    if (( rem < seg )); then x=$(( i * seg + rem ))
    else sit=1; sf=$(( rem - seg )); x=$(( (i + 1) * seg )); fi
    x=$(( x - 18 ))
    (( sit && (sf / 3) % 5 == 4 )) && eye="-" || eye="•"
    k=$(( (f / 4) % 4 ))
    # head: ears, face, muzzle
    px_put $(( row - 2 )) $(( x + 9 )) "$fur" "▟▙▄▟▙"
    if (( sit )); then              # upright, tail wrapped, a paw at a flower
        px_put $(( row - 1 )) $(( x + 6 )) "$fur" "▗▟"
        px_put "$row" $(( x + 4 )) "$fur" "▟██████"
        px_put "$row" $(( x + 1 + k % 2 )) "$dark" "▄▄"
        if (( (sf / 2) % 2 )); then px_put $(( row - 1 )) $(( x + 14 )) "252;226;190" "▄"
        else px_put "$row" $(( x + 13 )) "252;226;190" "▄"; fi
        px_put "$row" $(( x + 16 + (sf / 2) % 2 )) "255;236;110" "✿"
    else
        case $k in 0) px_put $(( row - 2 )) $(( x - 1 )) "$dark" "▄▖" ;; 2) px_put $(( row - 2 )) "$x" "$dark" "▗▖" ;;
                   *) px_put $(( row - 2 )) $(( x - 1 )) "$dark" "▐▖" ;; esac
        px_put $(( row - 1 )) "$x" "$fur" "▝████████"
        for i in 3 5 7; do (( x + i >= 1 )) && put $(( row - 1 )) $(( x + i )) $'\033[38;2;'"$dark$bg" "▀"; done
        if (( (f / 3) % 2 )); then px_put "$row" $(( x + 1 )) "$dark" "▞ ▚  ▞ ▚"
        else px_put "$row" $(( x + 1 )) "$dark" " █▌   █▌"; fi
    fi
    px_put $(( row - 1 )) $(( x + 9 )) "$fur" "█████"
    (( x + 10 >= 1 )) && put $(( row - 1 )) $(( x + 10 )) $'\033[38;2;40;34;30'"$bg" "$eye"
    (( x + 12 >= 1 )) && put $(( row - 1 )) $(( x + 12 )) $'\033[38;2;40;34;30'"$bg" "$eye"
    (( x + 11 >= 1 )) && put $(( row - 1 )) $(( x + 11 )) $'\033[38;2;252;226;190'"$bg" "▄"
}

scene_ok_meadow() {
    local f=$1 pulse=${SIN[$(( $1 % 60 ))]} i x y sway span n row rows
    px_scene meadow "$ART_MEADOW"
    # sun: the painting carries the glow, the disc breathes
    local sc=$(( W / 7 + 2 )) sr=$(( (H-1) * 17 / 100 < 5 ? 5 : (H-1) * 17 / 100 + 1 ))
    for n in 0 1 2 3 4; do
        rows=("  ▄▄▄▄▄  " "▗███████▖" "█████████" "▝███████▘" "  ▀▀▀▀▀  ")
        px_put $(( sr - 2 + n )) $(( sc - 4 )) "255;$(( 226 + pulse * 22 / 1000 - n * 4 ));$(( 122 - n * 12 ))" "${rows[$n]}"
    done
    # clouds: shaded underneath, slower the farther away
    local defs="1 3 4 2 6 7 3 9 5"
    set -- $defs
    while [ $# -ge 3 ]; do
        x=$(( (f * $3 / 10 + $1 * 41) % (W + 34) - 20 )); n=0
        while :; do
            eval "rows=\${CLOUD$1[$n]:-}"; [ -n "$rows" ] || break
            (( $2 + n < HZ )) && px_put $(( $2 + n )) "$x" "$(( 255 - n * 13 ));$(( 255 - n * 9 ));$(( 255 - n * 3 ))" "$rows"
            n=$(( n + 1 ))
        done
        shift 3
    done
    for i in 0 1 2; do
        x=$(( (f * 4 / 10 + i * 7 + i * i * 3) % (W + 20) - 10 )); y=$(( 3 + HZ / 5 + i % 2 ))
        case $(( (f / 4 + i) % 3 )) in 0) rows="╲╱";; 1) rows="──";; *) rows="╱╲";; esac
        px_put "$y" "$x" "44;58;86" "$rows"
    done
    # flowers, denser and bigger toward the viewer, leaning with one breeze
    span=$(( H - HZ - 4 ))
    if (( span > 0 )); then
        for (( i=0; i<48; i++ )); do
            y=$(( HZ + 4 + (i * 5 + i / span) % span )); (( y > H-1 )) && continue
            x=$(( 2 + (i * 23 + i*i*3) % (W - 3) + ${SIN[$(( (f*2 + i*3) % 60 ))]} / 500 ))
            case $(( i % 6 )) in
                0) px_put "$y" "$x" "255;226;96" "✿" ;;
                1) px_put "$y" "$x" "255;176;212" "✿" ;;
                2) px_put "$y" "$x" "250;250;250" "❀" ;;
                3) px_put "$y" "$x" "236;96;84" "✿" ;;
                *) px_put "$y" "$x" "164;222;104" "ψ" ;;
            esac
        done
    fi
    meadow_cat "$f"
    local top=$(( HZ - 9 ))
    if (( H >= 26 && W >= 60 && top > sr + 3 )); then
        px_banner "$top" BANNER_OK "255 255 $(( 215 + pulse/30 ))" "20 70 60" ""
    else
        px_banner 1 "" "255 255 220" "" "✓  ALL GOOD"
    fi
}

# --------------------------------------------------- happy scene: starry ----

# Deep blue -> indigo down the screen, a moon, drifting stars that twinkle on
# their own phase, and a shooting star that crosses every few seconds.
STAR_GLYPH=("·" "✦" "✧" "*" "⋆")


# ------------------------------------------------ happy scene: fireworks ----


# --------------------------------------------------- happy scene: aurora ----

# A tile long enough to slice a full-width window out of at any offset.
tile_of() { # pattern minlen -> TILE
    TILE=""
    while (( ${#TILE} < $2 )); do TILE+=$1; done
}


# ---------------------------------------------------- happy scene: sunrise ---


# --------------------------------------------------- happy scene: balloons ---


# --------------------------------------------------- happy scene: rainbow ----


# floor(sqrt(n)) by Newton's method, for the ellipse's vertical term
isqrt() { # n -> ISQ
    local n=$1 x=1000 y
    (( n <= 0 )) && { ISQ=0; return; }
    while :; do
        y=$(( (x + n / x) / 2 ))
        (( y >= x )) && break
        x=$y
    done
    ISQ=$x
}


# ------------------------------------------------------ happy scene: reef ----


# -------------------------------------------------- happy scene: confetti ----


# ---------------------------------------------------- happy scene: blossom ---


# ------------------------------------------------------ happy scene: orbit ----


# A ringed giant, lit from the upper left: cloud belts and a storm on the disc,
# rings that pass behind it and in front, each shading the other. A moon goes
# round along the ring plane and a probe sails past.
ART_ORBIT='
grad(0,P-1, 7,7,20, 18,12,36)
for (y=0;y<P;y++) for (x=0;x<W;x++) { n=fbm(x/21,y/14+3); if (n>.44) { a=(n-.44)*1.5; i=y*W+x; q=fbm(x/12+30,y/9)
    R[i]+=a*(40+110*q); G[i]+=a*34; B[i]+=a*(150-40*q) } }
for (i=0;i<W*P/70;i++) { v=h(i+900); v*=v*v; px(h(i)*W,h(i+.5)*P,210,218,255,.07+v*.7) }
pcx=W*.77; pcy=P*.66; pr=min(P*.21,W*.13); tl=-.30; sq=.27
for (q=0;q<3;q++) for (y=int(max(0,pcy-pr*1.6));y<min(P,pcy+pr*1.6);y++) for (x=int(max(0,pcx-pr*2.5));x<min(W,pcx+pr*2.5);x++) {
    u=(x-pcx)/pr; v=(y-pcy)/pr; e=u*cos(tl)+v*sin(tl); w=v*cos(tl)-u*sin(tl)
    if (q==1) { d=u*u+v*v; if (d>1.06) continue
        z=d<1?sqrt(1-d):0; b=w+z*.27; n=sin(b*11+fbm(x/6,b*4+9)*2.4)*.5+.5
        r0=mix(176,242,n); g0=mix(112,202,n); b0=mix(74,150,n); if (b>.45||b<-.55) { r0*=.86; g0*=.88 }
        if (((e+.35)/.24)^2+((w-.42)/.10)^2<1) { r0=214; g0=92; b0=62 }
        k=max(.07,-u*.62-v*.5+z*.62)*1.12; s=(w+.06)/sq*1; g=sqrt(e*e+(w+.20)*(w+.20)/(sq*sq)); if (w<.16&&w>-.36&&g>1.3&&g<2.1&&w>-.2) k*=.62
        px(x,y,min(255,r0*k),min(255,g0*k),min(255,b0*k),d<1?1:(1.06-d)/.06*.6); continue }
    if ((q==0)!=(w<0)) continue
    g=sqrt(e*e+w*w/(sq*sq)); if (g<1.28||g>2.25) continue
    n=.55+.45*sin(g*23)*.6+.2*h(int(g*18)); if (g>1.80&&g<1.88) n=.06; a=clamp(n,0,1)*(g>2.15?.5:1)
    k=1; if (q==0&&e>0&&e<1.5&&g*g<4.6&&w>-.5&&e>w*2&&(e-.9)^2/1.1+(w+.2)^2*6<.8) k=.25
    px(x,y,236*k,212*k,172*k,a*.92) }
mr=max(1.6,pr*.17); ball(W*.13,P*.76,mr*1.7,mr*1.7,150,156,178,-1,-.8); disc(W*.13+mr*.3,P*.76-mr*.4,mr*.4,mr*.3,104,110,134,.8)
'

scene_ok_orbit() {
    local f=$1 i x y top lum r a pcx pcy pr dx dy px py c
    px_scene orbit "$ART_ORBIT"
    pcx=$(( W * 77 / 100 )); pcy=$(( (H-1) * 132 / 100 )); pr=$(( (H-1) * 42 / 100 ))
    (( pr > W * 13 / 100 )) && pr=$(( W * 13 / 100 )); (( pr < 1 )) && pr=1
    for (( i=0; i<48; i++ )); do
        y=$(( 1 + (i * 5 + i/6) % (H - 2) )); x=$(( 1 + (i * 37 + i*i*11) % W ))
        dx=$(( x - pcx )); dy=$(( y * 2 - pcy ))
        (( dx*dx / 5 + dy*dy < pr*pr * 13 / 10 )) && continue
        lum=$(( 110 + ${SIN[$(( (f*2 + i*17) % 60 ))]} * 145 / 1000 ))
        px_put "$y" "$x" "$lum;$lum;$(( lum > 225 ? 255 : lum + 30 ))" "${STAR_GLYPH[$(( i % 5 ))]}"
    done
    # a moon on the ring plane, hidden while it is behind the planet
    a=$(( f / 3 % 60 )); dx=$(( (${SIN[$(( (a + 15) % 60 ))]} - 500) * pr * 26 / 5000 )); dy=$(( (${SIN[$a]} - 500) * pr * 7 / 5000 ))
    x=$(( pcx + dx * 95 / 100 + dy * 3 / 10 )); y=$(( pcy + dy - dx * 30 / 100 ))
    dx=$(( x - pcx )); lum=$(( y - pcy ))
    (( dy < 0 && dx*dx + lum*lum < pr*pr * 11 / 10 )) || px_put $(( y / 2 + 1 )) $(( x + 1 )) "226;230;246" "●"
    # the probe: engine, hull, a lit cabin, and an ion trail that thins out
    px=$(( (f * 3 / 5) % (W + 34) - 16 )); py=$(( 2 + H/8 + (f / 11) % 2 ))
    for (( i=1; i<=11; i++ )); do
        r=$(( ${SIN[$(( (f*4 + i*9) % 60 ))]} / 16 ))
        c="$(( 150 - i*10 + r/2 ));$(( 200 - i*14 + r/3 ));255"
        (( i < 4 )) && lum="━" || lum="╌"; (( i > 7 )) && lum="·"
        (( i > 5 && (i + f) % 3 == 0 )) || px_put $(( py + 1 )) $(( px - i )) "$c" "$lum"
    done
    px_put "$py" $(( px + 1 )) "120;150;214" "▄▄▖"; px_put $(( py + 2 )) $(( px + 1 )) "84;106;170" "▀▀▘"
    px_put $(( py + 1 )) "$px" "255;$(( 170 + f % 3 * 30 ));90" "▐"
    px_put $(( py + 1 )) $(( px + 1 )) "226;232;244" "████▶"
    (( px + 4 >= 1 && px + 4 <= W )) && put $(( py + 1 )) $(( px + 4 )) $'\033[38;2;60;130;220m\033[48;2;226;232;244m' "▪"
    top=$(( H/2 - 5 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "240 246 255" "20 26 70" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "182;196;240" "all systems nominal"
}

# A still night over a valley: the Milky Way, a cratered moon with its halo,
# two ranges in the haze, a stand of pines and one cabin with the lamp on.
ART_NIGHT='
grad(0,P*.55, 6,9,34, 30,32,86); grad(P*.55,P-1, 30,32,86, 84,72,128)
for (y=0;y<P*.8;y++) for (x=0;x<W;x++) {
    u=(y-P*(.82-.78*x/W))/(P*.17); if (u>1.9||u<-1.9) continue
    n=fbm(x/9,y/6); a=exp(-u*u*1.3)*max(0,n-.26)*1.5
    if (fbm(x/7+40,y/4)>.6&&u*u<.12) a*=.35
    i=y*W+x; R[i]+=78*a; G[i]+=70*a; B[i]+=112*a }
for (i=0;i<W*P/75;i++) { x=int(h(i)*W); y=int(h(i+.5)*P*.74); v=h(i+900); v*=v*v; px(x,y,205,212,255,.07+v*.55) }
m=max(4,min(9,P*.105)); mx=W-W/6; my=P*.16+m*.5
glow(mx,my,m*6,m*5, 96,100,140,.75)
ball(mx,my,m,m, 250,244,216,-.8,-.5)
disc(mx-m*.3,my-m*.25,m*.27,m*.22,206,200,178,.75); disc(mx+m*.35,my+m*.3,m*.2,m*.17,196,190,172,.75)
disc(mx+m*.12,my-m*.55,m*.15,m*.13,214,208,186,.7); disc(mx-m*.35,my+m*.45,m*.17,m*.13,204,198,178,.7)
for (x=0;x<W;x++) {
    a=P*.80-fbm(x/17,2)*P*.17; below(x,a,60,58,112,P)
    b=P*.885-fbm(x/13+30,7)*P*.13; below(x,b,36,38,80,P)
    if (fbm(x/17,2)>.52) px(x,a,150,150,204,.5)
    g0[x]=P*.95-sin(x*6.28/W*1.3+1)*P*.02-vn(x/8,3)*P*.02 }
cb=int(W*.2); cy=int(g0[cb])                                   # the cabin
for (x=0;x<W;x++) below(x,g0[x],14,18,38,P)
glow(cb+1,cy-2,13,8,150,96,30,.7)
rect(cb-4,cy-4,cb+5,cy+1,46,32,38,1); tri(cb-6,cy-4,cb+7,cy-4,cb,cy-8,28,24,42,1)
rect(cb+3,cy-9,cb+3,cy-6,40,32,44,1); rect(cb-2,cy-3,cb-1,cy-2,255,206,110,1); rect(cb+2,cy-3,cb+3,cy-2,255,190,92,1)
for (i=0;i<W/3;i++) {
    x=int(h(i+61)*W); if (x>cb-10&&x<cb+11) continue
    s=P*(.06+h(i+7)*.09); y=g0[x]+1
    for (k=0;k<s;k++) { w=k*.30*(.65+.5*((k%4)/3)); for (j=-int(w+.5);j<=int(w+.5);j++) px(x+j,y-s+k,9+k*.3,15+k*.4,34+k*.4,1) } }
'

scene_ok_night() {
    local f=$1 i x y ph lum sc top mc=$(( W - W/6 ))
    px_scene night "$ART_NIGHT"
    for (( i=0; i<52; i++ )); do
        y=$(( 1 + (i * 7 + i/5) % (H * 3 / 5) ))
        x=$(( 1 + (i * 29 + i*i*5 + f/24) % W ))
        (( y < H/3 && x > mc - 11 && x < mc + 13 )) && continue     # not on the moon
        ph=${SIN[$(( (f*2 + i*11) % 60 ))]}
        lum=$(( 105 + ph * 150 / 1000 ))
        px_put "$y" "$x" "$lum;$lum;$(( lum > 225 ? 255 : lum + 30 ))" "${STAR_GLYPH[$(( i % 5 ))]}"
    done
    # a shooting star now and then: one straight streak, bright at the head
    sc=$(( f % 210 ))
    if (( sc < H/2 + 8 )); then
        for (( i=8; i>=0; i-- )); do
            y=$(( 1 + sc - i )); (( y < 1 || y > H/2 )) && continue
            lum=$(( 250 - i * 23 ))
            (( i )) && ph="╲" || ph="✦"
            px_put "$y" $(( W/8 + (f / 210 * 31) % (W/2) + y )) "$lum;$lum;255" "$ph"
        done
    fi
    # chimney smoke from the cabin
    x=$(( W / 5 + 4 ))
    for i in 0 1 2 3; do
        y=$(( H - 8 - i )); (( y > H/2 + 3 )) || continue
        px_put "$y" $(( x + i/2 + ${SIN[$(( (f + i*14) % 60 ))]} / 500 )) "$(( 110 - i*12 ));$(( 108 - i*12 ));$(( 146 - i*8 ))" "░"
    done
    top=$(( H/2 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "235 240 255" "20 26 70" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "176;188;232" "all quiet · nothing to fix"
}

# Shells over a harbor city. The skyline is lit window by window and mirrored
# in the water; each shell climbs, slows, and opens in two rings of sparks that
# sag and cool from white through its own color to ember.
ART_FIREWORKS='
grad(0,P*.6, 7,6,22, 20,16,48); grad(P*.6,P-1, 20,16,48, 66,40,78)
for (i=0;i<W*P/110;i++) px(h(i)*W,h(i+.4)*P*.55,190,196,240,.06+h(i+77)^3*.4)
for (y=int(P*.1);y<P*.7;y++) for (x=0;x<W;x++) { n=fbm(x/16,y/7+3); if (n>.55) px(x,y,88,62,104,(n-.55)*1.1) }
wl=int(P*.90); glow(W/2,wl,W*.7,P*.34,70,36,40,.8)
for (k=0;k<2;k++) for (x=-2-k*3;x<W;) {
    w=int(5+h(x+k*50+3)*9); t=int(P*(k?.05+h(x+9)*.15:.12+h(x+21)*.17)); y=wl-t
    if (k) rect(x,y,x+w-1,wl,16,14,32,1); else rect(x,y,x+w-1,wl,38,28,62,1)
    rect(x,y,x,wl,k?34:54,k?28:42,k?56:82,1)
    if (h(x+31)>.62) { rect(x+w/2,y-4,x+w/2,y,k?22:42,k?20:32,k?42:66,1) }
    if (k&&h(x+37)>.7) rect(x+2,y-2,x+w-3,y,16,14,32,1)
    for (j=y+2;j<wl-1;j+=3) for (i=x+2;i<x+w-1;i+=2) { q=h(i*3.7+j*11+k)
        if (q>.60) px(i,j,q>.93?170:255,q>.93?210:196,q>.93?255:104,k?.35+h(i+j)*.6:.22) }
    x+=w+(k?int(h(x+5)*4):0) }
for (y=wl;y<P;y++) for (x=0;x<W;x++) {
    j=y-wl; m=wl-1-j*2; s=x+int((vn(x/3,y*2)-.5)*(2+j)); s=clamp(s,0,W-1); i=m*W+s; d=.52-j/P*2
    px(x,y,R[i]*d+8,G[i]*d+10,B[i]*d+24,1) }
'

fireworks_spark() { # x ypx rgb [glyph]
    (( $1 < 1 || $1 > W || $2 < 0 || $2 >= FWK_WL )) && return
    if [ -n "${4:-}" ]; then px_put $(( $2 / 2 + 1 )) "$1" "$3" "$4"
    elif (( $2 % 2 )); then px_put $(( $2 / 2 + 1 )) "$1" "$3" "▄"
    else px_put $(( $2 / 2 + 1 )) "$1" "$3" "▀"; fi
}

scene_ok_fireworks() {
    local f=$1 i x y top sh ph cx cy t j a rad rm e g k c c2 fr fg fb gl pulse=${SIN[$(( $1 % 60 ))]}
    px_scene fireworks "$ART_FIREWORKS"
    FWK_WL=$(( (H-1) * 2 * 90 / 100 ))
    rm=$(( H * 38 / 100 )); (( rm > W/5 )) && rm=$(( W/5 ))
    for sh in 0 1 2 3 4 5; do
        ph=$(( (f + sh * 9) % 54 )); k=$(( (f + sh * 9) / 54 ))
        cx=$(( 6 + (sh * 37 + sh*sh*11 + k * 23) % (W - 12) ))
        cy=$(( H / 4 + (sh * 7 + k * 5) % (H * 2 / 5 + 1) ))
        case $(( (sh + k) % 5 )) in
            0) fr=255; fg=196; fb=84 ;;
            1) fr=255; fg=104; fb=164 ;;
            2) fr=112; fg=206; fb=255 ;;
            3) fr=132; fg=240; fb=150 ;;
            *) fr=196; fg=140; fb=255 ;;
        esac
        if (( ph < 18 )); then
            t=$(( 18 - ph )); y=$(( cy + (FWK_WL - 8 - cy) * t * t / 324 ))
            for i in 5 4 3 2 1 0; do
                (( i > ph )) && continue
                fireworks_spark "$(( cx + (i > 1 ? (f + i) % 2 : 0) ))" $(( y + i * (1 + t / 6) )) \
                    "$(( 255 - i*30 ));$(( 226 - i*34 ));$(( 170 - i*26 ))"
            done
        elif (( ph < 46 )); then
            t=$(( ph - 18 )); e=$(( 28 - t ))
            rad=$(( rm * (784 - e*e) / 784 )); g=$(( t * t / 70 ))
            gl=$(( 1000 - t * 29 ))
            if (( t < 7 )); then j=$(( (7 - t) * 130 )); else j=0; fi
            c="$(( (fr + (255-fr)*j/1000) * gl / 1000 + 14 ));$(( (fg + (255-fg)*j/1000) * gl / 1000 + 8 ));$(( (fb + (255-fb)*j/1000) * gl / 1000 + 20 ))"
            c2="$(( fr * gl / 1900 + 14 ));$(( fg * gl / 1900 + 10 ));$(( fb * gl / 1900 + 26 ))"
            for (( j=0; j<20; j++ )); do
                a=$(( j * 3 )); (( t > 16 && (j * 7 + f / 2) % 5 < (t - 14) / 4 )) && continue
                x=$(( ${SIN[$(( (a + 15) % 60 ))]} - 500 )); y=$(( ${SIN[$a]} - 500 ))
                (( t > 2 )) && fireworks_spark $(( cx + x * rad * 4 / 2500 )) $(( cy + y * rad * 4 / 2500 + g )) "$c2"
                fireworks_spark $(( cx + x * rad / 500 )) $(( cy + y * rad / 500 + g )) "$c"
                (( j % 2 && t > 4 )) && fireworks_spark $(( cx + x * rad / 900 )) $(( cy + y * rad / 900 + g )) "$c" "·"
            done
            (( t < 4 )) && { fireworks_spark "$cx" "$cy" "255;255;244" "█"; fireworks_spark $(( cx-1 )) "$cy" "255;240;210"; fireworks_spark $(( cx+1 )) "$cy" "255;240;210"; }
            # the burst on the water
            if (( t < 14 )); then
                j=$(( gl - 250 ))
                for i in 0 1 2; do
                    px_put $(( FWK_WL/2 + 1 + i )) $(( cx - 3 + i + (f + i) % 2 )) "$(( fr*j/1500+20 ));$(( fg*j/1500+16 ));$(( fb*j/1500+30 ))" "▂▂▂▂▂"
                done
            fi
        fi
    done
    top=$(( H/2 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "255 $(( 235 + pulse/50 )) 200" "60 24 30" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "250;214;168" "green across the board"
}

# Northern lights over a frozen lake. The curtains are real light: a sharp
# lower hem, rays fading upward from green to violet. One awk run rasterizes
# the whole seamless loop (AUR_N phases), then a frame just replays a phase.
ART_AURORA='
grad(0,P*.7, 5,9,30, 14,30,62); grad(P*.7,P-1, 14,30,62, 30,66,88)
for (i=0;i<W*P/90;i++) px(h(i)*W,h(i+.3)*P*.72,206,220,255,.06+h(i+77)*h(i+5)*.5)
lk=int(P*.84)
glow(W*.5,lk-2,W*.75,P*.3,14,74,56,.9)
for (x=0;x<W;x++) {
    n=fbm(x/15+4,1); a=lk-P*.04-n*n*P*.24; t=fbm(x/15+4.25,1)-n
    for (y=int(a);y<lk;y++) { q=(y-a)/(P*.16); s=vn(x/2.3,y/2)>(.25+q*1.0)?1:0
        k=t>0?1:.68; if (s) px(x,y,150*k,188*k,206*k,1); else px(x,y,34*k,50*k,76*k,1) } }
for (i=0;i<W*.8;i++) { x=int(h(i+61)*W); s=2+h(i+7)*4; if (vn(x/9,8)<.42) continue
    for (k=0;k<s;k++) { w=k*.33; for (j=-int(w+.5);j<=int(w+.5);j++) px(x+j,lk+1-s+k,12,28,38,1) } }
for (y=lk;y<P;y++) for (x=0;x<W;x++) {                       # ice mirrors the range
    j=y-lk; m=lk-1-j; i=m*W+x; n=fbm(x/12,y/1.6)*.35+.52
    px(x,y,R[i]*.5+34*n,G[i]*.5+100*n,B[i]*.5+112*n,1) }
for (x=0;x<W;x++) { a=P-P*.05-fbm(x/14,30)*P*.06; for (y=int(a);y<P;y++) {
    n=vn(x/3,y)*.12+.8+(y<a+1?.12:0); px(x,y,196*n,222*n,244*n,1) } }
'
AUR_N=16; AURB=(); AURB_KEY=""
aurora_build() {
    local raw IFS=$'\n'
    raw=$(LC_ALL=C awk -v W="$W" -v P=$(( 2 * (H - 1) )) -v N="$AUR_N" -v E=$'\036' "$PX_LIB"'
    function c5(v) { v=int(v/5+.5)*5; return v>255?255:v }
    BEGIN {
        T=int(P*.24)*2; if (T<10) T=10; st=max(1,int(W/56+.5)); D=6.2832
        for (x=0;x<W;x+=st) for (b=0;b<3;b++) ray[b,x]=.45+.55*vn(x/W*56/1.6+b*30,b*7)
        for (p=0;p<N;p++) {
            o=""; t=D*p/N
            for (x=0;x<W;x+=st) { u=x/W; for (b=0;b<3;b++) {
                hem[b,x]=T*(.50+b*.19)+T*.085*(sin(D*u*(1.2+b*.45)+b*2.1+t)+.7*sin(D*u*(2.7+b*.6)+b-t))
                inn[b,x]=ray[b,x]*(.62+.38*sin(D*u*(3+b)-t*(b==1?-1:1)+b*2))*(b==0?.95:(b==1?.75:.6)) } }
            for (y=0;y<T;y+=2) {
                o=o (y/2+1) "\n"; line0=""; la=lb="-"
                for (x=0;x<W;x+=st) {
                    for (q=0;q<2;q++) { yy=y+q; g=yy/(P*.7); r0=5+9*g; g0=9+21*g; b0=30+32*g
                        for (b=0;b<3;b++) { d=hem[b,x]-yy; if (d<-1.6) continue
                            v=d<0?1+d/1.6:exp(-d/(T*.17)); v*=inn[b,x]; c=clamp(d/(T*.42),0,1)
                            r0+=v*mix(60,150,c)*(b==2?1.35:1); g0+=v*mix(b==1?215:235,60,c); b0+=v*mix(b==1?190:130,200,c) }
                        col[q]=c5(r0)";"c5(g0)";"c5(b0) }
                    if (col[0]!=la) { line0=line0 E "[38;2;" col[0] "m"; la=col[0] }
                    if (col[1]!=lb) { line0=line0 E "[48;2;" col[1] "m"; lb=col[1] }
                    for (j=0;j<st&&x+j<W;j++) line0=line0 "▀" }
                o=o line0 "\n" }
            printf "%s", o }
    }' </dev/null)
    set -f; local -a ln; ln=($raw); set +f
    local p i k=0 s n=$(( ${#ln[@]} / AUR_N ))
    AURB=()
    for (( p=0; p<AUR_N; p++ )); do
        s=""
        for (( i=0; i<n; i+=2 )); do
            s+=$'\033['"${ln[k]};1H"$'\035'"$W"$'\035'"${ln[k+1]}"; k=$(( k + 2 ))
        done
        AURB[p]=$s; AUR_ROWS=$(( n / 2 ))
    done
}

scene_ok_aurora() {
    local f=$1 i x y top lum
    px_scene aurora "$ART_AURORA"
    [ "$AURB_KEY" = "$H.$W" ] || { aurora_build; AURB_KEY="$H.$W"; }
    OUT+=${AURB[$(( (f / 3) % AUR_N ))]:-}
    for (( i=0; i<26; i++ )); do
        y=$(( AUR_ROWS + 1 + (i * 5 + i/4) % (H * 72 / 100 - AUR_ROWS > 1 ? H * 72 / 100 - AUR_ROWS : 1) ))
        x=$(( 1 + (i * 31 + i*i*7) % W ))
        lum=$(( 110 + ${SIN[$(( (f*2 + i*13) % 60 ))]} * 140 / 1000 ))
        px_put "$y" "$x" "$lum;$lum;255" "${STAR_GLYPH[$(( i % 3 ))]}"
    done
    # glints wandering over the ice
    for (( i=0; i<12; i++ )); do
        lum=${SIN[$(( (f*2 + i*23) % 60 ))]}; (( lum < 520 )) && continue
        px_put $(( H * 86 / 100 + i % 3 )) $(( 1 + (i * 37 + i*i*5) % W )) "$(( 70 + lum/12 ));$(( 150 + lum/10 ));$(( 150 + lum/14 ))" "▁▁"
    done
    top=$(( H/2 - 3 )); (( top <= AUR_ROWS )) && top=$(( AUR_ROWS + 1 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "225 255 240" "10 50 60" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "170;232;222" "clean build under clear skies"
}

# Sundown over open water: cloud bars lit from beneath, headlands in the haze,
# a sun half under the waterline and its road of light on the swell. A sloop
# crosses in silhouette, with gulls above.
ART_SUNRISE='
H1=P/2+1; hz=int(H1*.45); if (hz<5) hz=5; if (hz>H1-4) hz=H1-4; hp=2*hz; sc=int(W/3)-1
grad(0,hp*.5, 26,22,62, 128,62,116); grad(hp*.5,hp, 128,62,116, 255,170,96)
for (i=0;i<W/3;i++) px(h(i)*W,h(i+.3)*hp*.4,255,236,220,.08+h(i+9)^3*.4)
glow(sc,hp,W*.42,hp*.85,120,70,10,.9)
for (y=2;y<hp;y++) for (x=0;x<W;x++) {
    n=fbm(x/20,y/2.6+6); t=y/hp; if (n<.54) continue
    a=min(.8,(n-.54)*5); e=fbm(x/20,(y+1.4)/2.6+6)<n?1:0
    if (e) px(x,y,mix(150,255,t),mix(70,176,t),mix(112,120,t),a); else px(x,y,mix(62,196,t),mix(40,96,t),mix(88,104,t),a) }
glow(sc,hp-1,17,14,150,110,40,.8); ball(sc,hp-1,8.5,8.5,255,226,140,0,-.7)
for (x=0;x<W;x++) {
    a=hp-1-max(0,sin((x-W*.70)/(W*.3)*3.14))*(x>W*.7)*(3+4*vn(x/5,2)); if (x>W*.7) below(x,a,132,66,96,hp)
    a=hp-.5-max(0,1-x/(W*.17))*(3+4*vn(x/4,9)); if (x<W*.17) below(x,a,98,48,84,hp) }
for (y=hp;y<P;y++) { t=(y-hp)/(P-hp); for (x=0;x<W;x++) {
    q=1.2+t*3.2; n=fbm(x/(3+t*13)+y*.7,y/q)-.5
    k=1+n*(.5+t*.5); g=exp(-((x-sc)/(W*(.10+.10*t)))^2)*(1-t*.75)
    r0=mix(176,18,sqrt(t)); g0=mix(96,24,sqrt(t)); b0=mix(116,58,sqrt(t))
    px(x,y,r0*k+g*120*k,g0*k+g*70*k,b0*k+g*14*k,1) } }
'
SLOOP=("      ▗▌" "     ▗█▌▙" "    ▗██▌█▖" "   ▗███▌█▙" "  ▗████▌██▖")

scene_ok_sunrise() {
    local f=$1 r i x y d k hz top sh len gap span sc=$(( W / 3 )) big=0 g
    hz=$(( H * 45 / 100 )); (( hz < 5 )) && hz=5; (( hz > H-4 )) && hz=$(( H-4 ))
    span=$(( H - 1 - hz )); (( span < 1 )) && span=1
    px_scene sunrise "$ART_SUNRISE"
    top=$(( hz - 11 )); (( top < 2 )) && top=$(( hz - 9 ))
    (( H >= 20 && W >= 60 && top >= 1 )) && big=1
    for (( i=0; i<14; i++ )); do
        y=$(( 1 + (i * 7 + i*i) % (hz / 3 > 1 ? hz / 3 : 1) )); x=$(( 1 + (i * 53 + i*i*17) % W ))
        k=${SIN[$(( (f + i*13) % 60 ))]}
        (( i % 4 )) && g="·" || g="✦"
        px_put "$y" "$x" "$(( 120 + k*130/1000 ));$(( 96 + k*130/1000 ));$(( 130 + k*90/1000 ))" "$g"
    done
    # wave crests: short strokes, longer, brighter and quicker toward us
    for (( i=0; i<46; i++ )); do
        d=$(( 1 + (i * 7 + i / 5) % span )); r=$(( hz + d )); k=$(( d * 1000 / span ))
        x=$(( (i * 41 + i*i*3 + f * (3 + d) / 14) % (W + 6) - 3 ))
        sh=${SIN[$(( (f*2 + i*17) % 60 ))]}
        (( sh < 180 )) && continue
        g="▁▁"; (( k > 350 )) && g="▁▂▁"; (( k > 700 )) && g="▁▂▂▁"
        px_put "$r" "$x" "$(( 176 - k*90/1000 + sh/22 ));$(( 112 - k*36/1000 + sh/22 ));$(( 140 - k*14/1000 + sh/22 ))" "$g"
    done
    # the road of light: broken strokes, widest at the horizon
    for (( r=hz+1; r<=H-1; r++ )); do
        d=$(( r - hz ))
        (( d > 3 && (r * 5 + f / 5) % 4 == 0 )) && continue
        sh=${SIN[$(( (f*3 + r*13) % 60 ))]}
        len=$(( 17 - d * 10 / span - (sh > 750 ? 2 : 0) )); (( len < 4 )) && len=4
        x=$(( sc - len / 2 + (${SIN[$(( (f*2 + r*17) % 60 ))]} - 500) / 230 ))
        gap=$(( 1 + (f / 3 + r * 7) % (len - 2) ))
        k=$(( (1000 - (d-1) * 460 / span) * (700 + sh * 3 / 10) / 1000 ))
        (( d <= 3 )) && g="▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄" || g="▂▂▂▂▂▂▂▂▂▂▂▂▂▂▂▂▂▂"
        px_put "$r" "$x" "255;$(( 110 + k*100/1000 ));$(( 70 + k*64/1000 ))" "${g:0:gap} ${g:0:len-gap-1}"
    done
    for i in 0 1 2 3; do
        x=$(( (f * (3 + i) / 12 + i * 29) % (W + 16) - 8 ))
        y=$(( hz - 4 - (i * 2) % 5 + (${SIN[$(( (f + i*20) % 60 ))]} > 700 ? 1 : 0) )); (( y < 2 )) && y=2
        case $(( (f/4 + i) % 4 )) in 0) g="╲▁╱";; 2) g="╱▔╲";; *) g="─▾─";; esac
        px_put "$y" "$x" "52;28;60" "$g"
    done
    local bx=$(( (f * 3 / 10 + W * 3 / 5) % (W + 30) - 16 )) bt=$(( hz - 4 ))
    for i in 0 1 2 3 4; do
        px_put $(( bt + i )) "$bx" "$(( 74 - i*5 ));$(( 38 - i*3 ));$(( 66 - i*3 ))" "${SLOOP[$i]}"
    done
    px_put $(( hz + 1 )) "$bx" "30;16;36" "▝██████████▛▘"
    px_put $(( hz + 2 )) $(( bx + 1 + f / 5 % 2 )) "44;26;52" "▀▀▔▀▀▀▔▀▀"
    (( (f/4) % 2 )) && g="▁▂▁ ▂" || g="▂▁ ▂▁"
    px_put $(( hz + 1 )) $(( bx - 5 )) "240;206;206" "$g"
    if (( big )); then px_banner "$top" BANNER_OK "255 248 232" "60 24 60" ""
    else px_caption 1 "255;248;232" "✓  ALL GOOD"; NEXT_ROW=2; fi
    px_caption "$NEXT_ROW" "255;226;200" "smooth sailing"
}

# Hot-air balloons over a patchwork valley: striped envelopes with a lit side,
# a burner flame and a basket on its ropes, each climbing on its own cycle.
ART_BALLOONS='
grad(0,P*.8, 74,140,214, 206,230,248); grad(P*.8,P-1, 206,230,248, 236,236,220)
glow(W*.12,P*.12,W*.5,P*.6,90,70,20,.8)
for (y=4;y<P*.8;y++) for (x=0;x<W;x++) { n=fbm(x/19,y/4+11); if (n>.55) px(x,y,255,255,255,min(.75,(n-.55)*3)) }
for (x=0;x<W;x++) {
    below(x,P*.85-fbm(x/21,4)*P*.10,150,180,204,P)
    a=P*.875-sin(x*6.28/W*1.2+.6)*P*.018; below(x,a,120,172,128,P); g0[x]=a }
for (y=int(P*.84);y<P;y++) for (x=0;x<W;x++) if (y>=g0[x]) {
    t=(y-g0[x])/(P*.14); s=3+t*9; u=fl((x-W/2)/(s*2.6)+t*1.5); v=fl(sqrt(t)*5); q=h(u*7+v*31)
    if (q<.25) { r0=226;c0=200;b0=108 } else if (q<.5) { r0=126;c0=178;b0=84 } else if (q<.75) { r0=92;c0=152;b0=76 } else { r0=170;c0=190;b0=96 }
    n=.9+.16*((x+y)%2)*(t>.3)+vn(x/5,y)*.08; e=(x-W/2)/(s*2.6)+t*1.5; if (e-fl(e)<.9/(s*2.6)*1.6) n*=.74
    px(x,y,r0*n,c0*n,b0*n,1) }
for (y=int(P*.86);y<P;y++) { t=(y-P*.86)/(P*.14); c=W*.62+sin(t*5)*W*.09*(1-t*.3)-t*W*.12; w=.5+t*3.5
    for (x=int(c-w);x<=c+w;x++) if (x>=0&&x<W&&y>g0[x]) px(x,y,150,200,232,.95) }
for (i=0;i<W/4;i++) { x=h(i+5)*W; y=P*.89+h(i+8)*P*.1; s=.8+(y-P*.88)/P*9; disc(x+.6,y+s*.7,s*1.2,s*.5,50,90,50,.5); ball(x,y,s,s,66,130,62,-1,-1) }
'
BLN=("  ▄███▄  " "▗███████▖" "█████████" "█████████" "▝███████▘" "  ▜███▛  ")

balloons_one() { # x y r g b r2 g2 b2 flame
    local n r row t o w k c
    for n in 0 1 2 3 4 5; do
        r=$(( $2 + n )); (( r < 1 || r > H-1 )) && continue
        row=${BLN[$n]}
        for t in 0:2:1080:0 2:1:1040:1 3:1:1090:1 4:1:1060:0 5:2:880:1 7:2:740:0; do
            o=${t%%:*}; t=${t#*:}; w=${t%%:*}; t=${t#*:}; k=$(( ${t%:*} - n * 22 ))
            if (( ${t#*:} )); then c="$(( $6*k/1000 > 255 ? 255 : $6*k/1000 ));$(( $7*k/1000 > 255 ? 255 : $7*k/1000 ));$(( $8*k/1000 > 255 ? 255 : $8*k/1000 ))"
            else c="$(( $3*k/1000 > 255 ? 255 : $3*k/1000 ));$(( $4*k/1000 > 255 ? 255 : $4*k/1000 ));$(( $5*k/1000 > 255 ? 255 : $5*k/1000 ))"; fi
            px_put "$r" $(( $1 + o )) "$c" "${row:o:w}"
        done
    done
    r=$(( $2 + 6 ))
    px_put "$r" $(( $1 + 3 )) "96;72;56" "╲ ╱"
    (( $9 )) && px_put "$r" $(( $1 + 4 )) "255;204;84" "▴"
    px_put $(( r + 1 )) $(( $1 + 3 )) "140;94;52" "▐█▌"
}

scene_ok_balloons() {
    local f=$1 i x y cyc top n sway defs="1 3 3 2 9 5 3 14 7 1 20 2"
    px_scene balloons "$ART_BALLOONS"
    set -- $defs
    while [ $# -ge 3 ]; do
        x=$(( (f * $3 / 10 + $2 * 13) % (W + 34) - 17 )); n=0
        while :; do
            eval "top=\${CLOUD$1[$n]:-}"; [ -n "$top" ] || break
            (( $2 + n < H * 3 / 4 )) && px_put $(( $2 + n )) "$x" "$(( 255 - n * 12 ));$(( 255 - n * 8 ));$(( 255 - n * 3 ))" "$top"
            n=$(( n + 1 ))
        done
        shift 3
    done
    cyc=$(( H + 10 ))
    # far ones first: a dot of color with a basket under it
    for i in 0 1 2; do
        y=$(( H * 4 / 5 - (f / (9 + i * 2) + i * 11) % (H * 4 / 5) )); x=$(( W * (38 + i * 13) / 100 + ${SIN[$(( (f + i*20) % 60 ))]} / 400 ))
        case $i in 0) n="226;112;96";; 1) n="238;184;92";; *) n="150;132;212";; esac
        px_put "$y" "$x" "$n" "▟█▙"; px_put $(( y + 1 )) "$x" "$n" "▝█▘"; px_put $(( y + 2 )) $(( x + 1 )) "120;92;76" "▪"
    done
    for i in 0 1 2 3; do
        y=$(( H - 1 - ((f / 4 + i * (cyc / 4 + 1) + 7) % cyc) ))
        sway=$(( (${SIN[$(( (f + i*15) % 60 ))]} - 500) / 240 ))
        case $i in
            0) x=$(( W * 3 / 100 )); set -- 228 58 72 255 236 214 ;;
            1) x=$(( W * 86 / 100 )); set -- 250 170 46 214 74 60 ;;
            2) x=$(( W * 17 / 100 )); set -- 60 158 140 246 226 150 ;;
            *) x=$(( W * 74 / 100 )); set -- 116 88 206 236 170 220 ;;
        esac
        balloons_one $(( x + sway )) "$y" "$@" $(( (f + i * 17) % 40 < 14 && f % 3 ))
    done
    top=$(( H/2 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "255 255 255" "36 84 150" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "24;66;124" "everything is up and away"
}

# After the storm: the cloud bank draws off to the right with the last of its
# rain, and a bow stands over wet fields, its colors running into each other
# and thinning near the ground, a faint second bow outside the first.
ART_RAINBOW='
H1=P/2+1; hz=int(H1*.76); if (hz<4) hz=4; if (hz>H1-3) hz=H1-3; hp=2*hz
grad(0,hp, 70,124,190, 196,226,244)
glow(0,hp*.3,W*.6,hp*.9,70,56,20,.8)
split("236 72 84 252 146 58 250 224 92 96 208 112 72 184 232 84 116 226 158 98 214",q0," ")
cx=(W-1)/2; rx=W*.44; ry=min(hp-3,P*.62); th=max(6,min(13,P*.2)); m=min(rx,ry)
for (y=0;y<hp;y++) for (x=0;x<W;x++) {
    u=(x-cx)/rx; v=(hp-y)/ry; d=sqrt(u*u+v*v); g=v<.35?.55+v*1.3:1
    t=(1-d)*ry/th; if (t<0) { s=(d-1.17)*ry/th; if (s>0&&s<.8) { t=1-s/.8; g*=.2 } else continue }
    if (t>=1) { px(x,y,255,255,250,.10*g); continue }
    k=t*7-.5; k=clamp(k,0,5.99); i=int(k); j=i*3+1; k-=i
    a=min(1,min(t,1-t)*8+.25)*.9*g
    px(x,y,mix(q0[j],q0[j+3],k),mix(q0[j+1],q0[j+4],k),mix(q0[j+2],q0[j+5],k),a) }
for (y=0;y<hp*.42;y++) for (x=0;x<W;x++) {
    n=fbm(x/15+2,y/5)+(x/W-.62)*.75-y/hp*.75+.12; if (n<.42) continue
    a=min(.95,(n-.42)*6); s=fbm(x/15+1.8,y/5-.3)<fbm(x/15+2,y/5)?1:.8
    px(x,y,(148-n*60)*s,(158-n*58)*s,(182-n*54)*s,a) }
for (x=0;x<W;x++) {
    below(x,hp-1-fbm(x/14,8)*P*.09,118,164,170,P)
    a=hp+1-sin(x*6.28/W*1.1+2)*2; for (y=int(a);y<P;y++) { t=(y-a)/(P-a+1)
        n=.84+fbm(x/6,y/2)*.32+(y<a+1.5?.16:0); px(x,y,mix(112,34,t)*n,mix(190,104,t)*n,mix(92,54,t)*n,1) } }
for (i=0;i<4;i++) { x=W*(.13+i*.25); y=hp+(P-hp)*(.4+.4*h(i+3)); w=5+h(i)*6
    disc(x,y+.6,w+1,1.7,30,84,50,.6); disc(x,y,w,1.3,150,196,226,.95); disc(x-w*.3,y,w*.4,.7,226,240,250,.9) }
for (i=0;i<W;i++) { x=h(i+20)*W; y=hp+2+h(i+40)*(P-hp-2); px(x,y,150,214,110,.55); px(x,y-1,170,226,120,.35) }
'

scene_ok_rainbow() {
    local f=$1 i x y top hz g k
    hz=$(( H * 76 / 100 )); (( hz < 4 )) && hz=4; (( hz > H-3 )) && hz=$(( H-3 ))
    px_scene rainbow "$ART_RAINBOW"
    # the tail of the shower, falling with its own slant under the cloud
    for (( i=0; i<30; i++ )); do
        k=$(( i * 7 + i*i )); y=$(( 3 + (k + f + i/5) % (hz > 3 ? hz - 2 : 1) ))
        x=$(( W * 62 / 100 + (i * 41 + i*i*7) % (W * 46 / 100) - (y * 1) / 2 ))
        g=$(( 20 * (i % 3) )); k="╱"
        px_put "$y" "$x" "$(( 206 - g ));$(( 224 - g ));$(( 248 - g/2 ))" "$k"
    done
    for i in 0 1 2; do
        x=$(( (f * 4 / 10 + i * 6 + i*i*2) % (W + 20) - 10 )); y=$(( hz / 3 + i % 2 + 1 ))
        case $(( (f / 4 + i) % 3 )) in 0) k="╲╱";; 1) k="──";; *) k="╱╲";; esac
        px_put "$y" "$x" "48;66;96" "$k"
    done
    # wet grass stirring, and dew catching the light
    for (( i=0; i<26; i++ )); do
        y=$(( hz + 2 + (i * 3 + i/5) % (H - hz - 2 > 0 ? H - hz - 2 : 1) )); (( y > H-1 )) && continue
        x=$(( 2 + (i * 53 + i*i*5) % (W - 2) ))
        if (( i % 2 )); then px_put "$y" $(( x + ${SIN[$(( (f + i*5) % 60 ))]} / 500 )) "168;224;116" "ψ"
        else g=${SIN[$(( (f*3 + i*17) % 60 ))]}
             (( g > 300 )) && { (( g > 850 )) && k="✦" || k="·"; px_put "$y" "$x" "$(( 190 + g*65/1000 ));255;255" "$k"; }
        fi
    done
    top=$(( hz - 9 ))
    if (( H >= 20 && W >= 60 && top >= 1 )); then px_banner "$top" BANNER_OK "255 255 250" "30 72 130" ""
    else px_caption 1 "255;255;250" "✓  ALL GOOD"; NEXT_ROW=2; fi
    px_caption "$NEXT_ROW" "24;62;112" "the storm has passed"
}

# Sunlit water: shafts from the surface, reef walls fading into the blue, and
# a garden of coral on rippled sand. Fish have bodies, fins and eyes, a school
# turns together, kelp leans with the swell.
ART_REEF='
grad(0,P*.5, 40,166,196, 12,98,148); grad(P*.5,P-1, 12,98,148, 8,48,98)
for (y=0;y<P*.8;y++) for (x=0;x<W;x++) { u=(x+y*.55)/W*13; n=vn(u,1)*.7+vn(u*2.3,5)*.3
    if (n>.5) { a=(n-.5)*1.1*(1-y/(P*.8)); i=y*W+x; R[i]+=90*a; G[i]+=130*a; B[i]+=110*a } }
sd=P-7; if (P<24) sd=P-3
for (x=0;x<W;x++) {
    below(x,sd-fbm(x/11,3)*P*.26*(.35+1.1*((x/W-.5)*2)^2),10,84,130,P)
    below(x,sd+1-fbm(x/8+20,9)*P*.18*(.2+1.3*((x/W-.5)*2)^2),8,62,104,P) }
for (x=0;x<W;x++) { a=sd+1.2-sin(x*6.28/W*1.7)*1.2; for (y=int(a);y<P;y++) {
    t=(y-a)/7; n=.80+.2*sin(x*.55+y*1.9+sin(x*.13)*3)*.6+vn(x,y)*.10; if (y<a+1) n+=.14
    px(x,y,mix(214,150,t)*n,mix(200,150,t)*n,mix(158,136,t)*n,1) } }
s=min(1.3,P/60)
for (k=0;k<9;k++) { x=W*(k<5?.04+k*.075:.68+(k-5)*.085); y=sd+1+h(k+2)*2; q=k%4; z=s*(.8+h(k+8)*.6)
    disc(x,y+1,6*z,1.4,90,92,96,.5)
    if (q==0) { ball(x,y-2*z,5*z,3.6*z,226,120,110,-.6,-1); for (i=0;i<14*z;i++) px(x+(h(i+k)-.5)*8*z,y-2*z+(h(i+k+40)-.5)*5*z,150,62,80,.6) }
    if (q==1) for (i=-4;i<=4;i++) { a=i*.27; for (j=0;j<9*z;j++) { u=a*(.5+j/(9*z)*.6); px(x+sin(u)*j,y-cos(u)*j,240,mix(110,170,j/(9*z)),mix(60,150,j/(9*z)),1); if (j>5*z&&(i+4)%2) px(x+sin(u)*j+1,y-cos(u)*j,214,100,96,.8) } }
    if (q==2) for (i=-2;i<=2;i++) { t=(4+h(i+k*5)*5)*z; rect(x+i*2,y-t,x+i*2,y,190,120,214,1); px(x+i*2,y-t,244,200,250,1); px(x+i*2,y-t+1,150,84,180,1) }
    if (q==3) { ball(x-2*z,y-1,4*z,3*z,96,110,124,-1,-1); ball(x+2.5*z,y-.5,3*z,2.2*z,82,96,112,-1,-1); disc(x-2*z,y-3.4*z,2*z,1,96,170,120,.7) } }
'

reef_fish() { # x y dir "body" "dark" "stripe"
    local x=$1 y=$2 e
    (( y < 1 || y + 1 > H-1 )) && return
    if (( $3 > 0 )); then
        px_put "$y" "$x" "$5" "▙"; px_put $(( y+1 )) "$x" "$5" "▛"
        px_put "$y" $(( x+1 )) "$4" "▗▟██▙▖"; px_put $(( y+1 )) $(( x+1 )) "$5" "▝▜██▛▘"
        px_put "$y" $(( x+3 )) "$6" "█"; px_put $(( y+1 )) $(( x+3 )) "$6" "█"; e=$(( x + 5 ))
    else
        px_put "$y" $(( x+6 )) "$5" "▟"; px_put $(( y+1 )) $(( x+6 )) "$5" "▜"
        px_put "$y" "$x" "$4" "▗▟██▙▖"; px_put $(( y+1 )) "$x" "$5" "▝▜██▛▘"
        px_put "$y" $(( x+3 )) "$6" "█"; px_put $(( y+1 )) $(( x+3 )) "$6" "█"; e=$(( x + 1 ))
    fi
    put "$y" "$e" $'\033[38;2;16;24;40m\033[48;2;'"${4}m" "•"
}

scene_ok_reef() {
    local f=$1 i n x y k lum sand=$(( H - 4 )) top g sy
    px_scene reef "$ART_REEF"
    # light breaking up on the surface
    for (( i=0; i<21; i++ )); do
        y=$(( 1 + i % 3 )); n=${SIN[$(( (f*2 + i*13) % 60 ))]}; (( n < 250 )) && continue
        x=$(( (i * 19 + i*i*3 + f * (2 + i % 3) / 4) % (W + 8) - 4 )); k=$(( n / 14 - y * 14 ))
        case $(( i % 3 )) in 0) g="▀▀▀▀";; 1) g="▀▀";; *) g="▀▀▀";; esac
        px_put "$y" "$x" "$(( 130 + k ));$(( 214 + k/2 ));$(( 226 + k/3 ))" "$g"
    done
    for (( i=0; i<24; i++ )); do
        y=$(( H - 3 - (f / 2 + i * 7) % (H - 3 > 1 ? H - 3 : 1) )); (( y < 1 )) && continue
        x=$(( 1 + (i % 6 * 19 + i % 6 * i % 6 * 13 + W/9) % W + (${SIN[$(( (f*2 + i*11) % 60 ))]} - 500) / 240 + i % 3 ))
        lum=$(( 170 + ${SIN[$(( (f + i*9) % 60 ))]} * 60 / 1000 ))
        case $(( i % 4 )) in 0) g="○";; 1) g="∘";; 2) g="•";; *) g="·";; esac
        px_put "$y" "$x" "$lum;240;250" "$g"
    done
    # a school of small fry turning together
    n=$(( (f * 4 / 10) % (W + 40) - 20 )); sy=$(( H * 2 / 3 + (${SIN[$(( f / 2 % 60 ))]} - 500) / 260 ))
    for (( i=0; i<10; i++ )); do
        px_put $(( sy + (i * 3) % 5 - 2 )) $(( n + (i * 7) % 17 + (f / 5 + i) % 2 )) "$(( 170 + i*5 ));226;$(( 230 + i ))" "▸"
    done
    # kelp, rooted in the sand, the tops moving most
    if (( sand > 8 )); then
        for (( i=0; i<8; i++ )); do
            x=$(( i < 4 ? 3 + i * W/13 + i % 2 : W - 4 - (i-4) * W/12 - i % 2 ))
            for (( n=0; n<4 + i * 3 % 4; n++ )); do
                k=$(( (${SIN[$(( (f + i*13 + n*5) % 60 ))]} - 500) * (n + 1) / 900 + 50 ))
                (( (n + i) % 2 )) && g="▐▘" || g="▝▌"
                (( k % 2 )) && g=${g:0:1}
                px_put $(( sand - n )) $(( x + k / 2 - 25 )) "$(( 46 + n*10 ));$(( 122 + n*10 ));$(( 74 + n*3 ))" "$g"
            done
        done
    fi
    y=$(( H / 7 + 2 ))
    reef_fish $(( (f * 3 / 8) % (W + 20) - 10 ))      $(( y + 1 )) 1 "255;164;60" "226;112;40" "255;246;232"
    reef_fish $(( (f * 4 / 8 + W/2) % (W + 20) - 10 )) $(( H/2 + 3 )) 1 "250;222;96" "214;170;60" "60;70;110"
    reef_fish $(( (f * 5 / 8 + 70) % (W + 20) - 10 )) $(( H * 3/4 - 1 )) 1 "110;226;196" "60;170;160" "228;250;240"
    reef_fish $(( W + 8 - (f * 2 / 7 + W/3) % (W + 20) )) $(( H * 3/5 + 1 )) -1 "176;160;250" "128;108;210" "240;226;255"
    reef_fish $(( W + 8 - (f * 3 / 7 + 20) % (W + 20) )) $(( y + 3 )) -1 "96;170;255" "56;116;214" "252;220;90"
    top=$(( H/2 - 5 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "235 255 250" "6 54 88" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "190;240;238" "swimming along nicely"
}

# Curtain call: velvet drapes, a lamp truss, polished boards running back, and
# two spots sweeping through the haze while paper tumbles down.
ART_CONFETTI='
fy=int(P*.80)
grad(0,fy, 26,12,42, 74,30,84)
for (y=0;y<fy;y++) for (x=0;x<W;x++) { n=.86+.2*sin(x*.42+sin(y*.05)*.8); px(x,y,(34+34*y/fy)*n,(14+12*y/fy)*n,(56+34*y/fy)*n,1) }
glow(W/2,fy,W*.55,P*.5,96,40,84,.7)
for (y=fy;y<P;y++) { t=(y-fy)/(P-fy); for (x=0;x<W;x++) {
    u=(x-W/2)/(1+t*1.3)/6+90; n=.82+.3*h(fl(u)); if (u-fl(u)<.09) n*=.6; if (y==fy) n*=1.5
    g=exp(-((x-W/2)/(W*.33))^2)*.7; px(x,y,(92+t*40)*n+g*70,(48+t*20)*n+g*40,(54+t*10)*n+g*50,1) } }
dw=int(W*.12); if (dw<3) dw=3
for (y=0;y<P;y++) for (x=0;x<W;x++) { e=x<W/2?x:W-1-x; t=y/(P*.62); w=dw*(t<1?1.35-.75*t*t:.60+.55*sqrt((t-1)/.62))
    if (e>w+2) continue; if (e>w) { px(x,y,8,4,14,.45); continue }
    s=.55+.45*sin(e/w*17+.6); s=.34+.66*s*s*(1-.25*y/P); px(x,y,206*s,34*s,58*s,1); if (y>P*.60&&y<P*.63) px(x,y,240,190,92,1) }
for (x=0;x<W;x++) { d=3+2.4*(1-(2*((x/W*6)-fl(x/W*6))-1)^2); for (y=0;y<d+1;y++) { s=.5+.5*cos(((x/W*6)-fl(x/W*6)-.5)*5); px(x,y,190*s+24,30*s+6,54*s+10,y<d?1:.6) } px(x,int(d),244,196,98,1) }
'

scene_ok_confetti() {
    local f=$1 i n r x y w k a0 a1 a2 c b top fr fg fb g pulse=${SIN[$(( $1 % 60 ))]} fl=$(( H * 80 / 100 ))
    local -a l0 l1 lc
    px_scene confetti "$ART_CONFETTI"
    # the spots: one tinted span per row, lit from whatever is behind it
    for i in 0 1; do
        k=$(( (${SIN[$(( (f + i*30) % 60 ))]} - 500) ))
        for (( r=4; r<=fl; r++ )); do
            x=$(( (i ? W - W/3 : W/3) + k * (r - 3) / 2100 )); w=$(( 1 + (r - 2) / 5 ))
            eval "b=\${PXC_$r[x-1]}"; a0=${b%%;*}; b=${b#*;}; a1=${b%;*}; a2=${b#*;}
            n=$(( 330 - (r - 4) * 190 / H ))
            if (( i )); then c="$(( a0 + (150-a0)*n/1000 ));$(( a1 + (190-a1)*n/1000 ));$(( a2 + (255-a2)*n/1000 ))"
            else c="$(( a0 + (255-a0)*n/1000 ));$(( a1 + (200-a1)*n/1000 ));$(( a2 + (170-a2)*n/1000 ))"; fi
            put "$r" $(( x - w )) $'\033[48;2;'"${c}m" "${SPACES:0:w*2+1}"
            n=$(( r * 2 + i )); l0[n]=$(( x - w )); l1[n]=$(( x + w )); lc[n]=$c
        done
        x=$(( i ? W - W/3 : W/3 )); r=$(( x + k * (fl - 3) / 2100 )); w=$(( fl / 5 + 2 ))
        printf -v g "%$(( w * 2 + 1 ))s" ""; g=${g// /▄}
        (( fl + 1 < H )) && px_put $(( fl + 1 )) $(( r - w )) "$(( 196 - i*50 ));$(( 132 + i*16 ));$(( 132 + i*80 ))" "$g"
        px_put 3 $(( x - 1 )) "70;66;84" "▟█▙"; px_put 4 "$x" "255;252;232" "▀"
    done
    # streamers hanging from the truss, curling as they turn
    for i in 0 1 2 3; do
        x=$(( i < 2 ? W*17/100 + i*6 : W - W*17/100 - (i-2)*6 ))
        case $i in 0) c="255;120;170";; 1) c="255;206;90";; 2) c="120;220;255";; *) c="170;240;150";; esac
        for (( n=0; n<9 - i % 2 * 2; n++ )); do
            (( n + 3 > H/2 )) && break
            case $(( (n + f/5 + i) % 4 )) in 0) g=" ╲"; ;; 1) g=" ▕";; 2) g=" ╱";; *) g="▏";; esac
            px_put $(( n + 3 )) "$x" "$c" "$g"
        done
    done
    for (( i=0; i<64; i++ )); do
        y=$(( 1 + (f * (2 + i % 3) / 4 + i * 5 + i*i) % (H - 1) ))
        x=$(( 1 + (i * 29 + i*i*11) % W + (${SIN[$(( (f*2 + i*7) % 60 ))]} - 500) / 220 ))
        k=$(( (f/3 + i) % 6 )); n=$(( 1000 - (k % 3) * 170 ))          # edge-on is darker
        case $(( i % 6 )) in
            0) fr=255; fg=90;  fb=120 ;;
            1) fr=255; fg=200; fb=70  ;;
            2) fr=120; fg=225; fb=160 ;;
            3) fr=110; fg=190; fb=255 ;;
            4) fr=210; fg=140; fb=255 ;;
            *) fr=255; fg=250; fb=235 ;;
        esac
        case $k in 0) g="■";; 1) g="▰";; 2) g="▬";; 3) g="◆";; 4) g="▮";; *) g="▪";; esac
        c="$(( fr*n/1000 ));$(( fg*n/1000 ));$(( fb*n/1000 ))"; r=0
        for n in $(( y*2 )) $(( y*2 + 1 )); do
            (( ${l0[n]:-0} > 0 && x >= ${l0[n]:-0} && x <= ${l1[n]:-0} )) && r=$n
        done
        if (( r && x >= 1 && x <= W )); then put "$y" "$x" $'\033[38;2;'"$c"$'m\033[48;2;'"${lc[r]}m" "$g"
        else px_put "$y" "$x" "$c" "$g"; fi
    done
    top=$(( H/2 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "255 $(( 240 + pulse/70 )) 245" "50 14 50" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "255;226;240" "ship it"
}

# A cherry bough over a lake at the end of the day: the limb forks and tapers,
# blossom sits on it in lit clusters, and a snow-capped peak stands across the
# water. Petals come loose and ride the breeze down.
ART_BLOSSOM='
wl=int(P*.80)
grad(0,P*.45, 116,92,146, 198,136,166); grad(P*.45,wl, 198,136,166, 255,212,190)
glow(W*.86,P*.46,W*.4,P*.4,60,50,24,.9); disc(W*.86,P*.44,min(6,P*.09),min(6,P*.09),255,240,214,.9)
for (y=int(P*.35);y<wl;y++) for (x=0;x<W;x++) { n=fbm(x/24,y/2.4); if (n>.56) px(x,y,255,226,220,(n-.56)*2.4) }
pk=W*.20; pt=P*.56                                              # the peak
for (x=0;x<W;x++) { d=x-pk; if (d<0) d=-d; a=pt+(d<3?0:(d-3)^.86*P/W*1.05); a+=vn(x/2,3)*1.2
    for (y=int(a);y<wl;y++) { t=(y-pt)/(wl-pt); s=x<pk?1:.84; sn=t<.26+.10*vn(x/2,8)+.05*(x%3==0)
        if (sn) px(x,y,250*s,238*s,244*s,1); else px(x,y,mix(128,196,t)*s,mix(100,150,t)*s,mix(156,176,t)*s,1) } }
for (x=0;x<W;x++) below(x,wl-1-fbm(x/10,5)*P*.07,136,96,132,wl)
for (y=wl;y<P;y++) for (x=0;x<W;x++) { j=y-wl; m=wl-1-j*2; if (m<0) m=0; i=m*W+int(clamp(x+(vn(x/4,y)-.5)*3,0,W-1)); n=.80+.12*vn(x/7,y*1.3)
    px(x,y,R[i]*n,G[i]*n,B[i]*n+8,1) }
nb=0; L=W*.70                                                   # limb, twigs, bloom
for (i=0;i<=L*2;i++) { t=i/(L*2); x=t*L-1; y=P*.03+t*P*.13+sin(t*7)*P*.030; w=max(1,(1-t)*P*.075)
    for (j=0;j<w;j++) { k=1-j/w*.55; px(x,y+j,112*k,72*k,66*k,1) }
    if (i%int(max(5,W/12))==4) { s=1; if (nb%3==1) s=-1; q=P*(.09+h(nb+3)*.11)*(1.1-t*.5); g=.7+h(nb)*.9
        for (j=0;j<=q;j++) { u=x+j*g; v=y+w*.6+s*j*(.75-.3*j/q); px(u,v,98,62,60,1); if (j<q*.4) px(u,v+1,74,46,50,1)
            if (j>q*.25&&j%3==0) { bx[nb*8+int(j/3)]=u; by[nb*8+int(j/3)]=v; ids[++ni]=nb*8+int(j/3) } }
        nb++ } }
for (k=1;k<=ni;k++) { u=bx[ids[k]]; v=by[ids[k]]
    for (j=0;j<4;j++) { x=u+(h(k*7+j)-.5)*6; y=v+(h(k*9+j+50)-.5)*5; s=1.1+h(k+j*3)*1.3
        ball(x,y,s,s*.95,j%3?250:236,j%3?184:150,j%3?208:184,-.5,-1) }
    for (j=0;j<3;j++) px(u+(h(k*3+j)-.5)*6,v+(h(k*5+j)-.5)*5,255,240,244,.95)
    px(u,v,214,96,136,.8) }
'

scene_ok_blossom() {
    local f=$1 i x y top k g c
    px_scene blossom "$ART_BLOSSOM"
    # light on the lake
    for (( i=0; i<14; i++ )); do
        k=${SIN[$(( (f*2 + i*19) % 60 ))]}; (( k < 400 )) && continue
        px_put $(( H * 80 / 100 + 1 + i % (H / 6 > 0 ? H / 6 : 1) )) $(( W * 86 / 100 - 8 + (i * 11) % 17 )) "255;$(( 214 + k/30 ));$(( 190 + k/25 ))" "▂▂"
    done
    for (( i=0; i<48; i++ )); do
        y=$(( 2 + (f * (2 + i % 3) / 6 + i * 5 + i/4) % (H - 2) ))
        x=$(( 1 + (i * 31 + i*i*7 + f / 2) % W + (${SIN[$(( (f*2 + i*9) % 60 ))]} - 500) / 200 ))
        k=$(( (f/4 + i) % 4 ))
        case $k in 0) g="❀"; c="255;$(( 206 + i % 30 ));226";; 1) g="▖"; c="255;$(( 190 + i % 30 ));214";;
                   2) g="•"; c="246;$(( 164 + i % 30 ));196";; *) g="▝"; c="255;$(( 214 + i % 20 ));230";; esac
        px_put "$y" "$x" "$c" "$g"
    done
    top=$(( H/2 - 3 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "255 252 252" "110 50 96" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "88;34;72" "nothing left to prune"
}

# ----------------------------------------------------- happy scene: ripple ----


# px_loop: a painted animation over a px_scene. awk paints the scene's art
# again, then N frames of ANIM on top, and keeps only the cells each frame
# changes, as ready-to-replay OUT fragments. So fire, falling water and turning
# sails get real blending for the price of appending one string.
#   px_loop NAME frames "$ART" region anim     -> PXL_<NAME>[frame]
# "region" sets AX0 AY0 AX1 AY1 (pixels) and anything the frames share; "anim"
# paints frame K of N with the art helpers, clipped to the region by contract.
px_loop() {
    local raw IFS key="$W:$H"
    eval "[ \"\${PXL_KEY_$1:-}\" = \"\$key\" ]" && return
    raw=$(LC_ALL=C awk -v W="$W" -v P=$(( 2 * (H - 1) )) -v N="$2" -v E=$'\036' \
          -v X=$'\033' -v S=$'\035' "$PX_LIB"'
        function q8(v) { v=int(v/6+.5)*6; return v<0?0:(v>255?255:v) }
        BEGIN { PI=3.14159265; '"$3 $4"'
        AX0=max(0,int(AX0)); AY0=max(0,int(AY0/2)*2); AX1=min(W-1,int(AX1)); AY1=min(P-1,int(AY1/2)*2+1)
        for (y=AY0;y<=AY1;y++) for (x=AX0;x<=AX1;x++) { i=y*W+x; R0[i]=R[i]; G0[i]=G[i]; B0[i]=B[i] }
        for (K=0;K<N;K++) { '"$5"'
            o=""
            for (y=AY0;y<=AY1;y+=2) { n_=0; b_=""
                for (x=AX0;x<=AX1+1;x++) {
                    i=y*W+x; j=i+W
                    d_=0; if (x<=AX1) { d_=R[i]-R0[i]; if (d_<0) d_=-d_; t_=G[i]-G0[i]; d_+=t_<0?-t_:t_
                        t_=R[j]-R0[j]; d_+=t_<0?-t_:t_; t_=G[j]-G0[j]; d_+=t_<0?-t_:t_ }
                    if (d_<4) { if (n_) o=o X "[" y/2+1 ";" x-n_+1 "H" S n_ S b_; n_=0; b_=""; continue }
                    if (!n_) lt_=lb_="-"
                    a_=q8(R[i])";"q8(G[i])";"q8(B[i]); c_=q8(R[j])";"q8(G[j])";"q8(B[j])
                    if (a_==c_) { if (c_!=lb_) b_=b_ E "[48;2;" c_ "m"; b_=b_ " " }
                    else { if (a_!=lt_) b_=b_ E "[38;2;" a_ "m"; if (c_!=lb_) b_=b_ E "[48;2;" c_ "m"
                        b_=b_ "▀"; lt_=a_ }
                    lb_=c_; n_++
                } }
            print "-" o
            for (y=AY0;y<=AY1;y++) for (x=AX0;x<=AX1;x++) { i=y*W+x; R[i]=R0[i]; G[i]=G0[i]; B[i]=B0[i] }
        } }' </dev/null)
    IFS=$'\n'; set -f
    eval "PXL_$1=(\$raw); PXL_KEY_$1=\$key"
    set +f
}

px_loop_put() { # name frame
    local s
    eval "s=\${PXL_$1[$2]:-}"
    OUT+=${s#-}
}

# a flock: birds with a three-beat wing, spread out so they do not line up
px_birds() { # frame count row "r;g;b"
    local i x y g
    for (( i=0; i<$2; i++ )); do
        x=$(( ($1 * 4 / 10 + i * 7 + i * i * 4) % (W + 18) - 9 )); y=$(( $3 + (i * 2) % 3 ))
        case $(( ($1 / 4 + i) % 4 )) in 0) g="╲╱" ;; 2) g="╱╲" ;; *) g="──" ;; esac
        px_put "$y" "$x" "$4" "$g"
    done
}

# A pond from above at dusk: reeds on the bank, the sky lying on the water, and
# rings widening from each drop, blended into the surface as light and shadow.
ART_RIPPLE='
grad(0,P-1, 18,62,84, 20,104,116)
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    n=vn(x/19+3,y/3.2)*.6+vn(x/7,y/1.6+9)*.4; a=(n-.5)*.34
    if (a>0) px(x,y,120,206,206,a); else px(x,y,4,34,56,-a*1.5) }
glow(W*.72,P*.12,W*.5,P*.6,70,50,34,.7)
for (s=0;s<2;s++) {                               # banks, bottom corners
    for (x=0;x<W*.27;x++) { u=s?W-1-x:x
        y=P-(1-x/(W*.27))^1.5*P*.2-vn(x/4,s*9)*2+1
        below(u,y,26,54,40,P); px(u,y,86,128,74,.7) }
    for (i=0;i<W/7;i++) { x=h(i+s*40)*W*.2; u=s?W-1-x:x; l=P*(.12+.2*h(i+7+s*9)); y=P-2-l-(1-x/(W*.27))*P*.1
        line(u,y,u+(h(i+3)-.5)*4,P-1,1,48+h(i)*40,96+h(i)*46,58,1)
        if (h(i+90)>.55) line(u,y,u,y+3,1,122,78,46,1) } }
'
scene_ok_ripple() {
    local f=$1 i x y g top=$(( H/2 - 3 ))
    (( top < 1 )) && top=1
    px_scene ripple "$ART_RIPPLE"
    px_loop RIPPLE 8 "$ART_RIPPLE" 'AX0=0; AX1=W-1; AY0=0; AY1=P-1
        cx_=W/2; cy_=P*.53; gp_=max(11,W/9)' '
        for (j_=0;j_<4;j_++) { rr_=(j_+K/N)*gp_+1; a=(1-rr_/(gp_*4))*.75
            m_=int(rr_*7)
            for (i=0;i<m_;i++) { t=i*2*PI/m_; x=cx_+cos(t)*rr_; y=cy_+sin(t)*rr_*.55
                px(x,y,176,240,240,a*.55); px(cx_+cos(t)*(rr_-1.6),cy_+sin(t)*(rr_-1.6)*.55,2,34,54,a*.22) } }
        np_=split("0.12 0.24 7 0.82 0.30 6 0.20 0.70 6 0.72 0.84 7 0.46 0.90 5",lp_," ")
        for (j_=1;j_<np_;j_+=3) { x0_=lp_[j_]*W; y0_=lp_[j_+1]*P+sin(K*2*PI/N+j_)*.7; z_=lp_[j_+2]
            disc(x0_+1,y0_+1.6,z_,z_*.5,4,36,48,.5)
            for (y=int(y0_-z_*.5);y<=y0_+z_*.5;y++) for (x=int(x0_-z_);x<=x0_+z_;x++) {
                u=(x-x0_)/z_; v=(y-y0_)/(z_*.5); q=u*u+v*v; if (q>1||(u>.1&&v<0&&v>-u*.75)) continue
                g=(q>.72?-22:0)+(((x+y*3)%5)==0?14:0)-v*14; px(x,y,70+g,150+g,82+g*.6,1) }
            if (j_%2) { x=x0_-1; y=y0_-1.6; px(x-1,y,250,170,204,1); px(x+1,y,250,170,204,1); px(x,y-1,255,214,232,1); px(x,y,255,226,130,1); px(x,y+1,236,140,184,1) } }'
    px_loop_put RIPPLE $(( (f / 2) % 8 ))
    # the drip: falls, lands as the next ring opens
    y=$(( f % 24 ))
    (( y < 8 )) && (( top - 7 + y >= 1 )) && px_put $(( top - 7 + y )) $(( W/2 + 1 )) "224;250;255" "╷"
    # koi sliding by under the surface
    for i in 0 1; do
        if (( i )); then x=$(( W + 8 - (f * 2 / 7 + 40) % (W + 16) )); g="▗██▄◂"; else x=$(( (f / 3) % (W + 16) - 8 )); g="▸▄██▖"; fi
        y=$(( H * (i ? 66 : 38) / 100 + ${SIN[$(( (f + i*30) % 60 ))]} / 500 ))
        px_put "$y" "$x" "$(( 226 - i*10 ));$(( 128 + i*70 ));$(( 76 + i*90 ))" "$g"
    done
    # a dragonfly skimming the surface
    x=$(( (f * 4 / 7) % (W + 18) - 9 )); y=$(( 2 + H/6 + ${SIN[$(( (f*3) % 60 ))]} / 400 ))
    if (( (f/2) % 2 )); then px_put "$y" "$x" "206;240;255" "≻━━•"; else px_put "$y" "$x" "160;214;240" "⋊━━•"; fi
    px_banner "$top" BANNER_OK "240 255 255" "6 44 62" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "184;232;236" "still waters"
}

# Paper lanterns leaving a river town: hills, tiled roofs with lit windows, and
# their light lying on the water below.
ART_LANTERNS='
grad(0,P*.55, 10,12,36, 46,30,66); grad(P*.55,P-1, 46,30,66, 112,58,70)
for (i=0;i<W*.5;i++) { x=h(i+1)*W; y=h(i+300)*P*.62; a=.12+h(i+5)*h(i+5)*.5; px(x,y,214,214,255,a*(1-y/P)) }
glow(W*.5,P*.86,W*.62,P*.42,110,54,24,.8)
wl=P-max(4,int(P*.13))
for (x=0;x<W;x++) { a=wl-P*.2-sin(x*6.28/W*1.3+1)*P*.05-vn(x/9,3)*P*.05; below(x,a,52,34,64,wl)
    a=wl-P*.1-vn(x/14,8)*P*.08; below(x,a,38,26,50,wl) }
x=-3; i=0
while (x<W) {                                     # houses, tiled roofs
    w=8+int(h(i)*7); t=P*(.055+h(i+20)*.07); y=wl-t
    rect(x+1,y,x+w-2,wl,26+h(i)*10,20,34,1)
    for (j=0;j<4;j++) { rect(x-1+j*1.3,y-j,x+w-j*1.3,y-j,20+j*7,16+j*5,32+j*7,1) }
    px(x-2,y-1,24,18,36,1); px(x+w+1,y-1,24,18,36,1)
    for (u=x+2;u<x+w-3;u+=3) if (h(u*3+i)>.35) { px(u,y+2,255,196,104,1); px(u+1,y+2,238,160,84,1)
        glow(u,y+2,4,3,90,48,14,.5) }
    x+=w; i++ }
grad(wl,P-1, 46,30,54, 22,18,40)
for (y=wl;y<P;y++) for (x=0;x<W;x++) { n=vn(x/5,y*1.3); if (n>.52) px(x,y,190,104,62,(n-.52)*1.2)
    else px(x,y,10,10,28,(.52-n)*.5) }
rect(0,wl,W-1,wl,74,48,56,1)
'
scene_ok_lanterns() {
    local f=$1 i x y k c hot g top=$(( H/2 - 5 )) cyc=$(( H + 12 )) wl=$(( (2*(H-1)*13/100 < 4 ? 4 : 2*(H-1)*13/100) / 2 ))
    (( top < 1 )) && top=1
    px_scene lanterns "$ART_LANTERNS"
    # reflections breaking up on the river
    for (( i=0; i<22; i++ )); do
        y=$(( H - 1 - i % (wl > 0 ? wl : 1) )); x=$(( 1 + (i * 31 + i*i*5) % W + ${SIN[$(( (f*2 + i*7) % 60 ))]} / 350 ))
        (( ${SIN[$(( (f + i*13) % 60 ))]} > 380 )) && px_put "$y" "$x" "250;$(( 150 + i * 3 ));86" "▁▁"
    done
    # far lanterns: small, dim and slow, for depth
    for (( i=0; i<14; i++ )); do
        y=$(( H - 3 - (f / 9 + i * 11) % (H - 3) )); x=$(( 2 + (i * 41 + i*i*7) % (W - 4) + ${SIN[$(( (f + i*17) % 60 ))]} / 500 ))
        k=$(( ${SIN[$(( (f*3 + i*19) % 60 ))]} / 25 ))
        px_put "$y" "$x" "$(( 206 + k ));$(( 118 + k ));62" "▄"
        (( i % 3 == 0 )) && px_put "$y" "$x" "$(( 216 + k ));$(( 130 + k ));72" "█"
    done
    # near lanterns: paper lit from inside, brightest over the flame
    for i in 0 1 2 3 4 5; do
        y=$(( H - 2 - (f / 5 + i * cyc / 6) % cyc ))
        x=$(( 4 + (i * 43 + i*i*11) % (W - 12) + (${SIN[$(( (f + i*13) % 60 ))]} - 500) / 240 ))
        k=$(( ${SIN[$(( (f*4 + i*19) % 60 ))]} / 40 ))
        case $(( i % 3 )) in 0) c="236;$(( 128 + k ));58"; hot="255;$(( 200 + k ));118" ;;
            1) c="232;$(( 98 + k ));74"; hot="255;$(( 172 + k ));132" ;; *) c="240;$(( 160 + k ));66"; hot="255;$(( 222 + k ));140" ;; esac
        px_put "$y" "$x" "150;78;48" "▗▄▄▄▄▄▖"
        for g in 1 2; do
            px_put $(( y + g )) "$x" "$c" "██"; px_put $(( y + g )) $(( x + 5 )) "$c" "██"
            px_put $(( y + g )) $(( x + 2 )) "$hot" "███"
        done
        px_put $(( y + 3 )) "$x" "$c" "▝█"; px_put $(( y + 3 )) $(( x + 5 )) "$c" "█▘"
        px_put $(( y + 3 )) $(( x + 2 )) "255;$(( 236 + k / 2 ));180" "███"
        px_put $(( y + 4 )) $(( x + 2 )) "120;66;44" "▀▀▀"
    done
    for (( i=0; i<14; i++ )); do
        y=$(( H - 2 - (f / 4 + i * 7) % (H - 2) )); x=$(( 1 + (i * 37 + i*i*13) % W + ${SIN[$(( (f + i*9) % 60 ))]} / 400 ))
        px_put "$y" "$x" "244;$(( 160 + i * 4 ));96" "·"
    done
    px_banner "$top" BANNER_OK "255 244 220" "60 24 20" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "250;212;164" "wishes sent up"
}

# The last light behind a wood, mist lying in the meadow, and fireflies working
# through the tall grass in slow waves.
ART_FIREFLIES='
hz=int(P*.58)
grad(0,hz*.5, 22,24,62, 84,50,96); grad(hz*.5,hz, 84,50,96, 246,146,78)
for (y=int(hz*.25);y<hz;y++) for (x=0;x<W;x++) { n=vn(x/26,y/2.6)*.65+vn(x/9,y/1.5+7)*.35
    if (n>.5) px(x,y,mix(120,255,y/hz),mix(62,170,y/hz),110,(n-.5)*1.5) }
glow(W*.3,hz,W*.46,P*.34,96,56,12,.9)
for (x=0;x<W;x++) { below(x,hz-5-vn(x/13,2)*7,92,58,72,hz+2) }
for (i=0;i<W/3;i++) {                             # pines
    x=h(i+11)*W; s=5+h(i+60)*8; y=hz+2; g=h(i)*8
    for (j=0;j<s;j++) { w=(j%3)*.7+j*.22; rect(x-w,y-s+j,x+w,y-s+j,30+g,30+g,42,1) } }
grad(hz+1,P-1, 44,62,48, 10,24,18)
for (y=hz+1;y<hz+P*.16;y++) for (x=0;x<W;x++) { a=(1-(y-hz)/(P*.16))*(.25+vn(x/16,y/2)*.6); px(x,y,176,130,112,a*.6) }
for (l=0;l<4;l++) for (x=0;x<W;x++) {             # grass, layer on layer
    b=hz+P*(.09+l*.095); t=b-(1.5+l*1.6)*h(x*1.7+l*31)-vn(x/6,l)*2; k=1-l*.2
    for (y=int(t);y<b+P*.12&&y<P;y++) { u=(y-t)/(P*.13); px(x,y,mix(74,16,u)*k,mix(108,38,u)*k,mix(52,24,u)*k,.92) } }
'
scene_ok_fireflies() {
    local f=$1 i x y g ph hz=$(( H * 58 / 100 )) top c
    px_scene fireflies "$ART_FIREFLIES"
    # the nearest stems lean with the breeze as it crosses
    for (( i=0; i<W/3; i++ )); do
        x=$(( 1 + i * 3 + (i * 7) % 3 )); y=$(( H - 1 - (i * 5) % 4 ))
        g=${SIN[$(( (f*2 + 600 - x) % 60 ))]}
        if (( g > 700 )); then c="╱"; elif (( g < 260 )); then c="╲"; else c="│"; fi
        px_put "$y" "$x" "$(( 58 + g / 26 ));$(( 98 + g / 16 ));54" "$c"
        (( i % 4 == 0 )) && px_put $(( y - 1 )) $(( x + (g > 700) - (g < 260) )) "$(( 128 + g / 20 ));$(( 122 + g / 20 ));74" "╿"
    done
    for (( i=0; i<16; i++ )); do
        y=$(( 1 + (i * 3) % (hz / 2 > 1 ? hz / 2 : 1) )); x=$(( 1 + (i * 47 + i*i*7) % W ))
        g=$(( 140 + ${SIN[$(( (f + i*21) % 60 ))]} * 100 / 1000 ))
        px_put "$y" "$x" "$g;$g;$(( g + 14 ))" "·"
    done
    # each one loops on its own path and fades up and down, never just on/off
    for (( i=0; i<34; i++ )); do
        ph=$(( (f * (2 + i % 3) / 4 + i * 9) % 60 ))
        x=$(( (i * 37 + i*i*5) % W + (${SIN[$ph]} - 500) / 60 ))
        y=$(( hz - 3 + (i * 5) % (H - hz + 2) + (${SIN[$(( (ph * 2 + i * 7) % 60 ))]} - 500) / 220 ))
        g=${SIN[$(( (f*2 + i*17) % 60 ))]}
        if (( g > 800 )); then px_put "$y" $(( x - 1 )) "150;170;70" "∙"; px_put "$y" $(( x + 1 )) "150;170;70" "∙"
             px_put "$y" "$x" "248;255;170" "✦"
        elif (( g > 560 )); then px_put "$y" "$x" "226;244;120" "•"
        elif (( g > 330 )); then px_put "$y" "$x" "140;164;76" "·"; fi
    done
    top=$(( hz / 2 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "250 255 226" "50 26 56" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "250;226;178" "quiet evening, everything green"
}

# A raked garden in low sun: furrows run straight and bend into rings round
# each mossy stone; a maple leans in over the corner.
ART_ZEN='
ns=split("0.13 0.80 12 7 0.60 0.84 9 5 0.88 0.60 7 6 0.21 0.89 5 3",st," ")
z=min(1,min(W/100,P/60))
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    d=y; b=1e9
    for (i=1;i<ns;i+=4) { u=(x-st[i]*W)/1.55; v=(y-st[i+1]*P)*1.15; q=sqrt(u*u+v*v)-st[i+2]*z/1.55
        if (q<b) b=q }
    if (b<9) d=b+100
    s=sin(d*PI/2+.8)*11+(vn(x*1.7,y*1.9)-.5)*13; t=y/P; g=(x/W-.5)*12
    i=y*W+x; R[i]=214-26*t+s-g; G[i]=203-28*t+s-g; B[i]=180-28*t+s*.9-g }
for (i=1;i<ns;i+=4) {
    x=st[i]*W; y=st[i+1]*P; a=st[i+2]*z; b=st[i+3]*z
    disc(x+3,y+b*.75,a*1.12,b*.55,112,100,90,.55)
    ball(x,y,a,b,132,128,130,-.7,-1)
    for (j=0;j<a*b*1.4;j++) { u=h(j+i*9)*2-1; v=h(j+i*9+70)*2-1; if (u*u+v*v<.8) { n=h(j+3)>.5?26:-22
        q=y*W; px(x+u*a,y+v*b,150+n,146+n,146+n,.22) } }
    for (j=0;j<a*3.4;j++) { t=h(j+i*5+7)*2-1; px(x+t*a,y+b*(sqrt(1-t*t)*.92-h(j+2)*.5),84+h(j)*40,124+h(j)*36,62,.85) } }
line(W,P*.05,W*.80,P*.17,2,88,62,54,1); line(W*.9,P*.11,W*.86,P*.02,1,88,62,54,1); line(W*.87,P*.13,W*.78,P*.09,1,96,68,58,1)
for (i=0;i<W*1.5;i++) { t=h(i+31); x=W*(.76+.24*t)+h(i+8)*5-2; y=P*(.19-.15*t)+(h(i+90)-.62)*P*.17
    disc(x,y,1.2,1,198+h(i)*44,66+h(i+4)*66,44,.85) }
'
scene_ok_zen() {
    local f=$1 i x y g top=$(( H/2 - 7 ))
    px_scene zen "$ART_ZEN"
    for i in 0 1 2 3 4 5 6; do      # leaves that have already settled
        y=$(( 2 + (i * 5 + H/6) % (H - 3) )); x=$(( 3 + (i * 53 + i*i*7) % (W - 4) ))
        px_put "$y" "$x" "$(( 190 - i*7 ));$(( 82 + i*8 ));48" "❧"
    done
    for (( i=0; i<16; i++ )); do    # grains catching the light
        y=$(( 1 + (i * 7 + i/3) % (H - 2) )); x=$(( 1 + (i * 41 + i*i*11) % W ))
        g=${SIN[$(( (f*2 + i*23) % 60 ))]}
        (( g > 620 )) && px_put "$y" "$x" "255;252;240" "˙"
    done
    # leaves let go of the maple and tumble across on the breeze
    local lg=("❦" "❧" "•" "❧")
    for i in 0 1 2; do
        g=$(( (f / 2 + i * 37) % (W + 12) )); x=$(( W - g + ${SIN[$(( (f*2 + i*20) % 60 ))]} / 180 ))
        y=$(( 3 + g * (H - 5) / (W + 12) + (${SIN[$(( (f*2 + i*25) % 60 ))]} - 500) / 260 ))
        px_put $(( y + 1 )) $(( x + 1 )) "150;138;120" "·"
        px_put "$y" "$x" "$(( 206 - i*12 ));$(( 74 + i*22 ));42" "${lg[$(( (f/3 + i) % 4 ))]}"
    done
    (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "66 74 62" "226 218 198" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "84;84;70" "nothing out of place"
}

# Late sun on a wheat field: a brick mill on the rise with canvas sails that
# really turn, furrows running to the horizon, and gusts crossing the crop.
ART_WHEAT='
hz=int(P*.52); sx=W*.87; sy=hz*.42
grad(0,hz, 84,142,206, 255,222,164)
glow(sx,sy,W*.4,P*.46,110,66,10,.9)
for (y=2;y<hz-4;y++) for (x=0;x<W;x++) { n=vn(x/20+5,y/3)*.6+vn(x/8,y/1.8)*.4; if (n>.54) px(x,y,255,240,214,(n-.54)*2) }
disc(sx,sy,5,5,255,238,170,1); disc(sx,sy,3.4,3.4,255,250,218,1)
for (x=0;x<W;x++) { below(x,hz-4-sin(x*6.28/W*1.6+.6)*2.6-vn(x/9,4)*2,150,164,140,hz+1)
    below(x,hz-1-sin(x*6.28/W*1.1+3.6)*1.8,166,152,84,hz+3) }
for (i=0;i<W/6;i++) { x=h(i+2)*W; disc(x,hz-1-sin(x*6.28/W*1.1+3.6)*1.8-1,1.5+h(i),1.4,92,112,66,.9) }
for (y=hz+1;y<P;y++) { t=(y-hz)/(P-hz); for (x=0;x<W;x++) {
    u=(x-W*.42)/(.22+t*1.5); s=sin(u*.62)*.5+.5; n=vn(x*(1.4-t*.7),y*.8)
    k=(.74+.2*s+.22*n)*(1.06-t*.2); px(x,y,mix(250,206,t)*k,mix(204,138,t)*k,mix(104,48,t)*k,1) } }
mx=int(W*.14); mt=hz*.46; mb=hz+3
disc(mx+7,mb+.5,14,1.8,120,84,34,.5)
for (y=int(mt);y<=mb;y++) { t=(y-mt)/(mb-mt); w=2.6+t*2.4; for (x=int(mx-w+.5);x<=mx+w;x++) {
    k=.72+.34*(x-mx+w)/(2*w)-((y%2)&&((x+int(y/2))%3==0)?.1:0); px(x,y,196*k,146*k,112*k,1) } }
ball(mx,mt,3.6,2.6,126,70,52,.6,-1)
rect(mx-1,mb-4,mx,mb,70,44,34,1); px(mx,mt+6,60,42,40,1); px(mx+1,mt+6,255,214,130,1)
'
scene_ok_wheat() {
    local f=$1 i x y g hz=$(( H * 52 / 100 )) top
    px_scene wheat "$ART_WHEAT"
    px_loop WHEAT 9 "$ART_WHEAT" 'hx_=int(W*.14); hy_=hz*.46; al_=max(5,hz*.4)
        AX0=hx_-al_-3; AX1=hx_+al_+3; AY0=hy_-al_-3; AY1=min(P-1,hy_+al_+3)' '
        for (j=0;j<4;j++) { t=(j+K/N)*PI/2; c=cos(t); s=sin(t)
            for (l=3;l<=al_;l+=.5) for (u=0;u<=2.4;u+=.6) { m=int(l)%3==0?.72:1
                px(hx_+c*l-s*u+.5,hy_+s*l+c*u+.5,250*m,240*m,214*m,.9) }
            line(hx_,hy_,hx_+c*al_,hy_+s*al_,1,104,70,50,1) }
        px(hx_+.5,hy_+.5,60,40,34,1)'
    px_loop_put WHEAT $(( (f / 2) % 9 ))
    px_birds "$f" 4 $(( 2 + hz / 6 )) "70;66;86"
    # ears of wheat: a gust is a bright band running through them
    local span=$(( H - 2 - hz ))
    (( span > 0 )) && for (( i=0; i<56; i++ )); do
        y=$(( hz + 2 + (i * 5 + i / span) % span )); x=$(( 1 + (i * 29 + i*i*3) % W ))
        g=${SIN[$(( (f*2 + 1200 - x*2 - y*3) % 60 ))]}
        px_put "$y" $(( x + g / 700 )) "$(( 214 + g / 26 ));$(( 162 + g / 13 ));$(( 70 + g / 12 ))" "ψ"
        (( i % 5 == 0 )) && px_put "$y" $(( (x + 9) % W + 1 + g / 700 )) "228;$(( 62 + g / 30 ));48" "✿"
    done
    top=$(( hz / 2 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "255 253 244" "92 74 78" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "96;62;40" "the harvest is in"
}

# Old woodland, sun slanting in from the left: trunks fade with distance, the
# shafts light what they cross, ferns and mushrooms on the floor, and a deer.
ART_FOREST='
fy=P-max(5,int(P*.13))
grad(0,fy, 34,74,50, 122,156,92)
glow(W*.3,P*.1,W*.7,P*.95,70,76,24,.8)
for (l=0;l<3;l++) { n=int(W/(7+l*5)); for (i=0;i<n;i++) {
    x=(i+h(i+l*40+2))*W/n; w=.8+l*1.3+h(i+l*9); k=1-l*.33; b=fy-6+l*4
    for (u=int(x-w);u<=x+w;u++) { s=.72+.45*(1-(u-x+w)/(2*w+.01)); 
        for (y=0;y<=b;y++) { v=(l==2)?(vn(u*2.3,y/3)-.5)*.35:0; px(u,y,mix(66,94,k)*(s+v),mix(48,118,k)*(s+v),mix(36,74,k)*(s+v),.95) } }
    if (l==2) for (u=-1;u<=1;u+=2) for (j=1;j<4;j++) px(x+u*(w+j),b-2+j,62,44,32,1)
} }
for (x=0;x<W;x++) { t=fy-1.5-vn(x/8,5)*3; for (y=int(t);y<P;y++) { q=(y-t)/(P-t); n=vn(x/1.6,y*1.2)
    px(x,y,mix(98,40,q)*(.7+n*.6),mix(104,42,q)*(.7+n*.6),mix(48,24,q)*(.7+n*.5),1) } }
for (i=0;i<4;i++) { a=W*(.02+i*.25); w=3+h(i)*4        # shafts
    for (y=0;y<P;y++) { c=a+y*.72; v=w+y*.1; for (x=int(c-v);x<=c+v;x++) if (x>=0&&x<W) {
        d=(x-c)/v; d=(1-d*d)*(1-y/P*.55)*.42; j=y*W+x; R[j]+=150*d; G[j]+=146*d; B[j]+=66*d } } }
for (x=0;x<W;x++) { t=3+vn(x/7,1)*6+vn(x/2.5,3)*3      # canopy
    for (y=0;y<t;y++) { n=h(x*3+y*71); px(x,y,22+n*34,62+n*58,30+n*16,y>t-1.5?.7:1) } }
for (i=0;i<W/7;i++) { x=h(i+70)*W; y=fy-1+h(i+5)*3     # ferns
    for (j=-3;j<=3;j++) line(x,y+1,x+j*1.5,y-3.5+(j<0?-j:j)*.8,1,50+h(i)*46,122+h(i)*50,52,.9) }
dx=int(W*.80); dy=fy-1                                  # deer
if (P>44) { ball(dx,dy-5,4.2,2,168,112,68,-1,-1)
    for (j=-3;j<=3;j+=2) line(dx+j,dy-4,dx+j,dy+.5,1,(j%3)?146:112,(j%3)?94:72,58,1)
    line(dx-3,dy-6,dx-5,dy-10,2,172,116,70,1); rect(dx-7,dy-11,dx-5,dy-10,180,124,76,1); px(dx-6,dy-11,30,20,18,1)
    line(dx-5,dy-12,dx-3,dy-15,1,196,164,118,1); line(dx-4,dy-13,dx-2,dy-13,1,196,164,118,1)
    px(dx+4,dy-6,240,230,210,1); px(dx+1,dy-6,226,190,150,.7); px(dx-1,dy-5,226,190,150,.7) }
for (i=0;i<4;i++) { x=int(W*(.1+i*.23)+h(i+1)*6); y=fy+1+i%2; rect(x-1,y-1,x+1,y-1,206,62,50,1); px(x,y-2,220,84,66,1)
    px(x,y-1,250,232,220,1); px(x,y,236,222,200,1) }
'
scene_ok_forest() {
    local f=$1 i x y g top floor=$(( H - 1 - (2*(H-1)*13/100 < 5 ? 5 : 2*(H-1)*13/100) / 2 ))
    px_scene forest "$ART_FOREST"
    # leaves at the canopy edge stirring
    for (( i=0; i<26; i++ )); do
        x=$(( 1 + (i * 17 + i*i*3) % W )); y=$(( 1 + (i * 3) % 4 )); g=${SIN[$(( (f*2 + i*11) % 60 ))]}
        px_put "$y" $(( x + g / 600 )) "$(( 62 + g / 14 ));$(( 128 + g / 12 ));58" "❧"
    done
    # motes: bright where a shaft crosses them, nearly gone in the shade
    for (( i=0; i<44; i++ )); do
        y=$(( 3 + (f / 6 + i * 5) % (floor > 4 ? floor - 3 : 1) ))
        x=$(( 1 + ((i % 4) * W / 4 + y * 3 / 2 + (i * 7) % 13 - 4 + ${SIN[$(( (f + i*13) % 60 ))]} / 260) % W ))
        g=${SIN[$(( (f + i*19) % 60 ))]}
        px_put "$y" "$x" "255;$(( 224 + g / 34 ));$(( 130 + g / 12 ))" "·"
    done
    # a few leaves coming down, seesawing
    for i in 0 1 2 3; do
        y=$(( 4 + (f / 4 + i * 9) % (floor > 5 ? floor - 4 : 1) ))
        x=$(( W * (12 + i * 24) / 100 + ${SIN[$(( (f*2 + i*17) % 60 ))]} / 130 ))
        g=$(( (f / 4 + i) % 3 )); case $g in 0) g="❧" ;; 1) g="❦" ;; *) g="~" ;; esac
        px_put "$y" "$x" "$(( 226 - i*16 ));$(( 168 - i*14 ));64" "$g"
    done
    # the deer flicks an ear
    (( H > 23 && (f / 6) % 9 < 1 )) && px_put $(( floor - 5 )) $(( W * 80 / 100 - 2 )) "214;160;104" "▘"
    for (( i=0; i<14; i++ )); do
        x=$(( 2 + (i * 41 + i*i*5) % (W - 3) )); g=${SIN[$(( (f*2 + i*7) % 60 ))]}
        px_put $(( floor + 1 + i % 3 )) $(( x + g / 600 )) "$(( 84 + g / 20 ));$(( 160 + g / 18 ));70" "ψ"
    done
    top=$(( floor / 2 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "246 255 230" "20 46 30" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "236;250;206" "quiet in the woods"
}

# Above the weather: one great peak lit from the right, blue shadow down its
# other face, ranges going pale behind, and cloud pouring round its foot.
ART_SUMMIT='
cl=int(P*.62); ay=P>=38?18:cl*.4; ax=int(W*.42); sx=W*.88; sy=cl*.3
grad(0,cl, 18,48,122, 158,196,234)
glow(sx,sy,W*.42,P*.5,96,90,60,.9); disc(sx,sy,3.6,3.6,255,250,226,1)
for (l=0;l<3;l++) for (x=0;x<W;x++) { t=cl-8+l*3.4-(vn(x/(15-l*2)+l*7,l)*13+vn(x/4,l+4)*4)*(1-l*.16)
    k=l*.2; for (y=int(t);y<=cl+4;y++) { q=(y-t)/14; px(x,y,mix(132-k*200,176,q),mix(164-k*200,206,q),mix(206-k*130,236,q),y<t+2.4?.55:1)
        if (y<t+2.6) px(x,y,226,236,250,.55) } }
ht=P*.86-ay
for (y=int(ay);y<P;y++) { t=(y-ay)/ht; w=t*W*.30+vn(y/3,2)*2.4*min(1,t*6); w2=t*W*.36+vn(y/3.4,9)*3*min(1,t*6)
    rdg=ax+(vn(y/4,5)-.5)*9*min(1,t*4)
    for (x=int(ax-w);x<=ax+w2;x++) { n=vn((x-ax)/2.6+y/3,y/2.4+(x<rdg?x/6:-x/6))
        lit=x>rdg; sn=1-t*1.5+(n-.5)*1.5; g=(n-.5)*30
        if (sn>.28) { if (lit) px(x,y,248+g*.2,246+g*.2,244,1); else px(x,y,134+g,164+g,212+g*.5,1) }
        else { if (lit) px(x,y,150+g,128+g,120+g,1); else px(x,y,64+g*.7,72+g*.7,104+g*.7,1) } } }
for (y=cl-3;y<P;y++) { t=(y-cl)/(P-cl); for (x=0;x<W;x++) {        # cloud sea
    n=vn(x/11+y/9,y/3.4)*.6+vn(x/4.5,y/1.9+5)*.4; a=(y<cl+3)?clamp((y-cl+3)/6+n-.62,0,1)*1.3:1
    k=n*1.25-.1; px(x,y,mix(166,255,k)-t*18,mix(182,250,k)-t*16,mix(218,252,k)-t*6,min(1,a)) } }
'
scene_ok_summit() {
    local f=$1 i x y g s cl=$(( H * 62 / 100 )) ax=$(( W * 42 / 100 )) ar top=2 lum
    px_scene summit "$ART_SUMMIT"
    if (( 2*(H-1) >= 38 )); then ar=10; else ar=$(( cl * 4 / 10 + 1 )); fi
    # cloud rolling past, nearer banks faster
    for (( i=0; i<13; i++ )); do
        y=$(( cl + (i * 5) % (H - cl > 0 ? H - cl : 1) ))
        x=$(( (f * (2 + (y - cl) / 2) / 14 + i * 37 + i*i*5) % (W + 20) - 18 ))
        lum=$(( 240 - (i % 3) * 8 )); s=$(( i % 3 ))
        case $s in 0) g="▁▂▄▅▅▄▃▂▁"; ;; 1) g="▂▃▅▆▇▆▅▆▅▄▂▁" ;; *) g="▁▃▄▃▅▆▅▃▂" ;; esac
        px_put "$y" "$x" "$lum;$lum;255" "$g"
    done
    # wisps tearing off the lee of the summit
    for i in 0 1 2 3; do
        x=$(( (f / 2 + i * 6) % 24 )); px_put $(( ar + 1 + i % 3 )) $(( ax + 3 + x )) "$(( 236 - x*3 ));$(( 242 - x*2 ));252" "╌"
    done
    if (( ar > 2 )); then           # the flag, snapping
        px_put $(( ar - 1 )) $(( ax + 1 )) "232;236;244" "│"
        case $(( (f / 2) % 3 )) in 0) g="▀▀▄" ;; 1) g="▀▄▀" ;; *) g="▄▀▀" ;; esac
        px_put $(( ar - 1 )) $(( ax + 2 )) "240;74;70" "$g"
    fi
    # an eagle on the thermals, mostly gliding, now and then a beat
    x=$(( (f * 3 / 8) % (W + 20) - 10 )); y=$(( 9 + ${SIN[$(( f % 60 ))]} / 260 ))
    (( H < 20 )) && y=$(( 2 + ${SIN[$(( f % 60 ))]} / 500 ))
    case $(( (f / 4) % 10 )) in 0) g="╲▂▼▂╱" ;; 1) g="╱‾▼‾╲" ;; *) g="━━▼━━" ;; esac
    px_put "$y" "$x" "46;40;54" "$g"
    (( H < 20 )) && top=1
    px_banner "$top" BANNER_OK "255 255 255" "24 48 104" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "226;238;255" "nothing left to climb"
}

# A river going over a mossy cliff: layered rock with cracks and ledges, trees
# along the top, water that streaks and breaks, a bow in the spray.
ART_WATERFALL='
pl=int(P*.74); lp=P>=38?19:int(pl*.3); fw=max(5,int(W/6)); fx=int(W/2-fw/2+W/14)
grad(0,lp+4, 74,132,166, 196,224,214)
glow(W*.2,0,W*.5,P*.4,70,56,24,.8)
for (x=0;x<W;x++) below(x,lp-2-vn(x/12,3)*6,116,156,140,lp+3)
for (i=0;i<W/2.2;i++) { x=h(i+4)*W; if (x>fx-2&&x<fx+fw+2) continue
    s=2+h(i+33)*2.6; g=h(i)*36; ball(x,lp-s*.4,s,s*.95,48+g,104+g,54,-1,-1) }
for (x=0;x<W;x++) { t=lp+vn(x/5,7)*2.6; e=0; if (x>=fx&&x<fx+fw) t=lp+1
    for (y=int(t);y<=pl;y++) { n=vn(x/5.5,y/1.7+vn(x/14,2)*7)*.55+vn(x/1.9,y/3.6+20)*.45; q=(y-t)/(pl-t)
        d=x-(fx+fw/2); if (d<0) d=-d; wet=clamp(1.5-d/fw,0,1); k=(.58+n*.72)*(1-q*.22)*(1-wet*.34)
        r=116*k; g=112*k; b=98*k; if (n>.6&&q<.8) { r-=24*(1-q); g+=16*(1-q); b-=26*(1-q) }
        if (y<t+1.6) { r=96;g=150;b=66 }
        px(x,y,r,g,b+wet*10,1) } }
for (i=0;i<6;i++) { x=h(i+12)*W; w=W*.05+h(i)*W*.05; y=lp+6+(pl-lp-9)*h(i+21)     # ledges
    if (x+w>fx-3&&x-w<fx+fw+3) continue
    rect(x-w,y,x+w,y,146,146,120,.9); rect(x-w+1,y+1,x+w-1,y+2,30,34,32,.45); for (j=-w;j<w;j++) if (h(j+i*9)>.4) px(x+j,y-1,82,146,66,1) }
grad(pl+1,P-1, 30,116,124, 10,54,76)
for (y=pl+1;y<P;y++) for (x=0;x<W;x++) { n=vn(x/6,y/1.1); d=(x-fx-fw/2)/(W*.3); d=1-(d<0?-d:d); if (n>.5) px(x,y,164,226,220,(n-.5)*(.6+max(0,d))) ; else px(x,y,4,40,52,(.5-n)*.6) }
for (x=0;x<W;x++) px(x,pl+1,14,46,48,.6)
rect(fx-1,lp,fx-1,pl,30,36,34,.6); rect(fx+fw,lp,fx+fw,pl,30,36,34,.6)
rn=split("230 90 90 240 170 90 240 232 120 120 214 140 100 180 236 150 120 220",rc," ")
for (j=0;j<6;j++) for (t=.05;t<1.5;t+=.015) { a=P*.30-j; px(fx+fw-3+cos(t)*a*1.3,pl-sin(t)*a,rc[j*3+1],rc[j*3+2],rc[j*3+3],.07) }
glow(fx+fw/2,pl,fw*1.5,P*.2,130,150,150,.8)
'
scene_ok_waterfall() {
    local f=$1 i x y g p=$(( 2*(H-1) )) pool fw=$(( W/6 < 5 ? 5 : W/6 )) fx top=2
    px_scene waterfall "$ART_WATERFALL"
    px_loop FALLS 8 "$ART_WATERFALL" 'AX0=fx-5; AX1=fx+fw+4; AY0=lp-2; AY1=min(P-1,pl+6)' '
        for (x=fx;x<fx+fw;x++) { c=h(x*3+1)*16; e=(x==fx||x==fx+fw-1)?.72:1
            for (y=lp;y<=pl;y++) { q=(y-lp)/(pl-lp); s=(y+c-K*2+32)%16; s=s<8?s/8:(16-s)/8
                v=h(x*7+int((y+c-K*2+32)%16)*3)*.3; b=.45+s*.42+v; if (y<lp+2) b=1.05; if (q>.82) b+=(q-.82)*2.4
                px(x,y,mix(74,238,b),mix(136,252,b),mix(166,255,b),(.8+.2*b)*e) } }
        for (y=pl-3;y<=min(P-1,pl+6);y++) for (x=fx-5;x<=fx+fw+4;x++) {
            d=(x-fx-fw/2)/(fw/2+5); v=(y-pl)/7; q=1-sqrt(d*d+v*v); if (q<=0) continue
            s=.5+.5*sin(h(x*5+y*31)*6.28+K*2*PI/N); px(x,y,240,252,255,min(1,q*(.35+s*1.1))) }'
    px_loop_put FALLS $(( (f * 2 / 3) % 8 ))
    pool=$(( p * 74 / 100 / 2 + 1 )); fx=$(( W/2 - fw/2 + W/14 ))
    # spray lifting off the plunge, thinning as it rises
    for (( i=0; i<26; i++ )); do
        g=$(( (f / 2 + i * 5) % 8 )); y=$(( pool + 1 - g ))
        x=$(( i % 2 ? fx + fw + 6 + (i * 5 + g) % 7 : fx - 5 - (i * 5 + g) % 7 ))   # either side: the fall is painted
        px_put "$y" "$x" "$(( 244 - g*10 ));$(( 252 - g*6 ));255" "·"
    done
    # ripples running outward across the pool
    for (( i=0; i<20; i++ )); do
        y=$(( pool + 1 + i % (H - pool - 1 > 0 ? H - pool - 1 : 1) )); g=$(( (f / 3 + i * 11) % (W / 2) ))
        x=$(( i % 2 ? fx + fw + 4 + g : fx - 6 - g ))
        px_put "$y" "$x" "$(( 190 - g ));$(( 238 - g / 2 ));232" "▁▁▁"
    done
    for (( i=0; i<14; i++ )); do    # ferns nodding in the draught
        y=$(( 12 + (i * 3 + i/3) % (pool > 13 ? pool - 12 : 1) )); x=$(( 2 + (i * 43 + i*i*7) % (W - 3) ))
        (( x > fx - 4 && x < fx + fw + 4 )) && continue
        px_put "$y" $(( x + ${SIN[$(( (f*2 + i*13) % 60 ))]} / 600 )) "$(( 88 + i*4 ));$(( 166 + i*4 ));82" "ψ"
    done
    (( H > 19 )) && px_birds "$f" 3 3 "52;72;82"
    px_banner "$top" BANNER_OK "255 255 250" "24 66 78" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "10;38;42" "running clear"
}

# The hearth: brickwork warmed by the fire, a stone surround, things on the
# mantel, and the cat asleep where it is warmest. The flames are painted.
ART_HEARTH='
fy=P-max(6,int(P*.17)); fw=max(11,int(W*.22)); fx=int(W/2-fw/2); fb=fy-1; ft=int(fb-max(8,P*.27)); cx=fx+fw/2
for (y=0;y<fy;y++) { c=int(y/3); for (x=0;x<W;x++) {
    u=(x+(c%2)*4); b=int(u/8); n=h(b*13+c*7); k=.74+n*.34+(vn(x*1.3,y*1.7)-.5)*.16
    if (y%3==2||u%8==7) { r=58;g=42;bb=40 } else { r=126*k;g=64*k;bb=52*k; if (y%3==0) { r+=10;g+=7;bb+=6 } }
    k=.5+.24*y/fy; i=y*W+x; R[i]=r*k; G[i]=g*k; B[i]=bb*k } }
glow(cx,fb-3,W*.5,P*.72,96,44,12,1)
rect(fx-6,ft-3,fx+fw+5,fb,96,84,78,1)                     # surround, in blocks
for (y=ft-3;y<=fb;y++) for (x=fx-6;x<fx+fw+6;x++) { c=int((y-ft+3)/4); k=((y-ft+3)%4==3||(x+c*3)%6==5)?-30:h(int((x+c*3)/6)*3+c*11)*26-8
    i=y*W+x; R[i]+=k+16*(y>ft); G[i]+=k; B[i]+=k }
rect(fx,ft+2,fx+fw-1,fb,20,11,12,1); disc(cx-.5,ft+3,fw/2,4,20,11,12,1)
for (y=ft+4;y<=fb;y++) for (x=fx+1;x<fx+fw-1;x++) if (y%3&&(x+int(y/3)*3)%6) px(x,y,64,30,22,.5*(y-ft)/(fb-ft))
mw=int(fw/2+13); my=ft-5
rect(cx-mw,my,cx+mw,my+1,142,94,58,1); rect(cx-mw,my,cx+mw,my,192,138,88,1); rect(cx-mw+2,my+2,cx+mw-2,my+2,74,44,32,1)
x=int(cx-mw+4); rect(x,my-5,x+1,my-1,238,228,204,1); px(x,my-6,255,206,96,1); glow(x,my-7,8,7,120,72,22,.7)
x+=4; rect(x,my-3,x+1,my-1,230,220,198,1); px(x,my-4,255,206,96,1)
disc(cx-.5,my-4,3.6,3.4,110,70,44,1); disc(cx-.5,my-4,2.4,2.3,244,236,214,1); line(cx-1,my-4,cx-1,my-5.5,1,40,30,30,1); px(cx,my-4,40,30,30,1)
x=int(cx+mw-6); rect(x,my-3,x+2,my-1,82,132,166,1); px(x+3,my-2,82,132,166,1); rect(x,my-3,x+2,my-3,122,172,200,1)
x-=6; rect(x,my-2,x+2,my-1,176,96,62,1); for (j=-2;j<=2;j++) line(x+1,my-3,x+1+j*1.3,my-6+(j<0?-j:j)*.8,1,86,146,76,1)
for (y=fy;y<P;y++) for (x=0;x<W;x++) { t=(y-fy)/(P-fy); u=(x-cx)/(1+t*.8); k=.8+vn(u/2.5,y/9)*.3-((int(u+500)%9==0)?.22:0)   # boards
    d=1-sqrt((x-cx)*(x-cx)/(W*W*.12)+t*t*.6); d=d<0?0:d; px(x,y,96*k+90*d,62*k+44*d,46*k+12*d,1) }
rect(fx-8,fy,fx+fw+7,fy,150,132,120,1)
ry=(fy+P)/2+1; rh=(P-fy)/2-.5                             # rug
disc(cx,ry,W*.27,rh,120,34,40,1); disc(cx,ry,W*.25,rh*.8,206,156,92,1); disc(cx,ry,W*.235,rh*.68,146,42,46,1)
line(fx+3,fb-1,fx+fw-4,fb,2,84,50,34,1); line(fx+4,fb,fx+fw-5,fb-2,2,108,66,42,1)
px(fx+3,fb-1,196,140,90,1); px(fx+fw-5,fb-2,196,140,90,1)
kx=cx-1; ky=ry-1                                          # cat, curled
if (P>40) { disc(kx+1,ky+2.6,8,1.3,70,20,26,.6); ball(kx+1,ky,7,3,232,150,78,0,-1)
    for (j=0;j<4;j++) line(kx+j*2,ky-2.6,kx+j*2+.6,ky-1.2,1,190,106,48,.5)
    ball(kx-5.5,ky+.6,2.9,2.2,240,164,90,.2,-1); px(kx-8,ky-2.2,226,142,74,1); px(kx-7,ky-1.4,240,164,90,1); px(kx-4,ky-2.2,226,142,74,1); px(kx-6,ky+1.9,250,220,190,1); px(kx-5,ky+1.9,250,220,190,1); px(kx-7,ky+.9,90,50,34,1); px(kx-5,ky+.9,90,50,34,1) }
'
scene_ok_hearth() {
    local f=$1 i x y g k p=$(( 2*(H-1) )) fy fb ft fw fx top=2
    px_scene hearth "$ART_HEARTH"
    px_loop HEARTH 14 "$ART_HEARTH" 'AX0=fx; AX1=fx+fw-1; AY0=ft+1; AY1=fb' '
        a_=K*2*PI/N; hh_=fb-ft
        for (x=fx+1;x<fx+fw-1;x++) { u=(x-fx)/(fw-1); v=sin(u*PI)
            t=v*(.52+.17*sin(u*17+a_)+.13*sin(u*29-a_*2)+.1*sin(u*47+a_*3+1))
            for (y=ft+2;y<=fb;y++) { q=(fb-y)/hh_; s=q/(t+.001); if (s>1) { px(x,y,150,50,14,.24*(1-q)); continue }
                s+=.12*sin(u*37+q*16-a_*2); s=clamp(s,0,1)
                if (s<.3) px(x,y,255,mix(250,222,s/.3),mix(190,96,s/.3),y>fb-2?.55:1)
                else if (s<.65) px(x,y,255,mix(214,132,(s-.3)/.35),mix(84,34,(s-.3)/.35),1)
                else px(x,y,mix(250,176,(s-.65)/.35),mix(120,44,(s-.65)/.35),26,1.5-s*.9) } }'
    px_loop_put HEARTH $(( (f * 2 / 3) % 14 ))
    fy=$(( p - (p*17/100 < 6 ? 6 : p*17/100) )); fb=$(( fy - 1 ))
    ft=$(( fb - (p*27/100 < 8 ? 8 : p*27/100) )); fw=$(( W*22/100 < 11 ? 11 : W*22/100 )); fx=$(( W/2 - fw/2 ))
    # sparks drawn up the flue
    for (( i=0; i<9; i++ )); do
        k=$(( (f / 2 + i * 4) % 9 )); y=$(( fb / 2 - 1 - k )); (( y <= ft / 2 + 1 || y > ft / 2 + 4 )) && continue
        x=$(( fx + 3 + (i * 7) % (fw - 5) + ${SIN[$(( (f*3 + i*17) % 60 ))]} / 400 ))
        px_put "$y" "$x" "255;$(( 214 - k*14 ));$(( 120 - k*8 ))" "·"
    done
    # firelight playing over the hearthstone and boards
    for (( i=0; i<16; i++ )); do
        g=${SIN[$(( (f*3 + i*23) % 60 ))]}; x=$(( fx + (i * 9 + i*i) % (fw - 1) ))
        (( g > 480 )) && px_put $(( fy / 2 + 1 )) "$x" "$(( 190 + g / 16 ));$(( 130 + g / 20 ));88" "▀▀"
    done
    # the cat: a tail that twitches, a breath, the odd dream
    if (( p > 40 )); then
        y=$(( ((fy + p) / 2) / 2 + 1 )); x=$(( W/2 + 8 ))
        case $(( (f / 6) % 8 )) in 0) g="▂▖" ;; 1) g="▂▘" ;; *) g="▂▂" ;; esac
        px_put "$y" "$x" "222;138;68" "$g"
        k=$(( (f / 5) % 14 ))
        (( k < 5 )) && px_put $(( y - 2 - k / 2 )) $(( W/2 - 9 - k / 2 )) "$(( 236 - k*18 ));$(( 206 - k*18 ));$(( 170 - k*14 ))" "z"
    fi
    # steam off the mug
    k=$(( ft - 5 )); x=$(( W/2 + fw/2 + 9 ))
    for i in 0 1; do
        y=$(( k / 2 - 1 - i )); (( y < 1 )) && continue
        if (( (f / 5 + i) % 2 )); then g="("; else g=")"; fi
        px_put "$y" "$x" "$(( 190 - i*46 ));$(( 160 - i*46 ));$(( 150 - i*46 ))" "$g"
    done
    top=$(( ft / 4 - 4 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "255 246 226" "44 20 16" "✓  ALL GOOD"
    (( H >= 28 || H < 18 || W < 60 )) && px_caption "$NEXT_ROW" "244;206;164" "nothing to do but sit by the fire"
}

# Golden hour on the branch line: hills, patchwork fields, a telegraph line,
# and an engine with two lit coaches crossing on the embankment.
ART_TRAIN='
hz=int(P*.46); ry=P-6; sx=W*.84; sy=hz-12
grad(0,hz*.55, 72,98,166, 206,150,156); grad(hz*.55,hz, 206,150,156, 255,214,142)
glow(sx,sy,W*.45,P*.42,100,62,10,.9)
for (y=2;y<hz-3;y++) for (x=0;x<W;x++) { n=vn(x/22+2,y/2.6)*.62+vn(x/8,y/1.6+3)*.38; if (n>.53) px(x,y,255,mix(196,226,y/hz),mix(176,170,y/hz),(n-.53)*2) }
disc(sx,sy,5.4,5.4,255,226,140,1); disc(sx,sy,3.6,3.6,255,246,206,1)
for (l=0;l<2;l++) for (x=0;x<W;x++) below(x,hz-6+l*3.6-vn(x/(13-l*2),l*5+1)*(8-l*3)-vn(x/4,l+3)*1.8,146-l*30,132-l*4,156-l*40,hz+2)
for (y=hz;y<P;y++) { t=(y-hz)/(P-hz); for (x=0;x<W;x++) {     # fields
    u=(x-W*.5)/(.35+t)+W; c=int(u/21)+int(sqrt(t)*5)*7; k=h(c+3); s=(k>.5)?sin(u*(k>.75?1.6:.9))*.07:0
    n=.9+vn(x/3,y/1.4)*.18+s; px(x,y,mix(166,206,k)*n*(1-t*.2),mix(166,168,k)*n*(1-t*.2),mix(74,86,h(c+8))*n*(1-t*.2),1) } }
for (l=1;l<4;l++) { y=hz+(P-hz)*l*l/25+1; for (x=0;x<W;x++) if (vn(x/6,l*4)>.3) disc(x,y-vn(x/2,l)*l*.6,.8+l*.3,.7+l*.35,74,102,52,.8) }
for (i=0;i<5;i++) { x=h(i+6)*W*.9+4; y=hz+4+h(i+2)*4; ball(x,y-2.5,2.4,2,82,116,56,1,-1); px(x,y,80,56,40,1) }
hx=int(W*.13); y=hz+6; rect(hx,y-3,hx+6,y,222,196,166,1); tri(hx-1.5,y-3,hx+7.5,y-3,hx+3,y-6,164,78,58,1); px(hx+1,y-1,255,226,140,1); px(hx+4,y-1,86,56,44,1)
rect(hx+5,y-7,hx+5,y-4,140,80,64,1)
for (y=ry;y<P;y++) for (x=0;x<W;x++) { n=h(x*3+y*17); k=y==ry?1:(1-(y-ry)*.1); px(x,y,(104+n*46)*k,(90+n*40)*k,(80+n*34)*k,1) }
for (x=0;x<W;x+=4) { rect(x,ry+1,x+1,ry+1,82,56,42,1) }
rect(0,ry,W-1,ry,188,178,174,1)
for (i=0;i<5;i++) { x=int(W*(.06+i*.22)); y=ry-14; rect(x,y,x,ry-1,86,62,50,1); rect(x-2,y+1,x+2,y+1,86,62,50,1)
    if (i<4) for (u=x;u<x+W*.22;u++) { t=(u-x)/(W*.22); px(u,y+4*4*t*(1-t)*.6+.5,70,56,60,.5) } }
'
scene_ok_train() {
    local f=$1 i n g x y tx ty hz=$(( H * 46 / 100 )) rr=$(( H - 4 )) top b
    px_scene train "$ART_TRAIN"
    px_birds "$f" 4 $(( 1 + hz / 6 )) "66;52;76"
    local span=$(( rr - hz - 4 ))
    (( span > 0 )) && for (( i=0; i<30; i++ )); do      # long grass catching the wind
        y=$(( hz + 4 + (i * 5 + i / span) % span )); x=$(( 1 + (i * 29 + i*i*3) % W ))
        g=${SIN[$(( (f*2 + 1200 - x*2) % 60 ))]}
        px_put "$y" $(( x + g / 700 )) "$(( 196 + g / 20 ));$(( 178 + g / 18 ));96" "ψ"
    done
    tx=$(( (f * 3 / 4) % (W + 90) - 62 )); ty=$(( rr - 3 ))
    # smoke: puffs hang where the stack left them, spreading and thinning
    for (( n=11; n>=0; n-- )); do
        x=$(( tx + 56 - n * 5 - (f * 3 / 4) % 5 )); y=$(( ty - 1 - (n + 2) / 3 - (n > 7) ))
        b=$(( 248 - n * 5 )); i="$b;$(( b - 14 - n ));$(( b - 24 - n * 2 ))"
        case $n in 0) px_put "$y" "$x" "$i" "▄▖" ;; 1|2) px_put "$y" $(( x - 1 )) "$i" "▗██▖" ;;
            3|4|5) px_put $(( y - 1 )) $(( x - 1 )) "$i" "▗▄▄▖"; px_put "$y" $(( x - 2 )) "$i" "▝████▘" ;;
            6|7|8) px_put "$y" $(( x - 3 )) "$i" "▝▀██▀▀" ;; *) px_put "$y" $(( x - 3 )) "$i" "▝▀ ▀▘" ;; esac
    done
    # two coaches: roof, lit windows, lining
    local lit=$'\033[38;2;255;226;150m\033[48;2;142;40;44m'
    for i in 0 19; do
        x=$(( tx + i ))
        px_put "$ty" "$x" "74;66;74" "▗▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▖"
        put $(( ty + 1 )) "$x" "$lit" " ▄▄ ▄▄ ▄▄ ▄▄ ▄▄  "
        put $(( ty + 2 )) "$x" $'\033[38;2;226;186;116m\033[48;2;112;30;36m' "▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔"
        px_put $(( ty + 3 )) "$x" "46;40;46" "▀●▀●▀▀▀▀▀▀▀▀▀●▀●▀"
        px_put $(( ty + 2 )) $(( x + 17 )) "46;40;46" "▄▄"
    done
    # tender and engine
    x=$(( tx + 38 ))
    px_put $(( ty + 1 )) "$x" "34;32;38" "▄▆▆▅▄"
    px_put $(( ty + 2 )) "$x" "38;84;66" "█████"
    px_put $(( ty + 3 )) "$x" "40;38;44" "▀●▀●▀"
    x=$(( tx + 44 ))
    px_put "$ty" "$x" "52;50;58" "▄▄▄▄▄"; px_put "$ty" $(( x + 7 )) "226;178;84" "▄"; px_put "$ty" $(( x + 11 )) "40;38;44" "▐█▌"
    px_put $(( ty + 1 )) "$x" "46;100;78" "█"
    put $(( ty + 1 )) $(( x + 1 )) $'\033[38;2;255;206;120m\033[48;2;46;100;78m' "▀▀ "
    px_put $(( ty + 1 )) $(( x + 4 )) "58;122;94" "▄▄▟█▙▄▄██▄▖"
    px_put $(( ty + 2 )) "$x" "38;84;66" "███████████████"
    put $(( ty + 2 )) $(( x + 4 )) $'\033[38;2;226;178;84m\033[48;2;38;84;66m' "▔▔▔▔▔▔▔▔▔▔"
    px_put $(( ty + 2 )) $(( x + 15 )) "255;240;180" "●"
    # wheels: the coupling rod rides round with them
    case $(( (f / 2) % 3 )) in 0) g="▀●━●━●▀▀▀∙▀∙▀" ;; 1) g="▀●▀●▀●━▀▀∙▀∙▀" ;; *) g="━●▀●▀●▀▀▀∙▀∙▀" ;; esac
    px_put $(( ty + 3 )) "$x" "150;52;46" "$g"
    px_put $(( ty + 3 )) $(( x + 13 )) "70;64;70" "▀◣"
    (( (f / 3) % 3 == 0 )) && px_put $(( ty + 3 )) $(( x + 15 )) "250;244;238" "░▒░"
    top=$(( hz / 2 - 5 )); (( top < 1 )) && top=1
    px_banner "$top" BANNER_OK "255 252 242" "82 56 88" "✓  ALL GOOD"
    px_caption "$NEXT_ROW" "255;240;214" "right on schedule"
}

# --------------------------------------------------- happy scene: lanterns ---


# -------------------------------------------------- happy scene: fireflies ---

# Dusk over tall grass: fireflies wander on looping paths, blinking in slow
# waves, over a treeline silhouette with a last band of light behind it.

# --------------------------------------------------------- happy scene: zen ---


# ------------------------------------------------------ happy scene: wheat ----

# Late afternoon over a wheat field: a mill turning on the ridge, the crop
# combed into rows that ripple as the wind crosses them, poppies through it and
# swifts cutting over the top. Four sails only ever land in two positions, so
# the wheel is two glyph sets rather than trigonometry per frame.

# ----------------------------------------------------- happy scene: forest ----

# Deep woodland with sun coming through the canopy: trunks in the middle
# distance, three light shafts leaning across them, motes turning over in the
# beams, and ferns and mushrooms on the floor.

# ----------------------------------------------------- happy scene: summit ----


# --------------------------------------------------- happy scene: waterfall ---

# A cliff waterfall dropping into a plunge pool. The rock face, the lip and the
# side shelves depend only on the window size, so they are rasterized once and
# replayed; the cascade is one glyph tile sliced at a per-row offset, so the
# whole drop costs a dozen writes a frame instead of a test per cell.
FALLS=""; FALLS_KEY=""


# ----------------------------------------------------- happy scene: hearth ----

# Indoors for once: a brick fireplace with the fire settled in, a cat asleep on
# the rug and a mug going cold on the mantel. The brickwork, the opening and
# everything on the shelf are fixed for a window size, so they are rasterized
# once; the flames, the embers and the glow on the bricks are all that move.
HEARTH=""; HEARTH_KEY=""


# ------------------------------------------------------ happy scene: train ----


# ------------------------------------------------- happy scene: lighthouse ---


# ------------------------------------------------------ happy scene: kites ----


# -------------------------------------------------- happy scene: carousel ----

# A carousel turning at a night fair: a cone canopy with its stripes running
# down from the finial and turning round it, a gold rim of chasing bulbs over a
# scalloped valance, a mirrored drum, horses rising and falling on brass poles
# (the far side small and high behind the drum, the near side large and
# bright) and a striped platform skirt, with striped tents and a crowd around.
#
# The stripes, rim, drum mirrors and skirt panels are placed by angle: a column
# maps back to its angle round the ride by asin(x / radius), so they bunch up
# towards the edges and the ride reads as round. They all repeat every 36
# degrees and the ride turns 6 degrees a frame (the horses' speed), so
# CAR_PHASES rasterized phases replay seamlessly. The tents, bunting and ground
# glow are fixed for a window size. Only the horses, bulbs and crowd are drawn
# per frame.
#
# Sprites are drawn with put_runs, so their blanks show what is behind them.
# near side, moving right: ears, head and neck, body and tail, legs mid-gallop
CAR_NEAR=("        ▗▙▖" "▖      ▗█▛▀" "▜▗█████▌▀  " " ▟▘▝▙ ▝▌▝▄ ")
# far side, moving left: the same horse, smaller and mirrored
CAR_FAR=("▗▟▖     " " ▀▙███▌▟" " ▞▞ ▞▝▚ ")
CAR_STRIPES=20                  # stripes round the canopy (18 degrees each)
CAR_HORSES=6


# ---------------------------------------------------- happy scene: village ----


# ----------------------------------------------------- happy scene: desert ----

# A meteor shower over high desert: the milky way leaning across the sky, four
# meteors on staggered cycles, saguaro silhouettes on the dune line and a
# campfire down on the pan throwing a little light around itself.


# Anything drawn over the glass with a glyph that is not a solid block shows its
# background through, and bgtable_sty would hand it the room's warm brown. These
# hold the pane's own colour per row, filled while the frame is rasterized, so
# rain, town lights and reflections sit on night instead of on the wall.
PANE_R=(); PANE_G=(); PANE_B=()


# -------------------------------------------------------------- fail scene ---

# The failing items are shown the same way in every fail variant; only the
# backdrop and banner differ. They sit on a dark card, a rounded box whose
# fill is the scene's own backdrop pulled most of the way to near-black, so
# the text stays readable over rain, lava or glitch bands while the scene
# still tints through. The counts ride in the top border. Reads the caller's
# BG_KIND, so it picks up whichever backdrop the variant installed.
#   title line       ✗ cannot find value `kettle` in this scope
#   location line      ↳ src/main.rs:42:9
#   help line          ➜ help: consider importing …
card_sty() { # fg r g b, row -> STY on the card fill for that row
    bg_at "$4"
    sty "$1" "$2" "$3" $(( BGR * 22 / 100 + 10 )) $(( BGG * 22 / 100 + 7 )) \
        $(( BGB * 22 / 100 + 9 ))
}

fail_details() { # top_row
    local top=$1 head i n=0 line row max cw cx inner kind txt more=0 len tl body
    local -a kinds texts
    head=""
    (( ERRORS > 0 )) && { head="$ERRORS error"; (( ERRORS == 1 )) || head+=s; }
    if (( TEST_FAILS > 0 )); then
        [ -n "$head" ] && head+=" · "
        head+="$TEST_FAILS failing test"; (( TEST_FAILS == 1 )) || head+=s
    fi
    [ -n "$head" ] || head="command failed"

    # rows: top border, items, maybe a "more" line, bottom border
    max=$(( H - top - 3 ))
    (( max > 12 )) && max=12
    (( max < 0 )) && max=0
    (( ${#ITEMS[@]} > max )) && { more=1; max=$(( max - 1 )); }

    # classify and measure first, so the card hugs its longest line
    len=$(( ${#head} + 6 ))
    for (( i=0; i<${#ITEMS[@]} && n<max; i++ )); do
        line=${ITEMS[$i]}
        txt=${line#"${line%%[! ]*}"}             # strip leading blanks
        case "$txt" in
            --\>*)  kind=loc;  txt=${txt#-->}; txt=${txt#"${txt%%[! ]*}"} ;;
            help*)  kind=help ;;
            *)      if [ "$txt" != "$line" ]; then kind=loc; else kind=title; fi ;;
        esac
        kinds[n]=$kind; texts[n]=$txt
        if [ "$kind" = title ]; then tl=$(( ${#txt} + 2 )); else tl=$(( ${#txt} + 4 )); fi
        (( tl > len )) && len=$tl
        n=$(( n + 1 ))
    done
    (( more )) && (( len < 40 )) && len=40
    cw=$(( len + 4 ))                            # │ + pad, pad + │
    (( cw < 44 )) && cw=44
    (( cw > W - 4 )) && cw=$(( W - 4 ))
    (( cw < 12 )) && return 0
    inner=$(( cw - 4 ))
    cx=$(( (W - cw) / 2 + 1 ))

    # every card row is one atomic segment (see put_atom), built with real
    # escapes and converted once per row by split and join
    local bs ts gs ms vis pad
    row=$top
    (( row > H-1 )) && return 0
    card_sty 120 52 60 "$row"; bs=${STY}
    card_sty 255 120 120 "$row"; ts=${STY}
    txt=" ✗ ${head} "
    (( ${#txt} > cw - 4 )) && txt=${txt:0:cw-4}
    card_atom "$row" "$cx" "$cw" \
        "${bs}╭─${ts}"$'\033[1m'"${txt}"$'\033[22m'"${bs}${DASHES:0:cw-3-${#txt}}╮"

    for (( i=0; i<n; i++ )); do
        row=$(( top + 1 + i ))
        (( row > H-2 )) && break
        card_sty 120 52 60 "$row"; bs=${STY}
        kind=${kinds[i]}; txt=${texts[i]}
        case $kind in
            title) (( ${#txt} > inner - 2 )) && txt="${txt:0:inner-3}…"
                   card_sty 255 96 104 "$row"; gs=${STY}
                   card_sty 255 236 236 "$row"; ms=${STY}
                   vis=$(( 4 + ${#txt} ))
                   body="${bs}│ ${gs}✗ ${ms}"$'\033[1m'"${txt}"$'\033[22m' ;;
            loc)   (( ${#txt} > inner - 4 )) && txt="${txt:0:inner-5}…"
                   card_sty 150 110 120 "$row"; gs=${STY}
                   card_sty 214 186 192 "$row"; ms=${STY}
                   vis=$(( 6 + ${#txt} ))
                   body="${bs}│   ${gs}↳ ${ms}${txt}" ;;
            *)     (( ${#txt} > inner - 4 )) && txt="${txt:0:inner-5}…"
                   card_sty 120 210 160 "$row"; gs=${STY}
                   card_sty 176 228 196 "$row"; ms=${STY}
                   vis=$(( 6 + ${#txt} ))
                   body="${bs}│   ${gs}➜ ${ms}${txt}" ;;
        esac
        pad=$(( cw - 1 - vis )); (( pad < 0 )) && pad=0
        card_atom "$row" "$cx" "$cw" "${body}${SPACES:0:pad}${bs}│"
    done
    row=$(( top + 1 + n ))
    if (( more )) && (( row <= H-2 )); then
        card_sty 120 52 60 "$row"; bs=${STY}
        card_sty 190 140 146 "$row"; ms=${STY}
        txt="… $(( ${#ITEMS[@]} - n )) more  (press l for the full output)"
        txt=${txt:0:inner-2}
        pad=$(( cw - 5 - ${#txt} )); (( pad < 0 )) && pad=0
        card_atom "$row" "$cx" "$cw" "${bs}│   ${ms}${txt}${SPACES:0:pad}${bs}│"
        row=$(( row + 1 ))
    fi
    (( row <= H-1 )) && {
        card_sty 120 52 60 "$row"
        card_atom "$row" "$cx" "$cw" "${STY}╰${DASHES:0:cw-2}╯"
    }
    return 0
}

# card_atom row col width text-with-escapes
card_atom() {
    local IFS=$'\033' body=$4
    local -a pc
    set -f; pc=($body); set +f
    IFS=$'\036'
    put_atom "$1" "$2" "$3" "${pc[*]}"
}

# The pulse only ever takes 60 discrete levels, so the whole backdrop for a
# level is built once and replayed from FAILBG afterwards.

# ------------------------------------------------- fail scene: thunderstorm --

# Slate-grey storm sky with slanted rain. Lightning strikes on a fixed cycle:
# two quick flashes that wash the whole backdrop pale, then darkness again.

# ------------------------------------------------- fail scene: signal glitch --

# A broken-transmission look: dark red base, horizontal tear bands that jump
# every few frames, scanlines drifting up, and the banner torn sideways.
GLITCH_JUNK='▓▒░█▚▞╳┼╱╲▘▝▖▗'


# ------------------------------------------------------ fail scene: lava ----

# Cooling crust over molten rock: dark slate up top, rising heat haze, and a
# lava line at the bottom whose surface churns and throws embers.

# ------------------------------------------------ fail scene: matrix rain ---

# Falling columns of glyphs on black, each column on its own speed and phase,
# with a bright leading character and a dimming tail behind it.
MTX_CH='01ABCDEF#$%&*+=<>[]{}/\|!?~^'


# ----------------------------------------------- fail scene: alarm klaxon ---

# A dark hangar under two rotating warning beacons: the light cone sweeps left
# and right, hazard stripes march along the top and bottom, and the whole frame
# washes red on the beat.

# ---------------------------------------------- fail scene: crumbling wall ---


# ------------------------------------------------------ fail scene: vortex ---


# ------------------------------------------------- fail scene: ember storm ---

# Everything already burned: a dark ash sky with wind-blown embers streaking
# sideways, a smouldering ridge, and smoke columns leaning with the gusts.

# ---------------------------------------------------- fail scene: shattered ---


# A pane struck dead center: jagged fractures run to the frame, chords join
# them into shards that each catch the dusk differently, and a few have
# dropped out. Light runs along the seams while loose pieces fall.
SHAT_ANG="0 4 7 12 17 21 26 30 35 39 44 47 52 56"
ART_SHATTER='
ix=W/2; iy=P*.42; ns=split(AN,an," "); sx=W*.62; sy=P*.75
split("0 .20 .36 .58 .86 1.5",rr," ")
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    t=y/P; r=44+52*t; g=20+16*t; b=44+16*t
    u=(x-ix)/sx; w=(y-iy)/sy; d=sqrt(u*u+w*w); a=atan2(w,u)*60/(2*PI); if (a<0) a+=60
    for (s=ns;s>1&&an[s]>a;s--); m=1; for (j=2;j<=5;j++) if (d*(1+.10*sin(s*5+j))>rr[j]) m=j
    q=h(s*7+m*31); k=.62+q*.75+.35*(h(s+m*3)-.5)*(u+w)
    if (q>.86&&m>1) { r=9; g=5; b=12; k=1 }          # a shard gone: the dark outside
    else if (int(x+y*1.2+q*40)%23<3) k*=1.22         # reflection streaks
    R[y*W+x]=r*k; G[y*W+x]=g*k; B[y*W+x]=b*k }
for (s=1;s<=ns;s++) { a=an[s]*2*PI/60; x=ix; y=iy    # radial fractures
    for (j=1;j<=14;j++) { d=j*.115; q=(j<13)?(h(s*9+j)-.5)*.035*j/3:0
        u=ix+cos(a+q)*d*sx; w=iy+sin(a+q)*d*sy
        line(x+1,y+1,u+1,w+1,1,14,6,12,.55); line(x,y,u,w,1,196,206,232,.28+.55*min(1,j/5)-.02*j); x=u; y=w } }
for (j=2;j<=5;j++) for (s=1;s<=ns;s++) {             # chords between them
    if (h(s*3+j*17)<.18) continue
    e=(s<ns)?s+1:1; a=an[s]*2*PI/60; b=an[e]*2*PI/60; d=rr[j]*(1-.10*sin(s*5+j)); q=rr[j]*(1-.10*sin(e*5+j))
    line(ix+cos(a)*d*sx,iy+sin(a)*d*sy,ix+cos(b)*q*sx,iy+sin(b)*q*sy,1,170,182,214,.7) }
glow(ix,iy,W*.16,P*.2,60,60,80,.4)
rect(0,0,W-1,0,66,42,38,1); rect(0,0,1,P-1,66,42,38,1); rect(W-2,0,W-1,P-1,34,20,20,1)
rect(0,P-3,W-1,P-1,74,48,42,1); rect(0,P-3,W-1,P-3,120,82,68,1)
for (i=0;i<W*.24;i++) { x=h(i+3)*W; k=h(i+60); tri(x,P-3-k*3,x+2+k*3,P-2,x-1-k*2,P-2,120+90*k,128+86*k,160+76*k,.75) }
'

scene_fail_shatter() {
    local f=$1 i x y a d lum ch ph ix iy
    fail_frame $(( H/2 - 7 ))
    px_scene shatter "AN=\"$SHAT_ANG\"; $ART_SHATTER"
    ix=$(( W / 2 )); iy=$(( (H - 1) * 42 / 100 + 1 ))
    # glints running out along the fractures
    i=0
    for a in $SHAT_ANG; do
        for d in 0 1 2; do
            ph=$(( (f * 14 + i * 170 - d * 34 + 1600) % 1600 ))
            x=$(( ix + (${SIN[$(( (a + 15) % 60 ))]} - 500) * ph / 500 * W * 62 / 100000 + 1 ))
            y=$(( iy + (${SIN[a]} - 500) * ph / 500 * (H - 1) * 75 / 100000 ))
            (( x < 2 || x >= W || y < 1 || y > H-2 )) && continue
            (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
            case $d in 0) ch="✦"; lum=255 ;; 1) ch="•"; lum=214 ;; *) ch="·"; lum=180 ;; esac
            px_put "$y" "$x" "$lum;$lum;255" "$ch"
        done
        i=$(( i + 1 ))
    done
    # loose pieces: tumbling, speeding up, ringing off the sill
    for (( i=0; i<14; i++ )); do
        ph=$(( (f + i * 9) % 40 )); y=$(( 1 + i % 4 * 2 + ph * ph / 26 ))
        x=$(( 3 + (i * 53 + i*i*7 + (f + i * 9) / 40 * 19) % (W - 5) ))
        (( y > H - 2 )) && { (( ph % 4 == 0 )) && px_put $(( H - 2 )) "$x" "226;234;255" "˙"; continue; }
        (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
        case $(( (f / 2 + i) % 4 )) in 0) ch="◣" ;; 1) ch="◤" ;; 2) ch="◥" ;; *) ch="◢" ;; esac
        lum=$(( 170 + (f + i * 5) % 4 * 26 ))
        px_put "$y" "$x" "$lum;$(( lum + 6 ));$(( lum < 230 ? lum + 24 : 255 ))" "$ch"
    done
    fail_front "255 234 240" "20 6 14"
}

# ---- shared by the painted fail scenes ----
#
# fail_px NAME VARIANT ART: px_scene for a scene that flips between a few
# paintings (lightning, a beacon beat). Each variant is painted once per window
# size, then kept, so a flip is a few array copies instead of another awk.
fail_px() {
    local key="px:$1$2:$W:$H" s="$1_$2" r have
    BG_KIND=4
    [ "$BG_KEY" = "$key" ] && { bgtable_paint; return; }
    eval "have=\${FPK_$s:-}"
    if [ "$have" = "$key" ]; then
        for (( r=1; r<=H-1; r++ )); do
            eval "PXC_$r=(\"\${FPC_${s}_$r[@]}\"); PXG_$r=(\"\${FPG_${s}_$r[@]}\")"
        done
        eval "BGROW_R=(0 \"\${FPR_$s[@]}\"); BGROW_G=(0 \"\${FPN_$s[@]}\"); BGROW_B=(0 \"\${FPB_$s[@]}\")"   # rows count from 1
        PX_ON=1; BG_KEY=$key
        bgtable_paint
        return
    fi
    px_scene "$1$2" "$3"
    (( PX_ON )) || return 0
    for (( r=1; r<=H-1; r++ )); do
        eval "FPC_${s}_$r=(\"\${PXC_$r[@]}\"); FPG_${s}_$r=(\"\${PXG_$r[@]}\")"
    done
    eval "FPR_$s=(\"\${BGROW_R[@]}\"); FPN_$s=(\"\${BGROW_G[@]}\"); FPB_$s=(\"\${BGROW_B[@]}\"); FPK_$s=\$key"
}

# fail_frame TOP: where the banner and the card will land, so sprites nobody
# would see are not drawn. FC_BIG 1 = block banner; card rows FC_T..FC_B,
# columns FC_L..FC_R (a little inside the true card, never outside it).
fail_frame() {
    local line n=0 len=40 l
    FC_TOP=$1; (( FC_TOP < 1 )) && FC_TOP=1
    if (( H >= 16 && W >= 73 )); then FC_BIG=1; FC_T=$(( FC_TOP + 6 ))
    else FC_BIG=0; FC_TOP=2; FC_T=4; fi
    if (( ${#ITEMS[@]} )); then
        for line in "${ITEMS[@]}"; do
            (( n >= 12 )) && break
            l=$(( ${#line} + 2 )); (( l > len )) && len=$l
            n=$(( n + 1 ))
        done
    fi
    (( len > W - 8 )) && len=$(( W - 8 ))
    FC_B=$(( FC_T + n )); (( FC_B > H - 2 )) && FC_B=$(( H - 2 ))
    FC_L=$(( (W - len - 4) / 2 + 2 )); FC_R=$(( FC_L + len ))
}

# fail_front "face r g b" "shadow r g b": the banner, then the error card
fail_front() {
    if (( FC_BIG )); then draw_big "$FC_TOP" BANNER_FAIL $1 $2
    else px_caption "$FC_TOP" "${1// /;}" "✗  BUILD FAILED"; fi
    fail_details "$FC_T"
}

# A chamber of raw tissue lit from within: the wall swells and dims with the
# beat, and each beat sends a surge of light outward along the veins.
ART_PULSE='
v=.10+.45*L; cx=W/2; cy=P*.46
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    u=(x-cx)/(W*.62); w=(y-cy)/(P*.66); d=sqrt(u*u+w*w)
    n=fbm(x/13+3,y/8); m=vn(x/5+n*5,y/4+n*4); m=(m>.5?1-m:m)*2      # folds
    k=clamp(1.12-d,.06,1)*(.45+.75*n)*(.62+.45*m)
    R[y*W+x]=14+236*v*k; G[y*W+x]=6+34*v*k*k; B[y*W+x]=9+40*v*k }
nv=split(VS,q," ")
for (i=1;i<=nv;i++) { split(q[i],e,","); x=e[1]-1; y=e[2]*2-2
    u=x-a; w=y-b; if (i>1&&u*u<16&&w*w<26) {
        line(a,b+1,x,y+1,2,26,4,8,.45); line(a,b,x,y,1,104+110*v,22+18*v,30+22*v,.75) }
    a=x; b=y }
'
PULSE_KEY=""; PULSE_N=0

# veins: fixed wandering paths out from the center, forking once, as cell lists
pulse_veins() {
    local i st x y a c w len n=0 v
    PULSE_ALL=""
    for (( i=0; i<14; i++ )); do
        a=$(( (i * 60 / 14 + i % 3) % 60 )); x=$(( W * 50 )); y=$(( H * 46 )); v=""; len=0
        for (( st=0; st<130; st++ )); do
            x=$(( x + (${SIN[$(( (a + 15) % 60 ))]} - 500) / 4 ))
            y=$(( y + (${SIN[a]} - 500) / 9 ))
            (( st % 4 == 0 )) && a=$(( (a + (i * 5 + st / 4 * 7 + st * st / 48) % 7 - 3 + 60) % 60 ))
            c=$(( x / 100 )); w=$(( y / 100 ))
            (( c < 1 || c > W || w < 1 || w > H-1 )) && break
            (( w >= FC_TOP && w <= FC_B && c >= FC_L - 4 && c <= FC_R + 4 )) && continue
            [ "${v##* }" = "$c,$w" ] || { v+=" $c,$w"; len=$(( len + 1 )); }
        done
        PULSE_ALL+="$v"
        (( len > 5 )) && { eval "PULSE_V$n=(\$v)"; n=$(( n + 1 )); }
    done
    PULSE_N=$n
}

scene_fail_pulse() {
    local f=$1 lvl i j n p e x y hot ch IFS=$' \t\n'
    lvl=${SIN[$(( (f * 5 / 2) % 60 ))]}
    fail_frame $(( H/2 - 7 ))
    [ "$PULSE_KEY" = "$W:$H" ] || { pulse_veins; PULSE_KEY="$W:$H"; }
    fail_px pulse $(( lvl * 3 / 1000 )) "L=$(( lvl * 3 / 1000 )); VS=\"$PULSE_ALL\"; $ART_PULSE"
    # one surge per beat (24 frames), staggered a little from vein to vein
    for (( i=0; i<PULSE_N; i++ )); do
        eval "n=\${#PULSE_V$i[@]}"
        p=$(( ((f + 6 + i % 4) % 24) * (n + 9) / 24 ))
        for (( j=0; j<6; j++ )); do
            (( p - j < 0 || p - j >= n )) && continue
            eval "e=\${PULSE_V$i[p-j]}"; x=${e%,*}; y=${e#*,}
            hot=$(( 8 - j - j / 3 )); ch="▀"; (( j == 0 )) && ch="█"
            px_put "$y" "$x" "$(( 150 + hot * 13 ));$(( 20 + hot * hot * 3 ));$(( 30 + hot * hot * 2 ))" "$ch"
        done
    done
    fail_front "255 $(( 190 + lvl/18 )) $(( 190 + lvl/18 ))" "60 0 0"
}

# A squall over open country: boiling cloud, a farmhouse with one lit window, a
# bent tree, rain in two depths. Two strikes alternate sides, and each lights
# the clouds and the land from where it lands.
ART_STORM='
hz=int(P*.80); bx=(F==1)?W*.10:W*.89; lit=F>0
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    t=y/hz; n=fbm(x/17+y/30,y/5.5+2); e=fbm(x/17+y/30+.25,y/5.5+2.6)
    k=max(.38,.5+.7*n+(n-e)*1.7); k*=1-.2*sin(t*3)
    if (lit) { u=(x-bx)/(W*.5); w=y/P-.1; g=max(0,1-sqrt(u*u+w*w)); k*=1.35+2.6*g*g }
    R[y*W+x]=min(250,(34+20*t)*k); G[y*W+x]=min(250,(37+22*t)*k); B[y*W+x]=min(255,(52+24*t)*k) }
for (x=0;x<W;x++) {
    a=hz-2+sin(x*6.28/W*1.6+1)*2+fbm(x/9,1)*2; q=lit?1.9:1
    below(x,a,22*q,27*q,36*q,P)
    a=hz+3+sin(x*6.28/W*1.1+3.4)*2; for (y=int(a);y<P;y++) { n=fbm(x/6,y/2)*.6+.6
        px(x,y,20*q*n,26*q*n,28*q*n,1) } }
for (i=0;i<9;i++) { x=h(i+2)*W; y=hz+6+h(i)*(P-hz-7); w=4+h(i+5)*8   # puddles
    for (j=-w;j<=w;j++) px(x+j,y,lit?190:62,lit?198:72,lit?220:100,.7*(1-(j*j)/(w*w))) }
# farmhouse, right
s=min(1,P/60); x=int(W*.80); y=hz+5; q=lit?22:0
rect(x,y-6*s,x+11*s,y,16+q,17+q,24+q,1); tri(x-2,y-6*s,x+5.5*s,y-11*s,x+13*s,y-6*s,11+q,12+q,18+q,1)
rect(x+8*s,y-12*s,x+9*s,y-8*s,14+q,14+q,20+q,1)
rect(x+2*s,y-4*s,x+4*s,y-3*s,255,196,96,1); glow(x+3*s,y-3.5*s,9*s,6*s,120,76,20,.8)
# wind-bent tree, left
x=W*.17; y=hz+6; q=lit?14:0
line(x,y,x+1.5*s,y-7*s,2,12+q,12+q,17+q,1); line(x+1.5*s,y-7*s,x+5*s,y-13*s,1.5,12+q,12+q,17+q,1)
for (i=0;i<9;i++) { a=y-(5+i)*s; line(x+(1+i*.45)*s,a,x+(8+i*.9)*s,a-(3+h(i)*4)*s,1,12+q,12+q,17+q,1) }
if (lit) {                                           # the bolt
    x=bx; y=0; e=hz+2; glow(bx,P*.35,W*.10,P*.55,90,90,120,1)
    for (i=0;y<e;i++) { u=x+(h(i*3+F*17)-.5)*11; w=y+3+h(i+F*5)*5; if (w>e) w=e
        line(x,y,u,w,2,206,214,255,.75); line(x,y,u,w,1,255,255,250,1)
        if (i%2==1) { a=u; b=w; d=h(i+F)>.5?1:-1
            for (j=0;j<3;j++) { line(a,b,a+d*(2+h(i+j)*4),b+3,1,196,204,250,.8-j*.2); a+=d*(2+h(i+j)*4); b+=3 } }
        x=u; y=w }
    glow(x,e,14,6,200,200,220,1) }
'

scene_fail_storm() {
    local f=$1 i x y strike v=0 c1="112;126;166" c2="74;84;116"
    fail_frame $(( H/2 - 7 ))
    strike=$(( f % 46 ))        # a flash, a dark gap, the flicker back
    (( strike < 3 || (strike >= 5 && strike < 7) )) && v=$(( 1 + f / 46 % 2 ))
    fail_px storm "$v" "F=$v; $ART_STORM"
    (( v )) && { c1="226;230;244"; c2="170;176;200"; }
    for (( i=0; i<110; i++ )); do
        if (( i % 3 )); then                     # near: long, fast
            y=$(( 1 + (i * 3 + f * 2 + i/7) % (H - 1) ))
            x=$(( 1 + (i * 17 + i*i*3 + W * 9 - (f * 2 + y) % W) % W ))
            (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
            px_put "$y" "$x" "$c1" "╱"
        else                                     # far: short, slow, dim
            y=$(( 1 + (i * 5 + f + i/9) % (H - 1) ))
            x=$(( 1 + (i * 23 + i*i*5 + W * 9 - (f + y) % W) % W ))
            (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
            px_put "$y" "$x" "$c2" "ˏ"
        fi
    done
    for (( i=0; i<14; i++ )); do                 # splashes on the ground
        y=$(( H - 1 - i % (H > 20 ? 4 : 2) )); x=$(( 1 + (i * 37 + (f + i * 3) / 6 * 23) % W ))
        case $(( (f + i * 3) % 6 / 2 )) in
            0) px_put "$y" "$x" "$c1" "." ;;
            1) px_put "$y" $(( x - 1 )) "$c1" "˙˯˙" ;;
        esac
    done
    fail_front "255 236 236" "18 18 28"
}

# A dying broadcast: a test card seen through scanlines and snow. Whole slices
# of the picture slip sideways, junk data runs along the tears, and the banner
# splits into its color channels.
ART_GLITCH='
split("150 58 66 128 74 40 44 84 92 40 92 66 118 36 84 132 26 34 40 44 96",cb," ")
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    j=int(x*7/W)*3; k=.62; if (y>P*.66) { j=18-j; k=.40 } if (y>P*.78) { j=15; k=.12+.55*int(x*9/W)/8 }
    u=(x-W/2)/(P*.62); w=(y-P/2)/(P*.47); d=sqrt(u*u+w*w)
    r=cb[j+1]*k; g=cb[j+2]*k; b=cb[j+3]*k
    if (d<1) { r=46; g=12; b=18; if (x%8==0||y%8==0) { r=84; g=28; b=34 } }
    if (d>.97&&d<1.03) { r=176; g=120; b=122 }
    n=h(x*3.1+y*91.7); r+=(n-.5)*26; g+=(n-.5)*14; b+=(n-.5)*16
    if (h(int(x/3)+y*7.7)>.985) { r=200; g=150; b=150 }
    q=(y%2)?.55:1; q*=1-.35*((x/W-.5)*(x/W-.5)*4)-.3*((y/P-.5)*(y/P-.5)*4)
    R[y*W+x]=r*q; G[y*W+x]=g*q; B[y*W+x]=b*q }
for (i=0;i<5;i++) { y=int(h(i+31)*P); a=int(h(i+4)*W*.6)            # burnt-in tears
    for (x=a;x<a+W*.3;x++) px(x,y,190,30,44,.5) }
'

GLITCH_KEY=""; GLITCH_TEAR=""; GLITCH_HEAD=""

glitch_step() { # step -> GLITCH_TEAR GLITCH_HEAD, for scene_fail_glitch
    local band=$(( $1 % 16 )) i x y d n row tok off t shift save=$OUT
    OUT=""
    # slices of the picture itself, slipped sideways (clear of banner and card)
    for (( i=0; i<6; i++ )); do
        y=$(( 1 + (i * 11 + band * 5) % (H - 1) )); (( y >= FC_TOP - 1 && y <= FC_B )) && continue
        d=$(( 3 + (i * 7 + band * 3) % 11 )); n=$(( W - d ))
        if (( (i + band) % 2 )); then px_cells "$y" 1 "$n"; x=$(( d + 1 ))
        else px_cells "$y" $(( d + 1 )) "$n"; x=1; fi
        card_atom "$y" "$x" "$n" "$PX_GAP"
    done
    GLITCH_TEAR=$OUT; OUT=""
    if (( FC_BIG )); then
        # cyan and red channels slide apart behind the white one, and now and
        # then a row of the lettering jumps with the tear
        shift=$(( $1 % 8 == 1 ))
        center "$BANNER_FAIL_W"; x=$COL
        for (( i=0; i<5; i++ )); do
            row=$(( FC_TOP + i )); (( row > H-2 )) && break
            d=0; (( (band + i * 3) % 8 == 0 )) && d=$(( band % 2 ? 1 : -1 ))
            for tok in ${BANNER_FAIL_RUN[$i]}; do
                off=$(( x + d + ${tok%%:*} )); t=${tok#*:}   # only a cell of each ghost shows
                (( shift )) && px_put "$row" $(( off - 1 )) "22;84;98" "${t:0:1}"
                px_put "$row" $(( off + ${#t} )) "132;14;32" "${t:${#t}-1}"
            done
            for tok in ${BANNER_FAIL_RUN[$i]}; do
                px_put "$row" $(( x + d + ${tok%%:*} )) "255;$(( 236 - i * 9 ));$(( 236 - i * 9 ))" "${tok#*:}"
            done
        done
    else
        px_caption "$FC_TOP" "255;220;220" "✗  BUILD FAILED"
    fi
    GLITCH_HEAD=$OUT; OUT=$save
    GLITCH_KEY="$1:$BG_KEY"
}

scene_fail_glitch() {
    local f=$1 band i j x y s n c
    fail_frame $(( H/2 - 7 ))
    band=$(( (f / 3) % 16 ))
    px_scene glitch "$ART_GLITCH"
    # the tears and the lettering only change every 3rd frame: build, then replay
    [ "$GLITCH_KEY" = "$(( f / 3 )):$BG_KEY" ] || glitch_step "$(( f / 3 ))"
    OUT+=$GLITCH_TEAR
    # the hum bar rolling down the tube
    y=$(( 1 + f / 2 % (H + 6) ))
    (( y < H )) && put "$y" 1 $'\033[38;2;128;26;36m\033[48;2;86;16;24m' "${SPACES// /▀}"
    for (( i=0; i<9; i++ )); do                  # junk data
        y=$(( 1 + (i * 7 + band * 3) % (H - 1) )); (( y >= FC_T && y <= FC_B )) && continue
        s=""; n=$(( 5 + (i * 5) % 15 ))
        for (( j=0; j<n; j++ )); do x=$(( (i*3 + j*5 + f) % 14 )); s+=${GLITCH_JUNK:x:1}; done
        case $(( i % 3 )) in 0) c="90;200;214" ;; 1) c="236;64;80" ;; *) c="232;190;190" ;; esac
        px_put "$y" $(( (i * 13 + f) % W + 1 )) "$c" "$s"
    done
    OUT+=$GLITCH_HEAD
    fail_details "$FC_T"
}

# Inside the caldera: two vents pour into a lake of plated crust that lights
# the basalt from below. The falls run, the plates seethe, embers climb.
ART_LAVA='
lv=2*LV-2
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    t=y/lv; n=fbm(x/15+7,y/6); k=.55+.8*n
    R[y*W+x]=(20+74*t*t)*k; G[y*W+x]=(13+20*t*t)*k; B[y*W+x]=(20+8*t)*k }
glow(W*.5,lv,W*.75,P*.5,120,38,4,.7)
for (s=0;s<2;s++) for (i=0;i<W*.26;i++) {            # cone flanks, both sides
    x=s?W-1-i:i; e=i/(W*.26); a=P*.10+e*e*.4*P+e*P*.42+fbm(i/5+s*9,2)*5; tp[x]=a
    for (y=int(a);y<lv;y++) { n=fbm(x/4+s*5,y/3); t=(y-a)/(lv-a+1)
        k=.5+n*.8; if (y<a+1.5) k+=.5
        px(x,y,(48+86*t*t)*k,(32+22*t*t)*k,(38+2*t)*k,1) } }
for (s=0;s<2;s++) {                                  # molten channels
    c=s?W-FX:FX-1; for (y=int(tp[c]);y<=lv;y++) { t=(y-tp[c])/(lv-tp[c]+1); w=.5+t*t*2.6
        x=c+sin(y*.33+s*2)*(1-t)*1.4; glow(x,y,10,3,50,14,0,.5)
        for (j=-2-int(w);j<=2+int(w);j++) { k=w+.5-(j<0?-j:j); if (k>0) px(x+j,y,255,110+60*min(1,k/2),26,min(1,k)) } }
    glow(c,tp[c],12,8,170,70,10,.9) }
for (y=lv;y<P;y++) for (x=0;x<W;x++) {               # plated crust on the lake
    t=(y-lv)/(P-lv); z=1.6+t*3.2
    n=vn(x/(3.4*z)+20,y/(1.1*z)); m=vn(x/(3.4*z)+60,y/(1.1*z)+9); d=(n-m)*4; if (d<0) d=-d
    e=clamp(1-d,0,1); e=e*e
    px(x,y,mix(74,255,e)+20*t,mix(20,186,e*e)+10*t,mix(14,54,e*e),1) }
for (x=0;x<W;x++) { px(x,lv,255,214,120,.8); px(x,lv+1,255,150,50,.5) }
'

scene_fail_lava() {
    local f=$1 i x y g lv fx n ph
    lv=$(( H - H/4 )); (( lv < 3 )) && lv=3; (( lv > H-2 )) && lv=$(( H-2 ))
    fx=$(( W * 9 / 100 + 1 ))
    fail_frame $(( lv / 2 - 3 ))
    px_scene lava "LV=$lv; FX=$fx; $ART_LAVA"
    # the falls: bright clots running down the channels
    for (( i=0; i<6; i++ )); do
        for x in $fx $(( W - fx + 1 )); do
            n=$(( H * 34 / 100 )); y=$(( n + (f + i * 5 + x % 3) % (lv > n + 1 ? lv - n : 2) ))
            (( y >= 1 && y < lv )) && px_put "$y" "$x" "255;$(( 206 + i * 8 ));$(( 90 + i * 16 ))" "▄"
        done
    done
    # light sliding along the lake in slow swells
    for (( i=0; i<24; i++ )); do
        y=$(( lv + i % (H - lv > 0 ? H - lv : 1) )); n=$(( 2 + (y - lv) + i % 3 ))
        x=$(( 1 + (i * 31 + i*i*3 + f * (1 + (y - lv) / 2) / 3) % (W + 8) - 6 ))
        g=${SIN[$(( (f * 2 + i * 13) % 60 ))]}
        (( g > 380 )) && px_put "$y" "$x" "255;$(( 120 + g / 9 ));$(( 30 + g / 11 ))" "${DASHES:0:n}"
    done
    # bubbles that swell on the surface and spit
    for (( i=0; i<5; i++ )); do
        ph=$(( (f / 2 + i * 7) % 18 )); x=$(( 6 + (i * 29 + (f / 2 + i * 7) / 18 * 17) % (W - 12) ))
        case $ph in
            0|1) px_put "$lv" "$x" "255;190;80" "▂▃▂" ;;
            2|3) px_put $(( lv - 1 )) "$x" "255;170;60" "▗▄▖" ;;
            4|5|6) px_put $(( lv - ph + 2 )) $(( x - ph + 3 )) "255;210;110" "•"
                   px_put $(( lv - ph + 2 )) $(( x + ph - 1 )) "255;210;110" "•" ;;
        esac
    done
    for (( i=0; i<30; i++ )); do                 # embers, cooling as they climb
        y=$(( lv - 1 - (f / 2 + i * 5) % (lv > 2 ? lv - 2 : 1) )); (( y < 1 )) && continue
        x=$(( 1 + (i * 37 + i*i*11 + f / 5 * (1 + i%2) + ${SIN[$(( (f + i * 9) % 60 ))]} / 400) % W ))
        (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
        g=$(( 50 + y * 160 / lv ))
        case $(( i % 3 )) in 0) n="•";; 1) n="▪";; *) n="·";; esac
        px_put "$y" "$x" "$(( 150 + y * 105 / lv ));$g;$(( g / 4 ))" "$n"
    done
    fail_front "255 $(( 186 + ${SIN[$(( (f*2) % 60 ))]} / 16 )) 130" "50 8 0"
}

# Code rain over a city of server blocks. The failing build shows as columns
# gone red, and the wet street below throws the light back.
ART_MATRIX='
hz=int(P*.86); grad(0,P-1,2,7,5,5,24,14)
glow(W*.5,hz,W*.7,P*.45,6,64,30,.8)
for (k=0;k<2;k++) for (x=0;x<W;) {
    w=int(5+h(x+k*40)*9); t=int(P*(.60+.10*k)+h(x*3+k)*P*.17); e=(x-W/2)/(W/2); t-=e*e*P*.16
    for (i=x;i<x+w-k;i++) { below(i,t,k?3:5,k?10:22,k?7:14,hz); if (i==x) for (y=int(t);y<hz;y++) px(i,y,10,58,34,.6) }
    for (y=int(t)+2;y<hz-1;y+=2) for (i=x+2;i<x+w-2;i+=2)
        if (h(i*5+y*31+k)>.72) { q=h(i+y); if (q>.93) px(i,y,170,40,44,.8); else px(i,y,30+30*k,120+60*k,70,.35+.4*k) }
    x+=w }
for (y=hz;y<P;y++) for (x=0;x<W;x++) {               # wet street
    n=vn(x/2.2,y/1.2); i=(2*hz-y)*W+x; if (i<0) i=0
    px(x,y,4+R[i]*.5*n,16+G[i]*.6*n+14*n,9+B[i]*.5*n,1) }
'

scene_fail_matrix() {
    local f=$1 x y col head n g ci red c
    fail_frame $(( H/2 - 7 ))
    px_scene matrix "$ART_MATRIX"
    for (( x=2; x<=W; x+=3 )); do
        col=$(( x / 3 ))
        head=$(( (f * (2 + col % 4) / 3 + col * 7) % (H + 10) ))
        red=$(( col % 7 == 3 ))
        for n in 0 1 2 3 4 5 6 7; do
            y=$(( head - n ))
            (( y < 1 || y > H-1 )) && continue
            (( x >= FC_L && x <= FC_R && y >= FC_T && y <= FC_B )) && continue
            ci=$(( (col * 13 + y * 7 + f / (2 + n)) % 27 ))
            g=$(( 240 - n * 27 ))
            if (( n == 0 )); then c="222;255;230"; (( red )) && c="255;226;220"
            elif (( red )); then c="$g;$(( g / 5 ));$(( g / 4 ))"
            else c="$(( g / 5 ));$g;$(( g / 3 ))"; fi
            px_put "$y" "$x" "$c" "${MTX_CH:ci:1}"
        done
        # where a stream meets the street
        (( head == H || head == H + 1 )) && px_put $(( H - 1 )) $(( x - 1 )) "120;230;160" "‿‿‿"
    done
    fail_front "255 124 124" "0 30 14"
}

# A sealed hangar on lockdown: ribbed blast door, gantries, a polished floor.
# Two beacons swing their beams across it, every beat floods the steel red.
ART_ALARM='
fy=int(P*.80); v=1+L*.75
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    e=(x-W/2)/(W/2); e=e<0?-e:e
    if (y<fy) { k=.55+.45*((x%6)<1?0:((x%6)<3?1:.75)); if (y%16==0) k*=.5; else if (y%16==1) k*=1.3
        k*=.75+.35*fbm(x/11,y/5); r=34*k; g=17*k; b=21*k }
    else { t=(y-fy)/(P-fy); k=.7+.5*t+.3*(fbm(x/20,y/1.5)-.5)
        u=(x-W/2)/(1+t*1.6); if (int(u/9+100)*9-int((u-1)/9+100)*9>0) k*=.6; r=44*k; g=22*k; b=26*k }
    k=1-.35*e*e; R[y*W+x]=min(255,r*v*k+L*22); G[y*W+x]=(g*k+L*3); B[y*W+x]=(b*k+L*4) }
for (s=0;s<2;s++) {                                  # steel columns with rivets
    a=s?W-9:3; for (x=a;x<a+6;x++) { k=(x==a||x==a+5)?1.35:((x==a+1||x==a+4)?.5:.85)
        for (y=0;y<fy+4;y++) px(x,y,58*k*v,32*k,36*k,1) }
    for (y=5;y<fy;y+=6) { px(a+2,y,120*v,80,80,1); px(a+3,y+1,20,8,10,1) }
    rect(a-2,fy+2,a+7,fy+5,50*v,28,32,1); rect(a-2,fy+2,a+7,fy+2,96*v,56,58,1) }
a=W*.27; b=W*.73                                     # blast door
rect(a,P*.12,b,P*.12,110*v,60,62,.8); for (y=int(P*.12)+1;y<fy;y++) { px(a,y,100*v,56,58,.8); px(b,y,16,6,9,1); px(W/2,y,10,4,6,1); px(W/2+1,y,84*v,46,48,.7) }
for (y=int(P*.2);y<fy;y+=8) rect(a+1,y,b-1,y,14,6,8,.6)
for (x=int(a);x<=b;x++) for (y=fy-3;y<fy;y++) { if (int((x+y)/4)%2) px(x,y,190,140,30,.75); else px(x,y,16,12,10,1) }
for (s=0;s<2;s++) { x=int(s?W-W/4:W/4)-1             # beacon housings
    rect(x-3,2,x+3,3,86,60,60,1); rect(x-3,2,x+3,2,140,104,100,1); glow(x,5,10,7,150,30,10,.6)
    glow(x,fy+5,16,5,70,8,6,.8) }
'

ALARM_KEY=""; ALARM_SKIRT=(); ALARM_CORE=()

scene_fail_alarm() {
    local f=$1 r i x beat q sw bx half lx rx k off
    fail_frame $(( H/2 - 7 )); (( FC_BIG )) || { FC_TOP=3; FC_T=5; }
    beat=$(( f % 24 )); q=0; (( beat < 5 )) && q=1; (( beat < 2 )) && q=2
    fail_px alarm "$q" "L=$q; $ART_ALARM"
    if [ "$ALARM_KEY" != "$BG_KEY" ]; then
        for (( r=4; r<=H-3; r++ )); do
            k=$(( 1000 - (r - 4) * 760 / (H > 7 ? H - 7 : 1) ))
            sty 0 0 0 $(( BGROW_R[r] + 52 * k / 1000 + 10 )) $(( BGROW_G[r] + 8 * k / 1000 )) $(( BGROW_B[r] + 6 * k / 1000 ))
            ALARM_SKIRT[r]=$STY
            sty 0 0 0 $(( BGROW_R[r] + 128 * k / 1000 + 16 )) $(( BGROW_G[r] + 26 * k / 1000 )) $(( BGROW_B[r] + 14 * k / 1000 ))
            ALARM_CORE[r]=$STY
        done
        ALARM_KEY=$BG_KEY
    fi
    # beams: a soft skirt and a hot core, one run each per row
    for i in 0 1; do
        sw=$(( ${SIN[$(( (f * 2 + i * 30) % 60 ))]} - 500 ))
        bx=$(( i == 0 ? W / 4 : W - W / 4 ))
        for (( r=4; r<=H-3; r++ )); do
            x=$(( bx + sw * (r - 3) / 220 )); half=$(( (r - 1) * 2 / 3 ))
            lx=$(( x - half )); rx=$(( x + half ))
            (( r >= FC_T && r <= FC_B && lx >= FC_L && rx <= FC_R )) && continue
            (( rx < 1 || lx > W )) && continue
            put "$r" "$lx" "${ALARM_SKIRT[r]}" "${SPACES:0:half*2+1}"
            half=$(( half / 2 ))
            (( half > 0 )) || continue
            put "$r" $(( x - half )) "${ALARM_CORE[r]}" "${SPACES:0:half*2+1}"
        done
        k=$(( ${SIN[$(( (f * 4 + i * 30) % 60 ))]} / 10 ))
        px_put 3 $(( bx - 2 )) "255;$(( 90 + k ));$(( 60 + k ))" "▟███▙"
        px_put 3 "$bx" "255;250;224" "█"
    done
    # hazard bands marching in opposite directions
    tile_of "▟██▛  " $(( W + 8 )); off=$(( (f / 2) % 6 ))
    put 1 1 $'\033[38;2;236;184;40m\033[48;2;22;16;14m' "${TILE:$(( 5 - off )):W}"
    put $(( H - 1 )) 1 $'\033[38;2;206;156;34m\033[48;2;22;16;14m' "${TILE:off:W}"
    fail_front "255 $(( 206 + q * 20 )) $(( 206 + q * 20 ))" "40 0 0"
}

# A brick wall giving way: every brick has its own firing and a lit edge, two
# breaches show the fire behind, cracks run between them, and the fallen
# bricks lie at the foot. Chips and dust keep coming down.
ART_WALL='
fy=P-7
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    c=int(y/4); o=(c%2)*5; bi=int((x+o)/10); u=(x+o)%10; w=y%4
    k=.72+.5*h(bi*13+c*7); g=h(bi*5+c*3)
    if (u==9||w==3) { r=56; g=38; b=34 }
    else { k*=(w==0)?1.18:((w==2)?.82:1); if (u==0) k*=1.1; if (u==8) k*=.85
        n=h(x*3.3+y*17)*.16+.92; r=136*k*n; b=(48+g*12)*k*n; g=(60+g*14)*k*n }
    q=1.08-.5*y/P-.28*((x/W-.5)*(x/W-.5)*4); R[y*W+x]=r*q; G[y*W+x]=g*q; B[y*W+x]=b*q }
nh=split("0.10 0.60 0.105 0.21 0.90 0.24 0.11 0.20",z," ")   # breaches, brick by brick
for (i=1;i<=nh;i+=4) { cx=z[i]*W; cy=z[i+1]*P; rx=z[i+2]*W; ry=z[i+3]*P
    for (y=0;y<fy;y++) for (x=0;x<W;x++) {
        c=int(y/4); o=(c%2)*5; bi=int((x+o)/10); u=(bi*10+4.5-o-cx)/rx; w=(c*4+2-cy)/ry
        d=u*u+w*w+h(bi*3+c*11)*.35
        if (d<1.1) { hole[y*W+x]=1; n=fbm(x/8,y/4); t=clamp((y-cy)/ry*.5+.5,0,1)
            px(x,y,40+150*n*t+30*t,12+62*n*t*t,16+8*t,1) } } }
for (y=1;y<fy;y++) for (x=1;x<W-1;x++) { i=y*W+x
    if (!hole[i]) { if (hole[i+W]) px(x,y,26,12,10,.6); if (hole[i-W]) px(x,y,255,150,84,.75)
        else if (hole[i-1]||hole[i+1]) px(x,y,220,112,66,.5) } }
n=split("0.17 0.70 0.86 0.36 0.14 0.42 0.33 0 0.80 0.10 0.66 1 0.92 0.45 0.80 0.92",z," ")
for (i=1;i<=n;i+=4) { x=z[i]*W; y=z[i+1]*P; m=16           # cracks
    for (j=1;j<=m;j++) { a=mix(z[i]*W,z[i+2]*W,j/m)+(h(i*7+j)-.5)*7; b=mix(z[i+1]*P,z[i+3]*P,j/m)+(h(i+j*3)-.5)*3
        line(x+1,y+1,a+1,b+1,1,196,106,80,.45); line(x,y,a,b,j<m*.4?2:1,20,9,9,.95)
        if (j%5==2) line(a,b,a+(h(j+i)-.5)*12,b+4,1,24,11,10,.8)
        x=a; y=b } }
for (y=fy;y<P;y++) for (x=0;x<W;x++) { n=fbm(x/5,y/2); px(x,y,70*n+24,40*n+16,34*n+14,1) }
for (i=0;i<int(W*.55);i++) {                         # rubble, heaped under the breaches
    x=h(i*3+1); x=(i%3==0)?x*W:((i%3==1)?(x*x*.3*W):(W-x*x*.3*W)); e=min(x,W-x)/W
    y=P-2-h(i+77)*(3+8*max(0,1-e*4)); k=.55+h(i+9)*.7; w=1+int(h(i+5)*4)
    rect(x,y,x+w,y+1,120*k,56*k,46*k,1); rect(x,y,x+w,y,160*k,84*k,68*k,1); rect(x,y+2,x+w,y+2,20,10,9,.6) }
'

scene_fail_wall() {
    local f=$1 i x y g ph n
    fail_frame $(( H/2 - 7 ))
    px_scene wall "$ART_WALL"
    # firelight flickering in the breaches
    for (( i=0; i<16; i++ )); do
        g=${SIN[$(( (f * 3 + i * 17) % 60 ))]}; (( g > 300 )) || continue
        if (( i % 2 )); then x=$(( W * 6 / 100 + i * W / 160 )); y=$(( H * 66 / 100 + i % 4 ))
        else x=$(( W * 84 / 100 + i * W / 150 )); y=$(( H * 28 / 100 + i % 4 )); fi
        px_put "$y" "$x" "255;$(( 70 + g / 9 ));$(( 20 + g / 25 ))" "░░▒░"
    done
    # bricks and chips letting go: they speed up as they fall, then bounce
    for (( i=0; i<16; i++ )); do
        ph=$(( (f + i * 11) % 44 )); n=$(( (f + i * 11) / 44 ))
        if (( i % 2 )); then x=$(( 3 + (i * 7 + n * 5) % (W / 5) ))
        else x=$(( W - 2 - (i * 7 + n * 5) % (W / 5) )); fi
        y=$(( 2 + i % 5 * H / 9 )); y=$(( y + ph * ph / 14 ))
        (( y >= H - 1 )) && { y=$(( H - 1 - (ph % 5 == 2) )); x=$(( x + ph % 3 - 1 )); }
        case $(( i % 4 )) in 0) g="▄▄" ;; 1) g="▖" ;; 2) g="▪" ;; *) g="▝" ;; esac
        px_put "$y" "$x" "$(( 170 + i % 3 * 14 ));$(( 88 + i % 3 * 8 ));70" "$g"
    done
    # dust sifting off the cracks and rolling out at the foot
    for (( i=0; i<34; i++ )); do
        if (( i < 22 )); then
            y=$(( 1 + (i * 5 + f / 3) % (H - 2) ))
            x=$(( 1 + (i * 41 + i*i*3 + ${SIN[$(( (f + i * 7) % 60 ))]} / 300) % W ))
            (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
            g=$(( 150 + i % 4 * 18 )); px_put "$y" "$x" "$g;$(( g - 34 ));$(( g - 52 ))" "·"
        else
            y=$(( H - 2 - i % 2 )); x=$(( 1 + (i * 29 + f * (1 + i % 2) / 4) % W ))
            px_put "$y" "$x" "122;84;70" "░░░"
        fi
    done
    fail_front "255 230 218" "30 8 6"
}

# A maelstrom seen from above: arms of torn gas wind down into a black eye, and
# wreckage rides them round and in, faster and redder as it falls.
ART_VORTEX='
cx=W/2; cy=P/2
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    u=(x-cx)/(W*.5); w=(y-cy)/(P*.5); d=sqrt(u*u+w*w)+.001; a=atan2(w,u)
    s=sin(3*a-9*log(d+.12)); n=fbm(cos(a-3*log(d+.12))*3+9,sin(a-3*log(d+.12))*3+d*5+9)
    k=(.5+.5*s); k=k*k*(.35+n)*clamp(1.45-d,.12,1)*clamp((d-.16)*2.4,0,1)
    e=clamp(1.2-d,0,1)
    R[y*W+x]=10+k*(120+110*e); G[y*W+x]=6+k*(26+44*e*e); B[y*W+x]=20+k*(96-20*e) }
for (i=0;i<60;i++) { x=h(i)*W; y=h(i+99)*P; q=h(i+5); px(x,y,190,150,190,.10+.35*q*q) }
'
VORTEX_CH=("·" "·" "•" "▪" "◆")

scene_fail_vortex() {
    local f=$1 arm k x y a rad g ch cx=$(( W / 2 )) cy=$(( H / 2 ))
    fail_frame $(( H/2 - 7 ))
    px_scene vortex "$ART_VORTEX"
    for (( arm=0; arm<6; arm++ )); do
        for (( k=0; k<22; k++ )); do
            # radius falls from the rim (1000+) to the eye as each piece ages
            rad=$(( 1150 - (k * 52 + f * 6 + arm * 13) % 1144 ))
            (( rad > 200 )) || continue
            a=$(( (arm * 10 + (1150 - rad) * (1500 - rad / 2) / 32000 + k % 3 + f / 2) % 60 ))
            x=$(( cx + (${SIN[$(( (a + 15) % 60 ))]} - 500) * rad / 1000 * W / 1000 ))
            y=$(( cy + (${SIN[a]} - 500) * rad / 1000 * H / 1000 ))
            (( y < 1 || y > H-1 || x < 1 || x > W )) && continue
            (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
            g=$(( 1150 - rad )); ch=$(( rad / 260 )); (( k % 3 == 1 )) && ch=$(( ch / 2 ))
            px_put "$y" "$x" "255;$(( 190 - g / 7 ));$(( 180 - g / 8 ))" "${VORTEX_CH[ch]}"
        done
    done
    fail_front "255 206 212" "36 4 20"
}

# After the fire: charred trunks still standing on a smouldering ridge, the far
# hills burning, and a wind full of embers.
ART_EMBERS='
hz=2*RG-2
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    t=clamp(y/hz,0,1); n=fbm(x/19+y/16,y/6+5); k=.5+.95*n; e=t*t*t
    R[y*W+x]=(26+44*t+128*e)*k; G[y*W+x]=(20+14*t+44*e)*k; B[y*W+x]=(25+10*t)*k }
glow(W*.12,hz,W*.4,P*.45,150,50,6,.8); glow(W*.9,hz,W*.3,P*.4,130,40,6,.8)
for (x=0;x<W;x++) { a=hz-7+sin(x*6.28/W*1.7)*3+fbm(x/6,3)*3; below(x,a,62,26,24,P); px(x,int(a),255,130,40,.75*vn(x/4,8)) }
for (i=0;i<15;i++) {                                 # charred trunks
    x=h(i*2+1); x=(i%2)?x*.24*W:W-x*.24*W; if (i>11) x=W*(.3+.13*(i-11)); s=(i>11)?.35:.55+h(i+8)*.6
    t=hz-P*.62*s; w=(i>11)?1:(s>.8?3:2); y=x+(h(i)-.5)*4
    line(x,hz+2,y,t,w,19,13,16,1); line(x+w/2,hz+2,y+w/2,t+3,1,150,62,30,.55)
    for (j=1;j<6;j++) { q=mix(hz,t,.3+j*.13); a=mix(x,y,.3+j*.13); d=(j%2)?1:-1
        line(a,q,a+d*(6-j*.6)*s*1.3,q-(3+h(i+j)*3)*s,1,19,13,16,1) } }
for (x=0;x<W;x++) { a=hz+1+sin(x*6.28/W*2.3+1)*1+vn(x/5,2)*2
    for (y=int(a);y<P;y++) { t=(y-a)/(P-a); n=fbm(x/4,y/1.7); e=n>.52?(n-.52)*5:0; e=min(1,e)
        px(x,y,mix(30+20*n,250,e),mix(18+10*n,112,e*e),mix(18,24,e),1) } }
'

scene_fail_embers() {
    local f=$1 i x y n g ridge gust ch
    ridge=$(( H - 4 )); (( ridge < 4 )) && ridge=$(( H - 2 ))
    gust=$(( ${SIN[$(( (f / 2) % 60 ))]} - 500 ))
    fail_frame $(( ridge / 2 - 3 ))
    px_scene embers "RG=$ridge; $ART_EMBERS"
    # smoke: puffs climb, widen, thin out and lean with the gust
    for (( i=0; i<6; i++ )); do
        for (( n=0; n<3; n++ )); do
            g=$(( (f / 3 + n * 5 + i * 3) % 16 )); y=$(( ridge - 1 - g ))
            x=$(( 3 + (i * 43 + i*i*9) % (W - 6) + (gust + 500) * g / 1100 + g / 3 ))
            (( y < 1 || (y >= FC_T && y <= FC_B && x >= FC_L - 3 && x <= FC_R) )) && continue
            case $(( g / 4 )) in 0) ch="▒" ;; 1) ch="▒▒" ;; 2) ch="░▒░" ;; *) ch="░░░" ;; esac
            px_put "$y" "$x" "$(( 84 - g * 2 ));$(( 68 - g * 2 ));$(( 66 - g * 2 ))" "$ch"
        done
    done
    for (( i=0; i<18; i++ )); do                 # coals breathing in the wind
        y=$(( ridge + 1 + i % (H - ridge > 1 ? H - ridge - 1 : 1) )); x=$(( 1 + (i * 31 + i*i*7) % W ))
        g=${SIN[$(( (f * 2 + i * 13 + gust / 50 + 60) % 60 ))]}
        (( g > 250 )) && px_put "$y" "$x" "255;$(( 60 + g / 7 ));$(( 20 + g / 18 ))" "▂▄▂"
    done
    for (( i=0; i<8; i++ )); do                  # tongues of flame on the ridge
        x=$(( 2 + (i * 37 + i*i*5) % (W - 4) ))
        case $(( (f / 2 + i) % 4 )) in 0) ch="▗▌" ;; 1) ch="▐▖" ;; 2) ch="▗▖" ;; *) ch="▟▖" ;; esac
        px_put "$ridge" "$x" "255;$(( 130 + (f + i * 3) % 5 * 18 ));48" "$ch"
    done
    for (( i=0; i<52; i++ )); do                 # the ember wind
        y=$(( 1 + (i * 3 + i/6 + H * 9 - f / (3 + i % 3)) % (H - 1) ))
        x=$(( 1 + (i * 19 + i*i*5 + f * (2 + i % 2)) % W ))
        (( y >= FC_T && y <= FC_B && x >= FC_L && x <= FC_R )) && continue
        g=$(( 90 + (i % 5) * 34 ))
        case $(( i % 5 )) in 0) ch="╺━" ;; 1) ch="▪" ;; 2) ch="·" ;; 3) ch="•" ;; *) ch="─" ;; esac
        px_put "$y" "$x" "255;$g;$(( 30 + g / 5 ))" "$ch"
    done
    fail_front "255 $(( 190 + ${SIN[$(( (f*3) % 60 ))]} / 18 )) 156" "40 8 4"
}

# --------------------------------------------------------- fail scene: swarm ---


# --------------------------------------------- shared by the next ten scenes --

# smooth sine: SIN has 60 steps, which makes slow movers jump several columns
# at a time. Phase in 1/16 steps (960 to a turn), interpolated -> SV, 1..999
ge_sin() {
    local p=$(( $1 % 960 )) i
    i=$(( p / 16 ))
    SV=$(( SIN[i] + (SIN[(i + 1) % 60] - SIN[i]) * (p % 16) / 16 ))
}

# tint n painted cells toward a color by a percent: smoke, haze, flashes.
# Runs of 8 or more feather out over their last three cells at each end.
ge_veil() { # row col n r g b pct
    local r=$1 c=$2 n=$3 R=$4 G=$5 B=$6 k=$7 i e m body="" IFS=' ;'
    (( r < 1 || r >= H || ! PX_ON || k <= 0 )) && return
    (( c < 1 )) && { n=$(( n + c - 1 )); c=1; }
    (( c + n - 1 > W )) && n=$(( W - c + 1 ))
    (( n > 0 )) || return
    m=$n
    eval "set -- \${PXC_$r[*]:c-1:n}"
    for (( i=1; i<=n; i++ )); do
        e=$k
        if (( m > 7 )); then
            if (( i < 4 )); then e=$(( k * i / 4 )); elif (( n - i < 3 )); then e=$(( k * (n - i + 1) / 4 )); fi
        fi
        body+=$'\036[48;2;'"$(( ($1 * (100 - e) + R * e) / 100 ));$(( ($2 * (100 - e) + G * e) / 100 ));$(( ($3 * (100 - e) + B * e) / 100 ))m "
        shift 3
    done
    put_atom "$r" "$c" "$n" "$body"
}

# banner plus error card, high enough to leave the lower third to the scene
ge_fail() { # "r g b" "shadow r g b"
    local top=$(( H / 7 + 1 ))
    if (( H >= 18 && W >= 73 )); then
        draw_big "$top" BANNER_FAIL $1 $2
        top=$(( top + 6 ))
    else
        px_caption 2 "${1// /;}" "✗  BUILD FAILED"
        top=4
    fi
    fail_details "$top"
}

# A circuit board seen from above, routed copper and packages round the card,
# with a hole burnt through one chip that the beetles are crawling out of.
ART_SWARM='
grad(0,P-1, 20,50,38, 10,26,24)
for (y=0;y<P;y++) for (x=0;x<W;x++) { n=vn(x/2,y/2)*.12+fbm(x/26,y/20)*.3-.2; px(x,y,n>0?70:0,n>0?110:0,n>0?70:0,n>0?n:-n) }
nt=int(W/4)
for (i=0;i<nt;i++) {                                  # traces, 45 degree bends
    x=h(i)*W; y=int(h(i+60)*P/3)*3; d=h(i+20)>.5?1:-1; e=h(i+90)>.5?1:-1
    a=6+h(i+31)*W*.16; b=3+h(i+44)*8; c=5+h(i+52)*W*.12
    x1=x+d*a; x2=x1+d*b; y2=y+e*b; x3=x2+d*c
    line(x,y+1,x1,y+1,1,6,18,14,.5); line(x2,y2+1,x3,y2+1,1,6,18,14,.5)
    line(x,y,x1,y,1,52,112,74,.9); line(x1,y,x2,y2,1,52,112,74,.9); line(x2,y2,x3,y2,1,52,112,74,.9)
    vx[i]=x; vy[i]=y; vx[i+nt]=x3; vy[i+nt]=y2 }
for (i=0;i<nt*2;i++) { disc(vx[i],vy[i],1.7,1.5,196,152,72,1); px(vx[i],vy[i],14,16,14,1) }
n=split(".02 .10 .13 .20 .02 .42 .15 .24 .85 .30 .13 .22 .84 .64 .14 .24 .05 .76 .19 .17 .39 .69 .23 .20 .86 .04 .11 .16",cp," ")
for (i=1;i<n;i+=4) {
    x0=int(cp[i]*W); y0=int(cp[i+1]*P); x1=int(x0+cp[i+2]*W); y1=int(y0+cp[i+3]*P)
    rect(x0+1,y0+2,x1+2,y1+3, 4,12,10,.55)
    for (x=x0+1;x<x1;x+=2) { rect(x,y0-1,x,y0-1,186,190,184,1); rect(x,y1+1,x,y1+1,128,132,130,1) }
    for (y=y0;y<=y1;y++) for (x=x0;x<=x1;x++) { k=1.15-.4*(y-y0)/(y1-y0+1)+vn(x,y)*.12; px(x,y,36*k,38*k,44*k,1) }
    rect(x0,y0,x1,y0,82,86,94,1); rect(x0,y0,x0,y1,60,64,72,1)
    disc(x0+2.4,y1-2,1,1,16,18,22,1)
    rect(x0+5,int((y0+y1)/2),x1-3,int((y0+y1)/2),110,114,118,.5)
    if (i%8==1) rect(x0+5,int((y0+y1)/2)+2,x1-7,int((y0+y1)/2)+2,110,114,118,.35)
}
for (i=0;i<7;i++) { x=(i<4?W*.19+i*W*.045:W*.66+(i-4)*W*.055); y=P*(.93-.05*(i%2)); disc(x+1,y+1,2.6,2.2,4,12,10,.6); ball(x,y,2.5,2.1,176,182,190,-1,-1); px(x-1,y-1,250,250,250,.8) }
hx=W*.505; hy=P*.79                                   # the burnt package
glow(hx,hy,W*.17,P*.22,190,64,14,.75)
for (y=int(hy-7);y<hy+7;y++) for (x=int(hx-13);x<hx+13;x++) {
    u=(x-hx)/9; v=(y-hy)/4.2; q=sqrt(u*u+v*v)+(fbm(x/2,y/2)-.5)*.9
    if (q<1) { if (q<.72) px(x,y,6,3,4,1); else px(x,y,mix(255,90,(q-.72)/.28),mix(140,24,(q-.72)/.28),20,1) }
    else if (q<1.5) px(x,y,10,8,8,(1.5-q)*1.5) }
'

GE_BUG_A=("╲▟▙╱" "╱▟▙╲"); GE_BUG_B=("╱▜▛╲" "╲▜▛╱")

scene_fail_swarm() {
    local f=$1 i x y k n ph lx c
    px_scene swarm "$ART_SWARM"
    # the hole breathes with whatever is still coming up through it
    k=${SIN[$(( f * 2 % 60 ))]}
    (( H >= 20 )) && for i in 0 1 2 3; do
        px_put $(( H * 79 / 100 + i % 2 )) $(( W / 2 - 4 + i * 3 )) "255;$(( 90 + k / 9 ));30" "•"
    done
    # trails, then small mites, then beetles, each on its own loop
    for (( i=0; i<26; i++ )); do
        ph=$(( f * (5 + i % 4) + i * 137 ))
        (( i < 12 )) && for n in 22 40; do
            ge_sin $(( ph + 9600 - n * 2 )); x=$(( W/2 + (SV - 500) * (W/2 - 4) / 500 ))
            ge_sin $(( ph * 2 + 19200 - n * 4 + i * 176 )); y=$(( H/2 + (SV - 500) * (H/2 - 2) / 500 ))
            px_put "$y" $(( x + 1 )) "150;72;44" "·"
        done
        ge_sin "$ph"; lx=$SV; x=$(( W/2 + (SV - 500) * (W/2 - 4) / 500 ))
        ge_sin $(( ph * 2 + i * 176 )); y=$(( H/2 + (SV - 500) * (H/2 - 2) / 500 ))
        k=$(( (f / 2 + i) % 2 ))
        if (( i < 12 )); then
            case $(( i % 3 )) in 0) c="232;74;46";; 1) c="214;50;58";; *) c="236;120;44";; esac
            px_put "$y" $(( x - 1 )) "$c" "${GE_BUG_A[k]}"
            px_put $(( y + 1 )) $(( x - 1 )) "$(( 150 + i ));34;34" "${GE_BUG_B[k]}"
        else
            (( k )) && c="╱•╲" || c="╲•╱"
            px_put "$y" $(( x - 1 )) "$(( 196 + i * 2 ));92;60" "$c"
        fi
    done
    ge_fail "255 218 204" "60 14 10"
}

# A reactor desk past the redline: brushed steel, dials pinned either side of
# the card, a bay of level tubes below lit red by whatever is under the floor.
ART_MELTDOWN='
H=P/2+1
grad(0,P-1, 58,54,60, 34,26,30)
for (y=0;y<P;y++) for (x=0;x<W;x++) { n=vn(x*.12+y*7,y*3)*.2+fbm(x/24,y/12)*.25-.2; px(x,y,n>0?120:0,n>0?112:0,n>0?116:0,n>0?n:-n) }
gh=int(H*3/10); gb=2*(H-2)-1; gt=2*(H-2-gh)
glow(W/2,P+4,W*.75,P*.62,190,40,14,.8)
for (i=0;i<=4;i++) { x=int(i*(W-1)/4); rect(x,6,x,gt-3,18,14,18,.7); rect(x+1,6,x+1,gt-3,104,96,102,.3)
    for (y=9;y<gt-4;y+=9) { disc(x+3,y,1,1,120,112,116,1); px(x+3,y+1,22,18,20,.8) } }
rect(0,0,W-1,5,26,20,24,1); rect(0,6,W-1,6,120,108,112,.6); rect(0,7,W-1,7,12,8,10,.6)
for (i=0;i<8;i++) { x=int((i<4?W*.05+i*W*.07:W*.95-(7-i)*W*.07)); disc(x,2.5,2.6,2.4,70,62,66,1); disc(x,2.5,1.7,1.5,16,10,10,1) }
if (W>=60) { rect(int(W/2-15),0,int(W/2+15),4,84,74,78,1); rect(int(W/2-14),1,int(W/2+14),4,22,6,6,1) }
rect(1,gt-2,W-2,gb+2,96,86,90,1); rect(2,gt-1,W-2,gb+2,22,12,14,1)
for (y=gt-1;y<=gb+1;y++) for (x=2;x<W-2;x++) px(x,y,34,16,18,.6*(y-gt)/(gb-gt))
rl=2*(H-2-int(gh*2/3))
for (i=0;3+i*6+3<W-2;i++) { x=3+i*6
    rect(x,gt,x+2,gb,14,10,14,1); rect(x+3,gt,x+3,gb,64,48,52,1)
    for (y=gb;y>gt;y-=2) px(x+4,y,150,120,112,(gb-y)%8==0?.9:.35) }
for (x=3;x<W-3;x++) if (x%4<3) px(x,rl+1,255,64,56,.9)
if (W>=96&&H>=26) for (k=0;k<2;k++) {
    cx=k?W-14:13; cy=2*int(H*.42)-1; rr=9.6
    disc(cx+1,cy+2,rr+1.5,rr+1.5,8,4,6,.6); ball(cx,cy,rr+1.4,rr+1.4,150,140,144,-1,-1); disc(cx,cy,rr,rr,24,20,26,1)
    for (a=-2.25;a<=2.25;a+=.06) { u=(a+2.25)/4.5; g1=u<.55?190:(u<.75?160:50); r1=u<.55?90:240
        px(cx+sin(a)*8.2+.5,cy-cos(a)*8.2+.5,r1,g1,u>.75?46:70,1) }
    for (i=0;i<=6;i++) { a=-2.25+i*.75; px(cx+sin(a)*6.4+.5,cy-cos(a)*6.4+.5,220,214,210,.9) }
}
'

scene_fail_meltdown() {
    local f=$1 i n x y k lv col full part c s
    px_scene meltdown "$ART_MELTDOWN"
    # tubes: drawn as solid cells, with an eighth-block meniscus on top
    local gh=$(( H * 3 / 10 )) gb=$(( H - 2 )) red part_ch=" ▁▂▃▄▅▆▇"
    red=$(( gh * 2 / 3 ))
    for (( i=0; 3 + i * 6 + 3 < W - 2; i++ )); do
        ge_sin $(( f * (12 + i % 5 * 5) + i * 211 ))
        lv=$(( gh * 2 + SV * gh * 7 / 1000 )); full=$(( lv / 8 )); part=$(( lv % 8 ))
        (( full >= gh )) && { full=$gh; part=0; }
        x=$(( 4 + i * 6 ))
        for (( n=0; n<=full; n++ )); do
            y=$(( gb - n ))
            if   (( n >= red ));         then c="250;$(( 50 + (n - red) * 14 ));44"
            elif (( n * 5 >= gh * 2 ));  then c="246;$(( 178 - n * 4 ));54"
            else                              c="$(( 70 + n * 18 ));$(( 180 + n * 6 ));92"; fi
            if (( n < full )); then
                OUT+=$'\033['"$y;${x}H"$'\033[38;2;'"${c}m"$'\033[48;2;14;10;14m███'
            elif (( part )); then
                s=${part_ch:part:1}
                OUT+=$'\033['"$y;${x}H"$'\033[38;2;'"${c}m"$'\033[48;2;14;10;14m'"$s$s$s"
            fi
        done
        # overpressure: a tube at the stop vents a spark over the rim
        (( full >= gh - 1 && (f / 2 + i) % 3 == 0 )) &&
            px_put $(( gb - gh - (f / 2) % 2 )) $(( x + 1 )) "255;190;110" "˙"
    done
    # needles, pinned in the red and trembling against the stop
    if (( W >= 96 && H >= 26 )); then
        for k in 0 1; do
            x=$(( k ? W - 13 : 14 )); y=$(( H * 42 / 100 ))
            ge_sin $(( f * (31 + k * 9) + k * 400 )); n=$(( 16 + SV * 5 / 1000 ))
            for i in 1 2 3; do
                px_put $(( y - (SIN[(n + 15) % 60] - 500) * i / 460 )) \
                       $(( x + (SIN[n] - 500) * i * 2 / 500 )) "255;110;84" "●"
            done
            px_put "$y" "$x" "236;226;220" "●"
        done
    fi
    # warning lamps, blinking out of phase
    for i in 0 1 2 3 4 5 6 7; do
        x=$(( i < 4 ? W * 5 / 100 + i * W * 7 / 100 : W * 95 / 100 - (7 - i) * W * 7 / 100 ))
        if (( SIN[(f * 3 + i * 17) % 60] > 560 )); then
            (( i % 2 )) && c="255;72;56" || c="255;206;84"
            ge_veil 2 $(( x - 1 )) 5 255 120 50 36
            px_put 2 $(( x + 1 )) "$c" "●"
        else px_put 2 $(( x + 1 )) "96;52;40" "●"; fi
    done
    ge_sin $(( f * 32 ))
    c="CORE $(( 900 + SV / 8 ))°  "
    (( f / 5 % 2 )) && c+="▲ RISING" || c+="△ RISING"
    if (( W >= 60 )); then px_caption 2 "255;$(( 120 + SV / 14 ));70" "$c"
    else px_caption 1 "255;150;80" "$c"; fi
    ge_fail "255 $(( 196 + SIN[f * 4 % 60] / 16 )) 176" "70 10 6"
}

# The ground in section. A fault has dropped the right-hand side: the beds, the
# street and a water main no longer line up across it, and there is a glow at
# the bottom of the crack. Tilted buildings stand either side of the card.
ART_QUAKE='
H=P/2+1
gy=2*int(H*.60)
grad(0,gy+6, 62,42,46, 168,108,72)
for (y=4;y<gy+6;y++) for (x=0;x<W;x++) { n=fbm(x/18+3,y/7); if (n>.42) px(x,y,196,148,108,(n-.42)*1.5*y/gy) }
glow(W*.5,gy,W*.6,P*.4,90,44,16,.6)
s=min(1.3,P/66); nb=int(W/9)
for (i=0;i<nb;i++) {                                  # skyline, leaning
    x=(i+.5)*W/nb; bw=3.2+h(i)*2.4; bh=(12+h(i+7)*17)*s; ln_=(h(i+3)-.5)*.34; k=.8+h(i+5)*.5
    base=gy+(x>W/2?6*s:0)
    for (y=int(base-bh);y<=base+2;y++) { c=x+(base-y)*ln_; t=(y-base+bh)
        for (j=int(c-bw);j<=c+bw;j++) {
            if (t<3+h(i+11)*4*vn(j*.9,i)) { if (vn(j*.8,i*3)>.45) continue }
            m=j>c+bw-2?.62:1; px(j,y,54*k*m,40*k*m,44*k*m,1)
            if (int(t)%4==2&&(j-int(c-bw))%3==1&&h(i*31+int(t)*7+j-int(c-bw))>.45) { q=h(i*3+int(t)+int(j-c))>.8; px(j,y,q?255:24,q?190:18,q?96:24,.9) } } } }
split("92 118 82 104 72 112 60 88 126 90 54 38",cr," "); split("62 84 54 66 46 70 38 58 84 54 34 24",cg," "); split("46 58 44 46 40 50 40 48 60 40 38 40",cb," ")
for (x=0;x<W;x++) for (y=gy-2;y<P;y++) {
    fx=W/2+sin(y*.42)*2.6+sin(y*.17+1)*4; rt=x>fx; d=y-gy-(rt?6*s:0)+sin(x/15+(rt?.4:0))*1.6
    if (d<0) continue
    b=d/3.6+vn(x/9,y/3)*.8; i=int(b)%12+1; q=b-int(b); n=.84+fbm(x/4,y/2)*.36; if (q<.22) n*=1.22; if (q>.86) n*=.7
    n*=1-.35*(y-gy)/(P-gy)
    if (d<1.2) px(x,y,132,124,114,1); else if (d<2.4) px(x,y,44,38,40,1); else px(x,y,cr[i]*n,cg[i]*n,cb[i]*n,1)
}
for (k=0;k<2;k++) {                                   # the sheared main
    yy=gy+9*s+(k?6*s:0); x0=k?W/2+5:0; x1=k?W-1:W/2-5
    for (j=0;j<4;j++) { m=j==0?1.5:(j==1?1.15:(j==2?.8:.5)); rect(x0,yy+j,x1,yy+j,104*m,116*m,122*m,1) }
    for (x=x0+(k?0:6);x<=x1;x+=14) rect(x,yy-1,x+1,yy+4,140,150,154,1) }
for (i=0;i<int(W/7);i++) { x=h(i+70)*W; y=gy+12+h(i+80)*(P-gy-12); u=1.4+h(i)*1.8; disc(x,y+1,u+.6,u*.7+.6,26,18,20,.6); ball(x,y,u,u*.7,128,104,88,-1,-1) }
ax=W*.13; ay=P-7*s; for (a=0;a<15;a+=.12) { u=a*.27*s; px(ax+cos(a)*u+.5,ay+sin(a)*u*.9+.5,196,170,132,.85) }
for (y=gy-1;y<P;y++) { fx=W/2+sin(y*.42)*2.6+sin(y*.17+1)*4; t=(y-gy)/(P-gy); w=3.6-1.6*t
    for (x=int(fx-w-1);x<=fx+w+1;x++) { q=(x-fx)/w; q=q<0?-q:q
        if (q<1) px(x,y,mix(14,255,t*t*(1-q)),mix(8,120,t*t*(1-q)),mix(10,24,t*t*(1-q)),1); else px(x,y,196,130,92,.55) } }
glow(W/2,P,W*.16,P*.24,170,60,8,.7)
rect(0,0,W-1,3,30,22,24,1); rect(0,4,W-1,4,110,82,70,.6)
'

QK_ROW=(); QK_KEY=""

scene_fail_quake() {
    local f=$1 r x y i k n shake=0 beat=$(( $1 % 20 )) g up="" dn="" c amp v IFS=' '
    local blk=" ▁▂▃▄▅▆▇█" gr=$(( H * 60 / 100 + 2 ))
    (( beat < 4 )) && shake=$(( (4 - beat) * (beat % 2 ? -1 : 1) ))
    px_scene quake "$ART_QUAKE"
    # the jolt: the ground rows are replayed a few columns over. Each offset is
    # cut from the painting once and kept.
    if (( shake && PX_ON )); then
        [ "$QK_KEY" = "$BG_KEY" ] || { QK_ROW=(); QK_KEY=$BG_KEY; }
        n=$(( W - (shake < 0 ? -shake : shake) ))
        for (( r=gr; r<H; r++ )); do
            k=$(( (shake + 4) * 200 + r ))
            if [ -z "${QK_ROW[k]:-}" ]; then
                px_cells "$r" $(( shake < 0 ? 1 - shake : 1 )) "$n"
                local -a pc
                IFS=$'\033'; set -f; pc=($PX_GAP); set +f; IFS=$'\036'
                QK_ROW[k]="${pc[*]}"; IFS=' '
            fi
            put_atom "$r" $(( shake > 0 ? 1 + shake : 1 )) "$n" "${QK_ROW[k]}"
        done
    fi
    # rubble and dust shaken loose, thickest just after a jolt
    for (( i=0; i<34; i++ )); do
        k=$(( gr - 4 > 1 ? gr - 4 : 1 ))
        y=$(( 3 + (f * (2 + i % 3) / 3 + i * 5) % k ))
        x=$(( 1 + (i * 31 + i*i*7) % W + (beat < 6 ? shake : 0) ))
        (( i % 2 && beat > 13 )) && continue
        g=$(( 150 + (i % 4) * 22 ))
        case $(( i % 5 )) in 0) c="▪";; 1) c="▖";; 2) c="•";; *) c="·";; esac
        px_put "$y" "$x" "$g;$(( g - 34 ));$(( g - 62 ))" "$c"
    done
    # dust rolling off the crack and along the street
    for i in 0 1 2 3; do
        n=$(( (f + i * 15) % 60 )); (( i % 2 )) && x=$(( W/2 + 4 + n * W / 170 )) || x=$(( W/2 - 12 - n * W / 170 ))
        ge_veil $(( gr - 1 - n / 24 )) "$x" $(( 5 + n / 8 )) 206 164 126 $(( (60 - n) * 7 / 10 ))
    done
    # embers out of the deep end
    for i in 0 1 2 3 4; do
        n=$(( (f + i * 5) % 14 ))
        (( shake )) || px_put $(( H - 1 - n / 2 )) $(( W/2 + SIN[(i * 13 + n * 3) % 60] / 160 - 3 )) "255;$(( 190 - n * 10 ));70" "·"
    done
    # seismograph: a two-row trace about a midline, spiking on the jolt
    amp=$(( 3 + (beat < 9 ? 9 - beat : 0) ))
    for (( c=0; c<W; c++ )); do
        k=$(( (c * 100 / W + f) % 20 )); k=$(( k < 7 ? 8 : 2 ))
        v=$(( (SIN[(c * 17 + f * 7) % 60] + SIN[(c * 29 + f * 3) % 60] - 1000) * k / 900 ))
        (( v > 8 )) && v=8; (( v < -8 )) && v=-8
        if (( v >= 0 )); then up+=${blk:v:1}; dn+="█"; else up+=" "; dn+=${blk:8+v:1}; fi
    done
    OUT+=$'\033[1;1H\033[38;2;255;170;84m\033[48;2;30;22;24m'"$up"
    OUT+=$'\033[2;1H\033[38;2;30;22;24m\033[48;2;232;124;64m'"$dn"
    ge_fail "255 222 202" "52 18 14"
}

# A plated tank wall being eaten through: stained steel, holes with bright
# raw edges and dark behind them, and a glowing vat along the floor.
ART_ACID='
H=P/2+1
pl=2*(H-1-max(3,int(H/7)))
grad(0,P-1, 40,58,44, 58,92,50)
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    n=.74+fbm(x/7,y/7)*.5; i=y*W+x; R[i]*=n; G[i]*=n; B[i]*=n
    m=fbm(x/2.4,y/20+5); if (m>.52) px(x,y,96,110,34,(m-.52)*2.2) }
pw=int(max(16,W/5)); ph=int(max(12,P/4))
for (y=0;y<P;y+=ph) { rect(0,y,W-1,y,120,150,104,.45); rect(0,y-1,W-1,y-1,8,16,10,.75) }
for (y=0;y<P;y+=ph) for (x=(int(y/ph)%2)*int(pw/2);x<W;x+=pw) {
    rect(x,y,x,y+ph-1,8,16,10,.7); rect(x+1,y,x+1,y+ph-1,120,150,104,.3)
    for (k=0;k<4;k++) { u=x+3+(k%2)*(pw-6); v=y+2+int(k/2)*(ph-5); px(u,v,168,186,140,1); px(u,v+1,14,24,14,.9) } }
glow(W/2,P,W*.8,P*.6,60,150,24,.75)
n=split(".10 .30 9 5 .91 .24 8 6 .07 .66 7 5 .93 .62 9 6 .30 .71 8 4 .62 .74 11 4.5 .30 .05 7 2.6 .72 .06 8 2.6",hq," ")
s=min(1.2,W/110)
for (i=1;i<n;i+=4) { cx=hq[i]*W; cy=hq[i+1]*P; a=hq[i+2]*s; b=hq[i+3]*s
    for (y=int(cy-b*2);y<cy+b*2.6;y++) for (x=int(cx-a*1.8);x<=cx+a*1.8;x++) {
        u=(x-cx)/a; v=(y-cy)/b; q=sqrt(u*u+v*v)+(fbm(x/3+i,y/3)-.5)*1.1
        if (q<.8) { d=clamp((v+1)/2,0,1); px(x,y,4+10*d,12+26*d,6+6*d,1); if (q>.62&&v<0) px(x,y,2,6,3,.7) }
        else if (q<1) px(x,y,v>-.2?214:120,v>-.2?255:170,v>-.2?120:60,1)
        else if (q<1.5) px(x,y,110,170,40,(1.5-q)*1.1)
    }
    for (k=0;k<3;k++) { x=cx+(k-1)*a*.6; m=b+4+h(i+k)*12*s; line(x,cy+b*.8,x,cy+m,1,150,220,70,.6); disc(x,cy+m,1,1.2,206,255,120,.9) } }
for (y=pl;y<P;y++) for (x=0;x<W;x++) { t=(y-pl)/(P-pl); n=fbm(x/8,y/1.6); px(x,y,mix(150,34,t)+70*(n-.4),mix(246,128,t)+60*(n-.4),mix(84,30,t)+30*(n-.4),1) }
'

scene_fail_acid() {
    local f=$1 i n x y r c k pool
    pool=$(( H / 7 < 3 ? H - 3 : H - H / 7 ))
    px_scene acid "$ART_ACID"
    # drips: a stretched tail behind a heavy head, and a splash where they land
    for (( i=0; i<18; i++ )); do
        x=$(( 2 + (i * 29 + i*i*5) % (W - 2) )); n=$(( pool + 5 ))
        y=$(( (f * (2 + i % 3) / 4 + i * 11) % n ))
        if (( y >= pool )); then
            k=$(( y - pool ))
            px_put $(( pool - 1 )) $(( x - 1 - k / 2 )) "214;255;140" "˙"
            px_put $(( pool - 1 )) $(( x + 1 + k / 2 )) "214;255;140" "˙"
            px_put "$pool" $(( x - 1 - k )) "236;255;190" "‿"
            px_put "$pool" $(( x + 1 + k )) "236;255;190" "‿"
            continue
        fi
        px_put $(( y - 2 )) "$x" "104;168;58" "╷"
        px_put $(( y - 1 )) "$x" "150;220;80" "│"
        px_put "$y" "$x" "222;255;146" "●"
    done
    # fumes curling off the vat
    for (( i=0; i<9; i++ )); do
        n=$(( (f / 2 + i * 7) % 20 ))
        ge_sin $(( f * 9 + i * 170 ))
        ge_veil $(( pool - 1 - n / 2 )) $(( (i * 2 + 1) * W / 18 - 4 + SV / 140 )) $(( 4 + n / 5 )) 176 236 104 $(( 26 - n ))
    done
    # the vat: slow highlights sliding both ways, bubbles rising and popping
    for (( i=0; i<14; i++ )); do
        y=$(( pool + i % (H - pool) ))
        (( i % 2 )) && x=$(( (i * 37 + f / 2) % (W + 8) - 6 )) || x=$(( W - (i * 41 + f / 3) % (W + 8) ))
        px_put "$y" "$x" "$(( 196 - (y - pool) * 24 ));255;$(( 140 - (y - pool) * 16 ))" "▔▔▔▔▔"
    done
    for (( i=0; i<14; i++ )); do
        x=$(( 2 + (i * 43 + i*i*7) % (W - 3) )); n=$(( (f + i * 13) % 36 ))
        if   (( n < 12 )); then px_put $(( H - 1 - n * (H - 1 - pool) / 12 )) "$x" "214;255;150" "∘"
        elif (( n < 26 )); then px_put "$pool" "$x" "240;255;200" "○"
        elif (( n < 29 )); then px_put $(( pool - 1 )) $(( x - 1 )) "240;255;200" "˙ ˙"; fi
    done
    # raw edges of the holes, sizzling
    for (( i=0; i<8; i++ )); do
        (( SIN[(f * 3 + i * 23) % 60] > 520 )) || continue
        case $(( i % 4 )) in 0) x=10 y=36;; 1) x=91 y=31;; 2) x=7 y=71;; *) x=93 y=68;; esac
        px_put $(( H * y / 100 )) $(( W * x / 100 - 4 + (i * 5 + f / 5) % 9 )) "246;255;200" "✶"
    done
    ge_fail "240 255 214" "14 40 10"
}

# A valley frozen over: pale peaks, frosted pines, drifts against a sheet of
# cracked ice, and icicles off the top edge. Crystals grow out over the glass.
ART_FREEZE='
grad(0,P-1, 10,24,58, 84,124,166)
hz=P*.64
glow(W*.5,hz,W*.7,P*.4,60,70,76,.7)
for (k=0;k<2;k++) for (x=0;x<W;x++) {                 # peaks, lit from the left
    a=vn(x/(17-k*5)+k*9,k)*.62+vn(x/6+k*3,k+4)*.28+vn(x/2.3,k+8)*.1; e=x/W-.5; e=e<0?-e:e
    t=hz-(k?3:9)-a*P*(k?.2:.34)*(.35+e*1.5); lx=vn((x+1)/(17-k*5)+k*9,k)*.62+vn((x+1)/6+k*3,k+4)*.28-(vn(x/(17-k*5)+k*9,k)*.62+vn(x/6+k*3,k+4)*.28)
    for (y=int(t);y<hz+3;y++) { q=lx>0?1:.72; q+=vn(x/1.6,y/3)*.16; snow=(y-t)<4+vn(x,3)*7
        px(x,y,(snow?150:66-k*14)*q,(snow?178:92-k*10)*q,(snow?212:132-k*8)*q,1) } }
for (y=int(hz);y<P;y++) for (x=0;x<W;x++) { t=(y-hz)/(P-hz); n=fbm(x/16,y/2.2)*.5+.72; px(x,y,mix(104,40,t)*n,mix(150,86,t)*n,mix(188,132,t)*n,1) }
for (i=0;i<9;i++) { x=h(i+4)*W; y=hz+2+h(i+14)*(P-hz-6); for (k=0;k<5;k++) { u=x+(h(i*5+k)-.5)*18; v=y+1+h(i*7+k)*3.4; line(x,y,u,v,1,220,240,252,.75); line(x,y+1,u,v+1,1,44,92,136,.4); x=u; y=v } }
np=int(W/6)
for (i=0;i<np;i++) {                                  # pines, heavier at the sides
    e=h(i+2); x=(i%2)?W-e*e*W*.36:e*e*W*.36; b=hz+2+h(i+9)*5; t=9+h(i+5)*13*P/66
    disc(x+3,b,5,1.2,70,116,156,.5); rect(x,b-2,x,b,60,50,54,1)
    for (y=int(b-t);y<b-1;y++) { q=(y-b+t)/t; w=(.4+q*4.2)*(.72+.42*((y-int(b-t))%4)/3)
        for (j=int(x-w+.5);j<=x+w;j++) { sn=vn(j*.8,y*.9+i)>.5-(j<x?.14:0)&&(y-int(b-t))%4<2; if (sn) px(j,y,200,218,238,1); else px(j,y,j<x?48:28,j<x?90:64,j<x?100:80,1) } } }
for (x=0;x<W;x++) { a=P-4-vn(x/13,2)*5-(e=(x/W-.5)*(x/W-.5)*26); for (y=int(a);y<P;y++) { t=(y-a)/8; below(x,y==int(a)?a:y,mix(236,130,t),mix(244,166,t),mix(255,208,t),y) } }
for (y=0;y<P;y++) for (x=0;x<W;x++) {                 # rime creeping in from the edges
    e=min(min(x,W-1-x)/(W*.13),min(y+2,P-y)/(P*.13)); if (e<1) { n=fbm(x/3,y/3)*1.3-e; if (n>0) px(x,y,190,216,240,min(.7,n*1.1)) } }
for (i=0;i<W/4;i++) { x=h(i+30)*W; u=x/W-.5; u=u<0?-u:u; l=(u<.36&&W>69)?3+h(i+40)*P*.07:4+h(i+40)*P*.32; w=.7+l*.09
    for (y=0;y<l;y++) { q=w*(1-y/l); for (j=int(x-q+.5);j<=x+q+.3;j++) px(j,y,j<x?236:142,j<x?248:196,255,j<x?.95:.85) } }
rect(0,0,W-1,1,240,248,255,1)
'

FZ=(); FZ_KEY=""

# six-armed crystals built from strokes, one fragment per growth stage
freeze_crystals() { # stage
    local st=$1 i n x y s save=$OUT g; OUT=""
    local at="7 40 92 34 50 78 86 70 14 72"
    set -- $at; i=0
    while [ $# -ge 2 ]; do
        x=$(( W * $1 / 100 )); y=$(( H * $2 / 100 )); shift 2; i=$(( i + 1 ))
        s=$(( st - i % 3 )); (( s > i % 2 + H / 11 )) && s=$(( i % 2 + H / 11 ))
        (( s < 1 )) && continue
        px_put "$y" "$x" "255;255;255" "✼"
        px_put "$y" $(( x + 1 )) "230;246;255" "${DASHES:0:s*2}"
        px_put "$y" $(( x - s * 2 )) "230;246;255" "${DASHES:0:s*2}"
        for (( n=1; n<=s; n++ )); do
            g="$(( 250 - n * 8 ));$(( 252 - n * 4 ));255"
            px_put $(( y - n )) $(( x - n )) "$g" "╲"; px_put $(( y - n )) $(( x + n )) "$g" "╱"
            px_put $(( y + n )) $(( x - n )) "$g" "╱"; px_put $(( y + n )) $(( x + n )) "$g" "╲"
            if (( n >= 2 && n < s )); then            # side branches
                px_put $(( y - n )) $(( x + n + 1 )) "$g" "─"; px_put $(( y - n )) $(( x - n - 1 )) "$g" "─"
                px_put $(( y + n )) $(( x + n + 1 )) "$g" "─"; px_put $(( y + n )) $(( x - n - 1 )) "$g" "─"
            fi
        done
    done
    FZ[$st]=$OUT; OUT=$save
}

scene_fail_freeze() {
    local f=$1 i x y st g n
    px_scene freeze "$ART_FREEZE"
    [ "$FZ_KEY" = "$BG_KEY" ] || { FZ=(); FZ_KEY=$BG_KEY; }
    # they grow, hold, and ease back
    st=$(( (f / 5) % 28 )); (( st > 14 )) && st=$(( 28 - st )); (( st > 6 )) && st=6; (( st < 1 )) && st=1
    [ -n "${FZ[$st]:-}" ] || freeze_crystals "$st"
    OUT+=${FZ[$st]}
    # snow at three depths: far flakes small, dim and slow
    for (( i=0; i<42; i++ )); do
        n=$(( i % 3 ))
        y=$(( 1 + (f * (n + 1) / 5 + i * 7 + i / 4) % (H - 1) ))
        ge_sin $(( f * 10 + i * 149 ))
        x=$(( 1 + (i * 37 + i*i*13 + f * n / 8 + SV * (n + 1) / 500) % W ))
        case $n in
            0) px_put "$y" "$x" "168;200;232" "·" ;;
            1) px_put "$y" "$x" "222;238;255" "•" ;;
            *) px_put "$y" "$x" "255;255;255" "❄" ;;
        esac
    done
    # spindrift streaming off the drifts, and a glint along the icicles
    for i in 0 1 2; do
        x=$(( (f * (3 + i) / 3 + i * 47) % (W + 24) - 20 ))
        ge_veil $(( H - 3 - i )) "$x" $(( 14 - i * 3 )) 244 250 255 $(( 46 - i * 12 ))
    done
    x=$(( (f * 2) % (W * 2) )); (( x < W )) && px_put $(( 1 + x % 3 )) $(( x + 1 )) "255;255;255" "✦"
    ge_fail "255 252 252" "18 44 84"
}

# A flooding basement: brick, old tide marks, a burst main jetting in from the
# left, a caged lamp and a ladder nobody is using on the right.
ART_FLOOD='
H=P/2+1; wl=2*(H-5)-1; lx=W*.86; ly=P*.2
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    b=int(y/4); j=(x+(b%2)*5)%10; n=.8+h(b*31+int((x+(b%2)*5)/10)*7)*.24+vn(x/1.5,y/1.5)*.14
    m=(y%4==3||j==0)?.62:(y%4==0?1.14:1); k=n*m*(1-.3*y/P)
    s=fbm(x/3,y/26); if (s>.5) k*=1-(s-.5)*1.5
    px(x,y,84*k,86*k,98*k,1) }
for (i=0;i<3;i++) { y=wl-5-i*i*3-i*4; for (x=0;x<W;x++) { u=y+vn(x/7,i)*1.8; px(x,u,150,146,120,.34-.08*i); for (j=1;j<4;j++) px(x,u+j,24,34,40,.2) } }
glow(lx,ly,W*.3,P*.62,150,112,50,.75)
for (k=0;k<2;k++) for (j=0;j<5;j++) {                 # mains: ceiling run, burst branch
    m=j==0?1.25:(j==1?1.5:(j==2?1.05:(j==3?.75:.45)))
    if (k==0) rect(0,2+j,W-1,2+j,92*m,82*m,74*m,1); else rect(0,int(P*.27)+j,int(W*.085),int(P*.27)+j,112*m,88*m,66*m,1) }
for (x=9;x<W;x+=26) { rect(x,1,x+2,7,126,112,98,1); rect(x+2,1,x+2,7,60,52,48,1) }
fy=int(P*.27); rect(3,fy-1,5,fy+5,134,104,78,1); rect(5,fy-1,5,fy+5,66,50,42,1)
for (j=0;j<5;j++) { u=int(W*.085)+h(j)*2; rect(int(W*.085),fy+j,u,fy+j,150,112,80,1); px(u+1,fy+j,30,24,26,1) }
line(lx,0,lx,ly-4,1,40,38,40,1); rect(lx-2,ly-4,lx+2,ly-3,70,68,70,1); ball(lx,ly,2.6,3,255,226,150,0,-1)
for (i=-3;i<=3;i+=3) line(lx+i,ly-3,lx+i*.7,ly+4,1,58,54,54,.9); rect(lx-3,ly+1,lx+3,ly+1,58,54,54,.8)
for (x=W-7;x<=W-3;x+=4) { rect(x,8,x,P-1,132,124,112,1); rect(x+1,8,x+1,P-1,30,30,36,.6) }
for (y=10;y<P;y+=4) { rect(W-6,y,W-4,y,140,132,118,1); rect(W-6,y+1,W-4,y+1,26,28,34,.6) }
for (y=wl;y<P;y++) for (x=0;x<W;x++) { t=(y-wl)/(P-wl); n=fbm(x/7+y*.3,y/1.7); c=n>.56?(n-.56)*150*(1-t):0; px(x,y,mix(26,10,t)+c,mix(82,30,t)+c*1.3,mix(126,64,t)+c*1.4,.88) }
'

FL_WAVE="▃▄▅▅▆▅▅▄▃▂▂▃▄▅▄▃▂▁▂▃"

scene_fail_flood() {
    local f=$1 i n x y r wl lo c bob
    px_scene flood "$ART_FLOOD"
    lo=$(( H - 5 ))
    ge_sin $(( f * 5 )); wl=$(( lo - SV * (H / 6 + 1) / 1000 )); (( wl < 4 )) && wl=4
    # the water above the painted low-tide line, lighter toward the surface
    for (( r=wl+1; r<=lo; r++ )); do
        n=$(( (r - wl) * 5 ))
        OUT+=$'\033['"$r;1H"$'\033[48;2;'"$(( 38 - n / 3 ));$(( 104 - n ));$(( 150 - n ))m$SPACES"
    done
    tile_of "$FL_WAVE" $(( W + 22 ))
    px_put "$wl" 1 "70;142;186" "${TILE:$(( f / 2 % 20 )):W}"
    # glints sliding on the swell, lamplight broken up beneath the lamp
    for (( i=0; i<9; i++ )); do
        x=$(( (i * 31 + f / (2 + i % 2)) % (W + 6) - 4 ))
        r=$(( wl + 1 + i % 2 )); n=$(( (r - wl) * 5 ))
        if (( r > lo )); then px_put "$r" "$x" "120;188;222" "▔▔▔"
        else put "$r" "$x" $'\033[38;2;120;188;222m\033[48;2;'"$(( 38 - n / 3 ));$(( 104 - n ));$(( 150 - n ))m" "▔▔▔"; fi
    done
    for (( r=wl+1, i=0; r<H && i<4; r++, i++ )); do
        ge_sin $(( f * 22 + i * 240 ))
        x=$(( W * 86 / 100 - 2 + SV / 260 )); n=$(( (r - wl) * 5 ))
        if (( r > lo )); then px_put "$r" "$x" "226;190;120" "━━"
        else put "$r" "$x" $'\033[38;2;255;214;130m\033[48;2;'"$(( 38 - n / 3 ));$(( 104 - n ));$(( 150 - n ))m" "━━"; fi
    done
    # the jet: a parabola from the break, thickening as it falls
    local px0=$(( W * 85 / 1000 + 3 )) py=$(( H * 27 / 100 + 1 )) t
    for (( t=0; t<26; t++ )); do
        y=$(( py + t * t / 34 )); (( y >= wl )) && break
        x=$(( px0 + t * 9 / 10 ))
        case $(( (t + 99999 - f) % 4 )) in 0) c="250;254;255";; 1) c="196;228;248";; *) c="132;186;222";; esac
        px_put "$y" "$x" "$c" "█▓"
        (( t > 8 && (t + f) % 3 == 0 )) && px_put $(( y + 1 )) $(( x - 1 )) "168;210;236" "▚"
        (( (t * 5 + f) % 7 == 0 )) && px_put $(( y - 1 )) $(( x + 1 )) "214;238;252" "·"
    done
    # where it lands
    for (( i=0; i<8; i++ )); do
        n=$(( (f + i * 5) % 9 ))
        (( n < 6 )) && px_put $(( wl - (n > 3 ? 6 - n : n) )) $(( x + 1 + (i % 2 ? n + i / 2 : -n - i / 2) )) "226;244;255" "•"
    done
    px_put "$wl" $(( x - 3 )) "240;250;255" "▄▅▆▇▆▅▄"
    # what is afloat: a crate, a plank, a drum, a lost duck
    for i in 0 1 2 3; do
        x=$(( (f * (2 + i % 3) / 12 + i * 37 + 24) % (W + 14) - 9 ))
        ge_sin $(( f * 20 + i * 230 )); bob=$(( SV > 520 ? 1 : 0 ))
        y=$(( wl - bob ))
        case $i in
            0) px_put $(( y - 1 )) "$x" "206;156;96" "▄▄▄▄▄▄"; px_put "$y" "$x" "150;104;60" "█▚█▚█▚" ;;
            1) px_put "$y" "$x" "172;126;78" "▄▄▄▄▄▄▄▄▖" ;;
            2) px_put $(( y - 1 )) "$x" "214;84;62" "▗▄▄▄▖"; px_put "$y" "$x" "150;52;44" "█████" ;;
            *) px_put $(( y - 1 )) $(( x + 1 )) "255;222;84" "▟●"; px_put $(( y - 1 )) $(( x + 3 )) "255;140;50" "▸"
               px_put "$y" "$x" "246;196;60" "▜██▛" ;;
        esac
    done
    # bubbles, and drips off the ceiling main
    for (( i=0; i<16; i++ )); do
        n=$(( H - wl > 1 ? H - wl : 1 )); y=$(( H - 1 - (f / 2 + i * 5) % n )); (( y <= wl )) && continue
        ge_sin $(( f * 22 + i * 200 )); x=$(( 1 + (i * 41 + i*i*7) % W + SV / 400 ))
        (( i % 3 )) && r="∘" || r="○"
        if (( y <= lo )); then n=$(( (y - wl) * 5 ))
            put "$y" "$x" $'\033[38;2;184;226;244m\033[48;2;'"$(( 38 - n / 3 ));$(( 104 - n ));$(( 150 - n ))m" "$r"
        else px_put "$y" "$x" "140;196;224" "$r"; fi
    done
    for (( i=0; i<12; i++ )); do
        x=$(( 2 + (i * 29 + i*i*5) % (W - 2) )); y=$(( 4 + (f * (2 + i % 3) / 3 + i * 9) % (wl > 5 ? wl - 3 : 1) ))
        px_put "$y" "$x" "190;226;250" "╿"
    done
    ge_fail "238 248 255" "10 26 54"
}

# Two server racks with the loom between them cut clean through. The cables
# sag out of each rack to a frayed end; the gap arcs and scorches the floor.
ART_WIRES='
H=P/2+1; fl_=P-7; rw=int(max(8,W*.17)); s=P/66
grad(0,P-1, 26,28,38, 40,38,50)
for (y=0;y<P;y++) for (x=0;x<W;x++) { n=vn(x/14,y/9)*.3-.12; px(x,y,n>0?80:0,n>0?86:0,n>0?110:0,n>0?n:-n) }
for (x=rw;x<W-rw;x+=int(W/8)) { rect(x,6,x,fl_,14,14,20,.8); rect(x+1,6,x+1,fl_,74,78,92,.35) }
rect(0,2,W-1,2,120,124,136,1); rect(0,3,W-1,4,66,68,78,1); rect(0,5,W-1,5,18,18,24,1)
for (x=2;x<W;x+=5) rect(x,3,x+1,4,24,24,30,1)
for (y=int(fl_);y<P;y++) for (x=0;x<W;x++) { t=(y-fl_)/7; g1=int((x-W/2)/(5+t*4)+200)%2; k=(g1?1:.82)*(1-.2*t); px(x,y,66*k,64*k,74*k,1) }
rect(0,fl_,W-1,fl_,110,108,120,.7)
glow(W/2,P*.76,W*.26,P*.3,60,84,130,.8)
for (y=int(fl_-9*s);y<P;y++) for (x=int(W*.36);x<W*.64;x++) { u=(x-W/2)/(W*.13); v=(y-fl_-1)/(9*s); q=1-sqrt(u*u+v*v)+(fbm(x/3,y/3)-.5)*.5; if (q>0) px(x,y,14,9,9,min(.9,q*1.7)) }
for (k=0;k<2;k++) { x0=k?W-rw:0; x1=x0+rw-1                      # racks
    rect(x0,6,x1,fl_+2,16,17,22,1); rect(k?x0:x1,6,k?x0:x1,fl_+2,112,118,132,1); rect(k?x0+1:x1-1,6,k?x0+1:x1-1,fl_+2,56,60,70,1)
    for (y=8;y<fl_-2;y+=5) { a=k?x0+3:x0+1; b=k?x1-1:x1-3; v=.8+h(y+k*9)*.45
        rect(a,y,b,y+3,48*v,52*v,64*v,1); rect(a,y,b,y,86*v,92*v,108*v,1); rect(a,y+3,b,y+3,20,22,28,1)
        for (x=a+6;x<b-1;x+=2) rect(x,y+1,x,y+2,18,20,26,.9); px(a+1,y+2,20,24,24,1); px(a+3,y+2,20,24,24,1) } }
split("226 236 70 206 96",cr," "); split("72 186 150 208 206",cg," "); split("62 66 226 218 120",cb," ")
gp=max(4,W*.075)
for (i=1;i<=5;i++) for (k=0;k<2;k++) {                          # the loom
    x0=k?W-rw-1:rw; x1=k?W/2+gp+h(i*3)*4:W/2-gp-h(i*5)*4; y0=P*(.20+i*.075); y1=P*(.62+i*.042)
    n=max(1,int(k?x0-x1:x1-x0)*2); for (j=0;j<=n;j++) { t=j/n; x=mix(x0,x1,t); y=mix(y0,y1,1-(1-t)*(1-t))+sin(t*3.14)*(3+i%3)*s
        px(x+1,y+2.5,8,8,12,.5); px(x,y-.5,min(255,cr[i]*1.12),min(255,cg[i]*1.12),min(255,cb[i]*1.12),1); px(x,y+.5,cr[i]*.55,cg[i]*.55,cb[i]*.55,1) }
    d=k?-1:1; px(x1+d,y1,236,160,90,1); px(x1+d*2,y1-1,220,130,70,1); px(x1+d*2,y1+1,220,130,70,1); px(x1+d*3,y1-2+i%3,180,100,60,.9)
    rect(k?x0:x0-1,y0-1,k?x0+1:x0,y0+1,150,154,160,1) }
'

scene_fail_wires() {
    local f=$1 i n x y r k c g gap cx arc yb
    px_scene wires "$ART_WIRES"
    cx=$(( W / 2 )); gap=$(( W * 75 / 1000 )); (( gap < 4 )) && gap=4
    # rack lights: link flicker on good units, slow red on dead ones
    local rw=$(( W * 17 / 100 )); (( rw < 8 )) && rw=8
    for (( i=0, y=8; y<2*H-13; y+=5, i++ )); do
        r=$(( (y + 2) / 2 + 1 ))
        for k in 0 1; do
            x=$(( k ? W - rw + 5 : 3 ))
            if (( (i * 3 + k) % 4 == 1 )); then
                (( (f / 6 + i) % 2 )) && c="255;64;54" || c="96;26;26"
            elif (( SIN[(f * (5 + i % 3) + i * 23 + k * 31) % 60] > 420 )); then c="96;240;150"
            else c="30;84;56"; fi
            px_put "$r" "$x" "$c" "•"
            (( (f / 3 + i * 7 + k) % 5 < 3 )) && px_put "$r" $(( x + 2 )) "255;190;80" "•"
        done
    done
    # smoke off the break, spreading as it lifts
    for (( i=0; i<7; i++ )); do
        n=$(( (f / 2 + i * 5) % 34 ))
        ge_sin $(( n * 26 + i * 130 ))
        ge_veil $(( H * 64 / 100 - n * H / 60 )) $(( cx - 3 - n / 3 + SV / 160 )) $(( 4 + n / 3 )) 150 154 172 $(( 40 - n ))
    done
    # the arc: a fresh path every frame it burns, with a halo on the ends
    arc=$(( f % 14 ))
    if (( arc < 5 )); then
        for k in 0 1; do
            y=$(( H * (65 + k * 14) / 100 + 1 )); yb=$y
            for i in -1 0 1; do ge_veil $(( y + i )) $(( cx - gap - 3 )) $(( gap * 2 + 7 )) 130 176 255 $(( (i ? 26 : 44) - arc * 5 )); done
            for (( x=cx-gap+2; x<=cx+gap-1; x++ )); do
                n=$(( y + (SIN[(x * 8 + arc * 23 + k * 31 + f) % 60] + SIN[(x * 19 + arc * 7) % 60]) * 3 / 2000 - 1 ))
                (( x > cx + gap - 3 )) && n=$y
                if   (( n < yb )); then px_put "$yb" "$x" "236;246;255" "╱"; yb=$(( yb - 1 ))
                elif (( n > yb )); then yb=$(( yb + 1 )); px_put "$yb" "$x" "236;246;255" "╲"
                else px_put "$yb" "$x" "200;226;255" "▁"; fi
            done
            px_put "$y" $(( cx - gap + 1 )) "255;255;255" "✸"; px_put "$y" $(( cx + gap )) "255;255;255" "✸"
        done
    fi
    # cut ends, cooling between strikes
    g=$(( arc < 8 ? 255 - arc * 14 : 150 ))
    for i in 1 2 3 4 5; do
        r=$(( H * (62 + i * 4) / 100 + 1 ))
        px_put "$r" $(( cx - gap )) "$g;$(( g * 6 / 10 ));60" "•"; px_put "$r" $(( cx + gap + 1 )) "$g;$(( g * 6 / 10 ));60" "•"
    done
    # sparks: thrown out, pulled down, skittering when they hit the floor
    for (( i=0; i<22; i++ )); do
        n=$(( (f + i * 7) % 18 )); k=$(( (i * 7) % 11 - 5 ))
        y=$(( H * 66 / 100 + n * n / 16 - (i % 3) * n / 4 )); (( y > H - 2 )) && y=$(( H - 2 - (n + i) % 2 ))
        x=$(( cx + (i % 2 ? gap : -gap) * (12 - n) / 14 + k * n / 5 ))
        (( n < 6 )) && c="▪" || c="·"
        px_put "$y" "$x" "255;$(( 244 - n * 9 ));$(( 170 - n * 9 ))" "$c"
    done
    ge_fail "255 238 222" "44 24 18"
}

# A dust front coming down on a stretch of dunes: the wall towers over the
# horizon with its lit billows, the sun a dull coin in it, a signpost and the
# fence already half under.
ART_SAND='
hz=P*.7
grad(0,hz+4, 172,118,66, 226,170,104)
glow(W*.93,P*.2,W*.3,P*.4,60,44,20,.8)
for (y=0;y<hz+4;y++) for (x=0;x<W;x++) {              # billows, lit from the sun side
    e=x/W; tp=P*(.02+.5*e*e)+sin(x/9)*2+vn(x/6,1)*8; if (y<tp-2) continue
    n=fbm(x/13,y/10+2); n2=fbm(x/13+.16,y/10+1.86); k=.72+n*.5+(n-n2)*3.2; d=clamp((y-tp+2)/5,0,1); t=y/hz
    px(x,y,mix(150,196,t)*k,mix(98,140,t)*k,mix(54,82,t)*k,d*.93) }
disc(W*.93,P*.2,4.6,4.4,250,214,140,.85); disc(W*.93,P*.2,3.4,3.2,255,234,176,.8)
for (k=0;k<3;k++) for (x=0;x<W;x++) {                 # dunes: crest line, lee in shadow
    u=x/W*(1.6+k*.5)+k*.37; v=u-int(u); a=v<.62?v/.62:1-(v-.62)/.38; a=a*a*(3-2*a); lee=v>=.62
    y0=hz+1+k*(P-hz)*.27-a*(4+k*1.6)*P/66
    for (y=int(y0);y<P;y++) { t=(y-y0)/(P-hz); q=sin(y*2.1+x*.32+sin(x/7)*2+k)*.06; z=clamp((v-(y-y0)*.011-.62)*9,0,1)*(v<.62?0:1)*clamp((1-v)*5,0,1)*clamp(1-(y-y0)/(13*P/66),0,1); m=1.04-.4*z-t*.22+q+vn(x,y)*.05; if (y<y0+1.2) m=lee?.85:1.22
        px(x,y,216*m,164*m,100*m,y<y0?1-(y0-y):1) } }
s=min(1.3,P/66); sx=int(W*.13); sy=hz+8*s             # signpost
disc(sx+7*s,sy+1,9*s,1.6,130,88,50,.5)
line(sx,sy-19*s,sx+1.5*s,sy,2,92,62,42,1); line(sx-1,sy-19*s,sx+.5*s,sy,1,142,102,68,1)
for (i=-7;i<=9;i++) { y=sy-16*s+i*.16; w=i>5?(9-i)*.8:3; rect(sx+i*s,y-w,sx+i*s,y+w,170,126,82,1); px(sx+i*s,y-w,212,168,116,1); px(sx+i*s,y+w,96,66,44,1); if (i>-5&&i<5) px(sx+i*s,y+(i%3?-.5:.5),92,60,40,.9) }
disc(sx+1,sy+1,5*s,2*s,220,170,106,1)
for (i=0;i<7;i++) { x=W*.66+i*W*.05; y=hz+6*s+i*1.1*s; t=(8-i*.75)*s; line(x+(i%2),y-t,x,y,2,96,66,46,1); px(x-.5+(i%2),y-t,170,128,88,1)
    if (i<6) { line(x,y-t*.7,x+W*.05,y+1.1*s-(t-.75*s)*.7,1,110,80,58,.9) } disc(x,y+1,3*s,1.3*s,214,164,100,1) }
'

GE_WEED_A=("▗▞▚▖" "▗▚▞▖"); GE_WEED_B=("▝▚▞▘" "▝▞▚▘")

scene_fail_sand() {
    local f=$1 i x y n c g gust k
    px_scene sand "$ART_SAND"
    ge_sin $(( f * 8 )); gust=$SV
    # gusts: long veils tearing across, more of them as the wind gets up
    for (( i=0; i<6; i++ )); do
        (( i > 3 && gust < 380 )) && continue
        n=$(( 12 + i % 3 * 7 )); y=$(( 2 + (i * 11 + f / 40) % (H - 3) ))
        x=$(( (f * (3 + i % 3) + i * 53) % (W + n * 2) - n ))
        ge_veil "$y" "$x" "$n" 246 204 142 $(( 16 + gust / 60 ))
    done
    # sand: streaks at three speeds
    for (( i=0; i<46; i++ )); do
        k=$(( i % 3 ))
        y=$(( 1 + (i * 3 + i / 5 + f / 6) % (H - 1) ))
        x=$(( (i * 23 + i*i*7 + f * (3 + k * 2)) % (W + 6) - 4 ))
        case $k in
            0) px_put "$y" "$x" "150;102;58" "·" ;;
            1) px_put "$y" "$x" "244;206;142" "╌" ;;
            *) px_put "$y" "$x" "255;228;174" "━" ;;
        esac
    done
    # sand smoking off the dune crests
    for (( i=0; i<6; i++ )); do
        n=$(( (f + i * 9) % 26 ))
        ge_veil $(( H * 70 / 100 + i % 3 * 3 - n / 12 )) $(( W * (i * 17 + 6) / 100 + n )) $(( 4 + n / 4 )) 255 222 164 $(( (26 - n) * 2 ))
    done
    # a loose board on the sign, slapping
    (( W >= 60 && H >= 20 )) && { (( f / 3 % 2 )) && c="▔▔▖" || c="▁▂▘"
        px_put $(( H * 70 / 100 )) $(( W * 13 / 100 + 3 )) "150;108;70" "$c"; }
    # tumbleweed: two bounces to a crossing, its shadow running under it
    x=$(( (f * 5 / 4) % (W + 24) - 8 )); ge_sin $(( (f * 40) % 480 )); n=$(( (SV - 500) * 4 / 500 ))
    y=$(( H - 3 ))
    ge_veil $(( y + 1 )) $(( x + n / 2 )) 4 90 56 30 $(( 46 - n * 7 ))
    k=$(( f / 2 % 2 ))
    px_put $(( y - 1 - n )) "$x" "142;100;54" "${GE_WEED_A[k]}"
    px_put $(( y - n )) "$x" "96;64;36" "${GE_WEED_B[k]}"
    ge_fail "255 246 226" "84 46 20"
}

# A seized gear train in a rusted housing. The wheels are painted too: a second
# pass over the same art draws them at each rotation step, and changing step
# swaps those rows into the painted layer, so sparks and smoke cross them freely.
ART_RUST='
grad(0,P-1, 74,54,48, 98,66,50)                       # Y0: the gear pass skips rows it never shows
for (y=Y0+0;y<P;y++) for (x=0;x<W;x++) { i=y*W+x; n=.72+fbm(x/6,y/6)*.55; R[i]*=n; G[i]*=n; B[i]*=n
    m=fbm(x/2.6+3,y/18); if (m>.5) px(x,y,164,80,30,(m-.5)*2.6); m=fbm(x/11,y/8+20); if (m>.58) px(x,y,120,122,120,(m-.58)*2.4) }
pw=int(max(18,W/4)); ph=int(max(14,P/3))
for (y=0;y<P;y+=ph) { rect(0,y,W-1,y,26,16,14,.9); rect(0,y+1,W-1,y+1,164,120,92,.4) }
for (x=pw;x<W-2;x+=pw) { rect(x,0,x,P-1,26,16,14,.9); rect(x+1,0,x+1,P-1,164,120,92,.35) }
for (y=3;y<P;y+=ph) for (x=3;x<W;x+=int(pw/3)) { px(x,y,190,150,120,1); px(x+1,y,140,104,84,1); px(x,y+1,30,18,16,.9); for (j=2;j<3+h(x*3+y)*9;j++) px(x,y+j,150,66,24,.55-j*.04) }
for (j=0;j<4;j++) { m=j==0?1.2:(j==1?1.45:(j==2?.9:.5)); rect(0,1+j,W-1,1+j,96*m,78*m,68*m,1) }
for (x=12;x<W;x+=30) { rect(x,0,x+2,5,140,112,94,1); rect(x+2,0,x+2,5,60,42,36,1) }
for (y=P-5;y<P;y++) for (x=0;x<W;x++) { t=(y-P+5)/5; n=.8+vn(x/2,y)*.4; px(x,y,mix(74,44,t)*n,mix(54,32,t)*n,mix(46,30,t)*n,1) }
for (i=0;i<W/3;i++) { x=h(i+11)*W; y=P-4+h(i+5)*3; px(x,y,190,150,116,.8); px(x+1,y,120,84,60,.8) }
for (i=0;i<5;i++) { x=W*(.38+i*.055); y=P-4-(i%2); rect(x,y,x+2,y+1,160,140,126,1); rect(x,y+2,x+2,y+2,40,26,22,.8) }
disc(W*.5,P-2,W*.09,1.6,20,14,16,.85)
'
ART_RUST_GEARS='
s=min(1.25,min(W/110,P/66))
split("0 .115 .64 12 14 1",ga," ")
gx[1]=W*.13; gy[1]=P*.62; gr[1]=11*s; gn[1]=14; gx[2]=gx[1]+17.5*s; gy[2]=gy[1]+9*s; gr[2]=7*s; gn[2]=9
gx[3]=W*.87; gy[3]=P*.58; gr[3]=12*s; gn[3]=15; gx[4]=gx[3]-18.2*s; gy[4]=gy[3]+10*s; gr[4]=7*s; gn[4]=9
ra=int(max(0,min(gy[1]-gr[1],gy[3]-gr[3])-4)/2); rb=int(min(P-1,max(gy[2]+gr[2],gy[4]+gr[4])+5)/2)
for (i=2*ra*W;i<2*(rb+1)*W;i++) { r0[i]=R[i]; g0[i]=G[i]; b0[i]=B[i] }
print ra+1, rb+1
for (st=0;st<4;st++) {
    for (i=2*ra*W;i<2*(rb+1)*W;i++) { R[i]=r0[i]; G[i]=g0[i]; B[i]=b0[i] }
    split("",hit)
    for (k=1;k<=4;k++) for (y=max(0,int(gy[k]-gr[k]-3));y<P&&y<=gy[k]+gr[k]+4;y++) for (x=max(0,int(gx[k]-gr[k]-3));x<W&&x<=gx[k]+gr[k]+4;x++) {
        u=x-gx[k]; v=y-gy[k]; q=sqrt(u*u+v*v); rr=gr[k]; if (q>rr+3.4) continue
        a=atan2(v,u)/6.2832+1; dir=(k==1||k==4)?1:-1; ph=dir*st*.2/gn[k]+(k%2?0:.03)
        z=(a+ph)*gn[k]; z-=int(z); tooth=z<.55; sp=(a+ph)*5+.2; sp-=int(sp); c=int(y/2)*W+x
        if (q>(tooth?rr+1.9:rr)) { if (!((c) in hit)&&q<rr+3) px(x,y,14,8,8,.35); hit[c]=1; continue }
        hit[c]=1
        if (q>rr*.36&&q<rr*.7&&sp>.38&&k%2) { px(x,y,16,10,10,.8); continue }
        m=.86-.3*(u+v)/rr/1.4; if (q>rr*.72&&q<rr*.82) m*=.7; if (q>rr) m*=1.12; if (q<rr*.36) m*=1.1
        n=fbm(q/2.2,(a+ph)*14+k*5); f1=clamp((n-.42)*2.6,0,.85)
        px(x,y,mix(156,172,f1)*m,mix(146,92,f1)*m,mix(138,48,f1)*m,1)
        if (q<rr*.16) px(x,y,34,24,24,1); else if (q<rr*.22) px(x,y,206,190,172,1)
    }
    for (r=ra;r<=rb;r++) { u=q=""
        for (x=0;x<W;x++) { i=2*r*W+x; j=i+W; a=q3(R[i])";"q3(G[i])";"q3(B[i]); b=q3(R[j])";"q3(G[j])";"q3(B[j])
            u=u q3((R[i]+R[j])/2)";"q3((G[i]+G[j])/2)";"q3((B[i]+B[j])/2)" "
            q=q (a==b?"":X "[38;2;" a "m") X "[48;2;" b "m" (a==b?" ":"▀") D }
        print u; print q }
}
'
RG=(); RG_KEY=""

rust_step() { # step
    local r i IFS
    # bgtable_reset clears this mark, so a repainted backdrop gets its gears back
    [ "${BGROW_R[900]:-}" = "$1" ] && return
    (( PX_ON && ${#RG[@]} > 1 )) || return
    IFS=' '; set -- "$1" ${RG[0]}
    i=$(( 1 + $1 * ($3 - $2 + 1) * 2 )); set -f
    for (( r=$2; r<=$3; r++, i+=2 )); do
        IFS=' ';     eval "PXC_$r=(\${RG[i]})"
        IFS=$'\037'; eval "PXG_$r=(\${RG[i+1]})"
        PX_SHOWN[r]=""
    done
    set +f; BGROW_R[900]=$1
}

rust_gears() {
    local raw IFS=$'\n'
    raw=$(LC_ALL=C awk -v W="$W" -v P=$(( 2 * (H - 1) )) -v E=$'\036' -v X=$'\033' -v D=$'\037' \
        "$PX_LIB BEGIN { PI=3.14159265; Y0=int(P*.58-min(1.25,min(W/110,P/66))*12)-6; $ART_RUST $ART_RUST_GEARS }" </dev/null)
    set -f; RG=($raw); set +f
}

scene_fail_rust() {
    local f=$1 i x y n k st jam c lum s
    px_scene rust "$ART_RUST"
    [ "$RG_KEY" = "$BG_KEY" ] || { rust_gears; RG_KEY=$BG_KEY; }
    # it grinds a few steps, sticks, judders back, and sticks again
    jam=$(( (f / 4) % 14 ))
    if (( jam < 4 )); then st=$jam; else st=3; fi
    (( jam >= 10 && jam < 13 && f / 2 % 2 )) && st=2
    rust_step "$st"
    # where the teeth have locked: heat, sparks on every judder, smoke
    s=$(( W * 60 < H * 200 ? W * 1000 / 110 : (2 * H - 2) * 1000 / 66 )); (( s > 1250 )) && s=1250
    for k in 0 1; do
        if (( k )); then x=$(( W * 87 / 100 - 12 * s / 1000 )); y=$(( (P_=(2*H-2)) * 58 / 200 + 4 * s / 1000 ))
        else             x=$(( W * 13 / 100 + 11 * s / 1000 )); y=$(( (2*H-2) * 62 / 200 + 4 * s / 1000 )); fi
        lum=$(( 200 + SIN[(f * 4 + k * 20) % 60] * 55 / 1000 ))
        px_put "$y" "$x" "$lum;$(( lum * 6 / 10 ));60" "▚"
        px_put $(( y + 1 )) $(( x + 1 )) "$lum;$(( lum / 2 ));40" "▞"
        if (( jam < 5 || (jam >= 10 && jam < 13) )); then
            for (( i=0; i<8; i++ )); do
                n=$(( (f + i * 3) % 9 ))
                px_put $(( y - n / 2 + n * n / 10 )) $(( x + (i % 2 ? n + i / 3 : -n - i / 3) )) "255;$(( 236 - n * 18 ));$(( 150 - n * 14 ))" "·"
            done
        fi
        for i in 0 1 2; do
            n=$(( (f / 2 + i * 7) % 20 )); ge_sin $(( n * 40 + i * 200 ))
            ge_veil $(( y - 2 - n / 2 )) $(( x - 2 - n / 6 + SV / 260 )) $(( 3 + n / 4 )) 176 164 156 $(( 38 - n ))
        done
    done
    # flakes of rust and drops of grease coming down the plate
    for (( i=0; i<22; i++ )); do
        y=$(( 3 + (f * (1 + i % 2) / 3 + i * 5) % (H - 4) ))
        ge_sin $(( f * 14 + i * 170 )); x=$(( 2 + (i * 31 + i*i*5) % (W - 3) + SV / 500 ))
        (( i % 3 )) && px_put "$y" "$x" "$(( 226 - i * 3 ));$(( 132 - i ));70" "·" || px_put "$y" "$x" "196;104;48" "▗"
    done
    # the drive belt, slack between the two lower wheels and swinging
    ge_sin $(( f * 14 )); lum=$SV; x=$(( W * 32 / 100 )); k=$(( W * 38 / 100 )); c=""; jam=-1
    for (( i=0; i<=k; i++ )); do
        n=$(( 2 * i - k + (lum - 500) * k / 9000 ))           # half rows of sag
        y=$(( (2 * H - 2) * 78 / 100 + (k * k - n * n) * (H / 5) / (k * k) ))
        if (( y != jam )) || (( i == k )); then
            [ -n "$c" ] && { (( jam % 2 )) && n="▄" || n="▀"
                px_put $(( jam / 2 + 1 )) "$x" "22;16;18" "${c//x/$n}"; }
            x=$(( W * 32 / 100 + i )); c=""; jam=$y
        fi
        c+=x
    done
    ge_fail "252 230 214" "50 22 16"
}

# Dusk over a tar seep: dead trees in sour haze, bones and a crate going under,
# and the last light lying in oily colours on the surface.
ART_TARPIT='
H=P/2+1; sf=2*int(H*.6); s=P/66
grad(0,sf, 48,40,44, 168,124,66)
for (y=0;y<sf;y++) for (x=0;x<W;x++) { n=fbm(x/17,y/5); if (n>.45) px(x,y,190,158,90,(n-.45)*1.3*y/sf) }
glow(W*.5,sf,W*.55,P*.34,90,58,14,.8)
for (x=0;x<W;x++) { a=sf-3-vn(x/8,1)*4-vn(x/2,2)*1.5; for (y=int(a);y<sf+1;y++) px(x,y,76,60,42,1) }
for (i=0;i<6;i++) {                                    # dead trees
    x=W*(i%2?.99-int(i/2)*.085:.02+int(i/2)*.075); t=(38-int(i/2)*8)*s; k=int(i/2)*13; b=sf+1; ln_=(h(i)-.5)*6
    for (y=0;y<t;y++) { u=y/t; w=(1-u)*2.6*s+.4; c=x+u*ln_+sin(u*5+i)*1.2; for (j=int(c-w);j<=c+w;j++) px(j,b-y,30+k+(j<c?12:0),24+k*.8+(j<c?8:0),24+k*.5,1) }
    for (j=0;j<6;j++) { u=.35+j*.11; c=x+u*ln_+sin(u*5+i)*1.2; d=j%2?1:-1; l=(9-j)*s; y=b-u*t; line(c,y,c+d*l*.6,y-l*.35,1,30+k,24+k*.8,24+k*.5,1); line(c+d*l*.6,y-l*.35,c+d*l,y-l*.95,1,30+k,24+k*.8,24+k*.5,1); line(c+d*l*.6,y-l*.35,c+d*l*1.1,y-l*.3,1,30+k,24+k*.8,24+k*.5,.8) } }
for (y=sf;y<P;y++) for (x=0;x<W;x++) {                 # tar: gloss bands, then oil film
    t=(y-sf)/(P-sf); n=fbm(x/19+sin(y/3)*.3,y/2.6); k=n>.5?(n-.5)*2.6*(1-t*.6):0
    px(x,y,mix(34,12,t)+k*104,mix(26,10,t)+k*76,mix(24,12,t)+k*44,1)
    f1=fbm(x/15+7,y/4+3); if (f1>.55) { z=(f1-.55)*34; px(x,y,96+80*sin(z),84+70*sin(z+2.1),104+80*sin(z+4.2),min(.24,(f1-.55)*2.6)) } }
rect(0,sf,W-1,sf,196,148,84,.5)
cx=W*.77; cy=sf+7*s                                    # crate, one corner up
for (y=0;y<11*s;y++) for (x=0;x<13*s;x++) { u=cx+x+y*.3; v=cy-y+x*.2; if (v>cy+1.5*s) continue; e=(x<1.2||y<1.2||x>11.6*s||y>9.6*s||int(y)%4==0); m=e?1.25:.82; px(u,v,132*m,94*m,56*m,1); px(u,v+.6,132*m,94*m,56*m,1) }
disc(cx+7*s,cy+2.4*s,10*s,1.6*s,16,12,13,1); disc(cx+7*s,cy+1.4*s,8*s,.8,120,90,56,.5)
bx=W*.44; by=sf+9*s                                    # ribs
for (i=0;i<6;i++) for (a=0;a<2.3;a+=.05) { r=(8.5-(i-2.5)*(i-2.5)*.55)*s; u=bx+i*4.2*s+cos(a)*r*.45; v=by-sin(a)*r; px(u,v,206,192,160,1); px(u+1,v,132,116,92,1) }
line(bx-3*s,by-1,bx+26*s,by,1,176,160,130,1); disc(bx+12*s,by+2,17*s,1.5*s,15,12,13,1); ball(bx-7*s,by-1.6*s,3.8*s,3*s,206,192,160,-1,-1); px(bx-8*s,by-2*s,24,18,18,1); px(bx-8*s+1,by-2*s,24,18,18,1); disc(bx-7*s,by+2*s,5*s,1.2*s,15,12,13,1)
'

scene_fail_tarpit() {
    local f=$1 i n x y ph c sf r IFS=' '
    px_scene tarpit "$ART_TARPIT"
    sf=$(( H * 60 / 100 + 1 ))
    # sour haze: banks sliding across in front of the trees
    for (( i=0; i<8; i++ )); do
        n=$(( 14 + i % 3 * 6 )); y=$(( i < 3 ? 2 + i : sf - 1 - i % 4 ))
        x=$(( (f * (1 + i % 3) / 5 + i * 43) % (W + n) - n ))
        ge_veil "$y" "$x" "$n" 186 166 104 $(( 18 + i % 3 * 6 ))
    done
    # the oil film creeping, a sliver of each colour at a time
    for (( i=0; i<15; i++ )); do
        y=$(( sf + 1 + (i * 5) % (H - sf - 1 > 0 ? H - sf - 1 : 1) ))
        x=$(( (i * 47 + i*i*7 + f / (3 + i % 3)) % (W + 8) - 6 ))
        case $(( (i + f / 40) % 4 )) in 0) c="136;92;160";; 1) c="78;136;128";; 2) c="176;132;70";; *) c="96;100;156";; esac
        px_put "$y" "$x" "$c" "╺━━━╸"
    done
    # bubbles: a dome swells with a highlight on it, bursts, leaves a ring
    for (( i=0; i<10; i++ )); do
        ph=$(( (f + i * 17) % 44 )); x=$(( 4 + (i * 41 + i*i*11) % (W - 10) ))
        y=$(( sf + 2 + (i * 3) % (H - sf - 2 > 0 ? H - sf - 2 : 1) ))
        if   (( ph < 10 )); then px_put "$y" "$x" "96;78;60" "▂"
        elif (( ph < 20 )); then px_put "$y" $(( x - 1 )) "92;74;56" "▗▄▖"
        elif (( ph < 32 )); then
            px_put $(( y - 1 )) $(( x - 1 )) "134;108;78" "▗▄▖"; px_put "$y" $(( x - 1 )) "66;52;44" "███"
            put $(( y )) $(( x - 1 )) $'\033[38;2;232;204;156m\033[48;2;66;52;44m' "▘"
        elif (( ph < 36 )); then
            px_put $(( y - 1 )) $(( x - 2 )) "190;162;116" "·˙ ˙·"; px_put "$y" $(( x - 2 )) "120;96;70" "╲▁ ▁╱"
        elif (( ph < 42 )); then n=$(( (ph - 34) / 2 ))
            px_put "$y" $(( x - n - 1 )) "112;90;66" "("; px_put "$y" $(( x + n + 1 )) "112;90;66" ")"
        fi
    done
    # the hand: goes down by degrees, grabbing, then heaves back up
    n=$(( (f / 8) % 12 )); n=$(( n < 9 ? n / 3 : 0 )); x=$(( W / 5 )); y=$(( sf + 4 )); (( y > H-1 )) && y=$(( H-1 ))
    (( f / 5 % 2 )) && c="▌▌▌▖" || c="▚▌▌▌"
    local arm=(" $c" " ▜██▛" "  ██" "  ██")
    for (( i=0; i<4-n; i++ )); do
        r=$(( y - 3 + n + i ))
        px_put "$r" "$x" "$(( 206 - i * 38 ));$(( 170 - i * 34 ));$(( 134 - i * 28 ))" "${arm[i]}"
    done
    px_put "$y" $(( x - 1 )) "124;96;66" "▁▁"; px_put "$y" $(( x + 5 )) "124;96;66" "▁▁"
    ge_fail "246 230 206" "34 24 20"
}

# ------------------------------------------------------ fail scene: meltdown ---

# A reactor panel past the redline: gauge bars climbing into the red and
# clipping at the top, a rising temperature readout, and warning lamps blinking
# out of phase behind the banner.

# ----------------------------------------------------- fail scene: quake ------

# The whole frame shaken off its axis: strata of rock split by a fault line that
# jolts left and right, dust shaking loose from the ceiling, and a seismograph
# trace scribbling along the top. The shake is a per-frame column offset applied
# to the strata, so the ground genuinely displaces instead of just flickering.

# ------------------------------------------------------ fail scene: acid -----

# Something corrosive eating through the panel: sickly green wash, drips running
# down and pooling at the bottom, and holes bubbling open in the surface.

# ------------------------------------------------- fail scene: deep freeze ----


# ------------------------------------------------------- fail scene: flood ----

# Water coming in: the level rises and falls on a slow swell, everything under
# it goes dark blue, a burst pipe jets across the wall, and debris bobs on the
# surface. The backdrop is static — only the waterline and what floats on it
# move — so the rising tide costs a handful of writes per frame.

# ------------------------------------------------------- fail scene: wires ----


# ------------------------------------------------------- fail scene: sandstorm -

# A haboob rolling over the site: the whole frame washes ochre on the gusts,
# sand streaks past almost horizontally, dunes creep along the bottom and a
# signpost stands half buried in it.

# ------------------------------------------------------- fail scene: rust -----


# ------------------------------------------------------ fail scene: tarpit ----


# ------------------------------------------------------ fail scene: derail ----


# --- small pixel sprites for the painted fail scenes -----------------------
#
# fpix_make NAME "rows": pixel art, one letter per pixel, two text rows to a
# terminal row, "." transparent. Compiled once into runs; fpix_draw replays
# them, clipped to rows lo..hi (a waterline, a snow line).
fpix_col() { # letter -> FC
    case $1 in
        W) FC="250;252;255" ;; w) FC="222;230;244" ;; v) FC="178;192;218" ;;
        u) FC="136;150;184" ;; K) FC="30;30;40" ;;    k) FC="54;54;68" ;;
        r) FC="150;44;40" ;;   R) FC="196;52;58" ;;   y) FC="255;214;120" ;;
        o) FC="214;122;50" ;;  g) FC="150;128;84" ;;  b) FC="104;72;48" ;;
        B) FC="66;46;34" ;;    G) FC="40;70;58" ;;    D) FC="28;50;44" ;;
        e) FC="58;84;44" ;;    E) FC="36;56;32" ;;    *) FC="200;200;200" ;;
    esac
}

fpix_make() { # name rows
    local IFS=$'\n' r n i a b t o k last run tok0 key
    local -a ln; ln=($2); IFS=' '; n=${#ln[@]}
    for (( r=0; r<n; r+=2 )); do
        a=${ln[r]}; b=${ln[r+1]:-${a//?/.}}; o=""; last=""; run=0; tok0=0
        for (( i=0; i<=${#a}; i++ )); do
            key="${a:i:1}${b:i:1}"
            if [ "$key" != "$last" ]; then
                if (( run )) && [ "$last" != ".." ]; then
                    t=${last:0:1}; k=${last:1:1}
                    if [ "$t" = "$k" ]; then fpix_col "$t"; o+="S:$tok0:$run:$FC:$FC "
                    elif [ "$t" = . ]; then fpix_col "$k"; o+="L:$tok0:$run:$FC:- "
                    elif [ "$k" = . ]; then fpix_col "$t"; o+="U:$tok0:$run:$FC:- "
                    else fpix_col "$t"; t=$FC; fpix_col "$k"; o+="S:$tok0:$run:$t:$FC "
                    fi
                fi
                last=$key; run=0; tok0=$i
            fi
            run=$(( run + 1 ))
        done
        eval "FPX_$1_$(( r / 2 ))=\$o"
    done
    eval "FPX_$1_N=$(( (n + 1) / 2 ))"
}

FPIX_U="▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀"
FPIX_L="▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄"
fpix_draw() { # name row col [lo hi]
    local n r y=$2 x=$3 lo=${4:-1} hi=${5:-$(( H - 1 ))} toks tok d w fg bg at end body IFS=' '
    eval "n=\${FPX_$1_N}"
    for (( r=0; r<n; r++, y++ )); do
        (( y < lo || y > hi )) && continue
        eval "toks=\$FPX_$1_$r"
        body=""; at=0; end=0
        for tok in $toks; do
            d=${tok#*:}; w=${d#*:}; fg=${w#*:}; bg=${fg#*:}; fg=${fg%%:*}
            d=$(( x + ${d%%:*} )); w=${w%%:*}
            # clip to the screen, and skip what the card will cover
            (( d < 1 )) && { w=$(( w + d - 1 )); d=1; }
            (( d + w - 1 > W )) && w=$(( W - d + 1 ))
            (( w < 1 )) && continue
            (( y >= FBT && y <= FBB && d >= FBL && d + w - 1 <= FBR )) && continue
            if (( d != end )); then
                [ -n "$body" ] && put_atom "$y" "$at" $(( end - at )) "$body"
                body=""; at=$d
            fi
            end=$(( d + w ))
            [ "$bg" = - ] && { if (( PX_ON )); then eval "bg=\${PXC_$y[d-1]}"; else bg="${BGROW_R[y]:-12};${BGROW_G[y]:-12};${BGROW_B[y]:-16}"; fi; }
            case $tok in L*) tok=${FPIX_L:0:w} ;; *) tok=${FPIX_U:0:w} ;; esac
            body+=$'\036[38;2;'"$fg"$'m\036[48;2;'"${bg}m$tok"
        done
        [ -n "$body" ] && put_atom "$y" "$at" $(( end - at )) "$body"
    done
}

# where the card will be, so sprites wholly behind it are not drawn at all:
# every one costs a segment on its row (see compose_frame)
FBT=0; FBB=-1; FBL=0; FBR=-1
fpix_box() { # banner top
    local n=${#ITEMS[@]} t=$1
    (( t < 1 )) && t=1
    if (( H >= 16 && W >= 78 )); then FBT=$(( t + 6 )); else FBT=4; fi
    (( n > 12 )) && n=12
    (( n > H - FBT - 3 )) && n=$(( H - FBT - 3 ))
    FBB=$(( FBT + n + 1 ))
    n=$(( W - 4 < 44 ? W - 4 : 44 )); FBL=$(( (W - n) / 2 + 1 )); FBR=$(( FBL + n - 1 ))
    (( n < 12 || FBB > H - 1 )) && FBB=-1
    return 0
}
fpix_put() { # row col "r;g;b" text
    (( $1 >= FBT && $1 <= FBB && $2 >= FBL && $2 + ${#4} - 1 <= FBR )) || px_put "$@"
}

# banner (or its one-line fallback) and the card under it
fpix_fail() { # top "r g b" "shadow r g b"
    local top=$1
    (( top < 1 )) && top=1
    if (( H >= 16 && W >= 78 )); then
        draw_big "$top" BANNER_FAIL $2 $3; top=$(( top + 6 ))
    else
        px_caption 2 "${2// /;}" "✗  BUILD FAILED"; top=4
    fi
    fail_details "$top"
}

# the art programs scale by the tighter of the two window sides; same here
fpix_scale() { # -> FS (1/1000ths), FP (pixel rows)
    FP=$(( 2 * (H - 1) )); FS=$(( FP * 1000 / 66 ))
    (( W * 1000 / 110 < FS )) && FS=$(( W * 1000 / 110 ))
    return 0
}

# ------------------------------------------------------ fail scene: derail ----

# A locomotive nose-down in the ballast, its wagons jackknifed behind it, the
# track buckled out of its bed. The wreck burns, steam screams out of the
# chimney up the left of the frame, and the signal beyond keeps flashing.
ART_DERAIL='
s=min(P/66,W/110); gy=P-int(9*s)-1
grad(0,gy,34,34,50,138,94,82)
for (y=0;y<gy;y++) for (x=0;x<W;x++) { n=vn(x/13+y/30,y/5)*.7+vn(x/5,y/3)*.3; if (n>.45) px(x,y,40,34,42,(n-.45)*1.1) }
for (x=0;x<W;x++) below(x,gy-11*s+sin(x*.06)*3*s+sin(x*.17+2)*s,72,58,70,gy)
for (i=0;i<W/3;i++) { x=h(i)*W; t=(5+h(i+40)*7)*s; y=gy-1; tri(x,y-t,x-1.8*s,y,x+1.8*s,y,44,38,48,1) }
glow(W*.27,gy,W*.34,P*.42,190,78,20,.75)
for (y=gy;y<P;y++) for (x=0;x<W;x++) {
    k=.62+.55*h(x*3.1+y*171); t=(y-gy)/(P-gy); px(x,y,(116-t*50)*k,(102-t*46)*k,(94-t*40)*k,1) }
for (x=int(W*.56);x<W;x+=5) rect(x,gy,x+2,gy+1,78,56,42,1)      # sleepers in place
rect(int(W*.55),gy-1,W,gy-1,196,190,186,1); rect(int(W*.55),gy,W,gy,92,84,84,.5)
for (k=0;k<2;k++) for (x=int(W*.33);x<W*.56;x++) {               # the buckled rails
    t=(W*.56-x)/(W*.23); y=gy-1-sin(t*PI*(1+k*.35))*(7-k*3)*s-t*t*3*s
    px(x,y,204-k*40,192-k*40,184-k*40,1); px(x,y+1,80,66,64,.7) }
for (i=0;i<8;i++) { x=W*(.33+h(i+5)*.24); y=gy+1+h(i)*5*s; a=h(i+9)*2-1; line(x,y,x+5*s,y+a*3*s,1,104,72,50,1) }
split("0.70 0.47 0.15",cx," "); split("-0.04 0.42 0.13",an," ");
for (q=1;q<=3;q++) {
    z=(q==3)?s*.88:s*.8; a=an[q]; ox=W*cx[q]; oy=gy-(q==3?-1.5:.4)*s
    for (y=int(oy-26*z);y<P;y++) for (x=int(ox-26*z);x<=ox+26*z;x++) {
        dx=(x-ox)/z; dy=(oy-y)/z; u=-(dx*cos(a)+dy*sin(a)); v=-dx*sin(a)+dy*cos(a)
        if (q<3) {                                               # wagons
            if (u*u<196 && v>3.5 && v<14) {
                k=.7+.03*v; m=int(u+40)%4==0?.72:1; if (v>12.8) { k=1.25; m=1 }
                if (u*u<9) m*=.6
                if (q==1) px(x,y,116*k*m,70*k*m,54*k*m,1); else px(x,y,86*k*m,92*k*m,84*k*m,1) }
            else if (u*u<210 && v>2.4 && v<=3.5) px(x,y,40,36,42,1)
            for (i=-1;i<=1;i+=2) for (j=-1;j<=1;j+=2) { d=(u-i*9-j*2.6)^2+(v-1.9)^2; if (d<4) px(x,y,d<.8?120:34,d<.8?112:32,d<.8?108:38,1) }
            continue }
        if (u>-6&&u<15&&v>6&&v<14.5) { k=.45+.95*(1-((v-11.6)/6)^2); if (u>12) k*=.62; if (int(u+30)%6==0) k*=1.35
            px(x,y,66*k,74*k,92*k,1) }
        if ((u-3)^2+(v-14.5)^2<7) px(x,y,196-(14-v)*20,150,72,1)  # brass dome
        if (u>9&&u<12.4&&v>14&&v<19) px(x,y,52,52,64,1)
        if (u>8.3&&u<13.1&&v>=18.4&&v<20) px(x,y,96,92,100,1)
        if (u>-16&&u<-6&&v>4&&v<18) px(x,y,58,64,82,1)
        if (u>-13.4&&u<-8.6&&v>10.5&&v<15.5) px(x,y,255,176,84,1)
        if (u>-17.4&&u<-4.8&&v>=18&&v<19.6) px(x,y,116,112,120,1)
        if (u>-16&&u<17&&v>3.4&&v<=6) px(x,y,146,46,42,1)
        if (u>15&&u<18&&v>1&&v<6.5) px(x,y,110,40,40,1)
        if (u>14.6&&u<16.6&&v>10&&v<13) px(x,y,255,240,190,1)
        for (i=-11;i<=5;i+=8) { d=sqrt((u-i)^2+(v-3)^2); if (d<3.9) px(x,y,d>2.9?122:(d<1?150:58),d>2.9?116:(d<1?140:28),d>2.9?120:(d<1?120:32),1) }
        if ((u-12)^2+(v-2)^2<5) px(x,y,96,90,98,1)
    } }
for (i=0;i<70;i++) { a=h(i); x=W*.15-16*s+(a-.45)*20*s; y=gy+1-h(i+80)*4*s*(1-a*.6); ball(x,y,1.3+h(i+7)*1.4,1+h(i+3),112,92,80,-1,-1) }
x=int(W-W/7); rect(x,gy-16*s,x+1,gy,52,48,56,1); rect(x-3,gy-19*s,x+4,gy-12*s,34,32,40,1); rect(x-2,gy,x+3,gy+1,70,64,66,1)
'

scene_fail_derail() {
    local f=$1 i n r x y g a lit gy sx sy px fl
    px_scene derail "$ART_DERAIL"
    fpix_box $(( (H - 3) / 2 - 6 ))
    fpix_scale
    gy=$(( FP - 9 * FS / 1000 - 1 ))
    # chimney mouth, from the same rotation the painting uses
    sx=$(( W * 15 / 100 - 11 * FS / 1000 )); sy=$(( (gy - 17 * FS / 1000) / 2 ))

    # steam: a hard jet at the chimney, billowing and greying as it climbs
    n=$(( sy > 2 ? sy : 2 ))
    for (( i=0; i<26; i++ )); do
        a=$(( (f * 2 / 3 + i * 7) % n )); y=$(( sy - a ))
        (( y < 1 )) && continue
        x=$(( sx + a / 4 + (i * 5 % 7 - 3) * (a + 3) / 14 + (${SIN[$(( (f + i*11) % 60 ))]} - 500) * a / 6000 ))
        g=$(( 236 - a * 130 / n ))
        case $(( i % 3 + (a > n/2 ? 3 : 0) )) in
            0) fpix_put "$y" "$x" "$g;$g;$(( g + 6 ))" "▗█▙" ;;
            1) fpix_put "$y" "$x" "$g;$g;$(( g + 6 ))" "▓▓▒" ;;
            2) fpix_put "$y" "$x" "$g;$g;$(( g + 6 ))" "▟▛" ;;
            3) fpix_put "$y" "$x" "$g;$g;$(( g + 6 ))" "░▒▒░" ;;
            *) fpix_put "$y" "$x" "$g;$g;$(( g + 6 ))" "░▒░" ;;
        esac
    done
    # fire under the jackknifed wagon and along the engine
    fl='▂▃▅▆▇▆▅▃▂'
    for (( i=0; i<18; i++ )); do
        a=${SIN[$(( (f * (5 + i % 3) + i * 17) % 60 ))]}
        x=$(( W * 25 / 100 + i * FS / 700 )); y=$(( gy / 2 + 1 ))
        fpix_put "$y" "$x" "255;$(( 120 + a / 8 ));40" "${fl:$(( 2 + a * 5 / 1000 )):1}"
        (( a > 420 )) && fpix_put $(( y - 1 )) "$x" "255;$(( 200 - i % 4 * 24 ));70" "${fl:$(( (a - 420) / 145 )):1}"
    done
    # sparks thrown up in arcs off the buckled rail
    for (( i=0; i<16; i++ )); do
        a=$(( (f + i * 5) % 18 ))
        x=$(( W * 36 / 100 + a * (i % 5 + 1) / 2 )); y=$(( gy / 2 + 1 - a * (18 - a) * (2 + i % 3) / 90 ))
        g=$(( 250 - a * 9 ))
        fpix_put "$y" "$x" "255;$g;$(( g / 3 ))" "${BLD_SPARK:$(( a > 12 ? 0 : (a > 6 ? 1 : 2) )):1}"
    done
    # the signal: two lamps taking turns
    px=$(( W - W/7 + 1 )); r=$(( (gy - 18 * FS / 1000) / 2 + 1 )); lit=$(( (f / 7) % 2 ))
    if (( lit )); then fpix_put "$r" "$px" "255;84;64" "██"; fpix_put $(( r + 2 )) "$px" "88;30;34" "██"
    else fpix_put "$r" "$px" "88;30;34" "██"; fpix_put $(( r + 2 )) "$px" "255;84;64" "██"; fi
    r=$(( r + lit * -2 + 2 ))
    fpix_put "$r" $(( px - 2 )) "210;60;50" "▒"; fpix_put "$r" $(( px + 3 )) "210;60;50" "▒"
    # ash drifting down through all of it
    for (( i=0; i<18; i++ )); do
        y=$(( 1 + (f / 3 + i * 7) % (H - 2) ))
        x=$(( 1 + (i * 37 + i*i*7 + f / 5) % W ))
        fpix_put "$y" "$x" "$(( 150 - i % 4 * 14 ));$(( 128 - i % 4 * 12 ));118" "·"
    done
    fpix_fail $(( (H - 3) / 2 - 6 )) "255 236 230" "50 24 26"
}

# ---------------------------------------------------- fail scene: avalanche ---

# Two peaks over a dark valley. The slab has let go along a fracture line and
# comes down as a rolling front of cloud, powder hanging above it, blocks
# bouncing ahead, and the pines go under one after another as it reaches them.
ART_AVALANCHE='
grad(0,P,30,40,72,128,146,184)
glow(W*.5,P*.5,W*.6,P*.5,60,50,60,.5)
for (x=0;x<W;x++) below(x,P*.42+fbm(x/9,3)*P*.2,96,112,150,P)
for (x=0;x<W;x++) {
    a=P*.13+max(x-W*.12,W*.12-x)*P/W*.95; b=P*.08+max(x-W*.89,W*.89-x)*P/W*1.02
    y0=min(min(a,b),P*.56)+(fbm(x/6,1)-.5)*9*P/66; pk=a<b?W*.12:W*.89
    for (y=int(y0);y<P;y++) {
        d=y-y0; n=fbm(x/7+y/9,y/7); g=vn((x-pk)/(3+d*.25)+20,d/16)
        c=x-pk; if (c<0) c=-c; c=min(1,c/(W*.30)); k=(x<pk+(g-.5)*d*.8)?1.02-c*.09:.74+c*.19; k+=(n-.5)*.22; k-=(y/P)*.08
        r=232*k; q=240*k; u=254*(k+.05)
        if (g>.66&&n>.42&&d>3&&y<P*.8) { e=.55+.5*h(x+y*31)*.5; r=88*e+k*24; q=84*e+k*24; u=100*e+k*24 }
        px(x,y,min(255,r),min(255,q),min(255,u),d<1?.6:1) } }
fy=int(P/3)+1
for (x=0;x<W;x++) { y=fy+(vn(x/6,9)-.5)*7; px(x,y-1,250,252,255,.8); px(x,y,54,62,92,.9); px(x,y+1,92,104,140,.7); px(x,y+2,140,152,184,.5) }
for (x=0;x<W;x++) below(x,P-5*P/66+sin(x*.07)*2,206,218,240,P)
s=P/66; x=int(W*.86); y=P-3*s
rect(x-5*s,y-6*s,x+5*s,y,86,58,44,1); for (i=0;i<4;i++) rect(x-5*s,y-6*s+i*2,x+5*s,y-6*s+i*2,66,44,36,1)
tri(x,y-13*s,x-8*s,y-6*s,x+8*s,y-6*s,238,244,255,1); rect(x-2*s,y-4*s,x,y-2*s,255,206,110,1); rect(x+2*s,y-13*s,x+3*s,y-9*s,96,70,60,1)
glow(x-1,y-2*s,9*s,7*s,120,84,20,.8)
'
fpix_make avlobe "....wWWWw....
..wWWWWWWWw..
.wWWWWWWWWWw.
wWWWWWWWWwwwv
wwWWWWWwwwwvv
vwwwwwwwwvvvu
.vvwwwvvvvvu.
..uvvvuuvvu.."
fpix_make avpine "...w...
...G...
..wGG..
..GGD..
.wGGGD.
..GGDD.
wGGGGDD
.GGGDD.
...B...
...B..."

scene_fail_avalanche() {
    local f=$1 i n r x y g frac front span
    px_scene avalanche "$ART_AVALANCHE"
    fpix_box $(( (H / 3) / 2 - 3 ))
    frac=$(( H / 3 )); span=$(( H - frac + 10 ))
    front=$(( frac + (f / 2) % span ))

    # pines: standing until the front is on them, then under it
    for (( i=0; i<7; i++ )); do
        case $i in 0) x=3;; 1) x=$(( W / 9 + 2 ));; 2) x=$(( W * 27 / 100 ));; 3) x=$(( W * 43 / 100 ));;
                   4) x=$(( W * 58 / 100 ));; 5) x=$(( W * 73 / 100 ));; *) x=$(( W - 8 ));; esac
        y=$(( H - 6 - (i * 5) % 4 - (i == 0 || i == 6 ? H / 6 : 0) ))
        (( front < y )) && fpix_draw avpine "$y" "$x"
    done
    # blocks of slab bouncing ahead of the front
    for (( i=0; i<14; i++ )); do
        n=$(( (f + i * 5) % 14 ))
        y=$(( front + 4 + i % 4 - n * (14 - n) / 20 ))
        x=$(( 1 + (i * 43 + i*i*7) % W ))
        (( y < frac )) && continue
        g=$(( 240 - i % 4 * 18 ))
        case $(( (f / 3 + i) % 3 )) in
            0) fpix_put "$y" "$x" "$g;$g;250" "▟▙" ;; 1) fpix_put "$y" "$x" "$g;$g;250" "▜▛" ;;
            *) fpix_put "$y" "$x" "$g;$g;250" "▐▌" ;;
        esac
    done
    # powder hanging over it, thinning as it rises
    for (( i=0; i<36; i++ )); do
        n=$(( (i * 5 + f / 3) % 8 )); y=$(( front - n ))
        x=$(( (i * 29 + i*i*11) % W + (${SIN[$(( (f*2 + i*13) % 60 ))]} - 500) / 200 ))
        g=$(( 250 - n * 9 ))
        if   (( n < 3 )); then fpix_put "$y" "$x" "$g;$g;255" "▒▓▒"
        elif (( n < 6 )); then fpix_put "$y" "$x" "$g;$g;255" "░▒░"
        else                   fpix_put "$y" "$x" "$g;$g;255" "░"; fi
    done
    # the front: a row of overlapping billows, each rolling on its own phase
    n=$(( W / 9 + 2 ))
    for (( i=0; i<n; i++ )); do
        x=$(( i * 9 - 5 + (${SIN[$(( (f * 2 + i * 23) % 60 ))]} - 500) / 300 ))
        y=$(( front + ${SIN[$(( (i * 17 + f / 4) % 60 ))]} / 380 ))
        fpix_draw avlobe "$y" "$x"
    done
    fpix_fail $(( frac / 2 - 3 )) "255 238 238" "110 24 40"
}

# --------------------------------------------------- fail scene: black hole ---

# The card hangs inside the shadow of a black hole. Light from the far side of
# the disc is bent into a ring round it, brighter where the matter comes toward
# us; the near side crosses in front below. Source code falls in from outside.
ART_HOLE='
cx=W/2; cy=P*.49; ry=P*.41; rx=min(W*.385,ry*1.6); yb=P*.79
grad(0,P,10,7,22,20,10,34)
for (y=0;y<P;y++) for (x=0;x<W;x++) { n=fbm(x/20,y/11); if (n>.48) px(x,y,84,40,104,(n-.48)*.9) }
for (i=0;i<W*P/90;i++) { k=60+h(i+7)^3*150; px(h(i)*W,h(i+500)*P,k,k,k+20,.6) }
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    u=(x-cx)/rx; v=(y-cy)/ry; d=sqrt(u*u+v*v); dop=1-.42*u
    if (d<.97) { px(x,y,3,1,6,1) } else {
        e=(d-1.03)/.035; k=exp(-e*e)*1.15*dop; o=exp(-(d-.97)/.13)*.62*dop
        ang=atan2(v,u); o*=.8+.4*vn(ang*7+20,d*16)
        if (v<-.3) { z=1-.45*min(1,(-.3-v)*2.5); k*=z; o*=z } i=y*W+x; R[i]+=255*k+220*o; G[i]+=226*k+104*o; B[i]+=168*k+34*o } }
for (x=0;x<W;x++) {
    w=(x-cx)/(W*.5); yc=yb-w*w*P*.09; th=(1-w*w)*P*.05+.4; dop=1-.45*w
    for (y=int(yc-th-2);y<=yc+th+2;y++) {
        d=(y-yc)/(th+.6); if (d*d>=1) continue
        k=(1-d*d)*dop*(.72+.5*vn(x/7,y*1.7)); hot=exp(-w*w*5)
        px(x,y,min(255,255*k),min(255,(130+100*hot)*k),min(255,(44+130*hot)*k),min(1,(1-d*d)*2)) } }
'
INFALL_TXT='fn impl let mut use pub mod ref dyn as in'

scene_fail_hole() {
    local f=$1 i n x y g a s w ph cx cy rx ry yb k
    px_scene hole "$ART_HOLE"
    fpix_box $(( H * 14 / 100 ))
    fpix_scale
    cx=$(( W / 2 + 1 )); cy=$(( FP * 49 / 100 )); ry=$(( FP * 41 / 100 ))
    rx=$(( W * 385 / 1000 )); (( rx > ry * 16 / 10 )) && rx=$(( ry * 16 / 10 ))
    yb=$(( FP * 79 / 100 ))

    # stars that twinkle, outside the ring
    for (( i=0; i<26; i++ )); do
        y=$(( 1 + (i * 5 + i / 4) % (H - 2) )); x=$(( 1 + (i * 17) % (W / 7 + 1) ))
        (( i % 2 )) && x=$(( W + 1 - x ))
        g=$(( 90 + ${SIN[$(( (f + i*19) % 60 ))]} * 160 / 1000 ))
        fpix_put "$y" "$x" "$g;$g;$(( g + 5 ))" "·"
    done
    # knots of matter going round the bent ring, slower on the far side
    for (( i=0; i<30; i++ )); do
        a=$(( (i * 20 + f * (2 + i % 2)) % 600 )); n=$(( a / 10 ))
        k=$(( 1040 + i % 3 * 45 ))
        x=$(( cx + (${SIN[$(( (n + 15) % 60 ))]} - 500) * rx * k / 500000 ))
        y=$(( (cy + (${SIN[$n]} - 500) * ry * k / 500000) / 2 + 1 ))
        g=$(( 250 - i % 3 * 50 - (x > cx ? 40 : 0) ))
        case $(( i % 3 )) in
            0) fpix_put "$y" "$x" "255;$g;$(( g * 3 / 4 ))" "▬" ;;
            1) fpix_put "$y" "$x" "255;$(( g - 30 ));110" "▪" ;;
            *) fpix_put "$y" "$x" "255;$(( g - 60 ));60" "·" ;;
        esac
    done
    # the near side of the disc, streaming across the front
    for (( i=0; i<34; i++ )); do
        x=$(( (i * 29 + i*i*3 + f * (3 + i % 3) / 2) % (W + 6) - 2 ))
        w=$(( (x - W/2) * 200 / W ))
        y=$(( (yb - w * w * FP * 9 / 1000000 + (i % 5 - 2) * (10000 - w * w) * FP / 5000000) / 2 + 1 ))
        g=$(( 255 - (w < 0 ? -w : w) - i % 4 * 18 ))
        case $(( i % 3 )) in
            0) fpix_put "$y" "$x" "255;$g;$(( g * 2 / 3 ))" "━━━" ;;
            1) fpix_put "$y" "$x" "255;$(( g - 40 ));90" "──" ;;
            *) fpix_put "$y" "$x" "255;250;225" "╸" ;;
        esac
    done
    # the polar jets, above and below
    for (( n=0; n<H/8; n++ )); do
        g=$(( 150 + ${SIN[$(( (f * 5 + 60 * 9 - n * 13) % 60 ))]} / 10 ))
        fpix_put $(( (cy - ry) / 2 - n )) "$cx" "$(( g / 2 ));$g;255" "┃"
        fpix_put $(( (cy + ry) / 2 + 3 + n )) "$cx" "$(( g / 2 ));$g;255" "┃"
    done
    # source falling in from the edges, torn shorter and redder as it goes
    set -- $INFALL_TXT
    for (( i=0; i<12; i++ )); do
        ph=$(( (f + i * 17) % 60 )); s=$1; shift; set -- "$@" "$s"
        ph=$(( ph * ph / 60 )); w=$(( cx - rx - 1 ))
        y=$(( 2 + (i * 11) % (H - 4) + (H / 2 - (2 + (i * 11) % (H - 4))) * ph / 140 ))
        if (( i % 2 )); then x=$(( 1 + ph * w / 60 )); else x=$(( W - 2 - ph * w / 60 )); fi
        g=$(( 255 - ph * 2 )); n=$(( 3 - ph / 22 ))
        fpix_put "$y" "$x" "255;$(( g - 40 ));$(( g - 110 ))" "${s:0:n}"
    done
    fpix_fail $(( H * 14 / 100 )) "255 240 222" "70 26 12"
}

# ------------------------------------------------------ fail scene: locusts ---

# A plague over a small farm: a choked sun, a barn, a wind pump still turning,
# furrows running to the horizon. The crop stands ahead of the swarm and is
# gone behind it.
ART_LOCUSTS='
hz=int(P*.70); s=min(P/66,W/110)
grad(0,hz,62,44,28,196,148,78)
for (y=0;y<hz;y++) for (x=0;x<W;x++) { n=fbm(x/19+y/25,y/6); px(x,y,n>.5?226:44,n>.5?178:30,n>.5?98:18,(n>.5?n-.5:.5-n)*1.0) }
sx=W*.12; sy=P*.17; glow(sx,sy,W*.26,P*.36,150,90,24,.9); disc(sx,sy,6*s,6*s,240,190,104,.85)
for (x=0;x<W;x++) below(x,hz-3*s-fbm(x/14,5)*5*s,146,106,60,hz)
for (y=hz;y<P;y++) for (x=0;x<W;x++) {
    t=(y-hz)/(P-hz); u=(x-W*.5)/(.10+t*.9); k=.80+.30*sin(u*.62)-t*.18+(h(x*7+y*131)-.5)*.09
    px(x,y,142*k,102*k,58*k,1) }
x=W*.90; y=hz+1                                          # barn, lit from the sun side
rect(x-9*s,y-10*s,x+7*s,y,104,44,32,1); for (i=x-9*s;i<x+7*s;i+=3) rect(i,y-10*s,i,y,84,34,26,1)
rect(x+3*s,y-10*s,x+7*s,y,66,30,26,1)
for (i=0;i<7*s;i++) rect(x-10*s+i*1.1,y-10*s-i,x+8*s-i*1.1,y-10*s-i,82-i*2,62-i*2,52-i,1)
rect(x-5*s,y-7*s,x,y,46,24,20,1); line(x-5*s,y-7*s,x,y,1,140,96,70,1); line(x,y-7*s,x-5*s,y,1,140,96,70,1)
x=W*.115; y=hz+2                                         # wind pump
for (i=0;i<2;i++) line(x+(i?-1:1)*4*s,y,x,y-20*s,1,66,48,34,1)
for (i=1;i<4;i++) line(x-i*s,y-20*s+i*5*s,x+i*s,y-20*s+i*5*s,1,66,48,34,1)
line(x,y-20*s,x+6*s,y-20*s,1,66,48,34,1); rect(x+6*s,y-22*s,x+8*s,y-19*s,92,64,42,1)
rect(0,hz+2,W,hz+2,80,56,36,.8)
for (i=1;i<W;i+=7) rect(i,hz,i,hz+4,74,52,34,1)
rect(0,hz+1,W,hz+1,96,68,44,.6)
for (i=0;i<W*.6;i++) { t=h(i+9); y=hz+5+t*t*(P-hz-5); px(h(i)*W,y,176,134,78,.7) }
'
LOCUST_L=("▚▖" "▞▘" "▀▖" "▄▘")

scene_fail_locusts() {
    local f=$1 i n x y g hz front span a wx wy
    px_scene locusts "$ART_LOCUSTS"
    fpix_box $(( H * 70 / 300 - 2 ))
    fpix_scale
    hz=$(( FP * 70 / 100 / 2 + 1 )); span=$(( H - hz - 2 )); (( span < 1 )) && span=1
    front=$(( (f * 3 / 2) % (W + 60) - 10 ))

    # the pump wheel
    wx=$(( W * 115 / 1000 + 1 )); wy=$(( (FP * 70 / 100 + 2 - 20 * FS / 1000) / 2 + 1 ))
    for (( i=0; i<8; i++ )); do
        a=$(( (i * 15 / 2 + f) % 60 ))
        for n in 1 2 3; do
            x=$(( wx + (${SIN[$(( (a + 15) % 60 ))]} - 500) * n * 23 / 10000 )); y=$(( wy + (${SIN[$a]} - 500) * n * 11 / 10000 ))
            (( n == 2 || i % 2 )) || continue
            fpix_put "$y" "$x" "70;50;36" "▪"
        done
    done
    # the crop, standing ahead of the front only; heads nod in the wind
    for (( i=0; i<64; i++ )); do
        n=$(( (i * 7 + i / span) % span )); y=$(( hz + 2 + n ))
        x=$(( 1 + (i * 31 + i*i*3) % W ))
        (( x < front || y > H-1 )) && continue
        a=$(( ${SIN[$(( (f * 2 + x) % 60 ))]} > 640 ))
        fpix_put "$y" "$x" "$(( 150 - n * 3 ));$(( 160 - n * 4 ));56" "▐▖"
        (( n > 0 )) && fpix_put $(( y - 1 )) $(( x + a )) "240;204;92" "▟▖"
    done
    # the dark heart of the swarm, streaming in ragged ropes
    for (( i=0; i<44; i++ )); do
        y=$(( 1 + (i * 5 + f / 3) % (H - 2) ))
        x=$(( front - i % 4 * 5 + (${SIN[$(( (y * 7 + i % 4 * 13 + f) % 60 ))]} - 500) / 90 ))
        n=$(( i % 3 ))
        case $n in 0) fpix_put "$y" "$x" "58;38;22" "▒▓▒" ;; 1) fpix_put "$y" "$x" "66;46;26" "░▒▒░" ;; *) fpix_put "$y" "$x" "50;34;20" "▚▞▖" ;; esac
    done
    # single locusts, wings beating, thick at the front and trailing off
    for (( i=0; i<70; i++ )); do
        x=$(( front + 8 - (i * 7 + i*i*3) % (W * 2 / 3 + 20) + (${SIN[$(( (f*3 + i*11) % 60 ))]} - 500) / 200 ))
        y=$(( 1 + (i * 5 + i/3 + f / 2) % (H - 2) + (${SIN[$(( (f*4 + i*17) % 60 ))]} - 500) / 400 ))
        (( x < 1 )) && x=$(( x + W + 30 ))
        g=$(( i % 5 * 16 ))
        if (( i % 3 )); then fpix_put "$y" "$x" "$(( 44 + g ));$(( 28 + g ));$(( 14 + g / 2 ))" "${LOCUST_L[$(( (f + i) % 4 ))]}"
        else fpix_put "$y" "$x" "$(( 70 + g ));$(( 50 + g ));26" "·"; fi
    done
    fpix_fail $(( H * 70 / 300 - 2 )) "255 238 200" "60 32 14"
}

# ------------------------------------------------------- fail scene: sinking --

# A liner going down by the head at night: her stern stands out of the water
# at the left, lights still burning, sliding under a little at a time while a
# boat pulls away and a parachute flare lights the clouds and the sea.
ART_SINKING='
hz=int(P*.76); fx=W*.83; fy=P*.14; s=min(P/66,W/110)
grad(0,hz,14,14,30,74,48,68)
for (y=0;y<hz;y++) for (x=0;x<W;x++) {
    n=fbm(x/15,y/6); u=(x-fx)/(W*.30); v=(y-fy)/(P*.42); d=exp(-(u*u+v*v))
    k=max(0,n-.36)*1.9*(1-y/hz*.65); px(x,y,62+190*d,54+120*d,74+80*d,min(1,k)) }
glow(fx,fy,W*.24,P*.36,190,110,70,.85)
for (x=0;x<W;x++) { a=(x-W*.60)/(8*s); if (a<0) a=-a; if (a<1) below(x,hz-(1-a)*7*s-h(x)*2,92,96,128,hz) }
grad(hz,P,30,42,70,8,12,26)
for (y=hz;y<P;y++) for (x=0;x<W;x++) {
    t=(y-hz)/(P-hz); n=vn(x/(3+t*7),y*1.3+h(y)*9); u=(x-fx)/(W*(.05+t*.12)); d=exp(-u*u)
    if (n>.58) px(x,y,54+190*d,74+110*d,108+30*d,(n-.5)*1.5*(1-t*.4)); else px(x,y,220,130,80,d*.16) }
rect(0,hz,W,hz,104,84,104,.6)
glow(W*.10,hz+2,12*s,4*s,120,130,150,.5)
'
fpix_make sinkship "......gg.gg.....
.......ggg......
......RRKkk.....
.....RRRKkkk....
....rRRKKKkkw...
....rRRKKKKkw...
...rRRKKyKKkww..
...rRRKKKKKkwW..
...rRRKKyKKkwWw.
...rRRKKKKKkwyW.
..rRRKKKyKKkwWWw
..rRRKKKKKKkwyWw
..rRRKKKyKKkwWWooo
..rRRKKKKKKkwyWoooK
..rRRKKKyKKkwWWoooK
..rRRKKKKKKkwyWw
..rRRKKKyKKkwWWw
..rRRKKKKKKkwyWw
..rRRKKKyKKkwWWooo
..rRRKKKKKKkwyWoooK
..rRRKKKyKKkwWWoooK
..rRRKKKKKKkwyWw
..rRRKKKyKKkwWWw
..rRRKKKKKKkwyWw
..rRRKKKyKKkwWWw
..rRRKKKKKKkwyWw"
fpix_make sinkboat "...o....y....o..
..kkk..kkk..kkk.
wBBBBBBBBBBBBBBw
.wbbbbbbbbbbbbw.
...BBBBBBBBBB..."

scene_fail_sinking() {
    local f=$1 i n x y g a wl cyc top sx fx fy
    px_scene sinking "$ART_SINKING"
    fpix_box $(( H/2 - 9 ))
    fpix_scale
    wl=$(( FP * 76 / 100 / 2 + 1 ))
    cyc=$(( (f / 2) % 150 ))                    # 120 to go under, then only sea
    top=$(( wl - 13 + cyc * 14 / 120 )); sx=$(( W * 3 / 100 + 1 + (f / 11) % 2 ))

    # the flare, swinging under its parachute, smoke curling off it
    fx=$(( W * 83 / 100 + (${SIN[$(( (f*2) % 60 ))]} - 500) / 200 )); fy=$(( FP * 14 / 200 + 1 + (f / 9) % 2 ))
    for (( n=1; n<=5; n++ )); do
        fpix_put $(( fy + n )) $(( fx + (${SIN[$(( (f*2 + n*9) % 60 ))]} - 500) * n / 1300 )) "$(( 190 - n * 16 ));$(( 130 - n * 10 ));$(( 116 - n * 6 ))" "░"
    done
    g=$(( 206 + ${SIN[$(( (f * 7) % 60 ))]} * 49 / 1000 ))
    fpix_put $(( fy - 2 )) $(( fx - 2 )) "206;186;190" "▗▄▄▄▖"
    fpix_put $(( fy - 1 )) $(( fx - 1 )) "170;150;160" "╲ ╱"
    fpix_put "$fy" $(( fx - 1 )) "255;$g;150" "▒█▒"

    # swell: short bright strokes, each band at its own pace
    for (( i=0; i<32; i++ )); do
        n=$(( i % (H - wl > 1 ? H - wl - 1 : 1) )); y=$(( wl + 1 + n ))
        x=$(( 1 + (i * 37 + i*i*5 + f * (1 + n % 3) / 4) % W ))
        a=$(( x - W * 83 / 100 )); (( a < 0 )) && a=$(( -a ))
        if (( a < W / 14 + n * 2 )); then fpix_put "$y" "$x" "255;$(( 190 - n * 8 ));120" "▂▂"
        else fpix_put "$y" "$x" "$(( 92 - n * 5 ));$(( 116 - n * 6 ));$(( 156 - n * 7 ))" "~─~"; fi
    done

    (( cyc < 126 )) && fpix_draw sinkship "$top" "$sx" 1 $(( wl - 1 ))
    # white water where she goes in
    a=$(( cyc < 126 ? 0 : (cyc - 126) / 4 ))
    for (( i=0; i<14; i++ )); do
        n=$(( (f / 2 + i * 5) % 9 )); x=$(( sx + a + (i * 7 + f / 5) % (17 - a) ))
        g=$(( 236 - n * 8 ))
        case $(( n / 3 )) in
            0) fpix_put $(( wl + i % 2 )) "$x" "$g;$g;248" "▄" ;;
            1) fpix_put $(( wl + i % 2 )) "$x" "$g;$g;248" "○" ;;
            *) fpix_put $(( wl - i % 2 )) "$x" "$g;$g;248" "∘" ;;
        esac
    done
    # the boat pulling away, and what floated off
    x=$(( W * 70 / 100 + (f / 14) % (W * 12 / 100 + 1) )); y=$(( wl + (f / 12) % 2 ))
    fpix_draw sinkboat "$y" "$x"
    case $(( (f / 6) % 3 )) in 0) n="╲";; 1) n="│";; *) n="╱";; esac
    fpix_put $(( y + 2 )) $(( x + 4 )) "214;190;150" "$n"; fpix_put $(( y + 2 )) $(( x + 10 )) "214;190;150" "$n"
    for (( i=0; i<7; i++ )); do
        y=$(( wl + 1 + i % 3 + (${SIN[$(( (f * 2 + i * 13) % 60 ))]} > 500) ))
        x=$(( W / 5 + (i * 23 + f / 6) % (W / 2) ))
        if (( i % 3 )); then fpix_put "$y" "$x" "$(( 150 - i * 8 ));$(( 104 - i * 6 ));66" "▄▄"
        else fpix_put "$y" "$x" "240;120;90" "◍"; fi
    done
    fpix_fail $(( H/2 - 9 )) "255 230 226" "56 20 34"
}

# --------------------------------------------------------- fail scene: swamp --

# Dead trees leaning over black water under a sick moon, moss hanging off the
# branches, a rowing boat gone down by the stern. Gas breaks the surface, mist
# crawls, and something with two eyes is watching.
ART_SWAMP='
wl=int(P*.60); s=min(P/66,W/110)
grad(0,wl,16,26,20,76,96,62)
mx=W*.86; my=P*.16; glow(mx,my,W*.30,P*.46,90,104,44,.9); disc(mx,my,5*s,5*s,206,216,146,.9); disc(mx-1.5*s,my-s,1.4*s,1.2*s,176,188,120,.6)
for (y=0;y<wl;y++) for (x=0;x<W;x++) { n=fbm(x/17,y/7); if (n>.45) px(x,y,24,36,26,(n-.45)*1.5) }
for (i=0;i<W/3.2;i++) { x=h(i)*W; w=.6+h(i+60)*1.2; for (y=0;y<wl;y++) for (k=0;k<w;k++) px(x+k+sin(y*.12+i)*1,y,58,74,52,.42) }
grad(wl,P,44,66,38,10,20,14)
for (y=wl;y<P;y++) for (x=0;x<W;x++) {
    t=(y-wl)/(P-wl); n=vn(x/(4+t*9),y*.9); if (n>.6) px(x,y,96,122,58,(n-.6)*1.5*(1-t*.6))
    u=(x-mx)/(W*(.03+t*.05)); px(x,y,170,184,110,exp(-u*u)*.30*(.5+n)) }
split("0.07 0.97 0.25 0.74",tx," "); split("5.5 6 2.4 2.8",tw," "); split("0.05 -0.05 0.03 -0.04",ln," ")
for (q=4;q>=1;q--) {                                         # trunks, far ones first
    d=(q>2)?1:0; ba=wl+(d?1:8*s); x0=W*tx[q]
    for (y=0;y<ba;y++) {
        t=y/ba; w=tw[q]*s*(.55+t*.4+(t>.82?(t-.82)*5:0)); xc=x0+ln[q]*(ba-y)*1.2+sin(y*.13+q)*1.2
        for (x=int(xc-w);x<=xc+w;x++) { k=(x-xc)/w; g=1.05+k*.5*(q==2?-1:1)+(vn(x*1.3,y/5)-.5)*.7
            if (d) px(x,y,50*g,62*g,46*g,.9); else px(x,y,64*g,56*g,42*g,1) }
        if (y<P-ba) for (x=int(xc-w);x<=xc+w;x++) px(x,ba+(ba-y)*.55,16,26,18,.5)
    }
    m=ln[q]>0?1:-1
    for (i=0;i<4;i++) { y=ba*(.16+i*.17); xc=x0+ln[q]*(ba-y)*1.2; l=(15-i*2.5)*s*(d?.6:1); z=(i%2)?-m:m; if (d) { r=50;g=62;u=46 } else { r=58;g=50;u=38 }
        line(xc,y,xc+z*l*.6,y-3*s,d?1:2,r,g,u,1); line(xc+z*l*.6,y-3*s,xc+z*l,y-1*s,1,r,g,u,1); line(xc+z*l*.55,y-3*s,xc+z*l*.8,y-7*s,1,r,g,u,1)
        if (!d) for (j=2;j<l;j+=2) { b=(2+h(i*9+j+q)*6)*s; for (k=0;k<b;k++) px(xc+z*j,y-2*s*min(1,j/(l*.6))+k,92,112,64,.75-k/b*.4) } }
}
for (x=0;x<W;x++) { b=(2+fbm(x/5,8)*9)*s; for (y=0;y<b;y++) px(x,y,12,24,14,1); px(x,b,30,52,26,.8) }
x=W*.62; y=P-7*s                                             # the boat
for (i=-9*s;i<=9*s;i++) { b=y-(i+9*s)*.36; a=1-(i/(9.4*s))^2; for (k=0;k<4.5*s*sqrt(max(0,a));k++) if (b+k<y+1.5*s) px(x+i,b+k,k<1?150:98-k*8,k<1?122:72-k*6,k<1?82:46-k*4,1) }
rect(x-10*s,y+1.5*s,x+7*s,y+1.5*s,120,146,84,.5)
for (i=0;i<16;i++) { x=h(i+3)*W; y=wl+5+h(i+20)*(P-wl-7); disc(x,y,(1.6+h(i)*2)*s,.9*s,74,120,52,.95); px(x+1,y,28,48,26,1); if (i%5==0) px(x,y-1,226,170,196,1) }
for (i=0;i<34;i++) { x=(i%2?W*(.80+h(i)*.2):W*h(i)*.24); y=P-h(i+7)*5; b=(6+h(i+40)*9)*s; line(x,y,x+(h(i+2)-.5)*4,y-b,1,58,84,40,1); if (i%3==0) line(x+(h(i+2)-.5)*4,y-b-2*s,x+(h(i+2)-.5)*4,y-b,1,112,72,42,1) }
'

scene_fail_swamp() {
    local f=$1 i n x y g a wl span lx ly
    px_scene swamp "$ART_SWAMP"
    fpix_box $(( H/2 - 9 ))
    wl=$(( (H - 1) * 60 / 100 + 1 )); span=$(( H - wl - 1 )); (( span < 1 )) && span=1

    # gas: a bubble swells, breaks, and leaves a ring that widens
    for (( i=0; i<18; i++ )); do
        a=$(( (f / 2 + i * 7) % 24 )); y=$(( wl + 1 + (i * 5) % span )); x=$(( 3 + (i * 41 + i*i*7) % (W - 5) ))
        g=$(( 190 - a * 4 ))
        if   (( a < 4 ));  then fpix_put "$y" "$x" "150;180;104" "·"
        elif (( a < 8 ));  then fpix_put "$y" "$x" "176;206;120" "∘"
        elif (( a < 13 )); then fpix_put "$y" "$x" "206;232;140" "○"
        elif (( a < 15 )); then fpix_put $(( y - 1 )) $(( x - 1 )) "216;240;150" "˙ ˙"
        elif (( a < 19 )); then fpix_put "$y" $(( x - 1 )) "$(( g - 40 ));$g;$(( g - 70 ))" "( )"
        else                    fpix_put "$y" $(( x - 2 )) "$(( g - 60 ));$(( g - 20 ));$(( g - 80 ))" "(   )"; fi
    done
    # mist in long torn bands, sliding past each other
    for (( i=0; i<15; i++ )); do
        n=$(( i % 5 )); y=$(( wl - 2 + n ))
        x=$(( (i * 37 + (n % 2 ? f : -f) * (1 + n % 3) / 4 + 100 * (W + 24)) % (W + 24) - 12 ))
        g=$(( 132 + n * 4 ))
        fpix_put "$y" "$x" "$(( g - 14 ));$g;$(( g - 26 ))" "░░▒░░░▒▒░░"
    done
    # moss swaying at the very tips
    for (( i=0; i<12; i++ )); do
        x=$(( i % 2 ? W - 2 - (i * 7) % (W / 7) : 2 + (i * 7) % (W / 7) )); y=$(( 5 + (i * 5) % (H / 2) ))
        fpix_put "$y" $(( x + (${SIN[$(( (f + i*13) % 60 ))]} > 500) )) "112;136;74" "╷"
        fpix_put $(( y + 1 )) $(( x + (${SIN[$(( (f + i*13 + 50) % 60 ))]} > 500) )) "92;116;62" "╵"
    done
    # the thing in the water: a brow line, two eyes, a slow blink, a wake
    n=$(( f % 480 )); lx=$(( W + 4 - n * (W + 20) / 480 )); ly=$(( H - 3 ))
    fpix_put "$ly" "$lx" "34;52;30" "▄██▄▄██▄▄▄▂▂"
    if (( f % 50 > 3 )); then fpix_put "$ly" $(( lx + 1 )) "240;214;70" "◉"; fpix_put "$ly" $(( lx + 5 )) "240;214;70" "◉"; fi
    fpix_put $(( ly + 1 )) $(( lx + 3 )) "104;134;78" "─ ── ─── ─ ─"
    # sickly fireflies, each with a halo at the top of its blink
    for (( i=0; i<18; i++ )); do
        a=${SIN[$(( (f*3 + i*19) % 60 ))]}; (( a > 480 )) || continue
        y=$(( 3 + (i * 3 + (${SIN[$(( (f + i*7) % 60 ))]} / 260)) % (wl > 4 ? wl - 2 : 2) ))
        x=$(( 2 + (i * 37 + i*i*11 + f / 4) % (W - 3) ))
        (( a > 860 )) && fpix_put "$y" $(( x - 1 )) "128;150;60" "░░░"
        fpix_put "$y" "$x" "$(( 90 + a / 7 ));$(( 120 + a / 8 ));80" "•"
    done
    fpix_fail $(( H/2 - 9 )) "238 246 212" "18 34 18"
}

# ---------------------------------------------------------- fail scene: rot ---

# A plastered wall left too long: paper peeling away, brick showing where the
# plaster has dropped, damp running down it, and mould in soft round colonies
# from the edges. The colonies breathe outward, spores lift, water drips.
ART_ROT='
s=min(P/66,W/110)
for (y=0;y<P;y++) for (x=0;x<W;x++) {
    n=fbm(x/16,y/12); m=vn(x*.9,y*.9)*.08; k=.62+n*.42+m-y/P*.12
    st=int((x+3)/6)%2?1:.93; if (int(x+3)%6==0) st=.86
    px(x,y,134*k*st,128*k*st,98*k*st,1) }
for (i=0;i<9;i++) { x=h(i+2)*W; b=P*(.35+h(i)*.6); w=1+h(i+5)*3*s; for (y=0;y<b;y++) for (k=-w;k<=w;k++) px(x+k+sin(y*.1+i)*1.2,y,56,56,34,.42*(1-y/b)*(1-(k/w)^2*.7)) }
split("0.90 0.13",bx," "); split("0.40 0.72",by," ")
for (q=1;q<=2;q++) { cx=W*bx[q]; cy=P*by[q];                  # plaster fallen off brick
    for (y=int(cy-11*s);y<cy+11*s;y++) for (x=int(cx-12*s);x<cx+12*s;x++) {
        d=sqrt(((x-cx)/(10*s))^2+((y-cy)/(9*s))^2)+(fbm(x/4,y/4)-.5)*.9; if (d>1) continue
        if (d>.88) { px(x,y,178,170,140,1); continue }
        r=int(y/3); e=(y%3==0)||((x+(r%2)*4)%8==0); k=.7+.4*h(int((x+(r%2)*4)/8)+r*31); if (d>.76) k*=.6
        if (e) px(x,y,58,50,42,1); else px(x,y,128*k,66*k,50*k,1) } }
for (q=0;q<2;q++) { x0=q?W*.965:W*.03; b=P*(q?.24:.30);      # peeling paper
    for (y=0;y<b;y++) { w=(5+3*sin(y*.2+q))*s*(1-y/b*.3); for (k=0;k<w;k++) { x=q?x0-k:x0+k; g=k<1.5?.6:(k>w-2?1.35:1); px(x,y,150*g,146*g,104*g,1) }
        px(q?x0-w-1:x0+w+1,y+1,34,34,24,.6) } }
split("0.02 0.99 0.30 0.80 0.03 0.60 0.97",mx," "); split("0.10 0.93 0.99 0.02 0.95 1.0 0.66",my," "); split("15 19 14 12 15 11 9",mr," ")
for (q=1;q<=7;q++) { cx=W*mx[q]; cy=P*my[q]; a=mr[q]*s
    for (y=int(cy-a*1.4);y<cy+a*1.4;y++) for (x=int(cx-a*1.7);x<cx+a*1.7;x++) {
        if (x<0||x>=W||y<0||y>=P) continue
        d=sqrt(((x-cx)/(a*1.2))^2+((y-cy)/a)^2); n=fbm(x/3.4+q*7,y/3.4); d+=(n-.5)*.75; if (d>1) continue
        rg=.72+.3*sin(d*17+q); k=rg+(vn(x*1.1,y*1.1)-.5)*.5
        if (d>.84) px(x,y,196,200,164,.75); else if (d>.5) px(x,y,86*k,112*k,74*k,.95); else px(x,y,44*k,66*k,50*k,.97) } }
for (i=0;i<8;i++) { x=W*(i%2?.985-h(i)*.13:.02+h(i)*.13); y=P*(.93-h(i+4)*.10)-(i%3)*4*s; w=(2.4+h(i+8)*2.2)*s   # brackets
    rect(x-.4*s,y,x+.6*s,y+4*s,196,184,150,1); ball(x,y,w,1.7*s,190,128,66,-.6,-1); rect(x-w*.8,y+1.3*s,x+w*.8,y+1.3*s,232,214,170,1) }
rect(0,P-2,W,P-1,54,50,38,.8)
'

scene_fail_rot() {
    local f=$1 i n x y g a q cx cy rad
    px_scene rot "$ART_ROT"
    fpix_box $(( H/2 - 9 ))
    fpix_scale
    # the colonies' growing edge: a fringe of tufts creeping out and back
    set -- 2 10 15  99 93 19  30 99 14  80 2 12  3 95 15  60 100 11  97 66 9
    q=0
    while [ $# -ge 3 ]; do
        cx=$(( W * $1 / 100 + 1 )); cy=$(( FP * $2 / 100 ))
        rad=$(( $3 * FS * (90 + ${SIN[$(( (f / 3 + q * 13) % 60 ))]} / 16) / 100000 ))
        for (( i=0; i<13; i++ )); do
            a=$(( (i * 60 / 13 + q * 3) % 60 )); n=$(( rad + (i * 7 + q) % 4 - 1 ))
            x=$(( cx + (${SIN[$(( (a + 15) % 60 ))]} - 500) * n * 12 / 5000 )); y=$(( (cy + (${SIN[$a]} - 500) * n / 500) / 2 + 1 ))
            (( y < 1 || y > H-1 || x < 1 || x > W )) && continue
            case $(( i % 3 )) in
                0) fpix_put "$y" "$x" "190;198;150" "▒" ;;
                1) fpix_put "$y" "$x" "136;156;104" "▓" ;;
                *) fpix_put "$y" "$x" "206;210;170" "⁘" ;;
            esac
        done
        shift 3; q=$(( q + 1 ))
    done
    # spores on the damp air, brightening as they turn
    for (( i=0; i<42; i++ )); do
        y=$(( H - 1 - (f / 3 + i * 5 + i/4) % (H - 1) ))
        x=$(( 1 + (i * 31 + i*i*7) % W + (${SIN[$(( (f*2 + i*11) % 60 ))]} - 500) / 200 ))
        g=$(( 160 + ${SIN[$(( (f + i*17) % 60 ))]} * 80 / 1000 ))
        case $(( i % 4 )) in 0) n="•";; 1) n="˙";; *) n="·";; esac
        fpix_put "$y" "$x" "$g;$(( g + 12 ));$(( g - 50 ))" "$n"
    done
    # water: a bead gathers, runs, leaves a wet line, and splashes
    for (( i=0; i<9; i++ )); do
        n=$(( (f * (2 + i % 2) / 3 + i * 11) % (H + 6) )); x=$(( 3 + (i * 47 + i*i*5) % (W - 5) ))
        if (( n < H - 1 )); then
            fpix_put $(( n - 1 )) "$x" "124;136;112" "│"; fpix_put "$n" "$x" "206;222;200" "╿"
        elif (( n < H + 2 )); then fpix_put $(( H - 1 )) $(( x - 1 )) "196;212;190" "˙▂˙"
        else fpix_put $(( H - 1 )) $(( x - 1 )) "140;152;128" "▁▁▁"; fi
    done
    fpix_fail $(( H/2 - 9 )) "246 242 216" "30 34 20"
}

# --- christmas, fail: shorting lights ---------------------------------------

# A house front at night with the lights up: snow on the eave, a dark window
# either side, a wreath on nothing in particular. Every few seconds a fault
# runs along one of the three strings and it goes black, sputtering back.
ART_XMAS_LIGHTS='
s=min(P/66,W/110)
for (y=0;y<P;y++) for (x=0;x<W;x++) {                       # clapboard
    k=.72+.22*(1-(y%5)/5); if (y%5==4) k=.42; k*=.90+.16*vn(x/9,int(y/5)*3); k*=1-.45*(((x-W/2)/(W/2))^2)
    px(x,y,78*k,38*k,42*k,1) }
gl=int(P*.86)
for (q=0;q<2;q++) { cx=q?W*.915:W*.085; a=6.5*s; t=P*.34; b=P*.66    # windows
    glow(cx,(t+b)/2,16*s,20*s,70,40,10,.5)
    rect(cx-a-2,t-2,cx+a+2,b+2,196,186,180,1); rect(cx-a-2,b+1,cx+a+3,b+3,150,140,140,1)
    for (y=int(t);y<=b;y++) for (x=int(cx-a);x<=cx+a;x++) { k=(y-t)/(b-t); px(x,y,60+130*k,34+74*k,30+20*k,1) }
    for (y=int(t);y<=b;y++) { w=a*(.55-.35*sin((y-t)/(b-t)*2.2)); rect(cx-a,y,cx-a+w,y,120,30,40,.95); rect(cx+a-w,y,cx+a,y,120,30,40,.95) }
    rect(cx,t,cx,b,196,186,180,1); rect(cx-a,(t+b)/2,cx+a,(t+b)/2,196,186,180,1)
    for (x=int(cx-a-2);x<=cx+a+2;x++) below(x,b-.6-vn(x/2,q)*1.6,236,242,255,b+1)
}
for (x=0;x<W;x++) { b=3+fbm(x/6,2)*4*s; rect(x,0,x,b,214,224,246,1); px(x,0,250,252,255,1); px(x,b+1,40,22,30,.8); if (h(x*3)>.86) { k=h(x)*5*s+1; line(x,b,x,b+k,1,176,200,236,.85) } }
for (x=0;x<W;x++) { a=gl-1.5+fbm(x/11,6)*5; for (y=int(a);y<P;y++) { t=(y-a)/(P-a); n=vn(x/3,y); px(x,y,190-70*t+n*14,200-66*t+n*14,232-46*t+n*10,y<a?.5:1) } }
for (i=0;i<8;i++) { x=W*(i+.5)/8+h(i)*5; if (i%4==1||i%4==2) continue; ball(x,gl,5*s,3.6*s,34,70,50,-.5,-1); disc(x-1,gl-3*s,3.6*s,1.2*s,226,236,252,.95) }
for (q=0;q<3;q++) { sp=W/(q==0?5:(q==1?4:6)); yy=q==0?5*s+4:(q==1?9*s+5:P*.80); ag=q==1?6*s:4*s
    for (x=0;x<W;x++) { v=(x+q*sp*.5)/sp; v-=int(v); y=yy+ag*4*v*(1-v); px(x,y,24,40,30,1); if (q!=2) px(x,y+1,30,16,20,.5) } }
'
XBULB_KEY=""; XB_R=(); XB_C=(); XB_S=()
XB_CR=(255 255 96 84); XB_CG=(72 206 164 226); XB_CB=(72 84 255 124)
xmas_lights_bulbs() { # bulbs hang on the painted wires: same curves, in integers
    local q n=0 x v sp yy ag y
    XB_R=(); XB_C=(); XB_S=()
    for q in 0 1 2; do
        case $q in
            0) sp=$(( W * 1000 / 5 )); yy=$(( 5 * FS + 4000 )); ag=$(( 4 * FS )) ;;
            1) sp=$(( W * 1000 / 4 )); yy=$(( 9 * FS + 5000 )); ag=$(( 6 * FS )) ;;
            *) sp=$(( W * 1000 / 6 )); yy=$(( FP * 800 )); ag=$(( 4 * FS )) ;;
        esac
        for (( x=2+q; x<W; x+=5 )); do
            v=$(( ((x * 1000 + q * sp / 2) % sp) * 1000 / sp ))
            y=$(( (yy + ag * 4 / 1000 * v / 1000 * (1000 - v)) / 1000 ))
            XB_R[n]=$(( y / 2 + 2 )); XB_C[n]=$(( x + 1 )); XB_S[n]=$q; n=$(( n + 1 ))
        done
    done
}

scene_fail_xmas_lights() {
    local f=$1 i n r c s ci lv ph ph2 dead fault sy
    px_scene xmas_lights "$ART_XMAS_LIGHTS"
    fpix_box $(( H/2 - 7 ))
    fpix_scale
    [ "$XBULB_KEY" = "$H:$W" ] || { xmas_lights_bulbs; XBULB_KEY="$H:$W"; }
    ph=$(( f % 60 )); s=$(( (f / 60) % 3 )); fault=-1
    (( ph < 24 )) && fault=$(( ph * (W + 10) / 16 ))   # column the dark has reached
    n=${#XB_R[@]}
    for (( i=0; i<n; i++ )); do
        r=${XB_R[i]}; c=${XB_C[i]}; dead=0
        (( i % 11 == 6 )) && dead=1                         # never worked
        if (( fault >= 0 && XB_S[i] == s && c <= fault )); then
            dead=1
            (( ph > 18 && (i + f) % 3 == 0 )) && dead=0     # sputtering back
        fi
        if (( dead )); then fpix_put "$r" "$c" "92;76;84" "○"; continue; fi
        ci=$(( (i + f / 8) % 4 )); lv=$(( 720 + ${SIN[$(( (f * 4 + i * 23) % 60 ))]} * 28 / 100 ))
        if (( lv <= 800 || c < 2 || c >= W || r >= H || ! PX_ON )); then
            fpix_put "$r" "$c" "$(( XB_CR[ci] * lv / 1000 ));$(( XB_CG[ci] * lv / 1000 ));$(( XB_CB[ci] * lv / 1000 ))" "●"
            continue
        fi
        # a lit bulb throws a little color to either side; one segment for all
        (( r >= FBT && r <= FBB && c > FBL && c < FBR )) && continue
        eval "sy=\${PXC_$r[c-1]}"
        ph2=$'\036[38;2;'"$(( XB_CR[ci] * 45 / 100 + 20 ));$(( XB_CG[ci] * 45 / 100 + 10 ));$(( XB_CB[ci] * 45 / 100 + 12 ))m"
        put_atom "$r" $(( c - 1 )) 3 $'\036[48;2;'"${sy}m${ph2}░"$'\036[38;2;'"$(( XB_CR[ci] * lv / 1000 ));$(( XB_CG[ci] * lv / 1000 ));$(( XB_CB[ci] * lv / 1000 ))m●${ph2}░"
    done
    # the short itself: a spark running just ahead of the dark
    if (( fault >= 0 && ph < 18 )); then
        for (( i=0; i<n; i++ )); do
            (( XB_S[i] == s && XB_C[i] > fault - 4 && XB_C[i] <= fault + 4 )) || continue
            r=${XB_R[i]}; c=${XB_C[i]}
            fpix_put $(( r - 1 )) $(( c - 1 )) "255;250;200" "╲│╱"; fpix_put "$r" "$c" "255;255;240" "✶"
            fpix_put $(( r + 1 + ph % 2 )) $(( c - 1 + ph % 3 )) "255;200;90" "·"
            fpix_put $(( r + 2 )) $(( c + 2 - ph % 4 )) "255;170;60" "˙"
        done
    fi
    # snow coming down past it all
    for (( i=0; i<22; i++ )); do
        r=$(( 3 + (f / (2 + i % 2) + i * 5) % (H - 3) ))
        c=$(( 1 + (i * 31 + i*i*11 + f / 6) % W + (${SIN[$(( (f*2 + i*9) % 60 ))]} - 500) / 300 ))
        fpix_put "$r" "$c" "$(( 176 + i % 3 * 30 ));$(( 186 + i % 3 * 28 ));244" "·"
    done
    fpix_fail $(( H/2 - 7 )) "255 238 224" "60 16 26"
}

# --- christmas, fail: melting snowman --------------------------------------

# A thaw in the park: drizzle, bare trees, the last of the snow in patches. The
# snowman slumps over ~12s, widening as he sinks; his hat slides, the carrot
# drops, and the puddle spreads. Then the cycle starts over.
ART_XMAS_MELT='
s=min(P/66,W/110); gr=int(P*.80)
grad(0,gr,58,64,80,150,150,156)
for (y=0;y<gr;y++) for (x=0;x<W;x++) { n=fbm(x/18,y/6); px(x,y,n>.5?170:44,n>.5?172:50,n>.5?184:66,(n>.5?n-.5:.5-n)*.9) }
for (x=0;x<W;x++) below(x,gr-6*s-fbm(x/7,3)*8*s,112,118,130,gr)
split("0.93 0.30 0.70 0.03",tx," ")
for (q=1;q<=4;q++) { x0=W*tx[q]; z=(q==1||q==4)?1:.6; b=gr+(z==1?3*s:0); r=z==1?58:88; g=z==1?52:88; u=z==1?56:98
    for (y=b-34*s*z;y<b;y++) { t=(b-y)/(34*s*z); w=(1-t)*2.2*s*z+.4+(t<.08?1:0); for (k=-w;k<=w;k++) px(x0+k+sin(y*.12)*s,y,r+(k<0?22:0),g+(k<0?22:0),u+(k<0?22:0),1) }
    for (i=0;i<8;i++) { y=b-(12+i*3)*s*z; m=(i%2)?1:-1; l=(15-i*1.3)*s*z; line(x0,y,x0+m*l*.6,y-l*.5,1,r,g,u,1); line(x0+m*l*.6,y-l*.5,x0+m*l,y-l*.95,1,r,g,u,.9); line(x0+m*l*.4,y-l*.33,x0+m*l*.9,y-l*.42,1,r,g,u,.8) } }
for (y=gr;y<P;y++) for (x=0;x<W;x++) { t=(y-gr)/(P-gr); n=fbm(x/9,y/3.5); k=.8+.35*vn(x*.9,y*1.1)-t*.2
    if (n>.52) px(x,y,206*k+14,212*k+14,224*k+16,1); else if (n>.47) px(x,y,146*k,148*k,150*k,1); else px(x,y,104*k,102*k,66*k,1) }
for (i=0;i<4;i++) { x=W*(.36+i*.17); y=gr+(4+h(i)*7)*s; disc(x,y,(8+h(i+2)*6)*s,1.7*s,96,108,130,.9); disc(x-2*s,y-.4*s,5*s,.7*s,176,184,200,.7) }
x=W*.835; b=gr+4*s                                            # park lamp
glow(x,b-27*s,15*s,17*s,120,92,40,.8); rect(x,b-24*s,x+1,b,40,42,50,1); rect(x-1,b-2,x+2,b,40,42,50,1)
rect(x-2*s,b-29*s,x+2*s+1,b-24*s,255,226,150,1); rect(x-3*s,b-30*s,x+3*s+1,b-30*s,40,42,50,1); rect(x-2*s,b-24*s,x+2*s+1,b-24*s,40,42,50,1)
glow(x,b+2*s,12*s,3*s,90,70,34,.8)
'
xmas_melt_body() { # stage 0..12 -> sprite melt<stage>, MELT_N rows
    local k=$1 rb hb rh hh p w i row out="" c
    rb=$(( 80 + k * 4 )); hb=$(( 78 - k * 5 )); rh=$(( 50 + k )); hh=$(( 48 - k * 2 ))   # tenths of a pixel
    # pixel rows top down: head, scarf, then body, on a 29 pixel wide canvas
    local th=$(( hh * 2 / 10 )) tb=$(( hb * 2 / 10 ))
    for (( p=0; p<th+tb; p++ )); do
        if (( p < th )); then
            w=$(( (p * 10 + 5 - hh) * 1000 / hh )); isqrt $(( 1000000 - w * w > 0 ? 1000000 - w * w : 0 )); w=$(( rh * ISQ / 10000 ))
            (( p >= th - 2 && w < 4 )) && w=4
        else
            w=$(( ((p - th) * 10 + 5 - hb) * 1000 / hb )); isqrt $(( 1000000 - w * w > 0 ? 1000000 - w * w : 0 )); w=$(( rb * ISQ / 10000 ))
            (( p - th < 3 && w < 5 )) && w=5
            (( p - th > tb / 2 && w < rb * 82 / 1000 )) && w=$(( rb * 82 / 1000 ))         # settled, not round
        fi
        row=""
        for (( i=-14; i<=14; i++ )); do
            c=W
            (( i > w / 3 )) && c=w
            (( i > w * 2 / 3 )) && c=v
            (( i < -w || i > w )) && c=.
            if [ "$c" != . ]; then
                (( p == th / 2 - 1 && (i == -2 || i == 2) )) && c=K
                (( k > 5 && p == th / 2 && (i == -2 || i == 2) )) && c=u
                (( k < 7 && p == th / 2 && i >= 0 && i < 4 )) && { c=o; (( i == 2 )) && c=o; }
                (( p >= th - 1 && p <= th )) && c=R
                (( p > th && p < th + 5 && i == 3 && k < 9 )) && c=r
                (( p > th + 1 && (p - th) % 4 == 3 && i == 0 && k < 9 )) && c=K
            fi
            row+=$c
        done
        out+="$row"$'\n'
    done
    # an odd count would leave the feet floating half a cell up
    (( (th + tb) % 2 )) && out="............................."$'\n'"$out"
    fpix_make "melt$k" "${out%$'\n'}"
}
fpix_make melthat "..KKKKK..
..KKKKK..
..RRRRR..
KKKKKKKKK"
MELT_MADE=()

scene_fail_xmas_melt() {
    local f=$1 gr p k x y i n top g
    px_scene xmas_melt "$ART_XMAS_MELT"
    fpix_box $(( H/2 - 9 ))
    fpix_scale
    gr=$(( FP * 80 / 200 + 3 ))
    p=$(( f % 170 )); k=$(( p < 20 ? 0 : (p - 20) / 9 )); (( k > 12 )) && k=12
    [ -n "${MELT_MADE[k]:-}" ] || { xmas_melt_body "$k"; MELT_MADE[k]=1; }
    x=$(( W * 10 / 100 )); (( x < 9 )) && x=9
    eval "n=\$FPX_melt${k}_N"; top=$(( gr - n + 1 ))

    # puddle under him, spreading, with the sky moving in it
    n=$(( 9 + k )); g=$(( ${SIN[$(( (f * 2) % 60 ))]} / 60 ))
    fpix_put $(( gr + 1 )) $(( x - n + 1 )) "$(( 112 + g ));$(( 128 + g ));$(( 158 + g ))" "${FPIX_U:0:n*2+1}"
    fpix_put "$gr" $(( x - n - k / 2 )) "104;120;150" "${FPIX_L:0:n*2+k+3}"
    fpix_put $(( gr + 1 )) $(( x - n / 2 + (f / 6) % 4 )) "190;202;224" "▔▔▔"
    # stick arms, drooping as he goes
    if (( k < 5 )); then
        fpix_put $(( top + 5 )) $(( x - 11 )) "78;56;40" "╲▂"; fpix_put $(( top + 4 )) $(( x + 9 )) "78;56;40" "▂╱"
    elif (( k < 10 )); then
        fpix_put $(( top + 5 )) $(( x - 12 )) "78;56;40" "╱▔"; fpix_put $(( top + 5 )) $(( x + 10 )) "78;56;40" "▔╲"
    fi
    fpix_draw "melt$k" "$top" $(( x - 14 ))
    # the hat rides down on his head, tips, then lies in the slush
    if (( k < 9 )); then fpix_draw melthat $(( top - 1 )) $(( x - 4 + k / 3 ))
    else fpix_draw melthat $(( gr - 1 )) $(( x + 13 )); fi
    (( k >= 7 )) && fpix_put $(( gr + 1 )) $(( x - 7 )) "240;130;44" "◂▬"
    # drips
    for (( i=0; i<4; i++ )); do
        y=$(( top + 3 + (f / 2 + i * 3) % 6 )); (( y >= gr )) && continue
        fpix_put "$y" $(( x - 8 - k / 3 + i * 5 + (i > 1 ? 2 + k / 3 : 0) )) "164;196;236" "╹"
    done
    # drizzle, near and far, and the rings it makes
    for (( i=0; i<62; i++ )); do
        y=$(( 1 + (i * 7 + f * (2 + i % 2) + i / 5) % (gr + 2) ))
        n=$(( 1 + (i * 37 + i*i*5 - y / 3 + W) % W ))
        if (( i % 2 )); then fpix_put "$y" "$n" "186;196;214" "╷"; else fpix_put "$y" "$n" "142;152;174" "╵"; fi
    done
    for (( i=0; i<10; i++ )); do
        n=$(( (f / 2 + i * 5) % 8 )); y=$(( gr + 1 + i % (H - gr > 2 ? H - gr - 1 : 1) )); g=$(( 25 + (i * 23) % 70 ))
        (( n < 4 )) && { fpix_put "$y" $(( W * g / 100 )) "196;206;222" "(${SPACES:0:n/2+1})"; }
    done
    fpix_fail $(( H/2 - 9 )) "244 247 252" "40 46 66"
}

# --- hanukkah, fail: candles in a draft ------------------------------------

# The window has blown open: moonlight, curtains flying, and the menorah on the
# sill of the room losing its flames one after another, each leaving smoke.
# The gold is painted; the candles, flames and cloth move.
ART_MENORAH_DRAFT='
s=min(P/66,W/110)
for (y=0;y<P;y++) for (x=0;x<W;x++) { k=.86+.14*(int(x/7)%2)+(vn(x/3,y/3)-.5)*.10; t=y/P; px(x,y,(34+16*t)*k,(34+10*t)*k,(54+6*t)*k,1) }
wx=W*.10; a=W*.075; t0=P*.10; b0=P*.72                        # window
rect(wx-a-2,t0-2,wx+a+2,b0+2,74,62,64,1)
for (y=int(t0);y<=b0;y++) for (x=int(wx-a);x<=wx+a;x++) { t=(y-t0)/(b0-t0); px(x,y,14+28*t,24+40*t,58+56*t,1); if (h(x*7+y*13)>.965) px(x,y,190,200,230,.9) }
disc(wx+a*.25,t0+9*s,4*s,4*s,236,238,220,1); disc(wx+a*.25+2*s,t0+8*s,3.4*s,3.4*s,24,36,74,1)
for (x=int(wx-a);x<=wx+a;x++) below(x,b0-7*s-(int(x/4)%3)*3*s,12,16,34,b0)
rect(wx,t0,wx,b0,74,62,64,1); rect(wx-a,(t0+b0)/2,wx+a,(t0+b0)/2,74,62,64,1); rect(wx-a-3,b0+2,wx+a+3,b0+3,96,80,78,1)
for (y=int(P*.3);y<P;y++) for (x=int(wx);x<W*.7;x++) { u=x-wx-(y-P*.3)*1.1; if (u>-a&&u<a) px(x,y,96,120,180,.10*(1-(x-wx)/(W*.6))) }
fx=W*.91; rect(fx-7*s,P*.20,fx+7*s,P*.46,120,92,48,1); rect(fx-6*s,P*.20+2,fx+6*s,P*.46-2,40,44,62,1)   # picture
for (x=int(fx-6*s);x<=fx+6*s;x++) below(x,P*.38-3*s+sin(x*.5)*2*s,60,70,78,P*.46-2); disc(fx+2*s,P*.27,1.6*s,1.6*s,176,160,120,.8)
tb=P-7                                                       # table and cloth
for (y=int(tb);y<P;y++) for (x=0;x<W;x++) { k=.8+.3*vn(x/12,y*1.7)-(y-tb)*.04; px(x,y,96*k,62*k,44*k,1) }
rect(0,tb,W,tb,150,104,74,1)
mb=2*(int(P/2)-1)-1; cx=int(W/2); sp=W>=90?5:(W<50?3:4); ar=mb-14   # the menorah, true arcs
glow(cx,ar-6,sp*7,15*s,90,56,16,.45)
disc(cx,mb+1.5,sp*4,1.4,40,26,24,.6)
for (j=4;j>=1;j--) for (z=-1;z<=1;z+=2) for (i=0;i<=90;i++) { q=i*PI/180; x=cx+z*j*sp*cos(q); y=ar+1+(j*2.1+.6)*sin(q); k=.75+.35*sin(q)-(z>0?.12:0); px(x+.5,y+.5,250*k,204*k,96*k,1) }
for (y=ar-5;y<mb-1;y++) { px(cx,y,250,206,100,1); if (y>ar+9) { px(cx-1,y,196,150,62,1); px(cx+1,y,164,120,48,1) } }
ball(cx,ar+10,1.8,1.4,250,206,100,-1,-1)
for (i=0;i<4;i++) rect(cx-1.5-i*1.5,mb-3+i,cx+1.5+i*1.5,mb-3+i,236-i*22,188-i*20,88-i*10,1)
for (i=-4;i<=4;i++) { y=i==0?ar-4:ar; rect(cx+i*sp-1,y,cx+i*sp+1,y,255,220,120,1); px(cx+i*sp,y+1,200,154,66,1); for (k=1;k<=6;k++) { t=k/6*.12+.88; if (i==0) px(cx,y-k,250*t,228*t,196*t,1); else if (i%2) px(cx+i*sp,y-k,104*t,150*t,240*t,1); else px(cx+i*sp,y-k,232*t,236*t,250*t,1) } }
'

scene_fail_menorah_draft() {
    local f=$1 out mask i k x r n g a cx sp arm row top
    px_scene menorah_draft "$ART_MENORAH_DRAFT"
    # the menorah is tall: lift the banner so the card clears the flames
    n=${#ITEMS[@]}; (( n > 12 )) && n=12
    top=$(( H - 24 - n )); (( top > H/2 - 7 )) && top=$(( H/2 - 7 ))
    fpix_box "$top"
    cx=$(( W / 2 + 1 )); sp=4; (( W >= 90 )) && sp=5; (( W < 50 )) && sp=3
    arm=$(( H - 9 ))                                  # the row the cups are on

    # the draft: long streaks that speed across, dropping as they go
    for (( i=0; i<14; i++ )); do
        a=$(( (f * (3 + i % 2) + i * 41) % (W + 30) ))
        r=$(( 3 + (i * 5) % (H - 8 > 1 ? H - 8 : 1) + a / 40 ))
        fpix_put "$r" $(( W / 7 + a - 8 )) "92;102;136" "╶──"; fpix_put "$r" $(( W / 7 + a - 3 )) "122;134;172" "──"
    done
    # curtains streaming in from both sides of the window
    n=$(( (H - 1) * 66 / 100 )); k=$(( (H - 1) / 12 + 1 ))
    for (( r=k; r<k+n && r<H-4; r++ )); do
        g=$(( r - k ))
        a=$(( (${SIN[$(( (g * 5 + 600 - f * 3 % 60) % 60 ))]} * g * W / 1000 / n / 16) + W / 60 + g * W / n / 40 ))
        i=$(( ${SIN[$(( (g * 7 + 600 - f * 3 % 60) % 60 ))]} * 34 / 1000 ))
        row="▓▓▒▓▓▓▒▓▓▓▒▓▓▓▒▓▓▓▒▓▓▓▒▓▓▓▒▓▓▓"
        fpix_put "$r" $(( W * 2 / 100 + 1 + a / 3 )) "$(( 158 + i ));$(( 164 + i ));$(( 196 + i ))" "${row:0:a / 2 + 2}"
        fpix_put "$r" $(( W * 155 / 1000 )) "$(( 170 + i ));$(( 176 + i ));$(( 206 + i ))" "${row:0:a / 2 + 3}"
    done

    out=$(( (f / 30) % 11 )); (( out > 9 )) && out=9
    mask="111111111"
    for (( i=0; i<out; i++ )); do
        k=$(( (i * 4) % 9 ))                          # a scattered order: 0 4 8 3 7 …
        mask="${mask:0:k}0${mask:k+1}"
    done
    for (( i=0; i<9; i++ )); do
        x=$(( cx + (i - 4) * sp )); r=$(( arm - 1 - (i == 4 ? 2 : 0) ))
        (( ${mask:i:1} )) && fpix_put $(( r - 2 )) "$x" "255;226;160" "█"   # lit wax glows
        r=$(( r - 3 ))
        if (( ${mask:i:1} )); then
            a=${SIN[$(( (f * 4 + i * 5) % 60 ))]}; g=$(( 170 + ${SIN[$(( (f * 7 + i * 13) % 60 ))]} * 70 / 1000 ))
            fpix_put "$r" $(( x - 1 )) "150;96;44" "░"; fpix_put $(( r - 1 )) "$x" "140;84;36" "░"
            if (( a > 620 )); then                    # flat over in the gust
                fpix_put "$r" "$x" "255;$g;90" "▄"; fpix_put "$r" $(( x + 1 )) "255;$(( g - 50 ));50" "▀▘"
            elif (( a > 300 )); then
                fpix_put "$r" "$x" "255;$g;90" "▟"; fpix_put "$r" $(( x + 1 )) "255;$(( g - 40 ));56" "▘"
            else
                fpix_put "$r" "$x" "255;$g;100" "▲"; fpix_put "$r" $(( x + 1 )) "150;96;44" "░"
            fi
        else
            fpix_put "$r" "$x" "$(( (f + i * 7) % 40 < 6 ? 230 : 96 ));80;70" "╻"
            for (( n=1; n<6; n++ )); do               # smoke, dragged downwind
                k=$(( n * n / 4 + (${SIN[$(( (f * 4 + i * 11 + 120 - n * 9) % 60 ))]} - 500) / 400 ))
                g=$(( 150 - n * 14 ))
                if (( n % 2 )); then fpix_put $(( r - n )) $(( x + k )) "$g;$g;$(( g + 12 ))" "▒"
                else                 fpix_put $(( r - n )) $(( x + k )) "$g;$g;$(( g + 12 ))" "░"; fi
            done
        fi
    done
    fpix_fail "$top" "255 238 216" "50 30 24"
}

# ---------------------------------------------------- fail scene: avalanche ---


# --------------------------------------------------- fail scene: black hole ---

# Everything falling in: an accretion disc spiralling into a dead circle at the
# centre, code and stars stretched out along the infall, and a shell of lensed
# light around the shadow. The event horizon is fixed for a size and cached.
HOLE=""; HOLE_KEY=""


# ------------------------------------------------------ fail scene: locusts ---


# ------------------------------------------------------- fail scene: sinking --


# --------------------------------------------------------- fail scene: swamp --


# ---------------------------------------------------------- fail scene: rot ---


# ======================================================= holiday scenes ======
#
# Seasonal variants, only in rotation when the script is started with
# --holiday (all of them) or --holiday=christmas / --holiday=hanukkah. They
# follow the same rules as the regular scenes: a cached backdrop table, static
# parts rasterized once per window size, and only what moves drawn per frame.
#
#   christmas  pass: decorated tree · sleigh over the rooftops · snowman
#              fail: shorting fairy lights · melting snowman
#   hanukkah   pass: menorah lit night by night, with a dreidel spinning
#              fail: a draft blowing the candles out

# --- shared pieces ---------------------------------------------------------


# --- christmas, pass: the tree ---------------------------------------------

XBULB_R=(236 255 90 70);  XBULB_G=(60 200 160 210);  XBULB_B=(64 70 255 110)


# --- christmas, pass: the sleigh -------------------------------------------


# --- christmas, pass: the snowman ------------------------------------------


# --- christmas, fail: shorting lights --------------------------------------


# --- christmas, fail: melting snowman --------------------------------------

# A thaw: grey drizzle, slush on the ground, and a snowman who sinks and
# slumps over ~12s while a puddle spreads under him. The carrot drops, the
# hat slides off into the slush, drips run down; then the cycle starts over.

# --- hanukkah: the menorah -------------------------------------------------


# a dreidel spinning on its point, faces cycling נ ג ה ש
DREIDEL_FACES=(נ ג ה ש)

menorah_geom() { # -> MB (base row) MCX MSP
    MB=$(( H - 2 )); MCX=$(( W / 2 + 1 ))
    MSP=4; (( W >= 90 )) && MSP=5; (( W < 50 )) && MSP=3
}

# Pass: one candle more each "night" (about 1.5s), right to left as they are
# set in, until all eight burn; it holds there, then begins again.
MENORAH_ORDER=(8 7 6 5 3 2 1 0)

# Fail: the window is open. The flames lean and gutter, and every ~3s a gust
# puts another one out, smoke curling up off the cold wick, until the room
# is dark; then someone closes the window and relights them all.

# --- tables ----------------------------------------------------------------

XMAS_OK=(scene_ok_xmas_tree scene_ok_xmas_sleigh scene_ok_xmas_snowman)
XMAS_FAIL=(scene_fail_xmas_lights scene_fail_xmas_melt)
HANUKKAH_OK=(scene_ok_menorah)
HANUKKAH_FAIL=(scene_fail_menorah_draft)

# ------------------------------------------------------------ scene picker ---

# Which variant is on screen is chosen when the state flips, not per frame —
# otherwise the scene would shuffle at 14fps. `pick_scene` never repeats the
# variant it last handed out for that state.
OK_VARIANTS=(scene_ok_meadow scene_ok_night scene_ok_fireworks
             scene_ok_aurora scene_ok_sunrise scene_ok_balloons
             scene_ok_rainbow scene_ok_reef scene_ok_confetti
             scene_ok_blossom scene_ok_orbit scene_ok_ripple
             scene_ok_lanterns scene_ok_fireflies scene_ok_zen
             scene_ok_wheat scene_ok_forest scene_ok_summit
             scene_ok_waterfall scene_ok_hearth scene_ok_train
             scene_ok_lighthouse scene_ok_kites scene_ok_carousel
             scene_ok_village scene_ok_desert scene_ok_window)
FAIL_VARIANTS=(scene_fail_pulse scene_fail_storm scene_fail_glitch
               scene_fail_lava scene_fail_matrix scene_fail_alarm
               scene_fail_wall scene_fail_vortex scene_fail_embers
               scene_fail_shatter scene_fail_swarm scene_fail_meltdown
               scene_fail_quake scene_fail_acid scene_fail_freeze
               scene_fail_flood scene_fail_wires scene_fail_sand
               scene_fail_rust scene_fail_tarpit scene_fail_derail
               scene_fail_avalanche scene_fail_hole scene_fail_locusts
               scene_fail_sinking scene_fail_swamp scene_fail_rot)
OK_PICK=0
FAIL_PICK=0
REG_OK=("${OK_VARIANTS[@]}"); REG_FAIL=("${FAIL_VARIANTS[@]}")

# --holiday: the seasonal tables replace the regular ones for this run
apply_holiday() {
    case "$HOLIDAY_THEME" in
        christmas) OK_VARIANTS=("${XMAS_OK[@]}"); FAIL_VARIANTS=("${XMAS_FAIL[@]}")
                   HOLIDAY_BADGE="❄ christmas" ;;
        hanukkah)  OK_VARIANTS=("${HANUKKAH_OK[@]}"); FAIL_VARIANTS=("${HANUKKAH_FAIL[@]}")
                   HOLIDAY_BADGE="✡ hanukkah" ;;
        *)         OK_VARIANTS=("${XMAS_OK[@]}" "${HANUKKAH_OK[@]}")
                   FAIL_VARIANTS=("${XMAS_FAIL[@]}" "${HANUKKAH_FAIL[@]}")
                   HOLIDAY_BADGE="❄ holidays" ;;
    esac
    OK_PICK=0; FAIL_PICK=0
}
(( HOLIDAY )) && apply_holiday

# December, no flag either way: the holiday scenes join the random rotation
# alongside the regular ones (pick_scene draws from the combined tables)
HOLIDAY_MIXED=0
if (( ! HOLIDAY && ! NO_HOLIDAY )) && [ "${MONTH:-}" = 12 ]; then
    OK_VARIANTS+=("${XMAS_OK[@]}" "${HANUKKAH_OK[@]}")
    FAIL_VARIANTS+=("${XMAS_FAIL[@]}" "${HANUKKAH_FAIL[@]}")
    HOLIDAY_MIXED=1; HOLIDAY_BADGE="❄ december"
fi

pick_scene() { # ok|fail
    local n step
    if [ "$1" = ok ]; then
        n=${#OK_VARIANTS[@]}
        (( n < 2 )) && { OK_PICK=0; BG_KEY=""; return; }   # one-scene table
        step=$(( 1 + RANDOM % (n - 1) ))       # never 0, so never a repeat
        OK_PICK=$(( (OK_PICK + step) % n ))
    else
        n=${#FAIL_VARIANTS[@]}
        (( n < 2 )) && { FAIL_PICK=0; BG_KEY=""; return; }
        step=$(( 1 + RANDOM % (n - 1) ))
        FAIL_PICK=$(( (FAIL_PICK + step) % n ))
    fi
    BG_KEY=""       # the incoming variant rebuilds its own backdrop table
}

scene_ok()   { "${OK_VARIANTS[$OK_PICK]}" "$1"; }
scene_fail() { "${FAIL_VARIANTS[$FAIL_PICK]}" "$1"; }

# --list-scenes: the tables are the source of truth, so nothing to keep in sync
list_scenes() {
    local v
    echo "success scenes (--scene NAME):"
    for v in "${REG_OK[@]}"; do echo "  ${v#scene_ok_}"; done
    echo
    echo "failure scenes (--scene NAME, or fail:NAME to disambiguate):"
    for v in "${REG_FAIL[@]}"; do echo "  ${v#scene_fail_}"; done
    echo
    echo "holiday scenes (--holiday[=christmas|hanukkah] for only these; in December"
    echo "they join the regular rotation unless --no-holiday):"
    echo "  christmas pass:  $(for v in "${XMAS_OK[@]}"; do printf '%s ' "${v#scene_ok_}"; done)"
    echo "  christmas fail:  $(for v in "${XMAS_FAIL[@]}"; do printf '%s ' "${v#scene_fail_}"; done)"
    echo "  hanukkah pass:   $(for v in "${HANUKKAH_OK[@]}"; do printf '%s ' "${v#scene_ok_}"; done)"
    echo "  hanukkah fail:   $(for v in "${HANUKKAH_FAIL[@]}"; do printf '%s ' "${v#scene_fail_}"; done)"
}

# --scene NAME -> SCENE_STATE (ok|fail) plus the matching *_PICK index.
# A bare name is looked up in both tables; an "ok:"/"fail:" prefix, or the full
# function name, pins which table to search.
resolve_scene() { # name
    local want=$1 side="" i n
    [ "$want" = building ] && { SCENE_STATE=building; return 0; }
    case "$want" in
        ok:*)          side=ok;   want=${want#ok:} ;;
        fail:*)        side=fail; want=${want#fail:} ;;
        scene_ok_*)    side=ok;   want=${want#scene_ok_} ;;
        scene_fail_*)  side=fail; want=${want#scene_fail_} ;;
    esac
    if [ "$side" != fail ]; then
        n=${#OK_VARIANTS[@]}
        for (( i=0; i<n; i++ )); do
            if [ "${OK_VARIANTS[$i]#scene_ok_}" = "$want" ]; then
                SCENE_STATE=ok; OK_PICK=$i; return 0
            fi
        done
    fi
    if [ "$side" != ok ]; then
        n=${#FAIL_VARIANTS[@]}
        for (( i=0; i<n; i++ )); do
            if [ "${FAIL_VARIANTS[$i]#scene_fail_}" = "$want" ]; then
                SCENE_STATE=fail; FAIL_PICK=$i; return 0
            fi
        done
    fi
    return 1
}

# n/N in --scene mode: step through that state's table, wrapping round
step_scene() { # +1|-1
    local n
    [ "$SCENE_STATE" = building ] && return 0
    if [ "$SCENE_STATE" = ok ]; then
        n=${#OK_VARIANTS[@]}
        OK_PICK=$(( (OK_PICK + $1 + n) % n ))
    else
        n=${#FAIL_VARIANTS[@]}
        FAIL_PICK=$(( (FAIL_PICK + $1 + n) % n ))
    fi
    BG_KEY=""       # the incoming variant rebuilds its own backdrop table
}

# the name currently on screen, for the status bar in --scene mode
scene_name() {
    if [ "$SCENE_STATE" = building ]; then SCENE_NAME=building
    elif [ "$SCENE_STATE" = ok ]; then SCENE_NAME=${OK_VARIANTS[$OK_PICK]#scene_ok_}
    else SCENE_NAME=${FAIL_VARIANTS[$FAIL_PICK]#scene_fail_}
    fi
}

# ----------------------------------------------------------- building scene --

# Amber forge glow: the backdrop breathes, sparks drift up off the bottom
# edge, and under the banner an indeterminate progress bar runs a comet back
# and forth (a bright head with a fading tail each side; nine runs, so the
# bar costs nine segments however wide it is).
BLD_SPARK='˙·•'

# ---- shared by the night and window scenes: light laid over a painting ----

# px_lit row col n r g b: brighten n painted cells by (r g b), sampling the
# painting at the first of them. LIT is the color it came to, for a sprite
# that sits inside the light.
px_lit() {
    local r=$1 c=$2 n=$3 v a b d IFS=';'
    LIT=""
    (( r < 1 || r >= H || c > W || ! PX_ON )) && return
    (( c < 1 )) && { n=$(( n + c - 1 )); c=1; }
    (( c + n - 1 > W )) && n=$(( W - c + 1 ))
    (( n > 0 )) || return
    eval "v=\${PXC_$r[c-1]}"
    set -- $v "$4" "$5" "$6"
    a=$(( $1 + $4 )); b=$(( $2 + $5 )); d=$(( $3 + $6 ))
    (( a > 255 )) && a=255; (( b > 255 )) && b=255; (( d > 255 )) && d=255
    (( a < 0 )) && a=0; (( b < 0 )) && b=0; (( d < 0 )) && d=0
    LIT="$a;$b;$d"
    OUT+=$'\033['"$r;${c}H"$'\033[48;2;'"${LIT}m${SPACES:0:n}"
}

# one glyph on a given background, both "r;g;b"
px_on() { # row col fg bg text
    (( $1 < 1 || $1 >= H || $2 < 1 || $2 + ${#5} - 1 > W )) && return
    OUT+=$'\033['"$1;$2H"$'\033[38;2;'"$3"$'m\033[48;2;'"$4m$5"
}

px_stars() { # frame count lowest_row skip_from skip_to   (columns left clear)
    local f=$1 i x y l g span=$(( $3 > 1 ? $3 : 1 ))
    for (( i=0; i<$2; i++ )); do
        y=$(( 1 + (i * 7 + i / 3) % span )); x=$(( 1 + (i * 43 + i*i*7) % W ))
        (( x >= $4 && x <= $5 )) && continue
        l=$(( 120 + ${SIN[$(( (f * (1 + i % 2) + i*19) % 60 ))]} * 125 / 1000 - y * 40 / span ))
        case $(( i % 9 )) in 0) g="✦" ;; 4) g="⋆" ;; *) g="·" ;; esac
        case $(( i % 4 )) in
            0) px_put "$y" "$x" "$l;$(( l * 9 / 10 ));$(( l * 3 / 4 ))" "$g" ;;
            1) px_put "$y" "$x" "$(( l * 3 / 4 ));$(( l * 9 / 10 ));$(( l + 10 ))" "$g" ;;
            *) px_put "$y" "$x" "$l;$l;$(( l + 10 ))" "$g" ;;
        esac
    done
}

# snow in three depths: near flakes are bigger, brighter and faster
px_snow() { # frame count
    local f=$1 i n x y
    for (( i=0; i<$2; i++ )); do
        n=$(( i % 3 ))
        y=$(( 1 + (f * (2 + n) / 4 + i * 5 + i/3) % (H - 1) ))
        x=$(( 1 + (i * 31 + i*i*11 + f / 2) % W + (${SIN[$(( (f*2 + i*9) % 60 ))]} - 500) / 250 ))
        case $n in
            0) px_put "$y" "$x" "168;184;218" "·" ;;
            1) px_put "$y" "$x" "214;226;246" "•" ;;
            *) px_put "$y" "$x" "250;252;255" "❄" ;;
        esac
    done
}

# banner plus caption
px_ok() { # top "r g b" "shadow" caption "r;g;b"
    local top=$1
    (( top < 1 )) && top=1
    (( H >= 20 && W >= 60 )) || top=1
    if (( H >= 20 && W >= 60 )); then draw_big "$top" BANNER_OK $2 $3; top=$(( top + 6 ))
    else px_caption "$top" "${2// /;}" "✓  ALL GOOD"; top=$(( top + 1 )); fi
    px_caption "$top" "$5" "$4"
}

# --------------------------------------------------------- building scene ----

# A smithy at night: a brick forge with a bed of coals on the left, an anvil in
# the middle with the job on it, tools on the wall. The coals breathe, sparks
# climb, and the hammer comes down on a steady beat and throws a spray. Under
# the banner the comet bar runs as before.
ART_BUILDING='
grad(0,P-1, 26,17,13, 58,32,18)
for (y=0;y<P;y++) for (x=0;x<W;x++) {                  # brick wall, barely lit
    j=int(y/4); u=(x+(j%2)*5)%10; n=h(int((x+(j%2)*5)/10)*7+j*31)*.16+.9
    if (y%4==3||u==0) n*=.72
    i=y*W+x; R[i]*=n; G[i]*=n; B[i]*=n }
fl0=P-max(4,int(P*.12)); s=min(1,P/66)
for (y=fl0;y<P;y++) for (x=0;x<W;x++) {                # stone floor
    n=.8+.3*fbm(x/7,y/2); px(x,y,58*n,40*n,30*n,1) }
if (P>=50) {
    fx=int(W*.13); fw=int(min(W*.10,13)); fh=int(15*s)
    for (y=fl0-fh-5;y<fl0;y++) for (x=fx-fw-3;x<=fx+fw+3;x++) {   # the forge
        j=int(y/2); n=.85+.3*h(int((x+(j%2)*3)/6)+j*17); if ((x+(j%2)*3)%6==0) n*=.7
        px(x,y,104*n,58*n,42*n,1) }
    tri(fx-fw-3,fl0-fh-5,fx+fw+3,fl0-fh-5,fx-5,-4, 48,32,26,1)
    tri(fx+fw+3,fl0-fh-5,fx+5,-4,fx-5,-4, 48,32,26,1)
    rect(fx-fw-4,fl0-fh-6,fx+fw+4,fl0-fh-5, 128,82,58,1)
    for (x=fx-fw;x<=fx+fw;x++) { u=(x-fx)/fw; y0=fl0-fh+3+u*u*fh*.45     # arch
        for (y=int(y0);y<fl0;y++) { t=(y-y0)/(fl0-y0); px(x,y,30+170*t*t,12+66*t*t,8+14*t,1) } }
    for (i=0;i<70;i++) { x=fx+(h(i)*2-1)*(fw-1); y=fl0-1-h(i+40)*4*(1-(x-fx)*(x-fx)/fw/fw)
        k=h(i+90); px(x,y,190+65*k,60+130*k,20+50*k,1) }
    glow(fx,fl0-3,W*.34,P*.62, 150,66,18,.75)
    ax=int(W/2); ay=fl0+1                                                # the anvil
    disc(ax,ay+1,15*s,1.8, 20,13,10,.7)
    rect(ax-7,ay-3,ax+7,ay, 84,58,40,1); rect(ax-7,ay-3,ax+7,ay-3, 122,84,56,1)
    rect(ax-5,ay-4,ax+5,ay-4, 44,44,52,1); rect(ax-3,ay-6,ax+3,ay-5, 56,56,66,1)
    rect(ax-6,ay-9,ax+8,ay-7, 74,75,88,1); rect(ax-6,ay-9,ax+8,ay-9, 150,146,152,1)
    tri(ax-6,ay-9,ax-6,ay-7,ax-14,ay-9, 74,75,88,1); line(ax-13,ay-9,ax-6,ay-9,1,150,146,152,1)
    glow(ax,ay-10,W*.16,P*.24, 150,76,24,.7)
    rx=int(W*.80); ry=int(P*.60)                                         # tool rack
    if (W>=90) {
        rect(rx-2,ry-1,rx+18,ry, 92,60,38,1); rect(rx-2,ry-1,rx+18,ry-1,128,86,54,1)
        for (i=0;i<5;i++) { x=rx+i*4; n=6+int(h(i+2)*5)
            line(x,ry+1,x,ry+n,1,112,84,60,1)
            if (i%3==0) rect(x-1,ry+n-1,x+1,ry+n+1,108,104,112,1)
            else if (i%3==1) { px(x-1,ry+n,108,104,112,1); px(x+1,ry+n,108,104,112,1); px(x-1,ry+n+1,108,104,112,1); px(x+1,ry+n+1,108,104,112,1) }
            else { rect(x-1,ry+n,x,ry+n+2,124,118,122,1) } }
        bx=int(W*.70); for (y=fl0-9;y<=fl0+1;y++) { k=1-abs1(y-fl0+4)/22          # quench barrel
            for (x=bx-5;x<=bx+5;x++) { u=(x-bx)/5; n=k*(1-.45*(u+.3)*(u+.3)); if ((x-bx+20)%3==0) n*=.8
                if (y==fl0-7||y==fl0-1) px(x,y,96*n,92*n,98*n,1); else px(x,y,124*n,82*n,50*n,1) } }
        rect(bx-4,fl0-9,bx+4,fl0-9,60,74,88,1)
    }
}
for (x=0;x<W;x++) for (y=0;y<P;y++) { u=(x-W/2)/(W*.62); v=(y-P*.55)/(P*.75); n=1-.42*min(1,u*u+v*v); i=y*W+x; R[i]*=n;G[i]*=n;B[i]*=n }
'
scene_building() {
    local f=$1 lvl=${SIN[$(( ($1 * 2) % 60 ))]} i x y life ch top msg bw bx hw p span
    local fl0 fx fw ax ay k n g beat
    px_scene building "} function abs1(v){return v<0?-v:v} BEGIN{$ART_BUILDING" 2>/dev/null
    fl0=$(( 2*(H-1) - (2*(H-1)*12/100 > 4 ? 2*(H-1)*12/100 : 4) ))
    span=$(( H - 2 )); (( span < 4 )) && span=4

    if (( 2 * (H-1) >= 50 )); then
        fx=$(( W * 13 / 100 + 1 )); fw=$(( W / 10 > 13 ? 13 : W / 10 )); y=$(( fl0 / 2 ))
        # the coals: heat wandering through the bed, light washing the arch
        for (( i=-fw+1; i<fw; i+=2 )); do
            g=${SIN[$(( (f*2 + i*i*3 + i*17 + 600) % 60 ))]}
            px_put "$y" $(( fx + i )) "255;$(( 90 + g * 130 / 1000 ));$(( 24 + g * 70 / 1000 ))" "▄"
            (( i > -fw/2 && i < fw/2 )) && {
                g=${SIN[$(( (f*3 + i*23 + 600) % 60 ))]}
                (( g > 420 )) && px_put $(( y - 1 )) $(( fx + i )) \
                    "$(( 180 + g * 70 / 1000 ));$(( 60 + g * 110 / 1000 ));24" "▗"
                (( g > 760 )) && px_put $(( y - 2 )) $(( fx + i )) "220;110;34" "˙"; }
        done
        # the hammer: a slow lift, a fast fall, a spray on the hit
        ax=$(( W / 2 + 1 )); ay=$(( (fl0 + 1 - 10) / 2 + 1 )); beat=$(( f % 16 ))
        g=$(( 255 - beat * 5 ))
        px_put "$ay" $(( ax - 2 )) "255;$(( 200 - beat * 5 ));$(( 110 - beat * 5 ))" "▄▄▄▄▄"
        if (( beat < 3 )); then k=0
        elif (( beat < 6 )); then k=1
        elif (( beat < 14 )); then k=2
        else k=1; fi
        x=$(( ax + 1 )); y=$(( ay - 1 - k ))
        px_put "$y" $(( x - 2 )) "176;172;182" "▐██▌"
        px_put "$y" $(( x + 2 )) "150;104;66" "▄▄▄▄▄▄▄"
        if (( beat < 7 )); then
            for (( i=0; i<10; i++ )); do
                n=$(( i % 2 ? 1 : -1 ))
                p=$(( n * (3 + beat * (2 + i % 4)) ))
                y=$(( ay - beat * (1 + i % 3) / 2 + beat * beat / 9 ))
                (( beat < 3 )) && ch="•" || ch="·"
                px_put "$y" $(( ax + p )) "255;$(( 236 - beat * 22 ));$(( 170 - beat * 22 ))" "$ch"
            done
        fi
    fi

    # sparks: each rises on its own period and fades as it climbs
    for (( i=0; i<30; i++ )); do
        life=$(( (f * (2 + i % 3) / 2 + i * 37) % span ))
        y=$(( H - 1 - life ))
        if (( i % 3 )); then x=$(( 1 + W * 13 / 100 + life * (1 + i % 5) / 3 + (i * 7) % 11 - 5 ))
        else                 x=$(( 1 + (i * 29 + i * i * 7) % W )); fi
        x=$(( x + ${SIN[$(( (f + i * 11) % 60 ))]} / 340 ))
        p=$(( life * 1000 / span ))
        if (( p < 300 )); then ch="•"; elif (( p < 700 )); then ch="·"; else ch="˙"; fi
        px_put "$y" "$x" "$(( 255 - p * 90 / 1000 ));$(( 206 - p * 130 / 1000 ));$(( 110 - p * 80 / 1000 ))" "$ch"
    done

    top=$(( H/2 - 5 ))
    (( H >= 30 )) && top=$(( H/2 - 9 ))      # leaves the anvil room to work
    (( top < 1 )) && top=1
    if (( H >= 16 && W >= 52 )); then
        draw_big "$top" BANNER_BLD 255 $(( 222 + lvl/30 )) $(( 168 + lvl/20 ))  90 40 14
        top=$(( top + 7 ))
    else
        px_caption "$top" "255;220;160" "BUILDING…"
        top=$(( top + 2 ))
    fi

    # the comet bar: bright head, a fading tail each side, over a dark groove
    bw=$(( W - 12 )); (( bw > 56 )) && bw=56
    if (( bw >= 20 && top <= H - 3 )); then
        hw=16
        p=$(( (f * 3) % (2 * (bw - hw)) ))
        (( p > bw - hw )) && p=$(( 2 * (bw - hw) - p ))
        center "$bw"; x=$COL
        local runs=("$p:0" 3:120 2:170 1:220 4:255 1:220 2:170 3:120 "$(( bw - hw - p )):0") run w lv
        for run in "${runs[@]}"; do
            w=${run%%:*}; lv=${run#*:}
            (( w > 0 )) || continue
            if (( lv == 0 )); then sty_row 118 70 34 "$top"
            else sty_row 255 $(( 100 + lv * 134 / 255 )) $(( 20 + lv * 180 / 255 )) "$top"; fi
            ch=${SPACES:0:w}; put "$top" "$x" "$STY" "${ch// /━}"
            x=$(( x + w ))
        done
        top=$(( top + 2 ))
    fi
    local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' idx2=$(( (f/2) % 10 ))
    px_caption "$top" "255;228;186" "${spin:idx2:1}  cargo ${JOB}  ·  ${ELAPSED}s"
}

# ------------------------------------------------- happy scene: lighthouse ---

# A lighthouse on a headland under a low moon. The lamp really turns: each beam
# foreshortens as it swings toward us, flares, and lengthens down the other
# side, lighting the sea as it goes. A ketch comes home with its lantern lit.
ART_LIGHTHOUSE='
SY=2*hz
grad(0,SY-1, 8,13,38, 52,68,116)
for (y=0;y<SY;y++) for (x=0;x<W;x++) { n=fbm(x/19,y/4+7); if (n>.5) px(x,y,78,92,138,(n-.5)*1.7*y/SY) }
mx=int(W*.13); my=int(SY*.30); glow(mx,my,W*.24,SY*.62, 70,78,104,.8)
ball(mx,my,5,5, 246,240,214,-.6,-.6); disc(mx+1,my-1,1.3,1,206,200,182,.7); disc(mx-1,my+2,1,.8,210,204,186,.7)
for (y=SY;y<P;y++) for (x=0;x<W;x++) {                       # the sea
    t=(y-SY)/(P-SY); n=vn(x/(3+t*9),y*1.3); n=n*n
    px(x,y,mix(38,8,t)+30*n,mix(58,24,t)+40*n,mix(100,50,t)+44*n,1)
    g=1-abs1(x-mx)/(3+t*13); if (g>0&&n>.18) px(x,y,206,206,196,g*n*1.1) }
for (x=0;x<W;x++) below(x,SY-1.5-vn(x/8,3)*2.4*(x<W*.5), 34,46,84, SY-1)   # far shore
X0=lx-1; TY=SY-5
for (x=int(X0-W/6);x<W;x++) {                                # the headland
    u=x-X0; a=TY+fbm(x/4,2)*2-1; if (u<-W/16) { q=(-u-W/16)/(W/6-W/16); a+=q*q*9+vn(x/2,9)*3*q }
    b=SY+5+(u+W/6)/(W/3)*7+vn(x/3,5)*3; if (u<-W/10) b=SY+1+(u+W/6)/(W/6-W/10)*4+vn(x/3,5)*2
    for (y=int(a);y<b&&y<P;y++) { n=fbm(x/3,y/2.2); k=.55+n*.8-(y-a)/(b-a+1)*.35
        if (y<a+1.6) px(x,y,64*k+14,92*k+10,70*k+8,1); else px(x,y,84*k,84*k,98*k,1) }
    px(x,b,150,170,196,.35+.4*h(x)); px(x,b+1,90,116,156,.3*h(x+9)) }
hx=X0-int(W/16)-1; if (W>=80) {                              # the keepers cottage
    rect(hx-4,TY-3,hx+3,TY, 168,166,170,1); rect(hx+1,TY-3,hx+3,TY,120,120,132,1)
    tri(hx-5,TY-3,hx+4,TY-3,hx-.5,TY-7, 92,54,52,1); rect(hx+2,TY-7,hx+2,TY-5,80,56,54,1)
    px(hx-2,TY-2,255,208,120,1); px(hx-2,TY-1,255,196,104,1); glow(hx-2,TY-1,6,4,90,60,20,.7) }
T0=2*ly+1
for (y=T0;y<=TY;y++) { t=(y-T0)/(TY-T0+.01); w=2+t*1.3; c=int((TY-y)/4)%2   # the tower
    for (x=int(X0-w-1);x<=X0+w+1;x++) { u=(x-X0)/w; if (u*u>1.25) continue
        k=1.02-.32*(u+.45)*(u+.45); if (u>.5) k*=.82
        if (c) px(x,y,238*k,236*k,232*k,1); else px(x,y,204*k,60*k,58*k,1) } }
for (y=T0+3;y<TY-1;y+=7) px(X0,y,255,214,130,1)
rect(X0-1,TY-1,X0,TY,60,44,48,1)
rect(X0-4,T0-1,X0+4,T0-1, 58,60,74,1)
rect(X0-2,2*ly-2,X0+2,2*ly-1, 255,226,150,1)
px(X0-2,2*ly-2,70,60,66,1); px(X0+2,2*ly-2,70,60,66,1); px(X0-2,2*ly-1,70,60,66,1); px(X0+2,2*ly-1,70,60,66,1)
rect(X0-2,2*ly-3,X0+2,2*ly-3, 176,48,50,1); rect(X0-1,2*ly-4,X0+1,2*ly-4,206,66,64,1); px(X0,2*ly-5,190,180,170,1)
glow(X0,2*ly-2,W*.10,10, 120,96,50,.55)
'
scene_ok_lighthouse() {
    local f=$1 i x y k n g hz lx ly co si dir len hw d r
    hz=$(( H * 64 / 100 )); (( hz < 7 )) && hz=7; (( hz > H-3 )) && hz=$(( H-3 ))
    lx=$(( W - W/6 )); ly=$(( hz - 10 )); (( ly < 3 )) && ly=3
    px_scene lighthouse "} function abs1(v){return v<0?-v:v} BEGIN{hz=$hz;lx=$lx;ly=$ly;$ART_LIGHTHOUSE"
    px_stars "$f" 46 $(( hz - 4 )) $(( lx - 4 )) $(( lx + 4 ))

    # the beams: opposite each other, turning once in about six seconds
    co=$(( (${SIN[$(( (f + 15) % 60 ))]} - 500) * 2 )); si=$(( (${SIN[$(( f % 60 ))]} - 500) * 2 ))
    for dir in 1 -1; do
        len=$(( co * dir )); d=1; (( len < 0 )) && { len=$(( -len )); d=-1; }
        len=$(( W * len / 1000 ))
        for (( k=4; k<len; k+=3 )); do
            x=$(( lx + d * k )); (( d < 0 )) && x=$(( x - 2 ))
            (( x < -1 || x > W )) && break
            y=$(( ly + k * si * dir / 13000 ))
            g=$(( 96 - k * 78 / len )); hw=$(( k / 22 ))
            for (( n=-hw; n<=hw; n++ )); do
                (( y + n > hz )) && continue
                r=$(( n == 0 || hw == 0 ? g : g * (hw + 1 - (n < 0 ? -n : n)) / (hw + 1) ))
                px_lit $(( y + n )) "$x" 3 "$r" $(( r * 9 / 10 )) $(( r * 6 / 10 ))
            done
        done
    done
    # the lens, flaring as a beam swings across us
    g=$(( si < 0 ? -si : si ))
    if (( g > 900 )); then
        for (( k=3; k<=11; k++ )); do
            n=$(( 110 - k * 9 ))
            px_lit "$ly" $(( lx - k )) 1 "$n" $(( n * 9 / 10 )) $(( n / 2 ))
            px_lit "$ly" $(( lx + k )) 1 "$n" $(( n * 9 / 10 )) $(( n / 2 ))
        done
        px_put "$ly" $(( lx - 2 )) "255;255;236" "█████"
    else
        px_put "$ly" $(( lx - 1 )) "255;$(( 214 + g / 30 ));$(( 130 + g / 12 ))" "███"
    fi

    # swell: short crests sliding, longer and brighter toward us
    for (( i=0; i<44; i++ )); do
        y=$(( hz + 1 + (i * 5 + i / 7) % (H - 1 - hz) ))
        x=$(( (i * 37 + i*i*5 + f * (1 + i % 3) / 4) % (W + 8) - 4 ))
        (( x > lx - W/6 && y < hz + 7 )) && continue
        g=${SIN[$(( (f*2 + i*13) % 60 ))]}; (( g < 240 )) && continue
        g=$(( g * 60 / 1000 + (H - y) ))
        (( i % 3 )) && d="▁▁" || d="▁▂▁"
        px_put "$y" "$x" "$(( 50 + g ));$(( 84 + g ));$(( 126 + g ))" "$d"
    done
    # moonlight breaking up on the water
    for (( y=hz+1; y<H; y++ )); do
        g=${SIN[$(( (f*3 + y*23) % 60 ))]}
        (( g > 380 )) && px_put "$y" $(( W*13/100 + (${SIN[$(( (f*2 + y*17) % 60 ))]} - 500) / 220 )) \
            "$(( 150 + g / 12 ));$(( 154 + g / 12 ));$(( 160 + g / 14 ))" "▂▂▂"
    done

    # the ketch, bobbing
    x=$(( (f * 2 / 5) % (W + 18) - 9 )); (( x > lx - W/6 - 9 )) && x=$(( lx - W/6 - 9 ))
    y=$(( hz + 2 + (f / 9) % 2 ))
    px_put "$y"          $(( x + 3 )) "232;232;226" "▗█"
    px_put "$y"          $(( x + 5 )) "188;192;204" "▖"
    px_put $(( y + 1 ))  $(( x + 1 )) "240;238;230" "▗▟██"
    px_put $(( y + 1 ))  $(( x + 5 )) "196;200;212" "█▙"
    px_put $(( y + 2 ))  "$x" "128;72;52" "▜██████▛"
    px_put $(( y + 1 ))  $(( x + 7 )) "255;$(( 190 + ${SIN[$(( f*3 % 60 ))]} / 25 ));96" "•"
    px_put $(( y + 3 ))  $(( x + 2 )) "120;126;140" "▔ ▔▔"

    px_ok $(( hz / 2 - 7 < 2 ? 2 : hz / 2 - 7 )) "255 250 230" "34 42 84" "all clear, steady as she goes" "215;225;245"
}

# ------------------------------------------------------ happy scene: kites ----

# A blustery afternoon on the downs: three kites on their own gusts, each on a
# string running back to the hands of whoever is flying it.
ART_KITES='
SY=2*hz
grad(0,SY+6, 52,122,212, 208,232,250)
glow(W*.88,-2,W*.45,SY*.8, 110,94,54,.7)
for (y=0;y<SY;y++) for (x=0;x<W;x++) { n=fbm(x/26+y/18,y/3.2); if (n>.55) px(x,y,255,255,255,(n-.55)*1.8) }
for (k=0;k<3;k++) for (x=0;x<W;x++) {
    a=SY-7+k*3.2+sin(x*6.28/W*(1.2+k*.6)+k*2.4+1)*(3.4-k*.8)+sin(x*6.28/W*(3.7+k)+k)*.9
    if (k==0) below(x,a,136,178,192,P)
    if (k==1) { below(x,a,116,176,120,P)                       # hedged fields
        for (y=int(a+1);y<SY+4;y++) { q=int((x+y*2.2)/15); n=h(q*3+int((y-a)/3)); px(x,y,n>.5?152:98,n>.5?188:158,n>.5?104:92,.55)
            if (int((x+y*2.2)%15)==0) px(x,y,62,116,74,.6) } }
    if (k==2) for (y=int(a);y<P;y++) { t=(y-a)/(P-a+1); n=.86+fbm(x/8+y/3,y/2.5)*.28; if (y<a+1.5) n+=.12
        px(x,y,mix(128,44,t)*n,mix(196,120,t)*n,mix(84,46,t)*n,y<a?1-(a-y):1) } }
for (i=0;i<7;i++) { x=W*(.56+i*.013); disc(x,SY-5+h(i)*1.5,1.8,1.6,66,122,78,.9) }
if (W>=80) { x=int(W*.62)+9; rect(x-3,SY-5,x+2,SY-3,232,226,214,1); tri(x-4,SY-5,x+3,SY-5,x-.5,SY-9,176,84,66,1); px(x,SY-4,90,92,110,1) }
split("214 92 74 66 96 168 236 178 70",co," ")
for (i=0;i<3;i++) { x=ax[i]-1; y=2*hz                          # the flyers
    if (y+8>=P) continue
    disc(x+3,y+7,5,1, 40,84,44,.55)
    rect(x,y,x,y+1, 238,196,162,1); px(x+1,y,238,196,162,.9); px(x,y-1,84,54,40,1); px(x+1,y-1,84,54,40,1); px(x+1,y+1,214,170,140,1)
    rect(x-1,y+2,x+1,y+4, co[i*3+1],co[i*3+2],co[i*3+3],1); rect(x+1,y+2,x+1,y+4,co[i*3+1]*.75,co[i*3+2]*.75,co[i*3+3]*.75,1)
    line(x-1,y+5,x-2,y+7,1,50,58,92,1); line(x+1,y+5,x+2,y+7,1,42,48,80,1) }
'
scene_ok_kites() {
    local f=$1 i x y n hz ax kx ky s steps sx dx px_ g fr fg fb art="" rows
    hz=$(( H * 72 / 100 )); (( hz < 6 )) && hz=6; (( hz > H-3 )) && hz=$(( H-3 ))
    for i in 0 1 2; do art+="ax[$i]=$(( W/6 + i * (W/3) > W-3 ? W-3 : W/6 + i * (W/3) ));"; done
    px_scene kites "hz=$hz;$art$ART_KITES"

    # fair-weather cloud, shaded underneath
    for i in 0 1 2 3; do
        y=$(( 2 + (i * 5) % (hz - 6 > 1 ? hz - 6 : 1) ))
        x=$(( (f * (3 + i % 3) / 10 + i * 43) % (W + 34) - 17 )); n=0
        while :; do
            eval "rows=\${CLOUD$(( i % 3 + 1 ))[$n]:-}"; [ -n "$rows" ] || break
            (( y + n < hz - 2 )) && px_put $(( y + n )) "$x" "$(( 255 - n * 12 ));$(( 255 - n * 8 ));$(( 255 - n * 3 ))" "$rows"
            n=$(( n + 1 ))
        done
    done
    for i in 0 1; do
        x=$(( (f * 4 / 10 + i * 27) % (W + 18) - 9 )); y=$(( 2 + i * 2 + hz / 8 ))
        case $(( (f / 4 + i) % 3 )) in 0) rows="╲╱" ;; 1) rows="──" ;; *) rows="╱╲" ;; esac
        px_put "$y" "$x" "70;84;118" "$rows"
    done

    for i in 0 1 2; do
        ax=$(( W/6 + i * (W/3) )); (( ax > W-3 )) && ax=$(( W - 3 ))
        kx=$(( ax + 7 + (${SIN[$(( (f + i*17) % 60 ))]} - 500) * (W/9) / 500 ))
        ky=$(( 2 + i + (${SIN[$(( (f*2 + i*23) % 60 ))]} - 500) * (hz/5) / 700 + hz / 5 ))
        (( ky > hz - 6 )) && ky=$(( hz - 6 )); (( ky < 1 )) && ky=1
        case $i in
            0) fr=244; fg=74;  fb=84  ;;
            1) fr=255; fg=190; fb=50  ;;
            *) fr=140; fg=104; fb=240 ;;
        esac
        # the string bows downwind on its way to the hands
        steps=$(( hz + 1 - ky - 2 )); (( steps < 1 )) && steps=1; px_=$kx
        for (( s=1; s<=steps; s++ )); do
            g=$(( s * 1000 / steps ))
            sx=$(( kx + (ax + 2 - kx) * s / steps + 3 * g * (1000 - g) / 250000 ))
            dx=$(( sx - px_ )); px_=$sx
            if (( dx == 0 )); then rows="│"; elif (( dx > 0 )); then rows="╲"; else rows="╱"; fi
            px_put $(( ky + 2 + s )) "$sx" "214;226;240" "$rows"
        done
        # arms up to the string, giving and taking
        n=$(( (f / 5 + i) % 3 ))
        px_put $(( hz + 1 )) $(( ax + 2 )) "238;196;162" "╱"
        # bows on the tail, snapping behind the kite
        for (( n=1; n<=5; n++ )); do
            x=$(( kx + n * 2 / 3 + (${SIN[$(( (f*4 + i*11 + 600 - n*9) % 60 ))]} - 500) * (n + 1) / 900 ))
            (( n % 2 )) && px_put $(( ky + 2 + n )) "$x" "255;250;236" "▚" ||
                           px_put $(( ky + 2 + n )) "$x" "$fr;$fg;$fb" "▞"
        done
        # the sail: one side in the light, the other turned away
        px_put "$ky" $(( kx - 1 )) "$fr;$fg;$fb" "▄█"
        px_put "$ky" $(( kx + 1 )) "$(( fr*7/10 ));$(( fg*7/10 ));$(( fb*7/10 ))" "▄"
        px_put $(( ky + 1 )) $(( kx - 2 )) "$fr;$fg;$fb" "▀██"
        px_put $(( ky + 1 )) $(( kx + 1 )) "$(( fr*7/10 ));$(( fg*7/10 ));$(( fb*7/10 ))" "█▀"
        px_put $(( ky + 2 )) "$kx" "$(( fr*8/10 ));$(( fg*8/10 ));$(( fb*8/10 ))" "▀"
    done

    # grass combed by the same wind, and seed blowing through
    for (( i=0; i<22; i++ )); do
        y=$(( hz + 3 + (i * 5 + i / 5) % (H - hz - 3 > 0 ? H - hz - 3 : 1) ))
        x=$(( 1 + (i * 29 + i*i*7) % W ))
        case $(( (${SIN[$(( (f*2 + 600 - x) % 60 ))]}) / 334 )) in 0) rows="╷" ;; 1) rows="ψ" ;; *) rows="⟋" ;; esac
        [ "$rows" = "⟋" ] && rows="╱"
        if (( i % 6 == 0 )); then px_put "$y" "$x" "250;232;120" "✿"
        else px_put "$y" "$x" "$(( 150 - (y - hz) * 3 ));$(( 214 - (y - hz) * 5 ));98" "$rows"; fi
    done
    for (( i=0; i<14; i++ )); do
        px_put $(( hz - 3 + (i * 3 + (f + i * 9) / 14) % 7 )) $(( 1 + (i * 37 + i*i*5 + f * 3) % W )) "255;255;232" "˙"
    done
    px_ok $(( hz / 3 - 2 )) "255 255 255" "40 92 160" "the wind is with us" "240;248;255"
}
# ---------------------------------------------------- happy scene: village ----

# Snow-roofed houses, shared by the village and the sleigh scenes.
#   house(x,w,by,wh,rh, r,g,b, sd)  walls x..x+w-1 standing on pixel row by,
#   wh high, under a snowed roof rh high; chimney near the right end
#   lit(x,y,w,h)  a lit window with its cross and halo
#   pine(cx,by,ht, k)  snow-laden pine, k scales its brightness
ART_SNOW_FN='} function abs1(v) { return v<0?-v:v }
function lit(x,y,w,ht) { rect(x,y,x+w-1,y+ht-1,255,206,116,1); rect(x,y+ht-1,x+w-1,y+ht-1,246,170,84,1); glow(x+w/2-.5,y+ht/2,w+5,ht+5,84,54,18,.6) }
function house(x,w,by,wh,rh,r,g,b,sd,  i,j,y,q,n,a) {
    for (y=by-wh+1;y<=by;y++) for (i=0;i<w;i++) { n=(1-.35*i/w)*((by-y)%3==0?.84:1)*(.94+.12*h(i*3+y+sd)); px(x+i,y,r*n,g*n,b*n,1) }
    rect(x,by-wh+1,x+w-1,by-wh+1,r*.45,g*.45,b*.5,1)
    j=x+w-4; rect(j,by-wh-rh-2,j+1,by-wh-1,118,74,64,1); rect(j+1,by-wh-rh-2,j+1,by-wh-1,84,54,52,1); rect(j-1,by-wh-rh-3,j+2,by-wh-rh-3,236,242,252,1)
    for (i=0;i<rh;i++) { y=by-wh-i; q=i*.8
        for (a=int(x-2+q);a<=x+w+1-q;a++) { n=1-.16*(a-x)/w-(rh-i)/rh*.12+(i==rh-1?.05:0); px(a,y,232*n,240*n,min(255,255*n),1) } }
    for (a=x-2;a<=x+w+1;a++) if (h(a*7+sd)>.62) px(a,by-wh+1,214,228,250,.9)
}
function pine(cx,by,ht,k,  y,q,f,w,x,n) {
    rect(cx,by-1,cx,by,70*k,48*k,38*k,1)
    for (y=by-ht;y<by-1;y++) { q=(y-by+ht)/ht; f=q*4; f-=int(f); w=ht*.34*(q*.72+f*.34)
        for (x=int(cx-w);x<=cx+w;x++) { n=k*(.8+.4*h(x*5+y*3)-(x>cx?.2:0)-f*.2)
            if ((f<.3&&h(x+y*9)>.35)||(f>.62&&abs1(x-cx)>w-1.3)) px(x,y,206*k,220*k,min(255,244*k),1); else px(x,y,34*n,84*n,66*n,1) } } }
BEGIN {'

# A snowed-in village after dark: gabled roofs under a foot of snow, light from
# the windows lying on the drifts, pines up the hill behind, chimneys smoking.
ART_VILLAGE='
SY=2*(gr-1)
grad(0,SY, 9,14,40, 62,72,120)
mx=int(W*.84); my=int(P*.14); glow(mx,my,W*.26,P*.42,66,72,96,.8); ball(mx,my,4.4,4.4,244,240,222,-.7,-.5); disc(mx+1,my,1.1,.9,206,204,196,.7)
for (y=0;y<SY;y++) for (x=0;x<W;x++) { n=fbm(x/20+3,y/4); if (n>.54) px(x,y,86,96,142,(n-.54)*1.5) }
for (x=0;x<W;x++) { a=SY-10+sin(x*6.28/W*1.3+.6)*5+vn(x/6,1)*1.5; for (y=int(a);y<SY;y++) { t=(y-a)/12; px(x,y,mix(98,132,t),mix(112,146,t),mix(158,190,t),y<a?1-(a-y):1) } }
for (i=0;i<W/3;i++) { x=int(h(i*3+1)*W); a=SY-9+sin(x*6.28/W*1.3+.6)*5; pine(x,int(a+2+h(i)*3),6+int(h(i+5)*5),.62) }
for (y=SY;y<P;y++) for (x=0;x<W;x++) { t=(y-SY)/(P-SY); n=.93+.13*vn(x/14+y/9,y/3)+(vn(x/16,y/4)>.62?.03:0)
    px(x,y,mix(196,150,t)*n,mix(208,166,t)*n,min(255,mix(240,214,t)*n),1) }
for (x=0;x<W;x++) below(x,SY-1.2-vn(x/7,4)*1.6,206,216,242,SY)
n=split("124 74 60 96 84 104 132 92 58 104 66 74",co," ")
for (i=0;i<4;i++) { house(hx[i]-1,hw,SY-1+1,7+(i%2)*4,6, co[i*3+1],co[i*3+2],co[i*3+3],i)
    x=hx[i]-1; b=SY
    rect(x+hw-5,b-3,x+hw-3,b,72,44,40,1); px(x+hw-3,b-1,236,190,90,1); rect(x+hw-6,b-4,x+hw-2,b-4,226,234,250,1)
    lit(x+1,2*(gr-3),2,2); if (hw>10) lit(x+4,2*(gr-3),2,2); if (i%2) { lit(x+2,2*(gr-5),2,2); if (hw>10) lit(x+hw-4,2*(gr-5),2,2) }
    for (y=SY+1;y<SY+8&&y<P;y++) for (u=-2-(y-SY)*.6;u<7+(y-SY)*.3;u++) px(x+1+u,y,255,206,130,.34*(1-(y-SY)/8))      # light on the snow
    for (y=SY+1;y<SY+3;y++) for (u=0;u<hw;u++) px(x+u+2,y,120,136,186,.25) }
for (i=0;i<2;i++) { x=int(W*(i?.86:.10)); pine(x,min(P-1,SY+9+i*2),15+i*3,.95); disc(x+3,min(P-1,SY+9+i*2),6,1,120,134,184,.4) }
x=int(W*.47); y0=min(P-1,SY+7); if (P-SY>8) { rect(x,y0-13,x,y0,40,42,58,1); rect(x-1,y0-16,x+1,y0-14,255,220,140,1); rect(x-1,y0-17,x+1,y0-17,232,240,252,1); glow(x,y0-15,14,13,96,72,34,.8); disc(x,y0+1,11,1.8,255,222,160,.35) }
for (i=0;i<26;i++) { t=i/26; x=W*.62-t*W*.30+sin(t*9)*1.5; y=SY+2+t*(P-SY-2); px(x+(i%2)*2,y,136,152,200,.7) }        # footprints
'
scene_ok_village() {
    local f=$1 i n x y gr hw hx=() art="" top g
    gr=$(( H * 78 / 100 )); (( gr < 6 )) && gr=6; (( gr > H-2 )) && gr=$(( H-2 ))
    hw=$(( W / 8 )); (( hw < 8 )) && hw=8; (( hw > 18 )) && hw=18
    for i in 0 1 2 3; do hx[i]=$(( 3 + i * (W / 4) + (W/4 - hw) / 3 )); art+="hx[$i]=${hx[i]};"; done
    px_scene village "$ART_SNOW_FN gr=$gr;hw=$hw;$art$ART_VILLAGE"
    px_stars "$f" 30 $(( gr / 2 )) $(( W * 80 / 100 )) $(( W * 90 / 100 ))

    for i in 0 1 2 3; do
        x=${hx[i]}; top=$(( gr - 3 - 3 - 2 - (i % 2) * 2 ))
        # someone turning in for the night, someone up again
        if (( ${SIN[$(( (f / 2 + i*27) % 60 ))]} < 240 )); then
            px_on $(( gr - 2 )) $(( x + 1 )) "58;52;74" "74;64;84" "▄▄"
            (( i % 2 )) && px_on $(( gr - 4 )) $(( x + 2 )) "58;52;74" "74;64;84" "▄▄"
        elif (( i % 2 == 0 && (f / 6 + i) % 9 == 0 )); then
            px_on $(( gr - 2 )) $(( x + 1 )) "120;78;50" "255;206;116" "▗"
        fi
        # smoke, thinning as it leans off downwind
        for (( n=0; n<7; n++ )); do
            g=$(( 62 - n * 8 ))
            px_lit $(( top - n )) $(( x + hw - 4 + n * n / 7 + (${SIN[$(( (f*2 + i*13 + 600 - n*8) % 60 ))]} - 500) / 400 )) \
                $(( n > 3 ? 3 : 2 )) "$g" "$g" $(( g - 6 ))
        done
    done
    px_snow "$f" 66
    px_ok $(( gr / 2 - 6 )) "250 252 255" "24 32 74" "all quiet, everyone warm inside" "206;218;244"
}

# ----------------------------------------------------- happy scene: desert ----

# A meteor shower over high desert: the milky way with its dark rift, buttes on
# the skyline, saguaros, and a tent pitched by a campfire that lights the sand.
ART_DESERT='} function sag(x,by,ht,k,  y,n) {
    for (y=by-ht;y<=by;y++) { px(x-1,y,28*k,50*k,44*k,y==by-ht?0:1); px(x,y,44*k,74*k,58*k,1); px(x+1,y,22*k,38*k,40*k,y==by-ht?0:1) }
    if (ht<7) return
    y=by-int(ht*.45); line(x-4,y,x-1,y,1,30*k,54*k,46*k,1); line(x-4,y-int(ht*.28),x-4,y,1,40*k,68*k,54*k,1)
    y=by-int(ht*.60); line(x+1,y,x+4,y,1,26*k,44*k,42*k,1); line(x+4,y-int(ht*.22),x+4,y,1,32*k,56*k,48*k,1) }
BEGIN { SY=2*(hz-1)
grad(0,SY, 5,7,24, 48,38,72); glow(W*.62,SY+2,W*.6,P*.30,64,34,34,.8)
for (y=0;y<SY;y++) for (x=0;x<W;x++) {
    d=(x-W*.10-y*W/P*.95)/(W*.13); e=exp(-d*d)*(1-.5*y/SY); if (e<.03) continue
    n=fbm(x/7,y/5); q=fbm(x/9+20,y/4+(x-y)/14); v=e*(.25+n*1.1); if (q>.5) v*=1-(q-.5)*2.6*exp(-d*d*5)
    i=y*W+x; R[i]+=104*v; G[i]+=88*v; B[i]+=138*v
    if (h(x*3+y*71)>.988-e*.012) px(x,y,206,206,240,.12+.4*h(x+y)) }
for (x=0;x<W;x++) { a=SY-2-vn(x/10,3)*3                                   # buttes, two ranges
    q=abs1(x-W*.36)/(W*.055); if (q<1.7) a=min(a,SY-3-10*clamp((1.7-q)*2,0,1)-(q<.55?2:0))
    q=abs1(x-W*.50)/(W*.018); if (q<1.8) a=min(a,SY-3-9*clamp((1.8-q)*1.6,0,1))
    q=abs1(x-W*.88)/(W*.09); if (q<1.5) a=min(a,SY-3-12*clamp((1.5-q)*2.2,0,1))
    for (y=int(a);y<=SY+1;y++) { t=(y-a)/14; n=.9+.2*vn(x/2,1)+((y+int(vn(x/9,2)*2))%4==0?.12:0); px(x,y,mix(66,52,t)*n,mix(46,38,t)*n,mix(66,60,t)*n,1) } }
for (y=SY;y<P;y++) for (x=0;x<W;x++) { t=(y-SY)/(P-SY)                     # the pan, rippled
    n=.84+.22*fbm(x/9,y/2)+.07*sin(y*2.1+sin(x/9)*2+x/22); px(x,y,mix(92,54,t)*n,mix(68,38,t)*n,mix(76,46,t)*n,1) }
fx=fcx-1; fy=P-4
if (P-SY>=12) {
    glow(fx,fy,W*.24,(P-SY)*1.25, 150,74,24,.95)
    tx=fx+min(20,W*.18); tri(tx-8,fy+1,tx+8,fy+1,tx,fy-10, 176,112,64,1); tri(tx,fy-10,tx+8,fy+1,tx+13,fy, 92,60,52,1)
    tri(tx-3,fy+1,tx+2,fy+1,tx-.5,fy-7, 52,32,30,1); line(tx,fy-12,tx,fy-10,1,150,110,80,1)
    disc(fx,fy+2,5,1.2,34,24,24,.7); for (i=-2;i<=2;i++) px(fx+i*2,fy+2-(i*i<3?0:1)+1,118,104,104,1); line(fx-2,fy+1,fx+2,fy+1,1,96,54,32,1)
    rect(fx-11,fy,fx-7,fy+1,104,66,42,1); rect(fx-11,fy,fx-7,fy,150,94,56,1) }
sag(int(W*.045)+1,SY+4,13,1); sag(int(W*.70),SY+5,17,.95); sag(int(W*.79),SY+1,8,.8); sag(int(W*.55),SY+1,6,.75); sag(int(W*.95),min(P-1,SY+11),20,.9)
for (i=0;i<26;i++) { x=h(i)*W; y=SY+2+h(i+30)*(P-SY-3); k=1-.4*(y-SY)/(P-SY)
    if (i%3==0) { px(x-1,y,84*k,88*k,62*k,1); px(x,y-1,98*k,102*k,70*k,1); px(x+1,y,64*k,70*k,54*k,1); px(x,y,70*k,74*k,54*k,1) }
    else { px(x,y,128*k,100*k,98*k,1); px(x+1,y,84*k,62*k,68*k,1); px(x,y+1,44,30,38,.7); px(x+1,y+1,44,30,38,.7) } }
'
ART_DESERT="} function abs1(v) { return v<0?-v:v } BEGIN { $ART_DESERT"
scene_ok_desert() {
    local f=$1 i n k r x y g hz ph sx sy fx fy ch
    hz=$(( H * 70 / 100 )); (( hz < 5 )) && hz=5; (( hz > H-3 )) && hz=$(( H-3 ))
    fx=$(( W / 6 )); (( fx < 14 )) && fx=14
    px_scene desert "hz=$hz;fcx=$fx;${ART_DESERT}"
    px_stars "$f" 60 $(( hz - 7 > 2 ? hz - 7 : 2 )) 0 0

    # meteors: long tapering trails, a flare at the head as each burns out
    for k in 0 1 2 3; do
        ph=$(( (f * 2 + k * 17) % 70 )); (( ph > 22 )) && continue
        sx=$(( 6 + (k * 29 + k*k*7) % (W - 12) + ph * 3 )); sy=$(( 1 + (k * 3) % (hz / 2 > 1 ? hz / 2 : 1) + ph ))
        (( sy > hz - 6 )) && continue
        for (( n=8; n>=0; n-- )); do
            g=$(( 255 - n * 26 ))
            (( n )) && ch="╲" || ch="✦"
            px_put $(( sy - n )) $(( sx - n * 2 )) "$g;$(( g - n * 3 ));$(( g > 215 ? 255 : g + 36 ))" "$ch"
            (( n && n < 5 )) && px_put $(( sy - n )) $(( sx - n * 2 + 1 )) "$(( g / 2 + 20 ));$(( g / 2 + 20 ));$(( g / 2 + 60 ))" "╲"
        done
    done

    fy=$(( H - 2 ))
    if (( 2 * (H - hz) >= 12 )); then
        # firelight wandering over the sand
        g=$(( ${SIN[$(( (f*5) % 60 ))]} / 90 + ${SIN[$(( (f*7) % 60 ))]} / 120 ))
        px_lit "$fy" $(( fx - 5 )) 3 $(( g * 3 )) $(( g * 3 / 2 )) "$(( g / 2 ))"
        px_lit "$fy" $(( fx + 3 )) 3 $(( g * 3 )) $(( g * 3 / 2 )) "$(( g / 2 ))"
        # flames: three tongues, each licking on its own time
        for n in -1 0 1; do
            k=${SIN[$(( (f * 7 + n * 23 + 60) % 60 ))]}
            px_put "$fy" $(( fx + n )) "255;$(( 150 + k / 14 + (n ? 0 : 50) ));$(( n ? 40 : 96 ))" "█"
            if (( n == 0 )); then
                (( k > 420 )) && ch="█" || ch="▄"
                px_put $(( fy - 1 )) "$fx" "255;$(( 176 + k / 16 ));58" "$ch"
                (( k > 640 )) && px_put $(( fy - 2 )) "$fx" "250;128;34" "▄"
            else
                (( k > 500 )) && px_put $(( fy - 1 )) $(( fx + n )) "250;126;34" "▄"
            fi
        done
        for (( i=0; i<9; i++ )); do
            n=$(( (f / 2 + i * 5) % 11 ))
            px_put $(( fy - 2 - n )) $(( fx + (i % 3) - 1 + (${SIN[$(( (f*2 + i*17) % 60 ))]} - 500) * n / 2600 )) \
                "$(( 255 - n * 12 ));$(( 190 - n * 13 ));$(( 90 - n * 5 ))" "·"
        done
    fi
    px_ok $(( hz / 3 - 2 )) "245 248 255" "26 26 66" "clear all the way out" "190;200;238"
}

# ----------------------------------------------------- happy scene: window ----

# Indoors on a wet night: a lamp and an armchair one side, books the other, and
# through the panes a town blurred by rain. Lightning goes by a long way off.
# The mug on the sill is still steaming. Rain keeps to the glass: it is simply
# not drawn on the glazing bars or in front of what stands on the sill.
ART_WINDOW='
x0=px1-1; x1=px2-1; y0=2*(py1-1); y1=2*py2-1; mx=mid-1; cy=2*(cr-1); SL=2*(sill-1)
for (y=0;y<P;y++) for (x=0;x<W;x++) { n=.94+.07*vn(x/3,y/9); if (x%8<4) n*=1.05; if (x%8==0||x%8==4) n*=.95     # papered wall
    px(x,y,72*n,48*n,46*n,1) }
for (y=y0;y<=y1;y++) for (x=x0;x<=x1;x++) { t=(y-y0)/(y1-y0+1); n=fbm(x/13,y/4); px(x,y,mix(20,74,t),mix(26,74,t),mix(48,98,t),1); px(x,y,96,102,128,max(0,n-.42)*.9) }
SK=2*(sk-1)
for (k=0;k<2;k++) for (b=0;x0+b*(6-k)<=x1;b++) { q=h(b*3+k*41+5); bw=6-k; tp=SK+(y1-SK)*(k?.34:-.12)+q*(y1-SK)*.42
    for (x=x0+b*bw;x<x0+b*bw+bw-(k?1:0)&&x<=x1;x++) for (y=int(tp);y<=y1;y++) { if (k) px(x,y,22+q*8,25+q*8,40+q*8,1); else px(x,y,50+q*8,54+q*8,78+q*8,1) }
    if (q>.7) rect(x0+b*bw+2,tp-3,x0+b*bw+2,tp,k?24:52,k?27:56,k?42:80,1)
    for (y=int(tp)+2;y<y1-1;y+=3) for (x=x0+b*bw+1;x<x0+b*bw+bw-2&&x<x1;x+=2) if (h(x*7+y*13+k)>.62) px(x,y,236,176,92,k?.75:.35) }
for (i=0;i<9;i++) { x=x0+4+h(i+3)*(x1-x0-8); y=SK+h(i+60)*(y1-SK-2); q=h(i+9); disc(x,y,2.2,1.7,q>.5?255:120,q>.5?176:160,q>.5?90:220,.24) }  # wet-glass bokeh
for (y=y0;y<=y1;y++) { px(x0+3+(y-y0)*.42,y,255,226,176,.13); px(x0+4+(y-y0)*.42,y,255,226,176,.16); px(x0+5+(y-y0)*.42,y,255,226,176,.10); px(x0+9+(y-y0)*.42,y,255,226,176,.07) }
# frame and glazing bars, lit from the lamp side
rect(x0-3,y0-3,x1+3,y0-1,124,82,56,1); rect(x0-3,y0-3,x1+3,y0-3,164,114,78,1); rect(x0-1,y0-1,x1+1,y0-1,70,44,34,1)
rect(x0-3,y0-3,x0-1,y1+1,142,96,64,1); rect(x0-1,y0-1,x0-1,y1+1,76,48,36,1); rect(x1+1,y0-3,x1+3,y1+1,112,74,52,1); rect(x1+3,y0-3,x1+3,y1+1,82,54,42,1)
rect(mx,y0,mx,y1,134,90,62,1); rect(mx+1,y0,mx+1,y1,84,56,42,1); rect(x0,cy,x1,cy,134,90,62,1); rect(x0,cy+1,x1,cy+1,80,52,40,1)
# curtains
for (k=0;k<2;k++) for (y=max(0,y0-5);y<SL+1;y++) { t=(y-y0)/(y1-y0); w=min(W*.06,7)*(1-.35*exp(-(t-.62)*(t-.62)*16))
    for (i=0;i<w;i++) { x=k?x1+4+i:x0-4-i; n=.72+.34*sin(i*1.7+t*2)*(t<.62?1:.8)+(k?-.12:.1); if (y>SL*.62-1&&y<SL*.62+2) px(x,y,214,166,84,1); else px(x,y,150*n,52*n,54*n,1) } }
rect(x0-12,max(0,y0-6),x1+12,max(0,y0-6),188,142,78,1); 
# sill, then panelling below it
rect(x0-6,SL,x1+6,SL,196,146,102,1); rect(x0-6,SL+1,x1+6,SL+1,126,86,58,1)
for (y=SL+2;y<P;y++) for (x=0;x<W;x++) { n=(x%14==0)?.6:((x%14==1)?1.16:1); n*=.92+.12*vn(x/2,y/5); if (y==SL+2) n*=.7; px(x,y,84*n,54*n,40*n,1) }
rect(0,P-1,W-1,P-1,52,34,28,1)
if (x0>20) {
    lx=int(x0*.26); ly=int(P*.36)                                           # the lamp and the chair
    glow(lx,ly+3,W*.33,P*.62,150,96,40,.95); glow(lx,ly+4,W*.13,P*.24,110,84,40,.7)
    rect(lx,ly+5,lx,P-3,128,98,58,1); rect(lx-3,P-3,lx+3,P-2,108,80,48,1)
    for (y=ly-3;y<=ly+4;y++) { w=2.4+(y-ly+3)*.55; for (x=int(lx-w+.5);x<=lx+w;x++) { u=(x-lx)/w; px(x,y,255,224-22*u*u-(ly+4-y)*3,158-46*u*u-(ly+4-y)*4,1) } }
    ax=int(x0*.62); by=P-2; n=min(7,x0*.2)
    disc(ax,by,n+3,1.4,30,20,18,.6)
    for (y=by-15;y<=by-1;y++) for (x=ax-n;x<=ax+n;x++) { u=(x-ax)/n; if (y<by-13&&u*u>.7) continue; q=1.06-.34*(u+1)/2-.1*((y-by+15)%6==0); px(x,y,64*q+26,96*q+8,88*q,1) }
    rect(ax-n+2,by-6,ax+n-2,by-4,118,142,122,1); rect(ax-n+2,by-3,ax+n-2,by-3,48,66,62,1)
    rect(ax-n-1,by-8,ax-n+1,by-1,112,136,118,1); rect(ax+n-1,by-8,ax+n+1,by-1,62,86,80,1); rect(ax-n,by,ax-n,by+1,70,44,32,1); rect(ax+n,by,ax+n,by+1,56,36,28,1) }
if (W-1-x1>20) {
    sx=x1+4+int(min(W*.06,7))+2; ex=W-3                                       # bookshelves
    rect(sx,int(P*.22),ex,P-2,86,56,42,1); 
    for (s=0;s<4;s++) { a=int(P*.22)+1+int(s*(P*.76)/4); b=int(P*.22)+int((s+1)*(P*.76)/4)-1; rect(sx+1,a,ex-1,b,38,26,28,1)
        for (x=sx+1;x<ex;x++) { q=h(x*3+s*19); if (q<.14) continue; t=int((b-a)*(.18+.35*h(x+s*7)))
            n=.62+.2*h(x+3); k=int(h(x*5+s)*5); for (y=a+t;y<=b;y++) px(x,y,(k==0?170:k==1?62:k==2?190:k==3?74:140)*n,(k==0?64:k==1?96:k==2?146:k==3?116:94)*n,(k==0?58:k==1?122:k==2?80:k==3?84:120)*n,1)
            px(x,a+t+2,214,178,110,.45) }
        rect(sx,b+1,ex,b+1,128,86,60,1) } }
# the mug and the plant on the sill
x=x0+3; y=SL-5; rect(x,y,x+4,y+4,238,232,220,1); rect(x+4,y,x+4,y+4,184,174,168,1); rect(x,y,x+4,y,104,62,42,1); rect(x,y+2,x+3,y+2,92,130,168,1); px(x+5,y+1,214,206,196,1); px(x+6,y+2,214,206,196,1); px(x+5,y+3,190,182,174,1)
x=x1-5; for (y=SL-4;y<SL;y++) rect(x-2-(y<SL-2?1:0),y,x+2+(y<SL-2?1:0),y,186-(y-SL)*4,98,66,1); rect(x+1,SL-4,x+3,SL-3,140,72,54,1)
for (i=0;i<11;i++) { a=3.14*(i+.5)/11; r=4+3.4*h(i+2); for (t=0;t<=1;t+=.12) px(x+cos(a)*r*t*1.05,SL-5-sin(a)*r*1.35*t+t*t*2,60+50*t,128+56*t,72+20*t,1) }
'
scene_ok_window() {
    local f=$1 r i n x y p g top py1 py2 px1 px2 sill sk wide mid cr cyc slant flash
    py1=$(( 2 + H/12 )); sill=$(( H - 4 )); (( sill < py1 + 3 )) && sill=$(( py1 + 3 ))
    (( sill > H-1 )) && sill=$(( H - 1 ))
    py2=$(( sill - 1 )); (( py2 < py1 )) && py2=$py1
    px1=$(( W/2 - W/4 )); (( px1 < 5 )) && px1=5
    px2=$(( W/2 + W/4 )); (( px2 > W-4 )) && px2=$(( W - 4 ))
    wide=$(( px2 - px1 + 1 )); mid=$(( (px1 + px2) / 2 )); cr=$(( py1 + (py2 - py1) / 5 ))
    sk=$(( py2 - (py2 - py1) / 3 ))
    px_scene window "px1=$px1;px2=$px2;py1=$py1;py2=$py2;mid=$mid;cr=$cr;sill=$sill;sk=$sk;$ART_WINDOW"

    # lightning, two flickers close together every ~18s: only the sky lights up
    flash=0; p=$(( (f + 41) % 250 ))
    (( p < 2 )) && flash=$(( 96 - p * 40 )); (( p > 3 && p < 6 )) && flash=40
    if (( flash )); then
        for (( r=py1; r<sk-1; r++ )); do
            (( r == cr )) && continue
            g=$(( flash * (r - py1 + 4) / (sk - py1 + 3) ))
            for (( x=px1; x<=px2; x+=4 )); do
                n=4; (( x < mid && x + n > mid )) && n=$(( mid - x )); (( x == mid )) && continue
                (( x == mid + 1 )) && continue
                (( x + n - 1 > px2 )) && n=$(( px2 - x + 1 ))
                px_lit "$r" "$x" "$n" "$g" "$g" $(( g + g / 5 ))
            done
        done
    fi

    # lights over town, coming and going behind the wet
    for (( i=0; i<14; i++ )); do
        y=$(( sk + 1 + (i * 3 + i/2) % (py2 - sk - 2 > 0 ? py2 - sk - 2 : 1) )); x=$(( px1 + 1 + (i * 7 + i*i*3) % (wide - 1) ))
        (( x == mid || x == mid+1 || x > px2 - 12 || x < px1 + 9 )) && continue
        g=${SIN[$(( (f + i*21) % 60 ))]}; (( g > 260 )) || continue
        if (( i % 3 )); then px_put "$y" "$x" "$(( 150 + g / 10 ));$(( 110 + g / 12 ));70" "▖"
        else                 px_put "$y" "$x" "$(( 90 + g / 20 ));$(( 120 + g / 16 ));$(( 170 + g / 16 ))" "▗"; fi
    done
    # rain out there, leaning with the gusts
    slant="╱"; (( ${SIN[$(( (f / 3) % 60 ))]} > 500 )) || slant="│"
    for (( i=0; i<26; i++ )); do
        y=$(( py1 + (f * 3 + i * 7 + i/2) % (py2 - py1 + 1) )); x=$(( px1 + (i * 13 + i*i*5 + f / 2) % wide ))
        (( y == cr || x == mid || x == mid+1 )) && continue
        (( y > sill - 6 && (x < px1 + 11 || x > px2 - 14) )) && continue
        px_put "$y" "$x" "$(( 88 + i % 20 + flash ));$(( 104 + i % 20 + flash ));$(( 146 + flash ))" "$slant"
    done
    # beads on the pane: they creep, then run, dragging a streak
    cyc=$(( py2 - py1 + 7 ))
    for (( i=0; i<26; i++ )); do
        p=$(( (f * (2 + i % 3) / 3 + i * 11 + i*i) % cyc )); y=$(( py1 + p * p / cyc )); (( y > py2 )) && continue
        x=$(( px1 + (i * 11 + i*i*7) % wide )); (( x == mid || x == mid+1 )) && continue
        (( y > sill - 6 && (x < px1 + 11 || x > px2 - 14) )) && continue
        g=$(( 170 + ${SIN[$(( (f + i*13) % 60 ))]} * 50 / 1000 ))
        (( y != cr )) && { (( i % 4 )) && px_put "$y" "$x" "$g;$(( g + 24 ));250" "•" || px_put "$y" "$x" "$g;$(( g + 24 ));250" "╷"; }
        for (( n=1; n<=p*3/cyc; n++ )); do
            (( y - n < py1 || y - n == cr )) && continue
            px_put $(( y - n )) "$x" "$(( g - 50 - n*24 ));$(( g - 28 - n*20 ));$(( 216 - n*24 ))" "╵"
        done
    done
    # steam curling off the mug
    for (( n=0; n<6; n++ )); do
        g=$(( 120 - n * 18 ))
        px_lit $(( sill - 3 - n )) $(( px1 + 4 + n / 3 + (${SIN[$(( (f*2 + 600 - n*11) % 60 ))]} - 500) / 340 )) \
            $(( n < 2 ? 2 : 1 + n % 2 )) $(( g * 2 / 3 )) $(( g * 2 / 3 )) $(( g * 2 / 3 ))
    done
    # the lamp has a tired filament
    (( W / 2 - W / 4 > 22 && (f / 2) % 47 < 2 )) && px_lit $(( H * 36 / 100 + 1 )) $(( (px1 - 1) * 26 / 100 - 1 )) 5 -26 -26 -20
    top=$(( (py1 + py2) / 2 - 4 )); (( top < py1 )) && top=$py1
    px_ok "$top" "255 246 226" "10 12 26" "nothing to fix, put the kettle on" "246;220;182"
}
# --- christmas, pass: the tree ---------------------------------------------

# A full pine on a snowfield, boughs loaded with snow, lights draped round it
# in swags, a star that breathes, wrapped presents, and a cabin with its
# windows lit across the clearing.
ART_XTREE='
SY=2*(gr-1)
grad(0,SY, 7,10,36, 50,58,112)
for (y=0;y<SY;y++) for (x=0;x<W;x++) { n=fbm(x/24+9,y/4); if (n>.54) px(x,y,80,90,146,(n-.54)*1.5) }
for (x=0;x<W;x++) { a=SY-6-sin(x*6.28/W*1.1+2)*3-vn(x/5,2)*2; below(x,a,84,98,150,SY) }
for (i=0;i<W/3;i++) { x=W*(.28+.72*h(i*3+2)); pine(x,int(SY-1-h(i)*3),8+int(h(i+5)*7),.55+.12*h(i+8)) }
for (y=SY;y<P;y++) for (x=0;x<W;x++) { t=(y-SY)/(P-SY); n=.94+.12*vn(x/15+y/8,y/3); px(x,y,mix(188,142,t)*n,mix(200,160,t)*n,min(255,mix(236,210,t)*n),1) }
for (x=0;x<W;x++) below(x,SY-1-vn(x/8,4)*1.6,200,212,240,SY)
if (W>=84&&SY>26) { x=int(W*.72); house(x,18,SY+1,7,7,120,80,58,3); lit(x+2,SY-4,3,3); lit(x+6,SY-4,3,3); rect(x+11,SY-3,x+13,SY+1,84,46,40,1); px(x+13,SY-1,240,200,100,1)
    disc(x+12,SY-3,1.2,1,40,110,56,1); px(x+12,SY-2,220,50,50,1)
    for (y=SY+2;y<SY+8&&y<P;y++) for (u=0;u<9;u++) px(x+1+u-(y-SY)*.4,y,255,204,126,.34*(1-(y-SY)/8)) }
X0=cx-1; TY=2*(tp-1); BY=SY+1; TH=BY-TY; HW=hw                     # the tree
glow(X0,TY+TH*.55,HW*2.4,TH*.75,46,34,20,.8)
disc(X0+3,BY+3,HW*1.05,2.6,100,114,166,.6)
rect(X0-1,BY-2,X0+1,BY+3,92,60,40,1); rect(X0+1,BY-2,X0+1,BY+3,62,40,32,1)
for (y=TY;y<=BY;y++) { q=(y-TY)/TH
    for (x=int(X0-HW-1);x<=X0+HW+1;x++) { z=clamp(q+(vn(x*.8,3)-.5)*.055-abs1(x-X0)/HW*.03,0,.999)*5; ti=int(z); z-=ti
        w=HW*min(1,(ti*.86+.2+z*1.9)/5.45); u=(x-X0)/(w+.01); e=vn(x*.9,ti*7)*1.2; if (abs1(x-X0)>w-e*.5+.4) continue
        n=.74+.5*h(x*7+y*5)*.6-.24*u-z*.25+(1-q)*.12; if (z>.88) n*=.62
        px(x,y,30*n,122*n,62*n,1)
        if (z>.74&&z<.90&&abs1(u)>.55&&h(x*3+ti*11)>.55) px(x,y,226-20*u,236-16*u,250,.92)
        else if (z<.14&&ti>0&&h(x*5+ti)>.75) px(x,y,206,220,240,.7) } }
n=split("-1 0 7 6 200 46 56 255 214 110 .30 1 6 5 58 116 206 250 250 255 .62 2 5 4 62 156 92 250 92 92 -.62 1 5 4 150 82 190 255 214 110",pr," ")
for (i=1;i<=n;i+=10) { x=int(X0+(i==1?-HW*.95:pr[i]*HW)); w=pr[i+2]; ht=pr[i+3]; b=min(P-1,BY+3+pr[i+1])    # presents
    disc(x+w/2+1,b,w*.7,1,96,110,164,.5)
    for (y=b-ht+1;y<=b;y++) for (u=0;u<w;u++) { k=(1.06-.34*u/w)*(y==b-ht+1?1.16:1); m=(u==int(w/2)||y==b-ht+3); px(x+u,y,min(255,pr[i+(m?7:4)]*k),min(255,pr[i+(m?8:5)]*k),min(255,pr[i+(m?9:6)]*k),1) }
    u=x+int(w/2); px(u-1,b-ht,pr[i+7],pr[i+8],pr[i+9],1); px(u+1,b-ht,pr[i+7]*.8,pr[i+8]*.8,pr[i+9]*.8,1); px(u-2,b-ht-1,pr[i+7],pr[i+8],pr[i+9],.8); px(u+2,b-ht-1,pr[i+7],pr[i+8],pr[i+9],.6) }
'
scene_ok_xmas_tree() {
    local f=$1 gr th cx hw i r c s k lv ci sag w n
    gr=$(( H * 80 / 100 )); (( gr < 8 )) && gr=8; (( gr > H-3 )) && gr=$(( H - 3 ))
    th=$(( gr - 4 )); (( th > 24 )) && th=24; (( th < 4 )) && th=4
    hw=$(( th * 72 / 100 )); (( hw > W / 5 )) && hw=$(( W / 5 ))
    cx=$(( W / 6 + 1 )); (( cx < hw + 3 )) && cx=$(( hw + 3 ))
    px_scene xmas_tree "$ART_SNOW_FN gr=$gr;tp=$(( gr - th ));cx=$cx;hw=$hw;$ART_XTREE"
    px_stars "$f" 34 $(( gr / 2 )) $(( cx - hw )) $(( cx + hw ))

    # five swags of lights; the colors chase along, each bulb on its own flicker
    i=0
    for s in 1 2 3 4 5; do
        k=$(( th * (s * 2 + 1) / 13 )); w=$(( hw * k * 82 / th / 100 ))
        for (( c=-w; c<=w; c+=3 )); do
            sag=$(( w > 3 ? (w*w - c*c) * (1 + s / 3) / (w*w + 1) : 0 ))
            r=$(( gr - th + k + sag )); i=$(( i + 1 ))
            (( r >= gr )) && continue
            ci=$(( (i + f / 4) % 4 )); lv=$(( 640 + ${SIN[$(( (f * 3 + i * 17) % 60 ))]} * 36 / 100 ))
            n="$(( XBULB_R[ci] * lv / 1000 ));$(( XBULB_G[ci] * lv / 1000 ));$(( XBULB_B[ci] * lv / 1000 ))"
            px_put "$r" $(( cx + c )) "$n" "●"
        done
    done
    # the star, breathing, sparkles blinking round it
    r=$(( gr - th - 1 )); lv=${SIN[$(( (f * 2) % 60 ))]}
    for (( k=1; k<=3; k++ )); do
        n=$(( (56 - k * 16) * (500 + lv / 2) / 1000 ))
        px_lit "$r" $(( cx - k )) 1 "$n" $(( n * 8 / 10 )) $(( n * 4 / 10 )); px_lit "$r" $(( cx + k )) 1 "$n" $(( n * 8 / 10 )) $(( n * 4 / 10 ))
    done
    px_put "$r" "$cx" "255;$(( 206 + lv * 46 / 1000 ));$(( 80 + lv * 120 / 1000 ))" "★"
    case $(( (f / 3) % 4 )) in
        0) px_put $(( r - 1 )) $(( cx - 2 )) "255;240;190" "✦"; px_put $(( r + 1 )) $(( cx + 3 )) "255;240;190" "·" ;;
        2) px_put $(( r - 1 )) $(( cx + 2 )) "255;240;190" "✦"; px_put $(( r + 1 )) $(( cx - 3 )) "255;240;190" "·" ;;
    esac
    px_snow "$f" 46
    px_ok $(( gr / 2 - 6 )) "255 250 240" "110 26 40" "all wrapped up · nothing left to fix" "240;218;206"
}

# --- christmas, pass: the sleigh -------------------------------------------

# Over a snowed-in town: a big cratered moon, a church and rows of gabled
# houses with their lamps lit, and the sleigh crossing on a long slow swell,
# the lead deer's nose blinking and sparkle coming off the runners.
ART_XSLEIGH='
SY=2*(H-3)
grad(0,P-1, 6,8,30, 62,50,104)
mx=W-int(W/6)-1; my=max(6,int(P*.13)); glow(mx,my,W*.28,P*.48,84,80,84,.85); rr=min(7,P*.11)
ball(mx,my,rr,rr,250,242,214,-.5,-.6)
disc(mx-2,my-1,1.7,1.4,214,204,176,.75); disc(mx+2,my+2,2,1.6,208,198,172,.75); disc(mx+3,my-3,1.1,1,216,206,180,.7); disc(mx-3,my+3,1,.8,212,202,176,.7)
for (y=0;y<SY;y++) for (x=0;x<W;x++) { n=fbm(x/24+2,y/4+1); if (n>.55) px(x,y,104,94,150,(n-.55)*1.4) }
for (k=0;k<2;k++) for (b=-1;b*9<W;b++) { q=h(b*5+k*31+3); x=b*9+k*4+int(q*3); tp=SY-(k?11:16)-int(q*5); c=k?58:74         # far roofs
    for (y=tp;y<SY;y++) for (u=0;u<8;u++) { e=tp+abs1(u-3.5)-1; if (y>=e) { if (y<e+1.2) px(x+u,y,150-k*6,160-k*6,200-k*6,1); else px(x+u,y,c,c-6,c+34,1) } }
    if (q>.35) px(x+2+int(q*3),tp+5,240,186,104,.75); if (h(b+k*9)>.5) px(x+5,tp+7,240,186,104,.6) }
x=int(W*.40); if (P>50) { rect(x,SY-17,x+4,SY,66,58,92,1); rect(x+3,SY-17,x+4,SY,48,42,74,1); for (i=0;i<9;i++) rect(x+2-(8-i)*0-i*.3,SY-26+i,x+2+i*.3,SY-26+i,i%3==0?170:122,i%3==0?178:128,i%3==0?214:170,1); px(x+2,SY-27,236,200,110,1); lit(x+1,SY-13,3,3); rect(x-1,SY-17,x+5,SY-17,206,216,240,1) }
for (y=SY;y<P;y++) for (x=0;x<W;x++) { t=(y-SY)/(P-SY+.1); n=.92+.14*vn(x/9,y/2); px(x,y,mix(176,146,t)*n,mix(188,158,t)*n,mix(228,208,t)*n,1) }
split("112 72 66 86 82 118 126 96 70 78 96 108 104 66 84",co," ")
for (i=0;i<nh;i++) { k=(i%5)*3; b=SY; house(hx[i]-1,hw[i],b,hh[i],5+(i%2),co[k+1],co[k+2],co[k+3],i)
    for (y=b-hh[i]+3;y<b-3;y+=4) for (u=2;u<hw[i]-2;u+=4) if (h(i*7+y+u*3)>.3) lit(hx[i]-1+u,y,2,2); else rect(hx[i]-1+u,y,hx[i]+u,y+1,44,42,70,1)
    u=hx[i]-1+int(hw[i]/2); rect(u,b-2,u+1,b,58,38,44,1)
    for (y=b+1;y<P;y++) for (u=0;u<hw[i];u++) px(hx[i]-1+u,y,255,206,130,.16) }
for (x=int(W*.06)+int(W/5);x<W;x+=int(W/5)) if (P>40) { rect(x,SY-7,x,SY+1,36,36,54,1); rect(x-1,SY-9,x+1,SY-8,255,224,150,1); px(x,SY-10,226,236,250,1); glow(x,SY-8,10,9,90,66,32,.7) }
'
scene_ok_xmas_sleigh() {
    local f=$1 i x r n g w art="" top chim=()
    x=2; i=0
    while (( x < W - 4 )); do
        w=$(( 10 + (i * 5) % 6 )); n=$(( 8 + (i * 7) % 3 * 3 )); (( H < 26 )) && n=6
        art+="hx[$i]=$x;hw[$i]=$w;hh[$i]=$n;"
        chim[i]="$(( (2 * (H-3) - n - 5 - i % 2 - 3) / 2 )):$(( x + w - 4 ))"
        x=$(( x + w + 5 + (i % 2) * 3 )); i=$(( i + 1 ))
    done
    px_scene xmas_sleigh "$ART_SNOW_FN H=$H;nh=$i;$art$ART_XSLEIGH"
    px_stars "$f" 40 $(( H - 14 > 3 ? H - 14 : 3 )) $(( W - W/6 - 8 )) $(( W - W/6 + 8 ))

    for (( i=0; i<${#chim[@]}; i++ )); do
        r=${chim[$i]%%:*}; x=${chim[$i]#*:}
        for (( n=0; n<5; n++ )); do
            g=$(( 48 - n * 9 ))
            px_lit $(( r - n )) $(( x + n * n / 5 + (${SIN[$(( (f*2 + i*13 + 600 - n*9) % 60 ))]} - 500) / 420 )) $(( n > 2 ? 3 : 2 )) "$g" "$g" "$g"
        done
    done
    px_snow "$f" 34
    top=$(( H * 78 / 100 / 2 - 3 ))
    px_ok "$top" "250 248 255" "58 30 96" "home for the holidays · all green" "220;212;244"
    (( top < 1 || H < 20 )) && top=1
    xsleigh_fly "$f" "$top"
}

# The sleigh and its team, kept in the open sky above the banner when there is
# room for it, and in front of the banner when there is not.
xsleigh_fly() { # frame banner_top
    local f=$1 x y n g lo=3 hi=$(( $2 - 4 )) mid amp=0 span dx a b
    if (( hi >= lo )); then mid=$(( (lo + hi) / 2 )); amp=$(( (hi - lo) / 2 )); (( amp > 2 )) && amp=2; else mid=$lo; fi
    span=$(( W + 74 )); x=$(( (f * 7 / 10 + 20) % span - 42 ))
    y=$(( mid + (${SIN[$(( (x + 42) * 30 / span % 60 ))]} - 500) * amp / 500 ))
    for (( n=1; n<=9; n++ )); do                # sparkle, falling as it fades
        g=$(( 255 - n * 20 ))
        (( (n + f / 2) % 3 )) && a="·" || a="✦"
        px_put $(( y + 1 + n / 4 + (n + f / 3) % 2 )) $(( x - n * 3 + 1 )) "$g;$(( g - 24 ));$(( 130 - n * 8 ))" "$a"
    done
    # sack, coat, beard, face, hat
    px_put $(( y - 1 )) "$x" "150;112;72" "▄▄"
    px_put "$y" "$x" "134;98;62" "██"
    px_put "$y" $(( x + 2 )) "214;36;46" "▟██▖"
    px_put $(( y - 1 )) $(( x + 3 )) "250;250;252" "▄"
    px_on  $(( y - 1 )) $(( x + 4 )) "246;204;176" "250;250;252" "▀"
    px_put $(( y - 2 )) $(( x + 3 )) "224;40;48" "▄▄"
    px_put $(( y - 2 )) $(( x + 2 )) "250;250;252" "▖"
    # the body of the sleigh, gold trim, runners curled at the front
    px_put $(( y + 1 )) $(( x - 1 )) "196;30;42" "▜███████▛"
    px_put "$y" $(( x + 6 )) "236;192;88" "▗▖"
    px_put $(( y + 2 )) $(( x - 1 )) "240;200;96" "╺┷━━━━━┷╯"
    px_put "$y" $(( x + 8 )) "196;164;112" "▁▁▁▁▁▁▁▁▁▁▁"
    for n in 0 1; do
        dx=$(( x + 11 + n * 8 ))
        px_put "$y" "$dx" "158;104;62" "▄▄▄▟"
        px_put $(( y - 1 )) $(( dx + 3 )) "172;116;70" "▗▄"
        px_put $(( y - 1 )) $(( dx + 2 )) "222;186;134" "ϒ"
        px_put "$y" $(( dx - 1 )) "240;232;220" "▖"
        case $(( (f / 2 + n * 2) % 4 )) in
            0) a="╱ ╲" ;; 1) a="▏ ▕" ;; 2) a="╲ ╱" ;; *) a=" ╳ " ;;
        esac
        px_put $(( y + 1 )) "$dx" "120;78;48" "$a"
    done
    if (( (f / 4) % 2 )); then
        px_lit $(( y - 1 )) $(( x + 25 )) 1 120 20 20; px_put $(( y - 1 )) $(( x + 24 )) "255;64;60" "●"
    else px_put $(( y - 1 )) $(( x + 24 )) "150;40;42" "●"; fi
}

# --- christmas, pass: the snowman ------------------------------------------

# Low sun going down behind a pine wood, long blue shadows on the snow, and a
# snowman in a top hat waving, his scarf snapping in the wind.
ART_XSNOWMAN='
SY=2*(gr-1)
grad(0,SY, 70,88,164, 255,196,150)
sx=int(W*.24); glow(sx,SY-6,W*.5,P*.55,90,56,26,.95); disc(sx,SY-7,4.6,4.4,255,240,200,1)
for (y=0;y<SY;y++) for (x=0;x<W;x++) { n=fbm(x/22,y/2.6+3); if (n>.52) px(x,y,255,mix(190,206,y/SY),mix(200,176,y/SY),(n-.52)*2) }
for (x=0;x<W;x++) { a=SY-9-sin(x*6.28/W*1.2)*4-vn(x/5,3)*3; for (y=int(a);y<SY;y++) { t=(y-a)/14; px(x,y,mix(150,206,t),mix(140,178,t),mix(186,190,t),y<a?1-(a-y):1) } }
for (i=0;i<W/3;i++) { x=h(i*3+7)*W; pine(x,int(SY-h(i)*3),7+int(h(i+5)*6),.95+.1*h(i)); }
for (y=SY-16;y<SY;y++) for (x=0;x<W;x++) px(x,y,236,184,172,.30)                 # haze in front of the far trees
for (y=SY;y<P;y++) for (x=0;x<W;x++) { t=(y-SY)/(P-SY); n=.95+.09*vn(x/14+y/8,y/2.6); g=max(0,1-abs1(x-sx)/(W*.4))*(1-t)
    px(x,y,min(255,(mix(242,196,t)+12*g)*n),mix(226,204,t)*n,mix(232,234,t)*n-26*g,1) }
for (x=0;x<W;x++) below(x,SY-1-vn(x/8,4)*1.5,246,226,226,SY)
n=split(".03 1 16 .115 3 21 .50 1 14 .57 4 20 .955 3 22 .70 1 13",pp," ")
for (i=1;i<=n;i+=3) { x=int(pp[i]*W); y=min(P-2,SY+pp[i+1]); ht=min(pp[i+2],SY*.55)
    for (k=0;k<12;k++) px(x+k*1.6+2,y+1+k*.35,150,160,210,.6-k*.04); for (k=0;k<9;k++) disc(x+4+k*2,y+1+k*.5,2.4-k*.2,.9,150,160,210,.4)
    pine(x,y,ht,1.1) }
X0=xc-1; by=2*yb-1                                                            # him
for (k=0;k<16;k++) disc(X0+4+k*1.5,by-1+k*.22,4.5-k*.18,1.4,150,160,212,.34)
ball(X0,by-5,6.4,5.6,236,240,250,-.7,-.5); ball(X0,by-14,4.9,4.6,238,242,252,-.7,-.5); ball(X0,by-21,3.7,3.6,240,244,254,-.7,-.5)
disc(X0+3,by-3,2.4,2.6,170,178,222,.30); disc(X0+2.6,by-13,1.7,2,170,178,222,.30)
px(X0,by-15,44,42,54,1); px(X0,by-12,44,42,54,1); px(X0,by-8,44,42,54,1)
rect(X0-3,by-18,X0+3,by-17,206,42,54,1); px(X0-1,by-18,240,110,110,1); px(X0+3,by-17,150,28,44,1); px(X0+1,by-17,236,200,120,1)
line(X0-4,by-14,X0-8,by-17,1,104,70,46,1); px(X0-9,by-18,104,70,46,1); px(X0-9,by-16,104,70,46,1)
rect(X0-4,by-24,X0+4,by-24,38,34,46,1); rect(X0-2,by-29,X0+2,by-25,46,42,56,1); rect(X0-2,by-26,X0+2,by-25,196,44,56,1); rect(X0+2,by-29,X0+2,by-27,30,26,38,1); px(X0-2,by-29,84,80,98,1); rect(X0-1,by-30,X0+1,by-30,226,232,248,1)
'
scene_ok_xmas_snowman() {
    local f=$1 gr x y r g a
    gr=$(( H * 74 / 100 )); (( gr < 10 )) && gr=10; (( gr > H-2 )) && gr=$(( H - 2 ))
    x=$(( W - W / 5 )); y=$(( gr + 2 )); (( y > H - 1 )) && y=$(( H - 1 ))
    px_scene xmas_snowman "$ART_SNOW_FN gr=$gr;xc=$x;yb=$y;$ART_XSNOWMAN"

    # face: by = 2y-1 is his lowest pixel row, so the eyes are on row y-10
    r=$(( y - 10 ))
    a="▪"; (( f % 46 < 3 )) && a="‑"
    px_put "$r" $(( x - 1 )) "34;32;44" "$a"; px_put "$r" $(( x + 1 )) "34;32;44" "$a"
    px_put $(( r + 1 )) "$x" "246;128;44" "▀▀"
    # the scarf's tail, streaming and snapping
    r=$(( y - 8 ))
    case $(( (f / 3) % 4 )) in
        0) px_put "$r" $(( x + 4 )) "206;42;54" "▄▄▖"; px_put $(( r + 1 )) $(( x + 6 )) "170;32;48" "▀" ;;
        1) px_put "$r" $(( x + 4 )) "206;42;54" "▄▀▀" ;;
        2) px_put "$r" $(( x + 4 )) "206;42;54" "▄▟▀"; px_put $(( r + 1 )) $(( x + 4 )) "170;32;48" "▀" ;;
        *) px_put "$r" $(( x + 4 )) "206;42;54" "▄▖"; px_put $(( r + 1 )) $(( x + 5 )) "206;42;54" "▀▖" ;;
    esac
    # waving, elbow to twig
    px_put $(( y - 6 )) $(( x + 5 )) "104;70;46" "▄▞"
    case $(( (f / 3) % 6 )) in
        0|1) px_put $(( y - 7 )) $(( x + 7 )) "104;70;46" "▞"; px_put $(( y - 8 )) $(( x + 8 )) "104;70;46" "ψ" ;;
        2|5) px_put $(( y - 7 )) $(( x + 7 )) "104;70;46" "▌"; px_put $(( y - 8 )) $(( x + 7 )) "104;70;46" "ψ" ;;
        *)   px_put $(( y - 7 )) $(( x + 7 )) "104;70;46" "▗▞"; px_put $(( y - 8 )) $(( x + 9 )) "104;70;46" "ψ" ;;
    esac
    # a robin, on the snow for the crumbs, hopping
    g=$(( (f / 6) % 9 )); r=$(( y + 1 > H - 1 ? H - 1 : y + 1 )); a=$(( x - 16 + (g < 5 ? g : 9 - g) ))
    px_put $(( r - (f / 3) % 2 * (g % 3 == 1) )) "$a" "112;84;66" "▗▟"
    px_put $(( r - (f / 3) % 2 * (g % 3 == 1) )) $(( a + 2 )) "226;92;56" "▖"
    px_snow "$f" 36
    px_ok $(( gr / 2 - 6 )) "255 255 255" "110 70 120" "built to last · all green" "92;44;78"
}

# --- hanukkah, pass: the menorah -------------------------------------------

# On the sill of a night window: a gold menorah with its nested arms, one
# candle more each night (about 1.5s), right to left as they are set in, until
# all eight burn. A dreidel spins on its point beside a scatter of gelt, and
# the old city sits low along the horizon behind.
ART_MENORAH='
TB=2*(mb-1)-2
grad(0,TB, 5,8,32, 44,50,112)
for (y=0;y<TB;y++) for (x=0;x<W;x++) { n=fbm(x/24,y/4); if (n>.54) px(x,y,64,74,140,(n-.54)*1.5) }
glow(W*.5,TB+2,W*.62,P*.4,46,38,40,.9)
for (k=0;k<2;k++) for (b=0;b*7<W+6;b++) { q=h(b*3+k*17+1); x=b*7-k*3; ht=4+int(q*5)+(k?0:4); c=k?22:34                  # the city
    rect(x,TB-ht,x+6,TB,c,c+4,c+34,1)
    if (q>.72) { disc(x+3,TB-ht,2.6,2.6,c+(k?6:10),c+(k?10:16),c+50,1); rect(x+3,TB-ht-4,x+3,TB-ht-3,c+20,c+20,c+54,1) }
    else if (q<.16) { rect(x+2,TB-ht-6,x+3,TB,c+3,c+6,c+38,1); rect(x+1,TB-ht-4,x+4,TB-ht-4,c+10,c+12,c+46,1) }
    for (y=TB-ht+2;y<TB-1;y+=3) if (h(b*11+y+k)>.5) px(x+1+int(h(b+y)*4),y,232,180,104,.75) }
for (y=TB;y<P;y++) for (x=0;x<W;x++) { t=(y-TB)/(P-TB); n=.88+.2*fbm(x/14,y*1.4); if (y==TB) n*=1.5; px(x,y,mix(112,72,t)*n,mix(76,46,t)*n,mix(58,40,t)*n,1) }
X0=mcx-1; by=2*mb-1; ay=2*(mb-7-1)                                         # by: foot, ay: top of the cups
w=4*sp+7; for (y=TB+1;y<P;y++) for (x=int(X0-w);x<=X0+w;x++) { n=.9+.12*((x+y)%2); m=(abs1(x-X0)>w-2&&abs1(x-X0)<w-.5); px(x,y,(m?214:52)*n,(m?220:84)*n,(m?240:164)*n,1) }      # a runner
glow(X0,TB+1,4*sp+10,7,70,48,18,.8)
for (j=1;j<=4;j++) for (i=0;i<=120;i++) { a=PI*i/120; x=X0+cos(a)*j*sp; y=ay+2+sin(a)*(1.4+j*2.3); k=.78+.3*abs1(cos(a))+(cos(a)<0?.14:-.08)
    px(x+.5,y+.5,min(255,226*k),176*k,72*k,1) }
for (y=ay-2;y<by-3;y++) { px(X0,y,250,206,104,1); if (y>ay+3) px(X0+1,y,168,120,46,.9) }
for (y=ay+4;y<by-3;y+=4) { rect(X0-1,y,X0+1,y,236,186,80,1); px(X0+1,y,176,126,50,1) }
for (i=0;i<4;i++) { w=1.5+i*i*.55+i*.6; for (x=int(X0-w);x<=X0+w;x++) { k=1.06-.34*(x-X0+w)/(2*w); px(x,by-3+i,232*k,180*k,76*k,1) } }
for (i=0;i<9;i++) { x=X0+(i-4)*sp; y=(i==4)?ay-4:ay
    rect(x-1,y,x+1,y,250,212,112,1); px(x+1,y,190,140,58,1); px(x,y+1,220,168,70,1)
    for (u=1;u<=6;u++) { if (i==4) { r=252;g=238;b=206 } else if (i%2) { r=104;g=150;b=242 } else { r=238;g=242;b=254 }
        k=1-.05*u+(u==6?.05:0); px(x,y-u,r*k,g*k,b*k,1) } }
dx=X0-4*sp-13; disc(dx,by,5,1.2,34,22,26,.6)
gx=X0+4*sp+6; if (gx+12<W) for (i=0;i<6;i++) { x=gx+(i%4)*3.4+(i>3?1.6:0); y=by-(i>3?2:0); disc(x+1,y+1,1.8,.8,40,26,26,.5); disc(x,y,1.8,1.1,206,150,52,1); disc(x-.3,y-.4,1.2,.7,250,212,106,1) }
'
scene_ok_menorah() {
    local f=$1 nights mask i k x r lv g cg cb gx arm ch bg tb dx a
    menorah_geom
    px_scene menorah "} function abs1(v) { return v<0?-v:v } BEGIN { mb=$MB;mcx=$MCX;sp=$MSP;$ART_MENORAH"
    px_stars "$f" 44 $(( H - 17 > 2 ? H - 17 : 2 )) 0 0
    nights=$(( (f / 15) % 13 )); (( nights > 8 )) && nights=8
    mask="000010000"
    for (( i=0; i<nights; i++ )); do k=${MENORAH_ORDER[$i]}; mask="${mask:0:k}1${mask:k+1}"; done

    arm=$(( MB - 7 ))
    for (( i=0; i<9; i++ )); do
        x=$(( MCX + (i - 4) * MSP )); r=$(( arm - 4 )); (( i == 4 )) && r=$(( arm - 6 ))
        if [ "${mask:i:1}" = 0 ]; then px_put "$r" "$x" "120;112;110" "╻"; continue; fi
        lv=${SIN[$(( (f * 7 + i * 13) % 60 ))]}; g=$(( 62 + lv / 28 ))
        # each flame lights the air round it
        px_lit "$r" $(( x - 2 )) 5 $(( g / 3 )) $(( g / 5 )) $(( g / 14 ))
        px_lit "$r" $(( x - 1 )) 3 "$g" $(( g * 6 / 10 )) $(( g / 6 )); bg=$LIT
        px_lit $(( r - 1 )) $(( x - 1 )) 3 $(( g / 2 )) $(( g / 3 )) $(( g / 10 )); a=$LIT
        cg=$(( 186 + lv * 60 / 1000 )); cb=$(( 70 + lv * 90 / 1000 ))
        [ -n "$bg" ] && px_on "$r" "$x" "255;$cg;$cb" "$bg" "█"
        case $(( (f + i * 3) % 5 )) in 0) ch="▖" ;; 1) ch="▗" ;; *) ch="▄" ;; esac
        [ -n "$a" ] && px_on $(( r - 1 )) "$x" "255;$(( cg - 50 ));40" "$a" "$ch"
        (( (f + i * 4) % 11 < 3 )) && px_put $(( r - 2 )) "$x" "190;140;80" "˙"
    done

    # the dreidel: faces swing past, lit then shaded, rocking as it spins
    dx=$(( MCX - 4 * MSP - 15 + (${SIN[$(( (f * 6) % 60 ))]} - 500) / 400 )); r=$MB
    if (( dx > 0 )); then
        ch=${DREIDEL_FACES[$(( (f / 4) % 4 ))]}; k=$(( f % 4 ))
        px_put $(( r - 5 )) $(( dx + 2 )) "226;200;150" "┃"
        case $k in                     # columns of the lit face as it turns
            0) a=5 ;; 1) a=4 ;; 2) a=3 ;; *) a=1 ;;
        esac
        for (( i=0; i<5; i++ )); do
            (( i < a )) && bg="104;150;246" || bg="54;88;184"
            px_put $(( r - 4 )) $(( dx + i )) "$bg" "▄"
            px_put $(( r - 3 )) $(( dx + i )) "$bg" "█"
            px_put $(( r - 2 )) $(( dx + i )) "$bg" "█"
            (( i > 0 && i < 4 )) && px_put $(( r - 1 )) $(( dx + i )) "$bg" "█"
        done
        (( k < 3 )) && px_on $(( r - 3 )) $(( dx + 2 - (k == 2) )) "255;255;255" "104;150;246" "$ch"
        px_put "$r" $(( dx + 2 )) "54;88;184" "▀"
    fi
    gx=$(( MCX + 4 * MSP + 6 ))
    (( (f / 5) % 4 == 0 )) && px_put $(( MB - 1 )) $(( gx + (f / 20) % 4 * 3 )) "255;250;220" "✦"
    px_ok $(( (MB - 14) / 2 - 3 )) "236 242 255" "30 46 120" "night $nights of eight · zero errors" "206;216;244"
}
# -------------------------------------------------- happy scene: carousel ----

# A carousel turning at a night fair: striped canopy, a gold rim of chasing
# bulbs over a scalloped valance, a mirrored drum, horses on brass poles (the
# far side small and dim behind the drum, the near side large and bright) and
# a platform of painted panels, with tents, a big wheel and a crowd around.
#
# Everything on the ride is placed by angle, asin(x / radius), so stripes and
# panels bunch toward the edges and it reads as round. The pattern repeats
# every 36 degrees and turns 6 a frame, so six phases, painted by awk in one go
# on the same canvas as the fairground, replay seamlessly: one atomic segment a
# row. The horses come round every 60 frames, so their layer is kept too.
CARX_KEY=""; CARX_RIDE=(); CARX_DRUM=(); CARX_DC=(); CARX_HF=(); CARX_HN=()

ART_CARSKY='} function abs1(v) { return v<0?-v:v }
function sky(y1,  x,y) { grad(0,DK, 12,9,34, 74,42,82); glow(X0,DK-14,rim*1.7,P*.55, 92,54,36,.8) }
BEGIN { X0=cx-1; DK=2*(cy-1); AY=2*(apex-1); '
ART_CARFAIR='
sky()
for (y=0;y<DK;y++) for (x=0;x<W;x++) { n=fbm(x/22,y/4+2); if (n>.55) px(x,y,96,62,104,(n-.55)*1.3) }
wx=int(W*.87); wy=int(P*.27); wr=min(P*.20,W*.10)                              # a big wheel far off
if (W>=90) { for (i=0;i<90;i++) { a=i*PI/45; px(wx+cos(a)*wr+.5,wy+sin(a)*wr+.5,120,84,130,.8) }
    for (i=0;i<10;i++) { a=i*PI/5+.2; line(wx,wy,wx+cos(a)*wr,wy+sin(a)*wr,1,96,68,112,.7) }
    for (i=0;i<10;i++) { a=i*PI/5+.2; disc(wx+cos(a)*wr,wy+sin(a)*wr+1,1.2,1.1,i%3==0?210:i%3==1?226:96,i%3==0?92:i%3==1?176:156,i%3==0?104:i%3==1?96:196,.9) }
    line(wx,wy,wx-wr*.6,DK,1,96,68,112,.9); line(wx,wy,wx+wr*.6,DK,1,96,68,112,.9) }
for (b=-1;b*8<W;b++) { q=h(b*3+7); x=b*8+int(q*4); tp=DK-4-int(q*4); for (y=tp;y<DK;y++) for (u=0;u<8;u++) if (y>=tp+abs1(u-3.5)*.8) px(x+u,y,44,28,56,1); if (q>.4) px(x+3,DK-2,240,180,100,.8) }
for (y=DK;y<P;y++) for (x=0;x<W;x++) { t=(y-DK)/(P-DK); n=.82+.3*fbm(x/6,y/1.6); px(x,y,mix(74,46,t)*n,mix(46,30,t)*n,mix(58,46,t)*n,1) }
glow(X0,DK+4,rim*1.35,(P-DK)*1.05,120,74,34,.85)
for (k=0;k<2;k++) { tx=(k?W-int(W/11)-2:int(W/11)+2)-1; tw=min(9,W/11); th=13; b=DK+3                              # the tents
    for (y=b-th;y<=b;y++) { q=(y-b+th)/th; if (q<.55) w=tw*(q/.55)*(.55+.45*q/.55)+.4; else w=tw*(.92+.05*(q-.55))
        for (x=int(tx-w+.5);x<=tx+w;x++) { u=(x-tx)/(w+.01); s=int((u+1)*3.5)%2; n=1.0-.42*(u*(k?-1:1)*-.5+.5)-(q>.52&&q<.60?.3:0)
            if (s) px(x,y,238*n,222*n,198*n,1); else px(x,y,(k?164:62)*n,(k?72:140)*n,(k?150:150)*n,1) } }
    for (y=b-6;y<=b;y++) { w=(y-b+7)*.34; for (x=int(tx-w+.5);x<=tx+w;x++) px(x,y,255,196-(b-y)*6,112-(b-y)*6,1) }
    glow(tx,b,tw*1.5,9,90,52,20,.8); line(tx,b-th-3,tx,b-th,1,220,180,110,1); px(tx+1,b-th-3,236,86,92,1); px(tx+2,b-th-3,236,86,92,1)
    ex=k?X0+rim:X0-rim; for (i=0;i<=44;i++) { t=i/44; x=mix(tx,ex,t); y=mix(b-th-1,AY+9,t)+4*t*(1-t)*4; px(x,y,150,120,110,.8); if (i%6==3) { q=int(i/6)%3; px(x,y+1,q==0?230:q==1?240:104,q==0?88:q==1?196:178,q==0?92:q==1?96:206,1) } } }
r=2*(cy+2)-1                                                   # brass posts and a red rope
if (r+4<P) { for (i=0;i<=8;i++) { x=X0-rim+i*rim/4; rect(x,r,x,r+4,214,164,78,1); px(x,r-1,255,226,150,1); disc(x,r+5,1.4,.7,30,18,26,.6)
    if (i<8) for (u=1;u<rim/4;u++) { t=u/(rim/4); px(x+u,r+.6+4*t*(1-t)*2.4,196,48,66,1) } } }
for (i=0;i<nc;i++) { x=int(ccx[i]); y=P-(cty[i]?6:4); if (cty[i]<0) continue                # the crowd, rim-lit by the ride
    w=1; q=h(i*3); for (v=y;v<P;v++) for (u=x-w;u<=x+w;u++) { k=(v==y)?1:0; px(u,v,16+q*14+k*70,10+q*8+k*40,24+q*16+k*22,1) }
    if (cty[i]) { px(x-2,y+1,16+q*14,10+q*8,24+q*16,1); px(x+2,y+1,16+q*14,10+q*8,24+q*16,1); px(x-2,y+2,16+q*14,10+q*8,24+q*16,1); px(x+2,y+2,16+q*14,10+q*8,24+q*16,1) } }
'
ART_CARRIDE='
function cells(r,x0,x1,  x,i,j,a,b,o,lt,lb) {
    x0=max(0,int(x0)); x1=min(W-1,int(x1)); if (r<1||r>P/2||x1<x0) return ""
    lt=lb="-"; o=X "[" r ";" (x0+1) "H\035" (x1-x0+1) "\035"
    for (x=x0;x<=x1;x++) { i=(2*r-2)*W+x; j=i+W; a=q3(R[i])";"q3(G[i])";"q3(B[i]); b=q3(R[j])";"q3(G[j])";"q3(B[j])
        if (a!=lt) o=o E "[38;2;" a "m"; if (b!=lb) o=o E "[48;2;" b "m"; o=o "▀"; lt=a; lb=b }
    return o }
function ang(c,hw,  u) { u=c/hw; if (u>.999) u=.999; if (u<-.999) u=-.999; CO=sqrt(1-u*u); return atan2(u,CO)*57.29578 }
function md(v,m) { v=v%m; return v<0?v+m:v }
function ride(rot,  y,c,t,hw,a,k,s,q,r,o,o2,dc,dy) {
    for (y=0;y<8;y++) { t=(y+1)/8; hw=rim*(.10+.90*t^1.15)-.6; if (y==7) hw=rim-1                       # canopy
        for (c=-int(hw);c<=hw;c++) { a=md(ang(c,hw)-rot,36); k=(.36+.70*CO)*(1.10-.24*t)+(a%18<1.6?-.12:0); q=c/hw; k+=.10*max(0,1-(q+.35)*(q+.35)*9)
            if (a<18) px(X0+c,AY+y,min(255,252*k),min(255,240*k),min(255,218*k),1); else px(X0+c,AY+y,min(255,222*k),50*k,64*k,1) } }
    for (c=-rim;c<=rim;c++) { a=md(ang(c,rim)-rot,36); k=.34+.76*CO                                    # rim, valance
        px(X0+c,AY+8,min(255,250*k),200*k,104*k,1); px(X0+c,AY+9,206*k,146*k,56*k,1)
        if (c>-rim&&c<rim) { s=a%18; k=.30+.64*CO; for (y=10;y<12;y++) if (y==10||(s>3.2&&s<14.8)) { if (a<18) px(X0+c,AY+y,250*k,238*k,216*k,1); else px(X0+c,AY+y,214*k,48*k,62*k,1) } } }
    o2=""; dc=""
    for (r=apex+6;r<cy;r++) { for (dy=0;dy<2;dy++) { y=2*r-2+dy; t=(y-AY-12)/(DK-AY-12+.01)                 # the drum
        for (c=-dw;c<=dw;c++) { a=md(ang(c,dw+.4)-rot,36); k=.38+.68*CO; if (y<AY+13) k*=.6
            if (a<8) px(X0+c,y,min(255,236*k),178*k,78*k,1)
            else { s=a-(1-t)*16-8; q=(s>-2&&s<4)?.26:0; k=k*(1-.30*t)+q; px(X0+c,y,min(255,236*k),min(255,208*k),min(255,196*k),1) } } }
        o2=o2 cells(r,X0-dw,X0+dw) }
    for (c=-dw;c<=dw;c++) { y=(DK-6)*W+X0+c; dc=dc q3(R[y])";"q3(G[y])";"q3(B[y])" " }
    hw=rim-1; for (c=-hw;c<=hw;c++) { a=md(ang(c,hw)-rot,36); k=.40+.68*CO                                # deck and skirt
        px(X0+c,DK,min(255,204*k),146*k,92*k,1); px(X0+c,DK+1,140*k,94*k,60*k,1)
        for (y=2;y<5;y++) { q=k*(y==4?.72:1); if (a<3||(y==2&&a%18<9)) px(X0+c,DK+y,min(255,240*q),190*q,96*q,1); else if (a<19.5) px(X0+c,DK+y,184*q,42*q,60*q,1); else px(X0+c,DK+y,52*q,106*q,138*q,1) }
        px(X0+c,DK+5,40*k,24*k,30*k,1) }
    o=""
    for (r=0;r<6;r++) { hw=(r<4)?int(rim*(.10+.90*((2*r+2)/8)^1.15)-.6):rim; if (r==3) hw=rim-1; if (r==5) hw=rim-1; o=o cells(apex+r,X0-hw,X0+hw) }
    for (r=cy;r<cy+3;r++) o=o cells(r,X0-rim+1,X0+rim-1)
    print o; print o2; print dc }
'

carx_spr() { # row col "r;g;b" text: like px_put, but the drum counts as backdrop
    local r=$1 c=$2 t=$4 i ch bg last="" body="" n=${#4} w=0 at=0 x
    (( r < 1 || r >= H || c < 1 || c + n - 1 > W )) && return
    for (( i=0; i<=n; i++ )); do
        ch=${t:i:1}
        if [ "$ch" = " " ] || (( i == n )); then
            (( w )) && put_atom "$r" $(( c + at )) "$w" $'\036[38;2;'"${3}m$body"
            body=""; w=0; last=""; continue
        fi
        (( w )) || at=$i
        if [ "$ch" != "█" ] || [ -z "$last" ]; then
            x=$(( c + i - CARX_X0 ))
            if (( x >= 0 && x < ${#CARX_DCUR[@]} )); then bg=${CARX_DCUR[x]}
            else eval "bg=\${PXC_$r[c-1+i]}"; fi
            [ "$bg" = "$last" ] || { body+=$'\036[48;2;'"${bg}m"; last=$bg; }
        fi
        body+=$ch; w=$(( w + 1 ))
    done
}

carx_horse() { # x y near k dim
    local x=$1 y=$2 near=$3 k=$4 d=$5 n br bg bb sr sg sb m c
    case $(( k % 3 )) in 0) br=252; bg=244; bb=230 ;; 1) br=196; bg=194; bb=212 ;; *) br=222; bg=152; bb=100 ;; esac
    case $(( k % 4 )) in 0) sr=220; sg=48; sb=70 ;; 1) sr=66; sg=140; sb=222 ;; 2) sr=240; sg=178; sb=60 ;; *) sr=140; sg=74; sb=186 ;; esac
    if (( near )); then
        for n in 0 1 2 3; do
            m=$(( d - n * 60 + 30 ))
            c="$(( br*m/1000 > 255 ? 255 : br*m/1000 ));$(( bg*m/1000 > 255 ? 255 : bg*m/1000 ));$(( bb*m/1000 > 255 ? 255 : bb*m/1000 ))"
            carx_spr $(( y + n )) "$x" "$c" "${CAR_NEAR[$n]}"
        done
        m="$(( br*(d-90)/1000 ));$(( bg*(d-90)/1000 ));$(( bb*(d-90)/1000 ))"
        px_on $(( y + 2 )) $(( x + 3 )) "$(( sr*d/1000 ));$(( sg*d/1000 ));$(( sb*d/1000 ))" "$m" "▀▀▀"
        carx_spr $(( y + 1 )) $(( x + 4 )) "$(( sr*d*7/10000 ));$(( sg*d*7/10000 ));$(( sb*d*7/10000 ))" "▄"
        m="$(( 246*d/1000 ));$(( 194*d/1000 ));$(( 82*d/1000 ))"
        carx_spr $(( y + 1 )) $(( x + 7 )) "$m" "▗"; carx_spr "$y" $(( x + 8 )) "$m" "▗"
        px_on $(( y + 1 )) $(( x + 9 )) "40;30;40" "$(( br*d/1000 ));$(( bg*d/1000 ));$(( bb*d/1000 ))" "▘"
    else
        for n in 0 1 2; do carx_spr $(( y + n )) "$x" "$(( br*d/1000 ));$(( bg*d/1000 ));$(( bb*d/1000 ))" "${CAR_FAR[$n]}"; done
        px_on $(( y + 1 )) $(( x + 3 )) "$(( sr*d/1000 ));$(( sg*d/1000 ));$(( sb*d/1000 ))" "$(( br*d/1000 ));$(( bg*d/1000 ));$(( bb*d/1000 ))" "▀▀"
    fi
}

scene_ok_carousel() {
    local f=$1 r i x y n k s ph top cx cy apex rim dw orbit bob depth idx art geo sway tall raw save rot=0
    local -a ccx cty
    cy=$(( H * 68 / 100 )); (( cy < 10 )) && cy=10; (( cy > H-4 )) && cy=$(( H-4 ))
    apex=$(( cy - 12 )); (( apex < 1 )) && apex=1
    cx=$(( W / 2 )); rim=$(( W * 5 / 14 + 2 )); (( rim < 12 )) && rim=12; (( rim > W/2 - 2 )) && rim=$(( W/2 - 2 ))
    dw=$(( rim / 6 )); (( dw < 3 )) && dw=3; orbit=$(( rim - 7 ))
    (( H - 6 > cy + 4 )) && tall=1 || tall=0
    n=0; art=""
    for (( x=2; x<W-1; x+=5 )); do
        k=$(( (n * 5 + n*n) % 4 )); ccx[n]=$(( x + (n * 7 + n*n*3) % 3 )); cty[n]=$(( k && tall ? 1 : 0 ))
        n=$(( n + 1 ))
    done
    if [ "$BG_KEY" != "px:carousel:$W:$H" ]; then
        for (( i=0; i<n; i++ )); do art+="ccx[$i]=${ccx[i]};cty[$i]=${cty[i]};"; done
        geo="cx=$cx;cy=$cy;rim=$rim;dw=$dw;apex=$apex;nc=$n;$art"
    fi
    px_scene carousel "${ART_CARSKY/BEGIN \{/BEGIN { $geo} $ART_CARFAIR"
    (( H < 12 )) && { px_caption 1 "255;248;230" "✓  ALL GOOD"; return; }   # no room for a ride
    if [ "$CARX_KEY" != "$W:$H" ]; then
        local IFS=$'\n'; set -f
        raw=($(LC_ALL=C awk -v W="$W" -v P=$(( 2 * (H - 1) )) -v E=$'\036' -v X=$'\033' \
            "$PX_LIB BEGIN { PI=3.14159265; ${ART_CARSKY/BEGIN \{/BEGIN { $geo} sky(); for (p=0;p<6;p++) { \
             if (p) { for (y=AY;y<AY+12;y++) for (x=max(0,X0-rim);x<=X0+rim&&x<W;x++) { i=y*W+x; R[i]=SR[i];G[i]=SG[i];B[i]=SB[i] } } \
             else for (y=AY;y<AY+12;y++) for (x=max(0,X0-rim);x<=X0+rim&&x<W;x++) { i=y*W+x; SR[i]=R[i];SG[i]=G[i];SB[i]=B[i] } \
             ride(p*6) } } $ART_CARRIDE" </dev/null))
        set +f; unset IFS
        CARX_RIDE=(); CARX_DRUM=(); CARX_DC=(); CARX_HF=(); CARX_HN=()
        for i in 0 1 2 3 4 5; do CARX_RIDE[i]=${raw[i*3]:-}; CARX_DRUM[i]=${raw[i*3+1]:-}; CARX_DC[i]=${raw[i*3+2]:-}; done
        CARX_KEY="$W:$H"
    fi
    idx=$(( f % 6 )); CARX_X0=$(( cx - dw )); local -a CARX_DCUR
    CARX_DCUR=()

    # stars, clear of the canopy and the wheel
    for (( i=0; i<26; i++ )); do
        y=$(( 1 + (i * 3) % (apex + 3) )); x=$(( 1 + (i * 41 + i*i*7) % W ))
        (( y >= apex - 2 && x > cx - rim - 1 && x < cx + rim + 1 )) && continue
        (( ${SIN[$(( (f*2 + i*13) % 60 ))]} > 200 )) && px_put "$y" "$x" "$(( 190 + i % 50 ));$(( 172 + i % 60 ));176" "·"
    done
    OUT+=${CARX_RIDE[idx]}

    ph=$(( f % 60 ))
    if [ -z "${CARX_HF[ph]:-}" ]; then
        # both halves of the ring of horses for this frame, built once
        save=$OUT; OUT=""
        for (( i=0; i<CAR_HORSES; i++ )); do
            n=$(( (f + i * 60 / CAR_HORSES) % 60 )); depth=${SIN[$(( (n + 15) % 60 ))]}
            (( depth > 500 )) && continue
            x=$(( cx + (${SIN[$n]} - 500) * orbit / 500 )); bob=$(( ${SIN[$(( (f*2 + i*20) % 60 ))]} > 500 ? 1 : 0 ))
            for (( r=apex+6; r<cy; r++ )); do px_put "$r" "$x" "150;120;72" "│"; done
            carx_horse $(( x - 4 )) $(( cy - 6 + bob )) 0 "$i" $(( 400 + (500 - depth) / 3 ))
        done
        CARX_HF[ph]=" $OUT"; OUT=""
        CARX_DCUR=(${CARX_DC[idx]})
        for (( i=0; i<CAR_HORSES; i++ )); do
            n=$(( (f + i * 60 / CAR_HORSES) % 60 )); depth=${SIN[$(( (n + 15) % 60 ))]}
            (( depth > 500 )) || continue
            x=$(( cx + (${SIN[$n]} - 500) * orbit / 500 )); bob=$(( ${SIN[$(( (f*2 + i*20) % 60 ))]} > 500 ? 1 : 0 ))
            for (( r=apex+6; r<cy; r++ )); do
                (( (r + f/2) % 3 )) && carx_spr "$r" "$x" "220;174;88" "┃" || carx_spr "$r" "$x" "255;236;160" "┃"
            done
            carx_horse $(( x - 4 )) $(( cy - 4 - bob )) 1 "$i" $(( 760 + (depth - 500) / 2 ))
        done
        CARX_HN[ph]=" $OUT"; OUT=$save
        CARX_DCUR=()
    fi
    OUT+=${CARX_HF[ph]# }${CARX_DRUM[idx]}${CARX_HN[ph]# }

    # cupola, finial, and a pennant snapping above it
    px_put $(( apex - 1 )) $(( cx - 1 )) "232;178;80" "▄█▄"
    px_put $(( apex - 2 )) "$cx" "240;202;116" "│"
    case $(( (f / 3) % 3 )) in 0) s="▀▘" ;; 1) s="▚▖" ;; *) s="▞▘" ;; esac
    px_put $(( apex - 2 )) $(( cx + 1 )) "240;78;90" "$s"
    # bulbs round the rim, chasing
    r=$(( apex + 4 ))
    for (( k=0; k<CAR_STRIPES; k++ )); do
        n=$(( (k * 3 + f) % 60 )); depth=${SIN[$(( (n + 15) % 60 ))]}
        (( depth > 560 )) || continue
        x=$(( cx + (${SIN[$n]} - 500) * rim / 500 )); s=$(( 340 + (depth - 500) * 13 / 10 ))
        if (( (k + f / 3) % 3 == 0 )); then top="255;250;214"; else top="$(( 150*s/1000 ));$(( 84*s/1000 ));$(( 34*s/1000 ))"; fi
        px_on "$r" "$x" "$top" "$(( 226*s/1000 ));$(( 172*s/1000 ));$(( 78*s/1000 ))" "●"
    done

    # the crowd: heads shifting, a few balloons tugging at their strings
    if (( H - 3 > cy + 2 )); then
        for (( i=0; i<${#ccx[@]}; i++ )); do
            sway=$(( ${SIN[$(( (f + i*17) % 60 ))]} > 760 ? 1 : 0 )); x=$(( ccx[i] + 1 + sway ))
            y=$(( H - 3 - cty[i] )); (( cty[i] )) || y=$(( H - 3 ))
            case $(( i % 4 )) in 0) s="150;98;66" ;; 1) s="112;70;56" ;; 2) s="178;122;74" ;; *) s="124;84;80" ;; esac
            px_put "$y" "$x" "$s" "▄"
            if (( i % 5 == 2 && y - 3 > cy + 2 )); then
                n=$(( ${SIN[$(( (f + i * 9) % 60 ))]} > 500 ? 1 : 0 ))
                px_put $(( y - 1 )) $(( x + 1 )) "170;156;160" "╱"
                case $(( i % 3 )) in 0) s="246;92;120" ;; 1) s="110;196;244" ;; *) s="250;206;88" ;; esac
                px_put $(( y - 2 )) $(( x + 1 + n )) "$s" "▜▛"; px_put $(( y - 3 )) $(( x + 1 + n )) "$s" "▟▙"
            fi
        done
    fi

    top=$(( apex / 2 - 3 )); (( top < 1 )) && top=1
    if (( H >= 22 && W >= 60 && apex > 8 )); then
        draw_big "$top" BANNER_OK 255 248 230  80 30 52; top=$(( top + 6 ))
    else px_caption 1 "255;248;230" "✓  ALL GOOD"; top=2; fi
    px_caption "$top" "252;214;176" "round and round, all green"
}

# --------------------------------------------------------------- log pane ----

LOG_LINES=()
LOG_DIRTY=1

# one sed for the whole tail: bacon's own ANSI would otherwise fight ours.
# Throttled by the caller, so this pair of forks is not on every frame.
refresh_log() {
    local line
    LOG_LINES=()
    while IFS= read -r line; do
        LOG_LINES[${#LOG_LINES[@]}]=$line
    done < <(tail -n "$H" "$LOG" 2>/dev/null |
             LC_ALL=C sed $'s/\033\\[[0-9;?]*[a-zA-Z]//g; s/\r//g')
    LOG_DIRTY=0
}

LOG_STY=$'\033[38;2;205;210;220m\033[48;2;12;12;16m'
LOG_HDR=$'\033[38;2;150;150;170m\033[48;2;12;12;16m'

draw_log() { # first_row
    local top=$1 r line n=$(( H - $1 - 1 )) rule i start
    BG_KIND=0
    for (( r=top; r<=H-1; r++ )); do fill_row "$r" 12 12 16; done
    rule=$(( W > 20 ? W - 20 : 2 ))
    put "$top" 2 "$LOG_HDR" "── bacon output ${DASHES:0:rule}"
    (( n < 1 )) && return
    start=$(( ${#LOG_LINES[@]} - n ))
    (( start < 0 )) && start=0
    r=$(( top + 1 ))
    for (( i=start; i<${#LOG_LINES[@]}; i++ )); do
        (( r > H-1 )) && break
        line=${LOG_LINES[$i]}
        (( ${#line} > W-3 )) && line=${line:0:W-3}
        put "$r" 2 "$LOG_STY" "$line"
        r=$(( r + 1 ))
    done
}

draw_scene() {
    case "$STATE" in
        ok)       scene_ok "$FRAME" ;;
        fail)     scene_fail "$FRAME" ;;
        building) scene_building "$FRAME" ;;
    esac
}

# Draw the scene at a reduced height without recomputing the palette every
# frame: the gradients only get rebuilt when that height actually changes.
render_scene_at() { # height
    local save=$H
    H=$1
    (( SCENE_H != $1 )) && palette
    draw_scene
    H=$save
}

# -------------------------------------------------------------- status bar ---

# A bold pill for the state, then a dark strip tinted to match: project and
# job, warnings in amber, the report's age, and key hints on the right with
# the keys lit and their labels dimmed. Pieces are dropped from the middle
# out when the terminal is too narrow for all of them. The bar is one atomic
# segment, so its dozen style changes cost compose_frame a single segment.
SB_S=""; SB_N=0
sb_add() { SB_S+=$1$2; SB_N=$(( SB_N + ${#2} )); }   # style text

status_bar() {
    local state=$1 pill pbg pfg bar txt dim key warn="" left lw mid mw right rw pad
    local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    case "$state" in
        ok)       pill=" ✓ PASSING ";  pbg="46;160;90";  pfg="250;255;250"; bar="16;30;22" ;;
        fail)     pill=" ✗ FAILING ";  pbg="206;46;56";  pfg="255;246;246"; bar="36;14;18" ;;
        *)        pill=" ${spin:$(( (FRAME/2) % 10 )):1} BUILDING "
                  pbg="222;150;40"; pfg="40;24;4"; bar="36;26;10" ;;
    esac
    txt=$'\033[38;2;214;218;226m\033[48;2;'"$bar"m
    dim=$'\033[38;2;128;134;148m\033[48;2;'"$bar"m
    key=$'\033[1m\033[38;2;240;242;248m\033[48;2;'"$bar"m

    SB_S=""; SB_N=0
    sb_add $'\033[1m\033[38;2;'"$pfg"$'m\033[48;2;'"$pbg"m "$pill"
    sb_add $'\033[22m'"$txt" "  "
    left=$SB_S; lw=$SB_N

    SB_S=""; SB_N=0
    if [ -n "${SCENE_STATE:-}" ]; then
        scene_name
        sb_add "$txt" "$PROJECT"; sb_add "$dim" "  ›  preview  ›  "; sb_add "$txt" "$SCENE_NAME"
    else
        sb_add "$txt" "$PROJECT"; sb_add "$dim" "  ›  "; sb_add "$txt" "$JOB"
        (( WARNINGS > 0 )) && {
            sb_add "$dim" "  ·  "
            warn="⚠ ${WARNINGS} warning"; (( WARNINGS == 1 )) || warn+=s
            sb_add $'\033[38;2;240;190;80m\033[48;2;'"$bar"m "$warn"
        }
        sb_add "$dim" "  ·  ${AGE}s ago"
    fi
    mid=$SB_S; mw=$SB_N
    local badge="" bw=0
    [ -n "$HOLIDAY_BADGE" ] && {
        SB_S=""; SB_N=0
        sb_add "$dim" "  ·  "; sb_add "$txt" "${HOLIDAY_BADGE}"
        badge=$SB_S; bw=$SB_N
    }

    SB_S=""; SB_N=0
    if [ -n "${SCENE_STATE:-}" ]; then
        sb_add "$key" "q"; sb_add $'\033[22m'"$dim" " quit  "
        sb_add "$key" "n/N"; sb_add $'\033[22m'"$dim" " scene  "
        sb_add "$key" "p"; sb_add $'\033[22m'"$dim" " pause "
    else
        sb_add "$key" "q"; sb_add $'\033[22m'"$dim" " quit  "
        sb_add "$key" "1-4"; sb_add $'\033[22m'"$dim" " job  "
        sb_add "$key" "r"; sb_add $'\033[22m'"$dim" " rerun  "
        sb_add "$key" "l"; sb_add $'\033[22m'"$dim" " log  "
        sb_add "$key" "p"; sb_add $'\033[22m'"$dim" " pause "
    fi
    right=$SB_S; rw=$SB_N

    # narrow terminals: lose the holiday badge first, then the key hints,
    # then the middle strip
    if (( lw + mw + bw + rw + 2 <= W )); then mid+=$badge; mw=$(( mw + bw )); fi
    (( lw + mw + rw + 2 > W )) && { right=""; rw=0; }
    (( lw + mw > W )) && { mid=""; mw=0; }
    pad=$(( W - lw - mw - rw ))
    (( pad < 0 )) && pad=0
    card_atom "$H" 1 "$W" "$left$mid$txt${SPACES:0:pad}$right"
}

# ------------------------------------------------------------------ main -----

# plain stdout, no terminal needed: safe to pipe or grep
(( LIST_SCENES )) && { list_scenes; exit 0; }

SCENE_STATE=""
if [ -n "$SCENE_ONLY" ]; then
    # a holiday scene named without --holiday switches the holiday set on, so
    # n/N then steps through its neighbours
    if ! resolve_scene "$SCENE_ONLY" && (( ! HOLIDAY && ! HOLIDAY_MIXED )); then
        HOLIDAY=1; HOLIDAY_THEME=all; apply_holiday
    fi
    resolve_scene "$SCENE_ONLY" || {
        echo "unknown scene: $SCENE_ONLY" >&2
        echo "try --list-scenes" >&2
        exit 2
    }
fi

TTY=/dev/tty
if ! { : <"$TTY"; } 2>/dev/null; then
    echo "bacon-tui needs an interactive terminal" >&2
    exit 1
fi

trap cleanup EXIT INT TERM
trap on_winch WINCH

SAVED_STTY=$(stty -g <"$TTY")
stty -echo -icanon min 0 time 0 <"$TTY"   # non-blocking single-key reads

PROJECT=${PWD##*/}
ERRORS=0; WARNINGS=0; TEST_FAILS=0; CMD_ERROR=0; ITEMS=()
REPORT_MTIME=0; STAMP=$(now); AGE=0; ELAPSED=0; BUILD_START=$STAMP
VIEW=scene       # scene | split | log
PAUSED=0
FRAME=0
KEYS=""; BUILDING=1; STATE=building
PREV_STATE=building; OK_HOLD=0
# frames per OK_DELAY_MS, from the real cadence (sleep + per-frame overhead)
OK_DELAY_FRAMES=$(awk -v ms="$OK_DELAY_MS" -v s="$FRAME_SLEEP" -v o="$FRAME_OVERHEAD_MS" \
    'BEGIN{ n=int(ms / (s*1000 + o) + 0.5); if (n < 1) n = 1; print n }')
SCENE_H=0
PREV_OUT=""
REDRAW=1
SHOWN=""
# roll the first variant of each kind, so a run does not always open the same way
# (--scene already pinned its pick, so leave that one alone)
[ "$SCENE_STATE" = ok ]   || OK_PICK=$(( RANDOM % ${#OK_VARIANTS[@]} ))
[ "$SCENE_STATE" = fail ] || FAIL_PICK=$(( RANDOM % ${#FAIL_VARIANTS[@]} ))

printf '\033[?1049h\033[?25l\033[2J'
term_size
start_reader
if [ -n "$SCENE_STATE" ]; then
    # preview mode: no build to watch, so fake the state the scene wants. Fail
    # scenes draw a list of failing items, so give them something to show.
    STATE=$SCENE_STATE; PREV_STATE=$SCENE_STATE
    if [ "$SCENE_STATE" = fail ]; then
        ERRORS=3; WARNINGS=2; TEST_FAILS=1
        ITEMS=("cannot find value \`kettle\` in this scope"
               "  src/main.rs:42:9"
               "mismatched types: expected \`Scene\`, found \`Option<Scene>\`"
               "  src/render.rs:118:22"
               "unused variable: \`carousel\`"
               "  src/scene.rs:7:5")
    fi
else
    start_bacon
fi

while :; do
    (( RESIZED )) && { RESIZED=0; term_size; REDRAW=1; PREV_OUT=""; }

    # ---- poll state (cheap: only when the report actually changed) ----
    # In --scene mode there is no bacon and no report, so STATE is fixed and the
    # whole poll / hold / variant-roll block is skipped.
    if [ -z "$SCENE_STATE" ] && (( FRAME % POLL_EVERY == 0 )); then
        mt=$(stat -f %m "$REPORT" 2>/dev/null || echo 0)
        if [ "$mt" != "$REPORT_MTIME" ]; then
            REPORT_MTIME=$mt
            read_stats
            read_items
        fi
        STAMP=$(( EPOCH0 + SECONDS ))
        if [ "${REPORT_MTIME:-0}" -gt 0 ] 2>/dev/null; then
            AGE=$(( STAMP - REPORT_MTIME ))
            (( AGE < 0 )) && AGE=0
        else
            AGE=0
        fi
        BUILDING=0
        if [ ! -f "$REPORT" ]; then
            BUILDING=1
        elif find src Cargo.toml build.rs tests examples benches -newer "$REPORT" \
                  -print -quit 2>/dev/null | grep -q .; then
            BUILDING=1
        fi
        if (( BUILDING )); then
            (( ${BUILD_WAS:-0} == 0 )) && BUILD_START=$STAMP
            BUILD_WAS=1
            ELAPSED=$(( STAMP - BUILD_START ))
        else
            BUILD_WAS=0
        fi
        kill -0 "$BACON_PID" 2>/dev/null || { CMD_ERROR=1; ERRORS=1; }
    fi

    # previewing the building scene: let its clock run
    [ "$SCENE_STATE" = building ] && ELAPSED=$SECONDS
    if [ -n "$SCENE_STATE" ]; then STATE=$SCENE_STATE
    elif (( BUILDING )); then STATE=building
    elif (( ERRORS > 0 || TEST_FAILS > 0 || CMD_ERROR )); then STATE=fail
    else STATE=ok
    fi

    # A pass is the one transition with a sound cue attached, so hold the
    # building scene for OK_DELAY_FRAMES before the grass-and-sky reveal —
    # the flip lands with the tail of the chime instead of ahead of it.
    # Failures and reruns cancel the pending reveal.
    if [ "$STATE" = ok ] && [ "$PREV_STATE" != ok ]; then
        OK_HOLD=$OK_DELAY_FRAMES
    elif [ "$STATE" != ok ]; then
        OK_HOLD=0
    fi
    # entering ok/fail rolls a fresh variant for that state
    if [ "$STATE" != "$PREV_STATE" ]; then
        case "$STATE" in
            ok)   pick_scene ok ;;
            fail) pick_scene fail ;;
        esac
    fi
    PREV_STATE=$STATE
    if (( OK_HOLD > 0 )); then
        OK_HOLD=$(( OK_HOLD - 1 ))
        STATE=building
    fi

    # what is actually on screen; a change wipes the new scene in
    case "$STATE" in
        ok)   shown="ok$OK_PICK" ;;
        fail) shown="fail$FAIL_PICK" ;;
        *)    shown=building ;;
    esac
    if [ "$shown" != "$SHOWN" ]; then
        # results wipe in; building cuts straight in, since a quick build
        # can finish before a wipe would, and the word never shows whole
        if [ -n "$SHOWN" ] && (( ! REDRAW )) && [ "$STATE" != building ]; then
            trans_start "$STATE"
        else
            TRANS_K=-1; TRANS_EDGE=0; OLD_ROW=(); TRANS_FLUSH=1
        fi
        SHOWN=$shown
    fi
    (( REDRAW )) && TRANS_K=-1
    trans_step

    # ---- render ----
    case "$VIEW" in
        scene) : ;;
        *) (( LOG_DIRTY || FRAME % LOG_EVERY == 0 )) && refresh_log ;;
    esac

    OUT=""
    (( REDRAW )) && { OUT=$'\033[2J'; REDRAW=0; PREV_ROW=(); }
    case "$VIEW" in
        log) draw_log 1 ;;
        split)
            SPLIT_TOP=$(( H / 2 ))
            render_scene_at "$SPLIT_TOP"
            draw_log $(( SPLIT_TOP + 1 ))
            ;;
        *)  render_scene_at "$H" ;;
    esac
    status_bar "$STATE"

    # One synchronized write per frame: the terminal never shows a half-painted
    # scene. Identical frames (paused, idle) are not written at all, and only
    # the rows that changed go out (see compose_frame — tmux needs this).
    if [ "$OUT" != "$PREV_OUT" ] || (( TRANS_EDGE || TRANS_FLUSH )); then
        TRANS_FLUSH=0
        compose_frame
        [ -n "$FRAME_OUT" ] && printf '\033[?2026h%s\033[?2026l' "$FRAME_OUT"
        PREV_OUT=$OUT
    fi

    # ---- input ---- (bash 3.2 has no fractional `read -t`, so: sleep + drain)
    sleep "$FRAME_SLEEP"
    drain_keys
    for (( ki=0; ki<${#KEYS}; ki++ )); do
        key=${KEYS:ki:1}
        case "$key" in
            q|Q) cleanup ;;
            p|P) PAUSED=$(( 1 - PAUSED )) ;;
            # rerun, job switch and the log view all need a bacon behind them,
            # so in --scene mode n/N step through the scenes instead
            n) [ -n "$SCENE_STATE" ] && step_scene 1 ;;
            N) [ -n "$SCENE_STATE" ] && step_scene -1 ;;
            r|R) [ -n "$SCENE_STATE" ] || { start_bacon; REDRAW=1; } ;;
            l|L) [ -n "$SCENE_STATE" ] && continue
                 case "$VIEW" in
                     scene) VIEW=split ;;
                     split) VIEW=log ;;
                     *)     VIEW=scene ;;
                 esac
                 LOG_DIRTY=1; REDRAW=1 ;;
            1|2|3|4) [ -n "$SCENE_STATE" ] ||
                     { JOB=${JOBS[$(( key - 1 ))]}; start_bacon; REDRAW=1; } ;;
        esac
    done

    (( PAUSED )) || FRAME=$(( FRAME + 1 ))
done
