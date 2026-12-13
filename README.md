# PlayCover 120Hz Touch Streaming Toolkit (macOS → iPad)

為 Apple Silicon Mac 上透過 **PlayCover** 執行的 iOS 遊戲解除 **120Hz 主迴圈與多指觸控串流** 工具集。

針對不同網路與顯示需求，本倉庫提供兩種方案：

| 方案 | 適合情境 | 螢幕視覺 | 遊戲主迴圈 | 觸控來源 | 安裝複雜度 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **預設推薦：`sidecar-120hz/`**（本頁） | 校園網／公用網／無專用路由器，直接用 macOS **Sidecar** | **60 Hz**（受限 Sidecar 硬體上限） | 支援高幀率 `CADisplayLink` 之遊戲可達約 **120 Hz** | macOS + Sidecar 原生直通（不需外掛橋接） | **1 行指令（~2 秒）** |
| **進階完整方案：[Sunshine + VoidLink + DeskPad](docs/sunshine-voidlink-120hz.md)** | 家中或宿舍備有可鎖 **5GHz Channel 149** 的專用分享器（或舊版 macOS Sidecar 無多指觸控） | **真 120 Hz** | **真 120 Hz**（綁定 120Hz 虛擬螢幕） | `RemoteTouchBridge` 原生多指注入 | 需自編 Sunshine / DeskPad / PlayTools |

> **定位說明**：Sidecar 模式**不改變** Sidecar 60Hz 的顯示上限，而是讓支援高幀率 `CADisplayLink` 回呼的遊戲以約 **120 Hz** 更新主迴圈，再透過 **2:1 呈現抽幀**將畫面輸出至 60Hz Sidecar；在實測的 120 FPS Unity 賽車手遊中可明顯改善操作與轉向跟手度，但是否每個遊戲都能獲得完整 120Hz 物理更新，以及高幀率下的畫面流暢度表現，皆依各遊戲引擎實作而定。

---

## 快速安裝與還原（`sidecar-120hz/`）

> **⚠️ 執行腳本前請先注意**：
> 1. 請先 **`Cmd + Q` 完全關閉所有執行中的 PlayCover 遊戲**。
> 2. `install_sidecar_120hz.sh` 與 `restore_stock_playtools.sh` 會直接覆蓋 `~/Library/Frameworks/PlayTools.framework`，**不會自動建立備份**，也不會自動檢查 macOS / PlayCover 版本。若你先前裝過自編的 `RemoteTouchBridge` 客製版 `PlayTools.framework`，請先自行備份；執行 `restore_stock_playtools.sh` 會從 `/Applications/PlayCover.app` 還原為官方原版。

```bash
git clone https://github.com/kurenaishiu/playcover-120hz-touch-stream.git
cd playcover-120hz-touch-stream

# 一鍵編譯並安裝（直接以 /Applications/PlayCover.app 內建原版 PlayTools 為基底動態 re-export，不動遊戲 .app 本體）
./sidecar-120hz/install_sidecar_120hz.sh

# 需要還原成 PlayCover 官方原版 PlayTools.framework 時執行：
./sidecar-120hz/restore_stock_playtools.sh
```

> 安裝完成後只要重開遊戲即可套用（單開 PlayCover 啟動器本體不會載入 `PlayTools.framework`）；建議**在 PlayCover 內為該遊戲關閉鍵盤映射（`keymapping = false`）**，以直接使用 iPad Sidecar 的多指觸控。

---

## 系統環境與 Sidecar 觸控來源說明

- **觸控採樣率並非本 wrapper 提升**：`sidecar_120hz.m` **完全沒有**攔截或修改觸控事件流（正式版刻意移除 `UIApplication.sendEvent:` hook 以縮小接觸面）。~115–120 Hz 多指觸控是由 **macOS + iPadOS 無線 Sidecar（Wi-Fi / AWDL 直連）原生提供**。
- **實測環境與量測方式**：
  - 測試主機環境為 **Apple Silicon + macOS 27.0.1 + 無線 Sidecar**（當時未紀錄 iPadOS 確切小版本號）。
  - **獨立 Catalyst（`UIKit`）視窗測試**：量測單指拖曳回呼 `touchesMoved` 的時間戳間隔中位數為 `8.37–8.41 ms`（`n = 5,731`，`avgCoalescedPerCallback = 1.00`，最高同時 5 指）。註：此處回報的 `p50` 屬於 UIKit 事件送達間隔中位數，並非直接讀取硬體觸控 IC 規格，亦未額外過濾系統 `predictedTouches`。
  - **對局內臨時診斷測試**：量測遊戲內收到的 `UITouchPhaseMoved` 事件間隔中位數為 `8.18–9.23 ms`。
- **舊版 macOS 注意事項**：較舊版本的 macOS Sidecar 若不支援直接將手指多點觸控轉發進 PlayCover / UIKit 視窗（手指點擊無反應），請改用進階方案 [Sunshine + VoidLink + DeskPad](docs/sunshine-voidlink-120hz.md)。

---

## 運作原理與已知限制

`sidecar-120hz/` 以輕量級 Objective-C re-export 動態庫包裝原版 `PlayTools.framework`（不需重編 `PlayTools` / `SwordRPC`）：

1. **螢幕高刷新率回報**：Swizzle `UIScreen` 與 `NSScreen` 的 `maximumFramesPerSecond` 無條件回傳 `120`，使遊戲內解鎖 120 FPS 設定選項。
2. **`CADisplayLink` 雙模與 VSync 相位鎖定**：
   - 當遊戲**明確將目標幀率設為 `<= 60 Hz`** 時，維持走系統原生 `CADisplayLink` VSync；若未指定目標幀率（預設 `0`）或請求 `> 60 Hz`，則加入 `gActive120LinkCount` 引用計數並進入高幀率排程。
   - **VSync 相位鎖定（`> 60 Hz`）**：保留真實 60Hz `CADisplayLink` 在每個硬體 VSync 觸發 **Tick A**，並安排單發高精度計時器於中點（`+duration/2`，即 `+8.33 ms`）觸發 **Tick B**；若偵測到目前所在顯示器原生刷新率已達 `>= ~95 Hz`（`duration <= 10.5 ms`，例如真 120Hz 外接螢幕或 DeskPad），則自動退場直通不補幀、不抽幀。
   - 嚴格以 `NSBundle bundleForClass:` 是否屬於主 App 目錄過濾目標，避免誤攔 `WebKit`、`UIKit` 等系統內部 `CADisplayLink`。
3. **`CAMetalLayer` 與 2:1 呈現抽幀**：
   - 僅於偵測為主圖層（目前所見像素面積最大且 `>= 600 × 400` 的 `CAMetalLayer`）且 120Hz 模式啟用時，關閉 `displaySyncEnabled` 並對 `MTLCommandBuffer.presentDrawable*` 做 2:1 奇／偶幀抽幀（只呈現一半給 60Hz Sidecar，避免 `nextDrawable` 在 60Hz WindowServer 畫布池排隊卡死）。

### 誠實揭露的已知邊界（使用與審查參考）

- **抽幀奇偶相位於極端卡頓時可能反轉**：目前 `presentDrawable*` 以全域計數器奇偶交替，並未逐幀綁定 Tick A / Tick B 身分；若單幀掉幀或多出一個 command buffer，呈現奇偶可能偏移半幀直到該局結束重切幀率。此外，120Hz 模式下 `presentDrawable:afterMinimumDuration:` / `atTime:` 會改以即時 `presentDrawable:` 呈現，被跳過的畫布亦不會觸發 `addPresentedHandler:`。
- **被跳過呈現的偶數幀仍會執行完整 GPU 算圖**：2:1 抽幀目的是解開 60Hz `nextDrawable` 排隊阻塞，**不會降低 GPU 算圖負載**。
- **不建議混合多目標幀率或非 60/120Hz 螢幕**：2× 中點補幀邏輯是針對 60Hz Sidecar ＋ 120Hz 遊戲設計；若遊戲請求 90Hz 仍會按預設兩倍／120Hz 處理。
- **Proxy 非真 `CADisplayLink` 子類別**：僅覆寫 `isKindOfClass:`，若遊戲以 `isMemberOfClass:` 或自訂未實作 selector 檢查則可能不相容；另主 Metal 圖層以最大像素面積猜測、非多視窗精確匹配，若遊戲開啟大型疊層或離屏 Metal 視圖且尺寸大於等於主畫面，可能發生誤判。
- **全域套用至所有 PlayCover App**：目前無 Bundle ID 白名單，只要安裝就會對所有 PlayCover 遊戲生效；對反作弊敏感的線上遊戲或不想改動的帳號，建議先以測試帳號確認相容性。

---

## 實測對照數據（`SIDECAR_120HZ_LOG=1`）

> 預設完全靜默不寫 log；執行遊戲前設定環境變數 `SIDECAR_120HZ_LOG=1`，即可於 `/tmp/sidecar_120hz.log`（或容器內 `tmp/sidecar_120hz.log`）查看每 3 秒統計。

以下對照表採集自**初版自由運行 120Hz 計時器實作（於 VSync 相位鎖定重構 `1e76be2` 之前）**同一款 120 FPS 賽車遊戲對局內之 3 秒視窗 log，用以驗證「2:1 `presentDrawable` 抽幀是否真的解除 `nextDrawable` 的 60Hz 阻塞」：

| 測試版本（重構前對照實測） | `DISPLAYLINK`（3 秒） | `METAL nextDrawable`（3 秒） | `nextDrawable` 等待 | 呈現 / 跳過 |
| :--- | :--- | :--- | :--- | :--- |
| 僅 `displaySync=0`（無 2:1 抽幀） | `180` 幀 / **`60.0 Hz`**（`p50=16.66 ms`, `drops=180`） | `180` 幀 / **`60.0 Hz`**（`p50=16.66 ms`） | 受限 Sidecar 60Hz 退還間隔 | 全部送顯 |
| 加上 2:1 `presentDrawable` 抽幀 | `360` 幀 / **`120.0 Hz`**（`p50=8.31–8.33 ms`, `drops=0`, `repaintAvg=2.45 ms`） | `360` 幀 / **`120.0 Hz`**（`p50=8.27–8.34 ms`） | **`0.01–0.02 ms`** | `180` / `180` |

> 註：啟用 2:1 抽幀時，因為一半 `CAMetalDrawable` 未送顯，Apple 內建 **Metal HUD** 計數器可能停在切換前的舊數值不再更新；要驗證實際主迴圈頻率，請直接啟用 `SIDECAR_120HZ_LOG=1` 看 log。

---

## 進階方案：追求視覺真 120Hz？

如果你希望 iPad 螢幕**眼睛看起來也是真正的 120Hz**（而不只是 60Hz Sidecar 輸出），且身邊有支援 **5GHz Channel 149** 的路由器可用，請參閱完整進階指南：

👉 **[docs/sunshine-voidlink-120hz.md](docs/sunshine-voidlink-120hz.md)**（包含 Sunshine 零囤幀 `VTCompressionSession`、DeskPad 120Hz 虛擬螢幕、PlayTools `RemoteTouchBridge` 多指觸控橋、以及 `awdl_guard` 與 5GHz Ch 149 射頻實測。）

---

## 倉庫結構

```text
.
├── README.md                         # 本頁：Sidecar 120Hz 模式（預設推薦）與專案總覽
├── LICENSE                           # GPL-3.0
├── THIRD_PARTY_LICENSES.md           # 上游與各模組授權說明
├── docs/
│   └── sunshine-voidlink-120hz.md    # 進階方案：Sunshine + VoidLink + DeskPad 真 120Hz 完整指南
├── sidecar-120hz/
│   ├── sidecar_120hz.m               # Sidecar VSync 相位鎖定 120Hz Re-export 包裝模組
│   ├── install_sidecar_120hz.sh      # 一鍵編譯並安裝 Sidecar 120Hz PlayTools
│   └── restore_stock_playtools.sh    # 一鍵從 PlayCover.app 還原官方原版 PlayTools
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
