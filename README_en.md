# PlanaClient

English | [简体中文](README.md)

PlanaClient is a desktop AI companion system built around **two AI characters with multiple bodies each**. **Plana** lives in your iPhone's AR view: the phone streams ARKit camera frames, pose, LiDAR depth and touch events to the PC, which renders her into your real room with Godot (depth occlusion, ground snapping, believable lighting) and streams the image back to the phone — she sees the room (visual decision-making), understands speech (on-device VAD + Qwen3-ASR), keeps long-term memory and an inner world (emotions / relationship / time sense / curiosity / visual memory / reflections), speaks with GPT-SoVITS voice + realtime lip sync + a glowing halo + spatial audio, moves via NVIDIA ARDY text-to-motion, and has hair and skirt physics. **Arona** is her sister who lives inside the computer, without an AR body.

Each of them has an **independent brain** (a CONTROL + CHAT dual-model pipeline), her own long-term memory and daily token budget, and both are reachable in the PlanaDesktop chat window (two DMs + a three-way group chat). Each also has a **digital body** — a code agent running as a headless `dsh` subprocess that edits code in a git worktree and pushes branches / opens PRs under her own GitHub identity, with per-character token budgets and outbound guard rails. A **world memory** (a YOLO + Gemma entity map of your room, anchored to a printed AR marker) and **email identities** (one mailbox per character for receiving, replying and tasking) keep them alive whether or not the phone is around: desktop, email and digital tasks keep running.

## Features

- **Two characters × multiple bodies**: Plana lives in your iPhone's AR view (she sees the room and understands speech), Arona lives inside the computer; each has her own brain (CONTROL + CHAT dual models), long-term memory and GitHub/email identity, reachable via two DMs and a three-way group chat where the sisters banter in bicker mode
- **Inner world** (`inner_world.py`): emotions, relationship, time sense, curiosity, visual memory and self-reflection evolve across rounds and persist to disk, shaping how she talks and when she speaks up
- **World memory** (`world_memory.py`): YOLO detection + Gemma semantics record room entities (what/where/whether they moved) into a map anchored to a printed AR marker's room coordinates
- **Digital body** (`digital/`): a dsh code agent edits code in a dedicated git worktree and pushes branches / opens PRs under her own GitHub identity, with daily token budgets, outbound guard rails and self-initiated tasks
- **AR rendering**: depth occlusion, stable grounding, believable lighting, background defocus and a glowing halo; toon shading + rim light; spring-bone hair and cloth physics on a C++ kernel
- **Motion**: NVIDIA ARDY generates motion from text in realtime (20 FPS retargeting onto the Rigify skeleton with leg IK) plus an offline-baked motion library, with idle choreography
- **Voice**: GPT-SoVITS voice + RMS lip sync + phone-side HRTF spatial audio; on-device VAD segmentation + Qwen3-ASR transcription
- **Interaction**: drag to move the model, head pat, poke, pinch-grab cloth; she talks to you proactively when idle and books her own reminders
- **Desktop & email**: the PlanaDesktop three-session chat window (zero coupling with the server); one IMAP/SMTP mailbox per character — email them tasks and receive reports

Development details — architecture, ports, repository layout, configuration reference, WebSocket protocol and Godot build topics — live in **[DEVELOPMENT_en.md](DEVELOPMENT_en.md)**.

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
# Offline motion baking (standalone process; the first model load takes ~1 minute)
python generate_motion_offline.py
#   Interactive: it loops asking for prompt / duration (seconds); one line in = one
#   generation, "exit" quits. The npz lands in PlanaServer/motions/ and the AI can
#   trigger looped playback from it at runtime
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
- **Cloth got slow**: the ClothSolver DLL isn't built, so the GDScript fallback kicked in (the startup log says so) — build it per the "Cloth C++ kernel" section in [DEVELOPMENT_en.md](DEVELOPMENT_en.md).

## Roadmap

- Memory retrieval/eviction strategies once the memory grows large (currently full injection — fine for a few hundred entries)
- Arona's email channel (pending the authorization code) and AR body (deferred)
- More expressions and material polish (see [PlanaServer/TODO.md](PlanaServer/TODO.md), Chinese)
