# 傲天会议 iOS 版 · 编译测试与上线说明

这份工程按**付费开发者账号**的规格写：

- 主 App（WebView 壳）：iOS 15+
- 屏幕共享：ReplayKit 广播上传扩展 `BroadcastUpload`（iOS 12+ 都支持，覆盖 15–27）
- 两者用 App Group `group.cn.gzyzwk.meeting` 传共享参数

**阶段一（现在）**：GitHub Actions 编出未签名 IPA → Sideloadly 用免费 Apple ID 重签 → 装自己手机，验证功能。
**阶段二（买了 99 美元账号后）**：同一个工程直接签名上传 TestFlight，别人点邀请链接就能装。

---

## 阶段一：免费签名，自己手机上跑

### 1. 传代码

1. GitHub 新建**私有**仓库（比如 `aotian-ios`），不要勾 README
2. 把本目录里的全部内容拖进网页上传（`.github` 文件夹里有 `.` 开头，用网页拖拽能带上；拖不进去就用 `git`）
3. 确认仓库里有 `.github/workflows/build-ios.yml`

### 2. 编译

仓库 → **Actions** → 左边 `Build iOS App` → 右边 **Run workflow** → 绿色按钮。
首次约 8–12 分钟（要拉 LiveKit 依赖）。跑完进这次运行页面，最下面 **Artifacts** 下 `AotianMeeting-ipa`，解压得到 `AotianMeeting-unsigned.ipa`。

> 编译里加了一步“检查扩展是否嵌进包里”，如果日志里看不到 `BroadcastUpload.appex` 会直接报错停下——那样装出来一定共享不了屏，别往下走。

### 3. 装到 iPhone

Windows 上装 **Sideloadly**（sideloadly.io）：

1. iPhone 用数据线连电脑，手机上点「信任此电脑」
2. Sideloadly 里 `IPA` 选刚下载的 ipa，`Apple ID` 填你的 Apple ID，点 Start
3. 会弹两次密码（一次 Apple ID，一次 App 专用密码），输完等它签完自动装

### 4. 手机上放行

- 设置 → 通用 → **VPN与设备管理** → 开发者 App → 信任你的 Apple ID
- 设置 → 隐私与安全性 → 滑到底 → **开发者模式** → 打开 → 重启手机 → 解锁后点「打开」

### 5. 测屏幕共享

进会议 → 点共享屏幕 → 应该弹出系统的「**开始直播**」面板，里面除了“录制屏幕”还有一项 **傲天会议屏幕共享**。
选它 → 开始直播 → 顶栏变红 → 会议里其他人应该能看到你的整个屏幕。
停止：点红色状态条 → 停止直播。

---

## 免费账号的已知限制（先知道，别白折腾）

免费个人团队**没有** App Group 这项能力。Sideloadly 会帮你把 entitlements 里的 group 改写成 `group.<你的TeamID>.xxx` 强行塞进去，能不能真正生效看 iOS 版本脸色。典型表现：

| 现象 | 含义 | 处理 |
|---|---|---|
| 共享面板里根本没有「傲天会议屏幕共享」这一项 | 扩展没签进去 / bundle id 不匹配 | 确认 ipa 里 `Payload/AotianMeeting.app/PlugIns/BroadcastUpload.appex` 存在；Sideloadly 里勾上「Sideload with extensions」 |
| 能点开始直播，会议里一直是黑屏 | 扩展拿不到 App Group 里的 url/token，连不上 LiveKit | 免费签名的常见结果。功能代码没错，付费账号一签就好 |
| 会议里看不到“共享”这一路画面 | LiveKit 侧 identity 不对 | 确认网页传过来的是带 `_scr` 后缀的屏幕 token |
| 7 天后 App 打不开 | 免费签名到期 | 重新走一遍 Sideloadly |

**结论**：免费签名能验证“面板能不能弹、扩展能不能被系统拉起、App 本体正常不正常”；**能不能真的把画面送进会议，大概率要等付费账号**。这一步的意义是提前把代码层面的坑排掉。

---

## 阶段二：买了 99 美元账号之后

### 1. 准备 Secret

App Store Connect → 用户和访问 → 集成 → App Store Connect API → 生成密钥（角色选 App Manager），拿到 `.p8` 文件、Key ID、Issuer ID。
再加你的 Team ID（开发者账号页面右上角 10 位）。

仓库 → Settings → Secrets and variables → Actions → New repository secret，加这 4 个：

| Secret 名 | 内容 |
|---|---|
| `ASC_KEY_P8` | `.p8` 文件的**全文**（含 BEGIN/END 行） |
| `ASC_KEY_ID` | Key ID（10 位） |
| `ASC_ISSUER_ID` | Issuer ID（UUID 格式） |
| `APPLE_TEAM_ID` | Team ID（10 位） |

### 2. 打开 App Group 能力

developer.apple.com → Identifiers → 找到 `cn.gzyzwk.meeting` 和 `cn.gzyzwk.meeting.broadcast`，两个都勾上 **App Groups**，并都绑定 `group.cn.gzyzwk.meeting`。
（用 Xcode 的话第一次 Archive 时自动签名会帮你建，但 CI 里最好先在网页上建好。）

### 3. 上传 TestFlight

Actions → Run workflow → 勾上 `upload_testflight` → Run。
跑完去 App Store Connect → TestFlight，等构建号处理完（约 10–20 分钟），加外部测试员 → 发公开链接（上限 1 万人，90 天一个版本，到期重新上传即可）。

---

## 常见编译报错

| 报错 | 原因 | 解决 |
|---|---|---|
| `xcodegen: command not found` | brew 那步失败 | 重跑一次 workflow |
| `Unable to resolve package dependencies` | 拉 LiveKit 超时 | 重跑 |
| `No such module 'LiveKitClient'` | SPM 没解析完就编译 | 确认“解析依赖”那步成功 |
| `Provisioning profile doesn't include the App Groups entitlement` | 付费阶段权限没开 | 回阶段二第 2 步 |
| `Invalid Bundle - extension bundle id must be prefixed with app bundle id` | bundle id 写错 | 扩展必须是 `cn.gzyzwk.meeting.` 开头 |
