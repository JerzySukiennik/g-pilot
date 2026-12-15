# G-Pilot: serve the student model with llama-server on the HP (127.0.0.1:8091) and stop after 10 idle minutes.
$ErrorActionPreference = 'Stop'
$base = Join-Path $env:USERPROFILE 'stacja\gpilot'
$exe = Get-ChildItem -Path (Join-Path $base 'llama') -Recurse -Filter 'llama-server.exe' | Select-Object -First 1
$model = Join-Path $base 'models\holo31-0.8b-q8.gguf'
$proj = Join-Path $base 'models\holo31-0.8b-q8.mmproj.gguf'
$dir = Join-Path $base 'serve'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$log = Join-Path $dir 'server.log'
$idleMinutes = 10
$sargs = @('-m', "`"$model`"", '--mmproj', "`"$proj`"", '-ngl', '99', '-c', '16384', '--host', '127.0.0.1', '--port', '8091', '-np', '1', '--no-webui')
$srv = Start-Process -FilePath $exe.FullName -ArgumentList $sargs -RedirectStandardError $log -RedirectStandardOutput ($log + '.out') -NoNewWindow -PassThru
Write-Output "llama-server pid $($srv.Id)"
$last = Get-Date
$size = -1
while (-not $srv.HasExited) {
  Start-Sleep -Seconds 15
  $now = (Get-Item $log).Length
  if ($now -ne $size) { $size = $now; $last = Get-Date; continue }
  if (((Get-Date) - $last).TotalMinutes -ge $idleMinutes) {
    Write-Output "idle $idleMinutes min, stopping"
    Stop-Process -Id $srv.Id -Force
    break
  }
}
Write-Output 'stopped'
