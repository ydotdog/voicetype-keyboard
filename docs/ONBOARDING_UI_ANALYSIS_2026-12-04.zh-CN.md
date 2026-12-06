## 核心结论

1. **新用户引导（任务一）**：现有 [KeyboardSetupScreen](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1392-L1462) 不是引导流程，而是一张脱离状态、图文自相矛盾的静态说明书。**最佳方案是一套 4 步（余额为 0 时动态插入第 4 步购额）的状态驱动分步向导：`登录 + 价值认知 → 麦克风授权（App 内一步）→ 启用键盘与 Full Access（仅跳出 Settings 一次）→ [条件] 信用额度 → 应用内“试一试”练习场`**。关键设计取舍是：不强行伪造“免权限主 App 录音”，而是用极低摩擦顺序把前置门槛压缩到 60–90 秒内，并在应用内练习场中用真实键盘闭环验证 `Allow Full Access` 与人生第一句听写。
2. **整体 UI 优化（任务二）**：除了已知的 3 处问题外，代码中存在 4 个跨屏系统性隐患——**三套冲突的强调色**（`AppTheme.accentDeep`、`AppTheme.coral` 错误色被滥用为表单 tint、`AccentColor` 资源里竟是青蓝色）、**全 App 大面积硬编码字号导致 Dynamic Type 失效**、**深色模式下账户头像和部分状态对比度崩坏**，以及**键盘本体缺少“取消录音”、未就绪态与就绪态几乎长得一样、切输入框静默丢反馈**。

---

# 任务一：新用户 Setup 引导设计与实现方案

## 1. 现有引导的具体问题诊断

| 问题类别 | 代码位置 | 具体缺陷与影响 |
| --- | --- | --- |
| **根本没有自动触发的新手引导** | [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L13-L59) | `isKeyboardSetupPresented` 默认为 `false`（L13）；登录成功后 `onChange(of: account.sessionID)` 甚至强制置 `isKeyboardSetupPresented = false`（L55），直接把新用户丢进 `Home`。唯一入口藏在未登录页最底部的次级文字链（L316）或已授权麦克风后的 Home 按钮（L518）里。 |
| **文案路径、示意图、按钮跳转三者互相打架** | [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1403-L1429) | 步骤 01–02 写的是老旧的 5 级路径 `Settings → General → Keyboard → Keyboards → Add New Keyboard`（L1410–1412）；但上方示意图 `KeyboardToggleIllustration` 画的是两个 Toggle 开关（L1464–1500，对应的是 `Settings → Apps → VoiceType → Keyboards` 界面）；底部 `Open Settings` 按钮调 `UIApplication.openSettingsURLString`（L1422）跳去的也是本 App 专属页。用户点完按钮看到的页面和步骤 01 文字完全对不上。 |
| **零状态检测、零自动推进、已登录文案错乱** | [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1392-L1419) | `KeyboardSetupScreen` 只接收 `close: () -> Void`，不感知登录、麦克风、键盘或余额状态。哪怕用户已登录且已开麦，步骤 04 依然写着 `"Return to VoiceType, sign in, and on Home tap Allow microphone"`（L1416）。 |
| **缺少体验闭环，把用户直接赶出 App** | [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1418) | 步骤 05 写 `"Dictate in another app"`，既无应用内演练文本框，也无法验证用户是否真完成了 Full Access 和首次听写（[INTERACTION_RESEARCH_2026-09-14.zh-CN.md](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/INTERACTION_RESEARCH_2026-09-14.zh-CN.md#L24) 已指出此差距）。 |
| **Credit 环节黑盒，首句易直接撞 402** | [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1416), [KeyboardLocalDictation.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardLocalDictation.swift#L487) | 仅在步骤 04 末尾顺带一句 `"You need credit to transcribe a clip."`。后端实际支持新用户欢迎额度（[LAUNCH_READINESS.md](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/LAUNCH_READINESS.md#L117-L123)），UI 却没告诉新用户“你已有免费体验额度”；而一旦某账号余额为 0（如删号重建），用户配完键盘第一句话就会直接撞 402 `"Out of credit"`。 |
| **深链回跳污染 Tab 状态** | [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L169-L177) | 收到 `voicetype://keyboard-setup` 时先切到 `selectedTab = .settings` 再打开引导，关闭后莫名停在 Settings 而非 Home。 |
| **键盘侧引导断层** | [KeyboardViewController.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L865-L887), [L1091-L1092](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L1091-L1092), [L1219-L1238](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L1219-L1238) | 未开 Full Access 时点击 `Enable Access` 仅弹出 6 层老路径文字；已开 Full Access 但未登录/未开麦时，跳转按钮是一个空心 `mic` 图标，肉眼与就绪态实心 `mic.fill` 几乎无法区分。 |

---

## 2. 同类产品 Onboarding 最佳实践拆解

| 参考产品 | 值得采用的做法 | 不适用于 VoiceType 的做法（需主动避坑） |
| --- | --- | --- |
| **Wispr Flow** | ① 最后一步在 App 内提供真实输入框，要求用户切地球键说出一句并看到文字插入作为成功标准；② 用精确短动画预告 `Settings → App → Keyboards` 路径及系统 Full Access 警告弹窗。 | ① 订阅制试用付费墙（VoiceType 主打 `"No subscription. Buy credit only when you want it."`）；② 繁琐的 iOS Shortcuts / App 切回引导（VoiceType 基于 iOS 26 键盘内 `WKWebView` 直接录音，无需切 App，这反而是核心卖点）。 |
| **Grammarly Keyboard** | ① 极强的 **Full Access 隐私脱敏前置卡片**：在跳转设置前明确预告 Apple 的吓人安全警告，并说明为何必须开启；② 利用 `UIApplication.openSettingsURLString` 直达自家 App 设置页，将原本 5 步缩短为 2 步。 | 多步个性化写作风格问卷（学生/职场/语气偏好）——会稀释 VoiceType 的轻量工具气质并抬高流失。 |
| **Gboard / SwiftKey** | ① 分步单任务向导 + 返回 App 自动检测键盘启用并打勾推进；② 引导末屏直接内置试用文本框，地球键图标高亮指向屏幕左下角。 | 庞大的多主题、多语言字母布局和表情配置向导（VoiceType 刻意保持纯语音极简键盘）。 |
| **Superwhisper** | 首次听写完成后顺手给一个极轻的语言/模式入口，不挡在首次成功之前。 | 主 App 内独立录音体验流（VoiceType 已明确移除主 App 独立录音，见 [SESSION_LIFECYCLE.md](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/SESSION_LIFECYCLE.md#L3-L6)）。 |

---

## 3. 推荐的完整引导流程

### 核心取舍：“先体验价值”还是“先要权限”？

**结论：先用 3 秒动态预览传达价值（零成本），再按“摩擦由低到高”完成必要授权，绝不伪造主 App 独立录音。**

- **为什么不做“免登录/免权限先体验”**：在 iOS 架构下，VoiceType 的真正价值是**在键盘里免切 App 直接说话出字**，它硬依赖四个前提：JWT 会话（[BackendClient.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Services/BackendClient.swift#L269)）、主 App 麦克风授权（[KeyboardVoiceCapture.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardVoiceCapture.swift#L223-L225) 无法在键盘内弹窗）、系统添加键盘、开启 `Allow Full Access`。在主 App 里做一个假本地 demo 既偏离真实产品路径，也违背“移除独立录音”的产品决策。
- **顺序为什么这么排（阶梯式承诺 / Foot-in-the-door）**：
  1. **Sign In（第 0 屏）**：单次 Face ID 摩擦极低，且登录后立即拿到 `userID`、后端 welcome credit（如有）并写入 App Group Keychain（[AccountStore.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Services/AccountStore.swift#L75-L82)）。
  2. **Microphone（第 1 步）**：**App 内一步系统弹窗**，1 秒完成、不跳出 App，先建立用户的完成感，且必须早于键盘首次录音。
  3. **Enable Keyboard & Full Access（第 2 步）**：**全流程唯一一次跳出到 iOS Settings**，用 `UIApplication.openSettingsURLString` 直达 VoiceType 专属页，一步完成“开键盘 + 开 Full Access”。
  4. **Credit（第 3 步，条件出现）**：如果后端已发 welcome credit（`balanceUSDMicros > 0`），**本步完全隐形跳过**，用户零付费阻力直达体验！只有余额 `<= 0` 时才展示，避免下一步练习场直接撞 402。
  5. **Try It Live 练习场（第 4 步）**：把“教用户用地球键”、“真正校验 Full Access”、“完成第一句听写建立 Aha Moment”三件事合二为一。

### 逐屏设计规范（英文 UI 文案）

> 所有步骤页顶部展示克制的胶囊进度条（如 `Step 1 of 3`，若触发 Credit 步动态为 `of 4`）；所有动效在 `accessibilityReduceMotion == true` 时降级为静态图示或淡入淡出。

#### 第 0 屏：Welcome & Sign In（改造现有 `SignInScreen`）
- **目的**：3 秒说清“不用切 App，直接在任意输入框说话成字 + 按量付费永不过期”，完成 Apple 登录。
- **英文 UI 文案**：
  - Kicker: `VOICE KEYBOARD · PAY AS YOU GO`
  - Headline: `Voice,` / *`set in type.`*（保留现有极具辨识度的衬线体排版）
  - Subtitle: `Speak right inside Messages, Mail, or Notes—no app switching. Pay only for what you dictate; credit never expires.`
  - Micro-demo caption（动态卡片内）: `Tap mic → "Running five minutes late." → Done`
  - Footnote: `No subscription. Free starter credit included for new accounts.`（注：仅在确认后端持续发放 welcome credit 时展示后半句，否则保留 `No subscription. Buy credit only when you want it.`）
- **视觉/动效**：保留品牌衬线排版，中间插入一张紧凑的迷你动效预览卡（模拟聊天气泡上方浮现 VoiceType 键盘波形 → 文字逐字流式出现，循环 4 秒，遵守 Reduce Motion）。去掉底部容易让人误解的 `"How to set up and use the keyboard"` 长说明书入口（避免未登录先去折腾系统设置）。
- **主/次按钮**：主按钮 `Sign in with Apple`；无跳过（后端转写强依赖账户体系）。

#### 第 1 屏：Allow Microphone（`OnboardingMicrophoneStepView`）
- **目的**：在 App 内零跳转完成麦克风授权，建立隐私信任。
- **英文 UI 文案**：
  - Kicker: `STEP 1 OF 3 · MICROPHONE`
  - Title: `Allow microphone access`
  - Body: `VoiceType only listens while you tap or hold the keyboard mic. Nothing is ever recorded in the background.`
  - 若有欢迎额度，顶部展示一枚琥珀色轻徽章：`Starter credit ready · {balanceText}`
  - **被拒绝态（`.denied`）**：Title 改为 `Microphone is turned off`，Body 改为 `Turn on Microphone for VoiceType in Settings so the keyboard can hear you.`
- **视觉/动效**：居中大号液态玻璃圆形麦克风徽章，配柔和呼吸声波圈；授权成功瞬间播放绿色对勾 + `.success` 触感反馈，停留 350ms 后自动滑入下一步。
- **主/次按钮**：
  - 未决定态：主按钮 `Allow Microphone`（拉起系统弹窗）；次按钮 `Not now`（允许跳过，但不推荐，跳过后 Home 卡片仍提示开启）。
  - 被拒绝态：主按钮 `Open Settings`（跳 `UIApplication.openSettingsURLString`）；次按钮 `Skip for now`。

#### 第 2 屏：Enable Keyboard & Full Access（`OnboardingKeyboardStepView`）
- **目的**：一次跳去 iOS Settings，同时打开 VoiceType 键盘和 `Allow Full Access`，并提前消除用户对 Apple 系统安全弹窗的恐惧。
- **英文 UI 文案**：
  - Kicker: `STEP 2 OF 3 · KEYBOARD`
  - Title: `Turn on VoiceType in Settings`
  - 精简 3 步图文卡（与 `UIApplication.openSettingsURLString` 打开的实际界面 100% 一致）：
    1. `Tap Keyboards`
    2. `Turn on VoiceType`
    3. `Turn on Allow Full Access`
  - **隐私预告卡片（琥珀底色轻提醒）**：
    - Title: `Why Full Access?`
    - Body: `iOS shows a standard warning for all third-party keyboards. VoiceType has no letter keys and never reads what you type—Full Access is only used to access the mic and send your voice clip for transcription.`
- **视觉/动效**：高保真模仿 iOS 26 设置行动画——先点亮 `Keyboards >` 一行，再过渡到两个 Toggle 依次滑开（`VoiceType` → `Allow Full Access`），让用户进 Settings 后凭肌肉记忆 3 秒完成。
- **主/次按钮**：
  - 主按钮：`Open Settings`（打开 `UIApplication.openSettingsURLString`）。
  - 次按钮：初始显示 `Do this later`（跳过进 Home）；**当用户点过一次 `Open Settings` 回到 App、但系统未自动检测到键盘添加时**，自动显现辅助按钮 `I've turned it on — continue`（兜底防卡死）。
- **自动前进**：切回前台检测到键盘已添加 → 立即打勾并自动进入下一步（不卡死在 Full Access，交给练习场即时验证）。

#### 第 3 屏（条件步）：Add Credit（`OnboardingCreditStepView`，仅当 `hasLoadedBalance && balanceUSDMicros <= 0` 时出现）
- **目的**：当用户没有欢迎额度（例如删号重登）时，在试说之前温和补足最小额度，避免练习场直接报错。
- **英文 UI 文案**：
  - Kicker: `STEP 3 OF 4 · CREDIT`
  - Title: `Add a little credit to try it`
  - Body: `Each short dictation costs a tiny fraction of a cent, and your credit never expires.`
  - 默认预选 `$0.99` 体验档（强调低门槛：`Starter · ~2–3 hours of dictation`），提供其他两档切换。
- **主/次按钮**：主按钮 `Buy Starter Pack · {displayPrice}`；次按钮 `Skip for now`（可跳过，练习场或 Home 会提示余额不足）。
- **自动前进**：StoreKit 购买核验成功且 `account.balanceUSDMicros > 0` → 自动推进至练习场。

#### 第 4 屏：Try It Live（`OnboardingPlaygroundStepView`）
- **目的**：在 App 内完成第一次地球键切换、实时校验 Full Access、并完成人生第一句听写。
- **英文 UI 文案（按实时子状态切换）**：
  - Kicker: `FINAL STEP · TRY IT NOW`
  - **子态 A（尚未切到 VoiceType 键盘）**：
    - Title: `Switch to VoiceType below`
    - Hint Card: `Tap the globe icon 🌐 at the bottom left of your keyboard.`（5 秒后追加小字：`Have multiple keyboards? Press and hold 🌐.`）
  - **子态 B（切了键盘但未检测到 Full Access）**：
    - Title: `One more switch in Settings`
    - Hint Card: `If the keyboard says “Enable Access”, turn on Allow Full Access under Keyboards.` + 按钮 `Open Settings`
  - **子态 C（VoiceType 键盘已就绪且 Full Access 已确认）**：
    - Title: `Say something aloud`
    - Sample Prompt Chip（可点击换一句，消除面对空白框的心理摩擦）: `Try saying: “Hey, I’m running five minutes late.”`
    - Sub-hint: `Tap the mic to start and stop, or hold while you speak.`
  - **子态 D（首次听写成功！）**：
    - 键盘收起，展示用户刚才说出的文字卡片 + 绿色成功徽章。
    - Title: `You're all set.`
    - Body: `Use the globe key 🌐 to dictate in Messages, Mail, Notes, or any app.`
    - 轻量单行入口（非阻断）：`Dictate in another language? Choose languages →`（弹出语言选择 Sheet，自动检测/简体中文/繁體中文/English 等）
    - 主按钮：`Start using VoiceType`
- **主/次按钮**：未成功前右上角提供 `Skip`（不困住用户）；成功后主按钮 `Start using VoiceType` 标记引导完成并进入 Home。

---

## 4. 每一步的自动检测机制与 iOS 系统限制边界

| 检查项 | 检测位置 | 具体实现方式（结合本仓库） | 自动前进触发时机 | 系统边界 / 审核风险说明 |
| --- | --- | --- | --- | --- |
| **1. 登录状态** | 主 App | `account.isSignedIn`（[AccountStore.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Services/AccountStore.swift#L28)）+ `KeyboardCredentialStore.load() != nil`（[KeyboardCredentialStore.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboardShared/KeyboardCredentialStore.swift#L28)） | Sign in 成功且 `apply(auth:)` 同步完 App Group Keychain 后自动推进 | 官方公开 API，无风险。 |
| **2. 麦克风权限** | 主 App & 键盘 | `AVAudioApplication.shared.recordPermission == .granted`（仓库已有 [MicrophoneAccess.current](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Services/RecordingController.swift#L12-L18)） | `requestMicrophoneAccess()` 返回 `.granted`，或 `scenePhase == .active` 刷新为 `.granted` | 官方公开 API，无风险。注意必须在主 App 申请，键盘扩展的 `WKWebView` 无法弹系统权限框（[KeyboardVoiceCapture.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardVoiceCapture.swift#L223-L225)）。 |
| **3. 键盘是否已添加** | 主 App（主）+ 键盘回写（辅） | 主 App 读取 `UserDefaults.standard.object(forKey: "AppleKeyboards") as? [String]`，判断是否包含 `"com.kyleqi.voicetype.keyboard"`（[project.yml](file:///Users/kyleqi/Downloads/voicetype-keyboard/project.yml#L108)）；同时键盘只要曾加载过即写 App Group 标记 | `scenePhase == .active` 检查命中后自动前进 | **不确定性需明说**：`AppleKeyboards` 是业界广泛使用多年的事实方案，但在 Apple 官方文档中并无长期契约保证，未来 iOS 版本可能变更或受限。因此它只能做**自动前进加速器**，UI 必须保留 `"I've turned it on — continue"` 手动兜底；且绝不可将该数组上报服务端。 |
| **4. Allow Full Access** | **只能由键盘扩展回写** | 主 App **没有任何公开 API** 可直接查询自身键盘扩展是否开了 Full Access（误区：在主 App 测 App Group 读写永远成功，毫无意义）。必须由 `KeyboardViewController` 在 `viewDidAppear` / `refreshKeyboardState()` 检查 `self.hasFullAccess == true` 时，向 App Group `UserDefaults(suiteName: AppConstants.appGroup)` 写入 `keyboardFullAccessGrantedAt` 时间戳，并发送 Darwin 通知（`CFNotificationCenterPostNotification`）。 | 用户在练习场切到 VoiceType 键盘瞬间，主 App 收到 Darwin 通知立刻更新为就绪态。 | 局限：用户刚在 Settings 拨开开关切回主 App、但**尚未唤起过键盘**前，主 App 无法提前知道 Full Access 是否已开。这也是为什么推荐在练习场中闭环校验，而非在 Step 2 强等。 |
| **5. 是否有 Credit** | 主 App | `account.hasLoadedBalance && account.balanceUSDMicros > 0`（需在 [AccountStore.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Services/AccountStore.swift#L55-L61) 新增 `hasLoadedBalance` 标志，防止初始值 `0` 误判） | 登录后拉取余额 `> 0` 自动跳过；或在 Credit 步购买完成、`scheduleBalanceRefresh()` 刷新 `> 0` 后自动前进 | 官方 StoreKit 2 + 自建后端，无风险。 |
| **6. 首次听写成功** | 键盘回写 + 主 App 双重核验 | `KeyboardLocalDictation` 在 [publish](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardLocalDictation.swift#L99-L102) 写入 `SharedTranscriptStore.latest` 时，同时写 `lastDictationSucceededAt` 到 App Group 并发 Darwin 通知；主 App 练习场同时检查 `practiceText` 非空且 `SharedTranscriptStore.latest.createdAt >= enteredPlaygroundAt`（防止用户用系统键盘打字误触发）。 | 监听到首句成功插入后延迟 ~500ms 展示庆祝态。 | 即使跳过练习场，在外部 App 首次听写成功后，`SharedTranscriptStore.history` 非空也会在下次进入主 App 时自动标记激活完成。 |

### 深链与 App Store 审核红线汇总

- **安全可用**：
  - `UIApplication.openSettingsURLString`（仓库已在 [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L613) 等 3 处使用）：官方公开 API，直达 **Settings → Apps → VoiceType**，里面直接有 `Keyboards` 和 `Microphone` 入口。
  - 自有 URL Scheme `voicetype://`（[Info.plist](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Info.plist#L21-L31)）：在键盘扩展中通过已验证的用户点击 SwiftUI `Link`（[KeyboardViewController.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L487-L510)）跳回主 App。建议扩展路由：`voicetype://keyboard`（缺啥补啥）、`voicetype://keyboard-setup`（打开引导/诊断清单）、`voicetype://credit`（402 余额不足时直达充值页）。
- **不可用 / 审核高危（绝不使用）**：
  - `App-Prefs:root=General&path=Keyboard/KEYBOARDS` 等 `prefs:`/`App-Prefs:` 私有深链：属于未公开 URL Scheme，极易触发 App Store Review Guideline **2.5.1** 拒审，且跨 iOS 版本可能静默失效。
  - 在无 `Allow Full Access` 时试图从键盘扩展打开 URL：无 Open Access 权限的扩展受系统沙盒限制，不应依赖跳转按钮，直接提供清晰两步文字说明即可。
  - 在键盘扩展内通过 responder chain 强行调用 `UIApplication.open`：既违反 `APPLICATION_EXTENSION_API_ONLY=true`（[project.yml](file:///Users/kyleqi/Downloads/voicetype-keyboard/project.yml#L113)），也存在 Guideline 4.4.1 风险（[UI_REVIEW_21.md](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/UI_REVIEW_21.md#L55-L57)）。

---

## 5. 应用内“试一试”练习场的可行性与实现细节

**结论：完全可行，且与 VoiceType 现有架构高度契合，但有一个必须真机验证的技术前提。**

1. **为什么可行**：
   - 在主 App 放一个真实可编辑文本框（封装 `UITextView` 的 `UIViewRepresentable`），iOS 会像在其他任何 App 中一样以独立进程加载 `VoiceTypeKeyboard.appex`。
   - VoiceType 主 App 已在 2026-12-04 彻底移除后台音频与 `AVAudioSession` 录音（[SESSION_LIFECYCLE.md](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/SESSION_LIFECYCLE.md#L3-L6)），因此主 App 前台与键盘扩展内的 `KeyboardWebVoiceCapture` **不会争夺麦克风会话**。
2. **必须真机验证的不确定点**：
   - `KeyboardWebVoiceCapture` 依赖未文档化的 `WKWebView` + `getUserMedia` 键盘内采集行为（[ARCHITECTURE.md](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/ARCHITECTURE.md#L96)）。需要在一台真实 iOS 26 设备上验证：**当宿主 App 就是 Containing App（VoiceType 自己）且处于前台时**，扩展内的 `WKWebView` 能否顺畅拉起 `getUserMedia` 并正常将文字写入当前 `UITextView`。如果实机出现异常，应保留降级提示（`"Prefer testing in Notes? Open any text field and switch with 🌐."`）。
3. **关键实现细节**：
   - **自动聚焦**：`onAppear` 延迟 250ms 后 `becomeFirstResponder()`，避免用户还要先点一下文本框。
   - **区分“切了键盘但没开 Full Access”**：监听 `UITextInputMode.currentInputModeDidChangeNotification`。每次切换输入法时启动一个 0.6s 计时器：若收到来自 App Group 的 `fullAccessHeartbeat`（键盘 `viewDidAppear` 发出），立即进入“就绪态（子态 C）”；若未收到且当前 `textInputMode` 已不再是原系统默认语言（或用户在练习场停留超 6 秒未收到心跳），展示温和的“是否看到了 Enable Access？”排查提示条与 `Open Settings` 按钮。
   - **小屏/横屏/iPhone Duo 布局安全**：弹起系统键盘（~260–300pt）或 VoiceType 键盘（160–196pt）后，可用垂直高度可能只剩 200–250pt。练习场必须用紧凑布局（顶部引导卡 + 96pt 高的圆角输入框，外层包 `ScrollView`），严禁把大号 34pt `ScreenTitle` 塞在上方把输入框挤出可视区。
   - **防误判完成**：仅当 `text` 非空 **且** `SharedTranscriptStore.latest.createdAt >= enteredAt` 时判定为成功，避免用户随手用系统键盘敲字误触庆祝态。

---

## 6. 中断、拒绝权限、老用户升级与重入处理

| 场景 | 处理策略 |
| --- | --- |
| **中途切出 / 杀进程重开** | 不靠易失的 `@State` 记步数。由 `OnboardingCoordinator` 在启动和 `scenePhase == .active` 时，**根据真实系统状态实时计算下一个未完成步骤**，并结合轻量持久化的 `skippedSteps` / `completedUserIDs`，做到“回来直接续上，绝不重头再来”。 |
| **拒绝麦克风权限** | 第 1 步原地变为 `.denied` 态（解释原因 + `Open Settings` + `Skip for now`）。若跳过进入主界面，Home 状态卡保持显示 `Microphone is off` + `Open Settings`，体验前后一致。 |
| **拒绝/漏开 Full Access** | 练习场允许点击右上角 `Skip` 进入 Home；同时在 Home 顶部增加可展开/继续的 `Finish setup` 卡片，随时一键重新验证。 |
| **老用户升级覆盖安装** | 首次加载新引导逻辑时执行一次性迁移：满足 **（已登录且麦克风已授权）** 或 **（`!SharedTranscriptStore.history.isEmpty`）** 任一条件，直接标记为已完成引导，**绝不强行全屏打断老用户**。对“曾登录但一直未开麦且 0 转写”的半激活账号，也不全屏拦截，仅在 Home 顶部展示非阻塞的 `Finish keyboard setup` 卡片。 |
| **从 Settings / Home 重入** | 打开的是 **诊断清单模式（`SetupChecklistView`）** 而非线性强制向导：列出 Account / Microphone / Keyboard Added / Full Access / Credit 五项实时状态，点击任意项直达对应单步，底部常驻 `Test keyboard here` 直进练习场，左上/右上始终有 `Done` 随时退出。 |
| **从键盘 `Link` 跳回主 App** | `voicetype://keyboard` 不再无脑只去 Home，而是精准路由：未登录→`SignInScreen`；未开麦→聚焦麦克风授权；未购额（新增 `voicetype://credit`）→直达 Credit Tab；已就绪→Home。 |
| **登出 / 切换账号 / 删除账号** | 将硬件状态（麦克风、键盘添加、Full Access 心跳）与账号级完成态（`onboardingCompleted.<userID>`）解耦。换号登录若设备权限全绿，自动跳过权限步，仅检查余额或直接进 Home。 |

---

## 7. 落到本仓库的工程实现方案

### 新增文件与核心类型

1. **[新增] `Shared/KeyboardPresenceStore.swift`**（放入 `Shared/` 目录，按 [project.yml](file:///Users/kyleqi/Downloads/voicetype-keyboard/project.yml#L31) 自动编入全部 4 个 Target）：
   - `KeyboardPresenceSnapshot`：`lastLoadedAt: Date?`, `lastFullAccessAt: Date?`, `lastDictationAt: Date?`（存于 `UserDefaults(suiteName: AppConstants.appGroup)`）。
   - `DarwinNotifier`：轻量封装 `CFNotificationCenterGetDarwinNotifyCenter()`，定义 `com.kyleqi.voicetype.keyboardPresenceChanged` 通知名，供键盘扩展秒级通知主 App 刷新状态（不带 payload，主 App 收到后读 App Group）。
2. **[新增] `VoiceType/Services/OnboardingState.swift`**：
   - `enum OnboardingStep: Int, CaseIterable, Equatable { case microphone, enableKeyboard, credit, tryIt, complete }`
   - `enum OnboardingPresentationMode { case firstRun, reviewChecklist }`
   - `struct OnboardingSnapshot: Equatable`（纯值类型输入：`isSignedIn`, `userID`, `microphone`, `isKeyboardAdded`, `lastFullAccessAt`, `hasLoadedBalance`, `balanceUSDMicros`, `hasCompletedDictation`, `skippedSteps`）
   - `struct OnboardingStateMachine`（纯函数：`static func nextStep(from: OnboardingSnapshot) -> OnboardingStep`、`static func shouldMigrateExistingUser(...) -> Bool`，极易做单元测试）
   - `@MainActor final class OnboardingCoordinator: ObservableObject`（驱动 `refresh()`、`markSkipped(_:)`、`complete()`、监听 `DarwinNotifier` 与 `AppleKeyboards` 检查）。
3. **[新增] `VoiceType/Views/OnboardingFlowView.swift`**：
   - 包含 `OnboardingFlowView`（进度头 + 步骤路由）、`OnboardingMicrophoneStepView`、`OnboardingKeyboardStepView`、`OnboardingCreditStepView`、`OnboardingPlaygroundStepView`（含 `PracticeTextView: UIViewRepresentable`）以及重入用的 `SetupChecklistView`。
4. **[新增] `VoiceType/Services/OnboardingTelemetry.swift`**（见第 8 节）。
5. **[新增] `VoiceTypeTests/OnboardingStateTests.swift`**：使用 Swift Testing（与现有 [ExternalLinkTests.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeTests/ExternalLinkTests.swift) 一致）。

### 改动现有代码清单

- [AccountStore.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Services/AccountStore.swift#L24-L62)：新增 `@Published private(set) var hasLoadedBalance = false`（`apply(auth:)` / `apply(balance:)` 置 `true`，`signOut()` 置 `false`），消除登录瞬间余额默认 `0` 的误判。
- [VoiceTypeApp.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/VoiceTypeApp.swift#L20-L44)：`AppState` 扩展路由支持 `voicetype://credit` 与 `voicetype://keyboard-setup`（不再副作用切到 Settings Tab）。
- [DashboardView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift)：
  - `DashboardView` 接入 `OnboardingCoordinator`，登录后按 `shouldPresentFirstRun` 呈现 `OnboardingFlowView`，`scenePhase == .active` 时调用 `onboarding.refresh()`；
  - 增强 `SignInScreen` 价值演示，移除登录前直跳 5 步静态说明书；
  - `HomeContent` 接入综合就绪状态（麦克风 + 键盘添加 + 余额），替代单一麦克风判断；
  - `SettingsScreen` 入口改为弹出 `SetupChecklistView`，移除旧 `KeyboardSetupScreen`、`SetupStep`、`KeyboardToggleIllustration`、`TogglePill`（L1392–1540）。
- [KeyboardViewController.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift)：
  - `viewDidAppear` / `refreshKeyboardState()` 在 `hasFullAccess == true` 时调用 `KeyboardPresenceStore.recordFullAccess()` 并发 Darwin 通知；
  - `finishLocalClip` 在 `.transcript` 成功时调用 `KeyboardPresenceStore.recordDictation()` 并发 Darwin 通知。
- `project.yml`：保持自动目录包含，新增文件后执行 `xcodegen generate` 同步 Xcode 工程。

### 测试计划与分步提交拆分

| 提交步骤 | 内容范围 | 测试覆盖 | 预估工作量 | 风险与关注点 |
| --- | --- | --- | --- | --- |
| **Step 1：共享状态与心跳基础设施** | `KeyboardPresenceStore` + `DarwinNotifier` + `AccountStore.hasLoadedBalance` + 键盘心跳回写 | `VoiceTypeTests` 测 `hasLoadedBalance`；`VoiceTypeKeyboardTests` 测有/无 Full Access 时的心跳写入 | 0.5 天 | 低风险；注意扩展无 Full Access 时 `UserDefaults(suiteName:)` 返回 nil 或不可写，需静默安全处理。 |
| **Step 2：引导状态机与升级迁移** | `OnboardingState.swift`（纯状态机 + Coordinator + `AppleKeyboards` 检测） | `OnboardingStateTests` 覆盖 12+ 用例（首登、欢迎额度跳过、0 余额插步、拒绝降级、中断恢复、老用户迁移、多账号切换） | 0.5–1 天 | 低风险；确保测试用依赖注入隔离 `UserDefaults`。 |
| **Step 3：核心分步 UI 与诊断清单** | `OnboardingFlowView`（Mic / Keyboard / Credit / Checklist）+ 替换 `KeyboardSetupScreen` + `Home` 状态卡联动 | `HomeSnapshotTests` 新增各步快照（320pt、390pt、Dark、Accessibility3、Duo 宽屏） | 1.5–2 天 | 中低风险；注意 Dynamic Type 大字号和 320pt 窄屏不截断。 |
| **Step 4：应用内“试一试”练习场** | `OnboardingPlaygroundStepView` + `PracticeTextView` + 输入法切换/Full Access/首句闭环 | 单元测试成功判定逻辑 + **真机验收**（iOS 26 主 App 前台调自家键盘 `WKWebView` 录音 + 文本插入） | 1.5–2 天 | **中高风险**：核心验证点是主 App 内 `WKWebView` `getUserMedia` 真机表现及小屏键盘弹起时的可视高度。 |
| **Step 5：零 SDK 埋点 + 深链完善** | `OnboardingTelemetry` + `POST /v1/events` + `voicetype://credit` 路由 | `ExternalLinkTests` 扩展新路由测试 + 埋点队列离线上报/去重单测 | 0.5–1 天 | 低风险；需同步核对 `PrivacyInfo.xcprivacy` 与 App Store Connect 隐私披露。 |

---

## 8. 引导效果衡量与零第三方 SDK 埋点方案

### 关键漏斗与北极星指标

1. **北极星激活指标**：
   - **D0 激活率**：当日完成 Sign in 的新用户中，24 小时内完成 `≥ 1` 次成功听写的比例。
   - **TTFV（Time to First Value）**：首次启动到第一句听写成功插入的中位时长（目标 `< 90s`）。
   - **首次听写成功率**：首次触发录音到成功出字的比例，按失败原因拆解（`no_speech` / `402_insufficient_credit` / `capture_unavailable` / `network` / `cancelled`）。
2. **分步漏斗事件**（枚举固定，避免脏数据）：
   - `onboarding_started` (`entry: first_run | checklist | keyboard_link`)
   - `auth_completed` (`has_welcome_credit: bool`)
   - `step_viewed` / `step_completed` / `step_skipped` (`step: mic | keyboard | credit | playground`)
   - `mic_result` (`status: granted | denied`)
   - `settings_opened` (`from_step: mic | keyboard | playground`)
   - `keyboard_added_detected` (`via: apple_keyboards | manual_continue`)
   - `playground_keyboard_switched` / `playground_full_access_confirmed`
   - `first_dictation_outcome` (`status: success | failed`, `reason`, `in_playground: bool`, `elapsed_sec_from_auth`)

### 不引入第三方 SDK 的实现方案

VoiceType 已有自建后端 + PostgreSQL（[ARCHITECTURE.md](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/ARCHITECTURE.md#L75)），且在 [PrivacyInfo.xcprivacy](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/PrivacyInfo.xcprivacy#L5-L6) 中声明了 `NSPrivacyTracking = false`。最干净的做法是 **150 行左右的自研事件队列 + 后端 1 张表**：

- **客户端（`OnboardingTelemetry`）**：
  - 本地持久化最多 50 条事件（UUID `event_id` 幂等、事件名、有限枚举属性、时间戳、`app_version`、`ios_version`），**严禁包含音频、转写文本、邮箱、键盘列表内容或任何广告 ID**。
  - **未登录前事件不走匿名接口**（免除防刷与风控成本）：先暂存在本地队列，登录拿到 JWT 后随首次批请求一并冲刷到 `POST /v1/events`；而“下载 → 登录”的顶部转化直接看 App Store Connect App Analytics 下载量对比后端日增 `users` 即可。
  - 键盘扩展内发生的里程碑事件（如首次录音失败原因、首次 Full Access 确认）写入 App Group 轻量队列，由主 App 回前台时顺便批量上传，不在扩展进程增加网络负担。
  - 网络失败静默保留，超 7 天或超上限自动淘汰，永不阻塞主流程。
- **后端（复用现有 Postgres）**：
  - 新增单表 `product_events(event_id uuid primary key, user_id uuid not null, event_name text not null, properties jsonb not null, client_at timestamptz not null, created_at timestamptz default now())`，加 `(event_name, created_at)` 索引即可直接 SQL 跑每日漏斗和 TTFV 分位数。
- **隐私合规提示**：在 App Store Connect 隐私标签中补充声明 `Product Interaction`（关联用户、用途选 Analytics、不用于 Tracking），依然**不需要** ATT 弹窗，与现有 `NSPrivacyTracking = false` 完全兼容。

---

# 任务二：iOS App 整体 UI 优化建议（逐屏按影响排序）

## 跨屏系统性隐患（最高优先级，先统一底座）

1. **【P0】三套强调色严重冲突，且把错误警示色当作表单主色**
   - **位置**：[AccentColor Contents.json](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Resources/Assets.xcassets/AccentColor.colorset/Contents.json#L8-L10)、[DashboardView.swift:242](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L242)、[DictationSettingsView.swift:49,104,195,274,431,634](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L104)、[AdaptiveLayout.swift:131](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/AdaptiveLayout.swift#L131)。
   - **为什么是问题**：全局 `AccentColor` 是青蓝色（`rgb(0.08, 0.56, 0.76)`），TabBar 是深绿/琥珀（`AppTheme.accentDeep`），而听写设置 5 个视图全把 `.tint` 设成 `AppTheme.coral`——`coral` 在其他页面专门表示报错和删除！结果表单里勾选对勾、Toggle 开关亮起一片警示橘红，右上角 Done 按钮又是深绿色，文本框光标/系统弹窗则是青蓝色。
   - **改法**：将 `Assets.xcassets/AccentColor` 改为与 `AppTheme.accentDeep` 一致的浅色深绿 + 深色琥珀；将 `DictationSettingsView.swift` 全部 6 处 `.tint(AppTheme.coral)` 统一改为 `.tint(AppTheme.accentDeep)`；严格保留 `AppTheme.coral` 仅用于错误文案与破坏性操作。

2. **【P0】大面积硬编码固定字号，导致 Dynamic Type 无障碍排版断裂**
   - **位置**：[AppTheme.swift:25-31](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/AppTheme.swift#L25-L31)（`serif(_:)` / `sans(_:)` 使用 `.system(size:)`）、[AppTheme.swift:98](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/AppTheme.swift#L98)（`KickerText` 锁死 11pt），以及 `DashboardView.swift` 中 30+ 处 `.font(.system(size: ...))`。
   - **为什么是问题**：当用户开启大号字体或无障碍字体（AX1–AX5）时，使用 `.headline`/`.footnote` 的系统文本会放大 2–3 倍，而硬编码 `AppTheme.serif(17)`、`size: 13.5` 的文字纹丝不动，导致同一屏内正文比脚注还小，且部分标签在超大字号下无法可读。
   - **改法**：为 `AppTheme.serif` 改用语义化样式或配合 `@ScaledMetric`（如 `Font.system(.title, design: .serif)` / 自定义基于 `UIFontMetrics` 缩放的辅助方法），正文/副标题/元数据全部迁移到 `.body` / `.subheadline` / `.footnote` / `.caption` 语义字体，仅对超大装饰性标题加 `.dynamicTypeSize(...DynamicTypeSize.accessibility3)` 上限兜底。

3. **【P2】非 Home Tab 出现“导航栏标题 + 正文大标题”双重冗余**
   - **位置**：[DashboardView.swift:234-236](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L234-L236)、[L697](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L697)、[L1029-L1033](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1029-L1033)。
   - **为什么是问题**：History 页顶部导航栏显示 `"History"`，下面 18pt 处 `ScreenTitle` 又用 34pt 大字写一遍 `"History"`；Credit 页导航栏写 `"Credit"`，正文又写 `"Add credit"`，既浪费 44pt 首屏高度，又让界面显得重复啰嗦。
   - **改法**：History 与 Credit 要么使用原生大标题 `.navigationBarTitleDisplayMode(.large)` 并去掉重复 `ScreenTitle`，要么在滚动前隐藏 inline 导航栏标题（仅在滚动越过页面大标题时显现）。

---

## 逐屏优化清单

### 一、Home 屏（[DashboardView.swift:479-617](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L479-L617)、[DictationSettingsView.swift:567-749](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L567-L749)）

| 优先级 | 问题 | 位置 | 为什么是问题 | 具体改法 |
| --- | --- | --- | --- | --- |
| **P0** | **“Ready to dictate” 存在假阳性误导** | [DashboardView.swift:504-512](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L504-L512) | 只要麦克风 `.granted` 就宣告 `"Ready to dictate"`，哪怕用户没添加键盘、没开 Full Access 或余额为 0，切去别的 App 立刻失败。 | 状态卡升级为综合就绪检查：按优先级依次提示“未开麦 → 未添加键盘 → 余额为 0 → 全部就绪（并显示余额胶囊 + 快捷“Try keyboard”按钮）”。 |
| **P0** | **零余额无任何提示，只处理了负余额** | [DashboardView.swift:586](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L586) | 只在 `balanceUSDMicros < 0` 展示 `BalanceAdjustmentNotice`；用户余额耗尽到 `0` 时 Home 一片岁月静好，直到听写失败弹 402。 | 当 `account.hasLoadedBalance && account.balanceUSDMicros == 0` 时，在状态卡下方展示简洁提醒条 `"Out of credit — add credit to keep dictating"`，点击直接切到 `.credit` Tab。 |
| **P1** | **Home 快捷菜单允许一键切 `Live` 却隐藏了高计费与流量警告** | [DictationSettingsView.swift:590-595](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L590-L595) vs [L506](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L506) | `Live` 费率约为默认上传模型的 4–6 倍且消耗 ~3 MB/min 流量、取消也计费、音频可能留存 30 天；在 Settings 页有完整说明，但 Home 下拉菜单里完全缺失。 | 当用户在 Home 快捷菜单选择 `Live` 时，在 `TranscriptionQuickSettings` 卡片下方展示精简版费用/流量说明（或首次切 `Live` 时弹一次性确认提示）。 |
| **P1** | **隐私说明与状态卡文案高度重复** | [DashboardView.swift:509](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L509) & [L581](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L581) | 未授权态下，卡片里刚说完 `"records only while you dictate"`，下面 581 行又重复说一遍几乎同样的话。 | 去掉卡片内重复句，保留底部一条精炼隐私徽章；已就绪态下把三行操作教程精简为 1 行 + `"Try keyboard"` 按钮。 |
| **P1** | **隐藏导航栏导致滚动内容直撞系统状态栏** | [DashboardView.swift:236](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L236), [L542-L543](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L542-L543) | Home 隐藏了 navigationBar，页面向上滚动时卡片会直接穿过顶部时间/灵动岛区域，破坏 iOS 26 Liquid Glass 的顶部渐变过渡。 | 恢复系统导航栏（把 `VoiceTypeLogo(compact: true)` 放入 `.toolbar` 的 `.principal`/`.topBarLeading`），或使用 `.safeAreaBar` / 顶部玻璃背景，保证滚动清晰。 |
| **P2** | **Logo 缺少无障碍标题语义** | [DashboardView.swift:542](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L542), [AppTheme.swift:52-72](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/AppTheme.swift#L52-L72) | `VoiceTypeLogo` 由波形图标 + 拼接文本组成，无 `.accessibilityElement(children: .ignore)` 和 `.isHeader` 声明。 | 给 `VoiceTypeLogo` 统一加 `.accessibilityElement(children: .ignore)`、`.accessibilityLabel("VoiceType")` 与 `.accessibilityAddTraits(.isHeader)`。 |

---

### 二、History 屏（[DashboardView.swift:652-1017](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L652-L1017)）

| 优先级 | 问题 | 位置 | 为什么是问题 | 具体改法 |
| --- | --- | --- | --- | --- |
| **P0（已知优化）** | **顶部多余的 `Preview / Full text` 分段控件 + 展开按钮过小** | [DashboardView.swift:699-706](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L699-L706), [L942-L948](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L942-L948), [L982-L990](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L982-L990) | 除分段控件冗余外，当前单行 `expandButton` 没有最小 44pt 触控高度，且每行在 `.background` 隐藏渲染一份完整 `Text` 来测截断，列表长时既耗排版性能又易首帧跳动。 | 删除顶部 `Picker` 及 `@AppStorage(HistoryDisplay.fullTextKey)`；每条默认 3 行预览，**点击整块文本区域即可平滑展开/收起**（并辅以显式可点击的 `Show more` 提示，达到 44pt 触控区）。 |
| **P0** | **成功转写记录无法删除、无法搜索** | [DashboardView.swift:733-740](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L733-L740), [SharedTranscriptStore.swift:15](file:///Users/kyleqi/Downloads/voicetype-keyboard/Shared/SharedTranscriptStore.swift#L15) | 失败录音能删除，但成功记录完全没有单条删除入口（除了删号）；最多保存 100 条却无搜索框，隐私管理与历史检索都很痛。 | 给 `HistoryRow` 增加长按 `.contextMenu`（Copy / Edit & teach / Share / Delete）和编辑页底部 `Delete transcript`；在 NavigationStack 上挂载原生 `.searchable(text: $query)`。 |
| **P1** | **窄屏（320pt）右侧双 44pt 按钮挤压正文，且两图标字号粗细不一致** | [DashboardView.swift:936-955](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L936-L955), [L994-L1008](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L994-L1008) | 预览态右侧横排两个 44×44 按钮占掉 ~100pt，在 320pt 屏上正文只剩 ~120pt；且 `square.and.pencil`（L996）漏设 `.font(.system(size: 14, weight: .semibold))`，与旁边 `doc.on.doc`（L1003）视觉大小粗细不一。 | 统一操作布局：无论预览还是展开态，**正文都占满整卡宽度**，底部一行左侧放时间+扣费元数据，右侧放统一 15pt 规格的紧凑图标按钮（Edit / Copy），彻底释放正文阅读宽度。 |
| **P1** | **重试错误渲染在列表最顶部，滚动后完全看不见；短失败录音显示 `0:00`** | [DashboardView.swift:708-713](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L708-L713), [L830](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L830), [L1544](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1544) | 列表下方点 Retry 失败时，顶部报错滚在屏幕外；且 `RecorderPanel.format` 用 `.rounded(.down)`，0.5 秒录音会显示 `"0:00 audio saved"`。 | 把 `retryErrorMessage` 绑定到具体 `failedID` 并行内展示在对应失败卡片中；时长 `< 1s` 时显示 `"< 1s"` 或 `"0:01"`。 |
| **P2** | **空状态缺少引导动作** | [DashboardView.swift:715-720](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L715-L720) | 只有一句静态文案 `"Nothing here yet"`，没有帮新用户迈出第一步。 | 空状态卡片底部加一个柔和的次按钮 `"Set up or test keyboard"`，直接打开引导/练习场。 |

---

### 三、Credits 屏（[DashboardView.swift:1019-1218](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1019-L1218)）

| 优先级 | 问题 | 位置 | 为什么是问题 | 具体改法 |
| --- | --- | --- | --- | --- |
| **P0（已知优化）** | **默认反色高亮中间档而非高亮用户点选档，且点卡片直接拉起支付易误触** | [DashboardView.swift:1040-1045](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1040-L1045), [L1124-L1196](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1124-L1196) | 中间档永远黑底反色，点其它档没有选中态而是立刻弹 Apple Pay，用户想先点选看详情容易误购。 | 改为**单选卡片 + 底部统一主购买按钮**：`@State var selectedPackID = ProductIDs.medium`，选中态用 `AppTheme.primaryControl` 2pt 边框 + 勾选圈跟随用户点击切换；`POPULAR` 降级为小徽章；底部大按钮明确写 `Buy {packName} · {price}`。 |
| **P0** | **“990,000 Credits” 缺乏时长换算，用户看不懂买多少够用** | [DashboardView.swift:1100-1121](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1100-L1121) | 几百万个 credit 单位毫无直观心智锚点，用户无法判断 `$0.99` 够说 5 分钟还是 2 小时。 | 基于目录默认模型估算，在每档副标题直接展示直观可用时长（例如 `~2–3 hours of dictation` / `~10–15 hours` / `~40–60 hours`，小字注明 `Estimate with default model; varies by mode`）。 |
| **P0** | **加载商品期间显示 3 个刺眼的 “Unavailable”，且正常态也常驻 “Refresh credit packs” 大按钮** | [DashboardView.swift:1048-1071](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1048-L1071), [L1176](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1176) | 网络刚进页面 `products` 为空时，三张卡直接显示 `"Unavailable"` + `"—"`，给用户“商店挂了”的恐慌感；而加载成功后 `Refresh credit packs` 依然占一整行 48pt。 | `store.isLoading && store.products.isEmpty` 时用 `.redacted(reason: .placeholder)` 骨架占位替代 `"Unavailable"`；**仅在加载失败或部分缺失时**展示 `Reload credit packs` 按钮，正常态依赖已有下拉刷新即可。 |
| **P1** | **`LedgerNoteCard` 充斥内部工程术语，引发无谓猜疑** | [DashboardView.swift:1198-1218](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1198-L1218) | `"so users never share API quota or billing history"` 是照搬后端架构文档的工程师话术，普通消费者根本不懂 API quota，反而徒增不安。 | 删除此卡片，或把安心信息精简合并进页面副标题：`"Linked to your Apple Account. Credits never expire, and VoiceType never charges you automatically."` |
| **P1** | **宽屏/iPad 双栏视觉轴线分裂 + 大数字余额在窄屏挤压** | [DashboardView.swift:619-640](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L619-L640), [L1026-L1038](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1026-L1038) | 左栏 `BalanceBlock` 居中对齐，正下方的 `ScreenTitle` 却是左对齐，宽屏双栏时视觉不齐；余额和 `"credits"` 同用 58pt 衬线体，千万级数字在 320pt 下被极度压缩。 | 宽屏下 `BalanceBlock` 改为左对齐卡片，且数字与 `"credits"` 单位拆分为主次两级字号排版。 |

---

### 四、Settings 屏（[DashboardView.swift:1220-1390](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1220-L1390)）

| 优先级 | 问题 | 位置 | 为什么是问题 | 具体改法 |
| --- | --- | --- | --- | --- |
| **P0** | **深色模式下 `AccountSummaryCard` 头像严重低对比度，且第 6 条品牌竖条消失** | [DashboardView.swift:1304-1311](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1304-L1311), [AppTheme.swift:74-90](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/AppTheme.swift#L74-L90) | 头像底色是亮琥珀 `AppTheme.accent`，而 `VoiceTypeMark` 内部写死了 `.fill(AppTheme.ink)` 和 `.fill(AppTheme.accent)`——① 第 6 条琥珀竖条与底色完全重合消失；② 深色模式下 `ink` 变白，白字铺在亮黄底上对比度仅 ~1.6:1，严重违反 WCAG 标准。 | 给 `VoiceTypeMark` 增加 `primaryColor` / `accentColor` 参数；头像底色改为深绿 `AppTheme.primaryControl`，竖条用白色 + 琥珀色（浅深两色均保持 >7:1 极高对比度）。 |
| **P0** | **`AccountSummaryCard` 与 `DeveloperToolsSection` 在 `Form` 里套娃双层边框** | [DashboardView.swift:1235-1238](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1235-L1238), [L1364-L1390](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1364-L1390) | 两者都用了带 1pt 描边和 18pt 圆角的 `.panelStyle()` 直接塞进原生 `Form`，产生系统 Cell 圆角套自定义卡片圆角的视觉瑕疵；且 `DeveloperToolsSection`（已知问题）在未配置 dev key 或余额已达上限时点击静默无响应（[AccountStore.swift:150-157](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Services/AccountStore.swift#L150-L157)）。 | `AccountSummaryCard` 去掉 `.panelStyle()` 直接适配原生 `Form` 行（或设 `.listRowBackground(Color.clear)`）；`DeveloperToolsSection` 改为标准 `Section("Developer")` 折叠行，未配置 `VoiceTypeDevCreditKey` 时直接隐藏，余额达上限时明确提示 `"Balance already ≥ 1,000,000 credits"`。 |
| **P1** | **设置行缺少当前值摘要与跳转指示图标（chevron / external link）** | [DashboardView.swift:1239-1260](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1239-L1260) | 5 个纯 `Button` 行外观完全一样，既看不到当前语言/模式/键盘状态，也分不清哪个会弹 Sheet、哪个会跳去系统设置、哪个会发网络请求。 | 每行右侧展示当前摘要值 + 语义后缀图标（Sheet 用 `chevron.right`，外部 `Open iOS Settings` 用 `arrow.up.forward`，`Check purchases` 加载中显示行内 `ProgressView`）。 |
| **P1** | **缺少 Privacy Policy / Support 入口，状态反馈藏在页底看不见** | [DashboardView.swift:1270-1279](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1270-L1279) | 后端已部署公开隐私与支持页（[LAUNCH_READINESS.md:109](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/LAUNCH_READINESS.md#L109)），App 内却没有链接入口；点 `"Check purchases"` 后的 `statusMessage` 渲染在 `Delete account` 下方，小屏完全不可见。 | 新增 `About & Support` Section（Privacy Policy、Support 链接 + `Version 1.0.0 (30)` 含 build 号）；`Check purchases` 结果改用顶部/底部 `.toast` 及时反馈。 |
| **P1** | **Settings 是唯一未做宽屏宽度限制的 Tab，且 `Sign out` 与 `Delete account` 紧挨无确认** | [DashboardView.swift:93-115](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L93-L115), [L1264-L1268](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1264-L1268) | iPad 宽屏下 `Form` 宽度与其余 3 个包在 `TabPage` 中的页面不统一；`Sign out` 点一次立即退出，紧挨着红色 `Delete account` 易误触。 | 在宽屏为 Settings Form 施加一致的阅读最大宽度（如 `PageWidth.reading` 居中）；将 `Sign out` 加上轻量 `.confirmationDialog` 或与 `Delete account` 拆分为两个 Section。 |
| **P2** | **文件内存在多处死代码组件** | [DashboardView.swift:1330-1362](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1330-L1362), [L1555-L1569](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1555-L1569), [L1625-L1640](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DashboardView.swift#L1625-L1640) | `SettingsRow`、`ProcessingRow`、`CircleIcon` 已无调用方，增加维护噪音。 | 清理未使用的遗留视图。 |

---

### 五、听写设置（[DictationSettingsView.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift)）

| 优先级 | 问题 | 位置 | 为什么是问题 | 具体改法 |
| --- | --- | --- | --- | --- |
| **P0** | **语言选满 3 个后禁用项文字不变灰，点不动像卡死** | [DictationSettingsView.swift:23-40](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L23-L40) | 第 28 行强行 `.foregroundStyle(AppTheme.ink)` 覆盖了 `.disabled(...)` 的系统置灰视觉反馈，用户完全看不出为何其余语言点不了。 | 禁用时按状态设置 `.foregroundStyle(isDisabled ? .tertiary : AppTheme.ink)`，并在选满 3 个时于列表顶部提示 `"Maximum 3 languages selected"`；同时将已选语言置顶并支持 `.searchable`。 |
| **P0** | **全系列视图误用错误色 `AppTheme.coral` 做 `.tint`** | [DictationSettingsView.swift:49,104,195,274,431,634](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L104) | 如跨屏问题所述，所有勾选、开关、Add 按钮呈现警告橘红色，与 `Done` 的深绿色打架。 | 全部切换为 `AppTheme.accentDeep`（保留表单报错 `validationMessage` 用 `AppTheme.coral`）。 |
| **P1** | **模型页信息密度过高，`Live` 价格倍数不直观** | [DictationSettingsView.swift:498-506](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L498-L506) | `liveFooter` 是一整块 60+ 词的法律/技术段落，而 Mode 卡片只轻描淡写 `"Costs more."`，普通用户很难一眼对比 `Streaming` 与 `Live` 的性价比。 | 在三个 Mode 选项中用简洁标签对比速度与成本（例如 `Streaming · Recommended`、`Live · Instant · ~5× credits`）；把 30 天监控和流量细节拆成带图标的 2–3 条短要点。 |
| **P1** | **`TranscriptCorrectionView`（Edit & teach）缺未保存防误关，且建议区突变跳动** | [DictationSettingsView.swift:237-309](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L237-L309) | 修改长文后下拉手势或误点 `Cancel` 直接丢失全部修改；300ms 异步算出词典建议时列表无过渡动画生硬撑开。 | 加 `.interactiveDismissDisabled(text != snapshot.text)`，点 Cancel 时若有修改弹放弃确认；更新 `suggestions` 时包裹 `withAnimation(.snappy)`；`TextEditor` 设定合理最大高度避免与 `Form` 双层滚动冲突。 |
| **P2** | **词典行与语言行触控高度偏紧，新增词无 VoiceOver 播报** | [DictationSettingsView.swift:34](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L34), [L77-L78](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L77-L78), [L470](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceType/Views/DictationSettingsView.swift#L470) | 自定义按钮 `minHeight: 30` / `36` 低于 44pt 建议；添加词汇成功后屏幕阅读器无明确反馈。 | 行内最小高度统一设为 `44`；`addWord()` / `addVariant()` 成功后调用 `UIAccessibility.post(notification: .announcement, argument: "Added \(word)")`。 |

---

### 六、键盘本体（[VoiceTypeKeyboard/KeyboardViewController.swift](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift)）

| 优先级 | 问题 | 位置 | 为什么是问题 | 具体改法 |
| --- | --- | --- | --- | --- |
| **P0** | **缺少“取消当前录音”按钮（底层能力已写好但未接 UI）** | [KeyboardLocalDictation.swift:216-224](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardLocalDictation.swift#L216-L224), [KeyboardViewController.swift:867-877](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L867-L877) | 误触开始录音或说错不想发送时，没有取消出口；甚至收起键盘也会触发 `beginStopping(tail: 0)` 继续上传扣费（[KeyboardLocalDictation.swift:238](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardLocalDictation.swift#L238)）。 | 在 `.starting` 与 `.recording` 状态下，于波形主胶囊左侧平滑淡入一个 44×44 圆形 `xmark` 取消键，点击调用 `localDictation?.cancel()` 并清除 `liveText`（不上传、不扣费），同时轻触感反馈。 |
| **P0** | **未就绪态（跳回 App）与就绪态（直接录音）外观几乎一模一样** | [KeyboardViewController.swift:878-886](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L878-L886) vs [L1225-L1231](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L1225-L1231) | 就绪态是黑胶囊 + 实心 `mic.fill`，未登录/未开麦态是同款黑胶囊 + 空心 `mic`——肉眼几乎无法分辨，用户以为按下去能说话，结果突然跳出当前 App。 | 未就绪态改用次级风格胶囊 + 明确文字与图标：按缺失原因精准显示 `Allow Mic in VoiceType` 或 `Sign In to VoiceType`（`KeyboardLocalDictation` 已分别检测 `microphoneGranted()` 和 `credential()`，见 [L165](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardLocalDictation.swift#L165)）。 |
| **P0** | **转写完成但用户切走了输入框时，静默吞掉结果无任何提示** | [KeyboardViewController.swift:1061-1066](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L1061-L1066) | `canEditTargetField` 为 `false` 时 `case .transcript` 什么都没干，Transcribing 消失后输入框为空，用户以为录音白丢了。 | 当 `!canEditTargetField` 时调用 `showNotice("Saved to History — tap Paste or open VoiceType", for: 4)`，并在键盘上提供临时的“插入上一句”恢复按钮（同时顺手解决 [COMPETITOR_REVIEW_21.zh-CN.md:29](file:///Users/kyleqi/Downloads/voicetype-keyboard/docs/COMPETITOR_REVIEW_21.zh-CN.md#L29) 中的遗留项）。 |
| **P1** | **402 余额不足 / 401 登录过期提示 4 秒后消失，且无法一键跳去主 App 解决** | [KeyboardLocalDictation.swift:485-488](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardLocalDictation.swift#L485-L488), [KeyboardViewController.swift:1072-1074](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L1072-L1074) | 遇到 402/401 只弹出一条 4 秒纯文字通知，用户来不及看清就消失，也无法直接点去充值或重登。 | 区分可操作错误：402 时在主区展示可点击的 `Link(destination: "voicetype://credit")`（`"Add credit in VoiceType"`）；401 时切换回 `"Sign in to VoiceType"` Link，直到用户再次点击或问题解决。 |
| **P1** | **无 Full Access 时点击才出 6 层老路径，且通知显隐导致键盘高度硬跳 36pt** | [KeyboardViewController.swift:860-866](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L860-L866), [L1091-L1092](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L1091-L1092) | 没开 Full Access 时还要多点一次无反应的 `Enable Access` 才出老路径；通知栏出现时高度 `160 → 196` 无动画硬跳，宿主 App 输入框跟着抖动。 | 无 Full Access 时默认直接显示简短准确路径 `"Settings → Apps → VoiceType → Keyboards → Allow Full Access"`；高度变化改为带阻尼的短动画（遵循 Reduce Motion）或尽量复用到顶部状态条区域以减少高度抖动。 |
| **P1** | **横屏键盘过占空间、字号未适配 Dynamic Type、地球键缺按压态** | [KeyboardViewController.swift:74](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L74), [L443-L446](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L443-L446), [L535-L544](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L535-L544) | ① 横屏小屏（如 390pt 高）下 160–196pt 键盘占去半壁江山；② `wordmark()` 明明取了 `preferredFontDescriptor` 却在 L539–540 又硬锁 `size: 20`，其余标签全硬编码字号；③ `nextKeyboardButton` 漏了按压态视觉反馈。 | ① 监听 `traitCollection.verticalSizeClass == .compact` 时将 `keyboardHeight` 收紧至 `132pt`；② `actionTitleLabel` / `helperLabel` / `promptLabel` 改用 `UIFontMetrics` 缩放（设合理 `maximumPointSize` 防止撑爆键盘）；③ 为地球键补充按压高亮态。 |
| **P2** | **VoiceOver 焦点冗余与状态播报不完整** | [KeyboardViewController.swift:275-290](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L275-L290), [L1060-L1080](file:///Users/kyleqi/Downloads/voicetype-keyboard/VoiceTypeKeyboard/KeyboardViewController.swift#L1060-L1080) | 左上角 `brandStack` 装饰性 Logo 未隐藏无障碍，VoiceOver 每次都要先扫过它；开始录音、开始转写、成功插字时没有主动语音播报。 | 将 `brandStack.accessibilityElementsHidden = true`；在录音开始、结束进入转写、文字成功插入三个节点发简洁的 `UIAccessibility.post(notification: .announcement, ...)` 播报。 |

---

## 推荐落地优先级路线图

1. **第一批（立竿见影、风险极低）**：统一全局强调色（修复 `AccentColor` 与 `coral` 滥用）+ 修复深色模式头像对比度 Bug + 删掉 History 顶部多余分段控件并释放正文宽度 + 改造 Credits 为“选中态跟随 + 统一购买按钮 + 时长估算 + 加载骨架屏” + 清理 Settings 开发者套娃卡片。
2. **第二批（核心激活突破）**：按任务一的 5 个独立 Commit 落地全新分步 Onboarding（含应用内“试一试”练习场与真机 `WKWebView` 实测）+ 零 SDK 漏斗埋点。
3. **第三批（日常留存打磨）**：补齐键盘取消录音键、未就绪态清晰区分、切输入框保存提示与 402/401 直达链接 + 全 App Dynamic Type 语义字体迁移 + History 单条删除与搜索。
