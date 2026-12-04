# 房间标记 + YOLO 空间记忆

## 1. 打印标记

打印 `plana_room_marker_a4.pdf`：

- A4、缩放 **100% / 实际大小**（不要选“适合页面”）。
- 打印后量一下页面下方校验尺：应为 **100 mm**；标记黑框外沿应为 **180 mm**。
- 标记平贴在桌面（或固定在墙上），**TOP 朝上**，贴好后不要再移动。
  它的中心就是房间坐标原点；移动标记等于换了一套房间坐标。
- 普通 A4 纸即可；哑光纸比光面纸更容易被 ARKit 稳定识别。

iOS 端 `ARReferenceImage` 的 `physicalWidth` 固定为 **0.18 m**，与 PDF 的
180 mm 对应；如果打印缩放不是 100%，位置会按比例整体缩放。

## 2. 启动 YOLO 服务

```powershell
cd PlanaServer
uv sync --group yolo              # 首次（或直接用一键启动器勾选安装）
uv run python yolo_api.py
```

也可以直接双击仓库根的 `start.bat`，勾选「YOLO 检测依赖 / YOLO 权重」并在运行页启动。

- 默认加载 `models/yolo/yolo26l.pt`（可把其他权重放这里，改
  `configs/config.json` 的 `yolo.model`）。
- 端口/置信度/帧率/模型都在 `configs/config.json` 的 `yolo` 段：
  `api_port` 默认 `8769`，`api_url` 是给 `server.py` 用的地址。
- 3D 采样点默认取检测框中心（物体可见表面）；把 `yolo.point_mode` 改成
  `bottom_center` 则取框底边中心（物体与桌面的接触点，更适合判断“放在哪”）。
- 它自己订阅 `ws://127.0.0.1:8765/sensor`，所以先启动 `server.py` 或同时启动
  都可以（会自动重连）。
- 服务进程与 `server.py` 完全分离：`server.py` 只通过 HTTP 取结果，
  **不 import ultralytics / torch**。

`server.py` 在 `PlanaServer` 目录下启动（`memory_dir` 等相对路径按
`PlanaServer/` 解析，从仓库根启动也一样能找到）：

```powershell
uv run python PlanaServer\server.py
```

健康检查：

```bat
curl http://127.0.0.1:8769/health
curl http://127.0.0.1:8769/status
```

## 3. 手机端

- 连接后看控制面板里的 **Marker: OK / searching**。
- 把标记放进取景框，看到 `Marker: OK` 后就可以了；之后标记离开画面，
  状态仍保持 `Marker: OK`（本会话已经定位过，缓存位姿继续有效）。
- 只有重新启动/重连导致 ARSession reset 时才会回到 `searching`，需要再看一眼标记。

## 4. 记忆文件

`PlanaServer/memory/world.json`：

- 按 `marker.id` 分房间；实体包含 `pos`（米，房间坐标）、`name`/`desc`/`support`
  这些语义字段，以及 `first_seen` / `last_seen`、`changes`。
- 语义空间记忆就在这里，不在 `memory.md`；`memory.md` 只存“老师”的长期事实。
- `PlanaServer/memory/` 被 `.gitignore` 忽略，所以 git 里看不到，但本地文件是
  真实存在的（可直接打开 world.json 查看/编辑）。
- 移除文件 = 清空房间记忆（不影响 `memory.md`）。
- 标记没被看到时，AI 只会使用上次的位置并附带“可能不准”的警告，不会假装
  自己记得当前画面里的具体位置。
- 大脑可以用 `eyesight` 的 `world:<名字>`（如 `world:水杯`）让她转头看向
  记忆里的物体；名字来自 `world.json` 当前实体，移动后需要重新下发。
  server 重启后第一次使用会按需向 yolo_api 补取 marker 位姿，不必等下一次
  房间扫描。

## 5. 联调脚本

```powershell
cd PlanaServer
uv run python _test_world_memory.py     # 纯几何 + 实体合并单测，不需要手机/模型
uv run python yolo_api.py               # 终端 2

uv run python server.py                 # 终端 1（在 PlanaServer 下）
uv run python _test_yolo_pipeline.py    # 伪造一帧 /phone
```
