# install.ps1: the Windows port of ./install.sh. Builds the engine and downloads + prepares the model; then run .\serve.ps1
#
#   .\install.ps1                 # CPU check, build for this machine, download + prepare the model
#   .\install.ps1 --portable      # build one binary set for every x86-64 CPU (picks the best kernel at run time:
#                                 #   AVX-512 where the CPU has it, the 256-bit AVX2 / AVX-VNNI kernels where it does not)
#                                 #   -- the build to copy to another PC
#   .\install.ps1 --no-mtp        # skip the speculative-decoding head (saves 1.4 GB of download; 1.4-1.9x slower)
#   .\install.ps1 --check         # only print what this machine will get, then exit
#   .\install.ps1 --model-only    # keep the engine already in $OPENSET_LLM_HOME\bin, just fetch + prepare the model
#   .\install.ps1 --engine-only   # build the engine, do not download the model
#   .\install.ps1 --jobs N        # parallel compile jobs (default: CPUs, capped by free memory)
#
# Everything goes to $env:OPENSET_LLM_HOME (default %USERPROFILE%\.openset-llm). Needs git and Python 3; the compiler
# (llvm-mingw: clang + libc++ + libomp, no admin rights needed), CMake and Ninja are fetched when they are missing.
# Model weights come from Hugging Face; nothing is redistributed. Windows PowerShell 5.1 or PowerShell 7.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$HERE = $PSScriptRoot
$PREFIX = if ($env:OPENSET_LLM_HOME) { $env:OPENSET_LLM_HOME } else { Join-Path $env:USERPROFILE '.openset-llm' }
$FORK_URL = 'https://github.com/PrismML-Eng/llama.cpp'
$FORK_SHA = 'e3de715222b2667c54a267441159a5729f11155e'
$HF = if ($env:HF_ENDPOINT) { $env:HF_ENDPOINT } else { 'https://huggingface.co' }
$BASE_REPO = 'prism-ml/Ternary-Bonsai-2-27B-gguf'; $BASE_FILE = 'Ternary-Bonsai-2-27B-PTQ1_0.gguf'
$MTP_REPO = 'unsloth/Qwen3.8-27B-GGUF';            $MTP_FILE = 'MTP/mtp-Qwen3.8-27B-Q4_0.gguf'
$LLVM_MINGW = 'llvm-mingw-20261202-ucrt-x86_64'
$LLVM_MINGW_URL = "https://github.com/mstorsjo/llvm-mingw/releases/download/20261202/$LLVM_MINGW.zip"
$MIN_RAM_KB = 7600000
$MODEL_PEAK_GB = 13; $ENGINE_DISK_GB = 3; $MIN_DISK_GB = $MODEL_PEAK_GB + $ENGINE_DISK_GB

$PORTABLE = 0; $MTP = 1; $CHECK_ONLY = 0; $MODEL_ONLY = 0; $ENGINE_ONLY = 0; $JOBS = 0
$a = @($args)
for ($i = 0; $i -lt $a.Count; $i++) {
    switch -CaseSensitive ([string] $a[$i]) {
        '--portable'    { $PORTABLE = 1 }
        '--no-mtp'      { $MTP = 0 }
        '--check'       { $CHECK_ONLY = 1 }
        '--model-only'  { $MODEL_ONLY = 1 }
        '--engine-only' { $ENGINE_ONLY = 1 }
        '--jobs'        { if ($i + 1 -ge $a.Count) { throw '--jobs needs a number' }; $JOBS = [int] $a[++$i] }
        { $_ -eq '-h' -or $_ -eq '--help' } { foreach ($l in (Get-Content $PSCommandPath)) { if ($l -notmatch '^#') { break }; $l -replace '^# ?', '' }; exit 0 }
        default { [Console]::Error.WriteLine("unknown option: $($a[$i])"); exit 2 }
    }
}
if ($MODEL_ONLY -eq 1 -and $ENGINE_ONLY -eq 1) { [Console]::Error.WriteLine('--model-only and --engine-only cannot be used together'); exit 2 }

function Say([string] $m) { Write-Host "==> $m" -ForegroundColor White }
function Die([string] $m) { Write-Host "error: $m" -ForegroundColor Red; exit 1 }
function Quote([string] $s) { if ($s -match '[\s"]' -or $s -eq '') { return '"' + ($s -replace '"', '\"') + '"' } return $s }
# run a native command, append its output to a log; returns the exit code (no stderr-as-error trouble on PowerShell 5.1)
function Run-Logged([string] $exe, [string[]] $argv, [string] $log) {
    $line = ($argv | ForEach-Object { Quote $_ }) -join ' '
    $out = [IO.Path]::GetTempFileName(); $err = [IO.Path]::GetTempFileName()
    $p = Start-Process -FilePath $exe -ArgumentList $line -NoNewWindow -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    Add-Content -Path $log -Value ("> $exe $line")
    Get-Content $out, $err | Add-Content -Path $log
    Remove-Item $out, $err -Force
    return $p.ExitCode
}
function Run([string] $exe, [string[]] $argv) {
    # the command's output goes to the console, never into the return value (callers test the exit code)
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & $exe @argv | Out-Host
    $rc = $LASTEXITCODE; $ErrorActionPreference = $old
    return $rc
}
function Find-Exe([string] $name) { $c = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1; if ($c) { return $c.Source } return $null }

# ---------------------------------------------------------------- CPU check
$TOOLS = Join-Path $PREFIX 'tools'
$CLANG_DIR = if ($env:OPENSET_LLM_CLANG_DIR) { $env:OPENSET_LLM_CLANG_DIR } else { Join-Path $TOOLS "$LLVM_MINGW\bin" }
function Get-CpuFlags {
    $exe = Join-Path $PREFIX 'bin\cpu-flags.exe'
    if (-not (Test-Path $exe) -and (Test-Path (Join-Path $CLANG_DIR 'clang.exe'))) {
        $exe = Join-Path $env:TEMP 'openset-cpu-flags.exe'
        $null = Run (Join-Path $CLANG_DIR 'clang.exe') @('-O2', '-static', '-o', $exe, (Join-Path $HERE 'windows\cpu-flags.c'))
    }
    if (Test-Path $exe) { return @{ exact = $true; flags = ' ' + ((& $exe) -join ' ').Trim() + ' ' } }
    # no compiler yet: the coarse answer Windows gives without one (AVX2 / AVX-512F only)
    if (-not ('OslCpu' -as [type])) {
        Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public static class OslCpu { [DllImport("kernel32.dll")] public static extern bool IsProcessorFeaturePresent(uint f); }'
    }
    $f = ' '
    if ([OslCpu]::IsProcessorFeaturePresent(40)) { $f += 'avx2 fma f16c ' }
    if ([OslCpu]::IsProcessorFeaturePresent(41)) { $f += 'avx512f ' }
    return @{ exact = $false; flags = $f }
}
function Get-CpuPath([string] $flags) {
    function has([string] $x) { return $flags.Contains(" $x ") }
    if ((has 'avx512f') -and (has 'avx512bw') -and (has 'avx512_vnni') -and (has 'avx512vbmi')) { return 'fast|AVX-512 VNNI + VBMI: full fast path' }
    if ((has 'avx512f') -and (has 'avx512bw') -and (has 'avx512_vnni')) { return 'partial|AVX-512 VNNI without VBMI: partial fast path (slower than the full one)' }
    if ((has 'avx512f') -and (has 'avx2') -and (has 'fma') -and (has 'f16c')) { return 'avx2|AVX-512 without VNNI: the 256-bit kernels (not measured on this CPU class)' }
    if ((has 'avx2') -and (has 'fma') -and (has 'f16c') -and (has 'avx_vnni')) { return 'avx2|AVX2 + AVX-VNNI, no AVX-512: the 256-bit kernels' }
    if ((has 'avx2') -and (has 'fma') -and (has 'f16c')) { return 'avx2|AVX2, no AVX-512: the 256-bit kernels (0.7x of the AVX-512 path''s plain decoding speed)' }
    if (has 'avx2') { return 'fallback|AVX2 without FMA: the fork''s own ternary kernel. It will run, slowly' }
    return 'fallback|no AVX2: the generic kernel. It will run, slowly'
}
if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { Die 'x86-64 Windows only (ARM64 Windows is not supported).' }
$cpuInfo = Get-CpuFlags
$CPU = Get-CpuPath $cpuInfo.flags
Say ('CPU: ' + ((Get-CimInstance Win32_Processor | Select-Object -First 1).Name).Trim())
$exactNote = ''; if (-not $cpuInfo.exact) { $exactNote = ' (coarse check: the exact one runs once the compiler is installed)' }
Say ('Path: ' + $CPU.Split('|')[1] + $exactNote)

# ---------------------------------------------------------------- RAM / disk check
$mem_kb = [long] ((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1024)
Say ('RAM: ' + [long] ($mem_kb / 1024) + ' MiB')
if ($mem_kb -lt $MIN_RAM_KB) {
    Die ("this needs a machine with at least 8 GB of RAM (found $([long] ($mem_kb / 1024)) MiB).`n" +
         '       The model alone is ~6 GB resident and the server needs close to 8 GB at its peak.')
}
if ($CHECK_ONLY -eq 1) { exit 0 }
foreach ($d in 'bin', 'models', 'tools') { New-Item -ItemType Directory -Force -Path (Join-Path $PREFIX $d) | Out-Null }
$M = Join-Path $PREFIX 'models'
$drive = Get-PSDrive -Name ((Resolve-Path $PREFIX).Path.Substring(0, 1))
$free_gb = [math]::Floor($drive.Free / 1GB)
$have_gb = [math]::Floor(((Get-ChildItem $M -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum) / 1GB)
if (Test-Path (Join-Path $M 'model.gguf')) { $need = $ENGINE_DISK_GB } else { $need = $MIN_DISK_GB - $have_gb }
if ($ENGINE_ONLY -eq 1) { $need = $ENGINE_DISK_GB }
if ($need -lt $ENGINE_DISK_GB) { $need = $ENGINE_DISK_GB }
if ($free_gb -lt $need) { Die "need ~$need GB free disk under $PREFIX (found $free_gb GB). Set OPENSET_LLM_HOME to put it elsewhere." }

# ---------------------------------------------------------------- tools
$BUILD = 1; if ($MODEL_ONLY -eq 1) { $BUILD = 0 }
$GRAFT = ($MTP -eq 1 -and $ENGINE_ONLY -eq 0 -and -not (Test-Path (Join-Path $M 'model.gguf')))
$GIT = Find-Exe 'git'
if (($BUILD -eq 1 -or $GRAFT) -and -not $GIT) { Die 'missing git: install Git for Windows (https://git-scm.com/download/win) or: winget install Git.Git' }
$CURL = Find-Exe 'curl.exe'
if (-not $CURL) { Die 'missing curl.exe (it ships with Windows 10 1803 and later)' }
$PY = $null
foreach ($cand in @('python', 'py')) {
    $p = Find-Exe $cand
    if ($p -and $p -notmatch 'WindowsApps\\python') {
        $v = & $p -c 'import sys; print(sys.version_info[0]*100+sys.version_info[1])' 2>$null
        if ($v -and [int] $v -ge 309) { $PY = $p; break }
    }
}
$VENV = Join-Path $PREFIX 'venv'
$VENV_PY = Join-Path $VENV 'Scripts\python.exe'
function Ensure-Venv {
    if (Test-Path $VENV_PY) { return }
    if (-not $PY) { Die 'missing Python 3.9+: install it from https://www.python.org/downloads/windows/ or: winget install Python.Python.3.12' }
    Say "Setting up a Python venv in $VENV"
    if ((Run $PY @('-m', 'venv', $VENV)) -ne 0) { Die 'could not create the Python venv' }
}
if ($GRAFT) {
    $ok = $false
    if ($PY) { $null = & $PY -I -c 'import numpy, yaml' 2>$null; $ok = ($LASTEXITCODE -eq 0) }
    if (-not $ok) {
        Ensure-Venv
        Say 'Installing numpy + pyyaml into the venv (to attach the multi-token-prediction head)'
        if ((Run $VENV_PY @('-m', 'pip', 'install', '-q', 'numpy', 'pyyaml')) -ne 0) { Die 'pip could not install numpy + pyyaml; or rerun with --no-mtp' }
        $PY = $VENV_PY
    }
}
$CMAKE = $null; $NINJA = $null
if ($BUILD -eq 1) {
    $CMAKE = Find-Exe 'cmake'; $NINJA = Find-Exe 'ninja'
    if (-not $NINJA -and (Test-Path (Join-Path $VENV 'Scripts\ninja.exe'))) { $NINJA = Join-Path $VENV 'Scripts\ninja.exe' }
    if (-not $CMAKE -and (Test-Path (Join-Path $VENV 'Scripts\cmake.exe'))) { $CMAKE = Join-Path $VENV 'Scripts\cmake.exe' }
    if (-not $CMAKE -or -not $NINJA) {
        Ensure-Venv
        Say 'Installing cmake + ninja into the venv'
        if ((Run $VENV_PY @('-m', 'pip', 'install', '-q', 'cmake', 'ninja')) -ne 0) { Die 'pip could not install cmake + ninja' }
        if (-not $CMAKE) { $CMAKE = Join-Path $VENV 'Scripts\cmake.exe' }
        if (-not $NINJA) { $NINJA = Join-Path $VENV 'Scripts\ninja.exe' }
    }
    if (-not (Test-Path (Join-Path $CLANG_DIR 'clang.exe'))) {
        Say "Fetching the compiler ($LLVM_MINGW, ~190 MB)"
        $zip = Join-Path $TOOLS "$LLVM_MINGW.zip"
        if ((Run $CURL @('-fL', '--retry', '5', '-sS', '-o', $zip, $LLVM_MINGW_URL)) -ne 0) { Die "could not download $LLVM_MINGW_URL" }
        if ((Run 'tar.exe' @('-xf', $zip, '-C', $TOOLS)) -ne 0) { Die "could not unpack $zip" }
        Remove-Item $zip -Force
    }
    if (-not $cpuInfo.exact) {
        $cpuInfo = Get-CpuFlags; $CPU = Get-CpuPath $cpuInfo.flags
        Say ('Path: ' + $CPU.Split('|')[1])
    }
}

# ---------------------------------------------------------------- engine
$SRC = Join-Path $PREFIX 'llama.cpp'
$BINDIR = Join-Path $PREFIX 'bin'
function Engine-Stamp {
    $sha = [Security.Cryptography.SHA256]::Create()
    $files = @((Join-Path $HERE 'install.ps1')) + @(Get-ChildItem (Join-Path $HERE 'patches') -Recurse -File -Filter '*.patch' | Sort-Object FullName | ForEach-Object FullName) +
             @(Get-ChildItem (Join-Path $HERE 'kernels') -File | Sort-Object Name | ForEach-Object FullName) + @((Join-Path $HERE 'windows\cpu-flags.c'))
    $ms = New-Object IO.MemoryStream
    foreach ($f in $files) { $b = [IO.File]::ReadAllBytes($f); $ms.Write($b, 0, $b.Length) }
    $h = ($sha.ComputeHash($ms.ToArray()) | ForEach-Object { $_.ToString('x2') }) -join ''
    return "$FORK_SHA portable=$PORTABLE $h"
}
if ($BUILD -eq 1) {
    $stamp = Engine-Stamp
    $stampFile = Join-Path $BINDIR '.stamp'
    if ((Test-Path (Join-Path $BINDIR 'llama-server.exe')) -and (Test-Path $stampFile) -and ((Get-Content $stampFile -Raw).Trim() -eq $stamp)) {
        Say 'Engine already built for this source; skipping the build'
    } else {
        if (-not (Test-Path (Join-Path $SRC '.git'))) {
            Say "Fetching PrismML llama.cpp @ $($FORK_SHA.Substring(0, 7))"
            New-Item -ItemType Directory -Force -Path $SRC | Out-Null
            $null = Run $GIT @('-C', $SRC, 'init', '-q')
            $null = Run $GIT @('-C', $SRC, 'config', 'core.autocrlf', 'false')   # the patches are LF; a CRLF checkout breaks git apply
            $null = Run $GIT @('-C', $SRC, 'config', 'core.eol', 'lf')
            $ok = $false
            for ($try = 1; $try -le 3; $try++) {
                if ((Run $GIT @('-C', $SRC, 'fetch', '-q', '--depth', '1', $FORK_URL, $FORK_SHA)) -eq 0) { $ok = $true; break }
                Start-Sleep 5
            }
            if (-not $ok) { Die "could not fetch $FORK_URL after 3 tries; check the network and run this again" }
        }
        $null = Run $GIT @('-C', $SRC, 'config', 'core.autocrlf', 'false')
        if ((Run $GIT @('-C', $SRC, '-c', 'advice.detachedHead=false', 'checkout', '-q', '-f', $FORK_SHA)) -ne 0) { Die "could not check out $FORK_SHA in $SRC" }
        $null = Run $GIT @('-C', $SRC, 'reset', '-q', '--hard', $FORK_SHA)    # undo any earlier patching
        Copy-Item (Join-Path $HERE 'kernels\*') (Join-Path $SRC 'ggml\src\ggml-cpu\') -Force
        $patches = @(Get-ChildItem (Join-Path $HERE 'patches') -Filter '0*.patch' | Sort-Object Name) +
                   @(Get-ChildItem (Join-Path $HERE 'patches\windows') -Filter '*.patch' -ErrorAction SilentlyContinue | Sort-Object Name)
        foreach ($p in $patches) {
            if ((Run $GIT @('-C', $SRC, 'apply', $p.FullName)) -ne 0) { Die "patch $($p.Name) does not apply to $SRC" }
            Write-Host "applied: $($p.Name)"
        }
        $log = Join-Path $PREFIX 'build.log'; Set-Content -Path $log -Value ''
        $env:PATH = "$CLANG_DIR;" + (Split-Path $NINJA) + ";$env:PATH"
        # libc++ does not pull <cstdlib> in transitively like libstdc++ (the fork relies on that); cpp-httplib needs Windows 10 APIs
        $cflags = '-D_WIN32_WINNT=0x0A00'; $cxxflags = '-D_WIN32_WINNT=0x0A00 -include cstdlib'
        $common = @('-G', 'Ninja', "-DCMAKE_MAKE_PROGRAM=$NINJA", '-DCMAKE_C_COMPILER=clang', '-DCMAKE_CXX_COMPILER=clang++',
                    '-DCMAKE_BUILD_TYPE=Release', '-DLLAMA_CURL=OFF', '-DLLAMA_BUILD_TESTS=OFF', '-DLLAMA_BUILD_EXAMPLES=OFF',
                    "-DCMAKE_C_FLAGS=$cflags", "-DCMAKE_CXX_FLAGS=$cxxflags")
        if ($PORTABLE -eq 1) {
            Say 'Building (portable: every x86-64 kernel variant, chosen at run time)'
            $flags = @('-DGGML_NATIVE=OFF', '-DBUILD_SHARED_LIBS=ON', '-DGGML_BACKEND_DL=ON', '-DGGML_CPU_ALL_VARIANTS=ON')
        } else {
            Say 'Building for this CPU (-march=native)'
            $flags = @('-DGGML_NATIVE=ON', '-DBUILD_SHARED_LIBS=OFF')
        }
        $BUILDDIR = Join-Path $SRC 'build'
        if (Test-Path $BUILDDIR) { Remove-Item $BUILDDIR -Recurse -Force }
        if ((Run-Logged $CMAKE (@('-S', $SRC, '-B', $BUILDDIR) + $common + $flags) $log) -ne 0) {
            Get-Content $log -Tail 20; Die "cmake configure failed (log: $log)"
        }
        if ($JOBS -le 0) {
            $JOBS = [Environment]::ProcessorCount
            $free_kb = [long] (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory
            $byMem = [int] [math]::Floor($free_kb / 1048576); if ($byMem -lt $JOBS) { $JOBS = $byMem }
            if ($JOBS -lt 1) { $JOBS = 1 }
        }
        Say "Compiling ($JOBS jobs; log: $log)"
        $targets = @('llama-server', 'llama-bench', 'llama-cli')
        $buildArgs = @('--build', $BUILDDIR, '-j', "$JOBS")
        if ($PORTABLE -eq 0) { $buildArgs += @('--target') + $targets }   # portable: everything, so every CPU variant DLL is built
        if ((Run-Logged $CMAKE $buildArgs $log) -ne 0) { Get-Content $log -Tail 30; Die "build failed (log: $log)" }

        $stage = Join-Path $PREFIX ('.bin.' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $stage | Out-Null
        $bb = Join-Path $BUILDDIR 'bin'
        foreach ($t in $targets) { Copy-Item (Join-Path $bb "$t.exe") $stage }
        Get-ChildItem $bb -Filter '*.dll' -ErrorAction SilentlyContinue | Copy-Item -Destination $stage
        $rt = Join-Path (Split-Path $CLANG_DIR) 'x86_64-w64-mingw32\bin'   # the compiler's runtime DLLs go next to the engine
        foreach ($dll in 'libc++.dll', 'libomp.dll', 'libunwind.dll', 'libwinpthread-1.dll') {
            if (Test-Path (Join-Path $rt $dll)) { Copy-Item (Join-Path $rt $dll) $stage }
        }
        if ((Run (Join-Path $CLANG_DIR 'clang.exe') @('-O2', '-static', '-o', (Join-Path $stage 'cpu-flags.exe'), (Join-Path $HERE 'windows\cpu-flags.c'))) -ne 0) { Die 'could not build cpu-flags.exe' }
        Set-Content -Path (Join-Path $stage '.stamp') -Value $stamp -NoNewline
        if ((Run-Logged (Join-Path $stage 'llama-server.exe') @('--version') $log) -ne 0) {
            Remove-Item $stage -Recurse -Force; Die "the built engine cannot start (log: $log); keeping the previous engine"
        }
        if (Test-Path $BINDIR) { Remove-Item $BINDIR -Recurse -Force }
        Move-Item $stage $BINDIR
    }
    Copy-Item (Join-Path $HERE 'data\x1-draft-ids.txt') (Join-Path $PREFIX 'x1-draft-ids.txt') -Force
}
if (-not (Test-Path (Join-Path $BINDIR 'llama-server.exe'))) { Die "no llama-server.exe in $BINDIR" }
if ($ENGINE_ONLY -eq 1) { Say "Engine ready in $BINDIR"; exit 0 }

# ---------------------------------------------------------------- model
# A model starts like one: a GGUF file begins with the magic. A proxy or a captive network can answer with a web page.
function Test-Gguf([string] $f) {
    if (-not (Test-Path $f)) { return $false }
    $fs = [IO.File]::OpenRead($f); try { $b = New-Object byte[] 4; $n = $fs.Read($b, 0, 4) } finally { $fs.Close() }
    return ($n -eq 4 -and [Text.Encoding]::ASCII.GetString($b) -eq 'GGUF')
}
function Get-HF([string] $repo, [string] $file, [string] $dest) {
    if (Test-Path $dest) { return }
    Say "Downloading $repo/$file"
    $url = "$HF/$repo/resolve/main/$file"
    $auth = @(); if ($env:HF_TOKEN) { $auth = @('-H', "Authorization: Bearer $($env:HF_TOKEN)") }
    # resume after drops; a stalled transfer (< 50 kB/s for 60 s, as some proxies leave them) is restarted from where it got to
    $ok = $false
    for ($try = 1; $try -le 100; $try++) {
        $rc = Run $CURL (@('-fL', '-C', '-', '--speed-limit', '50000', '--speed-time', '60', '--connect-timeout', '30', '-o', "$dest.part") + $auth + @($url))
        if ($rc -eq 0) { $ok = $true; break }
        if ($rc -eq 33) { Remove-Item "$dest.part" -Force -ErrorAction SilentlyContinue }   # the server cannot resume: start over
        if ($rc -eq 22) { break }
        Write-Host "   (transfer interrupted, rc $rc; resuming)"; Start-Sleep 3
    }
    if (-not $ok) { Die "the download of $file failed; run .\install.ps1 again to resume it" }
    if (-not (Test-Gguf "$dest.part")) {
        Remove-Item "$dest.part" -Force
        Die ("$file is not a GGUF model file: the download from $url did not start with a model header.`n" +
             '       A proxy, a mirror or a captive network can send a web page instead of the file. Run .\install.ps1 again.')
    }
    Move-Item "$dest.part" $dest -Force
}
$MODEL = Join-Path $M 'model.gguf'
if (-not (Test-Path $MODEL)) {
    Get-HF $BASE_REPO $BASE_FILE (Join-Path $M 'base.gguf')
    if ($MTP -eq 1) {
        Get-HF $MTP_REPO $MTP_FILE (Join-Path $M 'mtp-sidecar.gguf')
        $GGUF_PY = Join-Path $SRC 'gguf-py'
        if (-not (Test-Path $GGUF_PY)) {   # --model-only without a source tree: fetch just the pinned fork (its gguf-py knows PTQ1_0)
            $gsrc = Join-Path $PREFIX 'gguf-src'
            if (-not (Test-Path (Join-Path $gsrc '.git'))) {
                New-Item -ItemType Directory -Force -Path $gsrc | Out-Null
                $null = Run $GIT @('-C', $gsrc, 'init', '-q')
                if ((Run $GIT @('-C', $gsrc, 'fetch', '-q', '--depth', '1', $FORK_URL, $FORK_SHA)) -ne 0) { Die 'could not fetch gguf-py (needs git)' }
                $null = Run $GIT @('-C', $gsrc, 'checkout', '-q', 'FETCH_HEAD')
            }
            $GGUF_PY = Join-Path $gsrc 'gguf-py'
        }
        Say 'Attaching the multi-token-prediction (MTP) head to the model (for speculative decoding)'
        if ((Run $PY @('-I', (Join-Path $HERE 'scripts\graft_mtp.py'), '--gguf-py', $GGUF_PY, (Join-Path $M 'base.gguf'), (Join-Path $M 'mtp-sidecar.gguf'), "$MODEL.part")) -ne 0) {
            Die 'the MTP graft failed; run .\install.ps1 again, or --no-mtp'
        }
        Move-Item "$MODEL.part" $MODEL -Force
        Remove-Item (Join-Path $M 'base.gguf'), (Join-Path $M 'mtp-sidecar.gguf') -Force
        Remove-Item (Join-Path $M 'no-mtp') -Force -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $PREFIX 'gguf-src') -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Move-Item (Join-Path $M 'base.gguf') $MODEL
        Set-Content -Path (Join-Path $M 'no-mtp') -Value ''
    }
}
Say ('Done. {0:N1} GB model in {1}' -f ((Get-Item $MODEL).Length / 1GB), $M)
Write-Host "Start it:           $HERE\serve.ps1   (or serve.cmd)"
Write-Host 'Then chat:          open http://127.0.0.1:8080 in a browser   (API for code: http://127.0.0.1:8080/v1)'
