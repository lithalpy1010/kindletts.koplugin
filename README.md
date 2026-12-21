# 全文朗讀插件 (`kindletts.koplugin` v1.9.0)

專為 **KOReader（越獄 Kindle、Android 手機、Android 墨水屏閱讀器）** 打造的輕量級純 Lua 雲端全文朗讀（TTS）插件。  
體積僅約 **70 KB**，無需內嵌大型離線語音模型，免 `curl`、在 Android 上零 `fork()` 並直接透過系統內建喇叭或耳機播放，提供接近真人主播的自然跨頁連續聽書體驗。

---

## 核心特色

- **跨平台原生支援（Kindle + Android）**
  - **Android 手機／Android 閱讀器**：透過 LuaJIT FFI + JNI 直接呼叫系統 `android.media.MediaPlayer`（零 `os.execute`／零 `fork()`），直接使用內建喇叭、有線耳機或藍牙裝置播放，無需額外配對藍牙喇叭。
  - **全世代越獄 Kindle**：自動偵測 GStreamer 1.0 / 0.10 FFI（`mixersink` 藍牙 A2DP，支援 Scribe、PW4/5/6、Colorsoft、Oasis、Basic 等）或 ALSA `aplay`（早期內建喇叭／3.5mm 機種），內建藍牙喚醒前置微噪保護，避免吞掉句子開頭 1～2 個字。
- **跨頁完整句子無重複預快取**
  - 智慧還原排版軟換行，只在真實標點處斷句，避免在非標點處異常停頓。
  - 頁尾未結束的句子會自動向下一頁借用剩餘句尾合成完整語句，並在進入下一頁時自動去重，絕不重複朗讀已唸過的字句。
  - 播放當前段落時在背景預先快取後續段落與下一頁內容，實現零空檔順暢銜接。
- **可開關的即時底線標示（逐句 100% 同步）**
  - 採用 KOReader 原生暫時高亮層 `underscore` 底線與 `"ui"` 局部刷新，墨水屏與手機皆清爽無殘影，不影響書本原有劃線與筆記。
  - 開啟時自動切為精準單句模式，唸到哪句就即時在該句下方畫底線（跨頁句翻頁後亦會自動銜接下一頁開頭）；於 **朗讀與翻頁選項 → 朗讀底線標示** 可隨時開關（關閉即恢復段落合併模式）。
- **提前同步翻頁（不落後語音）**
  - 根據 WAV 音檔實際長度、跨頁借字比例與即時播放進度，在語音即將跨入下一頁前提前觸發翻頁並立即讓 UI 重繪，避免文字顯示慢半拍。
- **支援多款主流雲端 TTS 引擎與自動更新語音清單**
  - **Microsoft Azure AI Speech（預設推薦）**：每個月免費額度 50 萬字元 Neural 語音，台灣中文（曉臻、雲哲、曉雨）與中文／粵語／英日多語音質自然。
  - **Google Gemini TTS**：原生支援 `gemini-2.5-flash-preview-tts` 等語音模型與多款自然說書聲線。
  - **OpenAI 相容 TTS API**：支援 OpenAI 官方（`gpt-4o-mini-tts` / `tts-1`）或任何 OpenAI 相容端點（如自架 `companion_server/edge_tts_proxy.py`、Kokoro-FastAPI、Fish-Speech 等）。
  - **自訂 HTTP GET/POST 伺服器**：相容 MultiTTS、Legado TTS Server 等 URL 模板（`{{text}}`、`{{voice}}`、`{{speed}}`）。
  - **熱門前 15 個穩定語音自動同步**：Azure、Gemini 與 OpenAI 相容伺服器均支援自動／手動更新語音角色列表，過濾不穩定的實驗／棄用變體並具備 UTF-8 完整性驗證。
- **完整聽書輔助功能**
  - 支援 EPUB / MOBI / AZW3 / TXT / FB2（CREngine）與 PDF / DjVu（MuPDF），自動跳過空白或純圖片頁，讀至書末自動停止。
  - 語速調整（`0.50x` ～ `2.00x`）、睡眠定時器（15 / 30 / 45 / 60 分鐘或讀完本頁停止）、朗讀防休眠、每本書斷點記憶、手勢與實體鍵快捷動作。

---

## 支援裝置一覽

| 平台／裝置 | 音訊輸出方式 | 網路請求方式 |
|---|---|---|
| **Android 手機 / Android 墨水屏閱讀器**（Boox、Bigme、Meebook、HyRead 等） | 原生 JNI `MediaPlayer`（內建喇叭／耳機／藍牙） | 同進程 LuaSocket + LuaSec（零 `fork()`） |
| **2015–2026 藍牙 Kindle**（Scribe、PW4/5/6、Colorsoft、Oasis 1–3、Basic 10–11） | GStreamer 1.0/0.10 FFI → `mixersink` → 藍牙 A2DP | 背景 LuaJIT + LuaSocket/LuaSec |
| **2009–2016 經典 Kindle**（Kindle 2/3/DX/4/Touch/PW1–3/Voyage） | ALSA `aplay` / GStreamer | 背景 LuaJIT + LuaSocket/LuaSec |
| **Linux 桌面 / 模擬器** | `paplay` / `aplay` / `mpv` / `ffplay` | 背景 LuaJIT + LuaSocket/LuaSec |

---

## 安裝步驟

1. 從 Releases 下載或直接複製本儲存庫中的 `kindletts.koplugin/` 資料夾。
2. 若先前裝過舊版，建議先刪除舊的 `kindletts.koplugin/` 資料夾，再將新版放入 KOReader 插件目錄：
   - **Kindle**：`/mnt/us/koreader/plugins/kindletts.koplugin/`
   - **Android**：`/sdcard/koreader/plugins/kindletts.koplugin/`（或 `/Android/data/org.koreader.launcher/files/plugins/kindletts.koplugin/`）
3. **完整關閉並重新啟動 KOReader**。
4. 打開任一本電子書，點選頂部選單：**工具（扳手圖示） → 全文朗讀**。

---

## 快速設定語音引擎

### 方式一：Microsoft Azure AI Speech（推薦，每月免費 50 萬字元）
1. 至 [Azure Portal](https://portal.azure.com/) 建立 **語音服務（Speech Services）** 資源（選擇 **Free F0** 免費層，區域建議選 `eastasia` 東亞或 `japaneast` 日本東部）。
2. 進入資源的 **金鑰和端點（Keys and Endpoint）**，複製 **金鑰 1（KEY 1）** 與 **位置／區域（Location/Region）**。
3. 在 KOReader 中開啟：**全文朗讀 → TTS 引擎與 API 設定**：
   - 選擇 **引擎：微軟 Azure Speech**
   - 點選 **設定 Azure Speech Key…** 貼上金鑰
   - 點選 **選擇 Azure 區域** 設為與資源相符的區域（例如 `eastasia`）
4. 回到上層點選 **Azure 語音角色** 挑選聲線（預設為台灣女聲 曉臻 `zh-TW-HsiaoChenNeural`），點選 **語音測試** 確認發聲後即可開始朗讀全文。

### 方式二：Google Gemini TTS
1. 至 [Google AI Studio](https://aistudio.google.com/apikey) 建立 API Key。
2. 在 KOReader 中開啟：**全文朗讀 → TTS 引擎與 API 設定**：
   - 選擇 **引擎：Google Gemini TTS**
   - 點選 **設定 Google Gemini API Key…** 貼上金鑰
   - 至 **Gemini 語音角色** 挑選喜歡的聲線（如 `Aoede`、`Kore`、`Puck` 等）

### 方式三：OpenAI 官方或自架相容代理伺服器
- **OpenAI 官方**：於 **TTS 引擎與 API 設定** 切換為 **引擎：OpenAI 相容 API**，API 網址維持預設 `https://api.openai.com/v1/audio/speech`，填入 `sk-...` API Key，並選擇 OpenAI 語音（如 `nova`、`alloy`、`coral`）。
- **免費微軟神經語音區網代理（選用）**：若想在區網電腦／NAS／Termux 免費轉接 Edge TTS，可執行內附的 `companion_server/edge_tts_proxy.py`：
  ```bash
  cd companion_server
  pip install -r requirements.txt
  python3 edge_tts_proxy.py --host 0.0.0.0 --port 5050
  ```
  接著將 OpenAI 相容 API 網址改為 `http://<區網IP>:5050/v1/audio/speech` 即可。

---

## 快捷手勢與實體鍵

插件已註冊以下 KOReader Dispatcher 動作，可於 **設定 → 手勢管理** 自由綁定到螢幕角落點擊或實體翻頁鍵：

- `全文朗讀: 開始 / 暫停`
- `全文朗讀: 停止朗讀`
- `全文朗讀: 開啟朗讀控制面板`
- `全文朗讀: 下一句`
- `全文朗讀: 上一句`

---

## 專案目錄結構

```text
.
├── kindletts.koplugin/          # KOReader 插件主目錄（直接複製至 koreader/plugins/）
│   ├── _meta.lua                # 插件中繼資料與版本號
│   ├── main.lua                 # 主狀態機、跨頁縫合、提前翻頁與選單整合
│   ├── settings.lua             # 設定持久化與預設 Top-15 語音清單
│   ├── voice_catalog.lua        # 動態語音列表自動更新、UTF-8 檢查與 Top-15 過濾
│   ├── text_extractor.lua       # CREngine（EPUB 等）與 MuPDF（PDF/DjVu）文字擷取
│   ├── text_splitter.lua        # UTF-8 中英文智慧斷句、軟換行還原與跨頁去重
│   ├── tts_backends.lua         # Azure / Gemini / OpenAI / Custom HTTP 合成與預取佇列
│   ├── audio_player.lua         # 跨平台非阻塞播放器與 WAV 時長解析
│   ├── android_audio.lua        # Android 原生 JNI MediaPlayer 零 fork 播放器
│   ├── kindle_bt.lua            # 環境診斷與 Kindle LIPC 藍牙控制
│   ├── device_abi.lua           # 裝置架構與音訊類別偵測
│   ├── ui_panel.lua             # 墨水屏友善朗讀控制面板與輸入對話框
│   └── scripts/
│       ├── tts_http_fetch.lua   # LuaSocket/LuaSec HTTPS 客戶端（支援 Azure STS 與 Gemini PCM 轉 WAV）
│       └── kindle_gst_play.lua  # Kindle GStreamer 1.0/0.10 FFI mixersink 播放腳本
├── companion_server/            # 選用：區網 OpenAI 相容 Edge-TTS 代理伺服器
├── tests/
│   └── run_tests.lua            # LuaJIT 自動化單元與整合測試（25 項）
├── LICENSE                      # MIT 授權條款
└── README.md
```

---

## 執行自動化測試

本機安裝 `luajit` 與 `python3` 後，執行以下指令即可驗證所有核心模組（含語法檢查、跨頁去重、提前翻頁、Top-15 語音過濾與 Android 零 fork 保護）：

```bash
luajit tests/run_tests.lua
```

---

## 致謝（Acknowledgments）

- 特別感謝 [@joey5403](https://github.com/joey5403) 所開發的 **[mimo-tts.koplugin](https://github.com/joey5403/mimo-tts.koplugin)**，本插件 v1.9.0 的「**可開關即時底線標示**」設計靈感源自該專案的優異作法：
  - 使用不破壞 CREngine 頁面渲染快取的安全 XPointer API（`getNextVisibleWordEnd`、`getTextFromXPointer`、`getScreenBoxesFromPositions`）定位句子座標，避免觸發整頁重繪。
  - 直接復用 KOReader 內建暫時高亮層 `view.highlight.temp`（`temp_drawer = "underscore"`）搭配 `"ui"` 局部刷新，達成輕量、低殘影的逐句同步底線效果。
- 感謝 **[KOReader](https://github.com/koreader/koreader)** 開源社群打造極具彈性的電子書閱讀器與插件架構。

---

## 授權條款

本專案採用 [MIT License](LICENSE) 釋出。
