#!/usr/bin/env luajit
-- Standalone non-blocking HTTP/HTTPS fetcher for KindleTTS synthesis jobs.
-- Runs via KOReader's bundled `./luajit` so it works on jailbroken Kindles even when
-- system `curl` is missing or has outdated SSL CA certificates.
-- Supports:
--   * Raw audio binary responses (Azure Speech WAV, OpenAI WAV, custom HTTP WAV)
--   * Gemini REST API JSON responses (`response_mode = "gemini_pcm_json"`) -> Base64 decode -> 24kHz WAV
--   * Arbitrary extra HTTP headers (`extra_headers = { ["Header"] = "value" }`)
--   * Automatic fallback to `curl` when LuaSocket/LuaSec are not available.

package.path = table.concat({
    "common/?.lua",
    "frontend/?.lua",
    "/mnt/us/koreader/common/?.lua",
    "/mnt/us/koreader/frontend/?.lua",
    "./?.lua",
    package.path,
}, ";")
package.cpath = table.concat({
    "common/?.so",
    "libs/?.so",
    "/mnt/us/koreader/common/?.so",
    "/mnt/us/koreader/libs/?.so",
    "./?.so",
    package.cpath,
}, ";")

local M = {}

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

local function readAll(path, max_bytes)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = max_bytes and f:read(max_bytes) or f:read("*a")
    f:close()
    return data
end

local function writeAll(path, data)
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    f:write(data or "")
    f:close()
    return true
end

local function fileSize(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local sz = f:seek("end") or 0
    f:close()
    return sz
end

local function findCaBundle()
    local candidates = {
        "data/ca-bundle.crt",
        "certs/ca-bundle.crt",
        "/mnt/us/koreader/data/ca-bundle.crt",
        "/etc/ssl/certs/ca-certificates.crt",
        "/etc/ssl/cert.pem",
    }
    for _, p in ipairs(candidates) do
        if fileExists(p) then
            return p
        end
    end
    return nil
end

local function sanitizeSnippet(raw)
    if not raw or raw == "" then return "" end
    local s = raw:sub(1, 320):gsub("[%z\1-\8\11\12\14-\31]", " ")
    s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

-- Pure-Lua Base64 decoder (for Gemini TTS inlineData PCM audio).
local B64_MAP = {}
do
    local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    for i = 1, #chars do
        B64_MAP[string.byte(chars, i)] = i - 1
    end
end

function M.decodeBase64(data)
    if type(data) ~= "string" or data == "" then
        return ""
    end
    local out = {}
    local oidx = 0
    local n = #data
    local v1, v2, v3, v4
    local state = 0

    for i = 1, n do
        local b = string.byte(data, i)
        if b == 61 then -- '=' padding
            if state == 2 then
                oidx = oidx + 1
                out[oidx] = string.char(v1 * 4 + math.floor(v2 / 16))
            elseif state == 3 then
                local b1 = v1 * 4 + math.floor(v2 / 16)
                local b2 = (v2 % 16) * 16 + math.floor(v3 / 4)
                oidx = oidx + 1
                out[oidx] = string.char(b1, b2)
            end
            break
        end
        local val = B64_MAP[b]
        if val then
            state = state + 1
            if state == 1 then
                v1 = val
            elseif state == 2 then
                v2 = val
            elseif state == 3 then
                v3 = val
            else
                v4 = val
                local b1 = v1 * 4 + math.floor(v2 / 16)
                local b2 = (v2 % 16) * 16 + math.floor(v3 / 4)
                local b3 = (v3 % 4) * 64 + v4
                oidx = oidx + 1
                out[oidx] = string.char(b1, b2, b3)
                state = 0
            end
        end
    end
    return table.concat(out)
end

local function u16le(v)
    return string.char(v % 256, math.floor(v / 256) % 256)
end

local function u32le(v)
    return string.char(
        v % 256,
        math.floor(v / 256) % 256,
        math.floor(v / 65536) % 256,
        math.floor(v / 16777216) % 256
    )
end

function M.wrapPcmAsWav(pcm_bytes, sample_rate, channels, bits)
    sample_rate = tonumber(sample_rate) or 24000
    channels = tonumber(channels) or 1
    bits = tonumber(bits) or 16
    local data_size = #pcm_bytes
    local byte_rate = sample_rate * channels * (bits / 8)
    local block_align = channels * (bits / 8)
    local header = "RIFF"
        .. u32le(36 + data_size)
        .. "WAVE"
        .. "fmt "
        .. u32le(16)
        .. u16le(1)
        .. u16le(channels)
        .. u32le(sample_rate)
        .. u32le(byte_rate)
        .. u16le(block_align)
        .. u16le(bits)
        .. "data"
        .. u32le(data_size)
    return header .. pcm_bytes
end

-- Extract Base64 PCM from Gemini REST `generateContent` JSON and save as a standard WAV file.
function M.convertGeminiJsonToWav(json_path, out_wav_path)
    local raw = readAll(json_path)
    if not raw or raw == "" then
        return false, "Gemini 回傳空白回應"
    end

    -- Extract audio sample rate from mimeType if present (e.g. "audio/L16;codec=pcm;rate=24000")
    local rate = tonumber(raw:match("rate=(%d+)")) or 24000
    -- Match `"data": "<base64>"` inside `inlineData`
    local b64 = raw:match('"inlineData"%s*:%s*{[^}]*"data"%s*:%s*"([A-Za-z0-9+/=\r\n%-_]+)"')
        or raw:match('"data"%s*:%s*"([A-Za-z0-9+/=\r\n]+)"')

    if not b64 or #b64 < 64 then
        return false, "Gemini 回應中未包含音訊資料: " .. sanitizeSnippet(raw)
    end

    local pcm = M.decodeBase64(b64)
    if #pcm < 128 then
        return false, "Gemini 音訊解碼後資料過短"
    end

    -- If Gemini already returned RIFF/WAVE, write directly; otherwise wrap raw S16LE PCM in WAV header
    local wav_data = (pcm:sub(1, 4) == "RIFF") and pcm or M.wrapPcmAsWav(pcm, rate, 1, 16)
    local ok, werr = writeAll(out_wav_path, wav_data)
    if not ok then
        return false, "寫入 WAV 檔案失敗: " .. tostring(werr)
    end
    return true
end

-- Build actionable Traditional Chinese hint based on error type and URL.
function M.buildHint(url, status_code, err_text)
    local u = tostring(url or "")
    local e = tostring(err_text or ""):lower()

    if u:find("192.168.1.100", 1, true) then
        return "提示：API 網址仍是預設範例 IP (192.168.1.100)，請到「TTS 引擎與 API 設定」改成你的實際服務網址，或改選 Azure Speech / Gemini TTS。"
    end
    if u:find("speech.microsoft.com", 1, true) then
        if status_code == 401 or status_code == 403 then
            return "提示：Azure Speech 認證失敗 (401/403)，請確認 Azure Key 與 Region（區域，例如 eastasia / japaneast）必須與 Azure Portal 上建立的語音資源完全一致。"
        elseif status_code == 400 then
            return "提示：Azure Speech 回傳 400 Bad Request，常見原因：(1) Key 貼上時含空白、引號或複製錯欄位（需為「金鑰 1」）；(2) 在 Azure 建立的不是「語音服務 (Speech services)」資源；(3) 語音名稱或區域代碼不符。"
        end
    end
    if u:find("generativelanguage.googleapis.com", 1, true) then
        if status_code == 429 then
            return "提示：Gemini 免費版達到每分鐘請求上限 (429)，請稍候幾十秒再繼續，或改用每月免費 50 萬字免限流的 Azure Speech。"
        elseif status_code == 400 or status_code == 403 then
            return "提示：Gemini API Key 無效或模型名稱錯誤，請確認 Key 以 AIza 開頭（從 aistudio.google.com 申請）。"
        elseif e:find("finishreason", 1, true) or e:find("other", 1, true) then
            return "提示：Gemini TTS 對此片段回傳無音訊（常見於極短斷句、特殊符號或內容過濾），已自動重試仍無結果。"
        end
    end
    if status_code == 401 or status_code == 403 then
        return "提示：認證失敗 (401/403)，請檢查 API Key 是否填寫正確且有權限存取該語音模型。"
    end
    if status_code == 400 and u:find("openai.com", 1, true) then
        return "提示：OpenAI API 回傳 400，請確認語音角色已切換為 OpenAI 支援的名稱（例如 nova、alloy、shimmer），而非 zh-TW-HsiaoChenNeural。"
    end
    if status_code == 404 then
        return "提示：找不到端點 (404)，請確認 API 網址或模型名稱是否正確。"
    end
    if e:find("refused", 1, true) then
        return "提示：連線被拒絕，請確認伺服器已啟動、IP 與連接埠正確，且防火牆已放行。"
    end
    if e:find("timeout", 1, true) or e:find("timed out", 1, true) then
        return "提示：連線逾時，請確認裝置網路（Wi-Fi 或行動網路）暢通。"
    end
    if e:find("host", 1, true) or e:find("resolve", 1, true) or e:find("dns", 1, true) or e:find("no route", 1, true) or e:find("unreachable", 1, true) then
        return "提示：無法連線至伺服器，請確認裝置已連上網際網路（Wi-Fi 或行動網路）。"
    end
    return nil
end

function M.formatError(transport, url, status_code, detail, body_snippet)
    local parts = {}
    parts[#parts + 1] = string.format("網址: %s", tostring(url or ""))
    parts[#parts + 1] = string.format("傳輸方式: %s", tostring(transport or "unknown"))
    if status_code then
        parts[#parts + 1] = string.format("HTTP 狀態碼: %s", tostring(status_code))
    end
    if detail and detail ~= "" then
        parts[#parts + 1] = "錯誤訊息: " .. tostring(detail)
    end
    local snip = sanitizeSnippet(body_snippet)
    if snip ~= "" then
        parts[#parts + 1] = "伺服器回應: " .. snip
    end
    local hint = M.buildHint(url, tonumber(status_code), (detail or "") .. " " .. snip)
    if hint then
        parts[#parts + 1] = hint
    end
    return table.concat(parts, "\n")
end

-- Check if downloaded content looks like a JSON/HTML error page instead of audio.
function M.looksLikeTextError(filepath)
    local head = readAll(filepath, 256)
    if not head or #head == 0 then
        return true, "回傳內容為空"
    end
    local trimmed = head:gsub("^%s+", "")
    if trimmed:sub(1, 1) == "{" or trimmed:sub(1, 9):lower() == "<!doctype" or trimmed:sub(1, 5):lower() == "<html" then
        return true, sanitizeSnippet(head)
    end
    return false, nil
end

local function finalizeResponse(req, transport, url, status_num, raw_out_path, final_out_path)
    if req.response_mode == "text_raw" then
        return true
    end
    if req.response_mode == "gemini_pcm_json" then
        local ok_conv, cerr = M.convertGeminiJsonToWav(raw_out_path, final_out_path)
        if raw_out_path ~= final_out_path then
            os.remove(raw_out_path)
        end
        if not ok_conv then
            os.remove(final_out_path)
            return false, M.formatError(transport, url, status_num, cerr)
        end
        return true
    end

    local is_err_txt, snippet = M.looksLikeTextError(raw_out_path)
    if is_err_txt then
        os.remove(raw_out_path)
        return false, M.formatError(transport, url, status_num, "伺服器回傳非音訊內容", snippet)
    end

    local sz = fileSize(raw_out_path)
    if sz <= 44 then
        os.remove(raw_out_path)
        return false, M.formatError(transport, url, status_num, string.format("音訊檔案過小 (%d bytes)", sz))
    end
    return true
end

-- Strategy 1: KOReader native LuaSocket + LuaSec (works on Kindle without curl).
function M.fetchWithLuaSocket(req, out_path)
    local ok_http, http = pcall(require, "socket.http")
    local ok_ltn12, ltn12 = pcall(require, "ltn12")
    if not ok_http or not ok_ltn12 then
        return nil, "luasocket_unavailable"
    end

    local is_https = tostring(req.url or ""):match("^https://") ~= nil
    local https = nil
    if is_https then
        local ok_https, mod = pcall(require, "ssl.https")
        if not ok_https then
            return nil, "luasec_unavailable"
        end
        https = mod
    end

    local timeout = tonumber(req.timeout) or 30
    http.TIMEOUT = timeout
    if https then
        https.TIMEOUT = timeout
    end

    local body_data = nil
    if req.body_file and fileExists(req.body_file) then
        body_data = readAll(req.body_file) or ""
    end

    local dl_path = (req.response_mode == "gemini_pcm_json") and (out_path .. ".json") or out_path
    local current_url = req.url
    local method = (req.method or "GET"):upper()
    local max_redirects = 5

    for _ = 1, max_redirects do
        local headers = {
            ["User-Agent"] = "KindleTTS",
            ["Accept"] = "*/*",
            ["Connection"] = "close",
        }
        if req.content_type and req.content_type ~= "" then
            headers["Content-Type"] = req.content_type
        end
        if req.auth_header and req.auth_header ~= "" then
            headers["Authorization"] = req.auth_header
        end
        if type(req.extra_headers) == "table" then
            for hk, hv in pairs(req.extra_headers) do
                headers[hk] = hv
            end
        end

        local source = nil
        if method == "POST" or method == "PUT" then
            local payload = body_data or ""
            headers["Content-Length"] = tostring(#payload)
            if #payload > 0 then
                source = ltn12.source.string(payload)
            end
        end

        local out_fh, ferr = io.open(dl_path, "wb")
        if not out_fh then
            return false, M.formatError("LuaSocket", current_url, nil, "無法建立輸出檔: " .. tostring(ferr))
        end

        local req_tbl = {
            url = current_url,
            method = method,
            headers = headers,
            source = source,
            sink = ltn12.sink.file(out_fh),
            redirect = false,
        }

        local use_https = current_url:match("^https://") ~= nil
        local ok_req, code, resp_headers, status_line
        if use_https then
            if not https then
                local ok_s, mod = pcall(require, "ssl.https")
                if not ok_s then
                    return nil, "luasec_unavailable"
                end
                https = mod
                https.TIMEOUT = timeout
            end
            local ca = findCaBundle()
            req_tbl.protocol = "any"
            req_tbl.options = { "all" }
            if ca then
                req_tbl.verify = "peer"
                req_tbl.cafile = ca
            else
                req_tbl.verify = "none"
            end
            ok_req, code, resp_headers, status_line = https.request(req_tbl)
            if not ok_req and tostring(code):lower():find("certificate", 1, true) then
                local retry_fh = io.open(dl_path, "wb")
                if retry_fh then
                    req_tbl.verify = "none"
                    req_tbl.cafile = nil
                    req_tbl.sink = ltn12.sink.file(retry_fh)
                    if body_data and #body_data > 0 and (method == "POST" or method == "PUT") then
                        req_tbl.source = ltn12.source.string(body_data)
                    end
                    ok_req, code, resp_headers, status_line = https.request(req_tbl)
                end
            end
        else
            ok_req, code, resp_headers, status_line = http.request(req_tbl)
        end

        if not ok_req then
            os.remove(dl_path)
            return false, M.formatError("KOReader LuaSocket", current_url, nil, tostring(code))
        end

        local status_num = tonumber(code)
        if status_num and (status_num == 301 or status_num == 302 or status_num == 303 or status_num == 307 or status_num == 308) then
            local loc = resp_headers and (resp_headers["location"] or resp_headers["Location"])
            if loc and loc ~= "" then
                current_url = loc
                if status_num == 303 then
                    method = "GET"
                    body_data = nil
                end
            else
                break
            end
        else
            if not status_num or status_num < 200 or status_num >= 300 then
                local err_body = readAll(dl_path, 512) or ""
                os.remove(dl_path)
                local detail = "伺服器回傳錯誤狀態"
                if type(status_line) == "string" and status_line ~= "" then
                    detail = detail .. " (" .. sanitizeSnippet(status_line) .. ")"
                end
                if type(resp_headers) == "table" then
                    local diag_parts = {}
                    for _, hk in ipairs({
                        "x-microsoftspeechservices-errordetail",
                        "x-ms-error-code",
                        "apim-request-id",
                        "server",
                    }) do
                        local hv = resp_headers[hk]
                        if hv and tostring(hv) ~= "" then
                            diag_parts[#diag_parts + 1] = hk .. "=" .. tostring(hv)
                        end
                    end
                    if #diag_parts > 0 then
                        err_body = (err_body ~= "" and (err_body .. " | ") or "") .. table.concat(diag_parts, "; ")
                    end
                end
                return false, M.formatError("KOReader LuaSocket", current_url, code, detail, err_body)
            end

            return finalizeResponse(req, "KOReader LuaSocket", current_url, status_num, dl_path, out_path)
        end
    end

    os.remove(dl_path)
    return false, M.formatError("KOReader LuaSocket", current_url, nil, "HTTP 重新導向次數過多")
end

-- Strategy 2: Fallback to system `curl` while preserving HTTP status code and server error body.
function M.fetchWithCurl(req, out_path)
    local check = io.popen("command -v curl 2>/dev/null", "r")
    local curl_bin = check and check:read("*a") or ""
    if check then check:close() end
    curl_bin = curl_bin:gsub("%s+", "")
    if curl_bin == "" then
        return false, M.formatError("curl", req.url, nil, "系統找不到 curl，且無法載入 KOReader 內建網路模組 (LuaSocket)")
    end

    local dl_path = (req.response_mode == "gemini_pcm_json") and (out_path .. ".json") or out_path
    local timeout = tonumber(req.timeout) or 30
    local method = (req.method or "GET"):upper()
    local parts = {
        shellQuote(curl_bin),
        "-sSL",
        "--connect-timeout 10",
        "--max-time " .. tostring(timeout),
        "-X " .. shellQuote(method),
        "-H 'User-Agent: KindleTTS-KOReader/1.5'",
    }

    local ca = findCaBundle()
    if ca then
        parts[#parts + 1] = "--cacert " .. shellQuote(ca)
    end
    if req.content_type and req.content_type ~= "" then
        parts[#parts + 1] = "-H " .. shellQuote("Content-Type: " .. req.content_type)
    end
    if req.auth_header and req.auth_header ~= "" then
        parts[#parts + 1] = "-H " .. shellQuote("Authorization: " .. req.auth_header)
    end
    if type(req.extra_headers) == "table" then
        for hk, hv in pairs(req.extra_headers) do
            parts[#parts + 1] = "-H " .. shellQuote(tostring(hk) .. ": " .. tostring(hv))
        end
    end
    if req.body_file and fileExists(req.body_file) and (method == "POST" or method == "PUT") then
        parts[#parts + 1] = "--data-binary @" .. shellQuote(req.body_file)
    end

    local curl_err_file = dl_path .. ".curlerr"
    local code_file = dl_path .. ".httpcode"
    parts[#parts + 1] = "-o " .. shellQuote(dl_path)
    parts[#parts + 1] = "-w '%{http_code}'"
    parts[#parts + 1] = shellQuote(req.url)

    local cmd = table.concat(parts, " ") .. " > " .. shellQuote(code_file) .. " 2> " .. shellQuote(curl_err_file)
    local rc = os.execute(cmd)

    local http_code = (readAll(code_file) or ""):gsub("%s+", "")
    local curl_stderr = (readAll(curl_err_file) or ""):gsub("^%s+", ""):gsub("%s+$", "")
    os.remove(code_file)
    os.remove(curl_err_file)

    local status_num = tonumber(http_code)
    local ok_rc = (rc == 0 or rc == true)

    if not ok_rc then
        local body_snip = readAll(dl_path, 512) or ""
        os.remove(dl_path)
        return false, M.formatError("curl", req.url, status_num, curl_stderr ~= "" and curl_stderr or ("curl exit " .. tostring(rc)), body_snip)
    end

    if not status_num or status_num < 200 or status_num >= 300 then
        local body_snip = readAll(dl_path, 512) or ""
        os.remove(dl_path)
        return false, M.formatError("curl", req.url, http_code ~= "" and http_code or "unknown", "伺服器回傳非 2xx 狀態碼", body_snip)
    end

    return finalizeResponse(req, "curl", req.url, status_num, dl_path, out_path)
end

local function fetchOnce(req, out_path)
    local ok, err = M.fetchWithLuaSocket(req, out_path)
    if ok == true then
        return true
    end
    if ok == nil and (err == "luasocket_unavailable" or err == "luasec_unavailable") then
        if req.no_shell then
            return false, M.formatError("KOReader LuaSocket", req.url, nil, "無法載入 KOReader 內建網路模組 (" .. tostring(err) .. ")")
        end
        return M.fetchWithCurl(req, out_path)
    end
    return false, err
end

local function sleepSeconds(sec, no_shell)
    local ok_sock, socket = pcall(require, "socket")
    if ok_sock and socket and type(socket.sleep) == "function" then
        socket.sleep(sec)
    elseif not no_shell then
        os.execute("sleep " .. tostring(math.max(1, math.floor((tonumber(sec) or 1) + 0.5))))
    end
end

local function tryAzureBearerFallback(req, out_path, orig_err)
    local token_url = req.azure_token_url
    local sub_key = type(req.extra_headers) == "table" and req.extra_headers["Ocp-Apim-Subscription-Key"]
    if not token_url or token_url == "" or not sub_key or sub_key == "" then
        return false, orig_err
    end

    local tok_path = out_path .. ".aztok"
    local tok_req = {
        method = "POST",
        url = token_url,
        content_type = "application/x-www-form-urlencoded",
        extra_headers = {
            ["Ocp-Apim-Subscription-Key"] = sub_key,
        },
        response_mode = "text_raw",
        no_shell = req.no_shell,
        timeout = math.min(tonumber(req.timeout) or 20, 20),
    }

    local tok_ok, tok_err = fetchOnce(tok_req, tok_path)
    if not tok_ok then
        os.remove(tok_path)
        local te = tostring(tok_err or "")
        if te:find("HTTP 狀態碼: 401", 1, true) or te:find("HTTP 狀態碼: 403", 1, true) then
            return false, orig_err .. "\n\n[Azure 憑證檢查] issueToken 認證失敗 (401)：請確認 Azure Key 與 Region（區域）和 Azure Portal 上的語音資源完全一致（目前 Key 長度：" .. tostring(#sub_key) .. " 字元）。"
        end
        return false, orig_err .. "\n\n[Azure 憑證檢查] issueToken 也失敗（目前 Key 長度：" .. tostring(#sub_key) .. " 字元）：" .. te
    end

    local token = (readAll(tok_path) or ""):gsub("%s+", "")
    os.remove(tok_path)
    if #token < 20 then
        return false, orig_err
    end

    local retry_req = {}
    for k, v in pairs(req) do retry_req[k] = v end
    retry_req.auth_header = "Bearer " .. token
    retry_req.extra_headers = {}
    if type(req.extra_headers) == "table" then
        for hk, hv in pairs(req.extra_headers) do
            if hk ~= "Ocp-Apim-Subscription-Key" then
                retry_req.extra_headers[hk] = hv
            end
        end
    end
    local ok2, err2 = fetchOnce(retry_req, out_path)
    if ok2 then
        return true
    end
    return false, (err2 or orig_err) .. "\n\n[Azure 憑證檢查] Key 與區域已驗證通過（issueToken 成功），但語音合成仍被拒，請檢查上方伺服器詳細回應。"
end

function M.fetch(req, out_path)
    local ok, err = fetchOnce(req, out_path)
    if ok then
        return true
    end

    local err_str = tostring(err or "")
    local is_azure_400_401 = (type(req.azure_token_url) == "string" and req.azure_token_url ~= "")
        and (err_str:find("HTTP 狀態碼: 400", 1, true) ~= nil or err_str:find("HTTP 狀態碼: 401", 1, true) ~= nil)
    local is_gemini_no_audio = (req.response_mode == "gemini_pcm_json")
        and (err_str:find("未包含音訊資料", 1, true) ~= nil or err_str:find("finishReason", 1, true) ~= nil)
    local is_rate_or_5xx = err_str:find("HTTP 狀態碼: 429", 1, true) ~= nil
        or err_str:find("HTTP 狀態碼: 503", 1, true) ~= nil
        or err_str:find("HTTP 狀態碼: 500", 1, true) ~= nil

    if is_azure_400_401 then
        return tryAzureBearerFallback(req, out_path, err)
    elseif is_gemini_no_audio then
        -- Retry 1: use bare-text fallback payload (drops prompt wrapper which can trigger finishReason: OTHER on short chunks)
        if req.fallback_body_file and fileExists(req.fallback_body_file) then
            sleepSeconds(0.8, req.no_shell)
            local retry_req = {}
            for k, v in pairs(req) do retry_req[k] = v end
            retry_req.body_file = req.fallback_body_file
            local ok2, err2 = fetchOnce(retry_req, out_path)
            if ok2 then
                return true
            end
            -- Retry 2: one more attempt after short pause for transient Gemini OTHER glitches
            sleepSeconds(1.2, req.no_shell)
            local ok3, err3 = fetchOnce(retry_req, out_path)
            if ok3 then
                return true
            end
            return false, err3 or err2 or err
        else
            sleepSeconds(1.0, req.no_shell)
            local ok2, err2 = fetchOnce(req, out_path)
            if ok2 then
                return true
            end
            return false, err2 or err
        end
    elseif is_rate_or_5xx then
        local wait_s = err_str:find("429", 1, true) and 4 or 1.5
        sleepSeconds(wait_s, req.no_shell)
        local ok2, err2 = fetchOnce(req, out_path)
        if ok2 then
            return true
        end
        return false, err2 or err
    end

    return false, err
end

-- CLI entry point: luajit tts_http_fetch.lua <spec_lua_file> <output_file> <error_file>
if arg and arg[0] and arg[0]:match("tts_http_fetch%.lua$") then
    local spec_file = arg[1]
    local out_path = arg[2]
    local err_file = arg[3]

    if not spec_file or not out_path or not err_file then
        io.stderr:write("Usage: luajit tts_http_fetch.lua <spec_file> <output_file> <error_file>\n")
        os.exit(2)
    end

    local loader, lerr = loadfile(spec_file)
    if not loader then
        writeAll(err_file, "無法讀取請求設定檔: " .. tostring(lerr))
        os.exit(1)
    end
    local ok_load, req = pcall(loader)
    if not ok_load or type(req) ~= "table" then
        writeAll(err_file, "請求設定檔格式無效: " .. tostring(req))
        os.exit(1)
    end

    local ok, err = M.fetch(req, out_path)
    if not ok then
        writeAll(err_file, tostring(err or "未知網路錯誤"))
        os.exit(1)
    end
    os.exit(0)
end

return M
