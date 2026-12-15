# G-Pilot M0: fetch llama.cpp (CUDA 12.4) and candidate GGUF models, then benchmark each on real Mac screenshots.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$base = Join-Path $env:USERPROFILE 'stacja\gpilot'
$llama = Join-Path $base 'llama'
$models = Join-Path $base 'models'
$res = Join-Path $here 'wyniki'
New-Item -ItemType Directory -Force -Path $llama, $models, $res | Out-Null

function Get-File($url, $dst) {
  if (Test-Path $dst) { return }
  Write-Output "download $url"
  & curl.exe -sSL --retry 3 -o ($dst + '.part') $url
  if ($LASTEXITCODE -ne 0) { throw "download failed: $url" }
  Move-Item -Force ($dst + '.part') $dst
}

function Get-Vram {
  (& nvidia-smi --query-gpu=memory.used,memory.free --format=csv,noheader,nounits) -join ' '
}

$tag = 'b13331'
$exe = Get-ChildItem -Path $llama -Recurse -Filter 'llama-server.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $exe) {
  $z1 = Join-Path $base "llama-$tag.zip"
  $z2 = Join-Path $base "cudart-$tag.zip"
  Get-File "https://github.com/ggml-org/llama.cpp/releases/download/$tag/llama-$tag-bin-win-cuda-12.4-x64.zip" $z1
  Get-File "https://github.com/ggml-org/llama.cpp/releases/download/$tag/cudart-llama-bin-win-cuda-12.4-x64.zip" $z2
  Expand-Archive -Force $z1 $llama
  Expand-Archive -Force $z2 $llama
  Remove-Item $z1, $z2
  $exe = Get-ChildItem -Path $llama -Recurse -Filter 'llama-server.exe' | Select-Object -First 1
}
$dllDir = Split-Path -Parent $exe.FullName
Get-ChildItem -Path $llama -Recurse -Filter 'cudart64_*.dll' | Where-Object { $_.DirectoryName -ne $dllDir } | ForEach-Object { Copy-Item $_.FullName $dllDir -Force }
Get-ChildItem -Path $llama -Recurse -Filter 'cublas*.dll' | Where-Object { $_.DirectoryName -ne $dllDir } | ForEach-Object { Copy-Item $_.FullName $dllDir -Force }

$hf = 'https://huggingface.co'
$cands = @(
  @{ name = 'holo31-0.8b-q8'; m = "$hf/mradermacher/Holo-3.1-0.8B-GGUF/resolve/main/Holo-3.1-0.8B.Q8_0.gguf"; p = "$hf/mradermacher/Holo-3.1-0.8B-GGUF/resolve/main/Holo-3.1-0.8B.mmproj-f16.gguf" },
  @{ name = 'qwen35-2b-q4'; m = "$hf/unsloth/Qwen3.5-2B-GGUF/resolve/main/Qwen3.5-2B-Q4_K_M.gguf"; p = "$hf/unsloth/Qwen3.5-2B-GGUF/resolve/main/mmproj-F16.gguf" }
)
$free = [int]((& nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits) | Select-Object -First 1)
Write-Output "vram before: $(Get-Vram)"
if ($free -ge 3800) {
  $cands += @{ name = 'holo31-4b-q4'; m = "$hf/mradermacher/Holo-3.1-4B-GGUF/resolve/main/Holo-3.1-4B.Q4_K_M.gguf"; p = "$hf/mradermacher/Holo-3.1-4B-GGUF/resolve/main/Holo-3.1-4B.mmproj-Q8_0.gguf" }
}

foreach ($c in $cands) {
  $mf = Join-Path $models ($c.name + '.gguf')
  $pf = Join-Path $models ($c.name + '.mmproj.gguf')
  Get-File $c.m $mf
  Get-File $c.p $pf
  $log = Join-Path $res ($c.name + '.server.log')
  $sargs = @('-m', "`"$mf`"", '--mmproj', "`"$pf`"", '-ngl', '99', '-c', '8192', '--host', '127.0.0.1', '--port', '8091', '-np', '1', '--no-webui')
  $srv = Start-Process -FilePath $exe.FullName -ArgumentList $sargs -RedirectStandardError $log -RedirectStandardOutput ($log + '.out') -NoNewWindow -PassThru
  $ok = $false
  for ($i = 0; $i -lt 240; $i++) {
    Start-Sleep -Seconds 1
    if ($srv.HasExited) { break }
    try { if ((Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 'http://127.0.0.1:8091/health').StatusCode -eq 200) { $ok = $true; break } } catch {}
  }
  Write-Output "$($c.name) ready=$ok load_s=$i vram: $(Get-Vram)"
  if ($ok) {
    & node (Join-Path $here 'bench.mjs') $c.name 8091 (Join-Path $res ($c.name + '.json'))
    Write-Output "$($c.name) after bench vram: $(Get-Vram)"
  }
  if (-not $srv.HasExited) { Stop-Process -Id $srv.Id -Force }
  Start-Sleep -Seconds 3
}
Write-Output 'done'
