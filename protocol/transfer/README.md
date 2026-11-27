# transfer DataChannel

主机创建名为 `transfer` 的可靠、有序通道。控制报文是 UTF-8 JSON 文本消息，内容块是二进制消息。单条消息最多 64 KiB（65,536 字节），包含报文头。

- `clipboardSync` 由控制端在通道打开和开关切换时发送，携带新的 UUID 和 `enabled`。主机丢弃当前收发状态，并用相同 UUID 回复 `ack`。控制端仅在收到当前开关对应的确认后处理剪贴板内容。
- `start` 携带传输 UUID、原始字节数 `byteCount` 和复制修订 `revision`。每个方向同时最多进行一次内容传输，单次复制的所有格式合计最多 20 MiB（20,971,520 字节）。
- 单个项目且只有纯文本时，`start` 用 `contentType: "text/plain"`，内容块直接承载 UTF-8。
- 其他复制的 `start` 用 `manifestByteCount` 代替 `contentType`。二进制有效载荷先放最多 512 KiB 的 UTF-8 JSON 清单，再按项目顺序和各项目内的格式顺序拼接原始数据。清单和原始数据均可跨块。清单开销从 20 MiB 的原始数据上限中排除。
- 清单用数组表示 1 至 256 个项目，每个项目包含 1 至 32 种格式。每项给出 `format` 和非负的 `byteCount`。同一项目里的格式不重复，所有项目各格式的大小之和等于总 `byteCount`。零字节格式及项目按原顺序保留。格式支持 `text/plain`、`text/rtf`、`text/html`、`image/png` 和 `image/tiff`。样例 `clipboard-manifest.json` 的末尾换行仅用于文件展示。
- 每次开启同步后的复制修订从 1 起步。收到有效 `start` 时即记录其修订，本端复制使用比已见最大修订大 1 的值。收发交错时只应用更新的修订，相同修订采用控制端的内容。允许修订跳号，以便在报文被拒绝后继续同步。
- 内容块前 16 字节为 UUID 原始字节，接下来 4 字节为从 0 开始的无符号大端序号，剩余 1 至 65,516 字节为内容。`chunk.hex` 保存「你好」的第一个块。
- `end` 表示数据发送完成。接收端验证字节数、序号以及清单和纯文本的 UTF-8，完成后一起写入全部格式，并用 `ack` 确认。单项纯文本为空时只发送 `start` 和 `end`。带清单的复制即使原始数据为空，也会发送清单块。
- 接收端只保留一个待交付槽位。较新的完整复制通过校验后才可替换已有的待交付副本。
- 未收到有效的 `end` 时，下一个通过校验且 UUID 不同的 `start` 接替未完成的接收。
- `cancel` 丢弃对应传输在 `end` 前的未完成接收。
- `error` 携带 `reason`。接收端用 `invalidContent` 或 `clipboardWriteFailed` 通知失败。主机拒绝本地超限复制时发送 `clipboardTooLarge`（字节上限）或 `clipboardTooManyItems`（项目或格式数上限），用新 UUID 标识事件。超限事件没有对应的 `start`、块或 `end`。控制端本地超限时直接向工具栏发出事件。
