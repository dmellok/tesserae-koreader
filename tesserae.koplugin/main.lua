-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Copyright (C) 2026 Kayden D'Mello
--
-- Tesserae for KOReader.
--
-- Turns a jailbroken Kindle, a Kobo, or any other e-reader running KOReader
-- into a Tesserae panel. Pair once with a claim code from a self-hosted
-- Tesserae server or from Tesserae Cloud; from then on the reader fetches its
-- frame on the interval the server sets, paints it, reports its battery, and
-- sleeps until the next one.
--
-- Files:
--   protocol.lua  the REST device protocol (pure Lua, tested)
--   frame.lua     packed frame -> blit buffer (pure Lua + ffi, tested)
--   wake.lua      hardware wake vs software timer, suspend handling
--   main.lua      this file: KOReader glue, menu, settings, the refresh cycle

local BD = require("ui/bidi")
local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LuaSettings = require("luasettings")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local PluginShare = require("pluginshare")
local RenderImage = require("ui/renderimage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local time = require("ui/time")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local Screen = Device.screen

-- Sibling modules live next to this file; KOReader's package.path does not
-- include the plugin folder, so resolve them by hand.
local plugin_dir = (debug.getinfo(1, "S").source:match("^@(.+)$") or ""):match("(.*/)") or "./"
local Protocol = dofile(plugin_dir .. "protocol.lua")
local Frame = dofile(plugin_dir .. "frame.lua")
local Wake = dofile(plugin_dir .. "wake.lua")

local DEFAULT_SERVER = "https://cloud.tesserae.ink"
local HTTP_TIMEOUT_S = 25
-- A frame request can sit behind the server's render gate (45 s on Tesserae
-- Cloud) and then the render itself; 25 s cut those off as "timeout".
local FRAME_TIMEOUT_S = 75
local IMAGE_TIMEOUT_S = 90
local MIN_INTERVAL_S = 60
local RETRY_S = 300
-- How long to wait for KOReader to report Wi-Fi up before giving the cycle
-- up. KOReader's own connectivity check stops after 45 s without calling us
-- back, and a busy network manager never calls back at all.
local WIFI_WAIT_S = 90
-- Partial refreshes leave ghosting behind; after this many in a row the next
-- one that does not answer a touch or a key repaints the whole screen. The
-- figure is the server's own guidance for patch clients.
local PARTIALS_BEFORE_FULL = 8

-- Candidate CA bundles: KOReader ships one under its data directory on every
-- platform; the others are common system paths for the emulator.
local CA_BUNDLE_CANDIDATES = {
    function() return DataStorage:getDataDir() .. "/ca-bundle.crt" end,
    function() return "./data/ca-bundle.crt" end,
    function() return "/etc/ssl/certs/ca-certificates.crt" end,
    function() return "/etc/ssl/cert.pem" end,
}

local function trim_url(url)
    return (tostring(url or ""):gsub("/+$", ""))
end

-- KOReader loads this file once per run but calls init again for every file
-- manager and book it opens. With "Show dashboard when KOReader starts" on,
-- this stays true until the dashboard was first shown or hidden, so the start
-- survives a book opened in its first seconds.
local koreader_starting = true

local Tesserae = WidgetContainer:extend{
    name = "tesserae",
    is_doc_only = false,
}

-- ---------------------------------------------------------------------------
-- Settings

function Tesserae:loadSettings()
    self.settings_file = LuaSettings:open(DataStorage:getSettingsDir() .. "/tesserae.lua")
    local s = self.settings_file.data or {}
    self.settings = s
    if s.server_url == nil then s.server_url = DEFAULT_SERVER end
    if s.enabled == nil then s.enabled = false end
    if s.sleep_between == nil then s.sleep_between = true end
    if s.wifi_off_between == nil then s.wifi_off_between = true end
    if s.tls_verify == nil then s.tls_verify = true end
    if s.show_on_start == nil then s.show_on_start = false end
    if s.interval_s == nil then s.interval_s = 900 end
    if not s.install_suffix then
        math.randomseed(os.time() + math.floor((os.clock() * 1000) % 1000))
        s.install_suffix = string.format("%06x", math.random(0, 0xffffff))
    end
end

function Tesserae:saveSettings()
    if not self.settings_file then return end
    for k, v in pairs(self.settings) do self.settings_file:saveSetting(k, v) end
    self.settings_file:flush()
end

function Tesserae:isPaired()
    return type(self.settings.device_id) == "string" and type(self.settings.device_token) == "string" and self.settings.device_token ~= ""
end

-- ---------------------------------------------------------------------------
-- Lifecycle

function Tesserae:init()
    self:loadSettings()
    self.wake = Wake.new({ Device = Device, UIManager = UIManager, logger = logger, PluginShare = PluginShare })
    self.in_cycle = false
    self.last_error = nil
    self.ca_bundle = self:findCaBundle()
    self.refresh_task = function() self:refresh(false) end
    if self.ui and self.ui.menu then self.ui.menu:registerToMainMenu(self) end
    koreader_starting = koreader_starting and self.settings.show_on_start and self:isPaired()
    if koreader_starting or (self.settings.enabled and self:isPaired()) then
        -- A restart while the dashboard was on, or, with "Show dashboard when
        -- KOReader starts" on, any start of a paired reader, where Hide only
        -- lasts until the next start. Take over the screen shortly after
        -- KOReader is up, on the reader's idle path.
        self.start_task = function() self:start(false) end
        UIManager:scheduleIn(3, self.start_task)
    end
end

function Tesserae:onCloseWidget()
    -- A Wi-Fi callback or timer of this instance can still fire later, next to
    -- the instance KOReader made for the next view; the cycle checks this.
    self.closed = true
    if self.start_task then UIManager:unschedule(self.start_task) end
    self.wake:cancel()
    self.wake:release_awake()
    self:closeDashboard()
end

--- KOReader is about to suspend. In awake mode our timer would stall; we let
-- it and catch up on resume. In rtc mode the alarm is already armed.
function Tesserae:onSuspend()
    self.suspended_at = os.time()
end

function Tesserae:onResume()
    if not (self.settings.enabled and self:isPaired()) then return end
    -- A user woke the reader (or the alarm did, on a device where KOReader
    -- does not run our task itself). If the refresh is overdue, run it.
    local due = self.next_due_at
    if due and os.time() >= due - 5 and not self.in_cycle then
        UIManager:scheduleIn(2, self.refresh_task)
    end
end

-- ---------------------------------------------------------------------------
-- Transport

function Tesserae:findCaBundle()
    for _, f in ipairs(CA_BUNDLE_CANDIDATES) do
        local ok, path = pcall(f)
        if ok and path and lfs.attributes(path, "mode") == "file" then return path end
    end
    return nil
end

--- The HTTP function Protocol expects: req -> status, body, headers.
-- TLS is verified against the CA bundle when one is found and the user has
-- not switched verification off; otherwise the request is still made, and
-- the status screen says so.
function Tesserae:httpRequest(req)
    local http = require("socket.http")
    local https = require("ssl.https")
    local ltn12 = require("ltn12")
    local sink_table = {}
    local file
    local sink
    if req.sink_path then
        file = io.open(req.sink_path, "wb")
        if not file then return 0, "cannot write " .. tostring(req.sink_path), {} end
        sink = ltn12.sink.file(file)
    else
        sink = ltn12.sink.table(sink_table)
    end
    local is_https = req.url:match("^https://") ~= nil
    local timeout = (req.sink_path and IMAGE_TIMEOUT_S) or (req.slow and FRAME_TIMEOUT_S) or HTTP_TIMEOUT_S
    http.TIMEOUT = timeout
    https.TIMEOUT = timeout
    local request = {
        url = req.url,
        method = req.method or "GET",
        headers = req.headers or {},
        sink = sink,
        source = req.body and ltn12.source.string(req.body) or nil,
    }
    if is_https then
        request.protocol = "any"
        request.options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" }
        if self.settings.tls_verify and self.ca_bundle then
            request.verify = "peer"
            request.cafile = self.ca_bundle
            self.tls_verified = true
        else
            request.verify = "none"
            self.tls_verified = false
        end
    end
    local client = is_https and https or http
    local ok, status, headers = client.request(request)
    if req.sink_path then
        -- ltn12.sink.file closes the handle on nil; make sure of it either way.
        pcall(function() file:close() end)
    end
    if not ok then
        if req.sink_path then os.remove(req.sink_path) end
        local reason = tostring(status or "network request failed")
        -- LuaSocket's whole explanation is the word "timeout"; say what timed out.
        if reason == "timeout" or reason == "wantread" then
            reason = T(_("no answer from the server within %1 s"), timeout)
        end
        return 0, reason, {}
    end
    local lowered = {}
    for k, v in pairs(headers or {}) do lowered[string.lower(k)] = v end
    return tonumber(status) or 0, table.concat(sink_table), lowered
end

--- A protocol client for ``pairing`` (server_url, device_id, device_token),
-- the current one by default.
function Tesserae:client(pairing)
    pairing = pairing or self.settings
    return Protocol.new({
        base_url = pairing.server_url,
        http = function(req) return self:httpRequest(req) end,
        json = require("json"),
        device_id = pairing.device_id,
        token = pairing.device_token,
    })
end

-- ---------------------------------------------------------------------------
-- Pairing

--- Whether this reader shows colour, as KOReader sees it.
-- Returns "on" when frames can be drawn in colour, "off" when the screen is
-- colour but KOReader's own colour rendering switch is off, and nil for a
-- greyscale reader. Every call is wrapped so a KOReader build without one
-- of these methods counts as grey rather than failing.
--
--   Device:hasColorScreen()   the device flag (Kobo Libra Colour, Clara Colour)
--   Screen.isColorEnabled()   that flag gated by the user's "color_rendering" setting
--   Screen.bb:isRGB()         the framebuffer takes colour pixels (BBRGB32 on Kobo)
function Tesserae:colourState()
    local ok, has = pcall(function() return Device:hasColorScreen() end)
    if not (ok and has) then return nil end
    local ok_bb, rgb = pcall(function() return Screen.bb:isRGB() end)
    if ok_bb and rgb == false then return nil end
    local ok_en, enabled = pcall(function() return Screen.isColorEnabled() end)
    if ok_en and enabled == false then return "off" end
    return "on"
end

function Tesserae:hasColour()
    return self:colourState() == "on"
end

function Tesserae:identity()
    local w, h = Screen:getWidth(), Screen:getHeight()
    return {
        device_id = self.settings.device_id or Protocol.device_id(Device.model, self.settings.install_suffix),
        panel_w = w,
        panel_h = h,
        gamut = Protocol.gamut_for(w, self:hasColour()),
        model = tostring(Device.model or "koreader"),
        fw_version = Protocol.VERSION,
    }
end

function Tesserae:showPairDialog()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Pair with Tesserae"),
        fields = {
            {
                description = _("Server"),
                text = self.settings.server_url or DEFAULT_SERVER,
                hint = DEFAULT_SERVER,
            },
            {
                description = _("Claim code (Settings › Panels › New claim code)"),
                text = "",
                hint = _("12345678"),
                input_type = "number",
            },
        },
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = _("Pair"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local server = util.trim(fields[1] or "")
                        local code = util.trim(tostring(fields[2] or ""))
                        if server == "" then server = DEFAULT_SERVER end
                        if not server:match("^https?://") then server = "https://" .. server end
                        if code == "" then
                            UIManager:show(InfoMessage:new{ text = _("Enter the claim code shown in Tesserae.") })
                            return
                        end
                        UIManager:close(dialog)
                        self:pair(server, code)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Tesserae:pair(server, code)
    local identity = self:identity()
    if not identity.gamut then
        UIManager:show(InfoMessage:new{ text = T(_("This screen is %1 pixels wide, which Tesserae cannot pack. Rotate the screen and try again."), identity.panel_w) })
        return
    end
    -- Nothing is stored until the server accepts, so a failed attempt leaves
    -- the pairing that works. Tesserae Cloud lets a reader re-key its own id
    -- only when the request carries the current token; another server must
    -- not see that token.
    local same_server = trim_url(server) == trim_url(self.settings.server_url)
    local candidate = { server_url = server, device_token = same_server and self.settings.device_token or nil }
    NetworkMgr:runWhenOnline(function()
        local busy = InfoMessage:new{ text = _("Pairing…") }
        UIManager:show(busy)
        UIManager:forceRePaint()
        local result, err = self:client(candidate):register(code, identity)
        UIManager:close(busy)
        if not result then
            self.last_error = err.message
            UIManager:show(InfoMessage:new{ text = T(_("Pairing failed: %1"), err.message), timeout = 8 })
            return
        end
        self.settings.server_url = server
        self.settings.device_id = result.device_id
        self.settings.device_token = result.device_token
        self.settings.paired_at = os.time()
        self.settings.gamut = identity.gamut
        -- The kept frame belongs to the pairing before this one.
        self.settings.etag = nil
        self:forgetCachedFrame()
        if type(result.config.sleep_interval_s) == "number" then
            self.settings.interval_s = math.max(MIN_INTERVAL_S, result.config.sleep_interval_s)
        end
        self.last_error = nil
        self:saveSettings()
        UIManager:show(InfoMessage:new{
            text = T(_("Paired as %1.\n\nAssign it a dashboard in Tesserae, then choose Show dashboard."), result.device_id),
            timeout = 8,
        })
    end)
end

function Tesserae:unpair()
    self:stop()
    self.settings.device_id = nil
    self.settings.device_token = nil
    self.settings.etag = nil
    self.settings.paired_at = nil
    self.settings.gamut = nil
    self:forgetCachedFrame()
    self:saveSettings()
    UIManager:show(InfoMessage:new{ text = _("Unpaired. Remove the panel in Tesserae too if you will not pair it again."), timeout = 6 })
end

-- ---------------------------------------------------------------------------
-- Start / stop

--- Take over the screen and begin the refresh cycle.
function Tesserae:start(interactive)
    if not self:isPaired() then
        if interactive then self:showPairDialog() end
        return
    end
    koreader_starting = false
    self.settings.enabled = true
    self:saveSettings()
    self:holdSleepScreen()
    if self.wake:mode(self.settings.sleep_between) == "awake" then
        self.wake:hold_awake()
    else
        -- The setting may just have been switched on: let go of an awake hold.
        self.wake:release_awake()
    end
    local no_rtc = self.wake:rtc_missing_reason()
    if no_rtc then logger.info("Tesserae: no hardware wake, staying awake between refreshes:", no_rtc) end
    -- Put the last frame back straight away, before Wi-Fi: after a KOReader
    -- restart or a Hide/Show the server answers "unchanged" and would
    -- otherwise leave the screen empty until the dashboard next changes.
    if not self.dashboard then self:paintCachedFrame() end
    self:refresh(interactive)
end

function Tesserae:stop()
    koreader_starting = false
    self.settings.enabled = false
    self:saveSettings()
    if self.start_task then UIManager:unschedule(self.start_task) end
    self.wake:cancel()
    self.wake:release_awake()
    self.next_due_at = nil
    self:releaseSleepScreen()
    self:closeDashboard()
end

--- KOReader paints its own sleep screen over ours when the reader suspends.
-- "disable" keeps whatever is on the panel, unless the sleep screen message is
-- on too. The user's own choices are remembered and put back when the
-- dashboard is switched off. The message is checked on its own because an
-- earlier version held only the type.
function Tesserae:holdSleepScreen()
    if not self.settings.sleep_screen_held then
        self.settings.saved_screensaver_type = G_reader_settings:readSetting("screensaver_type")
        self.settings.sleep_screen_held = true
        G_reader_settings:saveSetting("screensaver_type", "disable")
        self:saveSettings()
    end
    if self.settings.saved_screensaver_message == nil then
        self.settings.saved_screensaver_message = G_reader_settings:isTrue("screensaver_show_message")
        G_reader_settings:saveSetting("screensaver_show_message", false)
        self:saveSettings()
    end
end

function Tesserae:releaseSleepScreen()
    if not self.settings.sleep_screen_held then return end
    if self.settings.saved_screensaver_type ~= nil then
        G_reader_settings:saveSetting("screensaver_type", self.settings.saved_screensaver_type)
    else
        G_reader_settings:delSetting("screensaver_type")
    end
    if self.settings.saved_screensaver_message ~= nil then
        G_reader_settings:saveSetting("screensaver_show_message", self.settings.saved_screensaver_message)
        self.settings.saved_screensaver_message = nil
    end
    self.settings.sleep_screen_held = nil
    self.settings.saved_screensaver_type = nil
    self:saveSettings()
end

-- ---------------------------------------------------------------------------
-- The refresh cycle

function Tesserae:batteryPct()
    local ok, powerd = pcall(Device.getPowerDevice, Device)
    if ok and powerd and powerd.getCapacity then
        local ok2, pct = pcall(powerd.getCapacity, powerd)
        if ok2 and type(pct) == "number" then return pct end
    end
    return nil
end

function Tesserae:note(msg, timeout)
    if not msg then return end
    UIManager:show(InfoMessage:new{ text = msg, timeout = timeout or 4 })
end

--- One log line with the power and Wi-Fi state, to tell apart a refresh that
-- ran with the reader awake from one that ran in its screen-saver state after
-- a hardware alarm, where Wi-Fi may not come back.
function Tesserae:logRadioState(when)
    local function ask(obj, method)
        if not (obj and obj[method]) then return "?" end
        local ok, v = pcall(obj[method], obj)
        if not ok then return "?" end
        return tostring(v)
    end
    logger.info("Tesserae:", when .. ":",
        "power state", ask(Device.powerd, "getPowerdState"),
        "Wi-Fi on", ask(NetworkMgr, "isWifiOn"),
        "connected", ask(NetworkMgr, "isConnected"),
        "wake mode", self.wake:mode(self.settings.sleep_between))
end

--- One refresh: bring Wi-Fi up, run the cycle, then schedule the next.
-- ``stroke`` is a touch on the dashboard to report with the frame request,
-- ``press`` a page-turn key; a refresh carries at most one of them.
function Tesserae:refresh(interactive, stroke, press)
    if self.in_cycle then
        logger.info("Tesserae: refresh already in progress")
        return
    end
    if self.closed or not (self.settings.enabled and self:isPaired()) then return end
    self.in_cycle = true
    self.wake:cancel()
    self.wake:kindle_hold(true)
    local started = os.time()
    self.cycle_gen = (self.cycle_gen or 0) + 1
    local gen = self.cycle_gen
    local watchdog
    local function run()
        UIManager:unschedule(watchdog)
        -- Hidden while Wi-Fi was connecting. Hide leaves the cycle pending
        -- rather than ending it, so that showing the dashboard again meanwhile
        -- still gets this callback: KOReader refuses a second connection
        -- attempt and would never call back for it.
        if self.closed or not self.settings.enabled then
            self:finishCycle()
            return
        end
        if gen ~= self.cycle_gen then
            -- Wi-Fi came up after the watchdog gave this cycle up. Nothing is
            -- running now, so use the connection rather than waste it.
            if not self.in_cycle then self:refresh(interactive) end
            return
        end
        local ok, err = pcall(function() self:cycle(interactive, stroke, press) end)
        if not ok then
            logger.err("Tesserae: cycle failed:", err)
            self.last_error = tostring(err)
            self:finishCycle(RETRY_S, interactive)
        end
    end
    -- KOReader calls back once Wi-Fi is up. It does not call back when its
    -- connectivity check gives up, nor when another connection attempt is
    -- already in flight, and this cycle would then stay "in progress" for
    -- good and every later refresh would return at the top. The watchdog
    -- ends the cycle instead and retries later.
    watchdog = function()
        if gen ~= self.cycle_gen or not self.in_cycle then return end
        logger.warn("Tesserae: Wi-Fi did not come up within", WIFI_WAIT_S, "s")
        self:logRadioState("at the Wi-Fi timeout")
        self.last_error = _("Wi-Fi did not connect")
        if interactive then self:note(T(_("Tesserae: %1"), self.last_error), 6) end
        self:finishCycle(RETRY_S, interactive)
    end
    UIManager:scheduleIn(WIFI_WAIT_S, watchdog)
    if not interactive then self:logRadioState("at the start of a timed refresh") end
    -- turnOnWifiAndWaitForConnection returns false when it could not even
    -- start; then the callback never comes and we must reschedule ourselves.
    local status = NetworkMgr:turnOnWifiAndWaitForConnection(function()
        logger.dbg("Tesserae: Wi-Fi ready after", os.time() - started, "s")
        run()
    end)
    if status == false then
        UIManager:unschedule(watchdog)
        self.last_error = _("Wi-Fi could not be turned on")
        self:finishCycle(RETRY_S, interactive)
    end
end

--- With Wi-Fi up: status and patch, frame, paint, schedule.
function Tesserae:cycle(interactive, stroke, press)
    -- Milliseconds into the cycle at which each step finished, logged as one
    -- line, so a slow touch splits into server time (the frame request, which
    -- carries the touch's dispatch and render) and reader time. "paint" ends
    -- when the widget is built; the e-ink refresh itself runs after the cycle
    -- returns to KOReader's UI loop.
    local started = time.now()
    local steps = {}
    local function step(name) steps[#steps + 1] = name .. " " .. time.to_ms(time.since(started)) end

    local client = self:client()
    -- The heartbeat goes first because it carries the patch for the frame on
    -- screen. A patch whose blob is still unfetched when the frame request
    -- arrives counts as undelivered, and the server answers that request with
    -- the whole new frame instead.
    --
    -- Patches come in the packing of a grey frame; a colour reader gets PNG
    -- frames, so it does not ask for them.
    local report, status_err = client:status({
        battery_pct = self:batteryPct(),
        fw_version = Protocol.VERSION,
        patches = self.settings.gamut ~= Protocol.COLOUR_GAMUT,
    })
    step("status")
    local status_at = os.time()
    -- A touch's or a key's frame request repaints the whole page anyway: the
    -- server runs the action, renders, and answers with the full frame in the
    -- same request, so a pending patch painted first would only delay it.
    local patched = not (stroke or press) and report and report.patches and self:applyPatch(client, report.patches)
    if patched then step("patch") end

    -- The etag says "I already show this". Only true while our widget is up.
    -- A heartbeat that never reached the server fails the cycle here: every
    -- request blocks KOReader until it times out, and this one waits longest.
    local frame, err
    if report or status_err.status ~= 0 then
        frame, err = client:frame(self.dashboard and self.settings.etag or nil, stroke, press)
    else
        err = status_err
    end
    step("frame")
    if not frame then
        self.last_error = err.message
        if err.unpaired then
            logger.warn("Tesserae: token refused (", err.status, "); the panel was removed or re-paired")
            self.settings.device_token = nil
            self:saveSettings()
            self:stop()
            self:note(_("Tesserae no longer knows this e-reader. Pair it again from the Tesserae menu."), 10)
            self.in_cycle = false
            self.wake:kindle_hold(false)
            return
        end
        if interactive then self:note(T(_("Tesserae: %1"), err.message), 6) end
        self:finishCycle(RETRY_S, interactive)
        return
    end

    if frame.state == "frame" then
        local path = self:framePath(frame.format)
        -- Download beside the cached frame and swap it in only once it was
        -- painted, so a failed download or a frame that cannot be decoded
        -- leaves the last good frame, which the etag still names, intact.
        local part = path .. ".part"
        local ok_dl, dl_err = client:download(frame.url, part)
        step("download")
        if not ok_dl then
            os.remove(part)
            self.last_error = dl_err.message
            if interactive then self:note(T(_("Tesserae: %1"), dl_err.message), 6) end
            self:finishCycle(RETRY_S, interactive)
            return
        end
        local painted, paint_err = self:paintFile(part, frame, nil, stroke ~= nil or press ~= nil)
        step("paint")
        if painted and os.rename(part, path) then
            self.settings.etag = frame.etag
            self.settings.last_frame = {
                format = frame.format == "png" and "png" or "bin",
                native_w = frame.native_w,
                native_h = frame.native_h,
            }
            self.last_error = nil
            self:saveSettings()
        else
            os.remove(part)
            if painted then
                -- On screen but not on disk, where patches need it: ask for
                -- the whole frame again next time.
                paint_err = _("the frame file could not be saved")
                self.settings.etag = nil
                self:forgetCachedFrame()
                self:saveSettings()
            end
            self.last_error = paint_err
            if interactive then self:note(T(_("Tesserae: %1"), paint_err), 6) end
        end
    elseif frame.state == "unchanged" then
        self.last_error = nil
        -- After a touch "unchanged" is the usual answer (a tap outside any
        -- region, or an action whose repaint comes later), not news; after a
        -- patch the dashboard did change, only not as a new frame.
        if interactive and not stroke and not patched then self:note(_("Dashboard unchanged."), 2) end
        -- The etag is only sent while the dashboard is up, so the frame is
        -- already on screen. Should the widget have gone meanwhile, repaint
        -- from the cache, or ask for the pixels again next time.
        if not self.dashboard then
            if not self:paintCachedFrame() then self.settings.etag = nil end
        elseif not (stroke or press) and (self.partial_refreshes or 0) >= PARTIALS_BEFORE_FULL then
            -- Nothing new to paint, but the flash that clears ghosting is
            -- due and paintFile, which gives it, does not run for this
            -- answer. Refresh what is on screen in full, a patch included,
            -- so that a timed refresh or Refresh now clears the ghosting
            -- on a dashboard that has stopped changing too.
            self.partial_refreshes = 0
            UIManager:setDirty(self.dashboard, "full")
        end
    elseif frame.state == "empty" then
        self.last_error = frame.reason
        if interactive then
            -- The server says why when its renderer could not take the job;
            -- that is not "assign a dashboard" advice.
            if tostring(frame.reason or ""):find("^render unavailable") then
                self:note(T(_("Tesserae: %1"), frame.reason), 6)
            else
                self:note(_("Nothing to show yet. Assign this panel a dashboard in Tesserae."), 6)
            end
        end
    end

    logger.info("Tesserae: cycle", stroke and "touch" or press and "key " .. press.key or interactive and "manual" or "timer", frame.state, "ms:", table.concat(steps, ", "))
    local next_s
    if report then
        if type(report.config.sleep_interval_s) == "number" then
            local interval_s = math.max(MIN_INTERVAL_S, report.config.sleep_interval_s)
            if interval_s ~= self.settings.interval_s then
                self.settings.interval_s = interval_s
                self:saveSettings()
            end
        end
        -- The answer's interval counts from the heartbeat, which runs before
        -- the frame request, its download and paint; take that time off so
        -- the wake still lands where the server meant it to.
        next_s = math.max(MIN_INTERVAL_S, Protocol.seconds_until_next(report, os.time(), MIN_INTERVAL_S) - (os.time() - status_at))
        self.last_ok_at = os.time()
    else
        next_s = math.max(MIN_INTERVAL_S, self.settings.interval_s or RETRY_S)
    end
    self:finishCycle(next_s, interactive)
end

--- Schedule the next wake, drop Wi-Fi if asked, sleep if allowed.
function Tesserae:finishCycle(next_s, interactive)
    self.in_cycle = false
    self.cycle_gen = (self.cycle_gen or 0) + 1
    self.wake:kindle_hold(false)
    if self.closed or not self.settings.enabled then return end
    local mode = self.wake:mode(self.settings.sleep_between)
    -- Awake mode: put the holds back in case something cleared them since.
    if mode == "awake" then self.wake:hold_awake() end
    self.next_due_at = os.time() + next_s
    self.wake:schedule(next_s, self.refresh_task, mode)
    if self.settings.wifi_off_between and Device:hasWifiToggle() then
        NetworkMgr:turnOffWifi(function()
            if mode == "rtc" and not interactive and self.settings.enabled and not self.closed then self.wake:sleep_now() end
        end)
    elseif mode == "rtc" and not interactive then
        self.wake:sleep_now()
    end
end

-- ---------------------------------------------------------------------------
-- Painting

function Tesserae:framePath(format)
    return DataStorage:getDataDir() .. "/tesserae-frame." .. (format == "png" and "png" or "bin")
end

--- Show the last frame painted, from disk. Returns true when it is on screen.
function Tesserae:paintCachedFrame()
    local meta = self.settings.last_frame
    if type(meta) ~= "table" then return false end
    local path = self:framePath(meta.format)
    if lfs.attributes(path, "mode") ~= "file" then return false end
    local ok, painted = pcall(self.paintFile, self, path, meta)
    if ok and painted then return true end
    logger.warn("Tesserae: cached frame could not be shown:", painted)
    return false
end

function Tesserae:forgetCachedFrame()
    local meta = self.settings.last_frame
    if type(meta) == "table" then os.remove(self:framePath(meta.format)) end
    self.settings.last_frame = nil
end

--- Decode a downloaded frame and show it full screen.
-- A PNG (the server's answer to a colour reader, and to any reader it
-- chooses to send one to) is decoded by KOReader's image stack, which keeps
-- the colour: MuPDF hands back an RGB blit buffer, and blitting it onto a
-- colour framebuffer keeps the pixels while a greyscale framebuffer takes
-- their luminance. Anything else is a packed frame.
--
-- ``patch`` = {seq, rects, blob} paints a packed frame with that patch copied
-- in (see applyPatch). Any paint without one is a whole frame and forgets the
-- applied patch, so the next patch for it is applied again.
--
-- Over a dashboard already on screen the paint does not flash, see
-- showDashboard. ``touch`` marks the answer to a touch or a key, which never
-- flashes: the repaint that clears ghosting waits for the next refresh.
function Tesserae:paintFile(path, frame, patch, touch)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local f = io.open(path, "rb")
    if not f then return false, _("the frame file could not be read") end
    local bytes = f:read("*a")
    f:close()
    local bb
    local colour = false
    if frame.format == "png" or Frame.is_png(bytes) then
        bb = RenderImage:renderImageData(bytes, #bytes, false, sw, sh)
        if not bb then return false, _("the PNG could not be decoded") end
        local ok, rgb = pcall(function() return bb:isRGB() end)
        colour = ok and rgb == true and self:hasColour()
    else
        local nw, nh = frame.native_w or sw, frame.native_h or sh
        local rotate = Frame.rotation_for(nw, nh, sw, sh)
        local err
        if patch then
            bytes, err = Frame.apply_patch(bytes, nw, nh, patch.rects, patch.blob)
            if not bytes then return false, err end
        end
        bb, err = Frame.to_blitbuffer(bytes, nw, nh, rotate)
        if not bb then return false, err end
    end
    local partial = self.dashboard and not colour and (touch or (self.partial_refreshes or 0) < PARTIALS_BEFORE_FULL)
    self.partial_refreshes = partial and (self.partial_refreshes or 0) + 1 or 0
    self.patch_seq = patch and patch.seq or nil
    self.last_frame_colour = colour
    self:showDashboard(bb, sw, sh, colour, partial)
    return true
end

--- Bring the frame on screen up to date with a patch, when the patch is for
-- that frame and newer than the one applied. Every patch is the difference
-- between the frame the reader downloaded (the anchor, kept on disk as it
-- came) and the page as last rendered, so the screen is always the anchor
-- with the latest patch on top: rebuilding from the anchor each time also
-- puts back an area a later render returned to its anchor pixels. Returns
-- true when the patch is on screen.
function Tesserae:applyPatch(client, doc)
    local meta = self.settings.last_frame
    local seq = tonumber(doc.seq) or 0
    if not (self.dashboard and type(meta) == "table" and meta.format == "bin" and doc.format == "fb-rect"
            and Protocol.digest(doc.frame_digest) == Protocol.digest(self.settings.etag)
            and seq > (self.patch_seq or 0)) then
        return false
    end
    -- Fetching the blob is what tells the server the patch was delivered; an
    -- unfetched one is answered on the frame request with the whole frame.
    local blob_path = DataStorage:getDataDir() .. "/tesserae-patch.bin"
    local ok, err = client:download(doc.url, blob_path)
    local blob
    if ok then
        local f = io.open(blob_path, "rb")
        if f then
            blob = f:read("*a")
            f:close()
        end
    end
    os.remove(blob_path)
    if not blob then
        logger.warn("Tesserae: patch not fetched:", err and err.message)
        return false
    end
    local painted, paint_err = self:paintFile(self:framePath(meta.format), meta, { seq = seq, rects = doc.rects, blob = blob })
    if not painted then
        -- The server counts a fetched patch as delivered and would answer the
        -- old frame's id with "unchanged"; without it the whole frame comes.
        self.settings.etag = nil
        logger.warn("Tesserae: patch not applied:", paint_err)
    end
    return painted
end

function Tesserae:showDashboard(bb, sw, sh, colour, partial)
    local image = ImageWidget:new{
        image = bb,
        image_disposable = true,
        width = sw,
        height = sh,
        scale_factor = 0,
    }
    local previous = self.dashboard
    local plugin = self
    self.dashboard = InputContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        image,
    }
    local range = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.dashboard.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = range } },
        Swipe = { GestureRange:new{ ges = "swipe", range = range } },
        Hold = { GestureRange:new{ ges = "hold", range = range } },
    }
    -- Taps and swipes belong to the dashboard's own touch regions; the
    -- plugin's menu moved to a long press. KOReader hands a swipe over with
    -- its contact point in pos and its lift point in end_pos.
    self.dashboard.onTap = function(_w, _a, ges) plugin:onDashboardTouch(ges.pos, ges.pos) return true end
    self.dashboard.onSwipe = function(_w, _a, ges) plugin:onDashboardTouch(ges.pos, ges.end_pos or ges.pos) return true end
    self.dashboard.onHold = function() plugin:showDashboardMenu() return true end
    -- Physical keys: the page-turn keys step the dashboards, any other key
    -- (Home, Menu, Back) opens the same menu as a long press.
    self.dashboard.onKeyPress = function(_w, key) plugin:onDashboardKey(key) return true end
    -- KOReader's e-ink driver promotes a full refresh to the Kaleido colour
    -- waveform (GC16 to GCC16, with colour post-processing) only when the
    -- refresh is flagged as dithered image content, the way its own image
    -- viewer flags itself. A grey frame keeps the plain full refresh.
    self.dashboard.dithered = colour or nil
    -- Neither show nor close enqueues a screen refresh without a refresh
    -- type, so the refreshes below are the only ones this paint causes.
    UIManager:show(self.dashboard)
    if partial then
        -- One flashless refresh of the whole screen: the e-ink controller
        -- moves only the pixels that changed. Refreshing just the changed
        -- rectangles would leave anything else that differs on the glass (a
        -- dialog the paint covered, a rectangle the driver dropped) there
        -- until the next full repaint. "ui", not "partial": KOReader counts
        -- every "partial" toward its own flashing promotion, which would
        -- fight PARTIALS_BEFORE_FULL.
        UIManager:setDirty(self.dashboard, "ui")
    else
        -- A full refresh clears ghosting from whatever the reader showed before.
        UIManager:setDirty(self.dashboard, "full", nil, colour or nil)
    end
    if previous then UIManager:close(previous) end
end

function Tesserae:closeDashboard()
    if self.dashboard then
        UIManager:close(self.dashboard)
        self.dashboard = nil
        UIManager:setDirty("all", "full")
    end
end

--- Report a touch to the server, which runs the action of the region under it.
-- The protocol takes the stroke in the served frame's pixel space, the packed
-- buffer as downloaded; mapping it into the dashboard's layout is the
-- server's job, since the server chose the rotation. KOReader gives gesture
-- positions in the screen's current orientation, so a stroke on a frame the
-- plugin turned onto the screen is turned back into the buffer's pixels. Only
-- a packed frame is turned; a PNG of another size is scaled onto the screen.
function Tesserae:onDashboardTouch(pos, end_pos)
    local meta = type(self.settings.last_frame) == "table" and self.settings.last_frame or {}
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local nw, nh = meta.native_w, meta.native_h
    local rotate = Frame.rotation_for(nw, nh, sw, sh)
    if not ((nw == sw and nh == sh) or (rotate == 90 and meta.format == "bin")) then
        self:note(_("Tesserae: touch works only while the frame matches the screen size."), 4)
        return
    end
    -- KOReader can report a touch on the far edge one past the last pixel.
    local function clamp(v, size) return math.max(0, math.min(math.floor(v), size - 1)) end
    local x0, y0 = Frame.frame_point(clamp(pos.x, sw), clamp(pos.y, sh), rotate, nw)
    local x1, y1 = Frame.frame_point(clamp(end_pos.x, sw), clamp(end_pos.y, sh), rotate, nw)
    -- A touch runs as an interactive refresh, like Refresh now: the reader is
    -- not put to sleep right after it, and the repaint of a page, rotation or
    -- widget action comes back on the touch's own request. A Home Assistant
    -- action, which the server repaints a few seconds later, shows on the next
    -- refresh. ponytail: a touch while a refresh is running is dropped by
    -- refresh(); queue it if taps go missing in practice.
    self:refresh(true, { x0 = x0, y0 = y0, x1 = x1, y1 = y1 })
end

--- A physical key on the dashboard. A page-turn key is reported to the
-- server as a button press, which by default shows the previous or the next
-- dashboard of the panel's lineup; the panel's button map in Tesserae can
-- give it any other action. It runs as an interactive refresh, like a touch.
-- ponytail: a key pressed while a refresh is running is dropped by refresh().
function Tesserae:onDashboardKey(key)
    local press = Protocol.button_for_key(type(key) == "table" and key.key or nil)
    if not press then
        self:showDashboardMenu()
        return
    end
    -- The server drops a press whose id equals the last one it saw, so a
    -- retried request cannot step twice; the counter is kept across restarts.
    self.settings.button_seq = (tonumber(self.settings.button_seq) or 0) + 1
    self:saveSettings()
    press.event_id = self.settings.button_seq
    self:refresh(true, nil, press)
end

function Tesserae:showDashboardMenu()
    local dialog
    dialog = ButtonDialog:new{
        buttons = {
            {
                { text = _("Refresh now"), callback = function()
                    UIManager:close(dialog)
                    -- Closing flashes the dialog's area. Let that reach the
                    -- screen first, or KOReader merges it with the dashboard's
                    -- refresh into one flash of the whole screen.
                    UIManager:tickAfterNext(function() self:refresh(true) end)
                end },
                { text = _("Status"), callback = function() UIManager:close(dialog) self:showStatus() end },
            },
            {
                { text = _("Hide dashboard"), callback = function() UIManager:close(dialog) self:stop() end },
                { text = _("Back"), callback = function() UIManager:close(dialog) end },
            },
        },
    }
    UIManager:show(dialog)
end

-- ---------------------------------------------------------------------------
-- Status

function Tesserae:describeMode()
    local mode = self.wake:mode(self.settings.sleep_between)
    if mode == "rtc" then return _("sleeps between refreshes (hardware wake)") end
    if self.settings.sleep_between and not self.wake:rtc_available() then
        return _("stays awake (this reader has no hardware wake in KOReader)")
    end
    return _("stays awake, refresh by timer")
end

function Tesserae:showStatus()
    local lines = {}
    if self:isPaired() then
        table.insert(lines, T(_("Paired as %1"), self.settings.device_id))
        table.insert(lines, T(_("Server: %1"), BD.url(self.settings.server_url)))
    else
        table.insert(lines, _("Not paired"))
    end
    local w, h = Screen:getWidth(), Screen:getHeight()
    local colour = self:colourState()
    local gamut = Protocol.gamut_for(w, colour == "on")
    local screen = Protocol.describe_gamut(gamut) or "?"
    if colour == "off" then screen = screen .. " " .. _("(colour rendering is off in KOReader)") end
    table.insert(lines, T(_("Screen: %1×%2, %3"), w, h, screen))
    -- A pairing from before 0.3.0 stored no gamut; it announced the grey one.
    local paired_gamut = self.settings.gamut or Protocol.gamut_for_width(w)
    if self:isPaired() and paired_gamut and gamut and paired_gamut ~= gamut then
        table.insert(lines, T(_("Paired as %1; choose Pair again so the server sends %2 frames"), paired_gamut, Protocol.describe_gamut(gamut)))
    end
    if self.last_frame_colour then table.insert(lines, _("Last frame: colour")) end
    table.insert(lines, T(_("Interval: %1 min"), math.floor((self.settings.interval_s or 900) / 60)))
    table.insert(lines, self:describeMode())
    if self.last_ok_at then table.insert(lines, T(_("Last check-in: %1"), os.date("%Y-%m-%d %H:%M", self.last_ok_at))) end
    if self.next_due_at then table.insert(lines, T(_("Next refresh: %1"), os.date("%H:%M", self.next_due_at))) end
    if self.last_error then table.insert(lines, T(_("Last problem: %1"), self.last_error)) end
    if self.ca_bundle then
        table.insert(lines, self.settings.tls_verify and _("TLS: certificates verified") or _("TLS: verification switched off"))
    else
        table.insert(lines, _("TLS: no certificate bundle found on this reader, connections are not verified"))
    end
    table.insert(lines, T(_("Plugin %1"), Protocol.VERSION))
    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
end

-- ---------------------------------------------------------------------------
-- Menu

function Tesserae:addToMainMenu(menu_items)
    menu_items.tesserae = {
        text = _("Tesserae"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text_func = function()
                    return self.settings.enabled and _("Hide dashboard") or _("Show dashboard")
                end,
                enabled_func = function() return self:isPaired() end,
                callback = function()
                    if self.settings.enabled then self:stop() else self:start(true) end
                end,
            },
            {
                text = _("Refresh now"),
                enabled_func = function() return self:isPaired() and self.settings.enabled end,
                callback = function() self:refresh(true) end,
            },
            {
                text_func = function()
                    return self:isPaired() and T(_("Pair again (now %1)"), self.settings.device_id) or _("Pair with a claim code…")
                end,
                keep_menu_open = false,
                callback = function() self:showPairDialog() end,
            },
            {
                text = _("Sleep between refreshes"),
                help_text = _("Use the reader's hardware alarm to wake for each refresh and sleep in between. Best for battery. When KOReader has no hardware wake on this reader, it stays awake instead."),
                checked_func = function() return self.settings.sleep_between end,
                enabled_func = function() return self.wake:rtc_available() end,
                callback = function()
                    self.settings.sleep_between = not self.settings.sleep_between
                    self:saveSettings()
                    if self.settings.enabled then self:start(false) end
                end,
                separator = false,
            },
            {
                text = _("Turn Wi-Fi off between refreshes"),
                checked_func = function() return self.settings.wifi_off_between end,
                enabled_func = function() return Device:hasWifiToggle() end,
                callback = function()
                    self.settings.wifi_off_between = not self.settings.wifi_off_between
                    self:saveSettings()
                end,
            },
            {
                text = _("Show dashboard when KOReader starts"),
                help_text = _("Show the dashboard every time KOReader starts, even after Hide dashboard. When off, a hidden dashboard stays hidden until you show it again."),
                checked_func = function() return self.settings.show_on_start end,
                callback = function()
                    self.settings.show_on_start = not self.settings.show_on_start
                    self:saveSettings()
                end,
            },
            {
                text = _("Verify TLS certificates"),
                help_text = _("Check the server's certificate against the reader's CA bundle. Switch off only for a self-hosted server with a self-signed certificate."),
                checked_func = function() return self.settings.tls_verify end,
                enabled_func = function() return self.ca_bundle ~= nil end,
                callback = function()
                    self.settings.tls_verify = not self.settings.tls_verify
                    self:saveSettings()
                end,
                separator = true,
            },
            {
                text = _("Status"),
                keep_menu_open = true,
                callback = function() self:showStatus() end,
            },
            {
                text = _("Unpair"),
                enabled_func = function() return self:isPaired() end,
                callback = function() self:unpair() end,
            },
        },
    }
end

return Tesserae
