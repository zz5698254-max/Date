# Date — 交友聊天訓練工具

使用者都是在手機上用 Claude Code 做 vibe coding。回覆用台灣繁體中文。

## 原則
- 不用付費 API。AI 功能走 Artifact 的 `sample` capability（用使用者自己的 Claude 額度）。
- 做「副駕駛」不做「自動駕駛」：不做自動右滑、自動代聊。
- 推拉＝肯定＋調侃。不教打壓（negging）、製造競爭焦慮、情緒勒索。

## 結構
- `trainer/index.html`：調頻訓練台（UI＋邏輯），以 Artifact 發布，`data.js` 一起放在 `files`。
  發布：Artifact publish `file_path: trainer/index.html`, `files: {"data.js": "trainer/data.js"}`,
  網址 https://claude.ai/artifact/4mnw6R3jFnPfrLccVXQoMb（從其他對話更新時帶 `url`，先 read）。
- `trainer/data.js`：所有內容（階段、技巧、心法、誤區、情境題）。加題目只要改這裡。
  題目格式：`{id, stage, title, profile?, context, chat:[{who:"her"|"me"|"sys", text}], options:[{text, score 0-3, tags, why}] ×4, subtext, read, best:[], principle, drill}`。
  每題一個 3 分、一個 0 分；tags 必須是 `TAGS` 裡的 id。
- 訓練台的「劇本」分頁是劇本庫，格式是「指引 → 鉤子 → 逗」。內建劇本放在 `trainer/data.js` 的 `ROUTINES`：
  `{id, title, stage, when, lead:{line, why}, hook:{line, why}, tease:{rule, why}, replies:[{step:"lead"|"hook", her, me}], guard}`。
  使用者自己新增的劇本存在 db。升溫類的劇本一定要寫 `when`（使用時機）和 `guard`（她不舒服時怎麼收回）。
- `prompts/navigator.md`：在 Claude App 專案裡用的導航指令。
- `mbti/index.html`：人格配對範圍表（16×16，像德州撲克翻前範圍）。單一檔案，分數在頁面裡算：
  八維關係＝比較兩型的四個結構位元（感知 N/S、判斷 T/F、主導是感知或判斷、主導朝內或朝外）得到 16 種關係，各有固定分數（`REL`）；
  字母分數見 `LETTER`；綜合＝八維 60%＋字母 40%。等級門檻 90/80/70/60（All-in／加注／跟注／過牌／棄牌）。
  顏色是發散色階：好＝藍、中間（跟注）＝灰、差＝紅。藍紅兩臂各自用 dataviz 驗證器跑過 ordinal 檢查（淺色與深色都通過）。
  深色模式越極端的等級越亮（All-in 是亮藍、棄牌是亮紅）。不要改回單一色相，使用者反映好壞分不出來。
- `prompts/bio.md`：交友軟體個人簡介（漂泊神祕型浪子；Tinder 短版、Omi／探探長版、Pairs 溫和版）。只用使用者給的真實素材：酒吧、調酒、夜生活。
- `bar/index.html`：酒吧口袋教練，現場搭訕用。只有深色主題、大字提詞卡，五個分頁：上場、口袋、話題、教練、紀錄。
  發布：Artifact publish `file_path: bar/index.html`, `files: {"data.js": "bar/data.js"}`, capabilities `{db:{}, user:{}, sample:{}}`，
  網址 https://claude.ai/artifact/VwH3GZoLrsoWpJoAiNo8nx。
- `bar/data.js`：現場內容（`STATES` 狀況台詞、`COMBOS` 開場組合技、`SCENES` 場景開場、`THREADS` 接話公式、`SIGNALS`、`TOPICS` 常青＋季節、`GAMES` 酒吧小遊戲、`LADDER` 任務階梯、`DRILLS` 酒吧練習題）。
  `COMBOS`：`{id, name, tag, formula, when, steps:[{k:"開"|"接"|"轉", line}], why, recover}`，口袋「還沒開口」預設顯示，上場可選「今晚主打一招」（存在 `night.combo`）。
  `SCENES` 每個場景有 5 種開場：`situ` 情境、`coldread` 冷讀、`opinion` 意見、`game` 遊戲、`direct` 直接，加上 `follow`（她回了之後）。
  開場不說謊（時間限制用「我只問一題就走」）、不打壓、不勸酒。
  話題只放內建的常青和季節題，不做時事。DRILLS 格式跟訓練台一樣，階段是 B0–B4。
  `ROUTINES` 是「升溫」狀況用的當面版劇本（唯讀，格式同訓練台）。兩個 Artifact 的 db 是分開的，
  在訓練台新增的劇本不會出現在這裡，要放進口袋教練就得改這個檔案。
- `guitarcam/`：弦影，彈唱錄影 iPhone App（跟交友工具無關）。原生 SwiftUI，iOS 17 以上，說明在 `guitarcam/README.md`。
  這裡沒有 Mac：推上 GitHub 後由 `.github/workflows/guitarcam.yml` 在雲端 Mac 編譯、跑測試、打包未簽名的 IPA（產物 `GuitarCam-ipa`），使用者用 Windows＋Sideloadly 安裝。
  產物下載的網域在 Claude 的環境裡被擋，所以截圖和去背縮圖用 base64 印在 log 裡（`IMG-BEGIN` 到 `IMG-END`）。
  設計原則：錄影時不做去背（保證不掉格、不過熱）；去背只做一次存成 `matte-*.mov`，換背景只重新合成。存檔畫面不鏡像。

## 資料
- 訓練台：答題紀錄、筆記、金句、AI 出的題目存在 db 的 `data/users/<uid>`（docs：`progress`、`n_*`、`l_*`、`g_*`、`r_*` 我的劇本），瀏覽器 localStorage 是備份。
- 口袋教練：`progress`（練習題）、`night_<YYYY-MM-DD>`（每晚的任務和開場結果；凌晨 6 點前算前一晚）、`n_*`（復盤與筆記）。
