-- features/lockscreen/sui_lockscreen_overlay.lua — SimpleUI
-- Isolated floating squircle widgets overlaid on KOReader's screensaver image:
--   - Left squircle  : Today's reading time vs Daily Reading Goal + pill bar
--   - Right squircle : Current reading streak (optional toggle)
--
-- Hooks Screensaver:show() idempotently by temporarily wrapping
-- ScreenSaverWidget:new during orig_show so KOReader paints the configured
-- screensaver image and our floating squircle widgets in a single full e-ink
-- refresh (no double flash, full compatibility with sleep/wake and lock).

local Blitbuffer      = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device          = require("device")
local Font            = require("ui/font")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local ImageWidget     = require("ui/widget/imagewidget")
local InputContainer  = require("ui/widget/container/inputcontainer")
local OverlapGroup    = require("ui/widget/overlapgroup")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local TextWidget      = require("ui/widget/textwidget")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Widget          = require("ui/widget/widget")
local Screen          = Device.screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")

local _           = require("infra/sui_i18n").translate
local N_          = require("infra/sui_i18n").ngettext
local AAPaint     = require("infra/sui_aa_paint")
local Config      = require("infra/sui_config")
local Goals       = require("infra/sui_goals")
local SP          = require("infra/stats/sui_stats_provider")
local SUIStyle    = require("features/sui_style")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")

local M = {}

-- ---------------------------------------------------------------------------
-- Settings (persisted in SUISettings)
-- ---------------------------------------------------------------------------

local KEY_ENABLED     = "simpleui_lockscreen_enabled"
local KEY_POSITION    = "simpleui_lockscreen_position"     -- "bottom" | "top"
local KEY_MARGIN_PCT  = "simpleui_lockscreen_margin_pct"   -- integer 2..40
local KEY_SURFACE     = "simpleui_lockscreen_surface"      -- "card" | "borderless"
local KEY_SHOW_STREAK = "simpleui_lockscreen_show_streak"
local KEY_SHOW_MSG    = "simpleui_lockscreen_show_message"
local KEY_MSG_TEXT    = "simpleui_lockscreen_message"

M.MARGIN_MIN = 2
M.MARGIN_MAX = 40
M.MARGIN_DEF = 7

function M.isEnabled()
    return SUISettings:nilOrTrue(KEY_ENABLED)
end

function M.setEnabled(v)
    SUISettings:saveSetting(KEY_ENABLED, v and true or false)
end

function M.getPosition()
    local v = SUISettings:readSetting(KEY_POSITION)
    return (v == "top") and "top" or "bottom"
end

function M.setPosition(v)
    SUISettings:saveSetting(KEY_POSITION, (v == "top") and "top" or "bottom")
end

function M.getMarginPct()
    local v = tonumber(SUISettings:readSetting(KEY_MARGIN_PCT)) or M.MARGIN_DEF
    if v < M.MARGIN_MIN then v = M.MARGIN_MIN elseif v > M.MARGIN_MAX then v = M.MARGIN_MAX end
    return math.floor(v + 0.5)
end

function M.setMarginPct(v)
    v = math.floor((tonumber(v) or M.MARGIN_DEF) + 0.5)
    if v < M.MARGIN_MIN then v = M.MARGIN_MIN elseif v > M.MARGIN_MAX then v = M.MARGIN_MAX end
    SUISettings:saveSetting(KEY_MARGIN_PCT, v)
end

function M.getSurface()
    local v = SUISettings:readSetting(KEY_SURFACE)
    return (v == "borderless") and "borderless" or "card"
end

function M.setSurface(v)
    SUISettings:saveSetting(KEY_SURFACE, (v == "borderless") and "borderless" or "card")
end

function M.getShowStreak()
    return SUISettings:nilOrTrue(KEY_SHOW_STREAK)
end

function M.setShowStreak(v)
    SUISettings:saveSetting(KEY_SHOW_STREAK, v and true or false)
end

function M.getShowMessage()
    return SUISettings:isTrue(KEY_SHOW_MSG)
end

function M.setShowMessage(v)
    SUISettings:saveSetting(KEY_SHOW_MSG, v and true or false)
end

function M.getMessage()
    local v = SUISettings:readSetting(KEY_MSG_TEXT)
    if type(v) ~= "string" then return "" end
    return v:match("^%s*(.-)%s*$") or ""
end

function M.setMessage(str)
    local clean = type(str) == "string" and (str:match("^%s*(.-)%s*$") or "") or ""
    SUISettings:saveSetting(KEY_MSG_TEXT, clean)
end

-- ---------------------------------------------------------------------------
-- Live Stats Reader
-- ---------------------------------------------------------------------------

-- Fetches live reading time for today, configured daily goal, and current streak.
-- Runs strictly read-only on statistics.sqlite3 so it never contends with
-- ReaderStatistics:onSuspend() writes during sleep transitions.
local function _fetchLockscreenStats()
    local today_secs = 0
    local streak     = 0
    local goal_secs  = Goals.get("daily") or 0

    local conn = Config.openStatsDB()
    if conn then
        local ok, stats = pcall(function()
            if SP.invalidateTimeSeriesIfDbChanged then
                SP.invalidateTimeSeriesIfDbChanged()
            end
            return SP.get(conn)
        end)
        pcall(conn.close, conn)
        if ok and stats then
            today_secs = stats.today_secs or 0
            streak     = stats.streak or 0
        end
    else
        local stale = SP.getStale and SP.getStale()
        if stale then
            today_secs = stale.today_secs or 0
            streak     = stale.streak or 0
        end
    end

    -- Include unflushed elapsed seconds on the currently open page if the user
    -- is suspending directly from inside a book (Screensaver:show runs before
    -- broadcastEvent("Suspend") flushes ReaderStatistics).
    local db_today_secs = today_secs
    local live_delta = 0
    local ok_live = pcall(function()
        local RUI = package.loaded["apps/reader/readerui"]
        local rstats = RUI and RUI.instance and RUI.instance.statistics
        if rstats and rstats.is_enabled and rstats.start_current_period and not rstats.is_paused then
            local elapsed = os.time() - rstats.start_current_period
            local min_s = (rstats.settings and rstats.settings.min_sec) or 5
            local max_s = (rstats.settings and rstats.settings.max_sec) or 120
            if elapsed >= min_s then
                live_delta = math.min(elapsed, max_s)
            end
        end
    end)
    if ok_live and live_delta > 0 then
        today_secs = today_secs + live_delta
        -- First reading activity today (not yet committed to SQLite) extends
        -- yesterday's streak or starts a fresh 1-day streak.
        if db_today_secs == 0 then
            streak = streak + 1
        end
    end

    return {
        today_secs = today_secs,
        goal_secs  = goal_secs,
        streak     = streak,
    }
end

-- ---------------------------------------------------------------------------
-- True Superellipse Squircle Primitives (p = 4, continuous curvature)
-- ---------------------------------------------------------------------------

-- Computes signed pixel distance to a superellipse corner of radius `r` (p = 4)
-- at offset (u, v) >= 0 from the inner corner centre. Negative = inside.
local function _squircleCornerSDF(u, v, r)
    local nu = u / r
    local nv = v / r
    local nu2 = nu * nu
    local nv2 = nv * nv
    local nu3 = nu2 * nu
    local nv3 = nv2 * nv
    local f = nu2 * nu2 + nv2 * nv2 - 1
    local grad = (4 / r) * math.sqrt(nu3 * nu3 + nv3 * nv3)
    if grad <= 1e-9 then return -r end
    return f / grad
end

-- Builds a temporary 2r x 2r 8-bit coverage mask for either the squircle fill
-- (stroke_t == nil) or an inner hairline stroke of integer thickness `stroke_t`.
-- Caller MUST call mask:free() right after blitting so no RAM persists.
local function _buildSquircleCornerMask(r, stroke_t)
    local size = r * 2
    local mask = Blitbuffer.new(size, size, Blitbuffer.TYPE_BB8)
    mask:fill(Blitbuffer.COLOR_BLACK) -- 0 coverage everywhere initially

    local half_t = stroke_t and (stroke_t * 0.5) or nil
    for py = 0, size - 1 do
        local v = math.abs(py + 0.5 - r)
        for px = 0, size - 1 do
            local u = math.abs(px + 0.5 - r)
            local d = _squircleCornerSDF(u, v, r)
            local cov
            if half_t then
                cov = half_t + 0.5 - math.abs(d + half_t)
            else
                cov = 0.5 - d
            end
            if cov > 0 then
                if cov > 1 then cov = 1 end
                mask:setPixel(px, py, Blitbuffer.Color8(math.floor(cov * 255 + 0.5)))
            end
        end
    end
    return mask
end

local function _blitSquircleCorners(bb, mask, x, y, w, h, r, color)
    local blit = bb.colorblitFromRGB32 or bb.colorblitFrom
    if not blit then return false end
    blit(bb, mask, x,         y,         0, 0, r, r, color)
    blit(bb, mask, x + w - r, y,         r, 0, r, r, color)
    blit(bb, mask, x,         y + h - r, 0, r, r, r, color)
    blit(bb, mask, x + w - r, y + h - r, r, r, r, r, color)
    return true
end

-- Shared squircle corner radius so every lockscreen widget and PIN button
-- shares the exact same continuous curvature (0.42*h up to scale(36) on tall
-- cards/keys; 0.48*h on slim 1-line bars/pills).
function M.squircleRadius(h, is_slim)
    local base = Screen:scaleBySize(36)
    local cap  = math.floor(h * (is_slim and 0.48 or 0.42))
    return math.min(base, cap)
end

-- Paints an anti-aliased squircle fill + optional hairline border onto `bb`.
local function _paintSquircle(bb, x, y, w, h, radius, fill_color, border_color, border_t)
    local r = math.min(math.floor(radius), math.floor(w / 2), math.floor(h / 2))
    if r <= 1 then
        if fill_color then AAPaint.fillRect(bb, x, y, w, h, fill_color, 255) end
        return
    end

    if fill_color then
        local fill_mask = _buildSquircleCornerMask(r, nil)
        local ok = _blitSquircleCorners(bb, fill_mask, x, y, w, h, r, fill_color)
        fill_mask:free()
        if ok then
            AAPaint.fillRect(bb, x + r, y,         w - 2 * r, r,         fill_color, 255)
            AAPaint.fillRect(bb, x + r, y + h - r, w - 2 * r, r,         fill_color, 255)
            AAPaint.fillRect(bb, x,     y + r,     w,         h - 2 * r, fill_color, 255)
        else
            AAPaint.fillRect(bb, x, y, w, h, fill_color, 255)
        end
    end

    if border_color and border_t and border_t > 0 then
        local stroke_mask = _buildSquircleCornerMask(r, border_t)
        local ok = _blitSquircleCorners(bb, stroke_mask, x, y, w, h, r, border_color)
        stroke_mask:free()
        if ok then
            AAPaint.fillRect(bb, x + r,        y,            w - 2 * r, border_t,  border_color, 255)
            AAPaint.fillRect(bb, x + r,        y + h - border_t, w - 2 * r, border_t, border_color, 255)
            AAPaint.fillRect(bb, x,            y + r,        border_t,  h - 2 * r, border_color, 255)
            AAPaint.fillRect(bb, x + w - border_t, y + r,    border_t,  h - 2 * r, border_color, 255)
        end
    end
end
M.paintSquircle = _paintSquircle

-- ---------------------------------------------------------------------------
-- Widget Builders
-- ---------------------------------------------------------------------------

-- Renders a SimpleUI SF Symbol icon (if installed) or falls back to the
-- standard icon glyph, tinted in `ink_color`.
local function _makeIcon(slot, fallback_key, d, ink_color)
    local override = SUIStyle.getIcon and (SUIStyle.getIcon(slot) or SUIStyle.getIcon(fallback_key))
    if override then
        local safe_file = SUIStyle.safeIconPath and SUIStyle.safeIconPath(override, nil) or override
        local inner = ImageWidget:new{
            file                  = safe_file,
            width                 = d,
            height                = d,
            is_icon               = true,
            alpha                 = true,
            original_in_nightmode = true,
        }
        return CenterContainer:new{
            dimen = Geom:new{ w = d, h = d },
            UI.makeAlphaMaskWidget(inner, ink_color, Geom:new{ w = d, h = d }),
        }
    end
    return CenterContainer:new{
        dimen = Geom:new{ w = d, h = d },
        TextWidget:new{
            text    = SUIStyle.icon(fallback_key),
            face    = SUIStyle.glyphFace(d),
            fgcolor = ink_color,
            padding = 0,
        },
    }
end

-- Anti-aliased pill progress bar widget.
local function _makePillProgressBar(w, h, pct, fg_color, track_color)
    local bar = Widget:new{ dimen = Geom:new{ w = w, h = h } }
    function bar:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        AAPaint.fillPill(bb, x, y, w, h, track_color, 255)
        local p = math.max(0, math.min(1, pct or 0))
        if p > 0 then
            local fw = math.max(h, math.floor(w * p + 0.5))
            if fw > w then fw = w end
            AAPaint.fillPill(bb, x, y, fw, h, fg_color, 255)
        end
    end
    return bar
end

-- Wraps `child` inside a `w x h` squircle surface (or transparent container in
-- borderless mode), centred vertically and horizontally.
local function _makeSquircleBox(w, h, radius, child, palette, is_card)
    local box = Widget:new{ dimen = Geom:new{ w = w, h = h } }
    local centered = CenterContainer:new{
        dimen = Geom:new{ w = w, h = h },
        child,
    }
    local border_t = math.max(1, math.floor((SUIStyle.BORDER_SZ or 1) + 0.5))
    function box:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        if is_card then
            _paintSquircle(bb, x, y, w, h, radius, palette.bg, palette.border, border_t)
        end
        centered:paintTo(bb, x, y)
    end
    return box
end

-- Resolves light/dark palette respecting KOReader Night Mode.
local function _resolvePalette()
    local night = G_reader_settings and G_reader_settings:isTrue("night_mode")
    if night then
        return {
            bg      = Blitbuffer.Color8(0x18),
            border  = Blitbuffer.Color8(0x66),
            ink     = Blitbuffer.COLOR_WHITE,
            sub     = Blitbuffer.Color8(0xBB),
            bar_fg  = Blitbuffer.COLOR_WHITE,
            bar_bg  = Blitbuffer.Color8(0x44),
        }
    end
    return {
        bg      = Blitbuffer.COLOR_WHITE,
        border  = Blitbuffer.Color8(0x55),
        ink     = Blitbuffer.COLOR_BLACK,
        sub     = Blitbuffer.Color8(0x55),
        bar_fg  = Blitbuffer.COLOR_BLACK,
        bar_bg  = Blitbuffer.Color8(0xD8),
    }
end
M.resolvePalette = _resolvePalette

-- Builds the left squircle content: Today's reading time vs Daily Goal + bar.
local function _buildGoalContent(card_w, stats, pal)
    local pad_x   = Screen:scaleBySize(19)
    local inner_w = math.max(Screen:scaleBySize(100), card_w - 2 * pad_x)
    local icon_sz = Screen:scaleBySize(18)
    local face    = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_BODY)

    local today_m  = math.floor((stats.today_secs or 0) / 60)
    local goal_m   = math.floor((stats.goal_secs or 0) / 60)
    local has_goal = goal_m > 0
    local val_str  = has_goal
        and string.format(N_("%d/%d minute", "%d/%d minutes", goal_m), today_m, goal_m)
        or string.format(N_("%d minute", "%d minutes", today_m), today_m)

    local left_grp = HorizontalGroup:new{
        align = "center",
        _makeIcon("sui_stat_clock", "clock", icon_sz, pal.ink),
        HorizontalSpan:new{ width = Screen:scaleBySize(6) },
        TextWidget:new{
            text    = _("Today"),
            face    = face,
            bold    = true,
            fgcolor = pal.ink,
            padding = 0,
        },
    }
    local lsz = left_grp:getSize()
    local val_max_w = math.max(Screen:scaleBySize(60), inner_w - lsz.w - Screen:scaleBySize(8))
    local right_txt = TextWidget:new{
        text      = val_str,
        face      = face,
        bold      = true,
        fgcolor   = pal.ink,
        max_width = val_max_w,
        padding   = 0,
    }

    local rsz = right_txt:getSize()
    local row_h = math.max(lsz.h, rsz.h)
    local top_row = OverlapGroup:new{ dimen = Geom:new{ w = inner_w, h = row_h } }
    left_grp.overlap_offset  = { 0, math.floor((row_h - lsz.h) / 2) }
    right_txt.overlap_offset = { math.max(0, inner_w - rsz.w), math.floor((row_h - rsz.h) / 2) }
    top_row[#top_row + 1] = left_grp
    top_row[#top_row + 1] = right_txt

    if not has_goal then
        return top_row
    end

    local bar_h = Screen:scaleBySize(10)
    local pct   = stats.today_secs / stats.goal_secs
    local bar   = _makePillProgressBar(inner_w, bar_h, pct, pal.bar_fg, pal.bar_bg)

    return VerticalGroup:new{
        align = "left",
        top_row,
        VerticalSpan:new{ width = Screen:scaleBySize(16) },
        bar,
    }
end

-- Builds the right squircle content: flame icon + "Streak" header, "X days" value.
local function _buildStreakContent(card_w, stats, pal)
    local pad_x   = Screen:scaleBySize(14)
    local inner_w = math.max(Screen:scaleBySize(60), card_w - 2 * pad_x)
    local icon_sz = Screen:scaleBySize(18)
    local face    = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_BODY)

    local top_row = HorizontalGroup:new{
        align = "center",
        _makeIcon("sui_stat_streak", "streak", icon_sz, pal.ink),
        HorizontalSpan:new{ width = Screen:scaleBySize(5) },
        TextWidget:new{
            text      = _("Streak"),
            face      = face,
            bold      = true,
            fgcolor   = pal.ink,
            max_width = math.max(Screen:scaleBySize(40), inner_w - icon_sz - Screen:scaleBySize(5)),
            padding   = 0,
        },
    }

    local streak_n = math.max(0, math.floor(stats.streak or 0))
    local val_txt = TextWidget:new{
        text      = string.format(N_("%d day", "%d days", streak_n), streak_n),
        face      = face,
        bold      = true,
        fgcolor   = pal.ink,
        max_width = inner_w,
        padding   = 0,
    }

    return VerticalGroup:new{
        align = "center",
        top_row,
        VerticalSpan:new{ width = Screen:scaleBySize(8) },
        val_txt,
    }
end

-- Builds the optional third full-width squircle: centered custom message text.
local function _buildMessageBox(total_w, radius, msg, pal, is_card)
    local pad_x   = Screen:scaleBySize(20)
    local pad_y   = Screen:scaleBySize(12)
    local inner_w = math.max(Screen:scaleBySize(100), total_w - 2 * pad_x)
    local face    = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_BODY)

    local txt = TextBoxWidget:new{
        text      = msg,
        face      = face,
        bold      = true,
        fgcolor   = pal.ink,
        width     = inner_w,
        alignment = "center",
        padding   = 0,
    }
    local msg_h = math.max(Screen:scaleBySize(48), txt:getSize().h + 2 * pad_y)
    local msg_r = math.min(radius, M.squircleRadius(msg_h, true))
    return _makeSquircleBox(total_w, msg_h, msg_r, txt, pal, is_card), msg_h
end

--- Builds the positioned floating squircle group for a screen of size (sw, sh).
--- Returns `widget, card_x, card_y`.
function M.buildOverlay(sw, sh, stats_override)
    local stats       = stats_override or _fetchLockscreenStats()
    local pal         = _resolvePalette()
    local is_card     = (M.getSurface() == "card")
    local show_streak = M.getShowStreak()

    local total_w = math.floor(sw * 0.86)
    local card_h  = math.min(Screen:scaleBySize(88), math.floor(sh * 0.14))
    local gap     = Screen:scaleBySize(14)
    local radius  = M.squircleRadius(card_h, false)

    local top_row
    if show_streak then
        local streak_w = math.min(math.floor(total_w * 0.31), math.max(card_h + Screen:scaleBySize(56), Screen:scaleBySize(150)))
        local goal_w   = total_w - streak_w - gap

        local goal_box   = _makeSquircleBox(goal_w,   card_h, radius, _buildGoalContent(goal_w, stats, pal),   pal, is_card)
        local streak_box = _makeSquircleBox(streak_w, card_h, radius, _buildStreakContent(streak_w, stats, pal), pal, is_card)

        top_row = HorizontalGroup:new{
            align = "center",
            goal_box,
            HorizontalSpan:new{ width = gap },
            streak_box,
        }
    else
        top_row = _makeSquircleBox(total_w, card_h, radius, _buildGoalContent(total_w, stats, pal), pal, is_card)
    end

    local composite = top_row
    local total_h   = card_h

    local msg = M.getShowMessage() and M.getMessage() or ""
    if msg ~= "" then
        local msg_box, msg_h = _buildMessageBox(total_w, radius, msg, pal, is_card)
        composite = VerticalGroup:new{
            align = "left",
            top_row,
            VerticalSpan:new{ width = gap },
            msg_box,
        }
        total_h = card_h + gap + msg_h
    end

    local card_x   = math.floor((sw - total_w) / 2)
    local margin_y = math.floor(sh * (M.getMarginPct() / 100) + 0.5)
    local card_y
    if M.getPosition() == "top" then
        card_y = margin_y
    else
        card_y = math.max(0, sh - total_h - margin_y)
    end

    return composite, card_x, card_y
end

-- Wraps a screensaver base widget with our floating squircle overlay inside a
-- full-screen OverlapGroup while keeping native centering for non-fullscreen images.
local function _wrapBaseWidget(base_widget)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local overlay, cx, cy = M.buildOverlay(sw, sh)
    if not overlay then return base_widget end

    overlay.overlap_offset = { cx, cy }
    return OverlapGroup:new{
        dimen = Geom:new{ w = sw, h = sh },
        CenterContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            base_widget,
        },
        overlay,
    }
end

-- ---------------------------------------------------------------------------
-- Safe Tap-to-Close Preview (never touches Device.screen_saver_mode)
-- ---------------------------------------------------------------------------

local _PREVIEW_EXTS = { png = true, jpg = true, jpeg = true, webp = true, bmp = true, gif = true }

local function _findPreviewImagePath()
    if not G_reader_settings then return nil end
    local img = G_reader_settings:readSetting("screensaver_image")
    if type(img) == "string" and img ~= "" and lfs.attributes(img, "mode") == "file" then
        return img
    end
    local dir = G_reader_settings:readSetting("screensaver_dir")
    if type(dir) == "string" and dir ~= "" and lfs.attributes(dir, "mode") == "directory" then
        local ok, iter, dir_obj = pcall(lfs.dir, dir)
        if ok then
            for entry in iter, dir_obj do
                if entry:sub(1, 1) ~= "." then
                    local ext = entry:match("%.([^.]+)$")
                    if ext and _PREVIEW_EXTS[ext:lower()] then
                        local full = (dir:sub(-1) == "/") and (dir .. entry) or (dir .. "/" .. entry)
                        if lfs.attributes(full, "mode") == "file" then
                            return full
                        end
                    end
                end
            end
        end
    end
    return nil
end

--- Shows a full-screen preview of the lockscreen overlay over KOReader's
--- configured screensaver image. Tap anywhere to dismiss.
function M.showPreview()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local img_path = _findPreviewImagePath()

    local bg_widget
    if img_path then
        bg_widget = ImageWidget:new{
            file                  = img_path,
            width                 = sw,
            height                = sh,
            scale_factor          = 0,
            original_in_nightmode = true,
        }
    else
        local pal = _resolvePalette()
        local empty = Widget:new{ dimen = Geom:new{ w = sw, h = sh } }
        local hint = TextWidget:new{
            text    = _("Lockscreen Preview (tap anywhere to close)"),
            face    = Font:getFace(SUIStyle.FACE_REGULAR, Screen:scaleBySize(SUIStyle.FS_DETAIL)),
            fgcolor = pal.sub,
        }
        local hsz = hint:getSize()
        local fill = (G_reader_settings and G_reader_settings:isTrue("night_mode"))
            and Blitbuffer.Color8(0x28)
            or Blitbuffer.Color8(0xE8)
        function empty:paintTo(bb, x, y)
            self.dimen.x, self.dimen.y = x, y
            bb:paintRect(x, y, sw, sh, fill)
            hint:paintTo(bb, x + math.floor((sw - hsz.w) / 2), y + math.floor((sh - hsz.h) / 2))
        end
        bg_widget = empty
    end

    local ok, composite = pcall(_wrapBaseWidget, bg_widget)
    if not ok or not composite then
        logger.warn("simpleui: lockscreen preview failed:", composite)
        return
    end

    local preview = InputContainer:new{
        dimen             = Geom:new{ w = sw, h = sh },
        covers_fullscreen = true,
        modal             = true,
        [1]               = composite,
    }
    preview.ges_events = {
        DismissPreview = {
            GestureRange:new{
                ges   = "tap",
                range = Geom:new{ x = 0, y = 0, w = sw, h = sh },
            },
        },
    }
    function preview:onDismissPreview()
        UIManager:close(self)
        UIManager:setDirty(nil, "full")
        return true
    end
    function preview:onCloseWidget()
        if bg_widget and bg_widget.free then pcall(bg_widget.free, bg_widget) end
    end

    UIManager:show(preview, "full")
end

-- ---------------------------------------------------------------------------
-- Idempotent KOReader Screensaver:show() Hook
-- ---------------------------------------------------------------------------

local _orig_show = nil

function M.install()
    if _orig_show then return end
    local ok_ss, Screensaver = pcall(require, "ui/screensaver")
    if not (ok_ss and Screensaver and type(Screensaver.show) == "function") then
        return
    end

    _orig_show = Screensaver.show
    Screensaver.show = function(self, ...)
        if not M.isEnabled()
            or self.screensaver_type == "disable"
            or self.screensaver_type == "message"
        then
            return _orig_show(self, ...)
        end

        local ok_sw, ScreenSaverWidget = pcall(require, "ui/widget/screensaverwidget")
        if not (ok_sw and ScreenSaverWidget and type(ScreenSaverWidget.new) == "function") then
            return _orig_show(self, ...)
        end

        local orig_new = ScreenSaverWidget.new
        ScreenSaverWidget.new = function(cls, o)
            if type(o) == "table" and o.widget then
                local ok_wrap, wrapped = pcall(_wrapBaseWidget, o.widget)
                if ok_wrap and wrapped then
                    o.widget = wrapped
                else
                    logger.warn("simpleui: lockscreen overlay failed:", wrapped)
                end
            end
            return orig_new(cls, o)
        end

        local ok, r1, r2 = pcall(_orig_show, self, ...)
        ScreenSaverWidget.new = orig_new
        if not ok then
            logger.warn("simpleui: Screensaver:show error:", r1)
            error(r1, 0)
        end
        return r1, r2
    end

    -- Also install the independent wake-from-sleep PIN lock hook.
    local ok_pin, Pin = pcall(require, "features/lockscreen/sui_lockscreen_pin")
    if ok_pin and Pin then pcall(Pin.install) end
end

function M.uninstall()
    local ok_pin, Pin = pcall(require, "features/lockscreen/sui_lockscreen_pin")
    if ok_pin and Pin then pcall(Pin.uninstall) end
    if not _orig_show then return end
    local ok_ss, Screensaver = pcall(require, "ui/screensaver")
    if ok_ss and Screensaver then
        Screensaver.show = _orig_show
    end
    _orig_show = nil
end

return M
