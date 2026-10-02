# PlanaClient

English | [简体中文](README.md)

PlanaClient is a "phone-side AR capture + PC-side realtime rendering" desktop AI companion system: an iPhone streams ARKit camera frames, pose, LiDAR depth and touch events to a PC over WebSocket; the PC renders the anime character **Plana** into your real room with Godot (depth occlusion, ground snapping, believable lighting) and streams the rendered image back to the phone for a fullscreen preview. The character talks (GPT-SoVITS Japanese TTS + realtime lip sync), moves (NVIDIA ARDY text-to-motion), has a glowing halo plus hair/skirt physics, and her voice comes from where she stands (HRTF spatial audio on the phone). Speech recognition and LLM conversation are the next milestones (the microphone uplink is already in place).

## Features

### AR rendering
- **Passthrough compositing**: iPhone camera frames as the background; the Godot virtual camera is driven by ARKit pose and intrinsics (FOV self-calibrated from the camera intrinsics) so the model lines up with the real scene
- **Depth occlusion**: realtime LiDAR occlusion — the model is hidden behind real objects like desks and hands
- **Stable grounding**: ground height is estimated by depth back-projection so the model stands solidly on the desk (smoothing + occlusion jump protection)
- **Return preview**: the Godot render is streamed back to the phone as fullscreen JPEG; the phone can push bitrate/resolution settings that the relay and Godot apply in a closed loop

### Character performance
- **Toon (san-value) rendering**: pure unshaded + rim-light MMD look; the dominant light direction detected in the camera frame drives real shadows; the frame's average color temperature tints the model in realtime
- **Camera language**: automatic depth-of-field blur when the phone lens gets close to the model; a glowing halo above her head (composite-layer bloom)
- **Motion**: NVIDIA ARDY (core model) generates motion from text prompts, streamed autoregressively at 20 FPS and retargeted onto the Rigify skeleton; plus an offline-baked motion library (npz loop playback); the AI choreographer randomly switches between jumping / walking / dancing / idle every 18–30 seconds
- **Physics & expressions**: spring-bone hair, skirt cloth simulation, eye blinks, MMD-style expression blend shapes

### Voice
- **TTS**: GPT-SoVITS (v2pro api_v2) Japanese speech synthesis with the Plana voice, weights hot-loaded on first synthesis; the whole utterance is streamed to the phone for playback
- **Lip sync**: while streaming, each audio chunk's RMS drives the "あ" mouth blend shape in realtime (exponential smoothing)
- **Spatial audio**: the PC reports the model's world-space voice position at 10 Hz; the phone plays it through AVAudioEngine + HRTF so the sound stays pinned to the model's direction while you turn your head
- **Voice activity detection**: the phone continuously monitors mic loudness; exceeding the threshold (with a 2 s pre-roll) starts an utterance, and 2 s of silence ends it. The whole utterance is uploaded at once (16 kHz mono) and transcribed as one segment by Qwen3-ASR on the PC via the asr_api.py service (feeds the LLM conversation)

### Interaction
- Dragging on the phone screen moves the PC-side model (touch relay)
- MediaPipe hand tracking (separate process): hand collision spheres interact with the model
- Mouse drag / rotate / scale the model inside the Godot window

## Architecture

```
 iPhone App (SwiftUI)
   │  uplink: ARKit camera frames + pose/intrinsics + LiDAR depth + touch  →  /phone
   │  uplink: complete mic utterances (on-phone VAD, 16 kHz)                →  /audio
   │  downlink: Godot render preview (JPEG)                                ←  /subscribe
   │  downlink: TTS speech (48 kHz stereo, HRTF spatialized on phone)      ←  /audio
   ▼  ws://<PC LAN IP>:8765
 server.py unified relay (single port 8765, dispatch by URL path; runs ai_main.py AI loop)
   │
   ├─ /sensor   →  Godot AR renderer (godot_ar/): camera background, depth occlusion,
   │                character rendering, return-stream publishing
   ├─ /control  ←  ardy_api_server.py (:8766): ARDY text→motion, 20 FPS frames
   ├─ /control  ←→ ai_main.py: expression/lip-sync commands, motion choreography, npz playback
   ├─ HTTP      →  GPT-SoVITS api_v2 (:9880): Japanese speech synthesis (started separately)
   └─ :8767     ←  hand_tracker.py: MediaPipe hand landmarks → hand interaction
```

### Ports

| Port | Process | Purpose |
|---|---|---|
| 8765 | `server.py` | Unified WebSocket relay (`/phone` `/sensor` `/publish` `/subscribe` `/audio` `/control`) |
| 8766 | `ardy_api_server.py` | ARDY motion-generation HTTP API (`/status` `/start` `/stop` `/prompt`) |
| 8767 | `hand_tracker.py` | Hand-landmark push service (subscribed by Godot) |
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
│  ├─ ai_main.py              #   AI main loop (spawned automatically by server.py)
│  ├─ ardy_api_server.py      #   Standalone ARDY motion service (8766)
│  ├─ hand_tracker.py         #   MediaPipe hand tracking (8767)
│  ├─ generate_motion_offline.py  # Offline motion baking (prompt → npz)
│  ├─ motions/                #   Offline motion npz files (e.g. dance.npz)
│  ├─ relay/                  #   Sensor/return-stream/audio/control link implementations + TTS client
│  ├─ godot_ar/               #   Godot 4 AR rendering project (includes scene.glb model)
│  ├─ engine/                 #   Godot 4.7.2 executable (download, not committed)
│  └─ TUTORIAL.md             #   ARDY integration tutorial (generation → retarget → streaming)
└─ .github/workflows/         # iOS IPA build workflow
```

## Getting started

### 0. Requirements

- PC: Windows 10/11 with an NVIDIA GPU (the full stack runs on an RTX 3060 12 GB; ARDY and GPT-SoVITS need CUDA)
- Python 3.10+ (a dedicated conda env is recommended)
- iPhone: a LiDAR-equipped model is recommended (occlusion and grounding depend on depth)
- External components:
  - [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS) (v2pro, api_v2 mode)
  - A local install of NVIDIA's ARDY repository (default path `E:\ardy`, including the local LLM2Vec text encoder and weight preparation — see [PlanaServer/TUTORIAL.md](PlanaServer/TUTORIAL.md), Chinese)
  - MediaPipe: `pip install mediapipe`, and place the [`hand_landmarker.task`](https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task) model file into `PlanaServer/`

### 1. Install PC dependencies

```powershell
cd PlanaServer
pip install -r requirements.txt
pip install mediapipe      # for hand tracking (not in requirements.txt)
```

### 2. Start the PC side (recommended order)

**① GPT-SoVITS (needed for speech; start it before server.py)**

```bat
cd E:\GPT-SoVITS_v2pro_250612
runtime\python.exe api_v2.py -a 127.0.0.1 -p 9880 -c GPT_SoVITS/configs/tts_infer.yaml
```

The Plana GPT/SoVITS weights don't need to be loaded manually: on first synthesis `relay/tts_client.py` hot-loads them via `/set_gpt_weights` and `/set_sovits_weights` (relative weight paths resolve against the api_v2 working directory; the reference audio is configured in the table below).

**② Unified relay server (main entry point, includes the AI loop)**

```powershell
cd PlanaServer
python server.py
```

**③ Hand tracking (optional)**

```powershell
python hand_tracker.py
```

**④ ARDY motion generation (optional; needed for character motion)**

```powershell
python ardy_api_server.py
```

First start loads the local LLM2Vec text encoder (CPU, ~1 minute) plus the core model (GPU). Once ready it pushes a 20 FPS motion stream over `/control`; generation pauses automatically to save GPU when Godot is offline. Switch motions via the HTTP API: `POST /prompt {"prompt": "..."}`.

**⑤ Godot renderer (run from the repository root)**

```powershell
python run_godot.py
# or directly:
PlanaServer\engine\Godot_v4.7.2-stable_win64.exe --path PlanaServer\godot_ar
```

Place the portable Godot 4.7.2 executable in `PlanaServer/engine/` (not committed — download it from godotengine.org).

**⑥ Offline motion baking (optional)**

```powershell
# Edit PROMPT / DURATION_SEC / OUTPUT_PATH at the top of generate_motion_offline.py
python generate_motion_offline.py
```

Put the resulting npz into `PlanaServer/motions/`; at runtime `ai_main.play_motion_npz(path)` makes Godot loop it (live generation pauses while dancing).

### 3. iPhone installation & connection

- **Option A (development)**: open `PlanaClient.xcodeproj` in Xcode, sign with your team, and run on a real device.
- **Option B (no Mac needed)**: push the repo to GitHub, run the **Build iOS IPA** workflow, download the `PlanaClient-unsigned-ipa` artifact, and re-sign it with your Apple ID using Impactor/AltStore (free accounts carry the usual 7-day sideload limit).

With the phone on the same LAN as the PC, enter this in the app:

```text
ws://<PC LAN IP>:8765
```

Make sure Windows Firewall allows Python inbound on private networks.

## Configuration reference

### Environment variables

**server.py (relay)**

| Variable | Default | Description |
|---|---|---|
| `PLANA_WS_HOST` | `0.0.0.0` | Listen address |
| `PLANA_WS_PORT` | `8765` | Listen port |

**hand_tracker.py (hand tracking)**

| Variable | Default | Description |
|---|---|---|
| `PLANA_WS_URL` | `ws://127.0.0.1:8765/sensor` | Relay sensor-frame subscription URL |
| `PLANA_HAND_HOST` | `127.0.0.1` | Hand-landmark push listen address |
| `PLANA_HAND_PORT` | `8767` | Hand-landmark push port |

**ardy_api_server.py (motion generation)**

| Variable | Default | Description |
|---|---|---|
| `PLANA_ARDY_HOME` | `E:\ardy` | Path to the ARDY repository |
| `PLANA_ARDY_API_HOST` | `127.0.0.1` | HTTP API listen address |
| `PLANA_ARDY_API_PORT` | `8766` | HTTP API port |
| `PLANA_ARDY_RELAY_URL` | `ws://127.0.0.1:8765/control` | Relay control-bus URL |
| `PLANA_MOTION_IDLE_PROMPT` | (English idle description) | Idle motion prompt |
| `PLANA_MOTION_TALK_PROMPT` | (English talking description) | Motion prompt while speaking |

**relay/tts_client.py (speech synthesis)**

| Variable | Default | Description |
|---|---|---|
| `PLANA_TTS_API` | `http://127.0.0.1:9880` | GPT-SoVITS api_v2 base URL |
| `PLANA_TTS_REF_AUDIO` | `F:\planatts\参考音频\NP0035_Work_Talk_5.ogg.wav` | Reference audio (absolute path) |
| `PLANA_TTS_REF_TEXT` | (Japanese reference text) | Reference audio transcript |
| `PLANA_TTS_LANG` | `ja` | Synthesis text language |
| `PLANA_TTS_GPT_MODEL` | `GPT_weights_v2/Plana-e15.ckpt` | GPT weights (relative to the api_v2 working directory) |
| `PLANA_TTS_SOVITS_MODEL` | `SoVITS_weights_v2/Plana_e16_s208.pth` | SoVITS weights (same) |
| `PLANA_TTS_TIMEOUT` | `120` | Synthesis request timeout (seconds) |
| `PLANA_BGM_SR` | `48000` | Streaming sample rate (must match the phone side) |

### In-code constants

- Top of `PlanaServer/ai_main.py`: `SPEAK_LOOP_ENABLED` (greeting-loop switch, **False by default = diagnostic mode with motion choreography only**; set True to speak a random Japanese greeting every 15 s), `SPEAK_INTERVAL_SEC`, lip-sync parameters (`LIP_SHAPE`/`LIP_GAIN` etc.), the `MOTION_REPERTOIRE` motion pool
- Top of `PlanaServer/godot_ar/receiver.gd`: ambient-light auto tinting, ground-snapping smoothing, hand-overlay and other switches
- Top of `PlanaServer/relay/tts_client.py`: all TTS settings (each overridable via the environment variables above)

## WebSocket protocol

Single port 8765; roles are distinguished by URL path:

| Path | Role | Direction |
|---|---|---|
| `/phone` | iPhone publishes sensor frames | phone → relay |
| `/sensor` | Godot / hand_tracker subscribe to sensor frames | relay → subscribers |
| `/publish` | Godot publishes the rendered return stream | Godot → relay |
| `/subscribe` | iPhone subscribes to the return stream | relay → phone |
| `/audio` | Phone audio (uplink mic / downlink TTS and model_pos) | bidirectional |
| `/control` | Python command bus (expressions, lip sync, motion stream, npz playback) | bidirectional |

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
```

Godot also reports `model_pos` (the model's world-space voice position) at ~10 Hz; the relay forwards it to the phone to drive spatial audio.

## FAQ

- **Phone can't connect**: make sure the phone and PC share a LAN, the URL is `ws://<PC LAN IP>:8765`, and the firewall allows Python inbound.
- **No speech**: ① GPT-SoVITS isn't running (start it before server.py); ② weight hot-loading failed — check the `tts: gpt/sovits weights loaded` lines in the server.py log; ③ the greeting loop is off by default (`SPEAK_LOOP_ENABLED = False` in `ai_main.py`) — set it True to make her talk.
- **Character doesn't move**: `ardy_api_server.py` isn't running (first load takes ~1 minute), or Godot isn't connected to `/control` (ARDY then pauses automatically).
- **Port 8765**: only one process may listen on 8765 at a time (`server.py` is the only relay).
- **Missing model**: Godot loads the character from `godot_ar/scene.glb` (included in the repo); to swap models, re-export glTF from the Blender sources in `PlanaModel/`.

## Roadmap

- LLM conversation (microphone uplink + Qwen3-ASR — the link is already in place)
- More expressions and material polish (see [PlanaServer/TODO.md](PlanaServer/TODO.md), Chinese)
