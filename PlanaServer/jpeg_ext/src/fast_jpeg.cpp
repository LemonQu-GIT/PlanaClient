#include "fast_jpeg.h"

#include <string.h>

#include <turbojpeg.h>

using namespace godot;

void FastJpeg::_bind_methods() {
	ClassDB::bind_method(D_METHOD("encode_buffer", "image", "quality"), &FastJpeg::encode_buffer);
	ClassDB::bind_method(D_METHOD("get_last_error"), &FastJpeg::get_last_error);
}

PackedByteArray FastJpeg::encode_buffer(const Ref<Image> &p_image, double p_quality) {
	PackedByteArray out;
	Ref<Image> img = p_image;
	if (img.is_null() || img->is_empty()) {
		return out;
	}

	// 视口 get_image() 常态产出 RGBA8/RGB8，二者都能零转换直传 turbojpeg；
	// 其余格式转成 RGBA8 再编（convert 就地改写，串流路径持独占副本）。
	Image::Format fmt = img->get_format();
	if (fmt != Image::FORMAT_RGB8 && fmt != Image::FORMAT_RGBA8) {
		img->convert(Image::FORMAT_RGBA8);
		fmt = img->get_format();
		if (fmt != Image::FORMAT_RGBA8) {
			_last_error = "unsupported image format, convert failed";
			return out;
		}
	}

	const int w = img->get_width();
	const int h = img->get_height();
	const PackedByteArray pixels = img->get_data();

	int pixel_format = TJPF_RGB;
	int pitch = w * 3;
	if (fmt == Image::FORMAT_RGBA8) {
		pixel_format = TJPF_RGBA;
		pitch = w * 4;
	}
	if ((int64_t)pixels.size() < (int64_t)pitch * h) {
		_last_error = "pixel buffer smaller than pitch*height";
		return out;
	}
	const unsigned char *src = pixels.ptr();

	tjhandle handle = tj3Init(TJINIT_COMPRESS);
	if (handle == nullptr) {
		_last_error = "tj3Init failed";
		return out;
	}
	const int quality = CLAMP(int(p_quality * 100.0 + 0.5), 1, 100);
	tj3Set(handle, TJPARAM_QUALITY, quality);
	// 4:2:0 色度抽样：体积与速度最优，视频流画面对色度损失不敏感（与码率闭环
	// 配合会自动收敛到目标码率）
	tj3Set(handle, TJPARAM_SUBSAMP, TJSAMP_420);

	unsigned char *jpeg_buf = nullptr;
	size_t jpeg_size = 0;
	if (tj3Compress8(handle, src, w, pitch, h, pixel_format, &jpeg_buf, &jpeg_size) == 0 &&
			jpeg_buf != nullptr && jpeg_size > 0) {
		out.resize(jpeg_size);
		memcpy(out.ptrw(), jpeg_buf, jpeg_size);
	} else {
		char *err = tj3GetErrorStr(handle);
		_last_error = err != nullptr ? String::utf8(err) : String("tj3Compress8 failed");
	}
	if (jpeg_buf != nullptr) {
		tj3Free(jpeg_buf);
	}
	tj3Free(handle);
	return out;
}
