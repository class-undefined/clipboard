# 验证记录

验证环境：Xcode 27.0 / Swift 6.4 / macOS 27 SDK / Apple Silicon。应用最低支持 macOS 14，未在 macOS 14 或 Intel 硬件上实际运行验证。

## 自动化

`swift test`：17 项测试，0 失败。

- 内容分类、URL 与 HEX 识别。
- 跨剪切板条目的敏感标记过滤。
- 20 MB 限制。
- 多文件列表保留。
- 去重时保留收藏与分组。
- 搜索、类型过滤与清理历史时保护收藏。
- 超过保留上限时淘汰旧历史。
- 本地保存与重载、文件访问权限。
- 损坏的历史文件不被覆盖。
- 富文本 / 纯文本回写。
- PNG 图片读取、预览与回写。
- 真实计时器监听独立命名剪切板，暂停与恢复后跳过暂停期间的内容。
- 自定义快捷键的展示顺序、编码往返、默认值与偏好持久化。
- 副屏负坐标与侧边 Dock 下的完整屏幕宽度、底部 Dock 避让、短屏高度限制。
- 指针选中不触发滚动请求，方向键选择才发起滚动。

所有剪切板测试使用独立命名剪切板，存储测试使用临时目录。

## 界面实际检查

通过原生应用自动化操作演示实例完成：

- 检查主面板、卡片、设置面板截图。
- 搜索 `figma`，显示对应链接与颜色两条结果。
- 切换收藏，显示固定收藏与分组中的内容。
- 方向键选择代码卡片，空格打开完整预览，再关闭。
- 新建「设计素材」分组，确认分组与空状态出现。
- Esc 收起窗口，⇧⌘V 再次唤出。
- 在设置中将唤出键录制为 ⇧⌘B，确认设置面板不会被录制按键误收起；随后从 Finder 使用新组合收起并重新唤出，最后通过 Delete 恢复默认 ⇧⌘V。

`docs/preview.png` 是应用自身渲染的演示内容快照。

全宽、玻璃材质、深色外观和紧凑布局的审理记录见 [UI-REVIEW.md](UI-REVIEW.md)。原生窗口已检查全宽浅色、深色、800 × 392 pt 紧凑效果降级预览，以及方向键选中后打开对应内容预览、紧凑模式滚动至最后一张卡片。

## 构建产物

`./scripts/build-app.sh` Release 构建成功。应用包约 2.3 MB。

`codesign --verify --deep --strict dist/Cliplet.app` 通过。

`plutil -lint dist/Cliplet.app/Contents/Info.plist` 通过。

## 尚未验证

- 跨应用自动粘贴：当前未授予应用辅助功能权限，未进行实际注入验证。
- 登录后自动启动：未修改本机登录项，未进行注销 / 重启验证。
- Developer ID 签名、公证与其他设备分发。


### 设置与关于更新验证（2026-09-05）

- `swift test`：20 项测试通过；新增设置窗口坐标、滚轮边界与头像缓存生命周期测试。
- 原生 UI 实测：齿轮打开独立标准设置窗口；通用与关于可切换，GitHub 头像加载成功，缓存文件已写入。
- 800 × 392 pt 演示窗口内，垂直向下滚动一页后水平滚动条从 0 变为 0.34875。
- 紧凑预览确认移除标题与副文案，数量位于底部，首卡左侧保留 28 pt 留白。窗口居中通过几何测试验证；实际多屏仍需多显示器验证。


### 交互细节修订（2026-09-05）

- 卡片背景裁切、独立阴影和边框统一使用 14 pt continuous 圆角；固定的轻阴影不再包含动画边框，选中仅叠加 2 pt 描边透明度变化。
- 水平滚动条改为 3 pt 胶囊指示器，140 ms 淡入；停止滚动 650 ms 后，以 280 ms 淡出。位置监听覆盖滚轮、触控板和键盘滚动；支持拖拽与辅助功能增减，减少动态效果时取消渐变。无溢出时不显示。
- 通用 / 关于使用 GlassEffectContainer 和原生 glassEffect 选中表面，旧系统使用 material 降级。
- 快捷键配置由 LabeledContent 改为 32 pt 高的 HStack，标签与 132 × 28 pt 录制框垂直居中，避免分组表单自动换行拉高。
- 实际窗口截图验证了滚动条运动时显示与空闲隐藏、玻璃标签、快捷键单行对齐。新增空闲延迟重置与无溢出隐藏测试；共 21 项测试通过。


### 直接粘贴修复

立即隐藏面板同步执行，避免未释放焦点即发送按键；激活目标后每 50 ms 检查一次，连续两次确认目标在前台且 Command / Shift / Control / Option 均已松开，最多等待 2 秒。使用独立事件源向指定进程发送 Cmd-V。再次唤出或退出取消待发送任务，超时显示手动粘贴提示。授权按钮同时启用直接粘贴，实时刷新 AX 授权状态并提供当前应用定位入口。

23 项测试通过，覆盖目标未激活 / 已退出 / 修饰键未松开的等待条件。实际设置页检测当前构建 AXIsProcessTrusted 为 false；受该系统权限阻挡，尚未验证跨应用实际插入文本。用户需为当前运行的应用重新授权，再进行端到端粘贴验证。DMG 已重新构建并验证。


### 签名与授权状态一致性

发现本地构建使用 ad-hoc 签名，designated requirement 为 cdhash，代码更新会改变身份；钥匙串查询结果为 0 个有效签名身份。构建新增 CLIPLET_SIGNING_IDENTITY，使用指定证书签名，错误时不回退 ad-hoc；默认本地签名明确提示重新授权风险。没有弱化指定要求，也没有修改 TCC 数据库。

AccessibilityPermission 统一检查 AXIsProcessTrusted 与 CGPreflightPostEventAccess，每秒及应用重新激活时刷新。设置开关和底栏取“用户偏好 AND 权限”，实际粘贴发送前仍复检。未授权时显示等待说明及取消入口；检查权限不会隐式开启偏好。新增四种偏好/授权组合测试。证书签名跨版本授权保留需要提供有效签名身份后才能完成实测。


### class-undefined 本地自签名

新增 setup-local-signing.sh：专用 RSA 3072 / SHA-256 代码签名证书，有效期 3650 天，digitalSignature + codeSigning，用于自用构建。钥匙串中原有同名证书为过期 TLS 证书，因此保留原证书并按新代码签名证书的指纹定位。私钥存入登录钥匙串，临时文件权限受 umask 077 保护并清理；用户级信任限定代码签名用途。build-app.sh 自动复用持久化指纹，不会每次生成新证书。首次签名身份迁移仍需辅助功能重新授权；后续权限持久性需要实际 TCC 验证。

自签名校验通过：复制应用，将 CFBundleVersion 从 1 改为 2，用同一证书重新签名，两份 designated requirement 完全一致，均为 com.cliplet.mac + 固定证书指纹；更新副本通过旧版本要求验证。DMG 校验通过。该测试验证代码身份兼容性，未替代系统辅助功能授权的端到端验证。


## Jev 智能推荐（2026-09-20）

验证环境：Xcode 27.0 / Swift 6.4 / macOS 27 SDK / Apple Silicon。

### 自动化

`swift test`：94 项测试，0 失败。

Jev 相关新增覆盖：

- 候选集裁剪：条数上限收敛、排除应用永不入选、候选 ID 稳定且连续。
- 出网前裁剪：超长文本截断、图像候选声明内容不可读、文件候选携带名称与扩展名。
- 请求形状与 TypeSafe System One 契约一致；指纹忽略候选顺序但跟踪内容变化。
- 解码：答案按 `type` 字段分派；未知答案类型直接解码失败，而不是静默取默认值。
- 置信度门控：高置信 `pick` 生成推荐；`uncertain`、低于阈值、答案在候选集之外、缺少 `pick` 均不生成。
- 掩码：短密钥整体掩码、文本保留首尾、凭据级先掩码密钥串再降级、财务级只掩码数字串、链接保留主机、凭据链接连主机一并掩码、文件名保留扩展名；图像掩码在不同级别产生不同像素；敏感度缺失或未知一律回退到掩码。
- 凭据：加解密往返与文件权限、换机无法解密同一文件、篡改密文被拒绝、清除后文件消失、解密失败如实报告而非当作未配置。
- 推荐槽位：无推荐时行为与接入前一致；有推荐时占据首槽并顺延快捷键编号；焦点跟随槽位；关闭推荐与禁用 Jev 均清空槽位；设置在重启后保持，全新安装保持默认值而非归零；无凭据时报告而不发请求；自动触发受限流而手动触发不受限；禁用或暂停状态永不请求。
- `GlassCompatTests` 钉住编译期与运行期两条分支的一致性：`compiler(>=6.2)` 时 `hasLiquidGlass` 必须为真，macOS 26 以下 `usesLiquidGlass` 必须为假，避免换工具链后静默退回材质而无人察觉。

### 工具链升级到 Xcode 27.0

`swift build` 与 `swift build -c release` 均 0 警告 0 错误。Liquid Glass 分支（`#if compiler(>=6.2)`）现在是编译期生效的那条，不再是回退路径。

`scripts/build-dmg.sh` 端到端执行通过：Release 构建、图标生成、ad-hoc 签名、`codesign --verify --deep --strict`、`hdiutil create` 与 `hdiutil verify` 全部成功，产物 `dist/Cliplet-1.0.0-arm64.dmg` 校验和 VALID。

`hdiutil create -volname -format` 在 macOS 27 上会打印弃用警告，建议改用 `diskutil image create from/blank`。实测该替代命令：无 `zlib-level` 压缩级别参数（同一测试源 12800 字节 vs `hdiutil` 12583 字节），且没有对应的 `verify` 子命令，会让脚本失去「校验通过后才删除旧构建」这一步。因此本轮保留 `hdiutil`，仅记录弃用状态；待 Apple 移除或补全 `diskutil` 能力后再迁移。

### 界面实际检查

`swift run Cliplet --demo --demo-suggestion --snapshot /tmp/cliplet-suggestion.png` 渲染成功，面板包含标签页、搜索框、类型筛选、卡片条与底栏。放大左侧确认推荐卡占据首槽、被推荐的条目不再重复出现在卡片条中。

### 尚未验证

- 真实 Jev 请求：未使用有效凭据连通 TypeSafe 服务，端到端推断质量与线上限流表现未实测。
- 焦点输入框文本采集：依赖辅助功能授权，未在本机完成授权后的实际取值验证。
- 推荐浮窗在真实多显示器与全屏应用下的定位表现。

### 分支状态

`jev-suggestion` 已推送至 `origin`，upstream 已设置，远程 ref 与本地 HEAD 一致（`adbf353`）。分支领先 `master` 两个提交：

| 提交 | 内容 |
| --- | --- |
| `dc3c51e` | Jev 接入主体：上下文推断、掩码展示、加密凭据、Xcode 27 兼容层（20 文件，+2907/−79） |
| `adbf353` | 演示入口与 Xcode 27 验证记录（7 文件，+120/−4） |

尚未合并到 `master`，也未创建 PR。

### 自动推荐不触发的修复（2026-09-20）

现象：编译安装后，设置里已开启 Jev 与「切换到输入框时自动推荐」，实际不产生任何推荐。

定位：

- 用应用自身的客户端代码与已保存的凭据直连 `https://api.typesafe.ai`：`GET /v1/models` 返回 `jev-latest` 与 `jev-preview`；`POST /v1/systemone` 返回 HTTP 200，`pick` 置信度 0.78，门控产出推荐。鉴权、协议、解码、门控四条链路都正常，问题在客户端触发侧。
- `AppDelegate` 中 `FocusWatcher` 的生命周期只订阅了 `$jevEnabled` 与 `$jevAutoOnFocus` 的**变化**（`dropFirst()`），启动时没有同步一次。两个设置在下次启动前就已是 `true` 时，订阅的初值被丢弃，监听永远不启动，自动推荐整条链路静默失效；重启不会自愈，只有在同一次运行里手动拨动开关才会开始工作。

修复：

- 新增 `FocusTriggerCoordinator`（`FocusWatcher.swift`）：用 `CombineLatest` 订阅两个设置且不丢弃初值，订阅当下即按当前设置同步一次，之后跟随变化。`FocusWatching` 协议让替身可注入。
- `AppDelegate` 移除 `syncFocusWatcher()` 与 `focusWatcherRunning`，改由协调器负责。
- 补上界面缺口：`jevStatus` 原本只写不显示，「没有推荐」与「请求失败」在界面上完全一样。现在没有推荐卡片时，面板底栏显示状态（推断中 / 尚未配置 / 置信度低于阈值 / 响应解析失败等）；设置页常驻显示「最近一次推断」。未配置密钥时自动触发也写入状态，不再静默返回。

验证：

- `swift test`：98 项测试通过（新增 4 项 `FocusTriggerCoordinatorTests`）。`testStartsImmediatelyWhenSettingsWereAlreadyOnBeforeLaunch` 在重新加上 `dropFirst()` 后确实失败（`isRunning` 为 false、替身未被创建），确认测试钉住的正是这个回归。
- `swift build -c release`：0 警告 0 错误。

尚未验证：

- 面板底栏状态文案与推荐卡片的实际观感。
- 自动触发（切换输入框）的实测：依赖辅助功能权限，签名身份变更后需重新授权。

### 鼠标 / 菜单栏触发（2026-09-20）

Jev 原本只有 ⌃⌘J 一个入口，鼠标无法触发。右键菜单新增「✦ 让 Jev 推荐」/「✦ 让 Jev 重新推荐」（推断中显示为禁用态），仅在启用 Jev 时出现；已有推荐时仍保留「✦ Jev 推荐：<标题>」打开浮窗。

用户明确要求的触发（快捷键、右键菜单、浮窗「重问」）统一走 `requestJevFromUser()`，不再受「有推荐时自动弹出浮窗」开关限制——关掉自动弹出时，手动触发否则会没有任何回话。失败或没有推荐时清掉该标记，避免下一次自动触发意外弹出浮窗。

### 固定签名身份与重新安装（2026-09-20）

`security find-identity -v -p codesigning` 此前为 0 个有效身份，`~/Library/Application Support/Cliplet/Signing/` 不存在，此前所有构建都是 ad-hoc。本轮执行 `scripts/setup-local-signing.sh` 建立固定身份 `class-undefined`（指纹 `16CA7F918F2452512BEC526ECFF8561349493198`，已写入 `identity.txt`），随后 `scripts/build-app.sh` 自动复用该身份签名。

构建产物的 designated requirement：

```
identifier "com.cliplet.mac" and certificate leaf = H"16ca7f918f2452512bec526ecff8561349493198"
```

按证书而非 cdhash 判定，重新构建不会改变身份。应用以 hardened runtime（`flags=0x10000`）签名，`codesign --verify --deep --strict` 通过，DMG `hdiutil verify` 校验和 VALID。DMG 已挂载替换 `/Applications/Cliplet.app` 并启动，进程无崩溃报告。

端到端实测（新装实例自身的网络日志，非探针）：

```
14:26:37  sent request, body S 6957        （经 127.0.0.1:7890 代理）
14:26:37  received response, status 200
14:26:37  task success {response_status=200, protocol="h2", response_bytes=1630}
```

即启动时的面板触发完成了真实推断请求并拿到 200，客户端到服务端的链路在安装后的应用里成立。

尚未验证：

- 辅助功能授权：签名身份由 ad-hoc 换为证书后 TCC 需重新授权，本机授权状态未确认；自动触发与直接粘贴依赖它。
- 右键菜单项的实际点击效果。

### 手动触发、菜单栏加载态与指针浮窗（2026-09-20）

三项要求：手动触发必须有回话（哪怕「没有推荐」）、加载态体现在菜单栏图标并带转动动画、推荐在指针旁独立浮窗里而不是主面板或图标 popover。

**触发一律有终态。** `JevOutcome` 收敛为 `running` / `suggested` / `declined(原因)` 三种，没有第四种「什么都没有」——按下快捷键却毫无反应是最难排查的失败。`requestSuggestion()` 的每条前置拒绝（未启用、已暂停、没有密钥、历史为空、候选全在排除列表）都写入 `jevStatus` 并发出 `didChangeJevState`，浮窗据此显示具体原因与「重问」按钮。

**菜单栏加载态。** 新增 `StatusIcon`（替代原 `CopyFeedback`），成为菜单栏图标的唯一持有者。此前 `CopyFeedback` 自带一个 `NSImageView` 而 `AppDelegate.updateStatusIcon()` 又设 `button.image`，有推荐时会叠出两个图标；现在 `button.image = nil`，状态全部走子视图。三种外观由 `StatusIconState(loading:hasSuggestion:)` 决定，加载优先于推荐圆点。转动用 `symbol.addSymbolEffect(.rotate, options: .repeating)`，`RotateSymbolEffect` 的持续旋转要 macOS 15，最低系统是 macOS 14，旧系统上只换图标不转；「减少动态效果」打开时同样不转。

**指针浮窗。** `SuggestionPopover`（图标下 popover）删除，改为 `SuggestionPanel`：`.borderless + .nonactivatingPanel` 的 `NSPanel`，落在指针右下方，右边或下边放不下就翻到左/上，最后钳进可视区域。内容为首选大卡片（掩码预览 + 敏感度说明）加「其他候选」列表，↑↓ 选择、↵ 粘贴、esc 收起，只在选择或 esc 时收起，不做定时消失。主面板的建议卡片与「切换到输入框时自动推荐」「有推荐时自动弹出浮窗」「浮窗停留 N 秒」三个设置一并移除，`FocusWatcher` 与 `JevTrigger` 随之删除——所有触发都是手动的。

验证：

- `swift test`：115 项测试通过。新增 `StatusIconStateTests`（3 项）与 `SuggestionPanelLayoutTests`（8 项，覆盖右下默认、向左翻、向上翻、四角钳位、矮屏、各状态高度、候选数封顶、固定宽度）；`JevStoreTests` 新增 `testEveryManualTriggerEndsInAReportedOutcome`（5 种拒绝各带原因）、`testEveryManualTriggerAnnouncesItselfOnDidChangeJevState`、`testRunningIsReportedWhileTheRequestIsInFlight` 等。
- `swift build -c release`：0 警告 0 错误。
- 菜单栏动画用一次性 AppKit 探针实测（探针已删除）：加 `.rotate` 时 0.25 秒间隔采 5 帧得 5 个不同位图，去掉效果做对照得 1 个，确认图标真的在转而不是静态换图。
- 浮窗落点用 `--demo --demo-suggestion` 实跑打印：指针 (2520, 204)、浮窗 344×414、可视区 (0, 0, 2560, 1410)，落点 (2162, 218)。右侧 2534+344 超出 2550 故向左翻，下方 204−428 为负故向上翻，两轴都在边界内。
- 浮窗内容以 `--snapshot` 留档检查：344×414 面板，标题栏「Jev 推荐 / 准备粘贴到 …·置信度 94%」、首选卡片、掩码代码预览、掩码说明、三条候选（11% / 6% / 3%）、底部按键提示，均按预期渲染。

本轮修掉的一个实际缺陷：`resize()` 原本在窗口不可见时提前返回，导致首次弹出只设尺寸不设原点，浮窗会落在 (0,0)。现在无论可见与否都按锚点重算原点。同一次复查还去掉了屏幕查找里的 `NSScreen.main!` 强解包——`resize()` 现在在窗口隐藏时也会执行，而屏幕重配期间 `NSScreen.main` 可能为 nil。

打包与安装：`scripts/build-dmg.sh` 端到端成功，DMG 校验和 VALID；挂载替换 `/Applications/Cliplet.app` 后 `codesign --verify --deep --strict` 通过。签名身份为固定证书而非 cdhash：

```
designated => identifier "com.cliplet.mac" and certificate leaf = H"16ca7f918f2452512bec526ecff8561349493198"
flags=0x10000(runtime)
```

即重新构建不会改变身份。安装后的二进制实跑两次均无崩溃报告：`--demo --demo-suggestion --snapshot` 产出 344×414 的浮窗快照（与预期尺寸一致），常规启动进程存活。

尚未验证：

- 浮窗观感与键盘操作的实机手感（↑↓ 切换、↵ 粘贴、esc 收起、点击外部收起）。
- 菜单栏图标转动动画的实际观感。
- 直接粘贴的兜底路径：辅助功能未授权、原应用已退出、按键未松开三种情况下是否都给出可读提示。
- 右键菜单项的实际点击效果。
