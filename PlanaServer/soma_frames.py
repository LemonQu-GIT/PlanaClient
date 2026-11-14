r"""SOMA 直发帧模块（原 motionbrick_retarget.py 的 soma-only 后继，c27 已退役）。

全项目动作输出统一为 `set_soma_frames`：23 驱动骨的"T-pose→当前"世界增量四元数
（runtime Y-up，xyzw）。数据源的两种约定（2026-11-01 实证，见
_ardy_soma_probe.py）：

  1. **motionbricks runtime**（MMM 躺姿 rest：identity 局部=直线躺姿，offsets 沿
     局部 +X）：delta = M·(G·G_tpose⁻¹)·Mᵀ，G_tpose 由 SomaRetargeter 构造
     （somaskel77 标准段方向 + 参考帧 roll 基线）。
  2. **ardy SOMA 模型输出**（T-pose rest：identity 局部=标准 T-pose，offsets=
     T-pose 差值）：**输出全局旋转本身就是 delta**（零点=identity），按
     SOMA_DRIVE_NAMES 直接抽取即可，无需 G_tpose。两源对同一客户端 T-pose 链
     的基线残差为几度级（站立帧逐骨对拍：手臂 78≈78°、前臂 94≈92°）。

零点几何 = somaskel77 标准 T-pose（NVlabs 权威约定，state/soma77_tpose.json：
tpose_dir 段方向 + tpose_pos 位置）。消费方：
  - motionbrick_api_server：MotionBricks SOMA 77 局部 pose（Z-up runtime）；
  - ardy_api_server：ardy SOMA 模型输出的 77 全局旋转（Y-up，即 delta）；
  - 新格式 SOMA npz（23 骨 delta + root + feet，见 save_delta_npz）→
    Godot load_npz_loop。
客户端 godot_ar/ardy_motion_client.gd 的 `G_T = q · T(b)`，T(b) 为一致 T-pose 链
（SOMA_TPOSE_SEGS 与本模块 SOMA_SEG_CHILD 同源方向，改一边必须两边同步）。

G_tpose 构造（**一致性 FK**，继承 2026-10-31 真机修订的机械）：参考帧（规范站立）
给每骨局部旋转的 roll 基线，逐骨只解**局部**最短弧 X(b)（不引入轴向扭转）把本骨
出段方向摆到 somaskel77 标准 T-pose 方向，再按父骨递推 G_tp(b)=G_tp(parent)·
L_ref(b)·X(b)。必须递推：逐骨独立左乘世界弧得到的帧族不是同一副骨架，Δ 的链式
相对量被污染（真机"头/胸大 roll、手臂内收"根因）。判据 self.tpose_dir_err（应
<0.1°）；位置自检 self.tpose_pos_err 因两套骨架绑定差异偏大，仅参考。

段集纪律：**只修客户端链也修的同 17 段**（脊柱 5 + 四肢 6×2）。头/手/脚趾不在
表内——客户端这些骨继承父骨方向，服务端若多修会变成恒定偏转（真机"头后仰 67°"
根因）。Chest 的段取"→Neck1"（脊柱链），不取肩段。
"""

import json
import math
import os

import numpy as np

# 坐标系映射：soma runtime (X 前, Y 左, Z 上) → ardy (Z 前, Y 上, X 左)
# M·Xs=Za, M·Ys=Xa, M·Zs=Ya（右手系循环置换，det=+1）
M = np.array([[0.0, 1.0, 0.0],
              [0.0, 0.0, 1.0],
              [1.0, 0.0, 0.0]])

ARDY_TPOSE_JSON = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                               "state", "soma77_tpose.json")

# 直接出帧的 SOMA 骨子集：模型侧有对应 DEF 骨的那些。
# 顺序必须与 godot_ar/ardy_motion_client.gd 的 SOMA_DRIVE_NAMES 完全一致。
SOMA_DRIVE_NAMES = [
    "Hips", "Spine1", "Spine2", "Chest", "Neck1", "Neck2", "Head",
    "LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
    "RightShoulder", "RightArm", "RightForeArm", "RightHand",
    "LeftLeg", "LeftShin", "LeftFoot", "LeftToeBase",
    "RightLeg", "RightShin", "RightFoot", "RightToeBase",
]

# T-pose 段修正表：bone → 出段方向所指向的子骨。目标方向 = tpose_dir[child]
# （child 的"入段"= 本骨的"出段"）。与客户端 SOMA_TPOSE_SEGS 一一对应，
# 改这里必须同步改客户端（两边同源是 G_T = q·T 正确的前提）。
SOMA_SEG_CHILD = {
    "Spine1": "Spine2", "Spine2": "Chest", "Chest": "Neck1",
    "Neck1": "Neck2", "Neck2": "Head",
    "LeftShoulder": "LeftArm", "LeftArm": "LeftForeArm",
    "LeftForeArm": "LeftHand",
    "RightShoulder": "RightArm", "RightArm": "RightForeArm",
    "RightForeArm": "RightHand",
    "LeftLeg": "LeftShin", "LeftShin": "LeftFoot", "LeftFoot": "LeftToeBase",
    "RightLeg": "RightShin", "RightShin": "RightFoot",
    "RightFoot": "RightToeBase",
}


# ---------------------------------------------------------------- 四元数工具 ----

def quat_to_mat(q) -> np.ndarray:
    """xyzw 四元数 → 3×3 旋转矩阵。"""
    x, y, z, w = (float(v) for v in q)
    n = math.sqrt(x * x + y * y + z * z + w * w)
    if n < 1e-12:
        return np.eye(3)
    x, y, z, w = x / n, y / n, z / n, w / n
    return np.array([
        [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
        [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
        [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
    ])


def quat_mat(q) -> np.ndarray:
    """xyzw 四元数 → 3×3 旋转矩阵（quat_to_mat 的别名，供审计脚本直观引用）。"""
    return quat_to_mat(q)


def mat_to_quat(r) -> np.ndarray:
    """3×3 旋转矩阵 → xyzw 四元数（Shepperd）。"""
    m = np.asarray(r, dtype=np.float64)
    t = m[0, 0] + m[1, 1] + m[2, 2]
    if t > 0.0:
        s = math.sqrt(t + 1.0) * 2.0
        w = 0.25 * s
        x = (m[2, 1] - m[1, 2]) / s
        y = (m[0, 2] - m[2, 0]) / s
        z = (m[1, 0] - m[0, 1]) / s
    elif m[0, 0] > m[1, 1] and m[0, 0] > m[2, 2]:
        s = math.sqrt(1.0 + m[0, 0] - m[1, 1] - m[2, 2]) * 2.0
        w = (m[2, 1] - m[1, 2]) / s
        x = 0.25 * s
        y = (m[0, 1] + m[1, 0]) / s
        z = (m[1, 2] + m[2, 1]) / s
    elif m[1, 1] > m[2, 2]:
        s = math.sqrt(1.0 + m[1, 1] - m[0, 0] - m[2, 2]) * 2.0
        w = (m[0, 2] - m[2, 0]) / s
        x = (m[0, 1] + m[1, 0]) / s
        y = 0.25 * s
        z = (m[1, 2] + m[2, 1]) / s
    else:
        s = math.sqrt(1.0 + m[2, 2] - m[0, 0] - m[1, 1]) * 2.0
        w = (m[1, 0] - m[0, 1]) / s
        x = (m[0, 2] + m[2, 0]) / s
        y = (m[1, 2] + m[2, 1]) / s
        z = 0.25 * s
    q = np.array([x, y, z, w])
    return q / np.linalg.norm(q)


def shortest_arc(a, b) -> np.ndarray:
    """单位向量 a→b 的最短弧旋转（xyzw 四元数）。"""
    a = np.asarray(a, dtype=np.float64)
    a = a / np.linalg.norm(a)
    b = np.asarray(b, dtype=np.float64)
    b = b / np.linalg.norm(b)
    c = float(a @ b)
    if c > 1.0 - 1e-9:
        return np.array([0.0, 0.0, 0.0, 1.0])
    if c < -1.0 + 1e-9:   # 反平行：取与 a 正交的轴转 180°
        axis = np.cross(a, [1.0, 0.0, 0.0])
        if np.linalg.norm(axis) < 1e-6:
            axis = np.cross(a, [0.0, 1.0, 0.0])
        axis /= np.linalg.norm(axis)
        return np.array([axis[0], axis[1], axis[2], 0.0])
    axis = np.cross(a, b)
    q = np.concatenate([axis, [1.0 + c]])
    return q / np.linalg.norm(q)


# ---------------------------------------------------------------- 重定向器 ----

class SomaRetargeter:
    """SOMA77 → set_soma_frames 直发出帧器。进程内构建一次。

    零点 = somaskel77 标准 T-pose（段方向来自 state/soma77_tpose.json，roll 基线
    锚在参考帧——规范站立帧，与数据的扭转约定同族）。
    """

    def __init__(self, soma_names, soma_parents, soma_offsets, ref_frame,
                 tpose_json: str = ARDY_TPOSE_JSON) -> None:
        """Args:
            soma_names/parents: SOMA77 骨名与父索引（77 项）。
            soma_offsets: [77,3] rest 局部平移（时不变，Z-up runtime）。
            ref_frame: [77,7] 规范站立帧的局部变换（根=世界，Z-up runtime）。
                G_tpose 的 roll 基线锚在它的帧族上（与数据扭转约定一致）。
            tpose_json: somaskel77 标准 T-pose 方向表（_mb_dump_ardy_tpose.py 产出）。
        """
        with open(tpose_json, "r", encoding="utf-8") as f:
            tp = json.load(f)
        self.tp_names = [str(x) for x in tp["names"]]
        self.tpose_pos_yup = np.asarray(tp["tpose_pos"], dtype=np.float64)
        tpose_dir = np.asarray(tp["tpose_dir"], dtype=np.float64)  # Z-up runtime

        self.soma_names = list(soma_names)
        assert self.soma_names == self.tp_names, "SOMA77 骨序与 tpose json 不一致"
        self.soma_idx = {n: i for i, n in enumerate(self.soma_names)}
        self.soma_parents = np.asarray(soma_parents, dtype=int)
        offsets = np.asarray(soma_offsets, dtype=np.float64)       # [77,3]
        self._offsets = offsets

        # 参考帧 FK（数据帧族：扭转约定与动画一致）
        ref_frame = np.asarray(ref_frame, dtype=np.float64)
        G_ref = np.zeros((77, 3, 3))
        for i in range(77):
            L = quat_to_mat(ref_frame[i, 3:7])
            p = int(self.soma_parents[i])
            G_ref[i] = L if p < 0 else G_ref[p] @ L

        depth = np.zeros(77, dtype=int)
        for i in range(77):
            p = int(self.soma_parents[i])
            depth[i] = 0 if p < 0 else depth[p] + 1
        by_depth = sorted(range(77), key=lambda i: depth[i])

        # ---- T-pose 段目标：标准 T-pose 方向，只收客户端链修的 17 段 ----
        seg_target = {}
        for bname, cname in SOMA_SEG_CHILD.items():
            b, c = self.soma_idx[bname], self.soma_idx[cname]
            if int(self.soma_parents[c]) != b:
                raise ValueError(f"SOMA 层级与段表不符: {bname}->{cname}")
            seg_target[b] = (c, tpose_dir[c])

        # 局部位姿修正 X(b) 只能作用在骨局部坐标系、并由父骨 T-pose 全局递推：
        #   L_tp(b) = L_ref(b)·X(b)，G_tp(b) = G_tp(parent)·L_tp(b)
        # X 为局部最短弧，不引入轴向扭转（详见模块 docstring）。
        G_tpose = np.zeros((77, 3, 3))
        for b in by_depth:
            p = int(self.soma_parents[b])
            if p < 0:                              # 根：沿用参考帧全局
                G_tpose[b] = G_ref[b]
                continue
            # base = G_tp(parent)·L_ref(b)（未加修正时该骨的世界帧）
            base = G_tpose[p] @ (G_ref[p].T @ G_ref[b])
            pair = seg_target.get(b)
            if pair is None:                       # 头/手/趾等：零修正（继承父骨）
                G_tpose[b] = base
                continue
            child, tgt = pair
            u = offsets[child]
            u = u / float(np.linalg.norm(u))
            # 局部最短弧：base·X·u = tgt
            X = quat_to_mat(shortest_arc(u, base.T @ tgt))
            G_tpose[b] = base @ X
        self._g_tpose = G_tpose
        self._g_tpose_inv = np.zeros((77, 3, 3))
        for i in range(77):
            self._g_tpose_inv[i] = G_tpose[i].T
        self._drive = np.asarray([self.soma_idx[n] for n in SOMA_DRIVE_NAMES],
                                 dtype=int)

        # ---- 自检 ----
        fk_pos = np.zeros((77, 3))
        for b in by_depth:
            p = int(self.soma_parents[b])
            if p < 0:
                fk_pos[b] = 0.0
            else:
                fk_pos[b] = fk_pos[p] + G_tpose[p] @ offsets[b]
        # 位置自检 vs 标准 T-pose（Y-up）：仅参考记录（骨长/绑定差异）
        err = (M @ fk_pos.T).T - self.tpose_pos_yup
        self.tpose_pos_err = float(np.max(np.linalg.norm(err, axis=1)))
        dir_err = 0.0
        for b, (c, tgt) in seg_target.items():
            if int(self.soma_parents[b]) < 0:
                continue
            u = offsets[c] / float(np.linalg.norm(offsets[c]))
            got = G_tpose[b] @ u
            ang = math.degrees(math.acos(max(-1.0, min(1.0, float(got @ tgt)))))
            dir_err = max(dir_err, ang)
        self.tpose_dir_err = dir_err
        self.tpose_source = "somaskel77 标准 T-pose (17 段)"

    # ---- 主入口 ----

    def soma_globals(self, pose77) -> np.ndarray:
        """SOMA77 局部旋转 → [77,3,3] 全局旋转（根=世界，Z-up runtime）。"""
        pose77 = np.asarray(pose77, dtype=np.float64)
        G = np.zeros((77, 3, 3))
        for i in range(77):
            L = quat_to_mat(pose77[i, 3:7])
            p = int(self.soma_parents[i])
            G[i] = L if p < 0 else G[p] @ L
        return G

    def soma_world_deltas(self, pose77) -> np.ndarray:
        """SOMA77 局部 pose（Z-up）→ 23 驱动骨世界增量 [23,4] xyzw（Y-up sent）。

        sent = M·(G·G_tpose⁻¹)·Mᵀ：T-pose 锚定的世界旋转增量，客户端
        `G_T = q·T(b)` 直达 DEF 骨。
        """
        G = self.soma_globals(pose77)
        return self.deltas_from_globals_zup(G)

    def deltas_from_globals_zup(self, G) -> np.ndarray:
        """SOMA77 全局旋转（Z-up）→ 23 驱动骨 delta [23,4] xyzw（Y-up sent）。"""
        G = np.asarray(G, dtype=np.float64)
        out = np.zeros((len(SOMA_DRIVE_NAMES), 4))
        for i, b in enumerate(self._drive):
            out[i] = mat_to_quat(M @ G[b] @ self._g_tpose_inv[b] @ M.T)
        return out

    def feet_from_globals_zup(self, G, pose77, root_ref=None) -> np.ndarray:
        """SOMA FK 踝位置（Z-up FK + 一次性 M 变换）→ [2,3] Y-up。

        G = soma_globals(pose77)（调用方已有则复用）；位置 FK 用 pose77 的局部
        平移。root_ref 为会话首帧根位置（Z-up）时输出做同款平移参考（与 root
        发送一致）。
        """
        pose77 = np.asarray(pose77, dtype=np.float64)
        depth = np.zeros(77, dtype=int)
        for i in range(77):
            p = int(self.soma_parents[i])
            depth[i] = 0 if p < 0 else depth[p] + 1
        pos = np.zeros((77, 3))
        for b in np.argsort(depth, kind="stable"):
            p = int(self.soma_parents[b])
            if p < 0:
                pos[b] = pose77[b, :3]
            else:
                pos[b] = pos[p] + G[p] @ pose77[b, :3]
        root = M @ pose77[0, :3]
        if root_ref is not None:
            root = root - M @ np.asarray(root_ref, dtype=np.float64)
        shift = M @ pose77[0, :3] - root          # 参考平移量（Z-up 域内）
        feet = np.stack([pos[self.soma_idx["LeftFoot"]],
                         pos[self.soma_idx["RightFoot"]]]) - shift
        return (M @ feet.T).T


# ------------------------------------------------------------ ardy 直出路径 ----

def drive_deltas_from_yup_globals(G77, names) -> np.ndarray:
    """ardy SOMA 模型输出（77 全局旋转，Y-up）→ 23 驱动骨 delta [23,4] xyzw。

    ardy SOMA 输出是"T-pose→当前"世界增量本身（identity 局部=标准 T-pose，
    实证见 _ardy_soma_probe.py），零点与客户端链天然同族（基线残差几度级），
    按 SOMA_DRIVE_NAMES 抽取即可，不做任何 G_tpose 修正。

    Args:
        G77: [77,3,3] 或 [T,77,3,3]，somaskel77 骨序（output_to_SOMASkeleton77 后）。
        names: G77 的骨名序（应等于 somaskel77.bone_order_names）。
    """
    G77 = np.asarray(G77, dtype=np.float64)
    idx = {n: i for i, n in enumerate(names)}
    drive = np.asarray([idx[n] for n in SOMA_DRIVE_NAMES], dtype=int)
    batch = G77.ndim == 4                       # [T,77,3,3] 或单帧 [77,3,3]
    frames = G77 if not batch else G77
    T = 1 if not batch else G77.shape[0]
    q = np.zeros((T, len(SOMA_DRIVE_NAMES), 4))
    for t in range(T):
        G = G77[t] if batch else G77
        for i, b in enumerate(drive):
            q[t, i] = mat_to_quat(G[b])
    return q if batch else q[0]


# ------------------------------------------------------------ SOMA npz 格式 ----
# 新动作库格式（generate_motion_offline / 姿势编辑器统一产出）：
#   rot_deltas    [T,23,4]  xyzw，23 驱动骨"T-pose→当前"世界增量（Y-up sent）
#   root_positions[T,3]     根世界位移（Y-up，米）
#   feet          [T,2,3]   可选，踝世界坐标（LeftFoot/RightFoot，供腿 IK）
#   fps           scalar
#   posed_joints  [T,77,3]  可选，77 关节全量位置（somaskel77，含手指）——供
#   global_rot_mats[T,77,3,3] 可选，77 关节全量全局旋转    ardy 上游 visualize.py
#                                      原生可视化；模型直出=delta 同源，旧文件用
#                                      backfill_delta_viz.py 回填（手指 relaxed）
#   text          scalar str 可选，生成 prompt
# Godot 客户端 load_npz_loop 按名取 delta 三件套，多余键自动忽略，无任何二次换算。

def save_delta_npz(path, rot_deltas, root_positions, fps, feet=None,
                   posed_joints=None, global_rot_mats=None, text=None) -> None:
    """写 SOMA delta npz（rot_deltas [T,23,4]，root [T,3]，feet 可选 [T,2,3]）。

    posed_joints/global_rot_mats（77 关节全量，可选）让 ardy 上游 visualize.py
    不改一行即可正确显示手指；Godot 端按键取数不受影响。
    """
    import numpy as _np
    payload = {"rot_deltas": _np.asarray(rot_deltas, dtype=np.float32),
               "root_positions": _np.asarray(root_positions, dtype=np.float32),
               "fps": _np.asarray(float(fps))}
    if feet is not None:
        payload["feet"] = _np.asarray(feet, dtype=np.float32)
    if posed_joints is not None:
        payload["posed_joints"] = _np.asarray(posed_joints, dtype=np.float32)
    if global_rot_mats is not None:
        payload["global_rot_mats"] = _np.asarray(global_rot_mats, dtype=np.float32)
    if text is not None:
        payload["text"] = _np.asarray(str(text))
    _np.savez(path, **payload)


def build_from_ref_json(tpose_json: str = ARDY_TPOSE_JSON,
                        ref_key: str = "ref_frame") -> SomaRetargeter:
    """从 tpose json 里保存的规范参考帧构建（无引擎依赖，离线/审计用）。

    json 需含 ref_frame: [77,7]（Z-up 局部 pose，_mb_dump_ref_frame.py 写入：
    引擎 idle BVH 规范种子——根归原点/朝向归零的直立站姿）。

    若存在 state/soma_tpose_calibration.json（_mb_calibrate_gtp.py 产出），
    23 驱动骨的 G_tpose 会被标定覆盖：G_tp_final = T_std·κ'_verified⁻¹，把
    mb 路径的 composite 校准回切换前已验证的渲染（两引擎帧约定差异的 twist
    残差补偿）。ardy 路径不经过 G_tp，不受影响。
    """
    with open(tpose_json, "r", encoding="utf-8") as f:
        tp = json.load(f)
    ref = np.asarray(tp[ref_key], dtype=np.float64)
    offsets = ref[:, :3]
    ret = SomaRetargeter(tp["names"], np.asarray(tp["parents"], dtype=int),
                         offsets, ref, tpose_json=tpose_json)
    cal_path = os.path.join(os.path.dirname(tpose_json),
                            "soma_tpose_calibration.json")
    if os.path.exists(cal_path):
        with open(cal_path, "r", encoding="utf-8") as f:
            cal = json.load(f)
        assert list(cal["names"]) == SOMA_DRIVE_NAMES, "标定文件骨序不符"
        for i, name in enumerate(SOMA_DRIVE_NAMES):
            b = ret.soma_idx[name]
            R = quat_to_mat(cal["gtp_zup_quats"][name])
            ret._g_tpose[b] = R
            ret._g_tpose_inv[b] = R.T
        ret.tpose_source += " + 标定覆盖(%s)" % os.path.basename(cal_path)
    return ret
