# PlanaClient

English | [简体中文](README.md)

PlanaClient is a "phone-side AR capture + PC-side realtime rendering" desktop AI companion system: an iPhone streams ARKit camera frames, pose, LiDAR depth and touch events to a PC over WebSocket; the PC renders the anime character **Plana** into your real room with Godot (depth occlusion, ground snapping, believable lighting) and streams the rendered image back to the phone for a fullscreen preview. She is driven by a dual-model AI ("brain" + "chat") — she sees your room (visual decision-making), understands speech (on-phone VAD + Qwen3-ASR), keeps long-term memory, and proactively starts conversations; her voice is GPT-SoVITS Japanese TTS with realtime lip sync, her motions are generated from text by NVIDIA ARDY, she has a glowing halo plus hair/skirt physics, and her voice comes from where she stands (HRTF spatial audio on the phone).

## Features

### AI brain (dual-model architecture)

- **Two models, two jobs**: the CONTROL "brain" model decides *what to do* and outputs behavior JSON; the CHAT model decides *what to say*. Both are OpenAI-compatible endpoints, and both see the AR frame (image-capable models required).
- **Visual decision-making**: every round the brain takes the latest frame from the Godot return stream — the AR composite on your phone screen (real environment + the model herself) — as her "eyes", so behavior is grounded in what's actually in front of you; with no fresh frame for 30 s it falls back to text-only reasoning.
- **Trigger channels (highest priority first)**: user speech (on-phone VAD segmentation → Qwen3-ASR transcription) > head pat (hand-on-head detection) > poke (index-finger-to-face detection) > scheduled tasks > idle proactive talk. Triggers are debounced (`trigger_quiet_sec`; new triggers refresh the window) and never interrupt an ongoing speech/transcription pipeline; while no phone is connected to `/audio` the whole AI loop idles and resumes automatically.
- **chat (conversation)**: the chat model generates replies with long-term memory and the live frame in context; the reply language follows `tts.text_lang` (Chinese by default; the Japanese reference voice cross-lingually synthesizes Chinese, no translation step). One unified speaking pipeline: GPT-SoVITS synthesis streamed to the phone + RMS-driven "あ" lip sync + an overhead dialog bubble + a "talking with gestures" motion, then a random return to the choreography pool.
- **memory (long-term)**: `PlanaServer/memory/memory.md`, one entry per line (`- [importance 1-10][type][date] content`), injected **in full** into the chat system prompt every round (no retrieval step, no recall misses); after each conversation the LLM extracts new entries worth keeping (with de-duplication) and appends them. You can edit the file by hand — restart to apply. Conversation contexts also persist in the same folder (`control_context.json` / `chat_context.json`) so chats survive restarts.
- **expression**: the brain can trigger 11 MMD-style expressions (smile, surprise, anger, sadness, tears, star eyes, sunglasses, confusion, ...); switching fades out the previous expression first so nothing stacks, and eye-closing expressions pause random blinking to avoid conflicts. A head pat temporarily applies "笑い" (laugh) and restores automatically afterwards. Lip sync "あ" and blinking "まばたき" are self-driven and cost the brain nothing.
- **lookat (eyesight)**: `gaze` (watch the user, default) / `idle` (freeze the gaze) / `up` `down` `left` `right` (look in screen-space directions) / `hand` `Lhand` `Rhand` (stare at a raised hand; if the hand leaves the frame she looks back at the camera automatically and resumes staring when it returns — the mode persists). A separate `set_head_look` pauses/resumes "keep looking at the camera"; it's paused automatically during large offline motions to avoid neck-breaking.
- **schedule**: the brain can book its own reminders (absolute `YYYY-MM-DD HH:MM:SS` or relative like `1d10h`); when due they **unconditionally interrupt** the debounce window.
- **Tool calls**: `get_current_time` and `run_command` (defined in `configs/tools.json`, toggled per-tool via `llm.tools`; `run_command` is off by default).
- **Proactive talk**: when idle she wakes every `talk_frequency` base interval (`low`=20 s / `normal`=10 s / `high`=5 s), looks at the frame and decides whether to speak; idle gaps stretch automatically (up to 90 s) and any speech/head-pat/poke interrupts her.
- **Motion choreography**: while idle she randomly switches between jumping / walking / dancing / twirling / standing every 18–30 s (ARDY English prompts, smooth transitions, no restart).
- **Robustness**: a crashed AI loop restarts with exponential backoff and resets to the default face; contexts are rolling-truncated (`max_recent`); the server.py console shows a "Chain of Brain" state machine streaming VISION / CONTROL / CHAT / LEARN stages and the LLM output live.

### AR rendering

- **Passthrough compositing**: iPhone camera frames as the background; the Godot virtual camera is driven by ARKit pose and intrinsics (FOV self-calibrated from the camera intrinsics) so the model lines up with the real scene
- **Depth occlusion**: realtime LiDAR occlusion — the model is hidden behind real objects like desks and hands
- **Stable grounding**: ground height is estimated by depth back-projection so the model stands solidly on the desk (smoothing + occlusion jump protection)
- **Return preview**: the Godot render is streamed back to the phone as fullscreen JPEG; the phone can push bitrate/resolution settings that the relay and Godot apply in a closed loop (in-process keep-latest + backlog dropping keeps latency bounded)

### Character performance

- **Toon (san-value) rendering**: pure unshaded + rim-light MMD look; the dominant light direction detected in the camera frame drives real shadows; the frame's average color temperature tints the model in realtime
- **Camera language**: automatic depth-of-field blur when the phone lens gets close to the model; a glowing halo above her head (composite-layer bloom)
- **Motion**: NVIDIA ARDY (core model) generates motion from text prompts, streamed autoregressively at 20 FPS and retargeted onto the Rigify skeleton (with leg IK); plus an offline-baked motion library (npz loop playback, triggerable by the AI)
- **Cloth & physics**: spring-bone hair, skirt cloth simulation (the Verlet/PBD kernel runs in a C++ GDExtension — see [Advanced Godot topics](#advanced-godot-topics)); eye blinks, MMD-style expression blend shapes

### Voice

- **TTS**: GPT-SoVITS (v2pro api_v2) synthesis with a Japanese reference voice; the Plana weights hot-load on first synthesis; the whole utterance is streamed to the phone
- **Lip sync**: while streaming, each audio chunk's RMS drives the "あ" mouth blend shape in realtime (exponential smoothing)
- **Spatial audio**: the PC reports the model's world-space voice position at 10 Hz; the phone plays it through AVAudioEngine + HRTF so the sound stays pinned to the model's direction while you turn your head
- **Speech recognition (ASR)**: the phone segments utterances with on-device VAD (2 s pre-roll, 2 s silence = end of speech) and uploads each complete utterance (16 kHz mono); the PC's standalone `asr_api.py` service transcribes it with Qwen3-ASR (spectral-subtraction denoising first, pure-noise utterances like "mm." filtered out) and hands the text to the AI brain

### Interaction

- Dragging on the phone screen moves the PC-side model (touch relay)
- **Head pat**: touching the model's head with your hand triggers it (detected in Godot, reported to the AI over `/control`); **poke**: a straight index finger poking her face
- MediaPipe hand tracking (separate process): hand collision spheres interact with the model, and serve as the target of the `hand` eyesight mode
- Godot window: left-drag to move the model, right-drag to rotate, wheel to scale; `R` resets the transform, `Esc` quits

## Architecture

```
 iPhone App (SwiftUI)
   │  uplink: ARKit camera frames + pose/intrinsics + LiDAR depth + touch  →  /phone
   │  uplink: complete mic utterances (on-phone VAD, 16 kHz)                →  /audio
   │  downlink: Godot render preview (JPEG)                                ←  /subscribe
   │  downlink: TTS speech (48 kHz stereo, HRTF spatialized on phone)      ←  /audio
   ▼  ws://<PC LAN IP>:8765
 server.py unified relay (single port 8765, dispatch by URL path; runs ai_main.py AI brain)
   │
   ├─ /sensor   →  Godot AR renderer (godot_ar/): camera background, depth occlusion,
   │                character rendering
   ├─ /publish  ←  Godot return stream (forwarded to the phone and fed to the AI brain as eyes)
   ├─ /control  ←  ardy_api_server.py (:8766): ARDY text→motion, 20 FPS frames
   ├─ /control  ←→ ai_main.py: behavior JSON execution (expressions/eyesight/lip sync/motion/npz),
   │                head-pat & poke reports
   ├─ HTTP      →  asr_api.py (:8768): Qwen3-ASR utterance transcription
   ├─ HTTP      →  GPT-SoVITS api_v2 (:9880): speech synthesis (started separately)
   └─ :8767     ←  hand_tracker.py: MediaPipe hand landmarks → hand interaction
```

### Ports

| Port | Process | Purpose |
|---|---|---|
| 8765 | `server.py` | Unified WebSocket relay (`/phone` `/sensor` `/publish` `/subscribe` `/audio` `/control`) |
| 8766 | `ardy_api_server.py` | ARDY motion-generation HTTP API (`/status` `/start` `/stop` `/prompt`) |
| 8767 | `hand_tracker.py` | Hand-landmark push service (subscribed by Godot) |
| 8768 | `asr_api.py` | Qwen3-ASR transcription HTTP API (`POST /asr`) |
| 9880 | GPT-SoVITS api_v2 | Speech synthesis HTTP API (started by you) |

## Repository layout

```
PlanaClient/
├─ PlanaClient/               # iOS App (SwiftUI)
│  ├─ AR/                     #   ARKit session, AR preview, return-stream preview
│  ├─ Network/                #   WebSocket clients, packet codec, audio talk, touch relay
│  ├─ Sensors/                #   CoreMotion device motion
│  └─ Models/                 #   Sensor frame data models
├─ PlanaClient.xcodeproj      # Xcode project (GitHub Actions builds the IPA from it)
├─ PlanaModel/                # Blender source files of the character model
├─ PlanaServer/               # PC side
│  ├─ server.py               #   Unified relay server (8765, main entry point)
│  ├─ ai_main.py              #   AI brain main loop (spawned automatically by server.py)
│  ├─ ai_utils.py             #   LLM calls, system prompts, expression catalog
│  ├─ memory_utils.py         #   Long-term memory (memory.md) storage & extraction
│  ├─ asr_api.py              #   Standalone Qwen3-ASR transcription service (8768)
│  ├─ ardy_api_server.py      #   Standalone ARDY motion service (8766)
│  ├─ hand_tracker.py         #   MediaPipe hand tracking (8767)
│  ├─ mocap_recorder.py       #   Mocap recorder (subscribes /sensor, emits ardy npz)
│  ├─ generate_motion_offline.py  # Offline motion baking (prompt → npz)
│  ├─ run_godot.py / run_pose_editor.py  # Launchers: main scene / pose editor
│  ├─ configs/                #   config.json (all settings) + tools.json (LLM tool defs)
│  ├─ memory/                 #   memory.md long-term memory + conversation contexts
│  │                          #   (generated at runtime, hand-editable)
│  ├─ motions/                #   Offline motion npz files (e.g. dance.npz)
│  ├─ relay/                  #   Sensor/return-stream/audio/control links + TTS client + config loader
│  ├─ godot_ar/               #   Godot 4 AR rendering project (includes scene.glb model)
│  ├─ cloth_ext/              #   Cloth C++ GDExtension source (ClothSolver)
│  └─ engine/                 #   Godot 4.7.2 executable (download, not committed)
└─ .github/workflows/         # iOS IPA build workflow
```

## Getting started

### 0. Requirements

- PC: Windows 10/11 with an NVIDIA GPU (the full stack runs on an RTX 3060 12 GB; ARDY, GPT-SoVITS and ASR need CUDA)
- Python 3.10+ (a dedicated conda env is recommended)
- **LLM endpoint**: any OpenAI-compatible endpoint (Ollama / vLLM / cloud APIs all work); the model must support **image input** (the brain looks at the Godot return frames); the default config points at a local Ollama
- iPhone: a LiDAR-equipped model is recommended (occlusion and grounding depend on depth)
- External components:
  - [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS) (v2pro, api_v2 mode)
  - A local install of NVIDIA's ARDY repository (default path `E:\ardy`, including the local LLM2Vec text encoder and weight preparation — see the `TUTORIAL.md` inside the ARDY repo)
  - MediaPipe: `pip install mediapipe`, and place the [`hand_landmarker.task`](https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task) model file into `PlanaServer/`
  - The Godot 4.7.2 executable (portable zip from godotengine.org) placed in `PlanaServer/engine/` (not committed)

### 1. Install PC dependencies

```powershell
cd PlanaServer
pip install -r requirements.txt
pip install mediapipe      # for hand tracking (not in requirements.txt)
```

The ASR dependencies (qwen-asr, fastapi, etc.) are already in requirements.txt. Note: qwen-asr pins transformers to 4.57.6 — if another project needs transformers 5.x, use a separate environment.

### 2. Start the PC side (recommended order)

**① GPT-SoVITS (speech synthesis, used by the AI loop; start it before server.py)**

```bat
cd E:\GPT-SoVITS_v2pro_250612
runtime\python.exe api_v2.py -a 127.0.0.1 -p 9880 -c GPT_SoVITS/configs/tts_infer.yaml
```

The Plana GPT/SoVITS weights don't need to be loaded manually: on first synthesis `relay/tts_client.py` hot-loads them via `/set_gpt_weights` and `/set_sovits_weights` (relative weight paths resolve against the api_v2 working directory).

**② Unified relay server (main entry point, includes the AI brain loop)**

```powershell
cd PlanaServer
python server.py
```

The AI main loop starts automatically with server.py — the full conversation pipeline is live:

- User speech: phone mic → on-device VAD segmentation → Qwen3-ASR transcription (asr_api.py) → triggers the AI
- Head-pat talk: hand on the model's head → detected in Godot → reported over `/control` → triggers the AI
- Proactive talk: idle wake-ups decided from the live frame (interval from `llm.talk_frequency`)
- Long-term memory: `memory/memory.md` is injected in full each round; edit it by hand anytime (restart to apply)
- Every knob lives in `configs/config.json` (auto-generated on first run; restart the affected process after editing) — the `llm` section holds the endpoint/model/memory settings

**③ asr_api (Qwen3-ASR transcription, used by the AI loop)**

```powershell
python asr_api.py              # 127.0.0.1:8768
```

Weights auto-download from ModelScope into `models/` on first start. If this service is off, only speech transcription is affected — everything else keeps running.

**④ Hand tracking (optional)**

```powershell
python hand_tracker.py
```

**⑤ ARDY motion generation (optional; needed for live character motion)**

```powershell
python ardy_api_server.py
```

First start loads the local LLM2Vec text encoder (CPU, ~1 minute) plus the core model (GPU). Once ready it pushes a 20 FPS motion stream over `/control`; generation pauses automatically to save GPU when Godot is offline. The AI brain can also switch motions live via its `motion` behavior.

**⑥ Godot renderer (run from the repository root)**

```powershell
python run_godot.py
# or directly:
PlanaServer\engine\Godot_v4.7.2-stable_win64.exe --path PlanaServer\godot_ar
```

**⑦ Optional tools**

```powershell
# Offline motion baking: edit PROMPT / DURATION_SEC / OUTPUT_PATH at the top of
# generate_motion_offline.py, then drop the npz into PlanaServer/motions/
python generate_motion_offline.py

# Pose editor: hand-tune a pose and export an ardy-format npz (see "Advanced Godot topics")
python run_pose_editor.py
```

### 3. iPhone installation & connection

- **Option A (development)**: open `PlanaClient.xcodeproj` in Xcode, sign with your team, and run on a real device.
- **Option B (no Mac needed)**: push the repo to GitHub, run the **Build iOS IPA** workflow, download the `PlanaClient-unsigned-ipa` artifact, and re-sign it with your Apple ID using Impactor/AltStore (free accounts carry the usual 7-day sideload limit).

With the phone on the same LAN as the PC, enter this in the app:

```text
ws://<PC LAN IP>:8765
```

Make sure Windows Firewall allows Python inbound on private networks.

## Configuration reference

**All settings live in `PlanaServer/configs/config.json`** (auto-generated from built-in defaults on first run; missing keys fall back to defaults; restart the affected process after editing). Commonly used keys:

**relay / sensor / hand_tracker**

| Key | Default | Description |
|---|---|---|
| `relay.host` / `relay.port` | `0.0.0.0` / `8765` | Relay listen address and port |
| `sensor.url` | `ws://127.0.0.1:8765/sensor` | Sensor bus URL (hand_tracker / mocap_recorder) |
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
| `tts.ref_audio` / `tts.ref_text` | (Japanese reference) | Reference audio path and transcript (defines the voice) |
| `tts.ref_lang` | `ja` | Reference audio language |
| `tts.text_lang` | `zh` | Synthesis language — **also sets the chat model's reply language** |
| `tts.gpt_model` / `tts.sovits_model` | (Plana weights) | Relative to the api_v2 working dir; hot-loaded on first synthesis |
| `tts.timeout` | `120` | Synthesis request timeout (seconds) |

**ardy (motion generation service)**

| Key | Default | Description |
|---|---|---|
| `ardy.home` | `E:\ardy` | Path to the ARDY repository |
| `ardy.api_host` / `.api_port` | `127.0.0.1` / `8766` | HTTP API listen address |
| `ardy.idle_prompt` / `ardy.talk_prompt` | (English descriptions) | Motion prompts for idle and talking (English works best for LLM2Vec) |
| `ardy.motion_choreography` | `true` | Whether idle random motion choreography runs |

**llm (AI brain)**

| Key | Default | Description |
|---|---|---|
| `llm.enabled` | `true` | `false` parks the whole AI (choreography keeps running) |
| `llm.endpoint` / `llm.api_key` | `http://localhost:11434/v1` / `ollama` | OpenAI-compatible endpoint |
| `llm.model` | `gemma4:31b-cloud` | Model name — **must support image input** |
| `llm.reasoning_effort` | `none` | Reasoning effort (empty = parameter not sent) |
| `llm.talk_frequency` | `normal` | Proactive-talk rate: `low`=20 s / `normal`=10 s / `high`=5 s base interval |
| `llm.trigger_quiet_sec` | `2.0` | Trigger debounce: quiet time after the last trigger before the AI fires |
| `llm.memory_dir` | `./memory` | Where long-term memory and conversation contexts live |
| `llm.max_recent` | `15` | Recent messages kept by brain/chat models (rolling truncation) |
| `llm.tools` | `get_current_time: true` | LLM tool toggles (defs in `configs/tools.json`; `run_command` off by default) |

A few constants still live at the top of code files: `ai_main.py` (lip-sync `LIP_SHAPE`/`LIP_GAIN`, the `MOTION_REPERTOIRE` motion pool, dialog hold time `DIALOG_HOLD_SEC`), `godot_ar/receiver.gd` (ambient-light auto tint, ground-snapping smoothing and other render switches), and `expression_dict` in `ai_utils.py` (the brain's expression catalog — add a line and it enters the prompt automatically).

## WebSocket protocol

Single port 8765; roles are distinguished by URL path:

| Path | Role | Direction |
|---|---|---|
| `/phone` | iPhone publishes sensor frames | phone → relay |
| `/sensor` | Godot / hand_tracker subscribe to sensor frames | relay → subscribers |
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

### Pose Editor

A standalone debug scene (the AR main flow is untouched) for hand-tuning model poses and exporting ardy-format `.npz`:

```powershell
# from the repository root
python run_pose_editor.py
```

- **Joint editing**: an XYZ rotation gizmo + rotation ring is drawn at each of the 22 mapped joints; left-click selects the nearest joint, then drag an axis directly (Blender-style grab with captured mouse for unlimited dragging); the right panel's SpinBoxes input rest-relative local Euler angles in degrees. Primary DEF bones are written directly; secondary bones (ORG-*/MCH-*/hair MCH chains) are synced via the playback formula — a no-op at rest.
- **Root translation & global rotation**: root translation (meters, ardy units) acts on the MotionAnchor; the global rotation is baked into every bone's `R_T` at export and sets `global_root_heading`.
- **Export & replay validation**: "Save npz…" writes to `PlanaServer/motions/` by default in the same format as ardy's `generate.py` (20 frames @20 fps static loop; no `posed_joints` by default — the player-side leg IK skips automatically when the key is missing and falls back to pure rotation transfer, an exact round-trip). "Replay validation" runs the current pose through the full retarget pipeline (leg IK included); "Play npz…" opens any ardy npz for side-by-side comparison.
- **Undo/redo**: Ctrl+Z / Ctrl+Y, up to 64 whole-pose snapshots; continuous SpinBox tweaks merge into one step per 0.8 s window.
- Headless tests (round-trip precision / npz format / FK consistency / secondary-bone sync):

```powershell
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_test_pose_editor.gd
```

Export formula (`ardy_motion_client.gd::export_source_rotations`): the playback formula `G_T = R_T · R_swing · G_S` is inverted to `R_T = G_T · G_S⁻¹ · R_swing⁻¹`; cskel27 joint coordinates come from `ardy_cskel27.gd` (`E:\ardy\ardy\assets\skeletons\cskel27\joints.p`).

### Cloth C++ kernel (ClothSolver GDExtension)

The heavy cloth loop in `skirt_cloth.gd` — Verlet integration / PBD distance projection / body & hand collision / normal recomputation — runs in the C++ GDExtension `ClothSolver` (headless benchmarks: skirt 0.85 ms, full Jacket at 11.8k mass points 0.76 ms per frame, 6–21× faster than GDScript). If the extension is missing, a pure-GDScript path **auto-fallback** kicks in (identical behavior, noticeably slower; the startup log prints a "ClothSolver 未加载" line). `"use_cpp": false` forces it off.

- Source: `PlanaServer/cloth_ext/` (`SConstruct` + `src/`); artifacts: `godot_ar/bin/libplana_cloth.windows.editor.x86_64.dll` + `plana_cloth.gdextension`
- The toolchain, godot-cpp upstream and build artifacts are not committed (see root `.gitignore`)

**Building**: requires scons (`pip install scons`) + MinGW-w64 GCC 16+ ([mingw-builds](https://github.com/niXman/mingw-builds-binaries/releases), pick an `x86_64-*-posix-seh-*` build). Point at the toolchain in one of three ways: unzip into `cloth_ext/mingw64/`; or set `CLOTH_MINGW_BIN` to its `bin` folder; or add it to `PATH`.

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

## FAQ

- **Phone can't connect**: make sure the phone and PC share a LAN, the URL is `ws://<PC LAN IP>:8765`, and the firewall allows Python inbound.
- **The AI doesn't speak**: ① is `llm.enabled` true; ② is the phone connected to `/audio` (the AI idles entirely without it; the console shows "waiting for phone"); ③ is the LLM endpoint/model reachable and image-capable (see the `llm` section of `configs/config.json`); ④ TTS not running — speech fails but the dialog bubble still shows (start GPT-SoVITS before server.py).
- **Speech isn't transcribed**: `asr_api.py` isn't running (port 8768), or weights are still downloading on first start; pure noise ("mm.") is filtered out automatically.
- **Bubble but no sound**: GPT-SoVITS isn't running or weight hot-loading failed — check for `tts: gpt/sovits weights loaded` in the server.py log.
- **Character doesn't move**: `ardy_api_server.py` isn't running (first load takes ~1 minute), or Godot isn't connected to `/control` (ARDY then pauses automatically).
- **Port 8765**: only one process may listen on 8765 at a time (`server.py` is the only relay).
- **Missing model**: Godot loads the character from `godot_ar/scene.glb` (included in the repo); to swap models, re-export glTF from the Blender sources in `PlanaModel/`.
- **Cloth got slow**: the ClothSolver DLL isn't built, so the GDScript fallback kicked in (the startup log says so) — build it per "Cloth C++ kernel" above.

## Roadmap

- Memory retrieval/eviction strategies once the memory grows large (currently full injection — fine for a few hundred entries)
- More expressions and material polish (see [PlanaServer/TODO.md](PlanaServer/TODO.md), Chinese)
