-- screens/stats_hub/sui_stats_hub_acquired.lua — SimpleUI
-- Isolated persistent ledger of acquired (bought) books keyed by Calibre's
-- built-in Date (`timestamp`) column.
--
-- Why a persistent ledger:
--   1. KOReader's calibre.koplugin/metadata.lua strips `timestamp` via slim()
--      before writing metadata.calibre during Wireless transfers. Hooking
--      CalibreMetadata:addBook / updateBook captures `timestamp` before slim()
--      discards it.
--   2. Deleting a finished book from the Kindle removes it from
--      metadata.calibre, whereas this ledger preserves historical bought counts
--      just like FinishedBooks preserves deleted finished books.
--   3. Also merges any `timestamp` found directly in metadata.calibre (e.g.
--      from USB transfers) without double-counting.

local lfs    = require("libs/libkoreader-lfs")
local logger = require("logger")

local M = {}

local STORE_REL_PATH = "/simpleui/acquired_books.lua"
local DATA_KEY       = "books"

-- ---------------------------------------------------------------------------
-- Timestamp & Book Key Normalization
-- ---------------------------------------------------------------------------

--- Parses a Calibre `timestamp` value (ISO-8601 string, "YYYY-MM-DD", or unix
--- epoch number) into `year` (integer) and `day` ("YYYY-MM-DD"), or nil.
function M.parseTimestamp(raw)
    if type(raw) == "string" then
        local y, m, d = raw:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
        if y then
            local yn, mn, dn = tonumber(y), tonumber(m), tonumber(d)
            if yn and yn >= 1970 and yn <= 2999 and mn and mn >= 1 and mn <= 12 and dn and dn >= 1 and dn <= 31 then
                return yn, string.format("%04d-%02d-%02d", yn, mn, dn)
            end
        end
    elseif type(raw) == "number" and raw > 86400 then
        local dt = os.date("*t", math.floor(raw))
        if dt and dt.year and dt.year >= 1970 and dt.year <= 2999 then
            return dt.year, string.format("%04d-%02d-%02d", dt.year, dt.month, dt.day)
        end
    end
    return nil, nil
end

--- Parses a user-entered date ("YYYY-MM-DD", ISO-8601, or bare 4-digit "YYYY")
--- into `year` (integer) and normalized display string `date_str`, or nil.
function M.parseDateOrYear(raw)
    if type(raw) ~= "string" then
        return M.parseTimestamp(raw)
    end
    local trimmed = raw:match("^%s*(.-)%s*$") or ""
    if trimmed == "" then return nil, nil end
    local y, day = M.parseTimestamp(trimmed)
    if y then return y, day end
    local y4 = trimmed:match("^(%d%d%d%d)$")
    if y4 then
        local yn = tonumber(y4)
        if yn and yn >= 1970 and yn <= 2999 then
            return yn, y4
        end
    end
    return nil, nil
end

--- Normalizes a Calibre `#fiction` (Yes/No boolean) or text category value into
--- "fiction" | "nonfiction" | nil.
function M.normalizeFiction(raw)
    if raw == true then return "fiction" end
    if raw == false then return "nonfiction" end
    if type(raw) == "number" then
        if raw == 1 then return "fiction" end
        if raw == 0 then return "nonfiction" end
        return nil
    end
    if type(raw) ~= "string" then return nil end
    local s = raw:match("^%s*(.-)%s*$"):lower()
    if s == "" or s == "none" or s == "null" or s == "unknown" then return nil end
    if s == "true" or s == "yes" or s == "y" or s == "1" or s == "fiction" or s == "narrativa" then
        return "fiction"
    end
    if s == "false" or s == "no" or s == "n" or s == "0"
            or s == "non-fiction" or s == "nonfiction" or s == "non fiction" or s == "saggistica" then
        return "nonfiction"
    end
    return nil
end

-- Extracts `#fiction` from a raw Calibre book table (`user_metadata["#fiction"]`).
local function _extractRawFiction(book)
    if type(book) ~= "table" then return nil end
    local um = book.user_metadata or (type(book.metadata) == "table" and book.metadata.user_metadata)
    if type(um) == "table" then
        local col = um["#fiction"] or um["fiction"]
        if type(col) == "table" then
            return col["#value#"]
        elseif col ~= nil then
            return col
        end
    end
    if book["#fiction"] ~= nil then return book["#fiction"] end
    if book.fiction ~= nil then return book.fiction end
    return nil
end

-- Extracts `timestamp` from a raw Calibre book table (supports both top-level
-- built-in `timestamp` and custom-column `user_metadata["#timestamp"]`).
local function _extractRawTimestamp(book)
    if type(book) ~= "table" then return nil end
    if book.timestamp ~= nil then return book.timestamp end
    if type(book.metadata) == "table" and book.metadata.timestamp ~= nil then
        return book.metadata.timestamp
    end
    local um = book.user_metadata or (type(book.metadata) == "table" and book.metadata.user_metadata)
    if type(um) == "table" then
        local col = um["#timestamp"] or um["timestamp"]
        if type(col) == "table" and col["#value#"] ~= nil then
            return col["#value#"]
        elseif col ~= nil then
            return col
        end
    end
    return nil
end

-- Stable deduplication key for a book entry: prefer uuid, then lpath, then title.
function M.bookKey(book)
    if type(book) ~= "table" then return nil end
    local uuid = book.uuid or (type(book.metadata) == "table" and book.metadata.uuid)
    if type(uuid) == "string" and uuid ~= "" then
        return "uuid:" .. uuid:lower()
    end
    local lpath = book.lpath or (type(book.metadata) == "table" and book.metadata.lpath)
    if type(lpath) == "string" and lpath ~= "" then
        local norm = lpath:gsub("\\", "/"):gsub("^/+", ""):lower()
        if norm ~= "" then return "path:" .. norm end
    end
    local title = book.title or (type(book.metadata) == "table" and book.metadata.title)
    if type(title) == "string" and title ~= "" then
        local norm = title:match("^%s*(.-)%s*$"):lower()
        if norm ~= "" then return "title:" .. norm end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Persistent Storage (<settings>/simpleui/acquired_books.lua)
-- ---------------------------------------------------------------------------

local function _storePath()
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if not (ok_ds and DataStorage and DataStorage.getSettingsDir) then return nil end
    return DataStorage:getSettingsDir() .. STORE_REL_PATH
end

local function _openStore()
    local path = _storePath()
    if not path then return nil end
    local ok_ls, LuaSettings = pcall(require, "luasettings")
    if not (ok_ls and LuaSettings) then return nil end
    local dir = path:match("^(.*)/[^/]+$")
    if dir and lfs.attributes(dir, "mode") ~= "directory" then
        pcall(lfs.mkdir, dir)
    end
    local ok, store = pcall(LuaSettings.open, LuaSettings, path)
    if ok and store then return store end
    return nil
end

--- Records a raw Calibre book table (`timestamp` and/or `#fiction`) into the
--- persistent ledger without clobbering manual on-device overrides.
--- Returns true if stored/updated, false otherwise.
function M.recordBook(book)
    local year, day = M.parseTimestamp(_extractRawTimestamp(book))
    local fic       = M.normalizeFiction(_extractRawFiction(book))
    if not year and not fic then return false end

    local key = M.bookKey(book)
    if not key then return false end

    local store = _openStore()
    if not store then return false end

    local books = store:readSetting(DATA_KEY)
    if type(books) ~= "table" then books = {} end

    local existing = type(books[key]) == "table" and books[key] or {}
    local changed  = false

    if year and not existing.manual then
        if existing.excluded or existing.date ~= day or existing.year ~= year then
            existing.year     = year
            existing.date     = day
            existing.excluded = nil
            changed = true
        end
    end

    if fic and not existing.fiction_manual then
        if existing.fiction ~= fic then
            existing.fiction = fic
            changed = true
        end
    end

    if not changed then return false end

    local title = book.title or (type(book.metadata) == "table" and book.metadata.title) or ""
    if type(title) == "string" and title ~= "" then
        existing.title = title
    elseif existing.title == nil then
        existing.title = ""
    end

    books[key] = existing
    store:saveSetting(DATA_KEY, books)
    pcall(store.flush, store)
    return true
end

-- Normalizes a relative/absolute path for suffix matching against Calibre lpath.
local function _normPath(p)
    if type(p) ~= "string" or p == "" then return nil end
    return p:gsub("\\", "/"):gsub("^/+", ""):lower()
end

local function _normTitle(t)
    if type(t) ~= "string" or t == "" then return nil end
    local s = t:match("^%s*(.-)%s*$"):lower()
    return s ~= "" and s or nil
end

-- ---------------------------------------------------------------------------
-- Fallback Scan of metadata.calibre (USB transfers or patched calibre.koplugin)
-- ---------------------------------------------------------------------------

local function _findMetadataCalibreFiles()
    local candidates = {}
    local seen_dirs  = {}

    local function addDir(dir)
        if type(dir) ~= "string" or dir == "" then return end
        while #dir > 1 and dir:sub(-1) == "/" do dir = dir:sub(1, -2) end
        if seen_dirs[dir] then return end
        seen_dirs[dir] = true
        for _, name in ipairs({ "metadata.calibre", ".metadata.calibre" }) do
            local fp = dir .. "/" .. name
            if lfs.attributes(fp, "mode") == "file" then
                candidates[#candidates + 1] = fp
            end
        end
    end

    if G_reader_settings then
        addDir(G_reader_settings:readSetting("inbox_dir"))
        addDir(G_reader_settings:readSetting("home_dir"))
    end
    for _, root in ipairs({ "/mnt/us/koreader/books", "/mnt/us", "/mnt/onboard", "/mnt/sd" }) do
        addDir(root)
    end
    return candidates
end

local function _loadJsonFile(path)
    local raw = nil
    local ok_rj, rapidjson = pcall(require, "rapidjson")
    if ok_rj and rapidjson and type(rapidjson.load) == "function" then
        pcall(function() raw = rapidjson.load(path) end)
    end
    if not raw then
        local ok_j, json = pcall(require, "json")
        if ok_j and json and type(json.decode) == "function" then
            pcall(function()
                local f = io.open(path, "r")
                if f then
                    local content = f:read("*all")
                    f:close()
                    if content then raw = json.decode(content) end
                end
            end)
        end
    end
    return raw
end

--- Returns acquired-book counts per year merging the persistent ledger and any
--- `timestamp` entries found in metadata.calibre (deduplicated by book key):
---   { by_year = { [YYYY] = count, ... }, total = N }
function M.getCountsByYear()
    local merged = {} -- key -> year

    -- 1. Persistent ledger (survives book deletions and wireless slimming).
    local store = _openStore()
    if store then
        local books = store:readSetting(DATA_KEY)
        if type(books) == "table" then
            for key, entry in pairs(books) do
                if type(entry) == "table" then
                    if entry.excluded then
                        -- Tombstone prevents metadata.calibre fallback from re-adding it.
                        merged[key] = false
                    else
                        local y = tonumber(entry.year)
                        if not y and entry.date then
                            y = M.parseDateOrYear(entry.date)
                        end
                        if y and y >= 1970 and y <= 2999 then
                            merged[key] = y
                        end
                    end
                end
            end
        end
    end

    -- 2. Merge any `timestamp` present in metadata.calibre files on device.
    for _, fp in ipairs(_findMetadataCalibreFiles()) do
        local raw = _loadJsonFile(fp)
        local list = type(raw) == "table" and (raw.books or raw) or nil
        if type(list) == "table" then
            for _, b in ipairs(list) do
                local key = M.bookKey(b)
                if key and merged[key] == nil then
                    local y = M.parseTimestamp(_extractRawTimestamp(b))
                    if y then merged[key] = y end
                end
            end
        end
    end

    local by_year = {}
    local total   = 0
    for _, y in pairs(merged) do
        if type(y) == "number" then
            by_year[y] = (by_year[y] or 0) + 1
            total = total + 1
        end
    end

    return { by_year = by_year, total = total }
end

-- Formats a parsed (year, date_str) into a lexicographically sortable
-- "YYYY-MM-DD" key (bare "YYYY" becomes "YYYY-00-00" so it sorts at the start
-- of that year).
local function _sortableDate(y, d)
    if not y then return nil end
    if type(d) == "string" and #d >= 10 then
        return d:sub(1, 10)
    end
    return string.format("%04d-00-00", y)
end

--- Returns fast lookup maps of sortable purchase dates ("YYYY-MM-DD") for all
--- non-excluded books across the persistent ledger and metadata.calibre:
---   { by_path = { [norm_path] = date }, by_fname = { [lower_fname] = date },
---     by_title = { [lower_title] = date }, excluded_path = ..., excluded_title = ... }
function M.getAllDates()
    local by_path, by_fname, by_title = {}, {}, {}
    local excl_path, excl_fname, excl_title = {}, {}, {}
    local seen_keys = {}

    local function indexPathKey(k, val, is_excl)
        if type(k) ~= "string" or k:sub(1, 5) ~= "path:" then return end
        local np = k:sub(6)
        local fn = np:match("([^/]+)$")
        if is_excl then
            excl_path[np] = true
            if fn then excl_fname[fn] = true end
        else
            if not by_path[np] then by_path[np] = val end
            if fn and not by_fname[fn] then by_fname[fn] = val end
        end
    end

    -- 1. Persistent ledger (takes precedence, including manual overrides/exclusions).
    local store = _openStore()
    if store then
        local books = store:readSetting(DATA_KEY)
        if type(books) == "table" then
            for key, entry in pairs(books) do
                if type(entry) == "table" then
                    seen_keys[key] = true
                    local nt = _normTitle(entry.title)
                    if entry.excluded then
                        indexPathKey(key, nil, true)
                        if nt then excl_title[nt] = true end
                    else
                        local y, d = M.parseDateOrYear(entry.date or (entry.year and tostring(entry.year)))
                        local sdate = _sortableDate(y, d)
                        if sdate then
                            indexPathKey(key, sdate, false)
                            if nt and not by_title[nt] then by_title[nt] = sdate end
                        end
                    end
                end
            end
        end
    end

    -- 2. Merge metadata.calibre entries not already overridden in the ledger.
    for _, fp in ipairs(_findMetadataCalibreFiles()) do
        local raw  = _loadJsonFile(fp)
        local list = type(raw) == "table" and (raw.books or raw) or nil
        if type(list) == "table" then
            for _, b in ipairs(list) do
                local key = M.bookKey(b)
                if key and not seen_keys[key] then
                    local y, d  = M.parseTimestamp(_extractRawTimestamp(b))
                    local sdate = _sortableDate(y, d)
                    if sdate then
                        local lp = _normPath(b.lpath)
                        local nt = _normTitle(b.title)
                        if lp and not excl_path[lp] then
                            if not by_path[lp] then by_path[lp] = sdate end
                            local fn = lp:match("([^/]+)$")
                            if fn and not excl_fname[fn] and not by_fname[fn] then
                                by_fname[fn] = sdate
                            end
                        end
                        if nt and not excl_title[nt] and not by_title[nt] then
                            by_title[nt] = sdate
                        end
                    end
                end
            end
        end
    end

    return {
        by_path  = by_path,
        by_fname = by_fname,
        by_title = by_title,
    }
end

--- Returns fast lookup maps of normalized Fiction/Non-Fiction values
--- ("fiction" | "nonfiction") across the persistent ledger and metadata.calibre:
---   { by_path = ..., by_fname = ..., by_title = ... }
function M.getAllFiction()
    local by_path, by_fname, by_title = {}, {}, {}
    local cleared_keys = {}

    local function indexPathKey(k, val)
        if type(k) ~= "string" or k:sub(1, 5) ~= "path:" then return end
        local np = k:sub(6)
        local fn = np:match("([^/]+)$")
        if not by_path[np] then by_path[np] = val end
        if fn and not by_fname[fn] then by_fname[fn] = val end
    end

    -- 1. Persistent ledger (manual on-device overrides take precedence).
    local store = _openStore()
    if store then
        local books = store:readSetting(DATA_KEY)
        if type(books) == "table" then
            for key, entry in pairs(books) do
                if type(entry) == "table" then
                    if entry.fiction_cleared then
                        cleared_keys[key] = true
                    else
                        local fic = M.normalizeFiction(entry.fiction)
                        if fic then
                            cleared_keys[key] = true -- prevent calibre fallback from overriding
                            indexPathKey(key, fic)
                            local nt = _normTitle(entry.title)
                            if nt and not by_title[nt] then by_title[nt] = fic end
                        end
                    end
                end
            end
        end
    end

    -- 2. Merge `#fiction` present in metadata.calibre files on device.
    for _, fp in ipairs(_findMetadataCalibreFiles()) do
        local raw  = _loadJsonFile(fp)
        local list = type(raw) == "table" and (raw.books or raw) or nil
        if type(list) == "table" then
            for _, b in ipairs(list) do
                local key = M.bookKey(b)
                if key and not cleared_keys[key] then
                    local fic = M.normalizeFiction(_extractRawFiction(b))
                    if fic then
                        local lp = _normPath(b.lpath)
                        local nt = _normTitle(b.title)
                        if lp then
                            if not by_path[lp] then by_path[lp] = fic end
                            local fn = lp:match("([^/]+)$")
                            if fn and not by_fname[fn] then by_fname[fn] = fic end
                        end
                        if nt and not by_title[nt] then by_title[nt] = fic end
                    end
                end
            end
        end
    end

    return {
        by_path  = by_path,
        by_fname = by_fname,
        by_title = by_title,
    }
end

-- ---------------------------------------------------------------------------
-- Manual On-Device Read/Write Helpers (Book Hold Dialog)
-- ---------------------------------------------------------------------------

-- Finds a matching Calibre metadata entry for `filepath` / `title`, returning
-- `cal_key, cal_year, cal_day, cal_fic` if present in any metadata.calibre file.
local function _findCalibreMatch(filepath, title)
    local np    = _normPath(filepath)
    local fname = np and np:match("([^/]+)$") or nil
    local nt    = _normTitle(title)

    for _, fp in ipairs(_findMetadataCalibreFiles()) do
        local raw  = _loadJsonFile(fp)
        local list = type(raw) == "table" and (raw.books or raw) or nil
        if type(list) == "table" then
            local title_match = nil
            for _, b in ipairs(list) do
                local lp = _normPath(b.lpath)
                if lp and np and (np == lp or np:sub(-(#lp + 1)) == "/" .. lp) then
                    local y, d = M.parseTimestamp(_extractRawTimestamp(b))
                    local fic  = M.normalizeFiction(_extractRawFiction(b))
                    return M.bookKey(b), y, d, fic
                end
                if not title_match and nt and _normTitle(b.title) == nt then
                    title_match = b
                elseif not title_match and lp and fname and lp:match("([^/]+)$") == fname then
                    title_match = b
                end
            end
            if title_match then
                local y, d = M.parseTimestamp(_extractRawTimestamp(title_match))
                local fic  = M.normalizeFiction(_extractRawFiction(title_match))
                return M.bookKey(title_match), y, d, fic
            end
        end
    end
    return nil, nil, nil, nil
end

-- Resolves the canonical storage key for a book on device, reusing any existing
-- Calibre or ledger key to avoid duplicates.
local function _resolveKey(books, filepath, title, cal_key)
    if cal_key then return cal_key end
    local np    = _normPath(filepath)
    local fname = np and np:match("([^/]+)$") or nil
    local nt    = _normTitle(title)

    if type(books) == "table" then
        local path_key = np and ("path:" .. np) or nil
        if path_key and books[path_key] then return path_key end
        for k, entry in pairs(books) do
            if type(entry) == "table" then
                if fname and type(k) == "string" and k:sub(1, 5) == "path:" and k:match("([^/]+)$") == fname then
                    return k
                end
                if nt and _normTitle(entry.title) == nt then
                    return k
                end
            end
        end
    end

    if np then return "path:" .. np end
    if nt then return "title:" .. nt end
    return nil
end

--- Returns the recorded purchase date string ("YYYY-MM-DD" or "YYYY") and
--- integer year for the book at `filepath`, or nil when unset/excluded.
function M.getBookDate(filepath, title)
    local cal_key, cal_y, cal_d = _findCalibreMatch(filepath, title)
    local store = _openStore()
    local books = store and store:readSetting(DATA_KEY)
    if type(books) ~= "table" then books = {} end

    local key   = _resolveKey(books, filepath, title, cal_key)
    local entry = key and books[key]
    if type(entry) == "table" then
        if entry.excluded then return nil, nil end
        local y, d = M.parseDateOrYear(entry.date or (entry.year and tostring(entry.year)))
        if y then return d or tostring(y), y end
    end

    if cal_y then
        return cal_d or tostring(cal_y), cal_y
    end
    return nil, nil
end

local function _entryIsEmpty(e)
    return type(e) ~= "table"
        or (e.year == nil and e.date == nil and not e.excluded
            and e.fiction == nil and not e.fiction_cleared)
end

--- Manually sets or clears the purchase date for the book at `filepath`,
--- preserving any Fiction/Non-Fiction value stored on the same record.
function M.setBookDate(filepath, title, raw_text)
    local store = _openStore()
    if not store then return false end

    local books = store:readSetting(DATA_KEY)
    if type(books) ~= "table" then books = {} end

    local cal_key, cal_y = _findCalibreMatch(filepath, title)
    local key = _resolveKey(books, filepath, title, cal_key)
    if not key then return false end

    local entry = type(books[key]) == "table" and books[key] or {}
    local clean = type(raw_text) == "string" and (raw_text:match("^%s*(.-)%s*$") or "") or ""
    if clean == "" then
        entry.year = nil
        entry.date = nil
        if cal_y then
            entry.excluded = true
            entry.manual   = true
        else
            entry.excluded = nil
            entry.manual   = nil
        end
    else
        local y, d = M.parseDateOrYear(clean)
        if not y then return false end
        entry.year     = y
        entry.date     = d
        entry.excluded = nil
        entry.manual   = true
    end

    if type(title) == "string" and title ~= "" then entry.title = title end
    books[key] = _entryIsEmpty(entry) and nil or entry

    store:saveSetting(DATA_KEY, books)
    pcall(store.flush, store)
    return true
end

--- Returns "fiction" | "nonfiction" | nil for the book at `filepath`.
function M.getBookFiction(filepath, title)
    local cal_key, _y, _d, cal_fic = _findCalibreMatch(filepath, title)
    local store = _openStore()
    local books = store and store:readSetting(DATA_KEY)
    if type(books) ~= "table" then books = {} end

    local key   = _resolveKey(books, filepath, title, cal_key)
    local entry = key and books[key]
    if type(entry) == "table" then
        if entry.fiction_cleared then return nil end
        local fic = M.normalizeFiction(entry.fiction)
        if fic then return fic end
    end
    return cal_fic
end

--- Manually sets ("fiction" | "nonfiction") or clears (nil / "") the
--- Fiction/Non-Fiction flag for the book at `filepath`, preserving any
--- purchase date stored on the same record.
function M.setBookFiction(filepath, title, val)
    local store = _openStore()
    if not store then return false end

    local books = store:readSetting(DATA_KEY)
    if type(books) ~= "table" then books = {} end

    local cal_key, _y, _d, cal_fic = _findCalibreMatch(filepath, title)
    local key = _resolveKey(books, filepath, title, cal_key)
    if not key then return false end

    local entry = type(books[key]) == "table" and books[key] or {}
    local fic   = M.normalizeFiction(val)
    if not fic then
        entry.fiction = nil
        if cal_fic then
            entry.fiction_cleared = true
            entry.fiction_manual  = true
        else
            entry.fiction_cleared = nil
            entry.fiction_manual  = nil
        end
    else
        entry.fiction         = fic
        entry.fiction_cleared = nil
        entry.fiction_manual  = true
    end

    if type(title) == "string" and title ~= "" then entry.title = title end
    books[key] = _entryIsEmpty(entry) and nil or entry

    store:saveSetting(DATA_KEY, books)
    pcall(store.flush, store)
    return true
end

-- ---------------------------------------------------------------------------
-- Idempotent Calibre Wireless Hook (captures `timestamp` before slim())
-- ---------------------------------------------------------------------------

local _hooked_meta   = nil
local _orig_methods  = {}
local _HOOK_METHODS  = { "addBook", "updateBook", "update", "append" }

local function _findCalibreMetadata()
    for _, mod_name in ipairs({ "metadata", "plugins/calibre.koplugin/metadata" }) do
        local m = package.loaded[mod_name]
        if type(m) == "table" and (
            type(m.addBook) == "function"
            or type(m.updateBook) == "function"
            or type(m.findCalibreFiles) == "function"
        ) then
            return m
        end
    end
    return nil
end

function M.install()
    if _hooked_meta then return end
    local cm = _findCalibreMetadata()
    if not cm then return end

    local hooked_any = false
    for _, name in ipairs(_HOOK_METHODS) do
        if type(cm[name]) == "function" then
            local orig = cm[name]
            _orig_methods[name] = orig
            cm[name] = function(self, arg1, ...)
                if type(arg1) == "table" then
                    local ok, err = pcall(M.recordBook, arg1)
                    if not ok then
                        logger.warn("simpleui: acquired_books hook error:", err)
                    end
                end
                return orig(self, arg1, ...)
            end
            hooked_any = true
        end
    end

    if hooked_any then
        _hooked_meta = cm
    end
end

function M.uninstall()
    if not _hooked_meta then return end
    for name, orig in pairs(_orig_methods) do
        _hooked_meta[name] = orig
    end
    _orig_methods = {}
    _hooked_meta  = nil
end

return M
