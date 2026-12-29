//! fa-transcribe: the TinyASR engine of whisper-fa-kit.
//!
//!   fa-transcribe vad --vad silero_vad.onnx --wav audio.wav
//!       -> JSON [[start, end], ...] speech segments in seconds (used to cut chunks at real silences)
//!
//!   fa-transcribe asr --model fa.tzf --vad silero_vad.onnx --wav audio.wav [--lang fa] [--threads N]
//!                     [--beam N] [--prompt TEXT] [--context-file FILE] [--score X] [--progress]
//!       -> JSON [{"text","start","end"[,"join":true]}, ...] word timestamps in seconds
//!
//! Audio must be 16 kHz mono 16-bit PCM WAV (the scripts convert with ffmpeg).

use std::fs::File;
use std::io::{self, BufReader, IsTerminal, Read, Write};
use std::process::exit;
use std::time::Instant;

use tinyasr::{Models, Transcription, Vad, VadState};

const SR: usize = 16_000;
const VAD_CHUNK: usize = 512; // Silero VAD window at 16 kHz

fn die(msg: impl AsRef<str>) -> ! {
    eprintln!("fa-transcribe: {}", msg.as_ref());
    exit(1);
}

// ---------------------------------------------------------------------------
// Tiny argument parser
// ---------------------------------------------------------------------------

struct Args {
    rest: Vec<String>,
}

impl Args {
    fn take(&mut self, name: &str) -> Option<String> {
        let i = self.rest.iter().position(|a| a == name)?;
        if i + 1 >= self.rest.len() {
            die(format!("missing value for {name}"));
        }
        let v = self.rest.remove(i + 1);
        self.rest.remove(i);
        Some(v)
    }
    fn flag(&mut self, name: &str) -> bool {
        match self.rest.iter().position(|a| a == name) {
            Some(i) => {
                self.rest.remove(i);
                true
            }
            None => false,
        }
    }
    fn need(&mut self, name: &str) -> String {
        self.take(name).unwrap_or_else(|| die(format!("{name} is required")))
    }
    fn num<T: std::str::FromStr>(&mut self, name: &str, default: T) -> T {
        match self.take(name) {
            Some(v) => v.parse().unwrap_or_else(|_| die(format!("bad number for {name}: {v}"))),
            None => default,
        }
    }
    fn finish(self) {
        if let Some(a) = self.rest.first() {
            die(format!("unknown argument: {a}"));
        }
    }
}

// ---------------------------------------------------------------------------
// Streaming WAV reader (16 kHz mono s16le)
// ---------------------------------------------------------------------------

struct Wav {
    r: BufReader<File>,
    /// Samples left in the data chunk (None: unknown size, read to EOF)
    left: Option<usize>,
    total: Option<usize>,
}

impl Wav {
    fn open(path: &str) -> Wav {
        let f = File::open(path).unwrap_or_else(|e| die(format!("cannot open {path}: {e}")));
        let mut r = BufReader::with_capacity(1 << 16, f);
        let mut hdr = [0u8; 12];
        r.read_exact(&mut hdr).unwrap_or_else(|_| die("not a WAV file"));
        if &hdr[0..4] != b"RIFF" || &hdr[8..12] != b"WAVE" {
            die("not a WAV file");
        }
        let (mut ch, mut rate, mut bits, mut fmt) = (0u16, 0u32, 0u16, 0u16);
        loop {
            let mut c = [0u8; 8];
            r.read_exact(&mut c).unwrap_or_else(|_| die("WAV file has no data chunk"));
            let len = u32::from_le_bytes([c[4], c[5], c[6], c[7]]);
            if &c[0..4] == b"fmt " {
                let mut b = vec![0u8; len as usize + (len as usize & 1)];
                r.read_exact(&mut b).unwrap_or_else(|_| die("truncated WAV header"));
                fmt = u16::from_le_bytes([b[0], b[1]]);
                ch = u16::from_le_bytes([b[2], b[3]]);
                rate = u32::from_le_bytes([b[4], b[5], b[6], b[7]]);
                bits = u16::from_le_bytes([b[14], b[15]]);
            } else if &c[0..4] == b"data" {
                if !(fmt == 1 || fmt == 0xFFFE) || ch != 1 || rate != SR as u32 || bits != 16 {
                    die(format!("need 16 kHz mono 16-bit PCM WAV (got ch={ch} rate={rate} bits={bits})"));
                }
                let known = len != 0 && len != u32::MAX;
                let n = (len / 2) as usize;
                return Wav { r, left: known.then_some(n), total: known.then_some(n) };
            } else {
                let skip = len as u64 + (len as u64 & 1);
                io::copy(&mut (&mut r).take(skip), &mut io::sink()).unwrap_or_else(|_| die("truncated WAV"));
            }
        }
    }

    /// Fill `out` with up to `max` samples; returns false at end of audio.
    fn read(&mut self, out: &mut Vec<f32>, max: usize) -> bool {
        out.clear();
        let want = self.left.map_or(max, |l| l.min(max));
        if want == 0 {
            return false;
        }
        let mut buf = vec![0u8; want * 2];
        let mut got = 0;
        while got < buf.len() {
            match self.r.read(&mut buf[got..]) {
                Ok(0) => break,
                Ok(k) => got += k,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => die(format!("read failed: {e}")),
            }
        }
        let n = got / 2;
        if let Some(l) = self.left.as_mut() {
            *l -= n;
        }
        out.extend(buf[..n * 2].chunks_exact(2).map(|s| i16::from_le_bytes([s[0], s[1]]) as f32 / 32768.0));
        n > 0
    }
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

fn json_str(s: &str, o: &mut String) {
    o.push('"');
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
}

fn fmt_clock(s: f32) -> String {
    let t = s.max(0.0).round() as u64;
    let (h, m, sec) = (t / 3600, (t % 3600) / 60, t % 60);
    if h > 0 { format!("{h:02}:{m:02}:{sec:02}") } else { format!("{m:02}:{sec:02}") }
}

// ---------------------------------------------------------------------------
// vad: speech segments with hysteresis (like Silero's get_speech_timestamps)
// ---------------------------------------------------------------------------

fn cmd_vad(mut a: Args) {
    let vad_path = a.need("--vad");
    let wav_path = a.need("--wav");
    let thr: f32 = a.num("--threshold", 0.5);
    let min_sil_ms: f32 = a.num("--min-silence-ms", 300.0);
    let min_speech_ms: f32 = a.num("--min-speech-ms", 250.0);
    a.finish();

    let bytes = std::fs::read(&vad_path).unwrap_or_else(|e| die(format!("cannot read {vad_path}: {e}")));
    let vad = Vad::from_onnx(&bytes).unwrap_or_else(|e| die(format!("VAD load failed: {e}")));
    let mut st = VadState::new();
    let mut wav = Wav::open(&wav_path);

    let off_thr = (thr - 0.15).max(0.01);
    let win_s = VAD_CHUNK as f32 / SR as f32;
    let mut segs: Vec<(f32, f32)> = Vec::new();
    let mut in_speech = false;
    let (mut seg_start, mut sil_start) = (0.0f32, None::<f32>);
    let mut pos = 0usize;
    let mut buf = Vec::new();
    let mut win = vec![0.0f32; VAD_CHUNK];

    while wav.read(&mut buf, SR * 10) {
        for piece in buf.chunks(VAD_CHUNK) {
            win[..piece.len()].copy_from_slice(piece);
            win[piece.len()..].fill(0.0);
            let p = vad.chunk(&mut st, &win);
            let t = pos as f32 / SR as f32;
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
        segs.push((seg_start, pos as f32 / SR as f32));
    }

    let mut o = String::from("[");
    let mut first = true;
    for (s, e) in segs.into_iter().filter(|(s, e)| (e - s) * 1000.0 >= min_speech_ms) {
        if !first {
            o.push(',');
        }
        first = false;
        o.push_str(&format!("[{s:.3},{e:.3}]"));
    }
    o.push_str("]\n");
    io::stdout().write_all(o.as_bytes()).unwrap_or_else(|e| die(format!("write failed: {e}")));
}

// ---------------------------------------------------------------------------
// asr: word-timed transcription
// ---------------------------------------------------------------------------

fn cmd_asr(mut a: Args) {
    let model_path = a.need("--model");
    let vad_path = a.need("--vad");
    let wav_path = a.need("--wav");
    let lang = a.take("--lang").unwrap_or_else(|| "fa".into());
    let threads: usize = a.num("--threads", std::thread::available_parallelism().map_or(4, |n| n.get()));
    let beam: usize = a.num("--beam", tinyasr::DEFAULT_BEAM);
    let prompt = a.take("--prompt").unwrap_or_default();
    let context_file = a.take("--context-file");
    let score: f32 = a.num("--score", 0.0);
    let progress = a.flag("--progress") && io::stderr().is_terminal();
    a.finish();

    let mut m = Models::load_file(&model_path, &vad_path).unwrap_or_else(|e| die(format!("model load failed: {e}")));
    m.set_threads(threads.max(1));
    let mut t = Transcription::new(&m, &lang, beam.max(1)).unwrap_or_else(|e| die(e));

    // Context biasing: --prompt (highest weight) + glossary/domain terms (lower weight)
    let ctx_text = match &context_file {
        Some(p) => std::fs::read_to_string(p).unwrap_or_else(|e| die(format!("cannot read {p}: {e}"))),
        None => String::new(),
    };
    let mut sources: Vec<(&str, f32)> = Vec::new();
    if !prompt.trim().is_empty() {
        sources.push((prompt.as_str(), 2.0));
    }
    if !ctx_text.trim().is_empty() {
        sources.push((ctx_text.as_str(), 1.0));
    }
    if !sources.is_empty() {
        t.set_context(&sources, score);
    }

    let mut wav = Wav::open(&wav_path);
    let total_s = wav.total.map(|n| n as f32 / SR as f32);
    let out = io::stdout();
    let mut out = io::BufWriter::new(out.lock());
    let mut first = true;
    let started = Instant::now();
    let mut last_report = Instant::now();

    let mut emit = |ws: Vec<tinyasr::Word>, out: &mut io::BufWriter<io::StdoutLock>| {
        let mut o = String::new();
        for w in ws {
            if !first {
                o.push(',');
            }
            first = false;
            o.push_str("\n{\"text\":");
            json_str(&w.text, &mut o);
            o.push_str(&format!(",\"start\":{:.3},\"end\":{:.3}", w.start, w.end));
            if w.join {
                o.push_str(",\"join\":true");
            }
            o.push('}');
        }
        out.write_all(o.as_bytes()).unwrap_or_else(|e| die(format!("write failed: {e}")));
    };
    let report = |t: &Transcription, force: bool, last: &mut Instant| {
        if !progress || (!force && last.elapsed().as_millis() < 500) {
            return;
        }
        *last = Instant::now();
        let pos = t.position();
        let speed = pos / started.elapsed().as_secs_f32().max(0.001);
        match total_s {
            Some(tot) if tot > 0.0 => eprint!(
                "\r        {:3.0}%  {} / {}  ({:.0}x realtime)   ",
                (pos / tot * 100.0).min(100.0),
                fmt_clock(pos),
                fmt_clock(tot),
                speed
            ),
            _ => eprint!("\r        {}  ({:.0}x realtime)   ", fmt_clock(pos), speed),
        }
    };

    out.write_all(b"[").unwrap();
    let mut buf = Vec::new();
    while wav.read(&mut buf, SR) {
        t.push(&buf);
        while let Some(ws) = t.next() {
            emit(ws, &mut out);
            report(&t, false, &mut last_report);
        }
    }
    t.finish();
    while let Some(ws) = t.next() {
        emit(ws, &mut out);
        report(&t, false, &mut last_report);
    }
    out.write_all(b"\n]\n").unwrap();
    out.flush().unwrap_or_else(|e| die(format!("write failed: {e}")));
    if progress {
        eprint!("\r{:60}\r", "");
    }
}

fn main() {
    let mut argv: Vec<String> = std::env::args().skip(1).collect();
    if argv.is_empty() || argv[0] == "-h" || argv[0] == "--help" {
        eprintln!(
            "usage:\n  fa-transcribe vad --vad silero_vad.onnx --wav audio.wav [--threshold 0.5] [--min-silence-ms 300] [--min-speech-ms 250]\n  \
             fa-transcribe asr --model fa.tzf --vad silero_vad.onnx --wav audio.wav [--lang fa] [--threads N] [--beam N]\n                    \
             [--prompt TEXT] [--context-file FILE] [--score X] [--progress]\n  \
             fa-transcribe langs --model fa.tzf --vad silero_vad.onnx\n\n(TinyASR library version {})",
            tinyasr::version()
        );
        exit(if argv.is_empty() { 1 } else { 0 });
    }
    let cmd = argv.remove(0);
    let a = Args { rest: argv };
    match cmd.as_str() {
        "vad" => cmd_vad(a),
        "asr" => cmd_asr(a),
        "langs" => {
            let mut a = a;
            let model = a.need("--model");
            let vad = a.need("--vad");
            a.finish();
            let m = Models::load_file(&model, &vad).unwrap_or_else(|e| die(format!("model load failed: {e}")));
            println!("{}", m.langs().join(" "));
        }
        "--version" => println!("{}", tinyasr::version()),
        _ => die(format!("unknown command: {cmd} (use vad, asr or langs)")),
    }
}
