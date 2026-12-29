//! fa-sub: Standalone local multilingual subtitle (SRT/VTT/TXT) generator
//! powered by TinyASR + TinyLID (auto language detection) + Silero VAD.
//! Auto-downloads models and FFmpeg on first run.

mod download;
mod persian;
mod wav;

use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
use std::env;
use std::fs;
use std::hash::{Hash, Hasher};
use std::io::{self, IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::process::{exit, Command};
use std::time::{Instant, UNIX_EPOCH};

use tinyasr::{lid, Models, Transcription, Vad, VadState};

use crate::download::{download_gz_atomic, ensure_ffmpeg, file_size};
use crate::persian::{
    glossary_targets, load_glossary, merge_and_clean, plan_chunks, words_to_cues, write_srt,
    write_txt, write_vtt, Chunk, Cue, TimedWord,
};
use crate::wav::{Wav, SAMPLE_RATE};

const TINYASR_REV: &str = "8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0";
const RAW_BASE: &str =
    "https://raw.githubusercontent.com/dkaraush/tinyasr/8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0/models";
const VAD_CHUNK: usize = 512;

#[allow(dead_code)]
struct ModelPreset {
    name: &'static str,
    aliases: &'static [&'static str],
    file: &'static str,
    size_label: &'static str,
    min_bytes: u64,
    langs: &'static [&'static str],
    notes: &'static str,
}

const MODELS: &[ModelPreset] = &[
    ModelPreset {
        name: "en-fa",
        aliases: &["en-fa", "fa-en", "mixed"],
        file: "en-fa.tzf",
        size_label: "~29 MB",
        min_bytes: 25_000_000,
        langs: &["fa", "en"],
        notes: "Persian + English (auto-switches between fa & en)",
    },
    ModelPreset {
        name: "fa",
        aliases: &["fa", "persian"],
        file: "fa.tzf",
        size_label: "~34 MB",
        min_bytes: 30_000_000,
        langs: &["fa"],
        notes: "Persian only",
    },
    ModelPreset {
        name: "en-es-it-pt",
        aliases: &["en-es-it-pt", "en", "es", "it", "pt"],
        file: "en-es-it-pt.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["en", "es", "it", "pt"],
        notes: "English, Spanish, Italian, Portuguese",
    },
    ModelPreset {
        name: "ar",
        aliases: &["ar", "arabic"],
        file: "ar.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["ar"],
        notes: "Arabic",
    },
    ModelPreset {
        name: "tr-az",
        aliases: &["tr-az", "tr", "az", "turkish"],
        file: "tr-az.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["tr", "az"],
        notes: "Turkish, Azerbaijani",
    },
    ModelPreset {
        name: "ku",
        aliases: &["ku", "kurdish", "ku-sorani", "ku-kurmanji"],
        file: "ku.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["ku-Sorani", "ku-Kurmanji"],
        notes: "Kurdish (Sorani & Kurmanji)",
    },
    ModelPreset {
        name: "fr-de",
        aliases: &["fr-de", "fr", "de", "french", "german"],
        file: "fr-de.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["fr", "de"],
        notes: "French, German",
    },
    ModelPreset {
        name: "en-ru-uk",
        aliases: &["en-ru-uk", "ru", "uk", "russian"],
        file: "en-ru-uk.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["en", "ru", "uk"],
        notes: "English, Russian, Ukrainian",
    },
    ModelPreset {
        name: "hi-mr-ur",
        aliases: &["hi-mr-ur", "hi", "mr", "ur"],
        file: "hi-mr-ur.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["hi", "mr", "ur"],
        notes: "Hindi, Marathi, Urdu",
    },
    ModelPreset {
        name: "ja",
        aliases: &["ja", "japanese"],
        file: "ja.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["ja"],
        notes: "Japanese",
    },
    ModelPreset {
        name: "ko",
        aliases: &["ko", "korean"],
        file: "ko.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["ko"],
        notes: "Korean",
    },
    ModelPreset {
        name: "zh",
        aliases: &["zh", "chinese"],
        file: "zh.tzf",
        size_label: "~35 MB",
        min_bytes: 25_000_000,
        langs: &["zh"],
        notes: "Chinese",
    },
];

/// Languages considered during `-m auto -l auto` detection.
const AUTO_CANDIDATES: &[&str] = &[
    "fa",
    "en",
    "ar",
    "tr",
    "az",
    "ku-Sorani",
    "ku-Kurmanji",
    "fr",
    "de",
    "es",
    "it",
    "pt",
    "ru",
    "uk",
    "hi",
    "mr",
    "ur",
    "ja",
    "ko",
    "zh",
];

fn find_preset(name: &str) -> Option<&'static ModelPreset> {
    let key = name.trim().to_lowercase();
    MODELS.iter().find(|m| m.aliases.iter().any(|&a| a == key))
}

/// Map a detected/requested language code to the best model preset.
fn preset_for_lang(lang: &str) -> &'static ModelPreset {
    let lower = lang.trim().to_lowercase();
    // Prefer en-fa for both Persian and English so one 29 MB model covers both
    if lower == "fa" || lower == "en" {
        return &MODELS[0];
    }
    for m in MODELS {
        if m.langs.iter().any(|l| l.eq_ignore_ascii_case(&lower)) {
            return m;
        }
    }
    if lower == "ku" {
        return find_preset("ku").unwrap();
    }
    &MODELS[0]
}

fn die(msg: impl AsRef<str>) -> ! {
    eprintln!("Error: {}", msg.as_ref());
    exit(1);
}

fn fmt_clock(s: f64) -> String {
    let t = s.max(0.0).round() as u64;
    let (h, m, sec) = (t / 3600, (t % 3600) / 60, t % 60);
    if h > 0 {
        format!("{h:02}:{m:02}:{sec:02}")
    } else {
        format!("{m:02}:{sec:02}")
    }
}

// ---------------------------------------------------------------------------
// Platform directories
// ---------------------------------------------------------------------------

fn home_dir() -> PathBuf {
    env::var_os("HOME")
        .or_else(|| env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn data_dir() -> PathBuf {
    if cfg!(windows) {
        env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| home_dir().join("AppData").join("Local"))
            .join("fa-sub")
    } else if cfg!(target_os = "macos") {
        home_dir().join("Library").join("Application Support").join("fa-sub")
    } else {
        env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home_dir().join(".local").join("share"))
            .join("fa-sub")
    }
}

fn config_dir() -> PathBuf {
    if cfg!(windows) {
        env::var_os("APPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| home_dir().join("AppData").join("Roaming"))
            .join("fa-sub")
    } else if cfg!(target_os = "macos") {
        home_dir().join("Library").join("Application Support").join("fa-sub")
    } else {
        env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home_dir().join(".config"))
            .join("fa-sub")
    }
}

fn cache_root() -> PathBuf {
    if cfg!(windows) {
        data_dir().join("cache")
    } else if cfg!(target_os = "macos") {
        home_dir().join("Library").join("Caches").join("fa-sub")
    } else {
        env::var_os("XDG_CACHE_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home_dir().join(".cache"))
            .join("fa-sub")
    }
}

fn resolve_model_file(data_models_dir: &Path, filename: &str, min_bytes: u64) -> PathBuf {
    let cwd_cand = PathBuf::from("models").join(filename);
    if cwd_cand.exists() && file_size(&cwd_cand) >= min_bytes {
        return cwd_cand;
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            let exe_cand = dir.join("models").join(filename);
            if exe_cand.exists() && file_size(&exe_cand) >= min_bytes {
                return exe_cand;
            }
        }
    }
    data_models_dir.join(filename)
}

fn resolve_glossary(override_path: Option<&Path>, cfg_dir: &Path) -> Option<PathBuf> {
    if let Some(p) = override_path {
        if !p.exists() {
            die(format!("Glossary file not found: {}", p.display()));
        }
        return Some(p.to_path_buf());
    }
    let cwd_cand = PathBuf::from("glossary.txt");
    if cwd_cand.exists() {
        return Some(cwd_cand);
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            let exe_cand = dir.join("glossary.txt");
            if exe_cand.exists() {
                return Some(exe_cand);
            }
        }
    }
    let cfg_cand = cfg_dir.join("glossary.txt");
    if cfg_cand.exists() {
        return Some(cfg_cand);
    }
    None
}

// ---------------------------------------------------------------------------
// CLI options & help
// ---------------------------------------------------------------------------

struct Opts {
    model: Option<String>,
    select_model: bool,
    lang: String,
    output: Option<PathBuf>,
    write_txt: bool,
    write_vtt: bool,
    threads: usize,
    beam: usize,
    max_len: usize,
    max_lines: usize,
    chunk_sec: u64,
    prompt: String,
    glossary: Option<PathBuf>,
    no_glossary: bool,
    use_bias: bool,
    rtl: bool,
    filter: bool,
    fresh: bool,
    keep_cache: bool,
    videos: Vec<PathBuf>,
}

fn print_usage() {
    println!(
        "fa-sub {} (TinyASR v{}) — Standalone offline subtitle generator (Persian, English & 18+ languages)

Usage:
  fa-sub [options] <video-or-audio-file> [more-files...]
  fa-sub --select-model                 Pick default model mode and exit

By default (-m auto -l auto), fa-sub detects the spoken language automatically
using TinyLID + Silero VAD and downloads/uses the matching model (~29-35 MB).
FFmpeg is also downloaded automatically if not installed.

Options:
  -m, --model <name|path>  Model preset or local .tzf file (default: auto):
                             auto         Auto-detect language & pick best model (recommended)
                             en-fa        Persian + English (~29 MB, auto-switches fa/en)
                             fa           Persian only (~34 MB)
                             ar, tr-az, ku, fr-de, en-es-it-pt, en-ru-uk, hi-mr-ur, ja, ko, zh
      --select-model       Show the model menu again and save a new default
  -l, --lang <code>        Spoken language code (default: auto; e.g. fa, en, ar, tr, de, fr, ku-Sorani)
  -o, --output <file.srt>  Output SRT path (single-file mode only; default: <input>.srt)
      --txt                Also write plain-text transcript (<output>.txt)
      --vtt                Also write WebVTT subtitles (<output>.vtt)
  -t, --threads <N>        CPU threads (default: auto-detected)
  -bs, --beam-size <N>     Beam width (default: 4; 1 = greedy, fastest)
      --max-len <N>        Max characters per subtitle line (default: 42)
      --max-lines <1|2>    Max lines per subtitle cue (default: 1, ideal for reels)
      --chunk-sec <N>      Target chunk length in seconds for resume (default: 180; 0 = off)
      --prompt \"<text>\"    Domain words/names to bias recognition toward
      --glossary <file>    Custom glossary file (default: ./glossary.txt if present)
      --no-glossary        Disable glossary replacements and glossary biasing
      --no-bias            Don't bias recognition toward glossary terms
      --rtl                Prepend Unicode RLM (\\u200F) to Persian/Arabic lines
      --filter             Enable ffmpeg highpass/lowpass filter for noisy recordings
      --fresh              Ignore saved progress cache and start over
      --keep-cache         Keep intermediate cache files after completion
  -V, --version            Show version
  -h, --help               Show this help message",
        env!("CARGO_PKG_VERSION"),
        tinyasr::version()
    );
}

fn parse_args() -> Opts {
    let mut o = Opts {
        model: None,
        select_model: false,
        lang: "auto".into(),
        output: None,
        write_txt: false,
        write_vtt: false,
        threads: std::thread::available_parallelism().map_or(4, |n| n.get()),
        beam: tinyasr::DEFAULT_BEAM,
        max_len: 42,
        max_lines: 1,
        chunk_sec: 180,
        prompt: String::new(),
        glossary: None,
        no_glossary: false,
        use_bias: true,
        rtl: false,
        filter: false,
        fresh: false,
        keep_cache: false,
        videos: Vec::new(),
    };

    let args: Vec<String> = env::args().skip(1).collect();
    let mut i = 0;
    let next_val = |args: &[String], i: &mut usize, flag: &str| -> String {
        if *i + 1 >= args.len() {
            die(format!("Missing value for {flag}"));
        }
        *i += 1;
        args[*i].clone()
    };

    while i < args.len() {
        let a = args[i].as_str();
        match a {
            "-m" | "--model" => o.model = Some(next_val(&args, &mut i, a)),
            "--select-model" | "--models" => o.select_model = true,
            "-l" | "--lang" => o.lang = next_val(&args, &mut i, a),
            "-o" | "--output" => o.output = Some(PathBuf::from(next_val(&args, &mut i, a))),
            "--txt" => o.write_txt = true,
            "--vtt" => o.write_vtt = true,
            "-t" | "--threads" => {
                let v = next_val(&args, &mut i, a);
                o.threads = v.parse().unwrap_or_else(|_| die(format!("Bad number for {a}: {v}")));
            }
            "-bs" | "--beam-size" => {
                let v = next_val(&args, &mut i, a);
                o.beam = v.parse().unwrap_or_else(|_| die(format!("Bad number for {a}: {v}")));
            }
            "--max-len" => {
                let v = next_val(&args, &mut i, a);
                o.max_len = v.parse().unwrap_or_else(|_| die(format!("Bad number for {a}: {v}")));
            }
            "--max-lines" => {
                let v = next_val(&args, &mut i, a);
                o.max_lines = v.parse().unwrap_or_else(|_| die(format!("Bad number for {a}: {v}")));
            }
            "--chunk-sec" => {
                let v = next_val(&args, &mut i, a);
                o.chunk_sec = v.parse().unwrap_or_else(|_| die(format!("Bad number for {a}: {v}")));
            }
            "--prompt" => o.prompt = next_val(&args, &mut i, a),
            "--glossary" => o.glossary = Some(PathBuf::from(next_val(&args, &mut i, a))),
            "--no-glossary" => {
                o.no_glossary = true;
                o.use_bias = false;
            }
            "--no-bias" => o.use_bias = false,
            "--rtl" => o.rtl = true,
            "--filter" => o.filter = true,
            "--no-filter" => o.filter = false,
            "--fresh" => o.fresh = true,
            "--keep-cache" => o.keep_cache = true,
            "--no-vad" => eprintln!("Note: --no-vad is ignored (TinyASR always uses built-in Silero VAD)."),
            "-V" | "--version" => {
                println!("fa-sub {} (TinyASR v{})", env!("CARGO_PKG_VERSION"), tinyasr::version());
                exit(0);
            }
            "-h" | "--help" => {
                print_usage();
                exit(0);
            }
            "--" => {
                for rest in &args[i + 1..] {
                    o.videos.push(PathBuf::from(rest));
                }
                break;
            }
            s if s.starts_with('-') => {
                eprintln!("Unknown option: {s}");
                print_usage();
                exit(1);
            }
            _ => o.videos.push(PathBuf::from(&args[i])),
        }
        i += 1;
    }

    if o.videos.is_empty() && !o.select_model {
        print_usage();
        exit(1);
    }
    if o.videos.len() > 1 && o.output.is_some() {
        die("-o/--output can only be used with a single input file.");
    }
    for v in &o.videos {
        if !v.exists() {
            die(format!("File not found: {}", v.display()));
        }
    }
    o
}

// ---------------------------------------------------------------------------
// Interactive model menu
// ---------------------------------------------------------------------------

fn choose_model_interactive(
    data_models_dir: &Path,
    choice_file: &Path,
    saved: Option<&str>,
) -> String {
    let current = saved.unwrap_or("auto");
    let mut default_num = 1usize;

    // Menu options: 1) auto, then popular presets
    let menu: &[(&str, &str, &str)] = &[
        ("auto", "~29 MB", "Auto-detect language & pick best model (recommended)"),
        ("en-fa", "~29 MB", "Persian + English (auto-switches between fa & en)"),
        ("fa", "~34 MB", "Persian only"),
        ("ar", "~35 MB", "Arabic"),
        ("tr-az", "~35 MB", "Turkish / Azerbaijani"),
        ("ku", "~35 MB", "Kurdish (Sorani & Kurmanji)"),
        ("fr-de", "~35 MB", "French / German"),
        ("en-es-it-pt", "~35 MB", "English / Spanish / Italian / Portuguese"),
    ];

    eprintln!("\nSelect the default TinyASR model mode:\n");
    eprintln!("  {:<3} {:<12} {:<9} {:<12} {}", "#", "Preset", "Size", "Status", "Notes");
    for (idx, &(name, size, notes)) in menu.iter().enumerate() {
        let status = if name == "auto" {
            "smart"
        } else if let Some(p) = find_preset(name) {
            let f = resolve_model_file(data_models_dir, p.file, p.min_bytes);
            if f.exists() && file_size(&f) >= p.min_bytes { "downloaded" } else { "-" }
        } else {
            "-"
        };
        let mark = if name == current {
            default_num = idx + 1;
            "*"
        } else {
            " "
        };
        eprintln!(
            "{mark} {:<3} {:<12} {:<9} {:<12} {}",
            format!("{})", idx + 1),
            name,
            size,
            status,
            notes
        );
    }
    eprintln!("\n  Tip: run with --select-model to change this later, or -m <preset> for a single run.");

    let chosen = loop {
        eprint!("  Your choice [1-{}] (Enter = {default_num}): ", menu.len());
        let _ = io::stderr().flush();
        let mut line = String::new();
        if io::stdin().read_line(&mut line).is_err() {
            break menu[default_num - 1].0.to_string();
        }
        let ans = line.trim();
        if ans.is_empty() {
            break menu[default_num - 1].0.to_string();
        }
        if let Ok(num) = ans.parse::<usize>() {
            if num >= 1 && num <= menu.len() {
                break menu[num - 1].0.to_string();
            }
        }
        if ans.eq_ignore_ascii_case("auto") {
            break "auto".to_string();
        }
        if let Some(m) = find_preset(ans) {
            break m.name.to_string();
        }
        eprintln!("  Invalid choice: {ans}");
    };

    if let Some(parent) = choice_file.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let _ = fs::write(choice_file, format!("{chosen}\n"));
    eprintln!("  Saved default model: {chosen} ({})\n", choice_file.display());
    chosen
}

// ---------------------------------------------------------------------------
// Language detection via TinyLID
// ---------------------------------------------------------------------------

fn detect_language(
    lid_cache: &mut Option<lid::Model>,
    data_models_dir: &Path,
    vad_path: &Path,
    wav_path: &Path,
    candidates: &[&str],
    threads: usize,
) -> Result<Option<(String, f32)>, String> {
    if lid_cache.is_none() {
        let lid_path = resolve_model_file(data_models_dir, "tinylid.bin", 3_000_000);
        download_gz_atomic(
            &format!("{RAW_BASE}/tinylid.bin.gz"),
            &lid_path,
            3_000_000,
            "TinyLID language detector (~4 MB)",
        )?;
        let mut m = lid::Model::from_file(&lid_path)
            .map_err(|e| format!("TinyLID load failed: {e}"))?;
        let vad_bytes = fs::read(vad_path).map_err(|e| format!("cannot read VAD: {e}"))?;
        let _ = m.set_vad(&vad_bytes);
        m.set_threads(threads.max(1));
        *lid_cache = Some(m);
    }

    // Read up to first 60s of audio (TinyLID uses Silero VAD to extract up to 30s of pure speech)
    let mut wav = Wav::open(wav_path)?;
    let mut sample = Vec::new();
    let _ = wav.read(&mut sample, SAMPLE_RATE * 60)?;
    if sample.is_empty() {
        return Ok(None);
    }
    Ok(lid_cache.as_ref().unwrap().detect(&sample, candidates))
}

// ---------------------------------------------------------------------------
// VAD & chunk cache helpers
// ---------------------------------------------------------------------------

fn detect_speech_segments(vad_path: &Path, wav_path: &Path) -> Result<Vec<(f64, f64)>, String> {
    let bytes = fs::read(vad_path).map_err(|e| format!("cannot read VAD: {e}"))?;
    let vad = Vad::from_onnx(&bytes).map_err(|e| format!("VAD load failed: {e}"))?;
    let mut st = VadState::new();
    let mut wav = Wav::open(wav_path)?;

    let thr = 0.5f32;
    let off_thr = (thr - 0.15).max(0.01);
    let min_sil_ms = 300.0f64;
    let min_speech_ms = 250.0f64;
    let win_s = VAD_CHUNK as f64 / SAMPLE_RATE as f64;

    let mut segs = Vec::new();
    let mut in_speech = false;
    let mut seg_start = 0.0f64;
    let mut sil_start: Option<f64> = None;
    let mut pos = 0usize;
    let mut buf = Vec::new();
    let mut win = vec![0.0f32; VAD_CHUNK];

    while wav.read(&mut buf, SAMPLE_RATE * 10)? {
        for piece in buf.chunks(VAD_CHUNK) {
            win[..piece.len()].copy_from_slice(piece);
            win[piece.len()..].fill(0.0);
            let p = vad.chunk(&mut st, &win);
            let t = pos as f64 / SAMPLE_RATE as f64;
            pos += piece.len();
            if !in_speech {
                if p >= thr {
                    in_speech = true;
                    seg_start = t;
                    sil_start = None;
                }
            } else if p < off_thr {
                let s0 = *sil_start.get_or_insert(t);
                if (t + win_s - s0) * 1000.0 >= min_sil_ms {
                    segs.push((seg_start, s0));
                    in_speech = false;
                    sil_start = None;
                }
            } else if p >= thr {
                sil_start = None;
            }
        }
    }
    if in_speech {
        segs.push((seg_start, pos as f64 / SAMPLE_RATE as f64));
    }
    Ok(segs
        .into_iter()
        .filter(|(s, e)| (e - s) * 1000.0 >= min_speech_ms)
        .collect())
}

fn save_chunks(chunks: &[Chunk], path: &Path) -> Result<(), String> {
    let mut s = String::new();
    for ch in chunks {
        s.push_str(&format!("{}\t{:.3}\t{:.3}\n", ch.index, ch.start, ch.end));
    }
    fs::write(path, s).map_err(|e| format!("cannot save chunks: {e}"))
}

fn load_chunks(path: &Path) -> Option<Vec<Chunk>> {
    let raw = fs::read_to_string(path).ok()?;
    let mut out = Vec::new();
    for line in raw.lines() {
        let mut it = line.split('\t');
        let index: usize = it.next()?.parse().ok()?;
        let start: f64 = it.next()?.parse().ok()?;
        let end: f64 = it.next()?.parse().ok()?;
        out.push(Chunk { index, start, end });
    }
    (!out.is_empty()).then_some(out)
}

fn save_words(words: &[TimedWord], path: &Path) -> Result<(), String> {
    let mut s = String::new();
    for w in words {
        let clean = w.text.replace('\t', " ").replace('\n', " ").replace('\r', "");
        s.push_str(&format!("{:.3}\t{:.3}\t{}\t{}\n", w.start, w.end, u8::from(w.join), clean));
    }
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, s).map_err(|e| format!("cannot save chunk words: {e}"))?;
    fs::rename(&tmp, path).map_err(|e| format!("cannot finalize chunk words: {e}"))
}

fn load_words(path: &Path) -> Option<Vec<TimedWord>> {
    let raw = fs::read_to_string(path).ok()?;
    let mut out = Vec::new();
    for line in raw.lines() {
        let mut it = line.splitn(4, '\t');
        let start: f64 = it.next()?.parse().ok()?;
        let end: f64 = it.next()?.parse().ok()?;
        let join = it.next()? == "1";
        let text = it.next()?.to_string();
        out.push(TimedWord { text, start, end, join });
    }
    Some(out)
}

fn transcribe_range(
    models: &Models,
    wav_path: &Path,
    start_s: f64,
    end_s: f64,
    lang: &str,
    beam: usize,
    prompt: &str,
    gloss_ctx: &str,
    show_progress: bool,
) -> Result<Vec<TimedWord>, String> {
    let mut t = Transcription::new(models, lang, beam.max(1))?;
    let mut sources: Vec<(&str, f32)> = Vec::new();
    if !prompt.trim().is_empty() {
        sources.push((prompt, 2.0));
    }
    if !gloss_ctx.trim().is_empty() {
        sources.push((gloss_ctx, 1.0));
    }
    if !sources.is_empty() {
        t.set_context(&sources, 0.0);
    }

    let mut wav = Wav::open(wav_path)?;
    wav.seek_range(start_s, end_s)?;
    let chunk_dur = (end_s - start_s).max(0.001);

    let started = Instant::now();
    let mut last_report = Instant::now();
    let mut words = Vec::new();
    let mut buf = Vec::new();

    let report = |t: &Transcription, last: &mut Instant| {
        if !show_progress || last.elapsed().as_millis() < 400 {
            return;
        }
        *last = Instant::now();
        let pos = t.position() as f64;
        let speed = pos / started.elapsed().as_secs_f64().max(0.001);
        eprint!(
            "\r        {:3.0}%  {} / {}  ({:.0}x realtime)   ",
            (pos / chunk_dur * 100.0).min(100.0),
            fmt_clock(pos),
            fmt_clock(chunk_dur),
            speed
        );
        let _ = io::stderr().flush();
    };

    while wav.read(&mut buf, SAMPLE_RATE)? {
        t.push(&buf);
        while let Some(ws) = t.next() {
            for w in ws {
                words.push(TimedWord {
                    text: w.text,
                    start: w.start as f64,
                    end: w.end as f64,
                    join: w.join,
                });
            }
            report(&t, &mut last_report);
        }
    }
    t.finish();
    while let Some(ws) = t.next() {
        for w in ws {
            words.push(TimedWord {
                text: w.text,
                start: w.start as f64,
                end: w.end as f64,
                join: w.join,
            });
        }
    }
    if show_progress {
        eprint!("\r{:64}\r", "");
        let _ = io::stderr().flush();
    }
    Ok(words)
}

fn cache_key_for(
    abs_video: &Path,
    model_path: &Path,
    lang: &str,
    opts: &Opts,
    glossary_path: Option<&Path>,
) -> String {
    let mut h = DefaultHasher::new();
    TINYASR_REV.hash(&mut h);
    abs_video.hash(&mut h);
    if let Ok(m) = fs::metadata(abs_video) {
        m.len().hash(&mut h);
        if let Ok(mt) = m.modified() {
            if let Ok(d) = mt.duration_since(UNIX_EPOCH) {
                d.as_secs().hash(&mut h);
            }
        }
    }
    model_path.file_name().hash(&mut h);
    lang.hash(&mut h);
    opts.beam.hash(&mut h);
    opts.filter.hash(&mut h);
    opts.chunk_sec.hash(&mut h);
    opts.prompt.hash(&mut h);
    if lang.eq_ignore_ascii_case("fa") && !opts.no_glossary && opts.use_bias {
        if let Some(gp) = glossary_path {
            if let Ok(m) = fs::metadata(gp) {
                m.len().hash(&mut h);
                if let Ok(mt) = m.modified() {
                    if let Ok(d) = mt.duration_since(UNIX_EPOCH) {
                        d.as_secs().hash(&mut h);
                    }
                }
            }
        }
    }
    format!("{:016x}", h.finish())
}

fn audio_cache_key_for(abs_video: &Path, filter: bool) -> String {
    let mut h = DefaultHasher::new();
    abs_video.hash(&mut h);
    if let Ok(m) = fs::metadata(abs_video) {
        m.len().hash(&mut h);
        if let Ok(mt) = m.modified() {
            if let Ok(d) = mt.duration_since(UNIX_EPOCH) {
                d.as_secs().hash(&mut h);
            }
        }
    }
    filter.hash(&mut h);
    format!("audio_{:016x}", h.finish())
}

fn ensure_preset_downloaded(data_models_dir: &Path, preset: &ModelPreset) -> (PathBuf, String) {
    let p = resolve_model_file(data_models_dir, preset.file, preset.min_bytes);
    let url = format!("{RAW_BASE}/{}.gz", preset.file);
    let label = format!("{} ({})", preset.name, preset.size_label);
    if let Err(e) = download_gz_atomic(&url, &p, preset.min_bytes, &format!("TinyASR model {label}")) {
        die(e);
    }
    (p, label)
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

fn main() {
    let opts = parse_args();
    let ddir = data_dir();
    let cdir = config_dir();
    let data_models_dir = ddir.join("models");
    let choice_file = cdir.join("tinyasr-model");

    let saved_preset = fs::read_to_string(&choice_file)
        .ok()
        .and_then(|s| s.lines().next().map(|l| l.trim().to_string()))
        .filter(|s| s.eq_ignore_ascii_case("auto") || find_preset(s).is_some());

    let interactive = io::stdin().is_terminal() && io::stderr().is_terminal();

    // Priority: --select-model > -m > $FA_SUB_MODEL > saved > interactive menu > auto
    let model_spec = if opts.select_model {
        if !interactive {
            die("--select-model needs an interactive terminal (or use -m <preset>).");
        }
        choose_model_interactive(&data_models_dir, &choice_file, saved_preset.as_deref())
    } else if let Some(ref m) = opts.model {
        m.clone()
    } else if let Ok(env_m) = env::var("FA_SUB_MODEL") {
        if !env_m.trim().is_empty() {
            env_m
        } else {
            saved_preset.unwrap_or_else(|| "auto".into())
        }
    } else if let Some(ref saved) = saved_preset {
        saved.clone()
    } else if interactive {
        choose_model_interactive(&data_models_dir, &choice_file, None)
    } else {
        "auto".into()
    };

    let is_auto_model = model_spec.eq_ignore_ascii_case("auto");

    // Validate model_spec early (and handle --select-model without videos)
    if !is_auto_model {
        if let Some(preset) = find_preset(&model_spec) {
            let (p, label) = ensure_preset_downloaded(&data_models_dir, preset);
            if opts.videos.is_empty() {
                println!("Model ready: {label} -> {}", p.display());
                return;
            }
        } else {
            let p = PathBuf::from(&model_spec);
            if !p.exists() {
                die(format!(
                    "Unknown model preset or missing file: {model_spec}\nValid presets: auto, en-fa, fa, ar, tr-az, ku, fr-de, en-es-it-pt, en-ru-uk, hi-mr-ur, ja, ko, zh (or a .tzf path)"
                ));
            }
            if opts.videos.is_empty() {
                println!("Model ready: {}", p.display());
                return;
            }
        }
    } else if opts.videos.is_empty() {
        println!("Default mode set to: auto (detects language per file and downloads the matching model on demand)");
        return;
    }

    // Ensure Silero VAD & FFmpeg exist (auto-downloaded on first run)
    let vad_path = resolve_model_file(&data_models_dir, "silero_vad.onnx", 1_500_000);
    if let Err(e) = download_gz_atomic(
        &format!("{RAW_BASE}/silero_vad.onnx.gz"),
        &vad_path,
        1_500_000,
        "Silero VAD (~2 MB)",
    ) {
        die(e);
    }

    let ffmpeg_bin = ensure_ffmpeg(&ddir).unwrap_or_else(|e| die(e));

    // Glossary (applied when language is Persian)
    let glossary_path = if opts.no_glossary {
        None
    } else {
        resolve_glossary(opts.glossary.as_deref(), &cdir)
    };
    let glossary_rules = glossary_path
        .as_deref()
        .map(load_glossary)
        .unwrap_or_default();
    let gloss_ctx = if opts.use_bias {
        glossary_path
            .as_deref()
            .map(glossary_targets)
            .unwrap_or_default()
            .join("\n")
    } else {
        String::new()
    };

    let mut loaded_models: HashMap<PathBuf, Models> = HashMap::new();
    let mut lid_model: Option<lid::Model> = None;
    let show_progress = io::stderr().is_terminal();
    let total_files = opts.videos.len();

    for (file_idx, video) in opts.videos.iter().enumerate() {
        if total_files > 1 {
            println!(
                "\n=== [{}/{}] {} ===",
                file_idx + 1,
                total_files,
                video.file_name().and_then(|s| s.to_str()).unwrap_or("")
            );
        }

        let abs_video = fs::canonicalize(video).unwrap_or_else(|_| video.clone());
        let out_srt = opts
            .output
            .clone()
            .unwrap_or_else(|| video.with_extension("srt"));
        let out_base = if out_srt.extension().and_then(|s| s.to_str()) == Some("srt") {
            out_srt.with_extension("")
        } else {
            out_srt.clone()
        };

        // Step 1: Extract 16kHz mono PCM WAV via FFmpeg (needed before language detection)
        let audio_dir = cache_root().join(audio_cache_key_for(&abs_video, opts.filter));
        if opts.fresh && audio_dir.exists() {
            let _ = fs::remove_dir_all(&audio_dir);
        }
        fs::create_dir_all(&audio_dir).unwrap_or_else(|e| die(format!("cannot create cache dir: {e}")));
        let wav_path = audio_dir.join("audio.wav");
        if !wav_path.exists() {
            println!("[1/3] Extracting audio...");
            let tmp_wav = audio_dir.join("audio.tmp.wav");
            let mut cmd = Command::new(&ffmpeg_bin);
            cmd.args(["-y", "-v", "error", "-i"]).arg(&abs_video);
            if opts.filter {
                cmd.args(["-af", "highpass=f=80,lowpass=f=7600"]);
            }
            cmd.args(["-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le"]).arg(&tmp_wav);
            let st = cmd.status().unwrap_or_else(|e| die(format!("failed to run ffmpeg: {e}")));
            if !st.success() {
                let _ = fs::remove_file(&tmp_wav);
                die("ffmpeg failed to extract audio from input file.");
            }
            fs::rename(&tmp_wav, &wav_path).unwrap_or_else(|e| die(e.to_string()));
        } else {
            println!("[1/3] Reusing cached audio from previous run.");
        }

        let duration = Wav::open(&wav_path)
            .unwrap_or_else(|e| die(e))
            .duration_s();

        // Resolve (model_path, model_label, effective_lang) for this file
        let want_auto_lang = opts.lang.eq_ignore_ascii_case("auto");
        let (model_path, model_label, effective_lang) = if is_auto_model {
            let detected_lang = if want_auto_lang {
                match detect_language(
                    &mut lid_model,
                    &data_models_dir,
                    &vad_path,
                    &wav_path,
                    AUTO_CANDIDATES,
                    opts.threads,
                ) {
                    Ok(Some((lang, p))) => {
                        println!("      Detected language: {lang} ({:.0}%)", p * 100.0);
                        lang
                    }
                    Ok(None) => {
                        println!("      No speech detected for LID; defaulting to fa.");
                        "fa".to_string()
                    }
                    Err(e) => {
                        eprintln!("      Warning: language detection failed ({e}); defaulting to fa.");
                        "fa".to_string()
                    }
                }
            } else {
                opts.lang.clone()
            };
            let preset = preset_for_lang(&detected_lang);
            let (p, label) = ensure_preset_downloaded(&data_models_dir, preset);
            (p, label, detected_lang)
        } else if let Some(preset) = find_preset(&model_spec) {
            let (p, label) = ensure_preset_downloaded(&data_models_dir, preset);
            let lang = if !want_auto_lang {
                opts.lang.clone()
            } else if preset.langs.len() == 1 {
                preset.langs[0].to_string()
            } else {
                match detect_language(
                    &mut lid_model,
                    &data_models_dir,
                    &vad_path,
                    &wav_path,
                    preset.langs,
                    opts.threads,
                ) {
                    Ok(Some((lang, prob))) => {
                        println!("      Detected language: {lang} ({:.0}%)", prob * 100.0);
                        lang
                    }
                    Ok(None) => preset.langs[0].to_string(),
                    Err(e) => {
                        eprintln!("      Warning: language detection failed ({e}); using {}.", preset.langs[0]);
                        preset.langs[0].to_string()
                    }
                }
            };
            (p, label, lang)
        } else {
            let p = PathBuf::from(&model_spec);
            let label = p.file_name().and_then(|s| s.to_str()).unwrap_or("custom").to_string();
            let lang = if want_auto_lang { "fa".to_string() } else { opts.lang.clone() };
            (p, label, lang)
        };

        // Load model (cached in memory across batch files)
        if !loaded_models.contains_key(&model_path) {
            let mut m = Models::load_file(&model_path, &vad_path)
                .unwrap_or_else(|e| die(format!("Failed to load TinyASR model: {e}")));
            m.set_threads(opts.threads.max(1));
            loaded_models.insert(model_path.clone(), m);
        }
        let models = loaded_models.get(&model_path).unwrap();

        println!(
            "      File: {} ({}) | Model: {} | Lang: {} | Threads: {}",
            video.file_name().and_then(|s| s.to_str()).unwrap_or(""),
            fmt_clock(duration),
            model_label,
            effective_lang,
            opts.threads
        );

        // Per-file resume cache (keyed by video + model + resolved language + options)
        let key = cache_key_for(&abs_video, &model_path, &effective_lang, &opts, glossary_path.as_deref());
        let cache_dir = cache_root().join(&key);
        let chunks_dir = cache_dir.join("chunks");
        if opts.fresh && cache_dir.exists() {
            let _ = fs::remove_dir_all(&cache_dir);
        }
        fs::create_dir_all(&chunks_dir).unwrap_or_else(|e| die(format!("cannot create cache dir: {e}")));

        // Step 2: Plan chunks & transcribe with per-chunk resume
        let chunks_file = cache_dir.join("chunks.tsv");
        let chunks = load_chunks(&chunks_file).unwrap_or_else(|| {
            let list = if opts.chunk_sec > 0 {
                let segs = detect_speech_segments(&vad_path, &wav_path).unwrap_or_default();
                let target = opts.chunk_sec as f64;
                let max_s = target + (target / 3.0).ceil();
                plan_chunks(&segs, duration, target, max_s)
            } else {
                vec![Chunk { index: 0, start: 0.0, end: duration }]
            };
            let _ = save_chunks(&list, &chunks_file);
            list
        });

        let is_persian = effective_lang.eq_ignore_ascii_case("fa");
        let active_gloss_ctx = if is_persian { gloss_ctx.as_str() } else { "" };

        let total_chunks = chunks.len();
        println!(
            "[2/3] Transcribing in {total_chunks} chunk(s) with TinyASR (lang: {effective_lang}, beam: {})...",
            opts.beam
        );

        let wall_start = Instant::now();
        let mut done_now = 0usize;
        let max_chars = opts.max_len * opts.max_lines.max(1);
        let mut raw_cues: Vec<Cue> = Vec::new();

        for ch in &chunks {
            let label = ch.index + 1;
            let chunk_file = chunks_dir.join(format!("chunk_{:04}.tsv", ch.index));
            let words = if let Some(cached) = load_words(&chunk_file) {
                println!(
                    "      [{label}/{total_chunks}] {} -> {} (cached)",
                    fmt_clock(ch.start),
                    fmt_clock(ch.end)
                );
                cached
            } else {
                println!(
                    "      [{label}/{total_chunks}] {} -> {} ...",
                    fmt_clock(ch.start),
                    fmt_clock(ch.end)
                );
                let ws = transcribe_range(
                    models,
                    &wav_path,
                    ch.start,
                    ch.end,
                    &effective_lang,
                    opts.beam,
                    &opts.prompt,
                    active_gloss_ctx,
                    show_progress,
                )
                .unwrap_or_else(|e| die(format!("TinyASR failed on chunk {label}: {e}")));
                save_words(&ws, &chunk_file).unwrap_or_else(|e| die(e));
                done_now += 1;
                let remaining = total_chunks - label;
                if remaining > 0 && done_now > 0 {
                    let avg = wall_start.elapsed().as_secs_f64() / done_now as f64;
                    let eta = avg * remaining as f64;
                    println!("      -> done in {:.0}s/chunk (ETA ~{})", avg, fmt_clock(eta));
                }
                ws
            };

            let max_end_ms = (ch.end * 1000.0).round() as i64 + 500;
            for mut cue in words_to_cues(&words, ch.start, max_chars, 0.8, 7.0) {
                cue.end_ms = cue.end_ms.min(max_end_ms);
                raw_cues.push(cue);
            }
        }

        // Step 3: Clean, wrap, repair timestamps & write outputs
        println!("[3/3] Building & formatting subtitles...");
        let final_cues = merge_and_clean(
            &raw_cues,
            opts.max_len,
            opts.max_lines,
            opts.rtl,
            is_persian,
            &glossary_rules,
        );

        write_srt(&final_cues, &out_srt).unwrap_or_else(|e| die(e));
        let mut written = vec![out_srt.display().to_string()];
        if opts.write_vtt {
            let p = out_base.with_extension("vtt");
            write_vtt(&final_cues, &p).unwrap_or_else(|e| die(e));
            written.push(p.display().to_string());
        }
        if opts.write_txt {
            let p = out_base.with_extension("txt");
            write_txt(&final_cues, &p).unwrap_or_else(|e| die(e));
            written.push(p.display().to_string());
        }

        let extra = if is_persian && !glossary_rules.is_empty() {
            format!(" (glossary: {} rules)", glossary_rules.len())
        } else {
            String::new()
        };
        println!("Wrote {} cues to {}{extra}", final_cues.len(), written.join(", "));

        if !opts.keep_cache {
            let _ = fs::remove_dir_all(&cache_dir);
            let _ = fs::remove_dir_all(&audio_dir);
        }
        println!("Done: {}", out_srt.display());
    }
}
