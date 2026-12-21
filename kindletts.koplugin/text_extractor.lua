-- Page text extraction for KOReader documents:
-- Supports both CREngine (EPUB, MOBI, AZW3, TXT, FB2, HTML) and MuPDF/DjVu (PDF, DjVu).

local TextExtractor = {}

local function safeCall(fn, ...)
    if type(fn) ~= "function" then
        return false, nil
    end
    return pcall(fn, ...)
end

-- Extract visible page text from CREngine reflowable documents.
local function extractCrePageText(ui, screen_w, screen_h)
    local doc = ui and ui.document
    if not doc then
        return ""
    end

    -- Strategy 1: Official viewport extraction (same mechanism used by KOReader's Translate Current Page)
    if type(doc.getTextFromPositions) == "function" then
        local pos0 = { x = 0, y = 0 }
        local pos1 = { x = screen_w, y = screen_h }
        -- Third argument `true` = do_not_draw_selection (avoids visual flicker/selection overlay)
        local ok, res = safeCall(doc.getTextFromPositions, doc, pos0, pos1, true)
        if ok and type(res) == "table" and type(res.text) == "string" and res.text ~= "" then
            return res.text
        elseif ok and type(res) == "string" and res ~= "" then
            return res
        end
    end

    -- Strategy 2: Fallback to doc:getPageText() if available
    if type(doc.getPageText) == "function" then
        local ok, text = safeCall(doc.getPageText, doc)
        if ok and type(text) == "string" and text ~= "" then
            return text
        end
    end

    -- Strategy 3: Fallback via start/end XPointers of current page if available
    if type(doc.getPageXPointer) == "function" and type(doc.getTextFromXPointers) == "function" then
        local ok_p, cur_page = safeCall(doc.getCurrentPage, doc)
        if ok_p and type(cur_page) == "number" then
            local ok1, xp1 = safeCall(doc.getPageXPointer, doc, cur_page)
            local ok2, xp2 = safeCall(doc.getPageXPointer, doc, cur_page + 1)
            if ok1 and xp1 and ok2 and xp2 then
                local ok_t, text = safeCall(doc.getTextFromXPointers, doc, xp1, xp2)
                if ok_t and type(text) == "string" and text ~= "" then
                    return text
                end
            end
        end
    end

    return ""
end

local function endsWithAsciiWord(s)
    return s and s:match("[%w]$") ~= nil
end

local function startsWithAsciiWord(s)
    return s and s:match("^[%w]") ~= nil
end

-- Flatten KOReader KoptInterface / MuPDF text boxes into readable lines.
local function joinTextBoxes(boxes)
    if type(boxes) ~= "table" then
        return ""
    end
    local lines = {}
    for _, line in ipairs(boxes) do
        if type(line) == "table" then
            local buf = {}
            local prev_word = nil
            for _, item in ipairs(line) do
                local w = nil
                if type(item) == "table" and type(item.word) == "string" and item.word ~= "" then
                    w = item.word
                elseif type(item) == "string" and item ~= "" then
                    w = item
                end
                if w then
                    if prev_word and (endsWithAsciiWord(prev_word) and startsWithAsciiWord(w)) then
                        buf[#buf + 1] = " "
                    end
                    buf[#buf + 1] = w
                    prev_word = w
                end
            end
            if #buf > 0 then
                lines[#lines + 1] = table.concat(buf)
            elseif type(line.word) == "string" and line.word ~= "" then
                lines[#lines + 1] = line.word
            end
        elseif type(line) == "string" and line ~= "" then
            lines[#lines + 1] = line
        end
    end
    return table.concat(lines, "\n")
end

-- Extract page text from fixed-layout documents (PDF, DjVu).
local function extractFixedPageText(ui, page_no)
    local doc = ui and ui.document
    if not doc then
        return ""
    end

    -- Strategy 1: KoptInterface / MuPDF getPageTextBoxes(pageno)
    if type(doc.getPageTextBoxes) == "function" then
        local ok, boxes = safeCall(doc.getPageTextBoxes, doc, page_no)
        if ok and boxes then
            local text = joinTextBoxes(boxes)
            if text ~= "" then
                return text
            end
        end
    end

    -- Strategy 2: doc:getTextBoxes(pageno)
    if type(doc.getTextBoxes) == "function" then
        local ok, boxes = safeCall(doc.getTextBoxes, doc, page_no)
        if ok and boxes then
            local text = joinTextBoxes(boxes)
            if text ~= "" then
                return text
            end
        end
    end

    -- Strategy 3: doc:getPageText(pageno)
    if type(doc.getPageText) == "function" then
        local ok, text = safeCall(doc.getPageText, doc, page_no)
        if ok and type(text) == "string" and text ~= "" then
            return text
        end
    end

    return ""
end

-- Get current page number and total page count uniformly for both rolling & paging docs.
function TextExtractor.getPageInfo(ui)
    local doc = ui and ui.document
    if not doc then
        return 0, 0
    end

    local total = 0
    if type(doc.getPageCount) == "function" then
        local ok, n = safeCall(doc.getPageCount, doc)
        if ok and type(n) == "number" then
            total = n
        end
    end

    local current = 0
    if ui.view and ui.view.state and type(ui.view.state.page) == "number" then
        current = ui.view.state.page
    elseif type(doc.getCurrentPage) == "function" then
        local ok, p = safeCall(doc.getCurrentPage, doc)
        if ok and type(p) == "number" then
            current = p
        end
    end

    return current, total
end

-- Public API: extract text of the currently visible page.
function TextExtractor.getCurrentPageText(ui, screen_w, screen_h)
    local doc = ui and ui.document
    if not doc then
        return ""
    end

    screen_w = screen_w or 1072
    screen_h = screen_h or 1448

    local is_fixed = (doc.info and doc.info.has_pages) and true or false
    local current_page = TextExtractor.getPageInfo(ui)

    if is_fixed then
        local text = extractFixedPageText(ui, current_page)
        if text ~= "" then
            return text
        end
        return extractCrePageText(ui, screen_w, screen_h)
    else
        local text = extractCrePageText(ui, screen_w, screen_h)
        if text ~= "" then
            return text
        end
        return extractFixedPageText(ui, current_page)
    end
end

-- Public API: extract text of an arbitrary page number without moving the visible viewport.
-- Used for seamless cross-page look-ahead prefetching while the current page is still speaking.
function TextExtractor.getPageText(ui, target_page)
    local doc = ui and ui.document
    if not doc or type(target_page) ~= "number" or target_page < 1 then
        return ""
    end

    local _, total_pages = TextExtractor.getPageInfo(ui)
    if total_pages > 0 and target_page > total_pages then
        return ""
    end

    local is_fixed = (doc.info and doc.info.has_pages) and true or false
    if is_fixed then
        return extractFixedPageText(ui, target_page)
    end

    -- CREngine (EPUB/MOBI/AZW3/TXT): extract [target_page, target_page + 1) via XPointers without flipping screen
    if type(doc.getPageXPointer) == "function" and type(doc.getTextFromXPointers) == "function" then
        local ok1, xp1 = safeCall(doc.getPageXPointer, doc, target_page)
        local ok2, xp2 = safeCall(doc.getPageXPointer, doc, target_page + 1)
        if ok1 and xp1 and ok2 and xp2 and xp1 ~= xp2 then
            local ok_t, res = safeCall(doc.getTextFromXPointers, doc, xp1, xp2, false)
            if ok_t then
                if type(res) == "string" and res ~= "" then
                    return res
                elseif type(res) == "table" and type(res.text) == "string" and res.text ~= "" then
                    return res.text
                end
            end
        elseif ok1 and xp1 and type(doc.getTextFromXPointer) == "function" then
            local ok_t, res = safeCall(doc.getTextFromXPointer, doc, xp1)
            if ok_t and type(res) == "string" and res ~= "" then
                return res
            end
        end
    end

    return ""
end

-- ============================================================================
-- Real-Time Underline Box Lookup (used ONLY when underline_reading is enabled)
-- ============================================================================
-- Design inspired by joey5403/mimo-tts.koplugin: uses rendering-safe CREngine APIs
-- (`getPageXPointer`, `getNextVisibleWordEnd`, `getTextFromXPointer`, `compareXPointers`,
-- `getScreenBoxesFromPositions`) so drawing underlines never invalidates CREngine's
-- rendered-page buffer.

local underline_page_maps = {}

local function utf8CharCount(s)
    local _, n = s:gsub("[^\128-\191]", "")
    return n
end

local function utf8OffsetAfter(s, n_chars)
    local count, pos = 0, 1
    for ch in s:gmatch("[\1-\127\194-\244][\128-\191]*") do
        if count >= n_chars then
            return pos
        end
        count = count + 1
        pos = pos + #ch
    end
    return pos
end

local function sliceUtf8Chars(text, from_char, to_char)
    local s = utf8OffsetAfter(text, from_char or 0)
    local e = to_char and (utf8OffsetAfter(text, to_char) - 1) or #text
    if e < s then
        return ""
    end
    return text:sub(s, e)
end

local function isWsChar(ch)
    return ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "　" or ch == "\194\160"
end

-- Build non-whitespace character sequence with exact byte start/end offsets in `str`.
local function buildNonWsIndex(str)
    local chars, starts, ends = {}, {}, {}
    local idx = 1
    local n = #str
    while idx <= n do
        local b = string.byte(str, idx)
        local len = 1
        if b >= 0xF0 then len = 4
        elseif b >= 0xE0 then len = 3
        elseif b >= 0xC0 then len = 2
        end
        local last = math.min(n, idx + len - 1)
        local ch = str:sub(idx, last)
        if not isWsChar(ch) then
            local k = #chars + 1
            chars[k] = ch
            starts[k] = idx
            ends[k] = last
        end
        idx = last + 1
    end
    return chars, starts, ends
end

-- Find `seg_chars` inside `page_chars` starting at `start_pos` (falling back to 1).
-- Returns (match_start_idx, match_end_idx) in 1-based `page_chars` coordinates, or nil.
local function findNonWsSpan(page_chars, seg_chars, start_pos)
    local pn = #page_chars
    local sn = #seg_chars
    if pn == 0 or sn == 0 then
        return nil, nil
    end
    start_pos = math.max(1, math.min(tonumber(start_pos) or 1, pn))

    local function searchExact(from_i, to_i, needle_len)
        local limit = math.min(to_i, pn - needle_len + 1)
        for i = from_i, limit do
            if page_chars[i] == seg_chars[1] then
                local ok = true
                for j = 2, needle_len do
                    if page_chars[i + j - 1] ~= seg_chars[j] then
                        ok = false
                        break
                    end
                end
                if ok then
                    return i, i + needle_len - 1
                end
            end
        end
        return nil, nil
    end

    -- 1) Exact match from cursor forward, then from start of page
    if sn <= pn then
        local ms, me = searchExact(start_pos, pn, sn)
        if ms then return ms, me end
        if start_pos > 1 then
            ms, me = searchExact(1, start_pos - 1, sn)
            if ms then return ms, me end
        end
    end

    -- 2) Resilient prefix match (handles cross-page stitched tail or minor whitespace/hyphen normalization)
    local anchor_len = math.min(sn, 8)
    while anchor_len >= math.min(sn, 3) do
        local ms = searchExact(start_pos, pn, anchor_len)
        if not ms and start_pos > 1 then
            ms = searchExact(1, start_pos - 1, anchor_len)
        end
        if ms then
            local me = ms + anchor_len - 1
            local max_scan = math.min(pn, ms + sn - 1)
            local si = anchor_len + 1
            while me < max_scan and si <= sn and page_chars[me + 1] == seg_chars[si] do
                me = me + 1
                si = si + 1
            end
            -- If tail matches later within a small tolerance (e.g. skipped soft hyphen), extend to tail
            if si <= sn and sn >= 6 then
                local tail_len = math.min(4, sn - si + 1)
                local tail_start = sn - tail_len + 1
                local search_hi = math.min(pn - tail_len + 1, ms + sn + 8)
                for p = me + 1, search_hi do
                    local ok = true
                    for j = 0, tail_len - 1 do
                        if page_chars[p + j] ~= seg_chars[tail_start + j] then
                            ok = false
                            break
                        end
                    end
                    if ok then
                        me = p + tail_len - 1
                        break
                    end
                end
            end
            return ms, me
        end
        anchor_len = anchor_len - 2
    end

    return nil, nil
end

local function buildCreUnderlinePageMap(doc, page)
    if type(doc.getPageXPointer) ~= "function"
        or type(doc.getNextVisibleWordEnd) ~= "function"
        or type(doc.getTextFromXPointer) ~= "function" then
        return nil
    end

    local ok_xp, start_xp = safeCall(doc.getPageXPointer, doc, page)
    if not ok_xp or type(start_xp) ~= "string" or start_xp == "" then
        return nil
    end

    local key = tostring(page) .. "|" .. start_xp
    local cached = underline_page_maps[key]
    if cached ~= nil then
        return cached or nil
    end
    for k in pairs(underline_page_maps) do
        underline_page_maps[k] = nil
    end

    local okn, end_xp = safeCall(doc.getPageXPointer, doc, page + 1)
    end_xp = (okn and type(end_xp) == "string") and end_xp or ""
    if end_xp == start_xp then
        end_xp = ""
    end

    local start_prefix = start_xp:match("^(.*)%.%d+$") or start_xp
    local start_char = tonumber(start_xp:match("%.([%d]+)$")) or 0
    local end_prefix = end_xp ~= "" and (end_xp:match("^(.*)%.%d+$") or end_xp) or nil
    local end_char = tonumber(end_xp:match("%.([%d]+)$")) or 0

    local nodes, parts = {}, {}
    local offset = 1
    local xp = start_xp
    local last_prefix = nil
    for _ = 1, 20000 do
        if type(xp) ~= "string" or xp == "" then
            break
        end
        if end_xp ~= "" and type(doc.compareXPointers) == "function" then
            local okc, cmp = safeCall(doc.compareXPointers, doc, xp, end_xp)
            if okc and type(cmp) == "number" and cmp ~= 1 then
                break
            end
        end
        local prefix = xp:match("^(.*)%.%d+$") or xp
        if prefix ~= last_prefix then
            local okt, full = safeCall(doc.getTextFromXPointer, doc, prefix)
            full = (okt and type(full) == "string") and full or ""
            local skip = (prefix == start_prefix) and start_char or 0
            local to_char = (prefix == end_prefix) and end_char or nil
            local text = sliceUtf8Chars(full, skip, to_char)
            nodes[#nodes + 1] = { prefix = prefix, text = text, skip = skip, s = offset, e = offset + #text - 1 }
            parts[#parts + 1] = text
            offset = offset + #text
            last_prefix = prefix
        end
        local okw, next_wp = safeCall(doc.getNextVisibleWordEnd, doc, xp)
        if not okw or type(next_wp) ~= "string" or next_wp == "" or next_wp == xp then
            break
        end
        xp = next_wp
    end

    if #nodes == 0 then
        underline_page_maps[key] = false
        return nil
    end

    local full_text = table.concat(parts)
    local nw_chars, nw_starts, nw_ends = buildNonWsIndex(full_text)
    local map = {
        text = full_text,
        nodes = nodes,
        nw_chars = nw_chars,
        nw_starts = nw_starts,
        nw_ends = nw_ends,
    }
    underline_page_maps[key] = map
    return map
end

local function xpointerForByteOffset(map, byte_off)
    for _, n in ipairs(map.nodes) do
        if byte_off <= n.e + 1 then
            local rel = byte_off - n.s
            if rel <= 0 then
                return n.prefix .. "." .. n.skip
            end
            return n.prefix .. "." .. (n.skip + utf8CharCount(n.text:sub(1, rel)))
        end
    end
    local last = map.nodes[#map.nodes]
    return last and (last.prefix .. "." .. (last.skip + utf8CharCount(last.text))) or nil
end

function TextExtractor.clearUnderlineCache()
    for k in pairs(underline_page_maps) do
        underline_page_maps[k] = nil
    end
end

-- Locate underline boxes suitable for KOReader's `view.highlight.temp[page]` with `temp_drawer = "underscore"`.
-- Returns: boxes (table|nil), next_cursor (integer)
function TextExtractor.getUnderlineBoxes(ui, page, segment_text, search_cursor)
    local doc = ui and ui.document
    if not doc or type(segment_text) ~= "string" or segment_text == "" then
        return nil, search_cursor or 1
    end
    page = page or TextExtractor.getPageInfo(ui)
    local seg_chars = buildNonWsIndex(segment_text)
    if #seg_chars == 0 then
        return nil, search_cursor or 1
    end

    local is_fixed = (doc.info and doc.info.has_pages) and true or false
    if not is_fixed then
        local map = buildCreUnderlinePageMap(doc, page)
        if not map or type(doc.getScreenBoxesFromPositions) ~= "function" then
            return nil, search_cursor or 1
        end
        local ms, me = findNonWsSpan(map.nw_chars, seg_chars, search_cursor or 1)
        if not ms then
            return nil, search_cursor or 1
        end
        local s_byte = map.nw_starts[ms]
        local e_byte = map.nw_ends[me]
        local start_xp = xpointerForByteOffset(map, s_byte)
        local end_xp = xpointerForByteOffset(map, e_byte + 1)
        if not (start_xp and end_xp) then
            return nil, search_cursor or 1
        end
        local ok, boxes = safeCall(doc.getScreenBoxesFromPositions, doc, start_xp, end_xp, true)
        if ok and type(boxes) == "table" and #boxes > 0 then
            return boxes, me + 1
        end
        return nil, search_cursor or 1
    end

    -- Fixed-layout (PDF/DjVu): map non-whitespace character span to word boxes in page coordinates
    local raw_boxes = nil
    if type(doc.getTextBoxes) == "function" then
        local ok, b = safeCall(doc.getTextBoxes, doc, page)
        if ok and type(b) == "table" then raw_boxes = b end
    end
    if not raw_boxes and type(doc.getPageTextBoxes) == "function" then
        local ok, b = safeCall(doc.getPageTextBoxes, doc, page)
        if ok and type(b) == "table" then raw_boxes = b end
    end
    if not raw_boxes then
        return nil, search_cursor or 1
    end

    local page_chars = {}
    local char_to_word = {}
    local word_boxes = {}
    for _, line in ipairs(raw_boxes) do
        if type(line) == "table" then
            for _, item in ipairs(line) do
                if type(item) == "table" and type(item.word) == "string" and item.word ~= "" then
                    local w_idx = #word_boxes + 1
                    word_boxes[w_idx] = item
                    local w_chars = buildNonWsIndex(item.word)
                    for _, ch in ipairs(w_chars) do
                        local k = #page_chars + 1
                        page_chars[k] = ch
                        char_to_word[k] = w_idx
                    end
                end
            end
        end
    end

    local ms, me = findNonWsSpan(page_chars, seg_chars, search_cursor or 1)
    if not ms then
        return nil, search_cursor or 1
    end

    local out = {}
    local added = {}
    for i = ms, me do
        local wi = char_to_word[i]
        if wi and not added[wi] then
            added[wi] = true
            local wb = word_boxes[wi]
            local native_rect = {
                x = wb.x0 or wb.x or 0,
                y = wb.y0 or wb.y or 0,
                w = (wb.x1 and wb.x0) and (wb.x1 - wb.x0) or (wb.w or 0),
                h = (wb.y1 and wb.y0) and (wb.y1 - wb.y0) or (wb.h or 0),
            }
            if type(doc.nativeToPageRectTransform) == "function" then
                local ok2, rect = safeCall(doc.nativeToPageRectTransform, doc, page, native_rect)
                if ok2 and type(rect) == "table" then
                    out[#out + 1] = rect
                end
            else
                out[#out + 1] = native_rect
            end
        end
    end
    if #out > 0 then
        return out, me + 1
    end
    return nil, search_cursor or 1
end

return TextExtractor
