# Serves Velvet updates (server\version.json and the .ipa) to your phone over Wi-Fi, and
# collects the app's logs into logs\ (see serve.py).
# Run from PowerShell:  powershell -ExecutionPolicy Bypass -File D:\ipa\Velvet\serve.ps1
$port = 8080
$dir = Join-Path $PSScriptRoot "server"
$ip = (Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1).IPv4Address.IPAddress
Write-Host "Serving $dir at http://${ip}:$port  (Ctrl+C to stop)"
python (Join-Path $PSScriptRoot "serve.py") $port
