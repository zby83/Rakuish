# ADR-0105：输入即补全 + 异步候选（live completion）

- 日期：2026-12-28
- 版本：Rakuish 1.50.0
- 状态：Accepted（1.50.0）
- 关联：演进 ADR-0095（交互手感）/ ADR-0096（符号快照补全）/ ADR-0098-0100（参数补全）。
  实施方案见会话中的《输入即补全 + 异步候选 方案》；本文是决策记录。

## 1. 背景

补全的「手感」仍落后 bpython / ptpython / nushell，差距集中在两件事：

1. **打字路径上有同步补全**：`GET-COMPLETIONS` 在每次内容变化后的重绘里被同步
   调用（灰字建议 V-277，`Keymap.rakumod` `visible-input-field-string`），引擎
   模式下等于父进程输入线程**阻塞等一次 RPC** + 引擎主线程跑完整补全链
   （目录扫描 ~20ms、resolve-type EVAL 等）。
2. **没有"输入即补全"的 popup**：候选只在按 Tab 时以菜单出现，输入过程中
   bpython 式的随打随显弹窗不存在。

## 2. 决策

在**父进程侧**做异步化，不动引擎内核（`Session.completions` 仍在引擎主线程
同步跑，父进程异步化已达标；不接 LSP，ADR-0096 已否决独立进程）：

### 2.1 异步候选管道（新模块 `Rakuish::REPL::LiveComplete`）

- 单后台线程每 50ms 轮询：内容变化 → 记 dirty 时间戳 → 等防抖窗口（默认
  120ms）→ 在**后台线程**同步调 provider（引擎 RPC），结果写缓存。
- 输入线程侧零成本读 `cached(line,pos)`：内容与已算一致且有候选才给，否则
  Nil 走原同步路径兜底。
- **陈旧丢弃**：内容再变 → 旧缓存立即失效；弹窗前在渲染锁内再做一次 stale
  复核（缓冲仍匹配才画）。

### 2.2 弹窗复用现有菜单状态机

- live popup 直接设置 `$MENU-OPEN` / `$MENU-ITEMS` 等模块级菜单态 —— 导航 /
  接受 / 取消键位在 `decode-keyname` 里已按 MENU-OPEN 分发，**不需要新键位
  系统**；用户打字时 `do-edit` 现有关菜单路径自动关掉旧弹窗，防抖后再开。
- 输入线程的每次重绘（上游 `CLIInput.do-edit` 写 `$.output`）与后台弹窗重绘
  用一把**渲染锁**（`$RENDER-LOCK`）互斥，避免 ANSI 交错。

### 2.3 引擎协议串行化（`Eval::Client` io-lock）

- 协议是「同一时刻一条在飞」；后台线程的 complete RPC 必须与 eval 串行。
- `Client.request()` 的收发临界区包进 `$!io-lock.protect`：eval 在飞期间后台
  complete 排队等；结果陈旧由 LiveComplete 自行丢弃。

### 2.4 安全边界

- **只挂引擎子进程模式**：进程内 Session 的补全可能触发 EVAL / require，后台
  线程跑不安全（NQPMu，项目多次实测）。非引擎模式 Keymap 的 live 槽位保持
  关闭 → 灰字建议 / Tab 走原同步路径（行为与 1.49.x 逐字节一致）。
- **开关**：`config set complete.live off` 关闭（默认 on），配置经引擎 result
  帧回镜像到 Proxy，下一格生效。

## 3. 不做

- 不动 `Session.completions`（引擎主线程同步）；
- 不做输入法 / IME 特殊处理；notebook / MCP 不走交互行编辑器，不受影响；
- 不引入 LSP / 独立进程。

## 4. 验收

- `t/146-live-complete.t`：控制器防抖 / 缓存新鲜度 / 陈旧丢弃 / 开关（假
  provider）+ 真实引擎的「eval 与后台 complete 并发不交错」集成测试。
- 回归：`t/10`（Shell / Tab）、`t/57` / `t/134` / `t/138-141`（补全 / 菜单 /
  签名提示）、`t/41`（引擎）、`t/51`（版本守卫）。
- 真终端的手感验收（弹窗出现时机、导航、收窄）需在带 TTY 的机器上人工过一遍
  （本机 Windows 无 PTY 工具，自动化只覆盖逻辑与协议层）。
