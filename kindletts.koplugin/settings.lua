-- Default configuration and settings persistence for KindleTTS KOReader plugin.

local Settings = {}

Settings.DEFAULTS = {
    -- TTS Backend: "azure", "gemini", "openai", "http_custom"
    backend = "azure",

    -- Microsoft Azure AI Speech
    azure_region = "eastasia",
    azure_key = "",
    azure_voice = "zh-TW-HsiaoChenNeural",

    -- Google Gemini TTS
    gemini_key = "",
    gemini_model = "gemini-2.5-flash-preview-tts",
    gemini_voice = "Aoede",

    -- OpenAI-compatible TTS API settings
    api_url = "https://api.openai.com/v1/audio/speech",
    api_key = "",
    api_model = "gpt-4o-mini-tts",
    api_voice = "nova",
    api_response_format = "wav",
    api_timeout = 30,

    -- Custom HTTP GET/POST TTS server template
    -- Placeholders: {{text}}, {{voice}}, {{speed}}
    custom_http_url = "http://192.168.43.1:5050/tts?text={{text}}&voice={{voice}}&speed={{speed}}",
    custom_http_method = "GET",

    -- Auto-updated voice catalog caches & timestamps
    azure_voices_cache = {},
    azure_voices_updated_at = 0,
    azure_voices_region = "",
    gemini_voices_cache = {},
    gemini_voices_updated_at = 0,
    openai_voices_cache = {},
    openai_voices_updated_at = 0,
    openai_voices_source = "",

    -- Playback & Speech settings
    speed = 1.0,               -- 0.5 to 2.0
    auto_page_turn = true,     -- Automatically advance pages until end of book
    prevent_standby = true,    -- Keep device awake while reading aloud
    underline_reading = true,  -- Real-time per-sentence underline using KOReader native underscore highlight
    show_status_toast = false, -- Show brief toast when turning pages
    max_empty_pages = 8,       -- Max consecutive image/blank pages to skip automatically

    -- Text splitting & prefetch pipeline (balanced for smooth zero-gap cross-page flow)
    max_chunk_chars = 220,     -- Target max characters per segment
    min_chunk_chars = 80,      -- Merge very short sentences smoothly
    prefetch_count = 3,        -- Number of upcoming segments to synthesize ahead
    cache_max_files = 120,     -- Max cached audio files to keep on disk

    -- Audio output backend: "auto", "android_mediaplayer", "kindle_gst_ffi", "gst_launch", "aplay", "paplay", "mpv", "ffplay", "custom"
    audio_backend = "auto",
    custom_player_cmd = "",    -- Command with {{file}} placeholder when audio_backend == "custom"
    bt_lead_silence_ms = 450,  -- Leading inaudible BT A2DP wake-up padding (ms) on Kindle Bluetooth

    -- Sleep timer in minutes (0 = off)
    sleep_timer_minutes = 0,
    stop_after_current_page = false,

    -- Saved per-book sentence index map: { [book_path] = { page = N, sentence = M } }
    book_progress = {},
}

Settings.AZURE_REGIONS = {
    { label = "東亞 - 香港 eastasia", value = "eastasia" },
    { label = "日本東部 - 東京 japaneast", value = "japaneast" },
    { label = "東南亞 - 新加坡 southeastasia", value = "southeastasia" },
    { label = "美國西部 westus", value = "westus" },
    { label = "美國東部 eastus", value = "eastus" },
}

Settings.AZURE_VOICES = {
    { label = "台灣女聲 曉臻 - zh-TW-HsiaoChenNeural", value = "zh-TW-HsiaoChenNeural" },
    { label = "台灣男聲 雲哲 - zh-TW-YunJheNeural", value = "zh-TW-YunJheNeural" },
    { label = "台灣女聲 曉雨 - zh-TW-HsiaoYuNeural", value = "zh-TW-HsiaoYuNeural" },
    { label = "中文女聲 曉曉 - zh-CN-XiaoxiaoNeural", value = "zh-CN-XiaoxiaoNeural" },
    { label = "中文男聲 雲希 - zh-CN-YunxiNeural", value = "zh-CN-YunxiNeural" },
    { label = "中文男聲 雲健 - zh-CN-YunjianNeural", value = "zh-CN-YunjianNeural" },
    { label = "中文女聲 曉伊 - zh-CN-XiaoyiNeural", value = "zh-CN-XiaoyiNeural" },
    { label = "中文男聲 雲揚 - zh-CN-YunyangNeural", value = "zh-CN-YunyangNeural" },
    { label = "中文女聲 曉辰 - zh-CN-XiaochenNeural", value = "zh-CN-XiaochenNeural" },
    { label = "中文女聲 曉涵 - zh-CN-XiaohanNeural", value = "zh-CN-XiaohanNeural" },
    { label = "粵語女聲 曉曼 - zh-HK-HiuMaanNeural", value = "zh-HK-HiuMaanNeural" },
    { label = "粵語男聲 雲龍 - zh-HK-WanLungNeural", value = "zh-HK-WanLungNeural" },
    { label = "英文多語 Ava - en-US-AvaMultilingualNeural", value = "en-US-AvaMultilingualNeural" },
    { label = "英文多語 Andrew - en-US-AndrewMultilingualNeural", value = "en-US-AndrewMultilingualNeural" },
    { label = "日文女聲 七海 - ja-JP-NanamiNeural", value = "ja-JP-NanamiNeural" },
}

Settings.GEMINI_VOICES = {
    { label = "Aoede - 溫柔自然女聲", value = "Aoede" },
    { label = "Kore - 沉穩清晰女聲", value = "Kore" },
    { label = "Zephyr - 明亮親切女聲", value = "Zephyr" },
    { label = "Puck - 自然活潑男聲", value = "Puck" },
    { label = "Charon - 低沉敘事男聲", value = "Charon" },
    { label = "Fenrir - 渾厚磁性男聲", value = "Fenrir" },
    { label = "Leda - 柔和年輕女聲", value = "Leda" },
    { label = "Orus - 穩重男聲", value = "Orus" },
    { label = "Sadaltager - 知性說書音", value = "Sadaltager" },
    { label = "Sulafat - 溫暖親切", value = "Sulafat" },
    { label = "Autonoe - 明快自然女聲", value = "Autonoe" },
    { label = "Callirrhoe - 輕鬆流暢女聲", value = "Callirrhoe" },
    { label = "Enceladus - 輕柔氣聲男聲", value = "Enceladus" },
    { label = "Iapetus - 清晰俐落男聲", value = "Iapetus" },
    { label = "Vindemiatrix - 溫和知性女聲", value = "Vindemiatrix" },
}

Settings.VOICE_PRESETS = {
    { label = "OpenAI - nova", value = "nova" },
    { label = "OpenAI - alloy", value = "alloy" },
    { label = "OpenAI - shimmer", value = "shimmer" },
    { label = "OpenAI - coral", value = "coral" },
    { label = "OpenAI - sage", value = "sage" },
    { label = "OpenAI - ash", value = "ash" },
    { label = "OpenAI - echo", value = "echo" },
    { label = "OpenAI - onyx", value = "onyx" },
    { label = "OpenAI - fable", value = "fable" },
    { label = "OpenAI - verse", value = "verse" },
    { label = "OpenAI - ballad", value = "ballad" },
    { label = "OpenAI - marin", value = "marin" },
    { label = "OpenAI - cedar", value = "cedar" },
}

Settings.SPEED_PRESETS = { 0.75, 0.9, 1.0, 1.15, 1.25, 1.4, 1.5, 1.75, 2.0 }

local VALID_BACKENDS = {
    azure = true,
    gemini = true,
    openai = true,
    http_custom = true,
}

local function deepCopy(val)
    if type(val) ~= "table" then
        return val
    end
    local copy = {}
    for k, v in pairs(val) do
        copy[k] = deepCopy(v)
    end
    return copy
end

function Settings:new(lua_settings_store)
    local o = {
        store = lua_settings_store,
        data = {},
    }
    setmetatable(o, self)
    self.__index = self
    o:load()
    return o
end

function Settings:load()
    self.data = deepCopy(Settings.DEFAULTS)
    if not self.store then
        return
    end
    for k, default_val in pairs(Settings.DEFAULTS) do
        local saved = self.store:readSetting(k)
        if saved ~= nil then
            if type(default_val) == "table" and type(saved) == "table" then
                self.data[k] = deepCopy(saved)
            elseif type(default_val) == type(saved) then
                self.data[k] = saved
            end
        end
    end
    -- Migrate any legacy removed offline backend setting safely back to Azure
    if not VALID_BACKENDS[self.data.backend] then
        self.data.backend = "azure"
    end
end

function Settings:get(key)
    local val = self.data[key]
    if val == nil then
        return Settings.DEFAULTS[key]
    end
    return val
end

function Settings:set(key, value)
    self.data[key] = value
    if self.store then
        self.store:saveSetting(key, value)
        self.store:flush()
    end
end

function Settings:saveBookProgress(book_path, page, sentence_idx)
    if not book_path or book_path == "" then
        return
    end
    local progress = self.data.book_progress
    if type(progress) ~= "table" then
        progress = {}
        self.data.book_progress = progress
    end
    progress[book_path] = {
        page = page,
        sentence = sentence_idx,
        updated_at = os.time(),
    }
    -- Keep at most 50 recent book entries
    local keys = {}
    for k in pairs(progress) do
        table.insert(keys, k)
    end
    if #keys > 50 then
        table.sort(keys, function(a, b)
            local ta = (progress[a] and progress[a].updated_at) or 0
            local tb = (progress[b] and progress[b].updated_at) or 0
            return ta < tb
        end)
        for i = 1, #keys - 50 do
            progress[keys[i]] = nil
        end
    end
    self:set("book_progress", progress)
end

function Settings:getBookProgress(book_path)
    if not book_path or type(self.data.book_progress) ~= "table" then
        return nil
    end
    return self.data.book_progress[book_path]
end

return Settings
