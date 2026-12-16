--[[--
Non-Blocking Background Subprocess Runner for KOReader (v2.9.0).

Eliminates UI-thread freezes on low-power E-Ink devices (2022 Kindle Scribe, Kindle Basic,
Paperwhite, Kobo, Android) during HTTPS quote/chart/news fetches by running network I/O
inside a forked KOReader child process (`ffi/util.runInSubProcess`) and polling the pipe
non-blockingly via `UIManager:scheduleIn`.

Design guarantees:
- Zero UI freeze while fetching (scrolling, tapping cards, switching tabs, or closing stays instant).
- Handles arbitrarily large payloads (>64 KB kernel pipe buffer) without deadlocking by polling
  both `isSubProcessDone(pid)` and `getNonBlockingReadSize(fd)`.
- Clean cancellation via `handle:cancel()` kills stale subprocesses and collects zombies so
  switching views/closing dialogs never leaks processes or file descriptors.
- Graceful synchronous fallback when `ffi/util.runInSubProcess` is unavailable (unit tests,
  or platforms where `fork()` fails).
--]]

local UIManager = require("ui/uimanager")
local logger = require("logger")

local TwseApi = require("twse_api")

local ok_ffi_util, ffiUtil = pcall(require, "ffi/util")
if not ok_ffi_util then
    ffiUtil = nil
end

local AsyncTask = {}

-- Allow tests to toggle subprocess mode explicitly
AsyncTask._force_sync = false

function AsyncTask.isSupported()
    if AsyncTask._force_sync then
        return false
    end
    return ffiUtil ~= nil
        and type(ffiUtil.runInSubProcess) == "function"
        and type(ffiUtil.writeToFD) == "function"
        and type(ffiUtil.isSubProcessDone) == "function"
        and type(ffiUtil.readAllFromFD) == "function"
        and type(ffiUtil.terminateSubProcess) == "function"
end

local function scheduleZombieCollector(pid, read_fd)
    local fd_ref = read_fd
    local tries = 0
    local collect
    collect = function()
        tries = tries + 1
        if ffiUtil.isSubProcessDone(pid) then
            if fd_ref then
                pcall(ffiUtil.readAllFromFD, fd_ref)
                fd_ref = nil
            end
            return
        end
        if fd_ref and ffiUtil.getNonBlockingReadSize then
            local avail = ffiUtil.getNonBlockingReadSize(fd_ref)
            if avail and avail ~= 0 then
                pcall(ffiUtil.readAllFromFD, fd_ref)
                fd_ref = nil
            end
        end
        if tries < 20 then
            UIManager:scheduleIn(0.5, collect)
        else
            pcall(ffiUtil.terminateSubProcess, pid)
            if fd_ref then
                pcall(ffiUtil.readAllFromFD, fd_ref)
                fd_ref = nil
            end
        end
    end
    UIManager:scheduleIn(0.5, collect)
end

--- Run `worker_fn()` asynchronously in a forked subprocess and deliver its JSON-serializable
-- result table to `on_done(result_table, err_str)` on the UI thread.
-- Returns a handle `{ cancel = function(self) ... end, is_running = function(self) ... end }`.
function AsyncTask.run(worker_fn, on_done)
    local cancelled = false
    local running = true
    local active_pid = nil
    local active_fd = nil
    local poll_fn = nil

    local handle = {}
    function handle:is_running()
        return running and not cancelled
    end
    function handle:cancel()
        if cancelled then return end
        cancelled = true
        running = false
        if poll_fn and UIManager and UIManager.unschedule then
            UIManager:unschedule(poll_fn)
            poll_fn = nil
        end
        if active_pid and ffiUtil then
            local pid_to_kill = active_pid
            local fd_to_close = active_fd
            active_pid = nil
            active_fd = nil
            pcall(ffiUtil.terminateSubProcess, pid_to_kill)
            scheduleZombieCollector(pid_to_kill, fd_to_close)
        end
    end

    local function runSyncFallback()
        local function exec()
            if cancelled then return end
            local ok, res, err = pcall(worker_fn)
            running = false
            if cancelled then return end
            if ok then
                if on_done then on_done(res, err) end
            else
                if on_done then on_done(nil, tostring(res)) end
            end
        end
        if UIManager and UIManager.nextTick then
            UIManager:nextTick(exec)
        else
            exec()
        end
        return handle
    end

    if not AsyncTask.isSupported() then
        return runSyncFallback()
    end

    local pid, read_fd = ffiUtil.runInSubProcess(function(_, child_write_fd)
        local ok, res, err = pcall(worker_fn)
        local envelope
        if ok then
            envelope = { ok = true, data = res, err = err }
        else
            envelope = { ok = false, err = tostring(res) }
        end
        local encoded, enc_err = TwseApi._encodeJson(envelope)
        if not encoded then
            encoded = '{"ok":false,"err":' .. string.format("%q", tostring(enc_err or "encode failed")) .. '}'
        end
        ffiUtil.writeToFD(child_write_fd, encoded, true)
    end, true)

    if not pid then
        logger.warn("TWStock AsyncTask fork failed, falling back to sync:", tostring(read_fd))
        return runSyncFallback()
    end

    active_pid = pid
    active_fd = read_fd

    local check_count = 0
    local interval = 0.10 -- responsive 100ms polling on Kindle/Android

    poll_fn = function()
        if cancelled or not active_pid then
            return
        end
        check_count = check_count + 1

        local done = ffiUtil.isSubProcessDone(active_pid)
        local avail = 0
        if active_fd and ffiUtil.getNonBlockingReadSize then
            avail = ffiUtil.getNonBlockingReadSize(active_fd) or 0
        end

        if done or avail > 0 then
            local finished_pid = active_pid
            local fd = active_fd
            active_pid = nil
            active_fd = nil
            poll_fn = nil
            running = false

            local raw = ""
            if fd then
                local ok_r, data = pcall(ffiUtil.readAllFromFD, fd)
                if ok_r and type(data) == "string" then
                    raw = data
                end
            end

            if not done then
                scheduleZombieCollector(finished_pid, nil)
            end

            if cancelled then
                return
            end

            if raw == "" then
                if on_done then on_done(nil, "背景抓取無回應") end
                return
            end

            local decoded, jerr = TwseApi._decodeJson(raw)
            if type(decoded) ~= "table" then
                if on_done then on_done(nil, jerr or "背景資料解析失敗") end
                return
            end

            if decoded.ok then
                if on_done then on_done(decoded.data, decoded.err) end
            else
                if on_done then on_done(nil, decoded.err or "背景執行失敗") end
            end
            return
        end

        -- Gentle backoff after 1.5s to keep CPU idle during slow networks
        if check_count == 15 then
            interval = 0.20
        elseif check_count == 40 then
            interval = 0.35
        end
        UIManager:scheduleIn(interval, poll_fn)
    end

    UIManager:scheduleIn(interval, poll_fn)
    return handle
end

return AsyncTask
