# memwhere

**See what's really using your Mac's unified memory: local models, simulators, coding agents and apps.**

Load a 30 GB model with llama.cpp, then look for it in Activity Monitor. It isn't there:

| llama-server running a 29.7 GB GGUF | Memory |
|---|---|
| Activity Monitor, `top`, and tools built on them | **559 MB** |
| Actually in RAM | **30.2 GB** |

*Measured on macOS 27.2 with GLM-4.7-Flash Q8, 8K context, all layers on the GPU.*

memwhere finds the missing memory and tells you which model it is.

```
128 GB unified memory   pressure normal   swap 1.8 GB

██████████████████████▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▒▒████████████▓▓▓▓░░░░░░░░░░░░░░░░░░░░░░░░·········

MODELS                                                     RAM  compressed  processes
  glm-4.7-flash:q8_0                                   30.2 GB        0 MB          1
    llama-server, pid 4242: 29.7 GB weights (Activity Monitor shows only 559 MB)

SIMULATORS                                                 RAM  compressed  processes
  iPhone 18 Pro                                         8.3 GB      7.3 GB        302
    xcrun simctl shutdown 3F2504E0-4F89-41D3-9A0C-0305E82C3301

CODING AGENTS                                              RAM  compressed  processes
  Claude Code: my-website                               1.6 GB      1.2 GB         59
```

*Example output, shortened.*

## Menu bar app

<img src="docs/images/menu-bar.png" width="270" alt="70% in use, 39 GB left, over a strip colored by what uses the memory">

![Memory drawn to scale by category, booted simulators, and which models fit](docs/images/app.png)

*Example data.* Click for details. Right-click to choose what the menu bar shows, or to open it at login.

### Is it memory, or the processor?

![Cores drawn to scale by who is using them, and a queue of test jobs](docs/images/processor.png)

*Example data.*

When everything is slow, **Processor** shows which of the two is full, and who has the cores: simulators (a freshly
booted one is the busiest thing on most Macs), coding agents and what they started, and apps.

**Queue** shows jobs that share something scarce, such as UI tests taking turns on a few simulators. It appears when a
script reports one: write a JSON file per job to `~/Library/Application Support/Memwhere/Queue`, rewrite it when the
job starts, and delete it at the end.

```json
{"pid": 4242, "name": "my-website", "detail": "testCheckout", "simulator": "<UDID>", "state": "waiting", "since": 1798853854, "slots": 3}
```

`state` is `waiting` or `running`, and `since` is when that state began. `detail`, `simulator` and `slots` are optional.
Jobs whose process is gone are ignored.

## Which of my models fit right now?

```
$ memwhere models
Room for a 31.4 GB model right now   (GPU limit 108 GB)

MODEL                                      on disk      needs  fits now?
[1] GLM-4.5-Air-Q5_K_M                     77.8 GB   ~79.8 GB  no, short by 48.4 GB
[1] glm-4.5-air:q5_k_m                     77.8 GB   ~79.8 GB  no, short by 48.4 GB
glm-4.7-flash:q8_0                         29.7 GB   ~30.6 GB  yes
```

It finds GGUF and safetensors models from Ollama, LM Studio, Hugging Face, llama.cpp and anywhere else
Spotlight can see. It also spots the same weights stored twice, even when one copy is split into parts or
renamed by Ollama.

## Install

**App:** download `Memwhere-0.4.0.zip` from [Releases](https://github.com/w3h9uf/memwhere/releases/latest),
unzip it and move Memwhere to Applications. macOS 13 or later, Apple silicon or Intel (Intel is untested).

**Command line:** it is inside the app. To put it on your path:

```sh
sudo mkdir -p /usr/local/bin
sudo ln -s /Applications/Memwhere.app/Contents/Helpers/memwhere /usr/local/bin/memwhere
```

**From source:** needs Xcode 15 or later. `scripts/build-app.sh` builds the app; for the command line tool only:

```sh
git clone https://github.com/w3h9uf/memwhere.git
cd memwhere
swift build -c release
sudo mkdir -p /usr/local/bin
sudo cp .build/release/memwhere /usr/local/bin/
```

## Use

```
memwhere                 models, simulators, coding agents and apps in RAM
memwhere models          models on disk, and which ones fit right now

--all                    show everything, including macOS processes
--context <tokens>       context length for "needs" estimates (default 8192)
--dir <folder>           also look for models here (repeatable)
--json                   machine-readable output
```

The command line tool only reads. The app can also shut down a simulator, after you confirm. Neither deletes
files, needs root, or makes network connections. `--json` output includes file paths and project folder names, so check it before sharing.

## Why other tools miss it

The "Memory" column is a process's *physical footprint*. It deliberately leaves out clean pages that come
from a file, because macOS can usually drop them and read them again. llama.cpp maps its weights straight
from the GGUF file and hands those same pages to the GPU, so tens of gigabytes count as "a cached file"
that belongs to nobody.

Engines that copy weights into their own memory, such as MLX, don't have this problem. memwhere labels
those with the model's name and doesn't count anything twice.

## How it works

- **Mapped weights:** for each large process, memwhere asks the kernel which files are mapped and how many
  of their pages are in RAM. Two servers sharing one file are counted once.
- **Simulators:** each booted simulator is hundreds of small processes. They are added up per device.
- **Coding agents:** Claude Code, Codex, Gemini CLI, OpenCode and Aider, with everything they started,
  grouped by project folder.
- **Apps:** helpers are added to the app macOS holds responsible for them.
- **Working or idle:** a group is working if it uses more than 5% of one CPU core, or, for apps, if you are using
  it. The menu bar app checks once a minute.
- **Processor:** CPU time each group used over about three seconds, while the window is open. "Busy threads" are running
  or waiting for a core.
- **Compressed memory:** shared out in proportion to what each process has in the compressor.

## What is estimated

- **RAM per group.** macOS doesn't report how well each process compressed, so all get the average ratio.
- **"Idle up to".** For the time before memwhere was watching, it goes by what is on disk: when a simulator was
  started or last had an app installed, when a Claude Code project's transcript last changed, when macOS says an
  app was last used, and when a model server or another agent was started. It may have been used since, hence
  "up to". Background work also counts as working, so check before you shut something down.
- **"needs".** Weights, plus attention cache at 16-bit precision, plus 512 MB. It is too high for
  sliding-window and quantized caches. If a model doesn't describe its cache, 5% of its size is used.
- **"fits now".** Assumes the whole model goes on the GPU and keeps 5% of RAM in reserve. Mixture-of-experts
  models that stream from disk can run in less.
- **Duplicates.** Compared by tensor names, types, shapes and sampled data, not every byte. Check before you
  delete. Copies made in Finder may already share storage.
- **"macOS itself" on the Processor page.** All cores in use, minus what we can attribute. It includes processes of
  other users and ones that started and ended between two looks.
- **Kernel, shared libraries and file cache.** What is left after everything else, not a measurement.

"GB" means 1024³ bytes, as in Activity Monitor. Finder shows slightly larger numbers.

## Windows

Not available yet. The plan for a version for NVIDIA GPUs is in [docs/windows-spec.md](docs/windows-spec.md).

## Contributing

Bug reports about wrong numbers are the most useful kind: include your macOS version, the engine, and what
`footprint <pid>` says. `swift test` runs the tests. The accounting is in `MemwhereCore`, a library with no
dependencies, so other apps can use it too.

## License

[MIT](LICENSE)
