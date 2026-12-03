# Windows (native)

openset-llm runs on Windows 10/11 x64 without WSL. The engine is the same patch set on PrismML's llama.cpp fork,
built with [llvm-mingw](https://github.com/mstorsjo/llvm-mingw) (clang + libc++ + libomp). Experimental: measured on
one desktop so far (below).

## Install and run

Needs git and Python 3.9+. `install.cmd` fetches the compiler (~190 MB, unpacked under `%USERPROFILE%\.openset-llm\tools`,
no admin rights), CMake and Ninja (into a venv) when they are missing, builds the engine, downloads the model
(~7.3 GB from Hugging Face; stalled transfers resume by themselves) and attaches the MTP head.

```bat
install.cmd                  &rem build for this CPU, download + prepare the model
install.cmd --portable       &rem one engine for every x86-64 CPU (the kernel is picked at start-up)
install.cmd --check          &rem only print the CPU path and RAM
install.cmd --model-only     &rem keep the engine, just fetch + prepare the model
install.cmd --engine-only    &rem build the engine, no model download
serve.cmd                    &rem same options as ./serve: --port, --ctx, --threads, --multi, --no-spec, --kv8, ...
serve.cmd --port 8095 -- --lora my-adapter.gguf    &rem llama-server flags after --
start.cmd                    &rem install on first run, then serve and open the browser
```

The `.cmd` files run the `.ps1` scripts with `-ExecutionPolicy Bypass`; from PowerShell you can also call
`.\serve.ps1` directly (write `---` instead of `--` there: PowerShell eats a bare `--`). Windows PowerShell 5.1 and
PowerShell 7 both work.

## Copy a ready install to another PC (no compiler, no Python there)

Build with `install.cmd --portable` on any PC, then copy, keeping the layout:

| from this PC | to the other PC |
| --- | --- |
| the repo folder (e.g. `C:\openset-llm`) | anywhere, e.g. `C:\openset-llm` |
| `%USERPROFILE%\.openset-llm\bin\` (~60 MB) | `%USERPROFILE%\.openset-llm\bin\` |
| `%USERPROFILE%\.openset-llm\models\model.gguf` (6.2 GB) | `%USERPROFILE%\.openset-llm\models\model.gguf` |

Then `serve.cmd` on the other PC. The portable engine loads the best of its CPU variants (`ggml-cpu-icelake.dll`,
`ggml-cpu-alderlake.dll`, `ggml-cpu-haswell.dll`, ...); the server prints which one (`load_backend: loaded CPU backend
from ...`).

## Memory on Windows

The server needs about **8.1 GB of commit** (private memory: the repacked weights, KV cache, draft state) and holds
about 7.2 GB in its working set at the default 4k context. Windows refuses an allocation when the commit limit
(RAM + page file) is used up, even with free RAM, so before starting it on a 16 GB laptop close large applications
until Task Manager > Performance > Memory shows at least ~8.5 GB of "Committed" headroom, or enlarge the page file.

The model file itself is memory-mapped and is not part of the commit: once a weight has been repacked, its mapped pages
leave the working set (`VirtualUnlock`, the Windows counterpart of the `madvise(MADV_DONTNEED)` the Linux build uses)
and stay in the standby list as file cache.

## Measured (2026-12-03, one desktop)

Intel Core i9-11900 (Rocket Lake, 8 cores, AVX-512 VNNI + VBMI), 64 GB DDR4-2667 dual channel, Windows 11, a busy
machine (a Java server running alongside). Decode is bound by memory bandwidth: every token streams ~6 GB of weights,
and this box's ceiling is ~5 tok/s, so the absolute numbers are far below the README's server boxes.

| llama-bench, 8 threads | prompt pp64 tok/s | decode tg32 tok/s |
| --- | --- | --- |
| this engine, AVX-512 path (native build) | 20.6 | 3.0 |
| same build, `GGML_PTQ1_FAST=0` (the fork's own kernel) | 1.3 | 1.0 |
| this engine, 256-bit AVX2 path (portable build, `ggml-cpu-haswell.dll`) | 9.5 | 3.2 |

`serve.cmd` (speculation on): 4.7 tok/s decode on a short coding prompt with 28 of 30 drafts accepted. Greedy replies of
the AVX2 path equal the AVX-512 path's on the prompts tried. Not measured: a real AVX2 / AVX-VNNI laptop
(`ggml-cpu-alderlake.dll`), CPUs with performance and efficiency cores (try `--threads` with the number of P-core
threads as well as the default).

## What differs from the Linux build

- `kernels/osl-compat.h`: aligned allocation (`_aligned_malloc` / `_aligned_free`), the kernels' mutexes (SRW locks:
  ggml-cpu.c brings its own pthread shim on Windows) and a monotonic clock.
- `kernels/ptq1-drop.h`: the Windows drop of repacked source pages (above). `GGML_PTQ1_THP` (huge pages) is Linux only.
- `patches/windows/0101-resume-identity-windows.patch`: saved resume states are keyed by the engine binary and the
  `GGML_*` / `LLAMA_*` / `X1_*` environment on Windows too, as on Linux.
- Build flags: `-D_WIN32_WINNT=0x0A00` (cpp-httplib needs Windows 10 APIs) and `-include cstdlib` (libc++ does not
  include it transitively the way libstdc++ does, and the fork relies on that).
- `windows/cpu-flags.c` (built as `bin\cpu-flags.exe`) prints the CPU's flags under their `/proc/cpuinfo` names, so
  `serve.ps1` picks the speculation default and checks `--kv6` / `--kv5` the same way `./serve` does.
- The prebuilt-release download (`--prebuilt`, `--bin-url`) and `bench/` are Linux only.
