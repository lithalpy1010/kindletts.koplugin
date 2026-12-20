-- Dynamic, auto-updating voice catalog for Azure Speech, Google Gemini TTS,
-- and OpenAI-compatible TTS servers.
-- Strictly curates and caps each provider to the Top 15 most popular, stable voices
-- (filtering out experimental/deprecated/colon-variant voices that can fail or bloat menus).
-- Uses KOReader's built-in LuaSocket+LuaSec via `scripts/tts_http_fetch.lua`
-- (zero curl, zero fork on Android) and caches lists + timestamps in Settings.

local Settings = require("settings")

local VoiceCatalog = {}

VoiceCatalog.MAX_VOICES = 15
local REFRESH_INTERVAL_SEC = 86400 -- Auto-refresh at most once every 24 hours

local function fileExists(path)
    if not path or path == "" then return false end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function readAll(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function tryDecodeJson(str)
    if type(str) ~= "string" or str == "" then return nil end
    for _, modname in ipairs({ "rapidjson", "json", "dkjson", "cjson" }) do
        local ok, mod = pcall(require, modname)
        if ok and type(mod) == "table" and type(mod.decode) == "function" then
            local dec_ok, res = pcall(mod.decode, str)
            if dec_ok and type(res) == "table" then
                return res
            end
        end
    end
    return nil
end

local function unescapeJsonStr(s)
    if not s then return "" end
    return (s:gsub("\\/", "/"):gsub('\\"', '"'):gsub("\\\\", "\\"))
end

local function safeStr(v)
    if type(v) == "string" then
        return v
    end
    return ""
end

-- Validate that a string is strictly well-formed UTF-8 and contains no U+FFFD replacement chars.
-- Used to auto-heal any corrupted cached voice labels from older plugin versions.
function VoiceCatalog.isValidUtf8(str)
    if type(str) ~= "string" then
        return false
    end
    if str:find("\239\191\189", 1, true) then
        return false
    end
    local i = 1
    local n = #str
    while i <= n do
        local b1 = string.byte(str, i)
        if b1 < 0x80 then
            i = i + 1
        elseif b1 >= 0xC2 and b1 <= 0xDF then
            local b2 = string.byte(str, i + 1)
            if not b2 or b2 < 0x80 or b2 > 0xBF then return false end
            i = i + 2
        elseif b1 >= 0xE0 and b1 <= 0xEF then
            local b2 = string.byte(str, i + 1)
            local b3 = string.byte(str, i + 2)
            if not b2 or not b3 then return false end
            if b1 == 0xE0 and (b2 < 0xA0 or b2 > 0xBF) then return false end
            if b1 == 0xED and (b2 < 0x80 or b2 > 0x9F) then return false end
            if b1 ~= 0xE0 and b1 ~= 0xED and (b2 < 0x80 or b2 > 0xBF) then return false end
            if b3 < 0x80 or b3 > 0xBF then return false end
            i = i + 3
        elseif b1 >= 0xF0 and b1 <= 0xF4 then
            local b2 = string.byte(str, i + 1)
            local b3 = string.byte(str, i + 2)
            local b4 = string.byte(str, i + 3)
            if not b2 or not b3 or not b4 then return false end
            if b1 == 0xF0 and (b2 < 0x90 or b2 > 0xBF) then return false end
            if b1 == 0xF4 and (b2 < 0x80 or b2 > 0x8F) then return false end
            if b1 ~= 0xF0 and b1 ~= 0xF4 and (b2 < 0x80 or b2 > 0xBF) then return false end
            if b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then return false end
            i = i + 4
        else
            return false
        end
    end
    return true
end

-- UTF-8-safe label cleaner: NEVER put multi-byte UTF-8 characters inside Lua `[...]` sets!
local function sanitizeLabel(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("[%z\1-\31%(%)]", ""):gsub("（", ""):gsub("）", ""))
end

-- Extract key/value string fields from a single JSON object text when no JSON lib is loaded.
local function extractJsonStringField(obj_str, key)
    local pat = '"' .. key .. '"%s*:%s*"([^"]*)"'
    local v = obj_str:match(pat)
    return v and unescapeJsonStr(v) or nil
end

-- Popularity priority order for Azure Neural voices (most widely used TW/CN/HK/EN/JP voices first)
local AZURE_POPULARITY_RANK = {
    ["zh-TW-HsiaoChenNeural"] = 1,
    ["zh-TW-YunJheNeural"] = 2,
    ["zh-TW-HsiaoYuNeural"] = 3,
    ["zh-CN-XiaoxiaoNeural"] = 4,
    ["zh-CN-YunxiNeural"] = 5,
    ["zh-CN-YunjianNeural"] = 6,
    ["zh-CN-XiaoyiNeural"] = 7,
    ["zh-CN-YunyangNeural"] = 8,
    ["zh-CN-XiaochenNeural"] = 9,
    ["zh-CN-XiaohanNeural"] = 10,
    ["zh-HK-HiuMaanNeural"] = 11,
    ["zh-HK-WanLungNeural"] = 12,
    ["en-US-AvaMultilingualNeural"] = 13,
    ["en-US-AndrewMultilingualNeural"] = 14,
    ["ja-JP-NanamiNeural"] = 15,
    -- Runner-up popular neural voices if any above are unavailable in a region
    ["zh-CN-XiaomengNeural"] = 16,
    ["zh-CN-XiaomoNeural"] = 17,
    ["zh-HK-HiuGaaiNeural"] = 18,
    ["en-US-EmmaMultilingualNeural"] = 19,
    ["ja-JP-KeitaNeural"] = 20,
}

local LOCALE_FALLBACK_RANK = {
    ["zh-TW"] = 30,
    ["zh-HK"] = 40,
    ["zh-CN"] = 50,
    ["en-US"] = 60,
    ["ja-JP"] = 70,
}

local LOCALE_LABEL = {
    ["zh-TW"] = "台灣",
    ["zh-HK"] = "粵語",
    ["zh-CN"] = "中文",
    ["en-US"] = "英文",
    ["ja-JP"] = "日文",
}

-- Strict validator: allow only standard GA Neural ShortNames (e.g. zh-TW-HsiaoChenNeural).
-- Rejects colon-suffixed DragonHD/experimental variants, non-ASCII IDs, or malformed values.
function VoiceCatalog.isValidAzureShortName(short_name)
    if type(short_name) ~= "string" or #short_name < 8 or #short_name > 64 then
        return false
    end
    if short_name:find(":", 1, true) then
        return false
    end
    return short_name:match("^[a-z][a-z]%-[A-Z][A-Z]%-[A-Za-z0-9]+Neural$") ~= nil
end

local function shouldIncludeAzureVoice(v)
    local short_name = safeStr(v.ShortName)
    local locale = safeStr(v.Locale)
    local status = safeStr(v.Status)
    if not VoiceCatalog.isValidAzureShortName(short_name) then
        return false
    end
    if status == "Deprecated" or status == "Preview" then
        return false
    end
    if AZURE_POPULARITY_RANK[short_name] then
        return true
    end
    -- Also allow brand-new GA zh-TW voices so new Taiwan voices appear automatically!
    if locale == "zh-TW" then
        return true
    end
    return false
end

local function formatAzureVoiceEntry(v)
    local short_name = safeStr(v.ShortName)
    local locale = safeStr(v.Locale)
    local local_name = safeStr(v.LocalName)
    if local_name == "" then
        local_name = safeStr(v.DisplayName)
    end
    if local_name == "" then
        local_name = short_name
    end
    -- UTF-8 safe strip of parentheses or control chars
    local_name = sanitizeLabel(local_name)
    local gender = (safeStr(v.Gender) == "Female") and "女聲" or ((safeStr(v.Gender) == "Male") and "男聲" or "語音")
    local loc_prefix = LOCALE_LABEL[locale] or locale
    local label = string.format("%s%s %s - %s", loc_prefix, gender, local_name, short_name)
    local rank = AZURE_POPULARITY_RANK[short_name]
    if not rank then
        -- Brand-new GA zh-TW voices rank right after existing zh-TW voices (priority 3.5 -> slot 4)
        rank = (locale == "zh-TW") and 3.5 or (LOCALE_FALLBACK_RANK[locale] or 99)
    end
    return {
        label = label,
        value = short_name,
        rank = rank,
    }
end

local function capTopN(list, max_n)
    max_n = max_n or VoiceCatalog.MAX_VOICES
    local out = {}
    for i = 1, math.min(#list, max_n) do
        local item = list[i]
        if type(item) == "table" and type(item.label) == "string" and type(item.value) == "string"
            and item.label ~= "" and item.value ~= "" then
            out[#out + 1] = {
                label = sanitizeLabel(item.label),
                value = item.value,
            }
        end
    end
    return out
end

-- Parse Azure `/cognitiveservices/voices/list` JSON into Top 15 popular stable entries.
function VoiceCatalog.parseAzureVoicesJson(raw_json)
    if type(raw_json) ~= "string" or raw_json == "" then
        return nil, "Azure 語音列表回應為空"
    end

    local entries = {}
    local seen = {}

    local decoded = tryDecodeJson(raw_json)
    if type(decoded) == "table" and #decoded > 0 then
        for _, v in ipairs(decoded) do
            if type(v) == "table" and shouldIncludeAzureVoice(v) then
                local sn = safeStr(v.ShortName)
                if not seen[sn] then
                    seen[sn] = true
                    entries[#entries + 1] = formatAzureVoiceEntry(v)
                end
            end
        end
    else
        for obj in raw_json:gmatch("{[^{}]-}") do
            local sn = extractJsonStringField(obj, "ShortName")
            if sn and sn ~= "" and not seen[sn] then
                local v = {
                    ShortName = sn,
                    LocalName = extractJsonStringField(obj, "LocalName"),
                    DisplayName = extractJsonStringField(obj, "DisplayName"),
                    Gender = extractJsonStringField(obj, "Gender"),
                    Locale = extractJsonStringField(obj, "Locale"),
                    Status = extractJsonStringField(obj, "Status"),
                }
                if shouldIncludeAzureVoice(v) then
                    seen[sn] = true
                    entries[#entries + 1] = formatAzureVoiceEntry(v)
                end
            end
        end
    end

    if #entries == 0 then
        return nil, "無法從 Azure 回應解析出語音角色"
    end

    table.sort(entries, function(a, b)
        if a.rank ~= b.rank then
            return a.rank < b.rank
        end
        return a.value < b.value
    end)

    return capTopN(entries, VoiceCatalog.MAX_VOICES)
end

-- Parse Google Gemini Speech Generation docs (or JSON) for Top 15 most popular prebuilt voices.
function VoiceCatalog.parseGeminiVoicesDoc(raw_text)
    if type(raw_text) ~= "string" or raw_text == "" then
        return nil, "Gemini 語音說明頁回應為空"
    end

    local known_labels = {}
    local popularity = {}
    for i, item in ipairs(Settings.GEMINI_VOICES) do
        known_labels[item.value] = item.label
        popularity[item.value] = i
    end

    local found = {}
    local seen = {}

    local function addVoice(name)
        if type(name) ~= "string" or seen[name] then return end
        if not name:match("^[A-Z][A-Za-z][A-Za-z]+$") then return end
        seen[name] = true
        found[#found + 1] = {
            label = known_labels[name] or (name .. " - Gemini 語音"),
            value = name,
            rank = popularity[name] or 999,
        }
    end

    local decoded = tryDecodeJson(raw_text)
    if type(decoded) == "table" then
        local list = decoded.voices or decoded
        if type(list) == "table" then
            for _, item in ipairs(list) do
                if type(item) == "string" then
                    addVoice(item)
                elseif type(item) == "table" and type(item.name or item.id) == "string" then
                    addVoice(item.name or item.id)
                end
            end
        end
    end

    if #found == 0 then
        local section = raw_text
        local idx = raw_text:find("Zephyr", 1, true)
        if idx then
            section = raw_text:sub(math.max(1, idx - 500), math.min(#raw_text, idx + 12000))
        end

        for name in section:gmatch("<td[^>]*>%s*<code[^>]*>%s*([A-Z][A-Za-z]+)%s*</code>%s*</td>") do
            addVoice(name)
        end
        if #found < VoiceCatalog.MAX_VOICES then
            for name in section:gmatch("<td[^>]*>%s*([A-Z][A-Za-z]+)%s*</td>%s*<td") do
                addVoice(name)
            end
        end
        if #found < VoiceCatalog.MAX_VOICES then
            for name in section:gmatch("|%s*`?([A-Z][A-Za-z]+)`?%s*|%s*[A-Za-z]") do
                if known_labels[name] or (name ~= "Voice" and name ~= "Name" and name ~= "Style" and name ~= "Description") then
                    addVoice(name)
                end
            end
        end
    end

    if #found < 6 then
        return nil, "未在頁面中偵測到完整 Gemini 語音列表，已保留目前清單"
    end

    table.sort(found, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        return a.value < b.value
    end)

    return capTopN(found, VoiceCatalog.MAX_VOICES)
end

-- Parse OpenAI-compatible `/v1/audio/voices` or `/v1/voices` JSON response (capped at Top 15).
function VoiceCatalog.parseOpenAIVoicesJson(raw_json)
    if type(raw_json) ~= "string" or raw_json == "" then
        return nil, "語音列表回應為空"
    end

    local entries = {}
    local seen = {}
    local function addEntry(id, label)
        id = safeStr(id):gsub("^%s+", ""):gsub("%s+$", "")
        label = sanitizeLabel(safeStr(label))
        if id == "" or #id > 64 or seen[id] then return end
        seen[id] = true
        entries[#entries + 1] = {
            label = (label ~= "" and label ~= id) and (label .. " - " .. id) or id,
            value = id,
        }
    end

    local decoded = tryDecodeJson(raw_json)
    if type(decoded) == "table" then
        local arr = decoded.voices or decoded.data or decoded
        if type(arr) == "table" then
            for _, item in ipairs(arr) do
                if type(item) == "string" then
                    addEntry(item)
                elseif type(item) == "table" then
                    local id = item.id or item.voice or item.ShortName or item.name
                    local name = item.LocalName or item.display_name or item.label or item.name
                    addEntry(id, name)
                end
            end
        end
    else
        local arr_str = raw_json:match('"voices"%s*:%s*%[([^%]]+)%]')
        if arr_str then
            for v in arr_str:gmatch('"([^"]+)"') do
                addEntry(unescapeJsonStr(v))
            end
        end
    end

    if #entries == 0 then
        return nil, "無法從伺服器回應解析語音列表"
    end
    return capTopN(entries, VoiceCatalog.MAX_VOICES)
end

-- Compute added/removed diff counts between old list and new list.
function VoiceCatalog.diffLists(old_list, new_list)
    local old_map = {}
    local new_map = {}
    for _, item in ipairs(old_list or {}) do
        if type(item) == "table" and item.value then
            old_map[item.value] = true
        end
    end
    for _, item in ipairs(new_list or {}) do
        if type(item) == "table" and item.value then
            new_map[item.value] = true
        end
    end
    local added, removed = 0, 0
    for k in pairs(new_map) do
        if not old_map[k] then added = added + 1 end
    end
    for k in pairs(old_map) do
        if not new_map[k] then removed = removed + 1 end
    end
    return added, removed, #(new_list or {})
end

local function hasCorruptedUtf8(cached)
    if type(cached) ~= "table" then return false end
    for _, item in ipairs(cached) do
        if type(item) == "table" then
            if (type(item.label) == "string" and not VoiceCatalog.isValidUtf8(item.label))
                or (type(item.value) == "string" and not VoiceCatalog.isValidUtf8(item.value)) then
                return true
            end
        end
    end
    return false
end

-- Sanitize and enforce Top 15 cap on cached lists.
-- Also discards any corrupted UTF-8 cache (e.g. from older versions) so clean defaults show immediately.
local function sanitizeCachedList(provider, cached)
    if type(cached) ~= "table" or #cached == 0 then
        return nil
    end
    if hasCorruptedUtf8(cached) then
        return nil
    end
    local valid = {}
    local seen = {}
    for _, item in ipairs(cached) do
        if type(item) == "table" and type(item.label) == "string" and type(item.value) == "string"
            and item.label ~= "" and item.value ~= "" and not seen[item.value] then
            if provider == "azure" then
                if VoiceCatalog.isValidAzureShortName(item.value) then
                    seen[item.value] = true
                    local rank = AZURE_POPULARITY_RANK[item.value] or (item.value:match("^zh%-TW%-") and 3.5 or 99)
                    valid[#valid + 1] = { label = item.label, value = item.value, rank = rank }
                end
            else
                seen[item.value] = true
                valid[#valid + 1] = { label = item.label, value = item.value }
            end
        end
    end
    if #valid == 0 then
        return nil
    end
    if provider == "azure" then
        table.sort(valid, function(a, b)
            if a.rank ~= b.rank then return a.rank < b.rank end
            return a.value < b.value
        end)
    end
    return capTopN(valid, VoiceCatalog.MAX_VOICES)
end

-- Return the active Top 15 voice list for a provider (cached dynamic list or built-in defaults).
function VoiceCatalog.getVoices(provider, settings)
    if provider == "azure" then
        local cleaned = sanitizeCachedList("azure", settings and settings:get("azure_voices_cache"))
        if cleaned then
            return cleaned
        end
        return capTopN(Settings.AZURE_VOICES, VoiceCatalog.MAX_VOICES)
    elseif provider == "gemini" then
        local cleaned = sanitizeCachedList("gemini", settings and settings:get("gemini_voices_cache"))
        if cleaned then
            return cleaned
        end
        return capTopN(Settings.GEMINI_VOICES, VoiceCatalog.MAX_VOICES)
    elseif provider == "openai" then
        local cleaned = sanitizeCachedList("openai", settings and settings:get("openai_voices_cache"))
        if cleaned then
            return cleaned
        end
        return capTopN(Settings.VOICE_PRESETS, VoiceCatalog.MAX_VOICES)
    end
    return {}
end

function VoiceCatalog.needsAutoRefresh(provider, settings, now_ts)
    now_ts = now_ts or os.time()
    if provider == "azure" then
        local key = tostring(settings:get("azure_key") or ""):gsub("%s+", "")
        if key == "" then return false end
        if hasCorruptedUtf8(settings:get("azure_voices_cache")) then
            return true
        end
        local cur_region = tostring(settings:get("azure_region") or "eastasia"):gsub("%s+", ""):lower()
        local cached_region = tostring(settings:get("azure_voices_region") or "")
        local updated = tonumber(settings:get("azure_voices_updated_at")) or 0
        if cached_region ~= cur_region then
            return true
        end
        return (now_ts - updated) >= REFRESH_INTERVAL_SEC
    elseif provider == "gemini" then
        if hasCorruptedUtf8(settings:get("gemini_voices_cache")) then
            return true
        end
        local updated = tonumber(settings:get("gemini_voices_updated_at")) or 0
        return (now_ts - updated) >= REFRESH_INTERVAL_SEC
    elseif provider == "openai" then
        local api_url = tostring(settings:get("api_url") or "")
        if api_url == "" or api_url:find("api.openai.com", 1, true) then
            return false
        end
        if hasCorruptedUtf8(settings:get("openai_voices_cache")) then
            return true
        end
        local cached_src = tostring(settings:get("openai_voices_source") or "")
        local updated = tonumber(settings:get("openai_voices_updated_at")) or 0
        if cached_src ~= api_url then
            return true
        end
        return (now_ts - updated) >= REFRESH_INTERVAL_SEC
    end
    return false
end

local function loadFetcher(plugin_dir, override_fetcher)
    if override_fetcher then return override_fetcher end
    local p = (plugin_dir or ".") .. "/scripts/tts_http_fetch.lua"
    if fileExists(p) then
        local ok, mod = pcall(dofile, p)
        if ok and type(mod) == "table" and type(mod.fetch) == "function" then
            return mod
        end
    end
    local ok_r, mod_r = pcall(require, "scripts.tts_http_fetch")
    if ok_r and type(mod_r) == "table" and type(mod_r.fetch) == "function" then
        return mod_r
    end
    return nil
end

-- Synchronize Top 15 voice list for `provider` ("azure" | "gemini" | "openai").
function VoiceCatalog.syncProvider(provider, settings, opts)
    opts = opts or {}
    local fetcher = loadFetcher(opts.plugin_dir, opts.http_fetcher)
    if not fetcher then
        return false, "無法載入網路下載模組"
    end
    local cache_dir = opts.cache_dir or "/tmp/kindletts_cache"
    local tmp_path = cache_dir .. "/voices_" .. tostring(provider) .. ".tmp"
    local no_shell = opts.is_android and true or false
    local old_list = VoiceCatalog.getVoices(provider, settings)

    if provider == "azure" then
        local key = tostring(settings:get("azure_key") or "")
            :gsub("^\239\187\191", "")
            :gsub("%s+", "")
            :gsub('^["\']+', "")
            :gsub('["\']+$', "")
        if key == "" then
            return false, "請先設定 Azure Speech Key 再更新語音列表"
        end
        local region = tostring(settings:get("azure_region") or "eastasia"):gsub("%s+", ""):lower()
        local spec = {
            method = "GET",
            url = string.format("https://%s.tts.speech.microsoft.com/cognitiveservices/voices/list", region),
            extra_headers = {
                ["Ocp-Apim-Subscription-Key"] = key,
            },
            response_mode = "text_raw",
            no_shell = no_shell,
            timeout = 15,
        }
        local ok, ferr = fetcher.fetch(spec, tmp_path)
        if not ok then
            os.remove(tmp_path)
            return false, "更新 Azure 語音列表失敗：" .. tostring(ferr)
        end
        local raw = readAll(tmp_path)
        os.remove(tmp_path)
        local parsed, perr = VoiceCatalog.parseAzureVoicesJson(raw)
        if not parsed then
            return false, tostring(perr)
        end
        local added, removed, total = VoiceCatalog.diffLists(old_list, parsed)
        settings:set("azure_voices_cache", parsed)
        settings:set("azure_voices_region", region)
        settings:set("azure_voices_updated_at", os.time())
        return true, string.format("Azure 熱門前 %d 個語音角色已更新：新增 %d 個、移除 %d 個", total, added, removed), {
            added = added, removed = removed, total = total,
        }

    elseif provider == "gemini" then
        local spec = {
            method = "GET",
            url = "https://ai.google.dev/gemini-api/docs/speech-generation",
            response_mode = "text_raw",
            no_shell = no_shell,
            timeout = 15,
        }
        local ok, ferr = fetcher.fetch(spec, tmp_path)
        if not ok then
            os.remove(tmp_path)
            return false, "無法連線檢查 Gemini 語音列表：" .. tostring(ferr)
        end
        local raw = readAll(tmp_path)
        os.remove(tmp_path)
        local parsed, perr = VoiceCatalog.parseGeminiVoicesDoc(raw)
        if not parsed then
            settings:set("gemini_voices_updated_at", os.time())
            return false, tostring(perr)
        end
        local added, removed, total = VoiceCatalog.diffLists(old_list, parsed)
        settings:set("gemini_voices_cache", parsed)
        settings:set("gemini_voices_updated_at", os.time())
        return true, string.format("Gemini 熱門前 %d 個語音角色已更新：新增 %d 個、移除 %d 個", total, added, removed), {
            added = added, removed = removed, total = total,
        }

    elseif provider == "openai" then
        local api_url = tostring(settings:get("api_url") or "")
        local api_key = tostring(settings:get("api_key") or "")
        if api_url == "" or api_url:find("api.openai.com", 1, true) then
            local top_list = capTopN(Settings.VOICE_PRESETS, VoiceCatalog.MAX_VOICES)
            settings:set("openai_voices_cache", top_list)
            settings:set("openai_voices_source", api_url)
            settings:set("openai_voices_updated_at", os.time())
            return true, string.format("已載入 OpenAI 熱門前 %d 個語音角色", #top_list), {
                added = 0, removed = 0, total = #top_list,
            }
        end

        local base = api_url:gsub("/audio/speech/?$", ""):gsub("/speech/?$", "")
        local candidates = { base .. "/audio/voices", base .. "/voices" }
        local last_err = "伺服器未提供語音列表端點"
        for _, url in ipairs(candidates) do
            local spec = {
                method = "GET",
                url = url,
                auth_header = (api_key ~= "") and ("Bearer " .. api_key) or "",
                response_mode = "text_raw",
                no_shell = no_shell,
                timeout = 12,
            }
            local ok, ferr = fetcher.fetch(spec, tmp_path)
            if ok then
                local raw = readAll(tmp_path)
                os.remove(tmp_path)
                local parsed, perr = VoiceCatalog.parseOpenAIVoicesJson(raw)
                if parsed then
                    local added, removed, total = VoiceCatalog.diffLists(old_list, parsed)
                    settings:set("openai_voices_cache", parsed)
                    settings:set("openai_voices_source", api_url)
                    settings:set("openai_voices_updated_at", os.time())
                    return true, string.format("熱門前 %d 個語音角色已更新：新增 %d 個、移除 %d 個", total, added, removed), {
                        added = added, removed = removed, total = total,
                    }
                else
                    last_err = tostring(perr)
                end
            else
                os.remove(tmp_path)
                last_err = tostring(ferr)
            end
        end
        return false, "無法從此 API 伺服器取得語音列表：" .. tostring(last_err)
    end

    return false, "未知的語音服務: " .. tostring(provider)
end

return VoiceCatalog
