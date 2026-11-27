# transfer DataChannel

主机创建名为 `transfer` 的可靠、有序通道。控制报文是 UTF-8 JSON 文本消息，内容块是二进制消息。单条消息最多 64 KiB（65,536 字节），包含报文头。

- `clipboardSync` 由控制端在通道打开和开关切换时发送，携带新的 UUID 和 `enabled`。主机丢弃当前收发状态，并用相同 UUID 回复 `ack`。控制端仅在收到当前开关对应的确认后处理剪贴板内容。
- `start` 携带传输 UUID、`contentType`、原始字节数 `byteCount` 和复制修订 `revision`。纯文本用 `text/plain` 和 UTF-8。每个方向同时最多进行一次内容传输。
- 每次开启同步后的复制修订从 1 起步。收到有效 `start` 时即记录其修订，本端复制使用比已见最大修订大 1 的值。收发交错时只应用更新的修订，相同修订采用控制端的内容。允许修订跳号，以便在报文被拒绝后继续同步。
- 内容块前 16 字节为 UUID 原始字节，接下来 4 字节为从 0 开始的无符号大端序号，剩余 1 至 65,516 字节为内容。`chunk.hex` 保存「你好」的第一个块。
- `end` 表示数据发送完成。接收端验证字节数、序号和 UTF-8，写入剪贴板后用 `ack` 确认。空文本使用 `start` 和 `end`。
- 未收到有效的 `end` 时，下一个通过校验且 UUID 不同的 `start` 接替未完成的接收。
- `cancel` 丢弃对应传输的未完成内容。`error` 表示传输失败，`reason` 为 `invalidContent` 或 `clipboardWriteFailed`。
