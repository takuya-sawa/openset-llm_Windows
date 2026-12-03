# serve.ps1: the Windows port of ./serve. Chat page at / and an OpenAI-compatible server (POST /v1/chat/completions)
# on the model install.ps1 prepared. Same options as ./serve:
#
#   .\serve.ps1                        # 127.0.0.1:8080, 4k context, speculative decoding on, thinking off
#   .\serve.ps1 --host 0.0.0.0 --port 8080 --ctx 8192 --threads 8
#   .\serve.ps1 --multi 4              # 4 requests decode together (no speculation, 2k ctx each)
#   .\serve.ps1 --no-webui             # API only
#   .\serve.ps1 --no-spec | --spec     # speculation off / keep it on where serve would turn it off
#   .\serve.ps1 --think                # let the model think before answering
#   .\serve.ps1 --no-resume            # turn off agent-loop resume (prefix states live in $OPENSET_LLM_HOME\state)
#   .\serve.ps1 --kv8 | --kv6 | --kv5  # EXPERIMENTAL compact attention caches (--kv6 / --kv5 need AVX-512)
#   .\serve.ps1 --fl128 | --spec-adapt [--spec-depth N]
#   .\serve.ps1 --- <extra llama-server flags>   # ('---': PowerShell swallows a bare '--'; serve.cmd accepts '--' too)
#
# Defaults are the fastest settings. Windows PowerShell 5.1 or PowerShell 7.
$ErrorActionPreference = 'Stop'
$HERE = $PSScriptRoot
$PREFIX = if ($env:OPENSET_LLM_HOME) { $env:OPENSET_LLM_HOME } else { Join-Path $env:USERPROFILE '.openset-llm' }

function Fail([string] $msg, [int] $code = 2) { [Console]::Error.WriteLine($msg); exit $code }
function Note([string] $msg) { [Console]::Error.WriteLine($msg) }

$HOSTNAME_ = '127.0.0.1'; $PORT = 8080; $CTX = $null; $THREADS = [Environment]::ProcessorCount
$SPEC = 1; $SPEC_FORCE = 0; $X1 = 1; $MULTI = 0; $THINK = 'off'; $EXTRA = @(); $ADAPT = 0; $DEPTH = $null
$FL128 = 0; $KV8 = 0; $KVQ = 0; $RESUME = 1; $WEBUI = 1

$a = @($args)
function Need-Value([int] $i) { if ($i + 1 -ge $a.Count) { Fail "$($a[$i]) needs a value" } }
function To-Int([string] $name, $v) {
    $s = [string] $v
    if ($s -notmatch '^[0-9]+$') { Fail "--port, --ctx, --threads, --multi and --spec-depth take a number (got: $s)" }
    $n = [decimal] $s
    if ($n -gt 2147483647) { Fail "--port, --ctx, --threads, --multi and --spec-depth must not exceed 2147483647 (got: $s)" }
    return [int] $n
}
for ($i = 0; $i -lt $a.Count; $i++) {
    $o = [string] $a[$i]
    switch -CaseSensitive ($o) {
        '--host'       { Need-Value $i; $HOSTNAME_ = [string] $a[++$i] }
        '--port'       { Need-Value $i; $PORT = To-Int 'port' $a[++$i] }
        '--ctx'        { Need-Value $i; $CTX = To-Int 'ctx' $a[++$i] }
        '--threads'    { Need-Value $i; $THREADS = To-Int 'threads' $a[++$i] }
        '--multi'      { Need-Value $i; $MULTI = To-Int 'multi' $a[++$i] }
        '--spec-depth' { Need-Value $i; $DEPTH = To-Int 'spec-depth' $a[++$i] }
        '--no-spec'    { $SPEC = 0 }
        '--spec'       { $SPEC_FORCE = 1 }
        '--no-x1'      { $X1 = 0 }
        '--think'      { $THINK = 'on' }
        '--spec-adapt' { $ADAPT = 1 }
        '--fl128'      { $FL128 = 1 }
        '--kv8'        { $KV8 = 1 }
        { $_ -eq '--kv6' -or $_ -eq '--kv5' } {
                         if ($KVQ -ne 0) { Fail 'choose one of --kv8, --kv6, --kv5' }; $KVQ = [int] $o.Substring(4) }
        '--no-resume'  { $RESUME = 0 }
        '--no-webui'   { $WEBUI = 0 }
        { $_ -eq '--' -or $_ -eq '---' } { if ($i + 1 -lt $a.Count) { $EXTRA = @($a[($i + 1)..($a.Count - 1)]) }; $i = $a.Count; break }
        { $_ -eq '-h' -or $_ -eq '--help' } { foreach ($l in (Get-Content $PSCommandPath)) { if ($l -notmatch '^#') { break }; $l -replace '^# ?', '' }; exit 0 }
        default        { Fail "unknown option: $o (pass llama-server flags after ---)" }
    }
}

$BIN = Join-Path $PREFIX 'bin'; $MODEL = Join-Path $PREFIX 'models\model.gguf'
$SERVER = Join-Path $BIN 'llama-server.exe'
if (-not ((Test-Path $SERVER) -and (Test-Path $MODEL))) { Fail 'not installed: run .\install.ps1 first' 1 }
if (Test-Path (Join-Path $PREFIX 'models\no-mtp')) { $SPEC = 0 }

# CPU flags under their /proc/cpuinfo names (bin\cpu-flags.exe, built by install.ps1)
$FLAGS = ' '
$cpuTool = Join-Path $BIN 'cpu-flags.exe'
if (Test-Path $cpuTool) { $FLAGS = ' ' + ((& $cpuTool) -join ' ').Trim() + ' ' }
function Has-Flag([string] $f) { return $FLAGS.Contains(" $f ") }

$CKPT = 1; $RESUME_MODE = 'full'
if ($MULTI -ge 2) {
    if ($MULTI -gt 8) { Fail '--multi: at most 8 streams' }
    if ($MULTI -gt 6) { Note "warning: --multi $MULTI > 6: measured 8 streams leave < 0.3 GB free on an 8 GB machine" }
    if ($SPEC -eq 1) { Note 'note: --multi turns speculation off (the two together are untested)' }
    $SPEC = 0
    if ($null -eq $CTX) { if ($MULTI -le 4) { $CTX = 2048 } else { $CTX = 1024 } }
    if ($CTX -gt [math]::Floor(2147483647 / $MULTI)) { Fail '--ctx times --multi must not exceed 2147483647' }
    $NP = $MULTI; $CTX_TOTAL = $CTX * $MULTI; $CKPT = 0
    if ($RESUME -eq 1) { $RESUME_MODE = 'prefix' }
    if (-not $env:GGML_X2) { $env:GGML_X2 = '95' }
    if (-not $env:LLAMA_X2_SERIAL_PREFILL) { $env:LLAMA_X2_SERIAL_PREFILL = '1' }
    if (-not $env:LLAMA_X2_CKPT_SPLIT) { $env:LLAMA_X2_CKPT_SPLIT = '1' }
    if ($CTX_TOTAL -gt 8192) { Note "warning: $MULTI streams x $CTX tokens = $CTX_TOTAL > 8192 total; measured safe on 8 GB: 4 x 2048, 6 x 1024" }
} else {
    $NP = 1; if ($null -eq $CTX) { $CTX = 4096 }; $CTX_TOTAL = $CTX
    if ($CTX -gt 8192 -and $KV8 -eq 0 -and $KVQ -eq 0) {
        Note "warning: --ctx $CTX > 8192. On an 8 GB machine the KV cache and recurrent-state checkpoints can push the"
        Note '         server past RAM; 8192 is the measured-safe limit there (--kv8, --kv6 or --kv5 go further).'
    }
}
$cargs = @('-m', $MODEL, '-t', "$THREADS", '-c', "$CTX_TOTAL", '-ub', '256', '-np', "$NP",
           '--cache-ram', '0', '--ctx-checkpoints', "$CKPT",
           '--reasoning', $THINK, '--host', $HOSTNAME_, '--port', "$PORT")
if ($WEBUI -eq 0) { $cargs += '--no-webui' }
$ALIAS = 'openset-llm'
foreach ($x in $EXTRA) { if ($x -eq '-a' -or $x -eq '--alias') { $ALIAS = '' } }
if ($ALIAS) { $cargs += @('--alias', $ALIAS) }
$SPECNAME = 'off'
$MEM_KB = [long] ((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1024)

if ($RESUME -eq 1) {
    if (-not $env:LLAMA_RESUME) { $env:LLAMA_RESUME = '1' }
    if ($null -eq $env:LLAMA_RESUME_DIR) { $env:LLAMA_RESUME_DIR = Join-Path $PREFIX 'state' }
    if ($RESUME_MODE -eq 'prefix' -and -not $env:LLAMA_RESUME_PREFIX_ONLY) { $env:LLAMA_RESUME_PREFIX_ONLY = '1' }
} else {
    $env:LLAMA_RESUME = '0'; $env:LLAMA_RESUME_DIR = ''
}
if ($FL128 -eq 1) {
    if (-not $env:GGML_PTQ1_FL128) { $env:GGML_PTQ1_FL128 = '1' }
    if (-not $env:GGML_PTQ1_K4) { $env:GGML_PTQ1_K4 = '2' }
}
# Without AVX-512 VNNI the engine runs on the 256-bit kernels, where speculation speeds up code and JSON but slows
# down prose: off unless --spec asks for it, and then 2 tokens ahead (see ./serve for the measurements)
if ($SPEC -eq 1 -and $MULTI -lt 2 -and -not (Has-Flag 'avx512_vnni')) {
    if ($SPEC_FORCE -eq 0) {
        Note 'note: this CPU has no AVX-512 VNNI: speculation off (on this kind of CPU it speeds up code and JSON and slows down prose); --spec forces it'
        $SPEC = 0
    } elseif ($null -eq $DEPTH -and $ADAPT -eq 0) {
        $DEPTH = 2
    }
}
if ($KV8 -eq 1 -and $KVQ -ne 0) { Fail 'choose one of --kv8, --kv6, --kv5' }
if ($KVQ -ne 0) {
    if (-not (Has-Flag 'avx512bw')) { Fail "--kv$KVQ needs a CPU with AVX-512; on this CPU use --kv8 (int8 attention cache) instead" }
    $KVQ_CTX_MAX = 32768; if ($KVQ -eq 5) { $KVQ_CTX_MAX = 65536 }
    if ($MEM_KB -lt 12000000 -and $CTX_TOTAL -gt $KVQ_CTX_MAX) { Fail "--ctx $CTX_TOTAL with --kv$KVQ does not fit in < 12 GB of RAM: the measured limit is $KVQ_CTX_MAX" }
}
if ($KV8 -eq 1) { $cargs += @('-ctk', 'q8_K', '-ctv', 'q8_K') }
if ($KVQ -ne 0) { $cargs += @('-ctk', "kv$KVQ", '-ctv', "kv$KVQ") }
$SPEC_CTX_MAX = 4096
if ($KV8 -eq 1) { $SPEC_CTX_MAX = 8192 }; if ($KVQ -eq 6) { $SPEC_CTX_MAX = 12288 }; if ($KVQ -eq 5) { $SPEC_CTX_MAX = 16384 }
if ($SPEC -eq 1 -and $MULTI -lt 2 -and $SPEC_FORCE -eq 0 -and $CTX -gt $SPEC_CTX_MAX -and $MEM_KB -lt 12000000) {
    Note "note: --ctx $CTX on < 12 GB RAM: speculation off (it is slower than plain decode here or does not fit: memory);"
    if ($KV8 -eq 0 -and $KVQ -eq 0) {
        Note '      a compact attention cache keeps it on further: --kv8 to 8192, --kv6 to 12288, --kv5 to 16384; --spec forces it'
    } else {
        Note "      the limit with this cache is --ctx $SPEC_CTX_MAX (--kv8 8192, --kv6 12288, --kv5 16384); --spec forces it"
    }
    $SPEC = 0
}
if ($SPEC -eq 1) {
    if ($ADAPT -eq 1) {
        if ($null -eq $DEPTH) { if ($MEM_KB -ge 12000000) { $DEPTH = 5 } else { $DEPTH = 3 } }
        if (-not $env:LLAMA_SPEC_ADAPT) { $env:LLAMA_SPEC_ADAPT = '1' }
        $cargs += @('--spec-type', 'draft-mtp', '--spec-draft-n-max', "$DEPTH"); $SPECNAME = 'adaptive'
    } else {
        $d = 3; if ($null -ne $DEPTH) { $d = $DEPTH }
        $cargs += @('--spec-type', 'draft-mtp', '--spec-draft-n-max', "$d"); $SPECNAME = 'on (lower-memory mode)'
    }
    if ($X1 -eq 1 -and $CTX -gt 4096 -and $MEM_KB -lt 12000000) {
        Note "note: --ctx $CTX on < 12 GB RAM: using the lower-memory speculation mode (same outputs, a little slower)"
        $X1 = 0
    }
    if ($X1 -eq 1) {
        $IDS = Join-Path $HERE 'data\x1-draft-ids.txt'
        if (-not (Test-Path $IDS)) { $IDS = Join-Path $PREFIX 'x1-draft-ids.txt' }
        if (Test-Path $IDS) {
            $defaults = [ordered] @{ GGML_X1 = '109'; LLAMA_ARG_REPACK = '0'; X1_MTP_ANCHOR_ONLY = '1'; X1_DRAFT_VOCAB = '65536'
                                     X1_DRAFT_IDS = $IDS; X1_Q6_AS_Q4 = '1'; X1_DRAFT_FALLBACK = '0.2' }
            foreach ($k in $defaults.Keys) { if (-not [Environment]::GetEnvironmentVariable($k)) { [Environment]::SetEnvironmentVariable($k, $defaults[$k]) } }
            if ($ADAPT -eq 1) { $SPECNAME = 'adaptive' } else { $SPECNAME = 'on' }
        } else {
            Note 'note: a data file in data\ was not found; using the lower-memory speculation mode (same outputs)'
        }
    }
}
$env:PATH = "$BIN;$env:PATH"
$SHOW = $HOSTNAME_; if ($HOSTNAME_ -eq '0.0.0.0') { $SHOW = '127.0.0.1' }
if ($WEBUI -eq 1) { Note "chat: open http://${SHOW}:$PORT in a browser (the page answers once the model has loaded)" }
$resumeText = 'on'; if ($RESUME -eq 0) { $resumeText = 'off' } elseif ($RESUME_MODE -eq 'prefix') { $resumeText = 'on (shared prefix)' }
Note "serving on http://${HOSTNAME_}:$PORT/v1 (speculation: $SPECNAME, streams: $NP, ctx: $CTX_TOTAL, thinking: $THINK, resume: $resumeText)"
& $SERVER @cargs @EXTRA
exit $LASTEXITCODE
