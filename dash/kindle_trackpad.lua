-- =========================================================================
-- KINDLE WIRELESS TRACKPAD (Apple Magic Trackpad Ballistic Engine)
-- True relative clutching, Apple 3-tier ballistic acceleration,
-- tap-to-click at cursor, natural scrolling with axis locking.
-- =========================================================================

local ffi = require('ffi')
local bit = require('bit')

ffi.cdef[[
    int open(const char *pathname, int flags);
    int close(int fd);
    long read(int fd, void *buf, unsigned long count);
    int ioctl(int fd, unsigned long request, ...);
    struct input_event {
        long tv_sec;
        long tv_usec;
        uint16_t type;
        uint16_t code;
        int32_t value;
    };
    struct pollfd {
        int fd;
        short events;
        short revents;
    };
    int poll(struct pollfd *fds, unsigned long nfds, int timeout);

    int socket(int domain, int type, int protocol);
    int htons(int hostshort);
    uint32_t inet_addr(const char *cp);
    struct in_addr { uint32_t s_addr; };
    struct sockaddr_in {
        short sin_family;
        unsigned short sin_port;
        struct in_addr sin_addr;
        char sin_zero[8];
    };
    long sendto(int sockfd, const void *buf, size_t len, int flags,
                const void *dest_addr, unsigned int addrlen);
    int gettimeofday(void *tv, void *tz);
]]

local tv = ffi.new('int32_t[2]')
local function get_now()
    ffi.C.gettimeofday(tv, nil)
    return tonumber(tv[0]) + tonumber(tv[1]) * 1e-6
end

-- Deploy fills this in with the Mac's current LAN address.
local MAC_IP = '__MAC_IP__'
local MAC_PORT = 8092
local udp_fd = ffi.C.socket(2, 2, 0) -- AF_INET=2, SOCK_DGRAM=2
local dest_addr = ffi.new('struct sockaddr_in')
dest_addr.sin_family = 2
dest_addr.sin_port = ffi.C.htons(MAC_PORT)
dest_addr.sin_addr.s_addr = ffi.C.inet_addr(MAC_IP)
local dest_len = ffi.sizeof(dest_addr)

local function send_udp(cmd)
    if udp_fd >= 0 then
        ffi.C.sendto(udp_fd, cmd, #cmd, 0, ffi.cast('const void*', dest_addr), dest_len)
    end
end

-- Logging
local log_f = io.open('/tmp/trackpad.log', 'w')
if log_f then
    log_f:write(string.format('Apple Magic Trackpad Engine Started on Kindle! Target=%s:%d\n', MAC_IP, MAC_PORT))
    log_f:flush()
end

-- Input devices: /dev/input/event1 (Touchscreen) and /dev/input/event0 (Power key)
local touch_fd = ffi.C.open('/dev/input/event1', 0) -- O_RDONLY
if touch_fd < 0 then
    if log_f then log_f:write('ERROR: cannot open /dev/input/event1\n'); log_f:flush() end
    os.exit(1)
end

-- Exclusive device grab
local EVIOCGRAB = 0x40044590
ffi.C.ioctl(touch_fd, EVIOCGRAB, 1)

local pwr_fd = ffi.C.open('/dev/input/event0', 0)

local fds = ffi.new('struct pollfd[2]')
fds[0].fd = touch_fd
fds[0].events = 1 -- POLLIN
local nfds = 1

if pwr_fd >= 0 then
    fds[1].fd = pwr_fd
    fds[1].events = 1
    nfds = 2
end

local ev = ffi.new('struct input_event')

-- Clean Exit
local function clean_exit(reason)
    if log_f then log_f:write('Exiting Kindle Trackpad: ' .. (reason or 'normal') .. '\n'); log_f:flush() end
    ffi.C.ioctl(touch_fd, EVIOCGRAB, 0)
    ffi.C.close(touch_fd)
    if pwr_fd >= 0 then ffi.C.close(pwr_fd) end
    if udp_fd >= 0 then ffi.C.close(udp_fd) end
    os.execute("rm -f /tmp/trackpad.stop /tmp/native_display.stop")
    os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null")
    os.execute("/mnt/us/libkh/bin/fbink -q -f -k 2>/dev/null")
    os.execute("lipc-set-prop com.lab126.appmgrd start app://com.lab126.booklet.home 2>/dev/null")
    os.exit(0)
end

-- Hardware Brightness & Warmth Helpers
local function get_light()
    local f = io.popen("lipc-get-prop com.lab126.powerd flIntensity 2>/dev/null")
    if not f then return 0 end
    local val = tonumber(f:read("*a") or "0") or 0
    f:close()
    return val
end

local function set_light(v)
    if v < 0 then v = 0 end
    if v > 24 then v = 24 end
    os.execute(string.format("lipc-set-prop com.lab126.powerd flIntensity %d 2>/dev/null", v))
end

local function adjust_light_by(delta)
    local cur = get_light()
    local nxt = cur + delta
    set_light(nxt)
    os.execute(string.format("/mnt/us/libkh/bin/fbink -q -m -y 2 '[ BRIGHTNESS: %d/24 ]' 2>/dev/null &", nxt))
end

local function get_warmth()
    local f = io.popen("lipc-get-prop com.lab126.powerd flWarmth 2>/dev/null")
    if not f then return 0 end
    local val = tonumber(f:read("*a") or "0") or 0
    f:close()
    return val
end

local function set_warmth(v)
    if v < 0 then v = 0 end
    if v > 24 then v = 24 end
    os.execute(string.format("lipc-set-prop com.lab126.powerd flWarmth %d 2>/dev/null", v))
end

local function adjust_warmth_by(delta)
    local cur = get_warmth()
    local nxt = cur + delta
    set_warmth(nxt)
    os.execute(string.format("/mnt/us/libkh/bin/fbink -q -m -y 2 '[ WARMTH: %d/24 ]' 2>/dev/null &", nxt))
end

local function show_toast(msg)
    os.execute(string.format("/mnt/us/libkh/bin/fbink -q -m -y 2 '%s' 2>/dev/null &", msg))
end

local last_hud_count = -1
local function update_hud(count)
    if count > 4 then count = 4 end
    if count == last_hud_count then return end
    last_hud_count = count
    os.execute(string.format("/mnt/us/libkh/bin/fbink -q -a -W DU -g file=/mnt/us/documents/hud_%df.png,x=30,y=1455 2>/dev/null &", count))
end

local function full_screen_refresh()
    os.execute("/mnt/us/libkh/bin/fbink -q -f -s 2>/dev/null &")
    show_toast("[ SCREEN REFRESHED ]")
end

-- =========================================================================
-- -- =========================================================================
-- MULTI-TOUCH UNIVERSAL STATE MACHINE
-- =========================================================================
package.path = package.path .. ';/mnt/us/documents/?.lua;./?.lua;dash/?.lua'
local ok_sm, multitouch_sm = pcall(require, 'kindle_multitouch_sm')
if not ok_sm or not multitouch_sm then
    multitouch_sm = dofile('/mnt/us/documents/kindle_multitouch_sm.lua')
end

local sm = multitouch_sm.create({
    touch_fd = touch_fd,
    send_udp = send_udp,
    show_toast = show_toast,
    log = function(msg) if log_f then log_f:write(msg); log_f:flush() end end,
    on_exit = clean_exit,
    on_refresh = full_screen_refresh,
    adjust_warmth_by = adjust_warmth_by,
    adjust_light_by = adjust_light_by,
    update_hud = update_hud,
})

-- Initial HUD render
update_hud(0)

-- =========================================================================
-- MAIN EVENT LOOP
-- =========================================================================
while true do
    if io.open('/tmp/trackpad.stop', 'r') then
        clean_exit('file /tmp/trackpad.stop')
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

        -- 2. Touchscreen Input (buffered and evaluated by Universal State Machine)
        if bit.band(fds[0].revents, 1) ~= 0 then
            local now = get_now()
            while ffi.C.read(touch_fd, ev, 16) == 16 do
                sm.process_event(ev.type, ev.code, ev.value, now)
            end
        end
    end
end
