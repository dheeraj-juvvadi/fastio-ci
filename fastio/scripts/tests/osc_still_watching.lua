-- Inert "Are you still watching?" contract for the OSC; no mpv, network or media.
-- From repository root: luajit fastio/scripts/tests/osc_still_watching.lua
local now, commands = 10, {}
local messages, timers, keys, observers = {}, {}, {}, {}
local props = {
    ["osd-dimensions"] = { w = 1440, h = 900 },
    ["chapter-list"] = {}, ["track-list"] = {}, pause = false, sid = "no", ["sub-pos"] = 100,
}
local function timer(interval, callback)
    local t = {enabled = true, interval = interval, callback = callback}
    function t:kill() self.enabled = false end
    function t:resume() self.enabled = true end
    function t:stop() self.enabled = false end
    function t:is_enabled() return self.enabled end
    timers[#timers + 1] = t
    return t
end
local mp = {
    get_time = function() return now end,
    get_osd_size = function() return props["osd-dimensions"].w, props["osd-dimensions"].h end,
    get_property_native = function(name, fallback) if props[name] ~= nil then return props[name] end return fallback end,
    get_property = function(name, fallback) if props[name] ~= nil then return tostring(props[name]) end return fallback end,
    get_property_number = function(name, fallback) return tonumber(props[name]) or fallback end,
    set_property = function(name, value) props[name] = value end,
    set_property_native = function(name, value) props[name] = value end,
    set_property_number = function(name, value) props[name] = value end,
    observe_property = function(key, _, fn) observers[key] = fn end, register_event = function(name, fn) messages["event:" .. name] = fn end,
    unobserve_property = function(fn)
        for key, callback in pairs(observers) do
            if callback == fn then observers[key] = nil end
        end
    end,
    register_script_message = function(name, callback) messages[name] = callback end, add_forced_key_binding = function(key, _, fn) keys[key] = fn end,
    add_key_binding = function() end, remove_key_binding = function() end,
    add_periodic_timer = timer, add_timeout = timer,
    commandv = function(...) commands[#commands + 1] = {...} end,
    create_osd_overlay = function() return {update = function() end, remove = function() end} end,
}
package.preload.mp = function() return mp end
package.preload['mp.msg'] = function() return {warn = function() end} end
package.preload['mp.utils'] = function() return {format_json = function() return '{}' end} end
local file = assert(io.open('fastio/scripts/fastio_osc.lua', 'r'))
local source = file:read('*a'); file:close()
local compile = loadstring or load
local api = assert(compile(source .. [[
return {state = state, tick = tick, render = render, overlay = overlay, motion = chrome_motion}
]], 'fastio_osc', 't'))()

local function fixture()
    props['mouse-pos'] = nil
    props['user-data/fastio-next'] = nil
    messages['fastio-options']('0|0|0|0|1|0')
    messages['fastio-reset']()
    messages['fastio-meta']('Severance\nSeason 2 · Episode 2')
    api.state.reduce_motion, api.state.pause = true, false
    api.state.duration, api.state.time_pos, api.state.first_frame = 2940, 2915, true
    api.state.loading, api.state.visible, api.state.buffering_since = false, true, nil
    now = now + 1
    api.render()
end

local function tick(dt)
    api.state.time_pos = api.state.time_pos + (api.state.pause and 0 or dt)
    now = now + dt
    api.tick()
end

local function click(rect)
    props['mouse-pos'] = {x = rect.x + rect.w / 2, y = rect.y + rect.h / 2}
    keys.MBTN_LEFT({event = 'down'})
    keys.MBTN_LEFT({event = 'up'})
end

local art = '\n/fixture-next.bgra\n160\n90'

-- Optional ASS dump for render_osc_fixture.py (FASTIO_OSC_FIXTURE_DIR holds osc-fixture-1440.ass).
local strip = os.getenv('FASTIO_OSC_FIXTURE_DIR')
local function capture(name)
    if not strip then return end
    local template = assert(io.open(strip .. '/osc-fixture-1440.ass', 'r'))
    local header = assert(template:read('*a'):match('^(.-)Dialogue:'))
    template:close()
    local out = assert(io.open(strip .. '/osc-' .. name .. '.ass', 'w'))
    out:write(header)
    for line in api.overlay.data:gmatch('[^\n]+') do
        out:write('Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,' .. line .. '\n')
    end
    out:close()
end

do -- The app flags the card; the OSC asks once and never counts down itself.
    fixture()
    local token = 'still-fixture'
    messages['fastio-next']('0.99\nS2E3\nWho Is Alive?\n' .. token .. '\nask' .. art)
    assert(api.state.next.ask and api.state.next.still and api.state.next.still.path == '/fixture-next.bgra',
        'ask flag and still bitmap must both parse')
    tick(0.2)
    assert(props['user-data/fastio-next'] == 'ask|' .. token, 'card did not ask')
    props['user-data/fastio-next'] = nil
    for _ = 1, 8 do tick(1) end
    assert(not props['user-data/fastio-next'], 'a flagged card counted down or asked twice')
    assert(not api.overlay.data:find('Play now  ', 1, true), 'a flagged card showed the Up next countdown')

    -- Another session's answer is ignored.
    messages['fastio-still']('open|60|someone-else')
    assert(not api.state.still, 'accepted a stale session')

    messages['fastio-still']('open|60|' .. token)
    api.state.pause = true -- The app pauses through mpv.
    tick(0.2)
    assert(api.state.still and api.state.rects.nextExit and not api.state.rects.nextDismiss,
        'prompt needs Exit in place of the close button')
    assert(api.overlay.data:find('Are you still watching?', 1, true), 'prompt title missing')
    assert(api.overlay.data:find('}Play now', 1, true) and api.overlay.data:find('Exit  60', 1, true),
        'prompt needs Play now and the Exit countdown')
    local exit = api.state.rects.nextExit
    local play = api.state.rects.nextPlay
    assert(exit.x >= play.x + play.w and exit.y == play.y, 'Exit must sit beside Play now')

    capture('still-watching-start')
    for _ = 1, 30 do tick(1) end
    assert(api.overlay.data:find('Exit  30', 1, true), 'countdown did not advance while paused')
    capture('still-watching-30')
    assert(api.state.visible, 'controls hid while asking')

    -- A seek back before the threshold keeps the question up.
    api.state.time_pos = 100
    tick(0.2)
    assert(api.state.rects.nextExit, 'prompt closed on a seek back')

    -- Overlays and PiP hide it without answering.
    api.state.menu = 'audio'; tick(0.2)
    assert(not api.state.rects.nextExit, 'prompt drew over a menu')
    api.state.menu = nil
    observers['user-data/fastio-pip']('', '1'); tick(0.2)
    assert(api.state.still and not props['user-data/fastio-next'], 'PiP answered the prompt')
    observers['user-data/fastio-pip']('', '0'); tick(0.2)
    assert(api.state.rects.nextExit, 'prompt did not return after PiP')

    click(api.state.rects.nextExit)
    assert(props['user-data/fastio-next'] == 'exit|' .. token, 'Exit did not answer')
    assert(not api.state.still and api.state.next_dismissed, 'Exit left the prompt open')
    print('PASS asks once, Exit beside Play now, paused countdown, seek back, menus, PiP and Exit')
end

do -- Continue is an explicit Play now.
    fixture()
    local token = 'still-continue'
    messages['fastio-next']('0.99\nS2E4\nWoe’s Hollow\n' .. token .. '\nask')
    tick(0.2)
    messages['fastio-still']('open|60|' .. token)
    tick(0.2)
    capture('still-watching-no-art')
    click(api.state.rects.nextPlay)
    assert(props['user-data/fastio-next'] == 'play|' .. token and not api.state.still, 'Continue must be play|')
    print('PASS Continue sends an explicit play')
end

do -- The app declines (settings changed): the ordinary countdown resumes as auto|.
    fixture()
    local token = 'still-clear'
    messages['fastio-next']('0.99\nS2E5\nTrojan’s Horse\n' .. token .. '\nask')
    tick(0.2)
    assert(props['user-data/fastio-next'] == 'ask|' .. token)
    props['user-data/fastio-next'] = nil
    messages['fastio-still']('clear|' .. token)
    -- A republished payload still carrying the flag must not ask again.
    messages['fastio-next']('0.99\nS2E5\nTrojan’s Horse\n' .. token .. '\nask')
    assert(not api.state.next.ask, 'a cleared card asked again')
    for _ = 1, 6 do tick(1) end
    assert(props['user-data/fastio-next'] == 'auto|' .. token, 'cleared card did not count down')
    print('PASS a declined question falls back to the automatic countdown')
end

do -- Resume answers in the app; done| spends the card. No flag: unchanged card.
    fixture()
    local token = 'still-done'
    messages['fastio-next']('0.99\nS2E6\nAttila\n' .. token .. '\nask')
    tick(0.2)
    messages['fastio-still']('open|60|' .. token)
    messages['fastio-still']('done|' .. token)
    tick(0.2)
    assert(not api.state.still and api.state.next_dismissed and not api.state.rects.nextPlay, 'done left a card')

    fixture()
    local plain = 'plain-card'
    messages['fastio-next']('0.99\nS2E7\nChikhai Bardo\n' .. plain .. art)
    tick(0.2)
    assert(not api.state.next.ask and api.state.next.still, 'plain card parsed a flag')
    assert(props['user-data/fastio-next'] == nil, 'plain card asked')
    for _ = 1, 6 do tick(1) end
    assert(props['user-data/fastio-next'] == 'auto|' .. plain, 'plain countdown must report auto')
    print('PASS done spends the card and an unflagged card keeps its countdown')
end
