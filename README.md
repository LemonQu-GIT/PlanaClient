# PlanaClient

PlanaClient is a minimal iOS AR sensor client for a PC-rendered AR pipeline.

The iPhone app captures:

- ARKit camera frames as JPEG
- ARKit camera pose and intrinsics
- LiDAR scene depth when the device supports it
- CoreMotion device motion

It streams those packets to a PC over WebSocket. The PC can then do hand tracking, physics, LLM control, and final rendering.

## Build IPA on GitHub Actions

Push this repository to GitHub, open Actions, run **Build iOS IPA**, then download the `PlanaClient-unsigned-ipa` artifact.

The workflow intentionally builds an unsigned IPA:

```sh
xcodebuild \
  -project PlanaClient.xcodeproj \
  -scheme PlanaClient \
  -configuration Release \
  -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO \
  build
```

After downloading the IPA on Windows, use Impactor with your Apple Account to re-sign and install it. With a free Apple Account, expect the normal 7-day sideload validity limit.

## App Icon

Put your app icon images in:

```text
PlanaClient/Assets.xcassets/AppIcon.appiconset/
```

The easiest route is to generate a complete iOS AppIcon set, then replace the placeholder `Contents.json` and PNGs in that folder.

## Run the PC receiver

```sh
cd pc_receiver
python -m venv .venv
.venv\Scripts\activate
pip install -r requirements.txt
python server.py
```

For a realtime camera + depth preview window, run:

```sh
python viewer.py
```

Find your PC's local IP address, then enter this in the iPhone app:

```text
ws://YOUR_PC_LOCAL_IP:8765
```

Make sure Windows Firewall allows Python to accept private-network connections.

The viewer shows the camera image on the left and a colorized LiDAR depth map on the right. Press `Q` or `Esc` in the viewer window to quit.

## Run the Godot receiver

The Godot receiver renders the iPhone camera feed as a fullscreen background, converts LiDAR depth into a realtime point cloud, and drives the Godot `Camera3D` from the iPhone ARKit camera pose.

Run it with:

```sh
pc_receiver\engine\Godot_v4.7.2-stable_win64.exe --path pc_receiver\godot --user-data-dir pc_receiver\godot_user
```

Then connect the iPhone app to:

```text
ws://YOUR_PC_LOCAL_IP:8765
```

Only run one receiver at a time on port `8765`: `server.py`, `viewer.py`, or the Godot receiver.

## Packet Format

Each binary WebSocket frame uses:

```text
4 bytes: big-endian UInt32 metadata JSON length
N bytes: UTF-8 JSON metadata
M bytes: JPEG image
K bytes: optional depth float32 meters payload
```

The metadata includes camera intrinsics, camera transform, tracking state, byte counts, and motion data.
