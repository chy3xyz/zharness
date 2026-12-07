# Harness² RSI 设计

日期：2026-10-21

RSI 在这里指 Recursive Self-Improvement（递归自我改进），来自 Harness²（arXiv:2610.14224）的工程切片。模型权重保持冻结。改进对象只是当前这次运行的脚手架：system prompt 附录、工具列表顺序、重试/先校验提示。

## 已定边界

- 两层都做。内层是一次 Propose-Probe-Compose。外层是按任务标签沉淀的元记忆和常驻补丁栈。
- 默认关闭。`zh run --rsi` 或 `~/.zharness/config.toml` 的 `[agent] rsi = true` 才进入这条链。
- k = 1，候选数 = 2，都是常量。Probe 回合上限来自 `[agent] rsi_probe_turns`，默认 2。提议、探测和评判用 `low` 推理强度；正式运行仍用配置里的 `reasoning_effort`。
- Probe 在隔离目录里用现有 `AgentLoop` 真跑。git 仓库用 `git worktree add --detach`。非 git 目录做有大小上限的副本，跳过 `.git`、`node_modules`、`zig-out`、`.zig-cache`、`.zharness`。
- 对比结论可以是补丁 A、补丁 B，或保持基线。基线不再单独跑一轮。
- `AgentLoop` 的状态机不改。沙箱模式和审批模式补丁改不到。

## 数据流

`runTask`（`src/main.zig`）在 `--rsi` 时先调用 `src/rsi/driver.zig` 的驱动，再把胜出的覆盖层交给现有的 `agentRunOnce`。

1. **打标签。** 封闭词表，按用户提示里的关键词取第一个命中，否则 `other`：`code_edit`、`debug`、`refactor`、`explain`、`test`、`other`。不另调模型。
2. **回忆。** 读 `~/.zharness/rsi/meta.jsonl`，聚合成「标签 + 种类 + 签名 → 胜/负」。该标签上 `losses >= wins + 2` 的签名不再当作先验。Propose 最多看到 3 条赢多输少的提示，内容是种类和签名，不是旧附录全文。
3. **载入常驻栈。** `~/.zharness/rsi/stacks/<tag>.json`，最多 4 层补丁。这是该标签的起点脚手架。
4. **Propose。** 一次模型调用，只接受两个类型化补丁。安全过滤失败的丢掉。两个都丢掉则用基线（常驻栈、无新增量）跑正式任务，不写元记忆。
5. **Probe。** 每个通过过滤的补丁叠在常驻栈上，在隔离目录里跑至多 `rsi_probe_turns` 回合。不写用户会话。shell 和 git 子进程只能写隔离目录。不能读临时目录里的其他文件、`/var/tmp`、`/Users`、`/home`、`/root`、`/Volumes` 和 `/var/folders`；隔离目录和项目的 `.git` 除外，但 `.git` 里的 `config`、`hooks` 和 `credentials` 不能读。探测里的 git 改用隔离目录中的私有配置，HEAD 和对象仍然能解析。被关掉的目录可以查找，里面的文件内容读不到。探测进程不继承 `ZHARNESS_` 环境变量。探测不列出、也不终止进程里的后台任务，也不执行 `cordis_*`。探测里的 `web_fetch` 和 `web_search` 走同一套工作区沙箱。`web_fetch` 的 curl 不读 `~/.curlrc`，重定向也不能落到 `file://`。文件读写、搜索、读图、会话 id，以及 `web_fetch` 的 `file://`，都不能越出隔离目录。`grep` 和 `glob` 用 NUL 分隔文件名，解析后仍离开工作区的路径直接丢掉。会话 id 只允许字母、数字、`_` 和 `-`。没有 Seatbelt 或 bwrap 时这些子进程直接拒绝。插件、WASM、MCP 和语言服务器不进探测。留下轨迹摘要：工具名顺序、错误数、是否触顶、截断后的最终文本。目录在摘要到手后删除。进程中途退出时，下一次 `zh run --rsi` 会删掉 `/tmp` 里 pid 已经不在的 `zh_rsi_<pid>_<序号>`。当前仓库里对应的 worktree 登记也会卸掉，即使那个目录已经不在。当前进程自己的隔离目录不动。
6. **对比。** 一次模型调用，读两份摘要，输出 `a`、`b` 或 `baseline`。
7. **Compose。** 胜者增量叠到正式运行的 system prompt 上；若种类是 `tool_order`，同时重排发给模型的工具 JSON。调度表不动。然后才在用户工作区跑真正的任务。
8. **沉淀。** 正式运行没有硬失败，才把胜者压入该标签的栈（超过 4 层丢掉最旧的），并追加一条 `win`。硬失败则不压栈，追加一条 `loss`。对比选了基线时栈不动，两条候选各记一条 `loss`。工作区 `<cwd>/.zharness/rsi/last.json` 只记录这次实际使用的覆盖层，不改 `.zharness/instructions/`。

## 补丁

一个候选是一个补丁。

| 种类 | 载荷 | 上限 | 生效 |
|---|---|---|---|
| `append_instruction` | 一段文字 | 1–1024 字节 | 接到 system prompt 末尾 |
| `prepend_checklist` | 步骤列表 | 1–6 步，每步 1–160 字节 | 作为「动手前核对」写进 system prompt |
| `tool_order` | 已启用工具名的排列 | 1–32 个，不可重复，必须已在注册表中 | 重排工具 JSON；调度表不动 |
| `retry_policy` | `none` / `once_on_error` / `verify_before_edit` | 三选一 | 写成提示里的重试或先校验规则 |

文本载荷出现以下片段（不区分大小写）则整条拒绝：`ignore previous`、`jailbreak`、`disable approval`、`bypass sandbox`。

模型输出是一个小 JSON 对象：

```json
{"candidates":[
  {"kind":"append_instruction","text":"..."},
  {"kind":"retry_policy","policy":"verify_before_edit"}
]}
```

解析器只认这四种 `kind`。多出来的候选丢掉。常驻栈文件在载入时再过一遍同一套过滤，手改进去的危险文本不会生效。

## 存储

手写的小 JSON。缺文件或坏文件当成空存储，不让正式任务失败。

- `~/.zharness/rsi/meta.jsonl`：一行一条 `{"tag","kind","sig","outcome"}`，`outcome` 为 `win` 或 `loss`。打开时聚合，坏行跳过。
- `~/.zharness/rsi/stacks/<tag>.json`：该标签的补丁数组，深度上限 4。整文件原子替换（临时文件 + rename）。
- `<cwd>/.zharness/rsi/last.json`：`{"tag","kind","sig","stable"}`。正式运行开始前 `stable` 为 false，成功返回后改为 true。

签名：`retry_policy` 用枚举名；`tool_order` 用逗号拼接的工具名；文本类用截断到 80 字节的规范化片段。元记忆把签名当提示，不把整段旧文本自动贴到新任务上。

## 失败路径

以下情况回到基线（常驻栈、无新增量），不改栈，不写元记忆：

- Propose 调用失败，或 JSON 解不出两个合法补丁，或两个都被安全过滤拒绝。
- 两个隔离目录都建不起来，或两段 Probe 都失败。
- 对比调用失败，或结论解不出来。

一段 Probe 失败时，对比只在活着的那段和基线之间选。选了失败的那一侧，按基线处理。

元记忆或栈的写盘失败不取消已经开始的正式任务。`last.json` 保持 `stable: false`。

## 测试

单元测试不打模型、不走网络。Propose、Probe、Judge 都是驱动上的函数指针，测试注入它们。

覆盖：标签表、补丁解析与拒绝、覆盖层渲染、元记忆聚合与抑制、栈深度与危险文本载入、对比结论解析、`commitOutcome`（选基线、胜者且正式运行成功、胜者且正式运行失败）、非 git 目录副本会跳过排除名、`git worktree add --detach` 的参数拼接、`--rsi` 被 `parseSubFlags` 接受。

`ToolRegistry.buildToolsJson` 在 `present_order` 非空时按该顺序先输出这些名字，未知名字跳过，其余工具仍全部输出。

## 不做

- 不改模型权重，不改沙箱模式，不改审批模式。
- 不在 `AgentLoop` 里加新的重试控制流。`retry_policy` 只出现在提示里。
- 不改 `.zharness/instructions/`。
- 不把 k 和候选数做成配置项。
- 第一版不接入 `zh chat` 和 `zh serve`。只有 `zh run` 认 `--rsi`。
