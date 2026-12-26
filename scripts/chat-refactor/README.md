# 健康 AI 对话

此目录的脚本覆盖登录后的家庭健康对话，访客模式单独运行。客户端仍使用本机 AI 配置、OCR、工具授权和健康资料。WebSocket 通知客户端有数据变动，HTTP 负责历史页、增量数据与写入确认。其他设备接收已同步的消息，不会逐字接收本机尚在生成的草稿。

## 消息从写入到显示

- ChatDeliveryController 在首次等待前确定会话、模型、草稿与附件。新建会话只有持久化成功才会进入页面。发送没有指定目标或会话已删除时终止。每个会话有独立的生成任务、取消令牌和行级订阅，切换会话不用等其他回复生成结束。
- 用户消息按客户端 ID 先显示，写入成功后替换同一行，写入失败返还草稿。MessageRunActor 每 42 毫秒合并文字，首批、工具事件和持续输出约每 650 毫秒保存进度，主动停止先保存最新片段。系统强制退出可能丢失最后一次保存后的输出。模型上下文读取上限为 256 条加本轮 2 条，再按配置裁剪。
- CoreDataChatStore 按账号隔离，ChatDatabaseKernel 串行提交写事务。ChatCommitFeed 只传会话 ID、变更类型和受影响的消息 ID。页面按 32 毫秒合并变更，已离开的页面通过会话和页面标识丢弃过期读取结果。输入栏和消息窗口分别观察。会话列表预览最多 240 个字符，旧记录在首次访问时补齐预览索引。
- ChatTimelineController 首次打开读取 24 条并多取一条探测边界。ChatMessageWindow 以创建时间和客户端 ID 排序，每页 32 条，单窗口上限 160 条。iOS 18 起手势在边缘停止时可自动翻页，也可以用按钮。向前翻保留原首行，向后翻保留原末行，阅读历史时收到新消息可一键回到最新。返回同一导航页面不重复初始化。最多保留 3 个近期窗口，正在生成的会话另行保留。

## 同步与上线

- 服务端先执行 chat_sync 0018 至 0020，切换所有写入进程后再发布客户端。客户端保留旧模型，用 SparkClientChatV2 自动迁移。详见 SparkService 的 docs/chat-sync.md。
- 兼容尚未升级的服务端时，只有请求中明确被接受且本地尚无新序号的消息才使用无序号回执。旧版分页从头校准，成功提交后用 compat:v2: 标记已验证的断点。服务端拒绝旧游标时重新获取首页，不丢弃本地消息。已使用 v3 的会话拒绝回退到旧分页。
- v3 按账号事务序号做增量同步。首次远端拉取默认最近 40 条。历史方向单独保存 before，增量方向保存 cursor。迁移旧游标时保留本地消息，按新边界校准。远端最新页和本地旧数据之间的缺口按锚点补齐，可中断恢复。消息和读游标一起提交。上传确认只更新写入状态。
- WebSocket 提示、前后台切换、重连与主动刷新进入同一个调度器。已完成登录初始化的会话断网后可阅读缓存，冷启动仍沿用应用的网络和身份检查。单条删除写入本地待同步标记，上行省略正文和附件。清空需联网并等待服务端确认，离线失败保留记录。其他设备同步会话时在一个事务内应用清空截止时间、清理记录并保存游标。删除和清空均为逻辑删除。

设计参考了 [Matrix 的增量同步和历史翻页](https://spec.matrix.org/latest/client-server-api/#get_matrixclientv3sync) 与 [Apple 关于 SwiftUI 依赖范围和稳定标识的说明](https://developer.apple.com/videos/play/wwdc2023/10160/)。本项目继续使用自己的协议。

## 复现

在 SparkClient 仓库根目录使用 Xcode 26.1.1 和 arm64 模拟器。下列脚本不依赖生产服务。`--wire` 使用相邻 SparkService 仓库的 .venv 以及内存 SQLite。

```sh
scripts/chat-refactor/check-forbidden.sh
scripts/chat-refactor/test-storage.sh
scripts/chat-refactor/test-sync.sh

derived=$(mktemp -d)
xcodebuild -project SparkClient.xcodeproj -scheme SparkClient -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" \
  ONLY_ACTIVE_ARCH=YES ARCHS=arm64 CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build
device=$(xcrun simctl create 'Chat verification' com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro com.apple.CoreSimulator.SimRuntime.iOS-26-1)
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device"
scripts/chat-refactor/test-runtime.sh "$derived" "$device" --wire
xcrun simctl shutdown "$device"
xcrun simctl delete "$device"
```

## 本地验证记录

| 验证 | 结果 |
|---|---|
| 5 万条消息与 5 万个 1 KB 块，旧 SQLite 自动迁移 | 两次执行约 401 和 1028 ms。连续 50 页共 2,500 条逐条比对、同时间戳及反向深页检查通过 |
| 每页 50 条，批量读取与 JSON 解析 | 两轮单独配对的 p95 分别从 62.65 降至 5.79 ms、从 156.26 降至 25.20 ms。第二轮与 Xcode 并行，耗时随机器负载变化 |
| 1 万条同时间戳消息双向遍历 | 按有序 ID 逐页比对，窗口不超过 160 条。连续 1,000 次流式更新，聊天状态对象的全局变更通知为 0 |
| 模拟器中实际 Core Data、提交事件和窗口，330 条消息 | 验证返回同一页保持阅读位置、双向分页、历史阅读期间插入、跳到最新及删除 |
| 模拟器中 MessageRunActor 配合 Core Data | 中断后保留 100 字和状态卡。验证旧 ACK、清空、删除重放、事务回滚与账号隔离 |
| 跨仓库协议 | iOS 编码 45 条消息，覆盖 36 种消息块，经 Django APIClient 写入、翻页、删除、清空，iOS 解码后写入 Core Data。逐条核对服务器返回内容、存储后的载荷及旧页重放 |

存储测试不含业务渲染。模拟器脚本直接链接 Debug 模块，复用存储测试方法并用失败即停止的断言执行，不启动主应用。协议测试使用测试用户认证，未覆盖真实网络、跨设备 WebSocket、第三方模型、实体设备帧率或耗电。发布前可用真机 Instruments 对长 Markdown、图片、工具卡混排和连续上翻分别采样。

## 消息卡片回归检查

构建 arm64 模拟器 Debug 包后，在客户端根目录运行以下命令。传入一个已启动的测试模拟器和新的输出目录。

```bash
scripts/chat-refactor/test-cards.sh "$DERIVED_DATA" "$SIMULATOR_UDID" "$OUTPUT_DIRECTORY"
```

脚本安装独立测试应用并在结束时卸载它。36 类固定样例通过实际消息行分别渲染发送中、完成或失败、序列化往返后重新打开三种状态。输出 PNG 和尺寸报告，对照 ChatMessageBlockKind 检查三组覆盖情况，校验重新打开前后的尺寸。混合样例检查同一工具只展示一次、操作卡片可见、快捷任务没有重复文本。此检查不连接真实模型，也不会执行授权、健康写入或任务确认。

运行 test-runtime.sh 时还会用 ChatMessageBlockCodec 复查字段完整性，包括已经提交的选择题、旧版选项 ID、同意卡隐私链接、天气单位和健康资料候选项。传入 --wire 后需要相邻的 SparkService 仓库与可用测试环境。

人工复测时在仅有引导卡的新会话输入多行文本，保持软键盘开启并发送。检查发送按钮恢复、首条消息入库、进度行替换、工具展开、卡片预览和返回。再检查浏览历史时新消息不会抢占阅读位置，以及重启后回执和卡片是否保持。
