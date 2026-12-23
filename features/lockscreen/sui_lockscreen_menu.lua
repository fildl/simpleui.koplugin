-- features/lockscreen/sui_lockscreen_menu.lua — SimpleUI
-- Settings menu items for the isolated Lockscreen Widgets overlay.

local Config    = require("infra/sui_config")
local Goals     = require("infra/sui_goals")
local Overlay   = require("features/lockscreen/sui_lockscreen_overlay")
local Pin       = require("features/lockscreen/sui_lockscreen_pin")
local _         = require("infra/sui_i18n").translate

local M = {}

local function _dailyGoalLabel()
    local mins = Goals.getUnits("daily")
    if mins <= 0 then return _("Off") end
    return string.format(_("%d min"), mins)
end

local function _messagePreviewLabel()
    local msg = Overlay.getMessage()
    if msg == "" then return _("Not set") end
    if #msg > 24 then
        local cut = 23
        while cut > 1 do
            local b = msg:byte(cut + 1)
            if not b or b < 0x80 or b >= 0xC0 then break end
            cut = cut - 1
        end
        return msg:sub(1, cut) .. "…"
    end
    return msg
end

local function _promptCustomMessage(on_saved)
    require("features/dialogs/sui_dialogs").prompt{
        title       = _("Custom Message"),
        description = _("Text shown in the box below the reading widgets."),
        value       = Overlay.getMessage(),
        ok_text     = _("Save"),
        allow_empty = true,
        on_submit   = function(text)
            Overlay.setMessage(text)
            if on_saved then on_saved() end
        end,
    }
end

--- Returns the menu item list for SimpleUI Settings ▸ Home Screen ▸ Lockscreen.
function M.makeMenuItems(ctx_menu)
    local function refresh(touchmenu)
        if ctx_menu and ctx_menu.refresh then
            ctx_menu.refresh()
        elseif touchmenu and touchmenu.updateItems then
            touchmenu:updateItems()
        end
    end

    local items = {
        {
            text           = _("Enable Lockscreen Widgets"),
            help_text      = _("Overlay floating squircle widgets (daily reading goal and current streak) on top of KOReader's screensaver image."),
            checked_func   = Overlay.isEnabled,
            keep_menu_open = true,
            separator      = true,
            callback       = function(touchmenu)
                Overlay.setEnabled(not Overlay.isEnabled())
                refresh(touchmenu)
            end,
        },
        Config.makeSpinItem{
            text_func     = function() return _("Daily Reading Goal") end,
            title         = _("Daily Reading Goal"),
            info          = _("Minutes per day:"),
            unit          = _(" min"),
            value_min     = 0,
            value_max     = 360,
            value_step    = 5,
            default_value = 0,
            get           = function() return Goals.getUnits("daily") end,
            set           = function(v) Goals.setUnits("daily", v) end,
            value_func    = _dailyGoalLabel,
            enabled_func  = Overlay.isEnabled,
            refresh       = refresh,
        },
        {
            text           = _("Show Current Streak"),
            help_text      = _("Display a second squircle widget next to the daily goal showing your active reading streak."),
            checked_func   = Overlay.getShowStreak,
            enabled_func   = Overlay.isEnabled,
            keep_menu_open = true,
            callback       = function(touchmenu)
                Overlay.setShowStreak(not Overlay.getShowStreak())
                refresh(touchmenu)
            end,
        },
        {
            text           = _("Show Custom Message"),
            help_text      = _("Display an optional full-width squircle below the reading widgets with your custom message."),
            checked_func   = Overlay.getShowMessage,
            enabled_func   = Overlay.isEnabled,
            keep_menu_open = true,
            callback       = function(touchmenu)
                local enable = not Overlay.getShowMessage()
                Overlay.setShowMessage(enable)
                refresh(touchmenu)
                if enable and Overlay.getMessage() == "" then
                    _promptCustomMessage(function() refresh(touchmenu) end)
                end
            end,
        },
        {
            text           = _("Custom Message"),
            value_func     = _messagePreviewLabel,
            mandatory_func = _messagePreviewLabel,
            enabled_func   = Overlay.isEnabled,
            keep_menu_open = true,
            separator      = true,
            callback       = function(touchmenu)
                _promptCustomMessage(function() refresh(touchmenu) end)
            end,
        },
        Config.makeRadioSubmenuItem{
            text         = _("Position"),
            enabled_func = Overlay.isEnabled,
            options      = {
                { value = "bottom", label = _("Bottom") },
                { value = "top",    label = _("Top") },
            },
            get          = Overlay.getPosition,
            set          = Overlay.setPosition,
            refresh      = refresh,
        },
        Config.makeSpinItem{
            text_func     = function() return _("Vertical Offset") end,
            title         = _("Vertical Offset"),
            info          = _("Distance from the top or bottom edge (% of screen height).\nDefault is 7% (56 px on 600×800)."),
            unit          = "%",
            value_min     = Overlay.MARGIN_MIN,
            value_max     = Overlay.MARGIN_MAX,
            value_step    = 1,
            default_value = Overlay.MARGIN_DEF,
            get           = Overlay.getMarginPct,
            set           = Overlay.setMarginPct,
            enabled_func  = Overlay.isEnabled,
            refresh       = refresh,
        },
        Config.makeRadioSubmenuItem{
            text         = _("Card Style"),
            enabled_func = Overlay.isEnabled,
            separator    = true,
            options      = {
                { value = "card",       label = _("Floating Card") },
                { value = "borderless", label = _("Borderless") },
            },
            get          = Overlay.getSurface,
            set          = Overlay.setSurface,
            refresh      = refresh,
        },
        {
            text         = _("Preview Lockscreen"),
            help_text    = _("Preview the floating squircle widgets over your configured screensaver image. Tap anywhere to close."),
            enabled_func = Overlay.isEnabled,
            separator    = true,
            callback     = function()
                Overlay.showPreview()
            end,
        },
        {
            text           = _("PIN Lock on Wakeup"),
            help_text      = _("Ask for a 4-digit PIN when waking the device from sleep. Independent of Lockscreen Widgets."),
            checked_func   = Pin.isEnabled,
            keep_menu_open = true,
            callback       = function(touchmenu)
                if Pin.isEnabled() then
                    Pin.setEnabled(false)
                    refresh(touchmenu)
                elseif Pin.hasPin() then
                    Pin.setEnabled(true)
                    refresh(touchmenu)
                else
                    Pin.showSetPinFlow(function() refresh(touchmenu) end)
                end
            end,
        },
        {
            text           = _("Change PIN"),
            enabled_func   = Pin.isEnabled,
            keep_menu_open = true,
            callback       = function(touchmenu)
                Pin.showSetPinFlow(function() refresh(touchmenu) end)
            end,
        },
    }
    return items
end

return M
