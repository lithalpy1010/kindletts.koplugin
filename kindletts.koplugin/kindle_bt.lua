-- Kindle LIPC Bluetooth helper & system audio diagnostics.
-- Gracefully degrades on non-Kindle or older speaker-only Kindle devices.

local KindleBT = {}

local function runCapture(cmd)
    local fh = io.popen(cmd .. " 2>/dev/null", "r")
    if not fh then
        return nil
    end
    local out = fh:read("*a")
    fh:close()
    if not out then
        return nil
    end
    return (out:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function commandExists(bin)
    local out = runCapture("command -v " .. bin)
    return out ~= nil and out ~= ""
end

function KindleBT.hasLipc()
    return commandExists("lipc-get-prop") and commandExists("lipc-set-prop")
end

-- Query current Kindle Bluetooth and audiomgrd status via LIPC.
function KindleBT.getStatus()
    local status = {
        lipc_available = KindleBT.hasLipc(),
        bt_enabled = nil,
        connected_device = nil,
        audio_output_connected = nil,
    }

    if not status.lipc_available then
        return status
    end

    local dev_name = runCapture("lipc-get-prop com.lab126.btfd BTconnectedDevName")
    if dev_name and dev_name ~= "" and not dev_name:match("err") then
        status.connected_device = dev_name
    end

    local audio_conn = runCapture("lipc-get-prop com.lab126.audiomgrd audioOutputConnected")
    if audio_conn == "1" then
        status.audio_output_connected = true
    elseif audio_conn == "0" then
        status.audio_output_connected = false
    end

    local bt_en = runCapture("lipc-get-prop com.lab126.btfd BTenable")
    if bt_en and bt_en:match("^1") then
        status.bt_enabled = true
    elseif bt_en and bt_en:match("^0") then
        status.bt_enabled = false
    end

    return status
end

local function isAndroidRuntime()
    local ok, mod = pcall(require, "android")
    return ok and type(mod) == "table" and mod.app ~= nil and mod.app.activity ~= nil and mod.app.activity.vm ~= nil
end

-- Enable Bluetooth radio via Kindle LIPC (works even on regions where Amazon hid BT toggle).
function KindleBT.enableBluetooth()
    if isAndroidRuntime() then
        return false, "Android 裝置直接支援內建喇叭播放，無需開啟 Kindle LIPC 藍牙（若要用藍牙耳機請直接從系統設定連線）"
    end
    if not KindleBT.hasLipc() then
        return false, "找不到 lipc-set-prop（非 Kindle 裝置或權限不足）"
    end
    local ok = os.execute("lipc-set-prop -s com.lab126.btfd BTenable 1:1 >/dev/null 2>&1")
    if ok == 0 or ok == true then
        return true, "已送出開啟藍牙指令（請在 Kindle 系統設定中確認耳機配對）"
    end
    return false, "啟用藍牙指令執行失敗"
end

-- Request Kindle btfd to reconnect the last paired audio headset.
function KindleBT.reconnectBluetooth()
    if isAndroidRuntime() then
        return false, "Android 裝置可直接用內建喇叭播放，無需 Kindle 藍牙重連"
    end
    if not KindleBT.hasLipc() then
        return false, "找不到 lipc-set-prop"
    end
    local ok = os.execute("lipc-set-prop com.lab126.btfd ensureBTconnection 1 >/dev/null 2>&1")
    if ok == 0 or ok == true then
        return true, "已請求重新連線藍牙音訊裝置"
    end
    return false, "重新連線藍牙失敗"
end

local DeviceABI = require("device_abi")

-- Build a human-readable diagnostics report for troubleshooting on Kindle & Android.
function KindleBT.buildDiagnostics(audio_player, settings, tts_backends)
    local lines = {}
    local is_android = (audio_player and audio_player.is_android)
        or (tts_backends and tts_backends.is_android)
        or isAndroidRuntime()

    if is_android then
        -- ZERO shell/io.popen calls on Android so we never disturb Android's MediaPlayer Binder!
        local ok_ffi, ffi = pcall(require, "ffi")
        local arch = (ok_ffi and ffi.arch) or "arm"
        local ok_sock = pcall(require, "socket.http")
        local ok_ssl = pcall(require, "ssl.https")
        local detected = audio_player and audio_player:detectBackend() or "android_mediaplayer"

        lines[#lines + 1] = "=== 全文朗讀環境診斷 (Android) ==="
        lines[#lines + 1] = "裝置環境: Android KOReader (arch=" .. tostring(arch) .. ")"
        lines[#lines + 1] = "音訊輸出: 內建喇叭（插上耳機或連藍牙時自動切換）"
        lines[#lines + 1] = ""
        lines[#lines + 1] = "1. 音訊播放器狀態:"
        lines[#lines + 1] = "  - 目前設定後端: " .. tostring(settings:get("audio_backend"))
        lines[#lines + 1] = "  - 自動偵測結果: " .. tostring(detected)
        lines[#lines + 1] = "  - Android MediaPlayer (JNI): 可用（免藍牙、免外部程式）"
        lines[#lines + 1] = ""
        lines[#lines + 1] = "2. TTS 合成環境:"
        lines[#lines + 1] = "  - 啟用後端: " .. tostring(settings:get("backend"))
        lines[#lines + 1] = "  - 網路傳輸模式: KOReader 內建 LuaSocket+LuaSec（純內部執行，免 curl）"
        lines[#lines + 1] = "  - HTTP/HTTPS 模組: " .. ((ok_sock and ok_ssl) and "完整可用" or (ok_sock and "僅 HTTP" or "不可用"))
    else
        local bt = KindleBT.getStatus()
        local audio_class = DeviceABI.getKindleAudioClass()

        lines[#lines + 1] = "=== Kindle TTS 環境診斷 ==="
        lines[#lines + 1] = "裝置環境: " .. DeviceABI.describe()
        lines[#lines + 1] = "音訊類型: " .. (audio_class == "legacy_alsa" and "內建喇叭/耳機孔 (ALSA)" or "藍牙音訊 (mixersink)")
        lines[#lines + 1] = ""
        lines[#lines + 1] = "1. 藍牙與 Kindle 音訊狀態 (LIPC):"
        if bt.lipc_available then
            lines[#lines + 1] = "  - LIPC 工具: 可用"
            lines[#lines + 1] = "  - 已連線藍牙裝置: " .. (bt.connected_device or "（未偵測到，請先在系統設定配對藍牙耳機）")
            local audio_str = "未知"
            if bt.audio_output_connected == true then
                audio_str = "已連線 (1)"
            elseif bt.audio_output_connected == false then
                audio_str = "未連線 (0)"
            end
            lines[#lines + 1] = "  - audiomgrd 音訊輸出: " .. audio_str
        else
            lines[#lines + 1] = "  - LIPC 工具: 不可用（非藍牙裝置或桌面環境）"
        end

        lines[#lines + 1] = ""
        lines[#lines + 1] = "2. 音訊播放器偵測:"
        local detected = audio_player:detectBackend()
        lines[#lines + 1] = "  - 目前設定後端: " .. tostring(settings:get("audio_backend"))
        lines[#lines + 1] = "  - 自動偵測結果: " .. tostring(detected or "無可用播放器")
        local has_ko_luajit = io.open("./luajit", "rb") or io.open("/mnt/us/koreader/luajit", "rb")
        if has_ko_luajit then
            has_ko_luajit:close()
            lines[#lines + 1] = string.format("  - %-16s %s", "luajit:", "已找到 (KOReader 內建)")
        else
            lines[#lines + 1] = string.format("  - %-16s %s", "luajit:", commandExists("luajit") and "已找到" or "無")
        end
        for _, tool in ipairs({ "gst-launch-1.0", "gst-launch-0.10", "aplay", "paplay", "mpv", "ffplay" }) do
            lines[#lines + 1] = string.format("  - %-16s %s", tool .. ":", commandExists(tool) and "已找到" or "無")
        end

        lines[#lines + 1] = ""
        lines[#lines + 1] = "3. TTS 合成環境:"
        lines[#lines + 1] = "  - 啟用後端: " .. tostring(settings:get("backend"))
        local ok_sock = pcall(require, "socket.http")
        local ok_ssl = pcall(require, "ssl.https")
        lines[#lines + 1] = "  - KOReader 內建 HTTP/HTTPS: " .. ((ok_sock and ok_ssl) and "可用 (LuaSocket+LuaSec)" or (ok_sock and "僅 HTTP" or "不可用"))
        lines[#lines + 1] = "  - 系統 curl: " .. (commandExists("curl") and "可用" or "無（將自動使用 KOReader 內建網路）")
    end

    if settings:get("backend") == "azure" then
        lines[#lines + 1] = "  - Azure 區域: " .. tostring(settings:get("azure_region"))
        lines[#lines + 1] = "  - Azure 語音: " .. tostring(settings:get("azure_voice"))
        lines[#lines + 1] = "  - Azure Key: " .. ((settings:get("azure_key") or "") ~= "" and "已設定" or "尚未設定")
        lines[#lines + 1] = "  - 語速: " .. tostring(settings:get("speed")) .. "x"
    elseif settings:get("backend") == "gemini" then
        lines[#lines + 1] = "  - Gemini 模型: " .. tostring(settings:get("gemini_model"))
        lines[#lines + 1] = "  - Gemini 語音: " .. tostring(settings:get("gemini_voice"))
        lines[#lines + 1] = "  - Gemini Key: " .. ((settings:get("gemini_key") or "") ~= "" and "已設定" or "尚未設定")
    elseif settings:get("backend") == "openai" then
        lines[#lines + 1] = "  - API 位址: " .. tostring(settings:get("api_url"))
        lines[#lines + 1] = "  - 模型: " .. tostring(settings:get("api_model"))
        lines[#lines + 1] = "  - 語音: " .. tostring(settings:get("api_voice"))
        lines[#lines + 1] = "  - 語速: " .. tostring(settings:get("speed")) .. "x"
    elseif settings:get("backend") == "http_custom" then
        lines[#lines + 1] = "  - 自訂網址: " .. tostring(settings:get("custom_http_url"))
    end

    local last_err = tts_backends and type(tts_backends.getLastError) == "function" and tts_backends:getLastError()
    if last_err and last_err ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = (is_android and "3." or "4.") .. " 上次語音合成錯誤詳情:"
        lines[#lines + 1] = last_err
    end

    return table.concat(lines, "\n")
end

return KindleBT
