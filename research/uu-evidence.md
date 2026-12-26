# 网易 UU 远程的版本、权益与证据

核对日期为 **2026-12-26**。这份记录配合 [124 项功能矩阵](uu-features.csv) 使用。寻找某项能力时，先看对应角色是否支持，再看账号权益，最后核对设备限制和测试记录。[操作流程、弱网表现与用户反馈](uu-experience.md)另列。此次仅核对公开材料和本机应用包版本，未登录账号、连接设备、修改配置、付费或测量 UU 性能。

## 选哪一档做对照

建议设两组。第一组把自研端和免费版都调到 1080p、30 fps、8 Mb/s 以内，比较键鼠、文字和时延。第二组使用已有合法权益的 VIP，在相同分辨率、码率和帧率下比较 60 fps 及以上的连续旋转与时间轴。记录实际输出，不能达到同档时标为不可比。跨中国大陆与境外连接另做 SVIP 组。三个上限能否同时达到需要实机验证。[官方权益页](https://uuyc.163.com/docs/membership-benefits.html) [官方三档对照原图](https://uuyc.163.com/docs/media/f360d6050bd2673afb93.png)

| 项目 | 免费版 | VIP | SVIP（全球 VIP） |
|---|---|---|---|
| 公开年价 / 单月 / 连续包月，人民币 | 0 | 238 / 30 / 24 | 758 / 98 / 88 |
| 基础远控次数、时长、排队 | 不限次数和时长，无需排队 | 同左 | 同左 |
| 分辨率 / 帧率上限 | 1080p / 30 fps | 4K / 144 fps | 4K / 144 fps |
| 自定义码率上限 | 8 Mb/s | 500 Mb/s | 500 Mb/s |
| 4:4:4 真彩、HDR | 均未含 | 含，受硬件与平台限制 | 同 VIP |
| 文件传输 | P2P 不限速 | 含高速中转 | 同 VIP |
| 多主控并发、手动切换转发线路 | 未含 | 含 | 含 |
| 全球远控节点 | 未含 | 未含 | 含 |
| 多屏控多屏、虚拟屏、超级屏、无线副屏 | 未含 | 含 | 含 |
| 小窗、开机和锁屏、被控静音、收藏同步 | 含 | 含 | 含 |
| 被控隐私屏 | 带标识的黑色屏保 | 另含其他屏保、自定义及关闭显示器 | 同 VIP |
| 智能鼠标、Windows 麦克风映射 | 含 | 含 | 含 |
| 观看模式、手柄、Android 共享 | 标为限免 | 含 | 含 |
| 触屏按键方案 / 移动端外接键鼠 | 一套 / 未含 | 全部 / 含 | 同 VIP |
| TCP 映射、终端、CLI | 含 | 含 | 含 |
| 优先客服与优先内测 | 未含 | 含 | 含 |

以上来自网易权益表的价格与功能栏。价格未套用老用户优惠，年费均摊价和按月购买是两个口径。2026-12-01 的[付费上线报道](https://www.ithome.com/1/035/041.htm)可交叉核对年费、月费和推出日期。各渠道、活动、终端和时段可能调整，实际以客户端有效报价及[会员服务协议](https://uuyc.163.com/docs/membership-agreement.html)为准。自研方案不引入这些资格判断。

## 比较时最容易判断错误的地方

| 矩阵条目 | 如何使用证据 |
|---|---|
| UU-039 至 041 | [真彩说明](https://uuyc.163.com/docs/true-color-support.html)对 Mac 主控仅说明部分系统或 GPU 无法启用。其 Windows 主控条件不能直接套到 Mac。[HDR 专项说明](https://uuyc.163.com/docs/hdr.html)只确认 Windows 控 Windows，并把同时开启真彩限定在 Intel 显卡场景。Mac 控 Windows 的 HDR 不计入对照。 |
| UU-057 至 063 | [多屏帮助](https://uuyc.163.com/docs/multi-monitor.html)把切换已有屏、分离窗口、创建虚拟屏分别描述。权益表确认多屏控多屏需要付费，单窗口切换未单列。无头自动生成的首屏与主动增屏要分别核实。[无线副屏](https://uuyc.163.com/docs/wireless-display.html)要求手机或平板作副屏。 |
| UU-014 至 016、091 | [屏幕墙](https://uuyc.163.com/docs/screen-wall.html)限 Windows 主控内测，内测限免与正式权益表有区别。一个主控看多台和多个主控同时发起连接要分开。[全球远控说明](https://uuyc.163.com/docs/global-access-membership.html)对两个端点均在境外时的表述没有屏幕墙 FAQ 具体，不外推为一定需要或一定免 SVIP。 |
| UU-020、093 | [观看模式](https://uuyc.163.com/docs/view-only-mode.html)需要已有控制权限，文档说明重连后回到操控。自研若只授予观看权限，主机必须持续拒绝写操作。 |
| UU-066 至 075 | [自定义功能快捷键](https://uuyc.163.com/docs/keyboard-shortcuts.html)调整远控菜单命令。[按键方案](https://uuyc.163.com/features/keyboard/)针对触屏虚拟键。两者都不能证明 Mac 实体键可任意重映射或 Maya 中键拖动无误。macOS 27.3 的系统快捷键另见[新版权限说明](https://uuyc.163.com/docs/mac-control-permissions.html)。 |
| UU-098 至 106 | [功能页](https://uuyc.163.com/features/file/)宣称支持续传，[帮助页](https://uuyc.163.com/docs/file-transfer.html)明确拖拽失败要重发。独立文件传输、会话拖入、反向拖出、剪贴板、[Windows 磁盘映射](https://uuyc.163.com/docs/share-local-drives.html)需分别测试。不能把 P2P 不限速读作所有中继路径均不限速。 |

## 版本基线与更新记录

[官网当前下载页](https://uuyc.163.com/download/)列 Mac **4.53.0**（2026-12-25，macOS 11 起），Windows **4.52.3**（2026-12-22，含 Windows 10 和 11）。[错误码说明](https://uuyc.163.com/docs/error-codes.html)指出不支持 32 位 Windows。本机已安装应用的公开 Info.plist 为 **4.51.0（642）**，尚未核对新版本中每项功能的实际菜单和条件。未来对照应记下双方实际版本与权益、握手后媒体参数和当前链路。

公开检索可找到[快捷键](https://uuyc.163.com/docs/keyboard-shortcuts.html) 4.34.0、[小窗](https://uuyc.163.com/docs/mini-window.html) 4.40.0、[CLI](https://uuyc.163.com/docs/cli.html) 4.45.0 等 Mac 主控的最低版本。未找到两端所有桌面版本逐条变更日志，不能把文档推荐版本当成首次发布日期。[App Store 更新历史](https://apps.apple.com/cn/app/id1642306791)记录的是移动版，4.52.0 增加方向切换，查到 4.52.1 时官网仍列 iOS 4.52.0。此处不拿移动版说明替代桌面日志。

## 矩阵读法与边界

- 总计 12 个模块、124 项，含权益图中列出的各组能力和用户提出的专业工作流。UU 栏有 59 项标为“是”、21 项有条件、11 项部分、4 项官方声明、2 项内测，另有 27 项未核实。这里统计产品层面，受角色和硬件限制的组合请查平台列。
- 免费、VIP、SVIP 三列记录产品权益。75 项没有找到单项收费依据，保留“未核实”。“随基础远控*”只表示基于常规连接流程的推断，未见独立分项定价。“限免”无法证明永久包含。用户工作流、厂商公开指标和硬件能力之间不能相互推断。
- 平台列通常分别表示 Mac 主控和 Windows 被控。涉及其他方向时单元格另注。引用帮助索引或打包全文只记录查找范围，没有检索到依据不能推导为竞品不支持。产品页和专栏说明仅表示厂商主张。没有根据某个宣传名称推断内部编码库、传输协议或实测性能。
- 实现方案、难度、优先级、完成与测试五列针对自研产品。P0 面向 Mac 控 Windows 的核心需求，涵盖局域网和互联网，分阶段验收。P1 含进阶桌面能力，P2 仅预留远期扩展。“不纳入”列出与个人动画工作站无关的商业、运维和其他平台服务。难度按是否涉及跨端复杂状态、GPU、网络或驱动粗估。单机能力探针不构成产品功能实测。
- 后续用相同两台设备分别复测各路径，在矩阵中更新版本、账号等级、验证时间和可复核的结果文件。无权限、无对应设备和未开通功能应各自注明。会员权益图如更新，应重新核对 M1 所有关联行。

## 证据索引

CSV 中每个证据 ID 与同序链接一一对应，均以空格分隔。下表也可由来源反查功能编号。D 开头为网易帮助条目，B 为网易专栏，M1 为权益原图。Apple 为开发者上架记录。外部报道仅用于核对发布时间和公开标价。

| ID | 资料原页 | 关联编号（省略 UU-） |
|---|---|---|
| O | [官网与产品定位](https://uuyc.163.com/) | 002、031 |
| V | [正式客户端版本与系统门槛](https://uuyc.163.com/download/) | 001、114、117、122、123、124 |
| M | [三档权益对照入口](https://uuyc.163.com/docs/membership-benefits.html) | 版本及权益摘要 |
| M1 | [三档权益与价格原图](https://uuyc.163.com/docs/media/f360d6050bd2673afb93.png) | 001、002、007、014、016、017、018、020、023、024、025、026、028、035、036、037、039、040、041、052、053、058、060、062、063、064、065、072、076、085、087、090、091、098、099、107、108、109、112、113、114、115、116、117、118、119、120、123 |
| M2 | [会员服务协议，第二、四条](https://uuyc.163.com/docs/membership-agreement.html) | 113 |
| W | [远程办公与专业创作](https://uuyc.163.com/features/work/) | 029、031、037、044、065、078、081、082、083、085 |
| C | [色度采样及画质宣传参数](https://uuyc.163.com/features/color/) | 035、036、037、039、043、044 |
| G | [设备增删与多屏窗口](https://uuyc.163.com/features/device/) | 004、015 |
| F | [文件传输总览](https://uuyc.163.com/features/file/) | 100、102 |
| K | [触屏虚拟键位方案](https://uuyc.163.com/features/keyboard/) | 069、073、074、078、118、120 |
| A | [远程协助版本与流程](https://uuyc.163.com/features/support/) | 009、013、018、034 |
| I | [公开帮助索引，标识查找范围](https://uuyc.163.com/docs/llms.txt) | 019、030、032、033、042、043、047、050、051、070、077、079、080、083、086、103 |
| J | [公开帮助全文，标识查找范围](https://uuyc.163.com/docs/llms-full.txt) | 033、047、050、077 |
| X | [官方电脑主控示意图，Windows 界面](https://uuyc.163.com/docs/media/db3033d55257eaab15a1.png) | 045、052、053、055、056 |
| Apple | [开发者在中国区 App Store 发布的移动版更新记录](https://apps.apple.com/cn/app/id1642306791) | 021 |
| IT | [IT 之家 2026-12-01 付费上线报道](https://www.ithome.com/1/035/041.htm) | 版本及权益摘要 |
| B1 | [网易专栏，直连优先与节点转发](https://uuyc.163.com/blog/20261208-remote-desktop-latency-guide-1p5inr.html) | 088、089、090 |
| B2 | [网易专栏，弱网自适应](https://uuyc.163.com/blog/20261208-remote-office-lag-latency-or-quality.html) | 038、093、096 |
| B3 | [网易专栏，延迟、丢包与画质检查](https://uuyc.163.com/blog/20261217-remote-control-software-low-latency-quality.html) | 036、046、048、082、094、095、096 |
| D1 | [电脑如何远程控制电脑](https://uuyc.163.com/docs/control-pc-from-pc.html) | 001、003、035、046、052、065、084、086、114 |
| D2 | [手机如何远程控制电脑](https://uuyc.163.com/docs/control-pc-from-phone.html) | 117 |
| D3 | [如何远程控制 Mac](https://uuyc.163.com/docs/control-mac.html) | 115 |
| D4 | [如何远程协助他人电脑](https://uuyc.163.com/docs/remote-assistance.html) | 005、007、008、009、010、011、012、017、019、032、034 |
| D5 | [被控精简版使用教程](https://uuyc.163.com/docs/lightweight-host.html) | 013 |
| D6 | [TV 端使用教程](https://uuyc.163.com/docs/tv.html) | 123 |
| D7 | [查看 Android 手机或平板的共享屏幕](https://uuyc.163.com/docs/share-android-phone-or-tablet.html) | 116 |
| D8 | [如何开启「观看模式」？](https://uuyc.163.com/docs/view-only-mode.html) | 003、020、021、054、071、075、093 |
| D9 | [如何设置远程开机](https://uuyc.163.com/docs/wake-on-lan.html) | 028、029 |
| D10 | [哪些路由器支持远程开机](https://uuyc.163.com/docs/wake-on-lan-routers.html) | 028 |
| D13 | [如何设置网络代理](https://uuyc.163.com/docs/network-proxy.html) | 092 |
| D14 | [如何进行端口映射](https://uuyc.163.com/docs/port-forwarding.html) | 107 |
| D15 | [跨境远控延迟多少算正常？](https://uuyc.163.com/docs/global-latency.html) | 091 |
| D16 | [如何在电脑上扩展无线副屏](https://uuyc.163.com/docs/wireless-display.html) | 017、063 |
| D17 | [如何进行多屏幕控制](https://uuyc.163.com/docs/multi-monitor.html) | 056、057、058、059、060、061 |
| D18 | [如何手动创建虚拟屏](https://uuyc.163.com/docs/virtual-display.html) | 059、060 |
| D19 | [什么是超级屏](https://uuyc.163.com/docs/super-display.html) | 045、055、062 |
| D20 | [如何开启「小窗模式」？](https://uuyc.163.com/docs/mini-window.html) | 064 |
| D21 | [如何进行麦克风直连](https://uuyc.163.com/docs/microphone-passthrough.html) | 087 |
| D22 | [哪些设备可开启真彩模式](https://uuyc.163.com/docs/true-color-support.html) | 039、041、044、048、049、051 |
| D23 | [如何进行文件传输](https://uuyc.163.com/docs/file-transfer.html) | 098、099、100、101、102、103、104、105 |
| D24 | [如何设置客户端安全锁定？](https://uuyc.163.com/docs/security-lock.html) | 022 |
| D25 | [如何开启隐私屏](https://uuyc.163.com/docs/privacy-screen.html) | 023、024 |
| D26 | [如何被控结束时自动锁屏](https://uuyc.163.com/docs/auto-lock.html) | 025、026、052 |
| D27 | [如何自定义功能快捷键](https://uuyc.163.com/docs/keyboard-shortcuts.html) | 018、030、053、057、065、066、067、068、069、070、071、072、073、074、079、080、084、094、095 |
| D28 | [如何分享和导入键位方案](https://uuyc.163.com/docs/share-key-mappings.html) | 120 |
| D29 | [如何使用组合键](https://uuyc.163.com/docs/key-combinations.html) | 118 |
| D30 | [如何在安卓设备上使用键鼠外设](https://uuyc.163.com/docs/android-keyboard-and-mouse.html) | 119 |
| D31 | [如何在 iPhone 上使用键鼠外设](https://uuyc.163.com/docs/iphone-keyboard-and-mouse.html) | 119 |
| D32 | [如何在 iPad 上使用键鼠外设](https://uuyc.163.com/docs/ipad-keyboard-and-mouse.html) | 119 |
| D33 | [如何使用手柄](https://uuyc.163.com/docs/gamepad.html) | 076 |
| D34 | [如何使用虚拟摇杆玩游戏](https://uuyc.163.com/docs/virtual-joystick.html) | 121 |
| D35 | [如何开启鼠标右键模式](https://uuyc.163.com/docs/right-click-mode.html) | 121 |
| D36 | [如何使用宏按键](https://uuyc.163.com/docs/macro-keys.html) | 121 |
| D37 | [如何编辑灵敏度、透明度等设置？](https://uuyc.163.com/docs/touch-control-settings.html) | 121 |
| D38 | [如何使用「终端」？](https://uuyc.163.com/docs/terminal.html) | 108 |
| D39 | [如何通过命令行（CLI）控制 UU远程？](https://uuyc.163.com/docs/cli.html) | 003、109、111 |
| D40 | [命令行使用教程](https://uuyc.163.com/docs/operations-cli.html) | 110 |
| D41 | [错误码解决方法](https://uuyc.163.com/docs/error-codes.html) | 001、097 |
| D42 | [如何向网易UU远程反馈问题](https://uuyc.163.com/docs/send-feedback.html) | 097 |
| D47 | [部署 UU 远程运维版](https://uuyc.163.com/docs/build-operations-installer.html) | 110 |
| D48 | [购买、绑定和使用云硬盘](https://uuyc.163.com/docs/cloud-drive.html) | 111 |
| D53 | [在 Windows 远控中开启 HDR](https://uuyc.163.com/docs/hdr.html) | 040、041、042 |
| D57 | [在 macOS 27.3 上授予远程控制权限](https://uuyc.163.com/docs/mac-control-permissions.html) | 067、115 |
| D58 | [在 macOS 27.3 上授予文件传输权限](https://uuyc.163.com/docs/mac-file-transfer-permissions.html) | 105 |
| D61 | [排查麦克风直连问题](https://uuyc.163.com/docs/microphone-setup.html) | 087 |
| D64 | [使用屏幕墙查看多台设备](https://uuyc.163.com/docs/screen-wall.html) | 006、014、015、016、091 |
| D65 | [共享本地磁盘或文件夹](https://uuyc.163.com/docs/share-local-drives.html) | 106 |
| D67 | [在 Windows 被控端允许远程开机](https://uuyc.163.com/docs/windows-wake-on-lan.html) | 017 |
| D68 | [联系 UU 远程客服](https://uuyc.163.com/docs/contact-support.html) | 112 |
| D69 | [连接时提示“全球远控属于 SVIP 专属权益”怎么办？](https://uuyc.163.com/docs/global-access-membership.html) | 091 |
| D70 | [HarmonyOS 内测版常见问题](https://uuyc.163.com/docs/harmonyos.html) | 122 |
| D72 | [Linux 内测版常见问题](https://uuyc.163.com/docs/linux.html) | 027、124 |

