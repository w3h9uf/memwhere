# memwhere for Windows: build spec

You are building the Windows version of [memwhere](https://github.com/w3h9uf/memwhere) on a Windows PC with
an NVIDIA GPU. Read this whole file first. The person you work for wants a small tray app, not a dashboard.

## The product in one sentence

**Which of my models will run on this PC right now, how well, and what should I close to make it fit?**

### Why not "what is using my VRAM"

[gputaskman](https://github.com/shanselman/gputaskman) (MIT, 4,000+ stars, very active) already answers that in
the terminal, for NVIDIA, AMD and Intel, with weights, KV cache and WSL support. Do not rebuild it. Its
documentation shows no answer to "will this model on my disk fit, and with how many layers on the GPU?", no
tray app, and no duplicate finder (checked 2026-12-22; check again before you start). That is the gap.

Attribution exists here only to support the answer: "close Chrome and the game launcher and it fits".

### Not in scope

Temperatures, clocks, fans, tokens per second, overclocking, AMD and Intel GPUs, Linux, killing processes,
downloading models, telemetry, accounts. No network access except to `127.0.0.1`.

## Windows is not the Mac: three pools, not one

| Pool | What it means to the user |
|---|---|
| VRAM (dedicated) | Fast. The model wants to be here. |
| Shared GPU memory | System RAM the GPU reaches over PCIe. Works, much slower. |
| System RAM | Where layers left on the CPU run. |

NVIDIA's Windows driver can move CUDA allocations into shared memory instead of failing (the "CUDA - Sysmem
Fallback Policy" setting). The user sees no error, only a slow model. So the verdict is never just yes or no.

## Phase 0: prove the numbers first (stop and report after this)

Write a throwaway probe and fill in the table before writing any product code. Record Windows build, driver
version, GPU and engine version. **If a claim below turns out false, change the design, not the measurement.**

Use one llama.cpp CUDA build and one Ollama install, a model that fits in VRAM, and one that does not. If the
PC has none, ask the user before downloading: name the file, source and size.

Measure at idle, loaded, during generation, and after unloading:

| # | Claim to test | Compare |
|---|---|---|
| 1 | NVML gives correct device totals, but no per-process memory under WDDM (documented) | `nvmlDeviceGetMemoryInfo`, `nvmlDeviceGetComputeRunningProcesses` |
| 2 | `\GPU Process Memory(*)\Local Usage` is close to what llama.cpp logs as CUDA buffers | counter vs. log lines containing `buffer size` |
| 3 | `Dedicated Usage` double counts shared surfaces, so `Local Usage` is the better one | sum over processes vs. NVML used |
| 4 | An oversized model shows up in `Non Local Usage` and slows down | counter, tokens per second |
| 5 | Partial offload: CPU layers sit in memory-mapped pages that Task Manager's default Memory column omits | Task Manager vs. working set vs. `QueryWorkingSetEx` |
| 6 | With every layer on the GPU, the mapped file's pages are still partly in the working set, but Windows can reclaim them | same, plus available RAM before and after |
| 7 | The fit formula below is right | predicted vs. logged buffers, for at least 3 models and 2 context sizes |

Pass bar for 2 and 7: within 5% or 300 MB, whichever is larger. Save raw output in `windows/docs/phase0.md`
without user names, project names or full paths.

**Stop here and show the user the table.** If claim 2 or 7 cannot reach the bar, say so plainly; do not build a
UI on numbers you do not trust. If gputaskman has added fit prediction by then, recommend contributing to it.

## Phase 1: core and command line

Same repository, in `windows/`. C# on the current .NET LTS release.

```
windows/
  Memwhere.Core/     no UI, no console output
  Memwhere.Cli/      memwhere.exe
  Memwhere.Tray/     phase 2
  Memwhere.Tests/
```

Port the logic from `Sources/MemwhereCore`; it is the reference for behavior. Reuse as is:

- `ModelFile.swift`: GGUF and safetensors header parsing, cache size, weight fingerprint.
- `ModelStore.swift`: Ollama manifests, Hugging Face cache, split files, duplicates, display names.
- `ParsingTests.swift`: port every parsing test, including the truncation one. Headers are untrusted input.

### Data sources

| Need | Source |
|---|---|
| GPUs, total and used VRAM | NVML (`nvml.dll`, ships with the driver) |
| Per-process VRAM and shared memory | PDH `\GPU Process Memory(*)\Local Usage` and `Non Local Usage` |
| Match a counter to a GPU | The instance name holds the adapter LUID; map LUID to PCI bus via DXGI/SetupAPI, never by order |
| RAM and commit | `GlobalMemoryStatusEx`, `GetPerformanceInfo` |
| Mapped weights | `VirtualQueryEx` for `MEM_MAPPED` regions, `GetMappedFileNameW`, `QueryWorkingSetEx` for resident pages |
| App grouping | Process tree plus executable; package identity for Store apps |

- Use `PdhAddEnglishCounterW`: counter names are translated on non-English Windows.
- A missing or failed reading is "unknown", never 0.
- Device total comes from NVML. If processes add up to more than the total, show the total and mark the parts
  as estimates; if less, show the rest as "not attributed".
- PIDs are reused: identify a process by PID and creation time.
- No administrator rights. Processes that cannot be opened are listed with what is known.
- Bound the resident-page scan: only processes with a mapped model file, at most every 15 seconds.

### Finding models

- Ollama: `OLLAMA_MODELS`, else `%USERPROFILE%\.ollama\models`.
- Hugging Face: `HF_HUB_CACHE`, `HF_HOME`, else `%USERPROFILE%\.cache\huggingface\hub`.
- LM Studio: `%USERPROFILE%\.lmstudio\models`, else `%USERPROFILE%\.cache\lm-studio\models`.
- llama.cpp: `LLAMA_CACHE`, else `%LOCALAPPDATA%\llama.cpp`.
- `--dir` folders. Confirm each default on the real machine. Do not crawl whole drives.
- Hugging Face uses symlinks or full copies depending on Developer Mode, and Windows has hard links: compare
  volume and file ID before calling anything a duplicate that wastes space.

### The fit answer

Read tensor sizes per layer (`blk.N.*`) from the GGUF header, not file size divided by layer count.

```
vram_needed(n) = weights of the n GPU layers + cache of those layers + compute buffer
vram_room      = NVML free - reserve          reserve: start at max(512 MB, 5%), tune in phase 0
ram_needed(n)  = weights of remaining layers + their cache + overhead
```

Cache size: port `cacheBytesPerToken`, including the latent attention case. Default context 8192. Fit the
compute buffer constant from phase 0 data and write down where it came from.

One verdict per model:

| Verdict | Shown as |
|---|---|
| Already loaded | "Loaded" |
| All layers fit in VRAM | "Runs fully on the GPU" |
| Some do, the rest fits in RAM | "31 of 48 layers on the GPU" plus the flag, `-ngl 31` |
| All would fit after closing things | the row above, plus "Close X to fit it all (short by 2.1 GB)" |
| Does not fit in VRAM plus RAM | "Too big for this PC" |
| Unknown format or missing parts | say which |

- Never promise tokens per second.
- Several GPUs: list each, and evaluate a split only for identical cards; otherwise use the largest.
- Mixture-of-experts models can keep experts in RAM. Version 1 labels them "may run in less"; do not guess.
- Suggest closing only ordinary user apps that hold VRAM. Never suggest `dwm.exe`, `csrss.exe` or drivers.

### Commands

```
memwhere                what is in VRAM and RAM, largest first
memwhere models         models on disk with a verdict
  --context <tokens>  --dir <folder>  --gpu <index>  --json
```

Keep JSON field names from the Mac version where the meaning is the same.

### WSL

Many CUDA users run engines inside WSL2, where Windows sees only one virtual machine. Version 1:

- Label that memory "WSL" and count its VRAM from the device total.
- **Never start WSL to look inside it.** Check running distributions with `wsl.exe --list --running`
  (its output is UTF-16).
- Reading models and processes inside WSL is version 2. Look at how gputaskman does it first; it is MIT.

## Phase 2: tray app

WPF, with a tray icon. It should look like the Mac menu bar app. If `Sources/MemwhereApp` is not in the
repository yet, ask the user for its source or preview images before designing anything.

- **Tray icon:** a small column that fills up with VRAM use. Tooltip: "61% of VRAM in use, 9.4 GB left", then the
  largest users. Always say whether a number is used or left; a bare "9.4 GB" is ambiguous.
- **Header:** one large number, the VRAM room for a model right now.
- **"In memory":** two columns drawn to scale, VRAM and RAM, each layer tied to its row by a thin line.
  Every row shows both GB and percent.
  Shared GPU memory gets a hatched layer inside RAM. If a model has spilled there, say so in words:
  "3.2 GB of this model is in slow memory".
- **"What fits":** one bar per model, a line marking the room you have, hatching past the line, and the verdict.
- Flat, compact, condensed bold numerals. Light and dark. **No purple.** No gradients, no glass, no cards in
  cards, no stock Fluent dashboard look.
- Correct at 100%, 150% and 200% scaling, on a second monitor, and with the taskbar on any edge Windows allows.
- Keyboard and Narrator work. Never rely on color alone.
- Closed: device totals only, every 5 seconds, under 0.5% CPU. Open: full refresh every 5 seconds.

Version 1 has no button that closes other programs. It names them; the user decides.

## Done means

- [ ] Phase 0 table filled in with real numbers and shown to the user.
- [ ] Tests pass locally and in CI (`windows-latest` has no GPU: test logic with recorded fixtures).
- [ ] Missing NVML, no NVIDIA GPU, and a driver restart all give a clear message, not a crash.
- [ ] For 3 models, the predicted layer count was actually loaded with that `-ngl` and did not spill.
- [ ] One model predicted not to fit was shown to spill or fail.
- [ ] Screenshots of both screens, light and dark, from the real app with made-up names.
- [ ] README lists what is measured, what is estimated, and what was not tested.

## Working rules

- Work on a branch. **Do not push, open a pull request or publish a release until the user says so.** The
  repository is public.
- Before any commit, check that no user names, project names, paths, tokens or model lists from this PC are in
  it. Use the GitHub noreply address as the commit email.
- Do not delete or move model files. Do not change NVIDIA, Ollama or Windows settings; if a test needs a
  different fallback policy, ask the user to change it.
- Stop only processes you started.
- Unsigned builds trigger SmartScreen. Say so in the README; signing is a later decision.

## Known facts and where they come from

- Per-process memory is unavailable from NVML under WDDM:
  [NVML reference](https://docs.nvidia.com/deploy/nvml-api/structnvmlProcessInfo__t.html)
- How Windows counts GPU memory, and why shared surfaces are counted more than once:
  [GPUs in the Task Manager](https://devblogs.microsoft.com/directx/gpus-in-the-task-manager/)
- GPU process counters have reported wrong values on some Windows versions:
  [Microsoft support](https://learn.microsoft.com/en-us/troubleshoot/windows-client/performance/gpu-process-memory-counters-report-wrong-value)
- Resident pages of mapped files:
  [QueryWorkingSetEx](https://learn.microsoft.com/windows/win32/api/psapi/nf-psapi-queryworkingsetex)
- Local vs. Dedicated Usage, spill and WSL behavior, measured on real PCs:
  [gputaskman deep dive](https://github.com/shanselman/gputaskman/blob/main/DEEP-DIVE.md)

Everything else in this file is a design decision or an untested assumption. Phase 0 exists to tell them apart.
