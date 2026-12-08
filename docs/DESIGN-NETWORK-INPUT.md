# 设计稿：网络输入源（Network Input）

状态：**已实现**（1.15.0；验收用例 `t/111-net-input.t`）
目标版本：1.15.0
相关：ADR-0019（本地全权限）、V-152（`:allow-external`）、V-271（不静默截断）、
V-129/V-130（数据层与引擎边界）、1.14.0（Frame 一等消费输入）

---

## 1. 问题与目标

Rakuish 的数据入口目前只接受**本地路径**（`open-data` / `stream` / `open`）。
用户拿到一个远端 CSV / JSON / Parquet 链接时，只能先 `! curl` 落盘，再手动
喂给数据层，中间缺少大小、超时、失败清理与审计。

本设计把「URL」接成**与本地路径同级的数据来源**，但不引入任何服务端能力。

目标：

- `open-data("https://host/path.csv")` 与 `open-data("x.csv")` 返回同样类型。
- `open-data(url, :raw)` 返回文本；`stream(url, ...)` 走同一套分批 / 惰性路径。
- 网络访问默认关闭，逐次显式开启；主机白名单、大小、超时、重定向全部可控。
- 解析复用现有加载器（CSV / JSON / Arrow / Parquet），**不写第二套解析器**。
- 失败不留残留文件，错误可定位（DNS / TLS / 状态码 / 超限 / 超时分开报）。

非目标（本版明确不做）：

- 远程会话、REPL 服务端、多客户端（ADR-0019 方向）。
- DuckDB `httpfs` / S3 / 远端数据库直读。DuckDB 引擎保持
  `enable_external_access=false`，否则 SQL 可以绕开本设计的主机白名单。
- 断点续传、并发下载、OAuth / Cookie 会话、WebSocket。
- 把下载结果缓存到跨会话目录（每次调用独立临时文件）。

---

## 2. 用户形态

### 2.1 `open-data`

```raku
# 表格：按 URL 路径扩展名或 Content-Type 选择加载器
my $t = open-data("https://data.example.com/sales.csv", :allow-network);
my $df = table-from-table($t);          # 或直接交给 chart/describe/stream

# 原始文本
my $html = open-data("https://example.com/report.html", :raw, :allow-network);

# 显式限制（覆盖配置默认值）
my $t2 = open-data($url, :allow-network, :max-bytes(8 MiB), :timeout-ms(5_000));
```

`open-data` 新增具名参数（都有默认值，不破坏现有调用）：

| 参数 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `:allow-network` | Bool | `False` | 逐次显式开启网络访问 |
| `:max-bytes` | Int | 配置 `net.max-bytes`（64 MiB） | 超过即中止，不截断 |
| `:timeout-ms` | Int | 配置 `net.timeout-ms`（30000） | 连接 + 读取总超时 |
| `:headers` | Hash | `{}` | 自定义请求头（`Authorization` 不写日志） |
| `:net-tmp` | Str | 配置 `net.tmp-dir` | 临时落盘目录，必须落在 `Sys.root` 内 |

### 2.2 `stream`

```raku
my $s = stream("https://data.example.com/big.csv", :allow-network)
    .where({ .<amount> > 0 })
    .select(<id amount>)
    .limit(1000);
```

`stream` 的第一个参数是 `Str` 且以 `http://` / `https://` 开头时，走网络分支：
下载到临时文件后交给现有 `Stream.from(path, :format<…>)`，用完删除。
需要把「以 `http` 开头的字面文本」当数据时，显式包成 `IO::Path`。

### 2.3 Shell 命令

```text
rakuish> open --net https://data.example.com/sales.csv
rakuish> open --net --raw https://example.com/page.html
```

`open` 只做参数翻译，仍然落到 `open-data`；`--net` 即 `:allow-network`。

---

## 3. 安全边界

网络是**新的出口**（egress），与文件 root 约束正交，必须单独设闸。

### 3.1 双闸模型

1. **逐次开关**：没有 `:allow-network`（或 `open --net`）一律拒绝，文案给出
   开启方式。配置文件不能单独把网络打开。
2. **主机白名单**：配置 `net.hosts` 为空 = 拒绝一切；非空 = 精确 host 匹配，
   另支持 `*.example.com` 这种后缀通配（大小写不敏感）。
   `net.schemes` 默认只有 `https`。

```json
{
  "net": {
    "hosts": ["data.example.com", "raw.githubusercontent.com"],
    "schemes": ["https"],
    "max-bytes": 67108864,
    "timeout-ms": 30000,
    "redirects": 3,
    "allow-private": false,
    "proxy": null,
    "tmp-dir": null
  }
}
```

### 3.2 逐条规则

| 风险 | 规则 |
|---|---|
| 明文传输 | 默认只允许 `https`；`http` 需 `net.schemes` 显式加入 |
| 重定向逃逸 | 手动跟随，最多 `redirects`（默认 3）；每一跳重新校验 scheme + host |
| SSRF | 只拦**字面 IP**：loopback / 私有段 / link-local / `169.254.169.254`，以及 `localhost`、`*.local`、`*.internal` 等内部主机名；除非 `net.allow-private` |
| 无限下载 | 同时检查 `Content-Length` 与实际累计字节；chunked 无长度也按累计字节中止 |
| 挂死 | 连接 + 读取总超时（`Promise.anyof` 竞速，HTTP::Tiny 自身 180 s 不可配）；超时抛错并删除临时文件 |
| 凭据泄漏 | `:headers` 不写审计；不自动带 Cookie；不把 URL 里的 userinfo 发出去 |
| 临时文件残留 | `LEAVE` 语义删除（成功与失败都删）；文件名带时间戳 + 随机数，避免并发覆盖 |
| DNS rebinding | **已知限制**：Rakudo 没有 DNS 解析 API（无 `IO::Resolver` / `getaddrinfo`），无法在解析后校验真实 IP；只拦字面 IP 与内部主机名，域名指向内网 IP 的情况拦不住。要更严只能等 Rakudo 提供 resolver，或用外部白名单代理 |

审计沿用既有 `Rakuish::Kernel.!record`：`open` 的 `action` 与成败、耗时已入账；
网络失败时 URL 只出现在 `detail`（截断 200 字符）里，因此
`Rakuish::Data::Net::mask-url` 会把查询串中的
`token|key|sig|secret|password|access_token|api_key`（大小写不敏感）的值
换成 `***`，异常消息与 `X::Rakuish::Net.url` 也一并打码。
**不记录** body 与请求头；不自动带 Cookie。

---

## 4. 传输与解析架构

新增一个薄传输模块 `Rakuish::Data::Net`（纯下载，不认识 Table）：

```text
open-data(url)
   ├─ Net.fetch(url, :allow-network, :max-bytes, :timeout-ms, :headers)
   │    ├─ 校验配置与 URL（scheme / host / 字面私有 IP）
   │    ├─ 下载到 sys.root 下的临时文件（扩展名取自 URL 路径）
   │    └─ 返回临时文件的绝对路径
   ├─ open-data(sys, tmp-path, ...)   # 现有加载器原样复用
   └─ LEAVE 删除临时文件
```

关键决策：

- **落盘再解析**：复用 `open-data` 现有的 CSV / JSON / Arrow / Parquet 分支，
  不复制解析逻辑；内存峰值 = 文件大小 + 解析结果，与本地文件一致。
- **不进 `depends`**：`HTTP::Tiny` 通过运行时 `require` 使用，缺失时明确报
  `zef install HTTP::Tiny`（HTTPS 还需要 `IO::Socket::SSL`）。与 Duckula /
  DB::DuckDB 的可选依赖模式一致。
- **不调用 `curl`**：argv 可控但大小 / 超时 / 重定向 / 证书行为跨平台不一致，
  且难以保证「超限立即中止」；作为明确拒绝的备选记录在 §7。
- **不开启 DuckDB 外部访问**：Parquet 下载后仍走
  `open-data(... :allow-external)` 的既有链路，URL 不会隐式提权。
- **扩展名决定加载器**：本版只看 URL 路径的扩展名（临时文件保留它），
  不做 Content-Type 嗅探；没有扩展名的 URL 请显式用 `:raw` 或在调用前
  自行判断类型。

### 4.1 流式演进

- M1：全量下载 → 现有加载器（本设计范围）。
- M2：`stream(url)` 下载后按 `Stream.from` 分批，不把整表放进内存。
- M3（可选）：HTTP 分块直接喂 CSV 解析器，不落盘；上限仍是 `max-bytes`。

---

## 5. 错误模型

建议新增 `X::Rakuish::Net is X::Rakuish::V3`，字段：
`kind`（`io` / `tls` / `status` / `timeout` / `denied` / `unsupported`）、
`url`、`status`、`detail`。现有类型继续复用：

| 情况 | 异常 |
|---|---|
| 没开 `:allow-network` | `X::Rakuish::Unsupported`（文案含开启方式） |
| scheme / host 不在白名单 / 私有 IP | 新 `X::Rakuish::Net`，`kind=denied` |
| 4xx / 5xx | `X::Rakuish::Net`，`kind=status`，带状态码 |
| 超过 `max-bytes` | `X::Rakuish::Limit` |
| 超时 | `X::Rakuish::Net`，`kind=timeout` |
| 可选依赖缺失 | `X::Rakuish::Unsupported`（`zef install …`） |
| 下载成功但解析失败 | 现有 `X::Rakuish::Data` |

原则同 V-271：**不静默截断**。超限直接失败，不返回「看起来完整」的前 N 字节。

---

## 6. 测试策略

全部离线，CI 不需要外网：

- 用 `IO::Socket::INET` 起本地 HTTP 服务（`127.0.0.1` 随机端口），
  测试里通过 `net.allow-private` 放开回环限制（见 `t/111-net-input.t`）。
- 用例：
  - 200 + `text/csv` → Table；200 + JSON → Table；`:raw` → Str；
  - 404 / 500 → `kind=status`；
  - 302 → 允许 host / 拒绝 host；超过 `redirects`；
  - `Content-Length` 超限、chunked 无长度但累计超限；
  - 慢响应 → `timeout`；
  - `http://` 默认拒绝，配置放开后允许；
  - 私有 IP 默认拒绝；
  - 临时文件成功 / 失败后都不残留；
  - `HTTP::Tiny` 缺失时的错误文案（用环境变量模拟跳过）。
- 与 Frame 的衔接：下载 CSV → `open-data` → `table-from-frame` 链路不新增代码，
  只加一条冒烟断言（Duckula 缺失时 skip）。

---

## 7. 备选方案与取舍

| 方案 | 结论 | 理由 |
|---|---|---|
| 只支持 `! curl` 落盘 | 不采纳 | 大小 / 超时 / 清理 / 审计全靠用户，错误不可分类 |
| 直接启用 DuckDB `httpfs` | 不采纳 | SQL 可绕过白名单与 root 边界，等于开一个不受控出口 |
| 内置最小 HTTP 客户端 | 不采纳 | TLS、重定向、chunked 都要自己实现，风险高于收益 |
| 传输走 `curl` 子进程 | 暂不采纳 | 跨平台参数与证书行为不一致，超限中止不可靠 |
| 新增独立 `fetch` 命令 | 暂不采纳 | `open-data` 已覆盖「URL 当路径」的心智模型；`fetch` 留作后续原始字节入口 |
| 默认允许 `https` | 不采纳 | 出口必须逐次显式授权，避免脚本无意触网 |

---

## 8. 实施拆分

| 阶段 | 内容 | 状态 |
|---|---|---|
| M1 | `Rakuish::Data::Net` 下载 + `open-data` URL 分支 + 配置项 + `X::Rakuish::Net` | 已完成 |
| M2 | `stream(url)` 接入临时文件与分批 | 已完成 |
| M3 | `open --net`、`:raw`、审计与 token 打码 | 已完成 |
| M4（可选） | 分块直读 CSV，不落盘 | 本版不做 |

版本：作为新特性按 semver 进 **1.15.0**；`META6.json` 不新增 `depends`，
新增 `X::Rakuish::Net` 与配置键写进 SPEC / MANUAL / CHANGELOG。

---

## 9. 决策记录（原未决问题）

1. `stream("http…")` **不另加** `:url` 开关：`http(s)://` 前缀自动识别；
   要按字面文本处理就包成 `IO::Path`。
2. 临时目录默认 `sys.root/.rakuish-tmp/`，可由 `net.tmp-dir` 覆盖；
   临时文件名保留扩展名（加载器靠它分流）。
3. 私有 / 回环地址默认**拒绝**（`net.allow-private=false` 才符合「默认最小出口」）；
   需要内网数据源时在配置里显式打开。
4. token 打码覆盖 `token|key|sig|secret|password|access_token|api_key`，
   大小写不敏感，只替换值；协议/主机/路径保留，便于定位。
5. 本版**不做** `:save-to`：下载结果是一次性临时文件，重复使用请自行
   `cp`/`write` 保留；等有明确需求再加。
