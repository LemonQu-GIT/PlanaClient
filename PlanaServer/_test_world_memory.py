"""world_memory + yolo_geo 的 headless 单测（conda pro 运行）。

  python _test_world_memory.py
"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import time
import zlib

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from relay import yolo_geo            # noqa: E402
from relay import sensor_relay        # noqa: E402
import world_memory as world_memory_module  # noqa: E402
from world_memory import WorldMemory  # noqa: E402


def _det(cls: str, pos, conf=0.8, index=0, label=None):
    return {
        "id": index,
        "cls": cls,
        "label": label or cls,
        "conf": conf,
        "room": [float(v) for v in pos],
    }


def test_geo() -> None:
    # 1) 深度解码：float16 + zlib，应与原值一致
    depth = np.array([[1.0, 2.0], [3.0, 4.0]], dtype=np.float16)
    raw = zlib.compress(depth.tobytes())
    decoded = yolo_geo.decode_depth(raw, 2, 2, "float16-zlib")
    assert decoded is not None and decoded.shape == (2, 2)
    assert np.allclose(decoded, depth.astype(np.float32), atol=1e-3)

    # 2) 竖屏像素 -> ARKit：正前方 2m
    pose = {"position": [0, 0, 0], "quaternion": [0, 0, 0, 1]}
    intr = (1000.0, 1000.0, 960.0, 720.0)
    point, duv = yolo_geo.unproject_portrait_pixel(
        480, 640, 960, 1280, 2.0, intr, 1920, 1440,
        yolo_geo.pose_rt(pose))
    assert np.allclose(point, [0, 0, -2], atol=1e-6)
    assert np.allclose(duv, [0.5, 0.5], atol=1e-6)

    # 3) 竖屏右侧 -> ARKit +X（验证旋转/翻轴没反）
    v_px = 0.7604 * 1280
    point, _ = yolo_geo.unproject_portrait_pixel(
        480, v_px, 960, 1280, 2.0, intr, 1920, 1440,
        yolo_geo.pose_rt(pose))
    assert np.allclose(point, [1, 0, -2], atol=1e-2)

    # 4) 竖直标记：房间轴 = 世界轴，原点在标记中心
    marker = np.eye(4)
    marker[:3, 3] = [1.0, 0.5, -2.0]
    values = marker.T.reshape(-1).tolist()   # 列主序
    room = yolo_geo.room_from_marker(values)
    assert np.allclose(room[0], np.eye(3))
    p_room = yolo_geo.to_room(np.array([1.5, 0.7, -1.5]), room)
    assert np.allclose(p_room, [0.5, 0.2, 0.5], atol=1e-6)
    assert np.allclose(yolo_geo.from_room(p_room, room),
                       [1.5, 0.7, -1.5], atol=1e-6)

    # 5) 平放标记（Z 轴朝上，Y 轴指向 -Z）：房间仍是世界轴
    flat = np.array([
        [1, 0, 0, 0],
        [0, 0, -1, 0],
        [0, 1, 0, 0],
        [0, 0, 0, 1],
    ], dtype=float)
    flat[:3, 3] = [0.0, 0.0, 0.0]
    room = yolo_geo.room_from_marker(flat.T.reshape(-1).tolist())
    assert np.allclose(yolo_geo.to_room(np.array([0.2, 0.5, -0.3]), room),
                       [0.2, 0.5, -0.3], atol=1e-6)

    # 6) 底边中心 / 框中心
    assert yolo_geo.box_bottom_center([10, 20, 30, 40]) == (20.0, 40.0)
    assert yolo_geo.box_center([10, 20, 30, 40]) == (20.0, 30.0)


def test_world_memory() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        world = WorldMemory(base_dir=tmp, room_id="test-room")
        now = time.time() - 1000          # 模拟过去的时间戳，避免与真实时钟打架

        # 第一次观测 -> 新实体
        result = world.apply_snapshot(
            "test-room", [_det("cup", [0.0, 0.7, 0.0], index=0)],
            {0: {"name": "白色水杯", "desc": "白色陶瓷杯",
                 "support": "书桌"}}, now)
        assert result["ok"] and len(result["new"]) == 1
        room = world.data["rooms"]["test-room"]
        assert len(room["entities"]) == 1
        cup = next(iter(room["entities"].values()))
        assert cup["pos"] == [0.0, 0.7, 0.0]
        assert cup["name"] == "白色水杯"
        assert cup["desc"] == "白色陶瓷杯"
        assert cup["support"] == "书桌"

        # 轻微抖动 -> EMA，不新建
        result = world.apply_snapshot(
            "test-room", [_det("cup", [0.05, 0.7, 0.0], index=0)], {}, now + 60)
        assert not result["new"]
        assert len(room["entities"]) == 1
        assert 0.0 < cup["pos"][0] < 0.05

        # 大位移一次 -> pending，位置还不提交
        result = world.apply_snapshot(
            "test-room", [_det("cup", [0.7, 0.7, 0.0], index=0)], {}, now + 120)
        assert not result["moved"]
        assert cup["pending"] is not None
        assert cup["pos"][0] < 0.1
        # 第二次同位置 -> 提交移动 + change
        result = world.apply_snapshot(
            "test-room", [_det("cup", [0.72, 0.7, 0.0], index=0)], {}, now + 180)
        assert result["moved"] == ["白色水杯"]
        assert abs(cup["pos"][0] - 0.72) < 1e-6
        assert any(c["type"] == "moved" for c in room["changes"])

        # 另一种类 -> 新实体
        result = world.apply_snapshot(
            "test-room",
            [_det("cup", [0.72, 0.7, 0.0], index=0),
             _det("bottle", [-0.3, 0.7, 0.2], index=1)],
            {1: {"desc": "蓝色水瓶", "support": "书桌"}}, now + 240)
        assert len(room["entities"]) == 2
        assert any(e["cls"] == "bottle" for e in room["entities"].values())

        # 提示词块 + 最近变化
        world.last_marker_valid = True
        text = world.describe()
        assert "白色陶瓷杯" in text and "书桌" in text
        assert "最近变化" in text
        note = world.round_note()
        assert "换了位置" in note
        assert world.round_note() == ""      # 同一批变化只报一次

        # 视线目标：按名字/类别找实体，room -> ARKit 反算
        marker = np.eye(4)
        marker[:3, 3] = [0.0, 0.0, 0.0]
        world.last_marker_transform = marker.T.reshape(-1).tolist()
        assert "白色水杯" in world.eyesight_targets()
        assert world.find_entity("水杯") is not None
        assert world.find_entity("bottle") is not None
        assert world.find_entity("不存在的东西") is None
        target = world.target_arkit("白色水杯")
        assert target is not None
        assert np.allclose(target, [0.72, 0.7, 0.0], atol=1e-4)
        # 当前帧检测优先：同类、离记忆位置最近的框
        matched = world._match_current_detection(
            world.find_entity("白色水杯"),
            {"detections": [{"cls": "cup", "room": [0.9, 0.7, 0.2],
                             "conf": 0.9}]})
        assert matched is not None
        assert np.allclose(matched["room"], [0.9, 0.7, 0.2])
        assert world.target_arkit("不存在的东西") is None
        assert world.last_target_error == "no_entity"
        target_note = world.eyesight_targets_note()
        assert "可以看向" in target_note and "白色水杯" in target_note
        assert world.eyesight_targets_note() == ""   # 列表没变不重复报

        # 服务刚重启、还没到第一次 WORLD 扫描：target_arkit 按需刷新 marker
        # 1) 优先走高帧率的 relay 直连缓存（不依赖 yolo_api）
        sensor_relay._store_marker({
            "marker": {
                "id": "test-room",
                "visible": True,
                "age": 0.1,
                "transform": {"values": marker.T.reshape(-1).tolist()},
            },
        })
        world.last_marker_transform = None
        refreshed = world.target_arkit("白色水杯")
        assert refreshed is not None
        assert np.allclose(refreshed, [0.72, 0.7, 0.0], atol=1e-4)
        sensor_relay._store_marker({})
        assert sensor_relay.get_latest_marker() is None

        # 2) relay 没有帧时退回 yolo_api snapshot
        old_snapshot = world_memory_module.yolo_client.snapshot
        try:
            world_memory_module.yolo_client.snapshot = (
                lambda include_image=True: {
                    "ts": time.time(),
                    "marker": {
                        "valid": True,
                        "id": "test-room",
                        "transform": {"values": marker.T.reshape(-1).tolist()},
                    },
                })
            world.last_marker_transform = None
            refreshed = world.target_arkit("白色水杯")
            assert refreshed is not None
            assert np.allclose(refreshed, [0.72, 0.7, 0.0], atol=1e-4)
            assert world.last_marker_transform is not None
        finally:
            world_memory_module.yolo_client.snapshot = old_snapshot

        # 落盘 + 重新加载
        world.save()
        with open(os.path.join(tmp, "world.json"), encoding="utf-8") as f:
            saved = json.load(f)
        assert "test-room" in saved["rooms"]
        reloaded = WorldMemory(base_dir=tmp)
        assert "test-room" in reloaded.data["rooms"]
        assert reloaded.room_id == "test-room"

        # 没标记时提示词带警告
        reloaded.last_marker_valid = False
        assert "还没看到房间标记" in reloaded.describe()


def main() -> None:
    test_geo()
    # 单测不访问本机正在运行的 yolo_api，强制走 world.json 记忆位置路径
    old_available = world_memory_module.yolo_client.available
    world_memory_module.yolo_client.available = lambda force=False: False
    try:
        test_world_memory()
    finally:
        world_memory_module.yolo_client.available = old_available
    print("OK: yolo_geo + world_memory tests passed")


if __name__ == "__main__":
    main()
