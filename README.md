# AIUsageBar

AIUsageBar is a native macOS menu bar app for checking your remaining AI usage without repeatedly opening provider websites.

AIUsageBar 是原生 macOS 選單列 App，讓你快速查看 AI 服務剩餘用量，不必反覆開啟各服務網站。

**Current production release / 目前正式版：AIUsageBar v1.2.0 (Build 6)**

## Download / 下載

- [Download the official Build 6 DMG, `AIUsageBar-1.2.0-build6.dmg`](https://github.com/synok522-del/AIUsageBar/releases/download/v1.2.0/AIUsageBar-1.2.0-build6.dmg)
- [GitHub Release and release notes / GitHub 發布頁與版本說明](https://github.com/synok522-del/AIUsageBar/releases/tag/v1.2.0)

- DMG SHA-256: `1e05c5657e0acb68395307ae1c79deadc4d21ca5116531453efb1fe2e0cd3da7`
- Build source revision / 建置來源版本：`557083f4ade7269a57cfc1362d27a1cba5f8e9ff`

Already using 1.1.0 (Build 5)? The app offers 1.2.0 automatically through **Settings → Software Updates**.

已在使用 1.1.0（Build 5）嗎？App 會透過「設定 → 軟體更新」自動提供 1.2.0。

Requires macOS 13 or later. Open the DMG and drag `AIUsageBar.app` to Applications.

系統需求為 macOS 13 以上。打開 DMG，將 `AIUsageBar.app` 拖到「應用程式」資料夾即可安裝。

## Features / 功能

- Check remaining usage, available usage periods, and reset times in one menu bar panel.
- Refresh usage automatically and optionally receive low-usage notifications.
- Use the app in English or Traditional Chinese.
- When usage data cannot be read or is out of date, the app says so instead of showing it as current.
- 在同一個選單列面板查看剩餘用量、可用的用量週期與重置時間。
- 可自動更新用量，並選擇接收低用量通知。
- 支援英文與繁體中文介面。
- 用量資料讀不到或已過期時，會明確標示，不會當成目前數字顯示。

## Supported Providers / 支援服務

AIUsageBar currently supports **ChatGPT, Claude, and Grok**, plus optional **Antigravity (Gemini)** usage. ChatGPT and Claude show 5-hour and weekly usage; Grok shows weekly usage. Available usage details depend on each provider and account. Provider websites and sign-in methods can change, so occasional sign-in may be required.

Antigravity is off by default. Turn it on in Settings; it reads Gemini usage through the official Antigravity CLI installed on your Mac (`agy usage --json`), and shows a hint if the CLI is not installed.

目前支援 **ChatGPT、Claude 與 Grok**，並可選擇顯示 **Antigravity（Gemini）** 用量。ChatGPT 與 Claude 顯示 5 小時與每週用量，Grok 顯示每週用量。可顯示的用量資訊依各服務與帳戶而異。服務網站或登入方式變更時，偶爾可能需要重新登入。

Antigravity 預設關閉，可在設定中開啟；它透過你 Mac 上安裝的官方 Antigravity CLI（`agy usage --json`）讀取 Gemini 用量，未安裝 CLI 時會顯示提示。

## Software Updates / 軟體更新

Build 5 is the first production release that includes an in-app updater connected to the production update feed. In **Settings → Software Updates**, you can enable **Automatically check for updates** or choose **Check for Updates…** to check manually. Update availability and status appear in Settings. Build 4 and earlier do not include the updater, so they must be manually updated to Build 5 once. Starting with Build 5, later releases, including 1.2.0 (Build 6), can be checked and installed from inside the app through the production Sparkle update channel.

Build 5 是第一個正式提供 App 內更新程式的版本。在「設定 → 軟體更新」中，可開啟「自動檢查更新」，或按「檢查更新⋯」手動檢查；更新是否可用與目前狀態會顯示在設定中。Build 4 及更早版本沒有更新程式，因此需要先手動下載並安裝一次 Build 5。從 Build 5 起，後續版本（包括 1.2.0 Build 6）可透過正式版 Sparkle 更新頻道，在 App 內檢查並安裝。

## Screenshots / 畫面截圖

Screenshots show 1.1.0 (Build 5); labels and layout in 1.2.0 differ slightly.

截圖為 1.1.0（Build 5）畫面；1.2.0 的標籤與版面略有不同。

### Usage panels / 用量面板

![Build 5 English usage panel showing ChatGPT, Claude, and Grok usage and reset times](docs/images/build5-en-main.png)

![Build 5 Traditional Chinese usage panel showing ChatGPT, Claude, and Grok usage and reset times](docs/images/build5-zh-main.png)

### Settings / 設定

![Build 5 English Settings showing Software Updates and Automatically check for updates](docs/images/build5-en-settings.png)

![Build 5 Traditional Chinese 設定畫面，顯示軟體更新與自動檢查更新](docs/images/build5-zh-settings.png)

## Privacy / 隱私

Sign-in credentials and provider session tokens used by the app are stored locally in macOS Keychain. Provider website cookies may also remain in the local WebKit data store used for sign-in. The app communicates directly with each provider to retrieve usage; the project does not operate a backend or analytics endpoint, and these data are not sent to an AIUsageBar-operated server. For Antigravity, the app only runs the local CLI's usage command and does not read Antigravity credential files.

登入憑證與 App 使用的服務工作階段 Token 保存在本機 macOS 鑰匙圈。服務網站 Cookie 也可能留存在登入時使用的本機 WebKit 資料儲存區。App 會直接向各服務查詢用量；本專案不營運後端或分析端點，這些資料不會傳送至 AIUsageBar 營運的伺服器。Antigravity 部分，App 只執行本機 CLI 的用量指令，不讀取 Antigravity 憑證檔。

AIUsageBar is an independent project and is not affiliated with, endorsed by, or sponsored by OpenAI, Anthropic, xAI, or Google.

AIUsageBar 為獨立專案，與 OpenAI、Anthropic、xAI 或 Google 無隸屬、背書或贊助關係。

## Development / 開發

This repository contains the AIUsageBar 1.2.0 (Build 6) source as a snapshot of build source `557083f4ade7269a57cfc1362d27a1cba5f8e9ff`. The `v1.2.0` tag points to this snapshot. To open it in Xcode:

本儲存庫收錄 AIUsageBar 1.2.0（Build 6）的原始碼，取自建置來源 `557083f4ade7269a57cfc1362d27a1cba5f8e9ff` 的快照。`v1.2.0` 標籤指向此快照。若要在 Xcode 開啟：

```sh
git clone https://github.com/synok522-del/AIUsageBar.git
cd AIUsageBar
git switch --detach v1.2.0
open AIUsageBar.xcodeproj
```

An Xcode development build is not the signed production DMG. Xcode 開發版並非已簽署的正式 DMG。

## License / 授權

MIT — see [LICENSE](LICENSE). Third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

採用 MIT 授權，詳見 [LICENSE](LICENSE)。第三方授權聲明請見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
