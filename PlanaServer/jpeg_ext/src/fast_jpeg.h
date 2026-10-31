#ifndef PLANAJPEG_FAST_JPEG_H
#define PLANAJPEG_FAST_JPEG_H

#include <godot_cpp/classes/image.hpp>
#include <godot_cpp/classes/ref_counted.hpp>

namespace godot {

// libjpeg-turbo(SIMD) JPEG 编码器：替代 Godot 内置的无 SIMD jpge 编码器。
// 串流回传帧的编码速度随像素数线性劣化（720p→2K 差 4 倍），内置编码器在
// 2K 下单帧编码 ~60ms，把回传帧率封顶在 ~15fps；turbojpeg 在同参数下快
// 一个数量级。GDScript 侧通过 ClassDB 探测本类，缺失时回退内置编码器。
class FastJpeg : public RefCounted {
	GDCLASS(FastJpeg, RefCounted)

private:
	String _last_error;

protected:
	static void _bind_methods();

public:
	// 编码一帧图像为 JPEG。quality 取 0~1（内部乘 100 进 libjpeg 质量档）。
	// 支持 RGB8/RGBA8/BGRA8 零拷贝直传，其他格式就地 convert 成 RGBA8
	//（串流路径每帧拿到的是独立副本，允许就地改写）。
	// 失败返回空 PackedByteArray，错误串见 get_last_error()。
	PackedByteArray encode_buffer(const Ref<Image> &p_image, double p_quality);

	String get_last_error() const { return _last_error; }
};

} // namespace godot

#endif // PLANAJPEG_FAST_JPEG_H
