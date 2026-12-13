
<div align="center">
   <img width="210" height="210" src="./Platform/Assets.xcassets/AppIcon.appiconset/Icon.png" alt="Logo">
</div>


# [PC on iPhone](https://maihaobo.github.io/PC-on-iPhone-Website)

PC on iPhone 作为 UTM 的优化版，适用于 iOS 的全功能系统模拟器与虚拟机宿主。它基于 QEMU，让你在 iPhone 和 iPad 上运行 Windows、Linux 等系统。

<p align="center">
  <img width="380px" alt="在 iPhone 上运行 Mac OS 9.2" src="screen-macos.png">
  <img width="380px" alt="在 iPhone 上启动 Windows XP" src="screen-windows.png">
</p>

---

## 特色

- 基于 QEMU 的全系统模拟（MMU、设备等）
- 支持 30+ 处理器架构，包括 x86_64、ARM64 和 RISC-V
- 使用 SPICE 与 QXL 的 VGA 图形模式
- 文本终端模式
- USB 设备直通
- 基于 QEMU TCG 的 JIT 加速
- 基于 SwiftUI 的前端，最低支持 iOS 15+
- 直接在设备上创建、管理与运行虚拟机
- 直接在设备上管理PC on iPhone 的缓存和虚拟机缓存

## 关于 SE 版本

PC on iPhone/QEMU 需要动态代码生成（JIT）才能获得最佳性能。iOS 上的 JIT 需要越狱设备，或针对特定 iOS 版本的各种变通方案。

**SE（Slow Edition，较慢版）** 改用线程解释器，性能优于传统解释器，但还是比 JIT慢。该技术与 [iSH](https://github.com/ish-app/ish) 用于动态执行的方案类似。因此 SE 不需要越狱或任何 JIT 变通方案，可作为常规应用侧载安装。

为优化体积与构建时间，SE 仅包含以下架构：ARM、PPC、RISC-V、x86（均有 32 位与 64 位变体）。

## 构建

```bash
# 1. 构建依赖 sysroot（首次约需数小时，会下载并交叉编译 QEMU 等 40 个依赖）
./scripts/build_dependencies.sh -p ios -a arm64

# 2. 用 Xcode 打开工程
open UTM.xcodeproj
```

依赖清单、版本锚点与构建细节见 [DEPENDENCIES.md](DEPENDENCIES.md)。

### 环境要求

| 项 | 要求 |
| --- | --- |
| Xcode | 27.1（含 iOS SDK 27.1 和命令行工具） |
| 主机依赖 | `glib-utils`（`glib-mkenums`、`glib-compile-resources` 需在 `$PATH` 中） |
| 部署目标 | iOS 15.0（主应用；见 `UTM.xcodeproj`）。iOS 26+ 才支持通过辅助扩展运行 `qemu-img` 等工具。 |

GitHub Actions 构建需要配置自托管 macOS runner，并设置仓库变量
`IS_SELF_HOSTED_RUNNER=true` 和 `HOST_XCODE_PATH`（指向已安装的 Xcode 27.1）。

> ⚠️ `scripts/build_dependencies.sh` 按需从上游拉取依赖，**不会**从本仓库读取。首次构建耗时较长，需稳定网络。


## 相关项目

- [iSH](https://github.com/ish-app/ish) —— 模拟用户态 Linux 终端接口，在 iOS 上运行 x86 Linux 应用
- [a-shell](https://github.com/holzschu/a-shell) —— 为 iOS 原生构建的通用 Unix 命令与实用工具，通过终端接口访问

## 注意

1. PC on iPhone 使用 WorkBuddy 生成，难免存在疏漏；建议优先在仓库提交 Issue，或通过[问题反馈页](https://maihaobo.github.io/PC-on-iPhone-Website/fandback.html)反馈。
2. 因为设备原因，本人无法在 Mac 上测试 PC on iPhone 。因此相对上游 UTM，PC on iPhone 仅保留 iOS / iPadOS 端，不再提供 macOS 版本，只能在 iPhone 和 iPad 上运行。
## 许可

本项目基于 **Apache 2.0** 许可证分发。但它使用了若干 (L)GPL 组件：多数为动态链接，但 GStreamer 插件为静态链接，且部分代码取自 QEMU。若计划重新分发本应用，请留意这一点。

部分图标由 [Freepik](https://www.flaticon.com/) 制作。

前端还依赖以下 MIT/BSD 许可组件：

- [IQKeyboardManager](https://github.com/hackiftekhar/IQKeyboardManager)
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)
- [ZIPFoundation](https://github.com/weichsel/ZIPFoundation)
- [InAppSettingsKit](https://github.com/futuretap/InAppSettingsKit)

持续集成托管由 [MacStadium](https://www.macstadium.com/) 提供。
