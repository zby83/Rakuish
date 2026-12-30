# Kettu Paper Fox · Kettu 暖纸狐狸

基于内置「Kettu」主题定制的格式 2（`"kettuTheme": 2`）主题包，把 Kettu 的中性灰底与蓝色控件重绘成暖纸书桌：

- **配色**：暖纸白 / 暖墨色表面，余烬橙（`#B44912`，深色模式 `#EE8A4B`）统一主按钮、等待提示、链接与控件；移除原主题的蓝色控件。
- **字体**：界面与正文 Inter，标题 Source Serif 4，代码 JetBrains Mono。
- **形状**：8px 基础圆角、14px 用户气泡、18px 输入框、10px 代码块，暖色阴影与轻微加宽的密度。
- **自选 CSS**：`theme.css` 只通过稳定的 `data-kettu-region` / `data-kettu-slot` 选择器做侧边栏章节标签、当前项橙色书签、消息气泡高光、引用与表头等细节，不覆盖令牌。
- **模式**：`light` 与 `dark` 两套完整配色，跟随 Kettu 的深浅色设置。

## 安装

1. 打开 **市场 › 添加 › 文件夹或文件**。
2. 选择本文件夹（含 `theme.json` 的那一层）。
3. 点 **继续安装（1 项）**，主题会自动启用。

## 文件

| 文件 | 说明 |
| --- | --- |
| `theme.json` | 格式 2 清单：元数据、字体、形状/排版令牌、浅色与深色颜色令牌 |
| `theme.css` | 可选的克制样式润色 |
| `assets/preview.svg` | 浅色/深色预览图 |

## 校验

- **Kettu `marketplace_check`**：`Ready to publish`，4 个文件 / 28 KB，包结构、字段、SVG 资源与 CSS 全部通过，无对比度告警。
- **对比度复算**（按 Kettu 的 29 组规则、浅深共 99 对）：
  - 浅色最低 `4.63:1`（`switch-on` on `bg-sidebar`，要求 3:1），文字类最低 `5.45:1`（`link` on `bg-subtle`，要求 4.5:1）。
  - 深色最低 `5.16:1`（`text-tertiary` on `bg-raised`，要求 4.5:1）。
- 所有 4.5:1 / 3:1 阈值均通过。
