-- sui_metadata_source.lua — Simple UI
-- Fast, cacheable access to book metadata for library browsing/filtering.
--
-- Two data sources are combined into one resolved row per book:
--   1. CoverBrowser's bookinfo_cache.sqlite3 (via BookInfoManager) — the
--      primary source, populated as the user opens/scans books.
--   2. Calibre's metadata.calibre (when present under base_dir) — the
--      curated source for series (name and index are taken together); for
--      every other field it only fills gaps in the bookinfo row, and it
--      contributes books the bookinfo DB does not know about yet.
--
-- Rows are resolved once per base_dir and cached. A FilterState trail then
-- filters those resolved rows in memory, so a dimension value means the same
-- thing to the facet lists, their counts and the leaf listings (see
-- FilterState.matcher and FilterState.eachFacetValue).
--
-- Every query covers the whole subtree under base_dir. When the book-info
-- database changes (see sui_bim_stamp), the rows of a subtree are read again
-- on its next query and its caches are dropped only when they differ. The
-- Calibre index is read again when its metadata.calibre changes. Call
-- MetadataSource.clearListings(base_dir) when files may have changed on disk,
-- and MetadataSource.clearCache(base_dir) to drop everything for a subtree.
--
-- Public API
-- ----------
--   MetadataSource.getMatchingFiles(bim, base_dir, filter_state)
--       -> { {fullpath, filename, title=, authors=, series=, series_key=,
--             series_index=, keywords=}, ... }  sorted by directory, filename
--   MetadataSource.getFacetValues(bim, base_dir, dimension, filter_state, include_empty)
--       -> { {value, count, key=, _first=row}, ... } sorted for display;
--          the "no value" group (key == false) is only listed when
--          include_empty is truthy
--   MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)
--       -> rows matching the trail for which accept(row) is true (cached,
--          read-only; `variant` identifies what accept depends on)
--   MetadataSource.getValidFacetCounts(bim, base_dir, dimension, filter_state, variant, accept)
--       -> counts, firsts: per facet key, the number of accepted rows and the
--          paths of the first MetadataSource.FIRST_PATHS of them (cached,
--          read-only)
--   MetadataSource.getFolderSeries(bim, dir)
--       -> { [filename] = {series=, series_index=}, ... } | nil
--   MetadataSource.getSeriesByPath(bim, base_dir)
--       -> { [fullpath] = {series=, series_index=}, ... }  (books with a series, one read for the subtree)
--   MetadataSource.getCalibreKeywords(base_dir, path)
--       -> the book's tags in base_dir's metadata.calibre, joined by "\n" | nil
--   MetadataSource.getBookKeywords(path, file_keywords)
--       -> file_keywords, or the book's Calibre tags under the home folder | nil
--   MetadataSource.sortFiles(files, active_dimension)  -- mutates in place
--   MetadataSource.clearListings(base_dir)  -- drops what depends on the files on disk
--   MetadataSource.clearCache(base_dir)  -- base_dir == nil clears everything

local logger      = require("logger")
local lfs         = require("libs/libkoreader-lfs")
local ffiUtil     = require("ffi/util")
local LRU         = require("infra/sui_lru")
local FilterState = require("features/library/sui_filter_state")
local BimStamp    = require("features/library/sui_bim_stamp")
local SUISettings = require("infra/sui_store")

local MetadataSource = {}

local SETTING_PUB_YEAR_OVERRIDES = "simpleui_pub_year_overrides"

-- ---------------------------------------------------------------------------
-- Caches
-- ---------------------------------------------------------------------------

-- Folders whose whole-subtree data is kept at once: the rows of a large
-- library are the biggest item here, and browsing rarely spans more folders.
local MAX_BASE_DIRS = 4
-- Per-trail results kept at once. They only hold references to the shared
-- rows, so a few dozen entries stay small while covering a long drill-down.
local MAX_DERIVED_ENTRIES = 24

-- Keyed by normalized base_dir:
local _scope_rows_cache     = LRU.new{ max_entries = MAX_BASE_DIRS }  -- resolved rows for the whole subtree
local _calibre_index_cache  = LRU.new{ max_entries = MAX_BASE_DIRS }  -- { index = table | false, stamp = }
-- Scoped by normalized base_dir, keyed by the serialized trail plus a suffix:
local _matching_files_cache = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail] = rows matching it
local _facet_values_cache   = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail .. "\31" .. dimension] = { {value, count, key=, _first=row}, ... }
local _valid_rows_cache     = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail .. "\29" .. variant] = rows accepted by the caller
local _valid_facets_cache   = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail .. "\31" .. dimension .. "\29" .. variant] = { counts, reprs }

local _all_caches = {
    _scope_rows_cache, _calibre_index_cache, _matching_files_cache,
    _facet_values_cache, _valid_rows_cache, _valid_facets_cache,
}

local function normalizeBaseDir(dir)
    while #dir > 1 and dir:sub(-1) == "/" do dir = dir:sub(1, -2) end
    return dir
end

local function serializeTrail(filter_state)
    local parts = {}
    for _, entry in ipairs(filter_state and filter_state.trail or {}) do
        parts[#parts + 1] = entry.dimension
        parts[#parts + 1] = (entry.value == false) and "\0" or tostring(entry.value)
    end
    return table.concat(parts, "\31")
end

local function isWithin(base_dir, prefix)
    return base_dir == prefix or base_dir:sub(1, #prefix + 1) == prefix .. "/"
end

-- Caches derived from the files on disk (the caller's accept predicate).
local _listing_caches = { _valid_rows_cache, _valid_facets_cache }

-- Per normalized base_dir: stamp of the book-info database its cached data
-- was checked against.
local _verified = {}

-- Persistent EPUB publication-year cache (<settings>/simpleui/pub_years_cache.lua),
-- keyed by filepath with file mtime validation so EPUB ZIP archives are only
-- opened once across restarts instead of synchronously on every Library open.
local _PUB_YEAR_STORE_REL = "/simpleui/pub_years_cache.lua"
local _doc_year_cache     = nil -- nil = not yet loaded from disk; table once loaded
local _doc_year_dirty     = false

local function _openPubYearStore()
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if not (ok_ds and DataStorage and DataStorage.getSettingsDir) then return nil end
    local ok_ls, LuaSettings = pcall(require, "luasettings")
    if not (ok_ls and LuaSettings) then return nil end
    local path = DataStorage:getSettingsDir() .. _PUB_YEAR_STORE_REL
    local dir  = path:match("^(.*)/[^/]+$")
    if dir and lfs.attributes(dir, "mode") ~= "directory" then
        pcall(lfs.mkdir, dir)
    end
    local ok, store = pcall(LuaSettings.open, LuaSettings, path)
    return ok and store or nil
end

local function _loadDocYearCache()
    if _doc_year_cache ~= nil then return _doc_year_cache end
    _doc_year_cache = {}
    local store = _openPubYearStore()
    if store then
        local saved = store:readSetting("years")
        if type(saved) == "table" then
            _doc_year_cache = saved
        end
    end
    return _doc_year_cache
end

local function _flushDocYearCache()
    if not _doc_year_dirty or not _doc_year_cache then return end
    _doc_year_dirty = false
    local store = _openPubYearStore()
    if store then
        store:saveSetting("years", _doc_year_cache)
        pcall(store.flush, store)
    end
end

-- Clears, in each of `caches`, every entry whose base_dir is `base_dir` or a
-- subdirectory of it. base_dir == nil clears everything.
local function clearScopes(caches, base_dir)
    if not base_dir then
        for _, cache in ipairs(caches) do cache:clear() end
        return
    end
    local prefix = normalizeBaseDir(base_dir)
    local function belowPrefix(key, scope) return isWithin(scope or key, prefix) end
    for _, cache in ipairs(caches) do cache:removeWhere(belowPrefix) end
end

-- Clears every cache entry whose base_dir is `base_dir` or a subdirectory
-- of it (so invalidating a parent also invalidates narrower queries below
-- it). base_dir == nil clears everything.
function MetadataSource.clearCache(base_dir)
    clearScopes(_all_caches, base_dir)
    if not base_dir then
        _verified = {}
        return
    end
    local prefix = normalizeBaseDir(base_dir)
    for scope in pairs(_verified) do
        if isWithin(scope, prefix) then _verified[scope] = nil end
    end
end

function MetadataSource.clearListings(base_dir)
    clearScopes(_listing_caches, base_dir)
end

-- ---------------------------------------------------------------------------
-- Calibre metadata.calibre backfill & document metadata fallback
-- ---------------------------------------------------------------------------

local function findCalibreDir(start_path)
    if not start_path or start_path == "" then return nil end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not (ok_lfs and lfs) then return nil end

    local function hasMeta(dir)
        return (lfs.attributes(dir .. "/metadata.calibre", "mode") == "file") or
               (lfs.attributes(dir .. "/.metadata.calibre", "mode") == "file")
    end

    local dir = start_path
    if lfs.attributes(dir, "mode") == "file" then
        dir = dir:match("^(.-)/[^/]+$")
    end

    while dir and dir ~= "" and dir ~= "/" do
        if hasMeta(dir) then return dir end
        dir = dir:match("^(.-)/[^/]+$")
    end

    if G_reader_settings then
        local home = G_reader_settings:readSetting("home_dir")
        if home and hasMeta(home) then return home end
    end

    for _, root in ipairs({ "/mnt/us", "/mnt/onboard", "/mnt/sd" }) do
        if hasMeta(root) then return root end
    end

    return nil
end

local function extractYearFromOpf(opf_text)
    if not opf_text then return nil end
    local pub_date = opf_text:match("<dc:date[^>]-event=[\"']publication[\"'][^>]*>([^<]+)</dc:date>")
    if not pub_date then
        pub_date = opf_text:match("<meta[^>]-property=[\"']dcterms:issued[\"'][^>]*>([^<]+)</meta>")
    end
    if not pub_date then
        pub_date = opf_text:match("<dc:date[^>]*>([^<]+)</dc:date>")
    end
    if pub_date then
        local y = pub_date:match("(%d%d%d%d)")
        if y then
            local num = tonumber(y)
            if num and num > 0 and num < 3000 then return num end
        end
    end
    return nil
end

local function readDocYear(filepath)
    if not filepath or type(filepath) ~= "string" then return nil end
    if not filepath:lower():match("%.epub$") then return nil end

    local cache  = _loadDocYearCache()
    local target = filepath
    local attr   = lfs.attributes(target)
    if not (attr and attr.mode == "file") then
        if target:sub(1, 8) == "/mnt/us/" then
            local alt = "/mnt/base-us/" .. target:sub(9)
            local alt_attr = lfs.attributes(alt)
            if alt_attr and alt_attr.mode == "file" then
                target, attr = alt, alt_attr
            end
        elseif target:sub(1, 13) == "/mnt/base-us/" then
            local alt = "/mnt/us/" .. target:sub(14)
            local alt_attr = lfs.attributes(alt)
            if alt_attr and alt_attr.mode == "file" then
                target, attr = alt, alt_attr
            end
        end
    end

    if not (attr and attr.mode == "file") then
        return nil
    end

    local mtime  = attr.modification or 0
    local cached = cache[filepath]
    if type(cached) == "table" and cached.mtime == mtime then
        return cached.year or nil
    end

    local year = nil
    local ok_arc, Archiver = pcall(require, "ffi/archiver")
    if ok_arc and Archiver and Archiver.Reader then
        local reader = Archiver.Reader:new()
        local ok_open = pcall(function() return reader:open(target) end)
        if ok_open and reader then
            local ok_iter, err_iter = pcall(function()
                for entry in reader:iterate() do
                    if entry.mode == "file" and entry.path:lower():match("%.opf$") then
                        local content = reader:extractToMemory(entry.path)
                        if content then
                            year = extractYearFromOpf(content)
                            if year then break end
                        end
                    end
                end
            end)
            if not ok_iter then
                logger.warn("simpleui: damaged or unreadable epub archive:", target, tostring(err_iter))
            end
            pcall(function() reader:close() end)
        end
    end

    cache[filepath] = { mtime = mtime, year = year or false }
    _doc_year_dirty = true
    return year
end

-- Loads metadata.calibre reachable from `dir` directly from JSON and returns a lookup table
-- keyed by full path and filename: { [fullpath] = {title, authors, series, series_index,
-- keywords, pubdate, pub_year}, ... }. Returns false when none exists.
-- Cached for the session (per base_dir actually queried).
-- Size and modification time of the metadata.calibre files reachable from `dir`.
local function calibreStamp(dir)
    local base = findCalibreDir(dir) or dir
    local parts = {}
    for _, name in ipairs({ "metadata.calibre", ".metadata.calibre" }) do
        local attr = lfs.attributes(base .. "/" .. name)
        parts[#parts + 1] = attr and (attr.size .. ":" .. attr.modification) or "-"
    end
    return table.concat(parts, "|")
end

-- `stamp` is calibreStamp(dir); a cached index read under another stamp is
-- read again.
local function loadCalibreIndex(dir, stamp)
    local base = findCalibreDir(dir) or dir
    stamp = stamp or calibreStamp(base)
    local cached = _calibre_index_cache:get(base)
    if cached ~= nil and cached.stamp == stamp then return cached.index end

    local file_path = nil
    if lfs.attributes(base .. "/metadata.calibre", "mode") == "file" then
        file_path = base .. "/metadata.calibre"
    elseif lfs.attributes(base .. "/.metadata.calibre", "mode") == "file" then
        file_path = base .. "/.metadata.calibre"
    end

    if not file_path then
        _calibre_index_cache:put(base, { index = false, stamp = stamp })
        return false
    end

    local raw = nil
    local ok_rj, rapidjson = pcall(require, "rapidjson")
    if ok_rj and rapidjson and type(rapidjson.load) == "function" then
        pcall(function() raw = rapidjson.load(file_path) end)
    end
    if not raw then
        local ok_json, json = pcall(require, "json")
        if ok_json and json and type(json.decode) == "function" then
            pcall(function()
                local f = io.open(file_path, "r")
                if f then
                    local content = f:read("*all")
                    f:close()
                    if content then raw = json.decode(content) end
                end
            end)
        end
    end

    if not raw then
        _calibre_index_cache:put(base, { index = false, stamp = stamp })
        return false
    end

    local books = raw.books or (type(raw) == "table" and raw)
    if type(books) ~= "table" then
        _calibre_index_cache:put(base, { index = false, stamp = stamp })
        return false
    end

    local index = {}
    for _, b in ipairs(books) do
        local lpath = b.lpath
        if lpath and type(lpath) == "string" then
            local norm_lpath = lpath:gsub("\\", "/")
            while #norm_lpath > 0 and norm_lpath:sub(1, 1) == "/" do
                norm_lpath = norm_lpath:sub(2)
            end
            local fullpath = base .. "/" .. norm_lpath

            local authors_str = nil
            if type(b.authors) == "table" and #b.authors > 0 then
                authors_str = table.concat(b.authors, "\n")
            elseif type(b.authors) == "string" and b.authors ~= "" then
                authors_str = b.authors
            end

            local keywords_str = nil
            if type(b.tags) == "table" and #b.tags > 0 then
                local valid = {}
                for _, tag in ipairs(b.tags) do
                    if type(tag) == "string" and tag ~= "" and not tag:match("^PLUGBOARD TEMPLATE ERROR") then
                        valid[#valid + 1] = tag
                    end
                end
                if #valid > 0 then
                    keywords_str = table.concat(valid, "\n")
                end
            elseif type(b.tags) == "string" and b.tags ~= "" then
                if not b.tags:match("^PLUGBOARD TEMPLATE ERROR") then
                    keywords_str = b.tags
                end
            end

            local series = (type(b.series) == "string" and b.series ~= "") and b.series or nil
            local series_index = (type(b.series_index) == "number") and b.series_index or nil
            local title = (type(b.title) == "string" and b.title ~= "") and b.title or nil

            local pubdate_str = (type(b.pubdate) == "string" and b.pubdate)
                             or (type(b.date) == "string" and b.date)
                             or (type(b.timestamp) == "string" and b.timestamp)
            local pub_year = nil
            if pubdate_str then
                local y = pubdate_str:match("(%d%d%d%d)")
                if y then
                    local num = tonumber(y)
                    if num and num > 0 and num < 3000 then pub_year = num end
                end
            end

            local item = {
                title = title,
                authors = authors_str,
                series = series,
                series_index = series_index,
                keywords = keywords_str,
                pubdate = pubdate_str,
                pub_year = pub_year,
            }
            index[fullpath] = item
            local fname = fullpath:match("([^/]+)$")
            if fname and not index[fname] then
                index[fname] = item
            end
        end
    end

    index = next(index) and index or false
    _calibre_index_cache:put(base, { index = index, stamp = stamp })
    return index
end

function MetadataSource.getCalibreKeywords(base_dir, path)
    if path:sub(1, #base_dir + 1) ~= base_dir .. "/" then return nil end
    local index = loadCalibreIndex(base_dir, calibreStamp(base_dir))
    if not index then return nil end
    local fname = path:match("([^/]+)$")
    local rec = index[path] or (fname and index[fname])
    return rec and rec.keywords
end

function MetadataSource.getBookKeywords(path, file_keywords)
    if file_keywords and file_keywords ~= "" then return file_keywords end
    local home = require("engines/sui_library_scan").resolveHomeDir()
    return home and MetadataSource.getCalibreKeywords(home, path)
end

-- ---------------------------------------------------------------------------
-- Row resolution
-- ---------------------------------------------------------------------------

local function nonEmpty(value)
    if value ~= nil and value ~= "" then return value end
end

local function cleanKeywords(raw)
    if not raw or raw == "" then return nil end
    local valid = {}
    for token in raw:gmatch("[^\n]+") do
        if not token:match("^PLUGBOARD TEMPLATE ERROR") then
            valid[#valid + 1] = token
        end
    end
    if #valid > 0 then
        return table.concat(valid, "\n")
    end
    return nil
end

-- Resolves a bookinfo row in place, optionally against its Calibre record.
-- The Calibre series wins as a name/index pair; the bookinfo index only
-- survives when both sources name the same series. Series names are
-- normalized (see FilterState.parseSeries) and get a comparison key.
local function resolveRow(row, cal, overrides)
    local name, suffix_index = FilterState.parseSeries(row.series)
    local index = row.series_index or suffix_index

    if cal then
        local cal_name, cal_suffix = FilterState.parseSeries(cal.series)
        if cal_name then
            local same = name ~= nil and FilterState.seriesKey(name) == FilterState.seriesKey(cal_name)
            name, index = cal_name, cal.series_index or cal_suffix or (same and index) or nil
        end
        row.title    = nonEmpty(row.title)    or cal.title
        row.authors  = nonEmpty(row.authors)  or cal.authors
        row.keywords = nonEmpty(row.keywords) or cal.keywords
        row.pubdate  = cal.pubdate
        row.pub_year = cal.pub_year
    end

    if overrides == nil then
        overrides = SUISettings:readSetting(SETTING_PUB_YEAR_OVERRIDES) or false
    end
    if overrides and overrides[row[1]] ~= nil then
        row.pub_year = overrides[row[1]]
    end

    if not row.pub_year then
        row.pub_year = readDocYear(row[1])
    end

    row.authors, row.keywords = nonEmpty(row.authors), cleanKeywords(row.keywords)
    row.series, row.series_index = name, index
    row.series_key = name and FilterState.seriesKey(name)
end

-- ---------------------------------------------------------------------------
-- Scope query
-- ---------------------------------------------------------------------------

local _SQL_SCOPE = "SELECT directory, filename, title, authors, series, series_index, keywords"
                .. " FROM bookinfo WHERE directory GLOB ?"
                .. " ORDER BY directory ASC, filename ASC"

-- Runs `sql` with one bound parameter and passes every result row to
-- `on_row`. Returns false when the query fails.
local function eachRow(bim, sql, param, on_row)
    local stmt
    local ok, err = pcall(function()
        bim:openDbConnection()
        stmt = bim.db_conn:prepare(sql)
        stmt:bind(param)
        while true do
            local row = stmt:step()
            if not row then break end
            on_row(row)
        end
    end)
    if stmt then pcall(function() stmt:finalize() end) end
    if not ok then logger.warn("sui_metadata_source: SQL error:", tostring(err)) end
    return ok
end

local function queryBookInfo(bim, base_dir)
    local rows = {}
    local ok = eachRow(bim, _SQL_SCOPE, base_dir .. "/*", function(row)
        -- The `directory` column always stores a trailing slash, so the
        -- full path is a plain concatenation.
        rows[#rows + 1] = {
            row[1] .. row[2], row[2],
            title = row[3], authors = row[4], series = row[5],
            series_index = tonumber(row[6]), keywords = row[7],
        }
    end)
    return ok and rows or nil
end

local _SQL_FOLDER_SERIES = "SELECT filename, series, series_index FROM bookinfo WHERE directory = ?"

-- Series name and index of every book the database holds for the folder
-- `dir` (trailing slash included, subfolders excluded), in a single query.
-- Returns nil when the query fails.
function MetadataSource.getFolderSeries(bim, dir)
    local props = {}
    local ok = eachRow(bim, _SQL_FOLDER_SERIES, dir, function(row)
        props[row[1]] = { series = row[2], series_index = tonumber(row[3]) }
    end)
    return ok and props or nil
end

-- Resolved rows for every book under base_dir: bookinfo rows in
-- (directory, filename) order, then Calibre-only books in path order, then
-- books on disk absent from bookinfo_cache (e.g. just edited via KOReader's
-- "Edit book metadata", which calls deleteBookInfo to invalidate the cache).
-- Calibre stamp each cached row list was resolved under, kept with the list.
local _rows_calibre     = setmetatable({}, { __mode = "k" })
local _bg_extract_queued = {}

function MetadataSource.forgetQueuedExtract(filepath)
    if filepath then
        _bg_extract_queued[filepath] = nil
    else
        _bg_extract_queued = {}
    end
end

local function cleanSidecarProp(v)
    if type(v) == "string" then
        if v == "" or v == "N/A" then return nil end
        return v
    end
    return v
end

local function pickProp(custom_props, doc_props, key)
    if custom_props and custom_props[key] ~= nil then
        return cleanSidecarProp(custom_props[key])
    end
    if doc_props and doc_props[key] ~= nil then
        return cleanSidecarProp(doc_props[key])
    end
    return nil
end

-- Reads metadata from a book's KOReader sidecar (custom_metadata.lua, or
-- metadata.<ext>.lua when no custom_metadata exists) without creating files.
local function readSidecarRow(fullpath, fname)
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not (ok_ds and DocSettings and type(DocSettings.openSettingsFile) == "function") then
        return nil, false
    end

    local custom_props, doc_props
    local has_sidecar = false

    if type(DocSettings.findCustomMetadataFile) == "function" then
        local ok_cf, cmf = pcall(DocSettings.findCustomMetadataFile, DocSettings, fullpath)
        if ok_cf and cmf then
            local ok_cs, cs = pcall(DocSettings.openSettingsFile, cmf)
            if ok_cs and cs then
                has_sidecar  = true
                custom_props = cs:readSetting("custom_props")
                doc_props    = cs:readSetting("doc_props")
            end
        end
    end

    if not doc_props and type(DocSettings.findSidecarFile) == "function" then
        local ok_sf, scf = pcall(DocSettings.findSidecarFile, DocSettings, fullpath)
        if ok_sf and scf then
            local ok_ss, ss = pcall(DocSettings.openSettingsFile, scf)
            if ok_ss and ss then
                has_sidecar = true
                doc_props   = ss:readSetting("doc_props")
            end
        end
    end

    if not has_sidecar then return nil, false end

    local title        = pickProp(custom_props, doc_props, "title")
    local authors      = pickProp(custom_props, doc_props, "authors")
    local series       = pickProp(custom_props, doc_props, "series")
    local series_index = tonumber(pickProp(custom_props, doc_props, "series_index"))
    local keywords     = pickProp(custom_props, doc_props, "keywords")

    if not (title or authors or series or keywords) then
        return nil, true
    end

    return {
        fullpath, fname,
        title        = title,
        authors      = authors,
        series       = series,
        series_index = series_index,
        keywords     = keywords,
    }, true
end

local function fetchScopeRows(bim, base_dir)
    local cal_stamp = calibreStamp(base_dir)
    local rows = queryBookInfo(bim, base_dir)
    if not rows then
        rows = {}
        _rows_calibre[rows] = cal_stamp
        return rows
    end

    local cal_index = loadCalibreIndex(base_dir, cal_stamp)
    local overrides = SUISettings:readSetting(SETTING_PUB_YEAR_OVERRIDES) or false
    local seen = {}
    for _, row in ipairs(rows) do
        seen[row[1]] = true
        local cal = cal_index and (cal_index[row[1]] or (row[2] and cal_index[row[2]]))
        resolveRow(row, cal, overrides)
    end

    if cal_index then
        local extra = {}
        for fullpath in pairs(cal_index) do
            if fullpath:find("/", 1, true) and not seen[fullpath] then
                extra[#extra + 1] = fullpath
            end
        end
        table.sort(extra)
        for _, fullpath in ipairs(extra) do
            local fname = fullpath:match("([^/]+)$")
            if fname then
                local cal = cal_index[fullpath]
                local row = {
                    fullpath, fname,
                    title = cal.title, authors = cal.authors, series = cal.series,
                    series_index = cal.series_index, keywords = cal.keywords,
                    pubdate = cal.pubdate, pub_year = cal.pub_year,
                }
                resolveRow(row, nil, overrides)
                rows[#rows + 1] = row
                seen[fullpath] = true
            end
        end
    end

    -- Fallback for books on disk missing from bookinfo_cache.sqlite3 (for
    -- example after "Edit book metadata" calls BookInfoManager:deleteBookInfo
    -- while browsing a virtual Library view). Reads sidecar/custom_metadata
    -- immediately so the book never vanishes, and schedules background
    -- re-extraction so bookinfo_cache.sqlite3 self-heals.
    local ok_ls, LibraryScan = pcall(require, "engines/sui_library_scan")
    if ok_ls and LibraryScan and type(LibraryScan.getFileList) == "function" then
        local ok_fl, disk_files = pcall(LibraryScan.getFileList, base_dir)
        if ok_fl and type(disk_files) == "table" then
            local to_extract = {}
            for _, fullpath in ipairs(disk_files) do
                if not seen[fullpath] then
                    local fname = fullpath:match("([^/]+)$")
                    if fname then
                        local row, has_sidecar = readSidecarRow(fullpath, fname)
                        if row then
                            local cal = cal_index and (cal_index[fullpath] or cal_index[fname])
                            resolveRow(row, cal, overrides)
                            rows[#rows + 1] = row
                            seen[fullpath] = true
                        end
                        if not _bg_extract_queued[fullpath]
                                and (has_sidecar or not fname:lower():match("%.txt$")) then
                            _bg_extract_queued[fullpath] = true
                            to_extract[#to_extract + 1] = { filepath = fullpath }
                        end
                    end
                end
            end
            if #to_extract > 0 and bim and type(bim.extractInBackground) == "function" then
                local ok_uim, UIManager = pcall(require, "ui/uimanager")
                if ok_uim and UIManager and type(UIManager.nextTick) == "function" then
                    UIManager:nextTick(function()
                        pcall(bim.extractInBackground, bim, to_extract)
                    end)
                end
            end
        end
    end

    _flushDocYearCache()
    _rows_calibre[rows] = cal_stamp
    return rows
end

local function getScopeRows(bim, base_dir)
    base_dir = normalizeBaseDir(base_dir)
    local rows = _scope_rows_cache:get(base_dir)
    if not rows then
        rows = _scope_rows_cache:put(base_dir, fetchScopeRows(bim, base_dir))
    end
    return rows
end

-- Whether two resolved row lists hold the same books with the same metadata.
local function sameRows(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        local x, y = a[i], b[i]
        if x[1] ~= y[1] or x.title ~= y.title or x.authors ~= y.authors
                or x.keywords ~= y.keywords or x.series ~= y.series
                or x.series_index ~= y.series_index or x.pub_year ~= y.pub_year then
            return false
        end
    end
    return true
end

-- Brings the caches of base_dir up to date before a query: everything goes
-- when its metadata.calibre changed since its rows were read; after a change
-- of the book-info database its rows are read again and its caches are
-- dropped only when they differ.
local function syncScope(bim, base_dir)
    local scope = normalizeBaseDir(base_dir)
    local cached = _scope_rows_cache:peek(scope)
    if cached and _rows_calibre[cached] ~= calibreStamp(scope) then MetadataSource.clearCache(scope) end

    local stamp = BimStamp.get() or ""
    if _verified[scope] == stamp then return end
    local rows = _scope_rows_cache:peek(scope)
    local fresh = rows and fetchScopeRows(bim, scope)
    if not (rows and sameRows(rows, fresh)) then
        clearScopes({ _scope_rows_cache, _matching_files_cache, _facet_values_cache,
                      _valid_rows_cache, _valid_facets_cache }, scope)
        if fresh then _scope_rows_cache:put(scope, fresh) end
    end
    _verified[scope] = stamp
end

-- Series name and index of every book under base_dir that has a series, by
-- full path, from the cached rows of the whole subtree (Calibre included).
-- The map is kept with the rows it was built from and goes with them.
local _series_by_rows = setmetatable({}, { __mode = "k" })

function MetadataSource.getSeriesByPath(bim, base_dir)
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)
    local rows = getScopeRows(bim, base_dir)
    local map = _series_by_rows[rows]
    if not map then
        map = {}
        for _, row in ipairs(rows) do
            if row.series then map[row[1]] = { series = row.series, series_index = row.series_index } end
        end
        _series_by_rows[rows] = map
    end
    return map
end

local function copyArray(array)
    local copy = {}
    for i, value in ipairs(array) do copy[i] = value end
    return copy
end

-- The cached rows matching the trail. Internal: the array is shared, so
-- callers must not mutate it.
local function matchingRows(bim, base_dir, filter_state)
    base_dir = normalizeBaseDir(base_dir)
    local trail_key = serializeTrail(filter_state)
    local cached = _matching_files_cache:get(trail_key, base_dir)
    if cached then return cached end

    local rows = getScopeRows(bim, base_dir)
    local trail = filter_state and filter_state.trail
    if trail and #trail > 0 then
        local matches = FilterState.matcher(trail)
        local filtered = {}
        for _, row in ipairs(rows) do
            if matches(row) then filtered[#filtered + 1] = row end
        end
        rows = filtered
    end
    return _matching_files_cache:put(trail_key, rows, 0, base_dir)
end

-- Returns a COPY of the (internally cached) matching-files array. Callers
-- are free to sort or otherwise mutate the array they receive — the cache
-- itself is never touched here, so a caller sorting by one active_dimension
-- can never corrupt the result another caller expects in a different order.
function MetadataSource.getMatchingFiles(bim, base_dir, filter_state)
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)
    return copyArray(matchingRows(bim, base_dir, filter_state))
end

-- ---------------------------------------------------------------------------
-- Collation
-- ---------------------------------------------------------------------------

local function strcollSafe(a, b)
    if a == b then return false end
    if not a then return false end
    if not b then return true end
    return ffiUtil.strcoll(a, b)
end

-- ---------------------------------------------------------------------------
-- Facet values (grouping + counts)
-- ---------------------------------------------------------------------------

-- The grouping pass + strcoll sort below is the expensive part of this
-- function (O(#matching files) to group, O(n log n) strcoll comparisons to
-- sort) — cheap for a single call, but this function is called on every
-- author/series/tags tab switch, so without memoization it re-pays that
-- cost every time even when the matching rows are a cache hit. Cached under
-- the same coordinates as _matching_files_cache, with the dimension appended,
-- and invalidated by the same MetadataSource.clearCache(base_dir).
--
-- Values are grouped by their comparison key; the entry displays the
-- spelling of the first row that contributed to it.
local function computeFacetValues(rows, definition)
    local groups, out = {}, {}
    local current
    local function add(key, value)
        local entry = groups[key]
        if not entry then
            entry = { value, 0, key = key, _first = current }
            groups[key] = entry
            out[#out + 1] = entry
        end
        entry[2] = entry[2] + 1
    end

    for _, row in ipairs(rows) do
        current = row
        FilterState.eachFacetValue(row, definition, add)
    end

    table.sort(out, function(a, b) return strcollSafe(a[1], b[1]) end)
    return out
end

function MetadataSource.getFacetValues(bim, base_dir, dimension, filter_state, include_empty)
    if not FilterState.isDimension(dimension) then return {} end
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)

    local scope = normalizeBaseDir(base_dir)
    local key = serializeTrail(filter_state) .. "\31" .. dimension
    local cached = _facet_values_cache:get(key, scope)
    if not cached then
        cached = _facet_values_cache:put(key, computeFacetValues(
            matchingRows(bim, base_dir, filter_state), FilterState.DIMENSIONS[dimension]), 0, scope)
    end
    -- Return a shallow copy: cheap (copies entry refs, not rows), and keeps
    -- callers free to sort/mutate what they receive without corrupting the
    -- cache — same contract as getMatchingFiles. The cache always holds the
    -- full list; the "no value" group is dropped from the copy only.
    if include_empty then return copyArray(cached) end
    local values = {}
    for i = 1, #cached do
        if cached[i].key ~= false then values[#values + 1] = cached[i] end
    end
    return values
end

-- ---------------------------------------------------------------------------
-- Validated rows (rows the caller's predicate accepts)
-- ---------------------------------------------------------------------------

-- `accept(row)` is typically a filesystem check (file exists, file chooser
-- shows it), which costs a syscall per row. The outcome is cached under
-- `variant`, a string naming the state accept depends on: callers must use
-- the same variant only for predicates that behave identically. Returned
-- arrays are shared — callers must not mutate them.
function MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)

    local scope = normalizeBaseDir(base_dir)
    local key = serializeTrail(filter_state) .. "\29" .. variant
    local valid = _valid_rows_cache:get(key, scope)
    if not valid then
        valid = {}
        for _, row in ipairs(matchingRows(bim, base_dir, filter_state)) do
            if accept(row) then valid[#valid + 1] = row end
        end
        _valid_rows_cache:put(key, valid, 0, scope)
    end
    return valid
end

-- Books kept per facet: enough to fill a folder cover and look past books
-- without cover art.
MetadataSource.FIRST_PATHS = 8

-- Per facet key (entry.key of getFacetValues): the number of accepted rows
-- and the paths of the first FIRST_PATHS of them. Same caching contract as
-- getValidRows.
function MetadataSource.getValidFacetCounts(bim, base_dir, dimension, filter_state, variant, accept)
    if not FilterState.isDimension(dimension) then return {}, {} end

    local rows = MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)
    local scope = normalizeBaseDir(base_dir)
    local key = serializeTrail(filter_state) .. "\31" .. dimension .. "\29" .. variant
    local cached = _valid_facets_cache:get(key, scope)
    if not cached then
        local counts, firsts, first_years = {}, {}, {}
        local current_row
        local function count(facet_key)
            counts[facet_key] = (counts[facet_key] or 0) + 1
            local first = firsts[facet_key]
            if not first then
                firsts[facet_key] = { current_row[1] }
            elseif #first < MetadataSource.FIRST_PATHS then
                first[#first + 1] = current_row[1]
            end
            if current_row.pub_year then
                local fy = first_years[facet_key]
                if not fy or current_row.pub_year < fy then
                    first_years[facet_key] = current_row.pub_year
                end
            end
        end
        local definition = FilterState.DIMENSIONS[dimension]
        for _, row in ipairs(rows) do
            current_row = row
            FilterState.eachFacetValue(row, definition, count)
        end
        cached = _valid_facets_cache:put(key, { counts, firsts, first_years }, 0, scope)
    end
    return cached[1], cached[2], cached[3]
end

-- ---------------------------------------------------------------------------
-- Sorting
-- ---------------------------------------------------------------------------

-- Sort by: series (author dimension only), series_index, title, filename.
function MetadataSource.sortFiles(files, active_dimension)
    local is_author = (active_dimension == "author")
    table.sort(files, function(a, b)
        if is_author then
            local as, bs = a.series_key, b.series_key
            if as ~= bs then return strcollSafe(as, bs) end
        end
        local ai, bi = a.series_index, b.series_index
        if ai ~= bi then
            if not ai then return false end
            if not bi then return true end
            return ai < bi
        end
        local at = a.title or a[2]
        local bt = b.title or b[2]
        if at ~= bt then return strcollSafe(at, bt) end
        return strcollSafe(a[2], b[2])
    end)
end

-- ---------------------------------------------------------------------------
-- Publication year overrides
-- ---------------------------------------------------------------------------

local findCalibreBase = findCalibreDir

function MetadataSource.getBookPubYear(filepath, base_dir)
    if not filepath then return nil end
    local overrides = SUISettings:readSetting(SETTING_PUB_YEAR_OVERRIDES)
    if overrides and overrides[filepath] ~= nil then
        return overrides[filepath]
    end

    local ok_ds, ds = pcall(function()
        local DocSettings = require("docsettings")
        return DocSettings:open(filepath)
    end)
    if ok_ds and ds then
        local y = ds:readSetting("custom_pub_year")
        if y ~= nil then return tonumber(y) end
        local props = ds:readSetting("doc_props")
        if type(props) == "table" and type(props.date) == "string" then
            local dy = props.date:match("(%d%d%d%d)")
            if dy then
                local num = tonumber(dy)
                if num and num > 0 and num < 3000 then return num end
            end
        end
    end

    local fname = filepath:match("([^/]+)$")
    local bdir = base_dir or findCalibreDir(filepath) or filepath:match("^(.-)/[^/]+$")
    if bdir then
        local cal_index = loadCalibreIndex(bdir)
        local cal = cal_index and (cal_index[filepath] or (fname and cal_index[fname]))
        if cal and cal.pub_year then
            return cal.pub_year
        end
    end

    local doc_y = readDocYear(filepath)
    if doc_y then return doc_y end

    local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
    if ok_dr and DocumentRegistry and DocumentRegistry.openDocument then
        local ok, doc = pcall(DocumentRegistry.openDocument, DocumentRegistry, filepath)
        if ok and doc then
            local props = doc.getProps and doc:getProps()
            if not props and doc.getDocumentProps then
                props = doc:getDocumentProps()
            end
            if doc.close then pcall(doc.close, doc) end
            if props then
                local date_str = props.pubdate or props.date or props.issued
                if type(date_str) == "string" then
                    local matched = date_str:match("(%d%d%d%d)")
                    if matched then
                        local num = tonumber(matched)
                        if num and num > 0 and num < 3000 then return num end
                    end
                end
            end
        end
    end

    return nil
end

function MetadataSource.setBookPubYear(filepath, year)
    if not filepath then return end
    local overrides = SUISettings:readSetting(SETTING_PUB_YEAR_OVERRIDES)
    local copy = {}
    if overrides then
        for k, v in pairs(overrides) do copy[k] = v end
    end
    copy[filepath] = year
    SUISettings:saveSetting(SETTING_PUB_YEAR_OVERRIDES, copy)
    SUISettings:flush()

    pcall(function()
        local DocSettings = require("docsettings")
        local ds = DocSettings:open(filepath)
        if ds then
            if year then
                ds:saveSetting("custom_pub_year", year)
            else
                ds:delSetting("custom_pub_year")
            end
            ds:flush()
        end
    end)

    MetadataSource.clearCache()
    local ok_uim, UIManager = pcall(require, "ui/uimanager")
    local ok_evt, Event = pcall(require, "ui/event")
    if ok_uim and ok_evt and UIManager and Event then
        UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
    end
end

return MetadataSource
