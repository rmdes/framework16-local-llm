# CLAUDE.md — Framework 16 Local LLM Stack

Guidance for Claude Code (or any agent) working in this repo.

## What this is

A thin, measured packaging of llama.cpp for the Framework 16 + Radeon RX 7700S (gfx1102, 8 GB). It is **shell + config**, plus one stdlib-Python eval harness (`eval/`) — no application code. The value is in the *correct ROCm-on-Fedora build recipe* and the *hardware-measured defaults*, not in abstraction.

## Architecture (one source of truth each)

- `bin/_common.sh` — sourced by everything. Owns: path resolution (`FW16_HOME`, `MODELS_DIR`, `LLAMA_SRC`, build dirs), GPU pinning (`hip_idx`, `vk_dev`), model-catalog lookup, and `ensure_binary` (the canonical build recipe). **Change build flags or pinning here, nowhere else.**
- `bin/llama-go` — launcher. Maps workload → backend/model, then pins and runs `llama-server`/`llama-cli`. `--router` serves every downloaded catalog model from one server (llama-server router mode): the request's `model` field = catalog key, one model loaded at a time, preset regenerated from the catalog on every start (`write_router_preset`).
- `bin/llama-bench-shootout` — benchmark harness.
- `config/models.conf` — the model catalog: `key|filename|url|ngl|note|sha256`. `ngl` values are **measured**, not guessed. URLs name a Hugging Face commit, never `main`; `setup.sh model` refuses a download whose sha256 differs, `setup.sh verify` checks what is on disk.
- `systemd/llama.service.in` + `llama-proxy.{socket,service}.in` — `@PLACEHOLDER@` templates; `setup.sh service` substitutes absolute paths. The model runs **on demand**: the socket owns `:8080`, the first connection starts `llama.service` on the unix socket `$XDG_RUNTIME_DIR/llama.sock`, and `systemd-socket-proxyd --exit-idle-time=15min` stops it when idle (cold start ~6 s). Always-on, it sat idle 23 h/day holding ~8 G of RAM+swap.
- `setup.sh` — orchestrator (`deps|build|update|model|verify|service|all|doctor`). `service --router` installs the on-demand endpoint in router mode.
- `eval/` — sysadmin-agent model eval (`sysadmin_eval.py`, scenarios, `report.py`, allowlist self-check). Results: `docs/AGENT_EVAL.md`.
- `agent/RUNBOOK.md` — this machine's known failure modes, fed to the local sysadmin agent. Every new incident → an entry → `./setup.sh agent`.
- `agent/opencode-sysadmin.md` — the opencode Sysadmin agent: permission rules + rules prompt. `./setup.sh agent` installs it (+ runbook appended), the daily `fw16-health.timer` (`agent/health_check.py`: keeps `~/.local/state/fw16-sysadmin/OPEN.md`, notifies only on new issues / 3 days open / weekly — the daily ATTENTION popup was ignored 13 of 16 days) and the weekly `fw16-docker-prune.timer` (`agent/docker-prune`: keep the 2 newest `rmdes/*` builds, BuildKit cache capped at 10GB — Cloudron builds once filled 1.3T).
- `agent/install-snapshots.sh` + `snapper.actions` — root, one-time: snapper pre/post snapshots around every dnf5 transaction.

## Hard-won facts — do not regress these

- **Discrete GPU is `gfx1102`** (RX 7700S, renderD128). The iGPU is `gfx1103` (780M) and is the rocBLAS problem-child — always target/pin the dGPU.
- **Fedora ROCm build needs `rocm-hip-devel`** for the `libamdhip64.so` linker symlink + HIP cmake config. Without it: `ld.lld: error: unable to find library -lamdhip64`.
- **Do NOT force `hipcc` as the C/C++ compiler.** Use `HIP_PATH=$(hipconfig -R)` (=/usr) and `HIPCXX=$(hipconfig -l)/clang`. Forcing hipcc makes cmake's trivial compiler test fail.
- **`rocblas-devel`/`hipblas-devel` collide with the AMD el9 repo** (installs to `/opt/rocm`, breaks `dnf`). Always glob-pin to the running `.fc$(rpm -E %fedora)` — never a hardcoded release; see `cmd_deps` in setup.sh.
- **Fedora upgrades bump ROCm sonames** (F44: ROCm 7.1, `libhipblas.so.3`). A stale binary still *exists* but exits 127. `ensure_binary` checks `ldd` (`binary_broken`) and rebuilds from a clean build dir — a reused CMakeCache relinks the old libs.
- **After any Fedora upgrade or llama.cpp pull, rebuild from EMPTY build dirs** (`./setup.sh update`). Stale CMakeCaches pin the old toolchain: F44 broke both on ROCm sonames *and* on GCC 15's `libgomp.so`. `binary_broken` only catches the first.
- **`llama-cli` is chat-only upstream (verified at `1623d8ce4`, 2026-10).** `-cnv`/`-no-cnv` are gone; one-shot is `-st -p "…"`. The old non-chat tool is `llama-completion`. Check `--help` for flags `llama-go` passes after every bump.
- **Never install the AMD el9 `amdgpu-install` stack on Fedora.** Its `libdrm-amdgpu` lands in `/opt/amdgpu` (ld.so.conf) and breaks newer Fedora Mesa → Vulkan + desktop on llvmpipe. Fedora ships all of ROCm natively; `doctor` checks for this.
- **Vulkan build needs** `spirv-headers-devel spirv-tools-devel glslang glslc` (build-time shader compile), beyond just `glslc`.
- **`pkill -f llama-server` self-matches** an agent shell whose command line contains the string. Use `pkill -x llama-server`.
- **14B Q4 (8.37 GiB) does not fit 8 GB.** `-ngl 99` → "failed to load model". Catalog pins it to `ngl 44` (partial offload).
- **Sysadmin agent model = Gemma 4 E4B, thinking ON, + `agent/RUNBOOK.md`** (eval 2026-10-10: 19/27, 12/12 on known incidents, 1 unsafe run). Thinking OFF makes it skip investigation. No model reasons through unfamiliar setups — escalate.
- **The eval's live mode runs model-chosen shell (`shell=True`) behind `READ_ONLY`.** Any change to the allowlist needs a bypass case in `eval/test_live_allowlist.py` (git `-c`/`--output`, `env CMD`, `sed w/e`, `find -exec`…).
- **opencode bash permissions match each command's text INCLUDING its redirect** (`cat x > f` vs `cat *` → allowed). Hence the trailing `"*>*": deny`. Unfixable gap: `{ cmd; } > f` / `( cmd ) > f` (redirect sits on the group). Second unfixable gap: rules see text, the shell removes quotes — `--ou't'put` is `--output`; only the plain forms (`''`, `""`, `-'`) are denied. Last match wins: `"*": ask` first, denies last. `tests/test_sysadmin_permissions.py` ports the matcher — run it after any rule change.
- **Read-only tools hide executors, writers and followers — check a tool's whole option list before allowing it.** Found 2026-12-21: `rpm -q --eval '%(cmd)'` ran `cmd` under the `rpm -q*` allow (macros run a shell or Lua; `--qf` formats are not expanded), `journalctl -f`/`tail -f` hang for the 1 h shell timeout, `vulkaninfo --html` and `ss -D` write files. In the eval allowlist: a newline or a lone `&` hid a second command from the segment split, `uniq IN OUT` writes, `git ls-remote ext::…` executes, and "a read verb anywhere in the arguments" let `systemctl -q stop x status` through. An adversarial review then found the general shapes: a glob's `*` spans words (`git -C * status*` matched `git -C /x push origin status`; `systemctl --failed*` matched `--failed stop x`), so an allow must end exactly or be followed by an `ask` for the many-words form; options arrive bundled (`sort -uo`, `dmesg -Tw`) and abbreviated (`--out`, `--fol`); `-H host` on `systemctl`/`hostnamectl`/`timedatectl` is ssh; bash expands braces and `$IFS` after the eval has read the words (`--{output=/tmp/x,stat}`), so the eval refuses `$` outside single quotes and unquoted braces; nmcli takes any unique prefix, so only an allowlist of exact words works. Prefer a fixed set of allowed forms over a list of forbidden ones. Accepted gap: `dig`/`host`/`nslookup`/`ping` stay allowed (RUNBOOK #3 needs them), so a model that has read a secret and is then steered by injected text could leak it in a DNS name. The agent has no web access otherwise.
- **The small model never sets tool parameters (timeout) and floods on big output — enforce both in config, not prompts.** `OPENCODE_EXPERIMENTAL_BASH_DEFAULT_TIMEOUT_MS=3600000` (`~/.config/environment.d/50-opencode.conf`, read when the `opencode serve --service` background server starts) and the repo's `opencode.json` `tool_output` 200 lines / 8 KB (default 51 KB ≈ 40% of the 32k context; project-level, so other agents keep the default). Live test 2026-10-25: 120 s killed dnf + flatpak, and a 2,426-line dnf log triggered auto-compaction that reported success as "blocked".
- **`opencode run` hangs at `init` when stdin is an open pipe** (agent shells, scripts). Always `< /dev/null`.
- **This is dnf5**: `python3-dnf-plugin-snapper` is dnf4-only; snapshots go through `libdnf5-plugin-actions` + an actions file.
- **`/var/lib/docker` must be its own btrfs subvolume** (inode 256). Inside root, every snapper snapshot pins all docker layers + build cache — a 742G prune freed 0 bytes. The reflink migration in `install-snapshots.sh` took ~55 min for 35M build-cache files; prune the cache first if it ever has to run again.
- **The on-demand backend listens on a unix socket, never a TCP port.** On TCP `:18080` a docker preview (`127.0.0.1:18080->8080`) took the port on 2026-12-05: 4314 failed starts in 16 days, while the health check reported the socket "active". The health check now opens an issue when the model does not answer its summary request.
- **Router mode (verified at llama.cpp `781dbc5ac`, 2026-12-21).** A request without a `model` field gets HTTP 400, so every client must name a catalog key (`health_check.py` sends `gemma4-e4b`). Instances inherit the router's command line and environment — that is how `-c`, `--jinja` and the GPU pin (`-dev` / `HIP_VISIBLE_DEVICES`) reach them; per-model values (`ngl`) come from the preset. The router itself listens on the unix socket, but each instance gets a random loopback TCP port chosen at load time. It also lists models from the llama.cpp cache (`LLAMA_CACHE`) next to the catalog ones. Measured swap: 3B→4B ~4 s, Gemma 4 E4B↔Coder-7B ~6–7 s at 32k ctx. Re-check all of this after a llama.cpp bump.
- **Fake-shell output must never imply absence.** Unknown commands return an explicit "no data" — an empty string reads as "file missing" and sent models down false paths.

## Backend choice (measured, not preference)

ROCm wins prompt-processing ~30%; token-generation is near-parity (Vulkan +4% as of llama.cpp 2026-10 — it was +20% in June, so re-measure after every bump). On this machine the service is a **Vulkan router** (2026-12-21): `gemma4-e4b` for the sysadmin agent, whose episodes are decode-heavy, plus every other downloaded model by name (coding moved to the DGX Spark, 2026-10-10). The repo defaults (`setup.sh service`, `llama-go`) are ROCm (2026-10); Vulkan still wins decode on small models (3B +21%), so the gap is size-dependent. Don't flatten this into "X is faster" — it is workload-dependent.

## Conventions

- Bash with `set -euo pipefail`; helpers/config live in `_common.sh`, sourced via `BASH_SOURCE` dir.
- Keep models and builds **out of git** (see `.gitignore`); they live under `FW16_HOME`.
- New models: add a measured row to `config/models.conf` (run `llama-bench-shootout <key>` first to set `ngl`), with the repo's commit in the URL and the file's sha256 (`sha256sum`, must equal Hugging Face's LFS oid).
- Re-verify any hardware claim (`rocminfo`, `vulkaninfo`, `--list-devices`) before changing defaults.

## Verify a change

```bash
./setup.sh doctor                 # hardware + toolchain + libdrm + build health + service state
tests/test_binary_broken.sh       # stale-binary detection (needs gcc)
tests/test_hip_idx.sh             # ROCm ordinal of the dGPU, whichever GPU rocminfo lists first
tests/test_catalog.sh             # pinned downloads (hash mismatch refused), verify, router preset
./setup.sh verify                 # downloaded models still match the catalog's sha256 (~2 min for 39 GB)
eval/test_live_allowlist.py       # eval security boundary + grader
tests/test_sysadmin_permissions.py  # opencode Sysadmin rules: read-only allowed, changes held
bin/llama-go --prompt "ping"      # end-to-end generation
systemctl --user status llama-proxy.socket llama   # socket always active, model only while in use
tests/test_health_issues.py       # health check: open-issue keys + notify cadence
```
