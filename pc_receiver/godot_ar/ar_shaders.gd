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

// 三渲二关键光（由摄像头亮斑检测 + 深度反投影得到的世界坐标点光源，见 key_light_detector.gd）：
// 漫反射量化成明暗两阶（MMD 式卡通阴影），光源在模型背后时边缘叠加菲涅尔轮廓光（逆光光边）。
// key_light_count = 0 时退化为原 unshaded 平光观感。
uniform int key_light_count = 0;
uniform vec3 key_light_pos[8];
uniform vec3 key_light_color[8];      // 颜色 x 能量 已预乘
uniform float key_light_range[8];
uniform vec3 shadow_color : source_color = vec3(0.50, 0.48, 0.58); // 暗部底色（微偏蓝的灰，动画常用）
uniform float shadow_threshold = 0.15;  // NdotL 明暗分界位置
uniform float rim_threshold = 0.55;     // 轮廓光硬边阈值（fresnel x 背光 超过即出光边）
uniform float rim_power = 3.0;          // 菲涅尔指数，越大光边越窄
uniform float rim_strength = 1.2;       // 轮廓光强度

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
	if (key_light_count > 0 || env_light_count > 0) {
		vec3 wnormal = normalize((INV_VIEW_MATRIX * vec4(NORMAL, 0.0)).xyz);
		if (key_light_count > 0) {
			// 三渲二：暗部 = 基础色 x 暗部色；亮部 = 硬边两阶量化漫反射；背光侧加硬边轮廓光。
			// 色阶边界用 fwidth 做单像素抗锯齿，既保留 MMD 式锐利分界又不出锯齿。
			vec3 view_dir = normalize((INV_VIEW_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz - v_world_pos);
			float ndv = clamp(dot(wnormal, view_dir), 0.0, 1.0);
			float fresnel = pow(1.0 - ndv, rim_power);
			vec3 shade = lit * shadow_color;
			vec3 direct = vec3(0.0);
			vec3 rim = vec3(0.0);
			for (int i = 0; i < key_light_count; i++) {
				vec3 to_light = key_light_pos[i] - v_world_pos;
				float dist = length(to_light);
				to_light /= max(dist, 0.0001);
				// 线性距离衰减：只整体调光强，不像平方衰减那样把色阶洗成平滑渐变
				float atten = clamp(1.0 - dist / max(key_light_range[i], 0.01), 0.0, 1.0);
				float ndl = dot(wnormal, to_light);
				// 硬边两阶卡通漫反射（MMD 阴影边界），fwidth 抗锯齿
				float aa = fwidth(ndl) + 0.003;
				float band = smoothstep(shadow_threshold - aa, shadow_threshold + aa, ndl);
				direct += key_light_color[i] * (band * atten);
				// 硬边逆光轮廓光：光源在背后（ndl→0/负）且表面转向视线边缘时整条亮起，
				// 即模型挡住光源时边缘的一圈光边；光在正前方时 back≈0，亮面不出光边
				float back = clamp(1.0 - ndl, 0.0, 1.0);
				float rim_raw = fresnel * back;
				float raa = fwidth(rim_raw) + 0.01;
				float rim_band = smoothstep(rim_threshold - raa, rim_threshold + raa, rim_raw);
				rim += key_light_color[i] * (rim_band * atten);
			}
			lit = shade + base * direct + rim * rim_strength;
		}
		if (env_light_count > 0) {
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

// ---- 模型投影阴影：把「骨骼胶囊」在关键光下的剪影投到带深度的真实场景上 ----
// 每个背景像素按深度重建世界坐标，与「最强关键光 → 该点」线段做胶囊求交，
// 命中即把该像素向 shadow_tint 压暗。胶囊每帧由 cast_shadow_controller.gd 从
// 骨架解析（跟随蒙皮/动作），阴影因此贴合真实地板/墙面起伏（深度自适应）。
uniform int shadow_cap_count = 0;
uniform vec3 shadow_cap_a[20];
uniform vec3 shadow_cap_b[20];
uniform float shadow_cap_r[20];
uniform vec3 shadow_light_pos = vec3(0.0);
uniform float shadow_strength = 0.0;                 // 0 = 关闭
uniform vec3 shadow_tint : source_color = vec3(0.45, 0.45, 0.55);
uniform vec3 shadow_cam_pos = vec3(0.0);             // 虚拟相机世界坐标与基向量
uniform vec3 shadow_cam_right = vec3(1.0, 0.0, 0.0);
uniform vec3 shadow_cam_up = vec3(0.0, 1.0, 0.0);
uniform vec3 shadow_cam_back = vec3(0.0, 0.0, 1.0);
uniform vec2 shadow_cam_tan = vec2(1.0);             // (tan(fov/2)*aspect, tan(fov/2))
uniform vec2 shadow_depth_uv_scale = vec2(1.0, 1.0);

// 线段-线段最近距离（Ericson 5.1.9 的简化版，两端裁剪到线段内）：
// 「光源 → 背景点」线段 vs 骨骼胶囊轴线，距离 < 半径即在阴影里
float capsule_shadow_occlusion(vec3 light_pos, vec3 point) {
	float occ = 0.0;
	vec3 d1 = point - light_pos;
	float a = dot(d1, d1);
	for (int i = 0; i < shadow_cap_count; i++) {
		vec3 A = shadow_cap_a[i];
		vec3 d2 = shadow_cap_b[i] - A;
		vec3 r = light_pos - A;
		float e = dot(d2, d2);
		if (e <= 0.000001) {
			continue;
		}
		float b = dot(d1, d2);
		float f = dot(d2, r);
		float cc = dot(d1, r);
		float denom = a * e - b * b;
		float s = 0.0;
		if (denom > 0.000001) {
			s = clamp((b * f - cc * e) / denom, 0.0, 1.0);
		}
		float t = (b * s + f) / e;
		if (t < 0.0) {
			t = 0.0;
			s = clamp(-cc / a, 0.0, 1.0);
		} else if (t > 1.0) {
			t = 1.0;
			s = clamp((b - cc) / a, 0.0, 1.0);
		}
		vec3 c1 = light_pos + d1 * s;
		vec3 c2 = A + d2 * t;
		float dist = length(c1 - c2);
		float radius = shadow_cap_r[i];
		// 窄半影：半径内全影，0.9r ~ 1.5r 平滑过渡出去
		occ = max(occ, 1.0 - smoothstep(radius * 0.9, radius * 1.5, dist));
	}
	return occ;
}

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
	// 模型投影阴影：背景像素按深度重建世界点，测试「最强关键光 → 该点」是否被骨骼胶囊挡住。
	// 深度图相对屏幕的旋转/中心缩放换算与遮挡着色器一致（DepthData.transform_uv）。
	if (shadow_strength > 0.001 && shadow_cap_count > 0) {
		vec2 sduv = rotate_depth_uv(UV, depth_uv_rotation);
		sduv = (sduv - vec2(0.5)) * shadow_depth_uv_scale + vec2(0.5);
		float zd = sample_scene_depth(sduv);
		if (zd > 0.05 && zd < 10.0) {
			// z 深度（沿光轴）重建视图坐标：pv = (ndc * tan * z, -z)
			vec2 ndc = vec2(UV.x * 2.0 - 1.0, 1.0 - UV.y * 2.0);
			vec3 pv = vec3(ndc * shadow_cam_tan * zd, -zd);
			vec3 wp = shadow_cam_pos + shadow_cam_right * pv.x + shadow_cam_up * pv.y + shadow_cam_back * pv.z;
			float occ = capsule_shadow_occlusion(shadow_light_pos, wp);
			result *= mix(vec3(1.0), shadow_tint, occ * shadow_strength);
		}
	}
	COLOR = vec4(result, base.a);
}
"""
