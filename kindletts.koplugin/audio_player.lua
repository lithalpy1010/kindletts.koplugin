-- Cross-platform non-blocking audio player controller for KOReader on Kindle & Linux.
-- Spawns audio playback in a background child process with PID tracking so KOReader UI
-- remains responsive during full-book playback.

local AudioPlayer = {}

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

local AndroidAudio = require("android_audio")
local DeviceABI = require("device_abi")

function AudioPlayer:new(opts)
    opts = opts or {}
    local is_android = opts.is_android
    if is_android == nil then
        is_android = AndroidAudio.isAvailable()
    end
    local o = {
        plugin_dir = opts.plugin_dir or ".",
        cache_dir = opts.cache_dir or "/tmp/kindletts",
        is_kindle = opts.is_kindle or false,
        is_android = is_android and true or false,
        pid_file = (opts.cache_dir or "/tmp/kindletts") .. "/player.pid",
        err_file = (opts.cache_dir or "/tmp/kindletts") .. "/player.err",
        current_pid = nil,
        detected_backend = nil,
        active_backend = nil,
        android_audio = nil,
    }
    setmetatable(o, self)
    self.__index = self
    return o
end

function AudioPlayer:probeKindleGstFfi()
    if self.is_android then
        return false
    end
    local luajit = findLuajitBinary()
    local script = self.plugin_dir .. "/scripts/kindle_gst_play.lua"
    if not luajit or not fileExists(script) then
        return false
    end
    local cmd = string.format("%s %s --probe >/dev/null 2>&1", shellQuote(luajit), shellQuote(script))
    local rc = os.execute(cmd)
    return rc == 0 or rc == true
end

-- Auto-detect best audio player backend for the current device & Kindle generation.
function AudioPlayer:detectBackend(force_refresh)
    if self.detected_backend and not force_refresh then
        return self.detected_backend
    end

    -- Android: ALWAYS use in-process JNI MediaPlayer (built-in speaker / headphones / BT).
    -- NEVER spawn shell subprocesses on Android, as fork() corrupts Android's MediaPlayer Binder.
    if self.is_android or AndroidAudio.isAvailable() then
        self.detected_backend = "android_mediaplayer"
        return self.detected_backend
    end

    if self.is_kindle then
        local audio_class = DeviceABI.getKindleAudioClass()
        if audio_class == "legacy_alsa" then
            -- Legacy Kindles with speaker / 3.5mm jack (Kindle 2/3/DX/4/Touch/PW1)
            if commandExists("aplay") then
                self.detected_backend = "aplay"
                return self.detected_backend
            end
            if self:probeKindleGstFfi() then
                self.detected_backend = "kindle_gst_ffi"
                return self.detected_backend
            end
            if commandExists("gst-launch-1.0") or commandExists("gst-launch-0.10") then
                self.detected_backend = "gst_launch"
                return self.detected_backend
            end
        else
            -- Modern & mid-gen Bluetooth Kindles (PW4/5/6, Oasis 1-3, Basic 10-11, Scribe, Colorsoft)
            if self:probeKindleGstFfi() then
                self.detected_backend = "kindle_gst_ffi"
                return self.detected_backend
            end
            if commandExists("gst-launch-1.0") or commandExists("gst-launch-0.10") then
                self.detected_backend = "gst_launch"
                return self.detected_backend
            end
            if commandExists("aplay") then
                self.detected_backend = "aplay"
                return self.detected_backend
            end
        end
    else
        -- Desktop / Linux / Kobo / emulator order
        for _, name in ipairs({ "paplay", "aplay", "mpv", "ffplay" }) do
            if commandExists(name) then
                self.detected_backend = name
                return self.detected_backend
            end
        end
        if self:probeKindleGstFfi() then
            self.detected_backend = "kindle_gst_ffi"
            return self.detected_backend
        end
        if commandExists("gst-launch-1.0") or commandExists("gst-launch-0.10") then
            self.detected_backend = "gst_launch"
            return self.detected_backend
        end
    end

    return nil
end

-- Build the shell command string to play `audio_file` synchronously (wrapped in background subshell by play()).
function AudioPlayer:buildCommand(audio_file, backend_setting, custom_cmd, lead_silence_ms, trail_silence_ms)
    local backend = backend_setting
    if not backend or backend == "auto" then
        backend = self:detectBackend()
    end

    if not backend then
        return nil, "找不到可用的音訊播放器（請檢查藍牙/GStreamer 或在設定中指定自訂播放器指令）"
    end

    if backend == "android_mediaplayer" then
        return nil, "Android 內建喇叭播放器直接透過 JNI 執行，無需外部命令列"
    end

    local qfile = shellQuote(audio_file)

    if backend == "custom" then
        if not custom_cmd or custom_cmd == "" then
            return nil, "已選擇自訂播放器，但尚未設定播放指令"
        end
        if custom_cmd:find("{{file}}", 1, true) then
            return (custom_cmd:gsub("{{file}}", function() return qfile end))
        end
        return custom_cmd .. " " .. qfile
    elseif backend == "kindle_gst_ffi" then
        local luajit = findLuajitBinary() or "luajit"
        local script = self.plugin_dir .. "/scripts/kindle_gst_play.lua"
        local sink = self.is_kindle and "mixersink" or "-"
        local lead = math.max(0, math.min(2000, tonumber(lead_silence_ms) or 450))
        local trail = math.max(0, math.min(1000, tonumber(trail_silence_ms) or 60))
        return string.format(
            "%s %s %s %s %d %d",
            shellQuote(luajit),
            shellQuote(script),
            qfile,
            shellQuote(sink),
            lead,
            trail
        )
    elseif backend == "gst_launch" then
        local gst = commandExists("gst-launch-1.0") and "gst-launch-1.0" or "gst-launch-0.10"
        local sink = self.is_kindle and "mixersink" or "autoaudiosink"
        return string.format("%s filesrc location=%s ! wavparse ! %s", gst, qfile, sink)
    elseif backend == "aplay" then
        return "aplay -q " .. qfile
    elseif backend == "paplay" then
        return "paplay " .. qfile
    elseif backend == "mpv" then
        return "mpv --no-video --really-quiet " .. qfile
    elseif backend == "ffplay" then
        return "ffplay -nodisp -autoexit -loglevel quiet " .. qfile
    end

    return nil, "不支援的音訊播放器後端: " .. tostring(backend)
end

local function nowSeconds()
    local ok, sock = pcall(require, "socket")
    if ok and sock and type(sock.gettime) == "function" then
        return sock.gettime()
    end
    return os.time()
end

-- Start non-blocking playback of `audio_file`.
function AudioPlayer:play(audio_file, backend_setting, custom_cmd, lead_silence_ms, trail_silence_ms)
    self:stop()

    if not fileExists(audio_file) then
        return false, "音訊檔案不存在: " .. tostring(audio_file)
    end

    local resolved_backend = backend_setting
    if not resolved_backend or resolved_backend == "auto" then
        resolved_backend = self:detectBackend()
    end

    -- Native Android in-process MediaPlayer (plays directly out of built-in speaker or headphones)
    if resolved_backend == "android_mediaplayer" or (self.is_android and resolved_backend ~= "custom") then
        if not self.android_audio then
            self.android_audio = AndroidAudio:new()
        end
        self.active_backend = "android_mediaplayer"
        local ok, err = self.android_audio:play(audio_file)
        if ok then
            self.play_started_at = nowSeconds()
            self.play_lead_ms = 0
        end
        return ok, err
    end

    local cmd, err = self:buildCommand(audio_file, resolved_backend, custom_cmd, lead_silence_ms, trail_silence_ms)
    if not cmd then
        return false, err
    end

    self.active_backend = resolved_backend
    os.remove(self.pid_file)
    os.remove(self.err_file)

    -- Launch in background and record exact child PID so we can poll completion & stop cleanly.
    local wrapped = string.format(
        "(%s > /dev/null 2>%s & echo $! > %s)",
        cmd,
        shellQuote(self.err_file),
        shellQuote(self.pid_file)
    )
    os.execute(wrapped)

    local pf = io.open(self.pid_file, "r")
    if pf then
        local pid_str = pf:read("*a")
        pf:close()
        local pid = tonumber(pid_str and pid_str:match("%d+"))
        self.current_pid = pid
    end

    if not self.current_pid then
        return false, "無法啟動音訊播放程序"
    end
    self.play_started_at = nowSeconds()
    self.play_lead_ms = (resolved_backend == "kindle_gst_ffi") and (tonumber(lead_silence_ms) or 0) or 0
    return true
end

-- Read exact duration in milliseconds from a RIFF/WAVE file header (handles arbitrary extra chunks).
function AudioPlayer.getWavDurationMs(path)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local header = f:read(4096)
    local total_size = f:seek("end") or 0
    f:close()
    if not header or #header < 44 then
        return nil
    end
    if header:sub(1, 4) ~= "RIFF" or header:sub(9, 12) ~= "WAVE" then
        return nil
    end
    local function u32le(s, pos)
        local b1, b2, b3, b4 = string.byte(s, pos, pos + 3)
        if not b4 then return nil end
        return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    end
    local byte_rate = nil
    local data_size = nil
    local pos = 13
    while pos + 8 <= #header do
        local cid = header:sub(pos, pos + 3)
        local csize = u32le(header, pos + 4)
        if not csize then break end
        local body_start = pos + 8
        if cid == "fmt " and csize >= 16 and body_start + 11 <= #header then
            byte_rate = u32le(header, body_start + 8)
        elseif cid == "data" then
            data_size = csize
            if data_size == 0 or data_size >= 0x7FFFFFF0 then
                data_size = math.max(0, total_size - (body_start - 1))
            end
            break
        end
        local step = 8 + csize + (csize % 2)
        if step <= 0 then break end
        pos = pos + step
    end
    if not byte_rate or byte_rate <= 0 or not data_size or data_size <= 0 then
        return nil
    end
    return math.floor((data_size / byte_rate) * 1000 + 0.5)
end

-- Return current playback position in milliseconds for visual page-turn timing sync.
function AudioPlayer:getPositionMs()
    if self.active_backend == "android_mediaplayer" and self.android_audio
        and type(self.android_audio.getPositionMs) == "function" then
        local pos = self.android_audio:getPositionMs()
        if type(pos) == "number" and pos >= 0 then
            return pos
        end
    end
    if not self.play_started_at then
        return 0
    end
    local elapsed_ms = math.floor((nowSeconds() - self.play_started_at) * 1000) - (self.play_lead_ms or 0)
    return math.max(0, elapsed_ms)
end

-- Check whether background audio playback is still running.
function AudioPlayer:isPlaying()
    if self.active_backend == "android_mediaplayer" and self.android_audio then
        return self.android_audio:isPlaying()
    end
    if not self.current_pid then
        return false
    end
    -- Fast check via /proc/<pid> on Linux/Kindle without spawning a shell if possible
    local stat = io.open("/proc/" .. tostring(self.current_pid) .. "/stat", "r")
    if stat then
        local content = stat:read("*a") or ""
        stat:close()
        -- Ignore zombie processes ('Z')
        local state = content:match("%)%s+(%a)")
        if state == "Z" then
            self.current_pid = nil
            return false
        end
        return true
    end
    -- Process ended
    self.current_pid = nil
    return false
end

function AudioPlayer:getLastError()
    if self.active_backend == "android_mediaplayer" and self.android_audio then
        return self.android_audio:getLastError()
    end
    if self.is_android then
        return nil
    end
    local f = io.open(self.err_file, "r")
    if not f then return nil end
    local msg = f:read("*a")
    f:close()
    if msg then
        msg = msg:gsub("^%s+", ""):gsub("%s+$", "")
        if msg ~= "" then return msg end
    end
    return nil
end

-- Stop any active playback immediately.
function AudioPlayer:stop()
    if self.android_audio then
        self.android_audio:stop()
    end
    if self.current_pid then
        local pid = self.current_pid
        self.current_pid = nil
        os.execute(string.format("kill -TERM %d 2>/dev/null; sleep 0.05; kill -KILL %d 2>/dev/null", pid, pid))
        os.remove(self.pid_file)
    elseif not self.is_android then
        os.remove(self.pid_file)
    end
end

return AudioPlayer
