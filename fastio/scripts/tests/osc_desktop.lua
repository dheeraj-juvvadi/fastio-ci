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

-- Keep click, skip and overlay state in one player. Exercise the actual Lua
-- message handlers with an inert mpv, including events arriving out of order.
fixture()
local state = api.state
local desktop = observers['user-data/fastio-desktop']
local action = messages['fastio-desktop-action']
desktop('', '0.02|0.92|0.0012|2|1')
assert(state.desktop and state.desktop.status)
local rail = assert(state.rects.seek)
assert(math.abs(rail.x - 28.8) < 0.01 and math.abs(rail.w - 1382.4) < 0.01)
assert(math.abs(rail.y + 13 * 900 * 0.0012 - 828) < 1)
assert(not state.rects.play and not state.rects.volume)
assert(props['user-data/fastio-rail']:match('^2915%.000|2940%.000|'))
action('forward')
assert(state.seek_preview == 2925)
action('backward')
assert(not state.seek_preview)
action('cache')
assert(state.cache_open and props['user-data/fastio-desktop-sheet'] == '1')
action('info')
assert(state.info_open and not state.cache_open)
action('close-panel')
assert(not state.info_open and props['user-data/fastio-desktop-sheet'] == '0')
observers['user-data/fastio-chapters-open']('', '1')
assert(not state.rects.seek)
observers['user-data/fastio-chapters-open']('', '0')
assert(state.rects.seek)
props['mouse-pos'] = {x=580,y=529}
props.speed = 1.25
keys.MBTN_LEFT({event='down'})
assert(state.hold_wait and state.hold_wait.interval == 0.5)
state.hold_wait.callback()
assert(props.speed == 2)
action('cancel-hold')
assert(props.speed == 1.25)
keys.MBTN_LEFT({event='up'})
assert(not state.hold_original)
keys.MBTN_LEFT({event='down'})
state.hold_wait.callback()
props.speed = 1.5
keys.MBTN_LEFT({event='up'})
assert(props.speed == 1.5)
observers['user-data/fastio-lock']('', '1')
action('forward')
assert(not state.rects.seek and not state.seek_preview)
observers['user-data/fastio-lock']('', '0')
messages['fastio-options']('1|0|0|0|0|1')
state.time_pos = 14
messages['fastio-skip']('12|64|Intro')
local notice = props['user-data/fastio-skip-prompt']
assert(notice == '12.000|64.000|Intro', tostring(notice))
assert(props['user-data/fastio-skip-available'] == '1')
messages['fastio-skip']('11|70|Intro')
local n = #commands
action('skip|'..notice)
assert(#commands == n)
state.seeking = true
action('skip|11.000|70.000|Intro')
assert(#commands == n)
state.seeking = false
action('skip|11.000|70.000|Intro')
assert(#commands == n+1)
assert(table.concat(commands[n+1],' ') == 'seek 70.000 absolute+exact')
messages['fastio-skip']('')
assert(props['user-data/fastio-skip-prompt'] == '' and props['user-data/fastio-skip-available'] == '0')
assert(state.desktop)
print('PASS desktop rail, separate hit targets, lock, speed hold, timed skip and stale commands')

-- A newly selected addon subtitle can be reported before its track. Preserve
-- the normal track's appearance, and remember independent changes to both.
props.sid = 1
props["sub-scale"] = 1.0
props["track-list"] = {{type="sub", id=1, codec="subrip"}}
local ordinary = "1.0|#FFFFFFFF|#AA000000|1|#FF000000|0|0|100|0|scale"
local styled = "1.25|#FFEEEEDC|#AA000000|2|#FF000000|2|1.5|94|0.75|force"
messages['fastio-sub-profiles'](ordinary .. "\n" .. styled)
assert(state.sub_profiles.active == 1)
props.sid = 3
observers.sid()
assert(props['sub-scale'] == 1)
props['track-list'][2] = {type='sub', id=3, codec='ssa'}
observers['track-list']()
assert(props['sub-scale'] == 1.25 and props['sub-ass-override'] == 'force')
assert(props['sub-delay'] == 0.75 and props['sub-shadow-offset'] == 2)
props['sub-scale'] = 1.15
observers['sub-scale']()
assert(props['user-data/fastio-sub-style']:match('|ass$'))
props.sid = 1
observers.sid()
assert(props['sub-scale'] == 1 and props['sub-delay'] == 0 and props['sub-shadow-offset'] == 0)
props.sid = 3
observers.sid()
assert(props['sub-scale'] == 1.15)
messages['fastio-sub-profiles'](ordinary .. "\n" .. styled:gsub('force','invalid'))
assert(props['sub-ass-override'] == 'force' and props['sub-scale'] == 1.15)
print('PASS ASS and SSA profile changes, delayed tracks, per-format sizes and invalid messages')
