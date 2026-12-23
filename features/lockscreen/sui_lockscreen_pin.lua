-- features/lockscreen/sui_lockscreen_pin.lua — SimpleUI
-- Lightweight 4-digit squircle PIN unlock screen shown on wake from sleep.
--   - Auto-verifies immediately on the 4th digit (no Enter key)
--   - Infinite retries (cannot permanently lock the user out)
--   - Optional 1h / 6h / 1 day grace windows selectable before entering the PIN
--     (default is "once" when none is selected; activated only on valid PIN)
--   - Uses the exact same p = 4 superellipse squircle & curvature radii as
--     sui_lockscreen_overlay.lua for visual consistency on e-ink.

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
local TextWidget      = require("ui/widget/textwidget")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Widget          = require("ui/widget/widget")
local Screen          = Device.screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")

local _           = require("infra/sui_i18n").translate
local AAPaint     = require("infra/sui_aa_paint")
local Overlay     = require("features/lockscreen/sui_lockscreen_overlay")
local SUIStyle    = require("features/sui_style")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")

local M = {}

-- ---------------------------------------------------------------------------
-- Settings & Salted PIN Hash
-- ---------------------------------------------------------------------------

local KEY_ENABLED      = "simpleui_lockscreen_pin_enabled"
local KEY_HASH         = "simpleui_lockscreen_pin_hash"
local KEY_UNLOCK_UNTIL = "simpleui_lockscreen_pin_unlock_until"

local PIN_LEN = 4

local GRACE_OPTIONS = {
    { id = "1h", secs = 3600,  label = function() return _("1h") end },
    { id = "6h", secs = 21600, label = function() return _("6h") end },
    { id = "1d", secs = 86400, label = function() return _("1 day") end },
}

-- Pure-Lua salted hash (portable across LuaJIT 5.1 and Lua 5.3; no external
-- crypto dependency). Prevents casual plaintext reading in sui_settings.lua
-- while allowing instant recovery by deleting the setting from a PC.
function M._hashPin(code)
    local s = "sui_pin_v1:" .. tostring(code) .. ":kindl3_lock"
    local h1, h2 = 5381, 2166136261 % 2147483629
    for i = 1, #s do
        local b = s:byte(i)
        h1 = (h1 * 33 + b + i * 7) % 2147483647
        h2 = (h2 * 131 + b * 17 + i) % 2147483629
    end
    return string.format("%08x%08x", h1, h2)
end

function M.isEnabled()
    return SUISettings:isTrue(KEY_ENABLED) and M.hasPin()
end

function M.setEnabled(v)
    SUISettings:saveSetting(KEY_ENABLED, v and true or false)
    if not v then
        M.clearGraceWindow()
    end
end

function M.hasPin()
    local h = SUISettings:readSetting(KEY_HASH)
    return type(h) == "string" and h ~= ""
end

function M.setPin(code)
    if type(code) ~= "string" or #code ~= PIN_LEN then return false end
    SUISettings:saveSetting(KEY_HASH, M._hashPin(code))
    return true
end

function M.verifyPin(code)
    if type(code) ~= "string" or #code ~= PIN_LEN then return false end
    local stored = SUISettings:readSetting(KEY_HASH)
    if type(stored) ~= "string" or stored == "" then return false end
    return M._hashPin(code) == stored
end

function M.getRemainingGraceSecs()
    local until_ts = tonumber(SUISettings:readSetting(KEY_UNLOCK_UNTIL)) or 0
    local rem = until_ts - os.time()
    return rem > 0 and rem or 0
end

function M.setGraceWindow(secs)
    secs = math.floor(tonumber(secs) or 0)
    if secs > 0 then
        SUISettings:saveSetting(KEY_UNLOCK_UNTIL, os.time() + secs)
    else
        SUISettings:saveSetting(KEY_UNLOCK_UNTIL, 0)
    end
end

function M.clearGraceWindow()
    SUISettings:saveSetting(KEY_UNLOCK_UNTIL, 0)
end

local _active_win = nil

function M.shouldPrompt()
    if _active_win ~= nil then return false end
    if not M.isEnabled() then return false end
    return M.getRemainingGraceSecs() <= 0
end

-- ---------------------------------------------------------------------------
-- Anti-Aliased PIN Dot Indicator & Squircle Buttons
-- ---------------------------------------------------------------------------

-- Paints a crisp anti-aliased circle (solid when `filled`, stroked when empty).
local function _paintDot(bb, cx, cy, r, filled, color)
    local size = r * 2 + 2
    local mid  = size * 0.5
    local mask = Blitbuffer.new(size, size, Blitbuffer.TYPE_BB8)
    mask:fill(Blitbuffer.COLOR_BLACK)
    local stroke_t = math.max(1.5, Screen:scaleBySize(1.5))
    local half_t   = stroke_t * 0.5

    for py = 0, size - 1 do
        local dy = py + 0.5 - mid
        for px = 0, size - 1 do
            local dx = px + 0.5 - mid
            local d  = math.sqrt(dx * dx + dy * dy) - r
            local cov
            if filled then
                cov = 0.5 - d
            else
                cov = half_t + 0.5 - math.abs(d + half_t)
            end
            if cov > 0 then
                if cov > 1 then cov = 1 end
                mask:setPixel(px, py, Blitbuffer.Color8(math.floor(cov * 255 + 0.5)))
            end
        end
    end

    local blit = bb.colorblitFromRGB32 or bb.colorblitFrom
    if blit then
        blit(bb, mask, math.floor(cx - mid + 0.5), math.floor(cy - mid + 0.5), 0, 0, size, size, color)
    end
    mask:free()
end

-- Resolves a custom SF Symbol SVG icon for the PIN keypad from:
--   1. Explicit SUIStyle.getIcon(slot) override
--   2. Sibling SVG in the active icon pack directory (e.g. applesymbols/)
-- Returns the verified file path, or nil to use the vector fallback.
local function _resolvePinIconPath(slot)
    if SUIStyle.getIcon then
        local direct = SUIStyle.getIcon(slot)
        if direct and lfs.attributes(direct, "mode") == "file" then
            return direct
        end
        for _, probe in ipairs({ "sui_back", "sui_menu", "sui_stat_clock", "sui_action_homescreen" }) do
            local sample = SUIStyle.getIcon(probe)
            if type(sample) == "string" and sample ~= "" then
                local dir = sample:match("^(.*[/\\])")
                if dir then
                    local candidate = dir .. slot .. ".svg"
                    if lfs.attributes(candidate, "mode") == "file" then
                        return candidate
                    end
                end
            end
        end
    end
    return nil
end

-- Paints a crisp anti-aliased vector icon directly onto `bb` (fallback when
-- no SF Symbol SVG is present in the active icon pack).
local function _paintVectorIcon(bb, kind, cx, cy, color)
    local sw = math.max(2, Screen:scaleBySize(2.2))
    local x0, y0, x1, y1 = 0, 0, bb:getWidth() - 1, bb:getHeight() - 1
    local s = function(v) return Screen:scaleBySize(v) end

    if kind == "backspace" then
        local lx, mx, rx = cx - s(12), cx - s(4), cx + s(11)
        local ty, by     = cy - s(8), cy + s(8)
        -- Left-pointing iOS-style delete tag outline
        AAPaint.strokeCapsule(bb, lx, cy, mx, ty, sw, color, x0, y0, x1, y1)
        AAPaint.strokeCapsule(bb, mx, ty, rx, ty, sw, color, x0, y0, x1, y1)
        AAPaint.strokeCapsule(bb, rx, ty, rx, by, sw, color, x0, y0, x1, y1)
        AAPaint.strokeCapsule(bb, rx, by, mx, by, sw, color, x0, y0, x1, y1)
        AAPaint.strokeCapsule(bb, mx, by, lx, cy, sw, color, x0, y0, x1, y1)
        -- Inner cross
        local xcx, d = cx + s(3), s(3.6)
        AAPaint.strokeCapsule(bb, xcx - d, cy - d, xcx + d, cy + d, sw, color, x0, y0, x1, y1)
        AAPaint.strokeCapsule(bb, xcx + d, cy - d, xcx - d, cy + d, sw, color, x0, y0, x1, y1)
    elseif kind == "close" then
        local d = s(8)
        AAPaint.strokeCapsule(bb, cx - d, cy - d, cx + d, cy + d, sw, color, x0, y0, x1, y1)
        AAPaint.strokeCapsule(bb, cx + d, cy - d, cx - d, cy + d, sw, color, x0, y0, x1, y1)
    end
end

-- Builds a squircle button widget using the shared p = 4 curvature radius and
-- registers its bounding box in `tap_targets` for deterministic hit-testing.
local function _makeSquircleButton(opts, tap_targets)
    local w, h      = opts.w, opts.h
    local radius    = Overlay.squircleRadius(h, opts.is_slim)
    local border_t  = math.max(1, math.floor((SUIStyle.BORDER_SZ or 1) + 0.5))
    local pal       = opts.pal
    local is_active = opts.is_active -- optional function() -> bool
    local icon_path = opts.icon_slot and _resolvePinIconPath(opts.icon_slot) or nil
    local icon_d    = opts.icon_sz or Screen:scaleBySize(26)

    local btn = Widget:new{
        dimen = Geom:new{ w = w, h = h },
    }

    function btn:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        bb:paintRect(x, y, w, h, pal.bg)
        local active = is_active and is_active() or false
        local bg     = active and pal.ink or pal.bg
        local border = active and pal.ink or pal.border
        local fg     = active and pal.bg  or pal.ink

        Overlay.paintSquircle(bb, x, y, w, h, radius, bg, border, border_t)

        if icon_path then
            local safe_file = SUIStyle.safeIconPath and SUIStyle.safeIconPath(icon_path, nil) or icon_path
            local inner = ImageWidget:new{
                file                  = safe_file,
                width                 = icon_d,
                height                = icon_d,
                is_icon               = true,
                alpha                 = true,
                original_in_nightmode = true,
            }
            local masked = UI.makeAlphaMaskWidget(inner, fg, Geom:new{ w = icon_d, h = icon_d })
            masked:paintTo(bb, x + math.floor((w - icon_d) / 2), y + math.floor((h - icon_d) / 2))
            if inner.free then pcall(inner.free, inner) end
        elseif opts.vector_icon then
            _paintVectorIcon(bb, opts.vector_icon, x + w * 0.5, y + h * 0.5, fg)
        else
            local label_w = TextWidget:new{
                text    = opts.text or "",
                face    = opts.face,
                bold    = opts.bold ~= false,
                fgcolor = fg,
                padding = 0,
            }
            local lsz = label_w:getSize()
            label_w:paintTo(bb, x + math.floor((w - lsz.w) / 2), y + math.floor((h - lsz.h) / 2))
        end
    end

    if opts.on_tap and tap_targets then
        tap_targets[#tap_targets + 1] = { widget = btn, on_tap = opts.on_tap }
    end

    return btn
end

-- ---------------------------------------------------------------------------
-- Full-Screen Modal Squircle PIN Screen (Unlock & Setup Flows)
-- ---------------------------------------------------------------------------

-- Opens the squircle PIN screen.
-- mode: "unlock" | "set"
-- on_done(ok): optional callback when setup completes or cancels.
local function _openPinScreen(mode, on_done)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local pal    = Overlay.resolvePalette()
    local is_unlock = (mode == "unlock")

    local state = {
        step       = is_unlock and "unlock" or "set", -- "unlock" | "set" | "confirm"
        entered    = "",
        first_pin  = nil,
        status_msg = "",
        grace_id   = nil, -- nil = once (default), or "1h" | "6h" | "1d"
        grace_secs = 0,
    }

    local face_title  = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_TITLE)
    local face_key    = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_TITLE + 4)
    local face_detail = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_DETAIL)
    local face_btn    = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_BODY)

    -- Shared squircle sizing (coherent with lockscreen overlay):
    --   keypad keys : square key_sz x key_sz -> squircleRadius(key_sz, false) (0.42*h)
    --   grace pills : slim 48px-tall pills   -> squircleRadius(48, true)      (0.48*h)
    local key_sz  = math.min(Screen:scaleBySize(82), math.floor(sw * 0.145), math.floor(sh * 0.105))
    local key_gap = Screen:scaleBySize(16)
    local grid_w  = 3 * key_sz + 2 * key_gap

    local win
    local reordering  = false
    local tap_targets = {}

    -- 1. Header + 4 anti-aliased PIN dots + status/error line (partial repaint target).
    local header_w = math.min(math.floor(sw * 0.86), math.max(grid_w, Screen:scaleBySize(340)))
    local title_h  = Screen:scaleBySize(32)
    local dot_r    = Screen:scaleBySize(7)
    local dot_gap  = Screen:scaleBySize(26)
    local dots_h   = dot_r * 2 + Screen:scaleBySize(8)
    local status_h = Screen:scaleBySize(24)
    local header_h = title_h + Screen:scaleBySize(16) + dots_h + Screen:scaleBySize(8) + status_h

    local header_area = Widget:new{ dimen = Geom:new{ w = header_w, h = header_h } }
    function header_area:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        bb:paintRect(x, y, header_w, header_h, pal.bg)

        local title_str
        if state.step == "unlock" then
            title_str = _("Enter PIN")
        elseif state.step == "set" then
            title_str = _("New 4-digit PIN")
        else
            title_str = _("Confirm PIN")
        end

        local title_w = TextWidget:new{
            text    = title_str,
            face    = face_title,
            bold    = true,
            fgcolor = pal.ink,
            padding = 0,
        }
        local tsz = title_w:getSize()
        title_w:paintTo(bb, x + math.floor((header_w - tsz.w) / 2), y + math.floor((title_h - tsz.h) / 2))

        local cy = y + title_h + Screen:scaleBySize(16) + math.floor(dots_h / 2)
        local span_w = (PIN_LEN - 1) * dot_gap
        local start_cx = x + math.floor((header_w - span_w) / 2)
        local n_entered = #state.entered
        for i = 1, PIN_LEN do
            local cx = start_cx + (i - 1) * dot_gap
            _paintDot(bb, cx, cy, dot_r, i <= n_entered, pal.ink)
        end

        if state.status_msg ~= "" then
            local st_w = TextWidget:new{
                text    = state.status_msg,
                face    = face_detail,
                fgcolor = pal.sub,
                padding = 0,
            }
            local ssz = st_w:getSize()
            local sy = y + title_h + Screen:scaleBySize(16) + dots_h + Screen:scaleBySize(8)
            st_w:paintTo(bb, x + math.floor((header_w - ssz.w) / 2), sy)
        end
    end

    local function repaintHeader()
        if win then
            UIManager:setDirty(win, "ui", header_area.dimen)
        end
    end

    local function closeWindow(refresh_mode)
        if not win then return end
        UIManager:close(win)
        UIManager:setDirty("all", refresh_mode or "ui")
    end

    local function onDigit(d)
        if #state.entered >= PIN_LEN then return end
        state.entered    = state.entered .. d
        state.status_msg = ""

        if #state.entered < PIN_LEN then
            repaintHeader()
            return
        end

        -- 4th digit reached: auto-verify immediately.
        if state.step == "unlock" then
            if M.verifyPin(state.entered) then
                if state.grace_secs > 0 then
                    M.setGraceWindow(state.grace_secs)
                end
                closeWindow("ui")
            else
                state.entered    = ""
                state.status_msg = _("Wrong PIN")
                repaintHeader()
            end
        elseif state.step == "set" then
            state.first_pin  = state.entered
            state.entered    = ""
            state.step       = "confirm"
            state.status_msg = ""
            repaintHeader()
        elseif state.step == "confirm" then
            if state.entered == state.first_pin then
                M.setPin(state.entered)
                M.setEnabled(true)
                M.clearGraceWindow()
                closeWindow("ui")
                if on_done then on_done(true) end
                if UI.Notify and UI.Notify.toast then
                    UI.Notify.toast(_("PIN saved."), 2)
                end
            else
                state.first_pin  = nil
                state.entered    = ""
                state.step       = "set"
                state.status_msg = _("PINs did not match")
                repaintHeader()
            end
        end
    end

    local function onBackspace()
        if #state.entered > 0 then
            state.entered    = state.entered:sub(1, -2)
            state.status_msg = ""
            repaintHeader()
        end
    end

    local function onCancelSetup()
        closeWindow("ui")
        if on_done then on_done(false) end
    end

    -- 2. Square squircle numeric keypad (1-9, 0, backspace; optional Cancel in setup mode).
    local function makeDigitBtn(d)
        return _makeSquircleButton({
            w      = key_sz,
            h      = key_sz,
            pal    = pal,
            text   = d,
            face   = face_key,
            bold   = true,
            on_tap = function() onDigit(d) end,
        }, tap_targets)
    end

    local function makeRow(a, b, c)
        return HorizontalGroup:new{
            align = "center",
            a,
            HorizontalSpan:new{ width = key_gap },
            b,
            HorizontalSpan:new{ width = key_gap },
            c,
        }
    end

    local bottom_left = is_unlock
        and HorizontalSpan:new{ width = key_sz }
        or _makeSquircleButton({
            w           = key_sz,
            h           = key_sz,
            pal         = pal,
            icon_slot   = "sui_pin_cancel",
            icon_sz     = Screen:scaleBySize(24),
            vector_icon = "close",
            on_tap      = onCancelSetup,
        }, tap_targets)

    local backspace_btn = _makeSquircleButton({
        w           = key_sz,
        h           = key_sz,
        pal         = pal,
        icon_slot   = "sui_pin_backspace",
        icon_sz     = Screen:scaleBySize(28),
        vector_icon = "backspace",
        on_tap      = onBackspace,
    }, tap_targets)

    local keypad = VerticalGroup:new{
        align = "center",
        makeRow(makeDigitBtn("1"), makeDigitBtn("2"), makeDigitBtn("3")),
        VerticalSpan:new{ width = key_gap },
        makeRow(makeDigitBtn("4"), makeDigitBtn("5"), makeDigitBtn("6")),
        VerticalSpan:new{ width = key_gap },
        makeRow(makeDigitBtn("7"), makeDigitBtn("8"), makeDigitBtn("9")),
        VerticalSpan:new{ width = key_gap },
        makeRow(bottom_left, makeDigitBtn("0"), backspace_btn),
    }

    -- 3. Optional Grace-Window squircle buttons (unlock mode only: 1h / 6h / 1 day).
    local body = VerticalGroup:new{
        align = "center",
        header_area,
        VerticalSpan:new{ width = Screen:scaleBySize(22) },
        keypad,
    }

    if is_unlock then
        local grace_h     = Screen:scaleBySize(48) -- exact same height & radius as Custom Message squircle
        local grace_gap   = Screen:scaleBySize(12)
        local grace_tot_w = math.max(grid_w, Screen:scaleBySize(306))
        local grace_w     = math.floor((grace_tot_w - 2 * grace_gap) / 3)
        local grace_row

        local grace_btns = {}
        for _, opt in ipairs(GRACE_OPTIONS) do
            local _opt = opt
            grace_btns[#grace_btns + 1] = _makeSquircleButton({
                w         = grace_w,
                h         = grace_h,
                is_slim   = true,
                pal       = pal,
                text      = _opt.label(),
                face      = face_btn,
                bold      = true,
                is_active = function() return state.grace_id == _opt.id end,
                on_tap    = function()
                    if state.grace_id == _opt.id then
                        state.grace_id   = nil
                        state.grace_secs = 0
                    else
                        state.grace_id   = _opt.id
                        state.grace_secs = _opt.secs
                    end
                    if win then
                        for _, b in ipairs(grace_btns) do
                            UIManager:setDirty(win, "ui", b.dimen)
                        end
                    end
                end,
            }, tap_targets)
        end

        grace_row = HorizontalGroup:new{
            align = "center",
            grace_btns[1],
            HorizontalSpan:new{ width = grace_gap },
            grace_btns[2],
            HorizontalSpan:new{ width = grace_gap },
            grace_btns[3],
        }

        local grace_lbl = TextWidget:new{
            text    = _("Skip PIN for"),
            face    = face_detail,
            fgcolor = pal.sub,
            padding = 0,
        }

        body[#body + 1] = VerticalSpan:new{ width = Screen:scaleBySize(26) }
        body[#body + 1] = grace_lbl
        body[#body + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }
        body[#body + 1] = grace_row
    end

    local content = CenterContainer:new{
        dimen = Geom:new{ w = sw, h = sh },
        body,
    }

    win = InputContainer:new{
        dimen             = Geom:new{ w = sw, h = sh },
        covers_fullscreen = true,
        modal             = true,
        [1]               = content,
    }
    -- Single top-level hit-test for all squircle buttons (immune to group
    -- propagation quirks) plus swipe/hold swallow; `modal = true` blocks
    -- everything underneath.
    local full_rect = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    win.ges_events = {
        PinTap       = { GestureRange:new{ ges = "tap",   range = full_rect } },
        SwallowSwipe = { GestureRange:new{ ges = "swipe", range = full_rect } },
        SwallowHold  = { GestureRange:new{ ges = "hold",  range = full_rect } },
    }
    function win:onPinTap(_, ges)
        if not (ges and ges.pos) then return true end
        for _, target in ipairs(tap_targets) do
            local d = target.widget.dimen
            if d and d.x and d.y and ges.pos:intersectWith(d) then
                target.on_tap()
                return true
            end
        end
        return true
    end
    function win:onSwallowSwipe() return true end
    function win:onSwallowHold()  return true end

    function win:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        bb:paintRect(x, y, sw, sh, pal.bg)
        content:paintTo(bb, x, y)
    end

    -- If the user sleeps the device again while on the PIN screen, close this
    -- instance cleanly (without activating any grace window) and let Suspend
    -- propagate so the next wakeup presents a single clean PIN prompt.
    function win:onSuspend()
        UIManager:close(self)
        return false
    end

    function win:onCloseWidget()
        if not reordering and _active_win == self then
            _active_win = nil
        end
    end

    _active_win = win
    UIManager:show(win, "full")

    -- If SimpleUI's onOutOfScreenSaver pushes the Home Screen on the next tick
    -- ("Return to Home Screen on Wakeup"), keep the PIN screen strictly on top.
    if is_unlock then
        UIManager:nextTick(function()
            if _active_win ~= win then return end
            local stack = UIManager._window_stack
            if stack and #stack > 0 and stack[#stack].widget ~= win then
                reordering = true
                UIManager:close(win)
                UIManager:show(win, "full")
                reordering = false
            end
        end)
    end
end

function M.showUnlock()
    if _active_win ~= nil then return end
    local ok, err = pcall(_openPinScreen, "unlock")
    if not ok then
        logger.warn("simpleui: lockscreen PIN unlock failed:", err)
        _active_win = nil
    end
end

function M.showSetPinFlow(on_done)
    if _active_win ~= nil then return end
    local ok, err = pcall(_openPinScreen, "set", on_done)
    if not ok then
        logger.warn("simpleui: lockscreen PIN setup failed:", err)
        _active_win = nil
    end
end

-- ---------------------------------------------------------------------------
-- Idempotent KOReader Screensaver:close_widget() Hook
-- ---------------------------------------------------------------------------

local _orig_close_widget = nil

function M.install()
    if _orig_close_widget then return end
    local ok_ss, Screensaver = pcall(require, "ui/screensaver")
    if not (ok_ss and Screensaver and type(Screensaver.close_widget) == "function") then
        return
    end

    _orig_close_widget = Screensaver.close_widget
    Screensaver.close_widget = function(self, ...)
        local had_ss = (self.screensaver_widget ~= nil)
        local r1, r2 = _orig_close_widget(self, ...)
        if had_ss and M.shouldPrompt() then
            M.showUnlock()
        end
        return r1, r2
    end
end

function M.uninstall()
    if not _orig_close_widget then return end
    local ok_ss, Screensaver = pcall(require, "ui/screensaver")
    if ok_ss and Screensaver then
        Screensaver.close_widget = _orig_close_widget
    end
    _orig_close_widget = nil
end

return M
