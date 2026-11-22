class_name ARShaders
extends RefCounted

# 集中存放所有内嵌着色器源码，供遮挡 / 光照 / 景深模块引用。

# 模型深度遮挡着色器：模型片元与场景深度比较，算出连续遮挡系数 occ（0→1）；
# 完全遮挡 discard，羽化带内用 ALPHA 真透明度把模型平滑融进背后的摄像头画面
# （旧版逐像素随机抖动的「沙点」软边已移除）。含背面剔除版（默认）与双面版
# （把 render_mode 替换后使用）。
const OCCLUSION_SHADER_SRC := """
shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_always;

uniform vec4 albedo_color : source_color = vec4(1.0);
uniform sampler2D albedo_tex : source_color, filter_linear, repeat_disable;
uniform bool use_texture_alpha = false; // 贴图 alpha 参与混合（源材质声明了透明度才开，见 occlusion_manager.make_material）
uniform vec4 emission_color : source_color = vec4(0.0);
uniform float emission_energy = 1.0;
uniform bool use_emission = false;
uniform float brightness = 1.0;
uniform float albedo_boost = 1.0; // 自发光增益：>1 等比提亮该材质（Halo 辉光的真身提亮），色相不变

// 手工三渲二（MMD 风格）：不使用 Godot/PBR 光照模型，明暗 = 围绕 toon_terminator
// 的窄过渡带（MMD 是 N·L 直接采样 ramp，交界基本是硬的），阴影色相完全来自角色
// 原有的 MMD toon ramp（不再叠加亮度乘暗）。NORMAL 与 VIEW 在片元阶段均为视空间。
uniform vec3 toon_light_direction = vec3(-0.45, 0.72, 0.52); // 世界空间：朝向光源
uniform float toon_shadow_level = 0.72;   // 无 ramp 材质（金属等）的阴影亮度
uniform float toon_terminator = 0.05;     // 明暗分界位置（N·L）：0 = MMD 默认的球面正切线
uniform float toon_band_softness = 0.10;  // 明暗过渡半宽；0.5 接近旧版全程软渐变
uniform sampler2D toon_ramp : source_color, filter_linear, repeat_disable;
uniform bool has_toon_ramp = false;
uniform float toon_ramp_strength = 1.0;
uniform float toon_rim_strength = 0.10;
uniform float toon_rim_power = 3.0;
uniform vec3 toon_rim_color : source_color = vec3(0.72, 0.80, 1.0);
// 三渲二总开关：false = 回到纯 unshaded 平光（明暗只由 ambient_tint / env_light
// 染色，无 toon ramp / 轮廓光 / 自阴影），与 2026-09-26 定档的旧观感一致。
uniform bool toon_enabled = true;

// —— MMD 自己影：light-view 深度图 ——
// self_shadow_controller.gd 用正交相机从主光方向渲一张 RG 16bit 线性深度图
// （白背景 = 解码深度 1.0 = 无遮挡），每帧把纹理与光相机基广播进来。片元用
// 世界坐标反投影采样，被挡片段把明暗带压进阴影侧 = 直接落进 ramp 的阴影色
// （发丝投影上脸、躯干投影裙子的 MMD 自己影）。
uniform bool self_shadow_enabled = false;
uniform sampler2D self_shadow_tex : filter_nearest, repeat_disable;
uniform vec3 self_shadow_cam_pos = vec3(0.0);                 // 光相机世界坐标与基
uniform vec3 self_shadow_cam_right = vec3(1.0, 0.0, 0.0);
uniform vec3 self_shadow_cam_up = vec3(0.0, 1.0, 0.0);
uniform vec3 self_shadow_cam_forward = vec3(0.0, 0.0, -1.0);  // 朝向模型（-basis.z）
uniform float self_shadow_ortho = 1.7;                        // 正交视口竖向全高（米）
uniform float self_shadow_near = 1.0;
uniform float self_shadow_far = 6.0;
uniform float self_shadow_bias = 0.0015;                      // 归一化深度偏移，防自遮蔽误判
uniform float self_shadow_softness = 0.003;                   // 半影半宽（归一化深度）
uniform float self_shadow_strength = 1.0;                     // 0 关闭 → 1 全量压进阴影带

// 无实时投影的环境影响：环境色温和局部溢色继续作为柔和补光，
// 关键光源仍由 cast_shadow_controller 投到摄像头背景上。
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
	vec4 tex_color = texture(albedo_tex, UV);
	vec3 base = albedo_color.rgb * tex_color.rgb;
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
	if (toon_enabled) {
		vec3 view_normal = normalize(NORMAL);
		vec3 view_light = normalize((VIEW_MATRIX * vec4(normalize(toon_light_direction), 0.0)).xyz);
		float ndl = dot(view_normal, view_light);
		// MMD 自己影：世界坐标 → 光相机局部系。right/up 点积除以正交视口全高
		// （camera.size；half = size/2 → uv = 分量/size + 0.5），纹理 v=0 是视口
		// 顶部 → up 分量取负；深度沿 forward 线性归一化，与深度着色器的编码口径
		// 一致。视口外/深度越界视为受光。
		float self_occ = 0.0;
		if (self_shadow_enabled) {
			vec3 rel = v_world_pos - self_shadow_cam_pos;
			vec2 suv = vec2(dot(rel, self_shadow_cam_right), -dot(rel, self_shadow_cam_up))
					/ self_shadow_ortho + vec2(0.5);
			float frag_n = (dot(rel, self_shadow_cam_forward) - self_shadow_near)
					/ (self_shadow_far - self_shadow_near);
			if (suv.x > 0.0 && suv.x < 1.0 && suv.y > 0.0 && suv.y < 1.0 && frag_n > 0.0 && frag_n < 1.0) {
				// RG 双通道 16bit 解码（背景白 = (65280+255)/65535 = 1.0 受光）
				vec2 enc = texture(self_shadow_tex, suv).rg;
				float sh_n = (enc.r * 65280.0 + enc.g * 255.0) / 65535.0;
				self_occ = smoothstep(self_shadow_bias, self_shadow_bias + self_shadow_softness,
						frag_n - sh_n);
			}
		}
		// MMD 式窄明暗带：分界位置 toon_terminator（≈0 即球面正切线），过渡宽度
		// toon_band_softness；自阴影命中的片段把带压向阴影侧（strength=0 完全关掉）。
		float band = smoothstep(toon_terminator - toon_band_softness,
				toon_terminator + toon_band_softness, ndl);
		band = mix(band, min(band, 1.0 - self_occ), self_shadow_strength);
		if (has_toon_ramp) {
			// 项目里的 MMD Toon_* 贴图在下方保存了各材质的柔和阴影色，上方为受光色。
			// ramp 全量染色（MMD 语义）：阴影色相完全来自贴图，不再叠加亮度乘暗。
			vec3 ramp_color = texture(toon_ramp, vec2(0.5, 1.0 - band)).rgb;
			lit *= mix(vec3(1.0), ramp_color, toon_ramp_strength);
		} else {
			// 无 ramp 的材质（金属等）回退亮度混合
			lit *= mix(toon_shadow_level, 1.0, band);
		}
		vec3 view_dir = normalize(VIEW);
		float rim = pow(clamp(1.0 - dot(view_normal, view_dir), 0.0, 1.0), toon_rim_power);
		lit += base * toon_rim_color * rim * toon_rim_strength;
	}
	if (use_emission) {
		lit += emission_color.rgb * emission_energy;
	}
	ALBEDO = lit * brightness * albedo_boost;
	// 贴图 alpha：腮红/怒纹等表情叠层的纹理带透明背景（源材质 transparency!=0），
	// 乘进 ALPHA 才不会糊成不透明色块；不透明材质开关关闭恒为 1，避免 UV 岛
	// 边缘线性滤波采到透明 padding 出现细缝。albedo_color.a 保留源材质透明度语义。
	float tex_alpha = use_texture_alpha ? tex_color.a : 1.0;
	ALPHA = (1.0 - occ) * tex_alpha * albedo_color.a; // occ=0 且不透明材质时恒为 1
}
"""

# 背面扩张轮廓线（MMD 边线）：作为遮挡材质的 next_pass，cull_front 只画沿法线
# 膨胀壳的背面，壳体被身体深度挡住、只露出轮廓外缘一圈。宽度乘视距抵消透视
# 缩小 → 屏幕上近似恒定粗细（GGX/MMD 通行的做法）。颜色 = 该材质 albedo 压暗
#（MMD 边线取材质深色版的等效物：白发自带灰线、藏青大衣自带近黑线），含与主
# 材质一致的 AR 遮挡块：真实物体挡住模型时轮廓线一并消隐/羽化，outline_enabled
# 关闭时整片 discard（跟随 toon 总开关）。
const OUTLINE_SHADER_SRC := """
shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_always, cull_front;

uniform float outline_width = 0.0022;  // 世界宽度基准（米）
uniform float outline_ref_dist = 2.0;  // ≤该视距屏幕恒宽；超出后世界宽度固定 → 屏幕上随距离变细
// 轮廓色 = 该材质 albedo（贴图×色）× outline_darkening
uniform sampler2D albedo_tex : source_color, filter_linear, repeat_disable;
uniform vec4 albedo_color : source_color = vec4(1.0);
uniform float outline_darkening = 0.30;
uniform bool outline_enabled = true;

uniform sampler2D depth_tex : filter_linear, repeat_disable;
uniform int depth_uv_rotation = 0;
uniform vec2 depth_uv_scale = vec2(1.0, 1.0);
uniform bool occlusion_enabled = true;
uniform float occlusion_bias = 0.05;
uniform float occlusion_feather = 0.0;
uniform int depth_smooth_radius = 0;
uniform vec2 depth_texel = vec2(0.0);

varying float v_view_depth;

void vertex() {
	v_view_depth = -(MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).z;
	// 沿（蒙皮后）法线向外膨胀：≤ ref 视距时偏移随视距同比增长（屏幕恒宽，近景
	// 观感不变）；超过 ref 后偏移固定为世界宽度——屏幕上随距离自然变细（MMD 原生
	// 边线即世界宽度）。恒宽壳在嘴缝/眼窝等凹处会穿出体表形成暗斑，远距离相对
	// 五官越占越大糊成一团；随距离变细后穿出量同步缩小，小特征不再被盖住。
	float dist_scale = min(max(v_view_depth, 0.0), outline_ref_dist) / outline_ref_dist;
	VERTEX += NORMAL * outline_width * dist_scale;
}

vec2 rotate_depth_uv(vec2 uv, int rot) {
	if (rot == 1) { return vec2(uv.y, 1.0 - uv.x); }
	if (rot == 2) { return vec2(1.0 - uv.x, 1.0 - uv.y); }
	if (rot == 3) { return vec2(1.0 - uv.y, uv.x); }
	return uv;
}

// 与主遮挡材质同款：GPU 内邻域均值，平滑低分辨率深度带来的块状边界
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
	float occ = 0.0; // 遮挡系数：0 完全可见 → 1 完全被场景挡住（与主材质同口径）
	if (occlusion_enabled) {
		vec2 duv = rotate_depth_uv(SCREEN_UV, depth_uv_rotation);
		duv = (duv - vec2(0.5)) * depth_uv_scale + vec2(0.5);
		float scene_depth = sample_scene_depth(duv);
		float diff = v_view_depth - scene_depth - occlusion_bias;
		if (scene_depth > 0.01 && diff > 0.0) {
			occ = (occlusion_feather > 0.0) ? smoothstep(0.0, occlusion_feather, diff) : 1.0;
		}
	}
	if (!outline_enabled || occ >= 1.0) {
		discard;
	}
	ALBEDO = albedo_color.rgb * texture(albedo_tex, UV).rgb * outline_darkening;
	ALPHA = 1.0 - occ; // 羽化带内轮廓线随主材质一起淡出
}
"""

# 自阴影深度通道：self_shadow_controller.gd 的正交相机渲染模型孪生体（layers=4），
# 把 RG 双通道拼的 16bit 线性深度写进颜色——单通道 8bit 在 5m 跨度上台阶 ~2cm，
# 自阴影会断层。视口背景由相机 Environment 拉成白色 = 解码深度 1.0 = 无遮挡。
# cull_disabled：布料/蒙皮的绕向不一致也不影响深度剪影（深度测试保留最近面）。
const SELF_SHADOW_DEPTH_SHADER_SRC := """
shader_type spatial;
render_mode unshaded, cull_disabled;

uniform float cam_near = 1.0;
uniform float cam_far = 6.0;

varying float v_depth_n;

void vertex() {
	float vd = -(MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).z;
	v_depth_n = clamp((vd - cam_near) / (cam_far - cam_near), 0.0, 1.0);
}

void fragment() {
	float enc = v_depth_n * 65535.0;
	ALBEDO = vec3(floor(enc / 256.0) / 255.0, mod(enc, 256.0) / 255.0, 0.0);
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
// ---- bokeh 散景：亮度加权盘形采样 + max 混合。均值盘形/Gaussian 会把画面里的
// 亮源（灯/太阳/反光）抹平成灰雾；真实镜头散焦时高光保持能量、撑成边缘清晰的
// 亮盘。lum 超过 threshold 的采样点权重按 gain 放大；max 再把小而亮的点源撑成
// 完整圆盘。bokeh_mix=0 退化回旧均值盘形（对比调参用）。
uniform float bokeh_mix = 1.0;         // 0=旧均值盘形 1=全 bokeh
uniform float bokeh_gain = 2.0;        // 高光采样权重放大系数
uniform float bokeh_threshold = 0.5;   // 视为「高光」的亮度下限（0~1）
uniform float bokeh_max_gain = 0.85;   // max 混合的最亮采样保留比例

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
		// bokeh 盘形采样（黄金角螺旋 + 逐像素抖动）：亮度加权 + max 混合，见
		// bokeh uniform 注释。plain 路径保留旧均值盘形，bokeh_mix 介于其间。
		vec2 radius_uv = blur_px * blur_texel;
		float jitter = hash12(FRAGCOORD.xy) * 6.2831853;
		vec3 plain_acc = base.rgb;
		vec3 w_acc = base.rgb;
		float w_sum = 1.0;
		vec3 maxc = base.rgb;
		for (int i = 1; i <= 16; i++) {
			float fi = float(i) / 16.0;
			float ang = float(i) * 2.39996323 + jitter;
			vec2 off = vec2(cos(ang), sin(ang)) * sqrt(fi) * radius_uv;
			vec3 tap = texture(TEXTURE, UV + off).rgb;
			plain_acc += tap;
			float lum = dot(tap, vec3(0.299, 0.587, 0.114));
			float w = 1.0 + bokeh_gain * max(lum - bokeh_threshold, 0.0);
			w_acc += tap * w;
			w_sum += w;
			maxc = max(maxc, tap);
		}
		vec3 avg = plain_acc / 17.0;
		vec3 bokeh = w_acc / w_sum;
		bokeh = max(bokeh, maxc * bokeh_max_gain);
		result = mix(avg, bokeh, bokeh_mix);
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

# 模型图层景深（DOF）着色器：模型渲染在透明 SubViewport 里、以 TextureRect 合成到
# 背景上，此前不参与景深恒定清晰。本材质挂在模型层显示节点上：对每个模型像素求
# 「视线射线与骨骼胶囊的最近命中深度」（胶囊与虚拟相机基和背景投影阴影共用同一套
# uniform，CPU 每帧解析骨架写入），比对焦面远出近场清晰容差的身体部分按弥散圆做
# 盘形模糊——对焦距离就是模型最近表面，所以模糊只落在更远的部位（镜头贴近时的
# 躯干/腿脚、伸向镜头的手反衬出的身体），与背景虚化出自同一套对焦逻辑。
# 射线未命中胶囊（模型体积外，如游离发丝）按清晰处理，避免整屏最大模糊污染边缘。
const MODEL_DOF_SHADER_SRC := """
shader_type canvas_item;

uniform float focus_distance = 0.0;
uniform float dof_amount = 0.0;
uniform float blur_strength = 5.0;
uniform float max_blur_px = 20.0;
uniform float near_sharp_margin = 0.5;
uniform vec2 blur_texel = vec2(0.0);   // 画布像素 → 模型视口 UV（= 1/视口分辨率）
// bokeh（与背景同款）：亮度加权 + max 混合；预乘 alpha 域做加权/max，输出前
// 再除回覆盖率。Halo 等亮部件散焦后撑成亮盘而不是灰雾。
uniform float bokeh_mix = 1.0;
uniform float bokeh_gain = 2.0;
uniform float bokeh_threshold = 0.5;
uniform float bokeh_max_gain = 0.85;

// 与背景投影阴影共用：骨骼胶囊（世界坐标）+ 虚拟相机基（cast_shadow_controller 每帧写入）
uniform int shadow_cap_count = 0;
uniform vec3 shadow_cap_a[20];
uniform vec3 shadow_cap_b[20];
uniform float shadow_cap_r[20];
uniform vec3 shadow_cam_pos = vec3(0.0);
uniform vec3 shadow_cam_right = vec3(1.0, 0.0, 0.0);
uniform vec3 shadow_cam_up = vec3(0.0, 1.0, 0.0);
uniform vec3 shadow_cam_back = vec3(0.0, 0.0, 1.0);
uniform vec2 shadow_cam_tan = vec2(1.0);

float hash12(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

// 视线射线 vs 全部骨骼胶囊的最近命中距离（无命中返回大数），与
// dof_controller._ray_capsules_min_hit 同一算法（Ericson 5.1.9 的半线段简化）
float ray_capsules_min_hit(vec3 origin, vec3 dir) {
	float best = 1e9;
	for (int i = 0; i < shadow_cap_count; i++) {
		vec3 a = shadow_cap_a[i];
		vec3 b = shadow_cap_b[i];
		vec3 v = b - a;
		float vv = dot(v, v);
		if (vv <= 0.000001) {
			continue;
		}
		// 胶囊两端都在射线反方向 → 整条胶囊在身后，跳过
		if (dot(a - origin, dir) <= 0.0 && dot(b - origin, dir) <= 0.0) {
			continue;
		}
		vec3 w = origin - a;
		float dv = dot(dir, v);
		float dw = dot(dir, w);
		float vw = dot(v, w);
		float s = 0.0;
		float denom = vv - dv * dv;
		if (denom > 0.000001) {
			s = clamp((vw - dw * dv) / denom, 0.0, 1.0);
		} else {
			s = clamp(vw / vv, 0.0, 1.0);
		}
		float t = dv * s - dw;
		if (t < 0.0) {
			t = 0.0;
			s = clamp((vw + t * dv) / vv, 0.0, 1.0);
		}
		vec3 diff = origin + dir * t - (a + v * s);
		float r2 = shadow_cap_r[i] * shadow_cap_r[i];
		float d2 = dot(diff, diff);
		if (d2 >= r2) {
			continue;
		}
		float hit_t = t - sqrt(r2 - d2);
		if (hit_t < 0.0) {
			hit_t = 0.01;  // 相机在胶囊内部：表面就在眼前
		}
		best = min(best, hit_t);
	}
	return best;
}

void fragment() {
	vec4 base = texture(TEXTURE, UV);
	float blur_px = 0.0;
	if (dof_amount > 0.001 && focus_distance > 0.02 && shadow_cap_count > 0) {
		// 模型层 UV 覆盖整个视口（无裁剪），直接重建该像素的视线方向
		vec2 ndc = vec2(UV.x * 2.0 - 1.0, 1.0 - UV.y * 2.0);
		vec3 dir = normalize(shadow_cam_right * (ndc.x * shadow_cam_tan.x)
				+ shadow_cam_up * (ndc.y * shadow_cam_tan.y) - shadow_cam_back);
		float model_depth = ray_capsules_min_hit(shadow_cam_pos, dir);
		if (model_depth < 1e8 && model_depth > focus_distance + near_sharp_margin) {
			float coc = 1.0 / focus_distance - 1.0 / model_depth;
			// 近场清晰容差与背景一致：容差内清晰，之后一个容差带宽度渐入全强度
			float sharp_until = focus_distance + near_sharp_margin;
			float fade = smoothstep(sharp_until, sharp_until + near_sharp_margin, model_depth);
			blur_px = clamp(coc * blur_strength, 0.0, max_blur_px) * fade * dof_amount;
		}
	}
	if (blur_px > 0.5) {
		// 预乘 alpha bokeh 盘形模糊（黄金角螺旋 + 逐像素抖动，与背景同款：
		// 亮度加权 + max 混合）：rgb 先乘 alpha 再做加权平均，alpha=0 的透明
		// 纹素不把颜色拖黑；输出 rgb = 可见纹素均值、alpha = 覆盖率，失焦边缘
		// 以半透明直接融进背景，不发黑。bokeh_mix=0 退化回旧均值盘形。
		vec2 radius_uv = blur_px * blur_texel;
		float jitter = hash12(FRAGCOORD.xy) * 6.2831853;
		vec3 plain_rgb = base.rgb * base.a;
		float plain_a = base.a;
		vec3 w_rgb = base.rgb * base.a;
		float w_a = base.a;
		float w_sum = 1.0;
		vec3 max_rgb = base.rgb * base.a;
		float max_a = base.a;
		for (int i = 1; i <= 16; i++) {
			float fi = float(i) / 16.0;
			float ang = float(i) * 2.39996323 + jitter;
			vec2 off = vec2(cos(ang), sin(ang)) * sqrt(fi) * radius_uv;
			vec4 c = texture(TEXTURE, UV + off);
			plain_rgb += c.rgb * c.a;
			plain_a += c.a;
			float lum = dot(c.rgb, vec3(0.299, 0.587, 0.114)) * c.a;
			float w = 1.0 + bokeh_gain * max(lum - bokeh_threshold, 0.0);
			w_rgb += c.rgb * c.a * w;
			w_a += c.a * w;
			w_sum += w;
			max_rgb = max(max_rgb, c.rgb * c.a);
			max_a = max(max_a, c.a);
		}
		vec3 avg_rgb = plain_rgb / 17.0;
		float avg_a = plain_a / 17.0;
		vec3 bk_rgb = w_rgb / max(w_sum, 0.0001);
		float bk_a = w_a / max(w_sum, 0.0001);
		bk_rgb = max(bk_rgb, max_rgb * bokeh_max_gain);
		bk_a = max(bk_a, max_a);
		float out_a = mix(avg_a, bk_a, bokeh_mix);
		vec3 out_rgb = mix(avg_rgb, bk_rgb, bokeh_mix) / max(out_a, 0.0001);
		COLOR = vec4(out_rgb, out_a);
	} else {
		COLOR = base;
	}
}
"""

# Halo 辉光合成着色器：把掩码视口渲染出的 Halo 纯色剪影做同心环盘形模糊，以加法
# 混合叠在摄像头背景之上、模型层之下（模型不透明像素盖住光晕 → 模型遮挡辉光）。
# 为什么放合成层而不是 Environment 辉光：模型渲染在透明
# SubViewport 里（gl_compatibility），辉光虽然能在视口内生成，但扩散到 alpha=0
# 区域的加色会被 alpha 混合丢弃——光晕永远出不了模型剪影。掩码本身就是光色
# （纯色遮挡材质渲染的 Halo 剪影），模糊即衰减、rgb 即颜色。
const HALO_GLOW_SHADER_SRC := """
shader_type canvas_item;
render_mode blend_add;

uniform float intensity = 1.2;   // 光晕总亮度
uniform float radius = 0.045;    // 光晕扩散半径（屏幕 UV，0.045 ≈ 屏高 4.5%）
uniform float alpha_mode = 0.0;  // 0 = 实况（alpha 无用，合成不透明）；1 = 双通道
                                 // 导出 FG 透明底：rgb 出满亮度光晕色、alpha 出
                                 // 覆盖率——加法混合的预乘 rgb 存进 straight-alpha
                                 // 文件后，PR 正常合成会把背景压出一圈黑斑

float hash12(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

void fragment() {
	// TEXTURE 即叠加层 TextureRect 的纹理（掩码视口画面）；自定义 sampler 若忘绑
	// 会静默采样到白色，故必须用内建 TEXTURE
	vec3 acc = texture(TEXTURE, UV).rgb;
	// 同心环盘形核（4 环 × 8 向）：环间错开半格 + 逐像素抖动打散环状/放射残纹
	// （稀疏黄金角螺旋在环状细剪影上会拉出旋臂条纹）。加 0.5 常量偏移进一步去相关
	float jitter = hash12(FRAGCOORD.xy) * 6.2831853 + 0.5;
	for (int ring = 0; ring < 4; ring++) {
		float rad = (float(ring) + 0.5) / 4.0 * radius;
		for (int s = 0; s < 8; s++) {
			float a = (float(s) + float(ring) * 0.5) * 0.7853982 + jitter;
			vec2 off = vec2(cos(a), sin(a)) * rad;
			acc += texture(TEXTURE, UV + off).rgb;
		}
	}
	// alpha = 光晕覆盖率（亮→不透明）：实况合成不透明用不到它；双通道导出的
	// FG 透明底抓帧靠它把空区保持 a=0（此前硬编码 1.0 会把整帧刷成不透明）
	vec3 glow = acc / 33.0 * intensity;
	if (alpha_mode > 0.5) {
		// FG 模式：rgb 出满亮度光晕色（方向保持、不随 a 衰减），a = 覆盖率。
		// 若 rgb 保持加法混合的预乘值，PR 的 straight-alpha 合成会再乘一次 a
		// 并把背景压出黑斑（光晕周围一圈暗块）。
		float m = clamp(max(max(glow.r, glow.g), glow.b), 0.0, 1.0);
		COLOR = vec4(glow / max(m, 0.0001), m);
	} else {
		COLOR = vec4(glow, 1.0);
	}
}
"""

# 双通道导出（--split-channels）专用：影子承接板。挂在模型视口地面贴片下的
# 一片水平平面，把 cast_shadow_controller 的骨骼胶囊投影阴影以透明 alpha 画进
# 模型层——背景通道在 BG 抓帧时清零胶囊计数不再烤阴影，影子随模型通道走，
# PR 稳定背景后影子仍贴在模型脚下。数学与 BG_DOF 的投影阴影段同款：
# 「光源 → 承接点」线段 vs 胶囊轴线求交（Ericson 5.1.9 简化版）。
const CATCHER_SHADOW_SHADER_SRC := """
shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_never, cull_disabled, shadows_disabled, specular_disabled;

uniform int shadow_cap_count = 0;
uniform vec3 shadow_cap_a[20];
uniform vec3 shadow_cap_b[20];
uniform float shadow_cap_r[20];
uniform vec3 shadow_light_pos = vec3(0.0);
uniform float shadow_strength = 0.0;
uniform vec3 shadow_tint : source_color = vec3(0.45, 0.45, 0.55);
varying vec3 v_world_pos;

void vertex() {
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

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
		occ = max(occ, 1.0 - smoothstep(radius * 0.9, radius * 1.5, dist));
	}
	return occ;
}

void fragment() {
	float occ = 0.0;
	if (shadow_strength > 0.001 && shadow_cap_count > 0) {
		occ = capsule_shadow_occlusion(shadow_light_pos, v_world_pos);
	}
	// 与背景压暗等效：bg 是 result *= mix(1, tint, occ·strength)。alpha 合成
	// 无法逐通道匹配乘法压暗，用「黑色 + a = occ·strength·(1−tint 亮度)」
	// 近似（tint 0.45/0.45/0.55 → 系数 0.55），视觉一致
	ALBEDO = vec3(0.0);
	ALPHA = clamp(occ * shadow_strength, 0.0, 1.0) * (1.0 - dot(shadow_tint, vec3(0.333)));
}
"""
