## 动机

<!-- 为什么改：对应 issue 里的问题/需求，一句话说清"改之前哪里不对"。 -->

## 关联 issue

<!-- Multica 编号，纯文本即可，例如：ZBY1-6 -->

## 改动范围

<!-- 改了哪些文件/模块；明确没改什么（边界），避免评审猜范围。 -->

## 验证

<!-- 命令 + 真实输出，不写"应该通过"。
     单文件：raku -Ilib t/NN-name.t
     准入：bash tools/ci.sh（退出码 0、result=PASS），并粘贴 tmp/ci-report.txt 全文。 -->

```console
$ raku -Ilib t/NN-name.t
...
```

```console
$ bash tools/ci.sh
version=...
platform=...
runner_exit=0
files=...
assertions=...
not_ok=0
console=...
result=PASS
```
