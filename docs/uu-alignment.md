# 与网易UU远程的架构对齐

来源：本机安装的 UU 远程（`C:\Program Files\Netease\GameViewer`）中的**可观察信息**
（模块名、导入表、二进制内字符串、`config/streamer/*.json` 能力缓存）。
仅做兼容性/架构分析，未复制其代码或二进制；NyaDesk 的实现均基于公开库（FFmpeg、
NVENC、OpenH264 等）。

## UU 的实际技术栈（观察结论）

- 传输：自研/内置 **WebRTC**（`modules/rtp_rtcp`、`video_coding/codecs/h264|h265`、
  `h265_vps_sps_pps_tracker`、AV1 RTP depacketizer），视频走 RTP/RTCP。
- 编解码：**H.264 + H.265/HEVC** 双向，另见 AV1 解析/WebRTC 路径；
  `streamer-config.json` 对老 N 卡（GTX 6/7/8/9、Quadro）在**主控端禁用 HEVC 解码**。
- 硬件编码：`NvEncD3D11Encoder`（NVENC，D3D11 纹理输入）、`VAMFD3D11Encoder`（AMD AMF）、
  Intel oneVPL（`MFX::DXGI1Device`）；软件兜底为 Cisco OpenH264 + 静态 FFmpeg libavcodec。
- 硬件解码：`D3D11H264Decoder` / `D3D11H265Decoder`（DXVA）、AMF 解码（texture copy pool、
  low-latency、surface-copy=false），FFmpeg（dxva2/软解）兜底。
- 零拷贝：捕获/编码/解码/渲染全链路 D3D11 纹理 + 表面池，尽量不落 CPU。
- 能力探测：`StreamerCodecDetector.exe` 生成
  `encoder/decoder_codec_capability_cache.json`（GPU 指纹 + codec × chroma × bit depth ×
  impl × 适配器矩阵），运行时按缓存选择并逐适配器回退。

## 对齐矩阵

| 能力 | UU | NyaDesk 现状 | 差距 / 计划 |
|---|---|---|---|
| 传输 | WebRTC RTP | QUIC（自研流） | 保留 QUIC（P2P 更直接）；如需浏览器互通再评估 RTP |
| 编码 H.264 | NVENC/AMF/QSV/OpenH264 | NVENC / OpenH264 | 已对齐（NVIDIA 机器） |
| 编码 H.265 | 支持 | **已支持**（NVENC HEVC，UI 可选） | 完成 |
| 编码 AV1 | 有相关代码 | 无 | 后续（NVENC AV1 + FFmpeg AV1 解码） |
| 解码 H.264/HEVC | DXVA/AMF + FFmpeg 兜底 | **FFmpeg D3D11VA（H264/HEVC 自动识别）** + CPU 兜底 | 已对齐（N/I/A 通用） |
| 零拷贝 | 全链路纹理 | 无（GPU→CPU 回读 + swscale） | **优先级最高**：捕获纹理→编码、解码纹理→Qt 渲染 |
| 能力探测缓存 | StreamerCodecDetector + JSON | 无（NVENC 逐适配器回退） | 后续：探测 + 缓存 + 按 GPU 策略 |
| 老卡 HEVC 禁用表 | 有（配置下发） | 无 | 后续（并入能力探测策略） |
| 低延迟 | ULL、无 B 帧、surface-copy=false | ULL、无 B 帧、`AV_CODEC_FLAG_LOW_DELAY`、slice 线程 | 已对齐 |
| 画质档位 | 分辨率/帧率/码率 | 分辨率 auto/1080p/720p/540p、帧率 30–240、码率 4–30Mbps | 已对齐 |
| 主控 UI | 标签页+状态浮层+控制中心 | 已实现（自绘标题栏、状态浮层、计时、编码/解码显示） | 基本对齐 |

## 实测吞吐（本机 RTX 3050 Ti + Intel UHD）

| 分辨率 | NVENC 编码 | FFmpeg D3D11VA 解码* |
|---|---|---|
| 540p | 475 fps | 280 fps |
| 720p | 349 fps | 188 fps |
| 1080p | 183 fps | 100 fps |
| 4K | 33 fps | — |

*含回读与 swscale 转换；零拷贝后可再上一个台阶。

## 建议的实施顺序

1. **零拷贝 GPU 管线**（收益最大，决定 720p/1080p 高帧率能否达标）：
   捕获 D3D 纹理 → 着色器缩放/NV12 转换 → `NV_ENC_REGISTER_RESOURCE` 直接编码；
   解码端 D3D11 纹理 → Qt 渲染（避免 `av_hwframe_transfer_data` 回读）。
2. **能力探测 + 缓存 + 按 GPU 策略**（含 HEVC 禁用表、逐适配器选择、codec impl 记录）。
3. **AMF / oneVPL 编码后端**（本机有 Intel UHD 可验证 QSV；AMF 需要 A 卡机器）。
4. AV1（NVENC AV1 编码 + FFmpeg D3D11VA AV1 解码）与码率/画质策略细化。
