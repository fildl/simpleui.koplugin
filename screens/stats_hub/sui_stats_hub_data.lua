-- sui_stats_hub_data.lua — Simple UI
-- Session-cached data layer for the isolated Stats Hub window.
-- Reuses SimpleUI's shared stats ledger, finished-books ledger and streak
-- calculators without modifying upstream insight windows.

local _         = require("infra/sui_i18n").translate
local DateNames = require("infra/sui_datenames")
local Finished  = require("infra/stats/sui_stats_finished")
local Ledger    = require("infra/stats/sui_stats_ledger")
local SP        = require("infra/stats/sui_stats_provider")
local SUIStreak = require("infra/stats/sui_stats_streak")
local Text      = require("infra/sui_text")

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

-- Inclusive calendar days between two "YYYY-MM-DD" strings (>= 1 when valid).
local function _inclusiveDays(start_str, end_str)
    local t1 = _dayToNoon(start_str)
    local t2 = _dayToNoon(end_str)
    if not (t1 and t2) then return 0 end
    if t2 < t1 then return 1 end
    return math.floor((t2 - t1) / 86400 + 0.5) + 1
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
    local today_str    = os.date("%Y-%m-%d")
    local current_year = tonumber(os.date("%Y"))

    local total_secs    = 0
    local total_pages   = 0
    local active_days   = 0
    local calendar_days = 0
    local books_finished = 0

    if ledger and #ledger.list > 0 then
        local min_overall_year, max_overall_year = ledger:yearRange()

        if period == "all" then
            total_secs  = ledger:totalSeconds()
            active_days = #ledger.list
            for y = min_overall_year, max_overall_year do
                total_pages = total_pages + (ledger:pagesInYear(y) or 0)
            end
            local first_day = ledger.list[1].day
            local last_day  = ledger.list[#ledger.list].day
            if today_str > last_day then last_day = today_str end
            calendar_days = _inclusiveDays(first_day, last_day)
        else
            local y = tonumber(period) or current_year
            active_days, total_secs = ledger:yearTotals(y)
            total_pages = ledger:pagesInYear(y) or 0

            local prefix = string.format("%04d-", y)
            local first_in_year = nil
            for _, e in ipairs(ledger.list) do
                if e.day:sub(1, 5) == prefix then
                    first_in_year = e.day
                    break
                end
            end

            if first_in_year then
                -- If reading history already existed before this year, span starts Jan 1;
                -- for the very first tracked year, span starts on the first recorded day.
                local span_start = (min_overall_year and y > min_overall_year)
                    and string.format("%04d-01-01", y)
                    or first_in_year
                local span_end
                if y == current_year then
                    span_end = today_str >= span_start and today_str or span_start
                else
                    span_end = string.format("%04d-12-31", y)
                end
                calendar_days = _inclusiveDays(span_start, span_end)
            end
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
