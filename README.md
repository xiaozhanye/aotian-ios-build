# 傲天会议 · iOS 版（ReplayKit 广播扩展，iOS 15–27）

按**付费开发者账号**的规格写的工程：既能用免费 Apple ID 侧载在自己手机上测功能，也能在买到 99 美元账号后直接签名上 TestFlight 分发给别人。

想尽快跑起来看测试步骤，直接看 [`TESTING.md`](./TESTING.md)。

---

## 一、这是什么

- **主 App**：WKWebView 全屏加载 `huiyi.aotian.org`，桌面图标、没有地址栏，摄像头/麦克风/前后切换和网页版一致
- **屏幕共享**：WebView 里没有 `getDisplayMedia`，所以单独做了一个 **ReplayKit 广播上传扩展**（`BroadcastUpload`），这是 iOS 上共享整个屏幕唯一的官方路径，**iOS 12 起就支持**，iOS 15–27 全覆盖

| 项 | 值 |
|---|---|
| 应用名 | 傲天会议 |
| Bundle ID | `cn.gzyzwk.meeting` |
| 扩展 Bundle ID | `cn.gzyzwk.meeting.broadcast` |
| App Group | `group.cn.gzyzwk.meeting` |
| 最低系统 | iOS 15 |
| 版本 | 1.0.0 |

---

## 二、屏幕共享是怎么跑通的

```
网页点「共享屏幕」
   │  bridge 传 url + token（服务端签的 _scr 独立 identity）
   ▼
主 App（ScreenShareManager）
   ├─ 开一条独立 Room 连接（不干扰网页那条，避免同 identity 互踢）
   ├─ 准备一条广播屏幕轨 LocalVideoTrack.createBroadcastScreenCapturerTrack
   └─ BroadcastManager.requestActivation() → 弹系统「开始直播」面板
          ▼
        用户点开始直播
          ▼
扩展（BroadcastUpload / LKSampleHandler）
   └─ 把系统喂来的整屏画面经 App Group 的 socket（rtc_SSFD）转给主 App
          ▼
主 App 收到第一帧 → 发布这条轨 → 会里出现「XXX 的屏幕」
```

几个必须知道的事实：

- **扩展只转发不编码**（LiveKit 2.21 的 `LKSampleHandler` 就是这么设计的），扩展内存只有 50MB，把编码放主 App 才不会播几十秒就被系统杀掉
- **停止只能用户自己停**：点红色状态条 / 控制中心，App 无权强行终止系统级直播
- **多出来一个参会人**「XXX 的屏幕」是这个方案的固有形态，不是 bug
- 两条连接 identity 必须错开：网页 `u12ab34`，屏幕 `u12ab34_scr`（服务端 `join.php` 已经这么签了）

### 三个必须对齐的东西（错一个就黑屏）

1. 扩展 bundle id = 主 App bundle id + `.broadcast`
2. App Group = `group.` + 主 App bundle id
3. 两个 target 的 entitlements 都声明同一个 App Group

LiveKit SDK 就是按这三条规则去 `BroadcastBundleInfo` 里算路径的，不需要额外配置。

---

## 三、工程结构

```
project.yml                         XcodeGen 工程描述
.github/workflows/build-ios.yml     云端编译（未签名 IPA）+ 可选 TestFlight 上传
AotianMeeting/
├── Sources/
│   ├── AppDelegate.swift           启动、建窗口
│   ├── WebViewController.swift     全屏 WebView + 权限 + bridge 分发
│   └── ScreenShareManager.swift    屏幕共享：独立 Room + 弹系统面板 + 状态回传
└── Resources/
    ├── Info.plist                  权限说明、应用名、启动屏
    ├── AotianMeeting.entitlements  App Group
    └── Assets.xcassets/            图标 + 启动色
BroadcastUpload/
├── Sources/SampleHandler.swift     继承 LKSampleHandler，转发屏幕帧
└── Resources/
    ├── Info.plist                  NSExtensionPointIdentifier = broadcast-services-upload
    └── BroadcastUpload.entitlements App Group
```

---

## 四、网页那侧要传什么

`join.php` 里已经写好了，不用改。原生这边只认这个 bridge 协议：

```js
window.webkit.messageHandlers.screenShare.postMessage({
  action: 'start' | 'stop',
  url:    C.url,             // wss://sg.gzyzwk.cn
  token:  C.screenToken,     // 带 _scr 后缀的独立 identity
  room:   C.room,
  name:   C.name
});

// 原生回调网页
window.__iosShare('on' | 'off' | 'error', '提示文字')
```

---

## 五、编译与分发

- **免费测功能**：Actions 编译未签名 IPA → Sideloadly 免费签名 → 装自己手机（详见 `TESTING.md`）
- **给别人用**：99 美元账号 → 配 4 个 Secret → Actions 勾 `upload_testflight` → 外部测试员点链接安装（上限 1 万人，90 天一个版本）

> 免费账号签不出 App Group，所以免费测的时候「面板能弹、扩展能被拉起，但画面可能送不进会议」是预期内的；付费账号一签就正常。

---

## 六、已知限制 / 后续可做

- **屏幕声音没采**：现在只共享画面。要连 App 声音一起发，需要在 `ScreenShareManager` 里换成 `ScreenShareCaptureOptions(appAudio: true)`
- **上架 App Store 前建议换全原生**：纯套壳会被审核按 4.2 拒，届时把摄像头/麦克风也并进原生 LiveKit 媒体层
- **扩展日志**：`SampleHandler.enableLogging = true` 时，Mac 上 Console.app 过滤 `io.livekit.sdk` 能看到连 socket、收帧的全过程；正式包可以关掉
