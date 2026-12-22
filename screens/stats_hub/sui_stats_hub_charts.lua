-- sui_stats_hub_charts.lua — Simple UI
-- Custom e-ink chart widgets for the isolated Stats Hub.
-- Draws directly onto the KOReader blitbuffer via AAPaint so charts stay
-- crisp at 167 DPI, adapt to themes/accent/night mode and allocate no large
-- intermediate image buffers.

local AAPaint         = require("infra/sui_aa_paint")
local Device          = require("device")
local Font            = require("ui/font")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local RoundedFrame    = require("infra/sui_backdrop").RoundedFrame
local SUIStyle        = require("features/sui_style")
local UI              = require("infra/sui_core")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Widget          = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen          = Device.screen

local HubCharts = {}

-- ---------------------------------------------------------------------------
-- Shared axis & formatting helpers
-- ---------------------------------------------------------------------------

-- Computes a clean rounded ceiling and tick step for a positive max value,
-- targeting 3-4 horizontal grid intervals. When `integer_only` is true, ticks
-- are guaranteed to be whole integers (e.g. 0, 1, 2, 3, 4 for book counts).
local function _niceScale(max_val, target_steps, integer_only)
    target_steps = target_steps or 4
    if not max_val or max_val <= 0 then
        return target_steps, 1
    end
    if integer_only and max_val <= 5 then
        return math.max(1, math.ceil(max_val)), 1
    end
    local raw_step = max_val / target_steps
    local mag      = 10 ^ math.floor(math.log(raw_step) / math.log(10))
    local norm     = raw_step / mag
    local nice
    if norm <= 1 then
        nice = 1
    elseif norm <= 2 then
        nice = 2
    elseif norm <= 2.5 and not integer_only then
        nice = 2.5
    elseif norm <= 5 then
        nice = 5
    else
        nice = 10
    end
    local step = nice * mag
    if integer_only then
        step = math.max(1, math.floor(step + 0.5))
    elseif step < 0.5 then
        step = 0.5
    end
    local top = math.ceil(max_val / step) * step
    return top, step
end

-- Compact Y-axis number formatter: 0 -> "0", 800 -> "800", 2500 -> "2.5k", 8000 -> "8k".
local function _fmtAxisNum(v)
    if v >= 1000 then
        local k = v / 1000
        if math.abs(k - math.floor(k + 0.5)) < 0.05 then
            return string.format("%dk", math.floor(k + 0.5))
        end
        return string.format("%.1fk", k)
    end
    return tostring(math.floor(v + 0.5))
end

-- Paints a dashed polyline along screen points `pts` ({ x1, y1, x2, y2, ... }).
local function _strokeDashed(bb, pts, line_w, color, dash_len, gap_len, x0, y0, x1, y1)
    local n = #pts
    if n < 4 then return end
    local drawing = true
    local remain  = dash_len

    for i = 1, n - 3, 2 do
        local ax, ay = pts[i], pts[i + 1]
        local bx, by = pts[i + 2], pts[i + 3]
        local dx, dy = bx - ax, by - ay
        local seg_len = math.sqrt(dx * dx + dy * dy)
        if seg_len > 0.01 then
            local ux, uy = dx / seg_len, dy / seg_len
            local pos = 0
            while pos < seg_len do
                local take = math.min(remain, seg_len - pos)
                if drawing then
                    AAPaint.strokeCapsule(
                        bb,
                        ax + ux * pos, ay + uy * pos,
                        ax + ux * (pos + take), ay + uy * (pos + take),
                        line_w, color, x0, y0, x1, y1
                    )
                end
                pos    = pos + take
                remain = remain - take
                if remain <= 0.01 then
                    drawing = not drawing
                    remain  = drawing and dash_len or gap_len
                end
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Area chart with optional dashed comparison line (Cumulative Pages)
-- ---------------------------------------------------------------------------

local AREA_ALPHA  = 46   -- light grey/accent wash under primary curve (0-255)
local GRID_ALPHA  = 38   -- faint horizontal grid lines
local BASE_ALPHA  = 100  -- slightly stronger baseline

--- Builds a Kograph-style cumulative area chart widget.
--- opts:
---   w              number  — full widget width (px)
---   h              number  — total chart height including axis labels (px)
---   SZ             fn      — SUIWindow scale function
---   primary_pts    { { t = 0..1, v = number }, ... }
---   compare_pts    { { t = 0..1, v = number }, ... } | nil
---   x_ticks        { { t = 0..1, label = string }, ... }
---   color          Blitbuffer color (primary ink)
---   compare_color  Blitbuffer color (optional faded comparison ink)
function HubCharts.areaChart(opts)
    local SZ            = opts.SZ or UI.SZ
    local w, total_h    = opts.w, opts.h
    local primary_pts   = opts.primary_pts or {}
    local compare_pts   = opts.compare_pts
    local x_ticks       = opts.x_ticks or {}
    local color         = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    local compare_color = opts.compare_color or SUIStyle.shade(color, 0.55)
    local lbl_color     = UI.CLR_TEXT_SUB

    local face_lbl = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION - 2))

    -- Peak across both series so both share the exact same Y scale.
    local peak = 0
    for _, p in ipairs(primary_pts) do
        if p.v > peak then peak = p.v end
    end
    if compare_pts then
        for _, p in ipairs(compare_pts) do
            if p.v > peak then peak = p.v end
        end
    end

    local y_max, y_step = _niceScale(peak, 4)

    -- Build Y-axis tick label widgets and measure the left gutter width.
    local y_labels = {}
    local y_gutter = 0
    local y_lbl_h  = 0
    local tick_val = 0
    while tick_val <= y_max + 0.001 do
        local tw = UI.makeColoredText{
            text    = _fmtAxisNum(tick_val),
            face    = face_lbl,
            fgcolor = lbl_color,
            padding = 0,
        }
        local sz = tw:getSize()
        if sz.w > y_gutter then y_gutter = sz.w end
        if sz.h > y_lbl_h then y_lbl_h = sz.h end
        y_labels[#y_labels + 1] = { val = tick_val, widget = tw, w = sz.w, h = sz.h }
        tick_val = tick_val + y_step
    end

    -- Build X-axis tick label widgets.
    local x_labels = {}
    local x_lbl_h  = 0
    for _, tk in ipairs(x_ticks) do
        local tw = UI.makeColoredText{
            text    = tk.label,
            face    = face_lbl,
            fgcolor = lbl_color,
            padding = 0,
        }
        local sz = tw:getSize()
        if sz.h > x_lbl_h then x_lbl_h = sz.h end
        x_labels[#x_labels + 1] = { t = tk.t, widget = tw, w = sz.w, h = sz.h }
    end

    local y_gap    = SZ(Screen:scaleBySize(6))
    local x_gap    = SZ(Screen:scaleBySize(4))
    local top_pad  = math.max(SZ(Screen:scaleBySize(6)), math.ceil(y_lbl_h / 2))
    local right_pad = SZ(Screen:scaleBySize(6))

    local plot_x = y_gutter + y_gap
    local plot_w = math.max(20, w - plot_x - right_pad)
    local plot_y = top_pad
    local plot_h = math.max(40, total_h - top_pad - x_gap - x_lbl_h)
    local base_y = plot_y + plot_h

    local line_w   = math.max(1.5, SZ(Screen:scaleBySize(2.2)))
    local cmp_w    = math.max(1.2, SZ(Screen:scaleBySize(1.6)))
    local dot_r    = math.max(2.5, SZ(Screen:scaleBySize(3.2)))
    local dash_len = SZ(Screen:scaleBySize(6))
    local gap_len  = SZ(Screen:scaleBySize(4))

    -- Precompute plot-local pixel coordinates for both series.
    local function mapSeries(src)
        local coords = {}
        if not src then return coords end
        for _, p in ipairs(src) do
            local px = plot_x + p.t * plot_w
            local py = base_y - (y_max > 0 and (p.v / y_max) * plot_h or 0)
            coords[#coords + 1] = px
            coords[#coords + 1] = py
        end
        return coords
    end

    local pri_coords = mapSeries(primary_pts)
    local cmp_coords = compare_pts and mapSeries(compare_pts) or nil

    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = base_y + x_gap + x_lbl_h }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y

        local gx0 = x + plot_x
        local gy0 = y + plot_y
        local gx1 = gx0 + plot_w
        local gy1 = y + base_y

        -- 1. Horizontal grid lines & Y-axis labels.
        for i, item in ipairs(y_labels) do
            local ly = math.floor(gy1 - (y_max > 0 and (item.val / y_max) * plot_h or 0) + 0.5)
            local alpha = (i == 1) and BASE_ALPHA or GRID_ALPHA
            AAPaint.fillRect(bb, gx0, ly, plot_w, 1, color, alpha)
            item.widget:paintTo(bb, x + y_gutter - item.w, ly - math.floor(item.h / 2))
        end

        -- 2. Area fill under the primary curve (grouped horizontal spans per integer row
        --    height for minimal FFI overhead on e-ink).
        local pn = #pri_coords
        if pn >= 4 then
            local x_start = math.max(0, math.floor(pri_coords[1] + 0.5))
            local x_end   = math.min(w - 1, math.floor(pri_coords[pn - 1] + 0.5))
            local seg = 1
            local run_x, run_top, run_w = nil, nil, 0

            local function flushRun()
                if run_x and run_w > 0 then
                    local fill_h = gy1 - (y + run_top)
                    if fill_h > 0 then
                        AAPaint.fillRect(bb, x + run_x, y + run_top, run_w, fill_h, color, AREA_ALPHA)
                    end
                end
                run_x, run_top, run_w = nil, nil, 0
            end

            for px = x_start, x_end do
                while seg + 2 < pn - 1 and pri_coords[seg + 2] < px do
                    seg = seg + 2
                end
                local ax, ay = pri_coords[seg], pri_coords[seg + 1]
                local bx, by = pri_coords[seg + 2], pri_coords[seg + 3]
                local top_y
                if bx > ax then
                    local frac = math.max(0, math.min(1, (px - ax) / (bx - ax)))
                    top_y = math.floor(ay + (by - ay) * frac + 0.5)
                else
                    top_y = math.floor(math.min(ay, by) + 0.5)
                end
                top_y = math.max(plot_y, math.min(base_y, top_y))

                if run_top == top_y then
                    run_w = run_w + 1
                else
                    flushRun()
                    run_x, run_top, run_w = px, top_y, 1
                end
            end
            flushRun()
        end

        -- 3. Dashed comparison curve (previous year), drawn underneath primary stroke.
        if cmp_coords and #cmp_coords >= 4 then
            local shifted = {}
            for i = 1, #cmp_coords, 2 do
                shifted[i]     = x + cmp_coords[i]
                shifted[i + 1] = y + cmp_coords[i + 1]
            end
            _strokeDashed(bb, shifted, cmp_w, compare_color, dash_len, gap_len, gx0, gy0 - 2, gx1, gy1 + 2)
        end

        -- 4. Solid primary curve + endpoint dot.
        if pn >= 4 then
            for i = 1, pn - 3, 2 do
                AAPaint.strokeCapsule(
                    bb,
                    x + pri_coords[i],     y + pri_coords[i + 1],
                    x + pri_coords[i + 2], y + pri_coords[i + 3],
                    line_w, color, gx0 - 2, gy0 - 2, gx1 + 2, gy1 + 2
                )
            end
            local ex = x + pri_coords[pn - 1]
            local ey = y + pri_coords[pn]
            local d  = math.floor(dot_r * 2 + 0.5)
            AAPaint.fillPill(bb, math.floor(ex - dot_r + 0.5), math.floor(ey - dot_r + 0.5), d, d, color, 255)
        end

        -- 5. X-axis labels, clamped within widget bounds so outer labels never clip.
        local lx_y = gy1 + x_gap
        for _, item in ipairs(x_labels) do
            local cx = gx0 + math.floor(item.t * plot_w + 0.5)
            local lx = cx - math.floor(item.w / 2)
            lx = math.max(gx0, math.min(gx1 - item.w, lx))
            item.widget:paintTo(bb, lx, lx_y)
        end
    end

    function widget:free()
        for _, item in ipairs(y_labels) do item.widget:free() end
        for _, item in ipairs(x_labels) do item.widget:free() end
    end

    return widget
end

-- Compact line swatch for legends (solid or dashed).
local function _legendSwatch(w, h, color, dashed)
    local sw = Widget:new{ dimen = Geom:new{ w = w, h = h } }
    function sw:getSize() return self.dimen end
    function sw:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local cy = y + math.floor(h / 2)
        local thick = math.max(2, math.floor(h / 4))
        if dashed then
            local dw = math.max(3, math.floor(w * 0.36))
            AAPaint.fillRect(bb, x, cy - math.floor(thick / 2), dw, thick, color, 255)
            AAPaint.fillRect(bb, x + w - dw, cy - math.floor(thick / 2), dw, thick, color, 255)
        else
            AAPaint.fillRect(bb, x, cy - math.floor(thick / 2), w, thick, color, 255)
        end
    end
    return sw
end

--- Builds a compact horizontal legend row for primary + optional comparison series.
function HubCharts.seriesLegend(opts)
    local SZ            = opts.SZ or UI.SZ
    local face          = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION))
    local color         = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    local compare_color = opts.compare_color or SUIStyle.shade(color, 0.55)
    local sw_w          = SZ(Screen:scaleBySize(16))
    local sw_h          = SZ(Screen:scaleBySize(10))
    local gap_sm        = SZ(Screen:scaleBySize(6))
    local gap_lg        = SZ(Screen:scaleBySize(16))

    local row = HorizontalGroup:new{ align = "center",
        _legendSwatch(sw_w, sw_h, color, false),
        HorizontalSpan:new{ width = gap_sm },
        UI.makeColoredText{
            text    = opts.primary_label,
            face    = face,
            fgcolor = SUIStyle.COLOR.text_primary,
            bold    = true,
            padding = 0,
        },
    }

    if opts.compare_label then
        row[#row + 1] = HorizontalSpan:new{ width = gap_lg }
        row[#row + 1] = _legendSwatch(sw_w, sw_h, compare_color, true)
        row[#row + 1] = HorizontalSpan:new{ width = gap_sm }
        row[#row + 1] = UI.makeColoredText{
            text    = opts.compare_label,
            face    = face,
            fgcolor = UI.CLR_TEXT_SUB,
            padding = 0,
        }
    end

    return row
end

-- ---------------------------------------------------------------------------
-- Vertical bar chart with Y-axis and horizontal grid lines
-- ---------------------------------------------------------------------------

local BAR_DIM_ALPHA = 115  -- dimmed alpha for non-highlighted bars
local BAR_RADIUS    = 3    -- max corner radius for bar tops (px)
local MIN_VALUE_H   = 2    -- minimum visible height for a non-zero bar (px)

--- Builds a clean vertical bar chart with rounded Y-axis ticks and horizontal
--- grid lines (matching HubCharts.areaChart visual style).
--- opts:
---   w          number    — full widget width (px)
---   h          number    — total chart height including X-axis labels (px)
---   SZ         fn        — SUIWindow scale function
---   values     number[]  — bar heights
---   labels     string[]  — X-axis labels (one per bar; "" to skip)
---   highlight  number|nil — 1-based bar index drawn at full alpha (nil = all full)
---   color      Blitbuffer color (primary ink)
---   y_fmt      fn(val)->string (optional Y-axis tick formatter)
---   y_steps    number (optional target tick intervals, default 4)
function HubCharts.barChart(opts)
    local SZ        = opts.SZ or UI.SZ
    local w         = opts.w
    local total_h   = opts.h
    local values    = opts.values or {}
    local labels    = opts.labels or {}
    local highlight = opts.highlight
    local color     = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    local lbl_color = UI.CLR_TEXT_SUB
    local y_fmt     = opts.y_fmt or _fmtAxisNum

    local n = #values
    if n == 0 then return nil end

    local face_lbl = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION - 2))

    local peak = 0
    for i = 1, n do
        if values[i] > peak then peak = values[i] end
    end

    local y_max, y_step = _niceScale(peak, opts.y_steps or 4, opts.integer_only)

    -- Y-axis tick label widgets & gutter measurement.
    local y_labels = {}
    local y_gutter = 0
    local y_lbl_h  = 0
    local tick_val = 0
    while tick_val <= y_max + 0.0001 do
        local tw = UI.makeColoredText{
            text    = y_fmt(tick_val),
            face    = face_lbl,
            fgcolor = lbl_color,
            padding = 0,
        }
        local sz = tw:getSize()
        if sz.w > y_gutter then y_gutter = sz.w end
        if sz.h > y_lbl_h then y_lbl_h = sz.h end
        y_labels[#y_labels + 1] = { val = tick_val, widget = tw, w = sz.w, h = sz.h }
        tick_val = tick_val + y_step
    end

    -- X-axis label widgets.
    local x_labels = {}
    local x_lbl_h  = 0
    for i = 1, n do
        local txt = labels[i]
        if txt and txt ~= "" then
            local tw = UI.makeColoredText{
                text    = txt,
                face    = face_lbl,
                fgcolor = lbl_color,
                padding = 0,
            }
            local sz = tw:getSize()
            if sz.h > x_lbl_h then x_lbl_h = sz.h end
            x_labels[i] = { widget = tw, w = sz.w, h = sz.h }
        else
            x_labels[i] = false
        end
    end

    local y_gap     = SZ(Screen:scaleBySize(6))
    local x_gap     = SZ(Screen:scaleBySize(5))
    local top_pad   = math.max(SZ(Screen:scaleBySize(6)), math.ceil(y_lbl_h / 2))
    local right_pad = SZ(Screen:scaleBySize(4))

    local plot_x = y_gutter + y_gap
    local plot_w = math.max(20, w - plot_x - right_pad)
    local plot_y = top_pad
    local plot_h = math.max(40, total_h - top_pad - x_gap - x_lbl_h)
    local base_y = plot_y + plot_h

    -- Bar geometry distributed evenly across plot_w.
    local slot_w = plot_w / n
    local max_bw = SZ(Screen:scaleBySize(opts.max_bar_w or 38))
    local bar_w  = math.max(3, math.min(max_bw, math.floor(slot_w * 0.66)))
    local radius = math.min(BAR_RADIUS, math.floor(bar_w / 2))

    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = base_y + x_gap + x_lbl_h }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y

        local gx0 = x + plot_x
        local gy1 = y + base_y

        -- 1. Horizontal grid lines & Y-axis labels.
        for i, item in ipairs(y_labels) do
            local ly = math.floor(gy1 - (y_max > 0 and (item.val / y_max) * plot_h or 0) + 0.5)
            local alpha = (i == 1) and BASE_ALPHA or GRID_ALPHA
            AAPaint.fillRect(bb, gx0, ly, plot_w, 1, color, alpha)
            item.widget:paintTo(bb, x + y_gutter - item.w, ly - math.floor(item.h / 2))
        end

        -- 2. Vertical bars & X-axis labels.
        local lx_y = gy1 + x_gap
        for i = 1, n do
            local cx = gx0 + (i - 0.5) * slot_w
            local v  = values[i]
            if v and v > 0 and y_max > 0 then
                local bh = math.max(MIN_VALUE_H, math.floor((v / y_max) * plot_h + 0.5))
                if bh > plot_h then bh = plot_h end
                local bx    = math.floor(cx - bar_w / 2 + 0.5)
                local by    = gy1 - bh
                local alpha = (not highlight or i == highlight) and 255 or BAR_DIM_ALPHA
                if radius > 0 and bh >= 2 * radius then
                    if not AAPaint.fillRoundedRect(bb, bx, by, bar_w, bh, radius, color, alpha) then
                        AAPaint.fillRect(bb, bx, by, bar_w, bh, color, alpha)
                    end
                else
                    AAPaint.fillRect(bb, bx, by, bar_w, bh, color, alpha)
                end
            end

            local lbl = x_labels[i]
            if lbl then
                local lx = math.floor(cx - lbl.w / 2 + 0.5)
                lx = math.max(gx0, math.min(gx0 + plot_w - lbl.w, lx))
                lbl.widget:paintTo(bb, lx, lx_y)
            end
        end
    end

    function widget:free()
        for _, item in ipairs(y_labels) do item.widget:free() end
        for _, item in ipairs(x_labels) do
            if item then item.widget:free() end
        end
    end

    return widget
end

-- ---------------------------------------------------------------------------
-- Uniform full-page chart card (Stats-sized title + fixed plot/footer layout)
-- ---------------------------------------------------------------------------

--- Computes the shared inner dimensions for a full-page chart card so every
--- chart page has the exact same card height, title size and plot area height.
--- Returns { card_w, card_h, content_w, plot_h, footer_h, pad, radius, border }.
function HubCharts.chartCardMetrics(inner_w, body_h, SZ)
    SZ = SZ or UI.SZ
    local border     = SUIStyle.BORDER_SZ
    local pad        = SZ(Screen:scaleBySize(12))
    local radius     = SZ(Screen:scaleBySize(10))
    local top_gap    = SZ(Screen:scaleBySize(8))
    local bot_gap    = SZ(Screen:scaleBySize(4))
    local title_gap  = SZ(Screen:scaleBySize(12))
    local footer_gap = SZ(Screen:scaleBySize(10))

    -- Match SUIWindow.TitleRow height (26px icon / FS_TITLE bold).
    local title_face = Font:getFace(SUIStyle.FACE_BOLD, SZ(SUIStyle.FS_TITLE))
    local title_h    = math.max(SZ(Screen:scaleBySize(26)), SUIStyle.faceHeight(title_face))

    -- Reserve a uniform footer band tall enough for a legend + 2 caption lines,
    -- keeping the X-axis baseline locked in place across all chart pages.
    local cap_face   = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
    local footer_h   = SZ(Screen:scaleBySize(16)) + 2 * SUIStyle.faceHeight(cap_face) + SZ(Screen:scaleBySize(6))

    local card_h     = math.max(SZ(Screen:scaleBySize(240)), body_h - top_gap - bot_gap)
    local inner_h    = card_h - 2 * (border + pad)
    local plot_h     = math.max(SZ(Screen:scaleBySize(120)), inner_h - title_h - title_gap - footer_gap - footer_h)
    local content_w  = inner_w - 2 * (border + pad)

    return {
        card_w     = inner_w,
        card_h     = card_h,
        content_w  = content_w,
        plot_h     = plot_h,
        footer_h   = footer_h,
        top_gap    = top_gap,
        title_gap  = title_gap,
        footer_gap = footer_gap,
        pad        = pad,
        radius     = radius,
        border     = border,
    }
end

--- Wraps a chart widget and optional footer into a uniform full-page rounded
--- card whose title matches the Stats window title (SUIWindow.TitleRow).
--- opts: { metrics, SZ, title, icon, chart, footer }
function HubCharts.chartCard(opts)
    local m         = opts.metrics
    local SUIWindow = require("engines/sui_window")

    local title_row = SUIWindow.TitleRow{
        width = m.content_w,
        icon  = opts.icon,
        title = opts.title,
    }

    local body = VerticalGroup:new{
        align = "left",
        title_row,
        VerticalSpan:new{ width = m.title_gap },
        opts.chart,
    }

    if opts.footer then
        body[#body + 1] = VerticalSpan:new{ width = m.footer_gap }
        body[#body + 1] = opts.footer
    end

    return RoundedFrame:new{
        bordersize = m.border,
        color      = SUIStyle.COLOR.gray,
        radius     = m.radius,
        padding    = m.pad,
        width      = m.card_w,
        height     = m.card_h,
        body,
    }
end

return HubCharts
