# PlanaClient Development Docs

English | [简体中文](DEVELOPMENT.md)

Developer-facing documentation: architecture, ports, repository layout, configuration reference, WebSocket protocol and advanced Godot topics. For the project intro and quick start, see [README_en.md](README_en.md).

## Architecture

```
 iPhone App (SwiftUI)                    PlanaDesktop (pywebview window)
   │ uplink: frames + pose/intrinsics          │ reads state/*.json (state/chat/journal/tasks)
   │         + LiDAR depth + touch   → /phone  │ POST /api/command → state/inbox/ JSON files
   │ uplink: complete mic utterances → /audio  │        (chat/approve/cancel/super mode)
   │ downlink: render preview        ← /subscribe
   │ downlink: TTS speech            ← /audio (HRTF)     PlanaServer/state/ (file bridge,
   ▼                                               zero coupling between the processes)
 server.py unified relay (ws://0.0.0.0:8765)
   │  runs the AI main loop (ai_main.py)
   ▼
 AgentRuntime (runtime/) — the shared spine for all characters
   ├─ StateHub state.json / Journal / Presence / OutputRouter (speech lock)
   ├─ DigitalRuntime (digital/): serial task queue → dsh headless subprocess
   │    git worktree workspace · per-character GitHub push/PR · token budgets · self-initiated tasks
   ├─ Channels: desktop (state-based) + one EmailChannel per character (IMAP/SMTP)
   └─ Character registry (characters.py)
        ├─ Plana CharacterRuntime — memory + inner world + merged context + trigger queue
        │     └─ Brain (embodiment/): AR return frame → behavior JSON → speech/expressions/gaze/motion
        └─ Arona CharacterRuntime — same, minus the AR senses (desktop/group/email/tasks)

 Standalone service processes:
   ├─ Godot AR renderer (godot_ar/) ⇄ /sensor in, /publish out, /control commands
   ├─ ardy_api_server.py (:8766)   ARDY text→motion, 20 FPS
   ├─ hand_tracker.py (:8767)      MediaPipe hand landmarks
   ├─ asr_api.py (:8768)           Qwen3-ASR utterance transcription (HTTP)
   ├─ yolo_api.py (:8769)          YOLO detection + depth back-projection (world memory's eyes)
   └─ GPT-SoVITS api_v2 (:9880)    speech synthesis (started by you)
```

### Ports

| Port | Process | Purpose |
|---|---|---|
| 8765 | `server.py` | Unified WebSocket relay (`/phone` `/sensor` `/publish` `/subscribe` `/audio` `/control`) |
| 8766 | `ardy_api_server.py` | ARDY motion-generation HTTP API (`/status` `/start` `/stop` `/prompt`) |
| 8767 | `hand_tracker.py` | Hand-landmark push service (subscribed by Godot) |
| 8768 | `asr_api.py` | Qwen3-ASR transcription HTTP API (`POST /asr`) |
| 8769 | `yolo_api.py` | YOLO detection HTTP API (`/health` `/status` `/snapshot`) |
| 9880 | GPT-SoVITS api_v2 | Speech synthesis HTTP API (started by you) |
| random | PlanaDesktop | Loopback-only, random port on 127.0.0.1 |

## Repository layout

```
PlanaClient/
├─ PlanaClient/               # iOS App (SwiftUI)
│  ├─ AR/                     #   ARKit session, AR preview, return-stream preview
│  ├─ Network/                #   WebSocket clients, packet codec, audio talk, touch relay
│  ├─ Sensors/                #   CoreMotion device motion
│  └─ Models/                 #   Sensor frame data models
├─ PlanaClient.xcodeproj      # Xcode project (GitHub Actions builds the IPA from it)
├─ PlanaDesktop/              # Desktop chat window (separate process, pywebview + WebView2)
│  ├─ desktop.py              #   Local HTTP gateway + frameless window (/api/state /api/journal
│  │                          #   /api/memory /api/profile /api/command)
│  └─ index.html / app.js / styles.css / assets/
├─ start.bat                  # One-click launcher entry (install deps/models + run everything)
├─ PlanaModel/                # Blender source files of the character model (not committed)
├─ PlanaServer/               # PC side
│  ├─ server.py               #   Unified relay server (8765, main entry point)
│  ├─ run_launcher.py         #   Launcher entry (stdlib-only TUI; ui/tasks/runner/app in launcher/)
│  ├─ pyproject.toml          #   uv dependency groups: gpu/asr/yolo/hands/desktop/dev
│  ├─ uv.lock                 #   Locked versions (Tsinghua PyPI mirror; torch from the pytorch cu126 index)
│  ├─ ai_main.py              #   AI assembly entry (AgentRuntime + embodiment in parallel;
│  │                          #   spawned automatically by server.py)
│  ├─ runtime/                #   AgentRuntime: state/journal/presence/router/command inbox/
│  │                          #   digital-body scheduling
│  ├─ embodiment/             #   Physical body: brain (loop) + actions (speech/expressions/
│  │                          #   motion) + perceive (eyes)
│  ├─ digital/                #   Digital body: dsh subprocess, task queue, GitHub tooling,
│  │  └─ channels/            #   guard rails, self-initiated tasks; channels/ = desktop + email
│  ├─ characters.py           #   Character registry (single source of truth for multi-character)
│  ├─ inner_world.py          #   Inner world (emotions/relationship/time/curiosity/visual/reflection)
│  ├─ world_memory.py         #   World memory (room entity map, memory/world.json)
│  ├─ yolo_api.py             #   YOLO detection service (8769)
│  ├─ asr_api.py              #   Standalone Qwen3-ASR transcription service (8768)
│  ├─ ardy_api_server.py      #   Standalone ARDY motion service (8766)
│  ├─ hand_tracker.py         #   MediaPipe hand tracking (8767)
│  ├─ ai_utils.py / memory_utils.py  # LLM calls & personas / memory storage & extraction
│  ├─ generate_motion_offline.py  # Offline motion baking (prompt → npz)
│  ├─ run_godot.py            #   Main scene launcher
│  ├─ relay/                  #   Sensor/return/audio/control links + TTS/YOLO clients + token
│  │                          #   ledger + logging
│  ├─ configs/                #   config.json (auto-generated, not committed) + tools.json
│  ├─ memory/                 #   world.json + one folder per character (runtime-generated,
│  │                          #   hand-editable, not committed)
│  ├─ state/                  #   State snapshots/chat/journal/command inbox (runtime-generated,
│  │                          #   not committed; PlanaDesktop reads it)
│  ├─ markers/                #   Room marker (A4 PDF/PNG + generator script)
│  ├─ godot_ar/               #   Godot 4 AR rendering project (includes scene.glb model)
│  ├─ cloth_ext/              #   Cloth C++ GDExtension source (ClothSolver)
│  ├─ third_party/            #   ARDY / GPT-SoVITS checkouts (not committed)
│  └─ engine/                 #   Godot 4.7.2 executable (launcher downloads it; not committed)
└─ .github/workflows/         # iOS IPA build workflow (releases gated by release.conf)
```

## Environment & dependencies (uv)

Python dependencies are fully managed by uv: `PlanaServer/pyproject.toml` declares the groups, `uv.lock` pins versions. The default index is the Tsinghua PyPI mirror; torch/torchvision come from NVIDIA's `cu126` index (PyPI only ships the CPU build).

| Group | Contents | Used by |
|---|---|---|
| (base) | websockets / numpy / opencv / rich / openai / av / soxr | `server.py`, desktop bridge |
| `gpu` | torch + torchvision (CUDA 12.6) | GPU inference for ARDY / ASR / YOLO |

The CUDA wheels come from NVIDIA's official `cu126` index; direct downloads are slow from mainland China (~250 KB/s measured), so the launcher's GPU install item first prefetches the lockfile-pinned wheels from the **Aliyun mirror** (`mirrors.aliyun.com/pytorch-wheels/cu126`, 15 MB/s), installs them with `uv pip install --no-deps`, then reads torch's runtime dependencies from the lockfile and installs only the missing ones (Tsinghua mirror). The asr/yolo groups pull torch transitively, so their `uv sync` always passes `--no-install-package torch --no-install-package torchvision` — torch is owned by the prefetch path above (PyPI's CPU build is used when no NVIDIA GPU is present).
| `asr` | qwen-asr (pins transformers 4.57.6), modelscope, noisereduce, fastapi | `asr_api.py` |
| `yolo` | ultralytics, fastapi | `yolo_api.py` |
| `hands` | mediapipe | `hand_tracker.py` |
| `desktop` | pywebview (Windows only) | `PlanaDesktop/desktop.py` |
| `dev` | scons (GDExtension builds only, not installed by default) | `cloth_ext` / `jpeg_ext` |

The one-click launcher (root `start.bat` → `PlanaServer/run_launcher.py`) is a stdlib-only TUI: its install view covers the groups above plus the Godot engine, model weights and the extension DLLs; its run view starts processes in dependency order and shows per-process logs. Caches and the uv-managed interpreter live in `PlanaServer/state/cache/uv{,-python}` (overridable via `UV_CACHE_DIR` / `UV_PYTHON_INSTALL_DIR`). Relative paths in config (`ardy.home`, `tts.home`, `digital.repo`, …) resolve against `PlanaServer/` (`relay/config_util.py: resolve_config_path`), so the defaults can be repo-relative.

## Configuration reference

**All settings live in `PlanaServer/configs/config.json`** (auto-generated from built-in defaults on first run; missing keys fall back to defaults; restart the affected process after editing; not committed). Commonly used keys:

**relay / sensor / hand_tracker**

| Key | Default | Description |
|---|---|---|
| `relay.host` / `relay.port` | `0.0.0.0` / `8765` | Relay listen address and port |
| `sensor.url` | `ws://127.0.0.1:8765/sensor` | Sensor bus URL (hand_tracker / yolo_api) |
| `hand_tracker.host` / `.port` | `127.0.0.1` / `8767` | Hand-landmark push listen address |

**audio (ASR & audio links)**

| Key | Default | Description |
|---|---|---|
| `audio.sample_rate` | `16000` | Phone mic uplink sample rate |
| `audio.asr_api_url` | `http://127.0.0.1:8768` | asr_api service URL |
| `audio.asr_model` | `Qwen/Qwen3-ASR-0.6B` | ModelScope model id or local weights dir |
| `audio.asr_language` | `zh` | Transcription language (zh/en/ja/auto) |
| `audio.asr_context` | (empty) | Hot-word / context bias (e.g. "Plana" for proper nouns) |
| `audio.asr_denoise` / `.asr_denoise_strength` | `true` / `0.8` | Spectral-subtraction denoising before transcription |
| `audio.bgm_sample_rate` | `48000` | Downlink streaming sample rate (must match the phone) |

**tts (GPT-SoVITS)**

| Key | Default | Description |
|---|---|---|
| `tts.api` | `http://127.0.0.1:9880` | GPT-SoVITS api_v2 base URL |
| `tts.home` | `third_party/GPT-SoVITS` | GPT-SoVITS checkout (relative to PlanaServer; the launcher starts api_v2 from here) |
| `tts.ref_audio` / `tts.ref_text` | (empty) | Reference audio and transcript (defines the voice; empty = not configured, synthesis fails with a clear message) |
| `tts.ref_lang` | `ja` | Reference audio language |
| `tts.text_lang` | `zh` | Synthesis language — **also sets the chat model's reply language** |
| `tts.gpt_model` / `tts.sovits_model` | (Plana weights) | Relative to the api_v2 working dir; hot-loaded on first synthesis |
| `tts.timeout` | `120` | Synthesis request timeout (seconds) |

**ardy (motion generation service)**

| Key | Default | Description |
|---|---|---|
| `ardy.home` | `third_party/ardy` | Path to the ARDY repository (relative to PlanaServer; absolute paths work too) |
| `ardy.api_host` / `.api_port` | `127.0.0.1` / `8766` | HTTP API listen address |
| `ardy.idle_prompt` / `ardy.talk_prompt` | (English descriptions) | Motion prompts for idle and talking (English works best for LLM2Vec) |
| `ardy.motion_choreography` | `true` | Whether idle random motion choreography runs |

**llm (AI brain)**

| Key | Default | Description |
|---|---|---|
| `llm.enabled` | `true` | `false` parks the brains (the digital body keeps working) |
| `llm.endpoint` / `llm.api_key` | `http://localhost:11434/v1` / `ollama` | OpenAI-compatible endpoint |
| `llm.model` | `gemma4:31b-cloud` | Model name — **must support image input** |
| `llm.reasoning_effort` | `none` | Reasoning effort (empty = parameter not sent) |
| `llm.talk_frequency` | `normal` | Proactive-talk rate: `low`=20 s / `normal`=10 s / `high`=5 s base interval |
| `llm.proactive_cooldown_sec` | `45` | Shared proactive cooldown (anyone speaking resets everyone's timer) |
| `llm.trigger_quiet_sec` | `2.0` | Trigger debounce: quiet time after the last trigger before the AI fires |
| `llm.memory_dir` | `./memory` | Memory root (one subfolder per character) |
| `llm.max_recent` | `15` | Recent messages kept by brain/chat models (rolling truncation) |
| `llm.tools` | `get_current_time: true` | Tool toggles (defs in `configs/tools.json`; `run_command` off by default; `recall_scenes` retrieves visual scene memories) |

**yolo / world (world memory)**

| Key | Default | Description |
|---|---|---|
| `yolo.enabled` | `true` | World-memory pipeline switch (yolo_api.py still needs to run) |
| `yolo.model` / `.conf` / `.imgsz` | `yolo26l.pt` / `0.35` / `960` | Model, confidence threshold, input size |
| `yolo.point_mode` | `center` | 3D sample point: `center` object surface / `bottom_center` ground contact |
| `yolo.max_fps` | `2.0` | Max detection FPS sent to the GPU |
| `world.scan_sec` / `.semantic_scan` | `60` / `true` | Scan interval and Gemma semantic-scan toggle |
| `world.match_radius` / `.move_threshold` | `0.55` / `0.3` | Entity match radius and "moved" threshold (meters) |
| `world.ignore_classes` | `['person']` | Detection classes excluded from world memory |

**inner_world (per-character overridable)**

| Key | Default | Description |
|---|---|---|
| `inner_world.enabled` | `true` | Inner-world master switch |
| `inner_world.visual_snapshot_sec` | `600` | Visual scene-memory snapshot interval |
| `inner_world.curiosity_scan_sec` | `480` | Curiosity observation interval |
| `inner_world.album_importance` | `7` | Importance at which the original frame is saved to the album |
| `inner_world.scene_retention_days` | `14` | Scene memory retention (days) |

**email (email channel)**

| Key | Default | Description |
|---|---|---|
| `email.enabled` | `true` | Master switch (auto-disabled without credentials) |
| `email.plana_email` / `.plana_password` | (empty) | Plana's mailbox + IMAP/SMTP auth code (one `*_email`/`*_password` pair per character) |
| `email.imap_host` / `.smtp_host` | `imap.qq.com` / `smtp.qq.com` | Servers |
| `email.poll_sec` | `30` | Inbound polling interval |
| `email.allowlist` | `[]` | Only mail from these senders is accepted (empty = reject all, and characters have nowhere to send) |
| `email.task_token` | (empty) | Task-email passphrase: subject/body must contain `#plana-<token>` |
| `email.max_outbound_per_hour` | `6` | Proactive outbound cap per hour |

**desktop / digital (desktop bridge & digital body)**

| Key | Default | Description |
|---|---|---|
| `desktop.enabled` / `.heartbeat_sec` | `true` / `30` | Desktop state bridge and heartbeat timeout |
| `digital.enabled` | `true` | Digital-body master switch |
| `digital.dsh_exe` / `.dsh_cli_js` | (empty = auto-detect) | dsh executable and CLI entry (dsh on PATH, `DSH_HOME`, or the default DeepSeek Harness install locations) |
| `digital.repo` / `.base_branch` | `..` / `main` | Main repository (relative to PlanaServer) and base branch (PR target) |
| `digital.workspace_root` | `~/PlanaWork` | Task worktree workspace root |
| `digital.max_concurrent` / `.task_timeout_sec` | `1` / `900` | Task serialization and per-task timeout |
| `digital.daily_token_budget` | `{"Plana": 400000, "Arona": 400000}` | Per-character daily token budget (over budget = observe-only) |
| `digital.self_initiated` | `enabled/daily_tasks/quiet_hours` | Self-initiated tasks: toggle, daily cap, quiet hours |
| `digital.guard.max_outbound_per_hour` | `6` | Outbound guard rail |
| `digital.git_identity` | one group per character | GitHub identity (name/email/token/base_repo); every write verifies the login first |

**characters (character registry)**

One subsection per character (e.g. `characters.plana`): `display_name`, `avatar`, `voice` (TTS or not), `memory_dir`, `persona.control` / `persona.chat` (persona prompts), `expression` (catalog — add a line and it enters the prompt), `perceives` (`ar` / `desktop` / `group` capability flags), `inner_world` (curiosity/reflect/observe toggles; `visual_from` reuses another character's visual memory read-only), `git_agent` / `email_key` / `daily_token_budget` (identity & budget). Without this section the config folds back to Plana-only.

A few constants still live at the top of code files: `embodiment/actions.py` (lip-sync `LIP_SHAPE`/`LIP_GAIN`, the `MOTION_REPERTOIRE` motion pool, dialog hold time `DIALOG_HOLD_SEC`) and `godot_ar/receiver.gd` (ambient-light auto tint, ground-snapping smoothing and other render switches).

## WebSocket protocol

Single port 8765; roles are distinguished by URL path:

| Path | Role | Direction |
|---|---|---|
| `/phone` | iPhone publishes sensor frames | phone → relay |
| `/sensor` | Godot / hand_tracker / yolo_api subscribe to sensor frames | relay → subscribers |
| `/publish` | Godot publishes the rendered return stream | Godot → relay |
| `/subscribe` | iPhone subscribes to the return stream | relay → phone |
| `/audio` | Phone audio (uplink mic / downlink TTS and model_pos) | bidirectional |
| `/control` | Python command bus (behavior JSON execution, expressions, eyesight, motion stream, npz playback) | bidirectional |

**Binary sensor frame** (phone → relay):

```text
4 bytes  big-endian UInt32: metadata JSON length
N bytes  UTF-8 JSON: camera intrinsics, pose, tracking state, byte counts, motion data
M bytes  JPEG camera image
K bytes  optional depth float32 (meters)
```

The relay forwards depth to Godot compressed as float16 + zlib (legacy float32 passthrough stays compatible); each subscriber keeps only the latest frame — slow downstreams drop frames instead of blocking the phone. The phone can also send a `stream_settings` text frame to adjust the return-stream bitrate/resolution (a closed loop into Godot's `frame_publisher`).

**`/control` commands** (JSON text; all control clients forward to each other):

```json
{"type": "set_expression", "shape": "なごみ", "value": 1.0, "duration": 0.5}
{"type": "set_motion_frames", ...}    // ARDY motion window: 27 joint quaternions + root translation
{"type": "play_npz", "path": "..."}   // loop an offline motion
{"type": "set_eyesight", "mode": "hand"}   // eyesight mode (gaze/idle/up/down/left/right/hand/Lhand/Rhand)
{"type": "set_head_look", "enabled": false}  // pause/resume keep-looking-at-camera
{"type": "set_blink", "enabled": false}      // toggle random blinking (eye-closing expressions)
{"type": "show_dialog", "text": "..."}       // overhead dialog bubble
```

Godot also reports `model_pos` (the model's world-space voice position, ~10 Hz, drives phone-side spatial audio) and `head_pat`/`poke` interaction events (which trigger the AI).

## Advanced Godot topics

### Cloth C++ kernel (ClothSolver GDExtension)

The heavy cloth loop in `skirt_cloth.gd` — Verlet integration / PBD distance projection / body & hand collision / normal recomputation — runs in the C++ GDExtension `ClothSolver` (headless benchmarks: skirt 0.85 ms, full Jacket at 11.8k mass points 0.76 ms per frame, 6–21× faster than GDScript). If the extension is missing, a pure-GDScript path **auto-fallback** kicks in (identical behavior, noticeably slower; the startup log prints a "ClothSolver 未加载" line). `"use_cpp": false` forces it off.

- Source: `PlanaServer/cloth_ext/` (`SConstruct` + `src/`); artifacts: `godot_ar/bin/libplana_cloth.windows.editor.x86_64.dll` + `plana_cloth.gdextension`
- The toolchain, godot-cpp upstream and build artifacts are not committed (see root `.gitignore`)

**Building**: requires scons (`pip install scons` or `uv sync --group dev`) + MinGW-w64 GCC 16+ ([mingw-builds](https://github.com/niXman/mingw-builds-binaries/releases), pick an `x86_64-*-posix-seh-*` build). Point at the toolchain in one of three ways: unzip into `cloth_ext/mingw64/`; or set `CLOTH_MINGW_BIN` to its `bin` folder; or add it to `PATH`. The launcher's "Godot extension DLLs" install item runs the two build steps for you (default-available only when g++ is detected).

```bash
# Git Bash, inside cloth_ext/
./build.sh                          # editor target (daily development)
./build.sh target=template_release  # needed before exporting a release build
```

The build uses `cloth_ext/extension_api.json` (committed), which must match the running engine version exactly; after upgrading Godot re-export it: `Godot --headless --dump-extension-api`.

**First run on a fresh clone**: `.godot/` is not committed, so runtime mode doesn't know which GDExtensions to load — run one editor scan to generate the extension list:

```powershell
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --editor --quit --path PlanaServer/godot_ar
```

It also runs without the DLL built (auto-fallback to GDScript).

**Headless tests & benchmarks**:

```powershell
# Cloth regression (capsule collision / pinch grab / pin following / leg-clip prevention, ...)
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_test_cloth_harness.gd
# GDScript vs C++ A/B timing and position deltas (incl. full-Jacket feasibility)
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_bench_cloth_ab.gd
```
