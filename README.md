# PlayCover 120Hz Multi-Touch Wireless Streaming Toolkit (macOS → iPad)

將 Mac（Apple Silicon）上透過 **PlayCover** 執行的 iOS 遊戲，以 **原生 120Hz、全螢幕零黑邊、原生多指觸控（非鍵鼠模擬）、極低延遲** 無線串流到 **iPad（VoidLink / Moonlight）** 的完整補丁與工具集，同時保留 Mac 主螢幕獨立作業（不搶視窗焦點、音訊留在本機）。

> **English Summary:** Patches, standalone encoder/touch-bridge sources, and diagnostic tooling to stream PlayCover iOS apps on Apple Silicon macOS to iPad (VoidLink/Moonlight) at true **120Hz** with **native multi-touch pass-through** and **zero-lag VideoToolbox encoding**. Includes real-world RF/AWDL findings explaining why **5GHz Channel 149 (or 44)** is critical for stutter-free wireless 120Hz streaming to iPadOS.

---

## 架構概覽

```text
┌─────────────────────────── Apple Silicon Mac ───────────────────────────┐
│                                                                         │
│  [PlayCover iOS App] ──▶ [PlayTools (Patched)]                          │
│        ▲                      ├─ NSScreen/NSDisplayLink 120Hz 解鎖       │
│        │ PTFakeMetaTouch      └─ RemoteTouchBridge.swift                │
│        │                            ▲ AF_UNIX SOCK_DGRAM (32B 'PTTC')   │
│        ▼                            │                                   │
│  [DeskPad 120Hz Virtual Display]    │                                   │
│        │                            │                                   │
│        ▼                            │                                   │
│  [Sunshine (Patched)]               │                                   │
│   ├─ SCStream (ScreenCaptureKit @ 120fps, zero-copy NV12)               │
│   ├─ vt_direct_encoder (Direct VTCompressionSession, lag=0)             │
│   └─ Multi-touch UDP forwarder ─────┘                                   │
└──────────────┬──────────────────────────────────────────────────────────┘
               │  Wi-Fi (強烈建議 5GHz Channel 149)
               ▼
┌────────────────────────────── iPadOS ───────────────────────────────────┐
│  VoidLink / Moonlight (120 FPS, Custom Resolution, Frame Pacing: Off)   │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 核心元件與突破

### 1. 原生多指觸控橋 (`PlayTools` + `Sunshine`)
- 透過 `AF_UNIX` `SOCK_DGRAM` (`~/Library/Containers/io.playcover.PlayCover/touch_bridge.sock`) 傳送 32-byte `PTTC` 封包。
- 直接注入 `PTFakeMetaTouch`，**完全繞過鍵盤映射與滑鼠游標**：支援真正多指同時按下與瞬間放開（zero release lag），且 **Mac 主螢幕看影片／切換其他視窗時不搶焦點**。

### 2. Mac Catalyst (`UIKitMacHelper`) 120Hz 解鎖 (`PlayTools`)
- iOS App 在 macOS 上透過 `UIKitMacHelper` 執行時，`CADisplay.displays` 只會回報虛擬的 60Hz 螢幕。
- 補丁於 [NSObject+Swizzle.m](patches/playtools-32ec1cc.patch) 改查 AppKit `NSScreen.screens`，在偵測到 `>= 100Hz` 的顯示器（例如 DeskPad 虛擬 120Hz 螢幕）時：
  - Swizzle `-[UIScreen maximumFramesPerSecond]` 回傳 `120`；
  - 將遊戲邏輯的 `+[CADisplayLink displayLinkWithTarget:selector:]` 綁定至 `-[NSScreen displayLinkWithTarget:selector:]` (`_NSDisplayLink`)；
  - 補上 legacy `setPreferredFramesPerSecond:` / `setFrameInterval:` selector 轉發至 `setPreferredFrameRateRange:` 避免 `NSInvalidArgumentException`。

### 3. ScreenCaptureKit + 零囤幀原生 VideoToolbox 編碼器 (`Sunshine`)
- **擷取升級**：將舊版高 CPU 耗用的 `AVCaptureScreenInput` 替換為硬體零拷貝 **`ScreenCaptureKit` (`SCStream`)**（`minimumFrameInterval = kCMTimeZero`、`queueDepth = 8`），實測擷取穩定 **`119.4–119.8 fps`**、回調平均 `0.01–0.02 ms`。
- **解決 FFmpeg `h264_videotoolbox` 隱藏囤幀 Bug**：
  - Sunshine 透過 FFmpeg `libavcodec/videotoolboxenc.c` (`vtenc_q_pop(..., wait=false)`) 在非阻塞模式下會造成內部永久排隊囤幀（manifestation：VoidLink `Host processing latency` 顯示 `-/-/- ms`，日誌大量報錯 `Encoder did not produce IDR frame when requested!`，實際輸出卡在 `~98 FPS`）。
  - 本倉庫新增 [vt_direct_encoder.h](src/sunshine/vt_direct_encoder.h) 與 [vt_direct_encoder.cpp](src/sunshine/vt_direct_encoder.cpp)，直接呼叫 Apple `VTCompressionSession` 同步等待每幀編碼完成（`lag = 0`），並移除 `DeskPad` ICC `CGColorSpace` 附加屬性與 `EnableLowLatencyRateControl`（實測更快）及正確設定長 GOP 避免 30 幀強制 I 幀突波。
  - **Apple M4 實測數據 (`1194×834 @ 120fps`)**：
    - `Rendering FPS`: **`119.95 FPS`**
    - `Host processing latency`: **`3.5 / 8.9 / 7.5 ms`**（原 FFmpeg 路徑為 `-/-/- ms` 或 `16.5+ ms`）
    - `idr` 異常突波：`0`、`lag`: `0`

### 4. `awdl_guard` (`tools/awdl_guard.c`)
- macOS 在非頻道 149/44 的 Wi-Fi 下，`awdl0`（AirDrop / Handoff）會每隔 ~1 秒強迫 Wi-Fi 晶片跳頻，造成 **65–99 ms 週期性延遲尖峰**（單靠 `sleep 1` 的 shell script 壓不住，系統會在數十毫秒內重新拉起）。
- `awdl_guard` 直接監聽 BSD `PF_ROUTE` (`RTM_IFINFO`) 核心路由事件，在 `< 0.1 ms` 內即時抑制 `awdl0`，使 Mac 端 Wi-Fi ping 標準差從 `23.9 ms` 降至 **`1.00 ms`**；按 `Ctrl+C` 即自動復原 `awdl0`，不影響日常 AirDrop 與共用剪貼簿。

---

## ⚠️ 重要實測結論：為什麼一定要用 **5GHz Channel 149**？

如果你在所有參數都最佳化後依然覺得「每 ~1 秒規律微卡一次」，實測證實這是 **Apple AWDL 射頻機制**導致：

| 網路環境 | 5GHz 頻道 | Mac 端延遲 | iPad 端延遲 (`ping`) | 體感 |
|---|---|---|---|---|
| 校園 Wi-Fi（未抑制 AWDL） | Ch 100 | 每 1 秒飆 `98 ms` | 每 1 秒飆 `80+ ms` | 嚴重週期性卡頓 |
| 實驗室分享器（關 iPad 藍牙/定位/AirDrop） | Ch 153 | `2.98 ± 0.68 ms` | 依然每 1 秒飆 **`50–84 ms`** | 無法透過 iPadOS 設定消除 |
| 個人熱點（剛好抽到 Ch 149，未開 `awdl_guard`） | **Ch 149** | `3–4 ms` | 連續區段穩在 **`6.7–11 ms`**（**0 跳頻尖峰**） | **每秒小卡完全消失** |

1. **僅靠壓住 Mac 端不夠**：iPadOS 鎖死系統權限，就算關閉 iPad 的藍牙、AirDrop、定位服務，只要 Wi-Fi 主頻道不是 **Ch 149**（台灣/美規 AWDL 主頻道）或 **Ch 44**（歐規部分機型），iPad 自己仍會每秒跳頻掃描並斷訊 50–84 ms。
2. **學校／公用網路的現實限制**：在無法調整路由器頻道或啟用了 Client Isolation（用戶端隔離）的校園網上，**macOS 原生 Sidecar**（走 Mac ↔ iPad 點對點 AWDL 頻道 149 直連）反而是最穩定的無線方案。
3. **自宅／宿舍推薦配置**：使用一台可手動鎖定 **5GHz Channel 149** 的專用分享器（**不建議用手機熱點長期串流**，手機熱點每 10~20 秒會有背景掃描造成數秒級大卡頓），即可發揮本專案 **120Hz + 原生多指觸控 + 7.5 ms 主機延遲** 的完整實力。

---

## 倉庫結構

```text
.
├── README.md
├── LICENSE                         # GPL-3.0
├── THIRD_PARTY_LICENSES.md         # 上游版本與授權說明
├── patches/
│   ├── sunshine-v2026.914.233613.patch
│   ├── playtools-32ec1cc.patch
│   └── deskpad-c3349f0.patch
├── src/
│   ├── sunshine/
│   │   ├── vt_direct_encoder.h     # 原生零囤幀 VideoToolbox 編碼器標頭檔
│   │   └── vt_direct_encoder.cpp   # 原生零囤幀 VideoToolbox 編碼器實作
│   └── playtools/
│       └── RemoteTouchBridge.swift # AF_UNIX SOCK_DGRAM 多指觸控接收與注入
├── tools/
│   └── awdl_guard.c                # PF_ROUTE 事件驅動 awdl0 抑制工具
├── scripts/
│   ├── build_playtools.sh          # swiftc + clang + vtool 建置 PlayTools.framework
│   ├── restore_playtools.sh        # 一鍵還原原版 PlayTools.framework
│   ├── run_sunshine_touch.sh       # 啟動自編譯 Sunshine wrapper
│   └── test_touch_bridge.py        # 觸控橋雙指發包冒煙測試
└── sidecar-120hz/
    ├── sidecar_120hz.m             # Sidecar VSync 相位鎖定 120Hz Re-export 包裝模組（<=60 原生 VSync / 120 抽幀呈現）
    ├── install_sidecar_120hz.sh    # 一鍵編譯並安裝 Sidecar 120Hz PlayTools
    └── restore_stock_playtools.sh  # 一鍵從 PlayCover.app 還原官方原版 PlayTools
```

---

## 建置與使用方式

### 1. 取得上游專案並套用 Patch

以下指令請在**本倉庫根目錄**執行：

```bash
mkdir -p upstream

# Sunshine (base: v2026.914.233613 / 63d35f7)
git clone --depth 1 --branch v2026.914.233613 https://github.com/LizardByte/Sunshine.git upstream/Sunshine
git -C upstream/Sunshine apply "$PWD/patches/sunshine-v2026.914.233613.patch"

# PlayTools (base: 32ec1cc) + SwordRPC dependency
git clone https://github.com/PlayCover/PlayTools.git upstream/PlayTools
git -C upstream/PlayTools checkout 32ec1cc
git -C upstream/PlayTools apply "$PWD/patches/playtools-32ec1cc.patch"

# DeskPad (base: c3349f0)
git clone https://github.com/Stengo/DeskPad.git upstream/DeskPad
git -C upstream/DeskPad checkout c3349f0
git -C upstream/DeskPad apply "$PWD/patches/deskpad-c3349f0.patch"
```

### 2. 編譯各元件

- **Sunshine**：請先依 Sunshine 官方 macOS 文件配置好 CMake 依賴（FFmpeg / Boost / etc.），再編譯目標 binary：
  ```bash
  cmake -B upstream/Sunshine/build -S upstream/Sunshine
  cmake --build upstream/Sunshine/build --target sunshine -j 8
  codesign --force --sign - upstream/Sunshine/build/sunshine
  ```
- **DeskPad**：用 Xcode 開啟 `upstream/DeskPad/DeskPad.xcodeproj` 建置成 `DeskPad.app`（內含 2388×1668 / 1194×834 @ 120Hz HiDPI 模式）。
- **PlayTools**：先備份原版 `cp -a ~/Library/Frameworks/PlayTools.framework ./PlayTools.framework.orig`，準備好 SwiftPM 預編譯好的 `SwordRPC`（`Atomics`），執行：
  ```bash
  ./scripts/build_playtools.sh
  cp -a ./build_pt/PlayTools.framework ~/Library/Frameworks/PlayTools.framework
  ```
  > 註：請**勿**重新簽名或修改 PlayCover 內的遊戲 `.app` 本體，僅替換 `~/Library/Frameworks/PlayTools.framework` 即可保留原有登入狀態與一秒還原能力（`./scripts/restore_playtools.sh`）。
- **awdl_guard**：
  ```bash
  clang -O2 -Wall -Wextra -o awdl_guard tools/awdl_guard.c
  ```

### 3. 串流設定、執行與診斷

- **PlayCover App 設定**：
  - 關閉鍵盤映射（`keymapping = false`，避免攔截或干擾原生觸控）。
  - 視窗解析度設為 `1194 × 834`，`customScaler = 2`（對應 2x HiDPI 渲染與 iPad 11 吋比例）。
- **查詢 DeskPad 螢幕編號並設定 `~/.config/sunshine/sunshine.conf`**：
  先啟動 DeskPad（作為副螢幕，不須設為主螢幕），再執行以下指令查詢 `DeskPad Display` 的螢幕編號（`id=<編號>`）：
  ```bash
  swift -e 'import AppKit; for s in NSScreen.screens { let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0; print("id=\(id) name=\(s.localizedName) size=\(Int(s.frame.width))x\(Int(s.frame.height)) hz=\(s.maximumFramesPerSecond)") }'
  ```
  > 註：每次重新啟動 DeskPad 後螢幕編號可能會變動，若無法擷取請重新查詢並更新 `output_name`。

  接著於 `~/.config/sunshine/sunshine.conf` 填入：
  ```ini
  output_name = <DeskPad 螢幕編號>
  stream_audio = disabled
  fec_percentage = 20
  ```
- **啟動遊戲與 Sunshine**：
  開啟遊戲後將視窗拖至 DeskPad 螢幕（遊戲內切換為 `120 FPS`），接著啟動 Sunshine：
  ```bash
  # 可選：若要開啟 SCK / VT-DIRECT 5 秒統計輸出
  export SUNSHINE_STATS_LOG="$PWD/sck_stats.log"
  ./scripts/run_sunshine_touch.sh
  ```
- **AWDL 抗干擾（非 5GHz Channel 149 環境）**：
  若無法固定 5GHz Channel 149，可另開終端機執行：
  ```bash
  sudo ./awdl_guard
  ```
- **PlayTools 診斷（可選）**：
  若要開啟 PlayTools 120Hz DisplayLink 診斷 log：
  ```bash
  PLAYTOOLS_FPS_DIAG=1
  ```
- **VoidLink (iPad) 推薦設定**：
  - 解析度：`1194 × 834` 或 `1280 × 894`（符合 iPad 11 吋比例、零黑邊，確保單幀編碼維持 `< 8.33 ms`）
  - 幀率：`120 FPS`
  - 編碼：`H.264`
  - 影格步調（Frame Pacing）：`關閉`（最低延遲）
  - 啟用子母畫面（PiP）：`關閉`
- **關閉順序提醒**：
  > 結束遊玩時，請**先用 `Cmd + Q` 關閉遊戲，再關閉 DeskPad**；若先關閉 DeskPad，綁定在該虛擬 `NSScreen` 上的 120Hz `_NSDisplayLink` 會因顯示器消失而導致遊戲畫面與輸入迴圈卡住。

---

## 替代方案：Sidecar 120Hz 物理／觸控模式（`sidecar-120hz/`）

若現場沒有可鎖定 5GHz Channel 149 的路由器、只能使用 **macOS 原生 Sidecar**，可使用此輕量級 re-export 包裝層（不須重編完整 PlayTools / SwordRPC 或啟動 Sunshine）：

> **定位說明**：Sidecar 模式**不改變** Sidecar 60Hz 的螢幕顯示上限，而是讓支援高幀率 `CADisplayLink` 回呼的遊戲以約 **120 Hz** 更新主迴圈，再透過 **2:1 呈現抽幀**輸出至 60Hz Sidecar；在支援 120 FPS 回呼的 Unity 賽車手遊實測中可改善輸入與轉向反應，但實際物理更新率與畫面流暢度仍依各遊戲引擎實作而定。

- **系統環境與觸控來源說明**：
  - **Sidecar 原生 ~115–120 Hz 多指觸控是 macOS + iPadOS 原生提供，並非本 wrapper 攔截或提升的結果**（正式版 `sidecar_120hz.m` 刻意不掛載 `UIApplication.sendEvent:` 觸控攔截，以維持最小 Hook 接觸面）。
  - 於 **Apple Silicon + macOS 27.0.1** 實測確認 Sidecar 原生會直通多指 `UITouch` 進 UIKit 視窗：獨立 Catalyst `UIKit` 測試視窗量測 `touchesMoved` 間隔中位數 **`8.37–8.41 ms`（~119 Hz，`n = 5,731`，`maxFingers = 5`）**；另以臨時對局 log 量測遊戲內 `UITouchPhaseMoved` 為 **`108–122 Hz`（`p50 = 8.18–9.23 ms`）**。若使用較舊版本 macOS 且 Sidecar 不支援手指多點觸控，請改用本倉庫主方案（Sunshine + VoidLink + `RemoteTouchBridge`）。
- **技術實作與邊界條件**：
  - **雙模 `CADisplayLink` 與明確幀率條件**：將 `UIScreen` / `NSScreen.maximumFramesPerSecond` 回報為 `120`。當遊戲**明確將目標幀率設為 `<= 60 Hz`** 時直接走系統原生 `CADisplayLink` VSync；若未指定（預設 `0`）或請求 `> 60 Hz`，則將 120Hz 引用計數加一並啟用高幀率驅動（若偵測到目前螢幕原生刷新率已達 `>= ~95 Hz`，例如實體 120Hz 螢幕或 DeskPad，則自動直通不介入）。
  - **VSync 相位鎖定 120Hz 排程**：不同於自由運行計時器容易相對於 60Hz VSync 漂移產生 judder，120Hz 模式下會保留系統 `CADisplayLink` 於每個真實 60Hz VSync 觸發 **Tick A**，並安排單發高精度計時器於 **`+duration/2`（+8.33 ms）** 中點觸發 **Tick B**（附逾時保護與 `inFlight` 防重入旗標）。
  - **目標圖層識別與 2:1 呈現抽幀**：僅針對符合「像素面積最大且 `>= 600 × 400`」的遊戲主 `CAMetalLayer` 於 120Hz 模式啟用中關閉 `displaySyncEnabled`（其他小圖層／影片／UI 不強制關閉），並對該主圖層的 `MTLCommandBuffer.presentDrawable*` 做奇／偶幀 2:1 抽幀。注意：**被跳過呈現的偶數幀仍會執行完整 GPU 算圖**（此設計是為釋放 drawable pool 免於在 `nextDrawable` 被 60Hz WindowServer 阻塞，而非節省 GPU 負載）；此外，若遊戲內有特殊自訂離屏或多視窗 Metal 結構，主圖層啟發式識別仍可能需要針對該 App 調整。
- **對照實測數據（以 `SIDECAR_120HZ_LOG=1` 記錄 3 秒視窗）**：

| 模式 | `DISPLAYLINK` 實測（3 秒） | `METAL nextDrawable` 實測（3 秒） | `nextDrawable` 平均等待 | 呈現 / 跳過 |
| :--- | :--- | :--- | :--- | :--- |
| 僅 `displaySync=0`（無 2:1 抽幀） | `180` 幀 / **`60.0 Hz`** (`p50=16.66 ms`, `drops=180`) | `180` 幀 / **`60.0 Hz`** (`p50=16.66 ms`) | 卡在 60Hz 退還間隔 | 全部送顯 |
| 啟用 2:1 `presentDrawable` 抽幀 | `360` 幀 / **`120.0 Hz`** (`p50=8.31–8.33 ms`, `drops=0`, `repaintAvg=2.45 ms`) | `360` 幀 / **`120.0 Hz`** (`p50=8.27–8.34 ms`) | **`0.01–0.02 ms`** | `180` / `180` |

  > 註：對比組為同一套 120Hz 計時器＋`displaySync=0` 啟用前後之對局 3 秒視窗日誌，顯示 2:1 抽幀確實消除了 `nextDrawable` 被 Sidecar 60Hz 退還節奏卡死的現象；不過因為偶數幀被抽掉，Apple Metal HUD 只看得到送顯次數而可能停止刷新在切換前的舊數值，驗證實際主迴圈頻率請使用 `SIDECAR_120HZ_LOG=1`。
- **一鍵安裝與還原**：
  ```bash
  # 編譯並安裝（直接從 PlayCover.app 複製原版為基底 re-export，不動遊戲 .app）
  ./sidecar-120hz/install_sidecar_120hz.sh

  # 一鍵還原回官方原版 PlayTools.framework
  ./sidecar-120hz/restore_stock_playtools.sh
  ```
- **診斷與注意事項**：
  - 預設完全靜默零 log；若需記錄 `[DISPLAYLINK]` / `[METAL]` 統計（會寫入 `/tmp/sidecar_120hz.log` 或容器 `tmp/sidecar_120hz.log`），可於啟動環境加上 `SIDECAR_120HZ_LOG=1`。
  - 此模式會在遊戲進程內攔截 `CADisplayLink` 驅動 120Hz 迴圈，對反作弊較敏感的線上遊戲建議先以測試帳號確認相容性。

---

## 授權條款

本倉庫整合與發佈遵循上游授權規範：Sunshine 補丁與相關工具採用 **GPL-3.0**（見 [LICENSE](LICENSE)），PlayTools 補丁採用 **AGPL-3.0**，DeskPad 補丁採用 **MIT**；詳情請參閱 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
