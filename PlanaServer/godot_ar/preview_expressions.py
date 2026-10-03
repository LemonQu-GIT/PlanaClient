"""
Blender 表情调试脚本：像 Godot/Python 端一样设置表情值
=====================================================
形态键名字与 godot_ar/expression_catalog.gd、ai_utils.py 的 expression_dict
完全一致（glTF 导出会原样保留），值域同样 0~1。

使用方法（交互）：
  1. 打开 .blend，切到 Scripting 工作区，打开本脚本
  2. 改底部 CONFIG 的 EXPR/VALUE，点 Run Script（或 Alt+P），视口立即生效
  3. 报告打在 System Console（Window -> Toggle System Console）
  4. 想恢复默认脸：EXPR = "default" 再跑一次

使用方法（命令行，可顺带渲染一张预览图）：
  blender -b scene.blend --python preview_expressions.py -- laugh 1.0
  blender -b scene.blend --python preview_expressions.py -- laugh 1.0 --render laugh.png
  blender -b scene.blend --python preview_expressions.py -- --list
  blender -b scene.blend --python preview_expressions.py -- --mmd-morphs
  （EXPR 同时接受表情字典名 laugh 和原始形态键名 "なごみ"）

重要：形态键只能动顶点
  - glTF morph target 只携带 POSITION/NORMAL/TANGENT，带不了材质变化。
    原 PMX 的材质系表情（照れ/汗/ぺろっ 这类）导出 glb 后就成了 catalog 里
    max_delta=0 的空壳键，在 Godot 里没效果。
  - --list 会按位移量排出全部键并标出空壳键——那批就是需要补做的：
    要么在 Blender 里几何化（模型里 tears/Blush 是顶点键、star eyes 是
    独立网格+形态键，都是现成范例），要么在 Godot 端运行时驱动材质参数。
  - --mmd-morphs 仅在原始 mmd_tools 工程里可用，列出哪些表情原本是改材质的。
"""

import bpy
import sys

# ===== 与 ai_utils.py 的 expression_dict 保持同步（blink 仅 Godot 端使用，
# Blender 没有眨眼系统，这里仅为目录对齐）=====
EXPRESSION_DICT = {
    "helpless": {"shape": "なごみ", "blink": False},
    "laugh": {"shape": "笑い", "blink": False},
    "surprise": {"shape": "びっくり", "blink": True},
    "angry": {"shape": "expr angry 1", "blink": True},
    "sad": {"shape": "はぅ", "blink": False},
    "cry": {"shape": "tears", "blink": True},
    "star": {"shape": "star eyes", "blink": True},
    "wink": {"shape": "ウィンク", "blink": False},
    "speechless": {"shape": "じと目", "blink": True},
    "confused": {"shape": "混乱", "blink": False},
    "glasses": {"shape": "Glasses 1", "blink": False},
    # "default" 不在这里：= 全部形态键归零
}


def _meshes_with_key(name):
    """所有含该形态键的网格（与 Godot _expression_targets 同语义：跨网格命中）"""
    out = []
    for obj in bpy.data.objects:
        if obj.type == 'MESH' and obj.data.shape_keys:
            kb = obj.data.shape_keys.key_blocks.get(name)
            if kb is not None:
                out.append((obj, kb))
    return out


def set_shape(name, value):
    """底层入口：按形态键名设置（等价 Godot character_controller.set_expression）"""
    value = max(0.0, min(float(value), 1.0))
    targets = _meshes_with_key(name)
    for _obj, kb in targets:
        kb.value = value
    names = ", ".join(obj.name for obj, _ in targets) or "(无)"
    print(f"set_shape {name!r} = {value} -> 命中 {len(targets)} 个网格: {names}")
    return len(targets)


def set_expression(name, value=1.0):
    """AI 行为入口：语义与 ai_main.apply_expression 一致——先把字典内其他键
    归零再上目标键，表情互不残留；name=default 恢复默认脸（blink 字段在
    Blender 无作用，仅 Godot 端经 set_blink 消费）"""
    if name == "default":
        return reset_expression()
    entry = EXPRESSION_DICT.get(name)
    if entry is None:
        print(f"未知表情 {name!r}，可用: {sorted(EXPRESSION_DICT)} + default")
        return 0
    shape = entry["shape"]
    for other in sorted({e["shape"] for e in EXPRESSION_DICT.values()}):
        if other != shape:
            set_shape(other, 0.0)
    return set_shape(shape, value)


def reset_expression():
    """default 脸：全部形态键归零（Basis 不是表情键，跳过）"""
    n = 0
    for obj in bpy.data.objects:
        if obj.type != 'MESH' or obj.data.shape_keys is None:
            continue
        for kb in obj.data.shape_keys.key_blocks:
            if kb.name != "Basis":
                kb.value = 0.0
                n += 1
    print(f"reset: {n} 个形态键归零（默认脸）")
    return n


def _max_delta(kb):
    """满强度时最大顶点位移（米）——与 expression_catalog.gd 的 max_delta 同口径"""
    import numpy as np
    n = len(kb.data)
    if n == 0:
        return 0.0
    a = np.empty(n * 3, dtype=np.float32)
    b = np.empty(n * 3, dtype=np.float32)
    kb.data.foreach_get("co", a)
    kb.relative_key.data.foreach_get("co", b)
    return float(np.abs(a.reshape(-1, 3) - b.reshape(-1, 3)).max())


def list_keys():
    """全部形态键按位移量排序，标出空壳键（= 原材质系表情，需补几何或改 Godot 材质）"""
    seen = {}
    for obj in bpy.data.objects:
        if obj.type != 'MESH' or obj.data.shape_keys is None:
            continue
        for kb in obj.data.shape_keys.key_blocks:
            if kb.name != "Basis":
                seen.setdefault(kb.name, []).append(kb)
    print(f"共 {len(seen)} 个形态键（跨网格去重）")
    for name, kbs in sorted(seen.items(), key=lambda kv: -max(_max_delta(k) for k in kv[1])):
        delta = max(_max_delta(kb) for kb in kbs)
        flag = "" if delta > 1e-4 else "   <- 空壳键（无顶点效果，材质系表情残留）"
        print(f"  {name:20s} x{len(kbs)}  max_delta={delta:.5f}{flag}")


def list_mmd_material_morphs():
    """【仅原始 mmd_tools 工程】列出材质系 morph：确认哪些表情原本是改材质的。
    mmd_tools 把材质 morph 存在 mmd_root 空体的属性里，不生成形态键，
    glTF 导出器也不会带出去——重新导入的 glb 里查不到。"""
    found = False
    for obj in bpy.data.objects:
        mmd_root = getattr(obj, "mmd_root", None)
        if mmd_root is None or not hasattr(mmd_root, "morphs"):
            continue
        for morph in mmd_root.morphs:
            if morph.type != "material_morph":
                continue
            found = True
            mats = [d.material for d in morph.data]
            print(f"  材质morph {morph.name!r} -> {', '.join(mats) if mats else '(无目标材质)'}")
    if not found:
        print("没找到 mmd_root / 材质 morph（本文件可能不是 mmd_tools 原始工程）")


def render_png(path):
    """渲染当前表情预览图（用场景现有相机与渲染设置）"""
    scene = bpy.context.scene
    if scene.camera is None:
        print("场景没有相机，跳过渲染")
        return
    scene.render.filepath = path
    bpy.ops.render.render(write_still=True)
    print(f"预览图已保存: {path}")


def _cli_args():
    """blender --python x.py -- 之后的参数"""
    argv = sys.argv
    return argv[argv.index("--") + 1:] if "--" in argv else []


def main():
    args = _cli_args()
    if args:
        if "--mmd-morphs" in args:
            list_mmd_material_morphs()
            return
        if "--list" in args:
            list_keys()
            return
        name = args[0]
        rest = args[1:]
        value = 1.0
        if rest and not rest[0].startswith("-"):
            value = float(rest[0])
            rest = rest[1:]
        if name in EXPRESSION_DICT or name == "default":
            set_expression(name, value)
        else:
            set_shape(name, value)
        if "--render" in args and rest:
            render_png(rest[rest.index("--render") + 1])
    else:
        # 交互运行：按 CONFIG 执行；EXPR 留空则只定义函数，改完再 Run Script
        if EXPR:
            if EXPR in EXPRESSION_DICT or EXPR == "default":
                set_expression(EXPR, VALUE)
            else:
                set_shape(EXPR, VALUE)
        else:
            print("EXPR 为空：函数已定义，改 CONFIG 后重新 Run Script")


# ===== CONFIG（交互运行时改这里）=====
EXPR = "laugh"   # 表情字典名 / 形态键名 / "default"=恢复默认脸；""=不动作
VALUE = 1.0      # 0~1，与 Godot 端同值域

main()
