-- =========================================================================
-- KINDLE UNIVERSAL MULTI-TOUCH STATE MACHINE (PW5 / Linux evdev Protocol B)
-- =========================================================================
-- Features:
-- 1. Hardware capability detection:
--    Queries EVIOCGABS(ABS_MT_SLOT) via ioctl 0x8018456f.
--    - max_slots >= 2: native 3F (Spaces, Mission Control, App Exposé) and 4F (Launchpad, Desktop).
--    - max_slots == 1: extended 2F gestures and bezel triggers so 100% macOS features remain accessible.
-- 2. Robust temporal state machine:
--    - Strictly buffers all ABS events during an evdev frame; only evaluates in EV_SYN.
--    - 35ms landing settling window: when contacts go 0 -> 1 -> 2 -> 3, waits 35ms before committing.
--    - Tracks peak finger count (peak_contacts / max_contacts) across session.
--      On release of all fingers: if duration < 300ms and movement < 25px, triggers tap:
--      1F -> Left click, 2F -> Right click, 3F -> Middle click, 4F -> Mission Control.
-- 3. Apple Magic Trackpad ballistic acceleration engine & clutching (zero move on landing).
-- =========================================================================

local ffi = require('ffi')
local bit = require('bit')

ffi.cdef[[
    struct input_absinfo {
        int32_t value;
        int32_t minimum;
        int32_t maximum;
        int32_t fuzz;
        int32_t flat;
        int32_t resolution;
    };
]]

local M = {}

-- Evdev Constants
local EV_SYN = 0
local EV_KEY = 1
local EV_ABS = 3

local SYN_REPORT = 0
local SYN_DROPPED = 3

local BTN_TOUCH = 330

local ABS_MT_SLOT = 47
local ABS_MT_POSITION_X = 53
local ABS_MT_POSITION_Y = 54
local ABS_MT_TRACKING_ID = 57
local ABS_MT_PRESSURE = 58

local EVIOCGABS_MT_SLOT = 0x8018456f

--- Hardware capability detection
function M.detect_hardware_capabilities(touch_fd, log_fn)
    local max_slots = 1 -- Safe default for Kindle PW5
    if touch_fd and touch_fd >= 0 then
        local absinfo = ffi.new('struct input_absinfo')
        local rc = ffi.C.ioctl(touch_fd, EVIOCGABS_MT_SLOT, absinfo)
        if rc == 0 then
            max_slots = tonumber(absinfo.maximum)
            if log_fn then
                log_fn(string.format("[Hardware] ioctl 0x8018456f returned max_slots=%d (value=%d, min=%d, max=%d)\n",
                    max_slots, tonumber(absinfo.value), tonumber(absinfo.minimum), tonumber(absinfo.maximum)))
            end
        else
            if log_fn then
                log_fn(string.format("[Hardware] ioctl 0x8018456f failed (rc=%d), falling back to max_slots=%d\n", rc, max_slots))
            end
        end
    end

    local native_3f_4f = (max_slots >= 2)
    local extended_2f_mode = (max_slots == 1)

    if log_fn then
        log_fn(string.format("[Hardware] Mode Configured: native_3f_4f=%s, extended_2f_mode=%s (max_slots=%d)\n",
            tostring(native_3f_4f), tostring(extended_2f_mode), max_slots))
    end

    return {
        max_slots = max_slots,
        native_3f_4f = native_3f_4f,
        extended_2f_mode = extended_2f_mode,
    }
end

-- =========================================================================
-- APPLE MAGIC TRACKPAD MATHEMATICAL BALLISTICS & NOISE FILTER ENGINE
-- =========================================================================

--- 1. Adaptive 1-Euro Low-Pass Filter (eliminates digitizer jitter, zero lag at speed)
local OneEuroFilter = {}
OneEuroFilter.__index = OneEuroFilter

function OneEuroFilter.new(min_cutoff, beta, d_cutoff)
    local self = setmetatable({}, OneEuroFilter)
    self.min_cutoff = min_cutoff or 1.0     -- Low-speed cutoff (Hz): heavy smoothing for jitter
    self.beta = beta or 0.008               -- Velocity adaptation coefficient (s/px)
    self.d_cutoff = d_cutoff or 20.0        -- Derivative cutoff (Hz)
    self:reset()
    return self
end

function OneEuroFilter:reset()
    self.x_prev = nil
    self.y_prev = nil
    self.dx_prev = 0.0
    self.dy_prev = 0.0
    self.t_prev = nil
end

local function alpha_from_cutoff(cutoff, dt)
    local tau = 1.0 / (2.0 * math.pi * cutoff)
    return 1.0 / (1.0 + tau / dt)
end

function OneEuroFilter:filter(x, y, t)
    if not self.x_prev or not self.t_prev then
        self.x_prev = x
        self.y_prev = y
        self.dx_prev = 0.0
        self.dy_prev = 0.0
        self.t_prev = t
        return x, y, 0.0, 0.0, 0.0
    end

    local dt = t - self.t_prev
    if dt <= 1e-5 then
        dt = 1e-5
    elseif dt > 0.2 then
        self.x_prev = x
        self.y_prev = y
        self.dx_prev = 0.0
        self.dy_prev = 0.0
        self.t_prev = t
        return x, y, 0.0, 0.0, 0.0
    end

    local raw_dx = (x - self.x_prev) / dt
    local raw_dy = (y - self.y_prev) / dt

    local a_d = alpha_from_cutoff(self.d_cutoff, dt)
    local dx_hat = a_d * raw_dx + (1.0 - a_d) * self.dx_prev
    local dy_hat = a_d * raw_dy + (1.0 - a_d) * self.dy_prev
    local speed = math.sqrt(dx_hat * dx_hat + dy_hat * dy_hat)

    local fc = self.min_cutoff + self.beta * speed
    local a_pos = alpha_from_cutoff(fc, dt)

    local x_hat = a_pos * x + (1.0 - a_pos) * self.x_prev
    local y_hat = a_pos * y + (1.0 - a_pos) * self.y_prev

    local delta_x = x_hat - self.x_prev
    local delta_y = y_hat - self.y_prev

    self.x_prev = x_hat
    self.y_prev = y_hat
    self.dx_prev = dx_hat
    self.dy_prev = dy_hat
    self.t_prev = t

    return x_hat, y_hat, delta_x, delta_y, speed
end

--- 2. C^1 Continuous Non-Linear Velocity Transfer Curve (0.70x -> 1.0-2.2x -> 3.8x)
local VelocityCurve = {}
local V_LOW   = 120.0    -- Low speed precision threshold (px/s)
local V_HIGH  = 1200.0   -- High speed normal ceiling (px/s)
local G_MIN   = 0.70     -- Precision attenuation gain at v -> 0
local G_MID   = 1.00     -- Baseline gain at v = V_LOW
local G_HIGH  = 2.20     -- Upper normal gain at v = V_HIGH
local G_MAX   = 3.80     -- Asymptotic ballistic gain
local D_VHIGH = 2.0 * (G_HIGH - G_MID) / (V_HIGH - V_LOW) -- 1 / 450 ~= 0.0022222
local K_DECAY = D_VHIGH / (G_MAX - G_HIGH) -- 1 / 720 ~= 0.0013889

function VelocityCurve.gain(v)
    if v < 0 then v = -v end
    if v < V_LOW then
        local s = v / V_LOW
        local smooth_s = s * s * (3.0 - 2.0 * s)
        return G_MIN + (G_MID - G_MIN) * smooth_s
    elseif v <= V_HIGH then
        local u = (v - V_LOW) / (V_HIGH - V_LOW)
        return G_MID + (G_HIGH - G_MID) * (u * u)
    else
        local dv = v - V_HIGH
        return G_MAX - (G_MAX - G_HIGH) * math.exp(-K_DECAY * dv)
    end
end

--- 3. Lossless Subpixel Accumulator (retains fractional delta remainders)
local SubpixelAccumulator = {}
SubpixelAccumulator.__index = SubpixelAccumulator

function SubpixelAccumulator.new()
    local self = setmetatable({}, SubpixelAccumulator)
    self.acc_x = 0.0
    self.acc_y = 0.0
    return self
end

function SubpixelAccumulator:reset()
    self.acc_x = 0.0
    self.acc_y = 0.0
end

function SubpixelAccumulator:push(dx, dy)
    self.acc_x = self.acc_x + dx
    self.acc_y = self.acc_y + dy

    local step_x = (self.acc_x >= 0.0) and math.floor(self.acc_x + 0.5) or math.ceil(self.acc_x - 0.5)
    local step_y = (self.acc_y >= 0.0) and math.floor(self.acc_y + 0.5) or math.ceil(self.acc_y - 0.5)

    self.acc_x = self.acc_x - step_x
    self.acc_y = self.acc_y - step_y

    return step_x, step_y
end

--- Factory for Universal Multi-Touch State Machine
function M.create(opts)
    opts = opts or {}
    local send_udp = opts.send_udp or function(c) end
    local show_toast = opts.show_toast or function(m) end
    local log = opts.log or function(m) end
    local on_exit = opts.on_exit or function() end
    local on_refresh = opts.on_refresh or function() end
    local adjust_warmth_by = opts.adjust_warmth_by or function(d) end
    local adjust_light_by = opts.adjust_light_by or function(d) end

    -- Detect or override capabilities
    local caps = opts.caps
    if not caps then
        caps = M.detect_hardware_capabilities(opts.touch_fd, log)
    end

    local sm = {
        caps = caps,
        slots = {},
        current_slot = 0,

        -- Session state
        session_active = false,
        session_start_time = 0.0,
        settle_deadline = 0.0,
        peak_contacts = 0,
        session_start_cx = 0.0,
        session_start_cy = 0.0,
        session_prev_cx = 0.0,
        session_prev_cy = 0.0,
        session_max_disp = 0.0,
        committed_mode = nil,
        gesture_fired = false,
        dragging_active = false,
        is_tap_drag_candidate = false,

        -- Apple Magic Trackpad Ballistics
        filter = OneEuroFilter.new(1.0, 0.008, 20.0),
        cursor_accum = SubpixelAccumulator.new(),
        scroll_accum = SubpixelAccumulator.new(),
        last_move_time = 0.0,

        -- 2F
        two_finger_scrolled = false,
        two_finger_pinched = false,
        initial_span = 0.0,
        initial_span_set = false,

        -- 3F / 4F
        three_finger_swiped = false,
        three_finger_start_cx = 0.0,
        three_finger_start_cy = 0.0,
        three_start_set = false,

        -- 4F
        four_finger_swiped = false,
        four_finger_start_cx = 0.0,
        four_finger_start_cy = 0.0,
        four_initial_span = 0.0,
        four_start_set = false,

        -- Tap history
        last_tap_time = 0.0,
        last_tap_x = 0.0,
        last_tap_y = 0.0,

        -- HUD count callback
        update_hud = opts.update_hud or function(c) end,
    }

    local function ensure_slot(s_idx)
        if not sm.slots[s_idx] then
            sm.slots[s_idx] = {
                x = 0, y = 0, active = false, id = -1,
                is_new = false, prev_x = 0, prev_y = 0,
                start_x = 0, start_y = 0, max_disp = 0.0
            }
        end
    end

    local function handle_1f_motion(s, now)
        -- Edge slider checks (Warmth / Brightness)
        local total_dx = s.x - s.start_x
        local total_dy = s.y - s.start_y
        local total_dist = math.sqrt(total_dx * total_dx + total_dy * total_dy)

        if s.start_y < 35 and total_dist >= 35 then
            local delta = math.floor(total_dx / 40)
            if delta ~= 0 then
                adjust_warmth_by(delta)
                s.start_x = s.x
            end
            return
        elseif (s.start_x < 30 or s.start_x > 1206) and total_dist >= 35 then
            local delta = math.floor(-total_dy / 40)
            if delta ~= 0 then
                adjust_light_by(delta)
                s.start_y = s.y
            end
            return
        end

        -- Main Trackpad Area (y < 1540): Apple Magic Trackpad Continuous Ballistics
        if s.start_y < 1540 then
            local _, _, filt_dx, filt_dy, speed = sm.filter:filter(s.x, s.y, now)
            local gain = VelocityCurve.gain(speed)
            local scaled_dx = filt_dx * gain
            local scaled_dy = filt_dy * gain
            local step_x, step_y = sm.cursor_accum:push(scaled_dx, scaled_dy)

            if step_x ~= 0 or step_y ~= 0 then
                if sm.dragging_active then
                    send_udp(string.format("rel_drag %d %d\n", step_x, step_y))
                else
                    send_udp(string.format("rel_move %d %d\n", step_x, step_y))
                end
            end
        end
    end

    local function handle_1f_tap(sx, sy, now)
        -- Bottom button bar (y >= 1540)
        if sy >= 1540 then
            if sx < 410 then
                send_udp("click_cur 1\n")
                show_toast("[ BUTTON: LEFT CLICK ]")
                log("Button Tap: Left Click\n")
            elseif sx < 810 then
                local dt_dbl = now - sm.last_tap_time
                if dt_dbl <= 0.320 then
                    on_refresh()
                    sm.last_tap_time = 0
                else
                    send_udp("mclick_cur 0 0\n")
                    show_toast("[ BUTTON: MIDDLE CLICK ]")
                    sm.last_tap_time = now
                end
            elseif sx < 1100 then
                send_udp("rclick_cur 0 0\n")
                show_toast("[ BUTTON: RIGHT CLICK ]")
                log("Button Tap: Right Click\n")
            else
                on_exit("exit button tap")
            end
            return
        end

        -- Top bezel tap
        if sy < 40 then
            adjust_warmth_by(2)
            return
        end

        -- Standard surface tap-to-click at cursor
        local dt_tap = now - sm.last_tap_time
        local dist_tap = math.sqrt((sx - sm.last_tap_x)^2 + (sy - sm.last_tap_y)^2)

        if dt_tap <= 0.300 and dist_tap < 40 then
            send_udp("click_cur 2\n")
            show_toast("[ DOUBLE CLICK ]")
            sm.last_tap_time = 0
            log("SM: 1F Double-Click\n")
        else
            send_udp("click_cur 1\n")
            show_toast("[ CLICK ]")
            sm.last_tap_time = now
            sm.last_tap_x = sx
            sm.last_tap_y = sy
            log("SM: 1F Tap -> Click\n")
        end
    end

    local function handle_2f_motion(s0, s1, cx, cy, now)
        local cur_span = math.sqrt((s0.x - s1.x)^2 + (s0.y - s1.y)^2)
        local span_delta = cur_span - sm.initial_span
        local dx = cx - sm.session_start_cx
        local dy = cy - sm.session_start_cy
        local adx = math.abs(dx)
        local ady = math.abs(dy)

        -- Extended 2-Finger Gestures and Bezel Triggers (max_slots == 1)
        if sm.caps.extended_2f_mode and not sm.gesture_fired then
            -- 1. Bottom Bezel Swipe Up -> Mission Control
            if sm.session_start_cy >= 1400 and dy < -60 and ady > 1.3 * adx then
                sm.gesture_fired = true
                send_udp("KEY mission_control\n")
                show_toast("[ 2F BEZEL: MISSION CONTROL ]")
                log("SM: 2F Bottom Bezel Swipe Up -> Mission Control\n")
                return
            end

            -- 2. Left Bezel Swipe Right -> Previous Space
            if sm.session_start_cx <= 160 and dx > 60 and adx > 1.3 * ady then
                sm.gesture_fired = true
                send_udp("KEY ctrl_left\n")
                show_toast("[ 2F BEZEL: PREV SPACE ]")
                log("SM: 2F Left Bezel Swipe Right -> Prev Space\n")
                return
            end

            -- 3. Right Bezel Swipe Left -> Next Space
            if sm.session_start_cx >= 1076 and dx < -60 and adx > 1.3 * ady then
                sm.gesture_fired = true
                send_udp("KEY ctrl_right\n")
                show_toast("[ 2F BEZEL: NEXT SPACE ]")
                log("SM: 2F Right Bezel Swipe Left -> Next Space\n")
                return
            end

            -- 4. Top Bezel Swipe Down -> Show Desktop
            if sm.session_start_cy <= 150 and dy > 60 and ady > 1.3 * adx then
                sm.gesture_fired = true
                send_udp("KEY show_desktop\n")
                show_toast("[ 2F BEZEL: SHOW DESKTOP ]")
                log("SM: 2F Top Bezel Swipe Down -> Show Desktop\n")
                return
            end

            -- 5. 2F Pinch In -> Launchpad
            if span_delta < -70 and not sm.two_finger_scrolled then
                sm.gesture_fired = true
                sm.two_finger_pinched = true
                send_udp("KEY launchpad\n")
                show_toast("[ 2F PINCH: LAUNCHPAD ]")
                log("SM: 2F Pinch In -> Launchpad\n")
                return
            end

            -- 6. 2F Pinch Out -> Show Desktop
            if span_delta > 85 and not sm.two_finger_scrolled then
                sm.gesture_fired = true
                sm.two_finger_pinched = true
                send_udp("KEY show_desktop\n")
                show_toast("[ 2F SPREAD: SHOW DESKTOP ]")
                log("SM: 2F Spread Out -> Show Desktop\n")
                return
            end
        end

        -- Native pinch zoom when native_3f_4f enabled
        if sm.caps.native_3f_4f and not sm.gesture_fired and not sm.two_finger_scrolled then
            if math.abs(span_delta) >= 55 then
                sm.two_finger_pinched = true
                if span_delta > 0 then
                    send_udp("KEY cmd_plus\n")
                    show_toast("[ ZOOM IN ]")
                else
                    send_udp("KEY cmd_minus\n")
                    show_toast("[ ZOOM OUT ]")
                end
                sm.initial_span = cur_span
                return
            end
        end

        -- Apple Natural Scrolling with Axis Locking & Subpixel Accumulation
        if not sm.gesture_fired and not sm.two_finger_pinched then
            local sc_dx = cx - sm.session_prev_cx
            local sc_dy = cy - sm.session_prev_cy

            local adx_s = math.abs(sc_dx)
            local ady_s = math.abs(sc_dy)

            if adx_s >= 0.5 or ady_s >= 0.5 then
                sm.two_finger_scrolled = true
                -- 50% Axis Locking (prevents diagonal wobbling)
                if ady_s >= adx_s and adx_s < 0.50 * ady_s then
                    sc_dx = 0
                elseif adx_s > ady_s and ady_s < 0.50 * adx_s then
                    sc_dy = 0
                end

                local step_sx, step_sy = sm.scroll_accum:push(sc_dx * 1.7, sc_dy * 1.7)
                if step_sx ~= 0 or step_sy ~= 0 then
                    send_udp(string.format("scroll 0 0 %d %d\n", step_sx, step_sy))
                end
            end
        end
    end

    local function handle_3f_gestures(cx, cy, now)
        if sm.three_finger_swiped then return end

        local dx = cx - sm.three_finger_start_cx
        local dy = cy - sm.three_finger_start_cy
        local adx = math.abs(dx)
        local ady = math.abs(dy)

        if adx >= 45 or ady >= 45 then
            sm.three_finger_swiped = true
            sm.gesture_fired = true
            if ady > adx then
                if dy < 0 then
                    send_udp("KEY mission_control\n")
                    show_toast("[ 3F: MISSION CONTROL ]")
                    log("SM: 3F Swipe Up -> Mission Control\n")
                else
                    send_udp("KEY ctrl_down\n")
                    show_toast("[ 3F: APP WINDOWS ]")
                    log("SM: 3F Swipe Down -> App Exposé\n")
                end
            else
                if dx < 0 then
                    send_udp("KEY ctrl_right\n")
                    show_toast("[ 3F: NEXT SPACE ]")
                    log("SM: 3F Swipe Left -> Next Space\n")
                else
                    send_udp("KEY ctrl_left\n")
                    show_toast("[ 3F: PREV SPACE ]")
                    log("SM: 3F Swipe Right -> Prev Space\n")
                end
            end
        end
    end

    local function handle_4f_gestures(active_list, cx, cy, now)
        if sm.four_finger_swiped then return end

        local s0 = sm.slots[active_list[1]]
        local s2 = sm.slots[active_list[3]] or sm.slots[active_list[2]]
        local cur_span = math.sqrt((s0.x - s2.x)^2 + (s0.y - s2.y)^2)
        local span_delta = cur_span - sm.four_initial_span

        if span_delta < -80 then
            sm.four_finger_swiped = true
            sm.gesture_fired = true
            send_udp("KEY launchpad\n")
            show_toast("[ 4F PINCH: LAUNCHPAD ]")
            log("SM: 4F Pinch -> Launchpad\n")
            return
        end

        local dx = cx - sm.four_finger_start_cx
        local dy = cy - sm.four_finger_start_cy
        local adx = math.abs(dx)
        local ady = math.abs(dy)

        if ady >= 50 and ady > adx then
            sm.four_finger_swiped = true
            sm.gesture_fired = true
            if dy < 0 then
                send_udp("KEY mission_control\n")
                show_toast("[ 4F: MISSION CONTROL ]")
                log("SM: 4F Swipe Up -> Mission Control\n")
            else
                send_udp("KEY show_desktop\n")
                show_toast("[ 4F: SHOW DESKTOP ]")
                log("SM: 4F Swipe Down -> Show Desktop\n")
            end
        elseif adx >= 55 and adx > ady then
            sm.four_finger_swiped = true
            sm.gesture_fired = true
            if dx < 0 then
                send_udp("KEY ctrl_right\n")
                show_toast("[ 4F: NEXT DESKTOP ]")
                log("SM: 4F Swipe Left -> Next Desktop\n")
            else
                send_udp("KEY ctrl_left\n")
                show_toast("[ 4F: PREV DESKTOP ]")
                log("SM: 4F Swipe Right -> Prev Desktop\n")
            end
        end
    end

    local function evaluate_frame(now)
        local active_list = {}
        for s_idx, s in pairs(sm.slots) do
            if s.active then
                table.insert(active_list, s_idx)
            end
        end
        table.sort(active_list)
        local active_count = #active_list

        local cx, cy = 0.0, 0.0
        if active_count > 0 then
            local sum_x, sum_y = 0.0, 0.0
            for _, s_idx in ipairs(active_list) do
                local s = sm.slots[s_idx]
                sum_x = sum_x + s.x
                sum_y = sum_y + s.y
            end
            cx = sum_x / active_count
            cy = sum_y / active_count
        end

        -- Track per-slot displacement
        for _, s_idx in ipairs(active_list) do
            local s = sm.slots[s_idx]
            if s.is_new then
                s.start_x = s.x
                s.start_y = s.y
                s.prev_x = s.x
                s.prev_y = s.y
                s.max_disp = 0.0
                s.is_new = false
            else
                local disp = math.sqrt((s.x - s.start_x)^2 + (s.y - s.start_y)^2)
                if disp > s.max_disp then s.max_disp = disp end
                if disp > sm.session_max_disp then sm.session_max_disp = disp end
            end
        end

        -- 1. Session Release: All contacts lifted
        if sm.session_active and active_count == 0 then
            local session_dur = now - sm.session_start_time
            local max_disp = sm.session_max_disp

            -- Tap gating invariant: duration < 300ms, displacement < 25px, no continuous gesture fired
            if session_dur < 0.300 and max_disp < 25.0 and not sm.gesture_fired then
                local peak = sm.peak_contacts
                if peak == 1 then
                    handle_1f_tap(sm.session_start_cx, sm.session_start_cy, now)
                elseif peak == 2 then
                    send_udp("rclick_cur 0 0\n")
                    show_toast("[ RIGHT CLICK ]")
                    log("SM: 2-Finger Tap (peak=2) -> Right Click\n")
                elseif peak == 3 then
                    send_udp("mclick_cur 0 0\n")
                    show_toast("[ MIDDLE CLICK ]")
                    log("SM: 3-Finger Tap (peak=3) -> Middle Click\n")
                elseif peak >= 4 then
                    send_udp("KEY mission_control\n")
                    show_toast("[ MISSION CONTROL ]")
                    log("SM: 4-Finger Tap (peak=4) -> Mission Control\n")
                end
            else
                if sm.dragging_active then
                    sm.dragging_active = false
                    send_udp("mouse_up 0 0\n")
                    show_toast("[ DRAG END ]")
                    sm.last_tap_time = 0.0
                    log("SM: Drag released (mouse up)\n")
                end
            end

            sm.session_active = false
            sm.committed_mode = nil
            sm.peak_contacts = 0
            sm.gesture_fired = false
            sm.dragging_active = false
            sm.initial_span_set = false
            sm.three_start_set = false
            sm.four_start_set = false
            sm.filter:reset()
            sm.cursor_accum:reset()
            sm.scroll_accum:reset()
            sm.update_hud(0)
            return
        end

        -- 2. Session Start: 0 -> >0 contacts
        if not sm.session_active and active_count > 0 then
            sm.session_active = true
            sm.session_start_time = now
            sm.settle_deadline = now + 0.035 -- 35ms landing settling window
            sm.peak_contacts = active_count
            sm.session_start_cx = cx
            sm.session_start_cy = cy
            sm.session_prev_cx = cx
            sm.session_prev_cy = cy
            sm.session_max_disp = 0.0
            sm.committed_mode = nil
            sm.gesture_fired = false
            sm.two_finger_scrolled = false
            sm.two_finger_pinched = false
            sm.three_finger_swiped = false
            sm.four_finger_swiped = false
            sm.initial_span_set = false
            sm.three_start_set = false
            sm.four_start_set = false
            sm.filter:reset()
            sm.cursor_accum:reset()
            sm.scroll_accum:reset()

            if active_count == 1 then
                local dt_tap = now - sm.last_tap_time
                local dist_tap = math.sqrt((cx - sm.last_tap_x)^2 + (cy - sm.last_tap_y)^2)
                sm.is_tap_drag_candidate = (dt_tap <= 0.280 and dist_tap < 50)
            else
                sm.is_tap_drag_candidate = false
            end

            if active_count == 2 then
                local s0 = sm.slots[active_list[1]]
                local s1 = sm.slots[active_list[2]]
                sm.initial_span = math.sqrt((s0.x - s1.x)^2 + (s0.y - s1.y)^2)
                sm.initial_span_set = true
            elseif active_count == 3 then
                sm.three_finger_start_cx = cx
                sm.three_finger_start_cy = cy
                sm.three_start_set = true
            elseif active_count >= 4 then
                sm.four_finger_start_cx = cx
                sm.four_finger_start_cy = cy
                local s0 = sm.slots[active_list[1]]
                local s2 = sm.slots[active_list[3]] or sm.slots[active_list[2]]
                sm.four_initial_span = math.sqrt((s0.x - s2.x)^2 + (s0.y - s2.y)^2)
                sm.four_start_set = true
            end

            sm.update_hud(active_count)
            -- INVARIANT: Zero movement or scroll emitted on initial landing (clutching)!
            return
        end

        -- 3. Session Active: Contacts down
        if sm.session_active and active_count > 0 then
            if active_count > sm.peak_contacts then
                sm.peak_contacts = active_count
                sm.settle_deadline = now + 0.035 -- extend settling window for arriving contact
                sm.committed_mode = nil
                sm.update_hud(active_count)
            end

            if active_count == 2 and not sm.initial_span_set then
                local s0 = sm.slots[active_list[1]]
                local s1 = sm.slots[active_list[2]]
                sm.initial_span = math.sqrt((s0.x - s1.x)^2 + (s0.y - s1.y)^2)
                sm.initial_span_set = true
            elseif active_count == 3 and not sm.three_start_set then
                sm.three_finger_start_cx = cx
                sm.three_finger_start_cy = cy
                sm.three_start_set = true
            elseif active_count >= 4 and not sm.four_start_set then
                sm.four_finger_start_cx = cx
                sm.four_finger_start_cy = cy
                local s0 = sm.slots[active_list[1]]
                local s2 = sm.slots[active_list[3]] or sm.slots[active_list[2]]
                sm.four_initial_span = math.sqrt((s0.x - s2.x)^2 + (s0.y - s2.y)^2)
                sm.four_start_set = true
            end

            -- Landing settling window check
            if now < sm.settle_deadline then
                sm.session_prev_cx = cx
                sm.session_prev_cy = cy
                return
            end

            -- Settled: Commit gesture mode
            if sm.committed_mode == nil then
                sm.committed_mode = active_count
                if active_count == 1 then
                    if sm.is_tap_drag_candidate and not sm.dragging_active then
                        sm.dragging_active = true
                        send_udp("mouse_down 0 0\n")
                        show_toast("[ DRAG ACTIVE ]")
                        log("SM: Tap-to-drag engaged\n")
                    end
                    sm.last_move_time = now
                    sm.prev_ema_dx = 0.0
                    sm.prev_ema_dy = 0.0
                elseif active_count == 2 then
                    sm.two_finger_scrolled = false
                    sm.two_finger_pinched = false
                elseif active_count == 3 then
                    sm.three_finger_swiped = false
                elseif active_count >= 4 then
                    sm.four_finger_swiped = false
                end
            end

            -- Execute settled mode
            if sm.committed_mode == 1 and active_count == 1 then
                handle_1f_motion(sm.slots[active_list[1]], now)
            elseif sm.committed_mode == 2 and active_count == 2 then
                handle_2f_motion(sm.slots[active_list[1]], sm.slots[active_list[2]], cx, cy, now)
            elseif sm.committed_mode == 3 and active_count == 3 and sm.caps.native_3f_4f then
                handle_3f_gestures(cx, cy, now)
            elseif sm.committed_mode >= 4 and active_count >= 4 and sm.caps.native_3f_4f then
                handle_4f_gestures(active_list, cx, cy, now)
            end

            sm.session_prev_cx = cx
            sm.session_prev_cy = cy
        end
    end

    --- Main event intake function: processes an evdev input_event
    function sm.process_event(ev_type, ev_code, ev_value, now)
        if ev_type == EV_ABS then
            if ev_code == ABS_MT_SLOT then
                sm.current_slot = ev_value
                ensure_slot(sm.current_slot)
            elseif ev_code == ABS_MT_TRACKING_ID then
                ensure_slot(sm.current_slot)
                local s = sm.slots[sm.current_slot]
                if ev_value >= 0 then
                    s.active = true
                    s.id = ev_value
                    s.is_new = true
                    s.max_disp = 0.0
                else
                    s.active = false
                    s.id = -1
                end
            elseif ev_code == ABS_MT_POSITION_X then
                ensure_slot(sm.current_slot)
                sm.slots[sm.current_slot].x = ev_value
            elseif ev_code == ABS_MT_POSITION_Y then
                ensure_slot(sm.current_slot)
                sm.slots[sm.current_slot].y = ev_value
            end
            -- Strictly buffer: zero action mid-frame during EV_ABS!
            return false

        elseif ev_type == EV_KEY then
            if ev_code == BTN_TOUCH and ev_value == 0 then
                for _, s in pairs(sm.slots) do
                    s.active = false
                end
            end
            return false

        elseif ev_type == EV_SYN then
            if ev_code == SYN_DROPPED then
                -- Kernel buffer dropped: reset active slots cleanly
                for _, s in pairs(sm.slots) do
                    s.active = false
                end
                sm.session_active = false
                sm.committed_mode = nil
                sm.filter:reset()
                sm.cursor_accum:reset()
                sm.scroll_accum:reset()
                return false
            elseif ev_code == SYN_REPORT then
                -- Frame boundary: evaluate gestures
                evaluate_frame(now)
                return true
            end
        end

        return false
    end

    function sm.reset()
        sm.slots = {}
        sm.session_active = false
        sm.committed_mode = nil
        sm.peak_contacts = 0
        sm.gesture_fired = false
        sm.dragging_active = false
        sm.filter:reset()
        sm.cursor_accum:reset()
        sm.scroll_accum:reset()
    end

    return sm
end

return M
