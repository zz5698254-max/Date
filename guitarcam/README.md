# 弦影：彈唱錄影 App

錄下彈唱的畫面和聲音，錄完把「你＋吉他」從房間裡去背，換上有質感的背景。需要 iOS 17 以上（iPhone 14 Plus 可以）。

## 裝到 iPhone（Windows 電腦）

1. 在電腦上登入 GitHub，打開這個 repo 的 **Actions → 彈唱錄影 App**，點最新一次打勾的紀錄，拉到最下面下載 `GuitarCam-ipa`，解壓縮得到 `GuitarCam.ipa`。
2. 電腦裝 [Sideloadly](https://sideloadly.io)。它需要 Apple 官網版的 iTunes 和 iCloud（不是 Microsoft Store 版）。
3. iPhone 用線接上電腦，按「信任」。把 `GuitarCam.ipa` 拖進 Sideloadly，填 Apple ID，按 Start。
4. iPhone 上：設定 → 一般 → VPN 與裝置管理 → 信任自己的 Apple ID。
5. iPhone 上：設定 → 隱私權與安全性 → 開發者模式 → 打開，重開機。（裝過 App 之後才會出現這個選項）

免費 Apple ID 簽的 App **7 天會過期**，過期後重做第 3 步就好，錄影都還在（不要先刪 App）。
Sideloadly 是第三方工具，會用到 Apple ID 登入；介意的話用另外申請的 Apple ID。
有 Mac 的話，直接用 Xcode 打開 `GuitarCam.xcodeproj`，選自己的 Team 按執行。
想撐久一點又不用接電腦，得加入 Apple Developer Program（年費 99 美元）走 TestFlight，每版可用 90 天。

## 怎麼拍最自然

- 手機架穩（腳架），不要手持。去背會參考前後格，機身不動邊緣最穩。
- 人離後面的牆 1 公尺以上，整支吉他（含琴頭）都進畫面。
- 光從前側方來。衣服和牆的顏色差越多，邊緣越乾淨。
- 選跟現場光線接近的背景：房間偏暗就選絨幕、夜燈；白天靠窗就選午後窗光。
- 看到「太大聲」就把手機拿遠一點。接 USB 錄音介面會自動切過去。

## 怎麼運作

錄影時只存原始畫面和無損音訊，不做運算。錄完逐格去背一次，存成灰階影片；之後換背景只是重新合成，所以是即時的。

- `Core/`：不含介面。`Matte.swift` 去背、`Stage.swift` 合成、`Pipeline.swift` 分段處理和匯出、`Kernels.swift` 影像濾鏡。
- `App/`：SwiftUI 介面、相機、檔案。`Backgrounds/` 是內建背景。
- `tools/`：`main.swift` 在 Mac 上驗證核心；`backgrounds.py` 渲染內建背景；`icon.py` 畫圖示。

加內建背景：把正方形 jpg 放進 `App/Backgrounds/`，在 `App/BackdropLibrary.swift` 的 `builtin` 加一行。
