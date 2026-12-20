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

return TextExtractor
