extends Control

# 手部关键点叠加层：绘制 MediaPipe 检测到的手部骨骼连线。
# 数据由 receiver.gd 每帧写入（set_hand_data）。

var landmarks: Array = []        # [{ "handedness": String, "landmarks": PackedVector3Array }]
var image_size := Vector2.ZERO    # 关键点对应的源图像分辨率
var draw_enabled := true          # 是否绘制手部连线；false 时仍接收数据但不画

# MediaPipe Hands 的 21 个关键点连线（索引对）
const CONNECTIONS := [
    [0, 1], [1, 2], [2, 3], [3, 4],
    [0, 5], [5, 6], [6, 7], [7, 8],
    [5, 9], [9, 10], [10, 11], [11, 12],
    [9, 13], [13, 14], [14, 15], [15, 16],
    [13, 17], [17, 18], [18, 19], [19, 20],
    [0, 17],
]

const JOINT_COLOR := Color(0.2, 0.9, 1.0)
const BONE_COLOR := Color(0.2, 0.9, 1.0, 0.9)
const JOINT_RADIUS := 6.0
const BONE_WIDTH := 3.0


func set_hand_data(data: Array, img_size: Vector2) -> void:
    landmarks = data
    image_size = img_size
    queue_redraw()


func set_draw_enabled(enabled: bool) -> void:
    draw_enabled = enabled
    queue_redraw()


func _draw() -> void:
    if not draw_enabled:
        return
    for hand in landmarks:
        if not hand is Dictionary:
            continue
        var raw_lm = hand.get("landmarks", [])
        var pixel := PackedVector2Array()
        for lm in raw_lm:
            var p: Vector3 = lm
            pixel.append(_image_to_view(Vector2(p.x, p.y)))
        if pixel.is_empty():
            continue
        for c in CONNECTIONS:
            var a: int = c[0]
            var b: int = c[1]
            if a < pixel.size() and b < pixel.size():
                draw_line(pixel[a], pixel[b], BONE_COLOR, BONE_WIDTH)
        for i in pixel.size():
            draw_circle(pixel[i], JOINT_RADIUS, JOINT_COLOR)


# 将图像归一化坐标映射到本控件，与 camera_view 的 STRETCH_KEEP_ASPECT_COVERED 保持一致
func _image_to_view(n: Vector2) -> Vector2:
    var rect := size
    if rect.x <= 0.0 or rect.y <= 0.0 or image_size.x <= 0.0 or image_size.y <= 0.0:
        return Vector2.ZERO
    var scale := maxf(rect.x / image_size.x, rect.y / image_size.y)
    var displayed := image_size * scale
    var offset := (rect - displayed) * 0.5
    return Vector2(n.x * displayed.x, n.y * displayed.y) + offset