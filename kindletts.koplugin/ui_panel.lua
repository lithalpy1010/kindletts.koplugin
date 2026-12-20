-- E-Ink optimized control panel and input dialogs for KindleTTS KOReader plugin.

local ButtonDialog = require("ui/widget/buttondialog")
local InputDialog = require("ui/widget/inputdialog")
local InfoMessage = require("ui/widget/infomessage")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local UIPanel = {}

local function truncateUtf8(str, max_chars)
    if not str or str == "" then
        return ""
    end
    local idx = 1
    local count = 0
    local n = #str
    while idx <= n and count < max_chars do
        local b = string.byte(str, idx)
        local len = 1
        if b >= 0xF0 then len = 4
        elseif b >= 0xE0 then len = 3
        elseif b >= 0xC0 then len = 2
        end
        idx = idx + len
        count = count + 1
    end
    if idx <= n then
        return string.sub(str, 1, idx - 1) .. "…"
    end
    return str
end

function UIPanel.showToast(text, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = timeout or 2.5,
    })
end

function UIPanel.showTextDialog(title, text)
    UIManager:show(TextViewer:new{
        title = title,
        text = text,
        width = nil,
        height = nil,
    })
end

function UIPanel.promptInput(title, current_value, hint, on_save, is_password)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = tostring(current_value or ""),
        input_hint = hint or "",
        text_type = is_password and "password" or "text",
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("儲存"),
                    is_enter_default = true,
                    callback = function()
                        local val = dialog:getInputText()
                        UIManager:close(dialog)
                        if on_save then
                            on_save(val)
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Show main playback control panel overlay.
function UIPanel.showControlPanel(plugin)
    local dialog

    local function closeAndRun(fn)
        return function()
            if dialog then
                UIManager:close(dialog)
            end
            fn()
        end
    end

    local status_text = plugin:getStatusSummary()
    local preview = plugin:getCurrentSentencePreview()
    local header = status_text
    if preview and preview ~= "" then
        header = header .. "\n\n「" .. truncateUtf8(preview, 64) .. "」"
    end

    local is_active = plugin:isActive()
    local is_paused = (plugin.state == "paused")
    local play_pause_label
    if is_active and not is_paused then
        play_pause_label = _("暫停朗讀")
    elseif is_paused then
        play_pause_label = _("繼續朗讀")
    else
        play_pause_label = _("開始全文朗讀")
    end

    local speed_str = string.format("%.2fx", tonumber(plugin.settings:get("speed")) or 1.0)
    local sleep_rem = plugin:getSleepTimerRemainingText()

    dialog = ButtonDialog:new{
        title = header,
        title_align = "left",
        buttons = {
            {
                {
                    text = play_pause_label,
                    callback = closeAndRun(function()
                        plugin:togglePlayPause()
                    end),
                },
                {
                    text = _("停止"),
                    enabled = is_active or is_paused,
                    callback = closeAndRun(function()
                        plugin:stopReading(true)
                    end),
                },
            },
            {
                {
                    text = _("上一句"),
                    enabled = is_active or is_paused,
                    callback = closeAndRun(function()
                        plugin:prevSentence()
                        UIPanel.showControlPanel(plugin)
                    end),
                },
                {
                    text = _("下一句"),
                    enabled = is_active or is_paused,
                    callback = closeAndRun(function()
                        plugin:nextSentence()
                        UIPanel.showControlPanel(plugin)
                    end),
                },
            },
            {
                {
                    text = _("語速減慢"),
                    callback = closeAndRun(function()
                        plugin:adjustSpeed(-0.15)
                        UIPanel.showControlPanel(plugin)
                    end),
                },
                {
                    text = _("語速: ") .. speed_str,
                    callback = closeAndRun(function()
                        plugin:setSpeed(1.0)
                        UIPanel.showControlPanel(plugin)
                    end),
                },
                {
                    text = _("語速加快"),
                    callback = closeAndRun(function()
                        plugin:adjustSpeed(0.15)
                        UIPanel.showControlPanel(plugin)
                    end),
                },
            },
            {
                {
                    text = _("睡眠定時: ") .. sleep_rem,
                    callback = closeAndRun(function()
                        plugin:cycleSleepTimer()
                        UIPanel.showControlPanel(plugin)
                    end),
                },
                {
                    text = _("環境診斷"),
                    callback = closeAndRun(function()
                        plugin:showDiagnostics()
                    end),
                },
            },
            {
                {
                    text = _("關閉面板"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }

    UIManager:show(dialog)
end

return UIPanel
