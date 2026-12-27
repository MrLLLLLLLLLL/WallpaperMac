# 贡献指南

感谢你改进 WallpaperMac。项目是 macOS 13+ 的 Swift Package：UI 使用 SwiftUI/AppKit，领域模型与可测试策略位于独立的 `WallpaperMacCore` target。最新发布版本为 **1.0.0（2026-12-26）**。开始改动前请阅读 README（[简体中文](README.md) · [English](README.en.md)）、[安全政策](SECURITY.md) 和现有 [更新记录](CHANGELOG.md)。

本项目采用 [MIT](LICENSE)。提交代码即表示你有权提交，并同意贡献按同一许可证发布。

## 1. 产品边界与改动原则

- 先阅读现有 Issue，避免重复工作；新功能先描述具体的本地壁纸工作流、边界和失败行为。
- 涉及 UI、队列、导入格式、持久化、系统设置或锁屏同步的改动，先写简短设计说明。
- 不要提交私人壁纸、用户资源索引、日志、Cookie、证书、密钥、签名身份或完整用户目录。
- 不引入自建账号体系或云同步。Steam 创意工坊支持访客查询，登录后优先使用 Steam 社区。社区浏览和 SteamCMD 下载分别管理登录状态，切换账号时清空查询缓存。
- 预设默认隐藏，勾选「显示预设」才与普通壁纸一起展示。搜索、翻页、预加载和链接查询都要遵循此开关。下载导入只接受可独立播放的视频、独立网页和可解析的 Scene 项目。Application、未知类型和依赖其他壁纸的预设仅供浏览。
- 不为了简单需求引入第三方依赖。扩展 JSON 数据模型时，必须为旧记录提供可预测的默认值、迁移路径和回归测试。
- 发布、打标签、上传 Release 只在维护者明确要求时进行；普通功能提交不自动发版。

## 2. 本地开发

```bash
git clone <你的仓库地址>
cd WallpaperMac
swift --version
cargo --version
./scripts/build-scene-renderer.sh
swift build
swift run WallpaperMacCoreTests
```

生成可启动的 App Bundle：

```bash
./scripts/package-release.sh
open dist/WallpaperMac.app
```

`package-release.sh` 会重新创建 `dist/WallpaperMac.app`、写入版本信息、内置 ffmpeg 及动态库并做 ad-hoc 签名，不做 Developer ID 或 Apple 公证。`.build/`、`dist/` 均已被 `.gitignore` 排除。

## 3. 代码组织

- `Sources/WallpaperMacCore/`：可复用模型、JSON 存储、队列/布局契约、更新验证、快捷键模型和纯策略。这里应尽量不依赖 AppKit 窗口生命周期，便于核心测试。
- `Sources/WallpaperMac/`：SwiftUI 视图、AppKit 窗口、状态栏、显示器发现、播放器、更新生命周期、快捷键注册和锁屏同步。
- `Sources/WallpaperMacCoreTests/main.swift`：自建可执行回归测试 runner，不使用 XCTest。新增测试函数后必须注册到 `tests` 数组，否则不会运行。
- `Templates/`：离线网页模板，资源必须相对路径且不依赖网络。
- `scripts/`：构建、签名、发布、运行时测试和共享测试状态守护库。

### 持久化与兼容性约束

用户侧导入与存储方式见 [README 的使用指南](README.md#2-添加本地壁纸或网页)；字段与目录布局以 [`WallpaperStore`](Sources/WallpaperMacCore/WallpaperStore.swift) 和 [`LibraryResourcePaths`](Sources/WallpaperMacCore/LibraryResourcePaths.swift) 为准，迁移、恢复与写盘边界以实现和核心回归覆盖为准。

- managedCopy 资源使用 `Assets/{UUID}/{原始文件名}`；旧 `Assets/{UUID}-{原始文件名}` 必须在加载时迁移，不能只改新导入路径。
- 外部引用只能移除索引记录，不能删除用户原文件；托管副本才可以由应用删除。
- 修改 sourceURL、entryURL、thumbnailURL、playbackURL 或恢复逻辑时，同时考虑 `wallpapers.json` 与 `wallpapers.json.bak`。
- 恢复标记未清除前，不允许保存布局迁移或执行可能删除资源的孤儿清理。
- 队列/分配/档案写盘共享防抖写器时，每次调度必须携带完整快照，不能只携带某个域的部分状态。
- 不要把用户播放意图与系统挂起混为一谈：睡眠、锁屏、全屏和电池策略不得擅自改写保存的 `isEnabled/isPlaying` 意图。

### 系统集成约束

- 快捷键使用 Carbon，修饰键必须转换为 Carbon mask，不能直接保存 `NSEvent.ModifierFlags`。新组合先注册成功再替换旧组合；失败不得覆盖旧偏好。
- 普通全局热键非独占，系统预检和 Carbon 错误不等于能枚举所有第三方冲突，UI/文档必须保留这一限制。
- 锁屏同步默认关闭。macOS 26 及以上经确认后临时替换当前用户的 Apple 航拍视频，保留可恢复的原件。仅在较旧的系统上使用 `NSWorkspace.setDesktopImageURL` 同步静态画面。测试使用临时目录和注入的系统接口，避免触碰实际航拍文件、共享图片缓存或系统墙纸进程。不要修改 FileVault、预启动或登录窗口文件。
- 更新安装必须复用现有 SHA-256、Ed25519、安装锁、原子交换、健康握手和回滚链路，不另写绕过验证的安装路径。

## 4. 测试要求

按改动范围运行验证，日常迭代优先使用筛选后的核心测试；准备发布时再运行完整闸门：

```bash
# 定向核心测试
./scripts/test.sh core "browse query"

# 模板校验、Debug 构建和定向核心测试
./scripts/test.sh quick "web wallpaper"

# 隔离验证锁屏同步、旧版恢复、Scene 渲染与视频编码（需要 macOS 图形会话）
./scripts/lock-screen-runtime-test.sh

# 隔离验证自动检查、通知去重与延后提醒，使用模拟发布数据和通知接收器
./scripts/update-runtime-test.sh

# 模拟 Steam 社区登录、过期、退出、重试和迟到的查询结果
./scripts/workshop-session-runtime-test.sh

# 完整发布验证（含上述构建、核心测试和运行验证）
./scripts/test.sh release

git diff --check
```

`WallpaperMacCoreTests` 支持 `--filter <名称片段>` 和 `--list`。筛选不跳过发布闸门中的覆盖；它让开发时能快速反馈相关领域测试，最终仍需按改动风险运行完整回归。

核心测试只依赖 `WallpaperMacCore`，适合覆盖：

- 模型编解码与旧 JSON 默认值
- 导入、删除、重定位、资源路径迁移、备份恢复和孤儿清理
- 队列/绑定/调度、显示器身份和布局纯逻辑
- 视频容器、流式生命周期和网页授权纯逻辑
- 快捷键结构、更新节流、锁屏文件恢复、图片与航拍缓存的合计占用、双阈值清理以及手动清理的预览与复核

真实 AppKit、Carbon、AVPlayer、WKWebView、菜单栏、DMG、签名和更新安装依赖本地 macOS 图形会话。准备发布时运行：

```bash
./scripts/test.sh release   # 已包含内存回归与版本一致性校验
./scripts/build-release.sh
```

按需进行人工验收：

- 图片、视频、网页各至少一个导入、预览、应用、暂停/恢复和删除流程。
- 多显示器应用、热插拔、全屏暂停、睡眠/锁屏恢复、隐藏模式切换。
- 自定义快捷键、系统冲突回滚、重启后的偏好保留。
- 锁屏开关、当前壁纸变化、网页快照、视频和场景静音循环、轮播限频、隐藏壁纸、异常中断恢复与外部文件冲突。
- 只在隔离的用户目录和独立偏好设置域中模拟锁屏缓存、视频、备份和废纸篓。验证手动清理可取消，确认后只移动已预览并复核通过的旧 BMP。
- 自动清理须默认关闭。测试两项上限的校验、保存、取消、重启、到达上限时按使用时间清到目标，以及中途停止。覆盖目录变更、打开中的文件、备份不可读、受保护文件超过目标和旧版静态同步恢复。不得在开发机真实系统缓存上验证删除。
- 壁纸详情与配置切换、未应用的配置草稿、切换选中壁纸和队列设置页。
- 队列连续切换后的资源释放、播放器内存和更新安装/回滚。

运行时脚本可能启动/终止测试 App、修改临时 defaults 并调用录屏或辅助功能；不要在无人值守的真实工作会话中运行。`scripts/lib/test-state-guard.sh` 负责备份和恢复偏好与 Configuration，新增测试写新偏好键时应同步加入清理列表。

## 5. 提交与 Pull Request

- 一个提交聚焦一个可审查目的，例如 `fix: 修复队列切换后的播放器释放` 或 `docs: 重构安装与数据说明`。
- PR 描述说明用户可见行为、受影响资源类型、兼容性、系统边界，以及实际执行过的验证命令。
- 不把 `dist/`、`.build/` 或无关格式化改动混入功能 PR。
- 修改功能、使用说明或构建流程时，请同步更新 `README.md` 和 `README.en.md`，检查语言切换和目录链接。
- 影响版本行为时更新 `CHANGELOG.md`；发布说明应写入对应版本章节，供用户和 GitHub Release 共用。
- 不要通过 PR 修改发布公钥、签名密钥或真实用户数据。

## 6. 发布流程

只有维护者明确要求时才执行：

1. 确认 `VERSION`、`ApplicationVersionInfo.developmentFallbackVersion`、两份 README 的版本号与下载链接、`CHANGELOG.md`、`SECURITY.md` 和本指南已同步，工作区干净。
2. 设置 `WALLPAPERMAC_UPDATE_SIGNING_KEY` 与 `WALLPAPERMAC_UPDATE_SIGNING_PUBLIC_KEY`（worktree 中指向主 checkout），运行 `./scripts/test-release.sh`，必须输出 `ALL_RELEASE_TESTS_PASSED`。
3. 运行 `./scripts/build-release.sh`，生成同源 ZIP、DMG、`.zip.sig` 和 `SHA256SUMS.txt`。缺私钥时 fail-closed；`WALLPAPERMAC_ALLOW_UNSIGNED=1` 只供本地开发。
4. 运行 `./scripts/publish-release.sh --yes`，创建标签、推送、创建 Release 上传四个产物，并自动用生产模式 `update-artifact-smoke.sh` 校验线上产物，要求输出 `PUBLISH_RELEASE_PASSED`。
5. 真机升级验收：从上一版本检查更新，确认退出、替换、自动重启，壁纸库/队列/分配保留，再次检查显示最新，必要时验证 `.previous` 回滚。

注意：`secrets/` 和更新私钥永不提交；发布公钥内嵌于 `Sources/WallpaperMacCore/Update/UpdateSignature.swift`。worktree 缺少 gitignored 私钥/公钥时，分别用 `WALLPAPERMAC_UPDATE_SIGNING_KEY`、`WALLPAPERMAC_UPDATE_SIGNING_PUBLIC_KEY` 指向主 checkout。正式对外分发前完成 Developer ID 签名和 Apple 公证。0.2.8–0.2.13 用户需用最新 DMG（至少 0.2.15）手动覆盖安装一次，发布说明必须保留该指引；0.2.14 用户应尽快升级以避开持久化缺陷。
