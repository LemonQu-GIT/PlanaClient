# 统一中继服务器的各条链路模块，由入口 server.py 组装：
#
#   queue_util.py      共享的"容量 1 丢旧帧"入队工具
#   sensor_relay.py 传感器链路（/phone 发布 -> /sensor 订阅）
#   stream_relay.py 回传流链路（/publish 发布 -> /subscribe 订阅）
#   audio_relay.py  音频链路（/audio：麦克风上行 Whisper 转写 + BGM 下行）
#   control_channel.py 控制通道（/control：Python/AI -> Godot 指令，如表情控制）
#   tts_client.py   GPT-SoVITS api_v2 客户端（合成语音 -> 24k s16 mono PCM）
#   stats.py        三条链路的周期统计打印
