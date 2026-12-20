-- Asynchronous TTS synthesis backends and on-disk audio cache manager.
-- Supports cloud & HTTP TTS engines:
--   1) "azure"       : Microsoft Azure AI Speech (SSML -> 24kHz WAV)
--   2) "gemini"      : Google Gemini TTS (REST API -> Base64 PCM -> 24kHz WAV)
--   3) "openai"      : OpenAI /v1/audio/speech and compatible endpoints
--   4) "http_custom" : Custom HTTP GET/POST TTS server with {{text}}, {{voice}}, {{speed}} placeholders
--
-- Online requests run via KOReader's built-in LuaSocket+LuaSec:
--   * On Kindle/Linux: asynchronous background worker via bundled `./luajit` + `scripts/tts_http_fetch.lua`
--   * On Android (or without standalone luajit): zero-fork in-process LuaSocket+LuaSec (no `curl`, no shell)

local TTSBackends = {}

local ok_lfs, lfs = pcall(require, "lfs")

local function shellQuote(str)
    return "'" .. tostring(str):gsub("'", "'\\''") .. "'"
end

local function fileExists(path)
    if not path or path == "" then return false end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function fileExistsAndNonEmpty(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local size = f:seek("end") or 0
    f:close()
    return size > 44 -- Must be larger than an empty WAV header
end

local function commandExists(bin)
    local fh = io.popen("command -v " .. bin .. " 2>/dev/null", "r")
    if not fh then return false end
    local out = fh:read("*a")
    fh:close()
    return out ~= nil and out:gsub("%s+", "") ~= ""
end

local function findLuajitBinary()
    if fileExists("./luajit") then
        return "./luajit"
    end
    if fileExists("/mnt/us/koreader/luajit") then
        return "/mnt/us/koreader/luajit"
    end
    if commandExists("luajit") then
        return "luajit"
    end
    return nil
end

-- Minimal JSON string encoder so we have zero external dependency issues.
local function jsonEscape(str)
    str = tostring(str or "")
    local replacements = {
        ["\\"] = "\\\\",
        ['"'] = '\\"',
        ["\b"] = "\\b",
        ["\f"] = "\\f",
        ["\n"] = "\\n",
        ["\r"] = "\\r",
        ["\t"] = "\\t",
    }
    return '"' .. str:gsub('[\\"\b\f\n\r\t]', replacements):gsub("[%z\1-\31]", function(c)
        return string.format("\\u%04x", string.byte(c))
    end) .. '"'
end

local function luaQuote(str)
    return string.format("%q", tostring(str or ""))
end

local function xmlEscape(str)
    str = tostring(str or "")
    -- Strip XML 1.0 illegal control characters (keeping \t \n \r)
    str = str:gsub("[%z\1-\8\11\12\14-\31]", "")
    return (str:gsub("&", "&amp;")
        :gsub("<", "&lt;")
        :gsub(">", "&gt;")
        :gsub('"', "&quot;")
        :gsub("'", "&apos;"))
end

function TTSBackends.urlEncode(str)
    str = tostring(str or "")
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

-- Simple deterministic 64-bit-ish hex hash in pure Lua (two 32-bit FNV-1a lanes) for cache keys.
function TTSBackends.hashKey(str)
    local h1 = 2166136261
    local h2 = 33554467
    for i = 1, #str do
        local b = string.byte(str, i)
        h1 = ((h1 * 16777619) + b) % 4294967296
        h2 = ((h2 * 16777213) + b + i) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

local function detectAndroidEnv()
    local ok, mod = pcall(require, "android")
    if ok and type(mod) == "table" and mod.app and mod.app.activity and mod.app.activity.vm ~= nil then
        return true
    end
    return false
end

local function mkdirRecursive(dir)
    if not dir or dir == "" then return false end
    if ok_lfs and type(lfs.mkdir) == "function" then
        local attr = lfs.attributes(dir)
        if attr and attr.mode == "directory" then
            return true
        end
        local prefix = dir:sub(1, 1) == "/" and "/" or ""
        local cur = prefix
        for part in dir:gmatch("[^/]+") do
            cur = (cur == "" or cur == "/") and (cur .. part) or (cur .. "/" .. part)
            lfs.mkdir(cur)
        end
        local attr2 = lfs.attributes(dir)
        return attr2 ~= nil and attr2.mode == "directory"
    end
    return false
end

function TTSBackends:new(opts)
    opts = opts or {}
    local is_android = opts.is_android
    if is_android == nil then
        is_android = detectAndroidEnv()
    end
    local o = {
        plugin_dir = opts.plugin_dir or ".",
        cache_dir = opts.cache_dir or "/tmp/kindletts_cache",
        is_android = is_android and true or false,
        jobs = {}, -- [cache_key] = { status = "pending"|"ready"|"error", path = ..., err = ..., pid = ..., started_at = ... }
        in_process_queue = {},
        _http_fetcher = opts.http_fetcher,
        last_error = nil,
    }
    setmetatable(o, self)
    self.__index = self
    o:ensureCacheDir()
    return o
end

function TTSBackends:ensureCacheDir()
    if mkdirRecursive(self.cache_dir) then
        return
    end
    if not self.is_android then
        os.execute("mkdir -p " .. shellQuote(self.cache_dir) .. " >/dev/null 2>&1")
    end
end

function TTSBackends:getLastError()
    return self.last_error
end

function TTSBackends:isRateLimitedBackend(settings)
    local b = settings:get("backend")
    -- Serialize Gemini prefetch to 1-ahead during playback to protect RPM quota
    return b == "gemini"
end

-- Backwards-compatible alias
TTSBackends.isHeavyLocalBackend = TTSBackends.isRateLimitedBackend

function TTSBackends:getCacheKey(text, settings)
    local backend = settings:get("backend")
    local voice
    if backend == "azure" then
        voice = settings:get("azure_voice") or "zh-TW-HsiaoChenNeural"
    elseif backend == "gemini" then
        voice = settings:get("gemini_voice") or "Aoede"
    else
        voice = settings:get("api_voice") or ""
    end
    local speed = string.format("%.2f", tonumber(settings:get("speed")) or 1.0)
    local model = settings:get("api_model") or ""
    local fmt = settings:get("api_response_format") or "wav"
    local extra = ""
    if backend == "azure" then
        extra = "azure|" .. (settings:get("azure_region") or "eastasia")
    elseif backend == "gemini" then
        extra = "gemini|" .. (settings:get("gemini_model") or "gemini-2.5-flash-preview-tts")
    elseif backend == "openai" then
        extra = (settings:get("api_url") or "") .. "|" .. model .. "|" .. fmt
    elseif backend == "http_custom" then
        extra = settings:get("custom_http_url") or ""
    end
    local raw = table.concat({ tostring(backend), extra, voice, speed, text }, "\0")
    return TTSBackends.hashKey(raw)
end

function TTSBackends:getAudioPath(cache_key, settings)
    local backend = settings:get("backend")
    local ext = "wav"
    if backend == "openai" then
        local fmt = (settings:get("api_response_format") or "wav"):lower()
        if fmt == "mp3" or fmt == "ogg" or fmt == "opus" or fmt == "flac" or fmt == "pcm" then
            ext = fmt
        end
    end
    return self.cache_dir .. "/tts_" .. cache_key .. "." .. ext
end

-- Write a Lua table spec file consumed by `scripts/tts_http_fetch.lua`.
local function writeHttpSpec(spec_path, spec)
    local lines = {
        "return {",
        "  method = " .. luaQuote(spec.method or "GET") .. ",",
        "  url = " .. luaQuote(spec.url or "") .. ",",
        "  content_type = " .. luaQuote(spec.content_type or "") .. ",",
        "  auth_header = " .. luaQuote(spec.auth_header or "") .. ",",
        "  body_file = " .. luaQuote(spec.body_file or "") .. ",",
        "  fallback_body_file = " .. luaQuote(spec.fallback_body_file or "") .. ",",
        "  azure_token_url = " .. luaQuote(spec.azure_token_url or "") .. ",",
        "  response_mode = " .. luaQuote(spec.response_mode or "raw") .. ",",
        "  timeout = " .. tostring(tonumber(spec.timeout) or 30) .. ",",
    }
    if type(spec.extra_headers) == "table" then
        lines[#lines + 1] = "  extra_headers = {"
        for hk, hv in pairs(spec.extra_headers) do
            lines[#lines + 1] = "    [" .. luaQuote(hk) .. "] = " .. luaQuote(hv) .. ","
        end
        lines[#lines + 1] = "  },"
    end
    lines[#lines + 1] = "}"

    local f, err = io.open(spec_path, "wb")
    if not f then
        return false, "無法寫入 HTTP 請求設定檔: " .. tostring(err)
    end
    f:write(table.concat(lines, "\n"))
    f:close()
    return true
end

function TTSBackends:buildHttpFetchCommand(spec, spec_path, tmp_path, err_path)
    local luajit = findLuajitBinary()
    local fetcher = self.plugin_dir .. "/scripts/tts_http_fetch.lua"

    if luajit and fileExists(fetcher) then
        local ok, werr = writeHttpSpec(spec_path, spec)
        if not ok then
            return nil, werr
        end
        return string.format(
            "%s %s %s %s %s",
            shellQuote(luajit),
            shellQuote(fetcher),
            shellQuote(spec_path),
            shellQuote(tmp_path),
            shellQuote(err_path)
        )
    end

    -- Fallback to direct curl if luajit helper is unavailable on desktop/Linux
    local parts = {
        "curl -sSL --connect-timeout 10",
        "--max-time " .. tostring(tonumber(spec.timeout) or 30),
        "-X " .. shellQuote(spec.method or "GET"),
    }
    if spec.content_type and spec.content_type ~= "" then
        parts[#parts + 1] = "-H " .. shellQuote("Content-Type: " .. spec.content_type)
    end
    if spec.auth_header and spec.auth_header ~= "" then
        parts[#parts + 1] = "-H " .. shellQuote("Authorization: " .. spec.auth_header)
    end
    if type(spec.extra_headers) == "table" then
        for hk, hv in pairs(spec.extra_headers) do
            parts[#parts + 1] = "-H " .. shellQuote(tostring(hk) .. ": " .. tostring(hv))
        end
    end
    if spec.body_file and spec.body_file ~= "" and (spec.method == "POST" or spec.method == "PUT") then
        parts[#parts + 1] = "--data-binary @" .. shellQuote(spec.body_file)
    end
    parts[#parts + 1] = shellQuote(spec.url)
    parts[#parts + 1] = "-o " .. shellQuote(tmp_path)
    return table.concat(parts, " ")
end

local function isHttpBackend(backend)
    return backend == "azure" or backend == "gemini" or backend == "openai" or backend == "http_custom"
end

function TTSBackends:shouldUseInProcessHttp(backend)
    if not isHttpBackend(backend) then
        return false
    end
    if self.is_android then
        return true
    end
    return findLuajitBinary() == nil
end

function TTSBackends:loadHttpFetcher()
    if self._http_fetcher then
        return self._http_fetcher
    end
    local script_path = self.plugin_dir .. "/scripts/tts_http_fetch.lua"
    if fileExists(script_path) then
        local ok, mod = pcall(dofile, script_path)
        if ok and type(mod) == "table" and type(mod.fetch) == "function" then
            self._http_fetcher = mod
            return mod
        end
    end
    local ok_req, mod_req = pcall(require, "scripts.tts_http_fetch")
    if ok_req and type(mod_req) == "table" and type(mod_req.fetch) == "function" then
        self._http_fetcher = mod_req
        return mod_req
    end
    return nil, "無法載入內建 HTTP 語音下載模組 (scripts/tts_http_fetch.lua)"
end

-- Build a structured HTTP request spec (and write any POST payload file) for cloud/HTTP TTS backends.
-- Zero shell/fork calls so this is 100% safe on Android KOReader.
function TTSBackends:buildHttpSpec(text, payload_path, settings)
    local backend = settings:get("backend")
    local speed = tonumber(settings:get("speed")) or 1.0
    local voice = settings:get("api_voice") or "nova"
    local timeout = tonumber(settings:get("api_timeout")) or 30

    if backend == "azure" then
        local raw_key = tostring(settings:get("azure_key") or "")
        -- Strip UTF-8 BOM, surrounding quotes, and ALL whitespace/newlines
        local azure_key = raw_key
            :gsub("^\239\187\191", "")
            :gsub("%s+", "")
            :gsub('^["\']+', "")
            :gsub('["\']+$', "")
        if azure_key == "" then
            return nil, "尚未設定 Azure Speech Key！\n請至「TTS 引擎與 API 設定 → 設定 Azure Speech Key」填入你在 Azure 語音資源申請的金鑰。"
        end
        if azure_key:lower():match("^https?://") then
            return nil, "Azure Speech Key 欄位看起來填成了網址！\n請到 Azure 語音資源 →「金鑰與端點」複製「金鑰 1 (KEY 1)」，不是端點網址。"
        end
        if not azure_key:match("^[!-~]+$") then
            return nil, string.format(
                "Azure Speech Key 包含無效或非英文數字字元（目前長度 %d 字元），請重新複製 Azure Portal 的「金鑰 1 (KEY 1)」。",
                #azure_key
            )
        end

        local region = tostring(settings:get("azure_region") or "eastasia")
            :gsub("%s+", "")
            :lower()
        if region == "" or not region:match("^[a-z0-9]+$") then
            return nil, "Azure 區域代碼格式無效：" .. tostring(region) .. "（正確範例：eastasia、japaneast、southeastasia）"
        end

        local az_voice = (settings:get("azure_voice") or "zh-TW-HsiaoChenNeural"):gsub("%s+", "")
        local xml_lang = az_voice:match("^([a-zA-Z]+%-[a-zA-Z]+)") or "zh-TW"
        local pct = math.floor((math.max(0.5, math.min(2.0, speed)) - 1.0) * 100 + 0.5)
        local escaped_text = xmlEscape(text)

        local inner_body = escaped_text
        if pct ~= 0 then
            local rate_str = (pct > 0) and ("+" .. tostring(pct) .. "%") or (tostring(pct) .. "%")
            inner_body = string.format("<prosody rate='%s'>%s</prosody>", rate_str, escaped_text)
        end

        local ssml = string.format(
            "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='%s'><voice xml:lang='%s' name='%s'>%s</voice></speak>",
            xmlEscape(xml_lang),
            xmlEscape(xml_lang),
            xmlEscape(az_voice),
            inner_body
        )
        local pf, perr = io.open(payload_path, "wb")
        if not pf then
            return nil, "無法寫入 SSML 暫存檔: " .. tostring(perr)
        end
        pf:write(ssml)
        pf:close()

        return {
            method = "POST",
            url = string.format("https://%s.tts.speech.microsoft.com/cognitiveservices/v1", region),
            azure_token_url = string.format("https://%s.api.cognitive.microsoft.com/sts/v1.0/issueToken", region),
            content_type = "application/ssml+xml",
            extra_headers = {
                ["Ocp-Apim-Subscription-Key"] = azure_key,
                ["X-Microsoft-OutputFormat"] = "riff-24khz-16bit-mono-pcm",
            },
            body_file = payload_path,
            timeout = timeout,
        }

    elseif backend == "gemini" then
        local gemini_key = (settings:get("gemini_key") or ""):gsub("^%s+", ""):gsub("%s+$", "")
        if gemini_key == "" then
            return nil, "尚未設定 Gemini API Key！\n請至 Google AI Studio (https://aistudio.google.com/apikey) 建立 AIza... 金鑰，再填入「設定 Google Gemini API Key」。"
        end
        local g_model = (settings:get("gemini_model") or "gemini-2.5-flash-preview-tts"):gsub("^%s+", ""):gsub("%s+$", "")
        local g_voice = settings:get("gemini_voice") or "Aoede"

        local prefix = "Say: "
        if speed >= 1.2 then
            prefix = "Say slightly faster: "
        elseif speed <= 0.85 then
            prefix = "Say slightly slower: "
        end

        local function buildGeminiBody(content_text)
            return string.format(
                '{"contents":[{"parts":[{"text":%s}]}],"generationConfig":{"responseModalities":["AUDIO"],"speechConfig":{"voiceConfig":{"prebuiltVoiceConfig":{"voiceName":%s}}}}}',
                jsonEscape(content_text),
                jsonEscape(g_voice)
            )
        end

        local pf, perr = io.open(payload_path, "wb")
        if not pf then
            return nil, "無法寫入 Gemini 請求暫存檔: " .. tostring(perr)
        end
        pf:write(buildGeminiBody(prefix .. text))
        pf:close()

        -- Write bare-text fallback body used automatically if Gemini returns finishReason: OTHER
        local fallback_path = payload_path .. ".fb.json"
        local ff = io.open(fallback_path, "wb")
        if ff then
            ff:write(buildGeminiBody(text))
            ff:close()
        end

        return {
            method = "POST",
            url = string.format("https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent", g_model),
            content_type = "application/json",
            extra_headers = {
                ["x-goog-api-key"] = gemini_key,
            },
            body_file = payload_path,
            fallback_body_file = fallback_path,
            response_mode = "gemini_pcm_json",
            timeout = math.max(timeout, 45),
        }

    elseif backend == "openai" then
        local api_url = settings:get("api_url")
        if not api_url or api_url == "" then
            return nil, "尚未設定 OpenAI 相容 TTS 的 API 網址"
        end
        local model = settings:get("api_model") or "gpt-4o-mini-tts"
        local fmt = settings:get("api_response_format") or "wav"
        local api_key = settings:get("api_key") or ""

        local json_body = string.format(
            '{"model":%s,"input":%s,"voice":%s,"speed":%.2f,"response_format":%s}',
            jsonEscape(model),
            jsonEscape(text),
            jsonEscape(voice),
            speed,
            jsonEscape(fmt)
        )
        local pf, perr = io.open(payload_path, "wb")
        if not pf then
            return nil, "無法寫入請求暫存檔: " .. tostring(perr)
        end
        pf:write(json_body)
        pf:close()

        return {
            method = "POST",
            url = api_url,
            content_type = "application/json",
            auth_header = (api_key ~= "") and ("Bearer " .. api_key) or "",
            body_file = payload_path,
            timeout = timeout,
        }

    elseif backend == "http_custom" then
        local tpl = settings:get("custom_http_url")
        if not tpl or tpl == "" then
            return nil, "尚未設定自訂 HTTP TTS 網址模板"
        end
        local method = (settings:get("custom_http_method") or "GET"):upper()
        local speed_str = string.format("%.2f", speed)
        local encoded_text = TTSBackends.urlEncode(text)
        local encoded_voice = TTSBackends.urlEncode(voice)

        local url = tpl
            :gsub("{{text}}", function() return encoded_text end)
            :gsub("{{voice}}", function() return encoded_voice end)
            :gsub("{{speed}}", function() return speed_str end)

        local body_file = ""
        local content_type = ""
        if method == "POST" then
            local pf, perr = io.open(payload_path, "wb")
            if not pf then
                return nil, "無法寫入 POST 文字檔: " .. tostring(perr)
            end
            pf:write(text)
            pf:close()
            body_file = payload_path
            content_type = "text/plain; charset=utf-8"
        end

        return {
            method = method,
            url = url,
            content_type = content_type,
            auth_header = "",
            body_file = body_file,
            timeout = timeout,
        }
    end

    return nil, "不支援的 TTS 後端: " .. tostring(backend)
end

-- Build the synchronous synthesis shell command for Kindle/Linux background workers.
function TTSBackends:buildSynthCommand(text, out_path, tmp_path, payload_path, settings, spec_path, err_path)
    local backend = settings:get("backend")
    spec_path = spec_path or (payload_path .. ".spec.lua")
    err_path = err_path or (payload_path .. ".err.log")

    if isHttpBackend(backend) then
        local spec, serr = self:buildHttpSpec(text, payload_path, settings)
        if not spec then
            return nil, serr
        end
        return self:buildHttpFetchCommand(spec, spec_path, tmp_path, err_path)
    end

    return nil, "未知或不支援的 TTS 後端: " .. tostring(backend)
end

-- Execute a single pending in-process HTTP synthesis job (zero fork / zero curl).
function TTSBackends:runInProcessJob(job)
    if not job or job.status ~= "pending" or not job.in_process then
        return job
    end

    if fileExistsAndNonEmpty(job.path) then
        job.status = "ready"
        return job
    end

    local fetcher, ferr = self:loadHttpFetcher()
    if not fetcher then
        job.status = "error"
        job.err = tostring(ferr)
        self.last_error = job.err
        if job.payload_path then os.remove(job.payload_path) end
        if job.fallback_path then os.remove(job.fallback_path) end
        return job
    end

    local ok, err = fetcher.fetch(job.spec, job.tmp_path)
    if job.payload_path then os.remove(job.payload_path) end
    if job.fallback_path then os.remove(job.fallback_path) end

    if ok and fileExistsAndNonEmpty(job.tmp_path) then
        os.remove(job.path)
        local renamed, rerr = os.rename(job.tmp_path, job.path)
        if renamed or fileExistsAndNonEmpty(job.path) then
            job.status = "ready"
        else
            os.remove(job.tmp_path)
            job.status = "error"
            job.err = "寫入快取音訊檔失敗: " .. tostring(rerr)
            self.last_error = job.err
        end
    else
        os.remove(job.tmp_path)
        if fileExists(job.path) and not fileExistsAndNonEmpty(job.path) then
            os.remove(job.path)
        end
        job.status = "error"
        local emsg = tostring(err or ""):gsub("^%s+", ""):gsub("%s+$", "")
        job.err = (emsg ~= "") and emsg or "語音合成失敗或回傳空白音訊（請確認網路連線、API 位址與金鑰設定）"
        self.last_error = job.err
    end

    return job
end

-- Run at most ONE queued in-process prefetch job while Android MediaPlayer plays in native thread.
function TTSBackends:stepInProcessPrefetch(exclude_key)
    while #self.in_process_queue > 0 do
        local key = table.remove(self.in_process_queue, 1)
        if key ~= exclude_key then
            local job = self.jobs[key]
            if job and job.status == "pending" and job.in_process then
                self:runInProcessJob(job)
                return true
            end
        end
    end
    return false
end

-- Request asynchronous synthesis for `text`. Safe to call multiple times (idempotent per cache key).
function TTSBackends:request(text, settings)
    self:ensureCacheDir()
    local key = self:getCacheKey(text, settings)
    local out_path = self:getAudioPath(key, settings)

    -- Already cached on disk?
    if fileExistsAndNonEmpty(out_path) then
        local job = { key = key, status = "ready", path = out_path }
        self.jobs[key] = job
        return job
    end

    -- Already running / queued?
    local existing = self.jobs[key]
    if existing and existing.status == "pending" then
        if not existing.in_process then
            self:pollJob(existing)
        end
        return existing
    end

    local tmp_path = out_path .. ".tmp"
    local payload_path = self.cache_dir .. "/req_" .. key .. ".txt"
    local spec_path = self.cache_dir .. "/spec_" .. key .. ".lua"
    local err_path = self.cache_dir .. "/err_" .. key .. ".log"
    local done_path = self.cache_dir .. "/done_" .. key .. ".flag"
    local pid_path = self.cache_dir .. "/pid_" .. key .. ".pid"

    os.remove(tmp_path)
    os.remove(err_path)
    os.remove(done_path)
    os.remove(pid_path)
    os.remove(spec_path)

    local backend = settings:get("backend")

    if not isHttpBackend(backend) then
        local msg = "請至「TTS 引擎與 API 設定」選擇微軟 Azure Speech、Google Gemini TTS、OpenAI 相容 API 或自訂 HTTP 伺服器。"
        self.last_error = msg
        local failed = { key = key, status = "error", path = out_path, err = msg }
        self.jobs[key] = failed
        return failed
    end

    -- Android (or any environment without standalone `luajit` binary):
    -- Run HTTP/HTTPS TTS in-process via KOReader's built-in LuaSocket+LuaSec (zero fork, zero curl!).
    if self:shouldUseInProcessHttp(backend) then
        local spec, build_err = self:buildHttpSpec(text, payload_path, settings)
        if not spec then
            self.last_error = build_err
            local failed = { key = key, status = "error", path = out_path, err = build_err }
            self.jobs[key] = failed
            return failed
        end
        spec.no_shell = self.is_android and true or false
        local job = {
            key = key,
            status = "pending",
            in_process = true,
            path = out_path,
            tmp_path = tmp_path,
            payload_path = payload_path,
            fallback_path = spec.fallback_body_file,
            spec = spec,
            started_at = os.time(),
        }
        self.jobs[key] = job
        self.in_process_queue[#self.in_process_queue + 1] = key
        return job
    end

    local cmd, build_err = self:buildSynthCommand(text, out_path, tmp_path, payload_path, settings, spec_path, err_path)
    if not cmd then
        self.last_error = build_err
        local failed = { key = key, status = "error", path = out_path, err = build_err }
        self.jobs[key] = failed
        return failed
    end

    -- Run synthesis asynchronously in background on Kindle/Linux.
    local script = string.format(
        "( ( %s 2>>%s && [ -s %s ] && mv -f %s %s && echo OK > %s || echo FAIL > %s; rm -f %s %s %s ) >/dev/null 2>&1 & echo $! > %s )",
        cmd,
        shellQuote(err_path),
        shellQuote(tmp_path),
        shellQuote(tmp_path),
        shellQuote(out_path),
        shellQuote(done_path),
        shellQuote(done_path),
        shellQuote(payload_path),
        shellQuote(payload_path .. ".fb.json"),
        shellQuote(spec_path),
        shellQuote(pid_path)
    )
    os.execute(script)

    local pid = nil
    local pf = io.open(pid_path, "r")
    if pf then
        pid = tonumber((pf:read("*a") or ""):match("%d+"))
        pf:close()
    end

    local job = {
        key = key,
        status = "pending",
        path = out_path,
        err_path = err_path,
        done_path = done_path,
        pid_path = pid_path,
        tmp_path = tmp_path,
        payload_path = payload_path,
        spec_path = spec_path,
        pid = pid,
        started_at = os.time(),
    }
    self.jobs[key] = job
    return job
end

-- Update job status by checking done flag / output file / timeout (or executing in-process HTTP fetch).
function TTSBackends:pollJob(job)
    if not job or job.status ~= "pending" then
        return job
    end

    if job.in_process then
        return self:runInProcessJob(job)
    end

    if fileExistsAndNonEmpty(job.path) then
        job.status = "ready"
        os.remove(job.done_path)
        os.remove(job.pid_path)
        os.remove(job.err_path)
        return job
    end

    local df = io.open(job.done_path, "r")
    if df then
        local flag = (df:read("*a") or ""):gsub("%s+", "")
        df:close()
        os.remove(job.done_path)
        os.remove(job.pid_path)
        if flag == "OK" and fileExistsAndNonEmpty(job.path) then
            job.status = "ready"
            os.remove(job.err_path)
        else
            job.status = "error"
            local ef = io.open(job.err_path, "r")
            local emsg = ef and ef:read("*a") or ""
            if ef then ef:close() end
            os.remove(job.err_path)
            os.remove(job.tmp_path)
            if fileExists(job.path) and not fileExistsAndNonEmpty(job.path) then
                os.remove(job.path)
            end
            emsg = emsg:gsub("^%s+", ""):gsub("%s+$", "")
            job.err = (emsg ~= "") and emsg or "語音合成失敗或回傳空白音訊（請確認網路連線、API 位址與語音引擎設定）"
            self.last_error = job.err
        end
        return job
    end

    -- Watchdog timeout
    if os.time() - (job.started_at or 0) > 120 then
        job.status = "error"
        job.err = "語音合成逾時（超過 120 秒無回應，請檢查網路連線）"
        self.last_error = job.err
        if job.pid and not self.is_android then
            os.execute(string.format("kill -TERM %d 2>/dev/null", job.pid))
        end
    end

    return job
end

-- Cancel all pending synthesis jobs (e.g., on stop/close document).
function TTSBackends:cancelAll()
    self.in_process_queue = {}
    for key, job in pairs(self.jobs) do
        if job.status == "pending" then
            if job.pid and not job.in_process and not self.is_android then
                os.execute(string.format("kill -TERM %d 2>/dev/null", job.pid))
            end
            if job.tmp_path then os.remove(job.tmp_path) end
            if job.done_path then os.remove(job.done_path) end
            if job.pid_path then os.remove(job.pid_path) end
            if job.payload_path then os.remove(job.payload_path) end
            if job.fallback_path then os.remove(job.fallback_path) end
            if job.spec_path then os.remove(job.spec_path) end
            self.jobs[key] = nil
        end
    end
end

-- Prune old cached audio files so device storage stays clean (zero fork when lfs is available).
function TTSBackends:pruneCache(max_files)
    max_files = tonumber(max_files) or 120
    if max_files < 10 then max_files = 10 end

    if ok_lfs and type(lfs.dir) == "function" then
        local attr = lfs.attributes(self.cache_dir)
        if not attr or attr.mode ~= "directory" then
            return
        end
        local entries = {}
        for name in lfs.dir(self.cache_dir) do
            if name:sub(1, 4) == "tts_" then
                local full = self.cache_dir .. "/" .. name
                local st = lfs.attributes(full)
                if st and st.mode == "file" then
                    entries[#entries + 1] = { path = full, mtime = st.modification or 0 }
                end
            end
        end
        if #entries > max_files then
            table.sort(entries, function(a, b) return a.mtime > b.mtime end)
            for i = max_files + 1, #entries do
                os.remove(entries[i].path)
            end
        end
        return
    end

    if self.is_android then
        return
    end

    local cmd = string.format(
        'ls -1t %s/tts_* 2>/dev/null | tail -n +%d | while IFS= read -r f; do rm -f "$f"; done >/dev/null 2>&1',
        shellQuote(self.cache_dir),
        max_files + 1
    )
    os.execute(cmd)
end

function TTSBackends:clearCache()
    self:cancelAll()
    self.jobs = {}

    if ok_lfs and type(lfs.dir) == "function" then
        local attr = lfs.attributes(self.cache_dir)
        if attr and attr.mode == "directory" then
            for name in lfs.dir(self.cache_dir) do
                if name:match("^tts_") or name:match("^req_") or name:match("^spec_")
                    or name:match("^err_") or name:match("^done_") or name:match("^pid_") then
                    os.remove(self.cache_dir .. "/" .. name)
                end
            end
        end
        return
    end

    if self.is_android then
        return
    end

    os.execute("rm -f " .. shellQuote(self.cache_dir) .. "/tts_* " .. shellQuote(self.cache_dir) .. "/req_* " .. shellQuote(self.cache_dir) .. "/spec_* " .. shellQuote(self.cache_dir) .. "/err_* " .. shellQuote(self.cache_dir) .. "/done_* " .. shellQuote(self.cache_dir) .. "/pid_* >/dev/null 2>&1")
end

return TTSBackends
