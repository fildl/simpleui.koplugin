-- sui_stats_hub_window.lua — Simple UI
-- Isolated "Stats" hub window inspired by Kograph, tailored for e-ink.
-- Step 1 (MVP): fixed header with period selector + pill TabStrip (Overview /
-- Calendar / Habits), quick access to classic stats views, and core KPIs.

local Device          = require("device")
local Font            = require("ui/font")
local Geom            = require("ui/geometry")
local OverlapGroup    = require("ui/widget/overlapgroup")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Screen          = Device.screen

local _         = require("infra/sui_i18n").translate
local N_        = require("infra/sui_i18n").ngettext
local Config    = require("infra/sui_config")
local Frames    = require("screens/insights/sui_insights_frames")
local HubCharts = require("screens/stats_hub/sui_stats_hub_charts")
local SUIStyle  = require("features/sui_style")
local TabStrip  = require("engines/sui_tab_strip")
local UI        = require("infra/sui_core")
local Data      = require("screens/stats_hub/sui_stats_hub_data")

local M = {}

local TAB_STYLE = "pill"  -- "pill" | "underline"

local TABS = {
    { id = "overview", label = _("Overview") },
    { id = "calendar", label = _("Calendar") },
    { id = "habits",   label = _("Habits") },
}

-- Ephemeral UI state kept within the current KOReader session.
local _last_tab = "overview"

--- Opens the isolated Stats Hub window.
--- opts: { on_close = function, on_back = function }
function M.show(opts)
    opts = opts or {}
    local SUIWindow = require("engines/sui_window")

    -- Always start from fresh session data.
    Data.clearCache()

    local current_year = tonumber(os.date("%Y"))
    local period_options, default_period = Data.getPeriodOptions()
    local selected_period = default_period
    local active_tab      = _last_tab or "overview"

    local win_ref
    local cached_header

    local function resetPageAndRepaint(ctx)
        if win_ref then win_ref._current_page = 1 end
        ctx.repaint()
    end

    local function openClassicView(id, extra_opts)
        local ok, Launcher = pcall(require, "screens/sui_stats_launcher")
        if ok and Launcher then
            Launcher.open(id, extra_opts)
        end
    end

    -- Opens a compact menu to reach SimpleUI's original statistics windows.
    local function openClassicViewsMenu(anchor_widget)
        local anchor = anchor_widget and anchor_widget.dimen
        if not anchor then return end
        local items = {
            {
                text   = _("Finished Books"),
                on_tap = function()
                    local year = type(selected_period) == "number" and selected_period or nil
                    openClassicView("finished_books", year and { initial_year = year } or nil)
                end,
            },
            {
                text   = _("Reading Insights (Classic)"),
                on_tap = function() openClassicView("insights") end,
            },
            {
                text   = _("Streak Details"),
                on_tap = function() openClassicView("streak") end,
            },
            {
                text   = _("Reading Heatmap"),
                on_tap = function() openClassicView("heatmap") end,
            },
        }
        SUIWindow.ActionMenu{
            anchor = anchor,
            items  = items,
            align  = "right",
        }
    end

    -- Fixed header below the title bar: Period dropdown + quick classic views
    -- button on top, pill TabStrip right underneath, then a single hairline.
    local function buildHeader(ctx)
        local SZ      = ctx.SZ
        local inner_w = ctx.inner_w
        local gap_v   = SZ(Screen:scaleBySize(8))

        local dropdown = SUIWindow.PeriodDropdown{
            compact   = true,
            options   = period_options,
            selected  = selected_period,
            on_select = function(val)
                selected_period = val
                resetPageAndRepaint(ctx)
            end,
        }

        local menu_btn
        menu_btn = SUIWindow.SquareButton{
            glyph  = SUIStyle.icon("list"),
            on_tap = function() openClassicViewsMenu(menu_btn) end,
        }

        local top_h = math.max(dropdown:getSize().h, menu_btn:getSize().h)
        local top_row = OverlapGroup:new{ dimen = Geom:new{ w = inner_w, h = top_h } }

        local dd_sz = dropdown:getSize()
        dropdown.overlap_offset = { 0, math.floor((top_h - dd_sz.h) / 2) }
        top_row[#top_row + 1] = dropdown

        local btn_sz = menu_btn:getSize()
        menu_btn.overlap_offset = { inner_w - btn_sz.w, math.floor((top_h - btn_sz.h) / 2) }
        top_row[#top_row + 1] = menu_btn

        local tab_face = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
        local tab_surface = TAB_STYLE == "pill" and {
            strength     = 0,
            border_sz    = SUIStyle.BORDER_SZ,
            border_color = SUIStyle.COLOR.gray,
        } or nil
        local strip_h = TabStrip.height(TAB_STYLE, tab_face, tab_surface)

        local strip = TabStrip.new{
            width     = inner_w,
            height    = strip_h,
            face      = tab_face,
            tabs      = TABS,
            style     = TAB_STYLE,
            surface   = tab_surface,
            active    = active_tab,
            on_select = function(id)
                if id ~= active_tab then
                    active_tab = id
                    _last_tab  = id
                    resetPageAndRepaint(ctx)
                end
            end,
        }

        return VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = gap_v },
            top_row,
            VerticalSpan:new{ width = gap_v },
            strip,
            VerticalSpan:new{ width = SZ(Screen:scaleBySize(6)) },
        }
    end

    local function buildCumulativePagesCard(cm, SZ)
        local cum = Data.getCumulativePages(selected_period)
        if not cum then return nil end

        local content_w = cm.content_w
        local ink       = SUIStyle.accent(SUIStyle.COLOR.text_primary)
        local cmp_ink   = SUIStyle.shade(ink, 0.55)

        local chart = HubCharts.areaChart{
            w             = content_w,
            h             = cm.plot_h,
            SZ            = SZ,
            primary_pts   = cum.primary_pts,
            compare_pts   = cum.compare_pts,
            x_ticks       = cum.x_ticks,
            color         = ink,
            compare_color = cmp_ink,
        }

        local face_cap  = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
        local avg_pages = (cum.calendar_days and cum.calendar_days > 0)
            and math.floor(cum.primary_total / cum.calendar_days + 0.5)
            or 0

        local main_caption = string.format(_("%s pages · %s/day"),
            Data.fmtCount(cum.primary_total), Data.fmtCount(avg_pages))

        local footer = VerticalGroup:new{ align = "left" }

        if cum.compare_label then
            footer[#footer + 1] = HubCharts.seriesLegend{
                SZ            = SZ,
                primary_label = cum.primary_label,
                compare_label = cum.compare_label,
                color         = ink,
                compare_color = cmp_ink,
            }
            footer[#footer + 1] = VerticalSpan:new{ width = SZ(Screen:scaleBySize(4)) }
        end

        footer[#footer + 1] = UI.makeColoredText{
            text                   = main_caption,
            face                   = face_cap,
            fgcolor                = SUIStyle.COLOR.text_primary,
            bold                   = true,
            max_width              = content_w,
            truncate_with_ellipsis = true,
        }

        if cum.compare_label and cum.compare_total and cum.compare_total > 0 then
            local cmp_text
            if cum.compare_same_day and cum.compare_same_day > 0 then
                local delta = math.floor(((cum.primary_total - cum.compare_same_day) / cum.compare_same_day) * 100 + 0.5)
                local sign  = delta == 0 and "0%" or string.format("%+d%%", delta)
                cmp_text = string.format(_("vs %s: %s (%s)"),
                    cum.compare_label, sign, Data.fmtCount(cum.compare_same_day))
            else
                cmp_text = string.format(_("%s: %s pages"),
                    cum.compare_label, Data.fmtCount(cum.compare_total))
            end
            footer[#footer + 1] = VerticalSpan:new{ width = SZ(Screen:scaleBySize(2)) }
            footer[#footer + 1] = UI.makeColoredText{
                text                   = cmp_text,
                face                   = face_cap,
                fgcolor                = UI.CLR_TEXT_SUB,
                max_width              = content_w,
                truncate_with_ellipsis = true,
            }
        end

        return HubCharts.chartCard{
            metrics = cm,
            SZ      = SZ,
            title   = _("Cumulative Pages"),
            icon    = "chart",
            chart   = chart,
            footer  = footer,
        }
    end

    local function buildBooksCompletedCard(cm, SZ)
        local data = Data.getBooksCompleted(selected_period)
        if not data or #data.values == 0 then return nil end

        local content_w = cm.content_w
        local max_bar_w = (#data.values <= 6) and 52 or 38

        local chart = HubCharts.barChart{
            w            = content_w,
            h            = cm.plot_h,
            SZ           = SZ,
            values       = data.values,
            labels       = data.labels,
            highlight    = data.highlight,
            color        = SUIStyle.accent(SUIStyle.COLOR.text_primary),
            max_bar_w    = max_bar_w,
            integer_only = true,
        }
        if not chart then return nil end

        local face_cap  = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
        local total_str = string.format(N_("%s book", "%s books", data.total), Data.fmtCount(data.total))
        local caption_str = data.truncated_years
            and string.format(_("Last 12 years · %s"), total_str)
            or total_str

        local footer = UI.makeColoredText{
            text                   = caption_str,
            face                   = face_cap,
            fgcolor                = SUIStyle.COLOR.text_primary,
            bold                   = true,
            max_width              = content_w,
            truncate_with_ellipsis = true,
        }

        return HubCharts.chartCard{
            metrics = cm,
            SZ      = SZ,
            title   = _("Books Completed"),
            icon    = "book",
            chart   = chart,
            footer  = footer,
        }
    end

    local function buildMonthlyReadingCard(cm, SZ)
        local data = Data.getMonthlyReading(selected_period)
        if not data then return nil end

        local content_w = cm.content_w

        local function fmtHoursTick(v)
            if v <= 0 then return "0" end
            if math.abs(v - math.floor(v + 0.5)) < 0.05 then
                return string.format("%dh", math.floor(v + 0.5))
            end
            return string.format("%.1fh", v)
        end

        local chart = HubCharts.barChart{
            w         = content_w,
            h         = cm.plot_h,
            SZ        = SZ,
            values    = data.values,
            labels    = data.labels,
            highlight = data.highlight,
            color     = SUIStyle.accent(SUIStyle.COLOR.text_primary),
            y_fmt     = fmtHoursTick,
        }
        if not chart then return nil end

        local face_cap    = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
        local caption_str = string.format(_("%s · avg %s/month"),
            Data.fmtDuration(data.total_secs),
            Data.fmtDuration(data.avg_month_secs))

        local footer = UI.makeColoredText{
            text                   = caption_str,
            face                   = face_cap,
            fgcolor                = SUIStyle.COLOR.text_primary,
            bold                   = true,
            max_width              = content_w,
            truncate_with_ellipsis = true,
        }

        return HubCharts.chartCard{
            metrics = cm,
            SZ      = SZ,
            title   = data.is_average and _("Monthly Reading (Avg)") or _("Monthly Reading"),
            icon    = "clock",
            chart   = chart,
            footer  = footer,
        }
    end

    local function buildLanguagesCard(cm, SZ)
        local data = Data.getLanguages(selected_period)
        if not data or #data.items == 0 then return nil end

        local content_w = cm.content_w
        local chart = HubCharts.languageBreakdown{
            w     = content_w,
            h     = cm.plot_h,
            SZ    = SZ,
            items = data.items,
            color = SUIStyle.accent(SUIStyle.COLOR.text_primary),
        }
        if not chart then return nil end

        local face_cap  = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
        local books_str = string.format(N_("%s book", "%s books", data.total_books), Data.fmtCount(data.total_books))
        local caption_str = books_str
        if data.known_languages and data.known_languages > 0 then
            local langs_str = string.format(N_("%d language", "%d languages", data.known_languages),
                data.known_languages)
            caption_str = string.format("%s · %s", books_str, langs_str)
        end

        local footer = UI.makeColoredText{
            text                   = caption_str,
            face                   = face_cap,
            fgcolor                = SUIStyle.COLOR.text_primary,
            bold                   = true,
            max_width              = content_w,
            truncate_with_ellipsis = true,
        }

        return HubCharts.chartCard{
            metrics = cm,
            SZ      = SZ,
            title   = _("Languages"),
            icon    = "book",
            chart   = chart,
            footer  = footer,
        }
    end

    local function buildOverviewBlocks(ctx, inner_w, card_w, body_h, SZ)
        local page1_cats = {}
        local function addP1(title, children)
            page1_cats[#page1_cats + 1] = { title = title, children = children }
        end
        local function tiles(list)
            return Frames.tiles{ w = card_w, SZ = SZ, items = list }
        end

        local is_all_time     = (selected_period == "all")
        local is_current_year = (selected_period == current_year)

        if is_all_time or is_current_year then
            local today = Data.getToday()
            addP1(_("Today"), {
                tiles{
                    { icon = "clock", label = _("Total time"), value = Data.fmtDuration(today.seconds) },
                    { icon = "page",  label = _("Pages read"), value = Data.fmtCount(today.pages) },
                },
            })
        end

        local summary = Data.getSummary(selected_period)
        local period_title = is_all_time and _("All Time Summary")
            or string.format(_("%d Summary"), selected_period)

        addP1(period_title, {
            tiles{
                { icon = "clock", label = _("Total time"), value = Data.fmtDuration(summary.total_secs) },
                { icon = "page",  label = _("Pages read"), value = Data.fmtCount(summary.total_pages) },
            },
            tiles{
                {
                    icon   = "book",
                    label  = _("Books finished"),
                    value  = Data.fmtCount(summary.books_finished),
                    on_tap = function()
                        local year = type(selected_period) == "number" and selected_period or nil
                        openClassicView("finished_books", year and { initial_year = year } or nil)
                    end,
                },
                {
                    icon  = "clock",
                    label = _("Daily average"),
                    value = Data.fmtDuration(summary.daily_avg_secs),
                    sub   = summary.calendar_days > 0
                        and string.format(_("All %s days"), Data.fmtCount(summary.calendar_days))
                        or _("All days"),
                },
            },
        })

        local blocks = Frames.flow{
            inner_w    = inner_w,
            SZ         = SZ,
            max_h      = body_h,
            categories = page1_cats,
        }

        local cm = HubCharts.chartCardMetrics(inner_w, body_h, SZ)

        -- Helper to append a dedicated full-page chart card (no redundant outer heading).
        local function appendChartPage(card)
            if not card then return end
            local page = VerticalGroup:new{
                align = "left",
                VerticalSpan:new{ width = cm.top_gap },
                card,
            }
            page.force_new_page = true
            blocks[#blocks + 1] = page
        end

        -- Page 2: Cumulative Pages
        appendChartPage(buildCumulativePagesCard(cm, SZ))

        -- Page 3: Books Completed
        appendChartPage(buildBooksCompletedCard(cm, SZ))

        -- Page 4: Monthly Reading
        appendChartPage(buildMonthlyReadingCard(cm, SZ))

        -- Page 5: Languages
        appendChartPage(buildLanguagesCard(cm, SZ))

        return blocks
    end

    local function buildReadingCalendarCard(cm, SZ)
        if type(selected_period) ~= "number" then return nil end
        local cal = Data.getYearlyCalendar(selected_period)
        if not cal then return nil end

        local ink   = SUIStyle.accent(SUIStyle.COLOR.text_primary)
        local chart = HubCharts.yearlyCalendar{
            w      = cm.content_w,
            h      = cm.plot_h,
            SZ     = SZ,
            months = cal.months,
            color  = ink,
        }
        if not chart then return nil end

        local legend = HubCharts.calendarLegend{
            SZ        = SZ,
            color     = ink,
            show_best = cal.has_best,
        }

        return HubCharts.chartCard{
            metrics = cm,
            SZ      = SZ,
            title   = _("Reading Calendar"),
            icon    = "calendar_select",
            chart   = chart,
            footer  = legend,
        }
    end

    local function buildStreakHistogramCard(inner_w, avail_h, SZ)
        local data = Data.getStreakHistogram(selected_period)
        if not data or #data.values == 0 then return nil end

        local cm = HubCharts.chartCardMetrics(inner_w, avail_h, SZ, {
            top_gap        = 0,
            compact_footer = true,
        })

        local chart = HubCharts.barChart{
            w            = cm.content_w,
            h            = cm.plot_h,
            SZ           = SZ,
            values       = data.values,
            labels       = data.labels,
            color        = SUIStyle.accent(SUIStyle.COLOR.text_primary),
            max_bar_w    = 46,
            integer_only = true,
        }
        if not chart then return nil end

        local avg = data.avg_days or 0
        local avg_str
        if math.abs(avg - math.floor(avg + 0.5)) < 0.05 then
            local n = math.floor(avg + 0.5)
            avg_str = string.format(N_("Avg %d day", "Avg %d days", n), n)
        else
            avg_str = string.format(_("Avg %.1f days"), avg)
        end

        local face_cap = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
        local footer = UI.makeColoredText{
            text                   = avg_str,
            face                   = face_cap,
            fgcolor                = SUIStyle.COLOR.text_primary,
            bold                   = true,
            max_width              = cm.content_w,
            truncate_with_ellipsis = true,
        }

        return HubCharts.chartCard{
            metrics = cm,
            SZ      = SZ,
            title   = _("Streak Lengths"),
            icon    = "streak",
            chart   = chart,
            footer  = footer,
        }
    end

    local function buildCalendarBlocks(ctx, inner_w, card_w, body_h, SZ)
        local is_all_time     = (selected_period == "all")
        local is_current_year = (selected_period == current_year)
        local blocks          = {}
        local top_gap         = SZ(Screen:scaleBySize(8))

        -- Page 1 (specific year only): full-page 3x4 Reading Calendar.
        -- In All Time mode, the calendar page is hidden so Streaks opens directly.
        if not is_all_time then
            local cm       = HubCharts.chartCardMetrics(inner_w, body_h, SZ)
            local cal_card = buildReadingCalendarCard(cm, SZ)
            if cal_card then
                blocks[#blocks + 1] = VerticalGroup:new{
                    align = "left",
                    VerticalSpan:new{ width = cm.top_gap },
                    cal_card,
                }
            end
        end

        local summary    = Data.getSummary(selected_period)
        local streak     = summary.streak or {}
        local best_dates = Data.fmtDayRange(streak.best_start, streak.best_end, is_all_time)

        local streak_best_tile = {
            icon  = "trophy",
            label = _("Longest streak"),
            value = string.format(N_("%d day", "%d days", streak.best or 0), streak.best or 0),
            sub   = best_dates,
        }

        local streak_row
        if is_current_year or is_all_time then
            streak_row = Frames.tiles{
                w     = card_w,
                SZ    = SZ,
                items = {
                    {
                        icon  = "streak",
                        label = _("Current streak"),
                        value = string.format(N_("%d day", "%d days", streak.current or 0), streak.current or 0),
                    },
                    streak_best_tile,
                },
            }
        else
            streak_row = Frames.tiles{
                w     = card_w,
                SZ    = SZ,
                items = {
                    streak_best_tile,
                    {
                        icon  = "calendar_select",
                        label = _("Days read"),
                        value = Data.fmtCount(summary.active_days),
                        sub   = summary.calendar_days > 0
                            and string.format(_("of %s days"), Data.fmtCount(summary.calendar_days))
                            or nil,
                    },
                },
            }
        end

        -- Combined Streaks page: 2 KPI tiles on top + Streak Lengths histogram filling the rest.
        local gap         = SZ(Screen:scaleBySize(10))
        local remaining_h = body_h - top_gap - streak_row:getSize().h - gap
        local hist_card   = buildStreakHistogramCard(inner_w, remaining_h, SZ)

        local streak_page = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = top_gap },
            streak_row,
        }
        if hist_card then
            streak_page[#streak_page + 1] = VerticalSpan:new{ width = gap }
            streak_page[#streak_page + 1] = hist_card
        end
        if #blocks > 0 then
            streak_page.force_new_page = true
        end
        blocks[#blocks + 1] = streak_page

        return blocks
    end

    local function buildPlaceholderTab(ctx, card_w, SZ, title, icon, description)
        local content_w = Frames.contentWidth(ctx.inner_w, SZ)
        local face_body = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_BODY))
        local summary   = Data.getSummary(selected_period)
        local period_lbl = selected_period == "all" and _("All Time") or tostring(selected_period)

        local info = VerticalGroup:new{
            align = "left",
            TextBoxWidget:new{
                text    = description,
                face    = face_body,
                fgcolor = UI.CLR_TEXT_SUB,
                width   = content_w,
            },
            VerticalSpan:new{ width = SZ(Screen:scaleBySize(10)) },
            UI.makeColoredText{
                text      = string.format(_("Period: %s · %s active days"),
                                period_lbl, Data.fmtCount(summary.active_days)),
                face      = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL)),
                fgcolor   = SUIStyle.COLOR.text_primary,
                bold      = true,
                max_width = content_w,
            },
        }

        return {
            {
                title    = title,
                children = {
                    Frames.card{
                        w       = card_w,
                        SZ      = SZ,
                        title   = _("Ready for next step"),
                        icon    = icon,
                        content = info,
                    },
                },
            },
        }
    end

    local function buildRootScreen(ctx)
        local inner_w = ctx.inner_w
        local SZ      = ctx.SZ
        local card_w  = Frames.cardWidth(inner_w)

        -- Build the header once so screen_headers reuses it and we know its
        -- exact pixel height for full-page chart sizing.
        cached_header  = buildHeader(ctx)
        local header_h = cached_header:getSize().h
        local body_h   = math.max(SZ(Screen:scaleBySize(220)), ctx.page_h - header_h)

        if active_tab == "overview" then
            return buildOverviewBlocks(ctx, inner_w, card_w, body_h, SZ)
        elseif active_tab == "calendar" then
            return buildCalendarBlocks(ctx, inner_w, card_w, body_h, SZ)
        end

        local categories = buildPlaceholderTab(ctx, card_w, SZ,
            _("Reading Habits"), "chart",
            _("Next steps: this week vs last week, weekly activity, time of day, weekdays and duration distribution."))

        return Frames.flow{
            inner_w    = inner_w,
            SZ         = SZ,
            max_h      = body_h,
            categories = categories,
        }
    end

    local portrait_w, portrait_h = UI.getPortraitDims()

    local win = SUIWindow:new{
        name            = "sui_win_stats_hub",
        icon            = "chart",
        on_back         = opts.on_back,
        title           = _("Stats"),
        width           = math.floor(portrait_w * 0.94),
        height          = math.floor(portrait_h * 0.85),
        position        = "bottom",
        hide_page_label = true,
        navpager_mode   = Config.isNavpagerEnabled and Config.isNavpagerEnabled() or false,
        screens        = {
            __root__ = buildRootScreen,
        },
        screen_headers = {
            __root__ = function(ctx)
                local h = cached_header
                cached_header = nil
                return h or buildHeader(ctx)
            end,
        },
        on_close = function()
            Data.clearCache()
            if opts.on_close then opts.on_close() end
        end,
    }
    win_ref = win
    win:show()
end

return M
