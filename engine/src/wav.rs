//! Streaming 16 kHz mono 16-bit PCM WAV reader with range seeking.

use std::fs::File;
use std::io::{self, BufReader, Read, Seek, SeekFrom};
use std::path::Path;

pub const SAMPLE_RATE: usize = 16_000;

pub struct Wav {
    r: BufReader<File>,
    data_offset: u64,
    total_samples: usize,
    pos_samples: usize,
    end_samples: usize,
}

impl Wav {
    pub fn open(path: &Path) -> Result<Wav, String> {
        let f = File::open(path).map_err(|e| format!("cannot open {}: {e}", path.display()))?;
        let file_len = f.metadata().map(|m| m.len()).unwrap_or(0);
        let mut r = BufReader::with_capacity(1 << 16, f);

        let mut hdr = [0u8; 12];
        r.read_exact(&mut hdr).map_err(|_| "not a WAV file".to_string())?;
        if &hdr[0..4] != b"RIFF" || &hdr[8..12] != b"WAVE" {
            return Err("not a WAV file".into());
        }

        let (mut ch, mut rate, mut bits, mut fmt) = (0u16, 0u32, 0u16, 0u16);
        loop {
            let mut c = [0u8; 8];
            r.read_exact(&mut c).map_err(|_| "WAV file has no data chunk".to_string())?;
            let len = u32::from_le_bytes([c[4], c[5], c[6], c[7]]);
            if &c[0..4] == b"fmt " {
                let mut b = vec![0u8; len as usize + (len as usize & 1)];
                r.read_exact(&mut b).map_err(|_| "truncated WAV header".to_string())?;
                fmt = u16::from_le_bytes([b[0], b[1]]);
                ch = u16::from_le_bytes([b[2], b[3]]);
                rate = u32::from_le_bytes([b[4], b[5], b[6], b[7]]);
                bits = u16::from_le_bytes([b[14], b[15]]);
            } else if &c[0..4] == b"data" {
                if !(fmt == 1 || fmt == 0xFFFE) || ch != 1 || rate != SAMPLE_RATE as u32 || bits != 16 {
                    return Err(format!(
                        "need 16 kHz mono 16-bit PCM WAV (got ch={ch} rate={rate} bits={bits})"
                    ));
                }
                let data_offset = r.stream_position().map_err(|e| e.to_string())?;
                let bytes = if len != 0 && len != u32::MAX {
                    len as u64
                } else {
                    file_len.saturating_sub(data_offset)
                };
                let total_samples = (bytes / 2) as usize;
                return Ok(Wav {
                    r,
                    data_offset,
                    total_samples,
                    pos_samples: 0,
                    end_samples: total_samples,
                });
            } else {
                let skip = len as i64 + (len as i64 & 1);
                r.seek(SeekFrom::Current(skip)).map_err(|_| "truncated WAV".to_string())?;
            }
        }
    }

    pub fn duration_s(&self) -> f64 {
        self.total_samples as f64 / SAMPLE_RATE as f64
    }

    /// Restrict reads to `[start_s, end_s]` inside the WAV without creating a temp file.
    pub fn seek_range(&mut self, start_s: f64, end_s: f64) -> Result<(), String> {
        let s = ((start_s.max(0.0) * SAMPLE_RATE as f64).round() as usize).min(self.total_samples);
        let e = ((end_s.max(start_s) * SAMPLE_RATE as f64).round() as usize).min(self.total_samples);
        self.r
            .seek(SeekFrom::Start(self.data_offset + (s as u64) * 2))
            .map_err(|err| format!("wav seek failed: {err}"))?;
        self.pos_samples = s;
        self.end_samples = e;
        Ok(())
    }

    /// Fill `out` with up to `max` f32 samples in [-1, 1]; returns false at end of range.
    pub fn read(&mut self, out: &mut Vec<f32>, max: usize) -> Result<bool, String> {
        out.clear();
        let left = self.end_samples.saturating_sub(self.pos_samples);
        let want = left.min(max);
        if want == 0 {
            return Ok(false);
        }
        let mut buf = vec![0u8; want * 2];
        let mut got = 0;
        while got < buf.len() {
            match self.r.read(&mut buf[got..]) {
                Ok(0) => break,
                Ok(k) => got += k,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => return Err(format!("read failed: {e}")),
            }
        }
        let n = got / 2;
        self.pos_samples += n;
        out.extend(
            buf[..n * 2]
                .chunks_exact(2)
                .map(|s| i16::from_le_bytes([s[0], s[1]]) as f32 / 32768.0),
        );
        Ok(n > 0)
    }
}
