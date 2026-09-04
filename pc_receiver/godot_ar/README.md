# PlanaClient Spatial Receiver

Godot 4 client for the existing `pc_receiver` WebSocket stream.

## Run

1. Start the Python receiver from the parent folder:

   ```powershell
   python server.py
   ```

2. Open this folder in Godot 4 and run the project.
3. Configure the iPhone app to connect to `ws://YOUR_PC_LAN_IP:8765`.

The Godot client accepts the same packet as `viewer.py`: 4-byte big-endian metadata length, JSON metadata, JPEG camera bytes, then little-endian float32 depth in meters.

## Controls

- `R`: reset the virtual camera orientation.
- `Esc`: quit.

The receiver now renders the Blender scene as an AR overlay. Export `purana-new.blend` from Blender as glTF 2.0 (`.glb`) and place the result at `godot_receiver/scene.glb`. Godot loads that scene once at startup, displays the live JPEG camera frame behind it, and updates the `Camera3D` from `camera.pose.position` and `camera.pose.quaternion` on every frame. Depth is ignored.

The Blender export and the phone pose must use the same world origin, scale, and handedness. If the scene appears mirrored, rotated, or offset, correct the export transform or the sender's pose conversion; do not re-enable depth for alignment. Without `scene.glb`, the receiver still starts and shows the camera feed with a `missing scene.glb` status.

Run it from the repository root:

```powershell
python server.py
& .\engine\Godot_v4.7.2-stable_win64.exe --path .\godot_receiver
```

Use the existing iPhone sender as the WebSocket client. The phone and PC must be on the same network, and the sender should connect to the PC's LAN address on port `8765`.

Mouse controls operate on the imported model: left-drag moves it, right-drag rotates it, and the mouse wheel scales it. Press `R` to reset the model transform and `Esc` to quit. The camera image is the full-window background; `received/latest.jpg` is used until the first live frame arrives.
