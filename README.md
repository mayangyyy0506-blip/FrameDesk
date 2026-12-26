# 璐线（LuXian）· 跨平台局域网双向互控工作台

**0.1.0 局域网测试版（alpha.4）**　软件已更名为 **璐线（LuXian）**，Mac 与 Windows 采用完全对等的一体化双向互控界面，支持 **Mac ↔ Windows** 以及 **Windows ↔ Windows** 互控。包含鼠标点击自愈防卡键修复、多屏“超级屏”自动归拢与窗口恢复、零黑边全屏分辨率自适应、Windows 零驱动隐私黑幕、顶部正中 `0.35s` 防误触自动隐藏顶栏，以及首次核验后的**一次双向信任与免码直连**（自动迁移旧版信任设备）。无账号、会员或会话时长限制。

[连接与排障手册](docs/alpha.md) · [测试结果与未测项](validation/alpha.md) · [Mac 深色首页](validation/mac-home.png) · [浅色首页](validation/mac-home-light.png)

## 开始使用

[下载 Windows x64 测试包（LuXian.exe）](https://github.com/mayangyyy0506-blip/FrameDesk/releases/download/v0.1.0-alpha.4/LuXian-Windows-x64.zip) · [下载 Mac Apple Silicon 测试包（璐线.app）](https://github.com/mayangyyy0506-blip/FrameDesk/releases/download/v0.1.0-alpha.4/LuXian-Mac-arm64.zip) · [发行说明与校验值](https://github.com/mayangyyy0506-blip/FrameDesk/releases/tag/v0.1.0-alpha.4)

1. 在 Windows 解压运行 `LuXian.exe`，在 Mac 解压运行 `璐线.app`（若之前开着旧版 `FrameDesk`，请先彻底退出旧版）。两端界面完全对等，均可生成本机 20 位控制码并连接对方。
2. 首次配对时在被控端点击“生成本机控制码”，在主控端输入地址与控制码（或点“粘贴完整邀请”）并保持勾选“双向信任此设备”，核对两端四组确认码一致后批准。
3. 进入画面后自动进入沉浸式全屏（MacBook 自动避开刘海，顶栏自动隐藏，鼠标停顶部正中 `0.35s` 滑出）、默认开启键鼠与单枚本机指针；连接 Windows 时自动归拢多屏、适配分辨率并开启零驱动隐私黑幕，断开自动还原原多屏拓扑与窗口位置。Windows 急停键 `Ctrl + Alt + F10`，全屏切换 `Ctrl + Option + F`（Windows `Ctrl + Alt + F`）。

Mac 应用使用本地临时签名，Windows 程序未做发行签名。源码仓库不包含编译产物。可在 Apple Silicon Mac 上运行 `./tools/build.sh` 重建，运行 `./tools/test.sh` 复测。详见[构建说明](docs/alpha.md#从源码构建)。

## 当前实现

| 模块 | 测试版实现 | 还需验证 |
|---|---|---|
| Mac | SwiftUI、AppKit、原生 WebRTC H.264 接收、Metal 显示、全屏、音量和性能面板 | 实际工作站分辨率、长时延迟、音画同步、色彩及外接高刷 |
| Windows | Win32 授权与急停、DXGI 主屏采集、D3D11 转换、Media Foundation 优先硬编及软件回退、WASAPI 回环 | 显卡接线、真实驱动、软硬编码及 GPU 争用 |
| 传输 | Mac libwebrtc 对接 Windows Go Pion，临时 TLS 配对，局域网 UDP 直连。支持会话内切换预设和失败回退 | 跨机器稳定性、实际吞吐、弱网自适应及高码率 |
| 操作 | 四种键位方案、组合键、文字输入、鼠标侧键、中键、相对模式及焦点释放 | Maya 三键、Blender 旋转和时间轴定位等专业实测 |

[三套架构对比](docs/architecture.md) · [开发路线、模块和成本](docs/roadmap.md) · [双机验收手册](docs/acceptance.md)

## 第一阶段调研快照

竞品矩阵中的本项目状态记录在编码前，本轮交付进度见[测试版说明](docs/alpha.md)。

[可筛选 Excel 功能矩阵](outputs/01a2b14d-848d-7ad2-bfdc-04fca34f0b67/UU-Feature-Matrix.xlsx) · [CSV 原表](research/uu-features.csv) · [官方证据、版本和三档价格](research/uu-evidence.md) · [用户反馈、网络条件与排障](research/uu-experience.md)

截至 2026-12-26，矩阵按 12 个模块列出 124 项，含竞品能力和动画工作流。27 项未核实产品支持，75 项缺少单独的收费依据，两组可能重叠。P0 的 58 项分布在多个阶段。13 项标为“不纳入”表示当前建议排除的商业服务、运维、其他平台等范围，仍保留竞品记录。实际需求范围以[原始需求](docs/requirements.md)为准。

- [网易官方权益表](https://uuyc.163.com/docs/membership-benefits.html)列出免费版最高 1080p、30 fps、自定义码率至 8 Mb/s。VIP 与 SVIP 各项上限为 4K、144 fps、500 Mb/s。无法凭单项上限推出同时可用。
- [HDR 说明](https://uuyc.163.com/docs/hdr.html)仅确认 Windows 控 Windows。[真彩说明](https://uuyc.163.com/docs/true-color-support.html)对 Mac 主控有系统或 GPU 条件。Maya、Blender 连续操作和真实延迟仍缺同设备实测。
- [官网下载页](https://uuyc.163.com/download/)显示 Mac 4.53.0、Windows 4.52.3。本机为 Mac 4.51.0 (642)。未取得两端完整逐版变更记录，已区分公开说明、用户个例和实际测量。

## 前期硬件调研及探针

这台 M4 Mac 具有 16 GiB 统一内存，当前内屏 60 Hz。逻辑桌面 1470 × 956 pt，绘图缓冲 2940 × 1912 px，物理面板 2560 × 1664 px。必须用实际绘制区域换算指针位置。24 帧源片在这里正常也会交替保持 2、3 个刷新周期。

**本地三轮通过**。H.264 和 HEVC 分别完成 1080p、4K 单帧硬件解码，Metal 读取亮度与色度纹理的抽样值一致。AV1 仅查询了能力。该单帧探针未测持续 4K60、实际上屏、Windows 硬编或端到端操作延迟。后续已用测试码流验证 Mac 上屏。当前 Mac 有 Swift 和 Clang，完整 Xcode 与离线 Metal 编译工具待配。

[Mac 实测与复现命令](docs/mac-client.md) · [原始记录](validation/mac-media-2026-12-26.txt) · [Windows 配置清单](docs/windows-host.md) · [Windows 只读脚本](tools/windows-inventory.ps1) · [试验记录模板](validation/run-template.md)

Windows 端尚未取得 GPU、驱动、屏幕拓扑和网络配置。脚本只向本地控制台打印必要字段，已做 PowerShell 解析和模拟输入检查，未在真实 Windows 上运行。真机验收从工作站本机画面自检开始，再连接 Mac 验证连续显示和实际操作时延。
