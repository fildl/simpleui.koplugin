-- sui_stats_hub_window.lua — Simple UI
-- Isolated "Stats" hub window inspired by Kograph, tailored for e-ink.
-- Step 1 (MVP): fixed header with period selector + pill TabStrip (Overview /
-- Calendar / Habits), quick access to classic stats views, and core KPIs.

local Device          = require("device")
local Font            = require("ui/font")
local Geom            = require("ui/geometry")
local LineWidget      = require("ui/widget/linewidget")
local OverlapGroup    = require("ui/widget/overlapgroup")
local Size            = require("ui/size")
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
            VerticalSpan:new{ width = SZ(Screen:scaleBySize(10)) },
            LineWidget:new{
                dimen      = Geom:new{ w = inner_w, h = Size.line.thin },
                background = SUIStyle.COLOR.gray,
            },
        }
    end

    local function buildCumulativePagesCard(ctx, card_w, avail_h, SZ)
        local cum = Data.getCumulativePages(selected_period)
        if not cum then return nil end

        local content_w = Frames.contentWidth(ctx.inner_w, SZ)
        local chart_h   = math.max(
            SZ(Screen:scaleBySize(140)),
            math.min(SZ(Screen:scaleBySize(210)), math.floor(avail_h * 0.44))
        )
        local ink       = SUIStyle.accent(SUIStyle.COLOR.text_primary)
        local cmp_ink   = SUIStyle.shade(ink, 0.55)

        local chart = HubCharts.areaChart{
            w             = content_w,
            h             = chart_h,
            SZ            = SZ,
            primary_pts   = cum.primary_pts,
            compare_pts   = cum.compare_pts,
            x_ticks       = cum.x_ticks,
            color         = ink,
            compare_color = cmp_ink,
        }

        local face_cap = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
        local avg_pages = (cum.calendar_days and cum.calendar_days > 0)
            and math.floor(cum.primary_total / cum.calendar_days + 0.5)
            or 0

        local main_caption = string.format(_("%s pages · %s/day"),
            Data.fmtCount(cum.primary_total), Data.fmtCount(avg_pages))

        local body = VerticalGroup:new{
            align = "left",
            chart,
            VerticalSpan:new{ width = SZ(Screen:scaleBySize(10)) },
        }

        if cum.compare_label then
            body[#body + 1] = HubCharts.seriesLegend{
                SZ            = SZ,
                primary_label = cum.primary_label,
                compare_label = cum.compare_label,
                color         = ink,
                compare_color = cmp_ink,
            }
            body[#body + 1] = VerticalSpan:new{ width = SZ(Screen:scaleBySize(6)) }
        end

        body[#body + 1] = UI.makeColoredText{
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
            body[#body + 1] = VerticalSpan:new{ width = SZ(Screen:scaleBySize(2)) }
            body[#body + 1] = UI.makeColoredText{
                text                   = cmp_text,
                face                   = face_cap,
                fgcolor                = UI.CLR_TEXT_SUB,
                max_width              = content_w,
                truncate_with_ellipsis = true,
            }
        end

        return Frames.card{
            w       = card_w,
            SZ      = SZ,
            title   = _("Cumulative Pages"),
            icon    = "chart",
            content = body,
        }
    end

    local function buildOverviewBlocks(ctx, inner_w, card_w, avail_h, SZ)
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
            max_h      = avail_h,
            categories = page1_cats,
        }

        -- Page 2+: Overview charts (dedicated charts section).
        local chart_children = {}
        local cum_card = buildCumulativePagesCard(ctx, card_w, avail_h, SZ)
        if cum_card then
            chart_children[#chart_children + 1] = cum_card
        end

        if #chart_children > 0 then
            local chart_blocks = Frames.flow{
                inner_w    = inner_w,
                SZ         = SZ,
                max_h      = avail_h,
                categories = {
                    { title = _("Progress"), children = chart_children },
                },
            }
            if #chart_blocks > 0 then
                chart_blocks[1].force_new_page = true
                for _, b in ipairs(chart_blocks) do
                    blocks[#blocks + 1] = b
                end
            end
        end

        return blocks
    end

    local function buildCalendar(ctx, card_w, SZ)
        local is_all_time     = (selected_period == "all")
        local is_current_year = (selected_period == current_year)
        local summary         = Data.getSummary(selected_period)
        local streak          = summary.streak or {}
        local best_dates      = Data.fmtDayRange(streak.best_start, streak.best_end, is_all_time)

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

        local content_w  = Frames.contentWidth(ctx.inner_w, SZ)
        local face_body  = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_BODY))
        local period_lbl = is_all_time and _("All Time") or tostring(selected_period)

        local placeholder = Frames.card{
            w       = card_w,
            SZ      = SZ,
            title   = _("Reading Calendar"),
            icon    = "calendar_select",
            content = VerticalGroup:new{
                align = "left",
                TextBoxWidget:new{
                    text    = _("Next steps: 4×3 yearly reading calendar and streak length histogram."),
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
            },
        }

        return {
            {
                title    = _("Streaks"),
                children = { streak_row },
            },
            {
                title    = _("Calendar"),
                children = { placeholder },
            },
        }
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
        local avail_h = ctx.page_h

        if active_tab == "overview" then
            return buildOverviewBlocks(ctx, inner_w, card_w, avail_h, SZ)
        end

        local categories
        if active_tab == "calendar" then
            categories = buildCalendar(ctx, card_w, SZ)
        else
            categories = buildPlaceholderTab(ctx, card_w, SZ,
                _("Reading Habits"), "chart",
                _("Next steps: this week vs last week, weekly activity, time of day, weekdays and duration distribution."))
        end

        return Frames.flow{
            inner_w    = inner_w,
            SZ         = SZ,
            max_h      = avail_h,
            categories = categories,
        }
    end

    local portrait_w, portrait_h = UI.getPortraitDims()

    local win = SUIWindow:new{
        name           = "sui_win_stats_hub",
        icon           = "chart",
        on_back        = opts.on_back,
        title          = _("Stats"),
        width          = math.floor(portrait_w * 0.94),
        height         = math.floor(portrait_h * 0.85),
        position       = "bottom",
        navpager_mode  = Config.isNavpagerEnabled and Config.isNavpagerEnabled() or false,
        screens        = {
            __root__ = buildRootScreen,
        },
        screen_headers = {
            __root__ = buildHeader,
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
