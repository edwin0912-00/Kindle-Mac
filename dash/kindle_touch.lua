local ffi = require('ffi')
ffi.cdef[[
    typedef long time_t;
    typedef long suseconds_t;
    struct timeval {
        time_t tv_sec;
        suseconds_t tv_usec;
    };
    struct input_event {
        struct timeval time;
        uint16_t type;
        uint16_t code;
        int32_t value;
    };
    struct pollfd {
        int fd;
        short events;
        short revents;
    };
    int open(const char *pathname, int flags);
    int read(int fd, void *buf, size_t count);
    int close(int fd);
    int poll(struct pollfd *fds, unsigned long nfds, int timeout);
    int ioctl(int fd, unsigned long request, ...);
    int gettimeofday(struct timeval *tv, void *tz);
    int usleep(unsigned int useconds);

    int socket(int domain, int type, int protocol);
    int sendto(int sockfd, const void *buf, size_t len, int flags,
               const void *dest_addr, unsigned int addrlen);
    int htons(int hostshort);
    unsigned int inet_addr(const char *cp);
    struct in_addr {
        unsigned int s_addr;
    };
    struct sockaddr_in {
        short sin_family;
        unsigned short sin_port;
        struct in_addr sin_addr;
        char sin_zero[8];
    };
]]

local EVIOCGRAB = 0x40044590
local O_RDONLY = 0
local O_NONBLOCK = 2048
local O_CLOEXEC = 524288

-- Close inherited descriptors 3..64 so no leaked grabs or child fds exist!
for fd = 3, 64 do
    ffi.C.close(fd)
end

local touch_fd = -1
for retry = 1, 10 do
    touch_fd = ffi.C.open('/dev/input/event1', O_RDONLY + O_NONBLOCK + O_CLOEXEC)
    if touch_fd >= 0 then
        local rc = ffi.C.ioctl(touch_fd, EVIOCGRAB, ffi.cast('void*', 1))
        if rc == 0 then break end
        ffi.C.close(touch_fd)
        touch_fd = -1
    end
    ffi.C.usleep(100000) -- 100ms wait
end

if touch_fd < 0 then
    touch_fd = ffi.C.open('/dev/input/event1', O_RDONLY + O_NONBLOCK + O_CLOEXEC)
    if touch_fd < 0 then
        print('Failed to open touch /dev/input/event1 after retries')
        os.exit(1)
    end
    ffi.C.ioctl(touch_fd, EVIOCGRAB, ffi.cast('void*', 1))
end

local pwr_fd = ffi.C.open('/dev/input/event0', O_RDONLY + O_NONBLOCK + O_CLOEXEC)

local fds = ffi.new('struct pollfd[2]')
fds[0].fd = touch_fd
fds[0].events = 1 -- POLLIN
local nfds = 1

if pwr_fd >= 0 then
    fds[1].fd = pwr_fd
    fds[1].events = 1 -- POLLIN
    nfds = 2
end

local URL_BASE = 'http://__MAC_IP__:__PORT__/__TOKEN__'
local ev = ffi.new('struct input_event')
local tv_tmp = ffi.new('struct timeval')

local function get_now()
    ffi.C.gettimeofday(tv_tmp, nil)
    return tonumber(tv_tmp.tv_sec) + tonumber(tv_tmp.tv_usec) / 1000000.0
end

-- Forward declarations of all local functions to guarantee zero nil-call runtime crashes!
local render_app_bar, render_dock, render_keyboard, set_dock_visible, set_keyboard_visible
local set_app_bar_visible, toggle_dock, toggle_app_bar, clear_screen_and_info
local trigger_button_clear, trigger_short_clear, trigger_enter_cascade, trigger_app_switch_cascade
local cancel_cascade_refresh, handle_key_tap, handle_app_bar_tap

-- Load auto-generated keyboard layout hitboxes
local ok_kb, kb_layouts = pcall(dofile, '/mnt/us/documents/kb_layout.lua')
if not ok_kb then kb_layouts = nil end

-- SCREEN GEOMETRY
local DOCK_Y = 1540
local KB_Y = 1120
local DESKTOP_H_CLOSED = 1540
local DESKTOP_H_OPEN = 1120

local dock_visible = true
local keyboard_visible = false
local app_bar_visible = false
local app_bar_buttons = {}
local app_bar_page = 0
local app_bar_total_pages = 1
local lang = 'en'
local shift_active = false
local cmd_active = false
local opt_active = false
local ctrl_active = false
local refresh_mode = 'DU'
local touch_mode = '1f' -- '1f' = 1-finger scroll; '2f' = 2-finger scroll / 1-finger drag
local current_layout = 'en_normal'
local scroll_invert = false

-- Read initial refresh_mode if present
local init_mf = io.open('/dev/shm/refresh_mode', 'r')
if init_mf then
    local m = init_mf:read('*a'):gsub('%s+', '')
    if m == 'A2' or m == 'DU' or m == 'GL16' then refresh_mode = m end
    init_mf:close()
end

local init_kb = io.open('/dev/shm/keyboard_visible', 'w')
if init_kb then init_kb:write("0\n"); init_kb:close() end

local curr_x, curr_y = 0, 0
local start_x, start_y = 0, 0
local touching = false
local has_start = false
local touch_start_time = 0
local hold_triggered = false
local single_scrolled = false
local single_dragged = false
local last_single_scroll_x = 0
local last_single_scroll_y = 0
local last_scroll_time = 0

local track_last_x = 0
local track_last_y = 0
local track_moved = false
local track_dragging = false
local last_track_tap_time = 0
local last_track_tap_x = 0
local last_track_tap_y = 0

local current_slot = 0
local slot_x = {}
local slot_y = {}
local active_slots = {}

local two_finger_active = false
local two_finger_scrolled = false
local two_finger_start_time = 0
local two_finger_rclick_fired = false
local two_finger_start_cx = 0
local two_finger_start_cy = 0
local two_finger_last_x = 0
local two_finger_last_y = 0
local two_finger_initial_span = 0
local two_finger_pinched = false
local has_two_finger_start = false

local three_finger_active = false
local three_finger_swiped = false
local three_finger_start_time = 0
local three_finger_start_cx = 0
local three_finger_start_cy = 0

local four_finger_active = false
local four_finger_swiped = false
local four_finger_start_time = 0
local four_finger_start_cx = 0
local four_finger_start_cy = 0

local scroll_activity_counter = 0

local last_touch_up_time = 0
local last_tap_time = 0
local last_tap_x, last_tap_y = 0, 0
local last_dock_tap_time = 0
local last_auto_clear_time = get_now()
local last_touch_activity_time = get_now()
local last_typing_time = 0
local cascade_queue = {}
local last_hb_time = 0

local log_f = io.open('/tmp/touch.log', 'w')
if log_f then log_f:write('Kindle Zonal Touch & Control Dock Driver Started (9-button bar v2)!\n'); log_f:flush() end

local function show_toast(msg)
    if log_f then log_f:write('[Toast] ' .. tostring(msg) .. '\n'); log_f:flush() end
end

local function execute_cascade_refresh(refresh_type, desc)
    last_auto_clear_time = get_now()
    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write('GC16_FAST\n'); f:close() end
    if log_f then
        log_f:write(string.format('[Cascade] Refresh: %s (%s)\n', refresh_type or 'GC16_FAST', desc or ''))
        log_f:flush()
    end
end

trigger_enter_cascade = function()
    local now = get_now()
    if log_f then log_f:write('[Cascade] Enter key cascade (0s, +2.0s, +5.0s)\n'); log_f:flush() end
    local filtered = {}
    for _, item in ipairs(cascade_queue) do
        if not item.is_enter then table.insert(filtered, item) end
    end
    cascade_queue = filtered

    -- Stage 1: immediate (0s)
    execute_cascade_refresh("GC16_FAST", "Enter: Immediate (1/3)")
    -- Stage 2: 2.0s
    table.insert(cascade_queue, { due = now + 2.0, type = "GC16_FAST", desc = "Enter: Step 2/3 (+2.0s)", is_enter = true })
    -- Stage 3: 5.0s
    table.insert(cascade_queue, { due = now + 5.0, type = "GC16_FAST", desc = "Enter: Step 3/3 (+5.0s)", is_enter = true })
end

trigger_app_switch_cascade = function(second_delay)
    local now = get_now()
    local delay = second_delay or 1.8
    if log_f then log_f:write(string.format('[Cascade] App switch cascade (0s, +%.1fs)\n', delay)); log_f:flush() end
    local filtered = {}
    for _, item in ipairs(cascade_queue) do
        if not item.is_app_switch then table.insert(filtered, item) end
    end
    cascade_queue = filtered

    -- Stage 1: immediate (0s)
    execute_cascade_refresh("GC16_FAST", "App Switch: Immediate (1/2)")
    -- Stage 2: 1.8s
    table.insert(cascade_queue, { due = now + delay, type = "GC16_FAST", desc = string.format("App Switch: Step 2/2 (+%.1fs)", delay), is_app_switch = true })
end

cancel_cascade_refresh = function()
    if #cascade_queue > 0 then
        cascade_queue = {}
        if log_f then log_f:write('[Cascade] Cancelled by active typing\n'); log_f:flush() end
    end
end

trigger_button_clear = function()
    last_auto_clear_time = get_now()
    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write('CLEAR\n'); f:close() end
    if log_f then log_f:write('Button Tap -> Clean Refresh Triggered\n'); log_f:flush() end
end

trigger_short_clear = function()
    last_auto_clear_time = get_now()
    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write('GC16_FAST\n'); f:close() end
    if log_f then log_f:write('Auto 15s -> Short Clear Triggered\n'); log_f:flush() end
end

local udp_fd = ffi.C.socket(2, 2, 0) -- AF_INET=2, SOCK_DGRAM=2
local dest_addr = ffi.new('struct sockaddr_in')
dest_addr.sin_family = 2
dest_addr.sin_port = ffi.C.htons(8092)
dest_addr.sin_addr.s_addr = ffi.C.inet_addr('__MAC_IP__')
local dest_len = ffi.sizeof(dest_addr)

local function send_udp(cmd)
    if udp_fd >= 0 then
        -- 0x40 = MSG_DONTWAIT: non-blocking UDP send
        ffi.C.sendto(udp_fd, cmd, #cmd, 0x40, ffi.cast('const void*', dest_addr), dest_len)
    end
end

local function post_touch(t, x, y, dx, dy)
    if t == "scroll" then
        local sx = scroll_invert and -(dx or 0) or (dx or 0)
        local sy = scroll_invert and -(dy or 0) or (dy or 0)
        send_udp(string.format("scroll %d %d %d %d\n", x, y, sx, sy))
    elseif t == "tap" then
        send_udp(string.format("click %d %d 1\n", x, y))
    elseif t == "dbl" then
        send_udp(string.format("tap2 %d %d\n", x, y))
    elseif t == "press" or t == "rclick" then
        send_udp(string.format("rclick %d %d\n", x, y))
    elseif t == "mclick" then
        send_udp(string.format("mclick %d %d\n", x, y))
    elseif t == "drag" then
        send_udp(string.format("drag %d %d %d %d\n", x, y, dx or 0, dy or 0))
    elseif t == "move" then
        send_udp(string.format("move %d %d\n", x, y))
    elseif t == "rel_move" then
        send_udp(string.format("rel_move %d %d\n", x or 0, y or 0))
    elseif t == "rel_drag" then
        send_udp(string.format("rel_drag %d %d\n", x or 0, y or 0))
    elseif t == "click_cur" then
        send_udp(string.format("click_cur %d 0\n", x or 1))
    elseif t == "rclick_cur" then
        send_udp("rclick_cur 0 0\n")
    elseif t == "mouse_down" then
        send_udp("mouse_down 0 0\n")
    elseif t == "mouse_up" then
        send_udp("mouse_up 0 0\n")
    elseif t == "warp_center" then
        send_udp("warp_center 0 0\n")
    else
        local fx = (t == "scroll" and scroll_invert) and -(dx or 0) or (dx or 0)
        local fy = (t == "scroll" and scroll_invert) and -(dy or 0) or (dy or 0)
        local payload = (dx and dy) and string.format('{"t":"%s","x":%d,"y":%d,"dx":%d,"dy":%d}', t, x, y, fx, fy) or string.format('{"t":"%s","x":%d,"y":%d}', t, x, y)
        os.execute(string.format("curl -s -m 1 -X POST -H 'Content-Type: application/json' -d '%s' '%s/touch' >/dev/null 2>&1 &", payload, URL_BASE))
    end
end

local function render_dock()
    if not dock_visible then return end
    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write('DOCK\n'); f:close() end
end

local function set_dock_visible(vis)
    dock_visible = vis

    if not vis then
        -- Entering Fullscreen: close App Bar if open, so no buttons remain
        if app_bar_visible then
            app_bar_visible = false
        end
    end

    local base_h = keyboard_visible and KB_Y or (vis and DOCK_Y or 1648)
    local vh = app_bar_visible and (base_h - 80) or base_h

    local vf = io.open('/dev/shm/viewport_h', 'w')
    if vf then vf:write(tostring(vh) .. '\n'); vf:close() end

    local target_pt = keyboard_visible and (app_bar_visible and 490 or 530) or (app_bar_visible and 700 or (vis and 740 or 794))
    send_udp(string.format("WIN_FIT %d\n", target_pt))

    os.execute(string.format("curl -s -m 2 -X POST -H 'Content-Type: application/json' -d '{\"h\":%d}' '%s/viewport' >/dev/null 2>&1 &", vh, URL_BASE))

    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write(vis and 'DOCK_SHOW\n' or 'DOCK_HIDE\n'); f:close() end

    if vis then
        show_toast("[ DOCK RESTORED ]")
        if log_f then log_f:write('Dock: RESTORED\n'); log_f:flush() end
    else
        show_toast("[ FULL SCREEN: DOCK HIDDEN ]")
        if log_f then log_f:write('Dock: HIDDEN (Fullscreen)\n'); log_f:flush() end
    end
end

local function toggle_dock()
    set_dock_visible(not dock_visible)
end

local function clean_exit(reason)
    if log_f then
        log_f:write(string.format('EXIT triggered: %s\n', reason or 'unknown'))
        log_f:flush()
        log_f:close()
    end
    if touch_fd >= 0 then
        ffi.C.ioctl(touch_fd, EVIOCGRAB, ffi.cast('void*', 0))
        ffi.C.close(touch_fd)
    end
    if pwr_fd >= 0 then ffi.C.close(pwr_fd) end
    if udp_fd >= 0 then
        send_udp("APP_TO_MAC_ALL\n")
        send_udp("EXIT\n")
        ffi.C.close(udp_fd)
    end
    os.execute(string.format("curl -s -m 1 -X POST '%s/exit' >/dev/null 2>&1; touch /tmp/native_display.stop; killall -9 curl 2>/dev/null; /mnt/us/libkh/bin/fbink -q -f -k; lipc-set-prop com.lab126.appmgrd start app://com.lab126.booklet.home 2>/dev/null &", URL_BASE))
    os.exit(0)
end

local function toggle_invert()
    os.execute(string.format("curl -s -m 1 -X POST '%s/invert' >/dev/null 2>&1 &", URL_BASE))
    show_toast("[ INVERT TOGGLED ]")
    if log_f then log_f:write('Dock: INVERT toggled\n'); log_f:flush() end
end

local function toggle_warmth()
    local p = io.popen("lipc-get-prop com.lab126.powerd currentAmberLevel 2>/dev/null")
    local cur = p and tonumber(p:read("*a")) or 0
    if p then p:close() end
    local nxt = (cur > 0) and 0 or 18
    os.execute(string.format("lipc-set-prop com.lab126.powerd currentAmberLevel %d 2>/dev/null", nxt))
    local msg = (nxt > 0) and string.format("[ WARMTH: ON (%d/24) ]", nxt) or "[ WARMTH: OFF ]"
    show_toast(msg)
    if log_f then log_f:write(string.format('Dock: WARMTH toggled: %d -> %d\n', cur, nxt)); log_f:flush() end
end

local function adjust_warmth_by(delta)
    local p = io.popen("lipc-get-prop com.lab126.powerd currentAmberLevel 2>/dev/null")
    local cur = p and tonumber(p:read("*a")) or 0
    if p then p:close() end
    local nxt = cur + delta
    if nxt > 24 then nxt = 24 end
    if nxt < 0 then nxt = 0 end
    os.execute(string.format("lipc-set-prop com.lab126.powerd currentAmberLevel %d 2>/dev/null", nxt))
    local bar = string.rep("=", math.floor(nxt / 2.4 + 0.5)) .. string.rep("-", 10 - math.floor(nxt / 2.4 + 0.5))
    show_toast(string.format("[ WARMTH: %s %d/24 ]", bar, nxt))
    if log_f then log_f:write(string.format('Gesture: Warmth adjusted %d -> %d\n', cur, nxt)); log_f:flush() end
end

local function adjust_light()
    local p = io.popen("lipc-get-prop com.lab126.powerd flIntensity 2>/dev/null")
    local cur = p and tonumber(p:read("*a")) or 12
    if p then p:close() end

    local nxt = 0
    if cur < 6 then nxt = 8
    elseif cur < 14 then nxt = 16
    elseif cur < 22 then nxt = 24
    else nxt = 0 end

    os.execute(string.format("lipc-set-prop com.lab126.powerd flIntensity %d 2>/dev/null", nxt))
    show_toast(string.format("[ LIGHT: %d / 24 ]", nxt))
    if log_f then log_f:write(string.format('Dock: LIGHT adjusted: %d -> %d\n', cur, nxt)); log_f:flush() end
end

local function adjust_light_by(delta)
    local p = io.popen("lipc-get-prop com.lab126.powerd flIntensity 2>/dev/null")
    local cur = p and tonumber(p:read("*a")) or 12
    if p then p:close() end
    local nxt = cur + delta
    if nxt > 24 then nxt = 24 end
    if nxt < 0 then nxt = 0 end
    os.execute(string.format("lipc-set-prop com.lab126.powerd flIntensity %d 2>/dev/null", nxt))
    local bar = string.rep("=", math.floor(nxt / 2.4 + 0.5)) .. string.rep("-", 10 - math.floor(nxt / 2.4 + 0.5))
    show_toast(string.format("[ LIGHT: %s %d/24 ]", bar, nxt))
    if log_f then log_f:write(string.format('Gesture: Light adjusted %d -> %d\n', cur, nxt)); log_f:flush() end
end

local function cycle_speed()
    if refresh_mode == "DU" then
        refresh_mode = "A2"
    elseif refresh_mode == "A2" then
        refresh_mode = "GL16"
    else
        refresh_mode = "DU"
    end
    local mf = io.open('/dev/shm/refresh_mode', 'w')
    if mf then mf:write(refresh_mode); mf:close() end

    render_dock()

    local desc = (refresh_mode == "A2" and "TURBO A2 (14 FPS)" or (refresh_mode == "GL16" and "HQ GL16 (4 FPS)" or "SMOOTH DU (10 FPS)"))
    show_toast(string.format("[ SPEED: %s ]", desc))
    if log_f then log_f:write(string.format('Dock: Speed cycled -> %s\n', desc)); log_f:flush() end
end

local function toggle_touch_mode()
    touch_mode = (touch_mode == "1f" and "2f" or "1f")
    render_dock()
    if touch_mode == "2f" then
        post_touch("warp_center", 0, 0)
        show_toast("[ MODE: TRACKPAD MOUSE (Relative) ]")
    else
        show_toast("[ MODE: iPHONE TOUCH (Direct) ]")
    end
    if log_f then log_f:write(string.format('Dock: Touch mode toggled -> %s\n', touch_mode)); log_f:flush() end
end

local b64_table = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local function base64_encode(data)
    return ((data:gsub('.', function(x) 
        local r, b = '', x:byte()
        for i = 8, 1, -1 do r = r .. (b % 2^i - b % 2^(i-1) > 0 and '1' or '0') end
        return r
    end) .. '0000'):gsub('%d%d%d?%d?%d?%d?', function(x)
        if #x < 6 then return '' end
        local c = 0
        for i = 1, 6 do if x:sub(i,i) == '1' then c = c + 2^(6-i) end end
        return b64_table:sub(c+1, c+1)
    end) .. ({ '', '==', '=' })[#data % 3 + 1])
end

local current_rot = 0
local function toggle_rotate()
    current_rot = (current_rot == 0) and 90 or ((current_rot == 90) and 270 or 0)
    local desc = (current_rot == 0) and "PORTRAIT (0°)" or ((current_rot == 90) and "LANDSCAPE (90°)" or "LANDSCAPE (270°)")
    show_toast(string.format("[ ROTATE: %s ]", desc))
    os.execute(string.format("curl -s -m 2 -X POST -H 'Content-Type: application/json' -d '{\"rot\":%d}' '%s/rotate' >/dev/null 2>&1 &", current_rot, URL_BASE))
    send_udp(string.format("ROTATE %d\n", current_rot))
    trigger_app_switch_cascade(1.8)
    if log_f then log_f:write(string.format('Dock: ROTATE -> %s\n', desc)); log_f:flush() end
end

local function clear_screen_and_info()
    local p_batt = io.popen("lipc-get-prop com.lab126.powerd battLevel 2>/dev/null")
    local batt = p_batt and tonumber(p_batt:read("*a")) or 80
    if p_batt then p_batt:close() end

    local p_fl = io.popen("lipc-get-prop com.lab126.powerd flIntensity 2>/dev/null")
    local fl = p_fl and tonumber(p_fl:read("*a")) or 12
    if p_fl then p_fl:close() end

    local p_w = io.popen("lipc-get-prop com.lab126.powerd currentAmberLevel 2>/dev/null")
    local w = p_w and tonumber(p_w:read("*a")) or 0
    if p_w then p_w:close() end

    -- Full clean e-ink flash to wipe ghosting via refresh_trigger
    last_auto_clear_time = get_now()
    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write('FULL_CLEAR\n'); f:close() end

    local desc = (refresh_mode == "A2" and "TURBO A2" or (refresh_mode == "DU" and "SMOOTH DU" or "HQ GL16"))
    show_toast(string.format("[ BATT: %d%% | %s | LIGHT: %d | WARM: %d ]", batt, desc, fl, w))
    if log_f then log_f:write('Dock: CLEAR -> Screen Refreshed\n'); log_f:flush() end
end

local function render_keyboard()
    current_layout = string.format('%s_%s', lang, shift_active and 'shift' or 'normal')
    local klf = io.open('/dev/shm/keyboard_layout', 'w')
    if klf then klf:write(current_layout .. '\n'); klf:close() end
    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write('KEYBOARD\n'); f:close() end
end

local function get_app_bar_y()
    local base_h = keyboard_visible and KB_Y or (dock_visible and DOCK_Y or 1648)
    return base_h - 80
end

local function get_max_desktop_y()
    if app_bar_visible then
        return get_app_bar_y()
    elseif keyboard_visible then
        return KB_Y
    elseif dock_visible then
        return DOCK_Y
    else
        return 1648
    end
end

local function parse_app_bar_buttons()
    app_bar_buttons = {}
    local f = io.open('/dev/shm/app_bar_info.txt', 'r')
    if not f then return end
    for line in f:lines() do
        local p, tp = line:match('^#PAGE%s+(%d+)%s+(%d+)')
        if p and tp then
            app_bar_page = tonumber(p)
            app_bar_total_pages = tonumber(tp)
        else
            local x0, x1, id = line:match('(%d+)%s+(%d+)%s+(.+)')
            if x0 and x1 and id then
                id = id:gsub('^%s+', ''):gsub('%s+$', '')
                table.insert(app_bar_buttons, {x0 = tonumber(x0), x1 = tonumber(x1), id = id})
            end
        end
    end
    f:close()
end

local function render_app_bar()
    local p = (app_bar_page >= 0) and app_bar_page or 0
    os.execute(string.format("curl -s -m 2 '%s/app_bar_info.txt?page=%d' -o /dev/shm/app_bar_info.txt 2>/dev/null", URL_BASE, p))
    parse_app_bar_buttons()
    local draw_p = (app_bar_page >= 0) and app_bar_page or p
    os.execute(string.format("curl -s -m 2 '%s/app_bar.png?page=%d' -o /dev/shm/app_bar.png 2>/dev/null", URL_BASE, draw_p))
    local f = io.open('/dev/shm/refresh_trigger', 'w')
    if f then f:write('APP_BAR\n'); f:close() end
end

local function set_app_bar_visible(vis)
    app_bar_visible = vis
    if vis and app_bar_page < 0 then app_bar_page = 0 end
    local base_h = keyboard_visible and KB_Y or (dock_visible and DOCK_Y or 1648)
    local vh = vis and (base_h - 80) or base_h

    local vf = io.open('/dev/shm/viewport_h', 'w')
    if vf then vf:write(tostring(vh) .. '\n'); vf:close() end

    local target_pt = keyboard_visible and (vis and 490 or 530) or (vis and 700 or (dock_visible and 740 or 794))
    send_udp(string.format("WIN_FIT %d\n", target_pt))

    os.execute(string.format("curl -s -m 2 -X POST -H 'Content-Type: application/json' -d '{\"h\":%d}' '%s/viewport' >/dev/null 2>&1 &", vh, URL_BASE))

    if vis then
        render_app_bar()
        show_toast("[ APPS: Tap App to Move to Kindle ]")
        if log_f then log_f:write('App Bar: OPEN\n'); log_f:flush() end
    else
        local f = io.open('/dev/shm/refresh_trigger', 'w')
        if f then f:write('APP_BAR_CLOSE\n'); f:close() end
        show_toast("[ APPS CLOSED ]")
        if log_f then log_f:write('App Bar: CLOSED\n'); log_f:flush() end
    end
end

local function toggle_app_bar()
    set_app_bar_visible(not app_bar_visible)
end

local function handle_app_bar_tap(x, y)
    local hit = nil
    for _, b in ipairs(app_bar_buttons) do
        if x >= b.x0 and x <= b.x1 then
            hit = b
            break
        end
    end
    if not hit then return end

    if log_f then log_f:write(string.format('App Bar Tapped: id=%s\n', hit.id)); log_f:flush() end

    local aby = get_app_bar_y()

    if hit.id == "close" then
        set_app_bar_visible(false)
    elseif hit.id == "prev_page" or hit.id == "<" then
        if app_bar_page <= 0 then
            app_bar_page = math.max(0, (app_bar_total_pages or 1) - 1)
        else
            app_bar_page = app_bar_page - 1
        end
        render_app_bar()
    elseif hit.id == "next_page" or hit.id == ">" then
        if app_bar_page >= (app_bar_total_pages or 1) - 1 then
            app_bar_page = 0
        else
            app_bar_page = app_bar_page + 1
        end
        render_app_bar()
    elseif hit.id == "mac" then
        send_udp("APP_TO_MAC\n")
        show_toast("[ APP MOVED TO MAC SCREEN ]")
        os.execute(string.format("curl -s -m 2 -X POST -H 'Content-Type: application/json' -d '{\"action\":\"send_to_mac\"}' '%s/app' >/dev/null 2>&1 &", URL_BASE))
    elseif hit.id == "next" then
        send_udp("APP_NEXT\n")
        show_toast("[ NEXT APP -> KINDLE ]")
        os.execute(string.format("curl -s -m 2 -X POST -H 'Content-Type: application/json' -d '{\"action\":\"next\"}' '%s/app' >/dev/null 2>&1 &", URL_BASE))
    else
        local app_name = hit.id
        send_udp(string.format("APP %s\n", app_name))
        show_toast(string.format("[ APP: %s -> KINDLE ]", app_name))
        local esc_name = app_name:gsub('"', '\\"')
        os.execute(string.format("curl -s -m 2 -X POST -H 'Content-Type: application/json' -d '{\"name\":\"%s\"}' '%s/app' >/dev/null 2>&1 &", esc_name, URL_BASE))
    end
    trigger_app_switch_cascade(1.8)
end

local function set_keyboard_visible(vis)
    keyboard_visible = vis
    local kbf = io.open('/dev/shm/keyboard_visible', 'w')
    if kbf then kbf:write(vis and "1\n" or "0\n"); kbf:close() end

    local base_h = vis and KB_Y or (dock_visible and DOCK_Y or 1648)
    local vh = app_bar_visible and (base_h - 80) or base_h

    local vf = io.open('/dev/shm/viewport_h', 'w')
    if vf then vf:write(tostring(vh)); vf:close() end

    local target_pt = vis and (app_bar_visible and 490 or 530) or (dock_visible and 740 or 794)
    send_udp(string.format("WIN_FIT %d\n", target_pt))

    os.execute(string.format("curl -s -m 2 -X POST -H 'Content-Type: application/json' -d '{\"h\":%d}' '%s/viewport' >/dev/null 2>&1 &", vh, URL_BASE))

    if vis then
        render_keyboard()
        if app_bar_visible then render_app_bar() end
        if dock_visible then render_dock() end
        show_toast("[ KEYBOARD: OPEN ]")
        if log_f then log_f:write('Keyboard: OPEN\n'); log_f:flush() end
    else
        local f = io.open('/dev/shm/refresh_trigger', 'w')
        if f then f:write('KEYBOARD_CLOSED\n'); f:close() end
        if app_bar_visible then render_app_bar() end
        if dock_visible then render_dock() end
        show_toast("[ KEYBOARD: CLOSED ]")
        if log_f then log_f:write('Keyboard: CLOSED\n'); log_f:flush() end
    end
end

local function post_type(text, key)
    if key and key ~= '' then
        send_udp(string.format("KEY %s\n", key))
    else
        local b64 = base64_encode(text)
        if b64 and b64 ~= '' then
            send_udp(string.format("TYPE %s\n", b64))
        end
    end
end

local function handle_key_tap(x, y)
    local rel_x = x
    local rel_y = y - KB_Y
    local layout = kb_layouts and kb_layouts[current_layout]
    if not layout then return end

    local hit = nil
    for _, k in ipairs(layout) do
        if rel_x >= k.x0 and rel_x <= k.x1 and rel_y >= k.y0 and rel_y <= k.y1 then
            hit = k
            break
        end
    end

    if not hit then return end

    local act = hit.action
    if log_f then log_f:write(string.format('Key Pressed: [%s] (action=%s)\n', hit.label, act)); log_f:flush() end

    if act == "hide" then
        set_keyboard_visible(false)
    elseif act == "shift" then
        shift_active = not shift_active
        render_keyboard()
    elseif act == "lang" then
        lang = (lang == "en" and "ua" or "en")
        render_keyboard()
        show_toast(lang == "ua" and "[ LAYOUT: UKRAINIAN ]" or "[ LAYOUT: ENGLISH ]")
    elseif act == "cmd" then
        cmd_active = not cmd_active
        show_toast(cmd_active and "[ CMD: ON ]" or "[ CMD: OFF ]")
    elseif act == "opt" then
        opt_active = not opt_active
        show_toast(opt_active and "[ OPT: ON ]" or "[ OPT: OFF ]")
    elseif act == "ctrl" then
        ctrl_active = not ctrl_active
        show_toast(ctrl_active and "[ CTRL: ON ]" or "[ CTRL: OFF ]")
    else
        if cmd_active and (act == "c" or act == "v" or act == "z" or act == "a" or act == "s" or act == "w" or act == "q") then
            post_type("", "cmd_" .. act)
            cmd_active = false
            last_typing_time = get_now()
            cancel_cascade_refresh()
        elseif act == "enter" then
            post_type("", act)
            trigger_enter_cascade()
        elseif act == "esc" or act == "tab" or act == "backspace" or act == "space" or act == "up" or act == "down" or act == "left" or act == "right" then
            post_type("", act)
            last_typing_time = get_now()
            cancel_cascade_refresh()
        else
            post_type(act, nil)
            last_typing_time = get_now()
            cancel_cascade_refresh()
            if shift_active then
                shift_active = false
                render_keyboard()
            end
        end
    end
end

-- =========================================================================
-- MAIN EVENT LOOP
-- =========================================================================
set_dock_visible(true)

while true do
    if io.open('/tmp/native_display.stop', 'r') then
        clean_exit('file /tmp/native_display.stop')
    end

    local r = ffi.C.poll(fds, nfds, 40)
    if r > 0 then
        -- 1. Hardware Power Button -> Instant exit
        if nfds > 1 and bit.band(fds[1].revents, 1) ~= 0 then
            while ffi.C.read(pwr_fd, ev, 16) == 16 do
                if ev.type == 1 and ev.code == 116 and ev.value == 1 then
                    clean_exit('hardware power button')
                end
            end
        end

        -- 2. Touchscreen Input
        if bit.band(fds[0].revents, 1) ~= 0 then
            last_touch_activity_time = get_now()
            while ffi.C.read(touch_fd, ev, 16) == 16 do
                if ev.type == 1 and ev.code == 330 and ev.value == 0 then
                    -- Kernel BTN_TOUCH 0: Physical screen released with zero fingers
                    active_slots = {}
                    two_finger_active = false
                    two_finger_scrolled = false
                    two_finger_rclick_fired = false
                    two_finger_pinched = false
                    three_finger_active = false
                    three_finger_swiped = false
                    four_finger_active = false
                    four_finger_swiped = false
                    touching = false
                    has_start = false
                    hold_triggered = false
                    single_scrolled = false
                    single_dragged = false
                    track_dragging = false
                    track_moved = false
                elseif ev.type == 0 and ev.code == 3 then
                    -- SYN_DROPPED: Kernel buffer overflowed, reset state cleanly
                    active_slots = {}
                    touching = false
                    has_start = false
                elseif ev.type == 3 then -- EV_ABS
                    if ev.code == 47 then -- ABS_MT_SLOT
                        current_slot = ev.value
                    elseif ev.code == 53 then -- ABS_MT_POSITION_X
                        curr_x = ev.value
                        slot_x[current_slot] = curr_x
                        if not has_start then start_x = curr_x end
                    elseif ev.code == 54 then -- ABS_MT_POSITION_Y
                        curr_y = ev.value
                        slot_y[current_slot] = curr_y
                        if not has_start then start_y = curr_y end
                    elseif ev.code == 57 then -- ABS_MT_TRACKING_ID
                        local now = get_now()
                        if ev.value >= 0 then
                            -- Finger down
                            active_slots[current_slot] = true
                            local count = 0
                            for _, _ in pairs(active_slots) do count = count + 1 end

                            if count >= 4 then
                                four_finger_active = true
                                three_finger_active = false
                                two_finger_active = false
                                touching = false
                                hold_triggered = false
                                single_scrolled = false
                                single_dragged = false
                                four_finger_swiped = false
                                four_finger_start_time = now

                                local s0_x = slot_x[0] or curr_x
                                local s0_y = slot_y[0] or curr_y
                                local s1_x = slot_x[1] or curr_x
                                local s1_y = slot_y[1] or curr_y
                                local s2_x = slot_x[2] or curr_x
                                local s2_y = slot_y[2] or curr_y
                                local s3_x = slot_x[3] or curr_x
                                local s3_y = slot_y[3] or curr_y
                                four_finger_start_cx = (s0_x + s1_x + s2_x + s3_x) / 4
                                four_finger_start_cy = (s0_y + s1_y + s2_y + s3_y) / 4
                                show_toast("[ 4 FINGERS DETECTED ]")

                            elseif count == 3 and not four_finger_active then
                                three_finger_active = true
                                two_finger_active = false
                                touching = false
                                hold_triggered = false
                                single_scrolled = false
                                single_dragged = false
                                three_finger_swiped = false
                                three_finger_start_time = now

                                local s0_x = slot_x[0] or curr_x
                                local s0_y = slot_y[0] or curr_y
                                local s1_x = slot_x[1] or curr_x
                                local s1_y = slot_y[1] or curr_y
                                local s2_x = slot_x[2] or curr_x
                                local s2_y = slot_y[2] or curr_y
                                three_finger_start_cx = (s0_x + s1_x + s2_x) / 3
                                three_finger_start_cy = (s0_y + s1_y + s2_y) / 3
                            elseif count == 2 and not three_finger_active and not four_finger_active then
                                two_finger_active = true
                                touching = false
                                hold_triggered = false
                                single_scrolled = false
                                single_dragged = false
                                two_finger_scrolled = false
                                two_finger_rclick_fired = false
                                two_finger_pinched = false
                                two_finger_start_time = now
                                has_two_finger_start = false

                                local s0_x = slot_x[0] or curr_x
                                local s0_y = slot_y[0] or curr_y
                                local s1_x = slot_x[1] or curr_x
                                local s1_y = slot_y[1] or curr_y
                                two_finger_start_cx = (s0_x + s1_x) / 2
                                two_finger_start_cy = (s0_y + s1_y) / 2
                                two_finger_last_x = two_finger_start_cx
                                two_finger_last_y = two_finger_start_cy
                                two_finger_initial_span = math.sqrt((s0_x - s1_x)^2 + (s0_y - s1_y)^2)
                            elseif count == 1 and not two_finger_active and not three_finger_active then
                                touching = true
                                has_start = false
                                hold_triggered = false
                                single_scrolled = false
                                single_dragged = false
                                track_moved = false
                                touch_start_time = now
                            end
                        else
                            -- Finger lifted
                            active_slots[current_slot] = nil
                            local count = 0
                            for _, _ in pairs(active_slots) do count = count + 1 end

                            if two_finger_active and count < 2 then
                                local now = get_now()
                                local duration = now - two_finger_start_time
                                if not two_finger_scrolled and not two_finger_pinched and not two_finger_rclick_fired and duration <= 0.60 then
                                    local max_y = get_max_desktop_y()
                                    if two_finger_start_cy < max_y then
                                        two_finger_rclick_fired = true
                                        if touch_mode == "2f" then
                                            post_touch("rclick_cur", 0, 0)
                                            show_toast("[ RIGHT CLICK ]")
                                            if log_f then log_f:write('Trackpad: 2-Finger Tap -> Right Click at cursor\n'); log_f:flush() end
                                        else
                                            post_touch("rclick", two_finger_start_cx, two_finger_start_cy)
                                            show_toast("[ RIGHT CLICK ]")
                                            if log_f then log_f:write(string.format('Touch: 2-Finger Tap -> Right Click at (%d,%d)\n', two_finger_start_cx, two_finger_start_cy)); log_f:flush() end
                                        end
                                    end
                                end
                                two_finger_active = false
                                has_two_finger_start = false
                            end

                            if count == 0 then
                                if four_finger_active then
                                    four_finger_active = false
                                    if not four_finger_swiped and (now - four_finger_start_time < 0.40) then
                                        post_type("", "mission_control")
                                        show_toast("[ MISSION CONTROL ]")
                                        if log_f then log_f:write('4-Finger Tap: Mission Control\n'); log_f:flush() end
                                    end
                                end

                                if three_finger_active then
                                    three_finger_active = false
                                    if not three_finger_swiped and (now - three_finger_start_time < 0.40) then
                                        post_touch("mclick", three_finger_start_cx, three_finger_start_cy)
                                        show_toast("[ MIDDLE CLICK ]")
                                        if log_f then log_f:write(string.format('3-Finger Tap: Middle-Click at (%d,%d)\n', three_finger_start_cx, three_finger_start_cy)); log_f:flush() end
                                    end
                                end

                                two_finger_active = false
                                two_finger_scrolled = false
                                two_finger_rclick_fired = false
                                two_finger_pinched = false
                                three_finger_active = false
                                three_finger_swiped = false
                                four_finger_active = false
                                four_finger_swiped = false

                                if touching then
                                    touching = false
                                    local touch_duration = now - touch_start_time
                                    local dt_lift = now - last_touch_up_time
                                    last_touch_up_time = now

                                    -- Hardware contact chatter debounce: ignore micro-bounces (<15ms duration and <15ms lift)
                                    if dt_lift < 0.015 and touch_duration < 0.008 then
                                        has_start = false
                                        hold_triggered = false
                                        if log_f then log_f:write(string.format('Contact chatter ignored (dt_lift=%.3f, dur=%.3f)\n', dt_lift, touch_duration)); log_f:flush() end
                                    elseif hold_triggered then
                                        hold_triggered = false
                                        has_start = false
                                    elseif has_start then
                                        has_start = false
                                        local dx = curr_x - start_x
                                        local dy = curr_y - start_y
                                        local adx = math.abs(dx)
                                        local ady = math.abs(dy)
                                        local dist = math.sqrt(dx * dx + dy * dy)

                                        -- 1. EMERGENCY GESTURE: Swipe up from bottom edge -> Exit
                                        if start_y > 1580 and dy < -70 and ady > adx then
                                            clean_exit('bottom swipe up')

                                        -- 2. DOCK ZONE (active ONLY when dock_visible is true!)
                                        elseif dock_visible and ((keyboard_visible and start_y >= 1540) or (not keyboard_visible and start_y >= 1530)) then
                                            if now - last_dock_tap_time > 0.15 then
                                                last_dock_tap_time = now
                                                local btn_idx = math.floor((start_x - 8) / 122.6)
                                                if btn_idx <= 0 then
                                                    -- Button 0: [ INVERT ]
                                                    toggle_invert()
                                                elseif btn_idx == 1 then
                                                    -- Button 1: [ APPS ]
                                                    toggle_app_bar()
                                                elseif btn_idx == 2 then
                                                    -- Button 2: [ ROTATE ]
                                                    toggle_rotate()
                                                elseif btn_idx == 3 then
                                                    -- Button 3: [ LIGHT ]
                                                    adjust_light()
                                                elseif btn_idx == 4 then
                                                    -- Button 4: [ SPEED ]
                                                    cycle_speed()
                                                elseif btn_idx == 5 then
                                                    -- Button 5: [ SCROLL MODE ]
                                                    toggle_touch_mode()
                                                elseif btn_idx == 6 then
                                                    -- Button 6: [ WINDOWS ]
                                                    show_toast("[ MISSION CONTROL ]")
                                                    send_udp("KEY windows\n")
                                                    if log_f then log_f:write('Dock: WINDOWS (Mission Control)\n'); log_f:flush() end
                                                elseif btn_idx == 7 then
                                                    -- Button 7: [ CLEAR ]
                                                    clear_screen_and_info()
                                                elseif btn_idx == 8 then
                                                    -- Button 8: [ KEYPAD / HIDE ]
                                                    set_keyboard_visible(not keyboard_visible)
                                                else
                                                    -- Button 9: [ HIDE / SHOW ]
                                                    toggle_dock()
                                                end
                                                if btn_idx ~= 7 then
                                                    trigger_button_clear()
                                                end
                                            end

                                        -- 2.5 CORNER SHOW DOCK BUTTON (when dock is hidden, tap corner x >= 1140, y >= 1580)
                                        elseif (not dock_visible) and start_x >= 1140 and start_y >= 1580 then
                                            if now - last_dock_tap_time > 0.15 then
                                                last_dock_tap_time = now
                                                toggle_dock()
                                                trigger_button_clear()
                                            end

                                        -- 3. ON-SCREEN KEYBOARD (KB_Y <= y < 1540, when visible)
                                        elseif keyboard_visible and start_y >= KB_Y and start_y < 1540 then
                                            if dy > 60 and ady > adx then
                                                set_keyboard_visible(false)
                                            else
                                                handle_key_tap(start_x, start_y)
                                            end

                                        -- 3.5 APP BAR ZONE (aby <= y < aby + 80, when visible)
                                        elseif app_bar_visible and start_y >= get_app_bar_y() and start_y < (get_app_bar_y() + 80) then
                                            handle_app_bar_tap(start_x, start_y)

                                        -- 4. EDGE SWIPES (ONLY when dist >= 35 along the extreme bezel edges!)
                                        -- Top Bezel swipe (start_y < 35 and dist >= 35) -> Warmth
                                        elseif start_y < 35 and dist >= 35 then
                                            if adx > ady then
                                                local delta = math.floor(dx / 40)
                                                if delta == 0 then delta = (dx > 0) and 2 or -2 end
                                                adjust_warmth_by(delta)
                                            elseif dy > 45 and ady > adx then
                                                toggle_warmth()
                                            end

                                        -- Side Bezel swipe (start_x < 30 or start_x > 1206, dist >= 35) -> Brightness
                                        elseif (start_x < 30 or start_x > 1206) and dist >= 35 and ady > adx then
                                            local delta = math.floor(-dy / 40)
                                            if delta == 0 then delta = (dy < 0) and 2 or -2 end
                                            adjust_light_by(delta)

                                        -- 5. DESKTOP VIEWPORT AREA (100% OF THE REMAINING SCREEN!)
                                        else
                                            if touch_mode == "2f" then
                                                if track_dragging then
                                                    track_dragging = false
                                                    post_touch("mouse_up", 0, 0)
                                                    show_toast("[ DRAG END ]")
                                                    if log_f then log_f:write('Trackpad: Drag finished (mouse up)\n'); log_f:flush() end
                                                elseif track_moved then
                                                    if log_f then log_f:write('Trackpad: Move finished\n'); log_f:flush() end
                                                else
                                                    -- TAP at exact touched coordinate!
                                                    local dt_tap = now - last_track_tap_time
                                                    local dx_tap = math.abs(start_x - last_track_tap_x)
                                                    local dy_tap = math.abs(start_y - last_track_tap_y)
                                                    if dt_tap <= 0.35 and dx_tap < 60 and dy_tap < 60 then
                                                        post_touch("dbl", start_x, start_y)
                                                        last_track_tap_time = 0
                                                        show_toast("[ DOUBLE CLICK ]")
                                                        if log_f then log_f:write(string.format('Trackpad: Double Click at (%d, %d)\n', start_x, start_y)); log_f:flush() end
                                                    else
                                                        post_touch("tap", start_x, start_y)
                                                        last_track_tap_time = now
                                                        last_track_tap_x = start_x
                                                        last_track_tap_y = start_y
                                                        show_toast("[ CLICK ]")
                                                        if log_f then log_f:write(string.format('Trackpad: Click at (%d, %d)\n', start_x, start_y)); log_f:flush() end
                                                    end
                                                end
                                            elseif single_scrolled then
                                                if log_f then log_f:write('Grab Scroll Finished\n'); log_f:flush() end
                                            else
                                                -- 1F iPHONE TOUCH MODE: Clean click on tap!
                                                if dist < 65 then
                                                    local dt_tap = now - last_tap_time
                                                    local dx_tap = math.abs(start_x - last_tap_x)
                                                    local dy_tap = math.abs(start_y - last_tap_y)
                                                    if dt_tap <= 0.35 and dx_tap < 60 and dy_tap < 60 then
                                                        post_touch("dbl", start_x, start_y)
                                                        last_tap_time = 0
                                                        show_toast("[ DOUBLE CLICK ]")
                                                        if log_f then log_f:write(string.format('Desktop Double-Click at (%d, %d)\n', start_x, start_y)); log_f:flush() end
                                                    else
                                                        post_touch("tap", start_x, start_y)
                                                        last_tap_time = now
                                                        last_tap_x = start_x
                                                        last_tap_y = start_y
                                                        if log_f then log_f:write(string.format('Desktop Tap at (%d, %d)\n', start_x, start_y)); log_f:flush() end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                else
                                    has_start = false
                                    hold_triggered = false
                                    single_scrolled = false
                                    single_dragged = false
                                end
                            end
                        end
                    end
                elseif ev.type == 0 and ev.code == 3 then -- SYN_DROPPED
                    active_slots = {}
                    touching = false
                    two_finger_active = false
                    has_start = false
                    hold_triggered = false
                    single_scrolled = false
                    single_dragged = false
                elseif ev.type == 0 and ev.code == 0 then -- SYN_REPORT
                    local now = get_now()
                    if touching and not has_start and curr_x > 0 and curr_y > 0 then
                        start_x = curr_x
                        start_y = curr_y
                        has_start = true
                        last_single_scroll_x = curr_x
                        last_single_scroll_y = curr_y
                        track_last_x = curr_x
                        track_last_y = curr_y

                        -- Instantly transfer mouse pointer to where user pressed on desktop (ONLY in 1f mode!)
                        local max_y = get_max_desktop_y()
                        local in_corner = (not dock_visible) and (start_x >= 1140 and start_y >= 1580)
                        if touch_mode ~= "2f" and start_y < max_y and not in_corner then
                            post_touch("move", start_x, start_y)
                        end

                        -- In trackpad mode: detect tap-to-drag (finger down within 280ms of previous tap)
                        if touch_mode == "2f" and start_y < get_max_desktop_y() then
                            if (now - last_track_tap_time <= 0.28) and (math.abs(curr_x - last_track_tap_x) < 55) and (math.abs(curr_y - last_track_tap_y) < 55) then
                                track_dragging = true
                                post_touch("mouse_down", 0, 0)
                                show_toast("[ DRAGGING... ]")
                                if log_f then log_f:write('Trackpad: Dragging started via tap-and-drag\n'); log_f:flush() end
                            end
                        end
                    end

                    -- FOUR-FINGER MAC NAVIGATION GESTURES
                    if four_finger_active and not four_finger_swiped then
                        local s0_x = slot_x[0] or curr_x; local s0_y = slot_y[0] or curr_y
                        local s1_x = slot_x[1] or curr_x; local s1_y = slot_y[1] or curr_y
                        local s2_x = slot_x[2] or curr_x; local s2_y = slot_y[2] or curr_y
                        local s3_x = slot_x[3] or curr_x; local s3_y = slot_y[3] or curr_y
                        local cx = (s0_x + s1_x + s2_x + s3_x) / 4
                        local cy = (s0_y + s1_y + s2_y + s3_y) / 4
                        local dx = cx - four_finger_start_cx
                        local dy = cy - four_finger_start_cy
                        local adx = math.abs(dx)
                        local ady = math.abs(dy)

                        if ady >= 50 and ady > adx then
                            four_finger_swiped = true
                            if dy < 0 then
                                post_type("", "mission_control")
                                show_toast("[ 4F: MISSION CONTROL ]")
                                if log_f then log_f:write('4-Finger Swipe Up: Mission Control\n'); log_f:flush() end
                            else
                                post_type("", "show_desktop")
                                show_toast("[ 4F: SHOW DESKTOP ]")
                                if log_f then log_f:write('4-Finger Swipe Down: Show Desktop\n'); log_f:flush() end
                            end
                        elseif adx >= 55 and adx > ady then
                            four_finger_swiped = true
                            if dx < 0 then
                                post_type("", "ctrl_right")
                                show_toast("[ 4F: NEXT DESKTOP ]")
                                if log_f then log_f:write('4-Finger Swipe Left: Next Desktop\n'); log_f:flush() end
                            else
                                post_type("", "ctrl_left")
                                show_toast("[ 4F: PREV DESKTOP ]")
                                if log_f then log_f:write('4-Finger Swipe Right: Prev Desktop\n'); log_f:flush() end
                            end
                        end

                    -- THREE-FINGER MAC NAVIGATION GESTURES
                    elseif three_finger_active and not three_finger_swiped then
                        local s0_x = slot_x[0] or curr_x
                        local s0_y = slot_y[0] or curr_y
                        local s1_x = slot_x[1] or curr_x
                        local s1_y = slot_y[1] or curr_y
                        local s2_x = slot_x[2] or curr_x
                        local s2_y = slot_y[2] or curr_y
                        local cx = (s0_x + s1_x + s2_x) / 3
                        local cy = (s0_y + s1_y + s2_y) / 3
                        local dx = cx - three_finger_start_cx
                        local dy = cy - three_finger_start_cy
                        local adx = math.abs(dx)
                        local ady = math.abs(dy)

                        if adx >= 45 or ady >= 45 then
                            three_finger_swiped = true
                            if ady > adx then
                                if dy < 0 then
                                    post_type("", "mission_control")
                                    show_toast("[ MISSION CONTROL ]")
                                    if log_f then log_f:write('3-Finger Swipe Up: Mission Control\n'); log_f:flush() end
                                else
                                    post_type("", "ctrl_down")
                                    show_toast("[ APP WINDOWS ]")
                                    if log_f then log_f:write('3-Finger Swipe Down: App Windows\n'); log_f:flush() end
                                end
                            else
                                if dx < 0 then
                                    post_type("", "ctrl_right")
                                    show_toast("[ DESKTOP -> ]")
                                    if log_f then log_f:write('3-Finger Swipe Left: Next Desktop\n'); log_f:flush() end
                                else
                                    post_type("", "ctrl_left")
                                    show_toast("[ <- DESKTOP ]")
                                    if log_f then log_f:write('3-Finger Swipe Right: Prev Desktop\n'); log_f:flush() end
                                end
                            end
                        end

                    -- LIVE TWO-FINGER SCROLLING & PINCH-TO-ZOOM
                    elseif two_finger_active then
                        local s0_x = slot_x[0] or curr_x
                        local s0_y = slot_y[0] or curr_y
                        local s1_x = slot_x[1] or curr_x
                        local s1_y = slot_y[1] or curr_y
                        local cx = (s0_x + s1_x) / 2
                        local cy = (s0_y + s1_y) / 2

                        if not has_two_finger_start then
                            two_finger_start_cx = cx
                            two_finger_start_cy = cy
                            two_finger_last_x = cx
                            two_finger_last_y = cy
                            two_finger_initial_span = math.sqrt((s0_x - s1_x)^2 + (s0_y - s1_y)^2)
                            has_two_finger_start = true
                        end

                        -- Radial pinch-to-zoom detection
                        local span = math.sqrt((s0_x - s1_x)^2 + (s0_y - s1_y)^2)
                        local d_span = span - two_finger_initial_span
                        local move_dist = math.sqrt((cx - two_finger_start_cx)^2 + (cy - two_finger_start_cy)^2)

                        if not two_finger_scrolled and math.abs(d_span) > 75 and math.abs(d_span) > move_dist * 1.5 then
                            two_finger_pinched = true
                            if d_span > 0 then
                                post_type("", "cmd_plus")
                                show_toast("[ ZOOM IN (+) ]")
                                if log_f then log_f:write('2-Finger Pinch: Zoom In\n'); log_f:flush() end
                            else
                                post_type("", "cmd_minus")
                                show_toast("[ ZOOM OUT (-) ]")
                                if log_f then log_f:write('2-Finger Pinch: Zoom Out\n'); log_f:flush() end
                            end
                            two_finger_initial_span = span
                        elseif not two_finger_pinched then
                            if not two_finger_scrolled then
                                if move_dist >= 35 then
                                    two_finger_scrolled = true
                                    scroll_activity_counter = scroll_activity_counter + 1
                                    local ddx = cx - two_finger_last_x
                                    local ddy = cy - two_finger_last_y
                                    post_touch("scroll", cx, cy, ddx, ddy)
                                    two_finger_last_x = cx
                                    two_finger_last_y = cy
                                    last_scroll_time = now
                                    if log_f then log_f:write(string.format('2F Scroll Start: dx=%d dy=%d\n', ddx, ddy)); log_f:flush() end
                                end
                            else
                                local ddx = cx - two_finger_last_x
                                local ddy = cy - two_finger_last_y
                                if (math.abs(ddy) >= 3 or math.abs(ddx) >= 3) and (now - last_scroll_time >= 0.015) then
                                    scroll_activity_counter = scroll_activity_counter + 1
                                    post_touch("scroll", cx, cy, ddx, ddy)
                                    two_finger_last_x = cx
                                    two_finger_last_y = cy
                                    last_scroll_time = now
                                end
                            end
                        end

                    -- LIVE SINGLE-FINGER SCROLLING / iPHONE GRAB (in 1f mode)
                    elseif touching and has_start and touch_mode == "1f" then
                        local max_y = get_max_desktop_y()
                        local in_corner = (not dock_visible) and (start_x >= 1140 and start_y >= 1580)
                        if start_y < max_y and not in_corner and not (start_y < 35 and not single_scrolled) and not ((start_x < 35 or start_x > 1200) and not single_scrolled) then
                            if not single_scrolled then
                                local dist = math.sqrt((curr_x - start_x)^2 + (curr_y - start_y)^2)
                                if dist >= 38 then
                                    single_scrolled = true
                                    scroll_activity_counter = scroll_activity_counter + 1
                                    local ddx = curr_x - last_single_scroll_x
                                    local ddy = curr_y - last_single_scroll_y
                                    post_touch("scroll", curr_x, curr_y, ddx, ddy)
                                    last_single_scroll_x = curr_x
                                    last_single_scroll_y = curr_y
                                    last_scroll_time = now
                                    if log_f then log_f:write(string.format('1F Live Grab Start: dx=%d dy=%d\n', ddx, ddy)); log_f:flush() end
                                end
                            else
                                local ddx = curr_x - last_single_scroll_x
                                local ddy = curr_y - last_single_scroll_y
                                if (math.abs(ddy) >= 3 or math.abs(ddx) >= 3) and (now - last_scroll_time >= 0.015) then
                                    scroll_activity_counter = scroll_activity_counter + 1
                                    post_touch("scroll", curr_x, curr_y, ddx, ddy)
                                    last_single_scroll_x = curr_x
                                    last_single_scroll_y = curr_y
                                    last_scroll_time = now
                                end
                            end
                        end

                    -- TRACKPAD MOUSE (in 2f mode)
                    elseif touching and has_start and touch_mode == "2f" then
                        local max_y = get_max_desktop_y()
                        local in_corner = (not dock_visible) and (start_x >= 1140 and start_y >= 1580)
                        if start_y < max_y and not in_corner and not (start_y < 35 and not track_moved) and not ((start_x < 35 or start_x > 1200) and not track_moved) then
                            local ddx = curr_x - track_last_x
                            local ddy = curr_y - track_last_y
                            local dist_from_start = math.sqrt((curr_x - start_x)^2 + (curr_y - start_y)^2)
                            if dist_from_start >= 8 then
                                track_moved = true
                            end
                            if (math.abs(ddx) >= 2 or math.abs(ddy) >= 2) and (now - last_scroll_time >= 0.010) then
                                if track_dragging then
                                    post_touch("rel_drag", ddx, ddy)
                                else
                                    post_touch("rel_move", ddx, ddy)
                                end
                                track_last_x = curr_x
                                track_last_y = curr_y
                                last_scroll_time = now
                            end
                        end
                    end
                end
            end
        end
    end

    -- ACTIVE TWO-FINGER HOLD TIMER (0.85s FOR RIGHT-CLICK IN DESKTOP AREA)
    local max_desktop_y = get_max_desktop_y()
    if two_finger_active and not two_finger_scrolled and not two_finger_rclick_fired then
        local s0_x = slot_x[0] or curr_x
        local s0_y = slot_y[0] or curr_y
        local s1_x = slot_x[1] or curr_x
        local s1_y = slot_y[1] or curr_y
        local cx = (s0_x + s1_x) / 2
        local cy = (s0_y + s1_y) / 2
        if cy < max_desktop_y then
            local move_dist = math.sqrt((cx - two_finger_start_cx)^2 + (cy - two_finger_start_cy)^2)
            local now = get_now()
            local duration = now - two_finger_start_time

            if move_dist < 35 and duration >= 0.85 then
                two_finger_rclick_fired = true
                if touch_mode == "2f" then
                    post_touch("rclick_cur", 0, 0)
                else
                    post_touch("rclick", cx, cy)
                end
                show_toast("[ RIGHT CLICK ]")
                if log_f then log_f:write(string.format('2-Finger Long Hold (%.2fs): Right-Click at (%d,%d)\n', duration, cx, cy)); log_f:flush() end
            end
        end
    end

    -- ACTIVE SINGLE-FINGER HOLD TIMER
    if touching and has_start and not hold_triggered and not single_scrolled and not single_dragged and not two_finger_active then
        local move_dist = math.sqrt((curr_x - start_x)^2 + (curr_y - start_y)^2)
        local now = get_now()
        local duration = now - touch_start_time

        -- A. Button 9 Long Hold when Dock is Visible (>= 1.1s) -> EXIT
        if dock_visible and start_x >= 1100 and start_y >= 1530 then
            if move_dist < 40 and duration >= 1.1 then
                hold_triggered = true
                clean_exit('hold EXIT button')
            end

        -- B. Corner Badge Long Hold when Dock is Hidden (>= 1.2s) -> EXIT
        elseif (not dock_visible) and start_x >= 1140 and start_y >= 1580 then
            if move_dist < 40 and duration >= 1.2 then
                hold_triggered = true
                clean_exit('hold corner EXIT button')
            end

        -- C. Desktop Area Long Hold (0.85s) -> RIGHT CLICK
        elseif start_y < max_desktop_y and start_y >= 35 and start_x >= 30 and start_x <= 1206 then
            local in_corner = (not dock_visible) and (start_x >= 1140 and start_y >= 1580)
            if not in_corner and move_dist < 32 and duration >= 0.85 then
                hold_triggered = true
                if touch_mode == "2f" then
                    post_touch("rclick_cur", 0, 0)
                else
                    post_touch("press", start_x, start_y)
                end
                show_toast("[ RIGHT CLICK ]")
                if log_f then log_f:write(string.format('1-Finger Long Hold (%.2fs): Right-Click\n', duration)); log_f:flush() end
            end
        end
    end

    -- SMART RESPONSIVE GHOSTING CLEANER (clears after scroll pauses)
    local now_idle = get_now()
    if scroll_activity_counter >= 12 and not touching and not two_finger_active and not three_finger_active then
        if now_idle - last_scroll_time >= 1.8 then
            scroll_activity_counter = 0
            trigger_short_clear()
            if log_f then log_f:write('Smart Anti-Ghosting: Auto GC16 clear after scrolling pause\n'); log_f:flush() end
        end
    end

    -- PERIODIC SHORT CLEAR (anti-ghosting sweep when idle)
    -- NEVER trigger when keyboard is visible! (Zero typing interruption)
    -- When keyboard is hidden, run every 60s of true inactivity
    if not keyboard_visible and (now_idle - last_auto_clear_time >= 60.0) then
        if not touching and not two_finger_active and not three_finger_active and (now_idle - last_touch_activity_time >= 10.0) and (now_idle - last_typing_time >= 20.0) then
            trigger_short_clear()
        end
    end

    -- WATCHDOG HEARTBEAT: update /dev/shm/touch_alive every 1.0s
    if now_idle - last_hb_time >= 1.0 then
        last_hb_time = now_idle
        local uf = io.open('/proc/uptime', 'r')
        if uf then
            local up_str = uf:read('*line')
            uf:close()
            local up_val = up_str and up_str:match('^(%S+)')
            if up_val then
                local hbf = io.open('/dev/shm/touch_alive', 'w')
                if hbf then
                    hbf:write(up_val .. '\n')
                    hbf:close()
                end
            end
        end
    end

    -- CASCADE REFRESH PROCESSOR (Enter key / App switch / Window moves)
    if #cascade_queue > 0 then
        local pending = {}
        for _, item in ipairs(cascade_queue) do
            if now_idle >= item.due then
                if now_idle - last_typing_time < 0.8 then
                    -- Defer while user is typing
                    item.due = now_idle + 1.2
                    table.insert(pending, item)
                else
                    execute_cascade_refresh(item.type, item.desc)
                end
            else
                table.insert(pending, item)
            end
        end
        cascade_queue = pending
    end
end
