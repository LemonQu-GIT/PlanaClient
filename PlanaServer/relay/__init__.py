# 统一中继服务器的各条链路模块，由入口 server.py 组装：
#
#   config_util.py    统一配置加载（configs/config.json，所有原环境变量项的归属地）
#   log_util.py       统一日志（桌宠 utils.py 同款 log：级别着色、调用点信息、show/save 开关）
#   queue_util.py      共享的"容量 1 丢旧帧"入队工具
#   sensor_relay.py 传感器链路（/phone 发布 -> /sensor 订阅）
#   stream_relay.py 回传流链路（/publish 发布 -> /subscribe 订阅；AI 主循环的"眼睛"）
#   audio_relay.py  音频链路（/audio：麦克风上行 Qwen3-ASR 转写（asr_api.py）+ TTS 下行）
#   control_channel.py 控制通道（/control：Python/AI -> Godot 指令，如表情控制）
#   events.py       AI 触发事件汇聚 + 去抖窗口（用户开口/成句/摸头 -> ai_main.py，
#                    最后一次触发安静 trigger_quiet_sec 秒且语音管线空闲才开工）
#   tts_client.py   GPT-SoVITS api_v2 客户端（合成语音 -> 48k s16 stereo PCM）
#   ardy_motion.py  ARDY 实时动作 HTTP 薄客户端（ardy_api_server.py 的进程内代理）
#   stats.py        三条链路的周期统计打印
