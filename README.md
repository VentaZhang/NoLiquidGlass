# NoLiquidGlassDark (2.0.0)

`NoLiquidGlassDark` 是基于 `NoLiquidGlass` 的增强版 Theos 插件（`arm64` / `rootless`）：

- **始终开启原版「去除强制液态玻璃」黑名单**：在注入的 App 进程内拦截 `NSUserDefaults` 和 `CFPreferences` 对 `com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck` 与 `com.apple.SwiftUI.IgnoreSolariumOptOut` 的读取，始终返回 `NO`/`false`，避免全局强开液态玻璃时导致目标 App 闪退。
- **不包含任何底栏透明穿透 / 底部边缘模糊移除代码**：完全剥离 `LiquidTabFix` 的 Liquid Glass / `UITabBar` / `UIScrollView` 相关 Hook。
- **新增三档深色模式与三指长按面板**：在任意普通 App 窗口内 **三指长按屏幕 0.7 秒** 呼出设置面板，支持 `关闭 / 按时间 / 强制深色`。

## 功能与默认值

| 设置项 | Preferences Key | 默认值 | 说明 |
| --- | --- | --- | --- |
| **去除强制液态玻璃** | （常开，无开关） | 始终开启 | 拦截两个 Solarium 强开键并返回 `NO`/`false`，防止闪退。 |
| **深色模式（实验性）** | `NoLiquidGlassDark.darkMode` | `0`（关闭） | 三档分段控件：`0` 关闭（零深色 Hook、零开销）、`1` **按时间**（默认 `06:00` 浅色、`17:30` 深色）、`2` **强制深色**（忽略系统与 App 浅色锁，始终强制启用深色适配）。 |
| **浅色开始时间** | `NoLiquidGlassDark.lightStartMinutes` | `360`（`06:00`） | 仅在「按时间」模式下展开显示，24 小时制。 |
| **深色开始时间** | `NoLiquidGlassDark.darkStartMinutes` | `1050`（`17:30`） | 仅在「按时间」模式下展开显示，24 小时制。 |

## GitHub Actions 云端编译步骤

1. 将解压后的 `NoLiquidGlassDark/` 内所有文件（包含 `.github/workflows/build.yml`）推送到你的 GitHub 仓库根目录（`main` 或 `master` 分支）。
2. 打开仓库的 **Actions** 页面，选择 **Build NoLiquidGlassDark** 工作流。
3. 工作流会在 `macos-26` runner 上编译产出 **rootless** `.deb` 与 `NoLiquidGlassDark.dylib`。
4. 在本次运行页面的 **Artifacts** 区域下载 `NoLiquidGlassDark-artifacts`。
