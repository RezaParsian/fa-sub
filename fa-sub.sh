#!/usr/bin/env bash
# Persian subtitles with whisper.cpp + Silero VAD + chunked resume + Persian SRT cleanup
# Usage: ./fa-sub.sh [options] video.mp4   ->   video.srt next to the video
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
BEAM_SIZE=2
CHUNK_SEC=180
PROMPT=""
OUT_SRT=""
USE_VAD=1
USE_FILTER=0
RTL_MARK=0
FRESH=0
KEEP_CACHE=0
VIDEO=""

usage() {
  cat <<'EOF'
Usage: ./fa-sub.sh [options] <video-or-audio-file>
       ./fa-sub.sh --select-model            (pick/download a model and exit)

On the very first run an interactive menu lists the available models and their
download sizes; your choice is remembered for later runs.

Options:
  -m, --model <name|path>  Use this model for this run only: small (~190MB),
                           medium (~540MB), turbo (~574MB, best for Persian),
                           turbo-q8 (~874MB), large (~1.08GB),
                           or path to a local .bin model file
      --select-model       Show the model menu again and save a new default
                           (alias: --models)
  -l, --lang <code>        Spoken language code (default: fa; use 'auto' to detect)
  -o, --output <file.srt>  Output SRT path (default: <input>.srt next to input)
  -t, --threads <N>        CPU threads (default: auto-detected)
  -bs, --beam-size <N>     Beam size for decoding (default: 2)
      --max-len <N>        Max characters per subtitle line (default: 42)
      --max-lines <1|2>    Max lines per subtitle cue (default: 1, ideal for reels)
      --chunk-sec <N>      Target chunk length in seconds for resume/anti-drift
                           (default: 180; set 0 to disable chunking)
      --prompt "<text>"    Optional hint with domain words/names (e.g. "میوز، هوش مصنوعی")
      --rtl                Prepend Unicode RLM (\u200F) to Persian lines
      --no-vad             Disable Silero Voice Activity Detection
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
    -t|--threads)     THREADS="${2:?Missing value for $1}"; shift 2 ;;
    -bs|--beam-size)  BEAM_SIZE="${2:?Missing value for $1}"; shift 2 ;;
    --max-len)        MAX_LEN="${2:?Missing value for $1}"; shift 2 ;;
    --max-lines)      MAX_LINES="${2:?Missing value for $1}"; shift 2 ;;
    --chunk-sec)      CHUNK_SEC="${2:?Missing value for $1}"; shift 2 ;;
    --prompt)         PROMPT="${2:?Missing value for $1}"; shift 2 ;;
    --rtl)            RTL_MARK=1; shift ;;
    --no-vad)         USE_VAD=0; shift ;;
    --filter)         USE_FILTER=1; shift ;;
    --no-filter)      USE_FILTER=0; shift ;;
    --fresh)          FRESH=1; shift ;;
    --keep-cache)     KEEP_CACHE=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    --)               shift; [ $# -gt 0 ] && VIDEO="$1"; break ;;
    -*)               echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)
      if [ -z "$VIDEO" ]; then
        VIDEO="$1"
      else
        echo "Unexpected extra argument: $1" >&2; usage >&2; exit 1
      fi
      shift ;;
  esac
done

if [ -z "$VIDEO" ] && [ "$SELECT_MODEL" -eq 0 ]; then
  usage >&2
  exit 1
fi
if [ -n "$VIDEO" ]; then
  [ -f "$VIDEO" ] || { echo "File not found: $VIDEO" >&2; exit 1; }
  REQUIRED_TOOLS=(git cmake ffmpeg ffprobe curl)
else
  REQUIRED_TOOLS=(git curl)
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

# ---------------------------------------------------------------------------
# Paths & model resolution
# ---------------------------------------------------------------------------
ROOT="$(cd "$(dirname "$0")" && pwd)"
WDIR="${WHISPER_DIR:-$ROOT/whisper.cpp}"
HELPER="$ROOT/fa_sub_helper.py"
BIN="$WDIR/build/bin/whisper-cli"
VAD_BIN="$WDIR/build/bin/whisper-vad-speech-segments"

HF_BASE="https://huggingface.co/ggerganov/whisper.cpp/resolve/main"
MODEL_URL=""
MODEL_MIN_BYTES=10000000
DEFAULT_PRESET="turbo"

file_size() {
  stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null || echo 0
}

# Model catalog: preset|file|size label|min bytes|notes  (order = menu order)
MODEL_KEYS=(small medium turbo turbo-q8 large)
model_info() {
  case "$1" in
    small|small-q5_1)
      echo "small|ggml-small-q5_1.bin|~190 MB|150000000|Fastest, lowest Persian accuracy" ;;
    medium|medium-q5_0)
      echo "medium|ggml-medium-q5_0.bin|~540 MB|480000000|Good accuracy, slower than turbo" ;;
    turbo|large-v3-turbo|large-v3-turbo-q5_0)
      echo "turbo|ggml-large-v3-turbo-q5_0.bin|~574 MB|500000000|Best speed/accuracy balance (recommended)" ;;
    turbo-q8|large-v3-turbo-q8_0)
      echo "turbo-q8|ggml-large-v3-turbo-q8_0.bin|~874 MB|800000000|Slightly more accurate turbo, more RAM" ;;
    large|large-v3|large-v3-q5_0)
      echo "large|ggml-large-v3-q5_0.bin|~1.08 GB|950000000|Highest accuracy, slowest on CPU" ;;
    *) return 1 ;;
  esac
}

# Remembered model choice (per user, outside the repo)
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/fa-sub"
MODEL_CHOICE_FILE="$CONFIG_DIR/model"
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
    echo "Select the Whisper model to use (downloaded once, then reused):"
    echo ""
    printf '  %-3s %-9s %-9s %-12s %s\n' "#" "Preset" "Size" "Status" "Notes"
    for key in "${MODEL_KEYS[@]}"; do
      i=$(( i + 1 ))
      IFS='|' read -r preset file size minb desc <<<"$(model_info "$key")"
      if [ -f "$WDIR/models/$file" ] && [ "$(file_size "$WDIR/models/$file")" -ge "$minb" ]; then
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

# Priority: --select-model > -m > $WHISPER_MODEL > saved choice > first-run menu > turbo
if [ "$SELECT_MODEL" -eq 1 ]; then
  if ! is_interactive; then
    echo "--select-model needs an interactive terminal (or use -m <preset>)." >&2
    exit 1
  fi
  choose_model_interactive
  MODEL_PRESET="$CHOSEN_PRESET"
elif [ "$MODEL_FROM_CLI" -eq 1 ]; then
  :
elif [ -n "${WHISPER_MODEL:-}" ]; then
  MODEL_PRESET="$WHISPER_MODEL"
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
  MODEL="$WDIR/models/$MODEL_FILE"
  MODEL_URL="$HF_BASE/$MODEL_FILE"
  MODEL_LABEL="${MODEL_FILE#ggml-}"
  MODEL_LABEL="${MODEL_LABEL%.bin} ($MODEL_SIZE)"
elif [ -f "$MODEL_PRESET" ]; then
  MODEL="$MODEL_PRESET"
  MODEL_LABEL="$(basename "$MODEL_PRESET")"
  MODEL_MIN_BYTES=1000000
else
  echo "Unknown model preset or missing file: $MODEL_PRESET" >&2
  echo "Valid presets: ${MODEL_KEYS[*]} (or path to a .bin file)" >&2
  exit 1
fi

# Atomic, resumable download with size check so interrupted downloads never corrupt the cache

download_atomic() {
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
  curl -L --fail --retry 3 --retry-delay 2 -C - --progress-bar -o "$dest.part" "$url"
  local part_sz
  part_sz="$(file_size "$dest.part")"
  if [ "$part_sz" -lt "$min_bytes" ]; then
    echo "Download failed or incomplete ($part_sz bytes < $min_bytes expected)." >&2
    exit 1
  fi
  mv -f "$dest.part" "$dest"
}

# ---------------------------------------------------------------------------
# Ensure whisper.cpp, models, and binaries exist
# ---------------------------------------------------------------------------
if [ ! -d "$WDIR" ]; then
  echo "Cloning whisper.cpp..."
  git clone --depth 1 https://github.com/ggml-org/whisper.cpp.git "$WDIR"
fi

if [ -n "$MODEL_URL" ]; then
  download_atomic "$MODEL_URL" "$MODEL" "$MODEL_MIN_BYTES" "$MODEL_LABEL"
fi

if [ -z "$VIDEO" ]; then
  echo "Model ready: $MODEL_LABEL -> $MODEL"
  exit 0
fi

VAD_MODEL=""
if [ "$USE_VAD" -eq 1 ]; then
  if [ -f "$WDIR/models/ggml-silero-v6.2.0.bin" ] && [ "$(file_size "$WDIR/models/ggml-silero-v6.2.0.bin")" -ge 500000 ]; then
    VAD_MODEL="$WDIR/models/ggml-silero-v6.2.0.bin"
  elif [ -f "$WDIR/models/for-tests-silero-v6.2.0-ggml.bin" ] && [ "$(file_size "$WDIR/models/for-tests-silero-v6.2.0-ggml.bin")" -ge 500000 ]; then
    VAD_MODEL="$WDIR/models/for-tests-silero-v6.2.0-ggml.bin"
  else
    VAD_MODEL="$WDIR/models/ggml-silero-v6.2.0.bin"
    download_atomic \
      "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin" \
      "$VAD_MODEL" 500000 "Silero VAD v6.2.0 (~0.9 MB)"
  fi
fi

if [ ! -x "$BIN" ] || { [ "$USE_VAD" -eq 1 ] && [ ! -x "$VAD_BIN" ]; }; then
  echo "Building whisper-cli..."
  cmake -S "$WDIR" -B "$WDIR/build" -DCMAKE_BUILD_TYPE=Release
  cmake --build "$WDIR/build" --target whisper-cli whisper-vad-speech-segments -j "$THREADS" --config Release
fi

# ---------------------------------------------------------------------------
# Output path & deterministic resume cache
# ---------------------------------------------------------------------------
BASE="${VIDEO%.*}"
[ -n "$OUT_SRT" ] || OUT_SRT="$BASE.srt"

ABS_VIDEO="$(cd "$(dirname "$VIDEO")" && pwd)/$(basename "$VIDEO")"
VID_SZ="$(file_size "$ABS_VIDEO")"
VID_MTIME="$(stat -c%Y "$ABS_VIDEO" 2>/dev/null || stat -f%m "$ABS_VIDEO" 2>/dev/null || echo 0)"
KEY_RAW="${ABS_VIDEO}|${VID_SZ}|${VID_MTIME}|$(basename "$MODEL")|${LANG_CODE}|${BEAM_SIZE}|${USE_VAD}|${USE_FILTER}|${CHUNK_SEC}|${PROMPT}"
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

CURRENT_TMP=""
on_interrupt() {
  [ -n "$CURRENT_TMP" ] && rm -f "$CURRENT_TMP" "$CURRENT_TMP.srt" "$CURRENT_TMP.wav" 2>/dev/null || true
  echo "" >&2
  echo "Interrupted! Completed chunks are saved in: $CACHE_DIR" >&2
  echo "Re-run the exact same command to resume where you left off." >&2
  exit 130
}
trap on_interrupt INT TERM

# ---------------------------------------------------------------------------
# Step 1: Extract clean 16kHz mono WAV (cached for instant resume)
# ---------------------------------------------------------------------------
WAV="$CACHE_DIR/audio.wav"
if [ ! -f "$WAV" ]; then
  echo "[1/3] Extracting audio..."
  FF_AF=()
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

DURATION="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$WAV" | awk '{printf "%.3f", $1}')"
fmt_time() {
  awk -v s="$1" 'BEGIN {
    t = int(s + 0.5);
    h = int(t / 3600); m = int((t % 3600) / 60); sec = t % 60;
    if (h > 0) printf "%02d:%02d:%02d", h, m, sec;
    else printf "%02d:%02d", m, sec;
  }'
}

echo "      File: $(basename "$VIDEO") ($(fmt_time "$DURATION")) | Model: $MODEL_LABEL | Threads: $THREADS"

# Common whisper-cli arguments
WHISPER_ARGS=(
  -m "$MODEL"
  -l "$LANG_CODE"
  -t "$THREADS"
  -bs "$BEAM_SIZE"
  -bo "$BEAM_SIZE"
  --temperature 0.0
  --temperature-inc 0.2
  --entropy-thold 2.0
  --logprob-thold -1.2
  --no-speech-thold 0.6
  --suppress-nst
)
if [ -n "$PROMPT" ]; then
  WHISPER_ARGS+=(--prompt "$PROMPT" --carry-initial-prompt --max-context 64)
else
  WHISPER_ARGS+=(--max-context 0)
fi
if [ "$USE_VAD" -eq 1 ] && [ -n "$VAD_MODEL" ]; then
  WHISPER_ARGS+=(
    --vad -vm "$VAD_MODEL"
    -vt 0.45 -vspd 250 -vsd 300 -vmsd 15 -vp 100
  )
fi

# ---------------------------------------------------------------------------
# Step 2: Plan silence-boundary chunks & transcribe with per-chunk resume
# ---------------------------------------------------------------------------
CHUNKS_JSON="$CACHE_DIR/chunks.json"
USE_CHUNKING=0
if [ -n "$PYTHON_BIN" ] && [ -f "$HELPER" ] && [ "$CHUNK_SEC" -gt 0 ]; then
  USE_CHUNKING=1
fi

if [ "$USE_CHUNKING" -eq 1 ]; then
  if [ ! -f "$CHUNKS_JSON" ]; then
    VAD_LOG="$CACHE_DIR/vad.log"
    if [ "$USE_VAD" -eq 1 ] && [ -x "$VAD_BIN" ] && [ -n "$VAD_MODEL" ]; then
      "$VAD_BIN" -vm "$VAD_MODEL" -vt 0.45 -vspd 250 -vsd 300 -f "$WAV" > "$VAD_LOG" 2>&1 || true
    else
      : > "$VAD_LOG"
    fi
    MAX_CHUNK_SEC=$(( CHUNK_SEC + (CHUNK_SEC + 2) / 3 ))
    "$PYTHON_BIN" "$HELPER" plan-chunks \
      --vad-output "$VAD_LOG" \
      --duration "$DURATION" \
      --target-chunk-s "$CHUNK_SEC" \
      --max-chunk-s "$MAX_CHUNK_SEC" \
      --out "$CHUNKS_JSON" >/dev/null
  fi

  CHUNK_LIST_FILE="$CACHE_DIR/chunks.tsv"
  "$PYTHON_BIN" -c '
import json, sys
for ch in json.load(open(sys.argv[1], encoding="utf-8")):
    print(ch["index"], ch["start"], ch["end"], sep="\t")
' "$CHUNKS_JSON" > "$CHUNK_LIST_FILE"

  TOTAL_CHUNKS="$(wc -l < "$CHUNK_LIST_FILE" | tr -d ' ')"
  echo "[2/3] Transcribing in $TOTAL_CHUNKS chunk(s) (Silero VAD: $([ "$USE_VAD" -eq 1 ] && echo on || echo off))..."

  START_WALL="$(date +%s)"
  DONE_NOW=0

  while IFS=$'\t' read -r IDX C_START C_END; do
    [ -n "$IDX" ] || continue
    PAD_IDX="$(printf '%04d' "$IDX")"
    CHUNK_DONE="$CACHE_DIR/chunks/chunk_${PAD_IDX}.done"
    CHUNK_SRT="$CACHE_DIR/chunks/chunk_${PAD_IDX}.srt"
    LABEL_NUM=$(( IDX + 1 ))

    if [ -f "$CHUNK_DONE" ] && [ -f "$CHUNK_SRT" ]; then
      echo "      [$LABEL_NUM/$TOTAL_CHUNKS] $(fmt_time "$C_START") -> $(fmt_time "$C_END") (cached)"
      continue
    fi

    echo "      [$LABEL_NUM/$TOTAL_CHUNKS] $(fmt_time "$C_START") -> $(fmt_time "$C_END") ..."
    CHUNK_WAV="$CACHE_DIR/chunks/chunk_${PAD_IDX}.tmp.wav"
    CHUNK_OUT_PREFIX="$CACHE_DIR/chunks/chunk_${PAD_IDX}.tmp"
    CURRENT_TMP="$CHUNK_OUT_PREFIX"

    if [ "$TOTAL_CHUNKS" -eq 1 ]; then
      IN_WAV="$WAV"
    else
      ffmpeg -y -v error -ss "$C_START" -to "$C_END" -i "$WAV" -c copy "$CHUNK_WAV"
      IN_WAV="$CHUNK_WAV"
    fi

    set +e
    "$BIN" "${WHISPER_ARGS[@]}" -f "$IN_WAV" -osrt -of "$CHUNK_OUT_PREFIX" 2>"$CACHE_DIR/chunks/chunk_${PAD_IDX}.log" \
      | sed 's/^/        /'
    W_RC=${PIPESTATUS[0]}
    set -e

    if [ "$W_RC" -ne 0 ] || [ ! -f "${CHUNK_OUT_PREFIX}.srt" ]; then
      echo "Error: whisper-cli failed on chunk $LABEL_NUM (exit $W_RC). Log:" >&2
      tail -n 25 "$CACHE_DIR/chunks/chunk_${PAD_IDX}.log" >&2
      rm -f "$CHUNK_WAV" "${CHUNK_OUT_PREFIX}.srt"
      exit 1
    fi

    mv -f "${CHUNK_OUT_PREFIX}.srt" "$CHUNK_SRT"
    rm -f "$CHUNK_WAV"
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

  # ---------------------------------------------------------------------------
  # Step 3: Merge, clean Persian script, wrap on word boundaries & repair timestamps
  # ---------------------------------------------------------------------------
  echo "[3/3] Merging & formatting Persian subtitles..."
  MERGE_ARGS=(
    merge-and-clean
    --chunks "$CHUNKS_JSON"
    --chunks-dir "$CACHE_DIR/chunks"
    --output "$OUT_SRT"
    --max-len "$MAX_LEN"
    --max-lines "$MAX_LINES"
  )
  [ "$RTL_MARK" -eq 1 ] && MERGE_ARGS+=(--rtl)
  "$PYTHON_BIN" "$HELPER" "${MERGE_ARGS[@]}"
else
  # Fallback when python3 is unavailable or chunking disabled
  echo "[2/3] Transcribing (single pass)..."
  TMP_PREFIX="$CACHE_DIR/full.tmp"
  CURRENT_TMP="$TMP_PREFIX"
  if [ -n "$PYTHON_BIN" ] && [ -f "$HELPER" ]; then
    "$BIN" "${WHISPER_ARGS[@]}" -f "$WAV" -pp -osrt -of "$TMP_PREFIX"
    echo "[3/3] Formatting Persian subtitles..."
    MERGE_ARGS=(
      merge-and-clean
      --input "${TMP_PREFIX}.srt"
      --output "$OUT_SRT"
      --max-len "$MAX_LEN"
      --max-lines "$MAX_LINES"
    )
    [ "$RTL_MARK" -eq 1 ] && MERGE_ARGS+=(--rtl)
    "$PYTHON_BIN" "$HELPER" "${MERGE_ARGS[@]}"
  else
    "$BIN" "${WHISPER_ARGS[@]}" -f "$WAV" --max-len "$MAX_LEN" --split-on-word -pp -osrt -of "$TMP_PREFIX"
    mv -f "${TMP_PREFIX}.srt" "$OUT_SRT"
  fi
  CURRENT_TMP=""
fi

if [ "$KEEP_CACHE" -eq 0 ]; then
  rm -rf "$CACHE_DIR"
fi

echo "Done: $OUT_SRT"
