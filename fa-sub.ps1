# Persian subtitles with TinyASR (on-device, ~35 MB model) + Silero VAD + chunked resume + Persian SRT cleanup
# Usage: .\fa-sub.ps1 video.mp4   ->   video.srt next to the video
#        .\fa-sub.ps1 -SelectModel   (pick/download a model and save it as default)
# Needs: git, ffmpeg (with ffprobe), python, and Rust (cargo, https://rustup.rs) for the one-time engine build.
param(
  [Parameter(Position=0)][string]$Video = "",
  [string]$Model = "",
  [switch]$SelectModel,
  [string]$Lang = "fa",
  [string]$Output = "",
  [int]$Threads = [Environment]::ProcessorCount,
  [int]$BeamSize = 4,
  [int]$MaxLen = 42,
  [int]$MaxLines = 1,
  [int]$ChunkSec = 180,
  [string]$Prompt = "",
  [switch]$NoBias,
  [switch]$Rtl,
  [switch]$NoVad,
  [switch]$Filter,
  [switch]$Fresh,
  [switch]$KeepCache
)
$ErrorActionPreference = "Stop"

if (-not $Video -and -not $SelectModel) {
  throw "Usage: .\fa-sub.ps1 <video-or-audio-file> [-Model fa|en-fa] | .\fa-sub.ps1 -SelectModel"
}
if ($NoVad) { Write-Warning "-NoVad is ignored (TinyASR always uses its built-in Silero VAD)." }
if ($Video) {
  if (-not (Test-Path -LiteralPath $Video)) { throw "File not found: $Video" }
  $RequiredTools = @("git","ffmpeg","ffprobe")
} else {
  $RequiredTools = @()
}
foreach ($cmd in $RequiredTools) {
  if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { throw "Missing required tool: $cmd - install it first." }
}

$Python = $null
foreach ($py in "python3","python","py") {
  $found = Get-Command $py -ErrorAction SilentlyContinue
  if ($found) { $Python = $found.Source; break }
}
if ($Video -and -not $Python) { throw "Missing required tool: python - install it first." }

$Root      = Split-Path -Parent $MyInvocation.MyCommand.Path
$Helper    = Join-Path $Root "fa_sub_helper.py"
$Glossary  = Join-Path $Root "glossary.txt"
$Tdir      = Join-Path $Root "tinyasr"
$EngineDir = Join-Path $Root "engine"
$Bin       = Join-Path $EngineDir "target\release\fa-transcribe.exe"
$ModelsDir = Join-Path $Root "models"

# Pinned TinyASR revision (library + model files must match); bump deliberately.
$TinyAsrRepo = "https://github.com/dkaraush/tinyasr"
$TinyAsrRev  = "8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0"
$RawBase     = "https://raw.githubusercontent.com/dkaraush/tinyasr/$TinyAsrRev/models"

$ModelUrl = $null
$ModelMinBytes = 10000000
$DefaultPreset = "fa"

# Model catalog (order = menu order); MinBytes = uncompressed size floor
$ModelCatalog = @(
  [pscustomobject]@{ Preset="fa";    Aliases=@("fa","persian");          File="fa.tzf";    Size="~34 MB"; MinBytes=30000000; Notes="Persian only (recommended)" },
  [pscustomobject]@{ Preset="en-fa"; Aliases=@("en-fa","fa-en","mixed"); File="en-fa.tzf"; Size="~29 MB"; MinBytes=25000000; Notes="Persian + English words (mixed / technical talk)" }
)
function Find-ModelEntry([string]$Name) {
  if (-not $Name) { return $null }
  return $ModelCatalog | Where-Object { $_.Aliases -contains $Name.Trim() } | Select-Object -First 1
}

# Remembered model choice (per user, outside the repo)
$ConfigDir = Join-Path $env:APPDATA "fa-sub"
$ModelChoiceFile = Join-Path $ConfigDir "tinyasr-model"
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
  Write-Host "Select the TinyASR model to use (downloaded once, then reused):"
  Write-Host ""
  Write-Host ("  {0,-3} {1,-9} {2,-9} {3,-12} {4}" -f "#", "Preset", "Size", "Status", "Notes")
  for ($i = 0; $i -lt $ModelCatalog.Count; $i++) {
    $m = $ModelCatalog[$i]
    $p = Join-Path $ModelsDir $m.File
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

# Priority: -SelectModel > -Model > $env:FA_SUB_MODEL > saved choice > first-run menu > fa
if ($SelectModel) {
  if (-not (Test-Interactive)) { throw "-SelectModel needs an interactive console (or use -Model <preset>)." }
  $Model = Select-ModelInteractive
} elseif ($Model) {
  # explicit -Model for this run only
} elseif ($env:FA_SUB_MODEL) {
  $Model = $env:FA_SUB_MODEL
} elseif ($SavedPreset) {
  $Model = $SavedPreset
} elseif (Test-Interactive) {
  $Model = Select-ModelInteractive
} else {
  $Model = $DefaultPreset
}

$ModelEntry = Find-ModelEntry $Model
if ($ModelEntry) {
  $ModelPath = Join-Path $ModelsDir $ModelEntry.File
  $ModelUrl  = "$RawBase/$($ModelEntry.File).gz"
  $ModelLabel = "{0} ({1})" -f ($ModelEntry.File -replace '\.tzf$',''), $ModelEntry.Size
  $ModelMinBytes = $ModelEntry.MinBytes
} elseif (Test-Path -LiteralPath $Model) {
  $ModelPath = (Resolve-Path -LiteralPath $Model).Path
  $ModelLabel = Split-Path -Leaf $ModelPath
  $ModelMinBytes = 1000000
} else {
  throw "Unknown model preset or missing file: $Model (valid: $(($ModelCatalog | ForEach-Object { $_.Preset }) -join ', '), or a .tzf path)"
}

# Atomic download of a .gz, unpacked with .NET, so interrupted downloads never corrupt the cache
function Download-GzAtomic([string]$Url, [string]$Dest, [long]$MinBytes, [string]$Label) {
  if (Test-Path -LiteralPath $Dest) {
    $sz = (Get-Item -LiteralPath $Dest).Length
    if ($sz -ge $MinBytes) { return }
    Write-Warning "Existing $Label looks incomplete ($sz bytes); re-downloading..."
    Remove-Item -LiteralPath $Dest -Force
  }
  $dir = Split-Path -Parent $Dest
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $part = "$Dest.gz.part"
  $tmp  = "$Dest.tmp"
  Write-Host "Downloading $Label (one time)..."
  if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
    & curl.exe -L --fail --retry 3 --retry-delay 2 -C - --progress-bar -o $part $Url
    if ($LASTEXITCODE -ne 0) { throw "Download failed for $Label" }
  } else {
    Invoke-WebRequest -Uri $Url -OutFile $part
  }
  try {
    $in  = [System.IO.File]::OpenRead($part)
    $gz  = New-Object System.IO.Compression.GZipStream($in, [System.IO.Compression.CompressionMode]::Decompress)
    $out = [System.IO.File]::Create($tmp)
    $gz.CopyTo($out)
  } catch {
    Remove-Item -LiteralPath $part, $tmp -Force -ErrorAction SilentlyContinue
    throw "Download of $Label is corrupt; please run again."
  } finally {
    if ($out) { $out.Dispose() }; if ($gz) { $gz.Dispose() }; if ($in) { $in.Dispose() }
  }
  $unpacked = (Get-Item -LiteralPath $tmp).Length
  if ($unpacked -lt $MinBytes) {
    Remove-Item -LiteralPath $part, $tmp -Force -ErrorAction SilentlyContinue
    throw "Download of $Label incomplete ($unpacked bytes < $MinBytes expected)."
  }
  Move-Item -LiteralPath $tmp -Destination $Dest -Force
  Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
}

if ($ModelUrl) {
  Download-GzAtomic -Url $ModelUrl -Dest $ModelPath -MinBytes $ModelMinBytes -Label "TinyASR model $ModelLabel"
}
if (-not $Video) {
  Write-Host "Model ready: $ModelLabel -> $ModelPath"
  exit 0
}

$VadModel = Join-Path $ModelsDir "silero_vad.onnx"
Download-GzAtomic -Url "$RawBase/silero_vad.onnx.gz" -Dest $VadModel -MinBytes 1500000 -Label "Silero VAD (~2 MB)"

function Get-TinyAsrHead {
  if (-not (Test-Path -LiteralPath (Join-Path $Tdir ".git"))) { return "" }
  $h = & git -C $Tdir rev-parse HEAD 2>$null
  if ($LASTEXITCODE -ne 0) { return "" }
  return ($h | Out-String).Trim()
}

# Sparse, blob-less fetch of the pinned revision: only src/ + include/ (the full repo is ~11 GB)
function Ensure-TinyAsrSource {
  if ((Test-Path -LiteralPath (Join-Path $Tdir "src\lib.rs")) -and ((Get-TinyAsrHead) -eq $TinyAsrRev)) { return }
  Write-Host "Fetching TinyASR source (sparse, pinned $($TinyAsrRev.Substring(0,10)))..."
  if (-not (Test-Path -LiteralPath $Tdir)) { New-Item -ItemType Directory -Path $Tdir -Force | Out-Null }
  if (-not (Test-Path -LiteralPath (Join-Path $Tdir ".git"))) {
    & git -C $Tdir init -q; if ($LASTEXITCODE -ne 0) { throw "git init failed" }
    & git -C $Tdir remote add origin $TinyAsrRepo
  }
  & git -C $Tdir sparse-checkout set src include; if ($LASTEXITCODE -ne 0) { throw "git sparse-checkout failed" }
  & git -C $Tdir fetch -q --depth 1 --filter=blob:none origin $TinyAsrRev; if ($LASTEXITCODE -ne 0) { throw "git fetch failed" }
  & git -C $Tdir -c advice.detachedHead=false checkout -q --force FETCH_HEAD; if ($LASTEXITCODE -ne 0) { throw "git checkout failed" }
}

$NeedsBuild = $true
if (Test-Path -LiteralPath $Bin) {
  $binTime = (Get-Item -LiteralPath $Bin).LastWriteTimeUtc
  $srcNewer = @("src\main.rs","Cargo.toml") | Where-Object { (Get-Item -LiteralPath (Join-Path $EngineDir $_)).LastWriteTimeUtc -gt $binTime }
  $NeedsBuild = [bool]$srcNewer -or ((Get-TinyAsrHead) -ne $TinyAsrRev)
}
if ($NeedsBuild) {
  if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    $cargoHome = Join-Path $env:USERPROFILE ".cargo\bin"
    if (Test-Path -LiteralPath (Join-Path $cargoHome "cargo.exe")) { $env:PATH = "$cargoHome;$env:PATH" }
  }
  if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw "Missing required tool: cargo (Rust) - install it once from https://rustup.rs and run again."
  }
  Ensure-TinyAsrSource
  Write-Host "Building TinyASR engine (one time, ~30s)..."
  & cargo build --release --quiet --manifest-path (Join-Path $EngineDir "Cargo.toml")
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Bin)) { throw "Engine build failed." }
  (Get-Item -LiteralPath $Bin).LastWriteTimeUtc = [DateTime]::UtcNow
}

$AbsVideo = (Resolve-Path -LiteralPath $Video).Path
$Base = [System.IO.Path]::Combine(
  [System.IO.Path]::GetDirectoryName($AbsVideo),
  [System.IO.Path]::GetFileNameWithoutExtension($AbsVideo))
$OutSrt = if ($Output) { $Output } else { "$Base.srt" }

$VidInfo = Get-Item -LiteralPath $AbsVideo
$GlossStamp = "none"
if (-not $NoBias -and (Test-Path -LiteralPath $Glossary)) {
  $g = Get-Item -LiteralPath $Glossary
  $GlossStamp = "$($g.Length):$($g.LastWriteTimeUtc.Ticks)"
}
$KeyRaw = "tinyasr:$TinyAsrRev|$AbsVideo|$($VidInfo.Length)|$($VidInfo.LastWriteTimeUtc.Ticks)|$(Split-Path -Leaf $ModelPath)|$Lang|$BeamSize|$Filter|$ChunkSec|$Prompt|$GlossStamp"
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

$Duration = [double]::Parse((& ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 $Wav), [Globalization.CultureInfo]::InvariantCulture)
Write-Host ("      File: {0} ({1:N0}s) | Model: {2} | Threads: {3}" -f (Split-Path -Leaf $AbsVideo), $Duration, $ModelLabel, $Threads)

$AsrArgs = @(
  "asr",
  "--model", $ModelPath,
  "--vad", $VadModel,
  "--lang", $Lang,
  "--threads", "$Threads",
  "--beam", "$BeamSize",
  "--progress"
)
if ($Prompt) { $AsrArgs += @("--prompt", $Prompt) }
if (-not $NoBias -and (Test-Path -LiteralPath $Glossary)) {
  $ContextFile = Join-Path $CacheDir "context.txt"
  & $Python $Helper glossary-terms --glossary $Glossary --out $ContextFile | Out-Null
  if ((Test-Path -LiteralPath $ContextFile) -and ((Get-Item -LiteralPath $ContextFile).Length -gt 0)) {
    $AsrArgs += @("--context-file", $ContextFile)
  }
}

# Native tools write UTF-8 JSON; save stdout bytes untouched (PowerShell 5 would re-encode with '>')
function Invoke-ToFile([string]$Exe, [string[]]$ArgList, [string]$OutFile) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Exe
  $psi.Arguments = ($ArgList | ForEach-Object { '"' + ($_ -replace '\\(?=\\*")', '\\' -replace '"', '\"') + '"' }) -join ' '
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $p = [System.Diagnostics.Process]::Start($psi)
  $fs = [System.IO.File]::Create($OutFile)
  try { $p.StandardOutput.BaseStream.CopyTo($fs) } finally { $fs.Dispose() }
  $p.WaitForExit()
  return $p.ExitCode
}

$ChunksJson = Join-Path $CacheDir "chunks.json"
if (-not (Test-Path -LiteralPath $ChunksJson)) {
  if ($ChunkSec -gt 0) {
    $VadJson = Join-Path $CacheDir "vad.json"
    $rc = Invoke-ToFile $Bin @("vad", "--vad", $VadModel, "--wav", $Wav) $VadJson
    if ($rc -ne 0) { Set-Content -LiteralPath $VadJson -Value "[]" }
    $MaxChunkSec = $ChunkSec + [int][Math]::Ceiling($ChunkSec / 3.0)
    & $Python $Helper plan-chunks --vad-json $VadJson --duration $Duration --target-chunk-s $ChunkSec --max-chunk-s $MaxChunkSec --out $ChunksJson | Out-Null
  } else {
    $d = $Duration.ToString([Globalization.CultureInfo]::InvariantCulture)
    Set-Content -LiteralPath $ChunksJson -Value "[{`"index`": 0, `"start`": 0.0, `"end`": $d}]"
  }
}

$Chunks = @(Get-Content -LiteralPath $ChunksJson -Raw | ConvertFrom-Json)
$Total = $Chunks.Count
Write-Host "[2/3] Transcribing in $Total chunk(s) with TinyASR (lang: $Lang, beam: $BeamSize)..."

foreach ($ch in $Chunks) {
  $idx = [int]$ch.index
  $pad = $idx.ToString("0000")
  $doneFile = Join-Path $ChunksDir "chunk_$pad.done"
  $outFile  = Join-Path $ChunksDir "chunk_$pad.json"
  $num = $idx + 1
  if ((Test-Path -LiteralPath $doneFile) -and (Test-Path -LiteralPath $outFile)) {
    Write-Host "      [$num/$Total] $($ch.start)s -> $($ch.end)s (cached)"
    continue
  }
  Write-Host "      [$num/$Total] $($ch.start)s -> $($ch.end)s ..."
  $tmpWav  = Join-Path $ChunksDir "chunk_$pad.tmp.wav"
  $tmpJson = Join-Path $ChunksDir "chunk_$pad.tmp.json"
  $inWav = $Wav
  if ($Total -gt 1) {
    & ffmpeg -y -v error -ss "$($ch.start)" -to "$($ch.end)" -i $Wav -c copy $tmpWav
    if ($LASTEXITCODE -ne 0) { throw "ffmpeg failed to cut chunk $num" }
    $inWav = $tmpWav
  }
  $rc = Invoke-ToFile $Bin ($AsrArgs + @("--wav", $inWav)) $tmpJson
  if ($rc -ne 0) {
    Remove-Item -LiteralPath $tmpJson, $tmpWav -Force -ErrorAction SilentlyContinue
    throw "TinyASR failed on chunk $num (exit $rc)"
  }
  Move-Item -LiteralPath $tmpJson -Destination $outFile -Force
  if (Test-Path -LiteralPath $tmpWav) { Remove-Item -LiteralPath $tmpWav -Force }
  "" | Set-Content -LiteralPath $doneFile
}

Write-Host "[3/3] Building & formatting Persian subtitles..."
$MergeArgs = @($Helper, "merge-and-clean", "--chunks", $ChunksJson, "--chunks-dir", $ChunksDir, "--output", $OutSrt, "--max-len", "$MaxLen", "--max-lines", "$MaxLines")
if ($Rtl) { $MergeArgs += "--rtl" }
& $Python @MergeArgs
if ($LASTEXITCODE -ne 0) { throw "Subtitle formatting failed." }

if (-not $KeepCache) { Remove-Item -LiteralPath $CacheDir -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host "Done: $OutSrt"
