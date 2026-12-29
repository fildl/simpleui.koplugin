-- sui_stats_hub_data.lua — Simple UI
-- Session-cached data layer for the isolated Stats Hub window.
-- Reuses SimpleUI's shared stats ledger, finished-books ledger and streak
-- calculators without modifying upstream insight windows.

local _           = require("infra/sui_i18n").translate
local Acquired    = require("screens/stats_hub/sui_stats_hub_acquired")
local Config      = require("infra/sui_config")
local DateNames   = require("infra/sui_datenames")
local Finished    = require("infra/stats/sui_stats_finished")
local Ledger      = require("infra/stats/sui_stats_ledger")
local SP          = require("infra/stats/sui_stats_provider")
local SUISettings = require("infra/sui_store")
local SUIStreak   = require("infra/stats/sui_stats_streak")
local Text        = require("infra/sui_text")

local Data = {}

local _ledger = nil
local _cache  = {}

local function _getLedger()
    if _ledger == nil then
        _ledger = Ledger.get() or false
    end
    return _ledger or nil
end

--- Clears the session cache and ledger snapshot (called on window open/close).
function Data.clearCache()
    _ledger = nil
    _cache  = {}
end

-- Converts a "YYYY-MM-DD" string into a DST-safe local noon timestamp.
local function _dayToNoon(day_str)
    if type(day_str) ~= "string" or #day_str < 10 then return nil end
    local y = tonumber(day_str:sub(1, 4))
    local m = tonumber(day_str:sub(6, 7))
    local d = tonumber(day_str:sub(9, 10))
    if not (y and m and d) then return nil end
    return os.time{ year = y, month = m, day = d, hour = 12 }
end

-- Converts Lua wday (1=Sun..7=Sat) to Monday-first weekday (1=Mon..7=Sun).
local function _monWeekday(wday)
    return (wday == 1) and 7 or (wday - 1)
end

-- Inclusive calendar days between two "YYYY-MM-DD" strings (>= 1 when valid).
local function _inclusiveDays(start_str, end_str)
    local t1 = _dayToNoon(start_str)
    local t2 = _dayToNoon(end_str)
    if not (t1 and t2) then return 0 end
    if t2 < t1 then return 1 end
    return math.floor((t2 - t1) / 86400 + 0.5) + 1
end

-- Resolves the inclusive calendar span (span_start, span_end) and optional year
-- prefix ("YYYY-") for `period` ("all" or integer year). Returns nil when empty.
local function _periodDateSpan(ledger, period)
    if not ledger or #ledger.list == 0 then return nil end
    local today_str    = os.date("%Y-%m-%d")
    local current_year = tonumber(os.date("%Y"))

    if period == "all" then
        local first_day = ledger.list[1].day
        local last_day  = ledger.list[#ledger.list].day
        if today_str > last_day then last_day = today_str end
        return first_day, last_day, nil
    end

    local y = tonumber(period) or current_year
    local prefix = string.format("%04d-", y)
    local first_in_year = nil
    for _, e in ipairs(ledger.list) do
        if e.day:sub(1, 5) == prefix then
            first_in_year = e.day
            break
        end
    end
    if not first_in_year then return nil, nil, prefix end

    -- If reading history already existed before this year, span starts Jan 1;
    -- for the very first tracked year, span starts on the first recorded day.
    local min_overall_year = ledger:yearRange()
    local span_start = (min_overall_year and y > min_overall_year)
        and string.format("%04d-01-01", y)
        or first_in_year
    local span_end = (y == current_year)
        and (today_str >= span_start and today_str or span_start)
        or string.format("%04d-12-31", y)
    return span_start, span_end, prefix
end

-- Iterates countable Finished books for `period` ("all" or integer year),
-- honouring `exclude_from_goals` and `manualInAllTime()`. Calls `fn(book, count)`.
local function _iterFinishedBooks(period, fn)
    local books
    local manual_all = true
    if period == "all" then
        books = Finished.getFinishedBooks()
        manual_all = SUISettings.FinishedBooks and SUISettings.FinishedBooks.manualInAllTime()
    else
        local y = tonumber(period) or tonumber(os.date("%Y"))
        books = Finished.getFinishedBooks(y)
    end
    if not books then return 0 end

    local total = 0
    for _, book in ipairs(books) do
        if not book.exclude_from_goals and (manual_all or not book.manual) then
            local c = book.count or 1
            total = total + c
            fn(book, c)
        end
    end
    return total
end

-- Sorts known `{ label, count, is_unknown = false }` entries descending by count
-- (ties alphabetical), caps at `max_known - 1` + "Other", and appends "Unknown" last.
local function _rankBuckets(known, unknown_count, max_known)
    table.sort(known, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.label < b.label
    end)

    local known_count = #known
    local items = {}
    if #known > max_known then
        for i = 1, max_known - 1 do
            items[#items + 1] = known[i]
        end
        local other_cnt = 0
        for i = max_known, #known do
            other_cnt = other_cnt + known[i].count
        end
        items[#items + 1] = { label = _("Other"), count = other_cnt, is_unknown = false }
    else
        items = known
    end

    if unknown_count > 0 then
        items[#items + 1] = { label = _("Unknown"), count = unknown_count, is_unknown = true }
    end

    return items, known_count
end

--- Returns available period options for the dropdown:
--- { { value = "all", text = "All Time" }, { value = 2026, text = "2026" }, ... }
--- plus the recommended initial period (most recent year, or "all" if empty).
function Data.getPeriodOptions()
    if _cache.period_options then
        return _cache.period_options, _cache.default_period
    end

    local current_year = tonumber(os.date("%Y"))
    local ledger = _getLedger()
    local l_min, l_max = nil, nil
    if ledger then
        l_min, l_max = ledger:yearRange()
    end
    local f_min, f_max = Finished.getFinishedYears()

    local min_year = l_min or f_min or current_year
    if f_min and f_min < min_year then min_year = f_min end

    local max_year = l_max or f_max or current_year
    if f_max and f_max > max_year then max_year = f_max end
    if current_year > max_year then max_year = current_year end

    local options = {
        { value = "all", text = _("All Time") },
    }
    for y = max_year, min_year, -1 do
        options[#options + 1] = { value = y, text = tostring(y) }
    end

    local default_period = (l_max and l_max >= min_year) and l_max or current_year
    _cache.period_options = options
    _cache.default_period = default_period
    return options, default_period
end

--- Returns { seconds = N, pages = N } for today.
function Data.getToday()
    if _cache.today then return _cache.today end
    local ledger = _getLedger()
    local totals = ledger and SP.periodTotals(ledger, os.date("*t")) or nil
    _cache.today = {
        seconds = totals and totals.today_secs or 0,
        pages   = totals and totals.today_pages or 0,
    }
    return _cache.today
end

-- Computes current streak (all-time up to today) and longest streak (within `period`).
local function _computeStreaks(ledger, period)
    local empty = { current = 0, best = 0, best_start = nil, best_end = nil }
    if not ledger then return empty end

    local raw_dates = ledger:activeDates() -- newest first: { { "YYYY-MM-DD", ts }, ... }
    local all_strs = {}
    for i, e in ipairs(raw_dates) do
        all_strs[i] = e[1]
    end

    local all_frozen = SUIStreak.getFrozenDatesInRange(nil, nil)
    local today      = os.date("%Y-%m-%d")
    local yesterday  = SUIStreak.prevDay(today)

    local current = SUIStreak.computeCurrentDayStreak(all_strs, {
        frozen_dates = all_frozen,
        today        = today,
        yesterday    = yesterday,
    })

    local scope_strs   = all_strs
    local scope_frozen = all_frozen
    if type(period) == "number" then
        local prefix = string.format("%04d-", period)
        scope_strs = {}
        for _, d in ipairs(all_strs) do
            if d:sub(1, 5) == prefix then
                scope_strs[#scope_strs + 1] = d
            end
        end
        scope_frozen = SUIStreak.getFrozenDatesInRange(
            string.format("%04d-01-01", period),
            string.format("%04d-12-31", period)
        )
    end

    local best, first_day, last_day = SUIStreak.computeLongestDayStreak(scope_strs, {
        frozen_dates = scope_frozen,
    })

    return {
        current    = current or 0,
        best       = best or 0,
        best_start = first_day,
        best_end   = last_day,
    }
end

--- Returns summary KPIs for `period` ("all" or integer year):
---   total_secs, total_pages, active_days, calendar_days,
---   daily_avg_secs, books_finished, streak { current, best, best_start, best_end }
function Data.getSummary(period)
    local key = "summary_" .. tostring(period)
    if _cache[key] then return _cache[key] end

    local ledger       = _getLedger()
    local current_year = tonumber(os.date("%Y"))

    local total_secs    = 0
    local total_pages   = 0
    local active_days   = 0
    local calendar_days = 0
    local books_finished = 0

    if ledger and #ledger.list > 0 then
        local span_start, span_end = _periodDateSpan(ledger, period)
        if span_start and span_end then
            calendar_days = _inclusiveDays(span_start, span_end)
        end

        if period == "all" then
            local min_overall_year, max_overall_year = ledger:yearRange()
            total_secs  = ledger:totalSeconds()
            active_days = #ledger.list
            for y = min_overall_year, max_overall_year do
                total_pages = total_pages + (ledger:pagesInYear(y) or 0)
            end
        else
            local y = tonumber(period) or current_year
            active_days, total_secs = ledger:yearTotals(y)
            total_pages = ledger:pagesInYear(y) or 0
        end
    end

    if period == "all" then
        local _in_year, total_books = Finished.countFinishedBooks(tostring(current_year))
        books_finished = total_books or 0
    else
        local in_year = Finished.countFinishedBooks(tostring(period))
        books_finished = in_year or 0
    end

    local daily_avg_secs = (calendar_days > 0) and math.floor(total_secs / calendar_days + 0.5) or 0

    local summary = {
        total_secs     = total_secs,
        total_pages    = total_pages,
        active_days    = active_days,
        calendar_days  = calendar_days,
        daily_avg_secs = daily_avg_secs,
        books_finished = books_finished,
        streak         = _computeStreaks(ledger, period),
    }

    _cache[key] = summary
    return summary
end

-- ---------------------------------------------------------------------------
-- Step 2: Cumulative Pages series (for area chart + optional previous-year comparison)
-- ---------------------------------------------------------------------------

local function _isLeapYear(y)
    return (y % 4 == 0 and y % 100 ~= 0) or (y % 400 == 0)
end

local function _daysInYear(y)
    return _isLeapYear(y) and 366 or 365
end

-- 1-based day-of-year for a "YYYY-MM-DD" string.
local function _dayOfYear(day_str)
    local ts = _dayToNoon(day_str)
    if not ts then return nil end
    return tonumber(os.date("%j", ts))
end

-- Downsamples a 1-based cumulative array `cum[1..upto]` mapped onto [1..total_slots]
-- into at most `max_pts` { t, v } points (t in [0, 1]), always preserving endpoints.
local function _sampleCumulative(cum, upto, total_slots, max_pts)
    local pts = {}
    if upto <= 0 then return pts end
    local denom = math.max(1, total_slots - 1)
    if upto <= max_pts then
        for d = 1, upto do
            pts[#pts + 1] = { t = (d - 1) / denom, v = cum[d] }
        end
        return pts
    end
    local step = (upto - 1) / (max_pts - 1)
    local last_d = 0
    for i = 0, max_pts - 1 do
        local d = (i == max_pts - 1) and upto or math.floor(1 + i * step + 0.5)
        if d > last_d then
            pts[#pts + 1] = { t = (d - 1) / denom, v = cum[d] }
            last_d = d
        end
    end
    return pts
end

-- Builds daily cumulative pages for a single year `y` up to `upto_day`.
local function _buildYearCumulative(ledger, y, upto_day)
    local total_days = _daysInYear(y)
    local upto = math.min(upto_day or total_days, total_days)
    local daily = {}
    for d = 1, upto do daily[d] = 0 end

    local prefix = string.format("%04d-", y)
    for _, e in ipairs(ledger.list) do
        if e.day:sub(1, 5) == prefix then
            local doy = _dayOfYear(e.day)
            if doy and doy >= 1 and doy <= upto then
                daily[doy] = daily[doy] + (e.pages or 0)
            end
        end
    end

    local cum = {}
    local running = 0
    for d = 1, upto do
        running = running + daily[d]
        cum[d] = running
    end
    return cum, upto, total_days, running
end

--- Returns data for the Cumulative Pages area chart for `period` ("all" or year):
---   primary_label   string ("2026" | "All Time")
---   primary_pts     { { t = 0..1, v = number }, ... }
---   primary_total   number
---   compare_label   string|nil ("2025")
---   compare_pts     { { t = 0..1, v = number }, ... } | nil
---   compare_total   number|nil
---   compare_same_day number|nil  -- previous year's cumulative value at the same day
---   x_ticks         { { t = 0..1, label = string }, ... }
---   calendar_days   number
function Data.getCumulativePages(period)
    local key = "cum_pages_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local ledger = _getLedger()
    if not ledger or #ledger.list == 0 then
        _cache[key] = false
        return nil
    end

    local summary      = Data.getSummary(period)
    local today_str    = os.date("%Y-%m-%d")
    local current_year = tonumber(os.date("%Y"))
    local months_short = DateNames.monthShort()
    local MAX_PTS      = 96

    local res
    if period == "all" then
        local first_day = ledger.list[1].day
        local last_day  = ledger.list[#ledger.list].day
        if today_str > last_day then last_day = today_str end

        local first_ts = _dayToNoon(first_day)
        local span     = _inclusiveDays(first_day, last_day)
        if not first_ts or span < 2 then
            _cache[key] = false
            return nil
        end

        local daily = {}
        for d = 1, span do daily[d] = 0 end
        for _, e in ipairs(ledger.list) do
            local idx = _inclusiveDays(first_day, e.day)
            if idx >= 1 and idx <= span then
                daily[idx] = daily[idx] + (e.pages or 0)
            end
        end

        local cum, running = {}, 0
        for d = 1, span do
            running = running + daily[d]
            cum[d] = running
        end

        if running <= 0 then
            _cache[key] = false
            return nil
        end

        -- 4 evenly spaced date labels along the All Time span.
        local x_ticks = {}
        local tick_count = 4
        local multi_year = (span > 900)
        for i = 0, tick_count - 1 do
            local t  = i / (tick_count - 1)
            local ts = first_ts + math.floor(t * (span - 1) + 0.5) * 86400
            local dt = os.date("*t", ts)
            local lbl = multi_year
                and tostring(dt.year)
                or string.format("%s '%02d", months_short[dt.month]:lower(), dt.year % 100)
            x_ticks[#x_ticks + 1] = { t = t, label = lbl }
        end

        res = {
            primary_label = _("All Time"),
            primary_pts   = _sampleCumulative(cum, span, span, MAX_PTS),
            primary_total = running,
            x_ticks       = x_ticks,
            calendar_days = summary.calendar_days,
        }
    else
        local y = tonumber(period) or current_year
        local upto_day = (y == current_year) and (_dayOfYear(today_str) or _daysInYear(y)) or _daysInYear(y)
        local cum, upto, total_days, total = _buildYearCumulative(ledger, y, upto_day)

        -- Also check previous year for dashed comparison line.
        local prev_y = y - 1
        local prev_cum, prev_upto, prev_total_days, prev_total = _buildYearCumulative(ledger, prev_y, _daysInYear(prev_y))
        local has_compare = prev_total > 0

        if total <= 0 and not has_compare then
            _cache[key] = false
            return nil
        end

        local x_ticks = {}
        local denom = math.max(1, total_days - 1)
        for _, m in ipairs({ 1, 3, 5, 7, 9, 11 }) do
            local doy = _dayOfYear(string.format("%04d-%02d-01", y, m))
            if doy then
                x_ticks[#x_ticks + 1] = { t = (doy - 1) / denom, label = months_short[m]:lower() }
            end
        end

        local compare_same_day = nil
        if has_compare then
            local cmp_idx = math.min(upto, prev_upto)
            compare_same_day = prev_cum[cmp_idx] or 0
        end

        res = {
            primary_label    = tostring(y),
            primary_pts      = _sampleCumulative(cum, upto, total_days, MAX_PTS),
            primary_total    = total,
            compare_label    = has_compare and tostring(prev_y) or nil,
            compare_pts      = has_compare and _sampleCumulative(prev_cum, prev_upto, prev_total_days, MAX_PTS) or nil,
            compare_total    = has_compare and prev_total or nil,
            compare_same_day = compare_same_day,
            x_ticks          = x_ticks,
            calendar_days    = summary.calendar_days,
        }
    end

    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 3: Books Completed (monthly for single year, yearly for All Time)
-- ---------------------------------------------------------------------------

--- Returns bar-chart data for Books Completed in `period` ("all" or year):
---   values          number[]
---   labels          string[]
---   highlight       number|nil  -- 1-based bar index to highlight (nil = all full ink)
---   total           number      -- total finished books counted in period
---   truncated_years boolean     -- true when All Time spans > 14 years (shows last 12)
function Data.getBooksCompleted(period)
    local key = "books_completed_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local now          = os.date("*t")
    local current_year = now.year
    local months_short = DateNames.monthShort()

    local values, labels = {}, {}
    local highlight = nil
    local total = 0
    local truncated_years = false

    if period == "all" then
        local by_year = {}
        local min_y, max_y = nil, nil

        total = _iterFinishedBooks("all", function(book, c)
            local y = book.year
            if y then
                by_year[y] = (by_year[y] or 0) + c
                if not min_y or y < min_y then min_y = y end
                if not max_y or y > max_y then max_y = y end
            end
        end)

        if total <= 0 or not min_y then
            _cache[key] = false
            return nil
        end

        if current_year > max_y then max_y = current_year end
        local span = max_y - min_y + 1
        local start_y = min_y
        if span > 14 then
            start_y = max_y - 11
            span = 12
            truncated_years = true
        end

        local short_lbl = span > 8
        for y = start_y, max_y do
            local idx = #values + 1
            values[idx] = by_year[y] or 0
            labels[idx] = short_lbl and string.format("'%02d", y % 100) or tostring(y)
            if y == current_year then highlight = idx end
        end
    else
        local y = tonumber(period) or current_year
        local counts = {}
        for m = 1, 12 do counts[m] = 0 end

        total = _iterFinishedBooks(y, function(book, c)
            local _, m = Finished.parseStamp(book.date_finished)
            if m and m >= 1 and m <= 12 then
                counts[m] = counts[m] + c
            end
        end)

        if total <= 0 then
            _cache[key] = false
            return nil
        end

        for m = 1, 12 do
            values[m] = counts[m]
            labels[m] = months_short[m]:lower()
        end
        if y == current_year then highlight = now.month end
    end

    local res = {
        values          = values,
        labels          = labels,
        highlight       = highlight,
        total           = total,
        truncated_years = truncated_years,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 4: Monthly Reading (total hours/month for a year, avg hours/month for All Time)
-- ---------------------------------------------------------------------------

--- Returns bar-chart data for Monthly Reading in `period` ("all" or year):
---   values          number[]  -- hours (float) per month 1..12
---   labels          string[]  -- "jan" .. "dec"
---   highlight       number|nil
---   is_average      boolean   -- true in All Time mode
---   total_secs      number    -- total reading seconds in period
---   avg_month_secs  number    -- average seconds per elapsed calendar month
function Data.getMonthlyReading(period)
    local key = "monthly_reading_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local ledger = _getLedger()
    if not ledger or #ledger.list == 0 then
        _cache[key] = false
        return nil
    end

    local now          = os.date("*t")
    local current_year = now.year
    local months_short = DateNames.monthShort()
    local min_y, max_y = ledger:yearRange()

    local values    = {}
    local labels    = {}
    local highlight = nil
    local is_avg    = (period == "all")
    local total_secs     = 0
    local avg_month_secs = 0

    for m = 1, 12 do
        labels[m] = months_short[m]:lower()
        values[m] = 0
    end

    if is_avg then
        -- Sum seconds per calendar month across all history.
        local month_secs = {}
        for m = 1, 12 do month_secs[m] = 0 end
        for _, e in ipairs(ledger.list) do
            local m = tonumber(e.day:sub(6, 7))
            if m and m >= 1 and m <= 12 then
                month_secs[m] = month_secs[m] + (e.secs or 0)
                total_secs    = total_secs + (e.secs or 0)
            end
        end
        if total_secs <= 0 then
            _cache[key] = false
            return nil
        end

        -- Count how many times each calendar month 1..12 occurred between the
        -- first recorded month and the latest month (max of last entry / today).
        local first_day = ledger.list[1].day
        local first_y   = tonumber(first_day:sub(1, 4))
        local first_m   = tonumber(first_day:sub(6, 7))

        local last_day = ledger.list[#ledger.list].day
        local last_y   = tonumber(last_day:sub(1, 4))
        local last_m   = tonumber(last_day:sub(6, 7))
        if current_year > last_y or (current_year == last_y and now.month > last_m) then
            last_y, last_m = current_year, now.month
        end

        local occurrences = {}
        for m = 1, 12 do occurrences[m] = 0 end
        local total_elapsed_months = 0
        local y, m = first_y, first_m
        while y < last_y or (y == last_y and m <= last_m) do
            occurrences[m] = occurrences[m] + 1
            total_elapsed_months = total_elapsed_months + 1
            m = m + 1
            if m > 12 then m = 1; y = y + 1 end
        end

        for mm = 1, 12 do
            if occurrences[mm] > 0 then
                values[mm] = (month_secs[mm] / occurrences[mm]) / 3600
            end
        end
        avg_month_secs = total_elapsed_months > 0
            and math.floor(total_secs / total_elapsed_months + 0.5)
            or 0
    else
        local y = tonumber(period) or current_year
        local totals = ledger:monthTotals(y)
        local first_active_m = nil
        for m = 1, 12 do
            local secs = totals and totals[m] and totals[m].secs or 0
            values[m]  = secs / 3600
            total_secs = total_secs + secs
            if secs > 0 and not first_active_m then
                first_active_m = m
            end
        end

        if total_secs <= 0 then
            _cache[key] = false
            return nil
        end

        local start_m = (min_y and y > min_y) and 1 or (first_active_m or 1)
        local end_m   = (y == current_year) and math.max(now.month, start_m) or 12
        local elapsed_months = math.max(1, end_m - start_m + 1)
        avg_month_secs = math.floor(total_secs / elapsed_months + 0.5)

        if y == current_year then highlight = now.month end
    end

    local res = {
        values         = values,
        labels         = labels,
        highlight      = highlight,
        is_average     = is_avg,
        total_secs     = total_secs,
        avg_month_secs = avg_month_secs,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 4b: Languages (Finished books matched against statistics.sqlite3)
-- ---------------------------------------------------------------------------

local _LANG_NAMES = {
    it = "Italian",  ita = "Italian",
    en = "English",  eng = "English",
    fr = "French",   fra = "French",   fre = "French",
    es = "Spanish",  spa = "Spanish",
    de = "German",   deu = "German",   ger = "German",
    ja = "Japanese", jpn = "Japanese",
    pt = "Portuguese", por = "Portuguese",
    ru = "Russian",  rus = "Russian",
    zh = "Chinese",  zho = "Chinese",  chi = "Chinese",
    la = "Latin",    lat = "Latin",
    nl = "Dutch",    nld = "Dutch",    dut = "Dutch",
    pl = "Polish",   pol = "Polish",
    sv = "Swedish",  swe = "Swedish",
    el = "Greek",    ell = "Greek",    gre = "Greek",
    ko = "Korean",   kor = "Korean",
    ar = "Arabic",   ara = "Arabic",
}

local function _normalizeLanguage(raw)
    if type(raw) ~= "string" then return nil end
    local trimmed = raw:match("^%s*(.-)%s*$")
    if trimmed == "" then return nil end
    local low = trimmed:lower()
    if low == "n/a" or low == "und" or low == "unknown" or low == "none" then
        return nil
    end
    local primary = low:match("^([a-z]+)") or low
    return _LANG_NAMES[primary] or _LANG_NAMES[low] or primary:upper()
end

-- Extracts the first clean non-empty tag from a newline-delimited keywords string.
local function _firstCleanTag(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    for line in (raw .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and not trimmed:match("^PLUGBOARD TEMPLATE ERROR") then
            return trimmed
        end
    end
    return nil
end

-- Reads language, keyword, page-count, and filepath lookup maps from
-- CoverBrowser's bookinfo_cache.sqlite3 in a single read-only pass per session.
local function _getBookInfoCacheMaps()
    if _cache.bookinfo_maps ~= nil then return _cache.bookinfo_maps end
    local maps = {
        lang_by_path  = {}, lang_by_title  = {},
        kw_by_path    = {}, kw_by_title    = {},
        pages_by_path = {}, pages_by_title = {},
        path_by_ta    = {}, path_by_title  = {},
    }

    pcall(function()
        local SQ3 = require("lua-ljsqlite3/init")
        local lfs = require("libs/libkoreader-lfs")
        local ds  = require("datastorage")
        local cache_path = ds:getSettingsDir() .. "/bookinfo_cache.sqlite3"
        if lfs.attributes(cache_path, "mode") ~= "file" then return end
        local bconn = SQ3.open(cache_path, "ro")
        if not bconn then return end
        pcall(function()
            bconn:exec("PRAGMA busy_timeout = 2000;")
            local stmt = bconn:prepare(
                "SELECT directory, filename, title, authors, language, keywords, pages FROM bookinfo"
            )
            if stmt then
                for row in stmt:rows() do
                    local dir   = type(row[1]) == "string" and row[1] or nil
                    local fname = type(row[2]) == "string" and row[2] or nil
                    local title = type(row[3]) == "string" and row[3]:lower() or nil
                    local auths = type(row[4]) == "string" and row[4] or nil
                    local fp    = (dir and fname) and ((dir:sub(-1) == "/") and (dir .. fname) or (dir .. "/" .. fname)) or nil

                    if fp and title and title ~= "" then
                        local exists = lfs.attributes(fp, "mode") == "file"
                        local first_a = auths and auths:match("^([^\r\n]+)")
                        local ta_key  = (first_a and first_a ~= "")
                            and (title .. "\0" .. first_a:lower())
                            or nil
                        if ta_key and (not maps.path_by_ta[ta_key] or exists) then
                            maps.path_by_ta[ta_key] = fp
                        end
                        if not maps.path_by_title[title] or exists then
                            maps.path_by_title[title] = fp
                        end
                    end

                    local lang = _normalizeLanguage(row[5])
                    if lang then
                        if fp and not maps.lang_by_path[fp] then maps.lang_by_path[fp] = lang end
                        if title and title ~= "" and not maps.lang_by_title[title] then maps.lang_by_title[title] = lang end
                    end

                    local kw = _firstCleanTag(row[6])
                    if kw then
                        if fp and not maps.kw_by_path[fp] then maps.kw_by_path[fp] = kw end
                        if title and title ~= "" and not maps.kw_by_title[title] then maps.kw_by_title[title] = kw end
                    end

                    local pgs = tonumber(row[7])
                    if pgs and pgs > 0 then
                        pgs = math.floor(pgs + 0.5)
                        if fp and not maps.pages_by_path[fp] then maps.pages_by_path[fp] = pgs end
                        if title and title ~= "" and not maps.pages_by_title[title] then maps.pages_by_title[title] = pgs end
                    end
                end
                stmt:close()
            end
        end)
        pcall(bconn.close, bconn)
    end)

    _cache.bookinfo_maps = maps
    return maps
end

-- Reads language and page-count lookup maps once per session from
-- statistics.sqlite3 (by md5 and lower(title)) merged with bookinfo_cache.
local function _getBookMetaMaps()
    if _cache.book_meta_maps ~= nil then return _cache.book_meta_maps end
    local bi = _getBookInfoCacheMaps()
    local lang_by_md5, lang_by_title   = {}, {}
    local pages_by_md5, pages_by_title = {}, {}

    local conn = Config.openStatsDB()
    if conn then
        pcall(function()
            local stmt = conn:prepare("SELECT md5, title, language, pages FROM book ORDER BY last_open DESC")
            if stmt then
                for row in stmt:rows() do
                    local md5   = type(row[1]) == "string" and row[1] or nil
                    local title = type(row[2]) == "string" and row[2]:lower() or nil

                    local lang = _normalizeLanguage(row[3])
                    if lang then
                        if md5 and md5 ~= "" and not lang_by_md5[md5] then
                            lang_by_md5[md5] = lang
                        end
                        if title and title ~= "" and not lang_by_title[title] then
                            lang_by_title[title] = lang
                        end
                    end

                    local pgs = tonumber(row[4])
                    if pgs and pgs > 0 then
                        pgs = math.floor(pgs + 0.5)
                        if md5 and md5 ~= "" and not pages_by_md5[md5] then
                            pages_by_md5[md5] = pgs
                        end
                        if title and title ~= "" and not pages_by_title[title] then
                            pages_by_title[title] = pgs
                        end
                    end
                end
                stmt:close()
            end
        end)
        pcall(conn.close, conn)
    end

    for title, lang in pairs(bi.lang_by_title) do
        if not lang_by_title[title] then lang_by_title[title] = lang end
    end
    for title, pgs in pairs(bi.pages_by_title) do
        if not pages_by_title[title] then pages_by_title[title] = pgs end
    end

    local maps = {
        lang_by_md5    = lang_by_md5,
        lang_by_path   = bi.lang_by_path,
        lang_by_title  = lang_by_title,
        pages_by_md5   = pages_by_md5,
        pages_by_path  = bi.pages_by_path,
        pages_by_title = pages_by_title,
    }
    _cache.book_meta_maps = maps
    return maps
end

--- Returns language breakdown for Finished books in `period` ("all" or year):
---   items            { { label = string, count = N, pct = 0..100, is_unknown = bool }, ... }
---   total_books      number
---   known_languages  number
function Data.getLanguages(period)
    local key = "languages_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local meta = _getBookMetaMaps()
    local by_md5, by_path, by_title = meta.lang_by_md5, meta.lang_by_path, meta.lang_by_title
    local counts = {}
    local unknown_count = 0

    local total_books = _iterFinishedBooks(period, function(book, c)
        local lang = nil
        if type(book.md5) == "string" and book.md5 ~= "" then
            local base_md5 = book.md5:gsub("#%d+$", "")
            lang = by_md5[base_md5]
        end
        if not lang and type(book.filepath) == "string" and book.filepath ~= "" then
            lang = by_path[book.filepath]
        end
        if not lang and type(book.title) == "string" and book.title ~= "" then
            lang = by_title[book.title:lower()]
        end

        if lang then
            counts[lang] = (counts[lang] or 0) + c
        else
            unknown_count = unknown_count + c
        end
    end)

    if total_books <= 0 then
        _cache[key] = false
        return nil
    end

    local known = {}
    for lang, cnt in pairs(counts) do
        known[#known + 1] = { label = lang, count = cnt, is_unknown = false }
    end
    local items, known_languages = _rankBuckets(known, unknown_count, 6)

    for _, item in ipairs(items) do
        item.pct = math.floor((item.count / total_books) * 100 + 0.5)
    end

    local res = {
        items           = items,
        total_books     = total_books,
        known_languages = known_languages,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 5: Yearly Reading Calendar (3x4 month dot grid, single year only)
-- ---------------------------------------------------------------------------

local function _classifyLevel(secs, max_secs)
    if not secs or secs <= 0 or not max_secs or max_secs <= 0 then return 0 end
    local r = secs / max_secs
    if r <= 0.25 then return 1 end
    if r <= 0.50 then return 2 end
    if r <= 0.75 then return 3 end
    return 4
end

--- Returns 12-month calendar data for integer `year`, or nil for "all" / no DB.
---   year       number
---   max_secs   number
---   has_best   boolean
---   months     array[1..12] of {
---                label, first_wd (1=Mon..7=Sun), days_in_month,
---                levels = { [1..days] = 0..4 }, best_day = number|nil
---              }
function Data.getYearlyCalendar(year)
    if type(year) ~= "number" then return nil end
    local key = "yearly_cal_" .. tostring(year)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local ledger = _getLedger()
    if not ledger then
        _cache[key] = false
        return nil
    end

    local from_day = string.format("%04d-01-01", year)
    local to_day   = string.format("%04d-12-31", year)
    local daily    = ledger:dailySeconds(from_day, to_day) or {}

    local max_secs = 0
    local best_month, best_day = nil, nil
    local dims = {}
    for m = 1, 12 do
        local dim = os.date("*t", os.time{ year = year, month = m + 1, day = 0, hour = 12 }).day
        dims[m] = dim
        for d = 1, dim do
            local day_key = string.format("%04d-%02d-%02d", year, m, d)
            local s = daily[day_key] or 0
            if s > max_secs then
                max_secs   = s
                best_month = m
                best_day   = d
            end
        end
    end

    local months_short = DateNames.monthShort()
    local months = {}
    for m = 1, 12 do
        local first_t  = os.date("*t", os.time{ year = year, month = m, day = 1, hour = 12 })
        local first_wd = _monWeekday(first_t.wday)
        local dim      = dims[m]
        local levels   = {}
        for d = 1, dim do
            local day_key = string.format("%04d-%02d-%02d", year, m, d)
            levels[d] = _classifyLevel(daily[day_key] or 0, max_secs)
        end
        months[m] = {
            label         = months_short[m]:lower(),
            first_wd      = first_wd,
            days_in_month = dim,
            levels        = levels,
            best_day      = (best_month == m) and best_day or nil,
        }
    end

    local cal = {
        year     = year,
        max_secs = max_secs,
        has_best = max_secs > 0,
        months   = months,
    }
    _cache[key] = cal
    return cal
end

-- ---------------------------------------------------------------------------
-- Step 6: Streak Lengths Histogram (6 duration buckets, respects streak mode)
-- ---------------------------------------------------------------------------

local _STREAK_BUCKETS = {
    { label = "1d",    max = 1 },
    { label = "2-3d",  max = 3 },
    { label = "4-7d",  max = 7 },
    { label = "8-14d", max = 14 },
    { label = "15-30d", max = 30 },
    { label = "30+d",  max = math.huge },
}

--- Returns streak-length histogram data for `period` ("all" or integer year):
---   values        number[]  -- streak counts per bucket (6 entries)
---   labels        string[]  -- "1d", "2-3d", "4-7d", "8-14d", "15-30d", "30+d"
---   streak_count  number
---   avg_days      number    -- average streak length in days
function Data.getStreakHistogram(period)
    local key = "streak_hist_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local ledger = _getLedger()
    if not ledger then
        _cache[key] = false
        return nil
    end

    local raw_dates = ledger:activeDates()
    local set, days = {}, {}
    local function addDay(d)
        if type(d) == "string" and not set[d] then
            set[d] = true
            days[#days + 1] = d
        end
    end

    if type(period) == "number" then
        local prefix = string.format("%04d-", period)
        for _, e in ipairs(raw_dates) do
            if e[1]:sub(1, 5) == prefix then addDay(e[1]) end
        end
        local frozen = SUIStreak.getFrozenDatesInRange(
            string.format("%04d-01-01", period),
            string.format("%04d-12-31", period)
        )
        for _, d in ipairs(frozen or {}) do addDay(d) end
    else
        for _, e in ipairs(raw_dates) do addDay(e[1]) end
        local frozen = SUIStreak.getFrozenDatesInRange(nil, nil)
        for _, d in ipairs(frozen or {}) do addDay(d) end
    end

    if #days == 0 then
        _cache[key] = false
        return nil
    end

    table.sort(days)

    local runs = {}
    local run, prev = 0, nil
    for _, d in ipairs(days) do
        if prev and SUIStreak.prevDay(d) == prev then
            run = run + 1
        else
            if run > 0 then runs[#runs + 1] = run end
            run = 1
        end
        prev = d
    end
    if run > 0 then runs[#runs + 1] = run end

    if #runs == 0 then
        _cache[key] = false
        return nil
    end

    local values, labels = {}, {}
    for i, b in ipairs(_STREAK_BUCKETS) do
        values[i] = 0
        labels[i] = b.label
    end

    local total_days = 0
    for _, len in ipairs(runs) do
        total_days = total_days + len
        for i, b in ipairs(_STREAK_BUCKETS) do
            if len <= b.max then
                values[i] = values[i] + 1
                break
            end
        end
    end

    local hist = {
        values       = values,
        labels       = labels,
        streak_count = #runs,
        avg_days     = total_days / #runs,
    }
    _cache[key] = hist
    return hist
end

-- ---------------------------------------------------------------------------
-- Step 7: This Week vs Last Week (Monday-first, 7 paired daily values in mins)
-- ---------------------------------------------------------------------------

--- Returns daily reading minutes for this week (Mon..Sun) vs last week (Mon..Sun):
---   current_mins   number[7]  -- minutes read Mon..Sun of current week
---   previous_mins  number[7]  -- minutes read Mon..Sun of previous week
---   labels         string[7]  -- "mon".."sun"
---   today_idx      number     -- 1=Mon..7=Sun
---   total_secs     number     -- total seconds read so far this week
---   delta_pct      number|nil -- % change vs same elapsed days last week (nil if prev == 0)
function Data.getThisVsLastWeek()
    if _cache.this_vs_last_week ~= nil then
        return _cache.this_vs_last_week or nil
    end

    local ledger = _getLedger()
    if not ledger then
        _cache.this_vs_last_week = false
        return nil
    end

    local now       = os.date("*t")
    local today_idx = _monWeekday(now.wday)
    local today_ts  = os.time{ year = now.year, month = now.month, day = now.day, hour = 12 }
    local this_mon  = today_ts - (today_idx - 1) * 86400
    local last_mon  = this_mon - 7 * 86400
    local this_sun  = this_mon + 6 * 86400

    local from_day  = os.date("%Y-%m-%d", last_mon)
    local to_day    = os.date("%Y-%m-%d", this_sun)
    local daily     = ledger:dailySeconds(from_day, to_day) or {}

    local wd_names = DateNames.weekdayShort() -- [1]=Sun, [2]=Mon..[7]=Sat
    local labels, cur_mins, prev_mins = {}, {}, {}
    local cur_elapsed_secs, prev_elapsed_secs = 0, 0
    local total_secs, any_data = 0, false

    for i = 1, 7 do
        labels[i] = wd_names[i % 7 + 1]:lower()
        local c_day = os.date("%Y-%m-%d", this_mon + (i - 1) * 86400)
        local p_day = os.date("%Y-%m-%d", last_mon + (i - 1) * 86400)
        local c_sec = daily[c_day] or 0
        local p_sec = daily[p_day] or 0
        cur_mins[i]  = c_sec / 60
        prev_mins[i] = p_sec / 60
        total_secs   = total_secs + c_sec
        if c_sec > 0 or p_sec > 0 then any_data = true end
        if i <= today_idx then
            cur_elapsed_secs  = cur_elapsed_secs + c_sec
            prev_elapsed_secs = prev_elapsed_secs + p_sec
        end
    end

    if not any_data then
        _cache.this_vs_last_week = false
        return nil
    end

    local delta_pct = nil
    if prev_elapsed_secs > 0 then
        delta_pct = math.floor(((cur_elapsed_secs - prev_elapsed_secs) / prev_elapsed_secs) * 100 + 0.5)
    end

    local week = {
        current_mins  = cur_mins,
        previous_mins = prev_mins,
        labels        = labels,
        today_idx     = today_idx,
        total_secs    = total_secs,
        delta_pct     = delta_pct,
    }
    _cache.this_vs_last_week = week
    return week
end

-- ---------------------------------------------------------------------------
-- Step 8: By Day of Week (average reading minutes Mon..Sun across all
-- calendar days in the selected period)
-- ---------------------------------------------------------------------------

-- Returns { [1..7] = count } of how many times each Monday-first weekday
-- (1=Mon..7=Sun) occurs inclusively between `start_str` and `end_str`.
local function _weekdayCountsInSpan(start_str, end_str)
    local counts = { 0, 0, 0, 0, 0, 0, 0 }
    local total = _inclusiveDays(start_str, end_str)
    local t1    = _dayToNoon(start_str)
    if total <= 0 or not t1 then return counts end

    local start_mon  = _monWeekday(os.date("*t", t1).wday)
    local full_weeks = math.floor(total / 7)
    local rem        = total % 7

    for i = 1, 7 do counts[i] = full_weeks end
    for r = 0, rem - 1 do
        local idx = ((start_mon - 1 + r) % 7) + 1
        counts[idx] = counts[idx] + 1
    end
    return counts
end

--- Returns average reading minutes per weekday (Mon..Sun) over all calendar
--- days in `period` ("all" or integer year):
---   values     number[7]  -- average minutes Mon..Sun
---   labels     string[7]  -- "mon".."sun"
---   highlight  number|nil -- 1-based index of the most active weekday
function Data.getByDayOfWeek(period)
    local key = "by_weekday_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local ledger = _getLedger()
    local span_start, span_end, prefix = _periodDateSpan(ledger, period)
    if not span_start or not span_end then
        _cache[key] = false
        return nil
    end

    local secs_by_wd = { 0, 0, 0, 0, 0, 0, 0 }
    local total_secs = 0
    for _, e in ipairs(ledger.list) do
        if (not prefix or e.day:sub(1, 5) == prefix) and (e.secs or 0) > 0 then
            local ts = _dayToNoon(e.day)
            if ts then
                local idx = _monWeekday(os.date("*t", ts).wday)
                secs_by_wd[idx] = secs_by_wd[idx] + e.secs
                total_secs      = total_secs + e.secs
            end
        end
    end

    if total_secs <= 0 then
        _cache[key] = false
        return nil
    end

    local wd_counts = _weekdayCountsInSpan(span_start, span_end)
    local wd_names  = DateNames.weekdayShort() -- [1]=Sun, [2]=Mon..[7]=Sat
    local values, labels = {}, {}
    local peak_idx, peak_val = nil, 0

    for i = 1, 7 do
        labels[i] = wd_names[i % 7 + 1]:lower()
        local avg_m = (wd_counts[i] > 0) and ((secs_by_wd[i] / wd_counts[i]) / 60) or 0
        values[i] = avg_m
        if avg_m > peak_val then
            peak_val = avg_m
            peak_idx = i
        end
    end

    local res = {
        values    = values,
        labels    = labels,
        highlight = peak_idx,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 9: Time of Day (0-23h average reading minutes per calendar day)
-- ---------------------------------------------------------------------------

--- Returns 24 hourly average reading minutes (0..23 local time) over all
--- calendar days in `period` ("all" or integer year):
---   values     number[24]  -- average minutes per calendar day for hour 0..23
---   labels     string[24]  -- "0", "", "", "3", "", "", "6", ... "21", "", ""
---   highlight  number|nil  -- 1-based index (1..24) of peak hour
function Data.getTimeOfDay(period)
    local key = "time_of_day_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local summary = Data.getSummary(period)
    local cal_days = summary and summary.calendar_days or 0
    if cal_days <= 0 then
        _cache[key] = false
        return nil
    end

    local secs_by_hr = {}
    for h = 1, 24 do secs_by_hr[h] = 0 end
    local total_secs = 0

    local conn = Config.openStatsDB()
    if conn then
        pcall(function()
            local sql
            if type(period) == "number" then
                local lo = os.time{ year = period,     month = 1, day = 1, hour = 0, min = 0, sec = 0 }
                local hi = os.time{ year = period + 1, month = 1, day = 1, hour = 0, min = 0, sec = 0 }
                sql = string.format(
                    "SELECT CAST(strftime('%%H', start_time, 'unixepoch', 'localtime') AS INTEGER) AS hr, " ..
                    "SUM(duration) AS secs FROM page_stat_data " ..
                    "WHERE duration > 0 AND start_time >= %d AND start_time < %d GROUP BY hr",
                    lo, hi
                )
            else
                sql = "SELECT CAST(strftime('%H', start_time, 'unixepoch', 'localtime') AS INTEGER) AS hr, " ..
                      "SUM(duration) AS secs FROM page_stat_data WHERE duration > 0 GROUP BY hr"
            end
            local stmt = conn:prepare(sql)
            if stmt then
                for row in stmt:rows() do
                    local hr   = tonumber(row[1])
                    local secs = tonumber(row[2]) or 0
                    if hr and hr >= 0 and hr <= 23 and secs > 0 then
                        secs_by_hr[hr + 1] = secs
                        total_secs = total_secs + secs
                    end
                end
                stmt:close()
            end
        end)
        pcall(conn.close, conn)
    end

    if total_secs <= 0 then
        _cache[key] = false
        return nil
    end

    local values, labels = {}, {}
    local peak_idx, peak_val = nil, 0
    for i = 1, 24 do
        local h     = i - 1
        local avg_m = (secs_by_hr[i] / cal_days) / 60
        values[i]   = avg_m
        labels[i]   = (h % 3 == 0) and tostring(h) or ""
        if avg_m > peak_val then
            peak_val = avg_m
            peak_idx = i
        end
    end

    local res = {
        values    = values,
        labels    = labels,
        highlight = peak_idx,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 10: Daily Reading Duration Distribution (active days, 6 buckets)
-- ---------------------------------------------------------------------------

local _DURATION_BUCKETS = {
    { label = "<15m",   max = 15 },
    { label = "15-30m", max = 30 },
    { label = "30-45m", max = 45 },
    { label = "45-60m", max = 60 },
    { label = "1-2h",   max = 120 },
    { label = "2h+",    max = math.huge },
}

--- Returns daily reading duration histogram for active reading days in `period`:
---   values       number[6]   -- active days per bucket
---   labels       string[6]   -- "<15m", "15-30m", "30-45m", "45-60m", "1-2h", "2h+"
---   highlight    number|nil  -- 1-based index of most frequent bucket
---   mean_secs    number      -- mean reading seconds per active day
---   median_secs  number      -- median reading seconds per active day
function Data.getDailyDuration(period)
    local key = "daily_dur_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local ledger = _getLedger()
    if not ledger or #ledger.list == 0 then
        _cache[key] = false
        return nil
    end

    local prefix = type(period) == "number" and string.format("%04d-", period) or nil
    local secs_list = {}
    local total_secs = 0

    local values, labels = {}, {}
    for i, b in ipairs(_DURATION_BUCKETS) do
        values[i] = 0
        labels[i] = b.label
    end

    for _, e in ipairs(ledger.list) do
        local s = e.secs or 0
        if s > 0 and (not prefix or e.day:sub(1, 5) == prefix) then
            secs_list[#secs_list + 1] = s
            total_secs = total_secs + s
            local mins = s / 60
            for i, b in ipairs(_DURATION_BUCKETS) do
                if mins < b.max then
                    values[i] = values[i] + 1
                    break
                end
            end
        end
    end

    local n = #secs_list
    if n == 0 then
        _cache[key] = false
        return nil
    end

    table.sort(secs_list)
    local median_secs
    if n % 2 == 1 then
        median_secs = secs_list[(n + 1) / 2]
    else
        median_secs = (secs_list[n / 2] + secs_list[n / 2 + 1]) / 2
    end
    local mean_secs = total_secs / n

    local peak_idx, peak_val = nil, 0
    for i = 1, #values do
        if values[i] > peak_val then
            peak_val = values[i]
            peak_idx = i
        end
    end

    local dist = {
        values      = values,
        labels      = labels,
        highlight   = peak_idx,
        mean_secs   = mean_secs,
        median_secs = median_secs,
    }
    _cache[key] = dist
    return dist
end

-- ---------------------------------------------------------------------------
-- Step 11: Author Nationalities (Finished books matched against book tags)
-- ---------------------------------------------------------------------------

--- Returns author nationality breakdown for Finished books in `period` ("all" or year):
---   items            { { label = string, count = N, is_unknown = bool }, ... }
---   total_books      number
---   known_countries  number
function Data.getNationalities(period)
    local key = "nationalities_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local bi = _getBookInfoCacheMaps()
    local by_path, by_title = bi.kw_by_path, bi.kw_by_title
    local ok_ms, MetadataSource = pcall(require, "features/library/sui_metadata_source")

    local counts  = {} -- lower_key -> { label = display, count = N, is_unknown = false }
    local unknown_count = 0

    local total_books = _iterFinishedBooks(period, function(book, c)
        local tag = nil
        if type(book.filepath) == "string" and book.filepath ~= "" then
            tag = by_path[book.filepath]
            if not tag and ok_ms and MetadataSource and MetadataSource.getBookKeywords then
                local ok_kw, raw_kw = pcall(MetadataSource.getBookKeywords, book.filepath, nil)
                if ok_kw and raw_kw then tag = _firstCleanTag(raw_kw) end
            end
        end
        if not tag and type(book.title) == "string" and book.title ~= "" then
            tag = by_title[book.title:lower()]
        end

        if tag then
            local k = tag:lower()
            local entry = counts[k]
            if entry then
                entry.count = entry.count + c
            else
                counts[k] = { label = tag, count = c, is_unknown = false }
            end
        else
            unknown_count = unknown_count + c
        end
    end)

    if total_books <= 0 then
        _cache[key] = false
        return nil
    end

    local known = {}
    for _, entry in pairs(counts) do
        known[#known + 1] = entry
    end
    local items, known_countries = _rankBuckets(known, unknown_count, 7)

    local nat = {
        items           = items,
        total_books     = total_books,
        known_countries = known_countries,
    }
    _cache[key] = nat
    return nat
end

-- ---------------------------------------------------------------------------
-- Step 12: Book Lengths Histogram (Finished books across 6 page-count buckets)
-- ---------------------------------------------------------------------------

local _LENGTH_BUCKETS = {
    { label = "<150",    max = 150 },
    { label = "150-250", max = 250 },
    { label = "250-350", max = 350 },
    { label = "350-500", max = 500 },
    { label = "500-700", max = 700 },
    { label = "700+",    max = math.huge },
}

--- Returns page-length distribution for Finished books in `period` ("all" or year):
---   values         number[6]  -- finished book counts per length bucket
---   labels         string[6]  -- "<150", "150-250", "250-350", "350-500", "500-700", "700+"
---   highlight      number|nil -- 1-based index of most frequent bucket
---   avg_pages      number     -- mean pages per finished book with known length
---   counted_books  number     -- finished books with known page count
function Data.getBookLengths(period)
    local key = "book_lengths_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    local meta = _getBookMetaMaps()
    local by_md5, by_path, by_title = meta.pages_by_md5, meta.pages_by_path, meta.pages_by_title

    local values, labels = {}, {}
    for i, b in ipairs(_LENGTH_BUCKETS) do
        values[i] = 0
        labels[i] = b.label
    end

    local total_pages   = 0
    local counted_books = 0

    _iterFinishedBooks(period, function(book, c)
        local pgs = tonumber(book.pages)
        if not (pgs and pgs > 0) and type(book.md5) == "string" and book.md5 ~= "" then
            local base_md5 = book.md5:gsub("#%d+$", "")
            pgs = by_md5[base_md5]
        end
        if not (pgs and pgs > 0) and type(book.filepath) == "string" and book.filepath ~= "" then
            pgs = by_path[book.filepath]
        end
        if not (pgs and pgs > 0) and type(book.title) == "string" and book.title ~= "" then
            pgs = by_title[book.title:lower()]
        end

        if pgs and pgs > 0 then
            counted_books = counted_books + c
            total_pages   = total_pages + pgs * c
            for i, b in ipairs(_LENGTH_BUCKETS) do
                if pgs < b.max then
                    values[i] = values[i] + c
                    break
                end
            end
        end
    end)

    if counted_books <= 0 then
        _cache[key] = false
        return nil
    end

    local peak_idx, peak_val = nil, 0
    for i = 1, #values do
        if values[i] > peak_val then
            peak_val = values[i]
            peak_idx = i
        end
    end

    local res = {
        values        = values,
        labels        = labels,
        highlight     = peak_idx,
        avg_pages     = math.floor(total_pages / counted_books + 0.5),
        counted_books = counted_books,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 13: Bought vs Read (Calibre Date `timestamp` vs Finished Books)
-- ---------------------------------------------------------------------------

local MAX_PAIRED_YEARS = 8

--- Returns Bought vs Read comparison data for `period` ("all" or integer year):
---   Yearly mode:
---     mode = "year", values = { bought, read }, labels = { "bought", "read" },
---     highlight = 2, bought_total, read_total, has_acquired
---   All Time mode (paired bars per year, capped to last 8 years):
---     mode = "all", read_values, bought_values, labels, read_total,
---     bought_total, truncated_years, has_acquired
function Data.getBoughtVsRead(period)
    local key = "bought_vs_read_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    -- Ensure the wireless capture hook is attached if calibre.koplugin loaded lazily.
    pcall(Acquired.install)
    local acq = Acquired.getCountsByYear()
    local current_year = tonumber(os.date("%Y"))

    if period == "all" then
        local read_by_year = {}
        local read_total = _iterFinishedBooks("all", function(book, c)
            local y = book.year
            if y then
                read_by_year[y] = (read_by_year[y] or 0) + c
            end
        end)

        local bought_by_year = acq.by_year or {}
        local bought_total   = acq.total or 0
        if read_total <= 0 and bought_total <= 0 then
            _cache[key] = false
            return nil
        end

        local min_y, max_y = nil, nil
        for y in pairs(read_by_year) do
            if not min_y or y < min_y then min_y = y end
            if not max_y or y > max_y then max_y = y end
        end
        for y in pairs(bought_by_year) do
            if not min_y or y < min_y then min_y = y end
            if not max_y or y > max_y then max_y = y end
        end
        if not min_y then
            _cache[key] = false
            return nil
        end
        if current_year and current_year > max_y then max_y = current_year end

        local span = max_y - min_y + 1
        local start_y = min_y
        local truncated_years = false
        if span > MAX_PAIRED_YEARS then
            start_y = max_y - (MAX_PAIRED_YEARS - 1)
            span = MAX_PAIRED_YEARS
            truncated_years = true
        end

        local short_lbl = span > 6
        local read_vals, bought_vals, labels = {}, {}, {}
        for y = start_y, max_y do
            local idx = #labels + 1
            read_vals[idx]   = read_by_year[y] or 0
            bought_vals[idx] = bought_by_year[y] or 0
            labels[idx]      = short_lbl and string.format("'%02d", y % 100) or tostring(y)
        end

        local res = {
            mode            = "all",
            read_values     = read_vals,
            bought_values   = bought_vals,
            labels          = labels,
            read_total      = read_total,
            bought_total    = bought_total,
            truncated_years = truncated_years,
            has_acquired    = bought_total > 0,
        }
        _cache[key] = res
        return res
    end

    local y = tonumber(period) or current_year
    local read_total   = _iterFinishedBooks(y, function() end)
    local bought_total = (acq.by_year and acq.by_year[y]) or 0
    if read_total <= 0 and bought_total <= 0 then
        _cache[key] = false
        return nil
    end

    local res = {
        mode         = "year",
        values       = { bought_total, read_total },
        labels       = { _("bought"), _("read") },
        highlight    = 2,
        bought_total = bought_total,
        read_total   = read_total,
        has_acquired = (acq.total or 0) > 0,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- Step 14: Fiction vs Non-Fiction (Finished books matched against `#fiction`)
-- ---------------------------------------------------------------------------

--- Returns Fiction vs Non-Fiction share-bar data for Finished books in `period`:
---   items        { { label, count, pct, is_unknown }, ... }
---   total_books  number
function Data.getFictionSplit(period)
    local key = "fiction_split_" .. tostring(period)
    if _cache[key] ~= nil then return _cache[key] or nil end

    pcall(Acquired.install)
    local maps = Acquired.getAllFiction()
    local by_path, by_fname, by_title = maps.by_path, maps.by_fname, maps.by_title

    local fiction_cnt    = 0
    local nonfiction_cnt = 0
    local unknown_cnt    = 0

    local total_books = _iterFinishedBooks(period, function(book, c)
        local fic = nil
        if type(book.filepath) == "string" and book.filepath ~= "" then
            local np = book.filepath:gsub("\\", "/"):gsub("^/+", ""):lower()
            fic = by_path[np]
            if not fic then
                local fn = np:match("([^/]+)$")
                if fn then fic = by_fname[fn] end
            end
        end
        if not fic and type(book.title) == "string" and book.title ~= "" then
            local nt = book.title:match("^%s*(.-)%s*$"):lower()
            if nt ~= "" then fic = by_title[nt] end
        end

        if fic == "fiction" then
            fiction_cnt = fiction_cnt + c
        elseif fic == "nonfiction" then
            nonfiction_cnt = nonfiction_cnt + c
        else
            unknown_cnt = unknown_cnt + c
        end
    end)

    if total_books <= 0 then
        _cache[key] = false
        return nil
    end

    local known = {}
    if fiction_cnt > 0 then
        known[#known + 1] = { label = _("Fiction"), count = fiction_cnt, is_unknown = false }
    end
    if nonfiction_cnt > 0 then
        known[#known + 1] = { label = _("Non-Fiction"), count = nonfiction_cnt, is_unknown = false }
    end

    local items = _rankBuckets(known, unknown_cnt, 2)
    for _, item in ipairs(items) do
        item.pct = math.floor((item.count / total_books) * 100 + 0.5)
    end

    local res = {
        items       = items,
        total_books = total_books,
    }
    _cache[key] = res
    return res
end

-- ---------------------------------------------------------------------------
-- A Year Ago (Overview dedicated card)
-- ---------------------------------------------------------------------------

local YEAR_AGO_MIN_SECS = 60

local function _fmtFullDateRange(from_ts, end_ts)
    local a = os.date("*t", from_ts)
    local b = os.date("*t", end_ts)
    local months = DateNames.monthShort()
    local ma, mb = months[a.month], months[b.month]
    if a.year ~= b.year then
        return string.format("%s %d, %d – %s %d, %d", ma, a.day, a.year, mb, b.day, b.year)
    end
    return string.format("%s %d – %s %d, %d", ma, a.day, mb, b.day, b.year)
end

--- Returns all books read (>= 60s) during the 7-day window around today's date
--- one year ago, ordered by reading duration descending:
---   { from_ts, to_ts, date_range, books = { { title, authors, secs, days, pages, filepath }, ... } }
--- Returns nil when nothing was read in that window.
function Data.getYearAgoBooks(now_ts)
    local use_cache = (now_ts == nil)
    if use_cache and _cache.year_ago ~= nil then
        return _cache.year_ago or nil
    end

    local ok_ya, YearAgo = pcall(require, "infra/stats/sui_stats_year_ago")
    if not (ok_ya and YearAgo and YearAgo.window) then return nil end

    local from_ts, to_ts = YearAgo.window(now_ts or os.time())
    local conn = Config.openStatsDB()
    if not conn then return nil end

    local bi = _getBookInfoCacheMaps()
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    local function fileExists(p)
        return type(p) == "string" and p ~= "" and ok_lfs and lfs
            and lfs.attributes(p, "mode") == "file"
    end

    -- Fallback filepath map from FinishedBooks (covers archived/moved entries).
    local fin_by_md5, fin_by_title = {}, {}
    pcall(function()
        local FB = require("infra/stats/sui_stats_finished")
        if FB and FB.getBooks then
            for _, fb in ipairs(FB.getBooks() or {}) do
                local fp = fb.filepath or fb.path
                if fileExists(fp) then
                    if type(fb.md5) == "string" and fb.md5 ~= "" and not fin_by_md5[fb.md5] then
                        fin_by_md5[fb.md5] = fp
                    end
                    if type(fb.title) == "string" and fb.title ~= "" then
                        local tl = fb.title:lower()
                        if not fin_by_title[tl] then fin_by_title[tl] = fp end
                    end
                end
            end
        end
    end)

    local books = {}
    pcall(function()
        local sql = string.format([[
            SELECT b.md5, b.title, b.authors,
                   SUM(p.duration) AS secs,
                   COUNT(DISTINCT date(p.start_time, 'unixepoch', 'localtime')) AS days,
                   COUNT(DISTINCT date(p.start_time, 'unixepoch', 'localtime') || ':' || p.page) AS pages
            FROM page_stat_data p
            JOIN book b ON b.id = p.id_book
            WHERE p.start_time >= %d AND p.start_time < %d AND p.duration > 0
            GROUP BY p.id_book
            HAVING SUM(p.duration) >= %d
            ORDER BY secs DESC
        ]], from_ts, to_ts, YEAR_AGO_MIN_SECS)
        local stmt = conn:prepare(sql)
        if stmt then
            for row in stmt:rows() do
                local md5   = type(row[1]) == "string" and row[1] or nil
                local title = type(row[2]) == "string" and row[2] or ""
                local auths = type(row[3]) == "string" and row[3] or ""
                if auths == "N/A" then auths = "" end
                local secs  = tonumber(row[4]) or 0
                local days  = tonumber(row[5]) or 0
                local pages = tonumber(row[6]) or 0

                if title ~= "" and secs >= YEAR_AGO_MIN_SECS then
                    local tl      = title:lower()
                    local first_a = auths:match("^([^\r\n]+)")
                    local ta_key  = (first_a and first_a ~= "") and (tl .. "\0" .. first_a:lower()) or nil
                    local fp      = (ta_key and bi.path_by_ta[ta_key])
                        or bi.path_by_title[tl]
                        or (md5 and fin_by_md5[md5])
                        or fin_by_title[tl]
                    if fp and not fileExists(fp) then fp = nil end

                    books[#books + 1] = {
                        title    = title,
                        authors  = auths:gsub("\n", ", "),
                        secs     = math.floor(secs + 0.5),
                        days     = math.floor(days + 0.5),
                        pages    = math.floor(pages + 0.5),
                        filepath = fp,
                    }
                end
            end
            stmt:close()
        end
    end)

    if #books == 0 then
        if use_cache then _cache.year_ago = false end
        return nil
    end

    -- `to_ts` is exclusive (00:00 of the day after the window); subtract 12h so
    -- the inclusive end date is immune to DST transitions.
    local end_ts = to_ts - 43200
    local res = {
        from_ts    = from_ts,
        to_ts      = end_ts,
        date_range = _fmtFullDateRange(from_ts, end_ts),
        books      = books,
    }
    if use_cache then _cache.year_ago = res end
    return res
end

-- ---------------------------------------------------------------------------
-- Library Overview (current device backlog & reading-status breakdown)
-- ---------------------------------------------------------------------------

local _LIB_IMAGE_EXTS = {
    jpg = true, jpeg = true, png = true, webp = true,
    bmp = true, gif  = true, tif = true, tiff = true,
}

local function _isLibraryAssetOrNote(filepath)
    if type(filepath) ~= "string" or filepath == "" then return true end
    local norm = filepath:gsub("\\", "/"):lower()
    if norm:find("/%.covers/") or norm:find("/covers/") or norm:find("/notes/") then
        return true
    end
    local fname = norm:match("([^/]+)$") or norm
    if fname:sub(1, 1) == "." then return true end
    if fname:match("%.cover$") or fname:match("%.cover%.[^.]+$") then
        return true
    end
    local ext = fname:match("%.([^.]+)$")
    if ext and _LIB_IMAGE_EXTS[ext] then return true end
    return false
end

--- Returns a snapshot of the current library on the device:
---   { total, finished, reading, unread, on_hold, to_read, read_share,
---     authors, series, items = { { label, count, pct, is_unknown }, ... } }
--- Returns nil when no books are found.
function Data.getLibraryOverview()
    if _cache.library_overview ~= nil then
        return _cache.library_overview or nil
    end

    local ok_ls, LibraryScan = pcall(require, "engines/sui_library_scan")
    local home = ok_ls and LibraryScan and LibraryScan.resolveHomeDir and LibraryScan.resolveHomeDir()
    if not (home and type(LibraryScan.getFileList) == "function") then
        _cache.library_overview = false
        return nil
    end

    local ok_fl, files = pcall(LibraryScan.getFileList, home)
    if not (ok_fl and type(files) == "table" and #files > 0) then
        _cache.library_overview = false
        return nil
    end

    local ok_ds, DocSettings = pcall(require, "docsettings")
    local has_ds = ok_ds and DocSettings
        and type(DocSettings.findSidecarFile) == "function"
        and type(DocSettings.openSettingsFile) == "function"
    local ok_bl, BookList = pcall(require, "ui/widget/booklist")

    local finished, reading, unread, on_hold = 0, 0, 0, 0

    for _, fp in ipairs(files) do
        if not _isLibraryAssetOrNote(fp) then
            local status, percent
            if has_ds then
                local ok_f, scf = pcall(DocSettings.findSidecarFile, DocSettings, fp)
                if ok_f and scf then
                    local ok_o, ds = pcall(DocSettings.openSettingsFile, scf)
                    if ok_o and ds then
                        local summary = ds:readSetting("summary")
                        status  = type(summary) == "table" and summary.status or nil
                        percent = ds:readSetting("percent_finished")
                    end
                elseif ok_f and not scf then
                    status, percent = nil, 0
                end
            elseif ok_bl and BookList and type(BookList.getBookStatus) == "function" then
                local ok_st, st = pcall(BookList.getBookStatus, fp)
                if ok_st then status = st end
            end

            if status == "complete" then
                finished = finished + 1
            elseif status == "abandoned" then
                on_hold = on_hold + 1
            elseif status == "reading" or (tonumber(percent) or 0) > 0 then
                reading = reading + 1
            else
                unread = unread + 1
            end
        end
    end

    local total = finished + reading + unread + on_hold
    if total == 0 then
        _cache.library_overview = false
        return nil
    end

    local authors_cnt, series_cnt = 0, 0
    local read_share = string.format("%d%%", math.floor((finished / total) * 100 + 0.5))
    local ok_lc, LibraryCounts = pcall(require, "features/library/sui_library_counts")
    if ok_lc and LibraryCounts then
        if type(LibraryCounts.readShare) == "function" then
            local ok_rs, rs = pcall(LibraryCounts.readShare, finished, total)
            if ok_rs and rs then read_share = rs end
        end
        if type(LibraryCounts.get) == "function" then
            local ok_g, lc = pcall(LibraryCounts.get)
            if ok_g and type(lc) == "table" then
                authors_cnt = tonumber(lc.authors) or 0
                series_cnt  = tonumber(lc.series) or 0
            end
        end
    end

    local raw_buckets = {
        { label = _("Finished"), count = finished, is_unknown = false },
        { label = _("Reading"),  count = reading,  is_unknown = false },
        { label = _("Unread"),   count = unread,   is_unknown = false },
        { label = _("On Hold"),  count = on_hold,  is_unknown = true  },
    }
    local items = {}
    for _, b in ipairs(raw_buckets) do
        if b.count > 0 then
            items[#items + 1] = {
                label      = b.label,
                count      = b.count,
                pct        = math.floor((b.count / total) * 100 + 0.5),
                is_unknown = b.is_unknown,
            }
        end
    end

    local res = {
        total      = total,
        finished   = finished,
        reading    = reading,
        unread     = unread,
        on_hold    = on_hold,
        to_read    = unread + on_hold,
        read_share = read_share,
        authors    = authors_cnt,
        series     = series_cnt,
        items      = items,
    }
    _cache.library_overview = res
    return res
end

-- ---------------------------------------------------------------------------
-- Formatting helpers
-- ---------------------------------------------------------------------------

--- Formats an integer with thousands separators (e.g. 1234 -> "1,234").
function Data.fmtCount(n)
    n = math.floor(n or 0)
    local s = tostring(n)
    return s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
end

--- Formats seconds cleanly for KPI tiles ("Xh Ym", "Xm", "0m").
function Data.fmtDuration(secs)
    secs = math.floor(secs or 0)
    if secs < 60 then return _("0m") end
    return Text.formatDuration(secs)
end

--- Formats a "YYYY-MM-DD" day string; includes short year when `show_year` is true.
function Data.fmtDay(day_str, show_year)
    local ts = _dayToNoon(day_str)
    if not ts then return nil end
    local t = os.date("*t", ts)
    local month = DateNames.monthShort()[t.month]
    if show_year then
        return string.format("%s %d, '%02d", month, t.day, t.year % 100)
    end
    return string.format("%s %d", month, t.day)
end

--- Formats a streak date range from two "YYYY-MM-DD" strings, or nil if empty.
function Data.fmtDayRange(start_str, end_str, show_year)
    if not start_str then return nil end
    local cross_year = end_str and (start_str:sub(1, 4) ~= end_str:sub(1, 4))
    local with_year  = show_year or cross_year
    local s = Data.fmtDay(start_str, with_year)
    if not s then return nil end
    if not end_str or end_str == start_str then return s end
    local e = Data.fmtDay(end_str, with_year)
    if not e then return s end
    return s .. " – " .. e
end

return Data
