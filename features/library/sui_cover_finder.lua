-- sui_cover_finder.lua — Simple UI
-- On-disk discovery of "what cover should represent this folder": either an
-- explicit `.cover.*` file, or the covers of the books the cell shows (the
-- search recurses into subfolders up to a caller-given depth).
--
-- This is deliberately separate from sui_metadata_source: it answers "what
-- image files/cached cover blitbuffers exist under this real directory",
-- not "which books match this filter trail". A plain folder without any
-- bookinfo DB entries yet (freshly copied, never opened) still works here.
--
-- Folder listings are summarised once per directory and cached (validated by
-- the directory mtime), and folders whose covers are not extracted yet are
-- remembered until the book-info database or the directory changes, so
-- repainting a page never re-lists the folders it shows.
--
-- Public API
-- ----------
--   CoverFinder.findDotCover(dir_path) -> filepath | nil
--   CoverFinder.forgetDotCover(dir_path)  -- drops the cached lookup after a change
--   CoverFinder.dotCoverCacheable(dir_path) -> bool  -- false once changed this session
--   CoverFinder.DOT_COVER_EXTS             -- extensions a `.cover.*` file may have
--   CoverFinder.getDirSummary(menu, dir_path, full) -> { books = {path, ...}, dirs = {path, ...},
--       more_books, more_dirs } -- cached listings hold a prefix unless `full`; the flags mark a cut
--   CoverFinder.entriesWithNoFilter(menu, dir_path) -> entries | nil
--   CoverFinder.listCandidates(paths, lead) / .dirCandidates(menu, dir_path, max_depth, lead, visited)
--       -- iterators over the books a cover may be taken from, in cover order;
--       `visited` (optional array) receives every directory entered
--   CoverFinder.countBooks(menu, dir_path, max_depth, limit) -> n
--   CoverFinder.plan(nextCandidate, slots, BookInfoManager, cover_specs, known)
--       -> { covers = {{path,data,w,h} | {path,known=true}...}, requests = {path...}, complete, seen }
--       `known(path)` (optional) marks books whose cover the caller already holds;
--       they count as ready without reading the book-info store.
--   CoverFinder.planDir(menu, dir_path, slots, max_depth, BookInfoManager, lead, known) -> plan
--   CoverFinder.listingSignature(fc) / CoverFinder.statusFilterSignature(fc)
--       -- strings identifying the chooser state a listing depends on
--   CoverFinder.clearListings()  -- drops cached folder listings and the misses derived from them
--   CoverFinder.newListing()     -- the chooser listed a folder: misses are checked against disk again
--   CoverFinder.clearCache()     -- call from M.invalidateCache()

local lfs          = require("libs/libkoreader-lfs")
local FileChooser  = require("ui/widget/filechooser")
local BimStamp     = require("features/library/sui_bim_stamp")
local Finished     = require("features/library/sui_finished_books")
local HideScripts  = require("features/library/sui_hide_scripts_patches")

local CoverFinder = {}

-- ---------------------------------------------------------------------------
-- Caches
-- ---------------------------------------------------------------------------

-- Two-generation LRU: generation A is the active table; B is the previous
-- one. On overflow B = A, A = {}, counter reset. Effective capacity ~2×max.
-- Stores any value, `false` included.
local function newLru(max)
    local active, previous, count = {}, {}, 0
    local lru = {}
    function lru.get(key)
        local value = active[key]
        if value == nil then value = previous[key] end
        return value
    end
    function lru.set(key, value)
        if count >= max then previous, active, count = active, {}, 0 end
        active[key] = value
        count = count + 1
    end
    function lru.clear() active, previous, count = {}, {}, 0 end
    return lru
end

local _DIR_CACHE_MAX = 300
-- Books and subfolders a cached listing keeps; a cover rarely needs more.
local _LISTING_PREFIX = 16
local _dot_covers    = newLru(_DIR_CACHE_MAX) -- [dir] = { mtime=, file= }
local _custom_covers = newLru(_DIR_CACHE_MAX) -- [vpath] = file or false
local _summaries     = newLru(64)             -- [dir] = { key=, books=, dirs= }
local _misses        = newLru(_DIR_CACHE_MAX) -- [dir .. "\0" .. depth] = { stamp, dirs, mtimes, seen, listing }

function CoverFinder.clearListings()
    _summaries.clear()
    _misses.clear()
end

function CoverFinder.clearCache()
    _dot_covers.clear()
    _custom_covers.clear()
    _summaries.clear()
    _misses.clear()
end

-- ---------------------------------------------------------------------------
-- Chooser state signatures
-- ---------------------------------------------------------------------------

-- Key fragment for anything whose content depends on whether finished books
-- or shell scripts are left out of listings.
local function hiddenFilesKey()
    return tostring(Finished.isHidden()) .. "\1" .. tostring(HideScripts.isEnabled())
end

-- Settings that decide the order and content of a folder listing.
function CoverFinder.listingSignature(fc)
    return table.concat({
        G_reader_settings:readSetting("collate") or "strcoll",
        tostring(G_reader_settings:isTrue("collate_mixed")),
        tostring(G_reader_settings:isTrue("reverse_collate")),
        tostring(fc.show_hidden or false),
    }, "\0")
end

-- The book-status filter currently applied by the chooser: the selected
-- statuses plus whether finished books are hidden.
function CoverFinder.statusFilterSignature(fc)
    local raw = fc.show_filter and fc.show_filter.status
    local selection
    if type(raw) == "table" then
        local parts = {}
        for status, enabled in pairs(raw) do
            if enabled then parts[#parts + 1] = tostring(status) end
        end
        table.sort(parts)
        selection = table.concat(parts, "\1")
    else
        selection = tostring(raw or "")
    end
    return selection .. "\0" .. hiddenFilesKey()
end

-- ---------------------------------------------------------------------------
-- Dot cover
-- ---------------------------------------------------------------------------

local _DOT_COVER_EXTS = { ".jpg", ".jpeg", ".png", ".webp", ".gif" }
CoverFinder.DOT_COVER_EXTS = _DOT_COVER_EXTS
local _COVER_EXTS = {
    ".jpg", ".jpeg", ".png", ".webp", ".gif", ".JPG", ".JPEG", ".PNG",
    ".cover", ".COVER", ".cover.jpg", ".cover.jpeg", ".cover.png", ".cover.webp",
}

-- Returns the path to a .cover or .cover.* file in dir_path, or nil.
function CoverFinder.findDotCover(dir_path)
    local mtime  = lfs.attributes(dir_path, "modification")
    local cached = _dot_covers.get(dir_path)
    if cached and cached.mtime == mtime then return cached.file or nil end

    local base, found = dir_path .. "/.cover", false
    if lfs.attributes(base, "mode") == "file" then
        found = base
    else
        for i = 1, #_COVER_EXTS do
            local fname = base .. _COVER_EXTS[i]
            if lfs.attributes(fname, "mode") == "file" then
                found = fname
                break
            end
        end
    end
    _dot_covers.set(dir_path, { mtime = mtime, file = found })
    return found or nil
end

-- Returns the path to a custom cover image file for a virtual folder (e.g.
-- nationality, author), or nil.
function CoverFinder.findCustomCover(dir_path, entry)
    if not dir_path then return nil end
    local cached = _custom_covers.get(dir_path)
    if cached then return cached end

    local base_dir = entry and entry.virtual_base_dir
    local dimension = entry and entry.virtual_dimension
    local value = entry and entry.virtual_value

    if not (dimension and value and base_dir) then
        local ok_vp, VirtualPath = pcall(require, "features/library/sui_virtual_path")
        if ok_vp and VirtualPath and VirtualPath.isVirtual(dir_path) then
            local b, state = VirtualPath.parse(dir_path)
            base_dir = base_dir or b
            local trail = state and state.trail or {}
            local last = trail[#trail]
            if last and last.value ~= false then
                dimension = dimension or last.dimension
                value = value or tostring(last.value)
            end
        end
    end

    local base_dirs = {}
    local function addBase(dir)
        if dir and type(dir) == "string" and dir ~= "" then
            local clean = dir:gsub("/+$", "")
            for _, b in ipairs(base_dirs) do
                if b == clean then return end
            end
            base_dirs[#base_dirs + 1] = clean
        end
    end

    addBase(base_dir)
    if base_dir then
        local p = base_dir:match("^(.+)/[^/]+$")
        if p then addBase(p) end
    end
    if G_reader_settings then
        local h = G_reader_settings:readSetting("home_dir")
        addBase(h)
        if h then
            local hp = h:match("^(.+)/[^/]+$")
            if hp then addBase(hp) end
        end
    end
    local ok_dev, dev = pcall(require, "device")
    if ok_dev and dev then addBase(dev.home_dir) end
    addBase("/mnt/us/documents")
    addBase("/mnt/us")
    addBase("/mnt/onboard/documents")
    addBase("/mnt/onboard")

    if not value and dir_path then
        value = (entry and entry.text) or dir_path:match("([^/]+)/*$")
    end

    if #base_dirs == 0 or not value then
        return nil
    end

    local val_str = tostring(value)
    local variants = { val_str, val_str:lower() }
    local underscore_val = val_str:gsub(" ", "_")
    if underscore_val ~= val_str then
        variants[#variants + 1] = underscore_val
        variants[#variants + 1] = underscore_val:lower()
    end

    local candidates = {}
    for _, bdir in ipairs(base_dirs) do
        for _, v in ipairs(variants) do
            if dimension then
                candidates[#candidates + 1] = bdir .. "/covers/" .. dimension .. "/" .. v
                candidates[#candidates + 1] = bdir .. "/.covers/" .. dimension .. "/" .. v
            end
            candidates[#candidates + 1] = bdir .. "/covers/" .. v
            candidates[#candidates + 1] = bdir .. "/.covers/" .. v
            candidates[#candidates + 1] = bdir .. "/" .. v .. "/.cover"
            candidates[#candidates + 1] = bdir .. "/" .. v .. "/cover"
            if dimension then
                candidates[#candidates + 1] = bdir .. "/covers/" .. dimension .. "/" .. v .. "/.cover"
                candidates[#candidates + 1] = bdir .. "/covers/" .. dimension .. "/" .. v .. "/cover"
            end
        end
    end

    local found = nil
    for _, prefix in ipairs(candidates) do
        for _, ext in ipairs(_COVER_EXTS) do
            local candidate = prefix .. ext
            if lfs.attributes(candidate, "mode") == "file" then
                found = candidate
                break
            end
        end
        if found then break end
    end

    -- Directory scan fallback (fuzzy match in covers/<dimension>, .covers/<dimension>,
    -- covers/, and .covers/ — handles case, spaces/underscores, and .cover/.cover.*).
    if not found then
        local scan_dirs = {}
        for _, bdir in ipairs(base_dirs) do
            if dimension then
                scan_dirs[#scan_dirs + 1] = bdir .. "/covers/" .. dimension
                scan_dirs[#scan_dirs + 1] = bdir .. "/.covers/" .. dimension
            end
            scan_dirs[#scan_dirs + 1] = bdir .. "/covers"
            scan_dirs[#scan_dirs + 1] = bdir .. "/.covers"
        end
        for _, dpath in ipairs(scan_dirs) do
            if lfs.attributes(dpath, "mode") == "directory" then
                for fname in lfs.dir(dpath) do
                    if fname ~= "." and fname ~= ".." then
                        local f_lower = fname:lower()
                        local f_base  = f_lower:match("^(.+)%.[^%.]+$") or f_lower
                        local f_base2 = f_base:match("^(.+)%.[^%.]+$") or f_base
                        for _, v in ipairs(variants) do
                            local vl = v:lower()
                            if f_base == vl or f_base2 == vl
                                    or f_base:gsub("_", " ") == vl
                                    or f_base2:gsub("_", " ") == vl then
                                local full = dpath .. "/" .. fname
                                if lfs.attributes(full, "mode") == "file" then
                                    found = full
                                    break
                                end
                            end
                        end
                    end
                    if found then break end
                end
            end
            if found then break end
        end
    end

    if found then
        _custom_covers.set(dir_path, found)
    end
    return found
end

-- Folders whose `.cover.*` changed this session. KOReader's image cache is
-- keyed by file path, so a replaced image would keep showing the old one;
-- these folders read their image without that cache.
local _changed_dots = {}

-- Drops the cached `.cover.*` lookup of dir_path (a replacement within the
-- same second keeps the directory mtime).
function CoverFinder.forgetDotCover(dir_path)
    _dot_covers.set(dir_path, false)
    _changed_dots[dir_path] = true
end

-- Whether the `.cover.*` of dir_path may go through KOReader's image cache.
function CoverFinder.dotCoverCacheable(dir_path)
    return not _changed_dots[dir_path]
end

-- ---------------------------------------------------------------------------
-- Folder listing
-- ---------------------------------------------------------------------------

-- Runs FileChooser:genItemTableFromPath with the status filter suppressed,
-- so books hidden by "show only new/reading" can still supply cover art.
-- Deliberately mutates the FileChooser *class* attribute (not the instance)
-- for the duration of the call — genItemTableFromPath reads it off the
-- class, and this runs synchronously with nothing else able to observe the
-- momentary change (Lua has no concurrency here).
-- The entries carry no `mandatory` text: building it costs a size string and a
-- collections lookup per file, and covers never read it.
local _EMPTY_FILTER = {}
local function noMandatory() end
function CoverFinder.entriesWithNoFilter(menu, dir_path)
    local saved = FileChooser.show_filter
    FileChooser.show_filter = _EMPTY_FILTER
    local own_mandatory = rawget(menu, "getMenuItemMandatory")
    menu._dummy = true
    menu.getMenuItemMandatory = noMandatory
    local ok, entries = pcall(menu.genItemTableFromPath, menu, dir_path)
    menu.getMenuItemMandatory = own_mandatory
    menu._dummy = false
    FileChooser.show_filter = saved
    if not ok then error(entries, 0) end
    return entries
end

local function buildSummary(menu, dir_path, limit)
    local books, dirs, summary = {}, {}, {}
    limit = limit or math.huge
    for _, entry in ipairs(CoverFinder.entriesWithNoFilter(menu, dir_path)) do
        if entry.is_file or entry.file then
            if #books < limit then books[#books + 1] = entry.path else summary.more_books = true end
        elseif not entry.is_go_up then
            if #dirs < limit then dirs[#dirs + 1] = entry.path else summary.more_dirs = true end
        end
    end
    summary.books, summary.dirs = books, dirs
    return summary
end

-- Book and subfolder paths of dir_path, in chooser order, books never hidden
-- by the status filter (finished books left out by the library mode are not
-- listed). Cached per directory and validated by its mtime; the cache keeps
-- the first _LISTING_PREFIX books and subfolders (more_books/more_dirs mark
-- the cut) until a caller asks for the `full` listing, which then replaces it.
-- Paths with no mtime (virtual folders), folders modified in the last second
-- (their mtime may not move on a further change) and access-time ordering,
-- which changes without touching the mtime, are listed whole and afresh
-- every call.
-- The returned tables are shared — callers must not mutate them.
function CoverFinder.getDirSummary(menu, dir_path, full)
    local mtime = lfs.attributes(dir_path, "modification")
    if not mtime or mtime >= os.time() - 1
            or G_reader_settings:readSetting("collate") == "access" then
        return buildSummary(menu, dir_path)
    end
    local key    = mtime .. "\0" .. CoverFinder.listingSignature(menu)
        .. "\0" .. hiddenFilesKey()
    local cached = _summaries.get(dir_path)
    if cached and cached.key == key
            and not (full and (cached.more_books or cached.more_dirs)) then
        return cached
    end

    local summary = buildSummary(menu, dir_path, not full and _LISTING_PREFIX or nil)
    summary.key = key
    _summaries.set(dir_path, summary)
    return summary
end

-- ---------------------------------------------------------------------------
-- Cover state
-- ---------------------------------------------------------------------------

-- State of the cover of the book at `path`: the cached cover as
-- { data, w, h }, or nil plus whether the book still has to be extracted
-- before its cover can be shown (no cached row yet, cover not fetched, or the
-- cached thumbnail no longer fits cover_specs). Books without cover art never
-- wait.
local function coverState(BookInfoManager, path, cover_specs)
    local bi = BookInfoManager:getBookInfo(path, true)
    if not (bi and bi.cover_fetched) then return nil, true end
    if not bi.has_cover or bi.ignore_cover then return nil, false end
    if cover_specs and BookInfoManager.isCachedCoverInvalid(bi, cover_specs) == true then
        return nil, true
    end
    if bi.cover_bb then
        return { data = bi.cover_bb, w = bi.cover_w, h = bi.cover_h }, false
    end
    return nil, false
end

-- ---------------------------------------------------------------------------
-- Candidates
-- ---------------------------------------------------------------------------

-- A candidate source is an iterator returning the next book path, in cover
-- order, or nil when exhausted. `lead` (optional) is tried before the rest.
local function withLead(lead, nextPath)
    if not lead then return nextPath end
    return function()
        local path = lead
        lead = nil
        return path or nextPath()
    end
end

-- Candidates taken from an explicit array of book paths.
function CoverFinder.listCandidates(paths, lead)
    local index = 0
    return withLead(lead, function()
        index = index + 1
        return paths[index]
    end)
end

-- Candidates of a real directory: its own books first, then, down to
-- `max_depth` levels, the books of its subfolders (depth-first). Listings are
-- read lazily, so a consumer that stops early never lists the rest; a cached
-- prefix is swapped for the full listing only once the iteration passes it.
-- Every directory entered is appended to `visited` when given.
function CoverFinder.dirCandidates(menu, dir_path, max_depth, lead, visited)
    local stack = {}
    local function enter(path, depth)
        if visited then visited[#visited + 1] = path end
        stack[#stack + 1] = {
            summary = CoverFinder.getDirSummary(menu, path),
            path = path, depth = depth, book = 0, dir = 0,
        }
    end
    enter(dir_path, 0)

    return withLead(lead, function()
        while #stack > 0 do
            local frame = stack[#stack]
            local summary = frame.summary
            if frame.book >= #summary.books and (summary.more_books
                    or (summary.more_dirs and frame.depth < max_depth and frame.dir >= #summary.dirs)) then
                summary = CoverFinder.getDirSummary(menu, frame.path, true)
                frame.summary = summary
            end
            if frame.book < #summary.books then
                frame.book = frame.book + 1
                return summary.books[frame.book]
            end
            if frame.depth < max_depth and frame.dir < #summary.dirs then
                frame.dir = frame.dir + 1
                enter(summary.dirs[frame.dir], frame.depth + 1)
            else
                stack[#stack] = nil
            end
        end
    end)
end

-- Number of books reachable through dirCandidates, counted up to `limit`.
function CoverFinder.countBooks(menu, dir_path, max_depth, limit)
    local count = 0
    for _ in CoverFinder.dirCandidates(menu, dir_path, max_depth) do
        count = count + 1
        if count >= limit then break end
    end
    return count
end

-- ---------------------------------------------------------------------------
-- Cover plan
-- ---------------------------------------------------------------------------

-- Candidates inspected past the cover window while it still waits for
-- extraction, so a book that turns out to have no cover art is already
-- covered by a pending request.
local _LOOKAHEAD = 2

-- Resolves the cover a cell shows. The window is the first `slots` candidates
-- that have, or may still get, cover art; each one is either ready or pending.
--   covers   ready covers { data, w, h }, in window order
--   requests books to extract: the pending window plus the lookahead
--   complete true when no window book is pending
--   seen     candidates inspected (0 = nothing to take a cover from)
function CoverFinder.plan(nextCandidate, slots, BookInfoManager, cover_specs, known)
    local plan = { covers = {}, requests = {}, complete = true, seen = 0 }
    local window, ahead = 0, 0
    for path in nextCandidate do
        plan.seen = plan.seen + 1
        local cover, waits
        if known and known(path) then
            cover, waits = { known = true }, false
        else
            cover, waits = coverState(BookInfoManager, path, cover_specs)
        end
        if cover then cover.path = path end
        if window < slots then
            if cover then
                plan.covers[#plan.covers + 1] = cover
                window = window + 1
            elseif waits then
                plan.requests[#plan.requests + 1] = path
                plan.complete = false
                window = window + 1
            end
        else
            if plan.complete then break end
            if waits then plan.requests[#plan.requests + 1] = path end
            ahead = ahead + 1
            if ahead >= _LOOKAHEAD then break end
        end
    end
    return plan
end

-- A plan that found no cover anywhere is remembered per (directory, depth) and
-- skipped until the book-info database, any directory it searched or the
-- finished-books mode changes, or the listings are cleared — covers can only
-- appear through one of those. The searched directories are checked once per
-- chooser listing, not on every repaint. Searches that enter a folder with no
-- mtime (virtual folders) are never remembered.
local _listing = 0

function CoverFinder.newListing()
    _listing = _listing + 1
end

local function missStamp()
    return (BimStamp.get() or "") .. "\0" .. hiddenFilesKey()
end

local function emptyKey(dir_path, max_depth)
    return dir_path .. "\0" .. max_depth
end

local function knownEmpty(dir_path, max_depth)
    local known = _misses.get(emptyKey(dir_path, max_depth))
    if not (known and known.stamp == missStamp()) then return nil end
    if known.listing ~= _listing then
        for i, path in ipairs(known.dirs) do
            if lfs.attributes(path, "modification") ~= known.mtimes[i] then return nil end
        end
        known.listing = _listing
    end
    return known
end

-- A folder modified in the last second may change again without its mtime
-- moving (one-second resolution), so such a search is not remembered.
local function recordEmpty(dir_path, max_depth, seen, visited)
    local mtimes, settled = {}, os.time() - 1
    for i, path in ipairs(visited) do
        mtimes[i] = lfs.attributes(path, "modification")
        if not mtimes[i] or mtimes[i] >= settled then return end
    end
    _misses.set(emptyKey(dir_path, max_depth),
        { stamp = missStamp(), dirs = visited, mtimes = mtimes, seen = seen, listing = _listing })
end

-- Plan for a real directory. `lead` (a book path) is tried first and, being
-- user-chosen, bypasses the remembered-empty shortcut.
function CoverFinder.planDir(menu, dir_path, slots, max_depth, BookInfoManager, lead, known)
    if not lead then
        local empty = knownEmpty(dir_path, max_depth)
        if empty then
            return { covers = {}, requests = {}, complete = true, seen = empty.seen }
        end
    end
    local visited = {}
    local plan = CoverFinder.plan(
        CoverFinder.dirCandidates(menu, dir_path, max_depth, lead, visited),
        slots, BookInfoManager, menu.cover_specs, known)
    if not lead and plan.complete and #plan.covers == 0 then
        recordEmpty(dir_path, max_depth, plan.seen, visited)
    end
    return plan
end

return CoverFinder
