-- Inert presentation/input-contract check; no mpv, network or media required.
-- From repository root: luajit fastio/scripts/tests/osc_presentation.lua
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
-- Append a return inside the same lexical scope; production script exports nothing.
local compile = loadstring or load
local api = assert(compile(source .. [[
return {state = state, tick = tick, render = render, queue_drag = queue_drag,
 timeline = timeline, scene = scene,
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
assert(not observers["demuxer-cache-state"] and not observers["demuxer-cache-time"],
       "the closed Cache panel subscribed to the demuxer")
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
do
    local update = assert(observers["demuxer-cache-state"], "Cache did not subscribe when opened")
    local previous = api.state.demuxer_ranges
    update(nil, {["seekable-ranges"] = previous, ["total-bytes"] = 123456})
    assert(api.state.demuxer_bytes == 123456)
    api.state.cache_open = false
    api.render()
    assert(not observers["demuxer-cache-state"], "Cache kept reading after it was closed")
    update(nil, {["total-bytes"] = 3})
    assert(api.state.demuxer_bytes ~= 3, "a late callback reached the hidden panel")
    api.state.cache_open = true
    api.render()
    assert(observers["demuxer-cache-state"], "Cache did not resubscribe")
    observers["demuxer-cache-state"](nil, {["seekable-ranges"] = previous})
    assert(not api.state.demuxer_bytes)
    print("PASS Cache observes demux ranges only on demand")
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
-- Precision trackpad axes stay distinct. The first step is immediate and
-- rapid repeats are sent as one net delta when the gesture rests.
messages['fastio-trackpad-step']('horizontal 2')
assert(#commands == commandCount + 1 and commands[#commands][2] == '2.000')
messages['fastio-trackpad-step']('horizontal -1')
assert(#commands == commandCount + 1)
now = now + 0.136; api.flush_relative()
assert(#commands == commandCount + 2 and commands[#commands][1] == 'seek' and commands[#commands][2] == '-1.000')
messages['fastio-trackpad-step']('vertical -2')
assert(props.volume == 95 and #commands == commandCount + 2)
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
-- Isolated arrows and wheel notches seek on the input edge. The first
-- delta must not be counted again when the trailing timer fires.
before = #commands
keys.RIGHT()
assert(#commands == before + 1 and commands[#commands][2] == '5.000'
    and commands[#commands][3] == 'relative+exact', 'isolated arrow was delayed')
now = now + .02; keys.RIGHT()
now = now + .02; keys.RIGHT()
now = now + .12; api.flush_relative()
assert(#commands == before + 1, 'arrow repeats fired before idle')
now = now + .016; api.flush_relative()
assert(#commands == before + 2 and commands[#commands][2] == '10.000', 'arrows did not coalesce')
now = now + 1; keys['Shift+WHEEL_DOWN']()
assert(#commands == before + 3 and commands[#commands][2] == '-5.000', 'isolated wheel notch was delayed')
-- A second press continues the visible angle. It cannot create another timer
-- or move the underlying button. Mouse and keyboard use the same animation.
now = now + 1
local right = api.state.rects.fwd10
props['mouse-pos'] = {x = right.x + right.w / 2, y = right.y + right.h / 2}
local before_click = #commands
keys.MBTN_LEFT({event = 'down'})
keys.MBTN_LEFT({event = 'up'})
assert(#commands == before_click + 1 and commands[#commands][2] == '5.000', 'skip button was delayed')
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
    if kind == 'relative' then api.queue_relative(5); api.queue_relative(5)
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
    assert(#commands == before + 2 and commands[#commands][2] == '5.000', 'two isolated hidden seeks should fire immediately')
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
messages['fastio-pointer-entered']()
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
-- Distinct sampled destinations may reply in any order. A faster burst
-- between samples is covered below using the actual mouse observer.
messages['fastio-pointer-entered']()
local sweep = {}
for _, x in ipairs({479, 480, 1075, 690}) do
    now = now + .081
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
assert(props[scene_property] ~= held and not api.state.scene_image and api.scene.held
    and api.state.scene_overlay and commands[#commands][5] == '/same.bgra',
    'cue miss blanked the surface or counted the held image as a hit')
print('OSC presentation, seek, replacement reset and scene preview contracts pass (inert fixture).')
-- A moving pointer should be served synchronously for all rendered cues
-- it crosses on a reverse sweep. Use exact synthetic, nonoverlapping ranges.
local files, stats = {}, 0
require('mp.utils').file_info = function(path)
    stats = stats + 1
    return files[path] and {size = files[path]} or nil
end
local function fire_once(t)
    if not t then return end
    assert(t.enabled, 'a dead hover deadline was reused')
    t:kill()
    now = now + t.interval
    t.callback()
end
local function point(x, elapsed, y)
    props['mouse-pos'] = {x = x, y = y or 788}
    now = now + (elapsed or 1/120)
    observers['mouse-pos']('', props['mouse-pos'])
end
local function seed(x)
    point(x)
    fire_once(api.scene.timer)
    local id, at, w, h = props[scene_property]:match('^(%d+)|([%d.]+)|(%d+)|(%d+)$')
    local path = '/cue' .. x .. '.still.bgra'
    files[path] = tonumber(w)*tonumber(h)*4
    messages['fastio-scene-preview'](id .. '\n' .. path .. '\n' .. (at-0.2) .. '\n' .. (at+0.2))
    assert(api.state.scene_image and api.state.scene_image.path == path, 'seed did not resolve at ' .. x)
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
do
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
do
    point(390, .04)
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

-- Keep the last displayed surface during a sweep. Never install an unrelated late reply.
do
    messages['fastio-reset']()
    api.state.visible, api.state.first_frame, api.state.loading = true, true, false
    api.state.duration = 120
    point(200)
    seed(224)
    local start = #commands
    point(320)
    local one = api.state.scene_request
    assert(not api.state.scene_image and api.state.scene_overlay and api.scene.held)
    local held_path = api.scene.held.path
    for i=1,25 do
        point(320 + 4*i)
        assert(not api.state.scene_image and api.scene.held.path == held_path, 'wrong cue during motion')
    end
    for i=start+1,#commands do
        assert(commands[i][1] ~= 'overlay-remove', 'cold sweep blinked off')
        if commands[i][1] == 'overlay-add' then assert(commands[i][5] == held_path) end
    end
    local two = api.state.scene_request
    point(460, .081)
    local current=api.state.scene_request
    local function deliver(id, sampled, path)
        files[path] = current.w * current.h * 4
        local first = math.floor(sampled.time / 1000)
        messages['fastio-scene-stored'](string.format('%d\n%s\n%d\n%d\n%d', id, path, first, first + 1, sampled.id))
    end
    deliver(current.id,two,'/progress.still.bgra')
    assert(not api.state.scene_image and api.scene.held.path == held_path, 'late cue followed the cursor')
    deliver(current.id,one,'/late.still.bgra')
    assert(api.scene.held.path == held_path, 'out of order reply rolled picture backwards')
    messages['fastio-scene-preview'](current.id..'\n/wrong.still.bgra\n0\n0.1')
    assert(api.scene.held.path == held_path and not api.state.scene_image, 'wrong interval accepted for current request')
    local at=current.time/1000
    local path='/correct.still.bgra'
    files[path]=current.w*current.h*4
    messages['fastio-scene-preview'](current.id..'\n'..path..'\n'..(at-.1)..'\n'..(at+.1))
    assert(api.state.scene_image.path==path and commands[#commands][5]==path,'exact reply could not replace floating picture')
    deliver(current.id,one,'/stale.still.bgra')
    assert(commands[#commands][5]==path)
    point(640)
    assert(api.state.scene_overlay and commands[#commands][5] == path)
    now=now+.21; api.render()
    assert(api.scene.held.path == path and not api.state.scene_image and api.state.scene_request,
        'a stopped pointer lost continuity or accepted an unrelated cue')
    local pending=api.state.scene_request
    deliver(pending.id,two,'/stopped.still.bgra')
    assert(api.scene.held.path == path,'late image reappeared after settling')
    point(660)
    messages['fastio-pointer-left']()
    assert(not api.state.scene_overlay and not api.scene.held and props[scene_property]=='')
    messages['fastio-pointer-entered']()
    point(800)
    deliver(api.state.scene_request.id,one,'/previous.still.bgra')
    assert(not api.state.scene_overlay,'an earlier hover session reappeared')
    seed(900); point(901)
    assert(api.state.scene_overlay, 'matching cue dropped before resize')
    props['osd-dimensions']={w=1600,h=1000}
    props['mouse-pos']={x=1100,y=876}
    observers['osd-dimensions']('', props['osd-dimensions'])
    assert(not api.state.scene_overlay and not api.state.scene_request, 'old overlay was drawn at a new stride')
    messages['fastio-reset']()
    assert(not api.state.scene_overlay and not api.state.scene_request)
    print('PASS continuous motion, monotonic updates, exact settle, leave and resize')
end

-- Deterministic OSC captures. Bitmap overlays have their own mpv commands and
-- are checked independently from the ASS layer below.
local function capture_panel(name)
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

local function player_fixture()
    props['osd-dimensions'] = {w = 1440, h = 900}
    props['mouse-pos'] = nil
    props['time-pos'] = 4092
    props['chapter-list'] = {{time = 0, title = 'The Spice Raids'}, {time = 5400, title = 'The Worm Ride'}}
    messages['fastio-options']('0|0|0|0|1|0')
    messages['fastio-reset']()
    messages['fastio-pointer-entered']()
    messages['fastio-meta']('Dune: Part Two\n2024')
    api.state.native_menu, api.state.reduce_motion, api.state.pause = false, true, false
    api.state.duration, api.state.time_pos, api.state.first_frame = 10020, 4092, true
    api.state.loading, api.state.visible = false, true
    now = now + 1
    api.render()
end

-- Exercise the observer path, the same request wire as Swift and the actual
-- overlay commands. A held picture is distinct from a resolved cue.
local function timeline_fixture()
    player_fixture()
    api.state.duration, api.state.time_pos = 120, 10
    props['chapter-list'] = {{time = 0, title = 'Opening'}, {time = 60, title = 'Arrakeen'}}
    observers['chapter-list']()
    api.render()
end
local function hover_at(time, elapsed)
    local seek, r = api.state.seek, api.state.rects.seek
    point(seek.x + seek.w * (time / api.state.duration), elapsed, r.y + r.h / 2)
end
local function reply(request, name, first, limit, stored, sampled)
    local path = '/' .. name .. '.still.bgra'
    files[path] = request.w * request.h * 4
    local wire = string.format('%d\n%s\n%.8f\n%.8f', request.id, path, first, limit)
    if sampled then wire = wire .. '\n' .. sampled.id end
    messages[stored and 'fastio-scene-stored' or 'fastio-scene-preview'](wire)
    return path
end
local function assert_quiet(start, party)
    for i = start + 1, #commands do
        assert(commands[i][1] ~= 'seek', 'a hover caused playback to seek')
    end
    assert(props['user-data/fastio-party-input'] == party, 'a hover sent playback intent')
end

do
    timeline_fixture()
    local start, party = #commands, props['user-data/fastio-party-input']
    hover_at(0)
    local opening = assert(api.state.scene_request)
    assert(opening.time == 0 and api.overlay.data:find('}0:00 / 2:00', 1, true))
    local first = reply(opening, 'first', 0, 1)
    hover_at(.999)
    assert(api.state.scene_image.path == first and api.state.scene_request == opening)
    hover_at(60, 0)
    local middle = assert(api.state.scene_request)
    assert(middle.time == 60000 and not api.state.scene_image and api.scene.held.path == first)
    assert(commands[#commands][5] == first and api.overlay.data:find('Arrakeen', 1, true)
        and api.overlay.data:find('}1:00 / 2:00', 1, true) and api.overlay.data:find('pos(719.5,784.5)', 1, true),
        'first miss lost continuity, the marker, dock time or chapter')
    local left = reply(middle, 'left', 59, 60, true)
    assert(api.scene.held.path == first and not api.state.scene_image, 'exclusive limit accepted the preceding cue')
    local right = reply(middle, 'right', 60, 61)
    assert(api.state.scene_image.path == right)
    local writes = props[scene_property]
    for i = 1, 24 do
        local n = #commands
        local forward = i % 2 == 0
        hover_at(forward and 60 or 59.999, .001)
        assert(#commands == n + 1 and commands[n+1][1] == 'overlay-add'
            and commands[n+1][5] == (forward and right or left) and commands[n+1][6] == 0,
            'cached neighbour did not replace in one command')
        assert(props[scene_property] == writes and api.overlay.data:find(forward and 'Arrakeen' or 'Opening', 1, true))
    end
    hover_at(120)
    local last = assert(api.state.scene_request)
    assert(last.time == 119999 and api.scene.held.path == right and api.overlay.data:find('}2:00 / 2:00', 1, true))
    local ending = reply(last, 'last', 119, 120)
    hover_at(119.1)
    assert(api.state.scene_image.path == ending)
    hover_at(0)
    assert(api.state.scene_image.path == first, 'return to first second missed the cached cue')
    assert_quiet(start, party)
    print('PASS half-open chapter cut, single-command reversals, first and last second, no hover seek')
end

do
    timeline_fixture()
    local start, party = #commands, props['user-data/fastio-party-input']
    hover_at(60)
    local request = assert(api.state.scene_request)
    local left = reply(request, 'fraction-a', 60, 60.0004)
    hover_at(60.0005, 0)
    assert(api.scene.held.path == left and not api.state.scene_image and api.state.scene_request == request and not api.scene.timer,
        'fractional cut accepted a wrong image or requested the same millisecond again')
    local right = reply(request, 'fraction-b', 60.0004, 60.001, true)
    assert(api.state.scene_image.path == right, 'request rounding crossed a fractional cue cut')
    hover_at(60.0002, 0)
    assert(api.state.scene_image.path == left)
    hover_at(60.002, 0)
    assert(api.scene.held.path == left and not api.state.scene_image)
    assert_quiet(start, party)
    print('PASS cursor membership is independent of request millisecond rounding')
end

do
    timeline_fixture()
    local start, party = #commands, props['user-data/fastio-party-input']
    hover_at(18.25)
    local a = assert(api.state.scene_request)
    hover_at(19.25, .001)
    assert(api.state.scene_request == a and api.scene.timer, 'a cold burst churned requests')
    assert(math.abs(api.scene.timer.interval - .079) < .000001, 'cold coalescing deadline must be 80 ms')
    local old = reply(a, 'before-retarget', 18, 19)
    assert(not api.state.scene_overlay, 'old reply flashed before the next request went out')
    fire_once(api.scene.timer)
    local b = assert(api.state.scene_request)
    assert(b.id > a.id and b.time == 19250, 'last unsent destination was lost')
    hover_at(35.25, .081)
    local c = assert(api.state.scene_request)
    hover_at(77.25, .081)
    local d = assert(api.state.scene_request)
    local at35 = reply(d, 'stored-late', 35, 36, true, c)
    local at19 = reply(b, 'preview-late', 19, 20)
    reply(d, 'invalid-origin', 77, 78, true, {id = d.id + 1})
    reply(d, 'invalid-sampled-cue', 77, 78, true, a)
    reply(d, 'invalid-bounds', 0, 1)
    messages['fastio-scene-preview'](d.id .. '\n/unbounded.still.bgra')
    assert(not api.state.scene_image and not api.state.scene_overlay, 'an unrelated reply became visible')
    local at77 = reply(d, 'current', 77, 78)
    local n = #commands
    reply(d, 'before-retarget', 18, 19, true, a)
    assert(#commands == n and api.state.scene_image.path == at77, 'an older reply rolled back a resolved still')
    for _, step in ipairs({{35.75, at35}, {19.75, at19}, {77.5, at77}}) do
        hover_at(step[1], .001)
        assert(api.state.scene_image.path == step[2] and commands[#commands][5] == step[2],
            'late reply did not warm its exact interval')
    end
    hover_at(18.5)
    assert(api.state.scene_image.path == old)
    hover_at(40.25)
    local pending = api.state.scene_request
    hover_at(40.75, .001)
    local resolved = reply(pending, 'same-flight', 40, 41)
    assert(not api.scene.timer and api.state.scene_image.path == resolved and not api.timeline.timer,
        'a matching reply did not satisfy the latest pointer')
    local expected_x = math.floor(props['mouse-pos'].x - pending.w / 2 + .5)
    assert(commands[#commands][3] == expected_x, 'matching reply used the request origin instead of the cursor')
    hover_at(80)
    local ahead = api.state.scene_request
    -- The property can change before mpv invokes its observer.
    props['mouse-pos'] = {x = 720, y = 788}
    local before = #commands
    reply(ahead, 'interleaved', 79, 81)
    assert(not api.state.scene_image and api.scene.held.path == resolved, 'reply outran a queued pointer event')
    for i = before + 1, #commands do assert(commands[i][5] == resolved) end
    observers['mouse-pos']('', props['mouse-pos'])
    assert(api.state.scene_overlay and api.scene.held.path == resolved)
    assert_quiet(start, party)
    print('PASS coalesced cold loads, interleaved pointer, exact delayed and out-of-order replies')
end

do
    timeline_fixture()
    local start, party = #commands, props['user-data/fastio-party-input']
    hover_at(24.5)
    local request = api.state.scene_request
    reply(request, 'smooth', 24, 36)
    local rects, file_checks = api.state.rects, stats
    local update, get, set = api.overlay.update, mp.get_property_native, mp.set_property
    local draws, reads, requests = 0, 0, 0
    api.overlay.update = function() draws = draws + 1 end
    mp.get_property_native = function(name, ...)
        if name == 'chapter-list' or name == 'osd-dimensions' then reads = reads + 1 end
        return get(name, ...)
    end
    mp.set_property = function(name, value)
        if name == scene_property and value ~= '' then requests = requests + 1 end
        return set(name, value)
    end
    for i = 1, 100 do
        hover_at(24.5 + i * .1, .0001)
        messages['fastio-activity']()
    end
    fire_once(api.timeline.timer)
    assert(api.state.rects == rects and reads == 0, 'pointer movement rebuilt controls or recopied chapter data')
    assert(draws > 0 and draws <= 2 and requests == 0 and stats == file_checks, 'same-cue redraw, stat or request churn')
    assert(commands[#commands][3] == math.floor(props['mouse-pos'].x - request.w / 2 + .5))
    hover_at(55)
    local after_miss = #commands
    for i = 1, 120 do hover_at(55 + i * .4) end
    fire_once(api.scene.timer)
    assert(requests >= 12 and requests <= 14, 'cold sweep did not use an 80 ms cadence')
    for i = after_miss + 1, #commands do
        assert(commands[i][1] ~= 'overlay-remove' and commands[i][5] == '/smooth.still.bgra',
            'a cold sweep blanked or accepted an unrelated bitmap')
    end
    assert(math.abs(api.state.scene_request.time - 103000) <= 1, 'last cold position did not load')
    api.overlay.update, mp.get_property_native, mp.set_property = update, get, set
    assert_quiet(start, party)
    print('PASS 100-move burst reuses controls and chapters, one cue, no stats, bounded cold requests')
end

do
    timeline_fixture()
    local start, party = #commands, props['user-data/fastio-party-input']
    hover_at(60)
    local request = api.state.scene_request
    local ready = reply(request, 'ready', 60, 61)
    local gone = reply(request, 'gone', 59, 60, true)
    local command = mp.commandv
    mp.commandv = function(name, id, x, y, path, ...)
        if name == 'overlay-add' and path == gone then return nil, 'file disappeared' end
        return command(name, id, x, y, path, ...)
    end
    hover_at(59.5)
    mp.commandv = command
    assert(not api.state.scene_overlay and not api.state.scene_image and commands[#commands][1] == 'overlay-remove')
    assert(api.state.scene_request.id > request.id, 'failed bitmap replacement left a stale image or no load')
    hover_at(60.25)
    assert(api.state.scene_image.path == ready)
    hover_at(60.5, .001)
    local redraw = assert(api.timeline.timer)
    props['mouse-pos'] = {x = 1064, y = 788}
    fire_once(redraw)
    assert(api.scene.held.path == ready and not api.state.scene_image and api.state.scene_request.time == 90000,
        'deferred redraw accepted an image outside its cue')
    hover_at(89, .001)
    local load = assert(api.scene.timer)
    props['mouse-pos'] = {x = 376, y = 788}
    fire_once(load)
    assert(api.state.scene_request.time == 30000, 'deferred load requested a superseded position')
    local thirty = api.state.scene_request
    reply(thirty, 'thirty', 30, 31)
    keys.MBTN_LEFT({event = 'down'})
    props['mouse-pos'] = {x = 720, y = 788}
    api.render() -- A dock tick can also lead the drag observer.
    assert(api.state.seek_preview == 60 and api.state.scene_image.path == ready,
        'a dock tick pinned the drag to a previous cue')
    keys.MBTN_LEFT({event = 'up', canceled = true})
    assert_quiet(start, party)
    hover_at(75)
    local in_flight = assert(api.state.scene_request)
    props['osd-dimensions'] = {w = 1442, h = 900}
    reply(in_flight, 'resize-in-flight', 74, 76)
    assert(not api.state.scene_overlay and not api.state.scene_request,
        'a reply overtook the resize observer')
    assert_quiet(start, party)
    print('PASS eviction during replacement, interleaved resize and pointer changes at both deadlines')
end

do
    for _, event in ipairs({'rail-leave', 'window-leave', 'native-leave', 'resize', 'seeking', 'seek',
            'switching', 'start-file', 'file-loaded', 'end-file', 'reset'}) do
        timeline_fixture()
        local start, party = #commands, props['user-data/fastio-party-input']
        hover_at(60)
        local request = api.state.scene_request
        reply(request, 'invalidate', 60, 61)
        hover_at(60.5, .001)
        assert(api.state.scene_overlay and api.timeline.timer)
        if event == 'rail-leave' then point(720, 0, 200)
        elseif event == 'window-leave' then messages['fastio-pointer-left']()
        elseif event == 'native-leave' then observers['user-data/fastio-native-hover']('', 'outside')
        elseif event == 'switching' then messages['fastio-status']('switching')
        elseif event == 'resize' then
            -- Width changes even though the bitmap remains 288 by 162.
            props['osd-dimensions'] = {w = 1442, h = 900}
            observers['osd-dimensions']('', props['osd-dimensions'])
        elseif event == 'seeking' then observers.seeking('', true); observers.seeking('', false)
        elseif event == 'reset' then messages['fastio-reset']()
        else messages['event:' .. event]() end
        assert(not api.state.scene_overlay and not api.state.scene_image and not api.scene.held and not api.state.scene_request
            and not api.timeline.timer and not api.scene.timer and props[scene_property] == '', event .. ' left hover work alive')
        reply(request, 'retired', 60, 61)
        now = now + .4
        api.render()
        assert(not api.state.scene_overlay and not api.state.scene_request, event .. ' resurrected a parked hover')
        assert_quiet(start, party)
    end
    timeline_fixture()
    hover_at(20)
    hover_at(21, .001)
    local pending = assert(api.scene.timer)
    messages['fastio-pointer-left']()
    assert(not pending.enabled and not api.scene.timer and not api.timeline.timer)
    for _, event in ipairs({'leave', 'resize', 'seek', 'file-loaded'}) do
        timeline_fixture()
        local start, party = #commands, props['user-data/fastio-party-input']
        hover_at(60)
        keys.MBTN_LEFT({event = 'down'})
        hover_at(90, .001)
        if event == 'leave' then messages['fastio-pointer-left']()
        elseif event == 'resize' then
            props['osd-dimensions'] = {w = 1442, h = 900}
            observers['osd-dimensions']('', props['osd-dimensions'])
        else messages['event:' .. event]() end
        keys.MBTN_LEFT({event = 'up'})
        assert(not api.state.scene_request and not api.state.seek_preview, event .. ' left the scrub alive')
        assert_quiet(start, party)
    end
    print('PASS immediate rail/window leave, same-stride resize, seeks, replacement and cancellation')
end

do
    timeline_fixture()
    observers['user-data/fastio-desktop']('', '0.1|0.9|0.001|0|1')
    local rail = 'user-data/fastio-rail'
    local start, party = #commands, props['user-data/fastio-party-input']
    hover_at(60)
    assert(props[rail] == '10.000|120.000|1|0|0|0|0|0|60.000', 'desktop wire or preview time changed')
    hover_at(50, .001)
    assert(api.timeline.timer)
    props['mouse-pos'] = {x = 432, y = 810}
    keys.MBTN_LEFT({event = 'down'})
    assert(props[rail] == '30.000|120.000|1|1|0|0|0|0|30.000', 'button down used an old hover point')
    hover_at(70, .001)
    assert(api.timeline.timer and api.scene.timer)
    assert_quiet(start, party)
    props['mouse-pos'] = {x = 1008, y = 810}
    keys.MBTN_LEFT({event = 'up'})
    keys.MBTN_LEFT({event = 'up'})
    now = now + 1
    api.render()
    assert(#commands == start + 1 and table.concat(commands[#commands], ' ') == 'seek 90.000 absolute+exact',
        'release did not flush the final position exactly once')
    assert(not api.timeline.timer and not api.scene.timer and not api.state.scene_request)
    observers['mouse-pos']('', props['mouse-pos'])
    assert(not api.state.scene_request and props[rail] == '90.000|120.000|0|0|0|0|0|0|',
        'a delayed mouse observer restored the released hover')
    props['time-pos'], api.state.time_pos = 30, 30
    now = now + 1
    messages['fastio-desktop-action']('forward')
    assert(#commands == start + 2 and table.concat(commands[#commands], ' ') == 'seek 10.000 relative+exact')
    assert(api.state.seek_preview == 40, 'desktop lost the leading skip before time-pos')
    now = now + .02
    messages['fastio-desktop-action']('forward')
    assert(api.state.seek_preview == 50 and #commands == start + 2, 'repeat lost the leading skip')
    props['time-pos'] = 40
    observers['time-pos']('', 40)
    now = now + .136; api.flush_relative()
    assert(#commands == start + 3 and commands[#commands][2] == '10.000', 'leading skip was counted twice')
    props['time-pos'] = 50
    observers['time-pos']('', 50)
    now = now + 1
    messages['fastio-desktop-action']('backward')
    assert(#commands == start + 4 and table.concat(commands[#commands], ' ') == 'seek -10.000 relative+exact')
    observers['time-pos']('', 40)
    assert(not api.state.seek_preview, 'desktop did not return to the reported clock')
    api.state.desktop = nil
    print('PASS native nine-field rail, exact release and immediate desktop +/-10 with coalesced repeats')
end

-- Native placement travels with the exact pointer time. The standalone
-- bitmap path, including file checks, must be completely dormant.
do
    timeline_fixture()
    observers['user-data/fastio-native-preview']('', 1)
    local before, checks, party = #commands, stats, props['user-data/fastio-party-input']
    local writes, original_set = 0, mp.set_property
    mp.set_property = function(name, value)
        if name == scene_property and value ~= '' then writes = writes + 1 end
        return original_set(name, value)
    end
    hover_at(60)
    local first = assert(api.state.scene_request)
    assert(props[scene_property] == first.id .. '|60|288|162|576|608|1440|900',
        'native placement disagrees with the standalone OSC rectangle')
    assert(api.overlay.data:find('Arrakeen', 1, true) and api.overlay.data:find('}1:00 / 2:00', 1, true))
    reply(first, 'ignored-native', 60, 61)
    for i = 1, 100 do hover_at(60 + i * .000005, .00001) end
    fire_once(api.timeline.timer)
    assert(writes == 2 and math.abs(api.state.scene_request.at - 60.0005) < 1e-8,
        'native movement lost fractional cue precision or flooded the event queue')
    for i = 1, 120 do hover_at(60 + .25 * i, 1/120) end
    assert(writes >= 121 and writes <= 122 and not api.scene.timer, 'native tracking waited for a remote deadline')
    assert(api.state.scene_request.at == 90 and api.overlay.data:find('}1:30 / 2:00', 1, true))
    local stable = props[scene_property]
    api.render()
    assert(stable == props[scene_property], 'stationary repaint emitted a new destination')
    hover_at(120)
    assert(api.state.scene_request.at == 119.999, 'final pixel requested an unavailable endpoint')
    assert(stats == checks and #commands == before, 'native movement used a disk path or bitmap IPC')
    assert_quiet(before, party)
    keys.MBTN_LEFT({event = 'down'})
    hover_at(42, .001)
    props['mouse-pos'] = {x = 720, y = 788}
    keys.MBTN_LEFT({event = 'up'})
    keys.MBTN_LEFT({event = 'up'})
    assert(#commands == before + 1 and table.concat(commands[#commands], ' ') == 'seek 60.000 absolute+exact')
    assert(props[scene_property] == '' and not api.timeline.timer and not api.state.scene_request)
    hover_at(30)
    messages['fastio-pointer-left']()
    assert(props[scene_property] == '' and not api.scene.point and not api.scene.held)
    assert(stats == checks and #commands == before + 1, 'native teardown emitted a bitmap command')
    mp.set_property = original_set
    observers['user-data/fastio-native-preview']('', 0)
    print('PASS native 120 Hz geometry, no disk or overlay IPC, exact release and immediate leave')
end

local function hit_button(rect)
    props['mouse-pos'] = {x = rect.x + rect.w / 2, y = rect.y + rect.h / 2}
    keys.MBTN_LEFT({event = 'down'})
    keys.MBTN_LEFT({event = 'up'})
end

do
    player_fixture()
    local plain = api.overlay.data
    api.state.cache_snapshot = {ranges = {{0, 3000, "hot"}, {3110, 9000, "cold"}}}
    api.render()
    assert(api.overlay.data == plain, 'download ranges changed the plain timeline')
    assert(not plain:find('}Audio', 1, true), 'duplicate track trigger on the dock')
    local at = api.state.seek.x + api.state.seek.w * 0.58
    props['mouse-pos'] = {x = at, y = 788}
    observers['mouse-pos']('', props['mouse-pos'])
    local hover = api.overlay.data
    assert(hover:find('}1:36:52 / 2:47:00', 1, true) and hover:find('The Worm Ride', 1, true),
        'dock must show the hovered time and chapter, including before an image arrives')
    assert(not hover:find('The Spice Raids', 1, true), 'old chapter survived hover')
    local _, times = hover:gsub('1:36:52', '')
    assert(times == 1, 'the timestamp was repeated above the dock')
    local request = assert(api.state.scene_request)
    assert(request.w == 288 and request.h == 162, 'bare still size changed')
    messages['fastio-scene-preview'](request.id .. '\n/fixture.still.bgra\n5811\n5813')
    local cmd = commands[#commands]
    assert(cmd[1] == 'overlay-add' and cmd[2] == 8 and cmd[3] == 686 and cmd[4] == 608,
        'bare still lost pointer or rail alignment')
    assert(api.overlay.data == hover, 'bitmap arrival added a caption or a surrounding panel')
    capture_panel('bare-hover')
    messages['fastio-pointer-left']()
    assert(api.overlay.data:find('}1:08:12 / 2:47:00', 1, true) and api.overlay.data:find('The Spice Raids', 1, true),
        'real playback clock and chapter did not return')
    print('PASS plain rail, one dock readout, bare 288×162 image and chapter restoration')
end

do
    player_fixture()
    local function set_x(fraction)
        props['mouse-pos'] = {x = api.state.seek.x + api.state.seek.w * fraction, y = 788}
    end
    local function seeks_after(start)
        local result = {}
        for i = start + 1, #commands do
            if commands[i][1] == 'seek' then result[#result + 1] = commands[i] end
        end
        return result
    end
    local function flush()
        for _, t in ipairs(timers) do
            if t.enabled and t.interval == 0.05 then t.callback() end
        end
    end
    local start = #commands
    set_x(.3); keys.MBTN_LEFT({event = 'down'})
    set_x(.8); observers['mouse-pos']('', props['mouse-pos'])
    now = now + 4; flush(); api.tick()
    assert(#seeks_after(start) == 0, 'resting during a long drag fired a seek')
    set_x(.91) -- The up event can carry the final move.
    keys.MBTN_LEFT({event = 'up'})
    keys.MBTN_LEFT({event = 'up'})
    local seeks = seeks_after(start)
    assert(#seeks == 1 and seeks[1][2] == '9118.200' and seeks[1][3] == 'absolute+exact',
        'release must use the final pointer position with no minute rounding')
    assert(props['user-data/fastio-party-input']:find('|9118.200|', 1, true), 'party position differs from the seek')
    props['mouse-pos'] = nil
    observers['seeking']('', true)
    observers['time-pos']('', 9118.2) -- Provisional mpv report before the actual frame.
    observers['time-pos']('', 4092)
    now = now + 4; flush(); api.tick()
    assert(api.state.held_seek and api.overlay.data:find('}2:31:58 / 2:47:00', 1, true),
        'a delayed read returned the thumb to the old position')
    assert(api.overlay.data:find('pos(1282.16,780)', 1, true), 'released thumb no longer at the destination')
    capture_panel('seek-held')
    props['time-pos'] = 9118.21
    observers['seeking']('', false)
    messages['event:playback-restart']()
    assert(not api.state.held_seek, 'clock did not regain the thumb after the landing')
    assert(api.overlay.data:find('}2:31:58 / 2:47:00', 1, true), 'handing back to the clock jumped backwards')
    capture_panel('seek-landed')
    set_x(.21); keys.MBTN_LEFT({event = 'down'}); keys.MBTN_LEFT({event = 'up', canceled = true})
    assert(not api.state.held_seek and #seeks_after(start) == 1, 'cancelled drag fired')
    set_x(.24); keys.MBTN_LEFT({event = 'press'})
    assert(#seeks_after(start) == 2, 'synthetic click must also seek only once')
    props['time-pos'] = 9118.25
    messages['event:playback-restart']()
    assert(api.state.held_seek, 'stale forward restart stole a backward seek')
    props['time-pos'] = 2404.77
    messages['event:playback-restart']()
    assert(api.state.held_seek, 'clock reclaimed the thumb before reaching the target')
    observers['time-pos']('', 2404.81)
    assert(not api.state.held_seek, 'clock did not catch a backward release')
    set_x(.4); keys.MBTN_LEFT({event = 'press'})
    messages['fastio-reset']()
    assert(not api.state.held_seek, 'old media retained the thumb')
    print('PASS one exact seek on release, long hold, delayed landing, reverse seek, cancellation and reset')
end

do
    player_fixture()
    props['track-list'] = {
        {type = 'sub', id = 1, lang = 'en', title = 'SDH'}, {type = 'sub', id = 2, lang = 'te'},
        {type = 'sub', id = 3, lang = 'hi'}, {type = 'sub', id = 4, lang = 'de'},
        {type = 'audio', id = 5, lang = 'en', ['demux-channel-count'] = 8},
        {type = 'audio', id = 6, lang = 'te', ['demux-channel-count'] = 6},
        {type = 'audio', id = 7, lang = 'hi', ['demux-channel-count'] = 2},
        {type = 'audio', id = 8, lang = 'fr', ['demux-channel-count'] = 2},
    }
    props['user-data/fastio-subs-only'] = "0"
    props.sid, props.aid, props['audio-delay'], props['audio-channels'] = 1, 6, 0, '5.1,stereo,mono'
    hit_button(api.state.rects.sub)
    assert(api.state.menu == 'sub' and api.overlay.data:find('More tracks', 1, true))
    capture_panel('tracks-sub')
    hit_button(api.state.menu_rects[7])
    assert(api.state.track_page == 1 and api.overlay.data:find('German', 1, true))
    hit_button(api.state.menu_rects[2])
    assert(api.state.menu == 'audio' and api.overlay.data:find('Audio sync', 1, true))
    capture_panel('tracks-audio')
    local buttons = api.state.menu_rects
    local one, two = buttons[#buttons - 1], buttons[#buttons - 2]
    hit_button(one.x > two.x and one or two)
    assert(props['audio-delay'] == .05 and props.sid == 1 and props.aid == 6)
    hit_button(api.state.menu_rects[#api.state.menu_rects])
    assert(props['audio-channels'] == 'stereo,mono')
    hit_button(api.state.menu_rects[#api.state.menu_rects])
    assert(props['audio-channels'] == '5.1,stereo,mono')
    keys.ESC(); hit_button(api.state.rects.speed); keys.ESC(); hit_button(api.state.rects.sub)
    assert(api.state.menu == 'audio', 'opened the wrong tab after closing the speed menu')
    keys.ESC()
    print('PASS one track button, paged subtitles, audio sync, reversible downmix and remembered tab')
end

do
    player_fixture()
    props['user-data/fastio-next'] = nil
    api.state.duration, api.state.time_pos = 2940, 2915
    props['chapter-list'] = {{time = 2910, title = 'Credits'}}
    messages['fastio-meta']('Severance\nSeason 2 · Episode 2')
    messages['fastio-options']('1|1|1|1|1|0')
    messages['fastio-skip']('2910|2940|Outro')
    local token = 'fixture-card'
    local common = '0.99\nS2E3\nWho Is Alive?\n' .. token
    local art = '\n/fixture-up-next.bgra\n160\n90'
    messages['fastio-next'](common)
    assert(props['user-data/fastio-next-still'] == '160x90|' .. token)
    assert(not api.state.rects.nextStill and api.state.rects.next_card.w == 210)
    messages['fastio-next'](common .. art)
    local card = api.state.rects.next_card
    assert(card.x + card.w == 1408 and card.y + card.h < api.state.rects.seek.y)
    assert(api.state.rects.nextStill and commands[#commands][1] == 'overlay-add' and commands[#commands][2] == 7)
    assert(api.overlay.data:find('}Up next · S2 E3\n', 1, true) and api.overlay.data:find('Play now  5', 1, true),
        'card needs only the episode code, title and compact countdown')
    capture_panel('up-next')
    local function tick(dt)
        api.state.time_pos = api.state.time_pos + dt
        now = now + dt
        api.tick()
    end
    for _ = 1, 2 do tick(1) end
    assert(api.state.next_waited == 2 and not api.state.rects.skip, 'credits skipped past the card')
    messages['fastio-next'](common:gsub('Who Is Alive%?', 'The Grim Barbarity of Optics and Design, or What the Severed Floor Was Told About the Retreat') .. art)
    assert(api.state.next_waited == 2 and api.overlay.data:find('…', 1, true))
    capture_panel('up-next-long')
    api.state.pause = true; tick(1); api.state.pause = false
    api.state.buffering_since = now; tick(1); api.state.buffering_since = nil
    api.state.menu = 'audio'; tick(1); api.state.menu = nil
    assert(not api.state.next_still_key, 'bitmap stayed above a menu')
    observers['user-data/fastio-pip']('', '1')
    tick(1)
    assert(not api.state.next_still_key)
    observers['user-data/fastio-pip']('', '0')
    api.tick()
    assert(api.state.next_waited == 2 and not props['user-data/fastio-next'])
    tick(1); tick(1); tick(0.9)
    assert(not props['user-data/fastio-next'], 'auto-advance before five seconds')
    tick(0.11)
    -- The card's own countdown is an automatic advance (counted for "Are you still watching?").
    assert(props['user-data/fastio-next'] == 'auto|' .. token, 'autoplay countdown did not fire')
    assert(not api.state.next_still_key)
    props['user-data/fastio-next'] = nil
    messages['fastio-next'](common .. art)
    tick(1)
    assert(not props['user-data/fastio-next'] and not api.state.rects.nextPlay, 'duplicate advance')
    messages['fastio-options']('0|0|0|0|0|0')
    messages['fastio-next']('0.99\nS2E4\nWoe’s Hollow\nmanual' .. art)
    for _ = 1, 6 do tick(1) end
    assert(not props['user-data/fastio-next'] and api.overlay.data:match('}Play now$'))
    hit_button(api.state.rects.nextStill)
    assert(props['user-data/fastio-next'] == 'play|manual')
    messages['fastio-reset']()
    assert(not api.state.next_still_key and not api.state.rects.nextPlay)
    print('PASS cached Up next bitmap, metadata, two-line title, five playback seconds, pause, menus, PiP, manual and reset')
end

do
    for _, size in ipairs({{390,844}, {640,360}, {800,450}, {1024,576}, {1440,900}, {2880,1800}, {3440,1440}}) do
        player_fixture()
        props['osd-dimensions'] = {w = size[1], h = size[2]}
        api.render()
        local state, rects = api.state, api.state.rects
        props['mouse-pos'] = {x = state.seek.x + state.seek.w * 0.58, y = rects.seek.y + rects.seek.h / 2}
        api.render()
        local request = assert(state.scene_request, 'lost preview after rounding at ' .. size[1] .. 'px')
        assert(request.w <= 320 and request.h <= 180 and api.overlay.data:find('The Worm Ride', 1, true))
        assert(disjoint(rects.fwd10, rects.vol) and disjoint(rects.vol, rects.sub))
        props['mouse-pos'] = nil
        state.menu = "sub"
        api.render()
        assert(state.menu_panel.y + state.menu_panel.h < rects.seek.y, 'track panel overlaps the rail')
    end
    print('PASS compact, wide and Retina preview geometry')
end

do
    local area, enabled, edits = nil, false, 0
    mp.set_mouse_area = function(x, y, right, bottom, name)
        assert(name == "fastio-scrub-area")
        area, edits = {x = x, y = y, right = right, bottom = bottom}, edits + 1
    end
    mp.enable_key_bindings = function(name, flags)
        assert(name == "fastio-scrub-area" and flags == "allow-hide-cursor")
        enabled = true
    end
    mp.disable_key_bindings = function(name)
        assert(name == "fastio-scrub-area")
        enabled = false
    end
    player_fixture()
    local rail = api.state.rects.seek
    assert(enabled and area.x == rail.x and area.y == rail.y and area.right == rail.x + rail.w
        and area.bottom == rail.y + rail.h, 'mpv window dragging can cancel a scrub')
    api.render()
    assert(edits == 1, 'unchanged mouse area republished')
    observers['user-data/fastio-pip']('', '1')
    assert(not enabled, 'PiP retained the seek mouse area')
    observers['user-data/fastio-pip']('', '0')
    assert(enabled and edits == 2)
    now = now + 5; api.tick()
    assert(not enabled, 'hidden controls still consumed window drags')
    messages['fastio-reset']()
    assert(not enabled, 'source replacement retained the old rail')
    print('PASS mouse input reserved only on the visible rail')
end

-- The idle controls should neither poll for input nor trigger the same
-- video composition over and over. Fire genuine deadlines explicitly.
do
    player_fixture()
    local function active(interval)
        local found = nil
        for _, t in ipairs(timers) do
            if t.enabled and math.abs(t.interval - interval) < 0.00001 then
                assert(not found, 'multiple deadlines for one seek')
                found = t
            end
        end
        return found
    end
    local function fire(t)
        assert(t and t.enabled, 'no pending deadline')
        t:kill()
        now = now + t.interval
        t.callback()
    end
    assert(not active(.05) and not active(.135) and not active(3), 'idle input left a timer active')
    local before = #commands
    api.queue_relative(5)
    assert(#commands == before + 1 and not active(.135), 'isolated seek armed a deadline')
    now = now + .1
    api.queue_relative(5)
    local original = assert(active(.135))
    now = now + .01
    api.queue_relative(5)
    assert(not original.enabled and #commands == before + 1, 'repeat left its original timer running')
    fire(active(.135))
    assert(#commands == before + 2 and commands[#commands][1] == 'seek' and commands[#commands][2] == '10.000')
    assert(not active(.135))
    now = now + 1
    api.queue_relative(5)
    api.queue_relative(5)
    api.queue_relative(-5)
    assert(not active(.135), 'opposite repeats must not arm a zero seek')
    api.queue_relative(5)
    messages['fastio-reset']()
    assert(not active(.135), 'replacement inherited a deadline')

    player_fixture()
    api.state.pause = true
    api.queue_drag(api.state.seek.x + api.state.seek.w / 2)
    api.commit_drag(false)
    local grace = assert(active(3))
    observers['paused-for-cache']('', true)
    observers['time-pos']('', 5010)
    fire(grace)
    assert(api.state.held_seek, 'buffering released the thumb')
    observers['paused-for-cache']('', false)
    assert(not api.state.held_seek, 'buffer recovery did not release a completed seek')
    api.queue_drag(api.state.seek.x + api.state.seek.w / 2)
    api.commit_drag(false)
    messages['event:end-file']()
    assert(not active(3), 'file end left a held seek running')
    print('PASS no idle seek timer, single deadline for repeated skips, grace, recovery, replacement and EOF')
end

do
    player_fixture()
    api.state.pause = true
    local submitted, writes = 0, 0
    local update, set = api.overlay.update, mp.set_property_number
    api.overlay.update = function() submitted = submitted + 1 end
    mp.set_property_number = function(name, value)
        if name == 'user-data/fastio-osc-opacity' then writes = writes + 1 end
        return set(name, value)
    end
    now = now + 3
    api.render()
    submitted, writes = 0, 0
    for _ = 1, 60 do now = now + 0.2; api.tick() end
    assert(submitted == 0 and writes == 0, 'static pause republished the dock or its opacity')
    api.state.time_pos = api.state.time_pos + 10
    api.render()
    assert(submitted == 1, 'a new time did not redraw the controls')
    observers['user-data/fastio-pip']('', '1')
    observers['user-data/fastio-pip']('', '0')
    assert(submitted >= 2, 'an identical dock did not return after PiP')
    api.overlay.update, mp.set_property_number = update, set
    print('PASS idle pause avoids redundant submissions and still redraws on seek or return')
end

do
    player_fixture()
    local function ticking()
        for _, t in ipairs(timers) do
            if t.enabled and t.interval == .2 then return true end
        end
        return false
    end
    assert(ticking(), 'visible controls lost their clock')
    now = now + 5
    api.tick()
    assert(not api.state.visible and not ticking(), 'film with no timed work kept waking the controls')
    messages['fastio-next']('0.9\nS01E02\nSecond\ndeadline-test')
    assert(ticking(), 'late Up next did not resume the countdown clock')
    messages['fastio-next']('')
    assert(not ticking(), 'withdrawn Up next left the timer active')
    messages['fastio-skip']('4110|4120|Intro')
    assert(not ticking(), 'disabled segments should not need a timer')
    messages['fastio-options']('1|1|0|0|1|0')
    assert(ticking(), 'enabling timed skipping did not restart the clock')
    local before = #commands
    api.state.time_pos = 4111
    api.tick()
    assert(#commands == before + 1 and commands[#commands][2] == '4120.000', 'auto skip lost while hidden')
    messages['fastio-skip']('')
    now = now + 5
    api.tick()
    assert(not ticking(), 'expired toast left the timer active')
    messages['fastio-activity']()
    assert(ticking(), 'pointer activity did not wake hidden controls')
    observers['user-data/fastio-pip']('', '1')
    assert(not ticking(), 'idle picture in picture left the timer active')
    observers['user-data/fastio-pip']('', '0')
    assert(ticking(), 'returning from PiP did not wake the controls')
    print('PASS no idle poll while hidden, late countdown, segment timing and return from PiP')
end
do
    -- A slow resume: mpv shows the picture while it still fills the reserve.
    props['paused-for-cache'] = true
    api.state.buffering_since = now - 1
    messages['event:playback-restart']()
    messages['fastio-first-frame']('')
    assert(api.state.buffering_since == now - 1, 'the first picture hid the waiting ring')
    props['paused-for-cache'] = false
    messages['fastio-first-frame']('')
    assert(api.state.buffering_since == nil, 'an ordinary start must not show the ring')
    print('PASS waiting ring during a slow resume')
end
