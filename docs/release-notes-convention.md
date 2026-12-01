# 发布说明规范

发布正文（GitHub Release notes）的样式以 [.github/RELEASE_NOTES_TEMPLATE.md](../.github/RELEASE_NOTES_TEMPLATE.md) 为模板，采用人工复制与核对方式维护，确保每个版本的发布说明结构一致、不发生样式漂移。

说明正文存放在 `docs/releases/`：一个 tag 一个文件，文件名必须是 `v<major>.<minor>[.<patch>].md`，并与文内变更链接的 tag 一致。

## 固定样式（发布前人工核对）

1. 双语说明以语言导航行开头（`<a href="#english">English</a> | <a href="#简体中文">简体中文</a>`），顺序为先英文（`<a id="english"></a>`）、后简体中文（`<a id="简体中文"></a>`）。
2. 标题级别只使用两种：`##` 语言、`###` 小节，不使用更深或更浅的标题。
3. 小节名取自固定词表并保持顺序，不得重复或调序：
   - **英文**：`New`、`Changed`、`Fixed`、`How it works`、`Engineering`、`Known limitations`、`Requirements`、`Installation`
   - **简体中文**：`新增`、`变更`、`修复`、`实现方式`、`工程质量`、`已知限制`、`系统要求`、`安装`
4. `Requirements` / `系统要求` 与 `Installation` / `安装` 必须保留（内容保持样板原文）；其余没有内容的小节整节删除。
5. 每个语言块以变更链接收尾：`compare/<上一 tag>...<tag>`（首个版本可用 `commits/<tag>`），链接中的 tag 必须等于文件名。
6. 发布附件名恒为 `Veyra.zip`，不带版本号。
7. 正式提交前，手工替换 `{{PRODUCT}}`（`Veyra`）、`{{VERSION}}`、`{{ASSET}}`（`Veyra.zip`）、`{{CHANGELOG_URL}}`、`{{ONE_LINE_SUMMARY}}` / `{{一句话概述}}` 等全部 `{{...}}` 占位符，并删除模板中的 `<!-- ... -->` 写作提示。

## 日常工作流

```sh
cp .github/RELEASE_NOTES_TEMPLATE.md docs/releases/v1.4.0.md
# 填写正文，替换占位符，删掉用不到的小节与全部 <!-- 提示 -->
git add docs/releases/v1.4.0.md
gh release create v1.4.0 Veyra.zip --title v1.4.0 --notes-file docs/releases/v1.4.0.md
```

- 发布标题恒等于 tag（如 `v1.4.0`），附件使用不带版本号的 `Veyra.zip`。

## 本仓库的既有说明

`docs/releases/` 里 v1.0.0–v1.3.2 的说明已按本规范整理过结构，其中 v1.0.0 依据 GitHub 上已发布的正文整理。其中 v1.2.1、v1.3.0 的安装小节保留了当时实际发布的带版本附件名（`Veyra-vX.Y.Z-macos-universal.zip`），是既成事实；从新版本起一律使用不带版本号的 `Veyra.zip`。
