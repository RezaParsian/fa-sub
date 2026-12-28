# Persian subtitles with whisper.cpp + Silero VAD + chunked resume + Persian SRT cleanup
# Usage: .\fa-sub.ps1 video.mp4   ->   video.srt next to the video
#        .\fa-sub.ps1 -SelectModel   (pick/download a model and save it as default)
param(
  [Parameter(Position=0)][string]$Video = "",
  [string]$Model = "",
  [switch]$SelectModel,
  [string]$Lang = "fa",
  [string]$Output = "",
  [int]$Threads = [Environment]::ProcessorCount,
  [int]$BeamSize = 2,
  [int]$MaxLen = 42,
  [int]$MaxLines = 1,
  [int]$ChunkSec = 180,
  [string]$Prompt = "",
  [switch]$Rtl,
  [switch]$NoVad,
  [switch]$Filter,
  [switch]$Fresh,
  [switch]$KeepCache
)
$ErrorActionPreference = "Stop"

if (-not $Video -and -not $SelectModel) {
  throw "Usage: .\fa-sub.ps1 <video-or-audio-file> [-Model <preset>] | .\fa-sub.ps1 -SelectModel"
}
if ($Video) {
  if (-not (Test-Path -LiteralPath $Video)) { throw "File not found: $Video" }
  $RequiredTools = @("git","cmake","ffmpeg","ffprobe")
} else {
  $RequiredTools = @("git")
}
foreach ($cmd in $RequiredTools) {
  if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { throw "Missing required tool: $cmd - install it first." }
}

$Python = $null
foreach ($py in "python3","python") {
  $found = Get-Command $py -ErrorAction SilentlyContinue
  if ($found) { $Python = $found.Source; break }
}

$Root   = Split-Path -Parent $MyInvocation.MyCommand.Path
$Wdir   = if ($env:WHISPER_DIR) { $env:WHISPER_DIR } else { Join-Path $Root "whisper.cpp" }
$Helper = Join-Path $Root "fa_sub_helper.py"
$HfBase = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main"

$ModelUrl = $null
$ModelMinBytes = 10000000
$DefaultPreset = "turbo"

# Model catalog (order = menu order)
$ModelCatalog = @(
  [pscustomobject]@{ Preset="small";    Aliases=@("small","small-q5_1");                                File="ggml-small-q5_1.bin";           Size="~190 MB";  MinBytes=150000000; Notes="Fastest, lowest Persian accuracy" },
  [pscustomobject]@{ Preset="medium";   Aliases=@("medium","medium-q5_0");                              File="ggml-medium-q5_0.bin";          Size="~540 MB";  MinBytes=480000000; Notes="Good accuracy, slower than turbo" },
  [pscustomobject]@{ Preset="turbo";    Aliases=@("turbo","large-v3-turbo","large-v3-turbo-q5_0");      File="ggml-large-v3-turbo-q5_0.bin";  Size="~574 MB";  MinBytes=500000000; Notes="Best speed/accuracy balance (recommended)" },
  [pscustomobject]@{ Preset="turbo-q8"; Aliases=@("turbo-q8","large-v3-turbo-q8_0");                    File="ggml-large-v3-turbo-q8_0.bin";  Size="~874 MB";  MinBytes=800000000; Notes="Slightly more accurate turbo, more RAM" },
  [pscustomobject]@{ Preset="large";    Aliases=@("large","large-v3","large-v3-q5_0");                 File="ggml-large-v3-q5_0.bin";        Size="~1.08 GB"; MinBytes=950000000; Notes="Highest accuracy, slowest on CPU" }
)
function Find-ModelEntry([string]$Name) {
  if (-not $Name) { return $null }
  return $ModelCatalog | Where-Object { $_.Aliases -contains $Name.Trim() } | Select-Object -First 1
}

# Remembered model choice (per user, outside the repo)
$ConfigDir = Join-Path $env:APPDATA "fa-sub"
$ModelChoiceFile = Join-Path $ConfigDir "model"
$SavedPreset = $null
if (Test-Path -LiteralPath $ModelChoiceFile) {
  $entry = Find-ModelEntry ((Get-Content -LiteralPath $ModelChoiceFile -TotalCount 1) -as [string])
  if ($entry) { $SavedPreset = $entry.Preset }
}

function Test-Interactive {
  return [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
}

function Select-ModelInteractive {
  $current = if ($SavedPreset) { $SavedPreset } else { $DefaultPreset }
  $defaultNum = 1
  Write-Host ""
  Write-Host "Select the Whisper model to use (downloaded once, then reused):"
  Write-Host ""
  Write-Host ("  {0,-3} {1,-9} {2,-9} {3,-12} {4}" -f "#", "Preset", "Size", "Status", "Notes")
  for ($i = 0; $i -lt $ModelCatalog.Count; $i++) {
    $m = $ModelCatalog[$i]
    $p = Join-Path $Wdir ("models\" + $m.File)
    $status = if ((Test-Path -LiteralPath $p) -and ((Get-Item -LiteralPath $p).Length -ge $m.MinBytes)) { "downloaded" } else { "-" }
    $mark = " "
    if ($m.Preset -eq $current) { $mark = "*"; $defaultNum = $i + 1 }
    Write-Host ("{0} {1,-3} {2,-9} {3,-9} {4,-12} {5}" -f $mark, "$($i + 1))", $m.Preset, $m.Size, $status, $m.Notes)
  }
  Write-Host ""
  Write-Host "  Tip: run with -SelectModel to change this later, or -Model <preset> for a single run."
  while ($true) {
    $ans = (Read-Host "  Your choice [1-$($ModelCatalog.Count)] (Enter = $defaultNum)").Trim()
    if (-not $ans) { $ans = "$defaultNum" }
    $num = 0
    if ([int]::TryParse($ans, [ref]$num) -and $num -ge 1 -and $num -le $ModelCatalog.Count) {
      $chosen = $ModelCatalog[$num - 1].Preset; break
    }
    $entry = Find-ModelEntry $ans
    if ($entry) { $chosen = $entry.Preset; break }
    Write-Host "  Invalid choice: $ans"
  }
  if (-not (Test-Path -LiteralPath $ConfigDir)) { New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null }
  Set-Content -LiteralPath $ModelChoiceFile -Value $chosen
  Write-Host "  Saved default model: $chosen ($ModelChoiceFile)"
  Write-Host ""
  return $chosen
}

# Priority: -SelectModel > -Model > $env:WHISPER_MODEL > saved choice > first-run menu > turbo
if ($SelectModel) {
  if (-not (Test-Interactive)) { throw "-SelectModel needs an interactive console (or use -Model <preset>)." }
  $Model = Select-ModelInteractive
} elseif ($Model) {
  # explicit -Model for this run only
} elseif ($env:WHISPER_MODEL) {
  $Model = $env:WHISPER_MODEL
} elseif ($SavedPreset) {
  $Model = $SavedPreset
} elseif (Test-Interactive) {
  $Model = Select-ModelInteractive
} else {
  $Model = $DefaultPreset
}

$ModelEntry = Find-ModelEntry $Model
if ($ModelEntry) {
  $ModelPath = Join-Path $Wdir ("models\" + $ModelEntry.File)
  $ModelUrl  = "$HfBase/$($ModelEntry.File)"
  $ModelLabel = "{0} ({1})" -f ($ModelEntry.File -replace '^ggml-','' -replace '\.bin$',''), $ModelEntry.Size
  $ModelMinBytes = $ModelEntry.MinBytes
} elseif (Test-Path -LiteralPath $Model) {
  $ModelPath = (Resolve-Path -LiteralPath $Model).Path
  $ModelLabel = Split-Path -Leaf $ModelPath
  $ModelMinBytes = 1000000
} else {
  throw "Unknown model preset or missing file: $Model (valid: $(($ModelCatalog | ForEach-Object { $_.Preset }) -join ', '))"
}

function Download-Atomic([string]$Url, [string]$Dest, [long]$MinBytes, [string]$Label) {
  if (Test-Path -LiteralPath $Dest) {
    $sz = (Get-Item -LiteralPath $Dest).Length
    if ($sz -ge $MinBytes) { return }
    Write-Warning "Existing $Label looks incomplete ($sz bytes); re-downloading..."
    Remove-Item -LiteralPath $Dest -Force
  }
  $dir = Split-Path -Parent $Dest
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $part = "$Dest.part"
  Write-Host "Downloading $Label (one time)..."
  if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
    & curl.exe -L --fail --retry 3 --retry-delay 2 -C - --progress-bar -o $part $Url
    if ($LASTEXITCODE -ne 0) { throw "Download failed for $Label" }
  } else {
    Invoke-WebRequest -Uri $Url -OutFile $part
  }
  $partSz = (Get-Item -LiteralPath $part).Length
  if ($partSz -lt $MinBytes) { throw "Download incomplete ($partSz bytes < $MinBytes expected)." }
  Move-Item -LiteralPath $part -Destination $Dest -Force
}

if (-not (Test-Path -LiteralPath $Wdir)) {
  git clone --depth 1 https://github.com/ggml-org/whisper.cpp.git $Wdir
}
if ($ModelUrl) {
  Download-Atomic -Url $ModelUrl -Dest $ModelPath -MinBytes $ModelMinBytes -Label $ModelLabel
}
if (-not $Video) {
  Write-Host "Model ready: $ModelLabel -> $ModelPath"
  exit 0
}

$VadModel = $null
if (-not $NoVad) {
  $cand1 = Join-Path $Wdir "models\ggml-silero-v6.2.0.bin"
  $cand2 = Join-Path $Wdir "models\for-tests-silero-v6.2.0-ggml.bin"
  if ((Test-Path -LiteralPath $cand1) -and ((Get-Item -LiteralPath $cand1).Length -ge 500000)) {
    $VadModel = $cand1
  } elseif ((Test-Path -LiteralPath $cand2) -and ((Get-Item -LiteralPath $cand2).Length -ge 500000)) {
    $VadModel = $cand2
  } else {
    $VadModel = $cand1
    Download-Atomic -Url "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin" -Dest $VadModel -MinBytes 500000 -Label "Silero VAD v6.2.0 (~0.9 MB)"
  }
}

$BuildDir = Join-Path $Wdir "build"
$Bin = Get-ChildItem -Path $BuildDir -Recurse -Filter "whisper-cli.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
$VadBin = Get-ChildItem -Path $BuildDir -Recurse -Filter "whisper-vad-speech-segments.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $Bin -or (-not $NoVad -and -not $VadBin)) {
  Write-Host "Building whisper-cli..."
  cmake -S $Wdir -B $BuildDir -DCMAKE_BUILD_TYPE=Release
  cmake --build $BuildDir --target whisper-cli whisper-vad-speech-segments --config Release -j $Threads
  $Bin = Get-ChildItem -Path $BuildDir -Recurse -Filter "whisper-cli.exe" | Select-Object -First 1
  $VadBin = Get-ChildItem -Path $BuildDir -Recurse -Filter "whisper-vad-speech-segments.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
}

$AbsVideo = (Resolve-Path -LiteralPath $Video).Path
$Base = [System.IO.Path]::Combine(
  [System.IO.Path]::GetDirectoryName($AbsVideo),
  [System.IO.Path]::GetFileNameWithoutExtension($AbsVideo))
$OutSrt = if ($Output) { $Output } else { "$Base.srt" }

$VidInfo = Get-Item -LiteralPath $AbsVideo
$KeyRaw = "$AbsVideo|$($VidInfo.Length)|$($VidInfo.LastWriteTimeUtc.Ticks)|$(Split-Path -Leaf $ModelPath)|$Lang|$BeamSize|$(-not $NoVad)|$Filter|$ChunkSec|$Prompt"
$Sha = [System.Security.Cryptography.SHA256]::Create()
$HashBytes = $Sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($KeyRaw))
$CacheKey = ([System.BitConverter]::ToString($HashBytes).Replace("-","").ToLower()).Substring(0,16)

$CacheRoot = Join-Path $env:LOCALAPPDATA "fa-sub"
$CacheDir  = Join-Path $CacheRoot $CacheKey
$ChunksDir = Join-Path $CacheDir "chunks"
if ($Fresh -and (Test-Path -LiteralPath $CacheDir)) { Remove-Item -LiteralPath $CacheDir -Recurse -Force }
New-Item -ItemType Directory -Path $ChunksDir -Force | Out-Null

$Wav = Join-Path $CacheDir "audio.wav"
if (-not (Test-Path -LiteralPath $Wav)) {
  Write-Host "[1/3] Extracting audio..."
  $TmpWav = Join-Path $CacheDir "audio.tmp.wav"
  $FfArgs = @("-y", "-v", "error", "-i", $AbsVideo)
  if ($Filter) { $FfArgs += @("-af", "highpass=f=80,lowpass=f=7600") }
  $FfArgs += @("-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", $TmpWav)
  & ffmpeg @FfArgs
  if ($LASTEXITCODE -ne 0) { throw "ffmpeg audio extraction failed." }
  Move-Item -LiteralPath $TmpWav -Destination $Wav -Force
} else {
  Write-Host "[1/3] Reusing cached audio from previous run."
}

$Duration = [double](& ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 $Wav)
Write-Host ("      File: {0} ({1:N0}s) | Model: {2} | Threads: {3}" -f (Split-Path -Leaf $AbsVideo), $Duration, $ModelLabel, $Threads)

$WhisperArgs = @(
  "-m", $ModelPath,
  "-l", $Lang,
  "-t", "$Threads",
  "-bs", "$BeamSize",
  "-bo", "$BeamSize",
  "--temperature", "0.0",
  "--temperature-inc", "0.2",
  "--entropy-thold", "2.0",
  "--logprob-thold", "-1.2",
  "--no-speech-thold", "0.6",
  "--suppress-nst"
)
if ($Prompt) {
  $WhisperArgs += @("--prompt", $Prompt, "--carry-initial-prompt", "--max-context", "64")
} else {
  $WhisperArgs += @("--max-context", "0")
}
if (-not $NoVad -and $VadModel) {
  $WhisperArgs += @("--vad", "-vm", $VadModel, "-vt", "0.45", "-vspd", "250", "-vsd", "300", "-vmsd", "15", "-vp", "100")
}

$UseChunking = ($null -ne $Python) -and (Test-Path -LiteralPath $Helper) -and ($ChunkSec -gt 0)
if ($UseChunking) {
  $ChunksJson = Join-Path $CacheDir "chunks.json"
  if (-not (Test-Path -LiteralPath $ChunksJson)) {
    $VadLog = Join-Path $CacheDir "vad.log"
    if (-not $NoVad -and $VadBin -and $VadModel) {
      & $VadBin.FullName -vm $VadModel -vt 0.45 -vspd 250 -vsd 300 -f $Wav *> $VadLog
    } else {
      "" | Set-Content -LiteralPath $VadLog
    }
    $MaxChunkSec = $ChunkSec + [int][Math]::Ceiling($ChunkSec / 3.0)
    & $Python $Helper plan-chunks --vad-output $VadLog --duration $Duration --target-chunk-s $ChunkSec --max-chunk-s $MaxChunkSec --out $ChunksJson | Out-Null
  }

  $Chunks = Get-Content -LiteralPath $ChunksJson -Raw | ConvertFrom-Json
  $Total = $Chunks.Count
  Write-Host "[2/3] Transcribing in $Total chunk(s)..."

  foreach ($ch in $Chunks) {
    $idx = [int]$ch.index
    $pad = $idx.ToString("0000")
    $doneFile = Join-Path $ChunksDir "chunk_$pad.done"
    $srtFile  = Join-Path $ChunksDir "chunk_$pad.srt"
    $num = $idx + 1
    if ((Test-Path -LiteralPath $doneFile) -and (Test-Path -LiteralPath $srtFile)) {
      Write-Host "      [$num/$Total] $($ch.start)s -> $($ch.end)s (cached)"
      continue
    }
    Write-Host "      [$num/$Total] $($ch.start)s -> $($ch.end)s ..."
    $tmpWav = Join-Path $ChunksDir "chunk_$pad.tmp.wav"
    $tmpPrefix = Join-Path $ChunksDir "chunk_$pad.tmp"
    $inWav = $Wav
    if ($Total -gt 1) {
      & ffmpeg -y -v error -ss "$($ch.start)" -to "$($ch.end)" -i $Wav -c copy $tmpWav
      $inWav = $tmpWav
    }
    & $Bin.FullName @WhisperArgs -f $inWav -osrt -of $tmpPrefix
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath "$tmpPrefix.srt")) {
      throw "whisper-cli failed on chunk $num"
    }
    Move-Item -LiteralPath "$tmpPrefix.srt" -Destination $srtFile -Force
    if (Test-Path -LiteralPath $tmpWav) { Remove-Item -LiteralPath $tmpWav -Force }
    "" | Set-Content -LiteralPath $doneFile
  }

  Write-Host "[3/3] Merging & formatting Persian subtitles..."
  $MergeArgs = @($Helper, "merge-and-clean", "--chunks", $ChunksJson, "--chunks-dir", $ChunksDir, "--output", $OutSrt, "--max-len", "$MaxLen", "--max-lines", "$MaxLines")
  if ($Rtl) { $MergeArgs += "--rtl" }
  & $Python @MergeArgs
} else {
  Write-Host "[2/3] Transcribing (single pass)..."
  $TmpPrefix = Join-Path $CacheDir "full.tmp"
  if ($Python -and (Test-Path -LiteralPath $Helper)) {
    & $Bin.FullName @WhisperArgs -f $Wav -pp -osrt -of $TmpPrefix
    Write-Host "[3/3] Formatting Persian subtitles..."
    $MergeArgs = @($Helper, "merge-and-clean", "--input", "$TmpPrefix.srt", "--output", $OutSrt, "--max-len", "$MaxLen", "--max-lines", "$MaxLines")
    if ($Rtl) { $MergeArgs += "--rtl" }
    & $Python @MergeArgs
  } else {
    & $Bin.FullName @WhisperArgs -f $Wav --max-len $MaxLen --split-on-word -pp -osrt -of $TmpPrefix
    Move-Item -LiteralPath "$TmpPrefix.srt" -Destination $OutSrt -Force
  }
}

if (-not $KeepCache) { Remove-Item -LiteralPath $CacheDir -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host "Done: $OutSrt"
