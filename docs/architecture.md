# 核心架构决策草案

**推荐 A，保留测量后更换传输层的选择。** 做同一台已登录 Windows 工作站的真实桌面镜像与交互。Mac 端原生渲染和输入，Windows 端原生采集和编码。先比较一次手指按下到画面可见的完整时间，再判断是否有必要自建媒体传输。以下保留开发前的技术评审和长期设计。0.1.0 已实现 A 的变体，Mac 使用 libwebrtc，Windows 使用 Pion 和原生媒体接口。会话限制及工程取舍见[测试版说明](alpha.md)。

## 1. 候选路线

所有判断均为工程预估。相同条件为单用户、单屏、桌面已解锁、1080p60 SDR、三键鼠标。比较时同时记录 3D 视口本地开销与 Mac 的实际显示结果。

| 路线 | 性能与可调性 | 稳定性、跨网 | 兼容性与产品约束 | 初始开发 / 长期维护 | 如何取舍 |
|---|---|---|---|---|---|
| **A 原生两端 + C++ libwebrtc** | 可接硬件编解码，媒体具备反馈、调速和抖动缓冲。默认队列、帧转换、调度可能增加延迟 | ICE、SRTP、DataChannel、音视频同步复用同一栈。仍需信令、配对、TURN 和重连逻辑 | 可控制现有桌面。需验证 D3D11 原生帧、Mac 原生输出、H.264 等级和构建开关。HEVC、AV1、全色度另测 | 中高 / 中高。依赖体积大，C++ 接口演进快 | **先做**。最容易把精力用于输入、GPU 竞争和动画节奏 |
| **B 原生两端 + Rust QUIC 数据报与可靠流** | 可直接发送编码访问单元的分片，精细安排时限、优先级、帧淘汰。低延迟潜力需实测 | QUIC 提供连接、加密和拥塞控制。仍需设计媒体分片、反馈、音画同步、时钟、丢失恢复、带宽估计，以及穿透和中继适配 | 两端受控时更易约定非主流色彩和编码组合。受 UDP 可达性、MTU、平台适配影响 | 高 / 高。自持媒体协议、网络回归、Rust FFI 和跨平台诊断 | 若 A 已证实无法满足关键指标，仅对受阻路径做同机 A/B，再决定迁移 |
| **C Swift + FreeRDP 客户端 + Windows RDP 服务** | 文本办公和基本管理有现成路径。鼠标相对模式、采集位置、编码调度和帧跟踪可控性低 | 成熟会话栈。跨网另需授权网关或受管网络 | 主机受 Windows 版别约束。会话切换、GPU 上下文与现场相同桌面需实测，难以保证 3D 工作连续性 | 演示低 / 深定制高 | 可作办公对照。无法满足独立控制媒体链路这一产品目标 |

依据包括 [libwebrtc 原生构建](https://webrtc.googlesource.com/src/+/refs/heads/main/docs/native-code/development/README.md)、[WebRTC 媒体和传输](https://www.rfc-editor.org/rfc/rfc8835.html)、[QUIC](https://www.rfc-editor.org/rfc/rfc9000.html)、[QUIC DATAGRAM](https://www.rfc-editor.org/rfc/rfc9221.html)、[FreeRDP](https://github.com/FreeRDP/FreeRDP) 与 [Windows RDP 主机限制](https://learn.microsoft.com/en-us/windows-server/remote/remote-desktop-services/remotepc/remote-desktop-allow-access)。这些资料说明接口和协议范围，不提供本项目性能排名。

### 改选条件

- 固定并记录 libwebrtc 提交、补丁、构建开关和工具链，两端能从干净环境重建。先测**不联网**采集编码和解码显示，再接入同机或局域网 WebRTC。记录每次 CPU 映射、GPU 复制、I420 转换、队列深度及耗时。
- 如果编码前持续发生全帧 CPU 回读或硬解输出强制转 I420，先改原生帧适配与缩放路径。若无法消除，或基线达标而引入传输后仍连续三轮超出[验收目标](acceptance.md)，依据分段跟踪定位。只有瓶颈归属于不可调媒体栈时再开 B 的限时比较。
- 如果只有 4:4:4、HDR 或 HEVC 协商受阻，保留已通过的 SDR 路线，独立评估扩展与自定义传输。不为了未经证实的高阶能力重写稳定的控制和授权层。

## 2. 推荐数据流和模块边界

```text
Mac  AppKit / SwiftUI ── 连接、焦点、设备、权限 ── Windows 可见的会话窗口
            │                    双向认证信令                    │
            ├── 键鼠与释放 ─── WebRTC DataChannel ──→ 输入状态机 → SendInput
            │                                                  │
            │         RTP / SRTP                 选定桌面 → DXGI → D3D11
  Metal ← VideoToolbox ←──── 视频 ────← 硬件编码器 ← NV12 转换和缩放
  音频设备 ← 播放缓冲   ←──── Opus ────← WASAPI 指定输出设备回环
            └──── 路径和媒体统计 ←── 两端只交换统计与能力 ─────┘
```

- **共享代码**用 C++20 封装 WebRTC、会话状态、协议校验与统计。Windows 用 C++/Win32/D3D11，Mac 用 Swift + 薄 Objective-C++ 桥。对 Swift 暴露不透明句柄、明确生命周期和版本号的 C 接口。回调传持有引用的像素缓冲，避免把逐帧字节拷入 Swift 数组。FFI 边界不得传播 C++ 异常。信令可在公网阶段使用 Go 独立部署。当前不同时引入 Rust 与 Go 两套运行工具。
- **采集**首选 DXGI。按实际桌面所在 GPU 选一家可用编码器，WGC 仅作兼容方案。超时无更新和丢帧分开计。Host 持有的采集资源在归还前转入自有纹理池，先按 3 槽起测，记录资源等待。先消除非必要 CPU 往返，实测后才标注零拷贝。[主机准备与备选路径](windows-host.md)
- **接入点**为 [原生帧缓冲](https://webrtc.googlesource.com/src/+/refs/heads/main/api/video/video_frame_buffer.h)、[编码器工厂](https://webrtc.googlesource.com/src/+/refs/heads/main/api/video_codecs/video_encoder_factory.h)、[解码器工厂](https://webrtc.googlesource.com/src/+/refs/heads/main/api/video_codecs/video_decoder_factory.h)。Windows 让 kNative 包装私有 D3D11 纹理，实现必要的 ToI420 回退并计数。编码器处理速率更新和关键帧请求，把真实帧类型、尺寸、时间戳交还 WebRTC。Mac 解码器输出持有 CVPixelBuffer 的原生帧，视频接收回调交给 Metal。要在固定版本上核查中间是否隐式缩放或转码。
- **协商**取采集格式、编码器、输送格式、解码器、显示器和用户偏好的交集。首测 H.264 8-bit 4:2:0 SDR，无 B 帧、无前瞻。核对双方 SDP 的 profile-level-id、packetization-mode、宏块率和实际 SPS。1080p60 的处理量按 120 × 68 × 60 = 489600 宏块/秒核查，不能直接复用默认的低等级声明。处理 RTP 分包、SPS/PPS 变化、IDR 恢复和 VideoToolbox 长度前缀格式。必要时降分辨率或帧率并告知原因。[WebRTC 视频要求](https://www.rfc-editor.org/rfc/rfc7742.html) · [H.264 RTP](https://www.rfc-editor.org/rfc/rfc6184.html)
- **音频**从选定 Windows 输出端点回环，统一到 48 kHz，先试双声道 Opus，按 10 ms 音频块对接自定义 WebRTC 音频设备模块。禁用面向语音的自动增益、降噪与不需要的回声处理。Mac 通过音频设备模块输出到系统设备，避免应用再串联一层大缓冲。以 RTP/RTCP 时基做同步，记录重采样、漂移和欠载。禁止默认采集 Mac 麦克风。[Opus RTP](https://www.rfc-editor.org/rfc/rfc7587.html) · [RTP/RTCP](https://www.rfc-editor.org/rfc/rfc3550.html)
- **排队**在采集后和显示前设有界队列，交互模式优先替换过期的未编码帧和已解码待显示帧。不可任意丢弃依赖链中的已编码参考帧。损坏时按播放截止时间判断重传价值，必要时请求关键帧。先测已有 NACK/PLI 和拥塞反馈，FEC 需在同等带宽下证明收益后启用。动画模式保留展示时间戳，发生迟到时显示漏帧提示，禁止插帧掩盖错误。[RTCP 反馈](https://www.rfc-editor.org/rfc/rfc4585.html)

## 3. 配对、传输与信任边界

**第一版限已登录的普通桌面，双方显式同意。** 同一局域网仅代表可达。发现设备、验证身份、允许观看、允许控制分成四步。使用平台或维护中的标准密码学实现，禁止自制加密算法和默认证书放行。

1. **本地配对**。Windows 用户打开限时配对窗口。首轮通过可信带外渠道交换并核对双方设备证书指纹，例如两端本地核对或传递公开邀请文件。只传公钥相关信息。短码可用于查找申请，不能充当唯一认证因素或密钥。未在双方明确确认前不传画面、不允许输入。局域网手工指定主机即可，自动发现可后加。
2. **信令**。已配对设备用固定对端身份的 TLS 1.3 双向认证连接交换 SDP、候选、权限和一次性会话上下文，禁用 0-RTT 控制。Windows 11 可用系统 Schannel。Windows 10 的 [Schannel 不支持 TLS 1.3](https://learn.microsoft.com/en-us/windows/win32/secauthn/protocols-in-tls-ssl--schannel-ssp-)，该分支须选用仍维护的独立 TLS 1.3 库，不降级。设备私钥存 Mac Keychain 或 Windows 用户范围密钥存储，DPAPI 仅保护需落盘的小型秘密。证书变化需重新配对。公网会合服务只转送端到端认证的信令，不得替换 DTLS 指纹。密钥丢失通过现场恢复，首版不做云端私钥同步。
3. **媒体绑定**。在已验证信令中绑定双方身份、本次角色、会话标识、授权范围和 SDP 的 DTLS 指纹。每次重新协商重新校验，对端身份变化则中止。视频与声音走 DTLS-SRTP，控制走 SCTP over DTLS。采用无媒体终止节点的两端连接。TURN 看到地址、流量与时序，不应获得内容密钥。仅有中继 TLS 不能满足端到端要求。
4. **网络路径**。首轮仅在选定的局域网接口和许可网段使用 host 候选，过滤 VPN 与非预期接口，并限制防火墙作用域。仅关闭 STUN/TURN 不能保证局域网隔离。跨网阶段加入 ICE/STUN、短时认证 TURN，优先验证本地直连，再验证公网直连，最后加密中继。记录实际选中的 candidate pair 和协议，不能只从 IP 或延迟推测。严格网络在许可范围内试 TURN/TLS。路径变更时冻结输入，ICE restart 后重验授权再等新帧，不自动恢复已按下状态。
5. **最小权限**。观看、控制、系统音频、麦克风、剪贴板读写、文件收发、管理动作独立授权，未授予即关闭。主机常驻状态和紧急断开优先于网络命令。授权界面出现前先冻结远端输入，只有本地可批准或增授权限。单窗口 WGC 首先只读，SendInput 无法单独保证事件局限于所选窗口。撤销时先在本地关闭采集及控制、释放按键，再通知对端并清理凭据。未授权、撤销、过期、错误角色、旧会话和超长消息一律拒绝。无人值守另行设计多因素认证、设备撤销与可信恢复。
6. **隐私与运维**。配对失败限速、邀请一次性和短期有效。日志默认本地轮转，只记脱敏设备代号、事件类型、时间、权限变化和错误码。禁止记录按键内容、剪贴板、文件名、原始 SDP、访问令牌、音视频。信令端只保留必要的短期路由状态。上线前复核第三方许可、软件清单、依赖更新、安全审计和双平台签名。

依据包括 [TLS 1.3](https://www.rfc-editor.org/rfc/rfc8446.html)、[WebRTC 安全架构](https://www.rfc-editor.org/rfc/rfc8827.html)、[SDP 身份绑定](https://www.rfc-editor.org/rfc/rfc8844.html)、[Keychain](https://developer.apple.com/documentation/security/keychain-services)、[Windows DPAPI](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata)、[ICE](https://www.rfc-editor.org/rfc/rfc8445.html)、[TURN](https://www.rfc-editor.org/rfc/rfc8656.html)、[coturn](https://github.com/coturn/coturn)。

## 4. 会话与输入协议草案

状态顺序为发现、身份验证、等待主机同意、协商、只读首帧、按授权激活控制、暂停或结束。恢复时校验设备、权限、显示器代次，丢弃旧事件。控制消息包含协议主次版本、会话代次、按通道独立的单调序号、显示器代次、类型和有界负载。未知主版本拒绝，有可选扩展时协商功能位。解析器验证长度、枚举、坐标、速率与权限，测试乱序、重复、断连和畸形输入。切屏或重配把显示代次与视频帧绑定，收到对应新帧的呈现确认后才恢复输入，避免控制消息与视频跨通道乱序。仅作释放的命令仍须校验身份和会话，只清理本会话已有状态，不依赖旧坐标有效。预留触笔能力位，无移动端实现。

| 数据 | 通道与顺序 | 丢失或阻塞策略 |
|---|---|---|
| 授权、撤销、显示切换、键和按钮边沿、已提交文本 | 可靠有序，控制与大文件隔离 | 按下/释放携带当时坐标、修饰键、拖动代次。按序去重。超期会话不重放输入 |
| 绝对位置 | 无序、过期即弃，只取较新样本 | 带最近控制边沿序号。先到的拖动位置等待相应按下，迟到位置不得越过释放。释放时带最终位置 |
| 相对拖动 | 同一拖动内发送累计位移及序号 | Host 对上次已应用累计量做差。新的累计值覆盖丢失样本。释放带最终累计量。验证 Windows 加速度对合并结果的影响 |
| 释放保障 | 失焦主动释放，Host 输入租约和状态快照独立兜底 | 首测 250 ms 心跳、1 s 超时，超时立即冻结并释放，只能显式重新激活。远端紧急断开无须等待心跳 |
| 音视频、统计、文件 | 音视频用媒体轨，统计可丢弃。后续传文件单独限速、分块与背压 | DataChannel 可能共享 SCTP 关联，不能假定分通道消除阻塞。拥塞时先暂停文件，再调码率和分辨率 |

约束参考 [WebRTC Data Channels](https://www.rfc-editor.org/rfc/rfc8831.html)。应用失败时，主机单独的监督逻辑还需验证输入模块异常退出后的释放。物理键与注入键同按可能发生冲突，首版只有一个活动控制方，本地用户随时可打断。
