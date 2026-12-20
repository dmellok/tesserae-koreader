-- Stand-ins for the KOReader modules main.lua uses, so its lifecycle and
-- refresh cycle run under plain LuaJIT. Timers and Wi-Fi never fire on their
-- own; a spec fires them with ``run_timers`` and ``wifi_up``. HTTP is answered
-- by ``k.http(req) -> status, body, headers``.
--
-- Frames use a 8 x 4 screen: 16 bytes are a packed 4 bpp frame.

local json = require("spec.support.json")

local k = {}

-- Any method call on it answers false, any call returns its argument.
local function anything()
    return setmetatable({}, {
        __index = function() return function() return false end end,
        __call = function(_, x) return x end,
    })
end

local function plain_class()
    return { new = function(_, o) return o end }
end

-- Frames go to the system's temporary folder, under the names the plugin uses.
k.dir = (os.getenv("TMPDIR") or os.getenv("TEMP") or "/tmp"):gsub("\\", "/")

-- Windows refuses to rename over an existing file; every KOReader platform
-- replaces it.
if package.config:sub(1, 1) == "\\" then
    local rename = os.rename
    rawset(os, "rename", function(from, to)
        os.remove(to)
        return rename(from, to)
    end)
end

function k.reset()
    for _, name in ipairs({ "frame.bin", "frame.bin.part", "patch.bin" }) do os.remove(k.dir .. "/tesserae-" .. name) end
    k.timers, k.refreshes, k.notes, k.requests = {}, {}, {}, {}
    k.wifi_cb, k.stored, k.flushes = nil, {}, 0
    k.reader_settings = {}
    k.screen_w, k.screen_h = 8, 4
    k.http = function() return 0, "no route" end
end
k.reset()

local modules = {
    ["ui/uimanager"] = {
        scheduleIn = function(_, s, action) k.timers[#k.timers + 1] = { s = s, action = action } end,
        tickAfterNext = function(_, action) k.timers[#k.timers + 1] = { s = 0, action = action } end,
        unschedule = function(_, action)
            assert(action ~= nil)
            for i = #k.timers, 1, -1 do
                if k.timers[i].action == action then table.remove(k.timers, i) end
            end
        end,
        show = function(_, widget) if widget.text then k.notes[#k.notes + 1] = widget.text end end,
        close = function() end,
        forceRePaint = function() end,
        setDirty = function(_, _, mode) k.refreshes[#k.refreshes + 1] = mode end,
        preventStandby = function() end,
        allowStandby = function() end,
    },
    ["ui/network/manager"] = {
        -- As KOReader does: a second attempt while one is pending is refused
        -- and its callback dropped.
        turnOnWifiAndWaitForConnection = function(_, cb)
            if not k.wifi_cb then k.wifi_cb = cb end
        end,
        runWhenOnline = function(_, cb) cb() end,
    },
    ["luasettings"] = {
        open = function()
            return { data = k.stored, saveSetting = function() end, flush = function() k.flushes = k.flushes + 1 end }
        end,
    },
    ["datastorage"] = {
        getDataDir = function() return k.dir end,
        getSettingsDir = function() return k.dir end,
    },
    ["device"] = setmetatable({
        model = "Kobo_luna",
        powerd = {},
        screen = setmetatable({
            getWidth = function() return k.screen_w end,
            getHeight = function() return k.screen_h end,
        }, { __index = function() return function() return false end end }),
    }, { __index = function() return function() return false end end }),
    ["libs/libkoreader-lfs"] = {
        attributes = function(path)
            local f = io.open(path, "rb")
            if f then f:close() return "file" end
        end,
    },
    ["ui/time"] = { now = function() return 0 end, since = function() return 0 end, to_ms = function(t) return t end },
    ["util"] = { trim = function(s) return s end },
    ["gettext"] = function(s) return s end,
    ["ffi/util"] = { template = function(s, ...)
        local args = { ... }
        return (s:gsub("%%(%d)", function(n) return tostring(args[tonumber(n)]) end))
    end },
    ["json"] = json,
    ["pluginshare"] = {},
    ["ui/widget/container/widgetcontainer"] = {
        extend = function(_, class)
            class.__index = class
            class.new = function(c, o) return setmetatable(o or {}, c) end
            return class
        end,
    },
}
for _, name in ipairs({ "ui/geometry", "ui/gesturerange", "ui/widget/imagewidget", "ui/widget/infomessage",
    "ui/widget/container/inputcontainer", "ui/widget/buttondialog", "ui/widget/multiinputdialog" }) do
    modules[name] = plain_class()
end
for _, name in ipairs({ "ui/bidi", "ui/renderimage", "logger" }) do modules[name] = anything() end
for name, module in pairs(modules) do package.preload[name] = function() return module end end

G_reader_settings = {
    readSetting = function(_, key) return k.reader_settings[key] end,
    saveSetting = function(_, key, value) k.reader_settings[key] = value end,
    delSetting = function(_, key) k.reader_settings[key] = nil end,
    isTrue = function(_, key) return k.reader_settings[key] == true end,
}

--- Load the plugin as a KOReader start does. ``stored`` is tesserae.lua.
function k.start_koreader(stored)
    k.stored = stored or k.stored
    local Plugin = dofile("tesserae.koplugin/main.lua")
    function Plugin:httpRequest(req)
        k.requests[#k.requests + 1] = req
        local status, body, headers = k.http(req)
        if req.sink_path and status == 200 then k.write(req.sink_path, body) end
        return status, body, headers or {}
    end
    return Plugin
end

--- KOReader opening a file manager or book view.
function k.open_view(Plugin)
    local view = Plugin:new({})
    view:init()
    return view
end

--- Run the timers due within ``max_s``.
function k.run_timers(max_s)
    local due = k.timers
    k.timers = {}
    for _, timer in ipairs(due) do
        if timer.s <= max_s then timer.action() else k.timers[#k.timers + 1] = timer end
    end
end

function k.wifi_up()
    local cb = k.wifi_cb
    k.wifi_cb = nil
    if cb then cb() end
end

function k.write(path, bytes)
    local f = assert(io.open(path, "wb"))
    f:write(bytes)
    f:close()
end

function k.read(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local bytes = f:read("*a")
    f:close()
    return bytes
end

return k
