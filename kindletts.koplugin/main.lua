-- KindleTTS: Full-Book Text-to-Speech Plugin for Kindle & Android KOReader
-- Features:
--   * Full-book continuous reading across EPUB/MOBI/AZW3/TXT/FB2/PDF/DjVu
--   * UTF-8 safe CJK + English sentence splitting & cross-page complete-sentence stitching (zero repetition)
--   * Non-blocking look-ahead synthesis & disk cache (background worker on Kindle, zero-fork in-process on Android)
--   * Proactive early visual page-turn synced with cross-page voice playback
--   * Cloud TTS engines (Azure Speech, Google Gemini TTS, OpenAI-compatible API, Custom HTTP)
--   * Auto-updating dynamic Top-15 voice lists for Azure, Gemini, and OpenAI-compatible servers
--   * Native Android MediaPlayer (built-in speaker/headphones/BT) + Kindle GStreamer mixersink / ALSA
--   * Sleep timer, standby prevention, per-book progress resume, gesture actions

local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local Screen = Device.screen

local Settings = require("settings")
local TextExtractor = require("text_extractor")
local TextSplitter = require("text_splitter")
local TTSBackends = require("tts_backends")
local AudioPlayer = require("audio_player")
local KindleBT = require("kindle_bt")
local UIPanel = require("ui_panel")
local VoiceCatalog = require("voice_catalog")

local KindleTTS = WidgetContainer:extend{
    name = "kindletts",
    is_doc_only = true,
}

local POLL_INTERVAL_SEC = 0.05
local PAGE_TURN_DELAY_SEC = 0.20
local FAST_PREFETCH_TURN_DELAY_SEC = 0.01
local BT_WARM_WINDOW_SEC = 2.0
local VISUAL_TURN_LEAD_MS = 450

local function nowSeconds()
    local ok, sock = pcall(require, "socket")
    if ok and sock and type(sock.gettime) == "function" then
        return sock.gettime()
    end
    return os.time()
end

function KindleTTS:init()
    self.plugin_dir = self.path or (DataStorage:getDataDir() .. "/plugins/kindletts.koplugin")
    self.cache_dir = DataStorage:getDataDir() .. "/cache/kindletts"
    self.settings_file = DataStorage:getSettingsDir() .. "/kindletts.lua"

    local store = LuaSettings:open(self.settings_file)
    self.settings = Settings:new(store)

    local is_kindle = false
    if Device and type(Device.isKindle) == "function" then
        local ok, res = pcall(Device.isKindle, Device)
        if ok then is_kindle = res and true or false end
    end
    self.is_kindle = is_kindle

    local is_android = false
    if Device and type(Device.isAndroid) == "function" then
        local ok, res = pcall(Device.isAndroid, Device)
        if ok then is_android = res and true or false end
    end
    if not is_android then
        local ok_a, mod_a = pcall(require, "android")
        if ok_a and type(mod_a) == "table" and mod_a.app and mod_a.app.activity and mod_a.app.activity.vm ~= nil then
            is_android = true
        end
    end
    self.is_android = is_android

    self.tts = TTSBackends:new{
        plugin_dir = self.plugin_dir,
        cache_dir = self.cache_dir,
        is_android = self.is_android,
    }
    self.player = AudioPlayer:new{
        plugin_dir = self.plugin_dir,
        cache_dir = self.cache_dir,
        is_kindle = self.is_kindle,
        is_android = self.is_android,
    }

    -- Runtime playback state machine:
    -- "idle" | "synthesizing" | "playing" | "paused" | "turning_page"
    self.state = "idle"
    self.sentences = {}
    self.sentence_idx = 0
    self.current_job = nil
    self.consecutive_empty_pages = 0
    self.sleep_deadline = nil
    self.standby_prevented = false
    self.poll_task = nil
    self.page_turn_task = nil
    self.voice_sync_task = nil
    self.pages_read_count = 0
    self.bt_warm_until = nil
    self.prefetched_page = nil
    self.playing_poll_count = 0

    -- Cross-page deduplication, early visual page-turn & optional underline tracking
    self.page_consumed_prefix = {}
    self.last_spoken_page = nil
    self.last_spoken_text = nil
    self.current_page_full_text = nil
    self.speaking_page = nil
    self.current_page_borrowed_text = ""
    self.current_page_borrowed_len = 0
    self.current_page_last_visible_ratio = 1.0
    self.early_flip_at_ms = nil
    self.early_flipped_to_page = nil
    self.underline_cursor = 1
    self._underlined_page = nil
    self._saved_temp_drawer = nil
    self._turning_page = false

    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:scheduleAutoVoiceSync()
end

function KindleTTS:onDispatcherRegisterActions()
    Dispatcher:registerAction("kindletts_toggle", {
        category = "none",
        event = "KindleTTSToggle",
        title = _("全文朗讀: 開始 / 暫停"),
        reader = true,
    })
    Dispatcher:registerAction("kindletts_stop", {
        category = "none",
        event = "KindleTTSStop",
        title = _("全文朗讀: 停止朗讀"),
        reader = true,
    })
    Dispatcher:registerAction("kindletts_panel", {
        category = "none",
        event = "KindleTTSPanel",
        title = _("全文朗讀: 開啟朗讀控制面板"),
        reader = true,
    })
    Dispatcher:registerAction("kindletts_next", {
        category = "none",
        event = "KindleTTSNextSentence",
        title = _("全文朗讀: 下一句"),
        reader = true,
    })
    Dispatcher:registerAction("kindletts_prev", {
        category = "none",
        event = "KindleTTSPrevSentence",
        title = _("全文朗讀: 上一句"),
        reader = true,
    })
end

function KindleTTS:onKindleTTSToggle()
    self:togglePlayPause()
    return true
end

function KindleTTS:onKindleTTSStop()
    self:stopReading(true)
    return true
end

function KindleTTS:onKindleTTSPanel()
    UIPanel.showControlPanel(self)
    return true
end

function KindleTTS:onKindleTTSNextSentence()
    self:nextSentence()
    return true
end

function KindleTTS:onKindleTTSPrevSentence()
    self:prevSentence()
    return true
end

-- ============================================================================
-- Dynamic Auto-Updating Voice Catalog
-- ============================================================================

function KindleTTS:isOnlineQuiet()
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and type(NetworkMgr.isOnline) == "function" then
        local ok_on, online = pcall(NetworkMgr.isOnline, NetworkMgr)
        if ok_on then
            return online and true or false
        end
    end
    return false
end

function KindleTTS:syncVoiceCatalog(provider, silent)
    local ok, msg = VoiceCatalog.syncProvider(provider, self.settings, {
        plugin_dir = self.plugin_dir,
        cache_dir = self.cache_dir,
        is_android = self.is_android,
    })
    if not silent then
        UIPanel.showToast(tostring(msg), ok and 3 or 4)
    elseif not ok then
        logger.dbg("KindleTTS: background voice catalog sync skipped:", provider, msg)
    else
        logger.info("KindleTTS: background voice catalog updated:", provider, msg)
    end
    return ok, msg
end

function KindleTTS:scheduleAutoVoiceSync()
    if self.voice_sync_task then
        UIManager:unschedule(self.voice_sync_task)
        self.voice_sync_task = nil
    end
    local provider = self.settings:get("backend")
    if provider ~= "azure" and provider ~= "gemini" and provider ~= "openai" then
        return
    end
    if not VoiceCatalog.needsAutoRefresh(provider, self.settings) then
        return
    end
    self.voice_sync_task = function()
        self.voice_sync_task = nil
        if self:isOnlineQuiet() then
            self:syncVoiceCatalog(provider, true)
        end
    end
    UIManager:scheduleIn(2.5, self.voice_sync_task)
end

-- ============================================================================
-- Standby & Sleep Timer Management
-- ============================================================================

function KindleTTS:setStandbyPrevented(prevent)
    if prevent and not self.standby_prevented then
        if self.settings:get("prevent_standby") then
            pcall(function() UIManager:preventStandby() end)
            self.standby_prevented = true
        end
    elseif (not prevent) and self.standby_prevented then
        pcall(function() UIManager:allowStandby() end)
        self.standby_prevented = false
    end
end

function KindleTTS:armSleepTimer(minutes)
    minutes = tonumber(minutes) or 0
    self.settings:set("sleep_timer_minutes", minutes)
    if minutes > 0 then
        self.sleep_deadline = os.time() + minutes * 60
    else
        self.sleep_deadline = nil
    end
end

function KindleTTS:cycleSleepTimer()
    local cur = tonumber(self.settings:get("sleep_timer_minutes")) or 0
    local options = { 0, 15, 30, 45, 60 }
    local next_val = options[1]
    for i, v in ipairs(options) do
        if v == cur then
            next_val = options[(i % #options) + 1]
            break
        end
    end
    self:armSleepTimer(next_val)
    if next_val > 0 then
        UIPanel.showToast(string.format(_("睡眠定時器已設為 %d 分鐘"), next_val), 2)
    else
        UIPanel.showToast(_("睡眠定時器已關閉"), 2)
    end
end

function KindleTTS:getSleepTimerRemainingText()
    if not self.sleep_deadline then
        local configured = tonumber(self.settings:get("sleep_timer_minutes")) or 0
        if configured > 0 then
            return string.format("%d 分", configured)
        end
        return _("關閉")
    end
    local rem = self.sleep_deadline - os.time()
    if rem <= 0 then
        return _("即將停止")
    end
    return string.format("%d 分", math.ceil(rem / 60))
end

function KindleTTS:isSleepTimerExpired()
    return self.sleep_deadline ~= nil and os.time() >= self.sleep_deadline
end

-- ============================================================================
-- Status & Book Helpers
-- ============================================================================

function KindleTTS:isActive()
    return self.state == "synthesizing" or self.state == "playing" or self.state == "turning_page"
end

function KindleTTS:getBookPath()
    if self.ui and self.ui.document and self.ui.document.file then
        return self.ui.document.file
    end
    return nil
end

function KindleTTS:getStatusSummary()
    local cur_page, total_pages = TextExtractor.getPageInfo(self.ui)
    local state_labels = {
        idle = _("待機中"),
        synthesizing = _("合成語音中…"),
        playing = _("朗讀中"),
        paused = _("已暫停"),
        turning_page = _("自動翻頁中…"),
    }
    local label = state_labels[self.state] or self.state
    local sent_info = ""
    if #self.sentences > 0 and self.sentence_idx > 0 then
        sent_info = string.format(" | 段落 %d/%d", self.sentence_idx, #self.sentences)
    end
    return string.format("全文朗讀 - %s\n第 %d / %d 頁%s", label, cur_page, total_pages, sent_info)
end

function KindleTTS:getCurrentSentencePreview()
    if self.sentence_idx >= 1 and self.sentence_idx <= #self.sentences then
        return self.sentences[self.sentence_idx]
    end
    return ""
end

-- ============================================================================
-- Core Full-Book Reading State Machine
-- ============================================================================

function KindleTTS:unscheduleTasks()
    if self.poll_task then
        UIManager:unschedule(self.poll_task)
        self.poll_task = nil
    end
    if self.page_turn_task then
        UIManager:unschedule(self.page_turn_task)
        self.page_turn_task = nil
    end
end

function KindleTTS:togglePlayPause()
    if self:isActive() then
        self:pauseReading()
    elseif self.state == "paused" then
        self:resumeReading()
    else
        self:startReadingFromCurrentPage()
    end
end

function KindleTTS:needsNetwork()
    local backend = self.settings:get("backend")
    return backend == "azure" or backend == "gemini" or backend == "openai" or backend == "http_custom"
end

function KindleTTS:ensureNetworkIfNeeded(callback)
    if not self:needsNetwork() then
        callback()
        return
    end
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and type(NetworkMgr.isOnline) == "function" then
        local ok_on, online = pcall(NetworkMgr.isOnline, NetworkMgr)
        if ok_on and not online and type(NetworkMgr.runWhenOnline) == "function" then
            NetworkMgr:runWhenOnline(callback)
            return
        end
    end
    callback()
end

function KindleTTS:startReadingFromCurrentPage(override_sentence_idx)
    if not self.ui or not self.ui.document then
        UIPanel.showToast(_("請先開啟一本電子書再啟動朗讀"), 3)
        return
    end

    -- Verify an audio player is available before starting
    local backend_opt = self.settings:get("audio_backend")
    if backend_opt == "auto" and not self.player:detectBackend() then
        UIPanel.showToast(_("找不到音訊播放器！請先開啟「音訊與環境診斷」檢查設定。"), 4)
        return
    end

    self:ensureNetworkIfNeeded(function()
        self:unscheduleTasks()
        self.player:stop()
        self.consecutive_empty_pages = 0
        self.page_consumed_prefix = {}
        self.last_spoken_page = nil
        self.last_spoken_text = nil
        self.speaking_page = nil
        self.early_flip_at_ms = nil
        self.early_flipped_to_page = nil

        local minutes = tonumber(self.settings:get("sleep_timer_minutes")) or 0
        if minutes > 0 and not self.sleep_deadline then
            self.sleep_deadline = os.time() + minutes * 60
        end

        self:setStandbyPrevented(true)
        self:loadCurrentPageAndSpeak(override_sentence_idx)
    end)
end

function KindleTTS:getChunkSplitOptions()
    local backend = self.settings:get("backend")
    local max_c = tonumber(self.settings:get("max_chunk_chars")) or 220
    local min_c = tonumber(self.settings:get("min_chunk_chars")) or 80
    if backend == "gemini" then
        max_c = math.min(max_c, 200)
        min_c = math.min(min_c, 60)
    end
    if self.settings:get("underline_reading") then
        -- One sentence per chunk gives 100% exact sentence-level underline sync with zero drift
        return {
            max_chars = math.min(max_c, 160),
            min_chars = 1,
            one_sentence_per_chunk = true,
        }
    end
    return {
        max_chars = max_c,
        min_chars = min_c,
    }
end

function KindleTTS:getPlaybackPaddingMs()
    if self.is_android then
        -- Android built-in speaker / MediaPlayer plays WAV/MP3 directly without BT wake-up padding
        return 0, 0
    end
    local cfg_lead = tonumber(self.settings:get("bt_lead_silence_ms"))
    if cfg_lead == nil then cfg_lead = 450 end
    local is_warm = self.bt_warm_until ~= nil and (nowSeconds() <= self.bt_warm_until)
    if is_warm then
        -- Bluetooth A2DP & mixersink are already awake from previous chunk; keep transition snappy
        return math.min(cfg_lead, 80), 60
    end
    -- Cold start (first sentence after idle/pause): full BT wake-up padding prevents clipping initial 1-2 chars
    return cfg_lead, 60
end

-- Prepare complete-sentence chunks for `page_no` while stripping any text already read
-- on `page_no - 1` (preventing cross-page overlap or repeating borrowed sentence tails).
-- Also computes `borrowed_len` & `last_chunk_visible_ratio` so the screen flips to Page N+1
-- right as the voice reaches the bottom of Page N instead of lagging behind!
function KindleTTS:preparePagePlan(page_no, raw_text, next_raw_text, prev_spoken_text, consumed_prefix)
    local text = TextSplitter.normalize(raw_text or "")

    -- 1) Strip any exact prefix already borrowed by the previous page
    if consumed_prefix and consumed_prefix ~= "" then
        text = TextSplitter.stripPrefixMatching(text, consumed_prefix)
    end

    -- 2) Strip any CREngine/extractor boundary overlap with previous page's final spoken text
    if prev_spoken_text and prev_spoken_text ~= "" and text ~= "" then
        text = TextSplitter.stripLeadingOverlap(prev_spoken_text, text)
    end

    local consumed_for_next = ""
    if text ~= "" and type(next_raw_text) == "string" and next_raw_text ~= "" then
        local next_norm = TextSplitter.normalize(next_raw_text)
        -- Remove boundary overlap on next_page first so we never borrow duplicate text
        local next_clean = TextSplitter.stripLeadingOverlap(text, next_norm)
        if next_clean ~= "" and not TextSplitter.endsWithCompleteSentence(text) then
            local borrowed = TextSplitter.extractFirstSentenceCompletion(next_clean, 120)
            if borrowed and borrowed ~= "" then
                text = TextSplitter.joinTwoFragments(text, borrowed)
                consumed_for_next = borrowed
            end
        end
    end

    local chunks = (text ~= "") and TextSplitter.split(text, self:getChunkSplitOptions()) or {}
    local borrowed_len = (consumed_for_next ~= "") and TextSplitter.utf8Len(consumed_for_next) or 0
    local last_chunk_visible_ratio = 1.0
    if borrowed_len > 0 and #chunks > 0 then
        local last_len = TextSplitter.utf8Len(chunks[#chunks])
        if last_len > 0 then
            local visible_len = math.max(0, last_len - borrowed_len)
            last_chunk_visible_ratio = visible_len / last_len
        end
    end

    return {
        page = page_no,
        chunks = chunks,
        full_text = text,
        consumed_for_next = consumed_for_next,
        borrowed_len = borrowed_len,
        last_chunk_visible_ratio = last_chunk_visible_ratio,
    }
end

function KindleTTS:loadCurrentPageAndSpeak(override_sentence_idx, preloaded_plan)
    local cur_page, total_pages = TextExtractor.getPageInfo(self.ui)
    self.speaking_page = cur_page
    self.early_flip_at_ms = nil
    self.early_flipped_to_page = nil
    self.underline_cursor = 1

    local plan = preloaded_plan
    if type(plan) ~= "table" or type(plan.chunks) ~= "table" then
        local sw = Screen and Screen:getWidth() or 1072
        local sh = Screen and Screen:getHeight() or 1448
        local raw_text = TextExtractor.getCurrentPageText(self.ui, sw, sh)
        local next_raw = nil
        if self.settings:get("auto_page_turn") and not self.settings:get("stop_after_current_page") then
            if total_pages == 0 or cur_page < total_pages then
                next_raw = TextExtractor.getPageText(self.ui, cur_page + 1)
            end
        end
        local prev_tail = (self.last_spoken_page == cur_page - 1) and self.last_spoken_text or nil
        local consumed = self.page_consumed_prefix[cur_page]
        plan = self:preparePagePlan(cur_page, raw_text, next_raw, prev_tail, consumed)
    end

    local chunks = plan.chunks
    self.current_page_full_text = plan.full_text
    self.current_page_borrowed_text = plan.consumed_for_next or ""
    self.current_page_borrowed_len = tonumber(plan.borrowed_len) or 0
    self.current_page_last_visible_ratio = tonumber(plan.last_chunk_visible_ratio) or 1.0
    if plan.consumed_for_next and plan.consumed_for_next ~= "" then
        self.page_consumed_prefix[cur_page + 1] = plan.consumed_for_next
    else
        self.page_consumed_prefix[cur_page + 1] = nil
    end

    logger.dbg("KindleTTS: page", cur_page, "/", total_pages, "extracted chunks:", #chunks)

    if #chunks == 0 then
        -- Empty, image-only, or fully-consumed page: skip automatically if auto_page_turn is enabled
        if self.settings:get("auto_page_turn") and cur_page < total_pages then
            self.consecutive_empty_pages = self.consecutive_empty_pages + 1
            local max_empty = tonumber(self.settings:get("max_empty_pages")) or 8
            if self.consecutive_empty_pages <= max_empty then
                self:turnToNextPage()
                return
            else
                UIPanel.showToast(string.format(_("連續 %d 頁無可朗讀文字（可能是圖片或掃描檔），已停止朗讀。"), max_empty), 4)
                self:stopReading(false)
                return
            end
        else
            UIPanel.showToast(_("目前頁面沒有可朗讀的文字"), 3)
            self:stopReading(false)
            return
        end
    end

    self.consecutive_empty_pages = 0
    self.sentences = chunks
    self.prefetched_page = nil

    local start_idx = 1
    if type(override_sentence_idx) == "number" and override_sentence_idx >= 1 and override_sentence_idx <= #chunks then
        start_idx = override_sentence_idx
    elseif override_sentence_idx == nil then
        -- Resume saved sentence if on the exact same page of the same book
        local saved = self.settings:getBookProgress(self:getBookPath())
        if saved and saved.page == cur_page and type(saved.sentence) == "number"
            and saved.sentence >= 1 and saved.sentence <= #chunks then
            start_idx = saved.sentence
        end
    end

    self.sentence_idx = start_idx
    self:speakCurrentSentence()
end

function KindleTTS:prefetchNextPage()
    if not self.settings:get("auto_page_turn") or self.settings:get("stop_after_current_page") then
        return
    end
    local ui_page, total_pages = TextExtractor.getPageInfo(self.ui)
    local cur_page = self.speaking_page or ui_page
    if cur_page < 1 or (total_pages > 0 and cur_page >= total_pages) then
        return
    end
    local next_page = cur_page + 1
    if self.prefetched_page and self.prefetched_page.page == next_page then
        return
    end

    local next_raw = TextExtractor.getPageText(self.ui, next_page)
    if not next_raw or next_raw == "" then
        return
    end
    local after_next_raw = nil
    if total_pages == 0 or next_page < total_pages then
        after_next_raw = TextExtractor.getPageText(self.ui, next_page + 1)
    end

    -- Deduplicate next_page against current page's already-spoken text AND borrowed tail,
    -- and ensure next_page also ends on a complete sentence!
    local next_plan = self:preparePagePlan(
        next_page,
        next_raw,
        after_next_raw,
        self.current_page_full_text,
        self.page_consumed_prefix[next_page]
    )
    if #next_plan.chunks == 0 then
        return
    end

    self.prefetched_page = next_plan

    -- Pre-synthesize upcoming complete-sentence chunks on next_page while current page plays
    local is_rate_limited = self.tts and type(self.tts.isHeavyLocalBackend) == "function"
        and self.tts:isHeavyLocalBackend(self.settings)
    local max_next_prefetch = is_rate_limited and 1 or math.min(#next_plan.chunks, 2)
    for i = 1, max_next_prefetch do
        self.tts:request(next_plan.chunks[i], self.settings)
    end
end

function KindleTTS:prefetchUpcoming(limit_override)
    local count = limit_override or (tonumber(self.settings:get("prefetch_count")) or 3)
    if count <= 0 then return end
    for offset = 1, count do
        local idx = self.sentence_idx + offset
        if idx <= #self.sentences then
            self.tts:request(self.sentences[idx], self.settings)
        end
    end
    -- When approaching or on the final chunks of this page, seamlessly pre-synthesize the next page!
    if self.sentence_idx + count > #self.sentences then
        self:prefetchNextPage()
    end
end

-- Compute when to proactively turn the screen to Page N+1 while Page N's final chunk is still playing.
-- If Page N borrowed text from Page N+1, flips right as the voice finishes Page N's visible text
-- (plus VISUAL_TURN_LEAD_MS lead time for screen layout/repaint). Otherwise flips just before chunk end.
function KindleTTS:armEarlyVisualPageTurn(audio_path)
    self.early_flip_at_ms = nil
    self.early_flipped_to_page = nil

    if self.sentence_idx ~= #self.sentences then
        return
    end
    if not self.settings:get("auto_page_turn") or self.settings:get("stop_after_current_page") then
        return
    end
    local ui_page, total_pages = TextExtractor.getPageInfo(self.ui)
    local speaking_page = self.speaking_page or ui_page
    if total_pages > 0 and speaking_page >= total_pages then
        return
    end

    local total_ms = AudioPlayer.getWavDurationMs(audio_path)
    if not total_ms or total_ms <= 0 then
        local last_txt = self.sentences[self.sentence_idx] or ""
        local speed = math.max(0.5, tonumber(self.settings:get("speed")) or 1.0)
        total_ms = math.floor((TextSplitter.utf8Len(last_txt) * 210) / speed)
    end
    if total_ms <= 200 then
        return
    end

    local borrowed = tonumber(self.current_page_borrowed_len) or 0
    local ratio = tonumber(self.current_page_last_visible_ratio) or 1.0
    local flip_ms
    if borrowed > 0 then
        flip_ms = math.floor(total_ms * ratio) - VISUAL_TURN_LEAD_MS
        flip_ms = math.max(120, math.min(total_ms - 150, flip_ms))
    else
        flip_ms = math.max(120, total_ms - VISUAL_TURN_LEAD_MS)
    end
    self.early_flip_at_ms = flip_ms
end

-- ============================================================================
-- Optional Real-Time Underline Highlight (KOReader native `underscore` temp layer)
-- Inspired by joey5403/mimo-tts.koplugin
-- ============================================================================

function KindleTTS:clearUnderline()
    local view = self.ui and self.ui.view
    if view and view.highlight then
        if self._underlined_page and type(view.highlight.temp) == "table" then
            view.highlight.temp[self._underlined_page] = nil
        end
        if self._saved_temp_drawer ~= nil then
            view.highlight.temp_drawer = self._saved_temp_drawer
            self._saved_temp_drawer = nil
        end
    end
    self._underlined_page = nil
    if self.ui and self.ui.document and UIManager and type(UIManager.setDirty) == "function" then
        pcall(UIManager.setDirty, UIManager, self.ui.dialog or self.ui, "ui")
    end
end

function KindleTTS:showUnderlineForText(page, text, reset_cursor)
    if not self.settings:get("underline_reading") then
        return false
    end
    local view = self.ui and self.ui.view
    if not (view and view.highlight and type(view.highlight.temp) == "table") then
        return false
    end
    if type(text) ~= "string" or text == "" then
        return false
    end
    local cursor = reset_cursor and 1 or (self.underline_cursor or 1)
    local boxes, next_cursor = TextExtractor.getUnderlineBoxes(self.ui, page, text, cursor)
    if not boxes or #boxes == 0 then
        return false
    end
    if self._saved_temp_drawer == nil then
        self._saved_temp_drawer = view.highlight.temp_drawer
    end
    view.highlight.temp_drawer = "underscore"
    if self._underlined_page and type(view.highlight.temp) == "table" then
        view.highlight.temp[self._underlined_page] = nil
    end
    view.highlight.temp[page] = boxes
    self._underlined_page = page
    self.underline_cursor = next_cursor or cursor
    if UIManager and type(UIManager.setDirty) == "function" then
        pcall(UIManager.setDirty, UIManager, self.ui.dialog or self.ui, "ui")
    end
    return true
end

function KindleTTS:maybeEarlyVisualPageTurn()
    if not self.early_flip_at_ms or self.early_flipped_to_page then
        return false
    end
    if not self.settings:get("auto_page_turn") or self.settings:get("stop_after_current_page") then
        return false
    end
    if not self.player or type(self.player.getPositionMs) ~= "function" then
        return false
    end
    local pos_ms = self.player:getPositionMs()
    if type(pos_ms) ~= "number" or pos_ms < self.early_flip_at_ms then
        return false
    end

    local ui_page = TextExtractor.getPageInfo(self.ui)
    local speaking_page = self.speaking_page or ui_page
    -- Ensure next page plan & prefetch are anchored on `speaking_page` BEFORE changing the viewport
    if not self.prefetched_page or self.prefetched_page.page ~= speaking_page + 1 then
        self:prefetchNextPage()
    end

    self:clearUnderline()
    self.underline_cursor = 1
    self._turning_page = true
    self.ui:handleEvent(Event:new("GotoViewRel", 1))
    self._turning_page = false
    self.early_flipped_to_page = speaking_page + 1

    -- Seamlessly continue underlining the borrowed sentence tail on Page N+1 while audio finishes!
    if self.settings:get("underline_reading")
        and type(self.current_page_borrowed_text) == "string"
        and self.current_page_borrowed_text ~= "" then
        self:showUnderlineForText(speaking_page + 1, self.current_page_borrowed_text, true)
    end
    return true
end

function KindleTTS:startReadyJob(job)
    local lead_ms, trail_ms = self:getPlaybackPaddingMs()
    local ok, err = self.player:play(
        job.path,
        self.settings:get("audio_backend"),
        self.settings:get("custom_player_cmd"),
        lead_ms,
        trail_ms
    )
    if not ok then
        logger.warn("KindleTTS: audio playback failed:", err)
        UIPanel.showToast(_("播放失敗：") .. tostring(err), 4)
        self:stopReading(false)
        return false
    end

    self.state = "playing"
    self.playing_poll_count = 0

    local cur_page = self.speaking_page or TextExtractor.getPageInfo(self.ui)
    if self.settings:get("underline_reading") then
        self:showUnderlineForText(cur_page, self.sentences[self.sentence_idx], false)
    elseif self._underlined_page then
        self:clearUnderline()
    end

    -- Arm proactive early visual page turn if this is the final chunk of the current page
    self:armEarlyVisualPageTurn(job.path)

    -- For rate-limited backends (Gemini), prefetch 1 chunk ahead now while playback runs
    local is_heavy = self.tts and type(self.tts.isHeavyLocalBackend) == "function"
        and self.tts:isHeavyLocalBackend(self.settings)
    if is_heavy then
        self:prefetchUpcoming(1)
    end

    -- Persist progress AFTER audio playback has already started so disk flush never blocks audio
    self.settings:saveBookProgress(self:getBookPath(), cur_page, self.sentence_idx)

    self:schedulePoll()
    return true
end

function KindleTTS:speakCurrentSentence()
    if self.sentence_idx < 1 or self.sentence_idx > #self.sentences then
        self:onPageFinished()
        return
    end

    if self:isSleepTimerExpired() then
        UIPanel.showToast(_("睡眠定時時間已到，停止朗讀"), 3)
        self:stopReading(false)
        return
    end

    local text = self.sentences[self.sentence_idx]
    self.state = "synthesizing"
    self.current_job = self.tts:request(text, self.settings)

    -- For fast cloud backends (Azure, OpenAI), prefetch upcoming segments & next page immediately.
    local is_heavy = self.tts and type(self.tts.isHeavyLocalBackend) == "function"
        and self.tts:isHeavyLocalBackend(self.settings)
    if not is_heavy then
        self:prefetchUpcoming()
    end

    -- Fast path: if audio is already cached/ready from prefetch, start playing IMMEDIATELY (0ms poll wait!).
    -- For pending in-process Android HTTP jobs, defer execution to onPollTick so UI menus close smoothly first.
    if self.current_job and self.current_job.status == "ready" then
        self:startReadyJob(self.current_job)
        return
    end
    if self.current_job and not self.current_job.in_process then
        local immediate = self.tts:pollJob(self.current_job)
        if immediate and immediate.status == "ready" then
            self:startReadyJob(immediate)
            return
        end
    end

    self:schedulePoll()
end

function KindleTTS:schedulePoll()
    if self.poll_task then
        UIManager:unschedule(self.poll_task)
    end
    self.poll_task = function()
        self.poll_task = nil
        self:onPollTick()
    end
    UIManager:scheduleIn(POLL_INTERVAL_SEC, self.poll_task)
end

function KindleTTS:onPollTick()
    if not self:isActive() then
        return
    end

    if self:isSleepTimerExpired() then
        UIPanel.showToast(_("睡眠定時時間已到，停止朗讀"), 3)
        self:stopReading(false)
        return
    end

    if self.state == "synthesizing" then
        local job = self.tts:pollJob(self.current_job)
        if not job then
            self:stopReading(false)
            return
        end

        if job.status == "ready" then
            self:startReadyJob(job)
        elseif job.status == "error" then
            local detail = tostring(job.err or "未知錯誤")
            logger.warn("KindleTTS: TTS synthesis failed:", detail)
            local cur_text = self.sentences[self.sentence_idx] or ""
            local is_gemini_other = detail:find("未包含音訊資料", 1, true) ~= nil
                or detail:find("finishReason", 1, true) ~= nil
            if is_gemini_other and TextSplitter.utf8Len(cur_text) <= 12 then
                logger.warn("KindleTTS: skipping tiny Gemini OTHER fragment:", cur_text)
                self.sentence_idx = self.sentence_idx + 1
                if self.sentence_idx <= #self.sentences then
                    self:speakCurrentSentence()
                else
                    self:onPageFinished()
                end
                return
            end
            self:stopReading(false)
            UIPanel.showTextDialog(_("語音合成失敗 — 錯誤詳情"), detail)
            return
        else
            self:schedulePoll()
        end

    elseif self.state == "playing" then
        if self.player:isPlaying() then
            -- Check proactive early visual page turn FIRST; if it fires, yield immediately so KOReader repaints Page N+1 right away!
            if self:maybeEarlyVisualPageTurn() then
                self:schedulePoll()
                return
            end
            self.playing_poll_count = (self.playing_poll_count or 0) + 1
            -- While Android MediaPlayer plays smoothly on its native OS thread, pre-download queued
            -- upcoming segments & next page's complete sentences in idle ticks (zero audio stutter!).
            if self.playing_poll_count >= 2
                and self.tts and type(self.tts.stepInProcessPrefetch) == "function" then
                self.tts:stepInProcessPrefetch(self.current_job and self.current_job.key)
            end
            self:schedulePoll()
        else
            self.bt_warm_until = nowSeconds() + BT_WARM_WINDOW_SEC
            local perr = self.player:getLastError()
            if perr and perr:match("error") then
                logger.warn("KindleTTS: player stderr:", perr)
            end
            self.sentence_idx = self.sentence_idx + 1
            if self.sentence_idx <= #self.sentences then
                self:speakCurrentSentence()
            else
                self:onPageFinished()
            end
        end
    end
end

function KindleTTS:onPageFinished()
    local ui_page, total_pages = TextExtractor.getPageInfo(self.ui)
    local finished_page = self.speaking_page or ui_page
    if self.current_page_full_text and self.current_page_full_text ~= "" then
        self.last_spoken_page = finished_page
        self.last_spoken_text = self.current_page_full_text
    end

    self.pages_read_count = self.pages_read_count + 1
    if self.pages_read_count % 5 == 0 then
        self.tts:pruneCache(self.settings:get("cache_max_files"))
    end

    if self.settings:get("stop_after_current_page") then
        self.settings:set("stop_after_current_page", false)
        UIPanel.showToast(_("已讀完本頁，自動停止朗讀"), 3)
        self:stopReading(false)
        return
    end

    if not self.settings:get("auto_page_turn") then
        UIPanel.showToast(_("本頁朗讀完成"), 2)
        self:stopReading(false)
        return
    end

    if total_pages > 0 and finished_page >= total_pages then
        UIPanel.showToast(_("全書朗讀完畢！"), 4)
        self:stopReading(false)
        return
    end

    -- Fast path: screen was ALREADY turned proactively to Page N+1 during the final chunk!
    if self.early_flipped_to_page == finished_page + 1 then
        self.early_flipped_to_page = nil
        self.early_flip_at_ms = nil
        local new_page, new_total = TextExtractor.getPageInfo(self.ui)
        if self.settings:get("show_status_toast") then
            UIPanel.showToast(string.format(_("第 %d / %d 頁"), new_page, new_total), 1)
        end
        local pref = self.prefetched_page
        local use_plan = nil
        if pref and pref.page == new_page and type(pref.chunks) == "table" and #pref.chunks > 0 then
            use_plan = pref
        end
        self.prefetched_page = nil
        self:loadCurrentPageAndSpeak(1, use_plan)
        return
    end

    self:turnToNextPage()
end

function KindleTTS:turnToNextPage()
    self.state = "turning_page"
    self.early_flip_at_ms = nil
    self.early_flipped_to_page = nil
    self:clearUnderline()
    self.underline_cursor = 1
    local prev_page = TextExtractor.getPageInfo(self.ui)
    local pref = self.prefetched_page
    local has_prefetched_next = (pref ~= nil and pref.page == prev_page + 1 and type(pref.chunks) == "table" and #pref.chunks > 0)
    local delay = has_prefetched_next and FAST_PREFETCH_TURN_DELAY_SEC or PAGE_TURN_DELAY_SEC

    -- Official KOReader event for turning forward 1 page across both ReaderRolling & ReaderPaging
    self._turning_page = true
    self.ui:handleEvent(Event:new("GotoViewRel", 1))
    self._turning_page = false

    if self.page_turn_task then
        UIManager:unschedule(self.page_turn_task)
    end
    self.page_turn_task = function()
        self.page_turn_task = nil
        if self.state ~= "turning_page" then
            return
        end
        local new_page, total_pages = TextExtractor.getPageInfo(self.ui)
        if new_page == prev_page and total_pages > 0 and new_page >= total_pages then
            UIPanel.showToast(_("已到達書本最後一頁，全書朗讀完畢！"), 4)
            self:stopReading(false)
            return
        end
        if self.settings:get("show_status_toast") then
            UIPanel.showToast(string.format(_("第 %d / %d 頁"), new_page, total_pages), 1)
        end
        -- Use pre-fetched deduplicated plan immediately if we landed on the exact pre-fetched page
        local use_plan = nil
        if has_prefetched_next and new_page == pref.page then
            use_plan = pref
        end
        self.prefetched_page = nil
        self:loadCurrentPageAndSpeak(1, use_plan)
    end
    UIManager:scheduleIn(delay, self.page_turn_task)
end

function KindleTTS:pauseReading()
    if not self:isActive() then
        return
    end
    self:unscheduleTasks()
    self.player:stop()
    self:clearUnderline()
    local was_early_flipped = (self.early_flipped_to_page ~= nil)
    self.early_flip_at_ms = nil
    self.early_flipped_to_page = nil
    self.state = "paused"
    self.bt_warm_until = nil
    self.prefetched_page = nil
    self:setStandbyPrevented(false)
    local cur_page = TextExtractor.getPageInfo(self.ui)
    if was_early_flipped then
        -- Viewport is already on next page; resume cleanly from that page's first sentence
        self.sentences = {}
        self.sentence_idx = 0
        self.settings:saveBookProgress(self:getBookPath(), cur_page, 1)
    elseif self.sentence_idx >= 1 then
        self.settings:saveBookProgress(self:getBookPath(), cur_page, self.sentence_idx)
    end
    UIPanel.showToast(_("已暫停朗讀"), 1.5)
end

function KindleTTS:resumeReading()
    if self.state ~= "paused" then
        self:startReadingFromCurrentPage()
        return
    end
    self:setStandbyPrevented(true)
    self.underline_cursor = 1
    if #self.sentences > 0 and self.sentence_idx >= 1 and self.sentence_idx <= #self.sentences then
        self:speakCurrentSentence()
    else
        self:loadCurrentPageAndSpeak()
    end
end

function KindleTTS:stopReading(show_notice)
    self:unscheduleTasks()
    self.player:stop()
    self.tts:cancelAll()
    self:clearUnderline()
    self.state = "idle"
    self.current_job = nil
    self.sleep_deadline = nil
    self.bt_warm_until = nil
    self.prefetched_page = nil
    self.page_consumed_prefix = {}
    self.last_spoken_page = nil
    self.last_spoken_text = nil
    self.current_page_full_text = nil
    self.speaking_page = nil
    self.current_page_borrowed_text = ""
    self.current_page_borrowed_len = 0
    self.current_page_last_visible_ratio = 1.0
    self.early_flip_at_ms = nil
    self.early_flipped_to_page = nil
    self.underline_cursor = 1
    self:setStandbyPrevented(false)
    if show_notice then
        UIPanel.showToast(_("已停止朗讀"), 1.5)
    end
end

function KindleTTS:nextSentence()
    if #self.sentences == 0 then
        self:startReadingFromCurrentPage()
        return
    end
    self:unscheduleTasks()
    self.player:stop()
    self.early_flip_at_ms = nil
    self.sentence_idx = self.sentence_idx + 1
    if self.sentence_idx > #self.sentences then
        self:onPageFinished()
    else
        self:setStandbyPrevented(true)
        self:speakCurrentSentence()
    end
end

function KindleTTS:prevSentence()
    if #self.sentences == 0 then
        self:startReadingFromCurrentPage()
        return
    end
    self:unscheduleTasks()
    self.player:stop()
    self.early_flip_at_ms = nil
    self.underline_cursor = 1
    self.sentence_idx = math.max(1, self.sentence_idx - 1)
    self:setStandbyPrevented(true)
    self:speakCurrentSentence()
end

function KindleTTS:setSpeed(new_speed)
    new_speed = math.max(0.5, math.min(2.0, math.floor(new_speed * 100 + 0.5) / 100))
    self.settings:set("speed", new_speed)
    UIPanel.showToast(string.format(_("語速已設為 %.2fx"), new_speed), 1.5)
end

function KindleTTS:adjustSpeed(delta)
    local cur = tonumber(self.settings:get("speed")) or 1.0
    self:setSpeed(cur + delta)
end

function KindleTTS:showDiagnostics()
    local report = KindleBT.buildDiagnostics(self.player, self.settings, self.tts)
    local title = self.is_android and _("全文朗讀音訊與環境診斷") or _("藍牙與音訊環境診斷")
    UIPanel.showTextDialog(title, report)
end

function KindleTTS:showLastError()
    local err = self.tts and self.tts:getLastError()
    if err and err ~= "" then
        UIPanel.showTextDialog(_("上次語音合成錯誤詳情"), err)
    else
        UIPanel.showToast(_("目前尚無錯誤紀錄"), 2)
    end
end

function KindleTTS:runTestSpeech()
    self:ensureNetworkIfNeeded(function()
        local test_text = self.is_android
            and "你好，這是全文朗讀插件的語音測試。如果你從內建喇叭聽到這段聲音，代表語音引擎與內建播放器都已設定成功。"
            or "你好，這是全文朗讀插件的語音測試。如果你聽到這段聲音，代表音訊輸出與語音引擎都已設定成功。"
        UIPanel.showToast(_("正在合成測試語音…"), 2)
        self:stopReading(false)
        self.sentences = { test_text }
        self.sentence_idx = 1
        self.settings:set("stop_after_current_page", true)
        self:setStandbyPrevented(true)
        self:speakCurrentSentence()
    end)
end

-- ============================================================================
-- KOReader Lifecycle Hooks
-- ============================================================================

function KindleTTS:onPageUpdate()
    if not self._turning_page then
        TextExtractor.clearUnderlineCache()
        self:clearUnderline()
    end
end

function KindleTTS:onFontSizeUpdate()
    TextExtractor.clearUnderlineCache()
    self:clearUnderline()
end

function KindleTTS:onSetDimensions()
    TextExtractor.clearUnderlineCache()
    self:clearUnderline()
end

function KindleTTS:onCloseDocument()
    if self.voice_sync_task then
        UIManager:unschedule(self.voice_sync_task)
        self.voice_sync_task = nil
    end
    TextExtractor.clearUnderlineCache()
    self:stopReading(false)
end

function KindleTTS:onSuspend()
    if self:isActive() then
        self:pauseReading()
    end
end

function KindleTTS:onCloseWidget()
    if self.voice_sync_task then
        UIManager:unschedule(self.voice_sync_task)
        self.voice_sync_task = nil
    end
    self:stopReading(false)
end

-- ============================================================================
-- KOReader Main Menu Integration
-- ============================================================================

function KindleTTS:buildVoiceSubMenu()
    local items = {
        {
            text = _("立即更新語音角色列表"),
            keep_menu_open = false,
            separator = true,
            callback = function()
                pcall(function()
                    self:ensureNetworkIfNeeded(function()
                        self:syncVoiceCatalog("openai", false)
                    end)
                end)
            end,
        },
    }
    local list = VoiceCatalog.getVoices("openai", self.settings)
    for _, preset in ipairs(list) do
        if type(preset) == "table" and type(preset.label) == "string" and type(preset.value) == "string" then
            local voice_val = preset.value
            table.insert(items, {
                text = preset.label,
                checked_func = function()
                    return self.settings:get("api_voice") == voice_val
                end,
                callback = function()
                    pcall(function()
                        self.settings:set("api_voice", voice_val)
                        UIPanel.showToast(_("已切換語音：") .. voice_val, 2)
                    end)
                end,
            })
        end
    end
    table.insert(items, {
        text = _("自訂語音名稱…"),
        keep_menu_open = true,
        callback = function()
            UIPanel.promptInput(
                _("輸入語音名稱"),
                self.settings:get("api_voice"),
                "例如 nova 或 zh-TW-HsiaoChenNeural",
                function(val)
                    if val and val ~= "" then
                        self.settings:set("api_voice", val)
                        UIPanel.showToast(_("語音已更新：") .. val, 2)
                    end
                end
            )
        end,
    })
    return items
end

function KindleTTS:buildSpeedSubMenu()
    local items = {}
    for _, spd in ipairs(Settings.SPEED_PRESETS) do
        table.insert(items, {
            text = string.format("%.2fx", spd),
            checked_func = function()
                return math.abs((tonumber(self.settings:get("speed")) or 1.0) - spd) < 0.01
            end,
            callback = function()
                self:setSpeed(spd)
            end,
        })
    end
    return items
end

function KindleTTS:buildAudioBackendSubMenu()
    local backends = {
        { id = "auto", label = _("自動偵測") },
        { id = "android_mediaplayer", label = _("內建喇叭 / 耳機 MediaPlayer") },
        { id = "kindle_gst_ffi", label = _("Kindle GStreamer FFI") },
        { id = "gst_launch", label = _("gst-launch 命令列") },
        { id = "aplay", label = _("ALSA aplay") },
        { id = "paplay", label = _("PulseAudio paplay") },
        { id = "mpv", label = _("mpv") },
        { id = "ffplay", label = _("ffplay") },
        { id = "custom", label = _("自訂播放指令") },
    }
    local items = {}
    for _, b in ipairs(backends) do
        table.insert(items, {
            text = b.label,
            checked_func = function()
                return self.settings:get("audio_backend") == b.id
            end,
            callback = function()
                self.settings:set("audio_backend", b.id)
                self.player.detected_backend = nil
                UIPanel.showToast(_("音訊輸出已設定為：") .. b.label, 2)
            end,
        })
    end
    table.insert(items, {
        text = _("編輯自訂播放指令…"),
        keep_menu_open = true,
        callback = function()
            UIPanel.promptInput(
                _("自訂音訊播放指令"),
                self.settings:get("custom_player_cmd"),
                "例如 aplay -q {{file}}",
                function(val)
                    self.settings:set("custom_player_cmd", val or "")
                end
            )
        end,
    })
    return items
end

function KindleTTS:buildAzureRegionSubMenu()
    local items = {}
    for _, preset in ipairs(Settings.AZURE_REGIONS) do
        table.insert(items, {
            text = preset.label,
            checked_func = function()
                return self.settings:get("azure_region") == preset.value
            end,
            callback = function()
                self.settings:set("azure_region", preset.value)
                UIPanel.showToast(_("Azure 區域已設為：") .. preset.value, 2)
                self:scheduleAutoVoiceSync()
            end,
        })
    end
    table.insert(items, {
        text = _("自訂 Azure 區域代碼…"),
        keep_menu_open = true,
        callback = function()
            UIPanel.promptInput(
                _("輸入 Azure 區域代碼"),
                self.settings:get("azure_region"),
                "eastasia",
                function(val)
                    if val and val ~= "" then
                        self.settings:set("azure_region", val:gsub("^%s+", ""):gsub("%s+$", ""))
                        self:scheduleAutoVoiceSync()
                    end
                end
            )
        end,
    })
    return items
end

function KindleTTS:buildAzureVoiceSubMenu()
    local items = {
        {
            text = _("立即更新 Azure 語音角色列表"),
            keep_menu_open = false,
            separator = true,
            callback = function()
                pcall(function()
                    self:ensureNetworkIfNeeded(function()
                        self:syncVoiceCatalog("azure", false)
                    end)
                end)
            end,
        },
    }
    local list = VoiceCatalog.getVoices("azure", self.settings)
    for _, preset in ipairs(list) do
        if type(preset) == "table" and type(preset.label) == "string" and type(preset.value) == "string" then
            local voice_val = preset.value
            table.insert(items, {
                text = preset.label,
                checked_func = function()
                    return self.settings:get("azure_voice") == voice_val
                end,
                callback = function()
                    pcall(function()
                        self.settings:set("azure_voice", voice_val)
                        self.settings:set("backend", "azure")
                        UIPanel.showToast(_("已切換 Azure 語音：") .. voice_val, 2)
                    end)
                end,
            })
        end
    end
    return items
end

function KindleTTS:buildGeminiVoiceSubMenu()
    local items = {
        {
            text = _("立即更新 Gemini 語音角色列表"),
            keep_menu_open = false,
            separator = true,
            callback = function()
                pcall(function()
                    self:ensureNetworkIfNeeded(function()
                        self:syncVoiceCatalog("gemini", false)
                    end)
                end)
            end,
        },
    }
    local list = VoiceCatalog.getVoices("gemini", self.settings)
    for _, preset in ipairs(list) do
        if type(preset) == "table" and type(preset.label) == "string" and type(preset.value) == "string" then
            local voice_val = preset.value
            table.insert(items, {
                text = preset.label,
                checked_func = function()
                    return self.settings:get("gemini_voice") == voice_val
                end,
                callback = function()
                    pcall(function()
                        self.settings:set("gemini_voice", voice_val)
                        self.settings:set("backend", "gemini")
                        UIPanel.showToast(_("已切換 Gemini 語音：") .. voice_val, 2)
                    end)
                end,
            })
        end
    end
    return items
end

function KindleTTS:addToMainMenu(menu_items)
    menu_items.kindle_tts = {
        text = _("全文朗讀"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text_func = function()
                    if self:isActive() then
                        return _("暫停全文朗讀")
                    elseif self.state == "paused" then
                        return _("繼續全文朗讀")
                    else
                        return _("從本頁開始朗讀全文")
                    end
                end,
                callback = function()
                    self:togglePlayPause()
                end,
            },
            {
                text = _("停止朗讀"),
                enabled_func = function()
                    return self:isActive() or self.state == "paused"
                end,
                callback = function()
                    self:stopReading(true)
                end,
            },
            {
                text = _("開啟朗讀控制面板"),
                callback = function()
                    UIPanel.showControlPanel(self)
                end,
            },
            {
                text = self.is_android and _("語音測試：內建喇叭") or _("語音測試：藍牙與喇叭"),
                separator = true,
                callback = function()
                    self:runTestSpeech()
                end,
            },
            {
                text = _("語速設定"),
                sub_item_table = self:buildSpeedSubMenu(),
            },
            {
                text = _("Azure 語音角色"),
                sub_item_table_func = function()
                    return self:buildAzureVoiceSubMenu()
                end,
            },
            {
                text = _("Gemini 語音角色"),
                sub_item_table_func = function()
                    return self:buildGeminiVoiceSubMenu()
                end,
            },
            {
                text = _("OpenAI / 其他線上語音角色"),
                sub_item_table_func = function()
                    return self:buildVoiceSubMenu()
                end,
            },
            {
                text = _("TTS 引擎與 API 設定"),
                sub_item_table = {
                    {
                        text = _("引擎：微軟 Azure Speech"),
                        checked_func = function() return self.settings:get("backend") == "azure" end,
                        callback = function()
                            self.settings:set("backend", "azure")
                            UIPanel.showToast(_("已切換至 Azure Speech"), 2)
                            self:scheduleAutoVoiceSync()
                        end,
                    },
                    {
                        text = _("引擎：Google Gemini TTS"),
                        checked_func = function() return self.settings:get("backend") == "gemini" end,
                        callback = function()
                            self.settings:set("backend", "gemini")
                            UIPanel.showToast(_("已切換至 Google Gemini TTS"), 2)
                            self:scheduleAutoVoiceSync()
                        end,
                    },
                    {
                        text = _("引擎：OpenAI 相容 API"),
                        checked_func = function() return self.settings:get("backend") == "openai" end,
                        callback = function()
                            self.settings:set("backend", "openai")
                            self:scheduleAutoVoiceSync()
                        end,
                    },
                    {
                        text = _("引擎：自訂 HTTP 伺服器"),
                        checked_func = function() return self.settings:get("backend") == "http_custom" end,
                        separator = true,
                        callback = function() self.settings:set("backend", "http_custom") end,
                    },
                    {
                        text = _("設定 Azure Speech Key…"),
                        keep_menu_open = true,
                        callback = function()
                            UIPanel.promptInput(
                                _("Azure Speech 金鑰"),
                                self.settings:get("azure_key"),
                                "貼上 Azure Speech Key",
                                function(val)
                                    local cleaned = tostring(val or "")
                                        :gsub("^\239\187\191", "")
                                        :gsub("%s+", "")
                                        :gsub('^["\']+', "")
                                        :gsub('["\']+$', "")
                                    self.settings:set("azure_key", cleaned)
                                    self.settings:set("backend", "azure")
                                    self.settings:set("azure_voices_updated_at", 0)
                                    UIPanel.showToast(_("已儲存 Azure Speech Key，長度 " .. tostring(#cleaned) .. " 字元"), 2.5)
                                    self:scheduleAutoVoiceSync()
                                end,
                                true
                            )
                        end,
                    },
                    {
                        text = _("選擇 Azure 區域"),
                        sub_item_table = self:buildAzureRegionSubMenu(),
                    },
                    {
                        text = _("設定 Google Gemini API Key…"),
                        keep_menu_open = true,
                        callback = function()
                            UIPanel.promptInput(
                                _("Google AI Studio 金鑰"),
                                self.settings:get("gemini_key"),
                                "AIza...",
                                function(val)
                                    self.settings:set("gemini_key", (val or ""):gsub("^%s+", ""):gsub("%s+$", ""))
                                    self.settings:set("backend", "gemini")
                                    UIPanel.showToast(_("已儲存 Gemini API Key"), 2)
                                end,
                                true
                            )
                        end,
                    },
                    {
                        text = _("設定 Gemini 模型名稱…"),
                        keep_menu_open = true,
                        separator = true,
                        callback = function()
                            UIPanel.promptInput(
                                _("Gemini TTS 模型名稱"),
                                self.settings:get("gemini_model"),
                                "gemini-2.5-flash-preview-tts",
                                function(val)
                                    if val and val ~= "" then
                                        self.settings:set("gemini_model", val:gsub("^%s+", ""):gsub("%s+$", ""))
                                    end
                                end
                            )
                        end,
                    },
                    {
                        text = _("設定 OpenAI 相容 API 網址…"),
                        keep_menu_open = true,
                        callback = function()
                            UIPanel.promptInput(
                                _("OpenAI 相容 TTS API 網址"),
                                self.settings:get("api_url"),
                                "https://api.openai.com/v1/audio/speech",
                                function(val)
                                    if val and val ~= "" then
                                        val = val:gsub("^%s+", ""):gsub("%s+$", "")
                                        self.settings:set("api_url", val)
                                        self.settings:set("openai_voices_updated_at", 0)
                                        local cur_voice = tostring(self.settings:get("api_voice") or "")
                                        if val:find("api.openai.com", 1, true) and cur_voice:find("Neural", 1, true) then
                                            self.settings:set("api_voice", "nova")
                                            UIPanel.showToast(_("已自動切換為 OpenAI 語音 nova"), 3)
                                        end
                                        self:scheduleAutoVoiceSync()
                                    end
                                end
                            )
                        end,
                    },
                    {
                        text = _("設定 API Key…"),
                        keep_menu_open = true,
                        callback = function()
                            UIPanel.promptInput(
                                _("API Key"),
                                self.settings:get("api_key"),
                                "sk-...",
                                function(val)
                                    self.settings:set("api_key", val or "")
                                end,
                                true
                            )
                        end,
                    },
                    {
                        text = _("設定模型名稱…"),
                        keep_menu_open = true,
                        callback = function()
                            UIPanel.promptInput(
                                _("TTS 模型名稱"),
                                self.settings:get("api_model"),
                                "gpt-4o-mini-tts 或 tts-1",
                                function(val)
                                    if val and val ~= "" then
                                        self.settings:set("api_model", val)
                                    end
                                end
                            )
                        end,
                    },
                    {
                        text = _("設定自訂 HTTP 網址模板…"),
                        keep_menu_open = true,
                        callback = function()
                            UIPanel.promptInput(
                                _("自訂 HTTP URL"),
                                self.settings:get("custom_http_url"),
                                "http://192.168.1.100:5050/tts?text={{text}}&voice={{voice}}",
                                function(val)
                                    if val and val ~= "" then
                                        self.settings:set("custom_http_url", val)
                                    end
                                end
                            )
                        end,
                    },
                },
            },
            {
                text = _("睡眠定時器"),
                sub_item_table = {
                    {
                        text = _("關閉定時器"),
                        checked_func = function() return (tonumber(self.settings:get("sleep_timer_minutes")) or 0) == 0 end,
                        callback = function() self:armSleepTimer(0) end,
                    },
                    {
                        text = _("15 分鐘後停止"),
                        checked_func = function() return self.settings:get("sleep_timer_minutes") == 15 end,
                        callback = function() self:armSleepTimer(15) end,
                    },
                    {
                        text = _("30 分鐘後停止"),
                        checked_func = function() return self.settings:get("sleep_timer_minutes") == 30 end,
                        callback = function() self:armSleepTimer(30) end,
                    },
                    {
                        text = _("45 分鐘後停止"),
                        checked_func = function() return self.settings:get("sleep_timer_minutes") == 45 end,
                        callback = function() self:armSleepTimer(45) end,
                    },
                    {
                        text = _("60 分鐘後停止"),
                        checked_func = function() return self.settings:get("sleep_timer_minutes") == 60 end,
                        callback = function() self:armSleepTimer(60) end,
                    },
                    {
                        text = _("讀完本頁後停止"),
                        checked_func = function() return self.settings:get("stop_after_current_page") == true end,
                        callback = function()
                            local next_v = not self.settings:get("stop_after_current_page")
                            self.settings:set("stop_after_current_page", next_v)
                        end,
                    },
                },
            },
            {
                text = _("朗讀與翻頁選項"),
                sub_item_table = {
                    {
                        text = _("自動翻頁"),
                        checked_func = function() return self.settings:get("auto_page_turn") == true end,
                        callback = function()
                            self.settings:set("auto_page_turn", not self.settings:get("auto_page_turn"))
                        end,
                    },
                    {
                        text = _("朗讀底線標示"),
                        checked_func = function() return self.settings:get("underline_reading") == true end,
                        keep_menu_open = true,
                        callback = function()
                            local nv = not self.settings:get("underline_reading")
                            self.settings:set("underline_reading", nv)
                            if not nv then
                                self:clearUnderline()
                            end
                            UIPanel.showToast(nv and _("已開啟朗讀底線標示") or _("已關閉朗讀底線標示"), 2)
                        end,
                    },
                    {
                        text = _("朗讀期間防止裝置自動休眠"),
                        checked_func = function() return self.settings:get("prevent_standby") == true end,
                        callback = function()
                            self.settings:set("prevent_standby", not self.settings:get("prevent_standby"))
                        end,
                    },
                    {
                        text = _("翻頁時顯示頁碼提示"),
                        checked_func = function() return self.settings:get("show_status_toast") == true end,
                        callback = function()
                            self.settings:set("show_status_toast", not self.settings:get("show_status_toast"))
                        end,
                    },
                    {
                        text = _("音訊輸出播放器設定"),
                        sub_item_table = self:buildAudioBackendSubMenu(),
                    },
                    {
                        text = _("藍牙喚醒前置靜音"),
                        sub_item_table = {
                            {
                                text = _("關閉 0 ms"),
                                checked_func = function() return (tonumber(self.settings:get("bt_lead_silence_ms")) or 450) == 0 end,
                                callback = function() self.settings:set("bt_lead_silence_ms", 0) end,
                            },
                            {
                                text = _("短 250 ms"),
                                checked_func = function() return (tonumber(self.settings:get("bt_lead_silence_ms")) or 450) == 250 end,
                                callback = function() self.settings:set("bt_lead_silence_ms", 250) end,
                            },
                            {
                                text = _("標準 450 ms"),
                                checked_func = function() return (tonumber(self.settings:get("bt_lead_silence_ms")) or 450) == 450 end,
                                callback = function() self.settings:set("bt_lead_silence_ms", 450) end,
                            },
                            {
                                text = _("較長 650 ms"),
                                checked_func = function() return (tonumber(self.settings:get("bt_lead_silence_ms")) or 450) == 650 end,
                                callback = function() self.settings:set("bt_lead_silence_ms", 650) end,
                            },
                            {
                                text = _("最長 900 ms"),
                                checked_func = function() return (tonumber(self.settings:get("bt_lead_silence_ms")) or 450) == 900 end,
                                callback = function() self.settings:set("bt_lead_silence_ms", 900) end,
                            },
                        },
                    },
                    {
                        text = _("清除語音快取檔案"),
                        callback = function()
                            self.tts:clearCache()
                            UIPanel.showToast(_("已清除所有語音快取"), 2)
                        end,
                    },
                },
            },
            {
                text = _("藍牙與環境診斷"),
                sub_item_table = {
                    {
                        text = _("檢視音訊與環境診斷報告"),
                        callback = function()
                            self:showDiagnostics()
                        end,
                    },
                    {
                        text = _("檢視上次語音合成錯誤詳情"),
                        callback = function()
                            self:showLastError()
                        end,
                    },
                    {
                        text = _("透過 LIPC 開啟 Kindle 藍牙"),
                        callback = function()
                            local _, msg = KindleBT.enableBluetooth()
                            UIPanel.showToast(msg, 3)
                        end,
                    },
                    {
                        text = _("重新連線已配對的藍牙耳機"),
                        callback = function()
                            local _, msg = KindleBT.reconnectBluetooth()
                            UIPanel.showToast(msg, 3)
                        end,
                    },
                },
            },
        },
    }
end

return KindleTTS
