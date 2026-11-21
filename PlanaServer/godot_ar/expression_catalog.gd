class_name ExpressionCatalog
## Plana 模型（scene.glb 全部网格）形态键目录 —— 139 个键名（跨网格并集）。
##
## 值域：blend 值 v ∈ [0,1]（0 = 原样，1 = 完全变形；>1 会夸张失真）。
## max_delta = 满强度(1.0)时该键的最大顶点位移（米，跨网格取最大），越大动作越明显；
## 0 = 空壳键（mmd_tools 历史遗留，本模型无顶点效果，设置无害）。
## on = 键真正生效的网格（Godot 里 MeshInstance3D 的名字）。
##
## 用法：character_controller.set_expression("なごみ", 0.5)

const KEYS := [
	{"name": "expr fade 1", "max_delta": 0.13676, "on": "Face", "note": "表情淡入 1（整体轻混）"},
	{"name": "expr fade 2", "max_delta": 0.13676, "on": "Face", "note": "表情淡入 2"},
	{"name": "mmd_sdef_r0", "max_delta": 0.12992, "on": "nude body", "note": "SDEF 技术键 r0（mmd_tools 残留，勿驱动）"},
	{"name": "ﾍｲﾛｰCｼｪｲﾌﾟ", "max_delta": 0.11014, "on": "Halo", "note": "Halo 形状 C"},
	{"name": "ﾍｲﾛｰDｼｪｲﾌﾟ", "max_delta": 0.10959, "on": "Halo", "note": "Halo 形状 D"},
	{"name": "ﾍｲﾛｰBｼｪｲﾌﾟ", "max_delta": 0.10362, "on": "Halo", "note": "Halo 形状 B"},
	{"name": "ﾍｲﾛｰEｼｪｲﾌﾟ", "max_delta": 0.09981, "on": "Halo", "note": "Halo 形状 E"},
	{"name": "expr angry 1", "max_delta": 0.09766, "on": "Face", "note": "生气眉 1（怒纹）"},
	{"name": "Blush 1", "max_delta": 0.08969, "on": "Face", "note": "脸红 1（浅）"},
	{"name": "Blush 2", "max_delta": 0.08067, "on": "Face", "note": "脸红 2（深）"},
	{"name": "Glasses 2", "max_delta": 0.08046, "on": "Face", "note": "眼镜形态 2"},
	{"name": "Glasses 1", "max_delta": 0.08005, "on": "Face", "note": "眼镜形态 1"},
	{"name": "はぅ", "max_delta": 0.07541, "on": "Face", "note": "委屈嘴（嘴角下撇）"},
	{"name": "はちゅ目", "max_delta": 0.07541, "on": "Face", "note": "><眼（眯成弯缝）"},
	{"name": "はちゅ目横潰れ", "max_delta": 0.07541, "on": "Face", "note": "><眼横向压扁"},
	{"name": "はちゅ目縦潰れ", "max_delta": 0.07541, "on": "Face", "note": "><眼纵向压扁"},
	{"name": "混乱", "max_delta": 0.07541, "on": "Face", "note": "混乱眼（错乱视线）"},
	{"name": "恐ろしい子！", "max_delta": 0.06623, "on": "Face,eye L,eye R", "note": "“好可怕的孩子”（额前黑发贴脸）"},
	{"name": "expr wet 2", "max_delta": 0.06589, "on": "Face", "note": "眼睛湿润 2"},
	{"name": "ぐるぐる目", "max_delta": 0.06529, "on": "Face,eye L,eye R", "note": "晕圈眼（眼中圈圈）"},
	{"name": "しいたけ", "max_delta": 0.06500, "on": "eye L,eye R", "note": "瞳孔香菇（瞳孔缩成一点）"},
	{"name": "ハイライト消し", "max_delta": 0.06500, "on": "eye L,eye R", "note": "眼高光消除"},
	{"name": "star eyes", "max_delta": 0.06333, "on": "star eyes L,star eyes R", "note": "星形眼（星星高光）✔"},
	{"name": "expr wet 1", "max_delta": 0.06263, "on": "Face", "note": "眼睛湿润 1（高光层）"},
	{"name": "tears", "max_delta": 0.06120, "on": "Face", "note": "眼泪（大颗）"},
	{"name": "歯ON", "max_delta": 0.06056, "on": "Face", "note": "显示牙齿（张嘴露出）"},
	{"name": "瞳孔1消し", "max_delta": 0.06045, "on": "eye L,eye R", "note": "瞳孔纹理 1 消除"},
	{"name": "瞳孔2消し", "max_delta": 0.06025, "on": "eye L,eye R", "note": "瞳孔纹理 2 消除"},
	{"name": "expr angry 2", "max_delta": 0.05884, "on": "Face", "note": "生气眉 2"},
	{"name": "expr wet 4", "max_delta": 0.05436, "on": "Face", "note": "眼睛湿润 4"},
	{"name": "expr wet 3", "max_delta": 0.04870, "on": "Face", "note": "眼睛湿润 3"},
	{"name": "mmd_sdef_r1", "max_delta": 0.04398, "on": "nude body", "note": "SDEF 技术键 r1（mmd_tools 残留，勿驱动）"},
	{"name": "まばたき", "max_delta": 0.04209, "on": "Face,shirt", "note": "闭眼/眨眼（character_controller 已在用）"},
	{"name": "ウィンク２", "max_delta": 0.04209, "on": "Face", "note": "下眼睑眨眼（左，下睑上抬）"},
	{"name": "ウィンク２右", "max_delta": 0.04209, "on": "Face", "note": "下眼睑眨眼（右）"},
	{"name": "上", "max_delta": 0.04029, "on": "brows", "note": "眉位-上移"},
	{"name": "上右", "max_delta": 0.04029, "on": "brows", "note": "眉位-上移·右"},
	{"name": "上左", "max_delta": 0.04029, "on": "brows", "note": "眉位-上移·左"},
	{"name": "なごみ", "max_delta": 0.02281, "on": "Face", "note": "微笑（眉眼柔和下压）"},
	{"name": "下", "max_delta": 0.02014, "on": "brows", "note": "眉位-下移"},
	{"name": "下右", "max_delta": 0.02014, "on": "brows", "note": "眉位-下移·右"},
	{"name": "離れる", "max_delta": 0.02014, "on": "brows", "note": "眉距-分开"},
	{"name": "離れる右", "max_delta": 0.02014, "on": "brows", "note": "眉距-分开·右"},
	{"name": "離れる左", "max_delta": 0.02014, "on": "brows", "note": "眉距-分开·左"},
	{"name": "下左", "max_delta": 0.02014, "on": "brows", "note": "眉位-下移·左"},
	{"name": "mmd_sdef_c", "max_delta": 0.01874, "on": "nude body", "note": "SDEF 技术键 c（mmd_tools 残留，勿驱动）"},
	{"name": "瞳小", "max_delta": 0.01641, "on": "Face,eye L,eye R", "note": "瞳孔缩小"},
	{"name": "ウィンク", "max_delta": 0.01616, "on": "Face", "note": "挤左眼（单眼眨）"},
	{"name": "ウィンク右", "max_delta": 0.01616, "on": "Face", "note": "挤右眼（单眼眨）"},
	{"name": "笑い", "max_delta": 0.01616, "on": "Face", "note": "笑（眼睛眯起+嘴张开）"},
	{"name": "困る", "max_delta": 0.01556, "on": "brows", "note": "眉形-为难"},
	{"name": "困る右", "max_delta": 0.01556, "on": "brows", "note": "眉形-为难·右"},
	{"name": "困る左", "max_delta": 0.01556, "on": "brows", "note": "眉形-为难·左"},
	{"name": "怒り", "max_delta": 0.01488, "on": "brows", "note": "眉形-生气"},
	{"name": "怒り右", "max_delta": 0.01488, "on": "brows", "note": "眉形-生气·右"},
	{"name": "怒り左", "max_delta": 0.01488, "on": "brows", "note": "眉形-生气·左"},
	{"name": "困る2", "max_delta": 0.01437, "on": "brows", "note": "眉形-为难 2"},
	{"name": "困る2右", "max_delta": 0.01437, "on": "brows", "note": "眉形-为难 2·右"},
	{"name": "困る2左", "max_delta": 0.01437, "on": "brows", "note": "眉形-为难 2·左"},
	{"name": "怒り2", "max_delta": 0.01306, "on": "brows", "note": "眉形-生气 2"},
	{"name": "怒り2右", "max_delta": 0.01306, "on": "brows", "note": "眉形-生气 2·右"},
	{"name": "怒り2左", "max_delta": 0.01306, "on": "brows", "note": "眉形-生气 2·左"},
	{"name": "じと", "max_delta": 0.01295, "on": "brows", "note": "眉形-嫌弃"},
	{"name": "じと右", "max_delta": 0.01295, "on": "brows", "note": "眉形-嫌弃·右"},
	{"name": "じと左", "max_delta": 0.01295, "on": "brows", "note": "眉形-嫌弃·左"},
	{"name": "びっくり", "max_delta": 0.01233, "on": "Face", "note": "吃惊（眼睁大）"},
	{"name": "じと目", "max_delta": 0.01136, "on": "Face", "note": "半睁眼（不悦/嫌弃）"},
	{"name": "ω□", "max_delta": 0.01103, "on": "Face", "note": "ω 嘴张开"},
	{"name": "近づく", "max_delta": 0.01007, "on": "brows", "note": "眉距-靠拢/皱眉"},
	{"name": "近づく右", "max_delta": 0.01007, "on": "brows", "note": "眉距-靠拢/皱眉·右"},
	{"name": "近づく左", "max_delta": 0.01007, "on": "brows", "note": "眉距-靠拢/皱眉·左"},
	{"name": "こっちみんな", "max_delta": 0.00901, "on": "Face,eye L,eye R,star eyes L,star eyes R", "note": "视线看向观众（瞳孔偏移）"},
	{"name": "え", "max_delta": 0.00834, "on": "Face", "note": "口型 え（扁嘴）"},
	{"name": "ワ", "max_delta": 0.00834, "on": "Face", "note": "口型 ワ（大张嘴）"},
	{"name": "涙拡大", "max_delta": 0.00719, "on": "Face", "note": "泪珠放大"},
	{"name": "口横広げ", "max_delta": 0.00693, "on": "Face", "note": "嘴横向拉宽"},
	{"name": "お", "max_delta": 0.00635, "on": "Face", "note": "口型 お（圆嘴）"},
	{"name": "う", "max_delta": 0.00561, "on": "Face", "note": "口型 う（噘嘴）"},
	{"name": "前", "max_delta": 0.00504, "on": "brows", "note": "眉位-前伸（贴近眼睛）"},
	{"name": "前右", "max_delta": 0.00504, "on": "brows", "note": "眉位-前伸（贴近眼睛）·右"},
	{"name": "前左", "max_delta": 0.00504, "on": "brows", "note": "眉位-前伸（贴近眼睛）·左"},
	{"name": "真面目", "max_delta": 0.00502, "on": "brows", "note": "眉形-认真"},
	{"name": "真面目右", "max_delta": 0.00502, "on": "brows", "note": "眉形-认真·右"},
	{"name": "真面目左", "max_delta": 0.00502, "on": "brows", "note": "眉形-认真·左"},
	{"name": "あ", "max_delta": 0.00475, "on": "Face", "note": "口型 あ（张嘴）"},
	{"name": "口横縮め", "max_delta": 0.00306, "on": "Face", "note": "嘴横向缩窄"},
	{"name": "口角下げ", "max_delta": 0.00281, "on": "Face", "note": "双侧嘴角下拉"},
	{"name": "にやり", "max_delta": 0.00224, "on": "Face", "note": "左侧咧嘴笑"},
	{"name": "にやり右", "max_delta": 0.00224, "on": "Face", "note": "右侧咧嘴笑"},
	{"name": "口角上げ", "max_delta": 0.00224, "on": "Face", "note": "双侧嘴角上抬"},
	{"name": "オッパイ大", "max_delta": 0.00205, "on": "nude body", "note": "胸部变大"},
	{"name": "後", "max_delta": 0.00201, "on": "brows", "note": "眉位-后移"},
	{"name": "後右", "max_delta": 0.00201, "on": "brows", "note": "眉位-后移·右"},
	{"name": "後左", "max_delta": 0.00201, "on": "brows", "note": "眉位-后移·左"},
	{"name": "ω", "max_delta": 0.00191, "on": "Face", "note": "ω 形猫嘴"},
	{"name": "い", "max_delta": 0.00143, "on": "Face", "note": "口型 い（咧嘴）"},
	{"name": "にこり", "max_delta": 0.00131, "on": "brows", "note": "眉形-微笑"},
	{"name": "にこり右", "max_delta": 0.00131, "on": "brows", "note": "眉形-微笑·右"},
	{"name": "にこり左", "max_delta": 0.00131, "on": "brows", "note": "眉形-微笑·左"},
	# ---- 以下为空壳键（本模型无顶点效果，设置无害）----
	{"name": "がーん", "max_delta": 0.00000, "on": "-", "note": "失落（头顶黑线）（空壳）"},
	{"name": "グラサン1", "max_delta": 0.00000, "on": "-", "note": "墨镜 1（空壳）"},
	{"name": "グラサン2", "max_delta": 0.00000, "on": "-", "note": "墨镜 2（空壳）"},
	{"name": "怒りマーク1", "max_delta": 0.00000, "on": "-", "note": "怒气符号 1（空壳）"},
	{"name": "怒りマーク2", "max_delta": 0.00000, "on": "-", "note": "怒气符号 2（空壳）"},
	{"name": "汗1", "max_delta": 0.00000, "on": "-", "note": "汗滴 1（空壳）"},
	{"name": "汗2", "max_delta": 0.00000, "on": "-", "note": "汗滴 2（空壳）"},
	{"name": "汗3", "max_delta": 0.00000, "on": "-", "note": "汗滴 3（空壳）"},
	{"name": "汗4", "max_delta": 0.00000, "on": "-", "note": "汗滴 4（空壳）"},
	{"name": "涙", "max_delta": 0.00000, "on": "-", "note": "泪（本模型用 tears）（空壳）"},
	{"name": "照れ", "max_delta": 0.00000, "on": "-", "note": "害羞（空壳）"},
	{"name": "赤面", "max_delta": 0.00000, "on": "-", "note": "红脸（空壳）"},
	{"name": "青ざめる", "max_delta": 0.00000, "on": "-", "note": "脸色发青（空壳）"},
	{"name": "靴を履く", "max_delta": 0.00000, "on": "-", "note": "穿鞋（空壳）"},
	{"name": "CKB", "max_delta": 0.00000, "on": "-", "note": "模型私有键（未知用途）（空壳）"},
	{"name": "CLT", "max_delta": 0.00000, "on": "-", "note": "模型私有键（未知用途）（空壳）"},
	{"name": "QPA1", "max_delta": 0.00000, "on": "-", "note": "模型私有键（未知用途）（空壳）"},
	{"name": "QPA2", "max_delta": 0.00000, "on": "-", "note": "模型私有键（未知用途）（空壳）"},
	{"name": "QPA3-1", "max_delta": 0.00000, "on": "-", "note": "模型私有键（未知用途）（空壳）"},
	{"name": "QPA3-2", "max_delta": 0.00000, "on": "-", "note": "模型私有键（未知用途）（空壳）"},
	{"name": "QPA3-3", "max_delta": 0.00000, "on": "-", "note": "模型私有键（未知用途）（空壳）"},
	{"name": "∧", "max_delta": 0.00000, "on": "-", "note": "嘴型 ∧（空壳）"},
	{"name": "▲", "max_delta": 0.00000, "on": "-", "note": "嘴型 ▲（空壳）"},
	{"name": "お２", "max_delta": 0.00000, "on": "-", "note": "口型 お 变体 2（空壳）"},
	{"name": "にやり２", "max_delta": 0.00000, "on": "-", "note": "咧嘴笑 2（空壳）"},
	{"name": "ぺろっ", "max_delta": 0.00000, "on": "-", "note": "吐舌（空壳）"},
	{"name": "ほお赤", "max_delta": 0.00000, "on": "-", "note": "脸颊红（本模型用 Blush）（空壳）"},
	{"name": "ぼこぉ", "max_delta": 0.00000, "on": "-", "note": "腹部隆起（空壳）"},
	{"name": "ぼこぉ2", "max_delta": 0.00000, "on": "-", "note": "腹部隆起 2（空壳）"},
	{"name": "パンツ破れ頂", "max_delta": 0.00000, "on": "-", "note": "内裤顶部破损（空壳）"},
	{"name": "マンコ閉じる", "max_delta": 0.00000, "on": "-", "note": "NSFW 键（空壳）"},
	{"name": "口笑い", "max_delta": 0.00000, "on": "-", "note": "嘴部笑纹（空壳）"},
	{"name": "右目縮小", "max_delta": 0.00000, "on": "-", "note": "右眼缩小（空壳）"},
	{"name": "困る２", "max_delta": 0.00000, "on": "-", "note": "眉形-为难 2（全角数字变体）（空壳）"},
	{"name": "妊娠", "max_delta": 0.00000, "on": "-", "note": "妊娠（空壳）"},
	{"name": "左目縮小", "max_delta": 0.00000, "on": "-", "note": "左眼缩小（空壳）"},
	{"name": "歯なし", "max_delta": 0.00000, "on": "-", "note": "无牙（空壳）"},
	{"name": "目上", "max_delta": 0.00000, "on": "-", "note": "眼睑上移（空壳）"},
	{"name": "舌太", "max_delta": 0.00000, "on": "-", "note": "舌头-粗（空壳）"},
	{"name": "舌細", "max_delta": 0.00000, "on": "-", "note": "舌头-细（空壳）"},
]


## 按模型 id 取形态键目录（阿罗娜无任何形态键 → 空目录；未知 id 回退普拉娜）。
static func keys_for(model_id: String) -> Array:
	if model_id == ModelProfiles.ARONA_ID:
		return []
	return KEYS


## 按名字取键信息（无则返回空字典）。model_id 限定目录（空键目录直接未命中）。
static func get_info(shape_name: String, model_id: String = ModelProfiles.PLANAR_ID) -> Dictionary:
	for k in keys_for(model_id):
		if k["name"] == shape_name:
			return k
	return {}


## 按名字取最大位移幅度（无则 0）
static func max_delta(shape_name: String) -> float:
	return get_info(shape_name).get("max_delta", 0.0)


## 是否为有效（非空壳）键
static func is_real(shape_name: String) -> bool:
	return max_delta(shape_name) > 0.0001


## 全部有效键名（max_delta > 0，按幅度降序）
static func real_names() -> Array:
	var out: Array = []
	for k in KEYS:
		if k["max_delta"] > 0.0001:
			out.append(k["name"])
	return out
