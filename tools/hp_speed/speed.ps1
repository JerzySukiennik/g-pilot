# G-Pilot speed bench on the HP: old vs new llama.cpp, Q8/Q6/Q4 student, f16 vs Q8 vision projector, four output formats.
# Runs next to Roblox: one server at a time on port 8095, everything it starts is stopped by this script.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$base = Join-Path $env:USERPROFILE 'stacja\gpilot'
$models = Join-Path $base 'models'
$res = Join-Path $here 'wyniki'
New-Item -ItemType Directory -Force -Path $models, $res | Out-Null

function Get-File($url, $dst) {
  if (Test-Path $dst) { return }
  Write-Output "download $url"
  & curl.exe -sSL --retry 3 -o ($dst + '.part') $url
  if ($LASTEXITCODE -ne 0) { throw "download failed: $url" }
  Move-Item -Force ($dst + '.part') $dst
}

function Get-Llama($tag) {
  $dir = Join-Path $base ('llama-' + $tag)
  if ($tag -eq 'b13331') { $dir = Join-Path $base 'llama' }
  $exe = Get-ChildItem -Path $dir -Recurse -Filter 'llama-server.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $exe) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $z1 = Join-Path $base "llama-$tag.zip"
    $z2 = Join-Path $base "cudart-$tag.zip"
    Get-File "https://github.com/ggml-org/llama.cpp/releases/download/$tag/llama-$tag-bin-win-cuda-12.4-x64.zip" $z1 | Out-Host
    Get-File "https://github.com/ggml-org/llama.cpp/releases/download/$tag/cudart-llama-bin-win-cuda-12.4-x64.zip" $z2 | Out-Host
    Expand-Archive -Force $z1 $dir
    Expand-Archive -Force $z2 $dir
    Remove-Item $z1, $z2
    $exe = Get-ChildItem -Path $dir -Recurse -Filter 'llama-server.exe' | Select-Object -First 1
    $dll = Split-Path -Parent $exe.FullName
    Get-ChildItem -Path $dir -Recurse -Include 'cudart64_*.dll', 'cublas*.dll' | Where-Object { $_.DirectoryName -ne $dll } | ForEach-Object { Copy-Item $_.FullName $dll -Force }
  }
  $exe.FullName
}

function Get-Vram { (& nvidia-smi --query-gpu=utilization.gpu,memory.used,memory.free --format=csv,noheader,nounits) -join ' ' }

$hf = 'https://huggingface.co/mradermacher/Holo-3.1-0.8B-GGUF/resolve/main'
Get-File "$hf/Holo-3.1-0.8B.Q6_K.gguf" (Join-Path $models 'holo31-0.8b-q6.gguf')
Get-File "$hf/Holo-3.1-0.8B.Q4_K_M.gguf" (Join-Path $models 'holo31-0.8b-q4.gguf')
Get-File "$hf/Holo-3.1-0.8B.mmproj-Q8_0.gguf" (Join-Path $models 'holo31-0.8b.mmproj-q8.gguf')
$old = Get-Llama 'b13331'
$new = Get-Llama 'b13540'

$mmF16 = Join-Path $models 'holo31-0.8b-q8.mmproj.gguf'
$mmQ8 = Join-Path $models 'holo31-0.8b.mmproj-q8.gguf'
$runs = @(
  @{ label = 'old-q8'; exe = $old; m = 'holo31-0.8b-q8.gguf'; mm = $mmF16; extra = @(); v = 'app,short,nothought,ground' },
  @{ label = 'new-q8'; exe = $new; m = 'holo31-0.8b-q8.gguf'; mm = $mmF16; extra = @(); v = 'app,ground,twostage,decide,decideimg' },
  @{ label = 'new-q8-fa'; exe = $new; m = 'holo31-0.8b-q8.gguf'; mm = $mmF16; extra = @('-fa', 'on'); v = 'ground,decide' },
  @{ label = 'new-q8-mmq8'; exe = $new; m = 'holo31-0.8b-q8.gguf'; mm = $mmQ8; extra = @(); v = 'ground,decide' },
  @{ label = 'new-q6'; exe = $new; m = 'holo31-0.8b-q6.gguf'; mm = $mmF16; extra = @(); v = 'ground,decide' },
  @{ label = 'new-q4'; exe = $new; m = 'holo31-0.8b-q4.gguf'; mm = $mmF16; extra = @(); v = 'ground,decide' },
  @{ label = 'new-q8-r3'; exe = $new; m = 'holo31-0.8b-q8.gguf'; mm = $mmF16; extra = @(); v = 'twostage,decide60,decidebare' }
)
$want = @($args)
if ($want.Count -gt 0) { $runs = $runs | Where-Object { $want -contains $_.label } }

foreach ($r in $runs) {
  $log = Join-Path $res ($r.label + '.server.log')
  $sargs = @('-m', ('"' + (Join-Path $models $r.m) + '"'), '--mmproj', ('"' + $r.mm + '"'), '-ngl', '99', '-c', '8192', '--host', '127.0.0.1', '--port', '8095', '-np', '1', '--no-webui') + $r.extra
  $srv = Start-Process -FilePath $r.exe -ArgumentList $sargs -RedirectStandardError $log -RedirectStandardOutput ($log + '.out') -NoNewWindow -PassThru
  $ok = $false
  for ($i = 0; $i -lt 180; $i++) {
    Start-Sleep -Seconds 1
    if ($srv.HasExited) { break }
    try { if ((Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 'http://127.0.0.1:8095/health').StatusCode -eq 200) { $ok = $true; break } } catch {}
  }
  Write-Output "$($r.label) ready=$ok load_s=$i gpu: $(Get-Vram)"
  if ($ok) {
    & node (Join-Path $here 'speed.mjs') $r.label 8095 (Join-Path $res ($r.label + '.json')) $r.v
    Write-Output "$($r.label) after gpu: $(Get-Vram)"
  }
  if (-not $srv.HasExited) { Stop-Process -Id $srv.Id -Force }
  Start-Sleep -Seconds 3
}
Write-Output 'done'
