# PlayCover 120Hz Toolkit & Touch Streaming (macOS → iPad)

為 Apple Silicon Mac 上透過 **PlayCover** 執行的 iOS 遊戲提供兩種以 120Hz 為主軸的方案：直接使用 macOS **Sidecar** 的輕量高幀率主迴圈包裝模組，以及搭配 **Sunshine + VoidLink + DeskPad** 的低延遲真 120Hz 串流方案。

針對不同網路與顯示需求，可依環境選擇：

| 方案 | 適合情境 | 螢幕視覺 | 遊戲主迴圈 | 觸控來源 | 安裝複雜度 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **快速方案：`sidecar-120hz/`**（本頁） | 校園網／公用網／無專用路由器，直接用 macOS **Sidecar** | **60 Hz**（受限 Sidecar 硬體上限） | 支援高幀率 `CADisplayLink` 之遊戲可達約 **120 Hz** | macOS + Sidecar 原生直通（不需外掛橋接） | **執行安裝腳本（約數秒）** |
| **進階完整方案：[Sunshine + VoidLink + DeskPad](docs/sunshine-voidlink-120hz.md)** | 家中或宿舍備有可鎖 **5GHz Channel 149** 的專用分享器（或舊版 macOS Sidecar 無多指觸控） | **真 120 Hz** | **真 120 Hz**（綁定 120Hz 虛擬螢幕） | `RemoteTouchBridge` 原生多指注入 | 需自編 Sunshine / DeskPad / PlayTools |

> **定位說明**：Sidecar 模式**不改變** Sidecar 60Hz 的顯示上限，而是讓支援高幀率 `CADisplayLink` 回呼的遊戲以約 **120 Hz** 更新主迴圈，再透過 **2:1 呈現抽幀**將畫面輸出至 60Hz Sidecar；在實測的 120 FPS Unity 賽車手遊中可明顯改善操作與轉向跟手度，但是否每個遊戲都能獲得完整 120Hz 物理更新，以及高幀率下的畫面流暢度表現，皆依各遊戲引擎實作而定。

---

## 前置條件與環境需求（`sidecar-120hz/`）

執行安裝腳本前，請先確認以下條件：

- **Apple Silicon Mac** 與支援 **Sidecar** 的 iPad。
- **macOS 版本**：以下觸控直通與 Sidecar 實測皆在 **macOS 27.0.1** 完成（較舊版 macOS Sidecar 若不支援直接將手指多點觸控轉發進 PlayCover / UIKit 視窗，請改用進階方案 [Sunshine + VoidLink + DeskPad](docs/sunshine-voidlink-120hz.md)）。
- **PlayCover 已安裝於 `/Applications/PlayCover.app`**（腳本會直接以其中內建的原版 `PlayTools.framework` 為基底）。
- **已安裝 Xcode Command Line Tools**（編譯腳本需呼叫 `clang` 與 `xcrun`；若尚未安裝請先執行 `xcode-select --install`）。
- **目標遊戲需求**：需支援 120 FPS 設定，且採用 **Metal（`CAMetalLayer`）** 渲染。

---

## 安裝、快速上手與還原

> **⚠️ 執行腳本前請先注意**：
> 1. 請先 **`Cmd + Q` 完全關閉所有執行中的 PlayCover 遊戲**。
> 2. `install_sidecar_120hz.sh` 與 `restore_stock_playtools.sh` 會直接覆蓋 `~/Library/Frameworks/PlayTools.framework`，**不會自動建立備份**，也不會自動檢查 macOS / PlayCover 版本。若你先前裝過自編的 `RemoteTouchBridge` 客製版 `PlayTools.framework`，請先自行備份；執行 `restore_stock_playtools.sh` 會從 `/Applications/PlayCover.app` 複製官方原版覆蓋至 `~/Library/Frameworks/PlayTools.framework`（即使安裝前該目錄下原本沒有 `PlayTools.framework`）。

```bash
git clone https://github.com/kurenaishiu/playcover-120hz-touch-stream.git
cd playcover-120hz-touch-stream

# 編譯並安裝（直接以 /Applications/PlayCover.app 內建原版 PlayTools 為基底動態 re-export，不動遊戲 .app 本體）
./sidecar-120hz/install_sidecar_120hz.sh

# 需要還原成 PlayCover 官方原版 PlayTools.framework 時執行：
./sidecar-120hz/restore_stock_playtools.sh
```

### 快速上手流程（Quick Start）

1. 完全關閉執行中的 PlayCover 遊戲並執行上述安裝腳本。
2. 開啟 macOS **系統設定 → 顯示器** 連接 iPad **Sidecar**（建議關閉 Sidecar 側邊欄與觸控列以減少邊緣誤觸）。
3. 在 PlayCover 啟動器內打開目標遊戲設定，建議**關閉鍵盤映射（`keymapping = false`）**，以直接使用 iPad Sidecar 的原生多指觸控。
4. 啟動遊戲並將視窗拖曳／放大至 iPad 的 Sidecar 螢幕上。
5. 於遊戲內畫面設定切換至 **120 FPS**（或高幀率選項）。

> 註：單開 PlayCover 啟動器本體不會載入 `PlayTools.framework`，只有在透過 PlayCover 開啟 iOS App／遊戲時才會載入。

---

## Sidecar 原生觸控實測來源說明

- **觸控傳遞率並非本 wrapper 提升**：`sidecar_120hz.m` **完全沒有**攔截或修改觸控事件流（正式版刻意移除 `UIApplication.sendEvent:` hook 以縮小接觸面）。高頻多指觸控是由 **macOS + iPadOS 無線 Sidecar（Wi-Fi / AWDL 直連）原生提供**。
- **實測環境與量測數據（macOS 27.0.1 + 無線 Sidecar，當時未紀錄 iPadOS 確切小版本號）**：
  - **獨立 Catalyst（`UIKit`）視窗測試（單指拖曳）**：量測 `touchesMoved` 回呼時間戳間隔中位數為 `8.37–8.41 ms`（`n = 5,731`，`avgCoalescedPerCallback = 1.00`）。註：此處回報的 `p50` 屬於 UIKit 事件送達間隔中位數，並非直接讀取硬體觸控 IC 規格，亦未額外過濾系統 `predictedTouches`。
  - **多指觸控觀察**：同一獨立 Catalyst 測試視窗內可同時穩定接收高達 **5 指**觸控。
  - **對局內臨時診斷測試**：於賽車遊戲實戰對局內量測 `UITouchPhaseMoved` 事件間隔中位數為 `8.18–9.23 ms`。

---

## 運作原理與已知邊界

`sidecar-120hz/` 以輕量級 Objective-C re-export 動態庫包裝原版 `PlayTools.framework`（不需重編 `PlayTools` / `SwordRPC`）：

1. **螢幕高刷新率回報**：Swizzle `UIScreen` 與 `NSScreen` 的 `maximumFramesPerSecond` 回傳 `120`，使遊戲內解鎖 120 FPS 設定選項。
2. **真實 `CADisplayLink` + `CFRunLoopTimer` 相位鎖定補幀**：
   - 建立時直接回傳**原生 `CADisplayLink` 實例**（以輕量 trampoline + `objc_setAssociatedObject` 掛載狀態，並 swizzle `CADisplayLink` 的設定與 `timestamp`／`duration`／`targetTimestamp` 屬性），不再使用自建假 Proxy 物件。
   - **僅於目標幀率 `> 60 Hz`（或未設定 `preferredFramesPerSecond` / `preferredFrameRateRange`）且該 `CADisplayLink` 目前在 ~60Hz 螢幕（週期 `14–20 ms`）實際執行時**，維持原生 60Hz VSync 觸發 **Tick A**，動態量測 macOS `CADisplayLink.timestamp` 至主執行緒喚醒的基底延遲偏移（`baseOffset`），並在當下執行緒的 `CFRunLoop`（`kCFRunLoopCommonModes`）排入容忍度為 `0`（`CFRunLoopTimerSetTolerance(timer, 0)`）的單發 **`CFRunLoopTimer`**，於 **`link.timestamp + baseOffset + realDur / 2`** 觸發 **Tick B**（附 `0.85 × realDur` 超時防重疊保護與 `inFlight` 互斥保護）。
   - 當遊戲**明確將幀率設為 `<= 60 Hz`**（包含偵測到舊版 `frameInterval` 時，因模組回報螢幕上限為 120Hz，會先假設遊戲是以 120Hz 為基準計算並依 `120 / frameInterval` 換算目標幀率，再將底層 `frameInterval` 維持 `1` 避免於 60Hz 顯示器被誤除以倍數掉成半幀），或視窗移至非 60Hz 顯示器（實測刷新週期 `< 14 ms` 或 `> 20 ms`，涵蓋 75Hz、90Hz、120Hz、144Hz 螢幕）時，自動不啟動補幀與抽幀並直通該顯示器原生刷新節奏。
   - 嚴格以 `NSBundle bundleForClass:` 是否屬於主 App 目錄過濾目標，並透過類別名稱子字串比對排除背景監控型 SDK（內建過濾 `*FrameMonitor*` 與 `RMThread*`），避免誤攔 `WebKit`、`UIKit` 或遙測監控 `CADisplayLink` 幹擾主迴圈；同時針對多 link 同週期觸發做 VSync 時槽去重（去重門檻約半週期），確保單一顯示器下 `gVSyncEpoch` 每個 60Hz 週期只推進一格。
3. **主 `CAMetalLayer` 保護與 VSync Epoch 2:1 抽幀（不覆寫 `displaySyncEnabled`）**：
   - 於主執行緒檢查圖層所屬 `UIView` / `UIWindow` 可見性與螢幕原生刷新率，僅針對目前可見的主遊戲 `CAMetalLayer`（尺寸 `>= 600 × 400`）進行抽幀管理。
   - **保留遊戲／系統原始 `displaySyncEnabled`（不攔截 `setDisplaySyncEnabled:`，也不強制寫入 `1`）**：若遊戲依 macOS `CAMetalLayer` 預設開啟硬體 VSync（`displaySync=1`），即可直接沿用原生 60Hz VSync 節奏與送顯平順度；僅在 120Hz 抽幀模式確保 `maximumDrawableCount >= 3`，配合 `presentDrawable` 2:1 抽幀讓被跳過的畫布立即歸還池中，不阻塞 `nextDrawable`。
   - **VSync Epoch 畫布標記與防連送保護**：於 `nextDrawable` 取得 `CAMetalDrawable` 時比對 Tick A 遞增的 `gVSyncEpoch`、防連送旗標與最小間隔（`>= 13.5 ms`，防餓死保底 `22 ms`），將「呈現／跳過」標籤直接貼在該 `drawable` 上，再由 `MTLCommandBuffer.presentDrawable*` 讀取執行 2:1 抽幀（中間偶發掉幀時下一週期會自動校正，不造成永久奇偶反轉）。

### 誠實揭露的已知邊界（使用與審查參考）

- **僅適用 Metal（`CAMetalLayer`）渲染遊戲**：抽幀機制只處理 `CAMetalLayer` 與 `MTLCommandBuffer`，非 Metal 渲染管線的遊戲不在適用範圍內。
- **高刷新率顯示器上的直通程度限制**：在 75Hz／90Hz／120Hz 螢幕上本模組雖會自動停用補幀與 2:1 抽幀，但 `CADisplayLink` 仍由 trampoline 轉呼叫目標，且 `UIScreen` / `NSScreen.maximumFramesPerSecond` 仍全域回傳 `120`。
- **`maximumDrawableCount` 只升不降**：進入 120Hz 模式時會將主圖層的 `maximumDrawableCount` 拉高至至少 `3`，離開 120Hz 模式時不會還原遊戲原本設定（若遊戲原先刻意設為 `2`，之後仍會維持 `3`）。
- **`baseOffset` 與 `gVSyncEpoch` 跨螢幕／跨模式邊界**：`baseOffset` EMA 估計值會在切換顯示器或由 `<= 60 Hz` 模式切入 120Hz 時沿用（向上收斂較慢，若舊值偏低約需 ~1 秒重新爬升收斂）；另外 `gVSyncEpoch` 去重門檻為半週期（`~8.33 ms`），若多螢幕同時存在多個 120Hz link 且相位差大於半週期，仍可能於同一週期推進兩格。
- **針對常見 Unity 遊戲／SDK 的經驗假設**：`frameInterval` 換算假設遊戲是依據我們回報的 120Hz 計算倍數（若某遊戲寫死以 60Hz 為基準設定 `frameInterval = 2` 以求 30 FPS，會被換算成 60 FPS）；遙測 link 過濾亦寫死比對 `*FrameMonitor*` 與 `RMThread*`，其他名稱的第三方監控 SDK 則未涵蓋。
- **跨執行緒渲染佇列之近似限制與呈現語意調整**：由於 Unity 等引擎常於獨立的 Render Thread 呼叫 `nextDrawable`，VSync Epoch 標記屬於高機率對齊 60Hz VSync 節奏而非嚴格跨執行緒證明；此外，2:1 抽幀模式下 `presentDrawable:afterMinimumDuration:` / `atTime:` 會改以即時 `presentDrawable:` 呈現，被跳過的畫布亦不會觸發 `addPresentedHandler:`。
- **被跳過呈現的幀仍會執行完整 GPU 算圖**：2:1 抽幀目的是解開 60Hz `nextDrawable` 排隊阻塞，**不會降低 GPU 算圖負載**。
- **全域套用至所有 PlayCover App**：目前無 Bundle ID 白名單，只要安裝就會對所有 PlayCover 遊戲生效；對反作弊敏感的線上遊戲或不想改動的帳號，建議先以測試帳號確認相容性。

---

## 實測對照數據與診斷日誌（`SIDECAR_120HZ_LOG=1`）

> 預設完全靜默不寫 log；如需於執行遊戲時記錄每 3 秒統計，先完全關閉遊戲，再於終端機透過 `open --env` 啟動該 PlayCover App：
> ```bash
> open --env SIDECAR_120HZ_LOG=1 ~/Library/Containers/io.playcover.PlayCover/Applications/<YourGame>.app
> ```
> 日誌會輸出至 `/tmp/sidecar_120hz.log`（或遊戲容器內的 `tmp/sidecar_120hz.log`）。

以下對照表採集自同一款 120 FPS Unity 賽車手遊對局內之 3 秒視窗 `SIDECAR_120HZ_LOG=1` 實測紀錄：

| 測試架構與模式 | `DISPLAYLINK`（3 秒） | `METAL nextDrawable`（3 秒） | `nextDrawable` 等待 | `displaySync` / 呈現與跳過 |
| :--- | :--- | :--- | :--- | :--- |
| 早期基準：僅 `displaySync=0`（無 2:1 抽幀） | `180` 幀 / **`60.0 Hz`**（`p50=16.66 ms`, `drops=180`） | `180` 幀 / **`60.0 Hz`**（`p50=16.66 ms`） | 受限 Sidecar 60Hz 退還間隔 | `0` / 全部送顯 |
| 原生 60 FPS 模式退場直通（`1920 × 1243`） | `180` 幀 / **`60.0 Hz`**（`p50=16.67 ms`, `drops=0`） | `180` 幀 / **`60.0 Hz`**（`p50=16.53–16.68 ms`） | `avg=0.06–0.09 ms` | **`1`** / `180` 呈現、`0` 跳過 |
| **現行 Sidecar 120Hz 正式版（`1920 × 1243`）** | `360` 幀 / **`120.0 Hz`**（`p50=8.26–8.34 ms`, `min=7.34 / max=9.32 ms`, `drops=0`） | `360` 幀 / **`120.0 Hz`**（`p50=8.19–8.43 ms`） | **`avg=0.02 ms`**（`max=0.03–0.08 ms`） | **`1`** / **`180` 呈現、`180` 跳過** |

> **小提醒**：
> - 啟用 2:1 抽幀時，因為一半 `CAMetalDrawable` 未送顯，Apple 內建 **Metal HUD** 計數器可能停在切換前的舊數值不再更新；要驗證實際主迴圈頻率，請使用上方的 `SIDECAR_120HZ_LOG=1` 指令。
> - 本版不覆寫遊戲的 `displaySyncEnabled` 設定；在預設開啟硬體 VSync（`displaySync=1`）的實測遊戲中可於 Mac 端每 3 秒精準送顯 `180` 幀。若無線 Sidecar 仍感輕微傳輸抖動，改以 **USB-C 有線連接 Sidecar** 可進一步降低無線傳送微頓。

---

## 進階方案：追求視覺真 120Hz？

如果你希望 iPad 螢幕**眼睛看起來也是真正的 120Hz**（而不只是 60Hz Sidecar 輸出），且身邊有支援 **5GHz Channel 149** 的路由器可用，請參閱完整進階指南：

👉 **[docs/sunshine-voidlink-120hz.md](docs/sunshine-voidlink-120hz.md)**（包含 Sunshine 零囤幀 `VTCompressionSession`、DeskPad 120Hz 虛擬螢幕、PlayTools `RemoteTouchBridge` 多指觸控橋、以及 `awdl_guard` 與 5GHz Ch 149 射頻實測。）

---

## 倉庫結構

```text
.
├── README.md                         # 本頁：Sidecar 120Hz 模式（快速方案）與專案總覽
├── LICENSE                           # GPL-3.0
├── THIRD_PARTY_LICENSES.md           # 上游與各模組授權說明
├── docs/
│   └── sunshine-voidlink-120hz.md    # 進階方案：Sunshine + VoidLink + DeskPad 真 120Hz 完整指南
├── sidecar-120hz/
│   ├── sidecar_120hz.m               # Sidecar VSync 相位鎖定 120Hz Re-export 包裝模組
│   ├── install_sidecar_120hz.sh      # 編譯並安裝 Sidecar 120Hz PlayTools
│   └── restore_stock_playtools.sh    # 從 PlayCover.app 還原官方原版 PlayTools
├── patches/                          # 進階方案上游補丁（Sunshine / PlayTools / DeskPad）
│   ├── sunshine-v2026.914.233613.patch
│   ├── playtools-32ec1cc.patch
│   └── deskpad-c3349f0.patch
├── src/                              # 進階方案獨立原始碼（VTDirectEncoder / RemoteTouchBridge）
│   ├── sunshine/
│   │   ├── vt_direct_encoder.h
│   │   └── vt_direct_encoder.cpp
│   └── playtools/
│       └── RemoteTouchBridge.swift
├── tools/
│   └── awdl_guard.c                  # PF_ROUTE 事件驅動 awdl0 抑制工具
└── scripts/                          # 進階方案建置與診斷腳本
    ├── build_playtools.sh
    ├── restore_playtools.sh
    ├── run_sunshine_touch.sh
    └── test_touch_bridge.py
```

---

## 授權條款

`sidecar-120hz/`、`tools/`、`scripts/` 與 Sunshine 補丁採用 **GPL-3.0**（見 [LICENSE](LICENSE)），PlayTools 補丁與 `RemoteTouchBridge` 採用 **AGPL-3.0**，DeskPad 補丁採用 **MIT**；詳情請參閱 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
