-- Universal Kindle & Linux ABI / hardware detector in pure Lua.
-- Accurately distinguishes:
--   * "armhf"   : Kindle firmware 5.16.3+ (Scribe, PW5/6, Colorsoft, Basic 2022+, Oasis 3 hf), Kobo/PocketBook armhf
--   * "armel"   : Kindle firmware < 5.16.3 & legacy Kindles (Kindle 2/3/DX/4/Touch, PW1/2/3/4, Voyage, Oasis 1-3 sf)
--   * "aarch64" : 64-bit ARM Linux / future 64-bit e-readers
--   * "x86_64"  : 64-bit x86 desktop Linux / KOReader emulator
--
-- Inspects the ELF header of KOReader's own binary (`./luajit` or `/proc/self/exe`)
-- so ABI detection is 100% deterministic without guessing firmware strings.

local DeviceABI = {}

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

local function fileExists(path)
    if not path or path == "" then return false end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function runCapture(cmd)
    local fh = io.popen(cmd .. " 2>/dev/null", "r")
    if not fh then return "" end
    local out = fh:read("*a") or ""
    fh:close()
    return (out:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Parse an ELF binary's architecture and ARM float ABI directly from its 40-byte header.
function DeviceABI.detectFromElf(elf_path)
    local f = io.open(elf_path, "rb")
    if not f then
        return nil
    end
    local hdr = f:read(44)
    f:close()
    if not hdr or #hdr < 40 then
        return nil
    end
    -- Check ELF magic: 0x7F 'E' 'L' 'F'
    if string.sub(hdr, 1, 4) ~= "\127ELF" then
        return nil
    end

    local ei_class = string.byte(hdr, 5) -- 1 = 32-bit, 2 = 64-bit
    local e_machine = readU16LE(hdr, 19)

    if e_machine == 40 then -- EM_ARM (32-bit ARM)
        -- For 32-bit ELF, e_flags is at byte offset 36 (1-indexed: 37..40)
        local e_flags = readU32LE(hdr, 37) or 0
        -- EF_ARM_ABI_FLOAT_HARD = 0x00000400
        local is_hard_float = (math.floor(e_flags / 0x400) % 2) == 1
        if is_hard_float then
            return "armhf"
        else
            return "armel"
        end
    elseif e_machine == 183 then -- EM_AARCH64
        return "aarch64"
    elseif e_machine == 62 then -- EM_X86_64
        return "x86_64"
    elseif e_machine == 3 and ei_class == 1 then -- EM_386
        return "x86"
    end

    return nil
end

-- Detect the active device ABI ("armhf", "armel", "aarch64", "x86_64").
function DeviceABI.detect()
    -- Priority 1: Inspect KOReader's own binary or current running executable
    local elf_candidates = {
        "./luajit",
        "/mnt/us/koreader/luajit",
        "/proc/self/exe",
        "/bin/sh",
    }
    for _, path in ipairs(elf_candidates) do
        local abi = DeviceABI.detectFromElf(path)
        if abi then
            return abi
        end
    end

    -- Priority 2: Fallback via uname -m and dynamic linker presence
    local arch = runCapture("uname -m")
    if arch == "aarch64" or arch == "arm64" then
        return "aarch64"
    elseif arch == "x86_64" or arch == "amd64" then
        return "x86_64"
    elseif arch:match("^arm") then
        if fileExists("/lib/ld-linux-armhf.so.3") or fileExists("/usr/lib/ld-linux-armhf.so.3") then
            return "armhf"
        end
        return "armel"
    end

    return "armhf"
end

-- Read Kindle firmware version string if available (for diagnostics display).
function DeviceABI.getKindleFirmware()
    local f = io.open("/etc/prettyversion.txt", "r")
    if f then
        local txt = f:read("*a") or ""
        f:close()
        txt = txt:gsub("^%s+", ""):gsub("%s+$", "")
        if txt ~= "" then
            return txt
        end
    end
    local f2 = io.open("/etc/version.txt", "r")
    if f2 then
        local line = f2:read("*l") or ""
        f2:close()
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" then
            return line
        end
    end
    return nil
end

-- Detect whether this Kindle uses Bluetooth (mixersink/audiomgrd) or legacy speaker/3.5mm ALSA.
function DeviceABI.getKindleAudioClass()
    -- Check if Bluetooth audio daemon (audiomgrd / btfd) or mixersink plugin exists
    local has_bt_lipc = runCapture("command -v lipc-get-prop") ~= ""
    if has_bt_lipc then
        local audio_prop = runCapture("lipc-get-prop com.lab126.audiomgrd audioOutputConnected")
        if audio_prop == "0" or audio_prop == "1" then
            return "bt_mixersink"
        end
        local bt_prop = runCapture("lipc-get-prop com.lab126.btfd BTenable")
        if bt_prop ~= "" and not bt_prop:match("err") then
            return "bt_mixersink"
        end
    end

    -- Check for legacy Kindle hardware ALSA sound card (Kindle 2/3/DX/4/Touch/PW1)
    local cards = io.open("/proc/asound/cards", "r")
    if cards then
        local content = cards:read("*a") or ""
        cards:close()
        if content:match("%d+%s+%[") and not content:match("no soundcards") then
            return "legacy_alsa"
        end
    end

    return "bt_mixersink"
end

-- Return human-readable summary string for diagnostics.
function DeviceABI.describe()
    local abi = DeviceABI.detect()
    local kernel = runCapture("uname -r")
    local fw = DeviceABI.getKindleFirmware()
    local parts = { "ABI=" .. tostring(abi) }
    if kernel ~= "" then
        parts[#parts + 1] = "Kernel=" .. kernel
    end
    if fw then
        parts[#parts + 1] = "FW=" .. fw
    end
    return table.concat(parts, " | ")
end

return DeviceABI
