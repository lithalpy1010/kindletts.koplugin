#!/usr/bin/env luajit
-- Pure-LuaJIT GStreamer WAV/PCM audio player for jailbroken Kindle devices.
-- Runs as a background child process using KOReader's bundled `./luajit` binary,
-- feeding raw PCM directly into Amazon's `mixersink` -> `audiomgrd` -> Bluetooth A2DP
-- without needing `wavparse`, `gst-launch`, or cross-compiled ARM binaries.
--
-- Can also be `require()`d as a module to use `M.parseWavHeader(path)` in tests.

local M = {}

local function readU16LE(bytes, offset)
    local b1, b2 = string.byte(bytes, offset, offset + 1)
    if not b1 or not b2 then return nil end
    return b1 + b2 * 256
end

local function readU32LE(bytes, offset)
    local b1, b2, b3, b4 = string.byte(bytes, offset, offset + 3)
    if not b1 or not b4 then return nil end
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

-- Parse a RIFF/WAVE file properly by walking chunks (never assumes a fixed 44-byte header).
-- Returns table { audio_format, channels, sample_rate, bits_per_sample, data_offset, data_size }
-- or nil, err_msg.
function M.parseWavHeader(filepath)
    local fh, err = io.open(filepath, "rb")
    if not fh then
        return nil, "cannot open file: " .. tostring(err)
    end

    local riff = fh:read(12)
    if not riff or #riff < 12 then
        fh:close()
        return nil, "file too short for RIFF header"
    end
    if string.sub(riff, 1, 4) ~= "RIFF" or string.sub(riff, 9, 12) ~= "WAVE" then
        fh:close()
        return nil, "not a RIFF/WAVE file"
    end

    local info = {}
    local pos = 12

    while true do
        local chunk_hdr = fh:read(8)
        if not chunk_hdr or #chunk_hdr < 8 then
            break
        end
        local chunk_id = string.sub(chunk_hdr, 1, 4)
        local chunk_size = readU32LE(chunk_hdr, 5)
        if not chunk_size then
            break
        end
        pos = pos + 8

        if chunk_id == "fmt " then
            local fmt_data = fh:read(chunk_size)
            if not fmt_data or #fmt_data < 16 then
                fh:close()
                return nil, "truncated fmt chunk"
            end
            info.audio_format = readU16LE(fmt_data, 1)
            info.channels = readU16LE(fmt_data, 3)
            info.sample_rate = readU32LE(fmt_data, 5)
            info.bits_per_sample = readU16LE(fmt_data, 15)
            pos = pos + chunk_size
            if chunk_size % 2 == 1 then
                fh:read(1)
                pos = pos + 1
            end
        elseif chunk_id == "data" then
            info.data_offset = pos
            info.data_size = chunk_size
            break
        else
            local skip = chunk_size + (chunk_size % 2)
            fh:seek("cur", skip)
            pos = pos + skip
        end
    end

    fh:close()

    if not info.sample_rate or not info.channels or not info.bits_per_sample then
        return nil, "missing fmt chunk in WAV"
    end
    if not info.data_offset then
        return nil, "missing data chunk in WAV"
    end
    return info
end

local function writePaddingFrames(dst, rate, channels, bits, ms, use_wakeup_dither)
    ms = tonumber(ms) or 0
    if ms <= 0 then
        return 0
    end
    local frames = math.floor((rate * ms) / 1000 + 0.5)
    if frames <= 0 then
        return 0
    end
    local bytes_per_sample = math.max(1, math.floor(bits / 8))
    local frame_bytes = bytes_per_sample * channels
    local total_bytes = frames * frame_bytes

    local unit
    if use_wakeup_dither and bits == 16 then
        -- Inaudible -90 dBFS (+1 / -1 LSB) dither wakes up Kindle mixersink & BT A2DP silence gates
        local pos = string.rep("\001\000", channels)
        local neg = string.rep("\255\255", channels)
        unit = pos .. neg
    elseif bits == 8 then
        unit = use_wakeup_dither and (string.rep("\128", channels) .. string.rep("\129", channels))
            or string.rep("\128", channels)
    else
        unit = string.rep("\000", frame_bytes)
    end

    local block_reps = math.max(1, math.floor(8192 / #unit))
    local block = string.rep(unit, block_reps)
    local left = total_bytes
    while left >= #block do
        dst:write(block)
        left = left - #block
    end
    if left > 0 then
        -- Align remainder to frame boundary
        local rem = left - (left % frame_bytes)
        if rem > 0 then
            local reps = math.ceil(rem / #unit)
            dst:write(string.rep(unit, reps):sub(1, rem))
        end
    end
    return total_bytes
end

-- Extract raw PCM payload from a WAV file into `pcm_path`, with optional Bluetooth wake-up lead/trail padding.
function M.extractRawPcm(wav_path, pcm_path, info, lead_ms, trail_ms)
    local src, err = io.open(wav_path, "rb")
    if not src then
        return false, "open wav failed: " .. tostring(err)
    end
    local dst, derr = io.open(pcm_path, "wb")
    if not dst then
        src:close()
        return false, "open pcm failed: " .. tostring(derr)
    end

    local rate = info.sample_rate or 24000
    local channels = info.channels or 1
    local bits = info.bits_per_sample or 16
    local lead = math.max(0, math.min(2000, tonumber(lead_ms) or 0))
    local trail = math.max(0, math.min(1000, tonumber(trail_ms) or 0))

    if lead > 0 then
        writePaddingFrames(dst, rate, channels, bits, lead, true)
    end

    src:seek("set", info.data_offset)
    local remaining = info.data_size or 0
    local chunk_bytes = 65536
    if remaining <= 0 then
        -- Streaming WAV with unknown data_size (0 or 0xFFFFFFFF): copy until EOF
        while true do
            local buf = src:read(chunk_bytes)
            if not buf or #buf == 0 then break end
            dst:write(buf)
        end
    else
        while remaining > 0 do
            local to_read = remaining < chunk_bytes and remaining or chunk_bytes
            local buf = src:read(to_read)
            if not buf or #buf == 0 then break end
            dst:write(buf)
            remaining = remaining - #buf
        end
    end

    if trail > 0 then
        writePaddingFrames(dst, rate, channels, bits, trail, false)
    end

    src:close()
    dst:close()
    return true
end

-- Build GStreamer pipeline description string for given version (1.0 or 0.10), sink, and WAV info.
function M.buildPipelineDesc(gst_major, sink_name, pcm_path, info)
    local escaped_path = pcm_path:gsub('"', '\\"')
    local rate = info.sample_rate or 24000
    local channels = info.channels or 1
    local bits = info.bits_per_sample or 16

    if gst_major == 1 then
        local fmt = "S16LE"
        if bits == 8 then
            fmt = "U8"
        elseif bits == 24 then
            fmt = "S24LE"
        elseif bits == 32 then
            fmt = "S32LE"
        end
        return string.format(
            'filesrc location="%s" ! audio/x-raw,format=%s,rate=%d,channels=%d,layout=interleaved ! %s',
            escaped_path, fmt, rate, channels, sink_name
        )
    else
        local signed = (bits == 8) and "false" or "true"
        return string.format(
            'filesrc location="%s" ! audio/x-raw-int,endianness=1234,signed=%s,width=%d,depth=%d,rate=%d,channels=%d ! %s',
            escaped_path, signed, bits, bits, rate, channels, sink_name
        )
    end
end

local function loadGStreamer()
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi then
        return nil, nil, "LuaJIT FFI unavailable"
    end

    ffi.cdef[[
        typedef struct _GstElement GstElement;
        typedef struct _GstBus GstBus;
        typedef struct _GstMessage GstMessage;
        typedef struct _GError {
            uint32_t domain;
            int code;
            char *message;
        } GError;

        void gst_init(int *argc, char ***argv);
        GstElement *gst_parse_launch(const char *pipeline_description, GError **error);
        int gst_element_set_state(GstElement *element, int state);
        GstBus *gst_element_get_bus(GstElement *element);
        GstMessage *gst_bus_timed_pop_filtered(GstBus *bus, uint64_t timeout, uint32_t types);
        void gst_object_unref(void *object);
        void gst_mini_object_unref(void *mini_object);
        void g_error_free(GError *error);
    ]]

    local candidates = {
        { name = "gstreamer-1.0", major = 1 },
        { name = "libgstreamer-1.0.so.0", major = 1 },
        { name = "gstreamer-0.10", major = 0 },
        { name = "libgstreamer-0.10.so.0", major = 0 },
    }

    for _, cand in ipairs(candidates) do
        local ok, lib = pcall(ffi.load, cand.name)
        if ok and lib then
            return lib, cand.major, ffi
        end
    end

    return nil, nil, "neither libgstreamer-1.0 nor libgstreamer-0.10 found"
end

function M.playFile(audio_path, preferred_sink, lead_ms, trail_ms)
    local lib, gst_major, ffi_or_err = loadGStreamer()
    if not lib then
        return false, ffi_or_err
    end
    local ffi = ffi_or_err

    lib.gst_init(nil, nil)

    if preferred_sink == "" or preferred_sink == "-" then
        preferred_sink = nil
    end

    local wav_info, wav_err = M.parseWavHeader(audio_path)
    local pcm_path = nil
    local sinks = preferred_sink and { preferred_sink } or { "mixersink", "autoaudiosink", "alsasink" }

    if wav_info then
        pcm_path = audio_path .. ".raw.pcm"
        local effective_lead = (lead_ms ~= nil) and tonumber(lead_ms) or 450
        local effective_trail = (trail_ms ~= nil) and tonumber(trail_ms) or 60
        local ok_pcm, pcm_err = M.extractRawPcm(audio_path, pcm_path, wav_info, effective_lead, effective_trail)
        if not ok_pcm then
            return false, pcm_err
        end
    end

    local GST_STATE_NULL = 1
    local GST_STATE_PLAYING = 4
    local GST_MESSAGE_EOS = 1
    local GST_MESSAGE_ERROR = 2
    local GST_CLOCK_TIME_NONE = ffi.new("uint64_t", 0xFFFFFFFFFFFFFFFFULL)

    local candidate_descs = {}
    for _, sink in ipairs(sinks) do
        if wav_info and pcm_path then
            candidate_descs[#candidate_descs + 1] = M.buildPipelineDesc(gst_major, sink, pcm_path, wav_info)
            -- Fallback pipeline with audioconvert ! audioresample for GStreamer 1.0 sinks requiring resampling
            local escaped_path = pcm_path:gsub('"', '\\"')
            local rate = wav_info.sample_rate or 22050
            local channels = wav_info.channels or 1
            if gst_major == 1 then
                candidate_descs[#candidate_descs + 1] = string.format(
                    'filesrc location="%s" ! audio/x-raw,format=S16LE,rate=%d,channels=%d,layout=interleaved ! audioconvert ! audioresample ! %s',
                    escaped_path, rate, channels, sink
                )
            else
                candidate_descs[#candidate_descs + 1] = string.format(
                    'filesrc location="%s" ! audio/x-raw-int,endianness=1234,signed=true,width=16,depth=16,rate=%d,channels=%d ! audioconvert ! audioresample ! %s',
                    escaped_path, rate, channels, sink
                )
            end
        else
            local escaped = audio_path:gsub('"', '\\"')
            candidate_descs[#candidate_descs + 1] = string.format('filesrc location="%s" ! decodebin ! audioconvert ! audioresample ! %s', escaped, sink)
        end
    end

    local pipeline = nil
    local last_err = "no pipeline created"

    for _, desc in ipairs(candidate_descs) do
        local gerr = ffi.new("GError*[1]")
        local cand = lib.gst_parse_launch(desc, gerr)
        if cand ~= nil then
            local ret = lib.gst_element_set_state(cand, GST_STATE_PLAYING)
            if ret ~= 0 then -- Not GST_STATE_CHANGE_FAILURE
                pipeline = cand
                break
            else
                last_err = "pipeline failed to enter PLAYING: " .. desc
                lib.gst_element_set_state(cand, GST_STATE_NULL)
                lib.gst_object_unref(cand)
            end
        elseif gerr[0] ~= nil then
            last_err = ffi.string(gerr[0].message)
            pcall(lib.g_error_free, gerr[0])
        end
    end

    if pipeline == nil then
        if pcm_path then os.remove(pcm_path) end
        return false, "gst playback failed: " .. tostring(last_err) .. (wav_err and (" (" .. wav_err .. ")") or "")
    end

    local bus = lib.gst_element_get_bus(pipeline)
    local ok_play = true
    local play_err = nil

    if bus ~= nil then
        local msg = lib.gst_bus_timed_pop_filtered(bus, GST_CLOCK_TIME_NONE, GST_MESSAGE_EOS + GST_MESSAGE_ERROR)
        if msg ~= nil then
            pcall(lib.gst_mini_object_unref, msg)
        else
            ok_play = false
            play_err = "gstreamer bus returned nil message"
        end
        lib.gst_object_unref(bus)
    end

    lib.gst_element_set_state(pipeline, GST_STATE_NULL)
    lib.gst_object_unref(pipeline)

    if pcm_path then
        os.remove(pcm_path)
    end

    return ok_play, play_err
end

-- CLI entry point when invoked directly: `luajit kindle_gst_play.lua <audio_file> [sink]`
if arg and arg[0] and arg[0]:match("kindle_gst_play%.lua$") then
    if arg[1] == "--probe" then
        local lib, major, err = loadGStreamer()
        if lib then
            io.stdout:write("OK:gstreamer-" .. (major == 1 and "1.0" or "0.10") .. "\n")
            os.exit(0)
        else
            io.stderr:write("ERR:" .. tostring(err) .. "\n")
            os.exit(1)
        end
    end

    local target = arg[1]
    local sink = arg[2]
    local lead_ms = arg[3] and tonumber(arg[3]) or nil
    local trail_ms = arg[4] and tonumber(arg[4]) or nil
    if not target or target == "" then
        io.stderr:write("Usage: luajit kindle_gst_play.lua <wav_or_audio_file> [sink] [lead_ms] [trail_ms]\n")
        os.exit(2)
    end

    local ok, err = M.playFile(target, sink, lead_ms, trail_ms)
    if not ok then
        io.stderr:write("kindle_gst_play error: " .. tostring(err) .. "\n")
        os.exit(1)
    end
    os.exit(0)
end

return M
