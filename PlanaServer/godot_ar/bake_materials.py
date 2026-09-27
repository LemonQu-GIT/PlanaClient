"""
Blender 一键烘焙所有材质颜色到贴图
=====================================
使用方法：
  1. 在 Blender 中打开你的 .blend 文件
  2. 切换到 Scripting 工作区
  3. 打开此脚本，点击 Run Script（或按 Alt+P）
  4. 烘焙完成后，贴图保存在 .blend 同目录下的 baked_textures/ 文件夹
  5. 材质节点已被替换为 Principled BSDF + 烘焙贴图，直接导出 GLB 即可

注意：
  - 如果你的材质用了 Eevee 专属节点（如 Shader to RGB），
    需要先在 Render Properties 中将渲染器改为 Cycles 再运行
  - 确保模型有 UV，否则烘焙会失败
"""

import bpy
import os

# ===== 配置 =====
OUTPUT_DIR = os.path.join(os.path.dirname(bpy.data.filepath), "baked_textures")
IMAGE_SIZE = 1024

os.makedirs(OUTPUT_DIR, exist_ok=True)

# 保存原始状态
original_engine = bpy.context.scene.render.engine
original_selected = [obj for obj in bpy.context.selected_objects]
original_active = bpy.context.active_object


def setup_bake_settings():
    """配置 Cycles 烘焙：只烘焙颜色，不烘焙光照"""
    bpy.context.scene.render.engine = 'CYCLES'
    bpy.context.scene.cycles.samples = 1
    bpy.context.scene.render.bake.use_pass_direct = False
    bpy.context.scene.render.bake.use_pass_indirect = False
    bpy.context.scene.render.bake.use_pass_color = True
    bpy.context.scene.render.bake.margin = 4


def collect_materials():
    """收集场景中所有 mesh 对象使用的材质，去重"""
    mat_to_objects = {}
    for obj in bpy.data.objects:
        if obj.type != 'MESH':
            continue
        for slot in obj.material_slots:
            mat = slot.material
            if mat is None:
                continue
            if mat not in mat_to_objects:
                mat_to_objects[mat] = []
            mat_to_objects[mat].append(obj)
    return mat_to_objects


def disable_metallic(mat):
    """临时关闭材质中所有 Principled BSDF 的金属度，避免烘焙出黑色"""
    if not mat.use_nodes:
        return
    for node in mat.node_tree.nodes:
        if node.type == 'BSDF_PRINCIPLED':
            node.inputs['Metallic'].default_value = 0.0
            node.inputs['Specular IOR Level'].default_value = 0.5


def bake_material(mat, objects):
    """烘焙单个材质"""
    print(f"  Baking: {mat.name}")

    # 确保使用节点
    mat.use_nodes = True
    nodes = mat.node_tree.nodes

    # 关闭金属度，否则 PBR 金属材质会烘焙出黑色
    disable_metallic(mat)

    # 创建烘焙目标 Image Texture 节点
    image = bpy.data.images.new(
        name=f"{mat.name}_baked",
        width=IMAGE_SIZE,
        height=IMAGE_SIZE,
        alpha=False,
    )
    bake_node = nodes.new(type='ShaderNodeTexImage')
    bake_node.image = image
    bake_node.select = True
    nodes.active = bake_node

    # 选中使用该材质的所有对象
    bpy.ops.object.select_all(action='DESELECT')
    for obj in objects:
        obj.select_set(True)
    bpy.context.view_layer.objects.active = objects[0]

    # 烘焙
    bpy.ops.object.bake(type='DIFFUSE')

    # 保存贴图
    filepath = os.path.join(OUTPUT_DIR, f"{mat.name}.png")
    image.filepath_raw = filepath
    image.file_format = 'PNG'
    image.save()
    print(f"    Saved: {filepath}")

    # 替换材质为 Principled BSDF + 烘焙贴图
    nodes.clear()
    bsdf = nodes.new(type='ShaderNodeBsdfPrincipled')
    tex_node = nodes.new(type='ShaderNodeTexImage')
    output_node = nodes.new(type='ShaderNodeOutputMaterial')

    tex_node.image = image
    tex_node.location = (-300, 0)
    bsdf.location = (0, 0)
    output_node.location = (300, 0)

    links = mat.node_tree.links
    links.new(tex_node.outputs['Color'], bsdf.inputs['Base Color'])
    links.new(bsdf.outputs['BSDF'], output_node.inputs['Surface'])


def restore_state():
    """恢复原始场景状态"""
    bpy.context.scene.render.engine = original_engine
    bpy.ops.object.select_all(action='DESELECT')
    for obj in original_selected:
        obj.select_set(True)
    if original_active:
        bpy.context.view_layer.objects.active = original_active


# ===== 主流程 =====
print("=" * 50)
print("开始烘焙所有材质...")
print(f"输出目录: {OUTPUT_DIR}")
print(f"贴图尺寸: {IMAGE_SIZE}x{IMAGE_SIZE}")
print("=" * 50)

setup_bake_settings()
mat_to_objects = collect_materials()

if not mat_to_objects:
    print("错误: 场景中没有找到任何材质！请确保模型有材质。")
else:
    print(f"找到 {len(mat_to_objects)} 个材质，开始烘焙...\n")
    for mat, objects in mat_to_objects.items():
        try:
            bake_material(mat, objects)
        except Exception as e:
            print(f"  烘焙失败: {mat.name} - {e}")
    print(f"\n全部完成！{len(mat_to_objects)} 个材质已烘焙到: {OUTPUT_DIR}")
    print("现在可以导出 GLB 了：File → Export → glTF 2.0")

restore_state()