-- sui_stats_hub_charts.lua — Simple UI
-- Custom e-ink chart widgets for the isolated Stats Hub.
-- Draws directly onto the KOReader blitbuffer via AAPaint so charts stay
-- crisp at 167 DPI, adapt to themes/accent/night mode and allocate no large
-- intermediate image buffers.

local AAPaint         = require("infra/sui_aa_paint")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device          = require("device")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local LineWidget      = require("ui/widget/linewidget")
local RightContainer  = require("ui/widget/container/rightcontainer")
local RoundedFrame    = require("infra/sui_backdrop").RoundedFrame
local SUIStyle        = require("features/sui_style")
local Text            = require("infra/sui_text")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local UI              = require("infra/sui_core")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Widget          = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen          = Device.screen
local _               = require("infra/sui_i18n").translate
local N_              = require("infra/sui_i18n").ngettext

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

-- Computes a clean human-readable scale for values expressed in minutes
-- (steps from 0.5m / 1m / 2m up to 5m, 10m, 15m, 30m, 1h, 1.5h, 2h, ...).
local function _niceMinutesScale(max_mins)
    if not max_mins or max_mins <= 0 then return 60, 15 end
    local candidates = { 0.5, 1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 240, 360 }
    for _, step in ipairs(candidates) do
        local top = math.ceil(max_mins / step) * step
        if top / step <= 5 then
            return top, step
        end
    end
    local step = 60 * math.ceil((max_mins / 4) / 60)
    return math.ceil(max_mins / step) * step, step
end

-- Formats a minute tick nicely: 0 -> "0", 0.5 -> "30s", 3 -> "3m", 60 -> "1h", 90 -> "1.5h".
function HubCharts.fmtMinutesTick(mins)
    if not mins or mins <= 0 then return "0" end
    if mins < 1 then
        return string.format("%ds", math.floor(mins * 60 + 0.5))
    end
    if mins < 60 then
        if math.abs(mins - math.floor(mins + 0.5)) < 0.05 then
            return string.format("%dm", math.floor(mins + 0.5))
        end
        return string.format("%.1fm", mins)
    end
    local h = mins / 60
    if math.abs(h - math.floor(h + 0.5)) < 0.05 then
        return string.format("%dh", math.floor(h + 0.5))
    end
    return string.format("%.1fh", h)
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

-- Builds Y-axis tick TextWidgets from 0..y_max by y_step; returns labels,
-- consistent gutter width (at least `min_gutter`) and uniform line height.
local function _buildYAxisTicks(y_max, y_step, y_fmt, face, lbl_color, min_gutter)
    local y_labels = {}
    local y_gutter = min_gutter or 0
    local y_lbl_h  = SUIStyle.faceHeight(face)
    local tick_val = 0
    while tick_val <= y_max + 0.0001 do
        local tw = UI.makeColoredText{
            text    = y_fmt(tick_val),
            face    = face,
            fgcolor = lbl_color,
            padding = 0,
        }
        local sz = tw:getSize()
        if sz.w > y_gutter then y_gutter = sz.w end
        y_labels[#y_labels + 1] = { val = tick_val, widget = tw, w = sz.w, h = sz.h }
        tick_val = tick_val + y_step
    end
    return y_labels, y_gutter, y_lbl_h
end

-- Paints horizontal grid lines (baseline stronger) and right-aligned Y-axis labels.
local function _paintYAxisGrid(bb, y_labels, y_max, x, gx0, gy1, plot_w, plot_h, y_gutter, color)
    for i, item in ipairs(y_labels) do
        local ly = math.floor(gy1 - (y_max > 0 and (item.val / y_max) * plot_h or 0) + 0.5)
        local alpha = (i == 1) and BASE_ALPHA or GRID_ALPHA
        AAPaint.fillRect(bb, gx0, ly, plot_w, 1, color, alpha)
        item.widget:paintTo(bb, x + y_gutter - item.w, ly - math.floor(item.h / 2))
    end
end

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
    local min_gutter = SZ(Screen:scaleBySize(32))
    local y_labels, y_gutter, y_lbl_h = _buildYAxisTicks(y_max, y_step, _fmtAxisNum, face_lbl, lbl_color, min_gutter)

    -- Build X-axis tick label widgets.
    local x_labels = {}
    local x_lbl_h  = SUIStyle.faceHeight(face_lbl)
    for _, tk in ipairs(x_ticks) do
        local tw = UI.makeColoredText{
            text    = tk.label,
            face    = face_lbl,
            fgcolor = lbl_color,
            padding = 0,
        }
        local sz = tw:getSize()
        x_labels[#x_labels + 1] = { t = tk.t, widget = tw, w = sz.w, h = sz.h }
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
        _paintYAxisGrid(bb, y_labels, y_max, x, gx0, gy1, plot_w, plot_h, y_gutter, color)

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

        -- 4. Solid primary curve + endpoint dot (also handles a single-day point).
        if pn >= 2 then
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
--- Supports single bars (`values`) or paired comparison bars (`values` + `ghost`,
--- where `ghost` is drawn as a lighter twin immediately to the left of each bar).
--- opts:
---   w            number    — full widget width (px)
---   h            number    — total chart height including X-axis labels (px)
---   SZ           fn        — SUIWindow scale function
---   values       number[]  — primary bar heights
---   ghost        number[]|nil — optional comparison bar heights (left twin)
---   labels       string[]  — X-axis labels (one per slot; "" to skip)
---   highlight    number|nil — 1-based bar index drawn at full alpha (nil = all full)
---   color        Blitbuffer color (primary ink)
---   y_fmt        fn(val)->string (optional Y-axis tick formatter)
---   y_steps      number (optional target tick intervals, default 4)
---   integer_only bool (optional: force whole integer Y ticks)
---   minutes_axis bool (optional: use human time ticks 15m/30m/1h/1.5h)
function HubCharts.barChart(opts)
    local SZ        = opts.SZ or UI.SZ
    local w         = opts.w
    local total_h   = opts.h
    local values    = opts.values or {}
    local ghost     = opts.ghost
    local labels    = opts.labels or {}
    local highlight = opts.highlight
    local color     = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    local lbl_color = UI.CLR_TEXT_SUB
    local y_fmt     = opts.y_fmt or (opts.minutes_axis and HubCharts.fmtMinutesTick or _fmtAxisNum)

    local n = #values
    if n == 0 then return nil end

    local face_lbl = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION - 2))

    local peak = 0
    for i = 1, n do
        if values[i] > peak then peak = values[i] end
        if ghost and ghost[i] and ghost[i] > peak then peak = ghost[i] end
    end

    local y_max, y_step
    if opts.minutes_axis then
        y_max, y_step = _niceMinutesScale(peak)
    else
        y_max, y_step = _niceScale(peak, opts.y_steps or 4, opts.integer_only)
    end

    local min_gutter = SZ(Screen:scaleBySize(32))
    local y_labels, y_gutter, y_lbl_h = _buildYAxisTicks(y_max, y_step, y_fmt, face_lbl, lbl_color, min_gutter)

    -- X-axis label widgets.
    local x_labels = {}
    local x_lbl_h  = SUIStyle.faceHeight(face_lbl)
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
    local slot_w   = plot_w / n
    local pair_gap = ghost and math.max(2, SZ(Screen:scaleBySize(3))) or 0
    local max_bw   = SZ(Screen:scaleBySize(opts.max_bar_w or (ghost and 22 or 38)))
    local bar_w
    if ghost then
        bar_w = math.max(3, math.min(max_bw, math.floor((slot_w * 0.72 - pair_gap) / 2)))
    else
        bar_w = math.max(3, math.min(max_bw, math.floor(slot_w * 0.66)))
    end
    local radius = math.min(BAR_RADIUS, math.floor(bar_w / 2))

    local function drawBar(bb, bx, gy1, val, alpha)
        if not val or val <= 0 or y_max <= 0 then return end
        local bh = math.max(MIN_VALUE_H, math.floor((val / y_max) * plot_h + 0.5))
        if bh > plot_h then bh = plot_h end
        local by = gy1 - bh
        if radius > 0 and bh >= 2 * radius then
            if not AAPaint.fillRoundedRect(bb, bx, by, bar_w, bh, radius, color, alpha) then
                AAPaint.fillRect(bb, bx, by, bar_w, bh, color, alpha)
            end
        else
            AAPaint.fillRect(bb, bx, by, bar_w, bh, color, alpha)
        end
    end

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
        _paintYAxisGrid(bb, y_labels, y_max, x, gx0, gy1, plot_w, plot_h, y_gutter, color)

        -- 2. Vertical bars (single or paired) & X-axis labels.
        local lx_y = gy1 + x_gap
        local pair_w = ghost and (2 * bar_w + pair_gap) or bar_w
        for i = 1, n do
            local cx = gx0 + (i - 0.5) * slot_w
            if ghost then
                local left_x = math.floor(cx - pair_w / 2 + 0.5)
                drawBar(bb, left_x, gy1, ghost[i], 90)
                drawBar(bb, left_x + bar_w + pair_gap, gy1, values[i], 255)
            else
                local bx    = math.floor(cx - bar_w / 2 + 0.5)
                local alpha = (not highlight or i == highlight) and 255 or BAR_DIM_ALPHA
                drawBar(bb, bx, gy1, values[i], alpha)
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

--- Builds a compact horizontal swatch legend for paired bar charts:
---   ■ Primary label    □ Ghost label
function HubCharts.barPairLegend(opts)
    local SZ     = opts.SZ or UI.SZ
    local color  = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    local face   = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION))
    local sw_sz  = SZ(Screen:scaleBySize(10))
    local sw_r   = SZ(Screen:scaleBySize(2))
    local gap_sm = SZ(Screen:scaleBySize(6))
    local gap_lg = SZ(Screen:scaleBySize(16))

    local function boxSwatch(alpha)
        local sw = Widget:new{ dimen = Geom:new{ w = sw_sz, h = sw_sz } }
        function sw:getSize() return self.dimen end
        function sw:paintTo(bb, x, y)
            self.dimen.x, self.dimen.y = x, y
            if not AAPaint.fillRoundedRect(bb, x, y, sw_sz, sw_sz, sw_r, color, alpha) then
                AAPaint.fillRect(bb, x, y, sw_sz, sw_sz, color, alpha)
            end
        end
        return sw
    end

    return HorizontalGroup:new{
        align = "center",
        boxSwatch(255),
        HorizontalSpan:new{ width = gap_sm },
        UI.makeColoredText{
            text    = opts.primary_label,
            face    = face,
            fgcolor = SUIStyle.COLOR.text_primary,
            bold    = true,
            padding = 0,
        },
        HorizontalSpan:new{ width = gap_lg },
        boxSwatch(90),
        HorizontalSpan:new{ width = gap_sm },
        UI.makeColoredText{
            text    = opts.ghost_label,
            face    = face,
            fgcolor = UI.CLR_TEXT_SUB,
            padding = 0,
        },
    }
end

-- ---------------------------------------------------------------------------
-- Uniform full-page chart card (Stats-sized title + fixed plot/footer layout)
-- ---------------------------------------------------------------------------

--- Computes the shared inner dimensions for a full-page chart card so every
--- chart page has the exact same card height, title size and plot area height.
--- opts (optional): { top_gap = px, compact_footer = bool }
--- Returns { card_w, card_h, content_w, plot_h, footer_h, pad, radius, border }.
function HubCharts.chartCardMetrics(inner_w, body_h, SZ, opts)
    SZ   = SZ or UI.SZ
    opts = opts or {}
    local border     = SUIStyle.BORDER_SZ
    local pad        = SZ(Screen:scaleBySize(12))
    local radius     = SZ(Screen:scaleBySize(10))
    local top_gap    = opts.top_gap ~= nil and opts.top_gap or SZ(Screen:scaleBySize(8))
    local bot_gap    = SZ(Screen:scaleBySize(4))
    local title_gap  = SZ(Screen:scaleBySize(12))
    local footer_gap = SZ(Screen:scaleBySize(10))

    -- Match SUIWindow.TitleRow height (26px icon / FS_TITLE bold).
    local title_face = Font:getFace(SUIStyle.FACE_BOLD, SZ(SUIStyle.FS_TITLE))
    local title_h    = math.max(SZ(Screen:scaleBySize(26)), SUIStyle.faceHeight(title_face))

    -- Reserve a uniform footer band (legend + 2 lines by default; 1 line when compact; 0 when no_footer).
    local cap_face = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
    local footer_h
    if opts.no_footer then
        footer_h   = 0
        footer_gap = 0
    elseif opts.compact_footer then
        footer_h = SUIStyle.faceHeight(cap_face) + SZ(Screen:scaleBySize(2))
    else
        footer_h = SZ(Screen:scaleBySize(16)) + 2 * SUIStyle.faceHeight(cap_face) + SZ(Screen:scaleBySize(6))
    end

    local card_h    = math.max(SZ(Screen:scaleBySize(180)), body_h - top_gap - bot_gap)
    local inner_h   = card_h - 2 * (border + pad)
    local plot_h    = math.max(SZ(Screen:scaleBySize(90)), inner_h - title_h - title_gap - footer_gap - footer_h)
    local content_w = inner_w - 2 * (border + pad)

    return {
        card_w     = inner_w,
        card_h     = card_h,
        inner_h    = inner_h,
        title_h    = title_h,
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
--- Content is strictly top-anchored with a fixed-height title band so titles,
--- Y-axes, and baselines stay pixel-aligned when paging across charts.
--- opts: { metrics, SZ, title, icon, chart, footer }
function HubCharts.chartCard(opts)
    local m         = opts.metrics
    local SUIWindow = require("engines/sui_window")

    local title_row = LeftContainer:new{
        dimen = Geom:new{ w = m.content_w, h = m.title_h },
        SUIWindow.TitleRow{
            width = m.content_w,
            icon  = opts.icon,
            title = opts.title,
        },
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

    -- Pad remaining vertical space at the bottom so RoundedFrame never
    -- vertically centres shorter footers and shifts the title/chart down.
    -- Wrap in a fresh VerticalGroup instead of mutating `body` after getSize()
    -- (mutating a measured VerticalGroup leaves its cached _offsets short).
    local used_h = body:getSize().h
    local content = body
    if m.inner_h and used_h < m.inner_h then
        content = VerticalGroup:new{
            align = "left",
            body,
            VerticalSpan:new{ width = m.inner_h - used_h },
        }
    end

    return RoundedFrame:new{
        bordersize = m.border,
        color      = SUIStyle.COLOR.gray,
        radius     = m.radius,
        padding    = m.pad,
        width      = m.card_w,
        height     = m.card_h,
        content,
    }
end

-- ---------------------------------------------------------------------------
-- Horizontal proportional share bar + ordered language breakdown (Languages)
-- ---------------------------------------------------------------------------

local SHARE_ALPHAS   = { 255, 170, 115, 78, 52, 38 }
local UNKNOWN_ALPHA  = 24
local UNKNOWN_BORDER = 150

-- Computes pixel widths for proportional horizontal segments, guaranteeing a
-- minimum visible width per non-zero segment and filling `total_w` cleanly.
local function _shareWidths(items, total_w, gap, min_seg)
    local sum, active = 0, 0
    for _, it in ipairs(items) do
        if it.count > 0 then
            sum    = sum + it.count
            active = active + 1
        end
    end
    if sum <= 0 or active == 0 then return {} end

    local usable = math.max(active * min_seg, total_w - (active - 1) * gap)
    local widths, used, widest_idx = {}, 0, 1
    for i, it in ipairs(items) do
        if it.count > 0 then
            local sw = math.max(min_seg, math.floor((it.count / sum) * usable + 0.5))
            widths[i] = sw
            used      = used + sw
            if sw > (widths[widest_idx] or 0) then widest_idx = i end
        else
            widths[i] = 0
        end
    end
    -- Absorb any rounding delta into the widest segment so the bar fits exact total_w.
    widths[widest_idx] = math.max(min_seg, widths[widest_idx] + (usable - used))
    return widths
end

local function _paintSwatchRect(bb, x, y, w, h, radius, color, alpha, outlined)
    if radius > 0 and w >= 2 * radius and h >= 2 * radius then
        if not AAPaint.fillRoundedRect(bb, x, y, w, h, radius, color, alpha) then
            AAPaint.fillRect(bb, x, y, w, h, color, alpha)
        end
        if outlined then
            local border_clr = SUIStyle.shade(color, UNKNOWN_BORDER / 255)
            if not AAPaint.strokeRoundedRect(bb, x, y, w, h, radius, 1, border_clr) then
                bb:paintBorder(x, y, w, h, 1, border_clr)
            end
        end
    else
        AAPaint.fillRect(bb, x, y, w, h, color, alpha)
        if outlined then
            bb:paintBorder(x, y, w, h, 1, SUIStyle.shade(color, UNKNOWN_BORDER / 255))
        end
    end
end

--- Builds a horizontal proportional share bar + clean ordered list of items
--- fitted inside `w x h` (for HubCharts.chartCard).
--- opts: { w, h, SZ, items = { { label, count, pct, is_unknown }, ... }, color }
function HubCharts.languageBreakdown(opts)
    local SZ    = opts.SZ or UI.SZ
    local w     = opts.w
    local h     = opts.h
    local items = opts.items or {}
    local color = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    if #items == 0 then return nil end

    local bar_h   = SZ(Screen:scaleBySize(32))
    local bar_gap = math.max(2, SZ(Screen:scaleBySize(3)))
    local bar_r   = SZ(Screen:scaleBySize(6))
    local min_seg = SZ(Screen:scaleBySize(8))
    local widths  = _shareWidths(items, w, bar_gap, min_seg)

    -- Resolve alpha & outlined style per item.
    local styles = {}
    local known_i = 0
    for i, it in ipairs(items) do
        if it.is_unknown then
            styles[i] = { alpha = UNKNOWN_ALPHA, outlined = true }
        else
            known_i = known_i + 1
            styles[i] = {
                alpha    = SHARE_ALPHAS[known_i] or SHARE_ALPHAS[#SHARE_ALPHAS],
                outlined = false,
            }
        end
    end

    -- 1. Horizontal proportional bar widget.
    local bar = Widget:new{ dimen = Geom:new{ w = w, h = bar_h } }
    function bar:getSize() return self.dimen end
    function bar:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local sx = x
        for i, sw in ipairs(widths) do
            if sw > 0 then
                local st = styles[i]
                _paintSwatchRect(bb, sx, y, sw, bar_h, math.min(bar_r, math.floor(sw / 2)),
                    color, st.alpha, st.outlined)
                sx = sx + sw + bar_gap
            end
        end
    end

    -- 2. Ordered legend list underneath the bar.
    local face_name = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_BODY))
    local face_val  = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
    local sw_sz     = SZ(Screen:scaleBySize(14))
    local sw_r      = SZ(Screen:scaleBySize(4))
    local row_gap   = SZ(Screen:scaleBySize(10))
    local top_gap   = SZ(Screen:scaleBySize(18))

    local list_avail = math.max(40, h - bar_h - top_gap)
    local row_h      = math.min(SZ(Screen:scaleBySize(46)), math.max(SZ(Screen:scaleBySize(30)),
        math.floor(list_avail / math.max(1, #items))))

    local rows = VerticalGroup:new{ align = "left" }
    for i, it in ipairs(items) do
        if i > 1 then
            rows[#rows + 1] = LineWidget:new{
                dimen      = Geom:new{ w = w, h = SUIStyle.BORDER_SZ },
                background = SUIStyle.COLOR.gray,
            }
        end

        local st = styles[i]
        local swatch = Widget:new{ dimen = Geom:new{ w = sw_sz, h = sw_sz } }
        function swatch:getSize() return self.dimen end
        function swatch:paintTo(bb, x, y)
            self.dimen.x, self.dimen.y = x, y
            _paintSwatchRect(bb, x, y, sw_sz, sw_sz, sw_r, color, st.alpha, st.outlined)
        end

        local books_str = string.format(N_("%d book", "%d books", it.count), it.count)
        local right_str = string.format("%s · %d%%", books_str, it.pct)
        local right_tw  = UI.makeColoredText{
            text    = right_str,
            face    = face_val,
            fgcolor = it.is_unknown and UI.CLR_TEXT_SUB or SUIStyle.COLOR.text_primary,
            padding = 0,
        }
        local right_w = right_tw:getSize().w
        local name_w  = math.max(20, w - sw_sz - row_gap * 2 - right_w)
        local name_tw = UI.makeColoredText{
            text                   = it.label,
            face                   = face_name,
            fgcolor                = it.is_unknown and UI.CLR_TEXT_SUB or SUIStyle.COLOR.text_primary,
            bold                   = not it.is_unknown,
            max_width              = name_w,
            truncate_with_ellipsis = true,
            padding                = 0,
        }

        rows[#rows + 1] = HorizontalGroup:new{
            align = "center",
            swatch,
            HorizontalSpan:new{ width = row_gap },
            LeftContainer:new{
                dimen = Geom:new{ w = name_w + row_gap, h = row_h },
                name_tw,
            },
            RightContainer:new{
                dimen = Geom:new{ w = right_w, h = row_h },
                right_tw,
            },
        }
    end

    local content = VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = SZ(Screen:scaleBySize(4)) },
        bar,
        VerticalSpan:new{ width = top_gap },
        rows,
    }

    -- Pin total widget height to exact `h` so footer stays locked at the same Y
    -- as all other full-page charts.
    local container = WidgetContainer:new{
        dimen = Geom:new{ w = w, h = h },
        [1]   = content,
    }
    function container:getSize() return self.dimen end
    function container:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        content:paintTo(bb, x, y)
    end
    return container
end

-- ---------------------------------------------------------------------------
-- 3x4 Yearly Reading Calendar (Kograph-style dot grid with double-ring peak)
-- ---------------------------------------------------------------------------

local CAL_LEVEL_ALPHA = { [0] = 32, 85, 140, 195, 255 }

local function _paintBestDot(bb, cx, cy, dot_d, ring_pad, ring_t, color)
    local ring_d = dot_d + 2 * ring_pad
    local rx     = math.floor(cx - ring_d / 2 + 0.5)
    local ry     = math.floor(cy - ring_d / 2 + 0.5)
    local rr     = math.floor(ring_d / 2)
    if not AAPaint.strokeRoundedRect(bb, rx, ry, ring_d, ring_d, rr, ring_t, color) then
        bb:paintBorder(rx, ry, ring_d, ring_d, ring_t, color)
    end
    local inner_d = math.max(4, dot_d - 2)
    local ix      = math.floor(cx - inner_d / 2 + 0.5)
    local iy      = math.floor(cy - inner_d / 2 + 0.5)
    AAPaint.fillPill(bb, ix, iy, inner_d, inner_d, color, 255)
end

--- Builds a 3-row x 4-column yearly dot calendar fitted inside `w x h`.
--- opts: { w, h, SZ, months = array[1..12], color }
function HubCharts.yearlyCalendar(opts)
    local SZ     = opts.SZ or UI.SZ
    local w      = opts.w
    local h      = opts.h
    local months = opts.months or {}
    local color  = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    if #months ~= 12 then return nil end

    local COLS, ROWS = 4, 3
    local face_m     = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION - 1))
    local ring_pad   = math.max(2, SZ(Screen:scaleBySize(2)))
    local ring_t     = math.max(1, math.floor(SZ(Screen:scaleBySize(1.5)) + 0.5))

    -- Build month title widgets and find tallest label.
    local m_labels = {}
    local title_h  = 0
    for i = 1, 12 do
        local tw = UI.makeColoredText{
            text    = months[i].label,
            face    = face_m,
            fgcolor = SUIStyle.COLOR.text_primary,
            bold    = true,
            padding = 0,
        }
        local sz = tw:getSize()
        if sz.h > title_h then title_h = sz.h end
        m_labels[i] = { widget = tw, w = sz.w, h = sz.h }
    end

    local col_gap   = SZ(Screen:scaleBySize(12))
    local row_gap   = SZ(Screen:scaleBySize(12))
    local title_gap = SZ(Screen:scaleBySize(5))

    local cell_w = math.floor((w - (COLS - 1) * col_gap) / COLS)
    local cell_h = math.floor((h - (ROWS - 1) * row_gap) / ROWS)
    local grid_w = cell_w - 2 * ring_pad
    local grid_h = cell_h - title_h - title_gap - 2 * ring_pad

    -- Choose the largest square dot diameter + gap that fits 7x6 inside each month cell.
    local dot_d, dot_gap = 5, 2
    local max_dot = math.min(SZ(Screen:scaleBySize(14)), math.floor(grid_w / 7), math.floor(grid_h / 6))
    for d = max_dot, 5, -1 do
        local g = math.max(2, math.floor(d * 0.34))
        if 7 * d + 6 * g <= grid_w and 6 * d + 5 * g <= grid_h then
            dot_d, dot_gap = d, g
            break
        end
    end

    local month_grid_w = 7 * dot_d + 6 * dot_gap
    local month_grid_h = 6 * dot_d + 5 * dot_gap
    local block_h      = title_h + title_gap + month_grid_h + 2 * ring_pad
    local stride       = dot_d + dot_gap

    local total_grid_w = COLS * cell_w + (COLS - 1) * col_gap
    local total_grid_h = ROWS * block_h + (ROWS - 1) * row_gap
    local pad_x        = math.floor((w - total_grid_w) / 2)
    local pad_y        = math.max(0, math.floor((h - total_grid_h) / 2))

    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = h }

    function widget:getSize() return self.dimen end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y

        for idx = 1, 12 do
            local r = math.floor((idx - 1) / COLS)
            local c = (idx - 1) % COLS
            local bx = x + pad_x + c * (cell_w + col_gap)
            local by = y + pad_y + r * (block_h + row_gap)

            local lbl = m_labels[idx]
            local gx0 = bx + math.floor((cell_w - month_grid_w) / 2)
            local gy0 = by + title_h + title_gap + ring_pad

            -- Center month label over the 7-column dot grid.
            local lx = gx0 + math.floor((month_grid_w - lbl.w) / 2)
            lbl.widget:paintTo(bb, lx, by)

            local m = months[idx]
            local offset = m.first_wd - 1 -- 0=Mon..6=Sun
            for d = 1, m.days_in_month do
                local pos = offset + d - 1
                local wd  = pos % 7
                local wk  = math.floor(pos / 7)
                local dx  = gx0 + wd * stride
                local dy  = gy0 + wk * stride
                if m.best_day == d then
                    _paintBestDot(bb, dx + dot_d / 2, dy + dot_d / 2, dot_d, ring_pad, ring_t, color)
                else
                    local lvl = m.levels[d] or 0
                    AAPaint.fillPill(bb, dx, dy, dot_d, dot_d, color, CAL_LEVEL_ALPHA[lvl] or CAL_LEVEL_ALPHA[0])
                end
            end
        end
    end

    function widget:free()
        for _, lbl in ipairs(m_labels) do lbl.widget:free() end
    end

    return widget
end

--- Builds a compact visual legend for the yearly reading calendar:
---   Less  ○ ◔ ◑ ●  More     ◎ Best day
function HubCharts.calendarLegend(opts)
    local SZ        = opts.SZ or UI.SZ
    local color     = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    local face      = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION))
    local dot_d     = math.max(7, SZ(Screen:scaleBySize(9)))
    local gap_dot   = SZ(Screen:scaleBySize(4))
    local gap_lbl   = SZ(Screen:scaleBySize(6))
    local ring_pad  = math.max(2, SZ(Screen:scaleBySize(2)))
    local ring_t    = math.max(1, math.floor(SZ(Screen:scaleBySize(1.5)) + 0.5))

    local dots_w = 5 * dot_d + 4 * gap_dot
    local dots = Widget:new{ dimen = Geom:new{ w = dots_w, h = dot_d } }
    function dots:getSize() return self.dimen end
    function dots:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        for lvl = 0, 4 do
            local dx = x + lvl * (dot_d + gap_dot)
            AAPaint.fillPill(bb, dx, y, dot_d, dot_d, color, CAL_LEVEL_ALPHA[lvl])
        end
    end

    local row = HorizontalGroup:new{
        align = "center",
        UI.makeColoredText{ text = _("Less"), face = face, fgcolor = UI.CLR_TEXT_SUB, padding = 0 },
        HorizontalSpan:new{ width = gap_lbl },
        dots,
        HorizontalSpan:new{ width = gap_lbl },
        UI.makeColoredText{ text = _("More"), face = face, fgcolor = UI.CLR_TEXT_SUB, padding = 0 },
    }

    if opts.show_best then
        local best_box = dot_d + 2 * ring_pad
        local best_dot = Widget:new{ dimen = Geom:new{ w = best_box, h = best_box } }
        function best_dot:getSize() return self.dimen end
        function best_dot:paintTo(bb, x, y)
            self.dimen.x, self.dimen.y = x, y
            _paintBestDot(bb, x + best_box / 2, y + best_box / 2, dot_d, ring_pad, ring_t, color)
        end
        row[#row + 1] = HorizontalSpan:new{ width = SZ(Screen:scaleBySize(18)) }
        row[#row + 1] = best_dot
        row[#row + 1] = HorizontalSpan:new{ width = gap_lbl }
        row[#row + 1] = UI.makeColoredText{
            text    = _("Best day"),
            face    = face,
            fgcolor = UI.CLR_TEXT_SUB,
            padding = 0,
        }
    end

    return row
end

-- ---------------------------------------------------------------------------
-- Ranked horizontal bar chart (Author Nationalities)
-- ---------------------------------------------------------------------------

--- Builds a ranked horizontal bar chart fitted inside `w x h`:
---   Label (left) | rounded horizontal bar | integer count (right)
--- Top non-unknown bar is drawn in full ink; others in medium ink; unknown
--- items get the faint outlined style matching Languages.
--- opts: { w, h, SZ, items = { { label, count, is_unknown }, ... }, color }
function HubCharts.horizontalBars(opts)
    local SZ    = opts.SZ or UI.SZ
    local w     = opts.w
    local h     = opts.h
    local items = opts.items or {}
    local color = opts.color or SUIStyle.accent(SUIStyle.COLOR.text_primary)
    local n     = #items
    if n == 0 then return nil end

    local face_lbl = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))
    local face_val = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))

    local peak = 1
    local max_lbl_w, max_val_w = 0, 0
    local max_lbl_cap = math.floor(w * 0.36)

    for i, it in ipairs(items) do
        if it.count > peak then peak = it.count end
        local lw = UI.makeColoredText{
            text    = it.label,
            face    = face_lbl,
            fgcolor = SUIStyle.COLOR.text_primary,
            bold    = (i == 1 and not it.is_unknown),
            padding = 0,
        }
        local vw = UI.makeColoredText{
            text    = tostring(it.count),
            face    = face_val,
            fgcolor = SUIStyle.COLOR.text_primary,
            bold    = true,
            padding = 0,
        }
        local lsz, vsz = lw:getSize(), vw:getSize()
        if lsz.w > max_lbl_w then max_lbl_w = lsz.w end
        if vsz.w > max_val_w then max_val_w = vsz.w end
        lw:free()
        vw:free()
    end

    local lbl_w   = math.min(max_lbl_w, max_lbl_cap)
    local val_w   = max_val_w
    local gap_l   = SZ(Screen:scaleBySize(10))
    local gap_r   = SZ(Screen:scaleBySize(10))
    local bar_max = math.max(30, w - lbl_w - gap_l - gap_r - val_w)

    local row_gap = SZ(Screen:scaleBySize(8))
    local row_h   = math.min(
        SZ(Screen:scaleBySize(38)),
        math.max(SZ(Screen:scaleBySize(22)), math.floor((h - (n - 1) * row_gap) / n))
    )
    local bar_h   = math.max(SZ(Screen:scaleBySize(12)), math.min(SZ(Screen:scaleBySize(20)), math.floor(row_h * 0.58)))
    local bar_r   = math.min(SZ(Screen:scaleBySize(5)), math.floor(bar_h / 2))
    local min_bw  = SZ(Screen:scaleBySize(6))

    local rows = VerticalGroup:new{ align = "left" }
    for i, it in ipairs(items) do
        if i > 1 then
            rows[#rows + 1] = VerticalSpan:new{ width = row_gap }
        end

        local is_top = (i == 1 and not it.is_unknown)
        local lbl_tw = UI.makeColoredText{
            text                   = it.label,
            face                   = face_lbl,
            fgcolor                = it.is_unknown and UI.CLR_TEXT_SUB or SUIStyle.COLOR.text_primary,
            bold                   = is_top,
            max_width              = lbl_w,
            truncate_with_ellipsis = true,
            padding                = 0,
        }

        local bw = it.count > 0 and math.max(min_bw, math.floor((it.count / peak) * bar_max + 0.5)) or 0
        local alpha    = it.is_unknown and UNKNOWN_ALPHA or (is_top and 255 or 150)
        local outlined = it.is_unknown == true

        local bar_wgt = Widget:new{ dimen = Geom:new{ w = bar_max, h = row_h } }
        function bar_wgt:getSize() return self.dimen end
        function bar_wgt:paintTo(bb, x, y)
            self.dimen.x, self.dimen.y = x, y
            if bw > 0 then
                local by = y + math.floor((row_h - bar_h) / 2)
                _paintSwatchRect(bb, x, by, bw, bar_h, math.min(bar_r, math.floor(bw / 2)),
                    color, alpha, outlined)
            end
        end

        local val_tw = UI.makeColoredText{
            text    = tostring(it.count),
            face    = face_val,
            fgcolor = it.is_unknown and UI.CLR_TEXT_SUB or SUIStyle.COLOR.text_primary,
            bold    = not it.is_unknown,
            padding = 0,
        }

        rows[#rows + 1] = HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = lbl_w, h = row_h },
                lbl_tw,
            },
            HorizontalSpan:new{ width = gap_l },
            bar_wgt,
            HorizontalSpan:new{ width = gap_r },
            RightContainer:new{
                dimen = Geom:new{ w = val_w, h = row_h },
                val_tw,
            },
        }
    end

    local container = WidgetContainer:new{
        dimen = Geom:new{ w = w, h = h },
        [1]   = rows,
    }
    function container:getSize() return self.dimen end
    function container:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        rows:paintTo(bb, x, y)
    end
    return container
end

-- ---------------------------------------------------------------------------
-- "A Year Ago" card body (1 book = centered hero; 2+ books = uniform rows)
-- ---------------------------------------------------------------------------

local YEAR_AGO_MAX_ROWS = 3

local function _formatYearAgoMeta(book)
    local parts = {}
    local dur = Text.formatDuration(book.secs or 0)
    if dur and dur ~= "" then parts[#parts + 1] = dur end
    local d = book.days or 0
    if d > 0 then
        parts[#parts + 1] = string.format(N_("%d day", "%d days", d), d)
    end
    local p = book.pages or 0
    if p > 0 then
        parts[#parts + 1] = string.format(N_("%d page", "%d pages", p), p)
    end
    return table.concat(parts, " · ")
end

local function _buildCoverBox(book, cov_w, cov_h)
    local widget = nil
    if type(book.filepath) == "string" and book.filepath ~= "" then
        local ok_sh, SH = pcall(require, "modules/sui_module_books_shared")
        if ok_sh and SH and type(SH.getBookCover) == "function" then
            local ok_c, c = pcall(SH.getBookCover, book.filepath, cov_w, cov_h)
            if ok_c and c then widget = c end
        end
    end
    if not widget then
        local ok_ph, Placeholder = pcall(require, "engines/sui_cover_placeholder")
        if ok_ph and Placeholder and type(Placeholder.build) == "function" then
            local border = SUIStyle.BADGE_BORDER_SZ
            local inner_w = math.max(1, cov_w - 2 * border)
            local inner_h = math.max(1, cov_h - 2 * border)
            local ok_p, ph = pcall(Placeholder.build, inner_w, inner_h, book.title,
                (book.authors and book.authors ~= "") and book.authors or nil)
            if ok_p and ph then
                widget = FrameContainer:new{
                    bordersize = border,
                    color      = SUIStyle.COLOR.text_primary,
                    padding    = 0,
                    margin     = 0,
                    dimen      = Geom:new{ w = cov_w, h = cov_h },
                    ph,
                }
            end
        end
    end
    return widget or FrameContainer:new{
        bordersize = SUIStyle.BORDER_SZ,
        color      = SUIStyle.COLOR.gray,
        padding    = 0,
        margin     = 0,
        dimen      = Geom:new{ w = cov_w, h = cov_h },
        VerticalSpan:new{ width = cov_h },
    }
end

--- Builds the inner body widget for the "A Year Ago" page inside a chartCard:
---   - 1 book: centered vertical hero with large 2:3 cover, title, author, metrics.
---   - 2+ books: uniform rows (up to 3) with left 2:3 cover thumbnails and
---     title, author, and metrics on the right.
--- opts: { w, h, SZ, books }
function HubCharts.yearAgoContent(opts)
    local w     = opts.w
    local h     = opts.h
    local SZ    = opts.SZ or UI.SZ
    local books = opts.books or {}
    if #books == 0 then return nil end

    local face_title_hero = Font:getFace(SUIStyle.FACE_BOLD, SZ(SUIStyle.FS_H3 or SUIStyle.FS_BODY))
    local face_title_row  = Font:getFace(SUIStyle.FACE_BOLD, SZ(SUIStyle.FS_BODY))
    local face_sub        = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_DETAIL))

    if #books == 1 then
        local book     = books[1]
        local gap_cov  = SZ(Screen:scaleBySize(14))
        local gap_line = SZ(Screen:scaleBySize(5))
        local text_w   = math.min(w, SZ(Screen:scaleBySize(380)))

        local title_w = TextBoxWidget:new{
            text      = book.title or "",
            face      = face_title_hero,
            fgcolor   = SUIStyle.COLOR.text_primary,
            alignment = "center",
            width     = text_w,
        }
        local title_h = title_w:getSize().h

        local auth_w, auth_h = nil, 0
        if book.authors and book.authors ~= "" then
            auth_w = UI.makeColoredText{
                text                   = book.authors,
                face                   = face_sub,
                fgcolor                = UI.CLR_TEXT_SUB,
                max_width              = text_w,
                truncate_with_ellipsis = true,
                padding                = 0,
            }
            auth_h = auth_w:getSize().h
        end

        local meta_w = UI.makeColoredText{
            text                   = _formatYearAgoMeta(book),
            face                   = face_sub,
            fgcolor                = SUIStyle.COLOR.text_primary,
            bold                   = true,
            max_width              = text_w,
            truncate_with_ellipsis = true,
            padding                = 0,
        }
        local meta_h = meta_w:getSize().h

        local text_total_h = title_h + gap_line + meta_h
        if auth_w then text_total_h = text_total_h + gap_line + auth_h end

        local max_cov_h = math.min(
            SZ(Screen:scaleBySize(220)),
            math.max(SZ(Screen:scaleBySize(96)), h - text_total_h - gap_cov - SZ(Screen:scaleBySize(12)))
        )
        local cov_w = math.floor(max_cov_h * 2 / 3)
        if cov_w > math.floor(w * 0.48) then
            cov_w     = math.floor(w * 0.48)
            max_cov_h = math.floor(cov_w * 3 / 2)
        end

        local cover = _buildCoverBox(book, cov_w, max_cov_h)

        local stack = VerticalGroup:new{
            align = "center",
            cover,
            VerticalSpan:new{ width = gap_cov },
            title_w,
        }
        if auth_w then
            stack[#stack + 1] = VerticalSpan:new{ width = gap_line }
            stack[#stack + 1] = auth_w
        end
        stack[#stack + 1] = VerticalSpan:new{ width = gap_line }
        stack[#stack + 1] = meta_w

        return CenterContainer:new{
            dimen = Geom:new{ w = w, h = h },
            stack,
        }
    end

    -- 2+ books: uniform horizontal rows (max 3) with left 2:3 cover thumbnails.
    local shown    = math.min(#books, YEAR_AGO_MAX_ROWS)
    local row_gap  = SZ(Screen:scaleBySize(14))
    local sep_h    = SUIStyle.BORDER_SZ
    local avail_h  = h - (shown - 1) * (row_gap + sep_h)
    local max_rh   = SZ(Screen:scaleBySize(118))
    local row_h    = math.max(SZ(Screen:scaleBySize(64)), math.min(max_rh, math.floor(avail_h / shown)))
    local cov_h    = math.max(SZ(Screen:scaleBySize(56)), row_h - SZ(Screen:scaleBySize(4)))
    local cov_w    = math.floor(cov_h * 2 / 3)
    local col_gap  = SZ(Screen:scaleBySize(14))
    local text_w   = math.max(SZ(Screen:scaleBySize(100)), w - cov_w - col_gap)
    local line_gap = SZ(Screen:scaleBySize(4))

    local rows = VerticalGroup:new{ align = "left" }
    for i = 1, shown do
        local book = books[i]
        if i > 1 then
            rows[#rows + 1] = VerticalSpan:new{ width = math.floor(row_gap / 2) }
            rows[#rows + 1] = LineWidget:new{
                dimen      = Geom:new{ w = w, h = sep_h },
                background = SUIStyle.COLOR.gray_soft,
            }
            rows[#rows + 1] = VerticalSpan:new{ width = row_gap - math.floor(row_gap / 2) }
        end

        local cover = _buildCoverBox(book, cov_w, cov_h)

        local title_w = UI.makeColoredText{
            text                   = book.title or "",
            face                   = face_title_row,
            fgcolor                = SUIStyle.COLOR.text_primary,
            max_width              = text_w,
            truncate_with_ellipsis = true,
            padding                = 0,
        }

        local info = VerticalGroup:new{
            align = "left",
            title_w,
        }
        if book.authors and book.authors ~= "" then
            info[#info + 1] = VerticalSpan:new{ width = line_gap }
            info[#info + 1] = UI.makeColoredText{
                text                   = book.authors,
                face                   = face_sub,
                fgcolor                = UI.CLR_TEXT_SUB,
                max_width              = text_w,
                truncate_with_ellipsis = true,
                padding                = 0,
            }
        end
        info[#info + 1] = VerticalSpan:new{ width = line_gap }
        info[#info + 1] = UI.makeColoredText{
            text                   = _formatYearAgoMeta(book),
            face                   = face_sub,
            fgcolor                = SUIStyle.COLOR.text_primary,
            bold                   = true,
            max_width              = text_w,
            truncate_with_ellipsis = true,
            padding                = 0,
        }

        rows[#rows + 1] = HorizontalGroup:new{
            align = "center",
            cover,
            HorizontalSpan:new{ width = col_gap },
            LeftContainer:new{
                dimen = Geom:new{ w = text_w, h = cov_h },
                info,
            },
        }
    end

    return CenterContainer:new{
        dimen = Geom:new{ w = w, h = h },
        rows,
    }
end

return HubCharts
