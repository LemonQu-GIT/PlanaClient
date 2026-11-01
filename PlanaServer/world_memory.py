"""世界记忆 / 空间化记忆（ChatGPT_TODO.md #1 + #14 的落地）。

和 memory.md 的分工
-------------------
  memory.md   关于“老师”的长期事实（喜好/经历/身份）
  world.json  关于“房间”的实体地图（东西是什么、在哪、什么时候看到、有没有换位置）

坐标规矩
--------
**只存房间坐标**（relay/yolo_geo.py 的 marker 坐标系），绝不存 Godot 坐标。
Godot 世界是 pose_tracker 每会话用第一帧重新参考的，换了启动位置就变；房间
坐标由桌上的 AR 标记（ARImageAnchor）锚定，每次启动只要看到标记就恢复。
标记没看到时 don't pretend：只写语义、不写坐标。

数据来源
--------
  yolo_api.py  检测框 + 深度 + 位姿 -> ARKit 世界坐标 -> 房间坐标
  Gemma        对带编号框的标注图写语义（颜色/材质/状态/放在什么家具上）

合并规则（宁可少记，不要记错）
  * 同类实体按房间坐标做贪心最近匹配（match_radius）；
  * 位置抖动 < 0.18m 视为噪声，EMA 平滑；
  * 0.18~move_threshold 视为缓慢漂移；
  * > move_threshold 先记为 pending，连续两次在同一新位置才提交“移动”；
  * 消失/不见了 v1 不判（遮挡、出画面都会误报）。
"""
from __future__ import annotations

import base64
import json
import os
import threading
import time
from datetime import datetime

import ai_utils
from relay import sensor_relay, yolo_client, yolo_geo
from relay.yolo_geo import distance, ema

config = ai_utils.config

_DEFAULTS = {
    "enabled": True,
    "scan_sec": 120,
    "semantic_scan": True,
    "match_radius": 0.55,
    "move_threshold": 0.30,
    "min_confidence": 0.35,
    "max_entities": 80,
    "max_changes": 80,
    "entity_retention_days": 60,
    "ignore_classes": ["person"],
}

_FILE = "world.json"
_VERSION = 1
# 大件家具不做“旁边是谁”的参照（否则“在书桌，桌子旁边”很啰嗦）
_FURNITURE = {"dining table", "bed", "chair", "couch", "bench", "tv",
              "refrigerator", "toilet", "sink"}


def _cfg(key):
    return config.get("world", {}).get(key, _DEFAULTS.get(key))


def _hm(ts: float) -> str:
    return datetime.fromtimestamp(ts).strftime("%m-%d %H:%M")


class WorldMemory:
    """房间实体表 + 观测合并 + 给 LLM 的文本摘要。"""

    def __init__(self, base_dir: str | None = None,
                 room_id: str | None = None, character=None):
        self.base = base_dir or str(
            config.get("llm", {}).get("memory_dir", "./memory"))
        # 世界记忆是共享的，但"眼睛"属于有 AR 画面的那个角色（普拉娜）；
        # character 只用于提示词里的人称，不影响数据归属。
        self.character = character
        self.display_name = str(getattr(character, "display_name", "") or "普拉娜")
        os.makedirs(self.base, exist_ok=True)
        self.path = os.path.join(self.base, _FILE)
        self._lock = threading.RLock()
        self.data = self._load()
        self.room_id = room_id
        self.last_scan_ts = 0.0
        self.last_scan_ok = False
        self.last_reason = ""
        self.last_marker_valid = False
        self.last_marker_id = ""
        self.last_marker_transform = None
        self.last_model_pose = None   # Godot 上报的模型位姿快照（on_model_pose 写）
        self.last_target_error = ""
        self._last_note_ts = 0.0
        self._last_status_note_ts = 0.0
        self._last_eyesight_targets: tuple = ()
        self._yolo_down_logged = 0.0
        with self._lock:
            if room_id:
                self._room(room_id)
            elif self.data.get("rooms"):
                # 服务重启后先沿用最近更新的房间；首次扫描会按 marker.id 切换
                self.room_id = max(
                    self.data["rooms"],
                    key=lambda key: float(
                        self.data["rooms"][key].get("updated", 0) or 0))

    # ---------------------------------------------------------- 存取 ----

    def _load(self) -> dict:
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if not isinstance(data, dict):
                raise ValueError("world.json root is not an object")
            data.setdefault("version", _VERSION)
            data.setdefault("rooms", {})
            if not isinstance(data["rooms"], dict):
                data["rooms"] = {}
            return data
        except FileNotFoundError:
            return {"version": _VERSION, "rooms": {}}
        except (OSError, ValueError) as error:
            ai_utils.log(f"world: 读取 {self.path} 失败，使用空记忆: {error}",
                         "WARNING")
            return {"version": _VERSION, "rooms": {}}

    def save(self) -> None:
        with self._lock:
            try:
                tmp = self.path + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(self.data, f, ensure_ascii=False, indent=1)
                os.replace(tmp, self.path)
            except OSError as error:
                ai_utils.log(f"world: 写入 {self.path} 失败: {error}", "ERROR")

    def _room(self, room_id: str) -> dict:
        rooms = self.data.setdefault("rooms", {})
        room = rooms.get(room_id)
        if not isinstance(room, dict):
            room = {
                "marker_id": room_id,
                "created": time.time(),
                "updated": 0.0,
                "scans": 0,
                "entities": {},
                "changes": [],
                "waypoints": {},
            }
            rooms[room_id] = room
        room.setdefault("entities", {})
        room.setdefault("changes", [])
        room.setdefault("scans", 0)
        room.setdefault("waypoints", {})
        if not isinstance(room["entities"], dict):
            room["entities"] = {}
        if not isinstance(room["changes"], list):
            room["changes"] = []
        if not isinstance(room["waypoints"], dict):
            room["waypoints"] = {}
        return room

    # ------------------------------------------------ waypoints（记住的位置）----

    def on_model_pose(self, p: list, fwd: list, user: list) -> None:
        """缓存 Godot 上报的模型位姿（ARKit 世界系，米；约 10Hz）。

        p=模型脚底（含 ardy 根位移），fwd=模型前方地面单位向量，
        user=用户头部（ARKit 相机）。waypoint 记录与 go_to 导航都吃这份快照。
        """
        try:
            self.last_model_pose = {
                "p": [float(v) for v in p[:3]],
                "fwd": [float(v) for v in fwd[:3]],
                "user": [float(v) for v in user[:3]],
                "ts": time.time(),
            }
        except (TypeError, ValueError, IndexError):
            pass

    def _pose_room(self, require_fresh: float = 3.0):
        """((R, origin), model_p_marker) —— yolo_geo 的房间变换 + marker 系下的
        模型脚底；位姿不新鲜/无 marker 返 None。"""
        pose = getattr(self, "last_model_pose", None)
        if not pose or time.time() - float(pose.get("ts", 0)) > require_fresh:
            return None
        if not self.last_marker_transform:
            self.refresh_marker()
        if not self.last_marker_transform:
            return None
        try:
            rk = yolo_geo.room_from_marker(self.last_marker_transform)
            p = yolo_geo.to_room(pose["p"], rk)
        except (ValueError, KeyError, TypeError):
            return None
        return rk, [float(v) for v in p]

    def record_waypoint(self, name: str) -> str | None:
        """把模型当前位置记成名字（marker 系存 world.json waypoints）。

        返回 None=成功；否则返回错误说明（给 LLM/日志）。
        """
        name = str(name).strip()
        if not name:
            return "没有给位置起名字"
        got = self._pose_room()
        if got is None:
            pose = getattr(self, "last_model_pose", None)
            if not pose or time.time() - float(pose.get("ts", 0)) > 3.0:
                return "现在拿不到角色的位置（串流没开？）"
            return "现在没有房间标记的位姿，定不了坐标"
        room_id = self.room_id or self.last_marker_id
        if not room_id:
            return "没有房间标记，定不了坐标"
        _, p = got
        room = self._room(room_id)
        room["waypoints"][name] = {"pos": p, "created": time.time()}
        self.save()
        return None

    def waypoint_arkit(self, name: str) -> list | None:
        """名字 -> 当前会话 ARKit 世界坐标（go_to 导航用）；没有返回 None。

        marker transform 缺失时先按需补一次（服务刚重启还没扫描过的场景，
        与 target_arkit 同款兜底）。
        """
        name = str(name).strip()
        room = self.data.get("rooms", {}).get(self.room_id) or {}
        wp = (room.get("waypoints") or {}).get(name)
        if not wp:
            return None
        if not self.last_marker_transform and not self.refresh_marker():
            return None
        try:
            rk = yolo_geo.room_from_marker(self.last_marker_transform)
            point = yolo_geo.from_room(wp["pos"], rk)
        except (ValueError, KeyError, TypeError):
            return None
        return [float(v) for v in point]

    # ------------------------------------------------------ 触发条件 ----

    def _yolo_ready(self) -> bool:
        if not bool(config.get("yolo", {}).get("enabled", True)):
            return False
        if yolo_client.available():
            return True
        now = time.time()
        if now - self._yolo_down_logged > 300:
            self._yolo_down_logged = now
            ai_utils.log("world: yolo_api 未启动，空间记忆暂停（类别/坐标不更新）",
                         "INFO", show=False)
        return False

    def scan_due(self, now: float | None = None) -> bool:
        if not _cfg("enabled"):
            return False
        now = now or time.time()
        if now - self.last_scan_ts < float(_cfg("scan_sec")):
            return False
        return self._yolo_ready()

    # ---------------------------------------------------------- 扫描 ----

    def scan(self) -> dict:
        """同步函数（ai_main 用 asyncio.to_thread）：取 YOLO 最新快照 + Gemma 语义。

        返回 {"ok": bool, "reason": str, "new": [...], "moved": [...]}。
        """
        now = time.time()
        self.last_scan_ts = now

        def retry(seconds: float) -> None:
            # 失败时不要等满 scan_sec：标记刚放好/服务刚启动时能尽快重试
            self.last_scan_ts = now - float(_cfg("scan_sec")) + seconds

        if not _cfg("enabled"):
            return {"ok": False, "reason": "disabled"}
        if not self._yolo_ready():
            self.last_scan_ok = False
            self.last_reason = "yolo_offline"
            retry(60)
            return {"ok": False, "reason": "yolo_offline"}

        semantic = bool(_cfg("semantic_scan"))
        snapshot = yolo_client.snapshot(include_image=semantic)
        if not snapshot:
            self.last_scan_ok = False
            self.last_reason = "no_snapshot"
            retry(30)
            return {"ok": False, "reason": "no_snapshot"}

        marker = snapshot.get("marker") or {}
        self.last_marker_valid = bool(marker.get("valid"))
        self.last_marker_id = str(marker.get("id") or "")
        if not self.last_marker_valid:
            self.last_marker_transform = None
            self.last_scan_ok = False
            self.last_reason = "no_marker"
            retry(15)
            return {"ok": False, "reason": "no_marker"}

        # 手机断流后 yolo_api 会留着最后一帧；太旧就别再拿来更新记忆
        try:
            frame_age = time.time() - float(snapshot.get("ts") or 0)
        except (TypeError, ValueError):
            frame_age = 999
        if frame_age > 15:
            self.last_marker_transform = None
            self.last_scan_ok = False
            self.last_reason = "stale"
            retry(30)
            return {"ok": False, "reason": "stale"}

        # 只缓存新鲜帧的 marker 位姿：room -> ARKit 的视线目标依赖它
        transform = marker.get("transform") if isinstance(
            marker.get("transform"), dict) else {}
        values = transform.get("values") if isinstance(transform, dict) else None
        self.last_marker_transform = values if isinstance(values, list) else None

        room_id = self.last_marker_id or "default"
        self.room_id = room_id
        min_conf = float(_cfg("min_confidence"))
        ignored = set(_cfg("ignore_classes") or [])
        detections = [d for d in (snapshot.get("detections") or [])
                      if isinstance(d, dict)
                      and d.get("room")
                      and str(d.get("cls") or "") not in ignored
                      and float(d.get("conf", 0) or 0) >= min_conf]
        if not detections:
            self.last_scan_ok = True
            self.last_reason = "empty"
            return {"ok": True, "reason": "empty", "new": [], "moved": []}

        semantics = self._semantic(snapshot, detections) if semantic else {}
        result = self.apply_snapshot(room_id, detections, semantics, now)
        self.last_scan_ok = True
        self.last_reason = "ok"
        self.save()
        return result

    # ------------------------------------------------------ 语义关联 ----

    def _semantic(self, snapshot: dict,
                  detections: list[dict]) -> dict[int, dict]:
        """让 Gemma 看带编号框的图，给每个编号写描述/支撑面。失败返回空。"""
        image_b64 = snapshot.get("image_b64") or ""
        if not image_b64:
            return {}
        lines = []
        for det in detections:
            lines.append(
                f"#{det.get('id')} {det.get('cls')}（{det.get('label')}）"
                f" conf={float(det.get('conf', 0)):.2f}")
        prompt = (
            f"现在是 {datetime.now().strftime('%Y-%m-%d %H:%M')}。\n"
            "图中编号框是 YOLO 检测到的真实物体（框的颜色只表示是否拿到"
            "深度，不影响判断）。请只根据画面回答，不要编造。"
            "只处理下面列表里的编号，画面里其他框（如人影）忽略。\n"
            "对每个编号给出：\n"
            "- name：这个物体的具体叫法（如 iPad、机械键盘、白色水杯），"
            "不超过 8 字；不确定就用类别名；\n"
            "- desc：一句中文描述（颜色/材质/状态/是否在使用），不超过 24 字；"
            "看不清就空字符串；\n"
            "- support：它放在什么家具或表面上（如 书桌、床、窗台、地上），"
            "看不出来就 null；\n"
            "- novel：它看起来像不像最近才出现的东西（true/false/null）。\n"
            "忽略不是物品的框（例如人影、画面边缘的误检）。\n\n"
            "检测列表：\n" + "\n".join(lines) + "\n\n"
            "输出 JSON：{\"items\":[{\"id\":0,\"name\":\"白色水杯\","
            "\"desc\":\"白色陶瓷杯，里面有水\",\"support\":\"书桌\","
            "\"novel\":false}]}"
        )
        try:
            reply = ai_utils.generate_response([
                {"role": "system",
                 "content": f"你是{self.display_name}的眼睛，负责把检测框翻译成简短的物体描述。"},
                {"role": "user", "content": [
                    {"type": "text", "text": prompt},
                    ai_utils.image_part(base64.b64decode(image_b64))]}],
                character="plana")
            parsed = ai_utils.format_response(reply or "")
        except Exception as error:
            ai_utils.log(f"world: 语义扫描失败（只保留类别/坐标）: {error}",
                         "WARNING")
            return {}
        if not isinstance(parsed, dict):
            return {}
        result: dict[int, dict] = {}
        items = parsed.get("items")
        if isinstance(items, dict):
            items = [{"id": key, **value} for key, value in items.items()
                     if isinstance(value, dict)]
        for item in items or []:
            if not isinstance(item, dict):
                continue
            try:
                index = int(item.get("id"))
            except (TypeError, ValueError):
                continue
            desc = str(item.get("desc") or "").strip()[:60]
            name = str(item.get("name") or "").strip()[:16]
            if name.lower() in ("null", "none", "无"):
                name = ""
            support = item.get("support")
            support = str(support).strip()[:24] if support else ""
            if support.lower() in ("null", "none", "无"):
                support = ""
            result[index] = {
                "name": name,
                "desc": desc,
                "support": support,
                "novel": item.get("novel"),
            }
        return result

    # ------------------------------------------------------ 观测合并 ----

    def apply_snapshot(self, room_id: str, detections: list[dict],
                       semantics: dict[int, dict] | None = None,
                       now: float | None = None) -> dict:
        """把一次扫描的检测合并进房间实体表（测试直接调这个，不需要 YOLO）。"""
        now = now or time.time()
        semantics = semantics or {}
        with self._lock:
            room = self._room(room_id)
            entities: dict = room["entities"]
            radius = float(_cfg("match_radius"))
            move_threshold = float(_cfg("move_threshold"))
            new_items: list[str] = []
            moved_items: list[str] = []

            # 1) 同类按距离贪心一对一匹配
            pairs = []
            for det in detections:
                p = det.get("room")
                if not p:
                    continue
                for entity in entities.values():
                    if entity.get("cls") != det.get("cls"):
                        continue
                    d = distance(p, entity.get("pos") or p)
                    if d <= radius:
                        pairs.append((d, id(entity), det, entity))
            pairs.sort(key=lambda item: item[0])
            used_entities: set[int] = set()
            matched: dict[int, dict] = {}
            for d, entity_key, det, entity in pairs:
                if entity_key in used_entities or id(det) in matched:
                    continue
                used_entities.add(entity_key)
                matched[id(det)] = entity

            # 2) 剩余检测：同类只剩一个实体/一个检测时，视为“搬家候选”
            for det in detections:
                if id(det) in matched:
                    continue
                candidates = [e for e in entities.values()
                              if e.get("cls") == det.get("cls")
                              and id(e) not in used_entities]
                if len(candidates) == 1:
                    unmatched_dets = [x for x in detections
                                      if id(x) not in matched
                                      and x.get("cls") == det.get("cls")]
                    if len(unmatched_dets) == 1:
                        matched[id(det)] = candidates[0]
                        used_entities.add(id(candidates[0]))

            # 3) 匹配到的更新，剩下的新建
            for det in detections:
                p = det.get("room")
                if not p:
                    continue
                entity = matched.get(id(det))
                sem = semantics.get(int(det.get("id", -1)), {})
                if entity is None:
                    entity = self._create_entity(room, det, p, sem, now)
                    new_items.append(entity.get("name") or entity["label"])
                    continue
                moved = self._update_entity(room, entity, det, p, sem, now,
                                            move_threshold)
                if moved:
                    moved_items.append(entity.get("name") or entity["label"])

            room["updated"] = now
            room["scans"] = int(room.get("scans", 0)) + 1
            self._prune(room, now)
            return {"ok": True, "reason": "ok", "new": new_items,
                    "moved": moved_items, "entities": len(entities)}

    def _create_entity(self, room: dict, det: dict, pos: list,
                       sem: dict, now: float) -> dict:
        entities = room["entities"]
        cls = str(det.get("cls") or "object")
        seq = 1
        while f"{cls}-{seq}" in entities:
            seq += 1
        entity = {
            "id": f"{cls}-{seq}",
            "cls": cls,
            "label": str(det.get("label") or cls),
            "name": str(sem.get("name") or "").strip()[:16],
            "pos": [round(float(v), 4) for v in pos],
            "sigma": 0.08,
            "conf": round(float(det.get("conf", 0.5)), 3),
            "seen": 1,
            "first_seen": now,
            "last_seen": now,
            "desc": str(sem.get("desc") or "").strip(),
            "support": str(sem.get("support") or "").strip(),
            "pending": None,
        }
        entities[entity["id"]] = entity
        max_entities = int(_cfg("max_entities"))
        if len(entities) > max_entities:
            oldest = min(entities.values(), key=lambda e: e.get("last_seen", 0))
            entities.pop(oldest["id"], None)
        if int(room.get("scans", 0)) >= 3:
            self._add_change(room, now, entity, "appeared")
        return entity

    def _update_entity(self, room: dict, entity: dict, det: dict, pos: list,
                       sem: dict, now: float, move_threshold: float) -> bool:
        old = list(entity.get("pos") or pos)
        d = distance(pos, old)
        entity["seen"] = int(entity.get("seen", 0)) + 1
        entity["last_seen"] = now
        entity["conf"] = round(
            float(entity.get("conf", 0.5)) * 0.8 +
            float(det.get("conf", 0.5)) * 0.2, 3)
        if sem.get("desc"):
            entity["desc"] = str(sem["desc"])[:60]
        if sem.get("name"):
            entity["name"] = str(sem["name"])[:16]
        if sem.get("support"):
            entity["support"] = str(sem["support"])[:24]

        moved = False
        if d <= 0.18:
            entity["pos"] = [round(v, 4) for v in ema(old, pos, 0.35)]
            entity["sigma"] = round(min(0.2, float(entity.get("sigma", 0.08))
                                      * 0.9 + d * 0.1), 3)
            entity["pending"] = None
        elif d <= move_threshold:
            entity["pos"] = [round(v, 4) for v in ema(old, pos, 0.2)]
            entity["pending"] = None
        else:
            pending = entity.get("pending")
            if pending and distance(pending.get("pos") or pos, pos) < 0.25:
                pending["count"] = int(pending.get("count", 1)) + 1
                if pending["count"] >= 2:
                    entity["pos"] = [round(float(v), 4) for v in pos]
                    entity["sigma"] = 0.12
                    entity["pending"] = None
                    self._add_change(room, now, entity, "moved",
                                     old=old, dist=d)
                    moved = True
            else:
                entity["pending"] = {
                    "pos": [round(float(v), 4) for v in pos],
                    "count": 1,
                    "t": now,
                }
        return moved

    def _add_change(self, room: dict, now: float, entity: dict, kind: str,
                    old: list | None = None, dist: float = 0.0) -> None:
        changes = room.setdefault("changes", [])
        changes.append({
            "t": now,
            "id": entity.get("id"),
            "label": entity.get("name") or entity.get("label"),
            "type": kind,
            "dist": round(float(dist), 2),
            "from": None if old is None else [round(float(v), 2) for v in old],
            "to": entity.get("pos"),
        })
        limit = int(_cfg("max_changes"))
        if len(changes) > limit:
            del changes[:len(changes) - limit]

    def _prune(self, room: dict, now: float) -> None:
        days = float(_cfg("entity_retention_days"))
        if days <= 0:
            return
        cutoff = now - days * 86400
        entities = room.get("entities", {})
        for key in [k for k, e in entities.items()
                    if float(e.get("last_seen", 0)) < cutoff]:
            entities.pop(key, None)

    # ------------------------------------------------------ 文本摘要 ----

    def _recent_changes(self, limit: int = 3) -> list[dict]:
        if not self.room_id:
            return []
        room = self.data.get("rooms", {}).get(self.room_id) or {}
        changes = [c for c in (room.get("changes") or [])
                   if isinstance(c, dict)]
        return changes[-limit:]

    def describe(self, limit: int = 12) -> str:
        """注入对话/大脑提示词的房间文本。"""
        if not _cfg("enabled"):
            return ""
        if not self.room_id:
            return ""
        room = self.data.get("rooms", {}).get(self.room_id)
        if not isinstance(room, dict):
            return ""
        prefix = ""
        if not self.last_marker_valid:
            prefix = ("[房间记忆] 本次启动还没看到房间标记，以下位置来自上次，"
                      "只能当作参考，不要主动断言“就在这里”。\n")
        entities = sorted((room.get("entities") or {}).values(),
                          key=lambda e: e.get("last_seen", 0),
                          reverse=True)
        entities = [e for e in entities
                    if int(e.get("seen", 1)) >= 2
                    or float(e.get("conf", 0)) >= 0.6][:limit]
        lines = []
        visible = {entity["id"]: entity for entity in entities}
        for entity in entities:
            display = (entity.get("name") or entity.get("label")
                       or entity.get("cls"))
            bits = [f"- {display}"]
            if entity.get("desc"):
                bits.append(f"（{entity['desc']}）")
            if entity.get("support"):
                bits.append(f"，在{entity['support']}")
            near = self._nearest(entity, visible)
            if near:
                bits.append(f"，{near[0]}旁边约{near[1]:.1f}m")
            bits.append(f"，最后看到 {_hm(float(entity.get('last_seen', 0)))}")
            lines.append("".join(bits))
        waypoints = room.get("waypoints") or {}
        if not lines and not waypoints:
            return ""
        text = "[房间记忆（桌面标记坐标系；你对这些东西的位置有记忆）]\n" + \
            "\n".join(lines)
        changes = self._recent_changes(10)
        now = time.time()
        changes = [c for c in changes
                   if 0 <= now - float(c.get("t", 0)) < 7 * 86400][-3:]
        if changes:
            text += "\n[最近变化（只在相关时自然提起，不要每轮重复）]\n"
            for change in changes:
                label = change.get("label") or change.get("id") or "东西"
                if change.get("type") == "moved":
                    text += (f"- {label} 移动了约 {change.get('dist', 0):.1f}m"
                             f"（{_hm(float(change.get('t', 0)))}）\n")
                else:
                    text += (f"- 新看到 {label}"
                             f"（{_hm(float(change.get('t', 0)))}）\n")
        waypoints = room.get("waypoints") or {}
        if waypoints:
            names = "、".join(waypoints.keys())
            text += (f"\n[记住的位置（老师带你摆好的点，go_to 可以走过去）]："
                     f"{names}\n")
        return (prefix + text).strip()

    def _nearest(self, entity: dict,
                 entities: dict) -> tuple[str, float] | None:
        pos = entity.get("pos")
        if not pos:
            return None
        best = None
        for other in entities.values():
            if other.get("id") == entity.get("id") or not other.get("pos"):
                continue
            if other.get("cls") in _FURNITURE:
                continue
            d = distance(pos, other["pos"])
            if d < 1.2 and (best is None or d < best[1]):
                best = (other.get("name") or other.get("label")
                        or other.get("cls"), d)
        return best

    # ------------------------------------------------------ 视线目标 ----

    def _lookable_entities(self) -> list[dict]:
        if not self.room_id:
            return []
        room = self.data.get("rooms", {}).get(self.room_id) or {}
        entities = [e for e in (room.get("entities") or {}).values()
                    if isinstance(e, dict) and e.get("pos")]
        entities = [e for e in entities
                    if int(e.get("seen", 1)) >= 2
                    or float(e.get("conf", 0)) >= 0.6]
        return sorted(entities, key=lambda e: e.get("last_seen", 0),
                      reverse=True)

    def eyesight_targets(self, limit: int = 8) -> list[str]:
        """房间记忆里可以注视的目标名（给 LLM 选择 world:<名字>）。

        名单只依赖 world.json 的实体，不要求本会话已经扫描过；真正的
        marker 位姿会在 target_arkit() 里按需补取。这样 server 重启后
        不需要先等一次 WORLD 扫描才能“看东西”。
        """
        names: list[str] = []
        for entity in self._lookable_entities():
            name = (entity.get("name") or entity.get("label")
                    or entity.get("cls") or entity.get("id"))
            if not name:
                continue
            name = str(name).strip()
            if name and name not in names:
                names.append(name)
        return names[:limit]

    def find_entity(self, target: str) -> dict | None:
        """按 id/name/label/cls 找实体，支持模糊包含；同名取最近看到的。"""
        target = str(target or "").strip().strip('"').strip("'")
        if target.lower().startswith("world:"):
            target = target.split(":", 1)[1].strip()
        if not target:
            return None
        room = self.data.get("rooms", {}).get(self.room_id or "") or {}
        entities = [e for e in (room.get("entities") or {}).values()
                    if isinstance(e, dict) and e.get("pos")]
        if not entities:
            return None

        def norm(value) -> str:
            return str(value or "").strip().casefold()

        key = norm(target)
        exact = [e for e in entities
                 if key in (norm(e.get("id")), norm(e.get("name")),
                            norm(e.get("label")), norm(e.get("cls")))]
        if not exact:
            exact = [e for e in entities
                     if key and (key in norm(e.get("name"))
                                 or key in norm(e.get("label"))
                                 or key in norm(e.get("cls")))]
        if not exact:
            return None
        return max(exact, key=lambda e: (float(e.get("last_seen", 0)),
                                         int(e.get("seen", 0))))

    def refresh_marker(self) -> bool:
        """只取最新 marker 位姿，不跑 YOLO/语义（给视线目标做按需刷新）。

        优先读 relay 直接从手机帧里缓存的最新 marker（30fps，最实时，不依赖
        yolo_api）；没有时再退回 yolo_api 的 snapshot。服务刚重启、还没到
        第一次 WORLD 扫描时，world.json 里的实体已经在，但内存里还没有本会话
        的 marker transform；这时看向房间目标需要先补一次。
        返回是否拿到了新鲜、可用的 marker 位姿。
        """
        # 1) 手机帧直连缓存：只要手机还在串流，就不需要 YOLO 扫描
        try:
            live = sensor_relay.get_latest_marker()
        except Exception:
            live = None
        if live:
            transform = live.get("transform") or {}
            values = transform.get("values") if isinstance(
                transform, dict) else None
            if isinstance(values, list):
                self.last_marker_valid = True
                self.last_marker_id = (str(live.get("id") or "")
                                       or self.last_marker_id)
                self.last_marker_transform = values
                if self.last_marker_id:
                    self.room_id = self.last_marker_id
                return True

        # 2) 退回 yolo_api（手机刚断流/直连缓存过期时可能还有最后一帧）
        try:
            snapshot = yolo_client.snapshot(include_image=False)
        except Exception:
            return False
        if not snapshot:
            return False
        try:
            age = time.time() - float(snapshot.get("ts") or 0)
        except (TypeError, ValueError):
            age = 999
        if age > 15:
            return False
        marker = snapshot.get("marker") or {}
        valid = bool(marker.get("valid"))
        transform = marker.get("transform") if isinstance(
            marker.get("transform"), dict) else {}
        values = transform.get("values") if isinstance(transform, dict) else None
        self.last_marker_valid = valid
        self.last_marker_id = str(marker.get("id") or "") or self.last_marker_id
        self.last_marker_transform = (
            values if valid and isinstance(values, list) else None)
        if valid and self.last_marker_id:
            self.room_id = self.last_marker_id
        return bool(self.last_marker_valid and self.last_marker_transform)

    def _match_current_detection(self, entity: dict,
                                 snapshot: dict) -> dict | None:
        """在当前 YOLO 帧里找同类、离记忆位置最近的检测（拿最新位置）。"""
        cls = entity.get("cls")
        stored = entity.get("pos")
        min_conf = float(_cfg("min_confidence"))
        candidates = [
            det for det in (snapshot.get("detections") or [])
            if isinstance(det, dict) and det.get("room")
            and det.get("cls") == cls
            and float(det.get("conf", 0) or 0) >= min_conf
        ]
        if not candidates:
            return None
        if stored:
            return min(candidates, key=lambda det:
                       distance(det["room"], stored))
        return max(candidates, key=lambda det: float(det.get("conf", 0) or 0))

    def target_arkit(self, target: str) -> list[float] | None:
        """房间目标 -> 当前会话的 ARKit 世界坐标（给 Godot 转头看）。

        优先用最新 YOLO 帧里同类、离记忆位置最近的检测，拿它“此刻”的位置
        （不需要重新跑 WORLD 语义扫描）；当前没检测到就退回 world.json 里
        记住的位置。两种都需要本会话的 marker 位姿，缺失时按需补取。
        """
        entity = self.find_entity(target)
        if not entity:
            self.last_target_error = "no_entity"
            return None

        # 1) 当前帧检测：位置最新，且和同一帧的 marker 位姿配套
        snapshot = None
        try:
            if yolo_client.available():
                snapshot = yolo_client.snapshot(include_image=False)
        except Exception:
            snapshot = None
        if snapshot:
            try:
                age = time.time() - float(snapshot.get("ts") or 0)
            except (TypeError, ValueError):
                age = 999
            if age <= 15:
                marker = snapshot.get("marker") or {}
                transform = marker.get("transform") if isinstance(
                    marker.get("transform"), dict) else {}
                values = transform.get("values") if isinstance(
                    transform, dict) else None
                if bool(marker.get("valid")) and isinstance(values, list):
                    self.last_marker_valid = True
                    self.last_marker_id = (str(marker.get("id") or "")
                                           or self.last_marker_id)
                    self.last_marker_transform = values
                    if self.last_marker_id:
                        self.room_id = self.last_marker_id
                    detection = self._match_current_detection(entity, snapshot)
                    if detection and detection.get("room"):
                        try:
                            room = yolo_geo.room_from_marker(values)
                            point = yolo_geo.from_room(detection["room"], room)
                            self.last_target_error = ""
                            return [float(point[0]), float(point[1]),
                                    float(point[2])]
                        except (ValueError, KeyError, TypeError):
                            pass

        # 2) 当前没看到：用 world.json 记住的位置 + 最新 marker
        if not self.last_marker_transform:
            self.refresh_marker()
        if not self.last_marker_transform:
            self.last_target_error = "no_marker"
            return None
        try:
            room = yolo_geo.room_from_marker(self.last_marker_transform)
            point = yolo_geo.from_room(entity["pos"], room)
        except (ValueError, KeyError, TypeError):
            self.last_target_error = "bad_transform"
            return None
        self.last_target_error = ""
        return [float(point[0]), float(point[1]), float(point[2])]

    def eyesight_targets_note(self) -> str:
        """目标列表变化时给大脑一条一次性备注（避免每轮重复）。"""
        targets = self.eyesight_targets()
        current = tuple(sorted(targets))
        if not current or current == self._last_eyesight_targets:
            return ""
        self._last_eyesight_targets = current
        return "房间记忆里现在可以看向：" + "、".join(targets) + "。"

    def round_note(self) -> str:
        """本轮动态备注：只报“新变化/标记缺失”，避免每轮重复整张地图。"""
        now = time.time()
        if not _cfg("enabled"):
            return ""
        if self.last_marker_valid and self.room_id:
            changes = [c for c in self._recent_changes(20)
                       if float(c.get("t", 0)) > self._last_note_ts
                       and now - float(c.get("t", 0)) < 86400]
            if changes:
                self._last_note_ts = now
                parts = []
                for change in changes[-4:]:
                    label = change.get("label") or change.get("id")
                    if change.get("type") == "moved":
                        parts.append(f"{label}换了位置（约"
                                     f"{change.get('dist', 0):.1f}m）")
                    else:
                        parts.append(f"新看到{label}")
                return "你注意到房间里的变化：" + "；".join(parts) + "。"
        elif (self.data.get("rooms")
              and now - self._last_status_note_ts > 600):
            self._last_status_note_ts = now
            return ("你还没看到桌上的房间标记（黑白卡片），暂时不知道东西的"
                    "具体位置；如果老师问起，可以请TA把标记放进画面。")
        return ""

    def status(self) -> str:
        if not self.room_id:
            return "world: 无房间"
        room = self.data.get("rooms", {}).get(self.room_id) or {}
        return (f"world[{self.room_id}]: {len(room.get('entities', {}))} 个实体, "
                f"{len(room.get('changes', []))} 条变化, "
                f"marker={'ok' if self.last_marker_valid else 'none'}")


# 模块级单例由 InnerWorld 持有；这里只暴露配置默认值给测试/诊断
DEFAULTS = _DEFAULTS
