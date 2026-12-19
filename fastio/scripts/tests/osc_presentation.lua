-- Inert presentation/input-contract check; no mpv, network or media required.
-- From repository root: lua fastio/scripts/tests/osc_presentation.lua
local now, commands = 10, {}
local messages, timers, keys, observers = {}, {}, {}, {}
local props = {
    ["osd-dimensions"] = { w = 1440, h = 900 },
    ["chapter-list"] = { {time = 0, title = "Opening"}, {time = 300, title = "Arrakeen"} },
    ["track-list"] = {}, pause = true, sid = "no", ["sub-pos"] = 100,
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
-- Append a return inside the same lexical scope; production script exports nothing.
local compile = loadstring or load
local api = assert(compile(source .. [[
return {state = state, tick = tick, render = render, queue_drag = queue_drag,
 commit_drag = commit_drag, queue_relative = queue_relative,
 display_chapter = display_chapter, set_volume_at = set_volume_at, volume_reveal = volume_reveal, show_volume = show_volume, turn = seek_turn, motion = chrome_motion,
 flush_relative = flush_relative, bezel = bezel, overlay = overlay, ring = ring, ring_wake = ring_wake}
]], 'fastio_osc', 't'))()
local function disjoint(a, b) return a.x + a.w <= b.x or b.x + b.w <= a.x end
for _, size in ipairs({{1024,680}, {1280,800}, {1440,900}, {1920,1200}}) do
    props['osd-dimensions'] = {w = size[1], h = size[2]}
    api.state.duration, api.state.time_pos = 1000, 400
    api.state.loading, api.state.first_frame = false, true
    api.state.meta = {title = "Dune: Part Two", subline = "2160p · Dolby Vision · Atmos", provider = "Rendering fixture"}
    now = now + 1 -- Finish the chrome fade before capturing ASS.
    api.state.visible = true
    api.render()
    local outdir = os.getenv('FASTIO_OSC_FIXTURE_DIR')
    if outdir and (size[1] == 1024 or size[1] == 1440) then
        local out = assert(io.open(outdir .. '/osc-fixture-' .. size[1] .. '.ass', 'w'))
        out:write('[Script Info]\nScriptType: v4.00+\nPlayResX: ' .. size[1] .. '\nPlayResY: ' .. size[2] .. '\nScaledBorderAndShadow: yes\nWrapStyle: 2\n\n')
        out:write('[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n')
        out:write('Style: Default,JetBrains Sans,16,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n')
        for line in api.overlay.data:gmatch('[^\n]+') do
            out:write('Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,' .. line .. '\n')
        end
        out:close()
    end
    local r = api.state.rects
    for _, id in ipairs({'play','back10','fwd10','vol','cache','info','audio','sub','speed','seek'}) do
        assert(r[id] and r[id].w > 0 and r[id].h > 0, id .. ' needs valid hit bounds')
        assert(r[id].x >= 0 and r[id].x + r[id].w <= size[1], id .. ' outside window')
    end
    assert(disjoint(r.play, r.back10) and disjoint(r.back10, r.fwd10), 'transport overlap')
    for _, id in ipairs({'cache','info','audio','sub','speed'}) do
        assert(disjoint(r.vol, r[id]), 'volume overlaps ' .. id)
    end
    assert(disjoint(r.fwd10, r.vol), 'transport overlaps volume')
    assert(r.mute.x == r.vol.x and r.mute.w < r.vol.w, 'speaker must lead its group')
    -- At rest speaker and number sit together; a change parts them for the line.
    local rest = {x = r.vol.x, w = r.vol.w}
    assert(api.volume_reveal(now) == 0, 'line shown at rest')
    api.show_volume()
    assert(api.volume_reveal(now) == 0, 'level must slide, not jump')
    now = now + 0.11; local half = api.volume_reveal(now)
    assert(half > 0 and half < 1, 'no slide')
    now = now + 0.2; api.render()
    local opened = api.state.rects
    assert(api.volume_reveal(now) == 1 and opened.vol.w > rest.w, 'line did not open')
    assert(math.abs((opened.vol.x + opened.vol.w) - (rest.x + rest.w)) < 0.01, 'the number must not move')
    assert(disjoint(opened.mute, opened.vol_bar), 'speaker and line must part')
    assert(disjoint(opened.fwd10, opened.vol) and disjoint(opened.vol, opened.speed), 'open volume overlaps')
    if outdir and (size[1] == 1024 or size[1] == 1440) then
        local open_out = assert(io.open(outdir .. '/osc-open-' .. size[1] .. '.ass', 'w'))
        open_out:write('[Script Info]\nScriptType: v4.00+\nPlayResX: ' .. size[1] .. '\nPlayResY: ' .. size[2] .. '\nScaledBorderAndShadow: yes\nWrapStyle: 2\n\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\nStyle: Default,JetBrains Sans,16,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n')
        for line in api.overlay.data:gmatch('[^\n]+') do open_out:write('Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,' .. line .. '\n') end
        open_out:close()
    end
    now = now + 2; api.render(); now = now + 0.3; api.render()
    assert(api.volume_reveal(now) == 0, 'level did not close')
    api.state.reduce_motion = true; api.show_volume()
    assert(api.volume_reveal(now) == 1, 'reduce motion must not slide')
    now = now + 2; api.render(); assert(api.volume_reveal(now) == 0)
    api.state.reduce_motion = false
    r = api.state.rects
    if size[1] >= 1280 then
        assert(api.overlay.data:find('Arrakeen', 1, true), 'current chapter missing')
    end
end
api.state.cache_open = true
api.state.demuxer_ranges = {{start = 400, ["end"] = 411}}
api.render()
now = now + 0.5; api.render(); now = now + 0.5; api.render()
assert(api.overlay.data:find("}0:11\n", 1, true) and api.overlay.data:find("ready ahead", 1, true), "missing buffer headline")
assert(not api.overlay.data:find("Memory", 1, true), "unknown readings must not be drawn")
assert(api.state.rects.cache_panel.y + api.state.rects.cache_panel.h <= api.state.rects.seek.y + 1, "panel covers the timeline")
do
    local clicks = #commands; local paused = props.pause
    local pane = api.state.rects.cache_panel
    props['mouse-pos'] = {x = pane.x + 40, y = pane.y + 40}
    keys.MBTN_LEFT({event = 'down'}); keys.MBTN_LEFT({event = 'up'})
    assert(props.pause == paused and #commands == clicks and api.state.cache_open, "a click inside the panel reached the video")
    props['mouse-pos'] = nil
end
-- One CC toggle hides and restores the selected pair on the current title.
props.sid, props['secondary-sid'] = '1', '2'
keys.c()
assert(props.sid == '1' and props['secondary-sid'] == '2')
assert(props['sub-visibility'] == 'no' and props['secondary-sub-visibility'] == 'no')
keys.c()
assert(props['sub-visibility'] == 'yes' and props['secondary-sub-visibility'] == 'yes')
props.sid, props['secondary-sid'] = 'no', 'no'
local commandCount = #commands
keys.WHEEL_DOWN(); assert(props.volume == 95)
keys.WHEEL_UP(); assert(props.volume == 100 and #commands == commandCount, 'wheel outside timeline should adjust volume')
keys.DOWN(); assert(props.volume == 95)
keys.UP(); assert(props.volume == 100 and #commands == commandCount, 'volume keys must never seek')
-- Precision trackpad axes stay distinct. A right swipe commits a single
-- relative fine seek at rest; a vertical swipe on the video adjusts volume.
messages['fastio-trackpad-step']('horizontal 2')
messages['fastio-trackpad-step']('horizontal -1')
assert(#commands == commandCount)
now = now + 0.36; api.flush_relative()
assert(#commands == commandCount + 1 and commands[#commands][1] == 'seek' and commands[#commands][2] == '1.000')
messages['fastio-trackpad-step']('vertical -2')
assert(props.volume == 95 and #commands == commandCount + 1)
props.volume = 100
-- The level sets volume directly, unmutes, clamps, and never seeks.
local bar = api.state.rects.vol_bar
local beforeVolume = #commands
props.mute = true
api.set_volume_at(bar.x + bar.w / 2); assert(props.volume == 50 and props.mute == false, 'level click')
api.set_volume_at(bar.x - 500); assert(props.volume == 0, 'level clamps low')
api.set_volume_at(bar.x + bar.w + 500); assert(props.volume == 100, 'level clamps high')
assert(#commands == beforeVolume, 'volume level must never seek')
props.volume = 100
-- A parked pointer over the timeline must neither hold nor re-open the dock.
props['mouse-pos'] = {x = api.state.rects.seek.x + 5, y = api.state.rects.seek.y + 1}
api.state.pause = false
messages['fastio-activity']()
now = now + 3
api.tick()
assert(not api.state.visible and props['sub-pos'] == 100, 'idle timeline must clear and restore captions')
api.tick()
assert(not api.state.visible, 'stationary pointer woke the dock')
messages['fastio-activity']()
assert(api.state.visible, 'next activity must reveal controls')
-- Dragging changes preview only; release emits exactly one seek.
local before = #commands
api.queue_drag(api.state.seek.x + api.state.seek.w * 0.3)
api.queue_drag(api.state.seek.x + api.state.seek.w * 0.6)
assert(#commands == before, 'drag must not seek before release')
api.commit_drag(); assert(#commands == before + 1, 'release must seek exactly once')
api.commit_drag(); assert(#commands == before + 1, 'second release must be inert')
-- Arrow repeats coalesce until input rests for the existing 350ms interval.
before = #commands
api.queue_relative(5); api.queue_relative(5); api.flush_relative()
assert(#commands == before, 'arrow seek fired before idle')
now = now + 0.36; api.flush_relative()
assert(#commands == before + 1 and commands[#commands][2] == '10.000', 'arrows did not coalesce')
-- A second press continues the visible angle. It cannot create another timer
-- or move the underlying button. Mouse and keyboard use the same animation.
now = now + 1
local right = api.state.rects.fwd10
props['mouse-pos'] = {x = right.x + right.w / 2, y = right.y + right.h / 2}
keys.MBTN_LEFT({event = 'down'})
keys.MBTN_LEFT({event = 'up'})
local feedback = api.state.seek_feedback
assert(feedback.dir == 1 and feedback.seconds == 5)
local initial = api.overlay.data
now = now + 0.066; api.motion.timer.callback()
local turn = api.turn(feedback, now)
assert(turn > 0.2 and api.overlay.data ~= initial, 'forward arc did not move')
keys.RIGHT()
assert(api.state.seek_feedback.seconds == 10 and api.state.seek_feedback.angle == turn,
    'interrupted arc jumped or repeats lost count')
keys.LEFT()
assert(api.state.seek_feedback.dir == -1 and api.state.seek_feedback.seconds == 5)
-- The button opens and closes by easing, in the dock's own ink-on-tint: no white disc.
now = now + 0.07; api.render()
assert(not api.overlay.data:find('1a&H0A&', 1, true), 'seek feedback drew the opaque disc')
local closing = api.state.glides['seek/fwd10']
assert(closing.to == 0 and closing.from > 0 and api.state.glides['seek/back10'].to == 1, 'opposite arrow did not ease')
local leftInitial = api.overlay.data
now = now + 0.05; api.motion.timer.callback()
assert(api.overlay.data ~= leftInitial, 'backward arc did not move')
assert(api.state.rects.fwd10.x == right.x and api.state.rects.fwd10.w == right.w, 'feedback moved hit target')
now = now + 0.36; api.flush_relative()
assert(commands[#commands][2] == '5.000', 'feedback changed net seek command')
-- Hover eases, is drawn on crossing, and stops its own timer; presses dip and recover.
now = now + 2; api.render(); now = now + 1; api.render()
assert(not api.motion.timer:is_enabled(), 'idle dock kept animating')
local info = api.state.rects.info
props['mouse-pos'] = {x = info.x + info.w / 2, y = info.y + info.h / 2}
observers['mouse-pos']('', props['mouse-pos'])
assert(api.state.glides['hover/info'].to == 1 and api.motion.timer:is_enabled(), 'hover waited for a tick')
now = now + 0.5; api.render(); assert(not api.motion.timer:is_enabled(), 'hover left its timer running')
local pausedBefore = props.pause
local play = api.state.rects.play
props['mouse-pos'] = {x = play.x + play.w / 2, y = play.y + play.h / 2}
keys.MBTN_LEFT({event = 'down'}); keys.MBTN_LEFT({event = 'up'})
assert(api.state.glides['press/play'].to == 1 and props.pause ~= pausedBefore, 'press did not dip')
now = now + 0.13; api.render(); assert(api.state.glides['press/play'].to == 0, 'press did not recover')
now = now + 0.5; api.render(); assert(not api.motion.timer:is_enabled(), 'press left its timer running')
assert(api.state.rects.play.w == play.w, 'press moved its hit target')
props.pause = pausedBefore
api.state.reduce_motion = true; keys.MBTN_LEFT({event = 'down'}); keys.MBTN_LEFT({event = 'up'})
assert(api.state.glides['press/play'].to == 0 and not api.motion.timer:is_enabled(), 'Reduce Motion must not dip')
api.state.reduce_motion = false; props.pause = pausedBefore
now = now + 1
observers['user-data/fastio-reduce-motion']('', true)
now = now + 1; keys.LEFT()
assert(api.turn(api.state.seek_feedback, now + 0.07) == 0 and not api.motion.timer:is_enabled())
assert(api.state.seek_feedback.seconds == 5, 'Reduce Motion lost the amount')
now = now + 0.36; api.flush_relative()
observers['user-data/fastio-reduce-motion']('', false)
for _, entry in ipairs({{'Глава 19','Chapter 19'},{' ГЛАВА № 2 ','Chapter 2'},
        {'Глава 19: Прощание','Глава 19: Прощание'},{'Arrakeen','Arrakeen'}}) do
    assert(api.display_chapter(entry[1]) == entry[2], 'chapter title altered unexpectedly')
end
-- Playback corrections change mpv properties directly. Only explicit OSC
-- input writes a scoped party intent.
props.pause = false
props['time-pos'] = 12
keys.SPACE()
assert(props['user-data/fastio-party-input']:match('|12.000|1|1.000$'))
keys.RIGHT(); now = now + .36; api.flush_relative()
assert(props['user-data/fastio-party-input']:match('|17.000|1|1.000$'))
-- Replacing media cancels both pending input paths, even after the fallback
-- timers become due or a mouse-up from the old file arrives.
for _, kind in ipairs({'relative', 'drag'}) do
    api.state.duration, api.state.time_pos = 1000, 400
    api.render()
    if kind == 'relative' then api.queue_relative(5)
    else api.queue_drag(api.state.seek.x + api.state.seek.w * 0.6) end
    api.state.grid = {100, 800}
    api.state.cache_time = 600
    api.state.toast = {label = 'Intro', start_t = 0, expires = now + 10}
    api.state.native_menu, api.state.menu = true, 'sub'
    api.state.cache_open, api.state.info_open = true, true
    api.state.next_shown = now
    props['sub-visibility'] = 'no'
    api.state.buffering_since = now - 1
    api.ring_wake()
    api.ring.shown = 1
    before = #commands
    messages['fastio-reset']()
    assert(api.state.duration == nil and api.state.time_pos == nil and api.state.cache_time == nil,
        'reset retained old timeline')
    assert(api.state.grid == nil and api.state.seek_preview == nil, 'reset retained seek metadata')
    assert(api.state.menu == nil and props['user-data/fastio-menu'] == '', 'native menu did not close')
    assert(not api.state.cache_open and not api.state.info_open and api.state.toast == nil,
        'reset retained old panels or skip toast')
    assert(api.state.next_shown == nil and props['sub-visibility'] == 'yes', 'reset retained file-specific state')
    assert(not api.ring.timer:is_enabled() and api.ring.shown == 0, 'old buffering animation survived')
    -- Replacement metadata may arrive before the stale input timer runs.
    api.state.duration, api.state.time_pos = 2000, 0
    now = now + 4
    for _, t in ipairs(timers) do
        if t.enabled and t.interval == 0.05 then t.callback() end
    end
    api.commit_drag()
    assert(#commands == before, kind .. ' seek leaked into replacement media')
end
-- New-file input still works after cancellation.
api.queue_relative(5)
now = now + 0.36
api.flush_relative()
assert(#commands == before + 1 and commands[#commands][2] == '5.000', 'new file seek was lost')
-- Dock hidden: arrows show only their own button, in its place; the dock stays away.
do
    api.state.duration, api.state.time_pos, api.state.pause, api.state.reduce_motion = 1000, 400, false, false
    api.state.menu, api.state.info_open, api.state.cache_open, api.state.server_status = nil, false, false, nil
    props['mouse-pos'] = nil
    api.state.visible = true; api.render(); local places = api.state.rects; now = now + 30; api.tick()
    assert(not api.state.visible, 'dock must hide first')
    now = now + 1; api.render()
    local before = #commands
    keys.RIGHT(); now = now + 0.2; api.bezel.step()
    assert(not api.state.visible, 'an arrow woke the dock')
    local shown = api.bezel.overlay.data
    assert(shown:find('}+5', 1, true), 'missing +5')
    local function at(rect) return string.format('pos(%g,%g)', rect.x + rect.w / 2, rect.y + rect.h / 2) end
    assert(shown:find(at(places.fwd10), 1, true), '+5 is not where the dock keeps it')
    assert(not shown:find('Arrakeen', 1, true) and not shown:find('Cache', 1, true), 'bezel must hold only the seek')
    keys.RIGHT(); now = now + 0.1; api.bezel.step()
    assert(api.bezel.overlay.data:find('}+10', 1, true), 'repeats must add up')
    now = now + 0.36; api.flush_relative()
    assert(#commands == before + 1 and commands[#commands][2] == '10.000', 'hidden seek must commit once')
    messages['event:seek'](); api.tick()
    assert(not api.state.visible, "the seek's own report woke the dock")
    keys.LEFT(); now = now + 0.1; api.bezel.step()
    assert(api.bezel.overlay.data:find('}−5', 1, true), 'missing −5')
    assert(api.bezel.overlay.data:find(at(places.back10), 1, true), '−5 is not where the dock keeps it')
    now = now + 0.36; api.flush_relative()
    for _ = 1, 20 do now = now + 0.1; if api.bezel.timer:is_enabled() then api.bezel.step() end end
    assert(api.bezel.feedback == nil and not api.bezel.timer:is_enabled(), 'bezel left its timer running')
    assert(not api.state.visible)
    -- With the dock up, its own button is the feedback.
    now = now + 5; messages['event:seek'](); assert(api.state.visible, 'other seeks still show the dock')
    keys.RIGHT(); assert(api.bezel.feedback == nil and api.state.seek_feedback.seconds == 5, 'bezel drawn over a visible dock')
    now = now + 0.36; api.flush_relative()
    -- Moving the pointer mid-seek hands over to the dock. A new file clears it.
    now = now + 30; api.state.visible = false; api.render()
    keys.RIGHT(); now = now + 0.2; api.bezel.step(); messages['fastio-activity']()
    for _ = 1, 10 do now = now + 0.1; if api.bezel.timer:is_enabled() then api.bezel.step() end end
    assert(api.state.visible and api.bezel.feedback == nil, 'dock and bezel overlapped')
    now = now + 1; api.flush_relative(); api.state.visible = false; keys.LEFT(); messages['fastio-reset']()
    assert(api.bezel.feedback == nil and not api.bezel.timer:is_enabled(), 'bezel survived a new file')
    api.state.reduce_motion, api.state.visible = true, false
    api.state.duration, api.state.time_pos = 1000, 400
    keys.RIGHT(); now = now + 0.2; api.bezel.step()
    assert(api.bezel.overlay.data:find('}+5', 1, true), 'Reduce Motion lost the amount')
    api.bezel.close(); now = now + 1; api.flush_relative(); api.state.reduce_motion = false
end
do
    api.state.visible, api.state.first_frame, api.state.loading = true, true, false
    messages['fastio-status']('retryable\nThis source is taking longer than usual')
    now = now + 1; api.render()
    local retry, source = api.state.rects.retry, api.state.rects.source
    assert(retry and source and disjoint(retry, source), 'recovery actions overlap or are missing')
    local function click(rect)
        props['mouse-pos'] = {x = rect.x + rect.w / 2, y = rect.y + rect.h / 2}
        keys.MBTN_LEFT({event = 'down'}); keys.MBTN_LEFT({event = 'up'})
    end
    click(retry)
    assert(props['user-data/fastio-source'] == 'retry-1', 'retry did not reach the embedded session')
    click(source)
    assert(props['user-data/fastio-source'] == 'another', 'source picker action missing')
    messages['fastio-status']('buffer\nWaiting for the provider · 15s')
    assert(not api.state.rects.retry and api.state.rects.source, 'cooldown should keep only source selection available')
    assert(api.overlay.data:find('Waiting for the provider', 1, true))
    messages['fastio-status']('')
    assert(not api.state.rects.retry and not api.state.rects.source, 'recovery actions survived playback')
end
do
    local token = "fixture-up-next"
    api.state.first_frame, api.state.loading, api.state.pause = true, false, false
    api.state.duration, api.state.time_pos, api.state.visible = 2400, 2375, true
    api.state.buffering_since = nil
    messages['fastio-next']("0.99\nS1E2\nA second episode\n" .. token)
    api.render()
    assert(not api.state.rects.nextPlay, 'Up next opened before its threshold')
    api.state.time_pos, api.state.visible = 2376, false
    api.tick(); now = now + 0.3; api.render()
    assert(api.state.rects.nextPlay and api.state.rects.nextDismiss, 'Up next failed to reveal')
    now = now + 8; api.tick()
    assert(not props['user-data/fastio-next'], 'watching the card must never cut off an episode')
    messages['fastio-activity'](); now = now + 0.3; api.render()
    local rect = api.state.rects.nextDismiss
    props['mouse-pos'] = {x = rect.x + rect.w / 2, y = rect.y + rect.h / 2}
    keys.MBTN_LEFT({event = 'down'}); keys.MBTN_LEFT({event = 'up'})
    assert(props['user-data/fastio-next'] == 'dismiss|' .. token)
    messages['fastio-next']("0.99\nS1E2\nA second episode\n" .. token)
    assert(not api.state.rects.nextPlay, 'a metadata update reopened a dismissed card')
    messages['fastio-next']("0.99\nS1E3\nThird\nnew-fixture")
    api.state.visible = true; now = now + 0.3; api.render()
    rect = api.state.rects.nextPlay
    props['mouse-pos'] = {x = rect.x + rect.w / 2, y = rect.y + rect.h / 2}
    keys.MBTN_LEFT({event = 'down'}); keys.MBTN_LEFT({event = 'up'})
    assert(props['user-data/fastio-next'] == 'play|new-fixture')
    messages['fastio-next']('')
end
do
    -- Detected or online closing credits bring Up next forward; a mid-file
    -- outro chapter does not.
    local token = "fixture-credits"
    api.state.first_frame, api.state.loading, api.state.pause = true, false, false
    api.state.duration, api.state.visible, api.state.buffering_since = 2400, true, nil
    api.state.next_dismissed, api.state.next_shown = false, nil
    messages['fastio-skip']("1000|1100|Outro")
    messages['fastio-next']("0.99\nS1E4\nFourth\n" .. token)
    api.state.time_pos = 1050; api.tick(); now = now + 0.3; api.render()
    assert(not api.state.rects.nextPlay, 'a mid-file outro must not open Up next')
    messages['fastio-skip']("2210|2400|Outro")
    api.state.time_pos = 2205; api.tick(); now = now + 0.3; api.render()
    assert(not api.state.rects.nextPlay, 'Up next opened before the credits')
    api.state.time_pos = 2211; api.tick(); now = now + 0.3; api.render()
    assert(api.state.rects.nextPlay, 'Up next did not open at the detected credits')
    messages['fastio-skip']("")
    messages['fastio-next']('')
end
local strip = os.getenv('FASTIO_OSC_FIXTURE_DIR')
if strip then
    api.state.duration, api.state.time_pos, api.state.visible = 1000, 400, false
    local head = '[Script Info]\nScriptType: v4.00+\nPlayResX: 1440\nPlayResY: 900\nScaledBorderAndShadow: yes\nWrapStyle: 2\n\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\nStyle: Default,JetBrains Sans,16,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n'
    props['osd-dimensions'] = {w = 1440, h = 900}
    local n, at0 = 0, now
    local function dump()
        n = n + 1
        local out = assert(io.open(strip .. '/osc-bezel-' .. n .. '.ass', 'w')); out:write(head)
        for line in (api.bezel.overlay.data or ''):gmatch('[^\n]+') do out:write('Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,' .. line .. '\n') end
        out:close()
    end
    local function run(seconds) local stop = now + seconds - 0.0001; while now < stop do now = now + 1 / 60; if api.bezel.timer:is_enabled() then api.bezel.step() end end end
    keys.RIGHT(); run(0.05); dump(); run(0.05); dump(); run(0.15); dump()
    keys.RIGHT(); run(0.06); dump(); run(0.2); dump(); for _ = 1, 10 do keys.RIGHT(); run(0.03) end; dump()
    keys.LEFT(); run(0.08); dump(); run(0.2); dump(); run(0.45); dump()
    run(1); now = now + 1; api.flush_relative()
end
if strip then
    props['osd-dimensions'] = {w = 1440, h = 900}
    api.state.duration, api.state.time_pos, api.state.visible = 1000, 400, true
    api.state.seek_feedback, api.state.glides, api.state.seek_amount = nil, {}, {}
    now = now + 2; api.render()
    api.queue_relative(5)
    local start = now
    for i, at in ipairs({0, 0.05, 0.1, 0.18, 0.3, 0.6, 0.72, 0.8, 1.0}) do
        now = start + at
        if i == 5 then api.queue_relative(5) end
        api.render()
        local out = assert(io.open(strip .. '/osc-seek-' .. i .. '.ass', 'w'))
        out:write('[Script Info]\nScriptType: v4.00+\nPlayResX: 1440\nPlayResY: 900\nScaledBorderAndShadow: yes\nWrapStyle: 2\n\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\nStyle: Default,JetBrains Sans,16,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n')
        for line in api.overlay.data:gmatch('[^\n]+') do
            out:write('Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,' .. line .. '\n')
        end
        out:close()
    end
end
if strip then
    -- Panel states: reading from the helper, buffering with the player only, whole film ready.
    local function dump(name)
        api.state.visible = true; api.render(); now = now + 1; api.render(); now = now + 1; api.render()
        local out = assert(io.open(strip .. '/osc-panel-' .. name .. '.ass', 'w'))
        out:write('[Script Info]\nScriptType: v4.00+\nPlayResX: 1440\nPlayResY: 900\nScaledBorderAndShadow: yes\nWrapStyle: 2\n\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\nStyle: Default,JetBrains Sans,16,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n')
        for line in api.overlay.data:gmatch('[^\n]+') do out:write('Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,' .. line .. '\n') end
        out:close()
    end
    api.state.seek_feedback, api.state.seek_preview, api.state.buffering_since = nil, nil, nil
    api.state.duration, api.state.time_pos, api.state.cache_open = 9360, 400, true
    api.state.cache_snapshot = {ahead_s = 77, hot_bytes = 412e6, hot_cap = 671e6, cold_bytes = 1.84e9, target_ahead_s = 120}
    api.state.fetch_rate = 9.4e6; dump('filling')
    api.state.cache_snapshot, api.state.fetch_rate = nil, nil
    api.state.demuxer_ranges, api.state.demuxer_bytes = {{start = 380, ["end"] = 417}}, 84e6
    api.state.buffering_since = now; dump('buffering')
    api.state.buffering_since = nil
    api.state.cache_snapshot = {ahead_s = 9000, hot_bytes = 412e6, cold_bytes = 6.2e9}; dump('complete')
    api.state.cache_snapshot, api.state.demuxer_ranges, api.state.demuxer_bytes = nil, {}, nil; dump('unknown')
    api.state.cache_open, api.state.info_open = false, true
    props['video-params'] = {w = 3840, h = 1604, gamma = 'pq'}; props['video-format'] = 'hevc'
    props['audio-codec-name'] = 'eac3'; props['audio-params'] = {['hr-channels'] = '7.1'}
    props['file-format'] = 'mkv'; props['container-fps'] = 23.976; props.path = 'http://127.0.0.1:50211/x'; dump('info')
end
-- Scene replies belong to the active seek-bar request and file. The fallback
-- draws immediately, a bitmap fades in at the dock, and leaving clears it.
messages['fastio-reset']()
api.state.duration, api.state.time_pos = 120, 10
api.state.visible, api.state.first_frame, api.state.loading = true, true, false
props['osd-dimensions'] = {w = 1440, h = 900}
props['mouse-pos'] = {x = 720, y = 788}
api.render()
local scene_property = 'user-data/fastio-scene-preview'
local first_scene = assert(props[scene_property]:match('^(%d+)|'))
assert(api.overlay.data:find('}1:00', 1, true) and not api.state.scene_overlay,
    'a pending scene must show its time only')
-- A pending preview must survive the 2.5 s playback idle timeout.
api.state.pause, api.state.last_activity = false, now
now = now + 3
api.tick()
assert(api.state.visible and props[scene_property]:match('^(%d+)|') == first_scene,
       'a stationary seek-bar request was cancelled by the idle timer')
props['mouse-pos'] = {x = 1350, y = 788}
api.render()
local second_scene = assert(props[scene_property]:match('^(%d+)|'))
assert(props[scene_property]:match('|114.941|'), 'scene sampling must use the actual hovered time')
assert(first_scene ~= second_scene, 'a new hover must replace the outstanding request')
messages['fastio-scene-preview'](first_scene .. '\n/stale.bgra')
assert(not api.state.scene_overlay, 'an obsolete image must not appear')
messages['fastio-scene-preview'](second_scene .. '\n/fresh.bgra')
local added = commands[#commands]
assert(added[1] == 'overlay-add' and added[2] == 8 and added[5] == '/fresh.bgra'
    and added[6] > 0 and added[4] >= 900 * 0.63 and added[3] + added[8] <= 1440 - 32,
    'the fade must use a rounded bitmap within the bottom and right margins')
now = now + 0.1
api.render()
assert(commands[#commands][1] == 'overlay-add' and commands[#commands][6] == 0,
    'the fade must finish on the full-opacity frame')
messages['fastio-pointer-left']()
assert(commands[#commands][1] == 'overlay-remove' and props[scene_property] == '',
    'the preview must disappear and cancel on leave')
-- A fast sweep must retain the newest bitmap if older replies arrive later.
messages['fastio-pointer-entered']()
local sweep = {}
for _, x in ipairs({479, 480, 1075, 690}) do
    props['mouse-pos'] = {x = x, y = 788}
    api.render()
    sweep[#sweep + 1] = assert(props[scene_property]:match('^(%d+)|'))
end
assert(sweep[1] ~= sweep[2], 'adjacent hovers across a GOP boundary require separate requests')
local newest = sweep[#sweep]
messages['fastio-scene-preview'](newest .. '\n/newest.bgra')
local newest_command = commands[#commands]
for i = #sweep - 1, 1, -1 do
    messages['fastio-scene-preview'](sweep[i] .. '\n/out-of-order.bgra')
    assert(commands[#commands] == newest_command and api.state.scene_image.id == tonumber(newest),
        'a late reply must not replace the newest resolved bitmap')
end
-- A completed cue follows the pointer with no clear, refetch or replayed fade.
messages['fastio-pointer-left']()
props['mouse-pos'] = {x = 720, y = 788}
messages['fastio-pointer-entered']()
api.render()
local held = props[scene_property]
messages['fastio-scene-preview'](held:match('^(%d+)|') .. '\n/same.bgra\n59\n61')
now = now + 0.15
api.render()
local oldX = commands[#commands][3]
local previous = #commands
for x = 721, 730 do
    props['mouse-pos'] = {x = x, y = 788}
    api.render()
    assert(props[scene_property] == held and api.state.scene_image, 'same cue refetched')
    assert(#commands == previous + 1 and commands[#commands][1] == 'overlay-add'
        and commands[#commands][6] == 0 and commands[#commands][3] > oldX, 'overlay flashed or lagged')
    oldX, previous = commands[#commands][3], #commands
end
props['mouse-pos'] = {x = 732, y = 788}
api.render()
assert(props[scene_property] ~= held and not api.state.scene_image, 'stale cue was retained')
print('OSC presentation, seek, replacement reset and scene preview contracts pass (inert fixture).')
-- A moving pointer should be served synchronously for all rendered cues
-- it crosses on a reverse sweep. Use exact synthetic, nonoverlapping ranges.
local files = {}
require('mp.utils').file_info = function(path)
    return files[path] and {size = files[path]} or nil
end
local function point(x)
    props['mouse-pos'] = {x = x, y = 788}
    now = now + 1/120
    api.render()
end
local function seed(x)
    point(x)
    local id, at, w, h = props[scene_property]:match('^(%d+)|([%d.]+)|(%d+)|(%d+)$')
    local path = '/cue' .. x .. '.still.bgra'
    files[path] = tonumber(w)*tonumber(h)*4
    messages['fastio-scene-preview'](id .. '\n' .. path .. '\n' .. (at-0.2) .. '\n' .. (at+0.2))
    return path
end
local targets = {}
for x=100,1300,12 do targets[x]=seed(x) end
local started = os.clock()
local hits, calls = 0, 0
for x=1288,100,-12 do
    local before = props[scene_property]
    point(x)
    if props[scene_property] ~= before then calls = calls + 1 end
    if api.state.scene_image and api.state.scene_image.path == targets[x]
       and commands[#commands][1] == 'overlay-add' and commands[#commands][6] == 0 then hits = hits+1 end
end
print(string.format('Reverse sweep hits=%d requests=%d cpu=%.3fms',hits,calls,1000*(os.clock()-started)))
if not os.getenv('MEASURE_OLD') then
    assert(hits==100 and calls==0, 'reverse motion waited for native decoding')
    files[targets[112]]=nil
    point(112)
    assert(not api.state.scene_image,'evicted image returned')
    point(124)
    assert(api.state.scene_image.path == targets[124], 'pending lookup prevented a cached hit')
    messages['fastio-reset']()
    api.state.visible, api.state.first_frame, api.state.loading = true, true, false
    api.state.duration = 120
    point(136)
    assert(not api.state.scene_image, 'cached still survived a source reset')
end
if not os.getenv('MEASURE_OLD') then
    point(390)
    local id,_,w,h = props[scene_property]:match('^(%d+)|([%d.]+)|(%d+)|(%d+)$')
    local neighbor = '/resident.still.bgra'
    files[neighbor] = tonumber(w)*tonumber(h)*4
    messages['fastio-scene-stored'](id .. '\n' .. neighbor .. '\n32\n33')
    assert(not api.state.scene_image, 'preparing an adjacent cue replaced the current image')
    point(405)
    assert(api.state.scene_image and api.state.scene_image.path == neighbor, 'cached neighbor missed')
end
-- Preparation can be stopped without pausing the movie.
do
    messages['fastio-reset']()
    api.state.visible, api.state.first_frame, api.state.loading = true, true, false
    api.state.duration, api.state.cache_open = 120, true
    observers['user-data/fastio-preview-coverage']('', '3|40|720p|65536')
    now = now + .4; api.render(); now = now + .3; api.render()
    local r = assert(api.state.rects.preview_toggle)
    props['mouse-pos'] = {x=r.x+r.w/2,y=r.y+r.h/2}
    local paused = props.pause
    keys.MBTN_LEFT({event='down'});keys.MBTN_LEFT({event='up'})
    assert(props['user-data/fastio-build-paused']=='yes' and props.pause==paused)
    keys.MBTN_LEFT({event='down'});keys.MBTN_LEFT({event='up'})
    assert(props['user-data/fastio-build-paused']=='no' and props.pause==paused)
    observers['user-data/fastio-preview-coverage']('', '40|40|720p|99999')
    api.render()
    assert(not api.state.rects.preview_toggle and api.overlay.data:find('Ready',1,true))
    messages['fastio-reset']()
    assert(not api.state.scene_coverage)
    print('PASS preview progress, pause, resume, completion, reset')
end

do
    messages['fastio-reset']()
    assert(props['user-data/fastio-build-paused']=='yes')
    api.state.visible, api.state.first_frame, api.state.loading = true, true, false
    api.state.duration, api.state.cache_open = 120, true
    observers['user-data/fastio-preview-coverage']('', '0|40|main|0')
    now = now + .4; api.render(); now = now + .3; api.render()
    assert(api.overlay.data:find('Previews on demand',1,true))
    local r = assert(api.state.rects.preview_toggle)
    props['mouse-pos'] = {x=r.x+r.w/2,y=r.y+r.h/2}
    keys.MBTN_LEFT({event='down'});keys.MBTN_LEFT({event='up'})
    assert(props['user-data/fastio-build-paused']=='no')
    messages['fastio-reset']()
    assert(props['user-data/fastio-build-paused']=='yes')
    print('PASS on demand by default and after file switch')
end

-- Floating pictures during motion are independent of the exact reply.
do
    messages['fastio-reset']()
    api.state.visible, api.state.first_frame, api.state.loading = true, true, false
    api.state.duration = 120
    point(200)
    local first = seed(224)
    local start = #commands
    point(320)
    local one = api.state.scene_request.id
    assert(not api.state.scene_image and commands[#commands][5] == first)
    local x = commands[#commands][3]
    for i=1,25 do
        point(320 + 4*i)
        local move = commands[#commands]
        assert(move[1]=='overlay-add' and move[3]>x and move[5]==first, 'moving still lost its anchor')
        x=move[3]
    end
    for i=start+1,#commands do
        assert(commands[i][1]~='overlay-remove', 'inter-frame blank during continuous movement')
    end
    local two=api.state.scene_request.id
    point(460)
    local current=api.state.scene_request
    local function deliver(id,sampled,path)
        files[path]=current.w*current.h*4
        messages['fastio-scene-stored'](id..'\n'..path..'\n32\n33\n'..sampled)
    end
    deliver(current.id,two,'/progress.still.bgra')
    assert(not api.state.scene_image and commands[#commands][5]=='/progress.still.bgra')
    deliver(current.id,one,'/late.still.bgra')
    assert(commands[#commands][5]=='/progress.still.bgra','out of order reply rolled picture backwards')
    local at=current.time/1000
    local path='/correct.still.bgra'
    files[path]=current.w*current.h*4
    messages['fastio-scene-preview'](current.id..'\n'..path..'\n'..(at-.1)..'\n'..(at+.1))
    assert(api.state.scene_image.path==path and commands[#commands][5]==path,'exact reply could not replace floating picture')
    deliver(current.id,one,'/stale.still.bgra')
    assert(commands[#commands][5]==path)
    point(640)
    assert(commands[#commands][5]==path)
    now=now+.21; api.render()
    assert(not api.state.scene_overlay and not api.state.scene_image and api.state.scene_request,
        'a stopped pointer retained a different scene')
    local pending=api.state.scene_request
    deliver(pending.id,two,'/stopped.still.bgra')
    assert(not api.state.scene_overlay,'late image reappeared after settling')
    point(660)
    messages['fastio-pointer-left']()
    assert(not api.state.scene_overlay and props[scene_property]=='')
    messages['fastio-pointer-entered']()
    point(800)
    deliver(api.state.scene_request.id,one,'/previous.still.bgra')
    assert(not api.state.scene_overlay,'an earlier hover session reappeared')
    seed(900); point(970)
    assert(api.state.scene_overlay)
    props['osd-dimensions']={w=1600,h=1000}
    props['mouse-pos']={x=1100,y=876}
    api.render()
    assert(not api.state.scene_overlay,'old overlay was drawn at a new stride')
    messages['fastio-reset']()
    assert(not api.state.scene_overlay and not api.state.scene_request)
    print('PASS continuous motion, monotonic updates, exact settle, leave and resize')
end
