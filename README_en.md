# PlanaClient

English | [简体中文](README.md)

PlanaClient is a desktop AI companion system built around **two AI characters with multiple bodies each**. **Plana** lives in your iPhone's AR view: the phone streams ARKit camera frames, pose, LiDAR depth and touch events to the PC, which renders her into your real room with Godot (depth occlusion, ground snapping, believable lighting) and streams the image back to the phone — she sees the room (visual decision-making), understands speech (on-device VAD + Qwen3-ASR), keeps long-term memory and an inner world (emotions / relationship / time sense / curiosity / visual memory / reflections), speaks with GPT-SoVITS voice + realtime lip sync + a glowing halo + spatial audio, moves via NVIDIA ARDY text-to-motion, and has hair and skirt physics. **Arona** is her sister who lives inside the computer, without an AR body.

Each of them has an **independent brain** (a CONTROL + CHAT dual-model pipeline), her own long-term memory and daily token budget, and both are reachable in the PlanaDesktop chat window (two DMs + a three-way group chat). Each also has a **digital body** — a code agent running as a headless `dsh` subprocess that edits code in a git worktree and pushes branches / opens PRs under her own GitHub identity, with per-character token budgets and outbound guard rails. A **world memory** (a YOLO + Gemma entity map of your room, anchored to a printed AR marker) and **email identities** (one mailbox per character for receiving, replying and tasking) keep them alive whether or not the phone is around: desktop, email and digital tasks keep running.

## Features

### Two characters × multiple bodies

- **Character registry** (`characters.py` + the top-level `characters` config section): each character gets her own persona prompts, long-term memory (`memory/{character}/`), inner world, merged chat/control context (DMs and group flow into one timeline in order), expression catalog, token pool, GitHub identity and email identity; world memory (`memory/world.json`), the digital-body task queue and all ports are shared. Configs without a `characters` section fold back to "Plana only" with unchanged behavior.
- **Plana**: AR vision/speech/head-pat/poke + desktop DM + group chat + email + digital body. **Arona**: desktop DM + group chat + email + digital body (never sees the AR frame, no expressions/gaze; her visual memory read-only reuses Plana's via `visual_from: plana`).
- **Three sessions**: Plana DM / Arona DM (mutually invisible) / a three-way group chat (you + both). The group runs in **bicker mode**: one character's lines also trigger the other, so the sisters can banter — rate limiting is left to persona prompts, not mechanical caps.
- **Output routing** (`runtime/router.py`): decides which body a line leaves from — email replies go back to the email thread, desktop messages back to the desktop session, group lines into the group thread, and AR-presence lines go out as voice (TTS + lip sync + motion, Plana only); if nothing is present the line is only journaled, and urgent items reach you by email. A speech lock keeps the two brains from talking over each other in the group.
- **Presence**: `ar` / `desktop` / `away`. When neither AR nor the desktop is online the brains idle to save tokens (the digital body keeps working); with no phone around she still chats on the desktop — close the phone, they don't go offline.

### AI brain (one per character, CONTROL + CHAT dual models)

- **Two models, two jobs**: the CONTROL "brain" model decides *what to do* and outputs behavior JSON; the CHAT model decides *what to say*. Both are OpenAI-compatible endpoints; for AR-capable characters both see the frame (image-capable models required).
- **Trigger routing table**: AR triggers (`user_message` / `head_pat` / `poke`) go only to characters with an AR body; `desktop_message` only to that character; `group_message` to all group members and `group_bicker` to everyone except the speaker; `email` routes by recipient address; `digital_report` only to the task initiator; `schedule`/`idle` are per-character. Triggers are debounced (`trigger_quiet_sec`) and never interrupt an ongoing speech/transcription.
- **Visual decision-making**: every round the brain takes the latest frame from the Godot return stream — the AR composite on your phone screen — as her "eyes"; when the phone is offline or no fresh frame arrives for 30 s the model is explicitly told there is no frame and reasons from text alone instead of staring at a stale image.
- **chat (conversation)**: the chat model replies with long-term memory and the live frame in context; the reply language follows `tts.text_lang` (Chinese by default; the Japanese reference voice cross-lingually synthesizes Chinese, no translation step). One unified speaking pipeline: GPT-SoVITS synthesis streamed to the phone + RMS-driven "あ" lip sync + an overhead dialog bubble + a "talking with gestures" motion.
- **memory (long-term)**: `memory/{character}/memory.md`, one entry per line (`- [importance 1-10][type][date] content`), injected **in full** into that character's chat system prompt every round (no retrieval step, no recall misses); after each conversation the LLM extracts new entries worth keeping (with de-duplication) and appends them. Hand-editable; restart to apply. Conversation contexts persist in the same folder and survive restarts.
- **expression**: the brain can trigger 11 MMD-style expressions plus a reset-to-default (smile, surprise, anger, sadness, tears, star eyes, sunglasses, confusion, ...; the catalog lives in each character's `expression` config section — add a line and it enters the prompt); switching fades out the previous expression first, eye-closing expressions pause random blinking, and a head pat temporarily applies "笑い". Lip sync "あ" and blinking "まばたき" are self-driven.
- **lookat (eyesight)**: `gaze` (watch the user, default) / `idle` / `up` `down` `left` `right` / `hand` `Lhand` `Rhand` (stare at a raised hand; if the hand leaves the frame she looks back at the camera automatically). A separate `set_head_look` pauses/resumes "keep looking at the camera" — paused automatically during large offline motions to avoid neck-breaking.
- **schedule**: the brain can book its own reminders (absolute `YYYY-MM-DD HH:MM:SS` or relative like `1d10h`); when due they **unconditionally interrupt** the debounce window.
- **Tool calls**: `get_current_time`, `run_command` and `recall_scenes` (retrieves visual scene memories older than two days; the recent two days are already in the prompt). Defined in `configs/tools.json`, toggled per-tool via `llm.tools`; `run_command` is off by default.
- **Proactive talk**: when idle she wakes every `talk_frequency` base interval (`low`=20 s / `normal`=10 s / `high`=5 s) and decides whether to speak; idle gaps stretch automatically (up to 90 s). Both characters share a proactive cooldown (`llm.proactive_cooldown_sec`) so they don't chatter over each other.
- **Motion choreography**: while idle she randomly switches between jumping / walking / dancing / twirling / standing every 18–30 s (ARDY English prompts, smooth transitions); disable with `ardy.motion_choreography`.
- **Robustness**: a crashed brain loop restarts with exponential backoff and resets to the default face; contexts are rolling-truncated (`max_recent`); the console shows a "Chain of Brain" state machine streaming each character's VISION / CONTROL / CHAT / LEARN stages and the LLM output live; a loop watchdog flags event-loop stalls.

### Inner world (`inner_world.py`, one per character)

Instead of role-playing a state from scratch every round, the LLM maintains an internal state that **persists, evolves across rounds and is saved to disk** (`memory/{character}/`, hand-editable), injected as an "inner state" block into both system prompts and modulating idle sleep:

- **Emotions**: happiness/affection/energy/curiosity/loneliness/surprise, six dimensions [0,1] evolved by event impulses + baseline regression over time + reflection deltas (not "LLM picks a face each round")
- **Relationship**: trust/familiarity/affection/respect/dependence weighted into five stages (stranger → familiar → close → trusted → in-tune); the stage shapes how the persona prompt tells her to behave
- **Time sense**: an hourly interaction histogram learns "when the teacher usually shows up"; deviations (late arrival, late-night sessions) become one-off remarks she can say naturally
- **Curiosity board**: during idle rounds she observes the frame, accumulates questions about unfamiliar things, asks when certain enough, and the answer is written into long-term memory via the reflection loop
- **Visual memory**: periodic "what I'm seeing now" snapshots; moments above an importance threshold save the original frame into `album/` (her photo album); the last two days are injected into the prompt, older ones retrieved via the `recall_scenes` tool
- **Reflections**: after each conversation she reflects in first person on "what happened / what I learned / what to do next time"; principles sediment into behavior policies, originals append to `reflections.md`

### World memory (`world_memory.py` + `yolo_api.py`)

- **Division of labor**: `memory.md` holds "facts about the teacher", `memory/world.json` holds "an entity map of the room" — what things are, where, when last seen, whether they moved.
- **Pipeline**: `yolo_api.py` (separate process, 8769) subscribes to the sensor bus for camera JPEG + LiDAR depth + ARKit pose and back-projects YOLO boxes into 3D; Gemma writes semantics (color/material/state/what it sits on) from the annotated frame; both merge by detection id in `world_memory.py`.
- **Coordinate rule**: **room coordinates only** (anchored to an AR marker on the desk, stable across restarts) — never Godot coordinates, which shift with every session. When the marker hasn't been seen, it doesn't pretend: semantics only, no coordinates. Moving the marker = switching coordinate systems.
- **Merge rules (rather under-remember than misremember)**: same-class entities greedy-nearest-match on room coordinates; jitter is EMA-smoothed as noise; a "move" is committed only after two consecutive confirmations at the new position; disappearances are not judged (occlusion causes false positives).
- **Room marker**: print [markers/plana_room_marker_a4.pdf](PlanaServer/markers/plana_room_marker_a4.pdf) at 100% scale and tape it to the desk (see [markers/README.md](PlanaServer/markers/README.md), Chinese); everything works without it, the world memory just loses stable coordinates.

### Digital body (`digital/`, one GitHub identity per character)

- **Executor**: a DeepSeek Harness (dsh) headless subprocess (`dsh --profile headless --json`); every real tool_call/usage flows back into task steps and the activity journal. Missing/uninstalled dsh only disables this part.
- **Workspace**: code tasks run inside a dedicated git worktree (`digital.workspace_root`); the main repo is untouched. On completion the task branch is pushed automatically and a PR opened against your repository.
- **Identity**: per-character `digital.git_identity` (PlanaBlueArchive / AronaBlueArchive, each with name/email/token); every write verifies the token's login first — Plana's token can never build Arona's repo. Commit author, push credentials and `DIGITAL_GITHUB_TOKEN` are injected as one.
- **Budgets & self-restraint**: daily token budgets pooled per character (400k each by default; over-budget only observe tasks are accepted); self-initiated tasks capped per day and kept out of quiet hours (`self_initiated.quiet_hours`); outbound actions rate-limited per hour (`guard`).
- **Super mode**: temporarily allows tasks to read outside the workspace; toggled from the desktop window, auto-reverts.

### Desktop & email

- **PlanaDesktop** (`PlanaDesktop/`, separate process): a frameless pywebview (WebView2) desktop window. Telegram-style three-session chat (names lead / avatars trail, >4-min time separators), an activity journal, a connection overview (probes relay / hand / ASR / YOLO / ARDY / TTS), the digital task queue (approve / reject / cancel) and a long-term memory viewer. It is **decoupled** from PlanaServer: it reads `state/*.json` snapshots and sends commands as JSON files into `state/inbox/` (chat / approve / cancel / super mode) — neither side needs the other running.
- **Email** (`digital/channels/email.py`, one per character): IMAP polling + threaded SMTP replies (In-Reply-To threading); only allowlisted senders are accepted, and task emails additionally require `#plana-<token>` in subject or body; first start baselines on the max UID so the old inbox isn't ingested; proactive outbound is capped per hour. You can email them tasks and receive reports.

### AR rendering

- **Passthrough compositing**: iPhone camera frames as the background; the Godot virtual camera is driven by ARKit pose and intrinsics (FOV self-calibrated from the camera intrinsics) so the model lines up with the real scene
- **Depth occlusion**: realtime LiDAR occlusion — the model is hidden behind real objects like desks and hands (occlusion edges feathered by depth)
- **Stable grounding**: ground height is estimated by depth back-projection so the model stands solidly on the desk (smoothing + occlusion jump protection)
- **Background defocus**: depth-of-field blur simulated when the camera gets close to the model's surface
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
- **Pinch-grab cloth**: pinching the skirt/scarf lets you drag the cloth (3D depth distance + palm-reliability gating)
- MediaPipe hand tracking (separate process): hand collision spheres interact with the model, and serve as the target of the `hand` eyesight mode
- Godot window: left-drag to move the model, right-drag to rotate, wheel to scale; `R` resets the transform, `Esc` quits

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
│  ├─ server.py               #   Local HTTP gateway + frameless window (/api/state /api/journal
│  │                          #   /api/memory /api/command)
│  └─ index.html / app.js / styles.css / assets/
├─ PlanaModel/                # Blender source files of the character model (not committed)
├─ PlanaServer/               # PC side
│  ├─ server.py               #   Unified relay server (8765, main entry point)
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
│  ├─ mocap_recorder.py       #   Mocap recorder (subscribes /sensor, emits ardy npz)
│  ├─ generate_motion_offline.py  # Offline motion baking (prompt → npz)
│  ├─ run_godot.py / run_pose_editor.py  # Launchers: main scene / pose editor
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
│  └─ engine/                 #   Godot 4.7.2 executable (download, not committed)
└─ .github/workflows/         # iOS IPA build workflow (releases gated by release.conf)
```

## Getting started

### 0. Requirements

- PC: Windows 10/11 with an NVIDIA GPU (the full stack runs on an RTX 3060 12 GB; ARDY, GPT-SoVITS, ASR and YOLO need CUDA)
- Python 3.10+ (a dedicated conda env is recommended)
- **LLM endpoint**: any OpenAI-compatible endpoint (Ollama / vLLM / cloud APIs all work); the model must support **image input** (the brain looks at the Godot return frames); the default config points at a local Ollama
- iPhone: a LiDAR-equipped model is recommended (occlusion and grounding depend on depth)
- External components:
  - [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS) (v2pro, api_v2 mode)
  - A local install of NVIDIA's ARDY repository (default path `E:\ardy`, including the local LLM2Vec text encoder and weight preparation — see the `TUTORIAL.md` inside the ARDY repo)
  - MediaPipe: `pip install mediapipe`, and place the [`hand_landmarker.task`](https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task) model file into `PlanaServer/`
  - The Godot 4.7.2 executable (portable zip from godotengine.org) placed in `PlanaServer/engine/` (not committed)
  - DeepSeek Harness (dsh) desktop install (for the digital body; `digital.dsh_exe` / `digital.dsh_cli_js` point at it — without it the digital body self-check fails and everything else keeps running)
  - Optional: YOLO weights in `PlanaServer/models/yolo/` (ultralytics auto-downloads if missing); QQ mailbox authorization codes (for the email channel)

### 1. Install PC dependencies

```powershell
cd PlanaServer
pip install -r requirements.txt
pip install mediapipe      # for hand tracking (not in requirements.txt)
pip install pywebview      # for the PlanaDesktop window
```

The ASR/YOLO dependencies (qwen-asr, ultralytics, fastapi, etc.) are already in requirements.txt. Note: qwen-asr pins transformers to 4.57.6 — if another project needs transformers 5.x, use a separate environment.

### 2. Start the PC side (recommended order)

**① GPT-SoVITS (speech synthesis, used by the AI loop; start it before server.py)**

```bat
cd E:\GPT-SoVITS_v2pro_250612
runtime\python.exe api_v2.py -a 127.0.0.1 -p 9880 -c GPT_SoVITS/configs/tts_infer.yaml
```

The Plana GPT/SoVITS weights don't need to be loaded manually: on first synthesis `relay/tts_client.py` hot-loads them via `/set_gpt_weights` and `/set_sovits_weights` (relative weight paths resolve against the api_v2 working directory).

**② Unified relay server (main entry point, includes the AI loop)**

```powershell
cd PlanaServer
python server.py
```

The AI main loop starts automatically with server.py: it assembles the AgentRuntime (state/presence/router/digital body/email) and spawns one Brain per character. The full pipeline:

- User speech: phone mic → on-device VAD segmentation → Qwen3-ASR transcription (asr_api.py) → triggers Plana
- Desktop/group: PlanaDesktop sends a message → `state/inbox/` command file → triggers the right character (works with no phone around)
- Email: allowlisted inbound mail routes to the matching character; mail carrying `#plana-<token>` can create digital tasks
- Proactive talk: each character decides on her own when idle, sharing one cooldown
- Digital body: the brain's `digital` behavior / email tasks / self-initiated tasks → dsh works in a worktree → pushes the branch and opens a PR on completion; the report flows back and triggers the brain
- Long-term memory: `memory/{character}/memory.md` injected in full each round; edit it by hand anytime (restart to apply)
- Every knob lives in `configs/config.json` (auto-generated on first run, not committed; restart the affected process after editing)

Multi-character is defined by the top-level `characters` config section (registry in `characters.py`); without it the config folds back to Plana-only, and legacy memory files are moved into `memory/plana/` automatically on first start.

**③ asr_api (Qwen3-ASR transcription, used by voice chat)**

```powershell
python asr_api.py              # 127.0.0.1:8768
```

Weights auto-download from ModelScope into `models/` on first start. If this service is off, only speech transcription is affected.

**④ yolo_api (optional, for world memory)**

```powershell
python yolo_api.py             # 127.0.0.1:8769
```

Loads `models/yolo/yolo26l.pt` by default. With the room marker set up (next section) the world memory starts recording room entities; without this service only world memory is affected.

**⑤ Hand tracking (optional)**

```powershell
python hand_tracker.py
```

**⑥ ARDY motion generation (optional; needed for live character motion)**

```powershell
python ardy_api_server.py
```

First start loads the local LLM2Vec text encoder (CPU, ~1 minute) plus the core model (GPU). Once ready it pushes a 20 FPS motion stream over `/control`; generation pauses automatically to save GPU when Godot is offline. The AI brain can also switch motions live via its `motion` behavior.

**⑦ Godot renderer (run from the repository root)**

```powershell
python run_godot.py
# or directly:
PlanaServer\engine\Godot_v4.7.2-stable_win64.exe --path PlanaServer\godot_ar
```

**⑧ PlanaDesktop window (optional, recommended)**

```powershell
cd PlanaDesktop
python server.py
```

A frameless desktop window: three-session chat, activity journal, connection overview, digital-task approvals. It only reads `PlanaServer/state/`, so start server.py first (the window opens without it, just without data).

**⑨ Optional tools**

```powershell
# Offline motion baking: edit PROMPT / DURATION_SEC / OUTPUT_PATH at the top of
# generate_motion_offline.py, then drop the npz into PlanaServer/motions/
python generate_motion_offline.py

# Pose editor: hand-tune a pose and export an ardy-format npz (see "Advanced Godot topics")
python run_pose_editor.py

# Mocap recording: perform in front of the camera and record an ardy npz
python mocap_recorder.py
```

### 3. Room marker (optional, for stable world-memory coordinates)

Print [markers/plana_room_marker_a4.pdf](PlanaServer/markers/plana_room_marker_a4.pdf) at 100% scale on A4 (the calibration ruler should measure 100 mm) and tape it flat to the desk without moving it afterwards — its center becomes the room-coordinate origin; moving the marker switches coordinate systems. See [markers/README.md](PlanaServer/markers/README.md) (Chinese). Everything works without it; world memory just loses cross-restart stable positions.

### 4. iPhone installation & connection

- **Option A (development)**: open `PlanaClient.xcodeproj` in Xcode, sign with your team, and run on a real device.
- **Option B (no Mac needed)**: push the repo to GitHub, set `build_ipa=true` in the root `release.conf` and push (or manually trigger the **Build iOS IPA** workflow), download the artifact, and re-sign it with your Apple ID using Impactor/AltStore (free accounts carry the usual 7-day sideload limit). Releases are also gated by `release.conf` — flip it back to false after publishing.

With the phone on the same LAN as the PC, enter this in the app:

```text
ws://<PC LAN IP>:8765
```

Make sure Windows Firewall allows Python inbound on private networks.

## Configuration reference

**All settings live in `PlanaServer/configs/config.json`** (auto-generated from built-in defaults on first run; missing keys fall back to defaults; restart the affected process after editing; not committed). Commonly used keys:

**relay / sensor / hand_tracker**

| Key | Default | Description |
|---|---|---|
| `relay.host` / `relay.port` | `0.0.0.0` / `8765` | Relay listen address and port |
| `sensor.url` | `ws://127.0.0.1:8765/sensor` | Sensor bus URL (hand_tracker / yolo_api / mocap_recorder) |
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
| `email.allowlist` | `['lemonqu@outlook.com']` | Only mail from these senders is accepted |
| `email.task_token` | (empty) | Task-email passphrase: subject/body must contain `#plana-<token>` |
| `email.max_outbound_per_hour` | `6` | Proactive outbound cap per hour |

**desktop / digital (desktop bridge & digital body)**

| Key | Default | Description |
|---|---|---|
| `desktop.enabled` / `.heartbeat_sec` | `true` / `30` | Desktop state bridge and heartbeat timeout |
| `digital.enabled` | `true` | Digital-body master switch |
| `digital.dsh_exe` / `.dsh_cli_js` | (DeepSeek Harness paths) | dsh executable and CLI entry |
| `digital.repo` / `.base_branch` | repo path / `main` | Main repository and base branch (PR target) |
| `digital.workspace_root` | `C:\Users\<you>\PlanaWork` | Task worktree workspace root |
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
- **The AI doesn't speak**: ① is `llm.enabled` true; ② is at least one presence up — the phone connected to `/audio` or PlanaDesktop open (with both offline the brains idle to save tokens; the console says so); ③ is the LLM endpoint/model reachable and image-capable; ④ TTS not running — speech fails but the dialog bubble still shows (start GPT-SoVITS before server.py).
- **Desktop window has no data**: start `server.py` first — it writes the `state/` snapshots; the window is only a reader.
- **Digital body does nothing**: check the "数字身体 …" line in the server.py startup log — a missing dsh or wrong path fails the self-check; tasks over budget or inside quiet hours are rejected (see the activity journal).
- **World memory records no positions**: `yolo_api.py` isn't running (8769), or the room marker wasn't recognized (without the marker only semantics are recorded, no coordinates).
- **Speech isn't transcribed**: `asr_api.py` isn't running (port 8768), or weights are still downloading on first start; pure noise ("mm.") is filtered out automatically.
- **Bubble but no sound**: GPT-SoVITS isn't running or weight hot-loading failed — check for `tts: gpt/sovits weights loaded` in the server.py log.
- **Character doesn't move**: `ardy_api_server.py` isn't running (first load takes ~1 minute), or Godot isn't connected to `/control` (ARDY then pauses automatically).
- **Port 8765**: only one process may listen on 8765 at a time (`server.py` is the only relay).
- **Missing model**: Godot loads the character from `godot_ar/scene.glb` (included in the repo); to swap models, re-export glTF from the Blender sources in `PlanaModel/`.
- **Cloth got slow**: the ClothSolver DLL isn't built, so the GDScript fallback kicked in (the startup log says so) — build it per "Cloth C++ kernel" above.

## Roadmap

- Memory retrieval/eviction strategies once the memory grows large (currently full injection — fine for a few hundred entries)
- Arona's email channel (pending the authorization code) and AR body (deferred)
- More expressions and material polish (see [PlanaServer/TODO.md](PlanaServer/TODO.md), Chinese)
