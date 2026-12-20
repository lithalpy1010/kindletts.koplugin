-- Native Android MediaPlayer controller via KOReader's embedded LuaJIT JNI FFI.
-- Plays WAV/MP3 audio directly through Android's built-in speaker (or connected
-- headphones / Bluetooth automatically via Android AudioManager STREAM_MUSIC)
-- with ZERO external binaries and ZERO fork()/os.execute() calls.

local AndroidAudio = {}

local ok_ffi, ffi = pcall(require, "ffi")

local JNI_VERSION_1_6 = 0x00010006
local JNI_OK = 0
local JNI_EDETACHED = -2
local STREAM_MUSIC = 3

-- Optional dependency override for deterministic unit testing off-device
local test_hooks = nil

function AndroidAudio._setTestHooks(hooks)
    test_hooks = hooks
end

local function getAndroidModule()
    if test_hooks and test_hooks.android ~= nil then
        return test_hooks.android
    end
    local ok, mod = pcall(require, "android")
    if ok and type(mod) == "table" then
        return mod
    end
    return nil
end

local function isNull(ptr)
    return ptr == nil or ptr == false
end

-- Run `fn(env)` with an attached JNIEnv* on the current thread.
-- Never calls fork()/os.execute() and always cleans up thread attachment.
local function withJniEnv(fn)
    if test_hooks and type(test_hooks.withJniEnv) == "function" then
        return test_hooks.withJniEnv(fn)
    end

    local android = getAndroidModule()
    if not android or not ok_ffi then
        return nil, "Android JNI 環境不可用"
    end

    -- If KOReader exposes android.jni:context, prefer it when available.
    local vm = android.app and android.app.activity and android.app.activity.vm
    if isNull(vm) then
        return nil, "找不到 Android JavaVM 執行個體"
    end

    if type(android.jni) == "table" and type(android.jni.context) == "function" then
        local ok_ctx, r1, r2 = pcall(function()
            return android.jni:context(vm, function(jni)
                return fn(jni.env)
            end)
        end)
        if not ok_ctx then
            return nil, "Android JNI 執行錯誤: " .. tostring(r1)
        end
        return r1, r2
    end

    -- Direct JavaVM attachment using KOReader's preloaded JNI FFI definitions.
    local env_ptr = ffi.new("JNIEnv*[1]")
    local need_detach = false
    local status = vm[0].GetEnv(vm, ffi.cast("void**", env_ptr), JNI_VERSION_1_6)
    if status == JNI_EDETACHED then
        local attach_rc = vm[0].AttachCurrentThread(vm, env_ptr, nil)
        if attach_rc ~= JNI_OK then
            return nil, "無法附加 Android JVM 執行緒 (rc=" .. tostring(attach_rc) .. ")"
        end
        need_detach = true
    elseif status ~= JNI_OK then
        return nil, "無法取得 JNIEnv (status=" .. tostring(status) .. ")"
    end

    local ok_call, r1, r2 = pcall(fn, env_ptr[0])
    if need_detach then
        pcall(function()
            vm[0].DetachCurrentThread(vm)
        end)
    end
    if not ok_call then
        return nil, "Android JNI 呼叫例外: " .. tostring(r1)
    end
    return r1, r2
end

local function makeJValueArgs(kind, val)
    if test_hooks and type(test_hooks.makeJValueArgs) == "function" then
        return test_hooks.makeJValueArgs(kind, val)
    end
    local args = ffi.new("jvalue[1]")
    if kind == "l" then
        args[0].l = val
    elseif kind == "i" then
        args[0].i = val
    end
    return args
end

local function cstrToLua(cstr)
    if test_hooks and type(test_hooks.cstrToLua) == "function" then
        return test_hooks.cstrToLua(cstr)
    end
    if type(cstr) == "string" then
        return cstr
    end
    if ok_ffi and cstr ~= nil then
        return ffi.string(cstr)
    end
    return tostring(cstr or "")
end

local function clearAndDescribeException(env)
    if env[0].ExceptionCheck(env) == 0 then
        return nil
    end
    local exc = env[0].ExceptionOccurred(env)
    env[0].ExceptionClear(env)
    if isNull(exc) then
        return "Android Java Exception"
    end

    local msg = "Android Java Exception"
    local cls = env[0].GetObjectClass(env, exc)
    if not isNull(cls) then
        local mid = env[0].GetMethodID(env, cls, "toString", "()Ljava/lang/String;")
        if not isNull(mid) then
            local jstr = env[0].CallObjectMethodA(env, exc, mid, nil)
            if env[0].ExceptionCheck(env) ~= 0 then
                env[0].ExceptionClear(env)
            elseif not isNull(jstr) then
                local cstr = env[0].GetStringUTFChars(env, jstr, nil)
                if not isNull(cstr) then
                    msg = cstrToLua(cstr)
                    env[0].ReleaseStringUTFChars(env, jstr, cstr)
                end
                env[0].DeleteLocalRef(env, jstr)
            end
        end
        env[0].DeleteLocalRef(env, cls)
    end
    env[0].DeleteLocalRef(env, exc)
    return msg
end

-- Check whether Android JNI MediaPlayer is available in this KOReader runtime.
function AndroidAudio.isAvailable()
    if test_hooks and type(test_hooks.withJniEnv) == "function" then
        return true
    end
    local android = getAndroidModule()
    if not android or not ok_ffi then
        return false
    end
    local vm = android.app and android.app.activity and android.app.activity.vm
    return not isNull(vm)
end

function AndroidAudio:new()
    local o = {
        mp_ref = nil,
        cls_ref = nil,
        mid_set_stream = nil,
        mid_set_ds = nil,
        mid_prepare = nil,
        mid_start = nil,
        mid_stop = nil,
        mid_reset = nil,
        mid_release = nil,
        mid_is_playing = nil,
        last_error = nil,
    }
    setmetatable(o, self)
    self.__index = self
    return o
end

function AndroidAudio:getLastError()
    return self.last_error
end

function AndroidAudio:_ensureClassLocked(env)
    if not isNull(self.cls_ref) then
        return true
    end
    local local_cls = env[0].FindClass(env, "android/media/MediaPlayer")
    local exc = clearAndDescribeException(env)
    if isNull(local_cls) or exc then
        return false, "無法載入 android.media.MediaPlayer: " .. tostring(exc or "FindClass returned NULL")
    end

    local global_cls = env[0].NewGlobalRef(env, local_cls)
    env[0].DeleteLocalRef(env, local_cls)
    if isNull(global_cls) then
        return false, "無法建立 MediaPlayer 類別 GlobalRef"
    end

    local mid_ctor = env[0].GetMethodID(env, global_cls, "<init>", "()V")
    local mid_set_ds = env[0].GetMethodID(env, global_cls, "setDataSource", "(Ljava/lang/String;)V")
    local mid_prepare = env[0].GetMethodID(env, global_cls, "prepare", "()V")
    local mid_start = env[0].GetMethodID(env, global_cls, "start", "()V")
    local mid_stop = env[0].GetMethodID(env, global_cls, "stop", "()V")
    local mid_reset = env[0].GetMethodID(env, global_cls, "reset", "()V")
    local mid_release = env[0].GetMethodID(env, global_cls, "release", "()V")
    local mid_is_playing = env[0].GetMethodID(env, global_cls, "isPlaying", "()Z")
    local exc2 = clearAndDescribeException(env)
    if exc2 or isNull(mid_ctor) or isNull(mid_set_ds) or isNull(mid_prepare)
        or isNull(mid_start) or isNull(mid_release) or isNull(mid_is_playing) then
        env[0].DeleteGlobalRef(env, global_cls)
        return false, "找不到 MediaPlayer 必要方法: " .. tostring(exc2 or "GetMethodID failed")
    end

    -- Optional STREAM_MUSIC routing (routes directly to built-in speaker or connected headphones)
    local mid_set_stream = env[0].GetMethodID(env, global_cls, "setAudioStreamType", "(I)V")
    if env[0].ExceptionCheck(env) ~= 0 then
        env[0].ExceptionClear(env)
        mid_set_stream = nil
    end

    -- Optional getCurrentPosition()I for real-time sentence highlight synchronization
    local mid_get_pos = env[0].GetMethodID(env, global_cls, "getCurrentPosition", "()I")
    if env[0].ExceptionCheck(env) ~= 0 then
        env[0].ExceptionClear(env)
        mid_get_pos = nil
    end

    self.cls_ref = global_cls
    self.mid_ctor = mid_ctor
    self.mid_set_stream = mid_set_stream
    self.mid_get_pos = mid_get_pos
    self.mid_set_ds = mid_set_ds
    self.mid_prepare = mid_prepare
    self.mid_start = mid_start
    self.mid_stop = mid_stop
    self.mid_reset = mid_reset
    self.mid_release = mid_release
    self.mid_is_playing = mid_is_playing
    return true
end

function AndroidAudio:_releasePlayerLocked(env)
    if isNull(self.mp_ref) then
        return
    end
    local mp = self.mp_ref
    self.mp_ref = nil

    if not isNull(self.mid_is_playing) and not isNull(self.mid_stop) then
        local playing = env[0].CallBooleanMethodA(env, mp, self.mid_is_playing, nil)
        if env[0].ExceptionCheck(env) ~= 0 then
            env[0].ExceptionClear(env)
            playing = 0
        end
        if playing ~= 0 then
            env[0].CallVoidMethodA(env, mp, self.mid_stop, nil)
            if env[0].ExceptionCheck(env) ~= 0 then
                env[0].ExceptionClear(env)
            end
        end
    end

    if not isNull(self.mid_reset) then
        env[0].CallVoidMethodA(env, mp, self.mid_reset, nil)
        if env[0].ExceptionCheck(env) ~= 0 then
            env[0].ExceptionClear(env)
        end
    end

    if not isNull(self.mid_release) then
        env[0].CallVoidMethodA(env, mp, self.mid_release, nil)
        if env[0].ExceptionCheck(env) ~= 0 then
            env[0].ExceptionClear(env)
        end
    end

    env[0].DeleteGlobalRef(env, mp)
end

-- Play an audio file (WAV/MP3/OGG) asynchronously via Android's built-in MediaPlayer.
function AndroidAudio:play(audio_path)
    self.last_error = nil
    if not audio_path or audio_path == "" then
        self.last_error = "音訊路徑為空"
        return false, self.last_error
    end

    local ok, err = withJniEnv(function(env)
        local cls_ok, cls_err = self:_ensureClassLocked(env)
        if not cls_ok then
            return false, cls_err
        end

        -- Cleanly release any previous MediaPlayer before creating a fresh instance
        self:_releasePlayerLocked(env)

        local local_mp = env[0].NewObjectA(env, self.cls_ref, self.mid_ctor, nil)
        local exc = clearAndDescribeException(env)
        if isNull(local_mp) or exc then
            return false, "建立 Android MediaPlayer 失敗: " .. tostring(exc or "NewObject returned NULL")
        end

        local global_mp = env[0].NewGlobalRef(env, local_mp)
        env[0].DeleteLocalRef(env, local_mp)
        if isNull(global_mp) then
            return false, "建立 MediaPlayer GlobalRef 失敗"
        end
        self.mp_ref = global_mp

        -- Route to STREAM_MUSIC so built-in speaker & media volume keys work out of the box
        if not isNull(self.mid_set_stream) then
            local stream_args = makeJValueArgs("i", STREAM_MUSIC)
            env[0].CallVoidMethodA(env, global_mp, self.mid_set_stream, stream_args)
            if env[0].ExceptionCheck(env) ~= 0 then
                env[0].ExceptionClear(env)
            end
        end

        local jpath = env[0].NewStringUTF(env, audio_path)
        local exc_str = clearAndDescribeException(env)
        if isNull(jpath) or exc_str then
            self:_releasePlayerLocked(env)
            return false, "建立音訊路徑字串失敗: " .. tostring(exc_str or "NewStringUTF returned NULL")
        end

        local ds_args = makeJValueArgs("l", jpath)
        env[0].CallVoidMethodA(env, global_mp, self.mid_set_ds, ds_args)
        env[0].DeleteLocalRef(env, jpath)
        local exc_ds = clearAndDescribeException(env)
        if exc_ds then
            self:_releasePlayerLocked(env)
            return false, "Android MediaPlayer 讀取音訊失敗 (" .. tostring(audio_path) .. "): " .. exc_ds
        end

        env[0].CallVoidMethodA(env, global_mp, self.mid_prepare, nil)
        local exc_prep = clearAndDescribeException(env)
        if exc_prep then
            self:_releasePlayerLocked(env)
            return false, "Android MediaPlayer 準備播放失敗: " .. exc_prep
        end

        env[0].CallVoidMethodA(env, global_mp, self.mid_start, nil)
        local exc_start = clearAndDescribeException(env)
        if exc_start then
            self:_releasePlayerLocked(env)
            return false, "Android MediaPlayer 開始播放失敗: " .. exc_start
        end

        return true
    end)

    if not ok then
        self.last_error = tostring(err or "Android 音訊播放失敗")
        return false, self.last_error
    end
    return true
end

function AndroidAudio:isPlaying()
    if isNull(self.mp_ref) then
        return false
    end

    local playing = withJniEnv(function(env)
        if isNull(self.mp_ref) or isNull(self.mid_is_playing) then
            return false
        end
        local res = env[0].CallBooleanMethodA(env, self.mp_ref, self.mid_is_playing, nil)
        local exc = clearAndDescribeException(env)
        if exc then
            self.last_error = "Android MediaPlayer 狀態檢查失敗: " .. exc
            self:_releasePlayerLocked(env)
            return false
        end
        if res == 0 or res == false then
            -- Playback completed naturally; release native AudioTrack promptly
            self:_releasePlayerLocked(env)
            return false
        end
        return true
    end)

    return playing == true
end

function AndroidAudio:getPositionMs()
    if isNull(self.mp_ref) or isNull(self.mid_get_pos) then
        return nil
    end

    local pos = withJniEnv(function(env)
        if isNull(self.mp_ref) or isNull(self.mid_get_pos) then
            return nil
        end
        local res = env[0].CallIntMethodA(env, self.mp_ref, self.mid_get_pos, nil)
        if env[0].ExceptionCheck(env) ~= 0 then
            env[0].ExceptionClear(env)
            return nil
        end
        return tonumber(res)
    end)

    if type(pos) == "number" and pos >= 0 then
        return pos
    end
    return nil
end

function AndroidAudio:stop()
    if isNull(self.mp_ref) then
        return
    end
    withJniEnv(function(env)
        self:_releasePlayerLocked(env)
        return true
    end)
end

function AndroidAudio:release()
    withJniEnv(function(env)
        self:_releasePlayerLocked(env)
        if not isNull(self.cls_ref) then
            env[0].DeleteGlobalRef(env, self.cls_ref)
            self.cls_ref = nil
        end
        return true
    end)
end

return AndroidAudio
