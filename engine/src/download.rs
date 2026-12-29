//! Resumable atomic .gz downloader (via system curl + pure-Rust flate2 gunzip)
//! and automatic FFmpeg provisioning.

use std::fs::{self, File};
use std::io::{self, BufReader, BufWriter};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use flate2::read::GzDecoder;

const FFMPEG_STATIC_BASE: &str =
    "https://github.com/eugeneware/ffmpeg-static/releases/latest/download";

pub fn file_size(path: &Path) -> u64 {
    fs::metadata(path).map(|m| m.len()).unwrap_or(0)
}

/// Download a `.gz` URL atomically (resumable with curl `-C -`), gunzip with flate2,
/// verify unpacked size >= `min_bytes`, and move into `dest`.
pub fn download_gz_atomic(url: &str, dest: &Path, min_bytes: u64, label: &str) -> Result<(), String> {
    if dest.exists() {
        let sz = file_size(dest);
        if sz >= min_bytes {
            return Ok(());
        }
        eprintln!("Existing {label} looks incomplete ({sz} bytes); re-downloading...");
        let _ = fs::remove_file(dest);
    }
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
    }

    let part = PathBuf::from(format!("{}.gz.part", dest.display()));
    let tmp = PathBuf::from(format!("{}.tmp", dest.display()));

    eprintln!("Downloading {label} (one time, resumable)...");
    fetch_url(url, &part)?;

    eprintln!("Unpacking {label}...");
    let unpack_res = (|| -> io::Result<u64> {
        let in_f = File::open(&part)?;
        let mut gz = GzDecoder::new(BufReader::with_capacity(1 << 16, in_f));
        let out_f = File::create(&tmp)?;
        let mut out_w = BufWriter::with_capacity(1 << 16, out_f);
        io::copy(&mut gz, &mut out_w)?;
        Ok(file_size(&tmp))
    })();

    let unpacked = match unpack_res {
        Ok(sz) => sz,
        Err(e) => {
            let _ = fs::remove_file(&part);
            let _ = fs::remove_file(&tmp);
            return Err(format!("Download of {label} is corrupt ({e}); please run again."));
        }
    };

    if unpacked < min_bytes {
        let _ = fs::remove_file(&part);
        let _ = fs::remove_file(&tmp);
        return Err(format!(
            "Download of {label} incomplete ({unpacked} bytes < {min_bytes} expected)."
        ));
    }

    fs::rename(&tmp, dest).map_err(|e| format!("cannot finalize {}: {e}", dest.display()))?;
    let _ = fs::remove_file(&part);
    Ok(())
}

fn fetch_url(url: &str, dest: &Path) -> Result<(), String> {
    let curl = if cfg!(windows) { "curl.exe" } else { "curl" };
    let status = Command::new(curl)
        .args([
            "-L",
            "--fail",
            "--retry",
            "3",
            "--retry-delay",
            "2",
            "-C",
            "-",
            "--progress-bar",
            "-o",
        ])
        .arg(dest)
        .arg(url)
        .status();

    match status {
        Ok(s) if s.success() => return Ok(()),
        Ok(s) => {
            // If server rejected partial range (HTTP 416) or stale .part, retry clean once
            if dest.exists() {
                let _ = fs::remove_file(dest);
                let retry = Command::new(curl)
                    .args(["-L", "--fail", "--retry", "3", "--retry-delay", "2", "--progress-bar", "-o"])
                    .arg(dest)
                    .arg(url)
                    .status();
                if let Ok(rs) = retry {
                    if rs.success() {
                        return Ok(());
                    }
                }
            }
            return Err(format!("curl failed (exit {:?}) for {url}", s.code()));
        }
        Err(_) if cfg!(windows) => {
            // Fallback for older Windows without curl.exe
            let ps = Command::new("powershell")
                .args([
                    "-NoProfile",
                    "-Command",
                    &format!(
                        "Invoke-WebRequest -Uri '{}' -OutFile '{}'",
                        url.replace('\'', "''"),
                        dest.display().to_string().replace('\'', "''")
                    ),
                ])
                .status()
                .map_err(|e| format!("failed to run powershell for download: {e}"))?;
            if ps.success() {
                return Ok(());
            }
            Err(format!("download failed for {url}"))
        }
        Err(e) => Err(format!("cannot run {curl} to download {url}: {e}")),
    }
}

fn ffmpeg_asset() -> Option<(&'static str, &'static str)> {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("linux", "x86_64") => Some(("ffmpeg-linux-x64.gz", "ffmpeg")),
        ("linux", "aarch64") => Some(("ffmpeg-linux-arm64.gz", "ffmpeg")),
        ("macos", "aarch64") => Some(("ffmpeg-darwin-arm64.gz", "ffmpeg")),
        ("macos", "x86_64") => Some(("ffmpeg-darwin-x64.gz", "ffmpeg")),
        ("windows", "x86_64") => Some(("ffmpeg-win32-x64.gz", "ffmpeg.exe")),
        _ => None,
    }
}

fn is_working_ffmpeg(bin: &Path) -> bool {
    Command::new(bin)
        .arg("-version")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

/// Find `ffmpeg` on PATH or in `data_dir/bin/`; if missing, auto-download a static binary.
pub fn ensure_ffmpeg(data_dir: &Path) -> Result<PathBuf, String> {
    let sys_name = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };
    if is_working_ffmpeg(Path::new(sys_name)) {
        return Ok(PathBuf::from(sys_name));
    }

    let local_bin = data_dir.join("bin").join(sys_name);
    if local_bin.exists() && is_working_ffmpeg(&local_bin) {
        return Ok(local_bin);
    }

    let (asset, _) = ffmpeg_asset().ok_or_else(|| {
        "ffmpeg not found on PATH and no automatic static build is available for this platform. Please install ffmpeg."
            .to_string()
    })?;

    let url = format!("{FFMPEG_STATIC_BASE}/{asset}");
    download_gz_atomic(&url, &local_bin, 10_000_000, "FFmpeg (one-time prerequisite, ~25 MB)")?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut perms = fs::metadata(&local_bin)
            .map_err(|e| e.to_string())?
            .permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&local_bin, perms).map_err(|e| e.to_string())?;
    }

    if !is_working_ffmpeg(&local_bin) {
        let _ = fs::remove_file(&local_bin);
        return Err("Downloaded FFmpeg binary failed to run. Please install ffmpeg manually.".into());
    }
    Ok(local_bin)
}
