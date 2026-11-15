# 探针集：《Rakuish 愿景溯源》§6.6

这三个脚本是**只读探针**，回答两个「不做实验就只能靠草案假定」的问题：

| 探针 | 问题 | 脚本 |
|---|---|---|
| ① | 本机 REPL 到底依不依赖 `Rakuish::Sandbox`？撤掉应用层安全壳的真实改动面有多大？ | `sandbox-short-circuit.sh` |
| ② | rakupp 的 C ABI 里，两次 `rk_eval` 之间 `my` 是否真存活？Raku 侧能否直接调？ | `rakupp-session.c` / `rakupp-session.raku` |

结论与全部实测数据见 [`docs/PROBE-2026-11-15-persistent-engine.md`](../../docs/PROBE-2026-11-15-persistent-engine.md)。
**本目录不参与构建、不被 `t/*.t` 收集、不进 `META6.provides`、不改产品代码。**

## 环境

实测环境：WSL2 Ubuntu · 内核 6.6.114.1-microsoft · g++ · Rakudo `v2026.09` ·
rakupp **5.6.3**（`~/.rakupp/bin/rakupp`）、头文件 `~/.rakupp/include/rakupp/rakupp.h`、
动态库 `~/.rakupp/lib/librakupp.so.5.6.3`。

探针② 需要 rakupp 的 C ABI；**Windows 侧是否有对应构建未测**，所以这组数据只在
Linux/WSL 有效。探针① 是纯 Raku/bash，两个平台都可跑。

## 跑法

```bash
export PATH="$HOME/.rakubrew/versions/moar-2026.09/install/bin:$PATH"
export H="$HOME/.rakupp"

# 探针①：变异体 + 对照组（会创建 tmp/probe-sandbox 副本，不改主干）
export RAKU="$(command -v raku)"
bash tools/probe/sandbox-short-circuit.sh              # 替换 Sandbox 为会炸的 stub
bash tools/probe/sandbox-short-circuit.sh --control   # 保留原 Sandbox，其余完全相同

# 探针② C 侧：编译并跑默认配置 / sandbox 配置
g++ -O0 -I"$H/include" -o /tmp/rk-probe tools/probe/rakupp-session.c \
    "$H/lib/librakupp.so.5.6.3" -Wl,-rpath,"$H/lib" -pthread -ldl
/tmp/rk-probe
/tmp/rk-probe --sandbox

# 探针② Raku / NativeCall 侧
export RAKUPP_LIB="$H/lib/librakupp.so.5.6.3"
raku -Ilib tools/probe/rakupp-session.raku
```

`sandbox-short-circuit.sh` 输出 `PROBE|用例|rc=|首行`，两种模式逐行对照即可。
两个 C/Raku 探针输出 `key=value`。

## 边界（别把探针当实现）

- 探针① 只在 `tmp/probe-sandbox` 副本里替换模块；`tmp/` 已被 `.gitignore` 忽略。
  它验证的是「导入/构造依赖」，**不验证**删掉 Sandbox 后 Agent 协议还能不能用
  （那本来就该挂，是对照组存在的意义）。
- 探针② 只测**值 ABI 的最小路径**（Int、赋值、语法错恢复、root、重复 new）。
  没有测：34 个 `Rakuish::*` 模块能否在 rakupp 上 `use`、`NativeCall` /
  `Terminal::LineEditor` 等依赖、`rk_run` 整程序模式、完整类型覆盖、内存占用、
  多线程回调、JIT 行为、Windows 构建。这些是「能不能接进 Rakuish」的下一层问题。
- **`RkConfig.sandbox` 不是 OS 隔离**：头文件原话 "Only the Raku code is confined,
  not your process"，且是进程级单向开关。它不能替代 V-607，也不能用来跑不可信源码。
- 探针不承诺实施。《愿景溯源》§6 的两个判断仍待用户决定；要不要重开 V-906、
  写新 ADR，是议题而不是本目录的结论。
