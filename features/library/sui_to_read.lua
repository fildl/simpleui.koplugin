-- features/library/sui_to_read.lua — SimpleUI
-- Isolated filtering and purchase-date sorting for the Library "To Read" tab.
--   - Includes: Unread (never started) and On Hold ("abandoned") books
--   - Excludes: Finished ("complete") and currently Reading books
--   - Order:    Books without a purchase date first (oldest file mtime / title),
--               then dated books ascending (oldest purchase date first, recently
--               bought books last).

local BookList = require("ui/widget/booklist")
local lfs      = require("libs/libkoreader-lfs")

local M = {}

local function _normPath(p)
    if type(p) ~= "string" or p == "" then return nil end
    return p:gsub("\\", "/"):gsub("^/+", ""):lower()
end

local function _normTitle(t)
    if type(t) ~= "string" or t == "" then return nil end
    local s = t:match("^%s*(.-)%s*$"):lower()
    return s ~= "" and s or nil
end

local _IMAGE_EXTS = {
    jpg = true, jpeg = true, png = true, webp = true,
    bmp = true, gif  = true, tif = true, tiff = true,
}

-- Returns true for folder-cover / standalone image assets (e.g. `.cover`,
-- `.cover.jpg`, `*.cover.*`, files inside `.covers/` or `covers/`, or plain
-- image files that KOReader registers as ImageDocument).
local function _isCoverOrImageAsset(filepath)
    local norm = filepath:gsub("\\", "/"):lower()
    if norm:find("/%.covers/") or norm:find("/covers/") then
        return true
    end
    local fname = norm:match("([^/]+)$") or norm
    if fname:sub(1, 1) == "." then return true end
    if fname:match("%.cover$") or fname:match("%.cover%.[^.]+$") then
        return true
    end
    local ext = fname:match("%.([^.]+)$")
    if ext and _IMAGE_EXTS[ext] then return true end
    return false
end

-- Returns true when the book at `filepath` belongs in the "To Read" tab:
-- Unread (never opened / percent <= 0) or On Hold (status == "abandoned").
-- Reads only the sidecar (if one exists) without touching BookInfoManager
-- SQLite or computing reading-speed stats, so listing 100+ books stays fast.
function M.isToReadBook(filepath)
    if type(filepath) ~= "string" or filepath == "" then return false end
    if _isCoverOrImageAsset(filepath) then return false end

    local status, percent
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if ok_ds and DocSettings and type(DocSettings.findSidecarFile) == "function" then
        local ok_f, scf = pcall(DocSettings.findSidecarFile, DocSettings, filepath)
        if ok_f then
            if not scf then
                -- No sidecar on disk -> book has never been opened -> Unread.
                return true
            end
            if type(DocSettings.openSettingsFile) == "function" then
                local ok_o, ds = pcall(DocSettings.openSettingsFile, scf)
                if ok_o and ds then
                    local summary = ds:readSetting("summary")
                    status  = type(summary) == "table" and summary.status or nil
                    percent = ds:readSetting("percent_finished")
                end
            end
        end
    end

    if status == nil and percent == nil then
        local ok_st, st = pcall(BookList.getBookStatus, filepath)
        if ok_st then status = st end
    end

    if status == "complete" then return false end
    if status == "abandoned" then return true end
    if status == "reading" then return false end
    if (tonumber(percent) or 0) > 0 then return false end
    return true
end

-- Resolves a sortable purchase date ("YYYY-MM-DD") for a FileChooser item
-- using preloaded lookup maps from Acquired.getAllDates().
local function _itemPurchaseDate(item, dates)
    if not dates then return nil end
    local path = item.path
    if type(path) == "string" and path ~= "" then
        local np = _normPath(path)
        if np then
            if dates.by_path[np] then return dates.by_path[np] end
            local fn = np:match("([^/]+)$")
            if fn and dates.by_fname[fn] then return dates.by_fname[fn] end
        end
    end
    local title = (item.doc_props and item.doc_props.display_title)
        or (item.book_info and item.book_info.title)
        or item.text
    local nt = _normTitle(title)
    if nt and dates.by_title[nt] then return dates.by_title[nt] end
    return nil
end

local function _itemTitleKey(item)
    local t = (item.doc_props and item.doc_props.display_title)
        or (item.book_info and item.book_info.title)
        or item.text
        or item.path
        or ""
    return tostring(t):lower()
end

local function _itemMtime(item)
    if item.attr and item.attr.modification then
        return item.attr.modification
    end
    if type(item.path) == "string" then
        local m = lfs.attributes(item.path, "modification")
        if m then return m end
    end
    return 0
end

--- Sorts `files` in place:
---   1. Books without a purchase date first (oldest mtime first, then title)
---   2. Books with a purchase date ascending (oldest bought first, recent last)
function M.sortByPurchaseDate(files, dates_override)
    if not files or #files <= 1 then return files end

    local dates = dates_override
    if not dates then
        local ok_acq, Acquired = pcall(require, "screens/stats_hub/sui_stats_hub_acquired")
        if ok_acq and Acquired and Acquired.getAllDates then
            local ok_d, d = pcall(Acquired.getAllDates)
            if ok_d then dates = d end
        end
    end

    -- Precompute sort keys once per item (O(N) lookups, O(N log N) comparisons).
    local keys = {}
    for _, item in ipairs(files) do
        keys[item] = {
            pdate = _itemPurchaseDate(item, dates),
            mtime = _itemMtime(item),
            title = _itemTitleKey(item),
        }
    end

    table.sort(files, function(a, b)
        local ka, kb = keys[a], keys[b]
        local da, db = ka.pdate, kb.pdate
        if not da and db then
            return true
        elseif da and not db then
            return false
        elseif da and db and da ~= db then
            return da < db
        end
        if not da and not db and ka.mtime ~= kb.mtime then
            return ka.mtime < kb.mtime
        end
        return ka.title < kb.title
    end)

    return files
end

return M
