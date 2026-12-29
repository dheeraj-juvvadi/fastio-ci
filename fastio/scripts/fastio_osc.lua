local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

-- App theme, as ASS BGR: lamp #F04A2F, ink #F1ECE4, ink2 #ABA59B, canvas #0C0B0A.
local ACCENT = "2F4AF0"
local WHITE = "FFFFFF"
local TEXT_DIM = "C8C8C8"
local INK = "E4ECF1"
local INK2 = "9BA5AB"
local CANVAS = "0A0B0C"
-- One tint for every group in the dock: dark enough that its labels hold 4.5:1
-- over a white frame.
local TINT = "40"
local LABEL = "D6DBDE"
local FONT = "JetBrains Sans"
local HIDE_DELAY = 2.5
local SCENE_ID = 8
local NEXT_STILL_ID = 7
local NEXT_COUNTDOWN_S = 5
local SCENE_FADE_S = 0.040
local SCENE_CACHE_LIMIT = 256
local SCENE_REQUEST_S, HOVER_FRAME_S = 0.080, 1 / 120
local CHROME_FADE_S = 0.20
local SEEK_FEEDBACK_S = 0.65
local SEEK_TURN_S = 0.34
local SEEK_STEP = 5
local SPEEDS = { 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0 }

local function env_flag(name)
    local value = os.getenv(name)
    return value == nil or value == "1"
end

local CONFIG = {
    loading = env_flag("FASTIO_SHOW_LOADING"),
    skip_enabled = env_flag("FASTIO_SKIP_ENABLED"),
    skip_intro = env_flag("FASTIO_SKIP_INTRO"),
    skip_recap = env_flag("FASTIO_SKIP_RECAP"),
    skip_outro = env_flag("FASTIO_SKIP_OUTRO"),
    autoplay_next = env_flag("FASTIO_AUTOPLAY_NEXT"),
    subs_only = env_flag("FASTIO_PREFERRED_SUBS_ONLY"),
    preferred_subs = {},
}
for code in string.gmatch(os.getenv("FASTIO_PREFERRED_SUBS") or "", "([^,]+)") do
    CONFIG.preferred_subs[#CONFIG.preferred_subs + 1] = string.lower(code)
end

local state = {
    visible = false,
    last_activity = 0,
    duration = nil,
    time_pos = nil,
    cache_time = nil,
    cache_snapshot = nil,
    demuxer_ranges = {},
    cache_open = false,
    published_visible = false,
    pause = true,
    volume = 100,
    volume_motion = { from = 0, target = 0, t0 = 0 },
    volume_until = 0,
    glides = {},
    glide_until = 0,
    seek_amount = {},
    muted = false,
    speed = 1.0,
    title = "",
    -- Set by the embedded app: back button's right edge and centre as
    -- fractions of the view, so the title sits beside the button.
    header_inset = nil,
    dims = { w = 0, h = 0 },
    rects = nil,
    seek = { x = 0, w = 1 },
    seek_preview = nil,
    menu = nil,
    menu_rects = {},
    meta = { title = "", subline = "", provider = "" },
    skip_segments = {},
    skip_extra = {},
    auto_done = {},
    toast = nil,
    loading = true,
    first_frame = false,
    buffering_since = nil,
    server_status = nil,
    recovery_kind = nil,
    retry_number = 0,
    next_shown = nil,
    next_waited = 0,
    track_tab = "sub",
    next = nil,
    next_dismissed = false,
    info_open = false,
}

local overlay = nil
local drag_active = false
local timeline = {}
local scene = { sequence = 0, requests = {}, recent = {} }
local chrome_motion = { from = 0, target = 0, t0 = 0, timer = nil }
local dock_timer

-- An ordinary movie with the controls dismissed has nothing to poll.
-- Timed skips and episode countdowns still need a clock while hidden.
function chrome_motion.refresh_dock_timer()
    if not dock_timer then return end
    local needed = (state.visible and not state.pip) or state.toast or (state.next and not state.next_dismissed)
        or (CONFIG.skip_enabled and state.skip_segments and #state.skip_segments > 0)
    if needed then
        if not dock_timer:is_enabled() then dock_timer:resume() end
    elseif dock_timer:is_enabled() then
        dock_timer:kill()
    end
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function fmt_time(seconds)
    if not seconds or seconds ~= seconds or seconds < 0 then return "0:00" end
    local total = math.floor(seconds + 0.5)
    local h = math.floor(total / 3600)
    local m = math.floor((total % 3600) / 60)
    local s = total % 60
    if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
    return string.format("%d:%02d", m, s)
end

-- The container supplies chapter names. Translate only a complete generic label.
local function display_chapter(title)
    local label = title:gsub(" ", " ")
    for _, prefix in ipairs({ "Глава", "глава", "ГЛАВА" }) do
        local number = label:match("^%s*" .. prefix .. "%s*(%d+)%s*$")
            or label:match("^%s*" .. prefix .. "%s*№%s*(%d+)%s*$")
        if number then return "Chapter " .. number end
    end
    return title
end

local function fmt_bytes(bytes)
    bytes = math.max(tonumber(bytes) or 0, 0)
    if bytes >= 1000000000 then return string.format("%.1f GB", bytes / 1000000000) end
    return string.format("%.0f MB", bytes / 1000000)
end

local function cache_ranges()
    if state.cache_snapshot then return state.cache_snapshot.ranges or {} end
    local ranges = {}
    for _, range in ipairs(state.demuxer_ranges) do
        if tonumber(range.start) and tonumber(range["end"]) then
            ranges[#ranges + 1] = { range.start, range["end"], "demuxer" }
        end
    end
    return ranges
end

-- What is ready to play, from real readings only. Anything unknown stays nil.
local function buffer_reading()
    local snapshot, position = state.cache_snapshot, state.time_pos or 0
    local out = { rows = {} }
    if snapshot then
        out.ahead = snapshot.ahead_s
    elseif #state.demuxer_ranges > 0 then
        out.ahead = 0
        for _, range in ipairs(cache_ranges()) do
            if position >= range[1] and position <= range[2] then
                out.ahead = math.max(out.ahead, range[2] - position)
            end
        end
    end
    local left = state.duration and math.max(state.duration - position, 0)
    if out.ahead and left then out.ahead = math.min(out.ahead, left) end
    out.complete = out.ahead ~= nil and left ~= nil and left > 0 and out.ahead >= left - 1
    out.rate = snapshot and (snapshot.fill_rate_Bps or state.fetch_rate) or nil
    out.waiting = state.buffering_since ~= nil
    local target = snapshot and snapshot.target_ahead_s or 0
    out.full = out.ahead ~= nil and target > 0 and out.ahead >= target * 0.97
    out.span = 60
    for _, step in ipairs({ 60, 120, 300, 600, 1800, 3600, 7200, 14400 }) do
        out.span = step
        if step >= math.max(out.ahead or 0, target) then break end
    end
    if snapshot and snapshot.hot_bytes then
        out.rows[#out.rows + 1] = { "Memory", fmt_bytes(snapshot.hot_bytes)
            .. (snapshot.hot_cap and (" of " .. fmt_bytes(snapshot.hot_cap)) or "") }
    elseif state.demuxer_bytes then
        out.rows[#out.rows + 1] = { "Memory", fmt_bytes(state.demuxer_bytes) }
    end
    if snapshot and snapshot.cold_bytes then
        out.rows[#out.rows + 1] = { "Disk", fmt_bytes(snapshot.cold_bytes)
            .. (snapshot.cold_cap and (" of " .. fmt_bytes(snapshot.cold_cap)) or "") }
    end
    if out.rate then
        out.rows[#out.rows + 1] = { "Download", out.rate >= 12500
            and string.format("%.1f Mb/s", out.rate * 8 / 1000000) or "Idle" }
    end
    return out
end

local function ass_escape(text)
    text = tostring(text or "")
    text = text:gsub("\\", "\\\\")
    text = text:gsub("{", "\\{")
    text = text:gsub("}", "\\}")
    text = text:gsub("[\r\n]+", " ")
    text = text:gsub("\194\160", " ")
    return text
end

local K = 0.5523

local function rounded_rect(w, h, r)
    r = math.max(0, math.min(r, w / 2, h / 2))
    local k = K * r
    return string.format(
        "m %g 0 l %g 0 b %g %g %g %g %g %g l %g %g b %g %g %g %g %g %g l %g %g b %g %g %g %g %g %g l %g %g b %g %g %g %g %g %g",
        r, w - r,
        w - r + k, 0, w, r - k, w, r,
        w, h - r,
        w, h - r + k, w - r + k, h, w - r, h,
        r, h,
        r - k, h, 0, h - r + k, 0, h - r,
        0, r,
        0, r - k, r - k, 0, r, 0
    )
end

local function circle(r)
    local k = K * r
    return string.format(
        "m %g 0 b %g %g %g %g %g %g b %g %g %g %g %g %g b %g %g %g %g %g %g b %g %g %g %g %g %g",
        r,
        r + k, 0, 2 * r, r - k, 2 * r, r,
        2 * r, r + k, r + k, 2 * r, r, 2 * r,
        r - k, 2 * r, 0, r + k, 0, r,
        0, r - k, r - k, 0, r, 0
    )
end

local function draw_shape(x, y, w, h, r, color, alpha)
    if w <= 0 or h <= 0 then return "" end
    return string.format(
        "{\\an7\\pos(%g,%g)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
        x, y, color, alpha, rounded_rect(w, h, r)
    )
end

local function chip_label(x, y, w, h, text, color, alpha)
    return string.format(
        "{\\an5\\pos(%g,%g)\\bord2\\shad0\\1c&H%s&\\1a&H%s&\\3c&H000000&\\3a&H50&\\fs%g\\b1}%s",
        x + w / 2, y + h / 2, color, alpha, h * 0.46, text
    )
end

local function layout(w, h)
    local s = math.min(clamp(h / 900, 0.75, 4), w / 1280)
    -- AppKit sends the exact point layout normalized to the video view.
    -- mpv receives backing pixels, including on multi-display moves.
    if state.desktop then
        local d = state.desktop
        local inset, line = d.inset * w, d.line * h
        s = d.scale * h
        return {
            s = s, w = w, h = h, margin = inset,
            dock_x = inset, dock_w = w - 2 * inset, dock_y = line - 12 * s,
            dock_h = h - line + 12 * s, pad = 0, seek_x = inset,
            seek_w = w - 2 * inset, seek_cy = line, seek_y = line - 3 * s,
            seek_th = 10 * s, row_y = line - 12 * s, btn_y = line + 13 * s,
            row_h = 48 * s, fs_time = 14 * s, fs_btn = 14 * s, fs_title = 24 * s,
            title_y = 38 * s
        }
    end
    -- Borderless timeline with separate, quiet control groups below it.
    local dock_x, dock_h = 32 * s, 100 * s
    local dock_y = h - 24 * s - dock_h
    local dock_w = w - 2 * dock_x
    local pad = 0
    return {
        s = s, w = w, h = h,
        margin = 40 * s,
        dock_x = dock_x, dock_y = dock_y, dock_w = dock_w, dock_h = dock_h,
        pad = pad,
        seek_x = dock_x,
        seek_w = dock_w,
        seek_cy = dock_y + 12 * s,
        seek_y = dock_y + 9.5 * s,
        seek_th = 3 * s,
        -- Panels, cards and pills sit above the dock's top edge.
        row_y = dock_y,
        btn_y = dock_y + 30 * s,
        row_h = 52 * s,
        fs_time = math.max(12, 14 * s),
        fs_btn = math.max(12, 14 * s),
        fs_title = math.max(18, 18 * s),
        title_y = 38 * s,
    }
end

local function refresh_dims()
    local dims = mp.get_property_native("osd-dimensions")
    if dims and dims.w and dims.h and dims.w > 0 and dims.h > 0 then
        state.dims.w, state.dims.h = dims.w, dims.h
        return
    end
    local w = mp.get_property_number("display-width")
    local h = mp.get_property_number("display-height")
    if w and h and w > 0 and h > 0 then
        state.dims.w, state.dims.h = w, h
    end
    if state.dims.w <= 0 or state.dims.h <= 0 then
        state.dims.w, state.dims.h = 1920, 1080
    end
end

-- In libmpv the host owns window entry and exit. A standalone mpv window
-- can instead report a leave as mouse-pos with the last coordinates intact.
local function has_pointer(pos)
    return pos and pos.x and pos.y and (pos.hover ~= false or state.desktop or state.pointer_left == false)
end

local function pointer()
    if state.pointer_left then return nil, nil end
    local pos = mp.get_property_native("mouse-pos")
    if has_pointer(pos) then return pos.x, pos.y end
    return nil, nil
end

local function inside(x, y, rect)
    return rect and x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h
end

local function skip_kind(title)
    local t = string.lower(title or "")
    if t:find("recap", 1, true) then return "Recap" end
    if t:find("intro", 1, true) or t:find("opening", 1, true)
        or t:find("mixed op", 1, true) or t:find("^op$") then
        return "Intro"
    end
    if t:find("outro", 1, true) or t:find("ending", 1, true)
        or t:find("credits", 1, true) or t:find("mixed ed", 1, true) then
        return "Outro"
    end
    return nil
end

-- Segments come from chapter names and from the app's fastio-skip message.
-- The list merges both sources and is replaced whenever chapters reload.
local function rebuild_skip_segments()
    local out = {}
    local chapters = mp.get_property_native("chapter-list") or {}
    state.chapters = chapters
    for index, c in ipairs(chapters) do
        local kind = skip_kind(c.title)
        local start_t = tonumber(c.time)
        local next_time = chapters[index + 1] and tonumber(chapters[index + 1].time) or state.duration
        local length = tonumber(c.duration) or (start_t and next_time and next_time - start_t) or 0
        if kind and start_t and length > 0 then
            out[#out + 1] = { start_t = start_t, end_t = start_t + length, label = kind }
        end
    end
    for _, seg in ipairs(state.skip_extra or {}) do
        out[#out + 1] = seg
    end
    table.sort(out, function(a, b) return a.start_t < b.start_t end)
    state.skip_segments = out
    chrome_motion.refresh_dock_timer()
    if state.desktop then chrome_motion.send_skip() end
end

local function active_skip()
    if not CONFIG.skip_enabled then return nil end
    local pos = state.time_pos or 0
    for _, seg in ipairs(state.skip_segments or {}) do
        if pos >= seg.start_t and pos < seg.end_t then return seg end
    end
    return nil
end

function chrome_motion.send_skip()
    if not state.desktop then return end
    local available = CONFIG.skip_enabled and #(state.skip_segments or {}) > 0 and "1" or "0"
    if available ~= state.skip_available then
        state.skip_available = available
        mp.set_property("user-data/fastio-skip-available", available)
    end
    local seg = state.first_frame and not state.desktop_locked and not state.seeking and not state.held_seek and not drag_active
        and not state.still and not (state.next_shown and not state.next_dismissed) and active_skip() or nil
    local notice = seg and string.format("%.3f|%.3f|%s", seg.start_t, seg.end_t, seg.label) or ""
    if notice ~= state.skip_notice then
        state.skip_notice = notice
        mp.set_property("user-data/fastio-skip-prompt", notice)
    end
end

function chrome_motion.send_chapters()
    if not state.desktop then return end
    local chapters = {}
    for _, source in ipairs(state.chapters or mp.get_property_native("chapter-list") or {}) do
        local at = tonumber(source.time)
        if at and at >= 0 and at < math.huge and #chapters < 4096 then
            chapters[#chapters + 1] = { time = at, title = source.title or "" }
        end
    end
    mp.set_property("user-data/fastio-chapters", utils.format_json(chapters) or "[]")
end

local function seek_absolute(target)
    timeline.suspend()
    return mp.commandv("seek", string.format("%.3f", target), "absolute+exact")
end

local function maybe_auto_skip()
    if not CONFIG.skip_enabled or drag_active or state.held_seek or state.seeking then return end
    local seg = active_skip()
    if not seg then return end
    local key = string.format("%.2f", seg.start_t)
    if state.auto_done[key] then return end
    local allowed = (seg.label == "Intro" and CONFIG.skip_intro)
        or (seg.label == "Recap" and CONFIG.skip_recap)
        or (seg.label == "Outro" and CONFIG.skip_outro)
    -- Closing credits belong to the viewer's Up next choice. Seeking to
    -- EOF here would bypass the countdown and undo a deliberate dismissal.
    if seg.label == "Outro" then
        local dur = state.duration or 0
        if not state.next or (seg.start_t >= dur * 0.5 and seg.end_t >= dur - 30) then allowed = false end
    end
    if not allowed then return end
    state.auto_done[key] = true
    seek_absolute(seg.end_t)
    state.toast = { label = seg.label, start_t = seg.start_t, expires = mp.get_time() + 4 }
end

-- Up next is due at the preference threshold, or earlier at the start of the
-- closing credits when an Outro segment (detected or online) is known. Only an
-- Outro in the second half that runs to within 30 s of the end counts, so an
-- outro chapter in the middle of a file can never cut an episode short.
local function next_due(dur)
    local due = state.next.at * dur
    for _, seg in ipairs(state.skip_segments or {}) do
        if seg.label == "Outro" and seg.start_t >= dur * 0.5 and seg.end_t >= dur - 30
            and seg.start_t < due then
            due = seg.start_t
        end
    end
    return due
end

local function drop_next_still()
    if state.next_still_key then
        mp.commandv("overlay-remove", NEXT_STILL_ID)
        state.next_still_key = nil
    end
end

local function reset_countdown()
    state.next_shown, state.next_waited, state.next_tick_at, state.next_last_pos = nil, 0, nil, nil
    state.next_running = false
end

local function card_visible()
    return state.next and state.next_shown and not state.next_dismissed and state.first_frame
        and not (state.buffering_since or state.menu or state.info_open or state.cache_open
            or state.server_status or state.pip or state.seeking or drag_active or state.held_seek)
end

-- "Are you still watching?" keeps its card while paused, before the Up next
-- threshold after a seek back, and while buffering. Only overlays and PiP hide it.
-- On the existing helper table: render() is at Lua's 60-upvalue limit.
function chrome_motion.still_visible()
    return state.still and state.next and not state.next_dismissed and state.first_frame
        and not (state.menu or state.info_open or state.cache_open or state.server_status or state.pip)
end

local function next_counting()
    return card_visible() and CONFIG.autoplay_next and not state.pause
        and not state.next.ask and not state.still
end

local function show_up_next()
    if not state.next or state.next_dismissed or not state.first_frame then return end
    local dur, pos = state.duration or 0, state.time_pos or 0
    if dur <= 0 or pos < next_due(dur) then reset_countdown(); return end
    local now = mp.get_time()
    if not state.next_shown then
        if state.pause or state.buffering_since or state.pip or state.seeking or drag_active or state.held_seek then return end
        state.next_shown, state.next_waited = now, 0
        state.visible, state.last_activity = true, now
    end
    -- The app flagged this card to ask first; it answers with fastio-still.
    if state.next.ask and not state.next_asked and CONFIG.autoplay_next then
        state.next_asked = true
        mp.set_property("user-data/fastio-next", "ask|" .. state.next.session)
    end
    if not next_counting() then
        state.next_tick_at, state.next_last_pos, state.next_running = nil, nil, false
        return
    end
    -- A stalled clock, suspended computer or a jump into the credits cannot
    -- consume the viewer's five seconds. Only count uninterrupted playback.
    state.next_running = false
    if state.next_tick_at then
        local elapsed = now - state.next_tick_at
        local advanced = pos - state.next_last_pos
        if elapsed > 0 and elapsed <= 1.5 and advanced > 0 and advanced <= elapsed * state.speed + 0.5 then
            state.next_waited = state.next_waited + elapsed
            state.next_running = true
            if chrome_motion.timer and not state.reduce_motion and not chrome_motion.timer:is_enabled() then
                chrome_motion.timer:resume()
            end
        end
    end
    state.next_tick_at, state.next_last_pos = now, pos
    if state.next_waited >= NEXT_COUNTDOWN_S then
        state.next_dismissed = true
        mp.set_property("user-data/fastio-next", "auto|" .. state.next.session)
    end
end

local function stream_info_rows()
    local rows = {}
    local function add(label, value)
        if value and value ~= "" then rows[#rows + 1] = { label, value } end
    end
    local v = mp.get_property_native("video-params") or {}
    if v.w and v.h then add("Picture", string.format("%d × %d", v.w, v.h)) end
    local fps = mp.get_property_number("container-fps")
    if fps and fps > 0 then add("Frame rate", string.format("%.4g fps", fps)) end
    add("Video", string.upper(mp.get_property("video-format") or ""))
    local ranges = { pq = "HDR (PQ)", hlg = "HDR (HLG)" }
    add("Range", v.gamma and (ranges[v.gamma] or "SDR") or nil)
    local codec = mp.get_property("audio-codec-name") or ""
    local af = mp.get_property_native("audio-params") or {}
    if codec ~= "" then
        local channels = af["hr-channels"] or af.channels
        add("Audio", string.upper(codec) .. (channels and (" " .. tostring(channels)) or ""))
    end
    add("Container", string.upper((mp.get_property("file-format") or ""):match("^[^,]+") or ""))
    local subs = 0
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.type == "sub" then subs = subs + 1 end
    end
    add("Subtitles", subs == 1 and "1 track" or (subs .. " tracks"))
    -- Playback goes through Fastio's own helper; its address says nothing.
    local host = (mp.get_property("path") or ""):match("^https?://([^/:]+)")
    if host and host ~= "127.0.0.1" and host ~= "localhost"
        and host:match("^[%w%.%-]+$") and not (mp.get_property("path") or ""):match("^https?://[^/]*@") then
        add("Source", host)
    end
    return rows
end

-- Only actual viewer input emits this intent. Commands applied by the room
-- synchronizer set mpv properties directly and cannot echo through this hook.
local party_input_sequence = 0
local function party_input(position, paused)
    party_input_sequence = party_input_sequence + 1
    if paused == nil then paused = mp.get_property_native("pause") end
    mp.set_property("user-data/fastio-party-input", string.format("%d|%.3f|%d|%.3f",
        party_input_sequence, math.max(0, position or mp.get_property_number("time-pos") or 0),
        paused and 1 or 0, mp.get_property_number("speed") or 1))
end

local function toggle_pause()
    local paused = mp.get_property_native("pause")
    mp.set_property_native("pause", not paused)
    party_input(nil, not paused)
end

local function cycle_speed()
    local current = mp.get_property_number("speed") or 1.0
    local best, bestdiff = SPEEDS[1], math.abs(SPEEDS[1] - current)
    for _, v in ipairs(SPEEDS) do
        local d = math.abs(v - current)
        if d < bestdiff then best, bestdiff = v, d end
    end
    local next_index = 1
    for i, v in ipairs(SPEEDS) do
        if v == best then next_index = (i % #SPEEDS) + 1 end
    end
    mp.set_property_number("speed", SPEEDS[next_index])
end

local function sub_active()
    local primary, secondary = mp.get_property("sid"), mp.get_property("secondary-sid")
    return (primary ~= nil and primary ~= "no" and mp.get_property("sub-visibility") ~= "no")
        or (secondary ~= nil and secondary ~= "no" and mp.get_property("secondary-sub-visibility") ~= "no")
end

-- MARK: drawing helpers for the dock and menus

-- Text in the app font with a soft dark halo, so it reads on bright video
-- without the hard outline the old chips had. `an` is the ASS alignment.
local function text(L, x, y, str, fs, color, an, bold, halo)
    local edge = halo == false and "\\bord0\\shad0"
        or string.format("\\bord%g\\3c&H000000&\\3a&HA0&\\blur%g\\shad0", 1.4 * L.s, 1.6 * L.s)
    return string.format("{\\an%d\\pos(%g,%g)\\fn%s%s\\fs%g\\1c&H%s&\\1a&H00&\\b%d}%s",
        an or 7, x, y, FONT, edge, fs, color, bold and 1 or 0, ass_escape(str))
end

-- Borderless translucent panel; spacing and tint define groups.
local function panel(L, x, y, w, h, r, color, alpha)
    if w <= 0 or h <= 0 then return "" end
    return string.format(
        "{\\an7\\pos(%g,%g)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
        x, y, color, alpha, rounded_rect(w, h, r))
end

-- A filled polygon from absolute points {x1, y1, x2, y2, ...}.
local function poly(points, color, alpha)
    local minx, miny = math.huge, math.huge
    for i = 1, #points, 2 do
        minx = math.min(minx, points[i])
        miny = math.min(miny, points[i + 1])
    end
    local cmd = {}
    for i = 1, #points, 2 do
        cmd[#cmd + 1] = string.format("%s %g %g", i == 1 and "m" or "l", points[i] - minx, points[i + 1] - miny)
    end
    return string.format("{\\an7\\pos(%g,%g)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
        minx, miny, color, alpha, table.concat(cmd, " "))
end

-- A check mark centred on (cx, cy), `size` wide.
local function check(cx, cy, size, color)
    local u = size / 24
    local pts = { 4, 12.5, 6.3, 10.2, 9.6, 13.5, 17.7, 5.4, 20, 7.7, 9.6, 18.1 }
    for i = 1, #pts, 2 do
        pts[i] = cx + (pts[i] - 12) * u
        pts[i + 1] = cy + (pts[i + 1] - 12) * u
    end
    return poly(pts, color, "00")
end

local LANGS = {
    en = "English", eng = "English", it = "Italian", ita = "Italian", es = "Spanish", spa = "Spanish",
    fr = "French", fre = "French", fra = "French", de = "German", ger = "German", deu = "German",
    pt = "Portuguese", por = "Portuguese", ja = "Japanese", jpn = "Japanese", ko = "Korean", kor = "Korean",
    zh = "Chinese", chi = "Chinese", zho = "Chinese", ru = "Russian", rus = "Russian", hi = "Hindi",
    hin = "Hindi", ar = "Arabic", ara = "Arabic", nl = "Dutch", dut = "Dutch", nld = "Dutch",
    pl = "Polish", pol = "Polish", tr = "Turkish", tur = "Turkish", sv = "Swedish", swe = "Swedish",
    te = "Telugu", tel = "Telugu", ta = "Tamil", tam = "Tamil",
}
local CODECS = {
    subrip = "SubRip", ass = "ASS", ssa = "SSA", hdmv_pgs_subtitle = "PGS", dvd_subtitle = "VobSub",
    mov_text = "Text", webvtt = "WebVTT", eac3 = "E-AC-3", ac3 = "AC-3", aac = "AAC", dts = "DTS",
    truehd = "TrueHD", flac = "FLAC", opus = "Opus",
}

-- "NON UDENTI" -> "Non udenti"; mixed case is left alone.
local function nice_case(s)
    if s:upper() == s and s:lower() ~= s then return s:sub(1, 1) .. s:sub(2):lower() end
    return s
end

-- A track as a main line (language and tags) and a grey detail line.
local function track_name(t)
    local code = string.lower(t.lang or "")
    local name = LANGS[code] or LANGS[code:match("^([a-z]+)") or ""]
        or (code ~= "" and t.lang) or nil
    local title = (t.title and t.title ~= "") and nice_case(t.title) or nil
    local low = string.lower(t.title or "")
    local tags = {}
    if t.forced or low:find("forced", 1, true) then tags[#tags + 1] = "Forced" end
    if t["hearing-impaired"] or low:find("sdh", 1, true) or low:find("non udenti", 1, true)
        or low:find("hearing", 1, true) then
        tags[#tags + 1] = "SDH"
    end
    if not name then
        name = title or ("Track " .. tostring(t.id))
        title = nil
    end
    if #tags > 0 then name = name .. " · " .. table.concat(tags, " · ") end
    local meta = {}
    if title and string.lower(title) ~= "forced" and string.lower(title) ~= "sdh" then meta[#meta + 1] = title end
    local codec = string.lower(t.codec or "")
    if codec ~= "" then meta[#meta + 1] = CODECS[codec] or string.upper(codec) end
    if t.type == "audio" then
        local ch = t["demux-channel-count"]
        if ch then
            -- Nuvio names layouts by channel count (965b197bd).
            meta[#meta + 1] = (ch == 1 and "Mono") or (ch == 2 and "Stereo") or (ch == 6 and "5.1") or (ch == 8 and "7.1") or (tostring(ch) .. " ch")
        end
        if t.default then meta[#meta + 1] = "Default" end
    end
    if t.external then meta[#meta + 1] = "External" end
    return name, table.concat(meta, " · ")
end

-- MARK: subtitle style (menu footer) and lift

-- The app saves the size; style and sync last for this session.
local function publish_sub_style()
    local scale = mp.get_property_number("sub-scale") or 1
    local boxed = mp.get_property("sub-border-style") == "background-box"
    local delay = mp.get_property_number("sub-delay") or 0
    local profiles = state.sub_profiles
    if profiles and profiles.active and not profiles.applying then
        profiles[profiles.active][1] = scale
    end
    mp.set_property("user-data/fastio-sub-style",
        string.format("%.2f|%d|%.2f", scale, boxed and 1 or 0, delay)
            .. (profiles and profiles.active == 2 and "|ass" or ""))
end

local function set_sub_scale(value)
    mp.set_property_number("sub-scale", value)
    publish_sub_style()
end

local function set_sub_box(on)
    mp.set_property("sub-border-style", on and "background-box" or "outline-and-shadow")
    if on then
        -- A box needs a visible background colour; keep the user's if set.
        local back = mp.get_property("sub-back-color") or ""
        if back == "" or back:match("^#00") then mp.set_property("sub-back-color", "#B3000000") end
    end
    publish_sub_style()
end

local function nudge_sub_delay(step)
    local delay = (mp.get_property_number("sub-delay") or 0) + step
    mp.set_property_number("sub-delay", math.floor(delay * 10 + 0.5) / 10)
    publish_sub_style()
end

-- Move captions once per dock transition. Animating sub-pos redraws text at video cadence.
local sub_pos_base = nil
local caption_position
local function lift_subs(L)
    if sub_pos_base == nil then sub_pos_base = mp.get_property_number("sub-pos") or 100 end
    local target = sub_pos_base
    if L and L.h > 0 then
        target = math.min(target, (L.dock_y - 10 * L.s) / L.h * 100)
    end
    if caption_position == target then return end
    caption_position = target
    if not mp.set_property_number("sub-pos", target) and target ~= math.floor(target) then
        mp.set_property_number("sub-pos", math.floor(target))
    end
end

-- Reevaluate on both sid and track-list. With addon tracks the selection
-- sometimes arrives before the codec does. Never guess from a file name.
function chrome_motion.apply_sub_profile()
    local profiles = state.sub_profiles
    if not profiles or profiles.applying then return end
    local sid = mp.get_property_number("sid")
    if not sid then return end
    local category
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "sub" and tonumber(track.id) == sid and type(track.codec) == "string" then
            local codec = track.codec:lower()
            category = (codec == "ass" or codec == "ssa") and 2 or 1
            break
        end
    end
    if not category or profiles.active == category then return end
    local previous = profiles.active
    local args = profiles[category]
    profiles.active, profiles.applying = category, true
    -- Normal text already has the startup options. Switching between
    -- subtitle formats restores that format's last scale and saved style.
    if previous or category == 2 then
        mp.set_property("sub-ass-override", profiles[2][10])
        mp.set_property_number("sub-scale", args[1])
        mp.set_property("sub-color", args[2])
        mp.set_property("sub-back-color", args[3])
        mp.set_property_number("sub-border-size", args[4])
        mp.set_property("sub-border-color", args[5])
        mp.set_property_number("sub-shadow-offset", args[6])
        mp.set_property_number("sub-blur", args[7])
        sub_pos_base = args[8]
        local w, h = mp.get_osd_size()
        lift_subs(state.visible and w and h and h > 0 and layout(w, h) or nil)
        if not previous or profiles[previous][9] ~= args[9] then mp.set_property_number("sub-delay", args[9]) end
    end
    profiles.applying = false
end

mp.register_script_message("fastio-sub-profiles", function(payload)
    if type(payload) ~= "string" or #payload > 512 then return end
    local profiles = {}
    for line in payload:gmatch("[^\n]+") do
        local list = {}
        for part in line:gmatch("[^|]+") do list[#list+1] = part end
        if #list ~= 10 or (list[10] ~= "force" and list[10] ~= "scale") then return end
        for _, index in ipairs({2,3,5}) do
            if #list[index] ~= 9 or not list[index]:match("^#%x+$") then return end
        end
        for index, limits in pairs({[1]={0.5,2}, [4]={0,4}, [6]={0,8}, [7]={0,4}, [8]={0,100}, [9]={-10,10}}) do
            local n = tonumber(list[index])
            if not n or not (n >= limits[1] and n <= limits[2]) then return end
            list[index] = n
        end
        profiles[#profiles + 1] = list
    end
    if #profiles ~= 2 then return end
    state.sub_profiles = profiles
    chrome_motion.apply_sub_profile()
end)

-- MARK: track/option menus

local function menu_entries(kind)
    local out = {}
    if kind == "speed" then
        local cur = mp.get_property_number("speed") or 1.0
        local choices = state.desktop and {0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2} or SPEEDS
        for _, v in ipairs(choices) do
            out[#out + 1] = { id = v, text = string.format("%gx", v), selected = math.abs(cur - v) < 0.001 }
        end
        return out
    end
    if kind == "sub" then
        out[#out + 1] = { id = "no", text = "Off", selected = mp.get_property("sid") == "no" }
    end
    local want = (kind == "audio") and "audio" or "sub"
    local sel
    if kind == "audio" then
        sel = mp.get_property_number("aid")
    else
        local sid = mp.get_property("sid")
        sel = (sid ~= "no" and sid ~= nil) and tonumber(sid) or nil
    end
    local list = mp.get_property_native("track-list") or {}
    for _, t in ipairs(list) do
        if t.type == want then
            local label, meta = track_name(t)
            local allowed = true
            if kind == "sub" then
                -- Read the scoped options at menu-open time; a warmed daemon can
                -- outlive its launching profile and previous environment.
                local filter = mp.get_property_native("user-data/fastio-subs-only")
                local restricted = filter == nil and CONFIG.subs_only or tostring(filter) == "1"
                if restricted then
                    local forced = tostring(mp.get_property_native("user-data/fastio-forced-only")) == "1"
                    local targets = mp.get_property_native("options/slang") or CONFIG.preferred_subs
                    if type(targets) ~= "table" then targets = {} end
                    local lang = (t.lang or ""):lower():match("^([a-z]+)") or ""
                    allowed = #targets == 0
                    for _, code in ipairs(targets) do
                        local target = code:lower():match("^([a-z]+)") or ""
                        if target ~= "" and (target == lang or (LANGS[lang] and LANGS[lang] == LANGS[target])) then
                            allowed = true
                            break
                        end
                    end
                    if forced and not t.forced then allowed = false end
                end
            end
            if allowed then
                out[#out + 1] = { id = t.id, text = label, meta = meta, selected = (sel ~= nil and t.id == sel) }
            end
        end
    end
    if #out == 0 then
        out[#out + 1] = { id = nil, text = kind == "sub" and "No subtitles" or "No audio tracks", selected = false }
    end
    return out
end

-- MARK: native menu (embedded player)

-- In the app's embedded player the menu is drawn by the app: a glass shape
-- that grows out of the button. The script hands over where the button is and
-- what the menu holds; the app sets tracks and subtitle options itself. The
-- external mpv keeps the ASS menu (draw_menu).
local menu_session = 0

local function frac_rect(r)
    local w, h = state.dims.w, state.dims.h
    if not r or w <= 0 or h <= 0 then return { 0.9, 0.9, 0.04, 0.04 } end
    return { r.x / w, r.y / h, r.w / w, r.h / h }
end

local function native_entries(kind)
    local out = {}
    for _, e in ipairs(menu_entries(kind)) do
        out[#out + 1] = {
            id = e.id ~= nil and tostring(e.id) or nil,
            name = e.text, meta = e.meta or "", selected = e.selected and true or false,
        }
    end
    return out
end

local function publish_native_menu(requested)
    if not state.menu or not state.native_menu then return end
    local w, h = state.dims.w, state.dims.h
    if w <= 0 or h <= 0 then return end
    local L = layout(w, h)
    local rects = state.rects or {}
    local edge = (state.menu == "speed") and rects.speed or nil
    local json = utils.format_json({
        session = menu_session,
        kind = state.menu == "speed" and "speed" or "tracks",
        requestedTab = requested,
        origin = frac_rect(edge or rects.sub),
        right = edge and (edge.x + edge.w + 8 * L.s) / w or (L.dock_x + L.dock_w) / w,
        bottom = (L.dock_y - 10 * L.s) / h,
        secondaryID = mp.get_property("secondary-sid"),
        primaryHidden = mp.get_property("sub-visibility") == "no",
        secondaryHidden = mp.get_property("secondary-sub-visibility") == "no",
        secondaryDelay = mp.get_property_number("secondary-sub-delay"),
        secondaryPosition = mp.get_property_number("secondary-sub-pos"),
        subs = native_entries("sub"),
        audio = native_entries("audio"),
        speeds = native_entries("speed"),
        scale = mp.get_property_number("sub-scale") or 1,
        boxed = mp.get_property("sub-border-style") == "background-box",
        delay = mp.get_property_number("sub-delay") or 0,
        audioDelay = mp.get_property_number("audio-delay") or 0,
        audioChannels = mp.get_property("audio-channels"),
    })
    if json then mp.set_property("user-data/fastio-menu", json) end
end

local function close_menu()
    state.menu = nil
    state.menu_rects = {}
    if state.native_menu then mp.set_property("user-data/fastio-menu", "") end
end

local function toggle_menu(kind)
    if kind == "tracks" then kind = state.track_tab end
    if state.menu == kind then
        close_menu()
    else
        state.menu, state.track_page = kind, nil
        state.menu_rects = {}
        menu_session = menu_session + 1
        publish_native_menu()
    end
end

local function apply_menu_choice(kind, id)
    if id ~= nil then
        if kind == "audio" then
            mp.set_property_number("aid", id)
        elseif kind == "sub" then
            if id == "no" then
                mp.set_property("sid", "no")
            else
                mp.set_property_number("sid", id)
                mp.set_property("sub-visibility", "yes")
            end
        elseif kind == "speed" then
            mp.set_property_number("speed", id)
        end
    end
    state.menu = nil
    state.menu_rects = {}
end

-- MARK: menu panel (subtitles / audio / speed)

-- Keep the active choice in the short list and page long lists without
-- covering the transport. The native menu gets the complete list instead.
local function track_page(entries, kind)
    if kind == "speed" then return entries end
    local lead = kind == "sub" and 4 or 3
    if #entries <= lead then return entries end
    local page = state.track_page or 0
    local shown = {}
    if page > 0 then
        shown[1] = { text = "‹  Back", action = function() state.track_page = page - 1 end }
        local first = (page - 1) * 5 + 1
        for i = first, math.min(first + 4, #entries) do shown[#shown + 1] = entries[i] end
        if first + 4 >= #entries then return shown end
    else
        for i = 1, lead do shown[i] = entries[i] end
        for i = lead + 1, #entries do if entries[i].selected then shown[lead] = entries[i] end end
    end
    shown[#shown + 1] = {
        text = page == 0 and ("More tracks  ·  " .. (#entries - lead) .. "  ›") or "Next tracks  ›",
        action = function() state.track_page = page + 1 end,
    }
    return shown
end

local function draw_menu(L, push, anchor, mx, my)
    local s = L.s
    local kind = state.menu
    local entries = track_page(menu_entries(kind), kind)
    local tabs = kind ~= "speed"
    local pw = (kind == "speed" and 200 or 360) * s
    local pad = 8 * s
    local tab_h = tabs and 46 * s or 0
    local rows_h = #entries * 44 * s
    local foot_h = tabs and (14 + (kind == "audio" and 2 or 3) * 38) * s or 0
    local ph = pad * 2 + tab_h + rows_h + foot_h
    local right = anchor and (anchor.x + anchor.w + 8 * s) or (L.dock_x + L.dock_w)
    local px = clamp(right - pw, 8 * s, L.w - pw - 8 * s)
    local py = math.max(8 * s, L.dock_y - 10 * s - ph)
    push(panel(L, px, py, pw, ph, 16 * s, CANVAS, "16"))
    state.menu_panel = { x = px, y = py, w = pw, h = ph }
    local function hit(r) return mx ~= nil and inside(mx, my, r) end
    local y = py + pad

    if tabs then
        local tw = (pw - pad * 2) / 2
        push(draw_shape(px + pad, y, pw - pad * 2, 40 * s, 12 * s, INK, "F0"))
        for i, tab in ipairs({ { id = "sub", text = "Subtitles" }, { id = "audio", text = "Audio" } }) do
            local tx = px + pad + (i - 1) * tw
            local on = kind == tab.id
            if on then push(draw_shape(tx + 4 * s, y + 4 * s, tw - 8 * s, 32 * s, 8 * s, INK, "DC")) end
            push(text(L, tx + tw / 2, y + 20 * s, tab.text, 16 * s, on and INK or INK2, 5, true, false))
            local id = tab.id
            state.menu_rects[#state.menu_rects + 1] = {
                x = tx, y = y, w = tw, h = 40 * s, action = function() state.menu, state.track_tab, state.track_page = id, id, nil end,
            }
        end
        y = y + tab_h
    end

    for _, e in ipairs(entries) do
        local two = e.meta and e.meta ~= ""
        local rh = 44 * s
        local r = { x = px + pad, y = y, w = pw - pad * 2, h = rh - 2 * s, id = e.id, action = e.action }
        if e.selected then
            push(draw_shape(r.x, r.y, r.w, r.h, 10 * s, INK, "E4"))
            push(check(r.x + 19 * s, r.y + r.h / 2, 18 * s, INK))
        elseif (e.id ~= nil or e.action) and hit(r) then
            push(draw_shape(r.x, r.y, r.w, r.h, 10 * s, INK, "EC"))
        end
        local tx = r.x + 38 * s
        local clip = string.format("{\\clip(%g,%g,%g,%g)}", tx, r.y, r.x + r.w - 10 * s, r.y + r.h)
        if two and #e.text + #e.meta < 32 then
            local title = text(L, tx, r.y + r.h / 2, e.text, 16 * s, INK, 4, true, false)
            push(clip .. title .. string.format("{\\1c&H%s&\\b0\\fs%g}  %s", LABEL, 15 * s, ass_escape(e.meta)))
        elseif two then
            push(clip .. text(L, tx, r.y + r.h / 2 + s, e.text, 16 * s, INK, 1, true, false))
            push(clip .. text(L, tx, r.y + r.h / 2 + 2 * s, e.meta, 14 * s, LABEL, 7, false, false))
        else
            push(clip .. text(L, tx, r.y + r.h / 2, e.text, 16 * s, e.id ~= nil and INK or LABEL, 4, true, false))
        end
        if e.id ~= nil or e.action then state.menu_rects[#state.menu_rects + 1] = r end
        y = y + rh
    end

    if not tabs then return end
    push(draw_shape(px + pad + 4 * s, y + 6 * s, pw - pad * 2 - 8 * s, math.max(1, s), 0, INK, "E4"))
    y = y + 14 * s
    local scale = mp.get_property_number("sub-scale") or 1
    local boxed = mp.get_property("sub-border-style") == "background-box"
    local delay = mp.get_property_number("sub-delay") or 0
    local function near(v) return math.abs(scale - v) < 0.05 end
    local rows = {
        { "Size", { { "S", near(0.8), function() set_sub_scale(0.8) end },
                    { "M", near(1.0), function() set_sub_scale(1.0) end },
                    { "L", near(1.25), function() set_sub_scale(1.25) end } } },
        { "Style", { { "Shadow", not boxed, function() set_sub_box(false) end },
                     { "Box", boxed, function() set_sub_box(true) end } } },
        { "Timing", { { "−", false, function() nudge_sub_delay(-0.1) end },
                    { string.format("%.1f s", delay) },
                    { "+", false, function() nudge_sub_delay(0.1) end } } },
    }
    if kind == "audio" then
        local current = mp.get_property_number("audio-delay") or 0
        local channels = mp.get_property("audio-channels") or "auto-safe"
        local stereo = channels == "stereo" or channels == "stereo,mono"
        local function nudge(step)
            mp.set_property_number("audio-delay", clamp(current + step, -5, 5))
        end
        local function toggle()
            if not stereo then state.previous_channels = channels end
            mp.set_property("audio-channels", stereo and (state.previous_channels or "auto-safe") or "stereo,mono")
        end
        rows = {
            { "Audio sync", { { "−", false, function() nudge(-0.05) end },
                             { string.format("%.0f ms", current * 1000) },
                             { "+", false, function() nudge(0.05) end } } },
            { "Stereo downmix", { { stereo and "On" or "Off", stereo, toggle } } },
        }
    end
    for _, row in ipairs(rows) do
        local cy = y + 19 * s
        push(text(L, px + pad + 38 * s, cy, row[1], 16 * s, LABEL, 4, false, false))
        local ox = px + pw - pad - 6 * s
        for i = #row[2], 1, -1 do
            local o = row[2][i]
            local step = o[1] == "−" or o[1] == "+"
            local ow = step and 26 * s or math.max(34 * s, #o[1] * 8 * s + 16 * s)
            ox = ox - ow
            local r = { x = ox, y = cy - 13 * s, w = ow, h = 26 * s, action = o[3] }
            local fg = INK
            if o[3] then
                local alpha = "F0"
                if o[2] then
                    alpha, fg = "00", CANVAS
                elseif hit(r) then
                    alpha = "D8"
                else
                    fg = INK2
                end
                push(draw_shape(r.x, r.y, r.w, r.h, r.h / 2, INK, alpha))
                state.menu_rects[#state.menu_rects + 1] = r
            end
            push(text(L, r.x + r.w / 2, cy, o[1], 16 * s, fg, 5, true, false))
            ox = ox - 4 * s
        end
        y = y + 38 * s
    end
end

local function arc_band(cx, cy, r_out, r_in, a0, a1)
    local steps = math.max(6, math.floor(math.abs(a1 - a0) / (math.pi / 24)))
    local cmd = {}
    for i = 0, steps do
        local a = a0 + (a1 - a0) * i / steps
        cmd[#cmd + 1] = string.format("%s %.1f %.1f", i == 0 and "m" or "l",
            cx + r_out * math.cos(a), cy + r_out * math.sin(a))
    end
    for i = steps, 0, -1 do
        local a = a0 + (a1 - a0) * i / steps
        cmd[#cmd + 1] = string.format("l %.1f %.1f", cx + r_in * math.cos(a), cy + r_in * math.sin(a))
    end
    return table.concat(cmd, " ")
end

-- A damped angular impulse, sampled from the current pose on every repeat.
-- Return velocity too; holding an arrow never restarts from a frozen first frame.
local function seek_turn(feedback, now)
    if not feedback or state.reduce_motion then return 0, 0 end
    local t = math.max(0, now - feedback.started)
    if t >= SEEK_TURN_S then return 0, 0 end
    local decay = 20
    local amplitude = feedback.angle + feedback.impulse * t
    local envelope = math.exp(-decay * t)
    return amplitude * envelope, (feedback.impulse - decay * amplitude) * envelope
end

-- The volume level slides out of the speaker while it is being changed and back
-- when it is not. Progress continues from wherever it is, so a second change
-- mid-way never restarts it.
local VOLUME_HOLD_S, VOLUME_SLIDE_S, TOGGLE_S = 1.4, 0.22, 0.22
local function volume_reveal(now)
    local v = state.volume_motion
    if state.reduce_motion then return v.target end
    local t = clamp((now - v.t0) / VOLUME_SLIDE_S, 0, 1)
    return v.from + (v.target - v.from) * (1 - (1 - t) ^ 3)
end

local function set_volume_target(now, target)
    local v = state.volume_motion
    if v.target == target then return end
    v.from, v.target, v.t0 = volume_reveal(now), target, now
end

local function show_volume()
    local now = mp.get_time()
    state.volume_until = now + VOLUME_HOLD_S
    set_volume_target(now, 1)
    if chrome_motion.timer then chrome_motion.timer:resume() end
end

-- One eased value per control state (hover, press, open). Retargets from where
-- it is, so leaving mid-way never jumps. Reduce Motion takes the end state.
local HOVER_S, PRESS_S, PRESS_HOLD_S, SEEK_OPEN_S, PANEL_S = 0.14, 0.1, 0.12, 0.18, 0.2
local function glide(key, target, dur, now)
    local g = state.glides[key]
    if not g then
        g = { from = target, to = target, t0 = now, dur = dur }
        state.glides[key] = g
    end
    if state.reduce_motion then
        g.from, g.to = target, target
        return target
    end
    local value = g.from + (g.to - g.from) * (1 - (1 - clamp((now - g.t0) / g.dur, 0, 1)) ^ 3)
    if g.to ~= target then
        g.from, g.to, g.t0, g.dur = value, target, now, dur
        state.glide_until = math.max(state.glide_until, now + dur)
        if chrome_motion.timer then chrome_motion.timer:resume() end
    end
    return value
end

-- ASS alpha (00 opaque) of a fill shown at `amount` of its full strength.
local function fade_alpha(full, amount)
    return string.format("%02X", math.floor(255 - (255 - tonumber(full, 16)) * clamp(amount, 0, 1) + 0.5))
end

-- A mouse press dips the control under the pointer; keys never do.
local function press(id)
    if state.reduce_motion then return end
    state.press = { id = id, until_time = mp.get_time() + PRESS_HOLD_S }
    if chrome_motion.timer then chrome_motion.timer:resume() end
end

-- True while any dock element still has frames to draw.
local function dock_animating(now)
    local v = state.volume_motion
    return v.target > 0 or now - v.t0 < VOLUME_SLIDE_S
        or now < state.glide_until
        or (state.next_running and not state.reduce_motion and next_counting())
        or (state.scene_image and not state.reduce_motion and now - state.scene_image.at < SCENE_FADE_S)
        or (state.press ~= nil and now < state.press.until_time)
        or (not state.reduce_motion and state.toggled_at and now - state.toggled_at < TOGGLE_S)
end

local function chrome_opacity(now)
    local motion = chrome_motion
    if state.reduce_motion then return motion.target, 1 end
    local progress = math.min(1, math.max(0, (now - motion.t0) / CHROME_FADE_S))
    local eased = 1 - (1 - progress) ^ 3
    return motion.from + (motion.target - motion.from) * eased, progress
end

-- Embedded playback uses one native layer. Overlay 8 is the standalone
-- fallback only. A held bitmap never counts as a hit for the new position.
local function remove_scene_overlay()
    if state.scene_overlay then
        mp.commandv("overlay-remove", SCENE_ID)
        state.scene_overlay = nil
    end
end

function scene.cancel_timer()
    if scene.timer then scene.timer:kill(); scene.timer = nil end
end

function scene.cancel_load()
    scene.cancel_timer()
    if state.scene_request then
        mp.set_property("user-data/fastio-scene-preview", "")
        state.scene_request = nil
    end
end

local function clear_scene()
    if not scene.point then return end
    remove_scene_overlay()
    scene.cancel_load()
    scene.held = nil
    scene.point, state.scene_image, scene.requests = nil, nil, {}
end

function scene.matches(image, point)
    if not point or image.w ~= point.w or image.h ~= point.h then return false end
    if image.first then return image.first <= point.at and point.at < image.limit end
    -- Direct files and sheets can reply without a cue. Never extrapolate it.
    return image.time == point.time
end

-- Swift owns the files. Check a path once on re-entry, never while tracking
-- within the displayed cue. Swap matching neighbours with one overlay-add.
local function remembered_scene(point)
    for i = #scene.recent, 1, -1 do
        local image = scene.recent[i]
        if scene.matches(image, point) then
            local info = utils.file_info(image.path)
            table.remove(scene.recent, i)
            if info and info.size == point.w * point.h * 4 then
                scene.recent[#scene.recent + 1] = image
                return image
            end
        end
    end
end

-- Bound pending work without guessing cue boundaries. The first miss is
-- immediate. During a cold sweep only the latest destination needs a read.
function scene.load()
    local point = scene.point
    if scene.native or not point or state.scene_image then return end
    local old = state.scene_request
    -- If a sub-millisecond boundary splits this sample, asking for the same
    -- millisecond again cannot resolve it. A genuinely evicted hit can retry.
    if old and old.time == point.time and (not old.resolved or not scene.matches(old.resolved, point)) then
        scene.cancel_timer()
        return
    end
    local now = mp.get_time()
    if old and not old.resolved then
        local delay = old.sent + SCENE_REQUEST_S - now
        if delay > 0.000001 then
            if not scene.timer then
                scene.timer = mp.add_timeout(delay, function()
                    scene.timer = nil
                    timeline.sync_pointer()
                    scene.load()
                end)
            end
            return
        end
    end
    scene.cancel_timer()
    scene.sequence = scene.sequence + 1
    local id = scene.sequence
    local request = { id = id, time = point.time, w = point.w, h = point.h, sent = now }
    state.scene_request = request
    -- Retain the origin of late replies, scoped to this hover and stride.
    scene.requests[id], scene.requests[id - SCENE_CACHE_LIMIT] = request, nil
    mp.set_property("user-data/fastio-scene-preview",
        string.format("%d|%.3f|%d|%d", id, point.time / 1000, point.w, point.h))
end

function scene.move(time, duration, x, y, width, height)
    local old = scene.point
    if old and (old.w ~= width or old.h ~= height) then clear_scene(); old = nil end
    -- The rightmost pixel requests the last playable millisecond. Use the
    -- unrounded cursor for membership, even for sub-millisecond cue cuts.
    local ms = math.min(math.floor(time * 1000), math.ceil(duration * 1000) - 1)
    local at = time < duration and time or ms / 1000
    local point = { at = at, time = ms, x = x, y = y, w = width, h = height }
    scene.point = point
    -- A native move only changes the destination. Swift owns the cache,
    -- admission timer and reads. Publish once from the 120 Hz paint pass.
    if scene.native then return end
    if old and old.at == at then
        if scene.timer then scene.load() end
        return
    end
    if state.scene_image and scene.matches(state.scene_image, point) then return end
    scene.held = state.scene_image or scene.held
    state.scene_image = remembered_scene(point)
    if state.scene_image then
        scene.held = nil
        if scene.timer or (state.scene_request and not state.scene_request.resolved) then scene.cancel_load() end
    else
        scene.load()
    end
end

function scene.place(now)
    local point = scene.point
    if not point then return end
    if scene.native then
        local previous, layout = state.scene_request, timeline.frame.layout
        if previous and previous.at == point.at and previous.x == point.x and previous.y == point.y
            and previous.canvas_w == layout.w and previous.canvas_h == layout.h then return end
        scene.sequence = scene.sequence + 1
        point.id, point.canvas_w, point.canvas_h = scene.sequence, layout.w, layout.h
        state.scene_request = point
        -- Exact cursor time and the OSC's own top-left pixel rectangle. The
        -- render raster can differ from both window points and Retina pixels.
        mp.set_property("user-data/fastio-scene-preview", string.format("%d|%.17g|%d|%d|%d|%d|%d|%d",
            point.id, point.at, point.w, point.h, point.x, point.y, layout.w, layout.h))
        return
    end
    local image = state.scene_image or scene.held
    if not image then return end
    local age = now - image.at
    local phase = math.min(3, 1 + math.floor(math.max(0, age) / (SCENE_FADE_S / 3)))
    if state.reduce_motion or age >= SCENE_FADE_S then phase = 0 end
    local key = string.format("%s|%d|%d|%d", image.path, point.x, point.y, phase)
    if state.scene_overlay == key then return end
    local stride = point.w * 4
    local _, err = mp.commandv("overlay-add", SCENE_ID, point.x, point.y, image.path,
        phase * stride * point.h, "bgra", point.w, point.h, stride)
    if err then
        -- A file can be evicted between the cache check and overlay-add.
        remove_scene_overlay()
        state.scene_image, scene.held = nil, nil
        for i = #scene.recent, 1, -1 do
            if scene.recent[i] == image then table.remove(scene.recent, i); break end
        end
        -- A failed fresh reply must not loop back to the same decoder.
        local request = state.scene_request
        if not request or image.id ~= request.id or request.time ~= point.time then scene.load() end
        return
    end
    state.scene_overlay = key
end

-- mpv otherwise converts a held mouse button into a window drag when
-- the pointer moves, issuing a cancelled release instead of a scrub.
-- Reserve only the active rail and yield it when the dock is hidden.
local seek_mouse_area
local function set_seek_mouse_area(rect)
    if not mp.set_mouse_area or not mp.enable_key_bindings or not mp.disable_key_bindings then return end
    if not rect then
        if seek_mouse_area then mp.disable_key_bindings("fastio-scrub-area") end
        seek_mouse_area = nil
        return
    end
    local area = seek_mouse_area
    if area and area.x == rect.x and area.y == rect.y and area.w == rect.w and area.h == rect.h then return end
    mp.set_mouse_area(rect.x, rect.y, rect.x + rect.w, rect.y + rect.h, "fastio-scrub-area")
    if not area then mp.enable_key_bindings("fastio-scrub-area", "allow-hide-cursor") end
    seek_mouse_area = rect
end

-- Copying the demuxer's complete seek-range tree into Lua is only needed
-- while the viewer is looking at the Cache panel. The time, chapter,
-- preview admission and skip paths have their own lightweight readings.
function chrome_motion.demux_changed(_, value)
    if not chrome_motion.reading_cache then return end
    state.demuxer_ranges = type(value) == "table" and value["seekable-ranges"] or {}
    if type(state.demuxer_ranges) ~= "table" then state.demuxer_ranges = {} end
    state.demuxer_bytes = type(value) == "table" and tonumber(value["total-bytes"]) or nil
end

function chrome_motion.refresh_cache_reader()
    local needed = state.visible and not state.pip and state.cache_open
    if needed then
        if not chrome_motion.reading_cache then
            chrome_motion.reading_cache = pcall(mp.observe_property, "demuxer-cache-state",
                                               "native", chrome_motion.demux_changed)
        end
    elseif chrome_motion.reading_cache then
        chrome_motion.reading_cache = false
        mp.unobserve_property(chrome_motion.demux_changed)
    end
end

local function push_ass(parts, s, shown)
    if not s or s == "" then return end
    if shown < 1 then
        local function faded_alpha(value)
            local alpha = tonumber(value, 16) or 0
            return string.format("%02X", math.floor(255 - (255 - alpha) * shown + 0.5))
        end
        s = s:gsub("\\([1-4])a&H(%x+)&", function(channel, value)
            return "\\" .. channel .. "a&H" .. faded_alpha(value) .. "&"
        end)
        s = s:gsub("^{", "{\\alpha&H" .. faded_alpha("00") .. "&", 1)
    end
    parts[#parts + 1] = s
end

function timeline.active()
    return scene.point or drag_active or (timeline.frame and timeline.frame.hovered)
end

function timeline.cancel_move()
    if timeline.timer then timeline.timer:kill(); timeline.timer = nil end
end

-- Don't reopen a stationary hover on the next dock tick or bitmap reply.
function timeline.suspend()
    timeline.cancel_move()
    clear_scene()
    if drag_active then drag_active, state.seek_preview = false, nil end
    state.preview_blocked, state.over = true, nil
end

local function draw_clock(frame, push, readout, dur)
    local L = frame.layout
    local s, bs, cy = L.s, L.row_h, L.btn_y + L.row_h / 2
    local time_x, room = frame.clock_x, frame.clock_room
    local clock = fmt_time(readout) .. " / " .. fmt_time(dur)
    local clock_fs = math.max(12, 15 * s)
    local clock_w = #clock * clock_fs * 0.42 + 32 * s
    if room >= clock_w then
        if not state.chapters and state.first_frame then state.chapters = mp.get_property_native("chapter-list") or {} end
        local lo, hi = 1, state.chapters and #state.chapters or 0
        while lo <= hi do
            local mid = math.floor((lo + hi) / 2)
            if (tonumber(state.chapters[mid].time) or 0) <= readout then lo = mid + 1 else hi = mid - 1 end
        end
        local title = hi > 0 and state.chapters[hi].title or ""
        local label = title ~= "" and ("·  " .. display_chapter(title)) or ""
        local label_w = label ~= "" and math.min(#label * clock_fs * 0.43 + 8 * s, room - clock_w) or 0
        if label_w < 90 * s and #label * clock_fs * 0.43 > label_w then label_w = 0 end
        local width = clock_w + label_w
        push(panel(L, time_x, L.btn_y, width, bs, bs / 2, CANVAS, TINT))
        -- One shaped line keeps the chapter snug to the actual glyphs.
        local line = text(L, time_x + 16 * s, cy, clock, clock_fs, INK, 4, true, false)
        if label_w > 0 then
            line = line .. string.format("{\\1c&H%s&\\b0}   %s", LABEL, ass_escape(label))
        end
        local clip = string.format("{\\clip(%g,%g,%g,%g)}", time_x, L.btn_y, time_x + width - 12 * s, L.btn_y + bs)
        push(clip .. line)
    end
end

-- Only the track, marker and dock readout depend on horizontal movement.
-- Reuse the rest of the last full layout (including its control hit map).
function timeline.paint()
    timeline.cancel_move()
    local frame = timeline.frame
    if not frame then return end
    local L, now = frame.layout, mp.get_time()
    frame.painted = now
    local s, w, h = L.s, L.w, L.h
    local hovered, readout = frame.hovered, frame.readout
    local parts = {}
    local function push(line) push_ass(parts, line, frame.opacity) end
    local dur = state.duration or 0
    local seek_target = state.seek_preview or (state.held_seek and state.held_seek.target)
    local pos = seek_target or state.time_pos or 0
    local frac = 0
    if dur > 0 then
        frac = clamp(pos / dur, 0, 1)
    end
    local hot_seek = hovered or seek_target ~= nil
    local seek_grow = glide("hover/seek", hot_seek and 1 or 0, HOVER_S, now)
    local th = L.seek_th + 2 * s * seek_grow
    local seek_y = L.seek_cy - th / 2
    -- The Nuvio rail, buffer and chapters are drawn by the native window.
    if not state.desktop then
        push(draw_shape(L.seek_x, seek_y, L.seek_w, th, th / 2, WHITE, "BF"))
        if frac > 0 then
            push(draw_shape(L.seek_x, seek_y, math.max(L.seek_w * frac, th), th, th / 2, WHITE, "00"))
        end
        if hot_seek and dur > 0 then
            push(draw_shape(L.seek_x + L.seek_w * frac - 2 * s, L.seek_cy - 8 * s, 4 * s, 16 * s, 2 * s, WHITE, "00"))
        end
    end

    if hovered and not drag_active and dur > 0 then
        local hx = L.seek_x + L.seek_w * clamp(readout / dur, 0, 1)
        push(draw_shape(hx - 0.5 * s, seek_y - s, math.max(1, s), th + 2 * s, 0, WHITE, "50"))
    end
    if state.desktop then
        local d = state.desktop
        local sheet = (state.info_open or state.cache_open) and "1" or "0"
        if d.sheet ~= sheet then
            mp.set_property("user-data/fastio-desktop-sheet", sheet)
            d.sheet = sheet
        end
        local floating = state.menu or state.info_open or state.cache_open or state.server_status
            or chrome_motion.still_visible()
        local flags = string.format("%.3f|%.3f|%d|%d|%d|%d|%d|%d", pos, dur,
            hovered and 1 or 0, drag_active and 1 or 0, floating and 1 or 0, active_skip() and 1 or 0,
            state.hold_original and 1 or 0, state.next and not state.next_shown and 1 or 0)
        flags = flags .. "|" .. (dur > 0 and (hovered or drag_active) and string.format("%.3f", readout) or "")
        if d.rail ~= flags then
            mp.set_property("user-data/fastio-rail", flags)
            d.rail = flags
        end
    else
        draw_clock(frame, push, readout, dur)
    end
    scene.place(now)
    if frame.controls ~= "" then parts[#parts + 1] = frame.controls end
    -- Keep the hit map, subtitles and native preview above up to date, but
    -- do not ask mpv to composite the same paused controls on every tick.
    local data = table.concat(parts, "\n")
    if state.dock_submitted and overlay.res_x == w and overlay.res_y == h and overlay.data == data then return end
    overlay.res_x = w
    overlay.res_y = h
    overlay.data = data
    overlay.hidden = false
    local ok, _, err = pcall(overlay.update, overlay)
    state.dock_submitted = ok and not err
end

local function drag_time(x)
    return clamp((x - state.seek.x) / math.max(state.seek.w, 1), 0, 1) * (state.duration or 0)
end

-- A reply or deadline can run between mpv changing mouse-pos and delivering
-- its observer. Reconcile that gap before drawing or sending another request.
function timeline.sync_pointer()
    local frame = timeline.frame
    if not frame then return false end
    local mx, my = pointer()
    if mx == frame.mx and my == frame.my then return false end
    if drag_active and not mx then timeline.suspend() end
    timeline.update(mx, my)
    return true
end

function timeline.flush()
    timeline.timer = nil
    if not timeline.sync_pointer() then timeline.paint() end
end

function timeline.update(mx, my, moving)
    local frame = timeline.frame
    local L, s = frame.layout, frame.layout.s
    local dur = state.duration or 0
    local hovered = state.visible and not state.preview_blocked and not state.seeking
        and mx ~= nil and inside(mx, my, state.rects.seek)
        and not (state.menu or state.info_open or state.cache_open or state.server_status)
    local was_hovered, previous = frame.hovered, state.scene_image
    frame.mx, frame.my, frame.hovered = mx, my, hovered
    if drag_active and mx then state.seek_preview = drag_time(mx) end
    local preview_time
    if dur > 0 and (drag_active or hovered) then
        preview_time = drag_active and state.seek_preview or clamp((mx - L.seek_x) / L.seek_w, 0, 1) * dur
        local hx = L.seek_x + L.seek_w * clamp(preview_time / dur, 0, 1)
        -- Match the bare 16:9 still while respecting the decoder's 320×180 cap.
        local bottom = math.floor(L.seek_cy - 18 * s + 0.5)
        local available = bottom - math.ceil(L.h * 0.63)
        local width = math.max(16, math.min(math.floor(288 * s + 0.5), 320, math.floor(available * 16 / 9)))
        local height = math.floor(width * 9 / 16 + 0.5)
        local y = bottom - height
        local x = math.floor(clamp(hx - width / 2, L.dock_x, L.w - L.dock_x - width) + 0.5)
        local card_overlap = card_visible() and x + width > L.w - L.dock_x - (state.desktop and 432 or 384) * s
        if state.visible and state.first_frame and not state.pointer_left
            and not (state.menu or state.info_open or state.cache_open or state.server_status or card_overlap)
            and y >= L.h * 0.63 and width <= L.dock_w then
            scene.move(preview_time, dur, x, y, width, height)
        else
            clear_scene()
        end
    else
        clear_scene()
    end
    frame.readout = preview_time or state.seek_preview or (state.held_seek and state.held_seek.target) or state.time_pos or 0
    -- First movement, a miss and a cached replacement are synchronous. Fold
    -- bursts inside the same presentation into a single latest-position draw.
    if moving and was_hovered == hovered and previous == state.scene_image then
        local delay = frame.painted + HOVER_FRAME_S - mp.get_time()
        if delay > 0.000001 then
            if not timeline.timer then timeline.timer = mp.add_timeout(delay, timeline.flush) end
            return
        end
    end
    timeline.paint()
end

local function render()
    if not overlay then return end
    timeline.cancel_move()
    local was_active = timeline.active()
    timeline.frame = nil
    chrome_motion.refresh_cache_reader()
    chrome_motion.refresh_dock_timer()
    if state.pip then
        set_seek_mouse_area(nil)
        if chrome_motion.timer then chrome_motion.timer:kill() end
        clear_scene()
        drop_next_still()
        return
    end
    local now = mp.get_time()
    if not state.visible then
        set_seek_mouse_area(nil)
        clear_scene()
        drop_next_still()
    end
    if state.published_visible ~= state.visible then
        local motion = chrome_motion
        motion.from = chrome_opacity(now)
        motion.target = state.visible and 1 or 0
        motion.t0 = now
        mp.set_property_native("user-data/fastio-osc-visible", state.visible)
        state.published_visible = state.visible
        if motion.timer then motion.timer:resume() end
    end
    local opacity, progress = chrome_opacity(now)
    if opacity ~= state.published_opacity then
        mp.set_property_number("user-data/fastio-osc-opacity", opacity)
        state.published_opacity = opacity
    end
    local turning = state.seek_feedback and not state.reduce_motion
        and now - state.seek_feedback.started < SEEK_TURN_S
    if progress >= 1 and not turning and not dock_animating(now) and chrome_motion.timer then chrome_motion.timer:kill() end
    if opacity <= 0 and not state.visible then
        -- A hidden dock has nothing to animate; never leave its timer running.
        state.volume_motion = { from = 0, target = 0, t0 = 0 }
        state.volume_until = 0
        state.glides, state.glide_until, state.press = {}, 0, nil
        if chrome_motion.timer then chrome_motion.timer:kill() end
        state.dock_submitted = false
        pcall(function() overlay:remove() end)
        return
    end
    local previous_w, previous_h = state.dims.w, state.dims.h
    refresh_dims()
    local w, h = state.dims.w, state.dims.h
    if was_active and (previous_w ~= w or previous_h ~= h) then timeline.suspend() end
    if w <= 0 or h <= 0 then return end
    local L = layout(w, h)
    local parts = {}
    -- Panels that open over the picture fade with their own amount.
    local layer = 1
    local function push(s)
        push_ass(parts, s, opacity * layer)
    end

    if not state.desktop then
    local header = state.meta.title ~= "" and state.meta.title or state.title
    -- Embedded: start right of the app's back button, centred on it.
    -- Otherwise (external mpv) the top-left margin as before.
    local head_x, head_y = L.margin, L.title_y
    if state.header_inset then
        head_x = math.max(L.margin, state.header_inset.x * w)
        head_y = math.max(0, state.header_inset.y * h - L.fs_title * 0.5)
    end
    local head_right = state.header_inset and state.header_inset.right and state.header_inset.right * w or w - 100 * L.s
    local header_clip = string.format("{\\clip(%g,0,%g,%g)}", head_x, math.max(head_x, head_right), h)
    push(header_clip .. text(L, head_x, head_y, header, L.fs_title, INK, 7, true))
    local sub_parts = {}
    if state.meta.subline ~= "" then sub_parts[#sub_parts + 1] = state.meta.subline end
    if state.peer_stats and state.peer_stats ~= "" then sub_parts[#sub_parts + 1] = state.peer_stats end
    if state.meta.provider ~= "" then sub_parts[#sub_parts + 1] = state.meta.provider end
    if #sub_parts > 0 then
        push(header_clip .. text(L, head_x, head_y + L.fs_title * 1.05, table.concat(sub_parts, "  ·  "),
            math.max(12, L.fs_title * 0.65), INK2, 7, false))
    end

    end
    local s = L.s
    local mx, my = pointer()
    local function hit(r) return mx ~= nil and inside(mx, my, r) end
    local rects = {}
    local function hover(id, on) return glide("hover/" .. id, on and 1 or 0, HOVER_S, now) end
    local function dip(id)
        if state.reduce_motion then return 1 end
        local down = state.press and state.press.id == id and now < state.press.until_time
        return 1 - 0.12 * glide("press/" .. id, down and 1 or 0, PRESS_S, now)
    end

    -- Keep the dock hit region for existing menu dismissal/input behavior;
    -- presentation is split into controls rather than one outlined slab.
    rects.dock = { x = L.dock_x, y = L.dock_y, w = L.dock_w, h = L.dock_h }

    local frame = { layout = L, opacity = opacity }
    local dur = state.duration or 0
    -- Reserve just the rail for direct manipulation.
    rects.seek = { x = L.seek_x - 10 * s, y = L.seek_cy - 18 * s, w = L.seek_w + 20 * s, h = 36 * s }
    if state.desktop then
        rects.seek = {x = L.seek_x, y = L.seek_cy - 13 * s, w = L.seek_w, h = 24 * s}
    end
    if state.desktop_locked or state.chapter_panel then rects.seek = nil end
    set_seek_mouse_area(state.visible and dur > 0 and rects.seek or nil)

    if not state.desktop then
    -- Left: volume. Centre, always in the same place: −5 s, play/pause, +5 s.
    local cy = L.btn_y + L.row_h / 2
    local bs = L.row_h
    -- The wash under a round control: hover and press share it.
    local function round_wash(r, amount, full, scale)
        if amount <= 0.01 then return end
        local radius = r.h * 0.42 * scale
        push(string.format("{\\an7\\pos(%g,%g)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
            r.x + r.w / 2 - radius, r.y + r.h / 2 - radius, INK, fade_alpha(full, amount), circle(radius)))
    end
    local function faded_text(str, fs, amount, x)
        if amount <= 0.01 then return end
        local line = text(L, x, cy, str, fs, INK, 5, true, false)
        push((line:gsub("\\1a&H00&", "\\1a&H" .. fade_alpha("00", amount) .. "&")))
    end
    -- A curved arrow with the step in it, pointing back (-1) or ahead (1). While
    -- seeking it opens and turns, and the step gives way to the total.
    local function skip_icon(id, r, dir)
        local feedback = state.seek_feedback
        local active = feedback and feedback.dir == dir and now < feedback.until_time
        if active then state.seek_amount[dir] = feedback end
        local shown = state.seek_amount[dir]
        local open = glide("seek/" .. id, active and 1 or 0, SEEK_OPEN_S, now)
        local scale = dip(id)
        round_wash(r, math.max(hover(id, hit(r)), open), "E4", scale)
        round_wash(r, open, "E8", scale)
        local cx = r.x + r.w / 2
        local radius = bs * (0.23 + 0.07 * open) * scale
        local head = -math.pi / 2 + dir * (active and seek_turn(feedback, now) or 0)
        local stroke = math.max(1.1 * s, bs * 0.029)
        local arc = arc_band(cx, cy, radius + stroke, radius - stroke, head - dir * 5.45, head)
        push(string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H00&\\p1}%s{\\p0}", INK, arc))
        local nx, ny = math.cos(head), math.sin(head)
        local tx, ty = -ny * dir, nx * dir
        local hx, hy = cx + radius * nx, cy + radius * ny
        local arrow = bs * 0.105
        push(poly({hx + tx * arrow, hy + ty * arrow,
                   hx - tx * arrow * 0.45 + nx * arrow, hy - ty * arrow * 0.45 + ny * arrow,
                   hx - tx * arrow * 0.45 - nx * arrow, hy - ty * arrow * 0.45 - ny * arrow}, INK, "00"))
        local total = shown and string.format("%.0f", shown.seconds) or "5"
        local function size(label) return math.min(bs * (0.24 + 0.05 * open), radius * 2 / (#label * 0.65 + 0.25)) end
        if total == "5" then
            faded_text("5", size("5"), 1, cx)
        else
            -- Each further press gives the new total a small settle.
            local tick = 1
            if active and not state.reduce_motion then
                tick = 0.86 + 0.14 * (1 - (1 - clamp((now - feedback.started) / PRESS_HOLD_S, 0, 1)) ^ 3)
            end
            faded_text("5", size("5"), 1 - open * 2, cx)
            faded_text(total, size(total) * tick, open * 2 - 1, cx)
        end
    end
    local mid = L.dock_x + bs / 2
    rects.play = { x = mid - bs / 2, y = L.btn_y, w = bs, h = bs }
    rects.back10 = { x = rects.play.x + bs + 4 * s, y = L.btn_y, w = bs, h = bs }
    rects.fwd10 = { x = rects.back10.x + bs, y = L.btn_y, w = bs, h = bs }
    -- Group 1: play, back, ahead.
    push(panel(L, rects.play.x, L.btn_y, rects.fwd10.x + bs - rects.play.x, bs, bs / 2, CANVAS, TINT))
    local play_dip = dip("play")
    round_wash(rects.play, hover("play", hit(rects.play)), "E4", play_dip)
    skip_icon("back10", rects.back10, -1)
    skip_icon("fwd10", rects.fwd10, 1)
    local pop = 1
    if state.toggled_at and not state.reduce_motion then
        local t = clamp((now - state.toggled_at) / TOGGLE_S, 0, 1)
        pop = 0.72 + 0.28 * (1 - (1 - t) ^ 3)
    end
    local glyph = bs * 0.45 * pop * play_dip
    if not state.pause then -- playing: pause bars; paused: play triangle
        push(draw_shape(mid - glyph * 0.4, cy - glyph * 0.5, glyph * 0.28, glyph, glyph * 0.1, INK, "00"))
        push(draw_shape(mid + glyph * 0.12, cy - glyph * 0.5, glyph * 0.28, glyph, glyph * 0.1, INK, "00"))
    else
        push(poly({ mid - glyph * 0.35, cy - glyph * 0.55, mid - glyph * 0.35, cy + glyph * 0.55,
            mid + glyph * 0.55, cy }, INK, "00"))
    end
    local defs = {
        { id = "cache", text = "Cache", active = state.cache_open },
        { id = "info", text = "Info", active = state.info_open },
        { id = "sub", text = "CC", active = sub_active(), cc = true },
        { id = "speed", text = string.format("%gx", state.speed or 1.0),
          active = math.abs((state.speed or 1.0) - 1.0) > 0.001 },
    }
    -- Group 4, from the right edge: menus.
    local gap = 10 * s
    local right = L.dock_x + L.dock_w
    local menus_x = right - 6 * s
    for _, def in ipairs(defs) do
        def.width = def.cc and bs or math.max(bs, #def.text * L.fs_btn * 0.6 + 28 * s)
        menus_x = menus_x - def.width - 2 * s
    end
    menus_x = menus_x - 4 * s
    push(panel(L, menus_x, L.btn_y, right - menus_x, bs, bs / 2, CANVAS, TINT))

    -- Group 3: volume. At rest the speaker and its number sit together. While
    -- the level changes, or the pointer is on it, they part and the level line
    -- grows between them; then they close again. The number never moves.
    local level = clamp(math.floor((state.volume or 100) + 0.5), 0, 130)
    local silent = state.muted or level == 0
    local line_w = (w >= 1180 * s and 92 or 56) * s
    local rest_w = 92 * s
    local open_w = rest_w + line_w + 14 * s
    local vol_right = menus_x - gap
    local reveal = volume_reveal(now)
    local function vol_rect(amount)
        local width = rest_w + (open_w - rest_w) * amount
        return { x = vol_right - width, y = L.btn_y, w = width, h = bs }
    end
    if hit(vol_rect(reveal)) or state.volume_drag then
        if state.volume_motion.target == 0 then show_volume() end
        state.volume_until = math.max(state.volume_until, now + 0.5)
    elseif now > state.volume_until then
        set_volume_target(now, 0)
    end
    reveal = volume_reveal(now)
    rects.vol = vol_rect(reveal)
    rects.mute = { x = rects.vol.x, y = L.btn_y, w = 44 * s, h = bs }
    -- The line's final place: only clickable once it is there.
    rects.vol_bar = { x = vol_right - 48 * s - 8 * s - line_w, y = L.btn_y, w = line_w, h = bs }
    push(panel(L, rects.vol.x, L.btn_y, rects.vol.w, bs, bs / 2, CANVAS, TINT))
    local mute_hover = hover("mute", hit(rects.mute))
    if mute_hover > 0.01 then
        push(draw_shape(rects.mute.x + 5 * s, L.btn_y + 7 * s, 36 * s, bs - 14 * s, (bs - 14 * s) / 2, INK,
            fade_alpha("E2", mute_hover)))
    end

    local vg = 18 * s * dip("mute")
    local vx, vy = rects.vol.x + 24 * s - vg / 2, cy - vg / 2
    local speaker = silent and LABEL or INK
    push(poly({ vx, vy + vg * 0.32, vx + vg * 0.22, vy + vg * 0.32, vx + vg * 0.56, vy + vg * 0.04,
        vx + vg * 0.56, vy + vg * 0.96, vx + vg * 0.22, vy + vg * 0.68, vx, vy + vg * 0.68 }, speaker, "00"))
    if silent then
        local t = 1.1 * s
        push(poly({ vx - 1 * s, vy + t, vx + t, vy - 1 * s, vx + vg * 1.15, vy + vg - t,
            vx + vg * 1.15 - t * 2, vy + vg + 1 * s }, ACCENT, "00"))
    else
        -- One, two or three waves follow the level.
        for wave = 1, (level < 34 and 1 or level < 67 and 2 or 3) do
            local r = vg * (0.12 + wave * 0.16)
            push(string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H00&\\p1}%s{\\p0}", INK,
                arc_band(vx + vg * 0.6, cy, r + 0.85 * s, r - 0.85 * s, -0.85, 0.85)))
        end
    end
    if reveal > 0.02 then
        local function fade(alpha) return fade_alpha(alpha, reveal) end
        -- Grows away from the number, in the space the speaker leaves.
        local shown = line_w * reveal
        local left = rects.vol_bar.x + line_w - shown
        local bar_h = (4 + 2 * hover("vol_bar", hit(rects.vol_bar) or state.volume_drag)) * s
        push(draw_shape(left, cy - bar_h / 2, shown, bar_h, bar_h / 2, INK, fade("B8")))
        if level > 0 then
            push(draw_shape(left, cy - bar_h / 2, math.max(bar_h, shown * math.min(level, 100) / 100), bar_h,
                bar_h / 2, level > 100 and ACCENT or INK, fade(state.muted and "90" or "00")))
        end
    end
    push(text(L, vol_right - 16 * s, cy, string.format("%d", level), L.fs_btn, silent and LABEL or INK, 6, true))

    -- Measure to the fully opened volume group so the clock stays put.
    frame.clock_x = rects.fwd10.x + bs + gap
    frame.clock_room = vol_right - open_w - gap - frame.clock_x

    -- Right: quiet text pills with ink selection, matching the native menus.
    local x = right - 6 * s
    for _, def in ipairs(defs) do
        local bw = def.width
        x = x - bw
        local r = { x = x, y = L.btn_y, w = bw, h = bs }
        local lit = hit(r) or state.menu == def.id or (def.cc and state.menu == "audio")
        local warm, pill_dip = hover(def.id, lit), dip(def.id)
        if warm > 0.01 then
            push(draw_shape(x, L.btn_y + 7 * s, bw, bs - 14 * s, (bs - 14 * s) / 2, INK, fade_alpha("E2", warm)))
        end
        local color = (def.active or lit) and INK or LABEL
        if def.cc then
            -- Caption state uses an ink capsule, rather than a red box.
            local cw, ch = 34 * s * pill_dip, 24 * s * pill_dip
            local on = glide("on/" .. def.id, def.active and 1 or 0, HOVER_S, now)
            local ccx, ccy = x + bw / 2 - cw / 2, cy - ch / 2
            push(draw_shape(ccx, ccy, cw, ch, ch / 2, INK, fade_alpha("00", 0.106 + 0.894 * on)))
            push(text(L, x + bw / 2, cy, "CC", 14 * s * pill_dip, on > 0.5 and CANVAS or INK, 5, true, false))
        else
            push(text(L, x + bw / 2, cy, def.text, L.fs_btn * pill_dip, color, 5, true))
        end
        rects[def.id] = r
        x = x - 2 * s
    end

    -- Both track actions share a single target, including for an older host.
    rects.audio = rects.sub
    end

    -- Rows shared by the panels above the dock: quiet label, value on the right.
    local panel_right = L.dock_x + L.dock_w
    local function panel_rows(x, y, width, rows)
        for _, row in ipairs(rows) do
            push(text(L, x, y + 15 * s, row[1], L.fs_time, LABEL, 4, false, false))
            push(text(L, x + width, y + 15 * s, row[2], L.fs_time, INK, 6, true, false))
            y = y + 30 * s
        end
        return y
    end

    -- Buffer: how much is ready, and a runway from now where one mark is one
    -- slice of time.
    local cache_amount = glide("panel/cache", state.cache_open and 1 or 0, PANEL_S, now)
    if cache_amount > 0.01 then
        local b = buffer_reading()
        local pw, inset = 340 * s, 20 * s
        local coverage = state.scene_coverage
        local ph = (142 + (coverage and 54 or 0)) * s + (#b.rows > 0 and (#b.rows * 30 + 12) * s or 0)
        local px = panel_right - pw
        local py = L.dock_y - 14 * s - ph + (state.reduce_motion and 0 or 10 * s * (1 - cache_amount))
        layer = cache_amount
        push(panel(L, px, py, pw, ph, 20 * s, CANVAS, "1C"))
        local left, width = px + inset, pw - inset * 2
        local big = b.complete and "All of it" or b.ahead and fmt_time(b.ahead) or "No reading yet"
        push(text(L, left - 1 * s, py + 40 * s, big, 34 * s, INK, 4, true, false))
        local status, tone = "", LABEL
        if b.waiting then status, tone = "Buffering", ACCENT
        elseif b.complete then status = ""
        elseif b.full then status = "Full"
        elseif b.rate and b.rate >= 12500 then status = "Filling" end
        push(text(L, left, py + 68 * s, b.complete and "ready to play" or b.ahead and "ready ahead" or "Waiting for the player", L.fs_time, LABEL, 4, false, false))
        if status ~= "" then push(text(L, left + width, py + 40 * s, status, L.fs_time, tone, 6, true, false)) end

        local marks, mark_gap = 40, 3 * s
        local mark_w = (width - mark_gap * (marks - 1)) / marks
        local filled = b.complete and marks or glide("runway", math.floor((b.ahead or 0) / b.span * marks * 20 + 0.5) / 20, 0.28, now)
        local mark_h, mark_y = 18 * s, py + 88 * s
        for i = 1, marks do
            local part = clamp(filled - (i - 1), 0, 1)
            push(draw_shape(left + (i - 1) * (mark_w + mark_gap), mark_y, mark_w, mark_h, mark_w / 2, INK,
                fade_alpha("00", 0.16 + 0.84 * part)))
        end
        push(text(L, left, mark_y + mark_h + 15 * s, "now", 12 * s, LABEL, 4, false, false))
        local minutes = b.span / 60
        local far = b.complete and fmt_time(state.duration)
            or minutes >= 60 and string.format("+%g h", minutes / 60) or string.format("+%g min", minutes)
        push(text(L, left + width, mark_y + mark_h + 15 * s, far, 12 * s, LABEL, 6, false, false))
        if #b.rows > 0 then panel_rows(left, py + 138 * s, width, b.rows) end
        if coverage then
            local top = py + ph - 58 * s
            local complete = coverage.done == coverage.total
            local idle = state.scene_build_paused and coverage.done == 0
            local label = idle and "Previews on demand" or string.format("Previews   %d / %d", coverage.done, coverage.total)
            push(draw_shape(left, top - 6 * s, width, s, 0, INK, "D8"))
            push(text(L, left, top + 11 * s, label, 13 * s, INK, 4, true, false))
            local detail = coverage.small and "720p" or "Original"
            push(text(L, left, top + 32 * s, idle and "Preparing uses extra data" or detail .. "   ·   " .. fmt_bytes(coverage.bytes), 12 * s, LABEL, 4, false, false))
            local action = complete and "Ready" or idle and "Prepare" or state.scene_build_paused and "Resume" or "Pause"
            local r = {x = left + width - 78 * s, y = top + 4 * s, w = 78 * s, h = 32 * s}
            if not complete then
                push(draw_shape(r.x, r.y, r.w, r.h, r.h / 2, INK, hit(r) and "BC" or "DE"))
                if state.cache_open then rects.preview_toggle = r end
            end
            push(text(L, r.x + r.w / 2, r.y + r.h / 2, action, 13 * s, INK, 5, true, false))
        end
        layer = 1
        if state.cache_open then rects.cache_panel = { x = px, y = py, w = pw, h = ph } end
    end
    state.menu_rects = {}
    state.menu_panel = nil
    if state.menu and not state.native_menu then
        draw_menu(L, push, state.menu == "speed" and rects.speed or nil, mx, my)
    end
    local seg = active_skip()
    if not state.desktop and seg and not (state.next_shown and not state.next_dismissed) then
        local pill_w = 200 * L.s
        local pill_h = 46 * L.s
        local px = w - L.margin - pill_w
        local py = L.row_y - 26 * L.s - pill_h
        push(panel(L, px, py, pill_w, pill_h, pill_h / 2, CANVAS, "70"))
        push(string.format(
            "{\\an5\\pos(%g,%g)\\bord1\\shad0\\1c&H%s&\\3c&H000000&\\3a&H60&\\fs%g\\b1}Skip %s",
            px + pill_w / 2, py + pill_h / 2, WHITE, pill_h * 0.4, ass_escape(seg.label)))
        local remaining = clamp((seg.end_t - (state.time_pos or 0)) / math.max(seg.end_t - seg.start_t, 1), 0, 1)
        push(draw_shape(px + 12 * L.s, py + pill_h - 8 * L.s, (pill_w - 24 * L.s) * remaining, 3 * L.s, 1.5 * L.s, WHITE, "40"))
        rects.skip = { x = px, y = py, w = pill_w, h = pill_h }
    end

    -- This is the only panel allowed to place a bitmap over the right end.
    local asking = chrome_motion.still_visible()
    local card_on = card_visible() or asking
    local card_amount = glide("next/card", card_on and 1 or 0, PANEL_S, now)
    local still_at = nil
    if card_amount > 0.01 and state.next then
        local pad = 12 * s
        local desktop = state.desktop and not asking and L.dock_w >= 448 * s
        local sw, sh = (desktop and 115 or 160) * s, (desktop and 65 or 90) * s
        local bh = 32 * s
        local content_h = (desktop and 66 or 100) * s
        local ph = pad + content_h + pad
        local right = L.seek_x + L.seek_w
        local want_w, want_h = math.floor(sw + 0.5), math.floor(sh + 0.5)
        local want = string.format("%dx%d|%s", want_w, want_h, state.next.session)
        if card_on and state.next_still_want ~= want then
            state.next_still_want = want
            mp.set_property("user-data/fastio-next-still", want)
        end
        -- A cache miss leaves a compact action card, without an empty tile.
        local still = state.next.still
        local has_art = still and still.w == want_w and still.h == want_h
        -- Asking adds Exit beside Play now; the card widens like Nuvio's prompt.
        local pw = ((has_art and 384 or 210) + (asking and 72 or 0)) * s
        if desktop then pw = (has_art and 432 or 317) * s end
        local px = right - pw
        local py = L.seek_cy - (desktop and 57 or 22) * s - ph + (state.reduce_motion and 0 or 10 * s * (1 - card_amount))
        layer = card_amount
        push(panel(L, px, py, pw, ph, 18 * s, CANVAS, "24"))
        local sx, sy = px + pad, py + pad + (content_h - sh) / 2
        if has_art then still_at = { x = sx, y = sy, w = sw, h = sh } end
        local tx = has_art and (sx + sw + 14 * s) or sx
        local close_d = 26 * s
        local tw = right - pad - tx - (desktop and 93 * s or 0)
        local text_y = py + pad
        local code = state.next.code:gsub("^(S%d+)(E%d+)$", "%1 %2")
        local meta = asking and "Are you still watching?" or ("Up next" .. (code ~= "" and (" · " .. code) or ""))
        local function clipped_line(y, value, size, color, bold, inset)
            local clip = string.format("{\\clip(%g,%g,%g,%g)}", tx, py, right - pad - inset, py + ph)
            push(clip .. text(L, tx, y, value, size, color, 7, bold, false))
        end
        if desktop then
            clipped_line(text_y + 1 * s, "Next episode", 13 * s, LABEL, true, close_d)
        else
            clipped_line(text_y + 2 * s, meta, 13 * s, LABEL, false, asking and 0 or close_d)
        end
        local fs_title = 16 * s
        local per_line = math.max(4, math.floor(tw / (fs_title * 0.47)))
        local letters = {}
        for c in (state.next.title or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do letters[#letters + 1] = c end
        local function line_from(first, last_line)
            if first > #letters then return nil, first end
            local stop = math.min(#letters, first + per_line - 1)
            if stop < #letters then
                local space = nil
                for i = stop + 1, first + 1, -1 do if letters[i] == " " then space = i; break end end
                if last_line then
                    stop = math.min(#letters, first + per_line - 2)
                    return table.concat(letters, "", first, stop):gsub("%s+$", "") .. "…", #letters + 1
                end
                if space and space > first then stop = space - 1 end
            end
            local next_first = stop + 1
            while letters[next_first] == " " do next_first = next_first + 1 end
            return table.concat(letters, "", first, stop), next_first
        end
        local one, after = line_from(1, false)
        local two = nil
        if after <= #letters then two = line_from(after, true) end
        local title_y = text_y + 22 * s
        if desktop then
            local heading = (code ~= "" and (code .. "  •  ") or "") .. (state.next.title or "")
            clipped_line(title_y, heading, fs_title, INK, true, 88 * s)
        else
            if one then clipped_line(title_y, one, fs_title, INK, true, 0) end
            if two then clipped_line(title_y + fs_title * 1.3, two, fs_title, INK, true, 0) end
        end
        -- Dismiss, top right. While asking, Exit below replaces it.
        local close = { x = right - pad - close_d + 6 * s, y = py + pad - 6 * s, w = close_d, h = close_d }
        if desktop then close.y = py + 1 * s end
        local close_warm = glide("next/close", (not asking and hit(close)) and 1 or 0, HOVER_S, now)
        if asking then close = nil end
        if close and close_warm > 0.01 then
            push(string.format("{\\an7\\pos(%g,%g)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
                close.x, close.y, INK, fade_alpha("E0", close_warm), circle(close_d / 2)))
        end
        local arm = 4 * s
        if close then
            push(string.format("{\\an7\\pos(%g,%g)\\bord%g\\shad0\\3c&H%s&\\1a&HFF&\\p1}m 0 0 l %g %g m %g 0 l 0 %g{\\p0}",
                close.x + close_d / 2 - arm, close.y + close_d / 2 - arm, 0.9 * s, close_warm > 0.5 and INK or LABEL,
                arm * 2, arm * 2, arm * 2, arm * 2))
        end
        -- Reserve the bottom row for Play now, with room above for two title lines.
        -- The countdown fill clips to the pill.
        local counting = CONFIG.autoplay_next and not asking and not state.next.ask
        local waited = state.next_waited
        local progress = waited
        if state.next_running and next_counting() and not state.reduce_motion then
            progress = progress + clamp(now - state.next_tick_at, 0, 0.2)
        end
        local done = counting and clamp(progress / NEXT_COUNTDOWN_S, 0, 1) or 1
        local left = math.max(1, math.ceil(NEXT_COUNTDOWN_S - waited))
        local label = counting and string.format("Play now  %d", left) or "Play now"
        local fs_pill, glyph = 15 * s, 8 * s
        local lw = #label * 0.43 * fs_pill
        local play = { x = tx, y = text_y + content_h - bh, w = 14 * s + glyph + 8 * s + lw + 14 * s, h = bh }
        if desktop then
            label = "Play"
            play = { x = right - 86 * s, y = py + (ph - bh) / 2, w = 74 * s, h = bh }
            local status = counting and string.format("Playing in %d s", left) or "Play next"
            clipped_line(text_y + 44 * s, status, 13 * s, LABEL, false, 88 * s)
        end
        local play_warm = glide("next/play", hit(play) and 1 or 0, HOVER_S, now)
        push(draw_shape(play.x, play.y, play.w, bh, bh / 2, INK, fade_alpha("00", 0.77 + 0.1 * play_warm)))
        if done > 0 then
            push(string.format("{\\an7\\pos(%g,%g)\\clip(%d,%d,%d,%d)\\bord0\\shad0\\1c&H%s&\\1a&H00&\\p1}%s{\\p0}",
                play.x, play.y, math.floor(play.x), math.floor(play.y), math.ceil(play.x + play.w * done), math.ceil(play.y + bh),
                INK, rounded_rect(play.w, bh, bh / 2)))
        end
        local gx = play.x + 14 * s
        push(poly({ gx, play.y + bh / 2 - glyph * 0.6, gx + glyph, play.y + bh / 2, gx, play.y + bh / 2 + glyph * 0.6 }, CANVAS, "00"))
        push(text(L, gx + glyph + 8 * s, play.y + bh / 2, label, fs_pill, CANVAS, 4, true, false))
        -- Exit hugs its label beside Play now. Its quiet fill is the minute
        -- running out, the same grammar as the Play now countdown.
        local exit = nil
        if asking then
            local secs = state.still.seconds
            local remain = clamp(state.still.deadline - now, 0, secs)
            local exit_label = string.format("Exit  %d", math.max(0, math.ceil(remain)))
            local ew = 16 * s + #exit_label * 0.43 * fs_pill + 16 * s
            exit = { x = play.x + play.w + 8 * s, y = play.y, w = ew, h = bh }
            local exit_warm = glide("next/exit", hit(exit) and 1 or 0, HOVER_S, now)
            push(draw_shape(exit.x, exit.y, ew, bh, bh / 2, INK, fade_alpha("E6", 0.4 + 0.6 * exit_warm)))
            local spent = clamp(1 - remain / secs, 0, 1)
            if spent > 0 then
                push(string.format("{\\an7\\pos(%g,%g)\\clip(%d,%d,%d,%d)\\bord0\\shad0\\1c&H%s&\\1a&HCC&\\p1}%s{\\p0}",
                    exit.x, exit.y, math.floor(exit.x), math.floor(exit.y), math.ceil(exit.x + ew * spent), math.ceil(exit.y + bh),
                    INK, rounded_rect(ew, bh, bh / 2)))
            end
            push(text(L, exit.x + 16 * s, exit.y + bh / 2, exit_label, fs_pill, INK, 4, true, false))
        end
        layer = 1
        if card_on then
            rects.nextPlay, rects.nextDismiss = play, close
            rects.nextExit = exit
            rects.nextStill = still_at
            rects.next_card = { x = px, y = py, w = pw, h = ph }
        end
    end
    -- The still is a bitmap above the OSD; show it only with the card fully up.
    local still_key = nil
    if still_at and card_on and card_amount > 0.98 and opacity > 0.98 then
        local st = state.next.still
        still_key = string.format("%s|%d|%d|%d|%d", st.path, still_at.x, still_at.y, still_at.w, still_at.h)
        if still_key ~= state.next_still_key then
            mp.commandv("overlay-add", NEXT_STILL_ID, math.floor(still_at.x + 0.5), math.floor(still_at.y + 0.5),
                st.path, 0, "bgra", st.w, st.h, st.w * 4)
        end
    else
        drop_next_still()
    end
    if still_key then state.next_still_key = still_key end

    local info_amount = glide("panel/info", state.info_open and 1 or 0, PANEL_S, now)
    if info_amount > 0.01 then
        local rows = stream_info_rows()
        local pw, inset = 340 * s, 20 * s
        local ph = (#rows * 30 + 54) * s
        local px = panel_right - pw
        local py = L.dock_y - 14 * s - ph + (state.reduce_motion and 0 or 10 * s * (1 - info_amount))
        layer = info_amount
        if state.desktop then
            -- Keep the middle of the film readable. Source, picture and
            -- audio are populated only from the currently decoded stream.
            push(draw_shape(0, 0, w, h, 0, "000000", "50"))
            local groups = { { "SOURCE" }, { "VIDEO" }, { "AUDIO & SUBTITLES" } }
            for _, row in ipairs(rows) do
                local index = (row[1] == "Source" or row[1] == "Container") and 1
                    or (row[1] == "Audio" or row[1] == "Subtitles") and 3 or 2
                local group = groups[index]
                group[#group+1] = row
            end
            local unit = math.min(s, h / 300, w / 420)
            px, pw, ph = 44 * unit, math.min(w - 88 * unit, 600 * unit), 0
            for _, group in ipairs(groups) do if #group > 1 then ph = ph + 68 * unit end end
            py = h - 30 * unit - ph
            local y = py
            for _, group in ipairs(groups) do
                if #group > 1 then
                    push(text(L, px, y, group[1], 12 * unit, LABEL, 7, true, false))
                    local x, available = px, pw / (#group - 1)
                    for i = 2, #group do
                        local clip = string.format("{\\clip(%g,%g,%g,%g)}", x, y, x+available-6*unit, y+66*unit)
                        push(clip .. text(L, x, y+19*unit, group[i][1], 12*unit, LABEL, 7, false, false))
                        push(clip .. text(L, x, y+35*unit, group[i][2], 16*unit, INK, 7, true, false))
                        x = x + available
                    end
                    y = y + 68 * unit
                end
            end
        else
            push(panel(L, px, py, pw, ph, 20 * s, CANVAS, "1C"))
            push(text(L, px + inset, py + 26 * s, "This stream", 16 * s, INK, 4, true, false))
            panel_rows(px + inset, py + 44 * s, pw - inset * 2, rows)
        end
        layer = 1
        if state.info_open then rects.info_panel = { x = px, y = py, w = pw, h = ph } end
    end

    if state.server_status then
        local failed = state.server_status ~= "switching"
        local label = failed and state.server_status or "Switching server…"
        push(string.format(
            "{\\an5\\pos(%g,%g)\\bord2\\shad0\\1c&H%s&\\fs%g\\b1}%s",
            w / 2, h * 0.42, WHITE, 26 * L.s, ass_escape(label)))
        if failed then
            local retry = state.recovery_kind == "retryable"
            local bw, bh, gap = math.min(190 * L.s, (w - 36 * L.s) / 2), 42 * L.s, 8 * L.s
            local x = w / 2 - (retry and (2 * bw + gap) or bw) / 2
            local y = h * 0.42 + 27 * L.s
            if retry then
                push(draw_shape(x, y, bw, bh, bh / 2, INK, "04"))
                push(chip_label(x, y, bw, bh, "Retry here", CANVAS, "00"))
                rects.retry = { x = x, y = y, w = bw, h = bh }
                x = x + bw + gap
            end
            push(draw_shape(x, y, bw, bh, bh / 2, CANVAS, "20"))
            push(chip_label(x, y, bw, bh, "Try another source", INK, "00"))
            rects.source = { x = x, y = y, w = bw, h = bh }
        end
    elseif state.loading and not state.first_frame and CONFIG.loading and not state.desktop then
        push(string.format(
            "{\\an5\\pos(%g,%g)\\bord2\\shad0\\1c&H%s&\\3c&H000000&\\3a&H40&\\fs%g\\b1}Loading…",
            w / 2, h * 0.46, WHITE, 26 * L.s))
    end
    -- Buffering draws its own animated ring (see "buffering ring").

    if state.toast and mp.get_time() < state.toast.expires then
        local toast_w = 220 * L.s
        local toast_h = 44 * L.s
        local tx = w / 2 - toast_w / 2
        local ty = L.row_y - 34 * L.s - toast_h
        push(draw_shape(tx, ty, toast_w, toast_h, toast_h / 2, CANVAS, "2A"))
        push(string.format(
            "{\\an5\\pos(%g,%g)\\bord1\\shad0\\1c&H%s&\\1a&H10&\\fs%g}Skipped %s",
            tx + toast_w * 0.4, ty + toast_h / 2, WHITE, toast_h * 0.34, ass_escape(state.toast.label)))
        push(string.format(
            "{\\an5\\pos(%g,%g)\\bord1\\shad0\\1c&H%s&\\fs%g\\b1}Undo",
            tx + toast_w * 0.82, ty + toast_h / 2, ACCENT, toast_h * 0.34))
        rects.undo = { x = tx + toast_w * 0.64, y = ty, w = toast_w * 0.34, h = toast_h }
    end

    if state.visible then lift_subs(L) end
    state.rects = rects
    state.seek.x, state.seek.w = L.seek_x, L.seek_w

    frame.controls = table.concat(parts, "\n")
    timeline.frame = frame
    timeline.update(mx, my)
end

local function hide()
    state.cache_open = false
    state.visible = false
    lift_subs(nil)
    render()
end

local function activity()
    state.last_activity = mp.get_time()
    if not state.visible then
        state.visible = true
        render()
    end
end

local function tick()
    maybe_auto_skip()
    show_up_next()
    chrome_motion.send_skip()
    if state.toast and mp.get_time() >= state.toast.expires then state.toast = nil end
    if not state.visible then
        if state.pause or state.menu or state.info_open or state.server_status then activity() end
        chrome_motion.refresh_dock_timer()
        return
    end
    local now = mp.get_time()
    if not state.pause and not state.menu and not state.info_open and not (state.desktop and state.cache_open)
        and not state.server_status and not state.seek_preview
        and not state.held_seek and not (state.next_shown and not state.next_dismissed)
        and not state.still
        and not state.chapter_panel and not state.hold_original
        and (state.desktop or not active_skip())
        -- Keep a deliberate hover alive even if a slow request outlasts
        -- the idle delay. Leaving the rail still clears and cancels it.
        and not scene.point
        and (now - state.last_activity) > HIDE_DELAY then
        hide()
        return
    end
    render()
end

-- A scrub owns the thumb until mpv has a decoded frame at its target. The
-- time-pos property alone can jump there provisionally, then return to the
-- old frame while the source is still waiting for bytes.
local relative_pending = 0
local last_seek_event = -math.huge
local flush_relative
local relative_delay = 0.135
-- Relative presses and a committed drag are mutually exclusive. Only
-- wake for a real deadline. Position, restart and buffering changes
-- already notify us while a seek is in flight.
local seek_timer
local function schedule_seek(delay, callback)
    if seek_timer then seek_timer:kill(); seek_timer = nil end
    if callback then seek_timer = mp.add_timeout(delay, callback) end
end

-- New media must not inherit resident paths, a queued read, a drag or a
-- keyboard deadline, including when mpv loads a file without fastio-reset.
local function reset_timeline()
    timeline.suspend()
    scene.recent, state.chapters = {}, nil
    relative_pending, last_seek_event, state.relative_landing = 0, -math.huge, nil
    schedule_seek()
    state.held_seek, state.seek_preview, state.volume_drag = nil, nil, false
end

local function update_held_seek(restarted)
    local held = state.held_seek
    if not held then return end
    local position = state.time_pos
    if restarted then
        position = mp.get_property_number("time-pos") or position
        if position then state.time_pos = position end
        if position and math.abs(position - held.target) <= 1 then held.restarted = true end
    end
    if not position or state.seeking or state.buffering_since then return end
    local error_s = position - held.target
    -- A no-op seek can complete without a restart. Releasing after the
    -- grace period is safe only if the clock itself has reached the target.
    if not held.restarted and mp.get_time() < held.expires then return end
    if (error_s >= 0 and error_s <= 1) or (state.pause and math.abs(error_s) < 0.15) then
        state.held_seek = nil
        schedule_seek()
        if state.visible then render() end
    end
end

-- Seeking with the dock hidden shows that one button and nothing else, exactly
-- where the dock keeps it, for as long as the presses last. It has its own
-- overlay and timer, so the dock stays away.
local bezel = { overlay = nil, timer = nil, shown = 0, last = 0, feedback = nil, IN_S = 0.16, OUT_S = 0.22 }

function bezel.close()
    bezel.shown, bezel.feedback = 0, nil
    if bezel.overlay then bezel.overlay:remove() end
    if bezel.timer then bezel.timer:kill() end
end

function bezel.step()
    local now, f = mp.get_time(), bezel.feedback
    if not f then return bezel.close() end
    local dt = math.min(0.1, math.max(0, now - bezel.last))
    bezel.last = now
    -- The dock shows the same thing once it is up.
    local wanted = now < f.until_time and not state.visible
    bezel.shown = wanted and math.min(1, bezel.shown + dt / bezel.IN_S) or math.max(0, bezel.shown - dt / bezel.OUT_S)
    if bezel.shown <= 0 and not wanted then return bezel.close() end
    local w, h = mp.get_osd_size()
    if not w or w <= 0 or h <= 0 then return end
    local L = layout(w, h)
    local s, bs = L.s, L.row_h
    local ease = 1 - (1 - bezel.shown) ^ 3
    local scale = state.reduce_motion and 1 or 0.92 + 0.08 * ease
    -- Second and third places in the dock's first group: back, ahead.
    local cx = L.dock_x + bs * (f.dir < 0 and 1.5 or 2.5) + 4 * s
    local cy = L.btn_y + bs / 2
    local parts = {}
    local function push(line)
        line = line:gsub("\\([1-4])a&H(%x+)&", function(channel, value)
            return "\\" .. channel .. "a&H" .. fade_alpha(value, ease) .. "&"
        end)
        parts[#parts + 1] = line
    end
    local disc = bs / 2 * scale
    push(string.format("{\\an7\\pos(%g,%g)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
        cx - disc, cy - disc, CANVAS, TINT, circle(disc)))
    local radius, stroke, arrow = bs * 0.3 * scale, math.max(1.1 * s, bs * 0.029), bs * 0.105 * scale
    local head = -math.pi / 2 + f.dir * seek_turn(f, now)
    push(string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H00&\\p1}%s{\\p0}", INK,
        arc_band(cx, cy, radius + stroke, radius - stroke, head - f.dir * 5.45, head)))
    local nx, ny = math.cos(head), math.sin(head)
    local tx, ty = -ny * f.dir, nx * f.dir
    local hx, hy = cx + radius * nx, cy + radius * ny
    push(poly({ hx + tx * arrow, hy + ty * arrow,
        hx - tx * arrow * 0.45 + nx * arrow, hy - ty * arrow * 0.45 + ny * arrow,
        hx - tx * arrow * 0.45 - nx * arrow, hy - ty * arrow * 0.45 - ny * arrow }, INK, "00"))
    local tick = 1
    if not state.reduce_motion then
        tick = 0.86 + 0.14 * (1 - (1 - clamp((now - f.started) / PRESS_HOLD_S, 0, 1)) ^ 3)
    end
    local label = string.format("%s%.0f", f.dir < 0 and "−" or "+", f.seconds)
    local letters = #label - (f.dir < 0 and 2 or 0)
    local size = math.min(bs * 0.27, radius * 2 / (letters * 0.65 + 0.25)) * tick
    push(text(L, cx, cy, label, size, INK, 5, true, false))
    bezel.overlay = bezel.overlay or mp.create_osd_overlay("ass-events")
    bezel.overlay.res_x, bezel.overlay.res_y = w, h
    bezel.overlay.z = 995
    bezel.overlay.data = table.concat(parts, "\n")
    bezel.overlay:update()
end

function bezel.show(feedback)
    if state.pip then return end
    bezel.feedback = feedback
    if not bezel.timer then
        bezel.timer = mp.add_periodic_timer(1 / 60, bezel.step)
        bezel.timer:kill()
    end
    if not bezel.timer:is_enabled() then
        bezel.last = mp.get_time()
        bezel.timer:resume()
    end
    bezel.step()
end

local function queue_relative(delta)
    if drag_active then return end
    timeline.suspend()
    state.held_seek = nil
    local now = mp.get_time()
    if relative_pending ~= 0 and now - last_seek_event >= relative_delay then flush_relative() end
    local isolated = relative_pending == 0 and now - last_seek_event >= relative_delay
    -- Until time-pos catches up, repeat feedback starts at the command
    -- already sent. Only the unsent delta belongs in the trailing seek.
    if isolated then state.relative_landing = nil end
    local base = state.relative_landing or state.time_pos or 0
    local before = base + relative_pending
    local target = clamp(before + delta, 0, state.duration or math.huge)
    relative_pending = target - base
    last_seek_event = now
    state.seek_preview = target ~= state.time_pos and target or nil
    if isolated and relative_pending ~= 0 then
        flush_relative(true)
    else
        schedule_seek(relative_delay, relative_pending ~= 0 and flush_relative or nil)
    end
    local dir = delta < 0 and -1 or 1
    local previous = state.seek_feedback
    local seconds = math.abs(target - before)
    if previous and previous.dir == dir and previous.until_time > last_seek_event then
        seconds = seconds + previous.seconds
    end
    local angle, velocity = 0, 0
    if previous and previous.dir == dir then angle, velocity = seek_turn(previous, last_seek_event) end
    state.seek_feedback = { dir = dir, seconds = seconds, started = last_seek_event,
        angle = angle, impulse = 20 * angle + math.min(70, velocity + 52),
        until_time = last_seek_event + SEEK_FEEDBACK_S }
    if not state.visible then
        bezel.show(state.seek_feedback)
        return
    end
    if chrome_motion.timer and not state.reduce_motion then chrome_motion.timer:resume() end
    activity()
    render()
end

flush_relative = function(immediate)
    if relative_pending == 0 then return end
    local now = mp.get_time()
    local remaining = last_seek_event + relative_delay - now
    if not immediate and remaining > 0.000001 then schedule_seek(remaining, flush_relative); return end
    schedule_seek()
    local origin = state.relative_landing or mp.get_property_number("time-pos") or state.time_pos or 0
    local intended = clamp(origin + relative_pending, 0, state.duration or math.huge)
    -- mpv reports this seek back; with the dock hidden it must stay hidden.
    if not state.visible then state.quiet_until = now + 3 end
    timeline.suspend()
    local _, err = mp.commandv("seek", string.format("%.3f", relative_pending), "relative+exact")
    if not err then party_input(intended) end
    relative_pending = 0
    state.relative_landing = immediate and not err and intended or nil
    state.seek_preview = state.desktop and state.relative_landing or nil
    if not immediate then render() end
end

local function queue_drag(x)
    if (state.duration or 0) <= 0 or not state.rects or not state.rects.seek then return end
    relative_pending, state.held_seek, last_seek_event, state.relative_landing = 0, nil, -math.huge, nil
    schedule_seek()
    drag_active, state.preview_blocked = true, false
    state.seek_preview = drag_time(x)
    state.visible, state.last_activity = true, mp.get_time()
    render()
end

-- Read the release itself. Neither a pending hover redraw nor a missing last
-- mouse-move event should alter the one exact seek made by this gesture.
local function commit_drag(canceled, x)
    if not drag_active then return end
    local target = x and drag_time(x) or state.seek_preview
    if target and not canceled then
        state.held_seek = { target = target, expires = mp.get_time() + 3 }
        local _, err = seek_absolute(target)
        if err then
            state.held_seek = nil
        else
            schedule_seek(3, function() update_held_seek(false) end)
            party_input(target)
        end
    else
        timeline.suspend()
    end
    render()
end

-- Dragging the level sets it directly; it never seeks.
local function set_volume_at(x)
    local bar = state.rects and state.rects.vol_bar
    if not bar then return end
    mp.set_property_number("volume", math.floor(clamp((x - bar.x) / math.max(bar.w, 1), 0, 1) * 100 + 0.5))
    if mp.get_property_native("mute") then mp.set_property_native("mute", false) end
    activity()
    render()
end

local function on_click(pressed)
    activity()
    if state.desktop_locked then return end
    local rects = state.rects
    local x, y = pointer()
    if not rects or not x then
        toggle_pause()
        render()
        return
    end
    if state.menu then
        for _, r in ipairs(state.menu_rects or {}) do
            if inside(x, y, r) then
                -- Tabs and the size/style/sync buttons keep the menu open.
                if r.action then r.action() else apply_menu_choice(state.menu, r.id) end
                render()
                return
            end
        end
        if state.menu_panel and inside(x, y, state.menu_panel) then return end
        close_menu()
        render()
        return
    end
    if rects.info and inside(x, y, rects.info) then
        press("info")
        state.info_open = not state.info_open
        state.cache_open = false
        render()
        return
    end
    if rects.cache and inside(x, y, rects.cache) then
        press("cache")
        state.cache_open = not state.cache_open
        state.info_open = false
        render()
        return
    end
    if state.cache_open and rects.preview_toggle and inside(x, y, rects.preview_toggle) then
        state.scene_build_paused = not state.scene_build_paused
        mp.set_property("user-data/fastio-build-paused", state.scene_build_paused and "yes" or "no")
        render()
        return
    end
    if state.cache_open and rects.cache_panel and inside(x, y, rects.cache_panel) then return end
    if state.desktop and state.cache_open then state.cache_open = false; render(); return end
    if rects.retry and inside(x, y, rects.retry) then
        state.retry_number = state.retry_number + 1
        mp.set_property("user-data/fastio-source", "retry-" .. state.retry_number)
        return
    end
    if rects.source and inside(x, y, rects.source) then
        mp.set_property("user-data/fastio-source", "another")
        return
    end
    if state.info_open then
        if rects.info_panel and inside(x, y, rects.info_panel) then return end
        state.info_open = false
        if state.desktop then render(); return end
    end
    if rects.undo and inside(x, y, rects.undo) then
        seek_absolute(state.toast.start_t)
        state.toast = nil
        state.auto_done = {}
        render()
        return
    end
    if inside(x, y, rects.nextPlay) or inside(x, y, rects.nextStill) then
        state.next_dismissed, state.still = true, nil
        mp.set_property("user-data/fastio-next", "play|" .. state.next.session)
        render()
        return
    elseif rects.nextExit and inside(x, y, rects.nextExit) then
        state.next_dismissed, state.still = true, nil
        mp.set_property("user-data/fastio-next", "exit|" .. state.next.session)
        render()
        return
    elseif rects.nextDismiss and inside(x, y, rects.nextDismiss) then
        state.next_dismissed = true
        mp.set_property("user-data/fastio-next", "dismiss|" .. state.next.session)
        render()
        return
    elseif inside(x, y, rects.next_card) then
        return
    elseif rects.skip and inside(x, y, rects.skip) then
        local seg = active_skip()
        if seg then
            seek_absolute(seg.end_t)
        end
    elseif inside(x, y, rects.seek) and (state.duration or 0) > 0 then
        state.auto_done = {}
        state.toast = nil
        return queue_drag(x)
    elseif inside(x, y, rects.speed) then
        press("speed")
        toggle_menu("speed")
    elseif inside(x, y, rects.sub) then
        press("sub")
        toggle_menu("tracks")
    elseif rects.mute and inside(x, y, rects.mute) then
        press("mute")
        mp.commandv("cycle", "mute")
    elseif inside(x, y, rects.vol) then
        if inside(x, y, rects.vol_bar) and volume_reveal(mp.get_time()) > 0.9 then
            state.volume_drag = true
            set_volume_at(x)
        end
    elseif inside(x, y, rects.back10) then
        press("back10")
        queue_relative(-SEEK_STEP)
    elseif inside(x, y, rects.fwd10) then
        press("fwd10")
        queue_relative(SEEK_STEP)
    elseif inside(x, y, rects.play) then
        press("play")
        toggle_pause()
    elseif inside(x, y, rects.dock) then
        -- Clicks on the dock's empty space do nothing.
    elseif pressed and state.desktop and state.desktop.hold > 0 and not state.pause and state.first_frame and not state.pip then
        chrome_motion.release_hold(true)
        state.hold_wait = mp.add_timeout(0.5, function()
            state.hold_wait = nil
            if state.pause or state.desktop_locked or not state.desktop or state.pip or state.menu then return end
            state.hold_original = mp.get_property_number("speed") or 1
            state.hold_value = state.desktop.hold
            mp.set_property_number("speed", state.hold_value)
            render()
        end)
    else
        toggle_pause()
    end
    render()
end

local function adjust_volume(direction)
    local volume = mp.get_property_number("volume") or 100
    mp.set_property_number("volume", clamp(volume + direction * 5, 0, 130))
    show_volume()
    if direction > 0 and mp.get_property_native("mute") then
        mp.set_property_native("mute", false)
    end
    activity()
end

-- macOS precision trackpads send physical gesture steps separately from mouse
-- wheel notches. Respond to the first step, then batch the remaining steps.
mp.register_script_message("fastio-trackpad-step", function(payload)
    local axis, raw = (payload or ""):match("^(%a+) ([%-]?%d+)$")
    local steps = tonumber(raw)
    if not steps or steps == 0 or math.abs(steps) > 3 or (axis ~= "horizontal" and axis ~= "vertical") then return end
    if state.menu or state.server_status then return end
    local x, y = pointer()
    if axis == "horizontal" or (state.visible and state.rects and x and inside(x, y, state.rects.seek)) then
        queue_relative(steps)
    else
        adjust_volume(steps > 0 and 1 or -1)
    end
end)

local function on_wheel(direction, shift)
    local x, y = pointer()
    if shift or (state.visible and state.rects and x and inside(x, y, state.rects.seek)) then
        queue_relative(direction * SEEK_STEP)
    else
        adjust_volume(direction)
        activity()
    end
end

local function observe(name, kind, fn)
    pcall(function() mp.observe_property(name, kind, fn) end)
end

-- Values the app writes under user-data/. mpv reads text it sets as JSON:
-- "1" comes back as a number, and text that isn't JSON ("0.05,0.06") comes
-- back quoted when read as a string. Read them natively and unquote.
local function observe_app(name, fn)
    observe(name, "native", function(prop, v)
        if v == nil then return fn(prop, nil) end
        local text = tostring(v)
        text = text:match('^"(.*)"$') or text
        fn(prop, text)
    end)
end

function chrome_motion.release_hold(cancel)
    if state.hold_wait then
        state.hold_wait:kill()
        state.hold_wait = nil
        if not cancel then toggle_pause() end
    end
    if state.hold_original then
        if mp.get_property_number("speed") == state.hold_value then
            mp.set_property_number("speed", state.hold_original)
        end
        state.hold_original, state.hold_value = nil, nil
        render()
    end
end

observe_app("user-data/fastio-desktop", function(_, value)
    if not value then return end
    local fields = {}
    for part in value:gmatch("[^|]+") do fields[#fields + 1] = tonumber(part) end
    if #fields ~= 5 or fields[1] <= 0 or fields[1] >= 0.5 or fields[2] <= 0 or fields[2] >= 1
        or fields[3] <= 0 or fields[3] > 0.1 then return end
    local previous = state.desktop
    if timeline.active() and (not previous or previous.inset ~= fields[1]
        or previous.line ~= fields[2] or previous.scale ~= fields[3]) then timeline.suspend() end
    state.desktop = {inset=fields[1], line=fields[2], scale=fields[3],
        hold=fields[4] >= 1.25 and fields[4] <= 3 and fields[4] or 0, status=fields[5] == 1}
    chrome_motion.send_chapters()
    chrome_motion.send_skip()
    render()
end)
observe_app("user-data/fastio-lock", function(_, value)
    state.desktop_locked = value == "1"
    if state.desktop_locked then
        chrome_motion.release_hold(true)
        if drag_active then commit_drag(true) end
        close_menu()
    end
    if state.desktop then activity(); render(); chrome_motion.send_skip() end
end)
observe_app("user-data/fastio-chapters-open", function(_, value)
    state.chapter_panel = value == "1"
    if state.desktop then activity(); render() end
end)

mp.register_script_message("fastio-desktop-action", function(action)
    if not state.desktop then return end
    if action == "cancel-hold" then chrome_motion.release_hold(true); return end
    if state.desktop_locked then return end
    if action == "toggle" then toggle_pause()
    elseif action == "backward" then queue_relative(-10)
    elseif action == "forward" then queue_relative(10)
    elseif action == "cache" then state.cache_open, state.info_open = not state.cache_open, false
    elseif action == "info" then state.info_open, state.cache_open = not state.info_open, false
    elseif action == "close-panel" then state.cache_open, state.info_open = false, false
    elseif action:sub(1, 5) == "skip|" then
        local segment = active_skip()
        if not segment or not state.first_frame or state.seeking or state.held_seek or drag_active or state.still
            or (state.next_shown and not state.next_dismissed) or state.skip_notice ~= action:sub(6)
            or state.skip_notice ~= string.format("%.3f|%.3f|%s", segment.start_t, segment.end_t, segment.label) then return end
        seek_absolute(segment.end_t)
    else return end
    activity()
    render()
end)

observe("pause", "native", function(_, v)
    local paused = v and true or false
    -- The dock's own button carries the change; nothing covers the picture.
    if state.pause ~= nil and state.pause ~= paused then
        state.toggled_at = mp.get_time()
        if chrome_motion.timer and not state.reduce_motion then chrome_motion.timer:resume() end
    end
    state.pause = paused
    update_held_seek(false)
    activity()
end)
function timeline.on_seek()
    local active = timeline.active()
    timeline.suspend()
    if active and state.visible then render() end
end

mp.register_event("seek", function()
    timeline.on_seek()
    if not state.visible and mp.get_time() < (state.quiet_until or 0) then return end
    activity()
end)
mp.register_script_message("fastio-activity", activity)
mp.register_script_message("fastio-open-menu", function(kind)
    if kind ~= "audio" and kind ~= "sub" and kind ~= "speed" then return end
    activity()
    state.menu, state.track_page, state.menu_rects = kind, nil, {}
    menu_session = menu_session + 1
    publish_native_menu(kind)
    render()
end)
observe_app("user-data/fastio-preview-coverage", function(_, value)
    local done, total, source, bytes = (value or ""):match("^(%d+)|(%d+)|([%w]+)|(%d+)$")
    done, total, bytes = tonumber(done), tonumber(total), tonumber(bytes)
    if done and total and total > 0 and done <= total and bytes then
        if not state.scene_coverage then state.scene_build_paused = done == 0 end
        state.scene_coverage = {done = done, total = total, bytes = bytes, small = source == "720p"}
        if state.cache_open then render() end
    end
end)

observe_app("user-data/fastio-pip", function(_, value)
    state.pip = value == "1"
    if state.pip then
        chrome_motion.release_hold(true)
        if drag_active then commit_drag(true) end
        bezel.close()
        state.dock_submitted = false
        if overlay then overlay:remove() end
        hide()
    else
        activity()
        render()
    end
end)
observe_app("user-data/fastio-reduce-motion", function(_, value)
    state.reduce_motion = value == "1" or value == "true"
    if state.reduce_motion then state.seek_feedback = nil end
    render()
end)
observe_app("user-data/fastio-native-preview", function(_, value)
    local native = value == "1" or value == "true"
    if native == (scene.native == true) then return end
    clear_scene()
    scene.native, scene.recent = native, {}
    render()
end)
observe_app("user-data/fastio-native-hover", function(_, v)
    state.native_hover = v
    if v == "outside" then
        state.pointer_left = true
        if timeline.active() then
            timeline.suspend()
            render()
        end
    elseif v then
        state.pointer_left = false
        activity()
    end
end)
observe("volume", "native", function(_, v)
    local volume = v or 100
    -- mpv reports the starting level once; only a change opens the pill.
    if state.volume_known and math.abs((state.volume or 100) - volume) > 0.01 then show_volume() end
    state.volume_known = true
    state.volume = volume
end)
observe("mute", "native", function(_, v)
    local muted = v and true or false
    local changed = state.muted ~= nil and state.muted ~= muted
    state.muted = muted
    if changed then
        show_volume()
        activity()
    end
end)
observe("speed", "native", function(_, v) state.speed = v or 1.0 end)
observe("duration", "native", function(_, v)
    if state.duration == v then return end
    state.duration = v
    if timeline.active() then
        if not v or v <= 0 then timeline.suspend() end
        render()
    end
end)
observe("time-pos", "native", function(_, v)
    if state.relative_landing and v ~= nil then
        state.relative_landing = nil
        if relative_pending == 0 and not drag_active then state.seek_preview = nil end
    end
    state.time_pos = v
    update_held_seek(false)
end)
observe("seeking", "native", function(_, v)
    state.seeking = v == true
    if state.seeking then timeline.on_seek() end
    update_held_seek(false)
end)
-- MARK: buffering ring
-- While playback waits for bytes, a thin ring sits in the middle of the
-- picture: an accent arc spins on a faint track and breathes longer and
-- shorter, with the buffer fill underneath. It has its own overlay and its
-- own 30 fps timer, so it shows with the dock hidden too, and the timer
-- stops once the ring has faded out. It waits 150 ms before appearing so
-- short hiccups never flash it.
local ring = { overlay = nil, timer = nil, shown = 0, last = 0 }
local RING_DELAY, RING_FADE = 0.15, 0.2

local function ring_alpha(opacity)
    return string.format("%02X", math.floor(255 - 255 * math.max(0, math.min(1, opacity)) + 0.5))
end

local function ring_wanted(now)
    return state.first_frame and state.buffering_since and not state.pause and not state.server_status
        and now - state.buffering_since >= RING_DELAY
end

local function ring_step()
    local now = mp.get_time()
    local dt = math.min(0.1, now - ring.last)
    ring.last = now
    local target = ring_wanted(now) and 1 or 0
    local step = dt / RING_FADE
    ring.shown = target > ring.shown and math.min(1, ring.shown + step) or math.max(0, ring.shown - step)
    if ring.shown <= 0 and target == 0 then
        if ring.overlay then ring.overlay:remove() end
        -- Keep waiting while a stall is pending (the 150 ms delay, or a
        -- stall that began before the first frame); stop once it clears.
        if not state.buffering_since then ring.timer:kill() end
        return
    end
    local w, h = mp.get_osd_size()
    if not w or w <= 0 or h <= 0 then return end
    local s = math.max(0.6, h / 1080)
    local cx, cy = w / 2, h / 2
    local r_out, r_in = 22 * s, 19 * s
    local ease = 1 - (1 - ring.shown) ^ 3
    -- Spin once per 0.9 s; the head breathes between 60 and 140 degrees.
    local spin = (now % 0.9) / 0.9 * 2 * math.pi - math.pi / 2
    local breath = 0.5 - 0.5 * math.cos((now % 1.4) / 1.4 * 2 * math.pi)
    local len = math.rad(60 + 80 * breath)
    local cap = (r_out - r_in) / 2
    local mid = (r_out + r_in) / 2
    local parts = {}
    local function shape(color, opacity, path)
        parts[#parts + 1] = string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
            color, ring_alpha(opacity * ease), path)
    end
    shape(CANVAS, 0.35, arc_band(cx, cy, r_out + 6 * s, 0.01, 0, 2 * math.pi))
    shape(WHITE, 0.18, arc_band(cx, cy, r_out, r_in, 0, 2 * math.pi))
    shape(ACCENT, 1, arc_band(cx, cy, r_out, r_in, spin, spin + len))
    for _, a in ipairs({ spin, spin + len }) do
        shape(ACCENT, 1, arc_band(cx + mid * math.cos(a), cy + mid * math.sin(a), cap, 0.01, 0, 2 * math.pi))
    end
    local fill = mp.get_property_number("cache-buffering-state")
    if fill and fill > 0 and fill < 100 then
        parts[#parts + 1] = string.format(
            "{\\an8\\pos(%g,%g)\\bord1\\shad0\\3c&H000000&\\3a&H80&\\1c&H%s&\\1a&H%s&\\fs%g}%d%%",
            cx, cy + r_out + 12 * s, INK, ring_alpha(0.85 * ease), 15 * s, math.floor(fill))
    end
    ring.overlay = ring.overlay or mp.create_osd_overlay("ass-events")
    ring.overlay.res_x, ring.overlay.res_y = w, h
    ring.overlay.z = 5
    ring.overlay.data = table.concat(parts, "\n")
    ring.overlay:update()
end

local function ring_wake()
    if not ring.timer then
        ring.timer = mp.add_periodic_timer(1 / 30, ring_step)
        ring.timer:kill()
    end
    if not ring.timer:is_enabled() then
        ring.last = mp.get_time()
        ring.timer:resume()
    end
end

observe("paused-for-cache", "native", function(_, value)
    state.buffering_since = value and (state.buffering_since or mp.get_time()) or nil
    if value then ring_wake() else update_held_seek(false) end
end)
function timeline.resize(v)
    local w, h = v and v.w or 0, v and v.h or 0
    if w == state.dims.w and h == state.dims.h then return false end
    timeline.suspend()
    state.dims.w, state.dims.h = w, h
    if state.visible then render() end
    return true
end
observe("osd-dimensions", "native", function(_, v) timeline.resize(v) end)
observe("media-title", "string", function(_, v)
    if v and v ~= "" then state.title = v end
end)
observe_app("user-data/fastio-native-menu", function(_, v)
    state.native_menu = v == "1"
end)
-- Keep the demuxed tracks selected. Hiding their output preserves the
-- currently timed cue and avoids reselecting a sparse track on a remote file.
local function toggle_subs()
    local show = not sub_active()
    mp.set_property("sub-visibility", show and "yes" or "no")
    mp.set_property("secondary-sub-visibility", show and "yes" or "no")
    if show and (mp.get_property("sid") or "no") == "no"
            and (mp.get_property("secondary-sid") or "no") == "no" then
        mp.set_property("sid", "auto")
    end
end

-- The app closed its menu (click outside, or after a pick).
observe_app("user-data/fastio-menu-closed", function(_, v)
    if state.menu and tonumber(v) == menu_session then
        state.menu = nil
        state.menu_rects = {}
        render()
    end
end)
-- Keep an open app menu in step with the player (ticks, new tracks).
for _, name in ipairs({ "sid", "aid", "speed", "sub-scale", "sub-border-style", "sub-delay", "audio-delay", "audio-channels", "secondary-sid", "secondary-sub-delay", "secondary-sub-pos", "sub-visibility", "secondary-sub-visibility", "track-list" }) do
    mp.observe_property(name, "native", function()
        if name == "sid" or name == "track-list" then chrome_motion.apply_sub_profile() end
        publish_native_menu()
    end)
end
-- The app saves the subtitle size, however it was changed.
mp.observe_property("sub-scale", "native", function() publish_sub_style() end)
observe_app("user-data/fastio-header-inset", function(_, v)
    local x, y, right = tostring(v or ""):match("^([%d.]+),([%d.]+),?([%d.]*)$")
    state.header_inset = x and { x = tonumber(x), y = tonumber(y), right = tonumber(right) } or nil
end)
local function payload_lines(payload)
    local out = {}
    for line in string.gmatch(payload or "", "[^\n]+") do
        out[#out + 1] = line
    end
    return out
end

mp.register_script_message("fastio-cache", function(payload)
    local snapshot = utils.parse_json(payload or "")
    local valid = type(snapshot) == "table"
    local known = false
    for _, name in ipairs({ "ahead_s", "hot_bytes", "hot_cap", "cold_bytes", "cold_cap", "fill_rate_Bps", "target_ahead_s", "bytes_fetched" }) do
        local value = valid and snapshot[name] or nil
        if value ~= nil then
            if type(value) ~= "number" or value ~= value or value < 0 or value == math.huge then valid = false
            elseif name == "ahead_s" or name == "hot_bytes" then known = true end
        end
    end
    valid = valid and known
    if valid and type(snapshot.ranges) == "table" then
        local ranges = {}
        for _, range in ipairs(snapshot.ranges) do
            if type(range) == "table" and type(range[1]) == "number" and type(range[2]) == "number"
                and range[1] >= 0 and range[2] > range[1] and range[2] < math.huge
                and (range[3] == "hot" or range[3] == "ram" or range[3] == "cold" or range[3] == "disk") then
                ranges[#ranges + 1] = range
            end
        end
        snapshot.ranges = ranges
    elseif valid then
        snapshot.ranges = nil
    end
    -- Download speed is the helper's own byte counter over time.
    local last, at = state.fetch_last, mp.get_time()
    if valid and snapshot.bytes_fetched then
        if last and at - last.at > 0.2 and at - last.at < 5 and snapshot.bytes_fetched >= last.bytes then
            local rate = (snapshot.bytes_fetched - last.bytes) / (at - last.at)
            state.fetch_rate = state.fetch_rate and state.fetch_rate * 0.5 + rate * 0.5 or rate
        else
            state.fetch_rate = nil
        end
        state.fetch_last = { at = at, bytes = snapshot.bytes_fetched }
    else
        state.fetch_rate, state.fetch_last = nil, nil
    end
    state.cache_snapshot = valid and snapshot or nil
    if state.visible then render() end
end)

mp.register_script_message("fastio-status", function(payload)
    state.recovery_kind = nil
    if payload and payload:sub(1, 7) == "buffer\n" then
        state.recovery_kind, state.server_status = "buffer", payload:sub(8)
    elseif payload and payload:sub(1, 10) == "retryable\n" then
        state.recovery_kind, state.server_status = "retryable", payload:sub(11)
    elseif payload == "switching" then
        reset_timeline()
        state.server_status = "switching"
    elseif payload and payload:sub(1, 7) == "failed\n" then state.server_status = payload:sub(8)
    else state.server_status = nil end
    state.visible = true
    state.last_activity = mp.get_time()
    render()
end)

mp.register_script_message("fastio-peer-stats", function(text) state.peer_stats = text end)

mp.register_script_message("fastio-reset", function()
    chrome_motion.release_hold(true)
    state.sub_profiles = nil
    state.desktop_locked, state.chapter_panel, state.skip_notice = false, false, nil
    if state.desktop then mp.set_property("user-data/fastio-skip-prompt", "") end
    state.scene_coverage, state.scene_build_paused = nil, true
    mp.set_property("user-data/fastio-build-paused", "yes")
    reset_timeline()
    state.peer_stats, state.seeking = nil, false
    state.seek_feedback, state.press, state.quiet_until = nil, nil, nil
    bezel.close()
    state.seek_amount, state.glides, state.glide_until = {}, {}, 0
    state.duration, state.time_pos, state.cache_time = nil, nil, nil
    state.grid = nil
    mp.set_property("sub-visibility", "yes")
    mp.set_property("secondary-sub-visibility", "yes")
    -- A reused mpv instance can assign the same numeric ID to a different
    -- language on the replacement file. A second track is a session choice.
    if mp.get_property("secondary-sid") ~= nil then
        mp.set_property("secondary-sid", "no")
        mp.set_property_number("secondary-sub-delay", 0)
        mp.set_property_number("secondary-sub-pos", 0)
    end
    state.toast = nil
    reset_countdown()
    drop_next_still()
    state.next_still_want, state.previous_channels = nil, nil
    state.still, state.next_asked = nil, false
    state.info_open, state.cache_open = false, false
    close_menu()
    state.menu_panel = nil
    if ring.timer then ring.timer:kill() end
    if ring.overlay then ring.overlay:remove() end
    ring.shown, ring.last = 0, mp.get_time()
    state.loading = true
    state.dock_submitted, state.published_opacity = false, nil
    state.first_frame = false
    state.server_status, state.recovery_kind = nil, nil
    state.cache_snapshot = nil
    state.fetch_rate, state.fetch_last, state.demuxer_bytes = nil, nil, nil
    state.demuxer_ranges = {}
    state.next = nil
    state.next_dismissed = false
    state.next_requested = false
    state.skip_extra = {}
    state.skip_segments = {}
    chrome_motion.send_skip()
    state.auto_done = {}
    state.buffering_since = nil
    state.visible = true
    state.last_activity = mp.get_time()
    render()
end)

local function remember_scene(image)
    if not utils.file_info then return end
    for i = #scene.recent, 1, -1 do
        if scene.recent[i].path == image.path then table.remove(scene.recent, i); break end
    end
    scene.recent[#scene.recent + 1] = image
    if #scene.recent > SCENE_CACHE_LIMIT then table.remove(scene.recent, 1) end
end

-- A stored notification can describe a prepared neighbour. A preview must
-- describe its own sample. Neither ID is evidence of where the cursor is now.
function scene.receive(payload, stored)
    if scene.native then return end
    local lines = payload_lines(payload)
    local id, path = tonumber(lines[1]), lines[2]
    local request = scene.requests[id]
    if not request or not path or path == "" then return end
    local single = path:match("%.still%.bgra$") ~= nil
    local first, limit = tonumber(lines[3]), tonumber(lines[4])
    if single or lines[3] or lines[4] then
        if not (first and limit and first >= 0 and first < limit and limit <= 604800) then return end
    end
    if stored then
        if not single then return end
        if lines[5] then
            local sampled = tonumber(lines[5])
            local source = scene.requests[sampled]
            if not source or sampled > id or not (first <= source.time / 1000 and source.time / 1000 < limit) then return end
        end
    else
        if first and not (first <= request.time / 1000 and request.time / 1000 < limit) then return end
        if not single and request ~= state.scene_request then return end
    end
    -- A resize notification can still be queued behind this reply, even
    -- when the preview's own width and height did not change.
    local dims = mp.get_property_native("osd-dimensions")
    if dims and dims.w and dims.h and timeline.resize(dims) then return end
    local image = { id = id, path = path, first = first, limit = limit, time = request.time,
        w = request.w, h = request.h, at = single and -math.huge or mp.get_time() }
    if not stored then request.resolved = image end
    if single then remember_scene(image) end
    timeline.sync_pointer()
    if state.scene_image or not scene.matches(image, scene.point) then return end
    if stored or request ~= state.scene_request then
        image = remembered_scene(scene.point)
        if not image then return end
        scene.cancel_load()
    else
        scene.cancel_timer()
    end
    state.scene_image, scene.held = image, nil
    if not single and chrome_motion.timer and not state.reduce_motion then chrome_motion.timer:resume() end
    if timeline.timer then timeline.paint() else scene.place(mp.get_time()) end
end

mp.register_script_message("fastio-scene-stored", function(payload) scene.receive(payload, true) end)
mp.register_script_message("fastio-scene-preview", function(payload) scene.receive(payload, false) end)

mp.register_script_message("fastio-pointer-entered", function()
    state.pointer_left, state.preview_blocked = false, false
    render()
end)

mp.register_script_message("fastio-pointer-left", function()
    state.pointer_left = true
    timeline.suspend()
    render()
end)

mp.register_script_message("fastio-options", function(payload)
    local values = {}
    for value in string.gmatch(payload or "", "[^|]+") do values[#values + 1] = value == "1" end
    CONFIG.skip_enabled = values[1] == true
    CONFIG.skip_intro = values[2] == true
    CONFIG.skip_recap = values[3] == true
    CONFIG.skip_outro = values[4] == true
    CONFIG.autoplay_next = values[5] == true
    CONFIG.loading = values[6] == true
    chrome_motion.refresh_dock_timer()
    chrome_motion.send_skip()
end)

local function first_frame()
    state.first_frame = true
    state.loading = false
    -- A slow resume shows its first picture while mpv still fills the reserve.
    local waiting = mp.get_property_native("paused-for-cache") == true
    state.buffering_since = waiting and (state.buffering_since or mp.get_time()) or nil
    if waiting then ring_wake() end
    chrome_motion.send_skip()
    if state.visible then render() end
end
mp.register_script_message("fastio-first-frame", first_frame)
mp.register_event("playback-restart", function()
    first_frame()
    update_held_seek(true)
end)

-- Header metadata comes from the app: title, SxEy/episode line, provider.
mp.register_script_message("fastio-meta", function(payload)
    local lines = payload_lines(payload)
    state.meta.title = lines[1] or ""
    state.meta.subline = lines[2] or ""
    state.meta.provider = lines[3] or ""
    if state.visible then render() end
end)

-- Trigger fraction, episode code, title, session, and optionally an exact-size BGRA still.
mp.register_script_message("fastio-next", function(payload)
    local lines = {}
    for line in ((payload or "") .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
    local session = lines[4]
    if not state.next or state.next.session ~= session then
        reset_countdown()
        drop_next_still()
        state.next_dismissed, state.next_still_want = false, nil
        state.next_asked, state.still = false, nil
    end
    local answered = state.next and state.next.session == session and state.next.answered
    state.next = nil
    if session and session ~= "" then
        -- Optional lines after the session: "ask", then an exact-size still.
        local ask, still = false, nil
        local i = 5
        while lines[i] do
            if lines[i] == "ask" then ask = true
            elseif lines[i]:match("%.bgra$") then
                still = { path = lines[i], w = tonumber(lines[i + 1]), h = tonumber(lines[i + 2]) }
                break
            end
            i = i + 1
        end
        state.next = {
            session = session, at = clamp(tonumber(lines[1]) or 0.99, 0, 1),
            code = lines[2], title = lines[3], ask = ask and not answered, answered = answered, still = still,
        }
        show_up_next()
    end
    chrome_motion.refresh_dock_timer()
    if state.visible then render() end
end)

-- "Are you still watching?": open|seconds|session, clear|session (count down
-- as usual), done|session (answered or exited; the card is spent).
mp.register_script_message("fastio-still", function(payload)
    local kind, rest = (payload or ""):match("^(%a+)|(.+)$")
    local seconds, session = nil, rest
    if kind == "open" then seconds, session = (rest or ""):match("^(%d+)|(.+)$") end
    if not kind or not state.next or state.next.session ~= session then return end
    if kind == "open" then
        local secs = clamp(tonumber(seconds) or 60, 1, 600)
        state.still = { seconds = secs, deadline = mp.get_time() + secs }
        state.next.ask = false
        state.visible, state.last_activity = true, mp.get_time()
    elseif kind == "clear" then
        state.still, state.next.ask, state.next.answered = nil, false, true
    elseif kind == "done" then
        state.still, state.next_dismissed, state.next.ask, state.next.answered = nil, true, false, true
    else
        return
    end
    chrome_motion.refresh_dock_timer()
    render()
end)

-- Optional app/plugin segments: one "start|end|label" per line.
mp.register_script_message("fastio-skip", function(payload)
    local out = {}
    for _, line in ipairs(payload_lines(payload)) do
        local a, b, label = string.match(line, "([^|]+)|([^|]+)|(.+)")
        local start_t, end_t = tonumber(a), tonumber(b)
        if start_t and end_t and end_t > start_t then
            out[#out + 1] = { start_t = start_t, end_t = end_t, label = label or "Intro" }
        end
    end
    state.skip_extra = out
    rebuild_skip_segments()
    if state.visible then render() end
end)

observe("chapter-list", "native", function()
    rebuild_skip_segments()
    chrome_motion.send_chapters()
end)

observe("filename", "string", function(_, v)
    if (not state.title or state.title == "") and v then state.title = v end
end)
observe("mouse-pos", "native", function(_, v)
    if state.pointer_left or state.pip then return end
    if not has_pointer(v) then
        if timeline.active() then
            timeline.suspend()
            render()
        end
        return
    end
    local frame = timeline.frame
    if state.preview_blocked and frame and frame.mx == v.x and frame.my == v.y then return end
    state.last_activity, state.preview_blocked = mp.get_time(), false
    local on_rail = state.rects and inside(v.x, v.y, state.rects.seek)
    if not state.visible or not frame then
        state.visible = true
        render()
    elseif state.volume_drag then
        set_volume_at(v.x)
    elseif drag_active or (on_rail and frame.hovered) then
        if frame.mx == v.x and frame.my == v.y then return end
        timeline.update(v.x, v.y, true)
    else
        local over
        for id, r in pairs(state.rects or {}) do
            if type(r) == "table" and r.w and id ~= "dock" and inside(v.x, v.y, r) and (not over or id > over) then over = id end
        end
        if over ~= state.over or frame.hovered or scene.point then render() end
        state.over = over
    end
end)

mp.register_event("start-file", function()
    reset_timeline()
    state.first_frame = false
    if state.visible then render() end
end)

mp.register_event("file-loaded", function()
    state.dock_submitted = false
    reset_timeline()
    local title = mp.get_property("media-title")
    if title and title ~= "" then state.title = title end
    reset_countdown()
    drop_next_still()
    state.auto_done = {}
    state.toast = nil
    state.loading = not state.first_frame
    state.buffering_since = nil
    state.info_open = false
    state.cache_snapshot = nil
    state.fetch_rate, state.fetch_last, state.demuxer_bytes = nil, nil, nil
    state.demuxer_ranges = {}
    rebuild_skip_segments()
    state.visible, state.last_activity = true, mp.get_time()
    render()
end)

mp.register_event("end-file", function()
    reset_timeline()
    drop_next_still()
    reset_countdown()
    state.still = nil
    state.first_frame = false
    if state.visible then render() end
end)

local ok, created = pcall(mp.create_osd_overlay, "ass-events")
if ok and created then
    overlay = created
    overlay.z = 990
    overlay.hidden = true
end

if overlay then
    chrome_motion.timer = mp.add_periodic_timer(1 / 60, render)
    chrome_motion.timer:kill()
    if mp.add_forced_key_binding then
        mp.add_forced_key_binding("MBTN_LEFT", "fastio-osc-click", function(e)
            -- Button events can lead the mouse observer. Use the live property
            -- for hit testing and the final target, dropping superseded draws.
            if e.event == "up" then
                chrome_motion.release_hold(e.canceled)
                state.volume_drag = false
                if drag_active then
                    local x = pointer()
                    commit_drag(e.canceled or not x, x)
                elseif timeline.timer then
                    timeline.cancel_move()
                    timeline.flush()
                end
            elseif e.event == "down" or e.event == "press" then
                timeline.cancel_move()
                on_click(e.event == "down")
                if e.event == "press" then commit_drag() end
            end
        end, { complex = true })
        mp.add_forced_key_binding("MBTN_LEFT_DBL", "fastio-osc-dblclick", function()
            chrome_motion.release_hold(true)
            if state.desktop_locked then return end
            activity()
            -- The host window owns fullscreen; libmpv's render API has no window.
            -- Double clicks on the dock or a menu (say, tapping +10 twice)
            -- are not a fullscreen request.
            local x, y = pointer()
            if x and state.visible and ((state.rects and inside(x, y, state.rects.dock))
                or (state.menu_panel and inside(x, y, state.menu_panel))) then
                return
            end
            mp.set_property("user-data/fastio-fullscreen", "toggle")
        end)
        -- Keep pointer and keyboard input on the same OSC actions, including
        -- seek coalescing and the quiet in-dock feedback during playback.
        ;(function()
            local actions = {
                pause = { "SPACE", function() toggle_pause(); activity() end },
                seekBack = { "LEFT", function() queue_relative(-SEEK_STEP) end, true },
                seekForward = { "RIGHT", function() queue_relative(SEEK_STEP) end, true },
                volumeUp = { "UP", function() adjust_volume(1) end, true },
                volumeDown = { "DOWN", function() adjust_volume(-1) end, true },
                mute = { "m", function() mp.commandv("cycle", "mute"); activity() end },
                captions = { "c", function() toggle_subs(); activity() end },
                fullscreen = { "f", function() mp.commandv("cycle", "fullscreen"); activity() end },
                frameBack = { ",", function() mp.commandv("frame-back-step") end, true },
                frameForward = { ".", function() mp.commandv("frame-step") end, true },
                normalSpeed = { nil, function() mp.set_property_number("speed", 1); activity() end },
            }
            local function valid_key(chord)
                local base = chord
                local control = base:sub(1, 5) == "Ctrl+"
                if control then base = base:sub(6) end
                local alt = base:sub(1, 4) == "Alt+"
                if alt then base = base:sub(5) end
                if control and alt then return false end
                if base:sub(1, 6) == "Shift+" then base = base:sub(7) end
                if base == "SPACE" or base == "LEFT" or base == "RIGHT" or base == "UP" or base == "DOWN" then
                    return not control
                end
                return #base == 1 and base:match("^[A-Za-z0-9,./%-%=%[%]]$") ~= nil
                    and not (control and (base == "0" or base == "-" or base == "="))
            end
            local installed = {}
            local function install(bindings)
                for _, name in ipairs(installed) do mp.remove_key_binding(name) end
                installed = {}
                local function bind(key, callback, repeatable)
                    local name = "fastio-shortcut-" .. tostring(#installed + 1)
                    mp.add_forced_key_binding(key, name, callback, { repeatable = repeatable == true })
                    table.insert(installed, name)
                end
                for key, action in pairs(bindings) do
                    bind(key, actions[action][2], actions[action][3])
                end
                -- Disabling an old Fastio binding must also mask the built-in
                -- mpv action at that key (particularly LEFT, SPACE and UP).
                for _, spec in pairs(actions) do
                    if spec[1] and not bindings[spec[1]] then bind(spec[1], function() end) end
                end
            end
            local defaults = {}
            for action, spec in pairs(actions) do
                if spec[1] then defaults[spec[1]] = action end
            end
            install(defaults)
            mp.observe_property("user-data/fastio-shortcuts", "native", function(_, payload)
                if type(payload) ~= "string" or #payload > 1024 then return end
                local bindings, parsed = {}, {}
                for line in payload:gmatch("[^\n]+") do
                    local action, keys = line:match("^([%a]+)=(.*)$")
                    if not actions[action] or parsed[action] then return end
                    parsed[action] = true
                    local count = 0
                    for key in keys:gmatch("[^|]+") do
                        count = count + 1
                        if count > 2 or #key > 32 or not valid_key(key) or bindings[key] then return end
                        bindings[key] = action
                    end
                end
                for action in pairs(actions) do if not parsed[action] then return end end
                install(bindings)
            end)
        end)()
        mp.add_forced_key_binding("WHEEL_UP", "fastio-osc-wheel-up", function() on_wheel(1) end)
        mp.add_forced_key_binding("WHEEL_DOWN", "fastio-osc-wheel-down", function() on_wheel(-1) end)
        mp.add_forced_key_binding("Shift+WHEEL_UP", "fastio-wheel-seek-forward", function() on_wheel(1, true) end)
        mp.add_forced_key_binding("Shift+WHEEL_DOWN", "fastio-wheel-seek-back", function() on_wheel(-1, true) end)
        mp.add_forced_key_binding("ESC", "fastio-osc-esc", function()
            if state.menu then
                close_menu()
                render()
            end
        end)
    end
    mp.register_event("shutdown", function()
        timeline.suspend()
        set_seek_mouse_area(nil)
        drop_next_still()
        pcall(function() overlay:remove() end)
    end)
    refresh_dims()
    state.visible = true
    state.last_activity = mp.get_time()
    render()
    dock_timer = mp.add_periodic_timer(0.2, tick)
else
    msg.warn("fastio osc: OSD overlay unavailable")
end
