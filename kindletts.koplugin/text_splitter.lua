-- UTF-8 safe CJK + Multilingual sentence splitter for smooth, natural TTS chunking.
-- Designed specifically to prevent unnatural mid-sentence pauses:
--   * Rejoins soft visual line-wraps (`\n` without sentence-ending punctuation)
--   * Preserves true paragraph breaks (`\n\n` or lines ending in punctuation / headings)
--   * Keeps closing quotes attached (`「……」`, `『……』`, `“……”`)
--   * Avoids breaking decimals (`3.14`) or English abbreviations (`Mr.`, `Dr.`)
--   * Merges consecutive short sentences within a paragraph for natural online TTS prosody

local TextSplitter = {}

-- Decode next UTF-8 character starting at byte position `idx` in `str`.
-- Returns: char_string, next_idx, byte_len
local function nextUtf8Char(str, idx)
    local b = string.byte(str, idx)
    if not b then
        return nil, idx, 0
    end
    local len = 1
    if b >= 0xF0 then
        len = 4
    elseif b >= 0xE0 then
        len = 3
    elseif b >= 0xC0 then
        len = 2
    end
    local next_idx = idx + len
    if next_idx - 1 > #str then
        next_idx = #str + 1
    end
    return string.sub(str, idx, next_idx - 1), next_idx, next_idx - idx
end

-- Convert UTF-8 string into array of single characters.
function TextSplitter.utf8Chars(str)
    local chars = {}
    local idx = 1
    local n = #str
    while idx <= n do
        local ch, next_idx = nextUtf8Char(str, idx)
        if not ch then
            break
        end
        chars[#chars + 1] = ch
        idx = next_idx
    end
    return chars
end

function TextSplitter.utf8Len(str)
    local count = 0
    local idx = 1
    local n = #str
    while idx <= n do
        local _, next_idx = nextUtf8Char(str, idx)
        count = count + 1
        idx = next_idx
    end
    return count
end

-- Strong sentence terminators
local STRONG_END = {
    ["。"] = true,
    ["！"] = true,
    ["？"] = true,
    ["；"] = true,
    ["!"] = true,
    ["?"] = true,
    [";"] = true,
    ["…"] = true,
}

-- Soft clause boundaries (used only when splitting overly long sentences)
local SOFT_PAUSE = {
    ["，"] = true,
    ["、"] = true,
    ["："] = true,
    [","] = true,
    [":"] = true,
    ["—"] = true,
}

-- Closing quotes / brackets that attach to the preceding sentence
local CLOSING_ATTACH = {
    ["」"] = true,
    ["』"] = true,
    ["”"] = true,
    ["’"] = true,
    ["》"] = true,
    ["】"] = true,
    ["）"] = true,
    [")"] = true,
    ["]"] = true,
    ['"'] = true,
    ["'"] = true,
}

-- Characters that legitimately end a paragraph before a single `\n`
local PARA_END = {
    ["。"] = true, ["！"] = true, ["？"] = true, ["；"] = true, ["："] = true, ["…"] = true,
    ["」"] = true, ["』"] = true, ["”"] = true, ["’"] = true, ["》"] = true, ["】"] = true,
    ["."] = true, ["!"] = true, ["?"] = true, [";"] = true, [":"] = true, ['"'] = true,
}

-- Characters that indicate a new dialogue or indented paragraph start
local PARA_START_DIALOGUE = {
    ["「"] = true, ["『"] = true, ["“"] = true, ["—"] = true,
}

local function trim(s)
    if not s then return "" end
    s = s:gsub("^[%s\r\n]+", ""):gsub("[%s\r\n]+$", "")
    s = s:gsub("^\227\128\128+", ""):gsub("\227\128\128+$", "")
    s = s:gsub("^\194\160+", ""):gsub("\194\160+$", "")
    return s
end

local function isAsciiDigit(ch)
    return ch and #ch == 1 and ch:match("%d") ~= nil
end

local function isAsciiAlpha(ch)
    return ch and #ch == 1 and ch:match("%a") ~= nil
end

local function isWhitespace(ch)
    return ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "　"
end

local function lastUtf8Char(str)
    local chars = TextSplitter.utf8Chars(str)
    return chars[#chars]
end

local function firstUtf8Char(str)
    local ch = nextUtf8Char(str, 1)
    return ch
end

local function isLikelyHeading(line)
    local len = TextSplitter.utf8Len(line)
    if len == 0 or len > 24 then
        return false
    end
    -- Don't treat lines ending with a comma as headings
    local last = lastUtf8Char(line)
    if SOFT_PAUSE[last] then
        return false
    end
    if line:match("^第.+[章回節節篇卷部]") or line:match("^[Cc]hapter%s+%d")
        or line:match("^序[章言幕]?$") or line:match("^前言") or line:match("^楔子")
        or line:match("^尾聲") or line:match("^後記") or line:match("^目錄") then
        return true
    end
    return false
end

local function joinTwoFragments(a, b)
    if a == "" then return b end
    if b == "" then return a end
    local a_last = lastUtf8Char(a)
    local b_first = firstUtf8Char(b)
    -- Only insert a space when ASCII alphanumeric / punctuation meets ASCII alphanumeric
    local need_space = (isAsciiAlpha(a_last) or isAsciiDigit(a_last) or a_last == "," or a_last == ".")
        and (isAsciiAlpha(b_first) or isAsciiDigit(b_first))
    return need_space and (a .. " " .. b) or (a .. b)
end

-- Normalize raw text from EPUB/PDF AND rejoin soft visual line-wraps that lack punctuation.
function TextSplitter.normalize(text)
    if type(text) ~= "string" then
        return ""
    end
    -- Normalize line endings
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    -- Remove soft hyphens, zero-width spaces, BOM
    text = text:gsub("\194\173", "")
    text = text:gsub("\226\128\139", "")
    text = text:gsub("\239\187\191", "")
    -- Rejoin hyphenated English words broken across lines
    text = text:gsub("([%a])%-%s*\n%s*([%a])", "%1%2")
    -- Collapse tabs and multiple spaces (preserve leading fullwidth indent detection before trimming)
    text = text:gsub("[ \t]+", " ")

    -- Split raw lines and intelligently reconstruct true paragraphs vs soft screen-wrapped lines
    local paragraphs = {}
    local cur_para = ""

    local function flushPara()
        local cleaned = trim(cur_para)
        if cleaned ~= "" then
            paragraphs[#paragraphs + 1] = cleaned
        end
        cur_para = ""
    end

    for raw_line in (text .. "\n"):gmatch("(.-)\n") do
        local has_cjk_indent = raw_line:match("^\227\128\128") ~= nil or raw_line:match("^  +") ~= nil
        local line = trim(raw_line)

        if line == "" then
            -- Explicit blank line = real paragraph break
            flushPara()
        elseif cur_para == "" then
            cur_para = line
            if isLikelyHeading(line) then
                flushPara()
            end
        else
            local prev_last = lastUtf8Char(cur_para)
            local next_first = firstUtf8Char(line)
            local starts_new_para = has_cjk_indent
                or PARA_END[prev_last]
                or isLikelyHeading(line)
                or (PARA_START_DIALOGUE[next_first] and PARA_END[prev_last])

            if starts_new_para then
                flushPara()
                cur_para = line
                if isLikelyHeading(line) then
                    flushPara()
                end
            else
                -- Soft screen-wrap mid-sentence (NO sentence-ending punctuation): join seamlessly!
                cur_para = joinTwoFragments(cur_para, line)
            end
        end
    end
    flushPara()

    return table.concat(paragraphs, "\n")
end

-- Check if a segment contains at least one speakable character (CJK, letter, or digit)
function TextSplitter.isSpeakable(str)
    if not str or str == "" then
        return false
    end
    if str:match("[%w]") then
        return true
    end
    local idx = 1
    local n = #str
    while idx <= n do
        local ch, next_idx, blen = nextUtf8Char(str, idx)
        if blen >= 2 then
            if not (STRONG_END[ch] or SOFT_PAUSE[ch] or CLOSING_ATTACH[ch]
                or ch == "「" or ch == "『" or ch == "“" or ch == "‘"
                or ch == "（" or ch == "【" or ch == "《" or ch == "　"
                or ch == "·" or ch == "•" or ch == "－" or ch == "～") then
                return true
            end
        end
        idx = next_idx
    end
    return false
end

-- Split a single paragraph into sentences strictly at real sentence-ending punctuation.
local function splitParagraphToSentences(para)
    local chars = TextSplitter.utf8Chars(para)
    local count = #chars
    local sentences = {}
    local buf = {}

    local function flush()
        local s = trim(table.concat(buf))
        buf = {}
        if s ~= "" then
            sentences[#sentences + 1] = s
        end
    end

    local i = 1
    while i <= count do
        local ch = chars[i]
        buf[#buf + 1] = ch

        local is_end = false
        if STRONG_END[ch] then
            while i < count and (STRONG_END[chars[i + 1]] or chars[i + 1] == ".") do
                i = i + 1
                buf[#buf + 1] = chars[i]
            end
            is_end = true
        elseif ch == "." then
            local prev_ch = chars[i - 1]
            local next_ch = chars[i + 1]
            local is_decimal = isAsciiDigit(prev_ch) and isAsciiDigit(next_ch)
            local is_ellipsis = (next_ch == ".")
            if is_ellipsis then
                while i < count and chars[i + 1] == "." do
                    i = i + 1
                    buf[#buf + 1] = chars[i]
                end
                is_end = true
            elseif not is_decimal and (next_ch == nil or isWhitespace(next_ch) or CLOSING_ATTACH[next_ch]) then
                local tail = table.concat(buf)
                local lower_tail = tail:lower()
                if not (lower_tail:match("%f[%a]mr%.$")
                    or lower_tail:match("%f[%a]mrs%.$")
                    or lower_tail:match("%f[%a]ms%.$")
                    or lower_tail:match("%f[%a]dr%.$")
                    or lower_tail:match("%f[%a]prof%.$")
                    or lower_tail:match("%f[%a]st%.$")
                    or lower_tail:match("%f[%a]vs%.$")
                    or lower_tail:match("%f[%a]no%.$")) then
                    is_end = true
                end
            end
        end

        if is_end then
            while i < count and CLOSING_ATTACH[chars[i + 1]] do
                i = i + 1
                buf[#buf + 1] = chars[i]
            end
            flush()
        end

        i = i + 1
    end

    flush()
    return sentences
end

-- Split an overly long sentence ONLY at soft punctuation (comma/colon/dash) whenever possible.
local function splitLongSentence(sentence, max_chars)
    local chars = TextSplitter.utf8Chars(sentence)
    if #chars <= max_chars then
        return { sentence }
    end

    local result = {}
    local start_idx = 1
    local total = #chars

    while start_idx <= total do
        local remaining = total - start_idx + 1
        if remaining <= max_chars then
            local part = trim(table.concat(chars, "", start_idx, total))
            if part ~= "" then
                result[#result + 1] = part
            end
            break
        end

        local hard_end = start_idx + max_chars - 1
        -- Search wide range (down to 25% of max_chars) so we almost always break at real punctuation!
        local min_split = start_idx + math.floor(max_chars * 0.25)
        local split_pos = nil

        for pos = hard_end, min_split, -1 do
            if SOFT_PAUSE[chars[pos]] then
                split_pos = pos
                break
            end
        end

        if not split_pos then
            for pos = hard_end, min_split, -1 do
                if isWhitespace(chars[pos]) then
                    split_pos = pos
                    break
                end
            end
        end

        if not split_pos then
            split_pos = hard_end
        end

        while split_pos < total and CLOSING_ATTACH[chars[split_pos + 1]] do
            split_pos = split_pos + 1
        end

        local part = trim(table.concat(chars, "", start_idx, split_pos))
        if part ~= "" then
            result[#result + 1] = part
        end
        start_idx = split_pos + 1
        while start_idx <= total and isWhitespace(chars[start_idx]) do
            start_idx = start_idx + 1
        end
    end

    return result
end

-- Main entry point: split page text into TTS-ready chunks without non-punctuation pauses.
-- Options:
--   max_chars (default 200)
--   min_chars (default 30) — merges consecutive short sentences up to target length for smooth prosody
function TextSplitter.split(raw_text, opts)
    opts = opts or {}
    local max_chars = opts.max_chars or 200
    local min_chars = opts.min_chars or 30
    if max_chars < 30 then max_chars = 30 end

    local normalized = TextSplitter.normalize(raw_text)
    if normalized == "" then
        return {}
    end

    local raw_segments = {}
    for para in (normalized .. "\n"):gmatch("(.-)\n") do
        local cleaned = trim(para)
        if cleaned ~= "" then
            local sents = splitParagraphToSentences(cleaned)
            for _, s in ipairs(sents) do
                if TextSplitter.isSpeakable(s) then
                    local parts = splitLongSentence(s, max_chars)
                    for _, p in ipairs(parts) do
                        if TextSplitter.isSpeakable(p) then
                            raw_segments[#raw_segments + 1] = p
                        end
                    end
                end
            end
        end
    end

    -- Merge consecutive short sentences AND absorb trailing short orphan fragments
    -- (prevents tiny <=8 char or mid-sentence cut-off fragments at page bottoms that
    -- cause awkward pauses or Gemini finishReason: OTHER).
    -- When `opts.one_sentence_per_chunk` is true (real-time underline mode), keep each
    -- sentence separate for 100% exact sentence-level underline sync, only absorbing tiny <=6-char orphans.
    local one_per_chunk = opts.one_sentence_per_chunk and true or false
    local merged = {}
    for idx, seg in ipairs(raw_segments) do
        local prev = merged[#merged]
        if prev then
            local prev_len = TextSplitter.utf8Len(prev)
            local seg_len = TextSplitter.utf8Len(seg)
            local is_last = (idx == #raw_segments)
            local cap = is_last and (max_chars + 40) or max_chars
            local should_merge
            if one_per_chunk then
                local is_tiny_orphan = (is_last and seg_len <= 6)
                    or (seg_len <= 4 and not PARA_END[lastUtf8Char(seg)])
                should_merge = is_tiny_orphan and (prev_len + seg_len + 1) <= cap
            else
                local is_trailing_orphan = is_last and (
                    seg_len <= math.min(8, min_chars)
                    or (seg_len < min_chars and not PARA_END[lastUtf8Char(seg)])
                )
                should_merge = (prev_len < min_chars and (prev_len + seg_len + 1) <= max_chars)
                    or (is_trailing_orphan and (prev_len + seg_len + 1) <= cap)
            end
            if should_merge then
                merged[#merged] = joinTwoFragments(prev, seg)
            else
                merged[#merged + 1] = seg
            end
        else
            merged[#merged + 1] = seg
        end
    end

    return merged
end

TextSplitter.joinTwoFragments = joinTwoFragments

-- Return array of non-whitespace UTF-8 chars and their end byte offsets inside `str`.
local function nonWsCharsWithOffsets(str, limit, from_end)
    local all_chars = {}
    local all_ends = {}
    local idx = 1
    local n = #str
    while idx <= n do
        local ch, next_idx = nextUtf8Char(str, idx)
        if not ch then break end
        if not isWhitespace(ch) then
            all_chars[#all_chars + 1] = ch
            all_ends[#all_ends + 1] = next_idx - 1
        end
        idx = next_idx
    end
    local total = #all_chars
    if not limit or total <= limit then
        return all_chars, all_ends
    end
    local out_c, out_e = {}, {}
    if from_end then
        for i = total - limit + 1, total do
            out_c[#out_c + 1] = all_chars[i]
            out_e[#out_e + 1] = all_ends[i]
        end
    else
        for i = 1, limit do
            out_c[#out_c + 1] = all_chars[i]
            out_e[#out_e + 1] = all_ends[i]
        end
    end
    return out_c, out_e
end

-- Check whether `text` ends on a complete sentence (or standalone heading).
function TextSplitter.endsWithCompleteSentence(text)
    local norm = TextSplitter.normalize(text or "")
    if norm == "" then
        return true
    end
    local last_line = norm:match("([^\n]+)$") or norm
    if isLikelyHeading(last_line) then
        return true
    end
    local chars = TextSplitter.utf8Chars(last_line)
    local n = #chars
    if n == 0 then
        return true
    end
    local last = chars[n]
    if STRONG_END[last] or last == "." then
        return true
    end
    if last == "」" or last == "』" or last == "”" then
        return true
    end
    if CLOSING_ATTACH[last] and n >= 2 then
        local prev = chars[n - 1]
        if STRONG_END[prev] or prev == "." then
            return true
        end
    end
    return false
end

-- Remove any duplicated text at the boundary where the end of `prev_text` overlaps
-- the beginning of `next_text` (e.g., CREngine inclusive page XPointer boundaries).
function TextSplitter.stripLeadingOverlap(prev_text, next_text)
    if type(prev_text) ~= "string" or prev_text == "" or type(next_text) ~= "string" or next_text == "" then
        return next_text or "", false
    end
    local prev_c = nonWsCharsWithOffsets(prev_text, 120, true)
    local next_c, next_e = nonWsCharsWithOffsets(next_text, 120, false)
    local max_len = math.min(#prev_c, #next_c)
    if max_len < 2 then
        return next_text, false
    end
    local pn = #prev_c
    for L = max_len, 2, -1 do
        local match = true
        for j = 1, L do
            if prev_c[pn - L + j] ~= next_c[j] then
                match = false
                break
            end
        end
        if match then
            local cut_byte = next_e[L]
            return trim(string.sub(next_text, cut_byte + 1)), true
        end
    end
    return next_text, false
end

-- Strip an exact previously-borrowed/spoken prefix from the start of `text`,
-- resilient to whitespace/line-wrap differences.
function TextSplitter.stripPrefixMatching(text, consumed_prefix)
    if type(text) ~= "string" or text == "" or type(consumed_prefix) ~= "string" or consumed_prefix == "" then
        return text or "", false
    end
    local pre_c = nonWsCharsWithOffsets(consumed_prefix)
    if #pre_c == 0 then
        return text, false
    end
    local txt_c, txt_e = nonWsCharsWithOffsets(text, #pre_c + 40, false)
    -- Case 1: exact prefix match at start of `text`
    if #txt_c >= #pre_c then
        local exact = true
        for i = 1, #pre_c do
            if txt_c[i] ~= pre_c[i] then
                exact = false
                break
            end
        end
        if exact then
            return trim(string.sub(text, txt_e[#pre_c] + 1)), true
        end
    end
    -- Case 2: `consumed_prefix` is slightly shorter or shifted due to an overlap prefix in `text`;
    -- search near the start of `text` (first 24 non-ws chars) for `consumed_prefix`.
    if #pre_c >= 4 and #txt_c >= #pre_c then
        local max_shift = math.min(24, #txt_c - #pre_c)
        for shift = 1, max_shift do
            local found = true
            for i = 1, #pre_c do
                if txt_c[shift + i] ~= pre_c[i] then
                    found = false
                    break
                end
            end
            if found then
                return trim(string.sub(text, txt_e[shift + #pre_c] + 1)), true
            end
        end
    end
    -- Case 3: fallback to suffix-of-consumed / prefix-of-text overlap
    return TextSplitter.stripLeadingOverlap(consumed_prefix, text)
end

-- Borrow the remainder of an unfinished cross-page sentence from the start of `next_text`.
-- Only borrows within the first paragraph and up to `max_borrow_chars` (default 120).
-- Returns: borrowed_prefix (string), remaining_next_text (string)
function TextSplitter.extractFirstSentenceCompletion(next_text, max_borrow_chars)
    max_borrow_chars = max_borrow_chars or 120
    local norm = TextSplitter.normalize(next_text or "")
    if norm == "" then
        return "", ""
    end

    local nl_pos = norm:find("\n", 1, true)
    local first_para = nl_pos and norm:sub(1, nl_pos - 1) or norm
    local rest_after_para = nl_pos and trim(norm:sub(nl_pos + 1)) or ""

    if isLikelyHeading(first_para) then
        return "", norm
    end

    local sents = splitParagraphToSentences(first_para)
    if #sents == 0 then
        return "", norm
    end

    local first_sent = sents[1]
    if TextSplitter.utf8Len(first_sent) > max_borrow_chars then
        return "", norm
    end

    -- Only borrow if first_sent ends cleanly (or is the whole short first paragraph)
    local rem_sents = {}
    for i = 2, #sents do
        rem_sents[#rem_sents + 1] = sents[i]
    end
    local rem_first_para = table.concat(rem_sents, "")
    local remaining
    if rem_first_para ~= "" and rest_after_para ~= "" then
        remaining = rem_first_para .. "\n" .. rest_after_para
    elseif rem_first_para ~= "" then
        remaining = rem_first_para
    else
        remaining = rest_after_para
    end

    return first_sent, remaining
end

return TextSplitter
