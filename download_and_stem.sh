#!/usr/bin/env bash
# ============================================================
#  🎵  SoundVault Downloader
#  Intel iMac compatible — macOS 12+
#  Dependencies: yt-dlp, ffmpeg, python3
# ============================================================

set -euo pipefail

# ── Colours ──────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# ── Config ───────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MUSIC_ROOT="/Volumes/XTRA/PYOB2026MAY/MusicLibrary"
ALBUMS_DIR="$MUSIC_ROOT/Albums"
STEMS_DIR="$MUSIC_ROOT/STEMS"
AUDIO_FORMAT="${AUDIO_FORMAT:-mp3}"          # mp3 | flac
AUDIO_QUALITY="${AUDIO_QUALITY:-320}"        # kbps for mp3
COOKIE_FILE="${COOKIE_FILE:-}"               # optional: path to cookies.txt

# ── Scheduled maintenance (keeps downloads working over time) ─
# Every MAINT_INTERVAL_DAYS the toolchain is refreshed (yt-dlp, Python
# requirements) and the whole download pipeline is smoke-tested. If a
# refresh fails it is retried after MAINT_RETRY_DAYS instead.
MAINT_STATE_FILE="${MAINT_STATE_FILE:-$SCRIPT_DIR/.download_maint_state}"
MAINT_INTERVAL_DAYS="${MAINT_INTERVAL_DAYS:-30}"
MAINT_RETRY_DAYS="${MAINT_RETRY_DAYS:-1}"
COOKIE_CACHE_FILE="${COOKIE_CACHE_FILE:-$SCRIPT_DIR/.download_cookie_source}"
# "Me at the zoo" — the first YouTube video, 19 s, always available.
PROBE_VIDEO_URL="https://www.youtube.com/watch?v=jNQXAC9IVRw"

# Detect local Python interpreter (prefer active virtualenv or local .venv2)
PYTHON_BIN="python3"
if [[ -x "$SCRIPT_DIR/.venv2/bin/python3" ]]; then
  PYTHON_BIN="$SCRIPT_DIR/.venv2/bin/python3"
fi

# Prefer the project venv's yt-dlp: it is a plain pip install owned by us,
# so the 30-day maintenance can update it in seconds. The system/brew
# yt-dlp stays as a fallback. (brew cannot self-update cleanly here and
# builds from source on Intel Macs.)
prefer_venv_ytdlp() {
  if [[ -x "$SCRIPT_DIR/.venv2/bin/yt-dlp" ]]; then
    PATH="$SCRIPT_DIR/.venv2/bin:$PATH"
    hash -r 2>/dev/null || true
  fi
}
prefer_venv_ytdlp

log()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()     { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()   { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()    { echo -e "${RED}[ERR]${NC}   $*" >&2; }
header() { echo -e "\n${BOLD}${BLUE}══════════════════════════════════════════${NC}"; echo -e "${BOLD}${BLUE}  $*${NC}"; echo -e "${BOLD}${BLUE}══════════════════════════════════════════${NC}\n"; }

# ── YouTube cookie source (prevents HTTP 403 stream errors) ──
# Cookies can help against bot-checks — but stale/flagged browser
# sessions actively BREAK requests ("The page needs to be reloaded").
# So every candidate is probed against a known-good video first and only
# a source that actually works is used; if none work we download
# anonymously (which works fine with a current yt-dlp).
COOKIES_SELECTED=0

cookie_probe_ok() {
  yt-dlp "$@" --simulate --print id --no-playlist --quiet --no-warnings "$PROBE_VIDEO_URL" >/dev/null 2>&1
}

select_cookie_args() {
  [[ "$COOKIES_SELECTED" -eq 1 ]] && return 0
  COOKIES_SELECTED=1
  COOKIE_ARGS=()

  # Explicitly configured cookie file always wins
  if [[ -n "$COOKIE_FILE" ]]; then
    COOKIE_ARGS=("--cookies" "$COOKIE_FILE")
    ok "Cookie source: --cookies $COOKIE_FILE"
    return
  fi

  # Try the cached source first (written on the last successful probe)
  local cached cflag cval
  cached="$(cat "$COOKIE_CACHE_FILE" 2>/dev/null || true)"
  if [[ -n "$cached" ]]; then
    cflag="${cached%%|*}"
    cval="${cached#*|}"
    log "Probing cached cookie source: ${cflag} ${cval}…"
    if cookie_probe_ok "$cflag" "$cval"; then
      ok "Cookie source: $cflag $cval"
      COOKIE_ARGS=("$cflag" "$cval")
      return
    fi
    warn "Cached cookie source no longer works — re-scanning browsers…"
    rm -f "$COOKIE_CACHE_FILE"
  fi

  local browser_dirs=(
    "brave|$HOME/Library/Application Support/BraveSoftware/Brave-Browser/Default/Cookies"
    "chrome|$HOME/Library/Application Support/Google/Chrome/Default/Cookies"
    "firefox|$HOME/Library/Application Support/Firefox/Profiles"
    "edge|$HOME/Library/Application Support/Microsoft Edge/Default/Cookies"
    "chromium|$HOME/Library/Application Support/Chromium/Default/Cookies"
    "safari|$HOME/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"
  )

  local entry browser db
  for entry in "${browser_dirs[@]}"; do
    browser="${entry%%|*}"
    db="${entry##*|}"
    if [[ -f "$db" || ( "$browser" == "firefox" && -d "$db" ) ]]; then
      log "Probing YouTube cookie source: ${browser}…"
      if cookie_probe_ok --cookies-from-browser "$browser"; then
        ok "Cookie source: --cookies-from-browser $browser"
        COOKIE_ARGS=("--cookies-from-browser" "$browser")
        echo "--cookies-from-browser|$browser" > "$COOKIE_CACHE_FILE"
        return
      fi
      warn "Cookies from $browser do not work (stale or bot-flagged) — not using them"
    fi
  done
  log "Downloading anonymously (no working cookie source found)"
}

# ── yt-dlp wrapper: self-healing downloads ────────────────────
# YouTube periodically breaks downloads mid-cycle (403, bot-checks,
# "The page needs to be reloaded"). Ladder: retry with fresh yt-dlp +
# re-evaluated cookies, then retry anonymously.
ytdlp_download() {
  select_cookie_args
  if yt-dlp "${COOKIE_ARGS[@]+"${COOKIE_ARGS[@]}"}" "$@"; then
    return 0
  fi
  warn "yt-dlp failed — updating yt-dlp and retrying…"
  update_ytdlp || true
COOKIES_SELECTED=0
COOKIE_ARGS=()
  select_cookie_args
  if yt-dlp "${COOKIE_ARGS[@]+"${COOKIE_ARGS[@]}"}" "$@"; then
    return 0
  fi
  if [[ ${#COOKIE_ARGS[@]} -gt 0 ]]; then
    warn "Retrying without cookies (browser session may be bot-flagged)…"
    if yt-dlp "$@"; then
      return 0
    fi
  fi
  return 1
}

# ── Dependency check ─────────────────────────────────────────
check_deps() {
  header "Checking dependencies"
  local missing=()

  for cmd in yt-dlp ffmpeg python3; do
    if command -v "$cmd" &>/dev/null; then
      ok "$cmd found: $(command -v "$cmd")"
    else
      err "$cmd NOT FOUND"
      missing+=("$cmd")
    fi
  done

  # Log which Python interpreter we are using
  log "Using Python interpreter: $($PYTHON_BIN -c 'import sys; print(sys.executable)')"
  log "yt-dlp version: $(yt-dlp --version 2>/dev/null || echo unknown)"

  if [[ ${#missing[@]} -gt 0 ]]; then
    echo ""
    err "Missing dependencies. Install them with:"
    echo ""
    echo "  # Homebrew (recommended for Intel iMac)"
    echo "  brew install yt-dlp ffmpeg python3"
    echo ""
    exit 1
  fi
  ok "All dependencies satisfied"
}

# ── Scheduled maintenance state ──────────────────────────────
# State file format: "<unix-epoch> <ok|failed>"
maint_state_read() {
  if [[ ! -f "$MAINT_STATE_FILE" ]]; then
    echo "0 none"
    return
  fi
  local epoch status
  read -r epoch status < "$MAINT_STATE_FILE" || true
  echo "${epoch:-0} ${status:-ok}"
}

maint_state_write() {
  echo "$(date +%s) $1" > "$MAINT_STATE_FILE"
}

maint_due() {
  local epoch status now age_days limit
  read -r epoch status <<< "$(maint_state_read)"
  if [[ "$epoch" -le 0 ]]; then
    return 0
  fi
  now=$(date +%s)
  age_days=$(( (now - epoch) / 86400 ))
  limit=$MAINT_INTERVAL_DAYS
  if [[ "$status" == "failed" ]]; then
    limit=$MAINT_RETRY_DAYS
  fi
  if [[ $age_days -ge $limit ]]; then
    return 0
  fi
  return 1
}

# ── Maintenance steps ────────────────────────────────────────
update_ytdlp() {
  local before after
  before="$(yt-dlp --version 2>/dev/null || echo unknown)"
  log "Updating yt-dlp (current: $before)…"
  # yt-dlp lives in the project venv (pip-owned). pip updates it in
  # seconds; brew is deliberately NOT used here: brew cannot upgrade
  # cleanly and builds rust/llvm from source on Intel Macs.
  if "$PYTHON_BIN" -m pip install --upgrade yt-dlp; then
    prefer_venv_ytdlp
    after="$(yt-dlp --version 2>/dev/null || echo unknown)"
    ok "yt-dlp ready: $after"
    return 0
  fi
  warn "venv pip failed, trying other pip paths…"
  if python3 -m pip install --upgrade yt-dlp || pip3 install --upgrade yt-dlp; then
    prefer_venv_ytdlp
    after="$(yt-dlp --version 2>/dev/null || echo unknown)"
    ok "yt-dlp ready: $after"
    return 0
  fi
  err "Could not update yt-dlp (still $(yt-dlp --version 2>/dev/null || echo unknown))."
  err "Check network access, or run manually: $PYTHON_BIN -m pip install --upgrade yt-dlp"
  return 1
}

update_python_requirements() {
  log "Updating Python requirements…"
  local req="$SCRIPT_DIR/requirements.txt"
  if [[ ! -f "$req" ]]; then
    warn "No requirements.txt found, skipping"
    return 0
  fi
  if "$PYTHON_BIN" -m pip install --upgrade -r "$req"; then
    prefer_venv_ytdlp
    ok "Python requirements up to date"
    return 0
  fi
  err "Failed to update Python requirements"
  return 1
}

verify_toolchain() {
  local broken=0
  if command -v yt-dlp &>/dev/null && yt-dlp --version &>/dev/null; then
    ok "yt-dlp OK: $(yt-dlp --version)"
  else
    err "yt-dlp missing or broken"
    broken=1
  fi
  if command -v ffmpeg &>/dev/null && ffmpeg -version &>/dev/null; then
    ok "ffmpeg OK: $(ffmpeg -version 2>/dev/null | head -1)"
  else
    err "ffmpeg missing or broken (audio extraction will fail)"
    broken=1
  fi
  return $broken
}

smoke_test_download() {
  header "Download smoke test"
  local tmp rc
  tmp="$(mktemp -d /tmp/soundvault_probe.XXXXXX)"
  rc=1
  if yt-dlp "${COOKIE_ARGS[@]+"${COOKIE_ARGS[@]}"}" \
      --no-playlist \
      --extract-audio --audio-format mp3 \
      --output "$tmp/probe.%(ext)s" \
      --quiet --no-warnings --no-mtime \
      "$PROBE_VIDEO_URL"; then
    if [[ -f "$tmp/probe.mp3" ]]; then
      rc=0
    fi
  fi
  rm -rf "$tmp"
  if [[ $rc -eq 0 ]]; then
    ok "Download pipeline verified (yt-dlp + ffmpeg + cookies)"
    return 0
  fi
  err "Download smoke test FAILED — the import pipeline is broken (check yt-dlp version and cookies)"
  return 1
}

run_maintenance() {
  header "Scheduled maintenance — keeping downloads working"
  log "Maintenance run at $(date '+%Y-%m-%d %H:%M:%S')"
  local failed=0
  update_ytdlp               || failed=1
  update_python_requirements || failed=1
  verify_toolchain           || failed=1
  select_cookie_args
  smoke_test_download        || failed=1
  if [[ $failed -eq 0 ]]; then
    maint_state_write ok
    ok "Maintenance complete — next run in ~${MAINT_INTERVAL_DAYS} days"
    return 0
  fi
  maint_state_write failed
  warn "Maintenance finished with problems — will retry in ${MAINT_RETRY_DAYS} day(s)"
  return 1
}

maybe_maintain() {
  local quiet="${1:-}"
  if maint_due; then
    run_maintenance || true
    return 0
  fi
  local epoch status now age_days
  read -r epoch status <<< "$(maint_state_read)"
  now=$(date +%s)
  age_days=$(( (now - epoch) / 86400 ))
  if [[ "$quiet" != "--quiet" ]]; then
    log "Toolchain maintenance current (last run ${age_days} day(s) ago, status: $status)"
  fi
}

# ── Sanitise filename ─────────────────────────────────────────
sanitise() {
  echo "$1" | sed 's/[\/\\:*?"<>|]/_/g' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | cut -c1-120
}

# ── Download a single track ───────────────────────────────────
download_track() {
  local url="$1"
  local out_dir="$2"
  local track_num="$3"

  log "Downloading track $track_num → $out_dir"

  local yt_opts=(
    --no-playlist
    --extract-audio
    --audio-quality "$AUDIO_QUALITY"
    --embed-metadata
    --add-metadata
    --embed-thumbnail
    --output "$out_dir/%(autonumber)s - %(title)s.%(ext)s"
    --autonumber-start "$track_num"
    --restrict-filenames
    --no-mtime
  )

  if [[ "$AUDIO_FORMAT" == "flac" ]]; then
    yt_opts+=(--audio-format flac)
  else
    yt_opts+=(--audio-format mp3)
  fi

  ytdlp_download "${yt_opts[@]}" "$url"
}

# ── Process a full YouTube playlist / album URL ───────────────
process_album() {
  local playlist_url="$1"
  local album_name="$2"

  album_name=$(sanitise "$album_name")
  local album_dir="$ALBUMS_DIR/$album_name"

  mkdir -p "$album_dir"

  header "Album: $album_name"
  log "Fetching track list…"
  select_cookie_args

  # Get list of video URLs in playlist order
  local url_list
  url_list=$(yt-dlp "${COOKIE_ARGS[@]+"${COOKIE_ARGS[@]}"}" --flat-playlist --get-url "$playlist_url" 2>/dev/null || true)

  if [[ -z "$url_list" ]]; then
    err "Could not retrieve any URLs from: $playlist_url"
    return 1
  fi

  local total
  total=$(echo "$url_list" | wc -l | tr -d ' ')
  log "Found $total track(s) in playlist"

  local track_num=1
  while IFS= read -u 3 -r track_url; do
    [[ -z "$track_url" ]] && continue

    echo ""
    echo -e "${BOLD}▶  Track $track_num / $total${NC}"

    local raw_title
    raw_title=$(yt-dlp "${COOKIE_ARGS[@]+"${COOKIE_ARGS[@]}"}" --get-title --no-playlist "$track_url" 2>/dev/null || echo "Track_${track_num}")

    # Build padded track number for filename sorting
    local padded
    padded=$(printf "%02d" "$track_num")

    local yt_opts=(
      --no-playlist
      --extract-audio
      --audio-quality "$AUDIO_QUALITY"
      --embed-metadata
      --add-metadata
      --embed-thumbnail
      --output "$album_dir/${padded} - %(title)s.%(ext)s"
      --restrict-filenames
      --no-mtime
      --no-overwrites
    )

    if [[ "$AUDIO_FORMAT" == "flac" ]]; then
      yt_opts+=(--audio-format flac)
    else
      yt_opts+=(--audio-format mp3)
    fi

    if ! ytdlp_download "${yt_opts[@]}" "$track_url"; then
      warn "Download failed for track $track_num ($raw_title), skipping to next"
      ((track_num++))
      continue
    fi

    # Locate the freshly downloaded file
    local downloaded_file
    downloaded_file=$(find "$album_dir" -maxdepth 1 -name "${padded} -*" \( -name "*.mp3" -o -name "*.flac" \) | sort | tail -1)

    if [[ -z "$downloaded_file" ]]; then
      warn "Could not locate downloaded file for track $track_num"
      ((track_num++))
      continue
    fi
    ok "Downloaded → $downloaded_file"

    ok "Track $track_num complete ✓"
    ((track_num++))
  done 3<<< "$url_list"

  header "Album complete: $album_name"
  echo -e "  Audio  → ${CYAN}$album_dir${NC}"
  
  # Run art_fetch.py to fetch official art and rename tracks!
  log "Running SoundVault Art Fetcher & Organiser..."
  $PYTHON_BIN "$(dirname "$0")/art_fetch.py" --album "$album_name"
}

# ── Download a single video (non-playlist) ────────────────────
process_single() {
  local url="$1"
  local album_name="$2"

  album_name=$(sanitise "$album_name")
  local album_dir="$ALBUMS_DIR/$album_name"
  mkdir -p "$album_dir"

  header "Single track → album: $album_name"

  local yt_opts=(
    --no-playlist
    --extract-audio
    --audio-quality "$AUDIO_QUALITY"
    --embed-metadata
    --add-metadata
    --embed-thumbnail
    --output "$album_dir/%(title)s.%(ext)s"
    --restrict-filenames
    --no-mtime
    --no-overwrites
  )
  [[ "$AUDIO_FORMAT" == "flac" ]] && yt_opts+=(--audio-format flac) || yt_opts+=(--audio-format mp3)

  if ! ytdlp_download "${yt_opts[@]}" "$url"; then
    err "Download failed for $url — tried updating yt-dlp and retrying already"
    return 1
  fi

  header "Single track download complete ✓"
  echo -e "  Audio  → ${CYAN}$album_dir${NC}"
  
  # Run art_fetch.py to fetch official art and rename tracks!
  log "Running SoundVault Art Fetcher & Organiser..."
  $PYTHON_BIN "$(dirname "$0")/art_fetch.py" --album "$album_name"
}

# ── Build library index (JSON) for the web app ───────────────
build_index() {
  header "Building library index"
  $PYTHON_BIN "$(dirname "$0")/art_fetch.py"
}

# ── Interactive menu ──────────────────────────────────────────
interactive_menu() {
  header "🎵  SoundVault Downloader"
  echo "  Music library root: ${CYAN}$MUSIC_ROOT${NC}"
  echo ""
  echo "  [1]  Download YouTube playlist / album"
  echo "  [2]  Download single YouTube video"
  echo "  [3]  Re-build library index only"
  echo "  [4]  Check dependencies"
  echo "  [5]  Run toolchain maintenance now (update yt-dlp etc.)"
  echo "  [q]  Quit"
  echo ""
  read -rp "  Choose: " choice

  case "$choice" in
    1)
      read -rp "  Playlist URL : " purl
      read -rp "  Album name   : " aname
      [[ -z "$aname" ]] && { err "Album name required"; exit 1; }
      process_album "$purl" "$aname"
      ;;
    2)
      read -rp "  Video URL    : " vurl
      read -rp "  Album/folder : " aname
      [[ -z "$aname" ]] && { err "Album name required"; exit 1; }
      process_single "$vurl" "$aname"
      ;;
    3)
      build_index
      ;;
    4)
      check_deps
      ;;
    5)
      run_maintenance
      ;;
    q|Q)
      echo "Bye!"; exit 0
      ;;
    *)
      err "Invalid choice"; exit 1
      ;;
  esac
}

# ── CLI entrypoint ────────────────────────────────────────────
main() {
  mkdir -p "$ALBUMS_DIR" "$STEMS_DIR"

  if [[ $# -eq 0 ]]; then
    check_deps
    maybe_maintain
    interactive_menu
  elif [[ "$1" == "--check" ]]; then
    check_deps
  elif [[ "$1" == "--index" ]]; then
    maybe_maintain
    build_index
  elif [[ "$1" == "--maintain" ]]; then
    run_maintenance
  elif [[ "$1" == "--maintain-if-due" ]]; then
    maybe_maintain --quiet
  elif [[ "$1" == "--album" ]]; then
    # Usage: ./download_and_stem.sh --album "https://..." "Album Name"
    check_deps
    maybe_maintain
    [[ -z "${2:-}" ]] && { err "Usage: $0 --album <url> <name>"; exit 1; }
    [[ -z "${3:-}" ]] && { err "Usage: $0 --album <url> <name>"; exit 1; }
    process_album "$2" "$3"
  elif [[ "$1" == "--single" ]]; then
    # Usage: ./download_and_stem.sh --single "https://..." "Album Name"
    check_deps
    maybe_maintain
    [[ -z "${2:-}" ]] && { err "Usage: $0 --single <url> <album>"; exit 1; }
    [[ -z "${3:-}" ]] && { err "Usage: $0 --single <url> <album>"; exit 1; }
    process_single "$2" "$3"
  else
    echo "Usage:"
    echo "  $0                          # interactive menu"
    echo "  $0 --check                  # check deps"
    echo "  $0 --album  <url> <name>    # download playlist"
    echo "  $0 --single <url> <name>    # download single video"
    echo "  $0 --index                  # rebuild library.json"
    echo "  $0 --maintain               # force toolchain maintenance now"
    echo "  $0 --maintain-if-due        # maintenance only if the 30-day refresh is due"
    exit 0
  fi
}

main "$@"
