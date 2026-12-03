# start.ps1: the Windows port of ./start. Installs on the first run (asks nothing), starts the server, and opens the
# chat page in your browser when it is ready. Ctrl+C stops it.
#
#   .\start.ps1                 # http://127.0.0.1:8080
#   .\start.ps1 --port 9000     # any serve.ps1 option works here too
$ErrorActionPreference = 'Stop'
$HERE = $PSScriptRoot
$PREFIX = if ($env:OPENSET_LLM_HOME) { $env:OPENSET_LLM_HOME } else { Join-Path $env:USERPROFILE '.openset-llm' }
$HOSTNAME_ = '127.0.0.1'; $PORT = '8080'; $WEBUI = 1
$a = @($args)
for ($i = 0; $i -lt $a.Count; $i++) {
    switch -CaseSensitive ([string] $a[$i]) {
        '--host' { if ($i + 1 -lt $a.Count) { $HOSTNAME_ = [string] $a[$i + 1] } }
        '--port' { if ($i + 1 -lt $a.Count) { $PORT = [string] $a[$i + 1] } }
        '--no-webui' { $WEBUI = 0 }
        { $_ -eq '-h' -or $_ -eq '--help' } { foreach ($l in (Get-Content $PSCommandPath)) { if ($l -notmatch '^#') { break }; $l -replace '^# ?', '' }; exit 0 }
    }
}
if (-not ((Test-Path (Join-Path $PREFIX 'bin\llama-server.exe')) -and (Test-Path (Join-Path $PREFIX 'models\model.gguf')))) {
    Write-Host 'First run: installing (this downloads the model and can take a while)...'
    & (Join-Path $HERE 'install.ps1')
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
$SHOW = $HOSTNAME_
if ($HOSTNAME_ -eq '0.0.0.0') { $SHOW = '127.0.0.1' } elseif ($HOSTNAME_ -eq '::') { $SHOW = '::1' }
if ($SHOW.Contains(':')) { $SHOW = "[$SHOW]" }
$URL = "http://${SHOW}:$PORT"
if ($WEBUI -eq 1) {
    # wait for /health in the background, then open the page; it ends by itself when this window closes
    Start-Job -ArgumentList $URL, $PID -ScriptBlock {
        param($url, $parent)
        for ($i = 0; $i -lt 600; $i++) {
            Start-Sleep 1
            if (-not (Get-Process -Id $parent -ErrorAction SilentlyContinue)) { return }
            try { $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "$url/health"; if ($r.StatusCode -eq 200) { Start-Process $url; return } } catch { }
        }
    } | Out-Null
}
& (Join-Path $HERE 'serve.ps1') @args
exit $LASTEXITCODE
