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
    if _cache[key] then return _cache[key] end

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
                or string.format("%s '%02d", months_short[dt.month], dt.year % 100)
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
                x_ticks[#x_ticks + 1] = { t = (doy - 1) / denom, label = months_short[m] }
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
