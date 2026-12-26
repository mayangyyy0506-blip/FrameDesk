# Windows 工作站准备与验证

> 这是前期调研与验收准备记录。0.1.0 构建、连接、实现及限制见[测试版手册](alpha.md)。

**当前状态**　还没有目标工作站的配置或实测数据。建议第一轮选择仍在维护的 Windows 11 x64、已登录的普通桌面、单屏 SDR 和有线局域网。先确认显示器接在哪块 GPU 上，再决定先接入哪个编码器。Windows 10 单列兼容测试，Home / Pro 常规支持已于 2025 年 10 月 14 日结束，另查 ESU 或 LTSC 的实际更新状态。[微软生命周期](https://learn.microsoft.com/en-us/lifecycle/products/windows-10-home-and-pro)

## 1. 只读盘点

在目标 Windows 机器上审阅 [windows-inventory.ps1](../tools/windows-inventory.ps1) 后，从项目根目录的普通用户 PowerShell 运行以下命令。若单位策略禁止执行脚本，直接使用下表记录，无需修改执行策略。

```powershell
.\tools\windows-inventory.ps1
```

脚本用本地 [Get-CimInstance](https://learn.microsoft.com/en-us/powershell/module/cimcmdlets/get-ciminstance?view=powershell-5.1) 查询 Windows 版本与架构、CPU 型号与核心数、可见物理内存字节数、显卡型号、驱动及显示模式线索、已连接物理网卡的介质与协商速率。默认把 JSON 打到控制台，不写文件、上传、测网速、采集画面或调整设置。只输出选定字段，排除账户、主机名、机器标识、网卡地址及原始报错。分享前可自行删减型号信息。`Notes` 中的空结果或失败表示需要核实该项，空值不按零处理。

- [Win32_VideoController](https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-videocontroller) 按控制器返回信息，同一 GPU 驱动的多个输出可能只显示一组模式。`AdapterRAM` 仅有 32 位，脚本刻意略去这一字段。核对任务管理器中的专用 GPU 内存容量，技术验证时再读取 [DXGI 适配器信息](https://learn.microsoft.com/en-us/windows/win32/api/dxgi/ns-dxgi-dxgi_adapter_desc)。
- [MSFT_NetAdapter](https://learn.microsoft.com/en-us/previous-versions/windows/desktop/legacy/hh968170%28v%3Dvs.85%29) 的 `NdisPhysicalMedium` 中，14 表示以太网，9 表示原生 802.11。收发速率以 bit/s 表示。多条连接需另核对实际路径。路由器协商速率不能证明互联网可用上行带宽。
- **验证边界**　已在 macOS ARM64 用 PowerShell 7.7.1 解析原脚本并检查缺少 CimCmdlets 的退出提示。用测试替身验证正常返回、单项失败、空结果、全部失败，覆盖双显卡、中文、64 位数值和多余标识字段过滤。未在 Windows PowerShell 5.1 或真实 CIM 提供程序上运行。首次 Windows 试运行应将结果与系统设置、任务管理器逐项比对。

## 2. 现场记录模板

可在本机另存下表。每台工作站、每套接线各记一份。无需填写 IP、序列号、账户、项目文件名或许可证。

| 需要补齐的信息 | 获取位置与用途 | 记录 |
|---|---|---|
| Windows 版本、内部版本号及补丁、架构、更新支持状态、是否为 N 版 | `winver` 与设置 → 系统 → 关于。核对媒体组件是否可用 | 待填 |
| CPU 型号、内存、台式或笔记本、供电模式 | 任务管理器 → 性能。判断软编余量与降频风险 | 待填 |
| 每块 GPU 型号、专用显存、驱动版本和分支、核显是否启用 | 性能 → GPU，显卡控制面板。分别记桌面输出、视口渲染和离线渲染使用的显卡 | 待填 |
| 每块屏的物理接线、所属 GPU、主副屏、排列、旋转、像素尺寸、精确 Hz、DPI 缩放、HDR、位深、ICC | 设置 → 系统 → 显示 → 高级显示。记录扩展坞与关屏后是否仍有有效输出 | 待填 |
| 网络介质、实际上下行、局域网与跨网 RTT/抖动/丢包、VPN、UDP 限制、是否同子网 | 在双方授权的测试路径测量。标明时间段与是否走中继 | 待填 |
| 默认音频输出、共享模式格式、切换耳机/HDMI、应用是否独占 | 设置 → 系统 → 声音。先试系统回环 | 待填 |
| 键盘布局、输入法、鼠标速度/增强指针精度、按键、数位板型号、常用映射 | 确定 Maya 和 Blender 的本地对照操作 | 待填 |
| Maya、Blender、UE、渲染器版本，目标分辨率/帧率，场景帧数、典型显存峰值 | 指定可重复的非敏感测试场景、相机运动和时间轴区间 | 待填 |
| 登录与睡眠方式、其他录屏/串流程序、设备管理策略 | 判断桌面是否可访问、是否有并发采集/编码竞争 | 待填 |
| 若本机编译，记录 MSVC、Windows SDK、CMake 与选定 GPU SDK 版本 | 仅开发机需要工具链。运行端单独核对驱动与运行库 | 待填 |

## 3. 技术验证顺序

### 采集与纹理

1. 在进程清单启用 Per-Monitor V2，枚举 DXGI 适配器及活动输出。按选中输出所在适配器创建 D3D11 设备，记录当前屏幕矩形、旋转和色彩属性。笔记本可能存在独显渲染、核显输出的组合，先测同卡采集与编码，再独立测跨卡复制及同步代价。多屏逐个创建复制接口，按时间戳组合。无活动输出时显示原因，暂不引入虚拟驱动。[DuplicateOutput](https://learn.microsoft.com/en-us/windows/win32/api/dxgi1_2/nf-dxgi1_2-idxgioutput1-duplicateoutput) · [DPI 感知](https://learn.microsoft.com/en-us/windows/win32/hidpi/high-dpi-desktop-application-development-on-windows) · [GetDesc1](https://learn.microsoft.com/en-us/windows/win32/api/dxgi1_6/nf-dxgi1_6-idxgioutput6-getdesc1)
2. 首测 Desktop Duplication。有限超时等待，静止桌面超时不计掉帧。区分仅光标更新与桌面更新，按可见性决定是否另叠光标。首轮处理整帧，后续若按脏矩形重建，先移动区域再覆盖变化区域。显式处理旋转。遇到 `DXGI_ERROR_ACCESS_LOST` 时暂停输入、重新枚举与核对授权，再恢复画面。遇到安全桌面或受保护内容时明确提示并尊重系统限制。[桌面复制](https://learn.microsoft.com/en-us/windows/win32/direct3ddxgi/desktop-dup-api) · [AcquireNextFrame](https://learn.microsoft.com/en-us/windows/win32/api/dxgi1_2/nf-dxgi1_2-idxgioutputduplication-acquirenextframe)
3. 在归还桌面帧前将 GPU 处理提交至自有纹理池，保证资源使用顺序，归还后禁止再引用该帧。优先验证 D3D11 视频处理器将 BGRA 缩放及转换为 NV12，明确输入与输出色域、传递函数和量化范围。编码器完成前不复用对应纹理。队列饱和时淘汰尚未提交的旧帧，保留最新画面。跟踪 GPU 复制、格式转换、CPU 回读和排队各自开销。D3D12 作为后续专项，仅在跟踪显示存在瓶颈时评估迁移成本。[ReleaseFrame](https://learn.microsoft.com/en-us/windows/win32/api/dxgi1_2/nf-dxgi1_2-idxgioutputduplication-releaseframe) · [VideoProcessorBlt](https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11videocontext-videoprocessorblt) · [输出色彩](https://learn.microsoft.com/en-us/windows/win32/api/d3d11_1/nf-d3d11_1-id3d11videocontext1-videoprocessorsetoutputcolorspace1)
4. 单窗口、特定桌面兼容性或 HDR 试验时比较 Windows Graphics Capture。先检查 `IsSupported`，由本地用户选取范围，尺寸变化时重建帧池。Win32 的 `CreateForMonitor` 需 Windows 10 1903 起。HDR 分支评估 WGC 浮点纹理和 `DuplicateOutput1` 的高位深格式。无法保持高精度时显式做一次 HDR → SDR 映射，未经验证不标称 HDR。[WGC 与 HDR](https://learn.microsoft.com/en-us/windows/apps/develop/media-authoring-processing/screen-capture) · [CreateForMonitor](https://learn.microsoft.com/en-us/windows/win32/api/windows.graphics.capture.interop/nf-windows-graphics-capture-interop-igraphicscaptureiteminterop-createformonitor) · [DuplicateOutput1](https://learn.microsoft.com/en-us/windows/win32/api/dxgi1_5/nf-dxgi1_5-idxgioutput5-duplicateoutput1)

### 编码后端

第一组用 H.264、8 位、4:2:0、SDR、1080p60 做对照，关闭 B 帧和前瞻，记录实际协商的 profile、level、码率、关键帧策略与缓冲深度。此配置仅用于建立基线。对每组新配置按“查询能力 → 初始化 → 连续编码 → Mac 硬解 → 实际呈现”逐关记录，任何一步失败都要显示具体原因。HEVC Main10、AV1、4:4:4、高刷新率与自定义尺寸分别验证，并记录测试过的组合。

| 工作站条件 | 优先验证 | 失败或竞争时 |
|---|---|---|
| NVIDIA | 用 `NvEncGetInputFormats`、`NvEncGetEncodeCaps` 探测，注册自有 D3D11 输入纹理，比较低延迟预设 | 记录会话创建结果、驱动兼容、显存与复制开销。[NVENC 编程指南](https://docs.nvidia.com/video-technologies/video-codec-sdk/13.1/nvenc-video-encoder-api-prog-guide/index.html) |
| AMD | AMF 初始化 DX11 上下文，查询组件 `GetCaps`，比较 Low Latency 与 Ultra-low Latency | 单独量化预分析对 3D 工作负载的影响。[AMF 编码说明](https://github.com/GPUOpen-LibrariesAndSDKs/AMF/blob/master/amf/doc/AMF_Video_Encode_API.md) · [组件接口](https://github.com/GPUOpen-LibrariesAndSDKs/AMF/blob/master/amf/public/include/components/Component.h) |
| Intel | 选择 Intel VPL 硬件实现，经 `MFXVideoENCODE_Query` 核对回写参数与实际加速方式，测异步编码 | 若要从另一块 GPU 搬运纹理，比较包含搬运的总时延。[Intel VPL 示例](https://github.com/intel/libvpl/blob/main/examples/api2x/hello-encode/README.md) · [接口](https://github.com/intel/libvpl/blob/main/api/vpl/mfxvideo.h) |
| 厂商路径不可用 | 先检查系统 Media Foundation 硬件 MFT，再验证系统 H.264 软件编码器是否可用 | 记录实际实现和 CPU 回读成本，无法达到目标时明示降档或停止。不得静默标记为硬编。[MFTEnumEx](https://learn.microsoft.com/en-us/windows/win32/api/mfapi/nf-mfapi-mftenumex) · [H.264 编码器](https://learn.microsoft.com/en-us/windows/win32/medfound/h-264-video-encoder) |

### 输入、音频与授权

- 普通桌面中的键鼠控制必须经过本地明确授权，并持续显示连接状态和断开入口。快捷键按物理扫描码和扩展键处理，文本输入走独立的输入法提交路径。检查 `SendInput` 成功数量，仅追踪本会话注入的按下状态。失焦、断线、心跳超时、撤销或桌面切换均触发释放。UIPI 可阻止向更高完整性应用输入，失败原因未必可精确辨认。登录、UAC 安全桌面、提权程序和无人值守均不计入首轮通过范围。[SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput) · [键盘事件](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-keybdinput)
- 绝对坐标先去掉 Mac 画面的黑边并反转缩放和旋转，再加 Windows 输出偏移，按整个虚拟桌面物理边界归一化到 0–65535。测试负坐标副屏与混合 DPI。视口拖动另测相对位移累计，保留细小增量，分离侧键、滚轮与中键。Windows 的鼠标速度和加速度会影响相对移动，保留用户原设置，按应用验证旋转结果。[鼠标事件](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-mouseinput)
- 音频单独授权。WASAPI 对所选输出端点做共享模式回环，会包含该端点的其他应用声音。测试静音、默认设备热切换、独占输出及设备丢失。`GetBuffer` 返回的 QPC 位置已经换算为 100 纳秒单位，DXGI `LastPresentTime` 是原始 QPC 计数。先统一时基，再比较音画漂移。跨机器的单调时钟禁止直接相减。[WASAPI 回环](https://learn.microsoft.com/en-us/windows/win32/coreaudio/loopback-recording) · [音频时间戳](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/nf-audioclient-iaudiocaptureclient-getbuffer) · [桌面帧元数据](https://learn.microsoft.com/en-us/windows/win32/api/dxgi1_2/ns-dxgi1_2-dxgi_outdupl_frame_info)

## 4. 首轮验证与故障定位

以下是待执行的实验。每轮固定场景、供电模式、驱动、显示器刷新率和渲染设置。先预热，再按下列顺序测试，各运行三次，以相同工作量对照。记录中位数、P95 和异常原因，保留失败项。

| 步骤 | 操作 | 判断依据 |
|---|---|---|
| A 本地基线 | 不运行远程程序。分别测 120 秒视口运动与固定帧段离线渲染 | 记录本地视口帧时间、渲染总耗时、CPU、GPU 3D/计算、显存峰值 |
| B 只采集 | 同样负载分别开 DXGI / WGC，测试静止、拖窗、全屏切换、拔插屏幕 | 记录捕获间隔、仅光标更新、`AccumulatedFrames`、重建次数与耗时。桌面更新合并不能直接判作动画丢帧 |
| C 加转换和编码 | 同卡优先。逐一加入缩放、编码和必要的跨卡传输。复测 Maya Viewport 2.0、Blender Eevee / Cycles、UE、Arnold GPU、Redshift 中已具备的软件 | 每段记录提交到完成的耗时、编码队列深度、Video Encode 和 Copy 引擎占用。渲染增幅 = (本轮用时 ÷ A 用时 − 1) × 100%。软件缺席标为未测 |
| D 接入 Mac | 左/中/右键配合 Alt 连续操作，再测 Shift / Ctrl + 中键、滚轮、侧键、失焦与中途断网 | 核对同一动作的视口结果。报告漏键、重复点击、卡键、指针偏差和撤权后的输入。发生未授权输入立即阻断后续发布 |
| E 同步验证 | 使用带逐帧编号与同步闪光/短音的自有测试片，在两端观察 24/25/30/60 fps。切换音频设备并重复 | 对照源帧编号、采集与呈现记录，标出源帧重复、传输掉帧和刷新节奏差异。用同一台高速相机拍摄输入触发和 Mac 屏幕变化，单列真实端到端时延 |

单次结果应至少保留版本、场景代号、路径、实际编码参数、测量区间、样本数、分位数、异常计数和结论。默认不保存桌面录像、音频内容、键入的字符或工程路径。
