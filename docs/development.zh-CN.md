# 开发与手动发布

本文所有命令都从仓库根目录执行。项目使用 Xcode 26、Swift 6 和 macOS 14 部署目标，不包含第三方 Swift 包或构建依赖。

## 源码结构与刷新流程

- `Veyra/App/` 保留入口、菜单栏控制器及状态管理。`Monitor/` 包含面板布局、额度、任务列表、任务行和明细，`Settings/` 包含设置视图，`Support/` 包含原生控件和窗口支持。
- `Veyra/Core/Tasks/` 负责本地读取、进程证据、项目归属和分组。`History/` 负责日志、上下文、费用与计时，`Quota/` 负责额度 RPC、重置次数和冷却策略。新增或移动 Core 文件时同步测试 target 的 `membershipExceptions`。
- `Veyra/Development/` 仅在 `#if DEBUG` 下保留本机诊断入口（`Diagnostics.swift`），Release 包不包含任何开发诊断或预览入口。启动参数由 `AppArguments` 在初始化 `NSApplication` 前完成校验。
- 任务和历史数据库分别优先使用数据主目录内的最高版本，缺失项再从 `sqlite/` 补齐。任务读取失败时，保留最近成功时间，将已有任务标为待确认。
- `TaskProjectContextReader` 独立读取数据主目录下的 `.codex-global-state.sqlite`，按文件身份和 SQLite 数据及结构版本缓存明确映射。任务记录不变或读取失败时，已有任务仍会刷新归属。
- 菜单栏从监控状态生成图标和提示。运行数随任务更新，面板按需生成项目分组，任务、祖先或项目映射变化时使分组缓存失效。图标输入未变化时仍允许外观和高亮变化触发重绘。

## 构建与测试

```sh
./scripts/build.sh
./scripts/test.sh
```

测试脚本先运行 XCTest，再使用临时空数据库和假 Codex 子进程检查实际应用的诊断输出与断管处理，不读取真实账号或任务。需要独立构建目录时使用：

```sh
VEYRA_DERIVED_DATA_PATH=/tmp/veyra-tests ./scripts/test.sh
```

`test.sh` 在启动 xcodebuild 前先探测派生数据目录是否可写：探测失败会直接以非零状态退出并提示改用 `VEYRA_DERIVED_DATA_PATH`，而不是让 xcodebuild 在 workspace arena 阶段报出难懂的 `Unable to write to info file`。已存在且属主正确不代表可写，受限环境（例如文件沙箱中的自动化会话）即使目录归当前用户所有也可能拒绝写入。

受限环境还会让 Swift 宏插件失效：`ObservationMacros` 与 `SwiftMacros` 的宏实现需要 `swift-plugin-server`，该辅助进程在文件沙箱下无法正常工作，编译会报 `External macro implementation type ... could not be found` / `produced malformed response`。这与派生数据路径无关，`VEYRA_DERIVED_DATA_PATH` 不能解决；需要为构建进程放行，或改用不受限的构建环境。放行后验证结论与普通开发机一致。

### Codex 固定验证入口

在此仓库的 Codex 会话中使用完整绝对路径，不在外层追加 `cd`、环境赋值、管道或日志重定向：

```sh
/usr/bin/python3 -I -B /Users/zhubowen/Documents/yuzio-ai/veyra/scripts/verify_local.py test
/usr/bin/python3 -I -B /Users/zhubowen/Documents/yuzio-ai/veyra/scripts/verify_local.py test --only-testing VeyraTests/MonitorStoreTests
/usr/bin/python3 -I -B /Users/zhubowen/Documents/yuzio-ai/veyra/scripts/verify_local.py test --only-testing VeyraTests/MonitorStoreTests/testSavingSettingsClearsCachesAndStartsQuotaForNewLocation --only-testing VeyraTests/CoreTests/testRPCHandshakeRepeatedReadsAndSidecarCleanup
/usr/bin/python3 -I -B /Users/zhubowen/Documents/yuzio-ai/veyra/scripts/verify_local.py release-build
```

前缀规则只匹配这条入口命令本身。`cd repo && … 2>&1 | tail -10` 会变成由 `cd`、入口命令和 `tail` 组成的复合命令，后两段不在任何窄范围规则里，因此每次都要人工授权；放宽到能匹配这种复合写法就等于放行任意 shell。工作目录由会话或 `workdir` 指定，日志由入口写入本次的 `build/local-verification/<时间戳>-<随机 ID>/`，失败信息本身带有日志路径，不需要外层管道裁剪。`--only-testing` 可重复，多个选择器在同一次 `test` 中传给 `test.sh`。

`test` 复用 `test.sh`，串联 XCTest、隔离诊断、应用副本清理、验证产物保留回归和配置检查。`release-build` 复用 `build.sh`，检查无签名通用 Release 产物与辅助功能读取工具的 Swift 6 编译。普通 `build.sh` 与 `test.sh` 仍保留原有签名行为；自动入口使用 `--unsigned`。

派生数据与互斥锁位于 `/private/tmp/veyra-local-verification/<仓库路径哈希>/`，避开 Documents 的测试运行器限制。每次实际执行都在 `build/local-verification/<UTC 时间与随机 ID>/` 保留独立日志和 `result.json`。并发调用直接失败，不视为通过。收到 SIGINT、SIGTERM 或执行超时时，入口先终止工作进程组并回收直接子进程，再释放互斥锁；中断结果记为失败，不保存本次成功缓存。清理期间重复终止信号不会跳过回收。固定入口不接受任意派生目录、Xcode 参数或可执行路径。

### 应用副本回收

`build.sh` 在退出时撤销本次构建产物的 LaunchServices 登记，传入 `--clean` 时同时删除构建产物。`test.sh` 在退出时撤销登记并删除测试产生的 `Debug/Veyra.app`。

固定验证入口 `verify_local.py` 在执行结束（成功或失败）和复用成功证据时，按模式清理应用副本。

- `test` 删除临时的 `Debug/Veyra.app`，并撤销缓存的 `Release/Veyra.app` 登记。
- `release-build` 只撤销 `Release/Veyra.app` 登记，保留应用副本供 `launch` 验证后启动。此模式不会删除此前遗留的 Debug 副本。

`verify_release_app.sh` 退出时撤销导出副本和 Veyra 发布归档的登记。归档及 ZIP 文件保持原样，`/Applications` 和 `~/Applications` 中的安装版保留登记。清理或撤销登记失败会使命令失败，不会成为新的成功验证证据。

旧构建目录、验收解压副本和工作树测试缓存可用以下命令集中回收。第一条只列出计划，第二条实际执行并在 `build/app-cleanup/` 保存路径与操作报告：

```sh
/usr/bin/python3 -I -B scripts/cleanup_app_copies.py clean
/usr/bin/python3 -I -B scripts/cleanup_app_copies.py clean --apply
```

脚本只删除已识别为 Veyra 的可丢弃 `.app`，不删除所在目录、日志、ZIP 或 `.xcarchive` 归档。它会撤销失效登记和归档副本的登记；未知位置的实际应用保留。运行中的应用、含符号链接的路径和正在验证的缓存跳过；检测到 `xcodebuild` 时拒绝执行删除。清理与验证共用非阻塞锁，不会停止应用进程。运行中跳过的副本须退出后重试。需要在能读取用户 LaunchServices 数据库和进程表的环境中执行，不能以沙箱返回的空登记结果作为清理成功证据。

Xcode 或 Finder 再次打开归档仍可能重新登记其中的应用；发布验收会再次撤销登记，也可重跑上述回收命令。不要重置整个 LaunchServices 数据库。

### 验证证据与权限

固定入口在成功、失败及处理 SIGINT 或 SIGTERM 时回收本次的测试夹具目录。清理时收到的中断会延迟到清理结束，再以失败退出。独立监督进程在同步命令运行期间持有验证锁，即使入口被强制终止，仍会在超时后终止命令的进程组。固定入口的诊断应用和假 Codex 进程都加入同一个测试进程组。诊断夹具保存在临时状态下的 `tests/<run>/`，脱离 Documents 的权限限制。下一次拿到锁的验证先回收遗留测试夹具。

入口在验证锁内保留本次输出、另外最近两次运行，以及完整测试和 Release 构建成功缓存引用的已提交通过记录。未提交或失败的记录按普通保留周期轮换。过旧的运行目录及其缓存引用会自动移除。入口标记固定 Debug 产物路径（`debug/Build/Products/Debug/Veyra.app`）的归属，后续可回收该路径上缺少应用标识或登记的半成品。需长期留存的日志或产物应及时复制到对应任务的文档目录。临时验证应使用独立临时目录，并在命令退出时清理。

源码、资源、工程、验证脚本、xcconfig、工具链、运行环境与构建产物均未变化时，入口复用相同范围的成功记录，并输出 `SKIP` 和原证据目录；使用 `--force` 可重跑。入口在临时产物和旧证据清理完成后，才原子写入可复用的结果。复用前同时校验原日志的内容哈希与结果文件，删除或损坏证据后会重新执行。失败、证据缺失、运行期间输入变化均不写入可复用记录。局部测试的成功不能替代完整测试。中间修改优先运行相关测试；最终运行一次完整 `test`。已有成功证据后，没有新修改或失败时不重复完整验证。

窄范围规则模板为 `scripts/codex-local-verification.rules`。先校验，再安装到本仓库 `.codex/rules/local-verification.rules`：

```sh
/usr/bin/python3 -I -B scripts/install_verification_rules.py --check
/usr/bin/python3 -I -B scripts/install_verification_rules.py
```

规则只持久放行此绝对路径入口的 `test`、`release-build`。规则不会修改沙箱配置或通用命令权限。项目 `.codex/` 需受信任，安装后重启 Codex；静态匹配通过不能证明当前桌面会话已加载规则。仓库搬迁后需审查并更新模板中的绝对路径。规则信任脚本内容，不校验内容哈希；修改验证脚本或规则需审查。已存在的 `.codex/rules/local-verification.rules` 与模板不一致时安装器拒绝覆盖，需先人工比对再替换，否则旧规则会继续生效。

真实启动与辅助功能读取保留 `prompt` 规则：`verify_local.py launch --language zh|en` 只启动当前已验证的 Release 应用；`verify_local.py ax-read <PID>` 只读取该仓库验证目录下、Bundle ID 为 `ai.yuzio.veyra` 的应用。读取工具不提供点击或字段修改，快照留在本机忽略的 `build/`；macOS 辅助功能权限独立于 Codex 授权。两者不属于自动测试范围。

测试脚本最后运行 `scripts/verify_configuration.py`，只读校验工程配置与打包中 XCTest 无法覆盖的不变量：App Sandbox 关闭、应用 target 开启 Hardened Runtime 且测试 target 关闭、自动签名（Apple Development）、Team 只经未入库的 `Local.xcconfig` 提供（工程文件不含 `DEVELOPMENT_TEAM`）、混合 Info.plist 卫生（手工 plist 只保留 Xcode 无法生成的 key）、`LSUIElement` 菜单栏模式、macOS 14 部署目标、Swift 6 严格并发、应用仍链接系统 `libsqlite3`，以及测试 target 的成员例外覆盖全部共享 Core 源码和本地化资源且无失效条目。传入 `--app` 时同时检查测试宿主二进制的架构。带 `--derived-data` 且存在 Release 构建时，额外检查发行二进制同时包含 arm64 与 x86_64，以及合并后 Info.plist 的完整键集；没有 Release 构建时这些检查显示为跳过。单独运行：

```sh
python3 scripts/verify_configuration.py
```

上面的独立命令只检查源码和工程配置。测试宿主与产物检查使用上方的 Codex 固定验证入口；手动传入 `--app` 时应采用本次构建日志中的实际路径。`test.sh` 优先使用 `VEYRA_DERIVED_DATA_PATH`；未指定且仓库位于 `~/Documents`、`~/Desktop` 或 `~/Downloads` 时，默认派生目录为 `~/Library/Developer/Xcode/DerivedData/Veyra`，其他位置默认为仓库的 `build/`。

脚本按普通文本读取 `project.pbxproj` 与 `Veyra/Info.plist`，不写入任何文件；版本号与 tag 一致性只在 HEAD 存在 `vX.Y.Z` 标签时比较。构建配置直接维护在 `project.pbxproj`，修改不变量时同步更新本脚本的期望值。

构建完成后可直接打开开发产物：

```sh
open 'build/Build/Products/Release/Veyra.app'
```

也可以打开 `Veyra.xcodeproj`，选择 `Veyra` scheme 后运行。默认构建使用自动签名，Team 由 `Local.xcconfig` 提供；Release 同时包含 Apple Silicon 和 Intel 架构。App target 开启 Hardened Runtime，App Sandbox 保持关闭。

工程使用 Xcode 同步文件夹（蓝色目录），`Veyra` 和 `VeyraTests` 中新增或删除的文件会自动反映到工程。`Veyra` 默认属于应用 target，`VeyraTests` 默认属于测试 target。测试额外使用 Core 源码、`MonitorStore.swift`、`UpdateStore.swift` 和本地化资源，这些跨 target 引用维护在 `project.pbxproj` 的 `membershipExceptions` 中；新增、删除或重命名 Core 源码后需手工更新该列表，`verify_configuration.py` 会报出遗漏或失效条目。`Info.plist` 采用混合管理：标准 key 和 `INFOPLIST_KEY_*` 可表达的 key 由 target build settings 生成，手工文件只保留 `CFBundleIconFile`、`NSHighResolutionCapable` 等无法生成的 key；它仅作为构建配置输入，不会复制到资源中。

工程配置与上述 target 成员规则直接维护在 `Veyra.xcodeproj/project.pbxproj`，手工编辑或通过 Xcode GUI 修改均可（版本号、显示名、分类在 General 标签页）。

本机签名身份只写入未入库的 `Local.xcconfig`（由 `Signing.xcconfig` 以 `#include?` 可选包含）。仓库默认为自动签名：克隆后需在该文件填入本机 Team 才能构建，缺失时 xcodebuild 会报签名错误。Team 变更只改 `Local.xcconfig`；在 Xcode Signing 面板更换 Team 会把 `DEVELOPMENT_TEAM` 写回 `project.pbxproj` 并覆盖 xcconfig 层。不要把 `DEVELOPMENT_TEAM`、证书信息或公证凭据提交到仓库。

## 使用 Xcode 手动发布

完整步骤见[手动发布操作手册](release.zh-CN.md)，包括维护者与 Codex 的分工和授权、版本准备、Xcode Archive、Direct Distribution、公证导出、产物验证、签名配置清理、源码标签和 GitHub Release 上传。

日常开发默认使用 Apple Development 自动签名，Team 只由未入库的 `Local.xcconfig` 提供。发布时在 Xcode 核对团队与签名身份，不通过 Signing 面板切换 Team。发布标签中的功能、资源与版本必须对应归档，Archive 后修改这些内容需要重新归档。

## 品牌素材

原始矢量素材位于 `assets/brand/veyra-icon.svg` 和 `assets/brand/veyra-logo.svg`。界面使用从 SVG 导出的透明标志和字标，应用图标为 `Veyra/AppIcon.icns`。导出只裁掉透明留白并调整尺寸，保留矢量路径和渐变；菜单栏和字标随系统深浅色显示，面板图标保留原始配色。Logo 中的文字使用 SVG 指定的本机字体，优先选择 Avenir Next。

修改 SVG 后重新生成素材和标准尺寸 macOS 图标：

```sh
swift scripts/prepare_brand.swift
swift scripts/make_icon.swift Veyra/Resources/VeyraMark.png build/Veyra.iconset
iconutil -c icns build/Veyra.iconset -o Veyra/AppIcon.icns
```

应用、工程和 scheme 均名为 Veyra。默认 Bundle ID 为 `ai.yuzio.veyra`，与正式分发标识一致，详见[发布前的 Bundle ID 核对](release.zh-CN.md#33-核对-bundle-id)。不同标识使用不同的偏好设置。

## 开发检查

当前验证范围、历史归档与发布说明边界见[验证索引](validation.md)。

Debug 构建保留只读命令行诊断模式（Release 构建在初始化 `NSApplication` 前即以退出码 `64` 拒绝所有双横线参数）：

```sh
# 先构建 Debug 应用，再做一次真实只读联调；默认不联网，输出不含邮箱、凭据、标题或会话正文
./scripts/build.sh --debug --unsigned
'build/Build/Products/Debug/Veyra.app/Contents/MacOS/Veyra' --diagnose

# 明确验证联网额度链路
'build/Build/Products/Debug/Veyra.app/Contents/MacOS/Veyra' --diagnose --network
```

核心测试（`./scripts/test.sh` 或 `verify_local.py test`）覆盖：
- 额度窗口、缓存、`AccountSnapshot` 套餐显示名称（[套餐显示名称映射](plan-display-names.md)）与重置次数解析；
- 单次扫描历史读取器 `TaskDetailReader`（API 参考费用、并行工具耗时与首 Token 延时、增量读取、文件替换与截断）；
- 本地任务读取、父子任务家族、状态合并、进程证据、只读 SQLite；
- 单次调用 `AppServerClient` 的 RPC 握手、断管错误分类与下一次请求恢复、超时与隐私边界；
- `CodexSettingsStore` 路径校验与并发版本控制、`ShortcutStore`、`UpdateStore`、面板与设置窗口尺寸及双语本地化一致性；
- Debug 应用的隔离诊断与启动前拒绝测试。已移除的命令和不支持的参数返回退出码 64，标准输出为空，标准错误只含固定提示。该测试不运行 Release 应用。

界面与原生材质（浅色、深色、减少透明度、增加对比度、长列表滚动、弹窗动态收缩、键盘焦点和 VoiceOver）通过打开实际构建的菜单栏应用人工检查（可使用 `verify_local.py launch` 或 `open 'build/Build/Products/Release/Veyra.app'`）。状态栏优先展示 Codex 同组的最多两个额度窗口，按周期从短到长排列（五小时额度在左、周额度在右），数字与弧线按各窗口余量独立配色。

更新设置与本地化状态由 `UpdateStoreTests` 使用假网络、独立偏好设置与可控时钟验证，不请求真实 GitHub 接口。任务家族的历史专项结果见[父子任务卡片验收](history/task-family-validation.md)。
