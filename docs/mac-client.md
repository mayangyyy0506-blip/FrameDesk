# Mac 主控端 · 本机诊断与交互设计

> 这是前期调研与验收准备记录。0.1.0 构建、连接、实现及限制见[测试版手册](alpha.md)。

采样于 2026-12-26。优先保证在本机内屏上能准确落笔、连续旋转、判断时间轴节奏。**当前屏幕上，以 60 Hz 的实际呈现为验收上限。** 高帧率接收、硬件解码和屏幕显示分别统计。

## 本机实况

| 项目 | 现场结果 | 开发影响 |
|---|---|---|
| 整机 | Mac16,12，Apple M4，arm64，CPU 4 性能核 + 6 能效核，10 核 GPU，统一内存 16 GiB | 原生 arm64，限制在途纹理和软件解码内存。机型规格可与 [Apple M4 Air 13 英寸](https://support.apple.com/en-us/122209) 对照 |
| 显示 | 仅一块内建 Liquid Retina，面板 2560 × 1664。AppKit 1470 × 956 pt，2×，当前模式 2940 × 1912 px，60 Hz。系统报告 Metal 4 | 当前缩放下系统会重采样。验证像素对齐还需再用与面板对应的模式，验证 90/120/144 Hz 要接支持对应模式的外屏并复查实际刷新率 |
| 系统 | macOS 27.3，26C62。工作卷检查时剩余约 344 GiB | 文件空间随运行而变。没有采集用户标识、网络地址、工程或桌面图像 |
| 命令行 | Command Line Tools，SDK 15.5，Apple Clang 17.0.0，Swift 6.1.2，Git 2.98.0，Python 3.9.6，make 可用 | Swift 探针已编译成 arm64 可执行文件。编译目标 14.0 仅用于探针，未决定产品最低版本 |
| 缺口 | 未发现完整 Xcode，当前 `xcodebuild`、`xcrun --find metal` 不可用。PATH 未找到 CMake、Ninja、Rust/Cargo、Go、FFmpeg 和 Homebrew | SDK 落后于运行系统。进入双机开发前选择匹配系统的 Xcode 和 Metal 工具链，再验证固定版本 libwebrtc 的 GN/Ninja 构建、签名、Instruments 和着色器。Rust、Go 非当前前置要求 |
| UU 安装包 | 本地 Info.plist 为 4.51.0 (642)，主程序含 arm64 和 x86_64。官网列出更高版本，见[证据索引](../research/uu-evidence.md) | 自动读取菜单超时。未更新、登录、授权、配对或发起连接。界面依据公开文档，不用本机版本推断新版权益 |

系统和工具版本来自 `sw_vers`、`sysctl`、`system_profiler SPDisplaysDataType`、`df -h .`、`xcode-select -p`、`xcrun --sdk macosx --show-sdk-version` 和各编译器的版本输出。屏幕模式和媒体能力取自下列程序。探针不依赖离线 Metal 编译器。

### 可复现的本地实测

在项目根目录运行。只使用内存生成的 8 位 SDR 测试图案。

```sh
mkdir -p .build
xcrun swiftc -target arm64-apple-macosx14.0 -warnings-as-errors -O tools/mac-media-probe.swift -o .build/mac-media-probe
.build/mac-media-probe
```

[探针源码](../tools/mac-media-probe.swift) · [原始输出](../validation/mac-media-2026-12-26.txt)

| 编码 | 硬解 API | 单帧 1920 × 1080 | 单帧 3840 × 2160 | Metal 纹理抽样 Y 上 / Y 下 / Cb / Cr |
|---|---|---|---|---|
| H.264 | 是 | 通过 | 通过 | 64 / 192 / 128 / 128 |
| HEVC | 是 | 通过 | 通过 | 64 / 192 / 128 / 128 |
| AV1 | 是 | 未测 | 未测 | 未测 |

三次独立运行输出逐字节相同。探针用本地 VideoToolbox 编码产生单帧码流，强制硬解，读取实际会话的硬件状态，核对尺寸及 NV12 视频范围，映射两个平面为 Metal 纹理，用 GPU blit 抽取四字节，误差阈值为每个分量 4。该小样只验证链路能走通。未测连续吞吐、功耗、完整图像色差、Metal 着色输出、上屏、Windows 码流互通或网络性能。未核验 10 位、4:4:4 或 HDR 组合。

参考 [硬解能力查询](https://developer.apple.com/documentation/videotoolbox/vtishardwaredecodesupported%28_%3A%29)、[会话硬解状态](https://developer.apple.com/documentation/videotoolbox/kvtdecompressionpropertykey_usinghardwareacceleratedvideodecoder)、[Core Video 纹理缓存](https://developer.apple.com/documentation/corevideo/cvmetaltexturecache)、[屏幕最高帧率](https://developer.apple.com/documentation/appkit/nsscreen/maximumframespersecond)。

## 渲染和坐标必须共用一次变换

1. AppKit 管理独立会话窗口、全屏、屏幕迁移、Spaces 和焦点。SwiftUI 管设备与配置。帧数据不经过 SwiftUI 状态树。解码输出由 CVPixelBuffer 持有，用纹理缓存映射 Y、UV 平面。Metal 做矩阵转换、缩放和合成，提交后直到 GPU 完成才释放引用。交互模式取最新完整帧，动画模式按呈现时间排帧。以 [presentedTime](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime) 记录呈现，GPU 提交时间另记。
2. 主机发布带版本号的输出矩形、方向、裁剪、实际码流宽高和桌面物理像素范围。Mac 把窗口事件转换到内容视图，再经 [convertToBacking](https://developer.apple.com/library/archive/documentation/GraphicsAnimation/Conceptual/HighResolutionOSX/APIs/APIs.html) 映射到绘制坐标。如果 drawable 尺寸另行设置，再乘实际 drawable 与 backing 的比值。统一左上为原点，只有视图原点在下方时才翻转 y。
3. 以绘制时使用的内容矩形 `(left, top, width, height)` 反算 `u = (x-left)/width`、`v = (y-top)/height`。只在 0 ≤ u < 1 且 0 ≤ v < 1 时接收新按下，忽略黑边点击。已捕获拖拽始终投递释放，边界位移按模式处理。用渲染矩阵的逆变换恢复旋转、裁剪和缩放。未旋转整屏示例中，Windows 横坐标为 `originX + min(W-1, floor(u*W))`，纵坐标同理。客户端发送输出内归一化位置，由主机加偏移并按完整虚拟桌面含负原点归一化，避免重复乘 Windows DPI。切屏后拒绝旧版本位置事件，仍允许清理旧按键。
4. **算例**　若测试画布正好是 2940 × 1912 且不避让菜单或刘海，16:9 的 1920 × 1080 桌面居中等比适配，内容高 1653.75，上下各约 129.125 px。中心 (1470,956) 对应远端 (960,540)。点击 (1470,50) 不应落到远端。实际必须使用取整后的渲染矩形和可见区域。换屏、刘海、缩放和全屏动画结束后重算。
5. 分开显示“工作站分辨率”“传输尺寸”“本地缩放”。首版支持原分辨率流、等比适应窗口、自定义传输尺寸、1 流像素对 1 drawable 像素及平移。动态跟随窗口仅在尺寸稳定后重协商，尽量不改远端系统。高精度文字预设优先保留采样和原始尺寸，明确标注系统二次缩放。改主机显示模式、虚拟屏和每屏独立参数留待专门验证恢复机制。

## 键鼠和触控板

| 档位 | 修饰键与常用动作 | 冲突处理 |
|---|---|---|
| Mac 习惯 | ⌘ 与 Control 均映射 Ctrl，Option 映射 Alt，Shift 保持，单独提供 Win 键 | 两个源键映射同一目标时引用计数，最后一个源键释放才发 up |
| Windows 键位 | ⌘ 映射 Win，Control 映射 Ctrl，Option 映射 Alt，保留左右键及扩展位 | 明确区分后退删除、向前删除、Home/End、翻页、F 区、数字键盘与主键区 |
| 3D 工作 | Option + 左中右、Shift/Ctrl + 中键优先。外接三键鼠标原样传输，触控板可将指定键加按压映射为中键 | 中键替代不占用 Alt、Ctrl、Shift 或 Space。进入视口相对模式需显式选择，切回时间轴恢复绝对模式 |
| 自定义 | 按设备和工作流保存物理键、侧键、滚动方向、灵敏度、替代中键及数字键盘层 | 显示映射前后、冲突和本地保留键，支持恢复默认。主控切换档位先释放旧状态 |

- 默认仅前台会话内容区接收输入。⌘Q、⌘W、⌘Tab 等默认留给本机，关闭正在控制的窗口需明确提示。选中远端快捷键时提供菜单发送 Ctrl+W、Alt+Tab、Win、Esc。系统未交付的按键不承诺截获。提供固定的本地解锁组合与可见退出按钮，保留 Esc 给 3D 工具。通过 [NSTextInputClient](https://developer.apple.com/documentation/appkit/nstextinputclient) 处理明确进入的文字输入，仅转发已提交文本。Windows 输入法模式只发物理键，避免重复上屏。
- 以状态机处理按下、修饰键变化、重复、释放、窗口失焦、应用切后台、断线和睡眠。释放用按下时的映射。Mac 与 Windows 各持有会话状态，清理仅影响本会话。顺序、租约和跨通道规则见[架构决策](architecture.md)。
- 绝对坐标适合时间轴、曲线点和菜单。相对模式只在聚焦期间使用 [系统光标解除关联接口](https://developer.apple.com/documentation/coregraphics/cgassociatemouseandmousecursorposition%28_%3A%29)，退出、切屏或失焦必恢复。相对量保留小数余量，拖动不受屏幕边缘限制。手势、两轴滚轮和惯性分开处理，避免捏合与滚动叠加。Magic Mouse、触控板、多键鼠标分别验收，系统过滤的按键需提供替代。普通事件的 delta 不当作原始硬件计数。
- 鼠标可由采集画面自带，也可分离形状、热点和位置。一次只显示一个权威光标。远端隐藏或进入相对模式时同步隐藏。软件预测光标不能用于操作延迟测量。

## 原生界面约定

参考 UU 官方[设备页](https://uuyc.163.com/docs/media/2d609b41d435a38eaae6.png)与[控制中心](https://uuyc.163.com/docs/media/db3033d55257eaab15a1.png)的操作顺序。这两张图是桌面端示意，具体 Mac 版本仍需核对。

- 设备页左侧最近、收藏和分组，右侧只显示设备名、可用状态、最近确认时间、权限与连接入口。离线和状态未知分开，未授权不显示桌面预览。通过菜单栏或 Dock 回到会话，设备和窗口一一对应。
- 会话顶部悬浮工具栏集中显示屏幕、画质、键鼠模式、音量、全屏、统计和断开。无操作时收起，拖动时间轴或视口时不抢焦点。主机持续显示控制方、已授权限和一键断开。统计面板显示实际协商值、回退原因和帧节奏。
- 首次选择工作流时展示按键说明和释放指针的方法。设置页管理配对撤销和各项权限。文件传输单独显示方向、进度、冲突和取消，不在会话中自动上传剪贴板。
- 用系统语义色、SF Symbols、系统字体和动态深浅色。建议 4 pt 间距基数，8 pt 控件圆角，13 pt 正文。错误同时给文字和图标，保留键盘焦点环。遵循减少动态效果设置。窗口控件与浮层动效不阻塞视频提交。
