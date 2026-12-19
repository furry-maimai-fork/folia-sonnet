# iOS 前台版

仓库里的 `ios/` 是 Capacitor iOS 工程，目前覆盖以下能力：

- **前台基本播放**：iOS 原生插件 `FoliaNativePlayer`（AVPlayer）出声，JS 侧沿用现有的 `nativePlaybackEngine` / `useNativePlaybackRuntime` 协议；`blob:` 等原生吃不到的地址（本地导入的歌）仍回落到 Web 的 `<audio>`。`AppDelegate` 和插件都把 `AVAudioSession` 设为 `.playback`，静音开关打开时也有声音。
- **歌词动画**：直接复用 Web 版的全屏歌词和视觉器，没有另写一套原生渲染。
- **在线搜索与登录**：iOS 原生插件 `FoliaNative` 提供 `httpRequest` 和 Cookie 读写，让内置的在线接口代码走 `URLSession` 而不是受浏览器 CORS 限制的 `fetch`。
- **本地大模型推理**：`FoliaAutomixModels`（`FoliaNativeModelsPlugin.swift` + `FoliaOnnxBridge` C++ bridge）把随包的 `beat_this.onnx` / `scnet.int8.onnx` 接到 ONNX Runtime 1.23.0：节拍分析、四轨分离，以及由原生预拆生成的 `vocals.wav` / `instrumental.wav` 缓存（通过 `registerSeparatedTracks` 注册给 `FoliaNativePlayer` 切轨）。

Android 专属的锁屏 / 壁纸 / 状态栏歌词、模组 Node 运行时、本地曲库原生扫描和 APK 自更新没有搬到 iOS；依赖这些能力的入口在 iOS 上按 Web 逻辑回退、隐藏或不可用。汽水、B 站、YouTube Music、Spotify、Apple Music 的专用链路同样没有 iOS 实现。原生模型的鼓点频带 `analyzeDrumBandsFromUrl` / 整曲包络 `analyzeMusicEnvelopesFromUrl` / 鼓轨分块 `separateDrumsBandsFromUrl` 暂未移植，iOS 上那些调用会返回 `null` 并由 JS 回退到 WebView 路径。

模组窗口在 iOS 上不显示「仅桌面端可用」的占位，而是复用模组市场的只读目录，按 Folia-Lite 的动画模组白名单和工具黑名单过滤后只展示歌词动画类模组；iOS 没有模组宿主，安装和启用仍在桌面端或 Android 端进行。

音频回环代理（`registerRemoteAudio` / `registerScopedRemoteAudio`）也没有 iOS 实现。波点的登录和搜索仍可走内置桥，但它和洛雪音源、飞牛一样，CDN 直链若没有 CORS 响应头就会被 Web 播放器拦下；需要真机确认各源的实际可播性。

## 环境

- macOS + **Xcode 26.0 或更新版本**（Capacitor 8 的要求）。只有 Windows / Linux 时无法编译 IPA，可用 mac 主机或 macOS CI。
- Node.js 24，仓库依赖已安装：`npm ci`。
- 真机安装还需要 Apple 签名。先在 Xcode 的 App target → Signing & Capabilities 选自己的 Team；Bundle ID 默认是 `top.izuna.foliamajor`，被占用或使用个人免费账号时改成自己的。
- 使用 Swift Package Manager（CLI 生成的 `ios/App/CapApp-SPM`），不需要 CocoaPods。

## 构建

```bash
# 1. 构建 Web 产物（FOLIA_BUILD_TARGET=capacitor），同步到 ios/，并修正 Windows 生成的 SPM 路径
npm run cap:sync:ios

# 2a. 用 Xcode 打开、选 Team、连接真机 Run
npm run cap:open:ios

# 2b. 或只生成未签名 IPA，再用自己的 Apple ID / 描述文件签名安装
npm run build:ios:unsigned
```

未签名产物在 `build/ios/Folia-<version>-unsigned.ipa`。该脚本要求 macOS；在 Windows 上会在开头直接退出。签名可用 Xcode 的自动签名、`codesign` + `ldid` 工具或 AltStore / Sideloadly 等侧载工具完成。

没有 Mac 时，把分支推到 GitHub 后在 Actions 里手动运行 **iOS Unsigned IPA**（`.github/workflows/ios-unsigned.yml`，`macos-26` runner），下载它的 `Folia-iOS-unsigned-*` artifact 即可拿到同一个未签名 IPA。

`build:capacitor` 会把内置在线接口的 API 基址设成 `extension`。iOS 的 `FoliaNative` 插件和 `nativeAndroidBridge` 接管这些请求；如果要把 Web 构建指向自建后端，需要另设 `VITE_*_API_BASE`，不要依赖这个构建目标。

## 已接入的部分

| 部分 | 位置 | 说明 |
| --- | --- | --- |
| iOS 壳 | `ios/App/App/AppDelegate.swift` | 启动时配置音频会话；没有 `UIBackgroundModes`，因此只保证前台播放。 |
| HTTP / Cookie 插件 | `packages/folia-ios-native/ios/Sources/FoliaIosNativePlugin/FoliaNativePlugin.swift` | `httpRequest`、`cookiesGetAll`、`cookiesGet`、`cookiesSet`、`cookiesRemove`、`cookiesRemoveBatch`；对应 Android 的 `FoliaNativePlugin.kt` 同名方法。 |
| 原生播放插件 | `packages/folia-ios-native/ios/Sources/FoliaIosNativePlugin/FoliaNativePlayerPlugin.swift` | `FoliaNativePlayer`：AVPlayer 实现 `prepare` / `play` / `pause` / `stop` / `seek` / `seekForResume` / `setVolume` / `setSpeed` / `setRepeatMode` / `getSnapshot` / `release`，事件 `ready` / `playing` / `paused` / `ended` / `position` / `seeked` / `buffering` / `error` / `idle`。EQ、频谱、人声分离、音轨预拆、音频诊断在 iOS 上返回中性值或不支持。 |
| 本地模型插件 | `packages/folia-ios-native/ios/Sources/FoliaIosNativePlugin/FoliaNativeModelsPlugin.swift`、`FoliaAutomixEngine.swift`、`FoliaAutomixAudio.swift`、`FoliaAutomixWav.swift` | `FoliaNativeModelsPlugin`（JS 名 `FoliaAutomixModels`）：`getStatus` / `download` / `remove` / `verify` / `setInferenceEnabled` / `cancelAutomix` / `analyzeBeats` / `analyzeBeatsFromUrl` / `separateStems` / `separateStemsFromUrl`。模型是 `App.app/automix-models/` 下的 bundle 文件，ONNX Runtime 直接读它，不复制。 |
| ONNX 桥 | `packages/folia-ios-native/ios/OnnxBridge/foliaAutomixBridge.cpp`、`vendor/onnxruntime.xcframework` | 从 `BeatThisRunner.kt` / `ScnetRunner.kt` 移植的 128 mel 前处理、分块 beat/downbeat、SCNet 11 秒窗口 STFT/iSTFT 和 peak picking。仓库只带官方 1.23.0 xcframework 的 `ios-arm64` slice（模拟器 slice 未入库）。 |
| JS 桥安装 | `src/services/nativeAndroidBridge.ts` | 沿用旧文件名；为 Android / iOS 安装同一个 `chrome.cookies`、`chrome.storage` 和 `fetch` shim，让 `src/nativeBridge/api/folia.js` 在 iOS 上工作。 |
| iOS 判定 | `src/platform/runtime.ts` | `isCapacitorIOS()` 只给桥用；`getRuntimeEnvironment()` 对 iOS 仍返回 `web`，UI 和其余能力继续走 Web 逻辑。原生播放不靠这个判定：`isNativePlayerAvailable()` 直接看 Capacitor 有没有注册 `FoliaNativePlayer`。 |
| 构建入口 | `package.json`、`scripts/buildIosUnsignedIpa.mjs`、`scripts/normalizeIosSpmPaths.mjs` | 同步、打开、未签名 IPA 构建；版本号从根 `package.json` 读取。 |

`Info.plist` 打开了 `NSAllowsArbitraryLoads`，因为酷狗等接口有明文 HTTP 地址（Android 侧对应 `allowMixedContent` 和网络安全配置）。这是为个人侧载准备的；上架前应限制域名或改成 HTTPS。

## 本地模型与预拆音轨

- 权重由 `scripts/fetchIosModels.mjs` 放进 `ios/App/App/automix-models`，Xcode 工程用 folder reference 原样拷进 App。校验值在 `scripts/automixModelManifest.mjs`，插件 `getStatus` 也会核对字节数。
- `beat_this`：22050Hz 单声道；`analyzeBeatsFromUrl` 在原生侧用 `AVAudioFile` / `AVAudioConverter` 解码、重采样，支持本地绝对路径、`file://` 和 `http(s)`（远端先下载到临时文件）。模型按 2048 帧一块、50 帧重叠推理，块间取平均，输出 `{ beats:[{time,downbeat,confidence}], fps:50, frames, seconds, cancelled }`，并沿用 Android 的 `beatAnalysisProgress` / `beatAnalysisChunk` 事件。
- `scnet`：44100Hz 双声道，固定 11 秒窗口（485100 样本），输出 `{ stems:{drums,bass,other,vocals:{left,right}}, samples, sampleRate, fromSample, cancelled }`，左右声道是 base64 float32 小端；`stems` 参数和 `startSeconds` / `seconds` 与 Android 一致。原生线程池只保留一个串行推理队列，避免整机内存被两份模型推理撑爆。
- 预拆：`FoliaNativePlayer.prepareSongTracks` 或切人声 / 伴奏轨时，`FoliaAutomixService` 在后台解码整曲，只跑 SCNet 的 vocals 轨，再按 Android 的「原曲 − 人声」写出 16bit PCM WAV 到 `Caches/Separation/<hash>/{vocals,instrumental}.wav`（先 `.part` 再原子改名），完成后调用 `registerSeparatedTracks`。iOS 目前用 WAV，单首约 85MB（Android 用 AAC 约 7.6MB）。
- `setInferenceEnabled(false)` 会让下一次推理直接拒绝并释放已加载的 ORT 会话；iOS 插件默认允许，JS `aiMemoryGate` 在插件存在时会同步用户的总闸设置。

## 已知限制与待真机确认

- 当前开发机是 Windows，**这里的 Swift 和 Xcode 工程没有在本机编译过**。首次在 Mac 上构建时重点验证：SPM 解析、`FoliaNativePlugin` / `FoliaNativePlayerPlugin` 是否出现在 `capacitor.config.json` 的 `packageClassList`（`cap sync ios` 会从 `@objc(...)` 类名重新扫描生成，两个 Swift 文件在同一个 SPM target 目录里）、插件方法能否被调用。
- iOS 原生播放只实现了 Android 协议的核心子集：没有后台播放 / `UIBackgroundModes`、没有锁屏和通知栏控制、没有 Android 的 `FoliaPlayback` 原生队列（队列切歌、`syncTo` 认领、通知栏切歌仍在 iOS 走 Web 流程）；`blob:` 本地歌继续走 `<audio>`。EQ、频谱、人声分离、音轨预拆、音频诊断在 iOS 上为空实现，界面上可能出现但不会生效。首次真机需验证：能否出声、暂停 / 续播、拖动、倍速、单曲循环、切歌（引擎的 `ended` → 下一首）、`AVAudioSession` 在静音开关打开时仍出声，以及换源 / 暂停 / 重新播放时事件顺序是否让 UI 状态正确。
- 在线扫码登录依赖 `URLSession` 把 `Set-Cookie` 保存到 `HTTPCookieStorage.shared`，响应完成后本插件再把相关域的 cookie 写进 `WKHTTPCookieStore`；`cookiesRemove` / `cookiesRemoveBatch` 会等到 WebView 侧的删除完成再 resolve。首次验证应覆盖网易云 / QQ / 酷狗的登录、重启后登录态恢复、退出登录清 Cookie。
- `httpRequest` 用下载任务把响应落到临时文件，超过 `maxBytes` 时在读进内存之前拒绝；它不会提前掐断已经在下载的大响应，但不会把整份大响应缓存在堆里。
- 前台原生播放（AVPlayer）不受 Web `<audio>` 的浏览器自动播放策略限制，但退到后台 / 锁屏后系统暂停仍属于预期（没有 `UIBackgroundModes`）。`blob:` 本地歌回落到 `<audio>` 时仍按 Web 规则。
- 歌词动画在 ProMotion 设备上依赖 WebKit 的帧率；`Info.plist` 已加 `CADisableMinimumFrameDurationOnPhone`，实际流畅度需要真机看。
- 本地音乐读取、文件导出在 iOS 上没有原生通道。AI 主题和云端歌词代理没有内置服务，需要按 Web 版的配置要求设置 `VITE_FOLIA_API_BASE`；未配置时界面会显示不可用。封面等走通用 `httpRequest` 的请求会自动用上这个 iOS 插件。
- 原生模型只在 arm64 真机 slice 上验证构建；模拟器 slice 没有随包带入，Mac 上的模拟器运行需要另行准备由官方 xcframework 提供的 `ios-arm64_x86_64-simulator` slice。尚未在真机上跑过推理；构建通过只证明 Swift / C++ / ORT 链接和模型资源打包正确。
- iOS 的音频下载走 `URLSession.shared`，不额外构造各平台签名 URL 所需的 Referer / 自定义头；需要这些头的在线源可能解码失败并回落到 WebView 路径。原生只提供节拍、SCNet 四轨和两轨预拆；没有 Android 的媒体缓存回环服务，因此 `analyzeDrumBandsFromUrl` 等可选快速路径在 iOS 上未实现。

## 常见问题

- **`Package.swift` 里出现 `..\..\..\node_modules`**：在 Windows 上 `cap sync ios` 会生成反斜杠路径。用 `npm run cap:sync:ios`（末尾会跑 `normalizeIosSpmPaths.mjs`）或在 macOS 上重新 `npx cap sync ios`。
- **真机签名失败**：确认 Xcode 已登录 Apple ID、Team 已选、Bundle ID 未被占用；免费账号的签名到期后需要重新签名安装。
- **Xcode 版本过低**：Capacitor 8 要求 Xcode 26.0+。升级 Xcode 后清一下 `ios/App/CapApp-SPM/.build` 或 `build/ios/DerivedData` 再试。
