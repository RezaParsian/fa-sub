#!/usr/bin/env bash
# Persian subtitles with TinyASR (on-device, ~30 MB model) + Silero VAD + chunked resume + Persian SRT cleanup
# Usage: ./fa-sub.sh [options] video.mp4 [video2.mp4 ...]   ->   <video>.srt next to each input
set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults & CLI parsing
# ---------------------------------------------------------------------------
MODEL_PRESET=""
MODEL_FROM_CLI=0
SELECT_MODEL=0
LANG_CODE="fa"
MAX_LEN=42
MAX_LINES=1
THREADS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
BEAM_SIZE=4
CHUNK_SEC=180
PROMPT=""
OUT_SRT=""
WRITE_TXT=0
WRITE_VTT=0
GLOSSARY_OVERRIDE=""
NO_GLOSSARY=0
USE_BIAS=1
USE_FILTER=0
RTL_MARK=0
FRESH=0
KEEP_CACHE=0
VIDEOS=()

usage() {
  cat <<'EOF'
Usage: ./fa-sub.sh [options] <video-or-audio-file> [more-files...]
       ./fa-sub.sh --select-model            (pick/download a model and exit)

On the very first run an interactive menu lists the available TinyASR models;
your choice is remembered for later runs.

Options:
  -m, --model <name|path>  Use this model for this run only:
                             en-fa  (~29 MB, Persian + English, recommended)
                             fa     (~34 MB, Persian only)
                           or path to a local .tzf model file
      --select-model       Show the model menu again and save a new default
                           (alias: --models)
  -l, --lang <code>        Spoken language code (default: fa; the en-fa model
                           also accepts en)
  -o, --output <file.srt>  Output SRT path (single-file mode only; default: <input>.srt)
      --txt                Also write a plain-text transcript (<output>.txt)
      --vtt                Also write a WebVTT subtitle file (<output>.vtt)
  -t, --threads <N>        CPU threads (default: auto-detected)
  -bs, --beam-size <N>     Beam width (default: 4; 1 = greedy, fastest)
      --max-len <N>        Max characters per subtitle line (default: 42)
      --max-lines <1|2>    Max lines per subtitle cue (default: 1, ideal for reels)
      --chunk-sec <N>      Target chunk length in seconds for resume
                           (default: 180; set 0 to disable chunking)
      --prompt "<text>"    Domain words/names to bias recognition toward
                           (e.g. "میوز، هوش مصنوعی")
      --glossary <file>    Custom glossary file (default: ./glossary.txt)
      --no-glossary        Disable glossary replacements and glossary biasing
      --no-bias            Don't bias recognition toward glossary terms
      --rtl                Prepend Unicode RLM (\u200F) to Persian lines
      --filter             Enable ffmpeg highpass/lowpass filter for noisy recordings
      --fresh              Ignore saved progress cache and start over
      --keep-cache         Keep intermediate cache files after completion
  -h, --help               Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -m|--model)       MODEL_PRESET="${2:?Missing value for $1}"; MODEL_FROM_CLI=1; shift 2 ;;
    --select-model|--models) SELECT_MODEL=1; shift ;;
    -l|--lang)        LANG_CODE="${2:?Missing value for $1}"; shift 2 ;;
    -o|--output)      OUT_SRT="${2:?Missing value for $1}"; shift 2 ;;
    --txt)            WRITE_TXT=1; shift ;;
    --vtt)            WRITE_VTT=1; shift ;;
    -t|--threads)     THREADS="${2:?Missing value for $1}"; shift 2 ;;
    -bs|--beam-size)  BEAM_SIZE="${2:?Missing value for $1}"; shift 2 ;;
    --max-len)        MAX_LEN="${2:?Missing value for $1}"; shift 2 ;;
    --max-lines)      MAX_LINES="${2:?Missing value for $1}"; shift 2 ;;
    --chunk-sec)      CHUNK_SEC="${2:?Missing value for $1}"; shift 2 ;;
    --prompt)         PROMPT="${2:?Missing value for $1}"; shift 2 ;;
    --glossary)       GLOSSARY_OVERRIDE="${2:?Missing value for $1}"; shift 2 ;;
    --no-glossary)    NO_GLOSSARY=1; USE_BIAS=0; shift ;;
    --no-bias)        USE_BIAS=0; shift ;;
    --rtl)            RTL_MARK=1; shift ;;
    --no-vad)         echo "Note: --no-vad is ignored (TinyASR always uses its built-in Silero VAD)." >&2; shift ;;
    --filter)         USE_FILTER=1; shift ;;
    --no-filter)      USE_FILTER=0; shift ;;
    --fresh)          FRESH=1; shift ;;
    --keep-cache)     KEEP_CACHE=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    --)               shift; while [ $# -gt 0 ]; do VIDEOS+=("$1"); shift; done; break ;;
    -*)               echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)                VIDEOS+=("$1"); shift ;;
  esac
done

if [ "${#VIDEOS[@]}" -eq 0 ] && [ "$SELECT_MODEL" -eq 0 ]; then
  usage >&2
  exit 1
fi
if [ "${#VIDEOS[@]}" -gt 1 ] && [ -n "$OUT_SRT" ]; then
  echo "Error: -o/--output can only be used with a single input file." >&2
  exit 1
fi
if [ "${#VIDEOS[@]}" -gt 0 ]; then
  for v in "${VIDEOS[@]}"; do
    [ -f "$v" ] || { echo "File not found: $v" >&2; exit 1; }
  done
  REQUIRED_TOOLS=(curl gzip ffmpeg ffprobe)
else
  REQUIRED_TOOLS=(curl gzip)
fi

for cmd in "${REQUIRED_TOOLS[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing required tool: $cmd — install it first." >&2; exit 1; }
done

PYTHON_BIN=""
if command -v python3 >/dev/null 2>&1; then
  PYTHON_BIN="python3"
elif command -v python >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi
if [ "${#VIDEOS[@]}" -gt 0 ] && [ -z "$PYTHON_BIN" ]; then
  echo "Missing required tool: python3 — install it first." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Paths & model resolution
# ---------------------------------------------------------------------------
ROOT="$(cd "$(dirname "$0")" && pwd)"
HELPER="$ROOT/fa_sub_helper.py"
if [ -n "$GLOSSARY_OVERRIDE" ]; then
  [ -f "$GLOSSARY_OVERRIDE" ] || { echo "Glossary file not found: $GLOSSARY_OVERRIDE" >&2; exit 1; }
  GLOSSARY="$(cd "$(dirname "$GLOSSARY_OVERRIDE")" && pwd)/$(basename "$GLOSSARY_OVERRIDE")"
else
  GLOSSARY="$ROOT/glossary.txt"
fi
TDIR="$ROOT/tinyasr"                 # sparse TinyASR source (src/ + include/ only)
ENGINE_DIR="$ROOT/engine"            # our small Rust CLI on top of the TinyASR crate
BIN="$ENGINE_DIR/target/release/fa-transcribe"
MODELS_DIR="$ROOT/models"

# Pinned TinyASR revision (library + model files must match); bump deliberately.
TINYASR_REPO="https://github.com/dkaraush/tinyasr"
TINYASR_REV="8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0"
RAW_BASE="https://raw.githubusercontent.com/dkaraush/tinyasr/$TINYASR_REV/models"
RELEASE_REPO="${FA_SUB_RELEASE_REPO:-RezaParsian/whisper-fa-kit}"

MODEL_URL=""
MODEL_MIN_BYTES=10000000
DEFAULT_PRESET="en-fa"

file_size() {
  stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null || echo 0
}

# Model catalog: preset|file|size label|min bytes (uncompressed)|notes  (order = menu order)
MODEL_KEYS=(en-fa fa)
model_info() {
  case "$1" in
    en-fa|fa-en|mixed)
      echo "en-fa|en-fa.tzf|~29 MB|25000000|Persian + English words (recommended)" ;;
    fa|persian)
      echo "fa|fa.tzf|~34 MB|30000000|Persian only" ;;
    *) return 1 ;;
  esac
}

# Remembered model choice (per user, outside the repo)
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/fa-sub"
MODEL_CHOICE_FILE="$CONFIG_DIR/tinyasr-model"
SAVED_PRESET=""
if [ -f "$MODEL_CHOICE_FILE" ]; then
  SAVED_PRESET="$(head -n 1 "$MODEL_CHOICE_FILE" | tr -d '[:space:]')"
  model_info "$SAVED_PRESET" >/dev/null || SAVED_PRESET=""
fi

is_interactive() {
  [ -t 0 ] && [ -t 2 ]
}

CHOSEN_PRESET=""
choose_model_interactive() {
  local current="${SAVED_PRESET:-$DEFAULT_PRESET}" i=0 default_num=1 key preset file size minb desc status mark ans
  {
    echo ""
    echo "Select the TinyASR model to use (downloaded once, then reused):"
    echo ""
    printf '  %-3s %-9s %-9s %-12s %s\n' "#" "Preset" "Size" "Status" "Notes"
    for key in "${MODEL_KEYS[@]}"; do
      i=$(( i + 1 ))
      IFS='|' read -r preset file size minb desc <<<"$(model_info "$key")"
      if [ -f "$MODELS_DIR/$file" ] && [ "$(file_size "$MODELS_DIR/$file")" -ge "$minb" ]; then
        status="downloaded"
      else
        status="-"
      fi
      mark=" "
      if [ "$preset" = "$current" ]; then mark="*"; default_num=$i; fi
      printf '%s %-3s %-9s %-9s %-12s %s\n' "$mark" "$i)" "$preset" "$size" "$status" "$desc"
    done
    echo ""
    echo "  Tip: run with --select-model to change this later, or -m <preset> for a single run."
  } >&2
  while :; do
    printf '  Your choice [1-%d] (Enter = %d): ' "${#MODEL_KEYS[@]}" "$default_num" >&2
    IFS= read -r ans || ans=""
    ans="$(printf '%s' "$ans" | tr -d '[:space:]')"
    [ -n "$ans" ] || ans="$default_num"
    if [[ "$ans" =~ ^[0-9]+$ ]] && [ "$ans" -ge 1 ] && [ "$ans" -le "${#MODEL_KEYS[@]}" ]; then
      CHOSEN_PRESET="${MODEL_KEYS[$(( ans - 1 ))]}"
      break
    elif model_info "$ans" >/dev/null; then
      CHOSEN_PRESET="$(model_info "$ans" | cut -d'|' -f1)"
      break
    fi
    echo "  Invalid choice: $ans" >&2
  done
  mkdir -p "$CONFIG_DIR"
  printf '%s\n' "$CHOSEN_PRESET" > "$MODEL_CHOICE_FILE"
  echo "  Saved default model: $CHOSEN_PRESET ($MODEL_CHOICE_FILE)" >&2
  echo "" >&2
}

# Priority: --select-model > -m > $FA_SUB_MODEL > saved choice > first-run menu > en-fa
if [ "$SELECT_MODEL" -eq 1 ]; then
  if ! is_interactive; then
    echo "--select-model needs an interactive terminal (or use -m <preset>)." >&2
    exit 1
  fi
  choose_model_interactive
  MODEL_PRESET="$CHOSEN_PRESET"
elif [ "$MODEL_FROM_CLI" -eq 1 ]; then
  :
elif [ -n "${FA_SUB_MODEL:-}" ]; then
  MODEL_PRESET="$FA_SUB_MODEL"
elif [ -n "$SAVED_PRESET" ]; then
  MODEL_PRESET="$SAVED_PRESET"
elif is_interactive; then
  choose_model_interactive
  MODEL_PRESET="$CHOSEN_PRESET"
else
  MODEL_PRESET="$DEFAULT_PRESET"
fi

if INFO="$(model_info "$MODEL_PRESET")"; then
  IFS='|' read -r _preset MODEL_FILE MODEL_SIZE MODEL_MIN_BYTES _desc <<<"$INFO"
  MODEL="$MODELS_DIR/$MODEL_FILE"
  MODEL_URL="$RAW_BASE/$MODEL_FILE.gz"
  MODEL_LABEL="${MODEL_FILE%.tzf} ($MODEL_SIZE)"
elif [ -f "$MODEL_PRESET" ]; then
  MODEL="$(cd "$(dirname "$MODEL_PRESET")" && pwd)/$(basename "$MODEL_PRESET")"
  MODEL_LABEL="$(basename "$MODEL_PRESET")"
  MODEL_MIN_BYTES=1000000
else
  echo "Unknown model preset or missing file: $MODEL_PRESET" >&2
  echo "Valid presets: ${MODEL_KEYS[*]} (or path to a .tzf file)" >&2
  exit 1
fi

# Atomic, resumable download of a .gz, verified and unpacked, so interrupted downloads never corrupt the cache
download_gz_atomic() {
  local url="$1" dest="$2" min_bytes="$3" label="$4"
  if [ -f "$dest" ]; then
    local sz
    sz="$(file_size "$dest")"
    if [ "$sz" -ge "$min_bytes" ]; then
      return 0
    fi
    echo "Existing $label looks incomplete ($sz bytes); re-downloading..." >&2
    rm -f "$dest"
  fi
  mkdir -p "$(dirname "$dest")"
  echo "Downloading $label (one time, resumable)..."
  curl -L --fail --retry 3 --retry-delay 2 -C - --progress-bar -o "$dest.gz.part" "$url"
  if ! gzip -t "$dest.gz.part" 2>/dev/null; then
    rm -f "$dest.gz.part"
    echo "Download of $label is corrupt; please run again." >&2
    exit 1
  fi
  gzip -dc "$dest.gz.part" > "$dest.tmp"
  local unpacked
  unpacked="$(file_size "$dest.tmp")"
  if [ "$unpacked" -lt "$min_bytes" ]; then
    rm -f "$dest.tmp" "$dest.gz.part"
    echo "Download of $label incomplete ($unpacked bytes < $min_bytes expected)." >&2
    exit 1
  fi
  mv -f "$dest.tmp" "$dest"
  rm -f "$dest.gz.part"
}

# ---------------------------------------------------------------------------
# Ensure models and the engine binary exist (prebuilt release or local build)
# ---------------------------------------------------------------------------
if [ -n "$MODEL_URL" ]; then
  download_gz_atomic "$MODEL_URL" "$MODEL" "$MODEL_MIN_BYTES" "TinyASR model $MODEL_LABEL"
fi

if [ "${#VIDEOS[@]}" -eq 0 ]; then
  echo "Model ready: $MODEL_LABEL -> $MODEL"
  exit 0
fi

VAD_MODEL="$MODELS_DIR/silero_vad.onnx"
download_gz_atomic "$RAW_BASE/silero_vad.onnx.gz" "$VAD_MODEL" 1500000 "Silero VAD (~2 MB)"

try_download_prebuilt() {
  [ "${FA_SUB_BUILD_LOCAL:-0}" = "1" ] && return 1
  local os arch asset url
  case "$(uname -s)" in
    Linux)  os="linux" ;;
    Darwin) os="macos" ;;
    *)      return 1 ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64)  arch="x86_64" ;;
    arm64|aarch64) arch="aarch64"; [ "$os" = "macos" ] && arch="arm64" ;;
    *)             return 1 ;;
  esac
  asset="fa-transcribe-${os}-${arch}"
  url="https://github.com/${RELEASE_REPO}/releases/latest/download/${asset}"
  mkdir -p "$(dirname "$BIN")"
  echo "Checking for prebuilt TinyASR engine ($asset)..."
  if curl -fsSL --retry 2 --connect-timeout 5 -o "$BIN.tmp" "$url" 2>/dev/null; then
    chmod +x "$BIN.tmp"
    if "$BIN.tmp" --version >/dev/null 2>&1; then
      mv -f "$BIN.tmp" "$BIN"
      touch "$BIN.prebuilt"
      return 0
    fi
  fi
  rm -f "$BIN.tmp"
  return 1
}

# Sparse, blob-less fetch of the pinned revision: only src/ + include/ (the full repo is ~11 GB)
ensure_tinyasr_src() {
  command -v git >/dev/null 2>&1 || { echo "Missing required tool: git — install it first." >&2; exit 1; }
  if [ -f "$TDIR/src/lib.rs" ] && [ "$(git -C "$TDIR" rev-parse HEAD 2>/dev/null || true)" = "$TINYASR_REV" ]; then
    return 0
  fi
  echo "Fetching TinyASR source (sparse, pinned ${TINYASR_REV:0:10})..."
  mkdir -p "$TDIR"
  if [ ! -d "$TDIR/.git" ]; then
    git -C "$TDIR" init -q
    git -C "$TDIR" remote add origin "$TINYASR_REPO"
  fi
  git -C "$TDIR" sparse-checkout set src include
  git -C "$TDIR" fetch -q --depth 1 --filter=blob:none origin "$TINYASR_REV"
  git -C "$TDIR" -c advice.detachedHead=false checkout -q --force FETCH_HEAD
}

# Rebuild when the binary is missing, or (for local builds) older than engine sources / pinned revision
needs_build() {
  [ -x "$BIN" ] || return 0
  [ -f "$BIN.prebuilt" ] && return 1
  [ "$ENGINE_DIR/src/main.rs" -nt "$BIN" ] && return 0
  [ "$ENGINE_DIR/Cargo.toml" -nt "$BIN" ] && return 0
  [ "$(git -C "$TDIR" rev-parse HEAD 2>/dev/null || true)" = "$TINYASR_REV" ] || return 0
  return 1
}

if needs_build; then
  if [ ! -x "$BIN" ] && try_download_prebuilt; then
    echo "Downloaded prebuilt TinyASR engine."
  else
    if ! command -v cargo >/dev/null 2>&1 && [ -x "$HOME/.cargo/bin/cargo" ]; then
      export PATH="$HOME/.cargo/bin:$PATH"
    fi
    if ! command -v cargo >/dev/null 2>&1; then
      echo "No prebuilt binary available and cargo (Rust) is not installed." >&2
      echo "Install Rust once to build locally:" >&2
      echo "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal" >&2
      exit 1
    fi
    ensure_tinyasr_src
    echo "Building TinyASR engine (one time, ~30s)..."
    cargo build --release --quiet --manifest-path "$ENGINE_DIR/Cargo.toml"
    rm -f "$BIN.prebuilt"
    touch "$BIN"
  fi
fi

# ---------------------------------------------------------------------------
# Helpers & per-file transcription pipeline
# ---------------------------------------------------------------------------
fmt_time() {
  awk -v s="$1" 'BEGIN {
    t = int(s + 0.5);
    h = int(t / 3600); m = int((t % 3600) / 60); sec = t % 60;
    if (h > 0) printf "%02d:%02d:%02d", h, m, sec;
    else printf "%02d:%02d", m, sec;
  }'
}

CURRENT_TMP=""
CACHE_DIR=""
on_interrupt() {
  [ -n "$CURRENT_TMP" ] && rm -f "$CURRENT_TMP" "$CURRENT_TMP.json" "$CURRENT_TMP.wav" 2>/dev/null || true
  echo "" >&2
  [ -n "$CACHE_DIR" ] && echo "Interrupted! Completed chunks are saved in: $CACHE_DIR" >&2
  echo "Re-run the exact same command to resume where you left off." >&2
  exit 130
}
trap on_interrupt INT TERM

process_video() {
  local VIDEO="$1"
  local OUT="$2"
  local BASE="${VIDEO%.*}"
  [ -n "$OUT" ] || OUT="$BASE.srt"
  local OUT_BASE="${OUT%.srt}"
  [ "$OUT_BASE" = "$OUT" ] && OUT_BASE="${OUT%.*}"

  local ABS_VIDEO VID_SZ VID_MTIME GLOSS_STAMP KEY_RAW CACHE_KEY CACHE_ROOT
  ABS_VIDEO="$(cd "$(dirname "$VIDEO")" && pwd)/$(basename "$VIDEO")"
  VID_SZ="$(file_size "$ABS_VIDEO")"
  VID_MTIME="$(stat -c%Y "$ABS_VIDEO" 2>/dev/null || stat -f%m "$ABS_VIDEO" 2>/dev/null || echo 0)"
  GLOSS_STAMP="none"
  if [ "$NO_GLOSSARY" -eq 0 ] && [ "$USE_BIAS" -eq 1 ] && [ -f "$GLOSSARY" ]; then
    GLOSS_STAMP="$(file_size "$GLOSSARY"):$(stat -c%Y "$GLOSSARY" 2>/dev/null || stat -f%m "$GLOSSARY" 2>/dev/null || echo 0)"
  fi
  KEY_RAW="tinyasr:${TINYASR_REV}|${ABS_VIDEO}|${VID_SZ}|${VID_MTIME}|$(basename "$MODEL")|${LANG_CODE}|${BEAM_SIZE}|${USE_FILTER}|${CHUNK_SEC}|${PROMPT}|${GLOSS_STAMP}"
  if command -v sha256sum >/dev/null 2>&1; then
    CACHE_KEY="$(printf '%s' "$KEY_RAW" | sha256sum | cut -c1-16)"
  else
    CACHE_KEY="$(printf '%s' "$KEY_RAW" | cksum | awk '{print $1}')"
  fi

  CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/fa-sub"
  CACHE_DIR="$CACHE_ROOT/$CACHE_KEY"
  if [ "$FRESH" -eq 1 ] && [ -d "$CACHE_DIR" ]; then
    rm -rf "$CACHE_DIR"
  fi
  mkdir -p "$CACHE_DIR/chunks"

  # Step 1: Extract clean 16kHz mono WAV (cached for instant resume)
  local WAV="$CACHE_DIR/audio.wav"
  if [ ! -f "$WAV" ]; then
    echo "[1/3] Extracting audio..."
    local FF_AF=()
    if [ "$USE_FILTER" -eq 1 ]; then
      FF_AF=(-af "highpass=f=80,lowpass=f=7600")
    fi
    CURRENT_TMP="$CACHE_DIR/audio.tmp.wav"
    ffmpeg -y -v error -i "$VIDEO" ${FF_AF[@]+"${FF_AF[@]}"} -ar 16000 -ac 1 -c:a pcm_s16le "$CURRENT_TMP"
    mv -f "$CURRENT_TMP" "$WAV"
    CURRENT_TMP=""
  else
    echo "[1/3] Reusing cached audio from previous run."
  fi

  local DURATION
  DURATION="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$WAV" | awk '{printf "%.3f", $1}')"
  echo "      File: $(basename "$VIDEO") ($(fmt_time "$DURATION")) | Model: $MODEL_LABEL | Threads: $THREADS"

  # Common engine arguments
  local ASR_ARGS=(
    asr
    --model "$MODEL"
    --vad "$VAD_MODEL"
    --lang "$LANG_CODE"
    --threads "$THREADS"
    --beam "$BEAM_SIZE"
    --progress
  )
  [ -n "$PROMPT" ] && ASR_ARGS+=(--prompt "$PROMPT")
  if [ "$NO_GLOSSARY" -eq 0 ] && [ "$USE_BIAS" -eq 1 ] && [ -f "$GLOSSARY" ]; then
    local CONTEXT_FILE="$CACHE_DIR/context.txt"
    "$PYTHON_BIN" "$HELPER" glossary-terms --glossary "$GLOSSARY" --out "$CONTEXT_FILE" >/dev/null
    [ -s "$CONTEXT_FILE" ] && ASR_ARGS+=(--context-file "$CONTEXT_FILE")
  fi

  # Step 2: Plan silence-boundary chunks & transcribe with per-chunk resume
  local CHUNKS_JSON="$CACHE_DIR/chunks.json"
  if [ ! -f "$CHUNKS_JSON" ]; then
    if [ "$CHUNK_SEC" -gt 0 ]; then
      local VAD_JSON="$CACHE_DIR/vad.json"
      "$BIN" vad --vad "$VAD_MODEL" --wav "$WAV" > "$VAD_JSON.tmp" || echo "[]" > "$VAD_JSON.tmp"
      mv -f "$VAD_JSON.tmp" "$VAD_JSON"
      local MAX_CHUNK_SEC=$(( CHUNK_SEC + (CHUNK_SEC + 2) / 3 ))
      "$PYTHON_BIN" "$HELPER" plan-chunks \
        --vad-json "$VAD_JSON" \
        --duration "$DURATION" \
        --target-chunk-s "$CHUNK_SEC" \
        --max-chunk-s "$MAX_CHUNK_SEC" \
        --out "$CHUNKS_JSON" >/dev/null
    else
      printf '[{"index": 0, "start": 0.0, "end": %s}]\n' "$DURATION" > "$CHUNKS_JSON"
    fi
  fi

  local CHUNK_LIST_FILE="$CACHE_DIR/chunks.tsv"
  "$PYTHON_BIN" -c '
import json, sys
for ch in json.load(open(sys.argv[1], encoding="utf-8")):
    print(ch["index"], ch["start"], ch["end"], sep="\t")
' "$CHUNKS_JSON" > "$CHUNK_LIST_FILE"

  local TOTAL_CHUNKS START_WALL DONE_NOW
  TOTAL_CHUNKS="$(wc -l < "$CHUNK_LIST_FILE" | tr -d ' ')"
  echo "[2/3] Transcribing in $TOTAL_CHUNKS chunk(s) with TinyASR (lang: $LANG_CODE, beam: $BEAM_SIZE)..."

  START_WALL="$(date +%s)"
  DONE_NOW=0

  local IDX C_START C_END PAD_IDX CHUNK_DONE CHUNK_OUT LABEL_NUM CHUNK_PREFIX IN_WAV A_RC ELAPSED REMAINING AVG ETA
  while IFS=$'\t' read -r IDX C_START C_END; do
    [ -n "$IDX" ] || continue
    PAD_IDX="$(printf '%04d' "$IDX")"
    CHUNK_DONE="$CACHE_DIR/chunks/chunk_${PAD_IDX}.done"
    CHUNK_OUT="$CACHE_DIR/chunks/chunk_${PAD_IDX}.json"
    LABEL_NUM=$(( IDX + 1 ))

    if [ -f "$CHUNK_DONE" ] && [ -f "$CHUNK_OUT" ]; then
      echo "      [$LABEL_NUM/$TOTAL_CHUNKS] $(fmt_time "$C_START") -> $(fmt_time "$C_END") (cached)"
      continue
    fi

    echo "      [$LABEL_NUM/$TOTAL_CHUNKS] $(fmt_time "$C_START") -> $(fmt_time "$C_END") ..."
    CHUNK_PREFIX="$CACHE_DIR/chunks/chunk_${PAD_IDX}.tmp"
    CURRENT_TMP="$CHUNK_PREFIX"

    if [ "$TOTAL_CHUNKS" -eq 1 ]; then
      IN_WAV="$WAV"
    else
      ffmpeg -y -v error -ss "$C_START" -to "$C_END" -i "$WAV" -c copy "$CHUNK_PREFIX.wav"
      IN_WAV="$CHUNK_PREFIX.wav"
    fi

    set +e
    "$BIN" "${ASR_ARGS[@]}" --wav "$IN_WAV" > "$CHUNK_PREFIX.json"
    A_RC=$?
    set -e

    if [ "$A_RC" -ne 0 ]; then
      echo "Error: TinyASR failed on chunk $LABEL_NUM (exit $A_RC)." >&2
      rm -f "$CHUNK_PREFIX.wav" "$CHUNK_PREFIX.json"
      exit 1
    fi

    mv -f "$CHUNK_PREFIX.json" "$CHUNK_OUT"
    rm -f "$CHUNK_PREFIX.wav"
    touch "$CHUNK_DONE"
    CURRENT_TMP=""

    DONE_NOW=$(( DONE_NOW + 1 ))
    ELAPSED=$(( $(date +%s) - START_WALL ))
    REMAINING=$(( TOTAL_CHUNKS - LABEL_NUM ))
    if [ "$REMAINING" -gt 0 ] && [ "$DONE_NOW" -gt 0 ]; then
      AVG=$(( ELAPSED / DONE_NOW ))
      ETA=$(( AVG * REMAINING ))
      echo "      -> done in ${AVG}s/chunk (ETA ~$(fmt_time "$ETA"))"
    fi
  done < "$CHUNK_LIST_FILE"

  # Step 3: Build cues from word timestamps, clean Persian script, wrap & repair timestamps
  echo "[3/3] Building & formatting Persian subtitles..."
  local MERGE_ARGS=(
    merge-and-clean
    --chunks "$CHUNKS_JSON"
    --chunks-dir "$CACHE_DIR/chunks"
    --output "$OUT"
    --max-len "$MAX_LEN"
    --max-lines "$MAX_LINES"
  )
  [ "$RTL_MARK" -eq 1 ] && MERGE_ARGS+=(--rtl)
  [ "$WRITE_VTT" -eq 1 ] && MERGE_ARGS+=(--vtt "${OUT_BASE}.vtt")
  [ "$WRITE_TXT" -eq 1 ] && MERGE_ARGS+=(--txt "${OUT_BASE}.txt")
  if [ "$NO_GLOSSARY" -eq 1 ]; then
    MERGE_ARGS+=(--no-glossary)
  elif [ -f "$GLOSSARY" ]; then
    MERGE_ARGS+=(--glossary "$GLOSSARY")
  fi
  "$PYTHON_BIN" "$HELPER" "${MERGE_ARGS[@]}"

  if [ "$KEEP_CACHE" -eq 0 ]; then
    rm -rf "$CACHE_DIR"
  fi
  echo "Done: $OUT"
}

TOTAL_FILES="${#VIDEOS[@]}"
FILE_NUM=0
for v in "${VIDEOS[@]}"; do
  FILE_NUM=$(( FILE_NUM + 1 ))
  if [ "$TOTAL_FILES" -gt 1 ]; then
    echo ""
    echo "=== [$FILE_NUM/$TOTAL_FILES] $(basename "$v") ==="
  fi
  process_video "$v" "$OUT_SRT"
done
