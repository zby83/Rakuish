# 交付契约（人 / 智能体通用）

- **远端**：Gitee `https://gitee.com/skyter10086/rakuish.git` 是上游主仓库，`main` 是唯一基线；GitHub `https://github.com/zby83/Rakuish.git` 是**只读镜像**。
- **PR 只开在 Gitee**；GitHub 不接收 PR、不接收直接推送（镜像回写除外，见 §4）。
- 本契约同时写进 Multica 项目「用 AI 智能体交付代码」的 description，注入每个任务；两份内容不一致时，以本文件为准确认后同步项目 description。

## 1. 分支

```
agent/<agent>/<issue>
```

- `<agent>`：Multica 智能体名，小写 ASCII（如 `mika`）。
- `<issue>`：Multica issue 编号，原样大写（如 `ZBY1-6`）。
- 基线永远是新拉取的 Gitee `main`：

```bash
git fetch origin main
git switch -c agent/mika/ZBY1-6 origin/main
```

- **禁止直推 `main`**：`main` 只接受 Gitee PR 合并产生的提交。本地 `main` 不是工作分支。

## 2. 交付入口：Gitee Pull Request

PR 描述必须包含四段，缺一段视为未交付：

1. **动机**：为什么改，对应 issue 里要解决的现象/需求。
2. **改动范围**：改了哪些文件/模块，明确**没改**什么（边界）。
3. **验证**：命令 + **真实输出**（不是「应该通过」「本地已测」）。
4. **关联 issue**：`ZBY1-x`（Gitee 不会解析 Multica 编号，纯文本即可）。

模板在 [`.gitee/PULL_REQUEST_TEMPLATE.zh-CN.md`](../.gitee/PULL_REQUEST_TEMPLATE.zh-CN.md)。
Gitee 创建 PR 时需勾选「使用 Pull Request 模板」才会带入，**不会自动填充**；用 API/命令行建 PR 时直接把四段写进 body。

建 PR 本身需要 Gitee 登录会话或私人令牌（API v5，`projects` 权限）。运行端两者都没有时，交付到「分支已推送 + PR 链接与 body 就绪」并报告阻塞：不要伪造 PR、不要声称已合并。

## 3. 必须检查

```bash
bash tools/ci.sh                 # 唯一准入检查：退出码 0，报告 result=PASS
```

- 开发中单文件快速反馈：`raku -Ilib t/NN-name.t`。
- 不新造 lint/typecheck 配置；`tools/ci.sh` 已是仓库定义的唯一入口（`docs/CI.md`）。
- **Gitee 不会在 PR 上自动跑 CI**（Gitee Go 未启用，`.github/workflows/ci.yml` 只在 GitHub 镜像上生效且镜像只读）。因此 PR 里的 `bash tools/ci.sh` 真实输出就是评审依据，PR 合并前必须贴出 `tmp/ci-report.txt` 的内容。
- `console=skip`（无 TTY）是如实上报，不算失败也不算绿；`result=PASS` 才是通过。
- Windows 运行端若 `bash tools/ci.sh` 因 PATH 上的 Git `usr/bin/dir.exe` 触发 `t/10-repl-shell.t` 的既有断言错误（`value<argv>` 不含 exe，测试却断言 2 项），用 WSL 跑同一入口作为准入证据；不要为此改测试或跳过套件。

## 4. 合并与 GitHub 镜像回写

**方向只能是 Gitee → GitHub。** 在 Gitee 合并 PR 后，由**合并该 PR 的执行者**（人或其他智能体的同一轮运行）立刻回写镜像：

```bash
git fetch origin main
git push https://github.com/zby83/Rakuish.git origin/main:main
# 验证两边 main 同一提交（输出两个相同 SHA）
git rev-parse origin/main
git ls-remote https://github.com/zby83/Rakuish.git refs/heads/main | cut -f1
```

- 没有单独的同步 CI：Gitee Go 未启用，GitHub Actions 只跑在 GitHub 侧，镜像本身只读。回写是执行者的责任。
- 工作区运行端两处 HTTPS 凭据均已实测可用（2026-12-10，`git push --dry-run` 对 Gitee 与 GitHub 均成功）。换运行端后先做同样的 dry-run；缺 GitHub 凭据时**不要跳过**，把 PR 链接与待同步的 `main` SHA 交给 skyter10086，并在此说明阻塞。
- 回写被拒（非 fast-forward）时停下报告，**禁止 `--force`**；先确认 GitHub 上没有 Gitee 侧不存在的提交。
- 永远不把 GitHub 侧提交推回 Gitee `main`。

## 5. Multica 回写

- Multica 的 PR 自动关联只认 GitHub PR；**Gitee PR 不会自动关联**。PR 建好后，用评论把 Gitee PR 链接贴到 issue 上（`multica issue comment add <issue> --content-file <path>`）。
- 不要等 `pr-auto-complete`。
- PR 合并后由执行者把 issue 置 `done`，并在评论里给出：Gitee PR 链接、合并提交 SHA、镜像 `main` 与 Gitee `main` 相同的验证输出。本项目以「合并」为验收点，因此不按平台默认的 `in_review` 等待人工验收。

## 6. PR 模板路径（已核实）

Gitee 官方帮助文档只列出 `.gitee/` 下的三种 PR 模板：

- `.gitee/PULL_REQUEST_TEMPLATE.zh-CN.md`（中文）
- `.gitee/PULL_REQUEST_TEMPLATE.en.md`（英文）
- `.gitee/PULL_REQUEST_TEMPLATE.zh-TW.md`（繁体）

来源：<https://help.gitee.com/base/开发协作/Issue和PullRequest模板>。
仓库根目录的 `PULL_REQUEST_TEMPLATE.md` **不在官方文档里**，没有依据，本项目不采用（也未实测其是否会被识别）。
本仓库只用中文模板 `.gitee/PULL_REQUEST_TEMPLATE.zh-CN.md`。

## 7. 执行清单

- [ ] 分支 `agent/<agent>/<issue>`，基于最新 `origin/main`
- [ ] `raku -Ilib t/NN-name.t` 通过（改动涉及的文件）
- [ ] `bash tools/ci.sh` 退出码 0，`result=PASS`
- [ ] Gitee PR，四段齐全，贴真实输出，关联 `ZBY1-x`
- [ ] PR 链接贴进 issue 评论
- [ ] 合并后回写 GitHub 镜像，核对两边 `main` SHA 相同
- [ ] issue 置 `done`，评论合并 SHA 与同步验证
