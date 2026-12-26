# Mac 远程控制 Windows 动画工作站

**阶段 01 已完成，核心架构待确认。** 现有成果为竞品矩阵、架构与验收方案、可运行的 Mac 媒体探针和 Windows 只读配置脚本。目前没有可连接的远程桌面客户端或主机。未访问工作站、安装远程服务、开放端口或开发移动端。

## 建议采用的方案

先把 **Maya 的 Option + 三键、Blender 中键组合和时间轴逐帧定位** 做到可重复通过，再扩展分辨率与公网场景。首个验证环境为一台 Mac、一台已解锁 Windows 11 工作站、单屏、有线局域网。先用 1080p60 SDR 和 H.264 建立基线。产品不设会员、订阅、时长、画质或帧率付费限制。

| 决策 | 推荐 | 需要实测才能确定 |
|---|---|---|
| Mac | SwiftUI 做设备与设置，AppKit 管窗口、焦点和键鼠，VideoToolbox 硬解，Metal 呈现 | 持续解码、颜色、输入精度、上屏时延及外接高刷 |
| Windows | C++、D3D11、DXGI 采集，优先同卡转换与硬编，WASAPI 系统音频 | 按实际屏幕接线和 GPU，在 NVENC、AMF、Intel VPL 与系统编码器中选首个后端 |
| 网络 | 原生 libwebrtc 接入自有采集与编解码。局域网直连优先，后续加入自管信令、ICE/STUN 与 TURN | 重点测额外排队和全帧 CPU 回读。若成为不可调瓶颈，再对照 QUIC 方案 |
| 授权 | 双端确认设备与权限，首帧只读，Host 持续可见、可撤销和急停 | 撤权、断网、失焦、睡眠和切屏均不得残留按键或恢复更高权限 |

[三套架构对比、协议与授权](docs/architecture.md) · [开发路线、模块和成本](docs/roadmap.md) · [双机验收手册](docs/acceptance.md)

## 对标结果

[可筛选 Excel 功能矩阵](outputs/01a2b14d-848d-7ad2-bfdc-04fca34f0b67/UU-Feature-Matrix.xlsx) · [CSV 原表](research/uu-features.csv) · [官方证据、版本和三档价格](research/uu-evidence.md) · [用户反馈、网络条件与排障](research/uu-experience.md)

截至 2026-12-26，矩阵按 12 个模块列出 124 项，含竞品能力和动画工作流。27 项未核实产品支持，75 项缺少单独的收费依据，两组可能重叠。P0 的 58 项分布在多个阶段。13 项标为“不纳入”表示当前建议排除的商业服务、运维、其他平台等范围，仍保留竞品记录。实际需求范围以[原始需求](docs/requirements.md)为准。

- [网易官方权益表](https://uuyc.163.com/docs/membership-benefits.html)列出免费版最高 1080p、30 fps、自定义码率至 8 Mb/s。VIP 与 SVIP 各项上限为 4K、144 fps、500 Mb/s。无法凭单项上限推出同时可用。
- [HDR 说明](https://uuyc.163.com/docs/hdr.html)仅确认 Windows 控 Windows。[真彩说明](https://uuyc.163.com/docs/true-color-support.html)对 Mac 主控有系统或 GPU 条件。Maya、Blender 连续操作和真实延迟仍缺同设备实测。
- [官网下载页](https://uuyc.163.com/download/)显示 Mac 4.53.0、Windows 4.52.3。本机为 Mac 4.51.0 (642)。未取得两端完整逐版变更记录，已区分公开说明、用户个例和实际测量。

## 已经验证的部分

这台 M4 Mac 具有 16 GiB 统一内存，当前内屏 60 Hz。逻辑桌面 1470 × 956 pt，绘图缓冲 2940 × 1912 px，物理面板 2560 × 1664 px。必须用实际绘制区域换算指针位置。24 帧源片在这里正常也会交替保持 2、3 个刷新周期。

**本地三轮通过**。H.264 和 HEVC 分别完成 1080p、4K 单帧硬件解码，Metal 读取亮度与色度纹理的抽样值一致。AV1 仅查询了能力。未测持续 4K60、实际上屏、Windows 硬编或端到端操作延迟。当前 Mac 有 Swift 和 Clang，完整 Xcode 与离线 Metal 编译工具待配。

[Mac 实测与复现命令](docs/mac-client.md) · [原始记录](validation/mac-media-2026-12-26.txt) · [Windows 配置清单](docs/windows-host.md) · [Windows 只读脚本](tools/windows-inventory.ps1) · [试验记录模板](validation/run-template.md)

Windows 端尚未取得 GPU、驱动、屏幕拓扑和网络配置。脚本只向本地控制台打印必要字段，已做 PowerShell 解析和模拟输入检查，未在真实 Windows 上运行。方案确认后的第一项工作是从一块实际屏幕获取连续测试帧，在同一显卡编码，传到 Mac 验证持续显示与操作延迟。
