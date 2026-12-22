# dt-media-grab

把桌面客户端里「能播放、但没有下载按钮」的视频，抓成本地文件。

面向的是这类场景：课程/会议回放只能在客户端里在线看，没有导出入口，但你确实有观看权限。
工具的做法不是录屏，而是在本机挂一个代理，把播放器**自己请求过**的流地址记下来，再并发把分片拉完、无损合成一个文件。

- 不需要录屏，不损失画质（拿到的是流本身的数据）
- 不需要虚拟声卡，不需要后台常驻
- 不碰账号、不注入客户端进程
- 双击即用，Windows 10 / 11；当前实测环境是**钉钉 PC 客户端**的群文件视频预览

> 它只能拿到**你当前设备本来就能播放**的流，不会凭空产生访问权限。请仅用于备份你本人有权访问的内容，并自行确认使用方式符合所在平台的服务条款。

**English** — A one-click Windows tool that saves videos which desktop clients only let you *stream*
(no export button). It puts a local mitmproxy in front of the system proxy, records the HLS manifest and
segment URLs the player itself requests, downloads the segments in parallel with .NET `HttpClient`, and
remuxes them losslessly with ffmpeg. No screen recording, no virtual audio device, no process injection.
Double-click `start.cmd`, open each video once, double-click `stop.cmd`. Requires PowerShell 7 and
Python 3.9+ (mitmproxy is auto-installed); ffmpeg is optional. MIT licensed.

### 和常见的替代做法比

| 做法 | 画质 | 要不要一直开着看 | 音轨 | 备注 |
| --- | --- | --- | --- | --- |
| 屏幕录制 | 二次压缩，会糊 | 要，得看完全集 | 要虚拟声卡，常拿不到声 | 最慢最差 |
| 浏览器插件嗅探 | 插件给什么算什么 | 要 | 多数只有视频轨 | 对桌面客户端无效 |
| **本项目** | 流本身的画质，无二次损失 | **不用**，点开 1 秒即可 | 原音轨一起拿 | 只取客户端已授权的流 |

---

## 快速开始

1. 安装 **PowerShell 7**（Win10/11 自带的是 5.1，不够）：

   ```powershell
   winget install --id Microsoft.PowerShell -e
   ```

2. 双击 **`start.cmd`**。

   首次运行会自动检查依赖：缺 `mitmdump` 时用 pip 自动装（需要 Python 3.9+），缺 `ffmpeg` 只是退化成 `.ts` 原始拼接。

3. 按提示**把客户端完全退出再重开**（首次会安装根证书，浏览器内核只在启动时读证书）。

4. 在客户端里把目标视频**逐个点开播放**，看到画面就可以关掉，接着点下一个。

   每点一个，后台就会开始下载并合成，窗口里会打印 `已存 xxx.mp4`。

5. 全部点完，按 `Ctrl+C`，或者双击 **`stop.cmd`**。

   > 手动点×关窗口也可以，剩下的任务会转交后台进程继续下完。

输出在 **`downloads\`**（脚本同目录），文件名取自播放器窗口标题。

---

## 常用参数

```powershell
# 分门别类放
.\start.cmd -Course math

# 同时下 4 个，每个视频 24 个分片并发
.\start.cmd -Course math -MaxWorkers 4 -Parallel 24

# 跑 30 分钟后自动停
.\start.cmd -Minutes 30

# 只做环境自检
.\start.cmd -Doctor

# 看看当前能否从窗口标题取到文件名
.\start.cmd -ListTitles

# 停止并还原系统代理
.\start.cmd -Stop

# 清除根证书和所有状态（不再使用本工具时执行）
.\start.cmd -Clean
```

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-Course` | 空 | 输出子目录名 |
| `-OutDir` | `.\downloads` | 输出根目录 |
| `-Port` | `8081` | 本地代理端口，被占用就换一个 |
| `-Parallel` | `16` | 单个视频的并发分片数 |
| `-MaxWorkers` | `3` | 同时下载的视频个数 |
| `-Minutes` | `0` | 自动停止（分钟），0 = 一直跑 |
| `-Hosts` | `aliyuncs.com,alicdn.com,dingtalk,ddstatic` | 只记这些域名的请求，逗号分隔 |
| `-Referer` | `https://im.dingtalk.com/` | 部分 CDN 校验防盗链，可改成别的 |
| `-Stop` / `-Doctor` / `-Clean` / `-ListTitles` | — | 见上 |

---

## 原理

```
客户端播放器 ──HTTPS──▶ 系统代理 127.0.0.1:8081 (mitmproxy)
                              │  解密 + 记录 .m3u8 / .ts 的完整签名地址
                              ▼
                         state\urls.txt
                              │  主循环去重、排队
                              ▼
                  worker.ps1 ──HttpClient 并发──▶ 分片
                              │  校验 + 重试
                              ▼
                     ffmpeg -c copy（无重编码）──▶ downloads\xxx.mp4
```

1. **挂代理**：把系统 WinINET 代理指向本机的 mitmproxy 实例，播放器的 HTTPS 请求就会经过它。
   装了根证书后 mitmproxy 能解密，看到完整 URL（包含对象存储的签名参数）。
2. **记地址**：插件 `addon/capture.py` 只保留媒体扩展名、只保留白名单域名，写进 `urls.txt`。
   这里有个坑：mitmproxy 会把 `%7B` 解码成 `{`，而对象存储的签名按原始编码校验，回放前必须重新编码，
   否则一定 `403 SignatureDoesNotMatch`。
3. **下载**：主循环发现 `.m3u8` 就按「流的目录」去重、起一个独立进程；`worker.ps1` 解析清单
   （主清单会自动跟随第一条子清单），用 .NET `HttpClient` 并发拉分片，每个分片校验大小和 TS 同步字节 `0x47`，
   失败重试 3 轮。
4. **合成**：`ffmpeg -f concat -c copy` 直接封装，不解码不重编码；没有 ffmpeg 就按顺序二进制拼接。
5. **命名**：每 2 秒采样一次可见窗口标题，取后缀像视频文件名的那个，一个标题只消费一次，
   避免两个视频拿到同一个名字；同名自动加 `_2`。

为什么必须「点开播放」：清单只在播放器初始化时请求**一次**，之后播放器自己拿分片。
拿到清单以后就不用看了，整个视频可以在后台拉完。

---

## 它会改你系统上的什么

只有两处，都能撤销：

| 改动 | 位置 | 撤销 |
| --- | --- | --- |
| 系统代理（临时） | `HKCU\...\Internet Settings` 的 `ProxyEnable/ProxyServer/ProxyOverride` | 退出时自动还原原值；`-Stop` 可强制还原 |
| mitmproxy 根证书 | `Cert:\CurrentUser\Root`，同时生成 `%USERPROFILE%\.mitmproxy\` | `start.cmd -Clean` |

根证书是解密 HTTPS 的必要条件。**用完建议执行一次 `-Clean`**：那个目录里有根证书私钥，
留着等于本机放了一把可签发任意站点证书的钥匙。

不改 hosts、不加防火墙规则、不注册服务、不建计划任务、不写注册表自启动。

---

## 常见问题

**一条地址都没抓到**

- 客户端可能不读系统代理：去找它自己的代理设置，填 `127.0.0.1:8081`；
- 也可能是证书没生效：完全退出客户端再打开；
- 看 `state\run.log` 里有没有 `MEDIA` 记录。

**抓到了但下载失败 / 403**

- 大概率是签名编码问题，已在 `capture.py` 和 `worker.ps1` 两处还原编码，若换了别的 CDN 需要按它的规则调整；
- 也可能是签名过期：清单拿到就尽快下，别隔太久。
- 新版钉钉播放器可能不再给 `.m3u8`，而是直接给 `video/mp4` 的直链（路径以 `.mp4` 结尾、带 `Expires/Signature`）。`worker.ps1` 会先探测响应：是 m3u8 就按分片下载，是直链媒体就整段落盘，不会再拿 MP4 二进制去当清单解析。
- 旧版本报 `Invalid URI: A Dos path must be rooted` / `The hostname could not be parsed` 就是拿直链 MP4 当清单解析导致的，已修复。

**文件名是 `video_20261210_123456.mp4`**

- 说明播放器窗口标题里没有文件名。先跑 `start.cmd -ListTitles` 确认能否看到；
  有些客户端标题只显示「视频预览」，那就只能事后手动改名。

**画质只有 480P**

- 客户端在线播放走的是转码流，档位就是它给的。原片要下载权限才能拿到，本工具做不到。

**下载中途我关了窗口**

- 已经开始的会继续下完（它们不依赖代理）；没开始的会在 `-Stop` 时转交后台进程补完。

---

## 项目结构

```
start.cmd          双击入口（检查 PowerShell 7 后转交 start.ps1）
stop.cmd           双击停止（还原代理）
start.ps1          主流程：依赖检查、证书、代理、抓取循环、队列、清理
worker.ps1         单流下载器：清单解析 → 并发下载 → 校验重试 → 合成
addon/capture.py   mitmproxy 插件：白名单 + 记录 + 签名编码还原
requirements.txt   mitmproxy
state/             运行时状态（自动生成，已 gitignore）
downloads/         输出目录（已 gitignore）
```

只用两个外部依赖：`mitmproxy`（必需）、`ffmpeg`（可选，用来封装成 mp4）。
下载内核是 .NET 的 `HttpClient`，不需要 curl。

---

## 已验证范围

**实测对象：钉钉 PC 客户端（Windows 11）的群文件视频预览播放器。**
它在客户端里只能在线看、没有下载按钮，播放的正是 HLS 转码流，正好是本工具的适用场景。

- 实测规模：30 余个视频，单集 2.5–4.5 小时、1000–1600 个分片，全部成功合成
- 画质：客户端给的转码档 856×480 / 640×480，H.264 + AAC，无二次损失
- 环境：Windows 11 + PowerShell 7.6 + mitmproxy 12.x + ffmpeg 7.1
- HLS（`.m3u8` + TS 分片），含「主清单 → 子清单」两级结构
- 直链 MP4：新版钉钉播放器对部分课程直接返回 `video/mp4`（`playVideo/...mp4?Expires=...#`，整段文件），`worker.ps1` 自动识别并整段下载，文件名仍取自窗口标题

其他客户端原理相同（HTTP 代理 + HLS），但没有逐一验证过；换成别的客户端时，
把 `-Hosts` 改成它请求的域名关键字即可。

- 未覆盖：DRM 加密流、fMP4 分片、需要登录态 Cookie 才能拉的私有流

## License

MIT，见 [LICENSE](LICENSE)。