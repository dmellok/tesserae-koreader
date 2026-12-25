-- main.lua against stand-ins for KOReader: what survives a hide, a closed
-- view or a failed step, and which repaints flash.
local t = require("spec.support.t")
local json = require("spec.support.json")
local k = require("spec.support.koreader")

local FRAME_A, FRAME_B = string.rep("\1", 16), string.rep("\2", 16)
local KEPT = k.dir .. "/tesserae-frame.bin"

local function paired(overrides)
    local s = {
        server_url = "http://home:8765", device_id = "kobo", device_token = "token", install_suffix = "x",
        enabled = true, sleep_between = false, wifi_off_between = false, interval_s = 60,
    }
    for key, value in pairs(overrides or {}) do s[key] = value end
    return s
end

-- A server with one frame on offer. Fields can be changed between refreshes.
local function server(fields)
    local srv = { bytes = FRAME_A, id = "a", interval = 60 }
    for key, value in pairs(fields or {}) do srv[key] = value end
    k.http = function(req)
        if srv.down then return 0, "no route" end
        if req.url:find("/status") then
            return 200, json.encode({ next_poll_s = srv.interval, config = { sleep_interval_s = srv.interval }, overlay_patches = srv.patch })
        elseif req.url:find("/frame/patch") then
            return 200, srv.blob
        elseif req.url:find("/frame") then
            if req.headers["If-None-Match"] == srv.id then return 304, "", { etag = srv.id } end
            return 200, json.encode({ url = "http://home:8765/renders/x", format = "bin", native_w = 8, native_h = 4 }), { etag = srv.id }
        elseif req.url:find("/renders/") then
            return 200, srv.bytes
        end
        return srv.register_status or 200, json.encode({ device_id = "new", device_token = "new-token", config = {} })
    end
    return srv
end

-- A started reader with the first frame on screen.
local function showing(overrides, fields)
    k.reset()
    local srv = server(fields)
    local view = k.open_view(k.start_koreader(paired(overrides)))
    k.run_timers(3)
    k.wifi_up()
    return view, srv
end

local function refresh(view, stroke)
    view:refresh(stroke ~= nil, stroke)
    k.wifi_up()
end

local function count(pattern)
    local n = 0
    for _, req in ipairs(k.requests) do if req.url:find(pattern) then n = n + 1 end end
    return n
end

t.describe("starting and hiding", function()
    t.it("stays hidden when KOReader starts after Hide", function()
        local view = showing({ enabled = false })
        t.eq(view.settings.show_on_start, false)
        t.eq(view.dashboard, nil)
        t.eq(view.settings.enabled, false)
        t.eq(#k.requests, 0)
    end)

    t.it("shows the dashboard when KOReader starts, even after Hide, when set to", function()
        local view = showing({ enabled = false, show_on_start = true })
        t.truthy(view.dashboard)
        t.eq(view.settings.enabled, true)
    end)

    t.it("does not bring a hidden dashboard back with the next view", function()
        k.reset()
        server()
        local plugin = k.start_koreader(paired())
        local view = k.open_view(plugin)
        view:stop()
        k.run_timers(3)
        local book = k.open_view(plugin)
        k.run_timers(3)
        t.eq(k.wifi_cb, nil)
        t.eq(book.dashboard, nil)
    end)

    t.it("stays hidden when Wi-Fi comes up after Hide", function()
        k.reset()
        server()
        local view = k.open_view(k.start_koreader(paired()))
        k.run_timers(3)
        view:stop()
        k.wifi_up()
        t.eq(view.dashboard, nil)
        t.eq(view.in_cycle, false)
        t.eq(#k.requests, 0)
    end)

    t.it("shows again after Hide and Show while Wi-Fi connects", function()
        k.reset()
        server()
        local view = k.open_view(k.start_koreader(paired()))
        k.run_timers(3)
        view:stop()
        view:start(true)
        k.wifi_up()
        t.truthy(view.dashboard)
    end)

    t.it("hands the start over to a book opened in its first seconds", function()
        k.reset()
        server()
        local plugin = k.start_koreader(paired({ enabled = false, show_on_start = true }))
        local files = k.open_view(plugin)
        files:onCloseWidget()
        local book = k.open_view(plugin)
        k.run_timers(3)
        k.wifi_up()
        t.eq(files.dashboard, nil)
        t.truthy(book.dashboard)
    end)

    t.it("leaves nothing running in a closed view", function()
        k.reset()
        server()
        local view = k.open_view(k.start_koreader(paired()))
        k.run_timers(3)
        view:onCloseWidget()
        k.wifi_up()
        k.run_timers(1000)
        t.eq(#k.timers, 0)
        t.eq(#k.requests, 0)
    end)

    t.it("holds the sleep screen and its message, and puts both back", function()
        k.reset()
        server()
        k.reader_settings = { screensaver_type = "cover", screensaver_show_message = true }
        local view = k.open_view(k.start_koreader(paired()))
        k.run_timers(3)
        t.eq(k.reader_settings.screensaver_type, "disable")
        t.eq(k.reader_settings.screensaver_show_message, false)
        view:stop()
        t.eq(k.reader_settings.screensaver_type, "cover")
        t.eq(k.reader_settings.screensaver_show_message, true)
    end)

    t.it("holds the message for a reader whose sleep screen an earlier version held", function()
        k.reset()
        server()
        k.reader_settings = { screensaver_type = "disable", screensaver_show_message = true }
        k.open_view(k.start_koreader(paired({ sleep_screen_held = true, saved_screensaver_type = "cover" })))
        k.run_timers(3)
        t.eq(k.reader_settings.screensaver_show_message, false)
        t.eq(k.stored.saved_screensaver_type, "cover")
    end)
end)

t.describe("repaints", function()
    t.it("flash first and after eight others, but never on a touch", function()
        local view = showing()
        for _ = 1, 8 do view:paintFile(KEPT, view.settings.last_frame) end
        view:paintFile(KEPT, view.settings.last_frame, nil, true)
        view:paintFile(KEPT, view.settings.last_frame)
        t.eq(table.concat(k.refreshes, " "), "full" .. string.rep(" ui", 9) .. " full")
    end)

    t.it("flash on an unchanged refresh once eight went without, but not on an unchanged touch", function()
        local view = showing()
        for _ = 1, 8 do view:paintFile(KEPT, view.settings.last_frame) end
        k.refreshes = {}
        refresh(view, { x0 = 0, y0 = 0, x1 = 0, y1 = 0 })
        t.eq(#k.refreshes, 0)
        refresh(view)
        t.eq(table.concat(k.refreshes, " "), "full")
        t.eq(view.partial_refreshes, 0)
        refresh(view)
        t.eq(table.concat(k.refreshes, " "), "full")
    end)
end)

t.describe("touch", function()
    local function reported(frame, from, to)
        local view = showing()
        local stroke
        view.refresh = function(_, _, s) stroke = s end
        view.settings.last_frame = frame
        view:onDashboardTouch(from, to)
        return stroke and table.concat({ stroke.x0, stroke.y0, stroke.x1, stroke.y1 }, ",")
    end

    t.it("stays inside a turned frame at the screen's far edge", function()
        t.eq(reported({ format = "bin", native_w = 4, native_h = 8 }, { x = 8, y = 4 }, { x = -1, y = 0 }), "0,7,3,0")
    end)

    t.it("is not turned for a PNG, which is scaled instead", function()
        t.eq(reported({ format = "png", native_w = 4, native_h = 8 }, { x = 1, y = 1 }, { x = 1, y = 1 }), nil)
        t.eq(reported({ format = "png", native_w = 8, native_h = 4 }, { x = 5, y = 3 }, { x = 5, y = 3 }), "5,3,5,3")
    end)
end)

t.describe("page-turn keys", function()
    t.it("count on across restarts, and their answer does not flash", function()
        local view, srv = showing()
        for _ = 1, 8 do view:paintFile(KEPT, view.settings.last_frame) end
        local before = k.flushes
        k.requests, k.refreshes = {}, {}
        srv.bytes, srv.id = FRAME_B, "b"
        view.dashboard.onKeyPress(nil, { key = "RPgFwd" })
        t.eq(k.flushes, before + 1)
        k.wifi_up()
        t.truthy(k.requests[2].url:find("button=right&button_key=rpgfwd&button_event_id=1", 1, true))
        t.eq(table.concat(k.refreshes, " "), "ui")
    end)
end)

t.describe("the refresh cycle", function()
    t.it("writes settings only when something changed", function()
        local view, srv = showing()
        local before = k.flushes
        for _ = 1, 3 do refresh(view) end
        t.eq(k.flushes, before)
        srv.interval = 300
        refresh(view)
        t.eq(k.flushes, before + 1)
        t.eq(view.settings.interval_s, 300)
        srv.bytes, srv.id = FRAME_B, "b"
        refresh(view)
        t.eq(k.flushes, before + 2)
        t.eq(view.settings.etag, "b")
    end)

    t.it("stops after a heartbeat that reached no server", function()
        local view, srv = showing()
        srv.down = true
        k.requests = {}
        refresh(view)
        t.eq(#k.requests, 1)
        t.eq(view.last_error, "no route")
        t.eq(view.in_cycle, false)
    end)

    t.it("still asks for the frame when only the heartbeat was refused", function()
        local view = showing()
        local http = k.http
        k.http = function(req)
            if req.url:find("/status") then return 500, "" end
            return http(req)
        end
        k.requests = {}
        refresh(view)
        t.eq(#k.requests, 2)
    end)

    t.it("keeps the last good frame when the next one is damaged", function()
        local view, srv = showing()
        srv.bytes, srv.id = "short", "b"
        refresh(view)
        t.eq(k.read(KEPT), FRAME_A)
        t.eq(view.settings.etag, "a")
        t.eq(k.read(KEPT .. ".part"), nil)
        srv.bytes = FRAME_B
        refresh(view)
        t.eq(k.read(KEPT), FRAME_B)
        t.eq(view.settings.etag, "b")
    end)

    t.it("asks for the whole frame after a patch it could not apply", function()
        local view, srv = showing()
        srv.patch = { schema = 2, format = "fb-rect", frame_digest = "a", seq = 1, url = "/api/v1/device/kobo/frame/patch/p",
            rects = { { x = 0, y = 0, w = 2, h = 1, offset = 0, len = 1 } } }
        srv.blob = "\7"
        os.remove(KEPT)
        refresh(view)
        t.eq(count("/frame/patch"), 1)
        t.eq(k.read(KEPT), FRAME_A)
        t.eq(view.settings.etag, "a")
    end)
end)

t.describe("pairing with another server", function()
    local function pair(view)
        view.identity = function() return { gamut = "gray_16", panel_w = 8, panel_h = 4 } end
        k.requests = {}
        view:pair("http://other", "123")
    end

    t.it("leaves the working pairing alone when it fails", function()
        local view = showing(nil, { register_status = 403 })
        pair(view)
        t.eq(view.settings.server_url, "http://home:8765")
        t.eq(view.settings.device_token, "token")
        t.eq(view.settings.etag, "a")
        t.eq(k.read(KEPT), FRAME_A)
    end)

    t.it("takes the new identity, drops the old frame and never shows it the old token", function()
        local view = showing()
        pair(view)
        t.truthy(k.requests[1].url:find("^http://other/"))
        t.eq(k.requests[1].headers.Authorization, nil)
        t.eq(view.settings.server_url, "http://other")
        t.eq(view.settings.device_token, "new-token")
        t.eq(view.settings.etag, nil)
        t.eq(k.read(KEPT), nil)
    end)
end)

k.reset()
