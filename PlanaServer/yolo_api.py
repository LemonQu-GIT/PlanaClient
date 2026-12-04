"""YOLO 检测 HTTP 服务（独立进程，模仿 asr_api.py 的部署方式）。

server.py 进程**不 import ultralytics**：本服务单独加载 YOLO，订阅 relay 的
/sensor 拿到“手机原始相机 JPEG + LiDAR 深度 + ARKit 位姿 + 房间标记位姿”，
把检测框反投影成 ARKit / 房间坐标，然后通过 HTTP 给 AI 主循环提供：

  GET  /health    -> 模型/设备/是否加载
  GET  /status    -> 最新一帧检测摘要（不含图片）
  GET  /snapshot  -> 最新一帧的检测 + 带编号框的标注图（base64 JPEG）
  POST /detect    -> 对请求体 JPEG 做纯 2D 检测（调试用；无深度/3D）

启动（uv 环境）：
  uv run python yolo_api.py
默认加载 models/yolo/yolo26l.pt（一键启动器会自动下载）；找不到时才按模型名自动下载。
模型/端口/置信度等全部在 configs/config.json 的 yolo 段。

检测框 -> 3D 的约定见 relay/yolo_geo.py：
  * 归一化 UV 以手机发来的竖屏 JPEG 为准；
  * 默认取检测框中心（物体可见表面）采样深度；`yolo.point_mode`
    可改为 bottom_center（物体与桌面的接触点）；
  * 深度是平面 Z 深度，按相机内参反投影到 ARKit 世界；
  * 若房间标记可见/曾可见，再换算到“标记坐标系”（跨启动稳定）。

YOLO 负责“是什么东西 + 在哪”，Gemma 负责“它是什么样/放在哪/有什么变化”，
两边在 world_memory.py 里按检测编号合并。
"""
from __future__ import annotations

import asyncio
import base64
import json
import struct
import threading
import time
import zipfile
from contextlib import asynccontextmanager
from pathlib import Path

import cv2
import numpy as np
import uvicorn
import websockets
from fastapi import FastAPI, HTTPException, Request
from websockets.exceptions import ConnectionClosed

from relay import yolo_geo
from relay.config_util import load_config
from relay.log_util import log

try:
    from ultralytics import YOLO
except ImportError:  # 缺依赖时给出清晰提示，而不是 import 阶段的 traceback
    YOLO = None

config = load_config()
YCFG = config.get("yolo", {})
MODELS_DIR = Path(__file__).resolve().parent / "models"

_MODEL = None
_MODEL_LOCK = threading.Lock()
_LOAD_LOCK = threading.Lock()
_INFER_LOCK = threading.Lock()   # /detect 与传感器推理串行，避免抢同一张 GPU

_SNAPSHOT: dict | None = None
_SNAPSHOT_LOCK = threading.Lock()
_STATS = {
    "frames": 0,
    "processed": 0,
    "dropped": 0,
    "last_frame_ts": 0.0,
    "last_process_ts": 0.0,
    "last_infer_ms": 0.0,
    "last_error": "",
    "sensor_connected": False,
}
_STATS_LOCK = threading.Lock()

_INFLIGHT = False
_LAST_PROCESS = 0.0
_SEQ = 0
_LAST_MARKER_LOG = 0.0


# ---------------------------------------------------------------- 模型 ----

def _resolve_model(name: str) -> str:
    """按以下顺序找本地权重：models/yolo/<name>、models/<name>、<name>。

    小于 1MB 的文件视为没下完的半成品（ultralytics 下载中断会留下这种
    文件），跳过，避免 YOLO() 在坏文件上报奇怪的错。
    """
    path = Path(name)
    candidates = [
        MODELS_DIR / "yolo" / path.name,
        MODELS_DIR / path.name,
        path,
    ]
    for candidate in candidates:
        try:
            if (candidate.is_file()
                    and candidate.stat().st_size > 1_000_000
                    and zipfile.is_zipfile(candidate)):
                return str(candidate)
        except OSError:
            continue
    return name          # 交给 ultralytics 自动下载


def get_model():
    global _MODEL
    if _MODEL is None:
        with _LOAD_LOCK:
            if _MODEL is None:
                if YOLO is None:
                    raise RuntimeError(
                        "ultralytics 未安装：pip install ultralytics")
                import torch
                name = _resolve_model(str(YCFG.get("model", "yolo26l.pt")))
                device = str(YCFG.get("device") or "").strip()
                if not device:
                    device = "cuda:0" if torch.cuda.is_available() else "cpu"
                log(f"yolo_api: loading '{name}' on {device} ...", "INFO")
                model = YOLO(name)
                try:
                    model.to(device)
                except Exception:
                    pass
                _MODEL = model
                log(f"yolo_api: model ready on {device}", "INFO")
    return _MODEL


def _device() -> str:
    configured = str(YCFG.get("device") or "").strip()
    if configured:
        return configured
    try:
        import torch
        return "cuda:0" if torch.cuda.is_available() else "cpu"
    except Exception:
        return "cpu"


# ------------------------------------------------------------ 传感器帧 ----

def _parse_packet(message: bytes):
    """relay 的 sensor 包：4B metadata 长度 + metadata + image + depth。"""
    if len(message) < 4:
        return None
    meta_size = struct.unpack(">I", message[:4])[0]
    meta_end = 4 + meta_size
    if meta_end > len(message):
        return None
    try:
        meta = json.loads(message[4:meta_end])
    except (ValueError, UnicodeDecodeError):
        return None
    image_start = meta_end
    image_end = image_start + int(meta.get("imageByteCount", 0))
    depth_end = image_end + int(meta.get("depthByteCount", 0))
    if image_end > len(message) or depth_end > len(message):
        return None
    return meta, message[image_start:image_end], message[image_end:depth_end]


def _frame_due() -> bool:
    """限制真正送 GPU 的帧率（传感器可能 30fps，检测 1~3fps 足够）。"""
    max_fps = float(YCFG.get("max_fps", 2.0) or 2.0)
    if max_fps <= 0:
        return True
    return (time.monotonic() - _LAST_PROCESS) >= 1.0 / max_fps


async def _sensor_loop() -> None:
    uri = str(config.get("sensor", {}).get("url",
                                          "ws://127.0.0.1:8765/sensor"))
    global _INFLIGHT, _LAST_PROCESS
    while True:
        try:
            async with websockets.connect(
                    uri, compression=None,
                    max_size=64 * 1024 * 1024) as websocket:
                await websocket.send("yolo")   # relay 识别为 YOLO 订阅端
                with _STATS_LOCK:
                    _STATS["sensor_connected"] = True
                log("yolo_api: sensor connected", "INFO", save=False)
                async for message in websocket:
                    if not isinstance(message, bytes):
                        continue
                    with _STATS_LOCK:
                        _STATS["frames"] += 1
                        _STATS["last_frame_ts"] = time.time()
                    if _INFLIGHT or not _frame_due():
                        with _STATS_LOCK:
                            _STATS["dropped"] += 1
                        continue
                    packet = _parse_packet(message)
                    if packet is None:
                        continue
                    _INFLIGHT = True
                    _LAST_PROCESS = time.monotonic()
                    asyncio.create_task(_process_async(*packet))
            with _STATS_LOCK:
                _STATS["sensor_connected"] = False
            await asyncio.sleep(1.0)
        except (ConnectionClosed, OSError):
            with _STATS_LOCK:
                _STATS["sensor_connected"] = False
            await asyncio.sleep(2.0)
        except asyncio.CancelledError:
            raise
        except Exception as error:
            with _STATS_LOCK:
                _STATS["sensor_connected"] = False
                _STATS["last_error"] = str(error)
            log(f"yolo_api: sensor loop error: {error}", "WARNING",
                save=False)
            await asyncio.sleep(2.0)


async def _process_async(meta: dict, jpeg: bytes, depth_bytes: bytes) -> None:
    global _INFLIGHT
    try:
        await asyncio.to_thread(_process_frame, meta, jpeg, depth_bytes)
    except Exception as error:
        with _STATS_LOCK:
            _STATS["last_error"] = str(error)
        log(f"yolo_api: inference failed: {error}", "WARNING", save=False)
    finally:
        _INFLIGHT = False


# -------------------------------------------------------------- 推理 ----

def _process_frame(meta: dict, jpeg: bytes, depth_bytes: bytes) -> None:
    global _SNAPSHOT, _SEQ, _LAST_MARKER_LOG

    started = time.perf_counter()
    image = cv2.imdecode(np.frombuffer(jpeg, np.uint8), cv2.IMREAD_COLOR)
    if image is None or image.size == 0:
        return
    height, width = image.shape[:2]

    depth = None
    depth_meta = meta.get("depth") or {}
    if depth_bytes and depth_meta:
        depth = yolo_geo.decode_depth(
            depth_bytes, int(depth_meta.get("width", 0)),
            int(depth_meta.get("height", 0)),
            str(depth_meta.get("encoding", "")))

    model = get_model()
    names = model.names
    detect_kwargs = {
        "imgsz": int(YCFG.get("imgsz", 960)),
        "conf": float(YCFG.get("conf", 0.35)),
        "max_det": int(YCFG.get("max_det", 30)),
        "verbose": False,
        "device": _device(),
    }
    classes = YCFG.get("classes") or []
    if classes:
        detect_kwargs["classes"] = [int(c) for c in classes]
    with _INFER_LOCK:
        results = model.predict(image, **detect_kwargs)

    camera = meta.get("camera") or {}
    pose = camera.get("pose")
    intrinsics = yolo_geo.intrinsics_fxfycxcy(
        camera.get("intrinsics", {}).get("values", [0] * 9))
    raw_w = int(camera.get("rawWidth", 1920))
    raw_h = int(camera.get("rawHeight", 1440))
    intrinsics_ok = intrinsics[0] > 1 and intrinsics[1] > 1
    camera_rt = None
    if isinstance(pose, dict) and pose.get("quaternion"):
        camera_rt = yolo_geo.pose_rt(pose)
    elif isinstance(camera.get("transform"), dict) and \
            camera["transform"].get("values"):
        matrix = yolo_geo.matrix_from_column_major(
            camera["transform"]["values"])
        camera_rt = (matrix[:3, :3], matrix[:3, 3])

    marker = meta.get("marker") if isinstance(meta.get("marker"), dict) else None
    marker_valid = False
    room = None
    marker_out = {"id": "", "valid": False, "visible": False, "age": None}
    if marker and marker.get("transform", {}).get("values"):
        marker_out["id"] = str(marker.get("id", ""))
        marker_out["visible"] = bool(marker.get("visible", False))
        marker_out["age"] = marker.get("age")
        # 世界记忆做 room -> ARKit 反算（看向房间里的某个东西）需要完整位姿
        marker_out["transform"] = marker["transform"]
        max_age = float(YCFG.get("marker_max_age", 24 * 3600))
        age = float(marker.get("age") or 0.0)
        if max_age <= 0 or age <= max_age:
            try:
                room = yolo_geo.room_from_marker(
                    marker["transform"]["values"])
                marker_valid = True
            except (ValueError, KeyError, TypeError):
                room = None
    marker_out["valid"] = marker_valid

    detections: list[dict] = []
    boxes = results[0].boxes if results else None
    point_mode = str(YCFG.get("point_mode", "center")).strip().lower()
    if point_mode not in ("center", "bottom_center"):
        point_mode = "center"

    def _sample_depth_at(uv: tuple[float, float],
                         radius: int = 2) -> float | None:
        if depth is None:
            return None
        du, dv = yolo_geo.depth_uv_from_portrait(
            yolo_geo.clamp(uv[0] / width, 0.0, 1.0),
            yolo_geo.clamp(uv[1] / height, 0.0, 1.0))
        return yolo_geo.sample_depth(depth, du, dv, radius=radius)

    if boxes is not None:
        for index, box in enumerate(boxes):
            xyxy = box.xyxy[0].detach().cpu().numpy().tolist()
            confidence = float(box.conf[0].detach().cpu().item())
            cls_id = int(box.cls[0].detach().cpu().item())
            cls_name = str(names[cls_id] if isinstance(names, dict)
                           else names[cls_id])

            # 3D 采样点：默认框中心（物体可见表面中心），可配置为底边中心
            # （物体与桌面的接触点）。主点深度不可用时自动换另一个点。
            center_uv = yolo_geo.box_center(xyxy)
            bottom_uv = yolo_geo.box_bottom_center(xyxy)
            if point_mode == "bottom_center":
                primary_uv, secondary_uv = bottom_uv, center_uv
            else:
                primary_uv, secondary_uv = center_uv, bottom_uv
            u, v = primary_uv
            used_mode = point_mode
            depth_m = _sample_depth_at(primary_uv, radius=2)
            if depth_m is None:
                u, v = secondary_uv
                used_mode = ("bottom_center" if point_mode == "center"
                             else "center")
                depth_m = _sample_depth_at(secondary_uv, radius=3)

            point = None
            room_point = None
            if depth_m is not None and camera_rt is not None \
                    and intrinsics_ok and raw_w > 0 and raw_h > 0:
                point, _ = yolo_geo.unproject_portrait_pixel(
                    u, v, width, height, depth_m, intrinsics,
                    raw_w, raw_h, camera_rt)
                if room is not None:
                    room_point = yolo_geo.to_room(point, room)

            detections.append({
                "id": index,
                "cls": cls_name,
                "label": yolo_geo.COCO_ZH.get(cls_name, cls_name),
                "conf": round(confidence, 4),
                "box": [round(float(x), 2) for x in xyxy],
                "point": [round(u, 2), round(v, 2)],
                "point_mode": used_mode,
                "depth": None if depth_m is None else round(depth_m, 4),
                "arkit": None if point is None else
                [round(float(x), 4) for x in point],
                "room": None if room_point is None else
                [round(float(x), 4) for x in room_point],
                "valid3d": room_point is not None,
            })

    annotated = _annotate(image, detections, marker_valid)
    ok, encoded = cv2.imencode(
        ".jpg", annotated,
        [int(cv2.IMWRITE_JPEG_QUALITY),
         int(YCFG.get("jpeg_quality", 85))])
    image_b64 = base64.b64encode(encoded.tobytes()).decode() if ok else ""

    _SEQ += 1
    snapshot = {
        "seq": _SEQ,
        "ts": time.time(),
        "frame_ts": meta.get("timestamp"),
        "width": width,
        "height": height,
        "depth": None if depth is None else
        {"width": int(depth.shape[1]), "height": int(depth.shape[0])},
        "tracking": meta.get("trackingState", ""),
        "marker": marker_out,
        "detections": detections,
        "image_b64": image_b64,
    }
    with _SNAPSHOT_LOCK:
        _SNAPSHOT = snapshot
    with _STATS_LOCK:
        _STATS["processed"] += 1
        _STATS["last_process_ts"] = time.time()
        _STATS["last_infer_ms"] = (time.perf_counter() - started) * 1000.0

    now = time.time()
    if now - _LAST_MARKER_LOG > 30.0:
        _LAST_MARKER_LOG = now
        log(f"yolo_api: {len(detections)} detections, marker="
            f"{'ok' if marker_valid else 'none'}, "
            f"{_STATS['last_infer_ms']:.0f}ms", "INFO", save=False)


def _annotate(image: np.ndarray, detections: list[dict],
              marker_valid: bool) -> np.ndarray:
    """画编号框，让 Gemma 能按编号给每个物体写语义。"""
    canvas = image.copy()
    for det in detections:
        x1, y1, x2, y2 = (int(round(v)) for v in det["box"])
        color = (0, 220, 0) if det.get("valid3d") else (0, 165, 255)
        cv2.rectangle(canvas, (x1, y1), (x2, y2), color, 2)
        label = f"#{det['id']} {det['cls']} {det['conf']:.2f}"
        (tw, th), _ = cv2.getTextSize(label, cv2.FONT_HERSHEY_SIMPLEX,
                                      0.55, 2)
        ty = max(y1 - 6, th + 4)
        cv2.rectangle(canvas, (x1, ty - th - 4), (x1 + tw + 6, ty + 2),
                      color, -1)
        cv2.putText(canvas, label, (x1 + 3, ty - 2),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.55, (0, 0, 0), 2)
        px, py = int(round(det["point"][0])), int(round(det["point"][1]))
        cv2.drawMarker(canvas, (px, py), (255, 0, 255),
                       cv2.MARKER_CROSS, 12, 2)
    status = "MARKER OK" if marker_valid else "NO MARKER"
    color = (0, 220, 0) if marker_valid else (0, 0, 255)
    cv2.putText(canvas, status, (12, 28), cv2.FONT_HERSHEY_SIMPLEX,
                0.8, color, 2)
    return canvas


# ---------------------------------------------------------------- HTTP ----

@asynccontextmanager
async def lifespan(app: FastAPI):
    task = asyncio.create_task(_sensor_loop())
    try:
        yield
    finally:
        task.cancel()


app = FastAPI(title="Plana YOLO API", version="1.0.0", lifespan=lifespan)


def _public_snapshot(include_image: bool) -> dict | None:
    with _SNAPSHOT_LOCK:
        if _SNAPSHOT is None:
            return None
        snapshot = dict(_SNAPSHOT)
    if not include_image:
        snapshot.pop("image_b64", None)
    return snapshot


@app.get("/health")
async def health():
    return {
        "ok": True,
        "model": str(YCFG.get("model", "yolo26l.pt")),
        "device": _device(),
        "model_loaded": _MODEL is not None,
    }


@app.get("/status")
async def status():
    with _STATS_LOCK:
        stats = dict(_STATS)
    snapshot = _public_snapshot(False)
    return {
        "ok": True,
        "sensor_connected": stats["sensor_connected"],
        "stats": stats,
        "snapshot": snapshot,
    }


@app.get("/snapshot")
async def snapshot(request: Request):
    include_image = request.query_params.get("image", "1") not in ("0", "false")
    data = _public_snapshot(include_image)
    return {"ok": data is not None, "snapshot": data}


@app.post("/detect")
async def detect(request: Request):
    body = await request.body()
    if not body:
        raise HTTPException(status_code=400, detail="empty image")
    image = cv2.imdecode(np.frombuffer(body, np.uint8), cv2.IMREAD_COLOR)
    if image is None:
        raise HTTPException(status_code=400, detail="invalid JPEG")
    model = get_model()
    with _INFER_LOCK:
        results = await asyncio.to_thread(
            model.predict, image,
            imgsz=int(YCFG.get("imgsz", 960)),
            conf=float(YCFG.get("conf", 0.35)),
            verbose=False, device=_device())
    names = model.names
    boxes = results[0].boxes if results else None
    detections = []
    if boxes is not None:
        for index, box in enumerate(boxes):
            cls_id = int(box.cls[0].detach().cpu().item())
            cls_name = str(names[cls_id] if isinstance(names, dict)
                           else names[cls_id])
            detections.append({
                "id": index,
                "cls": cls_name,
                "label": yolo_geo.COCO_ZH.get(cls_name, cls_name),
                "conf": round(float(box.conf[0].detach().cpu().item()), 4),
                "box": [round(float(v), 2) for v in
                        box.xyxy[0].detach().cpu().numpy().tolist()],
            })
    return {"ok": True, "width": image.shape[1],
            "height": image.shape[0], "detections": detections}


if __name__ == "__main__":
    host = str(YCFG.get("api_host", "127.0.0.1"))
    port = int(YCFG.get("api_port", 8769))
    get_model()
    uvicorn.run(app, host=host, port=port, log_level="warning")
