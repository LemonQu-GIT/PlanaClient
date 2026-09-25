class_name ARShaders
extends RefCounted

# 集中存放所有内嵌着色器源码，供遮挡 / 阴影 / 景深模块引用。

# 模型深度遮挡着色器：模型片元与场景深度比较，算出连续遮挡系数 occ（0→1）；
# 完全遮挡 discard，羽化带内用 ALPHA 真透明度把模型平滑融进背后的摄像头画面
# （旧版逐像素随机抖动的「沙点」软边已移除）。含背面剔除版（默认）与双面版
# （把 render_mode 替换后使用）。
const OCCLUSION_SHADER_SRC := """
shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_always;

uniform vec4 albedo_color : source_color = vec4(1.0);
uniform sampler2D albedo_tex : source_color, filter_linear, repeat_disable;
uniform vec4 emission_color : source_color = vec4(0.0);
uniform float emission_energy = 1.0;
uniform bool use_emission = false;
uniform float brightness = 1.0;

// 无阴影环境光影响：保持 unshaded 观感（无投影、无明暗阴影），只叠加环境对颜色的间接影响。
// ambient_tint：全局色温染色（暖灯/冷灯），整体乘到 albedo 上；
// env_light_*：局部溢色点光源（如被灯光照亮的绿植向模型靠近一侧漫射绿色），
//   按世界法线做软包裹漫射 + 距离衰减，乘 albedo 叠加，模拟 GI 弹色。
uniform vec3 ambient_tint : source_color = vec3(1.0);
uniform int env_light_count = 0;
uniform vec3 env_light_pos[8];
uniform vec3 env_light_color[8];      // 颜色 x 能量 已预乘
uniform float env_light_range[8];
uniform float env_light_softness = 0.6; // wrap 程度：越大朝向过渡越柔，背光侧也保留少量染色

uniform sampler2D depth_tex : filter_linear, repeat_disable;
uniform int depth_uv_rotation = 0;
uniform vec2 depth_uv_scale = vec2(1.0, 1.0);
uniform bool occlusion_enabled = true;
uniform float occlusion_bias = 0.05;
uniform float occlusion_feather = 0.0;
uniform int depth_smooth_radius = 0;
uniform vec2 depth_texel = vec2(0.0);

varying float v_view_depth;
varying vec3 v_world_pos;

void vertex() {
	v_view_depth = -(MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).z;
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

vec2 rotate_depth_uv(vec2 uv, int rot) {
	if (rot == 1) { return vec2(uv.y, 1.0 - uv.x); }
	if (rot == 2) { return vec2(1.0 - uv.x, 1.0 - uv.y); }
	if (rot == 3) { return vec2(1.0 - uv.y, uv.x); }
	return uv;
}

// 在 GPU 内对深度做邻域均值，平滑低分辨率深度带来的块状边界（避免 CPU 每帧遍历整图）
float sample_scene_depth(vec2 duv) {
	if (depth_smooth_radius <= 0) {
		return texture(depth_tex, duv).r;
	}
	int r = depth_smooth_radius;
	float acc = 0.0;
	float n = 0.0;
	for (int dy = -2; dy <= 2; dy++) {
		for (int dx = -2; dx <= 2; dx++) {
			if (abs(dx) <= r && abs(dy) <= r) {
				float d = texture(depth_tex, duv + vec2(float(dx), float(dy)) * depth_texel).r;
				if (d > 0.01) {
					acc += d;
					n += 1.0;
				}
			}
		}
	}
	if (n > 0.5) {
		return acc / n;
	}
	return texture(depth_tex, duv).r;
}

void fragment() {
	float occ = 0.0; // 遮挡系数：0 完全可见 → 1 完全被场景挡住
	if (occlusion_enabled) {
		vec2 duv = rotate_depth_uv(SCREEN_UV, depth_uv_rotation);
		duv = (duv - vec2(0.5)) * depth_uv_scale + vec2(0.5);
		float scene_depth = sample_scene_depth(duv);
		float diff = v_view_depth - scene_depth - occlusion_bias;
		if (scene_depth > 0.01 && diff > 0.0) {
			// 真透明度羽化：羽化带内 occ 由 smoothstep 从 0 平滑升到 1，模型经
			// ALPHA 混合平滑融进背后合成好的摄像头画面；feather=0 时 occ=1，
			// 保持与旧版一致的硬边 discard。
			occ = (occlusion_feather > 0.0) ? smoothstep(0.0, occlusion_feather, diff) : 1.0;
			if (occ >= 1.0) {
				discard; // 完全遮挡直接丢弃，省掉透明混合
			}
		}
	}
	vec3 base = albedo_color.rgb * texture(albedo_tex, UV).rgb;
	vec3 lit = base * ambient_tint;
	if (env_light_count > 0) {
		vec3 wnormal = normalize((INV_VIEW_MATRIX * vec4(NORMAL, 0.0)).xyz);
		vec3 bounce = vec3(0.0);
		for (int i = 0; i < env_light_count; i++) {
			vec3 to_light = env_light_pos[i] - v_world_pos;
			float dist = length(to_light);
			to_light /= max(dist, 0.0001);
			// 距离衰减与 Godot OmniLight 一致：(1 - d/range)^2，范围外无贡献
			float atten = clamp(1.0 - dist / max(env_light_range[i], 0.01), 0.0, 1.0);
			atten *= atten;
			// 软包裹漫射：不投影，仅按朝向给侧面渐变染色，背光侧也保留少量影响
			float ndl = dot(wnormal, to_light);
			float wrap = clamp((ndl + env_light_softness) / (1.0 + env_light_softness), 0.0, 1.0);
			bounce += env_light_color[i] * (wrap * atten);
		}
		lit += base * bounce;
	}
	if (use_emission) {
		lit += emission_color.rgb * emission_energy;
	}
	ALBEDO = lit * brightness;
	ALPHA = 1.0 - occ; // 羽化带内的真透明度；occ=0 时恒为 1，观感与不透明一致
}
"""

# 地面软阴影着色器：中心不透明、向边缘逐渐透明，形成淡阴影
const GROUND_SHADOW_SHADER := """
shader_type spatial;
render_mode unshaded, blend_mix, cull_disabled;

uniform float opacity = 0.18;
uniform vec2 softness = vec2(0.2, 0.5);

void fragment() {
	float d = distance(UV, vec2(0.5, 0.5));
	float a = smoothstep(softness.x, softness.y, d);
	ALBEDO = vec3(0.0);
	ALPHA = (1.0 - a) * opacity;
}
"""

# 摄像头背景景深（DOF）模拟着色器：真实手机镜头对焦在近处时背景会虚化，但 ARKit 不提供
# 对焦控制（AVCaptureDevice 的手动对焦只对自建采集会话有效），因此用深度图在
# Godot 侧模拟：对焦距离 = 沿视线发射采样射线、与模型「骨骼胶囊」解析求交得到的
# 表面距离——背对模型或视线偏离模型时无命中，景深随之关闭。弥散圆 CoC = 1/对焦
# 距离 - 1/场景深度，只有比对焦面更远的背景才虚化，镜头越贴近模型表面对焦距离
# 越小、背景虚化越强。
const BG_DOF_SHADER_SRC := """
shader_type canvas_item;

// 相机背景景深：CPU 侧算好对焦距离 focus_distance（摄像机到视野内模型表面）与
// 景深总量 dof_amount（模型不可见时淡出），每个背景像素按其真实深度计算弥散圆
// 并做盘形采样模糊。
uniform sampler2D depth_tex : filter_linear, repeat_disable;
uniform vec2 depth_texel = vec2(0.0, 0.0);
uniform int depth_uv_rotation = 1;
uniform float focus_distance = 0.0;
uniform float dof_amount = 0.0;
uniform float blur_strength = 5.0;
uniform float max_blur_px = 20.0;
uniform float near_sharp_margin = 0.5;
uniform vec2 blur_texel = vec2(0.00104166667, 0.00078125);

vec2 rotate_depth_uv(vec2 uv, int rot) {
	if (rot == 1) { return vec2(uv.y, 1.0 - uv.x); }
	if (rot == 2) { return vec2(1.0 - uv.x, 1.0 - uv.y); }
	if (rot == 3) { return vec2(1.0 - uv.y, uv.x); }
	return uv;
}

float hash12(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

// 3x3 邻域均值（跳过无效值），抑制深度噪声让模糊半径更平稳
float sample_scene_depth(vec2 duv) {
	float acc = 0.0;
	float n = 0.0;
	for (int dy = -1; dy <= 1; dy++) {
		for (int dx = -1; dx <= 1; dx++) {
			float d = texture(depth_tex, duv + vec2(float(dx), float(dy)) * depth_texel).r;
			if (d > 0.01) {
				acc += d;
				n += 1.0;
			}
		}
	}
	if (n > 0.5) {
		return acc / n;
	}
	return 0.0;
}

void fragment() {
	vec4 base = texture(TEXTURE, UV);
	float blur_px = 0.0;
	// 阈值 0.02 必须小于 GDScript 侧的 DOF_MIN_FOCUS(0.05)：对焦距离被钳制在
	// 下限时 float32 下 focus_distance 可能正好等于 0.05，若用 > 0.05 判断，
	// 贴近模型时模糊会因浮点相等而突然消失。
	if (dof_amount > 0.001 && focus_distance > 0.02) {
		// 相机图（竖屏）与深度图（横屏传感器朝向）逐像素对齐，只差一个旋转
		vec2 duv = rotate_depth_uv(UV, depth_uv_rotation);
		float scene_depth = sample_scene_depth(duv);
		if (scene_depth > focus_distance) {
			float coc = 1.0 / focus_distance - 1.0 / scene_depth;
			// 近场清晰容差：对焦面 ~ 对焦面+容差内完全清晰（略比对焦面远的近物，
			// 如伸到模型旁的手），之后一个容差带宽度内平滑渐入到全强度虚化，
			// 避免容差边界处模糊突然跳变。
			float sharp_until = focus_distance + near_sharp_margin;
			float near_fade = smoothstep(sharp_until, sharp_until + near_sharp_margin, scene_depth);
			blur_px = clamp(coc * blur_strength, 0.0, max_blur_px) * near_fade * dof_amount;
		}
	}
	vec3 result = base.rgb;
	if (blur_px > 0.5) {
		// 黄金角螺旋 + 逐像素抖动：用少量采样点覆盖大半径圆盘，避免环形伪影
		vec2 radius_uv = blur_px * blur_texel;
		float jitter = hash12(FRAGCOORD.xy) * 6.2831853;
		vec3 acc = base.rgb;
		for (int i = 1; i <= 16; i++) {
			float fi = float(i) / 16.0;
			float ang = float(i) * 2.39996323 + jitter;
			vec2 off = vec2(cos(ang), sin(ang)) * sqrt(fi) * radius_uv;
			acc += texture(TEXTURE, UV + off).rgb;
		}
		result = acc / 17.0;
	}
	COLOR = vec4(result, base.a);
}
"""
