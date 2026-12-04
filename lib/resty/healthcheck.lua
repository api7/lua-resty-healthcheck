--------------------------------------------------------------------------
-- Healthcheck library for OpenResty.
--
-- Some notes on the usage of this library:
--
-- - Each target will have 4 counters, 1 success counter and 3 failure
-- counters ('http', 'tcp', and 'timeout'). Any failure will _only_ reset the
-- success counter, but a success will reset _all three_ failure counters.
--
-- - All targets are uniquely identified by their IP address and port number
-- combination, most functions take those as arguments.
--
-- - All keys in the SHM will be namespaced by the healthchecker name as
-- provided to the `new` function. Hence no collissions will occur on shm-keys
-- as long as the `name` is unique.
--
-- - Active healthchecks will be synchronized across workers, such that only
-- a single active healthcheck runs.
--
-- - Events will be raised in every worker, see [lua-resty-worker-events](https://github.com/Kong/lua-resty-worker-events)
-- for details.
--
-- @copyright 2017-2023 Kong Inc.
-- @author Hisham Muhammad, Thijs Schreijer
-- @license Apache 2.0

local ERR = ngx.ERR
local WARN = ngx.WARN
local INFO = ngx.INFO
local DEBUG = ngx.DEBUG
local ngx_log = ngx.log
local tostring = tostring
local ipairs = ipairs
local table_insert = table.insert
local table_remove = table.remove
local string_format = string.format
local string_find = string.find
local ssl = require("ngx.ssl")
local resty_timer = require "resty.timer"
local bit = require("bit")
local re_find = ngx.re.find
local ngx_now = ngx.now
local ngx_sleep = ngx.sleep
local ngx_timer_every = ngx.timer.every
local ngx_worker_exiting = ngx.worker.exiting
local math_floor = math.floor
local ngx_worker_id = ngx.worker.id
local ngx_worker_pid = ngx.worker.pid
local pcall = pcall
local get_phase = ngx.get_phase
local type = type
local assert = assert


-- Versions of lua-resty-events this library was tested with, as its compat
-- layer reports them: `0.1.0` up to lua-resty-events 0.2.x, the version of the
-- library itself from 0.3.0 on.
local RESTY_EVENTS_VER = [[^0\.[1-3]\.\d+$]]
local resty_events_version_warned = false
local RESTY_WORKER_EVENTS_VER = "0.3.3"


local new_tab
local nkeys
local is_array
local codec


local TESTING = _G.__TESTING_HEALTHCHECKER or false

do
  local ok

  ok, new_tab = pcall(require, "table.new")
  if not ok then
    new_tab = function () return {} end
  end

  -- OpenResty branch of LuaJIT New API
  ok, nkeys = pcall(require, "table.nkeys")
  if not ok then
    nkeys = function (tab)
      local count = 0
      for _, v in pairs(tab) do
        if v ~= nil then
          count = count + 1
        end
      end
      return count
    end
  end

  ok, is_array = pcall(require, "table.isarray")
  if not ok then
    is_array = function(t)
      for k in pairs(t) do
          if type(k) ~= "number" or math.floor(k) ~= k then
            return false
          end
      end
      return true
    end
  end

  ok, codec = pcall(require, "string.buffer")
  if not ok then
      codec = require("cjson.safe").new()
  end
end


local worker_events
-- whether poll() of the events module dispatches the events that wait: the
-- one of lua-resty-events only sleeps 2 ms
local poll_dispatches
--- This function loads the worker events module received as arg. It will throw
-- error() if it is not possible to load the module.
local function load_events_module(self)
  if self.events_module == "resty.worker.events" then
    worker_events = require("resty.worker.events")
    poll_dispatches = true
    assert(worker_events, "could not load lua-resty-worker-events")
    assert(worker_events._VERSION == RESTY_WORKER_EVENTS_VER,
          "unsupported lua-resty-worker-events version")

  elseif self.events_module == "resty.events" then
    worker_events = require("resty.events.compat")
    poll_dispatches = false
    -- another version is used with a warning (once per worker) rather than
    -- refused: refusing it makes new() fail, which leaves the caller without
    -- health checks
    local version = tostring(worker_events._VERSION)
    if not resty_events_version_warned
       and not ngx.re.match(version, RESTY_EVENTS_VER, "jo")
    then
      resty_events_version_warned = true
      ngx_log(WARN, "[healthcheck] untested lua-resty-events version: ", version)
    end

  else
    error("unknown events module")
  end

  assert(worker_events.configured(), "please configure the '" ..
          self.events_module .. "' module before using 'lua-resty-healthcheck'")
end


-- constants
local EVENT_SOURCE_PREFIX = "lua-resty-healthcheck"
local LOG_PREFIX = "[healthcheck] "
local SHM_PREFIX = "lua-resty-healthcheck:"
-- Outside the legacy namespace even when a checker name or hostname contains a colon.
local STAGED_LIST_PREFIX = "lua-resty-healthcheck-staged-list:"
local EMPTY = setmetatable({},{
    __newindex = function()
      error("the EMPTY table is read only, check your code!", 2)
    end
  })

--- timer constants
-- evaluate active checks every 0.1s
local CHECK_INTERVAL = 0.1
-- use a 10% jitter to start each worker timer
local CHECK_JITTER = CHECK_INTERVAL * 0.1
-- lock valid period: the worker which acquires the lock owns it for 15 times
-- the check interval. If it does not update the shm during this period, we
-- consider that it is not able to continue checking (the worker probably was killed)
local LOCK_PERIOD = CHECK_INTERVAL * 15
-- interval between stale targets cleanup
local CLEANUP_INTERVAL = CHECK_INTERVAL * 25

-- Counters: a 32-bit shm integer can hold up to four 8-bit counters.
local CTR_SUCCESS = 0x00000001
local CTR_HTTP    = 0x00000100
local CTR_TCP     = 0x00010000
local CTR_TIMEOUT = 0x01000000

local MASK_FAILURE = 0xffffff00
local MASK_SUCCESS = 0x000000ff

local COUNTER_NAMES = {
  [CTR_SUCCESS] = "SUCCESS",
  [CTR_HTTP]    = "HTTP",
  [CTR_TCP]     = "TCP",
  [CTR_TIMEOUT] = "TIMEOUT",
}

--- The list of potential events generated.
-- The `checker.EVENT_SOURCE` field can be used to subscribe to the events, see the
-- example below. Each of the events will get a table passed containing
-- the target details `ip`, `port`, and `hostname`.
-- See [lua-resty-worker-events](https://github.com/Kong/lua-resty-worker-events).
-- @field remove Event raised when a target is removed from the checker.
-- @field healthy This event is raised when the target status changed to
-- healthy (and when a target is added as `healthy`).
-- @field unhealthy This event is raised when the target status changed to
-- unhealthy (and when a target is added as `unhealthy`).
-- @field mostly_healthy This event is raised when the target status is
-- still healthy but it started to receive "unhealthy" updates via active or
-- passive checks.
-- @field mostly_unhealthy This event is raised when the target status is
-- still unhealthy but it started to receive "healthy" updates via active or
-- passive checks.
-- @table checker.events
-- @usage -- Register for all events from `my_checker`
-- local event_callback = function(target, event, source, source_PID)
--   local t = target.ip .. ":" .. target.port .." by name '" ..
--             target.hostname .. "' ")
--
--   if event == my_checker.events.remove then
--     print(t .. "has been removed")
--   elseif event == my_checker.events.healthy then
--     print(t .. "is now healthy")
--   elseif event == my_checker.events.unhealthy then
--     print(t .. "is now unhealthy")
--   end
-- end
--
-- worker_events.register(event_callback, my_checker.EVENT_SOURCE)
local EVENTS = setmetatable({}, {
  __index = function(self, key)
    error(("'%s' is not a valid event name"):format(tostring(key)))
  end
})
for _, event in ipairs({
  "remove",
  "healthy",
  "unhealthy",
  "mostly_healthy",
  "mostly_unhealthy",
  "clear",
}) do
  EVENTS[event] = event
end

local INTERNAL_STATES = {}
for i, key in ipairs({
  "healthy",
  "unhealthy",
  "mostly_healthy",
  "mostly_unhealthy",
}) do
  INTERNAL_STATES[i] = key
  INTERNAL_STATES[key] = i
end

-- Some color for demo purposes
local use_color = false
local id = function(x) return x end
local worker_color = use_color and function(str) return ("\027["..tostring(31 + ngx_worker_pid() % 5).."m"..str.."\027[0m") end or id

-- Debug function
local function dump(...) print(require("pl.pretty").write({...})) end -- luacheck: ignore 211

local _M = {}

-- checker objects (weak) table
local hcs = setmetatable({}, {
  __mode = "v",
})

local active_check_timer

-- serialize a table to a string
local serialize = codec.encode


-- deserialize a string to a table
local deserialize = codec.decode


local function key_for(key_prefix, ip, port, hostname)
  return string_format("%s:%s:%s%s", key_prefix, ip, port, hostname and ":" .. hostname or "")
end


-- resty.lock timeout when yieldable
local LOCK_TIMEOUT = 5

-- Capacity diagnostics.
-- A write to a shm that is full first evicts the least recently used entries
-- to make room, and only says so in its third return value; if that does not
-- free a large enough block, it fails with "no memory", after the evictions
-- and after the value the key had before was removed. What is lost can be the
-- state of another target or the target list of a checker, which then stop
-- being checked correctly, so this is reported: at most once per
-- SHM_REPORT_INTERVAL for each shm, in each worker, at each log level, so that
-- a warning about evictions does not hide an error about a lost list.
local SHM_REPORT_INTERVAL = 60
local shm_reports = {}  -- shm name => level => { last = time of the last report, skipped = n }

local function describe_key(key)
  if key:sub(1, #STAGED_LIST_PREFIX) == STAGED_LIST_PREFIX then
    return "a staged target list"
  elseif key:sub(-12) == ":target_list" then
    return "a target list"
  elseif key:find(":state:", 1, true) then
    return "the state of a target"
  elseif key:find(":counter:", 1, true) then
    return "the counter of a target"
  end
  return "a key"
end


-- The message is `before`, then the description of `key` if one is given,
-- then `after`: it is only put together for a report that is logged.
local function report_shm(shm_name, level, before, key, after)
  local reports = shm_reports[shm_name]
  if not reports then
    reports = {}
    shm_reports[shm_name] = reports
  end
  local report = reports[level]
  if not report then
    report = { skipped = 0 }
    reports[level] = report
  end

  local now = ngx_now()
  local since = report.last and now - report.last
  -- a clock that was set back does not silence the reports
  if since and since >= 0 and since < SHM_REPORT_INTERVAL then
    report.skipped = report.skipped + 1
    return
  end

  local skipped = report.skipped
  report.last, report.skipped = now, 0
  ngx_log(level, LOG_PREFIX, "shm '", shm_name, "' ", before,
          key and (describe_key(key) .. " ('" .. key .. "')") or "", after or "",
          ". This shm holds the target list of each checker and the state of ",
          "each target, and one that is lost stops being checked correctly: ",
          "increase the size of this lua_shared_dict",
          skipped > 0 and (" (" .. skipped .. " more report(s) like this were " ..
                           "skipped since the last one)") or "")
end


local FAILED = " could not be stored, and the value it had before, if any, is gone"
local FAILED_EVICTED = " could not be stored, other entries were evicted trying, " ..
                       "and the value it had before, if any, is gone"
local FAILED_MAYBE_EVICTED = " could not be stored, other entries may have been " ..
                             "evicted trying, and the value it had before, if any, is gone"


-- Returns the shm `shm_name` wrapped so that every write is checked: a write
-- that evicted other entries, or that failed for lack of memory, is reported.
-- Everything else is passed through.
local watched_shms = {}

local function watched_shm(shm_name)
  local watched = watched_shms[shm_name]
  if watched then
    return watched
  end

  local shm = ngx.shared[shm_name]
  if not shm then
    return nil
  end

  -- returns what the write returned, unchanged
  local function check(key, ...)
    local ok, err, forcible = ...
    if not ok and err == "no memory" then
      -- the shm evicts entries before it gives up, so `forcible` can be set
      -- here as well; and it removes the value the key had before it tries
      -- to store the new one
      -- incr() does not return `forcible` when it fails, although it evicts
      -- entries like the others
      report_shm(shm_name, ERR, "is full: ", tostring(key),
                 forcible and FAILED_EVICTED
                 or forcible == nil and FAILED_MAYBE_EVICTED
                 or FAILED)
    elseif forcible then
      report_shm(shm_name, WARN, "is full: storing ", tostring(key),
                 " evicted other entries")
    end
    return ...
  end

  -- These writes can fail without first evicting other entries.
  local function check_safe(key, ...)
    local ok, err = ...
    if not ok and err == "no memory" then
      report_shm(shm_name, ERR, "is full: ", tostring(key),
                 " could not be stored without evicting other entries")
    end
    return ...
  end

  watched = setmetatable({
    get = function(_, key) return shm:get(key) end,
    delete = function(_, key) return shm:delete(key) end,
    set = function(_, key, ...) return check(key, shm:set(key, ...)) end,
    add = function(_, key, ...) return check(key, shm:add(key, ...)) end,
    safe_add = function(_, key, ...) return check_safe(key, shm:safe_add(key, ...)) end,
    safe_set = function(_, key, ...) return check_safe(key, shm:safe_set(key, ...)) end,
    replace = function(_, key, ...) return check(key, shm:replace(key, ...)) end,
    incr = function(_, key, ...) return check(key, shm:incr(key, ...)) end,
  }, {
    __index = function(_, name)
      local method = shm[name]
      if type(method) ~= "function" then
        return method
      end
      return function(_, ...)
        return method(shm, ...)
      end
    end,
  })
  watched_shms[shm_name] = watched
  return watched
end


local run_locked, read_locked, try_locked
do
  -- resty_lock is restricted to this scope in order to keep sensitive
  -- lock-handling code separate separate from all other business logic
  --
  -- If you need to use resty_lock in a way that is not covered by the
  -- `run_locked` helper function defined below, it's strongly-advised to
  -- define it fully within this scope unless you have a very good reason
  --
  -- (see https://github.com/Kong/lua-resty-healthcheck/pull/112)
  local resty_lock = require "resty.lock"

  local yieldable = {
    rewrite = true,
    access  = true,
    content = true,
    timer   = true,
  }

  local function run_in_timer(premature, self, key, fn, ...)
    if premature then
      return
    end

    local ok, err = run_locked(self, key, fn, ...)
    if not ok then
      self:log(ERR, "locked function for key '", key, "' failed in timer: ", err)
    end
  end

  local function schedule(self, key, fn, ...)
    local ok, err = ngx.timer.at(0, run_in_timer, self, key, fn, ...)
    if not ok then
      return nil, "failed scheduling locked function for key '" .. key ..
                  "', " .. err
    end

    return "scheduled"
  end

  -- resty.lock consumes these options immediately, so this table can be reused
  local opts = {
    exptime = 10,           -- timeout after which lock is released anyway
    timeout = LOCK_TIMEOUT, -- max wait time to acquire lock
  }

  ---
  -- Acquire a lock and run a function
  --
  -- The function call itself is wrapped with `pcall` to protect against
  -- exception.
  --
  -- This function exhibits some special behavior when called during a
  -- non-yieldable phase such as `init_worker` or `log`:
  --
  -- 1. The lock timeout is set to 0 to ensure that `resty.lock` does not
  --    attempt to sleep/yield
  -- 2. If acquiring the lock fails due to a timeout, `run_locked`
  --    (this function) is re-scheduled to run in a timer. In this case,
  --    the function returns `"scheduled"`
  --
  -- @param self The checker object
  -- @param key the key/identifier to acquire a lock for
  -- @param fn The function to execute
  -- @param ... arguments that will be passed to fn
  -- @return The results of the function; or nil and an error message
  -- in case it fails locking.
  local function with_lock(self, key, may_schedule, fn, ...)
    -- we're extra extra extra defensive in this code path
    local typ = type(key)
     -- XXX is a number key ever expected?
    assert(typ == "string" or typ == "number",
           "unexpected lock key type: " .. typ)
    key = tostring(key)

    -- first aqcuire a lock or conditionally re-schedule ourselves in a timer
    local lock
    do
      local yield = yieldable[get_phase()]

      if yield then
        opts.timeout = LOCK_TIMEOUT
      else
        -- if yielding is not possible in the current phase, use a zero timeout
        -- so that resty.lock will return `nil, "timeout"` immediately instead of
        -- calling ngx.sleep()
        opts.timeout = 0
      end

      local err
      lock, err = resty_lock:new(self.shm_name, opts)
      if not lock then
        return nil, "failed creating lock for '" .. key .. "', " .. err
      end

      local elapsed
      elapsed, err = lock:lock(key)

      if not elapsed and err == "timeout" and not yield and may_schedule then
        -- yielding is not possible in the current phase, so retry in a timer
        return schedule(self, key, fn, ...)

      elseif not elapsed then
        return nil, "failed acquiring lock for '" .. key .. "', " .. err
      end
    end

    local pok, perr, res = pcall(fn, ...)

    local ok, err = lock:unlock()
    if not ok then
      self:log(ERR, "failed unlocking '", key, "', ", err)
    end

    if not pok then
      return nil, "locked function threw an exception: " .. tostring(perr)
    end

    return perr, res
  end

  run_locked = function(self, key, fn, ...)
    return with_lock(self, key, true, fn, ...)
  end

  read_locked = function(self, key, fn, ...)
    -- A synchronous read must never return a scheduled timer as its value.
    return with_lock(self, key, false, fn, ...)
  end

  -- Synchronous write helper: acquires the lock or fails immediately in a
  -- non-yieldable phase rather than deferring to a timer and returning "scheduled".
  try_locked = function(self, key, fn, ...)
    return with_lock(self, key, false, fn, ...)
  end
end


local deepcopy
do
    local function _deepcopy(orig, copied)
        local seen = copied[orig]
        if seen then
            return seen
        end
        local len = #orig
        local nhash = nkeys(orig) - len
        local copy = new_tab(len, nhash > 0 and nhash or 0)
        copied[orig] = copy
        for orig_key, orig_value in pairs(orig) do
            if type(orig_value) == "table" then
                copy[orig_key] = _deepcopy(orig_value, copied)
            else
                copy[orig_key] = orig_value
            end
        end

        local mt = getmetatable(orig)
        if mt ~= nil then
            setmetatable(copy, mt)
        end

        return copy
    end

    function deepcopy(orig)
        if type(orig) ~= "table" then
            return orig
        end
        return _deepcopy(orig, {})
    end
end


local function deep_eq(a, b, seen)
  if a == b then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  seen = seen or {}
  if seen[a] and seen[a][b] then
    return true
  end
  seen[a] = seen[a] or {}
  seen[a][b] = true
  for k, v in pairs(a) do
    if not deep_eq(v, b[k], seen) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end


local resync_pending
local bump_versions
local remember_removed
local MAX_REMOVED_VERSIONS = 1000

local checker = {}


------------------------------------------------------------------------------
-- Node management.
-- @section node-management
------------------------------------------------------------------------------


-- Writers stage new bytes before replacing the primary. The primary wins
-- until it is removed by a failed replacement or the new value is published.
local function read_list_under_lock(self, repair)
  local raw, err = self.shm:get(self.TARGET_LIST)
  if raw or err then
    return raw, err, self.TARGET_LIST
  end
  raw, err = self.shm:get(self.TARGET_LIST_STAGING)
  if not raw or err then
    return raw, err
  end

  if not repair then
    -- The writer can publish its proposed value directly in the vacant
    -- primary slot without first allocating space for the old list there.
    return raw, nil, self.TARGET_LIST_STAGING
  end

  -- Repair the legacy key when capacity returns, even if the configuration
  -- never changes again. A failed safe_add cannot evict the committed list.
  local restored, restore_err = self.shm:safe_add(self.TARGET_LIST, raw)
  if restored then
    self.shm:delete(self.TARGET_LIST_STAGING)
    return raw, nil, self.TARGET_LIST
  elseif restore_err == "exists" then
    local current = self.shm:get(self.TARGET_LIST)
    if current then
      return current, nil, self.TARGET_LIST
    end
  end
  return raw, nil, self.TARGET_LIST_STAGING
end


local function read_target_list(self, locked, repair)
  if locked then
    return read_list_under_lock(self, repair)
  end
  local raw, err = self.shm:get(self.TARGET_LIST)
  if raw or err then
    return raw, err
  end
  -- Recheck both under the writer's lock so a provisional list from a later
  -- operation cannot be mistaken for an already committed fallback.
  return read_locked(self, self.TARGET_LIST_LOCK, read_list_under_lock, self, true)
end


-- @return the decoded list (empty if absent), an error, and its source key.
local function fetch_target_list(self, locked, repair)
  local target_list, err, source = read_target_list(self, locked, repair)
  if err then
    return nil, "failed to fetch target_list from shm: " .. err
  end

  if not target_list and self.targets and self.targets[1] then
    -- every change writes the list, even an empty one: it was evicted, or
    -- a write that made it longer failed
    report_shm(self.shm_name, ERR, "no longer has the target list of checker '" ..
               self.name .. "', for which this worker has " .. #self.targets ..
               " target(s): it was evicted, or a write of it failed, most " ..
               "likely because the shm is full")
  end

  return target_list and deserialize(target_list) or {}, nil, source
end


-- The caller holds TARGET_LIST_LOCK. Always write the inactive key first.
-- Only the proposed list needs to fit, including when removing targets.
local function store_target_list(self, targets, source, next_raw)
  if next_raw == nil then
    -- string.buffer throws on unsupported values; cjson.safe returns nil, err.
    local encoded, err
    encoded, next_raw, err = pcall(serialize, targets)
    if not encoded then
      return nil, next_raw
    elseif not next_raw then
      return nil, err
    end
  end

  local shm, primary, staged = self.shm, self.TARGET_LIST, self.TARGET_LIST_STAGING
  if source ~= primary then
    -- First creation, or a committed staged list awaiting republication.
    -- Leave that list intact if a new primary cannot fit.
    local ok, write_err = shm:safe_add(primary, next_raw)
    if ok and source then
      shm:delete(staged)
    end
    return ok, write_err
  end

  -- This also replaces a dormant stage left by an interrupted writer. The
  -- current primary remains authoritative if reserving the new value fails.
  local ok, stage_err = shm:safe_set(staged, next_raw)
  if not ok then
    return nil, stage_err
  end
  ok, err = shm:safe_set(primary, next_raw)
  if not ok then
    -- A failed replacement can delete the primary. In that case the staged
    -- value is the committed list. Try to restore the legacy key as well.
    local restored = shm:safe_add(primary, next_raw)
    if not restored then
      local winner = shm:get(primary)
      if not winner then
        if shm:get(staged) == next_raw then
          return true
        end
        return nil, err
      end
      if winner ~= next_raw then
        shm:delete(staged)
        return nil, err
      end
    end
  end
  shm:delete(staged)
  return true
end


local function with_target_list(self, fn, repair)
  local targets, err, source = fetch_target_list(self, true, repair)
  if not targets then
    return nil, err
  end

  -- this is only ever called in the context of `run_locked`,
  -- so no pcall needed
  return fn(targets, source)
end


--- Run the given function holding a lock on the target list.
-- @param self The checker object
-- @param fn The function to execute
-- @return The results of the function; or nil and an error message
-- in case it fails locking.
local function locking_target_list(self, fn, repair)
  local ok, err = run_locked(self, self.TARGET_LIST_LOCK, with_target_list, self, fn, repair)

  if ok == "scheduled" then
    self:log(DEBUG, "target_list function re-scheduled in timer")
  end

  return ok, err
end


local function locking_target_list_sync(self, fn)
  return try_locked(self, self.TARGET_LIST_LOCK, with_target_list, self, fn)
end


--- Get a target
local function get_target(self, ip, port, hostname)
  hostname = hostname or ip
  local targets = self.targets or EMPTY
  return ((targets[ip] or EMPTY)[port] or EMPTY)[hostname]
end

--- Add a target to the healthchecker.
-- When the ip + port + hostname combination already exists, it will simply
-- return success (without updating `is_healthy` status).
-- @param ip IP address of the target to check.
-- @param port the port to check against.
-- @param hostname (optional) hostname to set as the host header in the HTTP
-- probe request
-- @param is_healthy (optional) a boolean value indicating the initial state,
-- default is `true`.
-- @param hostheader (optional) a value to use for the Host header on
-- active healthchecks.
-- @param tbl_meta (optional) a lua table with custom info of business stuff
-- @return `true` on success, or `nil + error` on failure.
function checker:add_target(ip, port, hostname, is_healthy, hostheader, tbl_meta)
  ip = tostring(assert(ip, "no ip address provided"))
  port = assert(tonumber(port), "no port number provided")
  hostname = hostname or ip
  if is_healthy == nil then
    is_healthy = true
  end

  local internal_health = is_healthy and "healthy" or "unhealthy"

  local ok, err = locking_target_list(self, function(target_list, source)
    local found = false
    local effective_hostheader = hostheader

    -- check whether we already have this target
    for _, target in ipairs(target_list) do
      if target.ip == ip and target.port == port and target.hostname == (hostname) then
        if target.purge_time == nil then
          if self.target_hostheaders then
            self.target_hostheaders[key_for(self.TARGET_STATE, ip, port, hostname)] = target.hostheader or false
          end
          self:log(DEBUG, "adding an existing target: ", hostname or "", " ", ip,
                  ":", port, " (ignoring)")
          return false
        end
        target.purge_time = nil
        effective_hostheader = target.hostheader
        found = true
        break
      end
    end

    -- we first add the internal health, and only then the updated list.
    -- this prevents a state where a target is in the list, but does not
    -- have a key in the shm.
    -- A target re-added inside the purge window keeps the state it has in
    -- shm: probes and reports write it under the target lock, so it must not
    -- be overwritten here from this worker's copy, which may be older. Only a
    -- missing state (evicted from a full shm) is filled in, with the status
    -- this worker has for the target if it has one.
    local state_key = key_for(self.TARGET_STATE, ip, port, hostname)
    local ok, err
    local state_filled = false
    if found then
      local known = get_target(self, ip, port, hostname)
      if known and known.internal_health then
        internal_health = known.internal_health
      end
      ok, err = self.shm:safe_add(state_key, INTERNAL_STATES[internal_health])
      if ok then
        state_filled = true
      elseif err == "exists" then
        ok, err = true, nil
      end
    else
      -- a new target counts from zero: a report made for it after an earlier
      -- removal, by a worker whose copy still had it, can have left a counter
      self.shm:delete(key_for(self.TARGET_COUNTER, ip, port, hostname))
      if source then
        ok, err = self.shm:safe_set(state_key, INTERNAL_STATES[internal_health])
      else
        ok, err = self.shm:set(state_key, INTERNAL_STATES[internal_health])
      end
    end
    if not ok then
      -- a checker created later would load a listed target without a state
      -- as having no status: do not publish it
      return nil, "failed to set initial health status in shm: " .. err
    end

    -- target does not exist, go add it
    if not found then
      target_list[#target_list + 1] = {
        ip = ip,
        port = port,
        hostname = hostname,
        hostheader = hostheader,
        meta = tbl_meta,
      }
    end

    ok, err = store_target_list(self, target_list, source)
    if not ok then
      if not found then
        -- leave no state behind for a target that is not listed
        self.shm:delete(state_key)
      end
      return nil, "failed to store target_list in shm: " .. err
    end

    -- raise event for our newly added target, or for the state filled in
    local hostheader_marker = effective_hostheader or false
    if not found or state_filled then
      self:raise_event(self.events[internal_health], ip, port, hostname, hostheader_marker)
    end
    if self.target_hostheaders then
      self.target_hostheaders[state_key] = hostheader_marker
    end

    return true
  end)

  if ok == false then
    -- the target already existed, no event, but still success
    return true
  end

  return ok, err

end


-- Remove health status entries from an individual target from shm
-- @param self The checker object
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname hostname of the target being checked.
local function clear_target_data_from_shm(self, ip, port, hostname)
    local ok, err = self.shm:set(key_for(self.TARGET_STATE, ip, port, hostname), nil)
    if not ok then
      self:log(ERR, "failed to remove health status from shm: ", err)
    end
    ok, err = self.shm:set(key_for(self.TARGET_COUNTER, ip, port, hostname), nil)
    if not ok then
      self:log(ERR, "failed to clear health counter from shm: ", err)
    end
end


--- Remove a target from the healthchecker.
-- The target not existing is not considered an error.
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname (optional) hostname of the target being checked.
-- @return `true` on success, or `nil + error` on failure.
function checker:remove_target(ip, port, hostname)
  ip   = tostring(assert(ip, "no ip address provided"))
  port = assert(tonumber(port), "no port number provided")

  return locking_target_list(self, function(target_list, source)

    -- find the target
    local target_found
    for i, target in ipairs(target_list) do
      if target.ip == ip and target.port == port and target.hostname == hostname then
        target_found = target
        table_remove(target_list, i)
        break
      end
    end

    if not target_found then
      return true
    end

    -- we first write the updated list, and only then remove the health
    -- status; this prevents race conditions when a healthchecker gets the
    -- initial state from the shm
    local ok, err = store_target_list(self, target_list, source)
    if not ok then
      return nil, "failed to store target_list in shm: " .. err
    end

    clear_target_data_from_shm(self, ip, port, hostname)
    if self.target_hostheaders then
      self.target_hostheaders[key_for(self.TARGET_STATE, ip, port, hostname or ip)] = nil
    end

    -- raise event for our removed target
    self:raise_event(self.events.remove, ip, port, hostname)

    return true
  end)
end


--- Reconcile the healthchecker's target list in one locked batch.
-- Existing targets whose `(ip, port, hostname)` and `hostheader` are unchanged
-- keep their health state; targets whose `hostheader` changed are reset to
-- their initial state; unlisted targets are removed. If the shared target list
-- already matches `targets` with all state keys present, no writes or events
-- are performed.
-- @param targets array of `{ ip, port, hostname, is_healthy, hostheader, meta }`.
-- @return `true` on success, or `nil + error` on failure.
function checker:set_targets(targets)
  assert(type(targets) == "table", "targets must be a table")
  local target_count = 0
  for k in pairs(targets) do
    assert(type(k) == "number" and k >= 1 and math_floor(k) == k,
           "targets must be a dense array")
    target_count = target_count + 1
  end
  for i = 1, target_count do
    assert(targets[i] ~= nil, "targets must be a dense array")
  end

  local function tuple_key(ip, port, hostname)
    return string_format("%d:%s:%d:%d:%s", #ip, ip, port, #hostname, hostname)
  end

  local desired = new_tab(target_count, 0)
  local desired_by_id = new_tab(0, target_count)
  local desired_by_tuple = new_tab(0, target_count)
  for _, entry in ipairs(targets) do
    assert(type(entry) == "table", "each target must be a table")
    assert(type(entry.ip) == "string" and #entry.ip > 0
           and not string_find(entry.ip, "[\r\n%z]"),
           "ip must be a non-empty string without CR/LF")
    local ip = entry.ip
    local port = tonumber(entry.port)
    assert(port and port >= 1 and port <= 65535 and math_floor(port) == port,
           "port must be an integer between 1 and 65535")
    assert(entry.hostname == nil
           or (type(entry.hostname) == "string" and #entry.hostname > 0
               and not string_find(entry.hostname, "[\r\n%z]")),
           "hostname must be a non-empty string without CR/LF")
    assert(entry.hostheader == nil or entry.hostheader == false
           or (type(entry.hostheader) == "string" and #entry.hostheader > 0
               and not string_find(entry.hostheader, "[\r\n%z]")),
           "hostheader must be a non-empty string without CR/LF")
    assert(entry.is_healthy == nil or type(entry.is_healthy) == "boolean",
           "is_healthy must be a boolean")
    local hostname = entry.hostname or ip
    local is_healthy = entry.is_healthy == nil and true or entry.is_healthy
    local hostheader = entry.hostheader or nil
    local state_key = key_for(self.TARGET_STATE, ip, port, hostname)
    local tkey = tuple_key(ip, port, hostname)
    local existing_item = desired_by_id[state_key]
    if existing_item then
      assert(existing_item.tuple_key == tkey,
             "target collides with existing target storage key")
    else
      local item = {
        ip = ip,
        port = port,
        hostname = hostname,
        hostheader = hostheader,
        meta = entry.meta,
        internal_health = is_healthy and "healthy" or "unhealthy",
        state_key = state_key,
        counter_key = key_for(self.TARGET_COUNTER, ip, port, hostname),
        tuple_key = tkey,
      }
      desired[#desired + 1] = item
      desired_by_id[state_key] = item
      desired_by_tuple[tkey] = item
    end
  end

  local function rollback_states(undo)
    local rollback_failed = false
    for i = #undo, 1, -1 do
      local item = undo[i]
      if item.old == nil then
        self.shm:delete(item.key)
      elseif item.survivor then
        local ok, add_err = self.shm:safe_add(item.key, item.old)
        if not ok and add_err ~= "exists" then
          rollback_failed = true
          self:log(ERR, "failed restoring survivor state during rollback for '",
                   item.key, "': ", add_err)
        end
      else
        local ok, set_err = self.shm:safe_set(item.key, item.old)
        if not ok then
          local add_ok, add_err = self.shm:safe_add(item.key, item.old)
          if not add_ok then
            rollback_failed = true
            self:log(ERR, "failed restoring target state during rollback for '",
                     item.key, "': safe_set=", set_err, ", safe_add=", add_err)
          end
        end
      end
    end
    return not rollback_failed
  end

  local function meta_matches(stored_meta, want_meta)
    if deep_eq(stored_meta, want_meta) then
      return true
    end
    if type(stored_meta) ~= "table" or type(want_meta) ~= "table" then
      return false
    end
    local ok, encoded = pcall(serialize, want_meta)
    if not ok or not encoded then
      return false
    end
    local dec_ok, decoded = pcall(deserialize, encoded)
    return dec_ok and deep_eq(stored_meta, decoded)
  end

  local function sync_known_headers()
    if not self.target_hostheaders then
      return
    end
    local next_headers = new_tab(0, #desired)
    for i = 1, #desired do
      local want = desired[i]
      next_headers[want.state_key] = want.hostheader or false
    end
    self.target_hostheaders = next_headers
    self.hostheaders_gen = (self.hostheaders_gen or 0) + 1
  end

  local function scan_queued_header(hdr, queue, from, want)
    if not queue then
      return hdr
    end
    for qi = from, #queue, 2 do
      local ev, data = queue[qi], queue[qi + 1]
      if not (data and data.shm and data.shm ~= self.shm_name) then
        if ev == self.events.clear then
          hdr = nil
        elseif data and data.ip == want.ip and data.port == want.port
               and (data.hostname or data.ip) == want.hostname
        then
          if ev == self.events.remove then
            hdr = nil
          elseif data.hostheader_marker ~= nil then
            hdr = data.hostheader_marker
          end
        end
      end
    end
    return hdr
  end

  local function effective_recorded_header(recorded_hdr, want)
    if self.event_queue_overflow then
      return nil
    end
    local hdr = recorded_hdr
    if self.event_draining and self.event_draining_queue then
      hdr = scan_queued_header(hdr, self.event_draining_queue,
                               self.event_draining_idx or 1, want)
    end
    if self.event_queue then
      hdr = scan_queued_header(hdr, self.event_queue, 1, want)
    end
    return hdr
  end

  return locking_target_list_sync(self, function(target_list, source)
    local local_targets = self.targets or EMPTY
    local list_matches = false

    if source == self.TARGET_LIST and #target_list == #desired then
      list_matches = true
      local all_states_present = true
      for i = 1, #desired do
        local cur, want = target_list[i], desired[i]
        local cur_host = cur.hostname or cur.ip
        if cur.ip ~= want.ip or cur.port ~= want.port or cur_host ~= want.hostname
           or (cur.hostheader or nil) ~= want.hostheader
           or cur.purge_time ~= nil
           or not meta_matches(cur.meta, want.meta)
        then
          list_matches = false
          break
        end
        if all_states_present and self.shm:get(want.state_key) == nil then
          all_states_present = false
        end
      end
      if list_matches then
        local has_unlisted_local = false
        for i = 1, #local_targets do
          local t = local_targets[i]
          if not desired_by_tuple[tuple_key(t.ip, t.port, t.hostname or t.ip)] then
            has_unlisted_local = true
            break
          end
        end
        if all_states_present and not has_unlisted_local then
          sync_known_headers()
          return true
        end
      end
    end

    local current_by_tuple = new_tab(0, #target_list)
    local colliding_removed_ids = {}
    local to_remove = {}
    local removed_tuples = {}
    for _, t in ipairs(target_list) do
      local hostname = t.hostname or t.ip
      local tkey = tuple_key(t.ip, t.port, hostname)
      local id = key_for(self.TARGET_STATE, t.ip, t.port, hostname)
      current_by_tuple[tkey] = t
      if not desired_by_tuple[tkey] and not removed_tuples[tkey] then
        removed_tuples[tkey] = true
        if desired_by_id[id] then
          colliding_removed_ids[id] = true
        end
        to_remove[#to_remove + 1] = { ip = t.ip, port = t.port, hostname = hostname, id = id }
      end
    end
    for i = 1, #local_targets do
      local t = local_targets[i]
      local hostname = t.hostname or t.ip
      local tkey = tuple_key(t.ip, t.port, hostname)
      local id = key_for(self.TARGET_STATE, t.ip, t.port, hostname)
      if not desired_by_tuple[tkey] and not removed_tuples[tkey] then
        removed_tuples[tkey] = true
        if desired_by_id[id] then
          colliding_removed_ids[id] = true
        end
        to_remove[#to_remove + 1] = {
          ip = t.ip, port = t.port, hostname = hostname, id = id, local_only = true,
        }
      end
    end

    local next_list = new_tab(#desired, 0)
    for i = 1, #desired do
      local want = desired[i]
      next_list[i] = {
        ip = want.ip,
        port = want.port,
        hostname = want.hostname,
        hostheader = want.hostheader,
        meta = want.meta,
      }
    end

    local next_raw
    if not list_matches then
      local encoded, enc_err
      encoded, next_raw, enc_err = pcall(serialize, next_list)
      if not encoded then
        return nil, "failed to store target_list in shm: " .. tostring(next_raw)
      elseif not next_raw then
        return nil, "failed to store target_list in shm: " .. tostring(enc_err)
      end
    end

    local undo_states = {}
    local counters_to_clear = {}
    local pending_events = {}
    local known_headers = self.target_hostheaders
    local keep_flags = new_tab(#desired, 0)
    local recorded_hdrs = new_tab(#desired, 0)
    local survivor_saved = source == nil and {} or nil

    for i = 1, #desired do
      local want = desired[i]
      local existing = current_by_tuple[want.tuple_key]
      local local_known = get_target(self, want.ip, want.port, want.hostname)
      local recorded_hdr = known_headers and known_headers[want.state_key]
      local want_hdr_marker = want.hostheader or false

      local keep_state = false
      if not colliding_removed_ids[want.state_key] then
        if existing then
          keep_state = (existing.hostheader or nil) == want.hostheader
        elseif source == nil and local_known then
          local effective_hdr = effective_recorded_header(recorded_hdr, want)
          keep_state = effective_hdr == nil or effective_hdr == want_hdr_marker
        end
      end
      keep_flags[i] = keep_state
      recorded_hdrs[i] = recorded_hdr

      if keep_state and source == nil then
        local existing_shm_state = self.shm:get(want.state_key)
        if existing_shm_state ~= nil then
          survivor_saved[want.state_key] = true
          undo_states[#undo_states + 1] = {
            key = want.state_key, old = existing_shm_state, survivor = true,
          }
        end
      end
    end
    if source == nil then
      for i = 1, #to_remove do
        local rem = to_remove[i]
        if not desired_by_id[rem.id] then
          local existing_shm_state = self.shm:get(rem.id)
          if existing_shm_state ~= nil then
            survivor_saved[rem.id] = true
            undo_states[#undo_states + 1] = {
              key = rem.id, old = existing_shm_state, survivor = true,
            }
          end
        end
      end
    end

    for i = 1, #desired do
      local want = desired[i]
      local local_known = get_target(self, want.ip, want.port, want.hostname)
      local recorded_hdr = recorded_hdrs[i]
      local want_hdr_marker = want.hostheader or false

      if keep_flags[i] then
        local existing_shm_state = self.shm:get(want.state_key)
        if existing_shm_state == nil then
          local can_use_local = local_known
                                and (recorded_hdr == nil or recorded_hdr == want_hdr_marker)
          local fill_health = (can_use_local and local_known.internal_health) or want.internal_health
          local ok, err = self.shm:safe_add(want.state_key, INTERNAL_STATES[fill_health])
          if ok then
            if not (survivor_saved and survivor_saved[want.state_key]) then
              undo_states[#undo_states + 1] = { key = want.state_key, old = nil }
            end
            pending_events[#pending_events + 1] = {
              event = self.events[fill_health],
              ip = want.ip, port = want.port, hostname = want.hostname,
              hostheader_marker = want_hdr_marker,
            }
          elseif err ~= "exists" then
            local rb_ok = rollback_states(undo_states)
            return nil, "failed to set initial health status in shm: " .. err
                        .. (rb_ok and "" or "; rollback incomplete")
          end
        end
      else
        local old_state = self.shm:get(want.state_key)
        local ok, err = self.shm:safe_set(want.state_key, INTERNAL_STATES[want.internal_health])
        if not ok then
          local restore_failed = false
          if old_state ~= nil then
            local add_ok, add_err = self.shm:safe_add(want.state_key, old_state)
            if not add_ok and add_err ~= "exists" then
              restore_failed = true
              self:log(ERR, "failed restoring target state after write failure for '",
                       want.state_key, "': ", add_err)
            end
          end
          local rb_ok = rollback_states(undo_states)
          return nil, "failed to set initial health status in shm: " .. err
                      .. ((rb_ok and not restore_failed) and "" or "; rollback incomplete")
        end
        undo_states[#undo_states + 1] = { key = want.state_key, old = old_state }
        counters_to_clear[#counters_to_clear + 1] = want.counter_key
        pending_events[#pending_events + 1] = {
          event = self.events[want.internal_health],
          ip = want.ip, port = want.port, hostname = want.hostname,
          hostheader_marker = want_hdr_marker,
        }
      end
    end

    if not list_matches then
      local ok, err = store_target_list(self, next_list, source, next_raw)
      if not ok then
        local rb_ok = rollback_states(undo_states)
        return nil, "failed to store target_list in shm: " .. err
                    .. (rb_ok and "" or "; rollback incomplete")
      end
    end

    for i = 1, #counters_to_clear do
      self.shm:delete(counters_to_clear[i])
    end

    local bumped_version = false
    local cur_ver = self.shm:get(self.TARGET_VERSION)
    for i = 1, #to_remove do
      local rem = to_remove[i]
      local key_reused = desired_by_id[rem.id] ~= nil
      local counter_key = key_for(self.TARGET_COUNTER, rem.ip, rem.port, rem.hostname)
      if rem.local_only and source ~= nil
         and not key_reused
         and self.shm:get(rem.id) == nil
         and self.version_applied and cur_ver and cur_ver > self.version_applied
      then
        if self.shm:get(counter_key) ~= nil then
          self.shm:delete(counter_key)
        end
        local at_marker_cap = self.removed_versions_n
          and self.removed_versions_n >= MAX_REMOVED_VERSIONS
          and not (self.removed_versions and self.removed_versions[rem.id])
        if self.syncing or self.event_draining or self.event_queue or at_marker_cap then
          resync_pending[self] = true
        else
          self:event_handler(self.events.remove, rem.ip, rem.port, rem.hostname)
          remember_removed(self, rem.id, cur_ver)
        end
      else
        if not key_reused then
          clear_target_data_from_shm(self, rem.ip, rem.port, rem.hostname)
        end
        self:raise_event(self.events.remove, rem.ip, rem.port, rem.hostname)
        bumped_version = true
      end
    end

    sync_known_headers()

    for i = 1, #pending_events do
      local ev = pending_events[i]
      self:raise_event(ev.event, ev.ip, ev.port, ev.hostname, ev.hostheader_marker)
      bumped_version = true
    end

    if source == nil and not bumped_version then
      bump_versions(self)
    end

    return true
  end)
end


--- Clear all healthcheck data.
-- @return `true` on success, or `nil + error` on failure.
function checker:clear()

  return locking_target_list(self, function(target_list, source)

    local ok, err = store_target_list(self, {}, source)
    if not ok then
      return nil, "failed to store target_list in shm: " .. err
    end

    -- remove all individual statuses
    for _, target in ipairs(target_list) do
      local ip, port, hostname = target.ip, target.port, target.hostname
      clear_target_data_from_shm(self, ip, port, hostname)
    end

    -- this worker's copy is emptied here, not by the event below
    if next(self.targets) then
      self.status_ver = self.status_ver + 1
    end
    self.targets = {}
    if self.target_hostheaders then
      self.target_hostheaders = {}
    end
    -- the members of the copy changed without an event: they are compared
    -- with the list next time, even if the list is the one last compared
    self.membership_changed = true

    -- raise event for our removed target
    self:raise_event(self.events.clear)

    return true
  end)
end


--- Clear all healthcheck data after a period of time.
-- Useful for keeping target status between configuration reloads.
-- @param delay delay in seconds before purging target state.
-- @return `true` on success, or `nil + error` on failure.
function checker:delayed_clear(delay)
  assert(tonumber(delay), "no delay provided")

  return locking_target_list(self, function(target_list, source)
    local purge_time = ngx_now() + delay

    -- add purge time to all targets
    for _, target in ipairs(target_list) do
      target.purge_time = purge_time
    end

    local ok, err = store_target_list(self, target_list, source)
    if not ok then
      return nil, "failed to store target_list in shm: " .. err
    end

    return true
  end)
end


--- Get the current status of the target.
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname the hostname of the target being checked.
-- @return `true` if healthy, `false` if unhealthy, or `nil + error` on failure.
function checker:get_target_status(ip, port, hostname)

  local target = get_target(self, ip, port, hostname)
  if not target then
    return nil, "target not found"
  end
  return target.internal_health == "healthy"
      or target.internal_health == "mostly_healthy"

end


------------------------------------------------------------------------------
-- Health management.
-- Functions that allow reporting of failures/successes for passive checks.
-- @section health-management
------------------------------------------------------------------------------


-- Run the given function holding a lock on the target.
-- @param self The checker object
-- @param ip Target IP
-- @param port Target port
-- @param hostname Target hostname
-- @param fn The function to execute
-- @return The results of the function; or true in case it fails locking and
-- will retry asynchronously; or nil+err in case it fails to retry.
local function locking_target(self, ip, port, hostname, fn)
  local key = key_for(self.TARGET_LOCK, ip, port, hostname)

  local ok, err = run_locked(self, key, fn)

  if ok == "scheduled" then
    self:log(DEBUG, "target function for ", key, " was re-scheduled")
  end

  return ok, err
end


-- Extract the value of the counter at `idx` from multi-counter `multictr`.
-- @param multictr A 32-bit multi-counter holding 4 values.
-- @param idx The shift index specifying which counter to get.
-- @return The 8-bit value extracted from the 32-bit multi-counter.
local function ctr_get(multictr, idx)
   return bit.band(multictr / idx, 0xff)
end


-- Tells whether a target is in the target list in shm, which decides
-- membership. Every change writes the list, so a missing list was evicted
-- from a full shm: membership is then unknown.
-- @return `"listed"`, `"unlisted"` or `"unknown"`, or `nil + error`.
local function target_membership(self, ip, port, hostname)
  local raw, err = read_target_list(self)
  if err then
    return nil, "failed to fetch target_list from shm: " .. err
  end
  if raw == nil then
    return "unknown"
  end
  for _, target in ipairs(deserialize(raw)) do
    if target.ip == ip and target.port == port
       and (target.hostname or target.ip) == hostname
    then
      return "listed"
    end
  end
  return "unlisted"
end


-- Writes the state of an existing target. A target that another worker
-- removed meanwhile gets no state written: this worker's copy still has it,
-- but a state written for it, and the event that follows, would bring it back
-- in the workers that already removed it.
-- @return `true` when written, `false` when the target was removed, or
-- `nil + error`.
local function write_target_state(self, ip, port, hostname, state)
  local state_key = key_for(self.TARGET_STATE, ip, port, hostname)
  local ok, err = self.shm:replace(state_key, INTERNAL_STATES[state])
  if ok then
    return true
  end
  if err ~= "not found" then
    return nil, err
  end

  -- no state: the target was removed, or its state key was evicted from a
  -- full shm while it is still listed, and then it is written again. It is
  -- also written when the list itself was evicted and nothing tells whether
  -- the target is listed, as before, so that health changes keep working.
  local membership, list_err = target_membership(self, ip, port, hostname)
  if not membership then
    return nil, list_err
  end
  if membership == "unlisted" then
    return false
  end

  ok, err = self.shm:set(state_key, INTERNAL_STATES[state])
  if not ok then
    return nil, err
  end
  return true
end


-- Increment the healthy or unhealthy counter. If the threshold of occurrences
-- is reached, it changes the status of the target in the shm and posts an
-- event.
-- @param self The checker object
-- @param health_report "healthy" for the success counter that drives a target
-- towards the healthy state; "unhealthy" for the failure counter.
-- @param ip Target IP
-- @param port Target port
-- @param hostname Target hostname
-- @param limit the limit after which target status is changed
-- @param ctr_type the counter to increment, see CTR_xxx constants
-- @return True if succeeded, or nil and an error message.
local function incr_counter(self, health_report, ip, port, hostname, limit, ctr_type)

  -- fail fast on counters that are disabled by configuration
  if limit == 0 then
    return true
  end

  hostname = hostname or ip
  port = tonumber(port)
  local target = get_target(self, ip, port, hostname)
  if not target then
    -- sync issue: warn, but return success
    self:log(WARN, "trying to increment a target that is not in the list: ",
    hostname and "(" .. hostname .. ") " or "", ip, ":", port)
    return true
  end

  local current_health = target.internal_health
  if health_report == current_health then
    -- No need to count successes when internal health is fully "healthy"
    -- or failures when internal health is fully "unhealthy"
    return true
  end

  return locking_target(self, ip, port, hostname, function()
    local counter_key = key_for(self.TARGET_COUNTER, ip, port, hostname)
    local multictr, err = self.shm:incr(counter_key, ctr_type, 0)
    if err then
      return nil, err
    end

    local ctr = ctr_get(multictr, ctr_type)

    self:log(WARN, health_report, " ", COUNTER_NAMES[ctr_type],
                   " increment (", ctr, "/", limit, ") for '", hostname or "",
                   "(", ip, ":", port, ")'")

    local new_multictr
    if ctr_type == CTR_SUCCESS then
      new_multictr = bit.band(multictr, MASK_SUCCESS)
    else
      new_multictr = bit.band(multictr, MASK_FAILURE)
    end

    if new_multictr ~= multictr then
      self.shm:set(counter_key, new_multictr)
    end

    local new_health
    if ctr >= limit then
      new_health = health_report
    elseif current_health == "healthy" and bit.band(new_multictr, MASK_FAILURE) > 0 then
      new_health = "mostly_healthy"
    elseif current_health == "unhealthy" and bit.band(new_multictr, MASK_SUCCESS) > 0 then
      new_health = "mostly_unhealthy"
    end

    if new_health and new_health ~= current_health then
      local written, write_err = write_target_state(self, ip, port, hostname, new_health)
      if written == false then
        -- removed meanwhile by another worker: nothing is left to count
        self.shm:delete(counter_key)
        self:log(DEBUG, "not changing the state of a target that was removed: ",
                        hostname, " ", ip, ":", port)
        return true
      end

      if written == nil then
        -- e.g. the shm is full. The other workers are told anyway, as they
        -- were before: the target did reach its threshold.
        self:log(ERR, "failed to write state '", new_health, "' of ", hostname,
                      " ", ip, ":", port, " to shm: ", write_err)
      end
      self:raise_event(self.events[new_health], ip, port, hostname)
      if written == nil then
        return nil, write_err
      end
    end

    return true

  end)

end


--- Report a health failure.
-- Reports a health failure which will count against the number of occurrences
-- required to make a target "fall". The type of healthchecker,
-- "tcp" or "http" (see `new`) determines against which counter the occurence goes.
-- If `unhealthy.tcp_failures` (for TCP failures) or `unhealthy.http_failures`
-- is set to zero in the configuration, this function is a no-op
-- and returns `true`.
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname (optional) hostname of the target being checked.
-- @param check (optional) the type of check, either "passive" or "active", default "passive".
-- @return `true` on success, or `nil + error` on failure.
function checker:report_failure(ip, port, hostname, check)

  local checks = self.checks[check or "passive"]
  local limit, ctr_type
  if self.checks[check or "passive"].type == "tcp" then
    limit = checks.unhealthy.tcp_failures
    ctr_type = CTR_TCP
  else
    limit = checks.unhealthy.http_failures
    ctr_type = CTR_HTTP
  end

  return incr_counter(self, "unhealthy", ip, port, hostname, limit, ctr_type)

end


--- Report a health success.
-- Reports a health success which will count against the number of occurrences
-- required to make a target "rise".
-- If `healthy.successes` is set to zero in the configuration,
-- this function is a no-op and returns `true`.
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname (optional) hostname of the target being checked.
-- @param check (optional) the type of check, either "passive" or "active", default "passive".
-- @return `true` on success, or `nil + error` on failure.
function checker:report_success(ip, port, hostname, check, check_cfg)

  local checks = (check == "active" and check_cfg) or self.checks[check or "passive"]
  local limit = checks.healthy.successes

  return incr_counter(self, "healthy", ip, port, hostname, limit, CTR_SUCCESS)

end


--- Report a http response code.
-- How the code is interpreted is based on the configuration for healthy and
-- unhealthy statuses. If it is in neither strategy, it will be ignored.
-- If `healthy.successes` (for healthy HTTP status codes)
-- or `unhealthy.http_failures` (fur unhealthy HTTP status codes)
-- is set to zero in the configuration, this function is a no-op
-- and returns `true`.
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname (optional) hostname of the target being checked.
-- @param http_status the http statuscode, or nil to report an invalid http response.
-- @param check (optional) the type of check, either "passive" or "active", default "passive".
-- @return `true` on success, `nil` if the status was ignored (not in active or
-- passive health check lists) or `nil + error` on failure.
function checker:report_http_status(ip, port, hostname, http_status, check, check_cfg)
  http_status = tonumber(http_status) or 0

  local checks = (check == "active" and check_cfg) or self.checks[check or "passive"]

  local status_type, limit, ctr
  if checks.healthy.http_statuses[http_status] then
    status_type = "healthy"
    limit = checks.healthy.successes
    ctr = CTR_SUCCESS
  elseif checks.unhealthy.http_statuses[http_status]
      or http_status == 0 then
    status_type = "unhealthy"
    limit = checks.unhealthy.http_failures
    ctr = CTR_HTTP
  else
    return
  end

  return incr_counter(self, status_type, ip, port, hostname, limit, ctr)

end

--- Report a failure on TCP level.
-- If `unhealthy.tcp_failures` is set to zero in the configuration,
-- this function is a no-op and returns `true`.
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname hostname of the target being checked.
-- @param operation The socket operation that failed:
-- "connect", "send" or "receive".
-- TODO check what kind of information we get from the OpenResty layer
-- in order to tell these error conditions apart
-- https://github.com/openresty/lua-resty-core/blob/master/lib/ngx/balancer.md#get_last_failure
-- @param check (optional) the type of check, either "passive" or "active", default "passive".
-- @return `true` on success, or `nil + error` on failure.
function checker:report_tcp_failure(ip, port, hostname, operation, check, check_cfg)

  local checks = (check == "active" and check_cfg) or self.checks[check or "passive"]
  local limit = checks.unhealthy.tcp_failures

  -- TODO what do we do with the `operation` information
  return incr_counter(self, "unhealthy", ip, port, hostname, limit, CTR_TCP)

end


--- Report a timeout failure.
-- If `unhealthy.timeouts` is set to zero in the configuration,
-- this function is a no-op and returns `true`.
-- @param ip IP address of the target being checked.
-- @param port the port being checked against.
-- @param hostname (optional) hostname of the target being checked.
-- @param check (optional) the type of check, either "passive" or "active", default "passive".
-- @return `true` on success, or `nil + error` on failure.
function checker:report_timeout(ip, port, hostname, check, check_cfg)

  local checks = (check == "active" and check_cfg) or self.checks[check or "passive"]
  local limit = checks.unhealthy.timeouts

  return incr_counter(self, "unhealthy", ip, port, hostname, limit, CTR_TIMEOUT)

end


--- Sets the current status of all targets with the given hostname and port.
-- @param hostname hostname being checked.
-- @param port the port being checked against
-- @param is_healthy boolean: `true` for healthy, `false` for unhealthy
-- @return `true` on success, or `nil + error` on failure.
function checker:set_all_target_statuses_for_hostname(hostname, port, is_healthy)
  assert(type(hostname) == "string", "no hostname provided")
  port = assert(tonumber(port), "no port number provided")
  assert(type(is_healthy) == "boolean")

  local all_ok = true
  local errs = {}
  for _, target in ipairs(self.targets) do
    if target.port == port and target.hostname == hostname then
      local ok, err = self:set_target_status(target.ip, port, hostname, is_healthy)
      if not ok then
        all_ok = nil
        table.insert(errs, err)
      end
    end
  end

  return all_ok, #errs > 0 and table.concat(errs, "; ") or nil
end


--- Sets the current status of the target.
-- This will immediately set the status and clear its counters.
-- @param ip IP address of the target being checked
-- @param port the port being checked against
-- @param hostname (optional) hostname of the target being checked.
-- @param is_healthy boolean: `true` for healthy, `false` for unhealthy
-- @return `true` on success, or `nil + error` on failure
function checker:set_target_status(ip, port, hostname, is_healthy)
  ip   = tostring(assert(ip, "no ip address provided"))
  port = assert(tonumber(port), "no port number provided")
  assert(type(is_healthy) == "boolean")
  hostname = hostname or ip

  local health_report = is_healthy and "healthy" or "unhealthy"

  local target = get_target(self, ip, port, hostname)
  if not target then
    -- sync issue: warn, but return success
    self:log(WARN, "trying to set status for a target that is not in the list: ", ip, ":", port)
    return true
  end

  local counter_key = key_for(self.TARGET_COUNTER, ip, port, hostname)

  local ok, err = locking_target(self, ip, port, hostname, function()

    local written, write_err = write_target_state(self, ip, port, hostname, health_report)
    if written == false then
      -- removed meanwhile by another worker
      self:log(DEBUG, "not setting the status of a target that was removed: ",
                      hostname, " ", ip, ":", port)
      return true
    end

    if written == nil then
      -- e.g. the shm is full. The other workers are told anyway, as they
      -- were before.
      self:log(ERR, "failed to write state '", health_report, "' of ", hostname,
                    " ", ip, ":", port, " to shm: ", write_err)
    end

    -- announce the change before anything else can fail
    self:raise_event(self.events[health_report], ip, port, hostname)
    self:log(WARN, health_report, " forced for ", hostname, " ", ip, ":", port)

    local _, err = self.shm:set(counter_key, 0)
    if written == nil then
      return nil, write_err
    end
    if err then
      return nil, err
    end

    return true

  end)

  return ok, err
end


-- Introspection function for testing
local function test_get_counter(self, ip, port, hostname)
  return locking_target(self, ip, port, hostname, function()
    local counter = self.shm:get(key_for(self.TARGET_COUNTER, ip, port, hostname))
    local internal_health = (get_target(self, ip, port, hostname) or EMPTY).internal_health
    return counter, internal_health
  end)
end


--============================================================================
-- Healthcheck runner
--============================================================================


-- Runs a single healthcheck probe
function checker:run_single_check(ip, port, hostname, hostheader)
  local active = self.checks.active

  local sock, err = ngx.socket.tcp()
  if not sock then
    self:log(ERR, "failed to create stream socket: ", err)
    return
  end

  sock:settimeout(active.timeout * 1000)

  local ok
  ok, err = sock:connect(ip, port)
  if not ok then
    if err == "timeout" then
      sock:close()  -- timeout errors do not close the socket.
      return self:report_timeout(ip, port, hostname, "active", active)
    end
    return self:report_tcp_failure(ip, port, hostname, "connect", "active", active)
  end

  if active.type == "tcp" then
    sock:close()
    return self:report_success(ip, port, hostname, "active", active)
  end

  if active.type == "https" then
    local https_sni, session, err
    https_sni = active.https_sni or hostheader or hostname
    if self.ssl_cert and self.ssl_key then
      ok, err = sock:setclientcert(self.ssl_cert, self.ssl_key)

      if not ok then
        self:log(ERR, "failed to set client certificate: ", err)
      end
    end

    session, err = sock:sslhandshake(nil, https_sni,
                                     active.https_verify_certificate)

    if not session then
      sock:close()
      self:log(ERR, "failed SSL handshake with '", hostname or "", " (", ip, ":", port, ")', using server name (sni) '", https_sni, "': ", err)
      return self:report_tcp_failure(ip, port, hostname, "connect", "active", active)
    end

  end

  local req_headers = active.req_headers
  local headers = ""
  if active._headers_str then
    headers = active._headers_str
  else
    local headers_length = nkeys(req_headers)
    if headers_length > 0 then
      if is_array(req_headers) then
        self:log(WARN, "array headers is deprecated")
        headers = table.concat(req_headers, "\r\n")
      else
        headers = new_tab(0, headers_length)
        local idx = 0
        for key, values in pairs(req_headers) do
            if type(values) == "table" then
              for _, value in ipairs(values) do
                idx = idx + 1
                headers[idx] = key .. ": " .. tostring(value)
              end
            else
              idx = idx + 1
              headers[idx] = key .. ": " .. tostring(values)
            end
        end
        headers = table.concat(headers, "\r\n")
      end
      if #headers > 0 then
        headers = headers .. "\r\n"
      end
    end
    active._headers_str = headers
  end

  local method = active.http_method
  local path = active.http_path
  local body = active.http_req_body
  local final_hostheader = hostheader or hostname or ip
  local request
  if body and #body > 0 then
    request = ("%s %s HTTP/1.1\r\nConnection: close\r\n%sHost: %s\r\nContent-Length: %d\r\n\r\n%s")
              :format(method, path, headers, final_hostheader, #body, body)
  else
    request = ("%s %s HTTP/1.1\r\nConnection: close\r\n%sHost: %s\r\n\r\n")
              :format(method, path, headers, final_hostheader)
  end
  self:log(DEBUG, "request: ", request)

  local bytes
  bytes, err = sock:send(request)
  if not bytes then
    self:log(ERR, "failed to send http request to '", hostname, " (", ip, ":", port, ")': ", err)
    if err == "timeout" then
      sock:close()  -- timeout errors do not close the socket.
      return self:report_timeout(ip, port, hostname, "active", active)
    end
    return self:report_tcp_failure(ip, port, hostname, "send", "active", active)
  end

  local status_line
  status_line, err = sock:receive()
  if not status_line then
    self:log(ERR, "failed to receive status line from '", hostname, " (",ip, ":", port, ")': ", err)
    if err == "timeout" then
      sock:close()  -- timeout errors do not close the socket.
      return self:report_timeout(ip, port, hostname, "active", active)
    end
    return self:report_tcp_failure(ip, port, hostname, "receive", "active", active)
  end

  local from, to = re_find(status_line,
                          [[^HTTP/\d+\.\d+\s+(\d+)]],
                          "joi", nil, 1)
  local status
  if from then
    status = tonumber(status_line:sub(from, to))
  else
    self:log(ERR, "bad status line from '", hostname, " (", ip, ":", port, ")': ", status_line)
    -- note: 'status' will be reported as 'nil'
  end

  sock:close()

  self:log(DEBUG, "Reporting '", hostname, " (", ip, ":", port, ")' (got HTTP ", status, ")")

  return self:report_http_status(ip, port, hostname, status, "active", active)
end

-- executes a work package (a list of checks) sequentially
function checker:run_work_package(work_package)
  for _, work_item in ipairs(work_package) do
    self:log(DEBUG, "Checking ", work_item.hostname, " ",
                    work_item.hostheader and "(host header: ".. work_item.hostheader .. ")"
                    or "", work_item.ip, ":", work_item.port,
                    " (currently ", work_item.debug_health, ")")
    local hostheader = work_item.hostheader or work_item.hostname
    self:run_single_check(work_item.ip, work_item.port, work_item.hostname, hostheader)
  end
end

-- runs the active healthchecks concurrently, in multiple work packages.
-- @param list the list of targets to check
function checker:active_check_targets(list)
  local idx = 1
  local work_packages = {}

  for _, work_item in ipairs(list) do
    local package = work_packages[idx]
    if not package then
      package = {}
      work_packages[idx] = package
    end
    package[#package + 1] = work_item
    idx = idx + 1
    if idx > self.checks.active.concurrency then idx = 1 end
  end

  -- hand out work-packages to the threads, note the "-1" because this timer
  -- thread will handle the last package itself.
  local threads = {}
  for i = 1, #work_packages - 1 do
    threads[i] = ngx.thread.spawn(self.run_work_package, self, work_packages[i])
  end
  -- run last package myself
  self:run_work_package(work_packages[#work_packages])

  -- wait for everybody to finish
  for _, thread in ipairs(threads) do
    ngx.thread.wait(thread)
  end
end

--============================================================================
-- Internal callbacks, timers and events
--============================================================================
-- The timer callbacks are responsible for checking the status, upon success/
-- failure they will call the health-management functions to deal with the
-- results of the checks.


-- @return `true` on success, or false if the lock was not acquired, or `nil + error`
-- in case of errors
local function get_periodic_lock(shm, key)
  local my_pid = ngx_worker_pid()
  local checker_pid = shm:get(key)

  if checker_pid == nil then
    -- no worker is checking, try to acquire the lock
    local ok, err = shm:add(key, my_pid, LOCK_PERIOD)
    if not ok then
      if err == "exists" then
        -- another worker got the lock before
        return false
      end
      ngx_log(ERR, "failed to add key '", key, "': ", err)
      return nil, err
    end
  elseif checker_pid ~= my_pid then
    -- another worker is checking
    return false
  end

  return true
end


-- touch the shm to refresh the valid period
local function renew_periodic_lock(shm, key)
  local my_pid = ngx_worker_pid()

  local _, err = shm:set(key, my_pid, LOCK_PERIOD)
  if err then
    ngx_log(ERR, "failed to update key '", key, "': ", err)
  end
end


--- Active health check callback function.
-- @param self the checker object this timer runs on
-- @param health_mode either "healthy" or "unhealthy" to indicate what check
local function checker_callback(self, health_mode)
  if self.checker_callback_count then
    self.checker_callback_count = self.checker_callback_count + 1
  end

  local list_to_check = {}
  local targets, err = fetch_target_list(self)
  if not targets then
    self:log(ERR, "checker_callback: ", err)
    return
  end

  for _, target in ipairs(targets) do
    local tgt = get_target(self, target.ip, target.port, target.hostname)
    local internal_health = tgt and tgt.internal_health or nil
    if (health_mode == "healthy" and (internal_health == "healthy" or
                                      internal_health == "mostly_healthy"))
    or (health_mode == "unhealthy" and (internal_health == "unhealthy" or
                                        internal_health == "mostly_unhealthy"))
    then
      list_to_check[#list_to_check + 1] = {
        ip = target.ip,
        port = target.port,
        hostname = target.hostname,
        hostheader = target.hostheader,
        meta = target.meta,
        debug_health = internal_health,
      }
    end
  end

  if not list_to_check[1] then
    self:log(DEBUG, "checking ", health_mode, " targets: nothing to do")
  else
    local timer = resty_timer({
      interval = 0,
      recurring = false,
      immediate = false,
      detached = true,
      expire = function()
        self:log(DEBUG, "checking ", health_mode, " targets: #", #list_to_check)
        self:active_check_targets(list_to_check)
      end,
    })
    if timer == nil then
      self:log(ERR, "failed to create timer to check ", health_mode)
    end
  end
end

-- Event handler callback.
-- `status_ver` is bumped whenever the answer of `get_target_status()` changes
-- for a target: its health moves between the healthy and the unhealthy side,
-- or the target appears in, or disappears from, this worker's copy. Callers
-- that cache what they derive from the targets' statuses use it as the cache
-- version; for them an unknown target is not the same as an unhealthy one
-- (Apache APISIX treats it as usable).
function checker:event_handler(event_name, ip, port, hostname)

  local target_found = get_target(self, ip, port, hostname)

  if event_name == self.events.remove then
    if self.target_hostheaders then
      self.target_hostheaders[key_for(self.TARGET_STATE, ip, port, hostname or ip)] = nil
    end
    if target_found then
      -- remove hash part
      self.targets[target_found.ip][target_found.port][target_found.hostname] = nil
      if not next(self.targets[target_found.ip][target_found.port]) then
        -- no more hostnames on this port, so delete it
        self.targets[target_found.ip][target_found.port] = nil
      end
      if not next(self.targets[target_found.ip]) then
        -- no more ports on this ip, so delete it
        self.targets[target_found.ip] = nil
      end
      -- remove from list part
      for i, target in ipairs(self.targets) do
        if target.ip == ip and target.port == port and
          target.hostname == hostname then
          table_remove(self.targets, i)
          break
        end
      end
      self.status_ver = self.status_ver + 1
      self.membership_changed = true
      self:log(DEBUG, "event: target '", hostname or "", " (", ip, ":", port,
                      ")' removed")

    else
      self:log(WARN, "event: trying to remove an unknown target '",
                      hostname or "", "(", ip, ":", port, ")'")
    end

  elseif event_name == self.events.healthy or
         event_name == self.events.mostly_healthy or
         event_name == self.events.unhealthy or
         event_name == self.events.mostly_unhealthy
         then
    local is_new = not target_found
    if is_new then
      -- it is a new target, must add it first
      target_found = { ip = ip, port = port, hostname = hostname or ip }
      self.targets[target_found.ip] = self.targets[target_found.ip] or {}
      self.targets[target_found.ip][target_found.port] = self.targets[target_found.ip][target_found.port] or {}
      self.targets[target_found.ip][target_found.port][target_found.hostname] = target_found
      self.targets[#self.targets + 1] = target_found
      self.membership_changed = true
      self:log(DEBUG, "event: target added '", hostname or "", "(", ip, ":", port, ")'")
    end
    do
      local from_status = target_found.internal_health
      local to_status = event_name
      local from = from_status == "healthy" or from_status == "mostly_healthy"
      local to = to_status == "healthy" or to_status == "mostly_healthy"

      -- a new target was unknown until now, whatever its state
      if from ~= to or is_new then
        self.status_ver = self.status_ver + 1
      end

      self:log(DEBUG, "event: target status '", hostname or "", "(", ip, ":",
                port, ")' from '", from, "' to '", to, "', ver: ", self.status_ver)
    end
    target_found.internal_health = event_name

  elseif event_name == self.events.clear then
    -- clear local cache
    if next(self.targets) then
      self.status_ver = self.status_ver + 1
    end
    self.targets = {}
    if self.target_hostheaders then
      self.target_hostheaders = {}
    end
    self.membership_changed = true
    self:log(DEBUG, "event: local cache cleared")

  else
    self:log(WARN, "event: unknown event received '", event_name, "'")
  end
end


------------------------------------------------------------------------------
-- Reconciling the copy of each worker with shm.
--
-- A worker's copy of the targets is kept up to date by events. An event that
-- does not arrive (lost in transport, or dispatched before the checker
-- subscribed) leaves the copy wrong until the same target changes again.
--
-- So every change is numbered: `raise_event()` increments a version of the
-- checker and a version shared by all checkers of the shm, both kept in the
-- shm, after the change itself was written, and sends the two numbers along
-- with the event. A worker that got every event knows the versions the shm
-- must have, and a timer compares them in every worker (see `reconcile`):
--
-- * one read per shm when nothing is missing, however many checkers and
--   changes there are;
-- * when the shm is ahead, and still is after EVENT_GRACE (the events may be
--   on their way), the version of each checker is read, and the checkers
--   that are behind are compared with shm, target by target;
-- * in the background, every checker is also compared in turn whatever the
--   versions say, SWEEP_UNITS of work per run, and not more than once in
--   SWEEP_ROUND_TICKS runs. That repairs what versions cannot tell: a version
--   key evicted from a full shm, or changes made during a reload by workers
--   that still run an older version of this module.
--
-- A comparison yields after every SYNC_BATCH units of work, and only one runs
-- at a time in a worker. While a checker is being compared, the events for it
-- are kept and applied when the comparison is done.
--
-- A comparison covers the changes up to the version it read first, so their
-- events are ignored when they come late: `version_applied`. That only holds
-- when shm told everything. When the state key of a listed target, or the
-- list, was evicted from a full shm, the events are the only source left:
-- `version_applied` is unset, every event is applied and followed by a
-- comparison, until one reads everything again. Each target also keeps the
-- version of the last change the copy took for it (`target.version`), so that
-- an event that is older than that does not put an old status back.
------------------------------------------------------------------------------

local RECONCILE_INTERVAL = CHECK_INTERVAL
-- how long the events of the latest changes get to arrive, before the shm
-- being ahead is taken for a lost event
local EVENT_GRACE = 0.005
-- work between two yields, in units of one status comparison (a key, a shm
-- read: about 0.5 microseconds, a few times that on data that is not cached)
local SYNC_BATCH = 1000
-- the background comparison: work per run of the timer, and the least number
-- of runs between two comparisons of the same checker (10 s). With many
-- targets a round takes longer: (targets + 2 * checkers) / SWEEP_UNITS runs.
local SWEEP_UNITS = 20
local SWEEP_ROUND_TICKS = 100
local SYNC_COST_LISTED = 3     -- a listed target, in a comparison of the members
local SYNC_COST_CHECKER = 2    -- a checker: its version and its list are read
local MAX_QUEUED_EVENTS = 1000
local MAX_AHEAD = 128
-- an event this far behind the version of the copy is not a late one
local STALE_VERSION_GAP = 1000
-- a comparison that keeps failing is logged this often
local SYNC_ERROR_LOG_INTERVAL = 60
local SHM_VERSION_KEY = SHM_PREFIX .. ":shm_version"
local WEAK_KEYS = { __mode = "k" }

local reconcile_timer
local reconciling = false
local reconcile_again = false
local reconcile_tick = 0
local sync_seq = 0
-- checkers to compare with shm on the next run
resync_pending = setmetatable({}, WEAK_KEYS)
-- every checker of the worker, in an array that can be walked in pieces: a
-- checker that was collected leaves a hole, closed by `compact_checkers`
local checkers = setmetatable({}, { __mode = "v" })
local checkers_n = 0
-- the background comparison: where it is, what it owes, when the round began
local sweep_pos = 0
local sweep_debt = 0
local sweep_holes = 0
local sweep_round_tick = 0
-- shm name => what this worker knows of its version; and the same in an
-- array, which the timer can walk while it yields
local shm_versions = {}
local shm_trackers = {}
-- events modules in which `shm_event` is registered
local shm_event_registered = setmetatable({}, WEAK_KEYS)
-- counters, for tests and benchmarks
local reconcile_stats = { runs = 0, scans = 0, compared = 0, members = 0,
                          corrected = 0, yields = 0, queued = 0 }


-- A version key that does not exist starts from the time in ms, so that one
-- that was evicted from a full shm does not come back to a value a worker has
-- already seen.
local function version_init()
  return math_floor(ngx_now() * 1000)
end


-- Increments the version of the checker and of its shm. Callers write the
-- change to shm first, so a version always announces data that can be read.
-- @return the two new versions; either is `nil` when it could not be written.
function bump_versions(self)
  local init = version_init()
  local version, err = self.shm:incr(self.TARGET_VERSION, 1, init)
  if not version then
    self:log(WARN, "failed to increment the target version: ", err)
  end

  local shm_version
  shm_version, err = self.shm:incr(SHM_VERSION_KEY, 1, init)
  if not shm_version then
    self:log(WARN, "failed to increment the version of the shm: ", err)
  end

  return version, shm_version
end


-- Sets the shm version this worker has accounted for, keeping the events
-- that arrived ahead of it.
local function shm_version_set(tracker, version)
  tracker.expected = version
  if tracker.n_ahead == 0 then
    return
  end

  local ahead, n = tracker.ahead, 0
  for seen in pairs(ahead) do
    if version and seen > version then
      n = n + 1
    else
      ahead[seen] = nil
    end
  end
  if version then
    while ahead[version + 1] do
      version = version + 1
      ahead[version] = nil
      n = n - 1
    end
    tracker.expected = version
  end
  tracker.n_ahead = n
end


-- Called for every event of this worker: counts the changes announced in each
-- shm, from all checkers, including those this worker has no checker for.
-- When they are all accounted for, the timer has nothing to look at.
local function shm_event(data)
  local shm_version = type(data) == "table" and data.shm_version
  if not shm_version then
    return
  end
  local tracker = shm_versions[data.shm]
  if not tracker then
    return
  end

  local expected = tracker.expected
  if expected then
    if shm_version <= expected then
      return
    end
    if shm_version == expected + 1 and tracker.n_ahead == 0 then
      tracker.expected = shm_version
      return
    end
  end

  -- an earlier event is late or lost: remember this one, in case it is late
  if tracker.n_ahead >= MAX_AHEAD then
    -- too many: the next run of the timer looks at every checker
    tracker.ahead, tracker.n_ahead, tracker.expected = {}, 0, false
    return
  end
  if not tracker.ahead[shm_version] then
    tracker.ahead[shm_version] = true
    tracker.n_ahead = tracker.n_ahead + 1
  end
  if expected then
    shm_version_set(tracker, expected)
  end
end


-- Starts counting the changes of the shm of a checker, once per shm.
local function track_shm_version(self)
  if not shm_event_registered[worker_events] then
    shm_event_registered[worker_events] = true
    worker_events.register(shm_event)
  end

  if not shm_versions[self.shm_name] then
    self.shm:add(SHM_VERSION_KEY, version_init())
    -- read after subscribing: an event dispatched before that is included
    local tracker = {
      name = self.shm_name,
      shm = self.shm,
      expected = self.shm:get(SHM_VERSION_KEY),
      ahead = {},
      n_ahead = 0,
    }
    shm_versions[self.shm_name] = tracker
    shm_trackers[#shm_trackers + 1] = tracker
  end
end


function remember_removed(self, key, version)
  if not version then
    return
  end
  local removed = self.removed_versions
  if not removed then
    removed = {}
    self.removed_versions = removed
    self.removed_versions_n = 0
  end
  if removed[key] then
    removed[key] = version
    return
  end
  if self.removed_versions_n >= MAX_REMOVED_VERSIONS then
    -- history beyond this bound needs another comparison, not more memory
    resync_pending[self] = true
    return
  end
  removed[key] = version
  self.removed_versions_n = self.removed_versions_n + 1
end


local function forget_removed(self, key)
  local removed = self.removed_versions
  if not removed or not removed[key] then
    return
  end
  removed[key] = nil
  self.removed_versions_n = self.removed_versions_n - 1
  if self.removed_versions_n == 0 then
    self.removed_versions = nil
  end
end


-- Applies an event of a checker. The wrapper queues it while a comparison or
-- its queued events are being drained.
local function apply_event(self, event, data)
  if data.shm and data.shm ~= self.shm_name then
    -- from the checker that has this name in another shm: the source of an
    -- event only has the name
    return
  end

  if not self.targets then
    -- the initial load was deferred to a timer and has not run yet
    resync_pending[self] = true
    return
  end

  local version = data.version
  if version then
    local applied = self.version_applied
    if applied then
      if version <= applied then
        -- a comparison with shm already covered this change. An event that
        -- is far behind is not a late one: the version key was made again
        -- from an earlier time (evicted, and the clock set back), so what
        -- this worker counted means nothing, and the checker is compared.
        if applied - version > STALE_VERSION_GAP then
          resync_pending[self] = true
        end
        return
      end
      if version == applied + 1 then
        self.version_applied = version
      else
        -- an earlier event is late or lost: this one is applied as it comes,
        -- and the next run of the timer compares the checker with shm
        resync_pending[self] = true
      end
    else
      -- the last comparison could not read everything from shm (or there is
      -- no version to go by): what it missed may be in this event
      resync_pending[self] = true
    end

    if event == self.events.clear then
      -- an older clear does not erase targets added or changed after it
      local count, kept = #self.targets, 0
      for i = 1, count do
        local target = self.targets[i]
        if target.version and target.version > version then
          kept = kept + 1
          self.targets[kept] = target
        else
          local by_port = self.targets[target.ip]
          local by_hostname = by_port[target.port]
          by_hostname[target.hostname or target.ip] = nil
          if not next(by_hostname) then
            by_port[target.port] = nil
          end
          if not next(by_port) then
            self.targets[target.ip] = nil
          end
          local removed_key = key_for(self.TARGET_STATE, target.ip,
                                      target.port, target.hostname or target.ip)
          if self.target_hostheaders then
            self.target_hostheaders[removed_key] = nil
          end
          remember_removed(self, key_for(self.TARGET_STATE, target.ip,
                                         target.port, target.hostname), version)
        end
      end
      for i = kept + 1, count do
        self.targets[i] = nil
      end
      if kept < count then
        -- a clear is one routing-view change, however many targets it removes
        self.status_ver = self.status_ver + 1
        self.membership_changed = true
      end
      return
    end

    local ip = data.ip
    if ip then
      -- The changes of one target are applied in their order: an event that
      -- is older than what the copy has for the target, from a later event
      -- or from shm, would put an old status back.
      local port, hostname = data.port, data.hostname
      local target = get_target(self, ip, port, hostname)
      local seen = target and target.version
      if seen and version <= seen then
        return
      end

      local target_key = key_for(self.TARGET_STATE, ip, port, hostname)
      local removed = self.removed_versions
      local removed_version = removed and removed[target_key]
      if not target and removed_version and version <= removed_version then
        return
      end

      self:event_handler(event, ip, port, hostname)

      target = get_target(self, ip, port, hostname)
      if target then
        forget_removed(self, target_key)
        target.version = version
        if data.hostheader_marker ~= nil and self.target_hostheaders then
          self.target_hostheaders[key_for(self.TARGET_STATE, ip, port, hostname or ip)] = data.hostheader_marker
        end
      elseif event == self.events.remove then
        remember_removed(self, target_key, version)
      end
      return
    end
  end
  -- an event without a version comes from a worker that runs an older version
  -- of this module, during a reload: it is applied as it always was

  local res = self:event_handler(event, data.ip, data.port, data.hostname)
  if data.ip and data.hostheader_marker ~= nil and self.target_hostheaders
     and get_target(self, data.ip, data.port, data.hostname)
  then
    self.target_hostheaders[key_for(self.TARGET_STATE, data.ip, data.port, data.hostname or data.ip)] = data.hostheader_marker
  end
  return res
end


local function on_event(self, event, data)
  if self.syncing or self.event_draining or self.event_queue then
    if data.shm and data.shm ~= self.shm_name then
      return
    end
    -- applied when the comparison and the current drain are done
    local queue = self.event_queue
    if not queue then
      queue = {}
      self.event_queue = queue
    end
    local n = #queue
    if n >= MAX_QUEUED_EVENTS * 2 then
      self.event_queue_overflow = true
    else
      queue[n + 1], queue[n + 2] = event, data
      reconcile_stats.queued = reconcile_stats.queued + 1
    end
    return
  end

  apply_event(self, event, data)
end


-- Counts `units` of work, and yields when SYNC_BATCH of them are done.
-- @return `true` when it yielded.
local function sync_spend(budget, units)
  local left = budget.left - units
  if left > 0 then
    budget.left = left
    return false
  end

  budget.left = SYNC_BATCH
  reconcile_stats.yields = reconcile_stats.yields + 1
  ngx_sleep(0)
  return true
end


-- A target whose state could not be read from shm in a comparison at
-- `version`: what the copy has for it stays, and so does the version of it,
-- unless that is from before the version key was made again from an earlier
-- time (see STALE_VERSION_GAP), when it would keep later events out. When the
-- version key itself is gone, nothing tells whether it will be made again
-- from an earlier time: the version of the target is dropped, and an older
-- event of it that arrives after that is applied.
local function sync_unread(target, version)
  local seen = target.version
  if seen and (not version or seen > version) then
    target.version = version
  end
end


-- The body of `sync_from_shm`: see there. `self.syncing` is set, so the copy
-- only changes here, or under `clear()` and `stop()`, which end the pass.
-- `version` is the version of the checker that was read before anything else.
-- @return the number of corrections, and whether shm told everything (`false`
-- when the list, or the state of a listed target, was not there); or `false`
-- when the pass was cut short.
local function sync_targets(self, budget, raw, members, version)
  local shm, events = self.shm, self.events
  local targets = self.targets
  local state_prefix = self.TARGET_STATE
  local corrected = 0
  -- Without a list nothing tells which targets are listed. A checker that
  -- has no target either has nothing to compare, unless a change was
  -- announced since this copy was last in step: every change writes the
  -- list, so it was there and is gone.
  local covered = raw ~= nil or (targets[1] == nil and version == self.version_applied)

  if not members then
    -- same members as when they were last compared: only the statuses
    local i = 1
    local target = targets[1]
    while target do
      local state = INTERNAL_STATES[shm:get(key_for(state_prefix, target.ip, target.port,
                                                    target.hostname))]
      if state then
        if state ~= target.internal_health then
          self:event_handler(events[state], target.ip, target.port, target.hostname)
          corrected = corrected + 1
        end
        target.version = version
      else
        -- a state key evicted from a full shm tells nothing: the copy is kept
        covered = false
        sync_unread(target, version)
      end
      if sync_spend(budget, 1) and (self.targets ~= targets or self.stopped) then
        return false
      end
      i = i + 1
      target = targets[i]
    end
    return corrected, covered
  end

  local list = deserialize(raw)
  local listed = #list
  local hdr_gen = self.hostheaders_gen
  -- decoding is one step that cannot be split: it is paid for afterwards
  if sync_spend(budget, listed) and (self.targets ~= targets or self.stopped) then
    return false
  end

  sync_seq = sync_seq + 1
  local mark = sync_seq
  local complete = true
  for i = 1, listed do
    local entry = list[i]
    local ip, port, hostname = entry.ip, entry.port, entry.hostname or entry.ip
    local target_key = key_for(state_prefix, ip, port, hostname)
    forget_removed(self, target_key)
    local state = INTERNAL_STATES[shm:get(target_key)]
    local target = get_target(self, ip, port, hostname)
    if state then
      if not target or target.internal_health ~= state then
        self:event_handler(events[state], ip, port, hostname)
        corrected = corrected + 1
        target = target or get_target(self, ip, port, hostname)
      end
      if target then
        target.version = version
      end
    else
      covered = false
      if target then
        sync_unread(target, version)
      else
        -- listed, but its state key was evicted: it cannot be added without
        -- a status, so the members are compared again next time
        complete = false
      end
    end
    if target then
      target.sync_mark = mark
    end
    if self.target_hostheaders and self.hostheaders_gen == hdr_gen then
      self.target_hostheaders[target_key] = entry.hostheader or false
    end
    if sync_spend(budget, SYNC_COST_LISTED) and (self.targets ~= targets or self.stopped) then
      return false
    end
  end

  -- the targets that are not listed any more, removed in one pass
  local count, kept = #targets, 0
  for i = 1, count do
    local target = targets[i]
    if target.sync_mark == mark then
      kept = kept + 1
      targets[kept] = target
    else
      local by_port = targets[target.ip]
      local by_hostname = by_port[target.port]
      by_hostname[target.hostname or target.ip] = nil
      if not next(by_hostname) then
        by_port[target.port] = nil
      end
      if not next(by_port) then
        targets[target.ip] = nil
      end
      local removed_key = key_for(state_prefix, target.ip, target.port, target.hostname or target.ip)
      if self.target_hostheaders then
        self.target_hostheaders[removed_key] = nil
      end
      remember_removed(self, removed_key, version)
    end
    if sync_spend(budget, 1 / 8) and (self.targets ~= targets or self.stopped) then
      return false
    end
  end
  for i = kept + 1, count do
    targets[i] = nil
  end
  if kept < count then
    -- callers treat a target they don't know as usable: the routing view
    -- changed
    self.status_ver = self.status_ver + 1
    corrected = corrected + count - kept
  end

  -- from here on, a comparison of the statuses is enough until the list or
  -- the members of the copy change
  self.membership_changed = nil
  self.synced_list = complete and raw or nil

  if not covered then
    local removed = self.removed_versions
    if removed then
      for key, seen in pairs(removed) do
        if seen and seen > version then
          removed[key] = version
        end
      end
    end
  end

  return corrected, covered
end


local function read_sync_version(self)
  local version = self.shm:get(self.TARGET_VERSION)
  if not version then
    -- A missing version key makes all removal markers unreliable, even if
    -- the subsequent list read fails.
    self.removed_versions = nil
    self.removed_versions_n = nil
  end
  return version
end


-- Compares the copy this worker has of the targets of a checker with shm, and
-- corrects it: targets missing from the copy are added, targets that are no
-- longer listed are removed, statuses are taken from shm, and `status_ver` is
-- incremented when the routing view changed (as `event_handler` does).
-- Must run where it can yield.
-- @return the number of corrections; `false` when the pass was cut short and
-- is to be done again; or `nil + error`.
local function sync_from_shm(self, budget)
  if not self.targets then
    -- the initial load was deferred to a timer and has not run yet
    resync_pending[self] = true
    return false
  end

  local shm = self.shm
  -- Read the version before the list so the comparison only covers changes
  -- that had already happened when it read membership.
  local version = read_sync_version(self)
  local raw, err = shm:get(self.TARGET_LIST)
  if not raw and not err then
    -- Events can advance this worker's copy while it waits for the list lock.
    -- After the wait, read both values again without yielding between them.
    raw, err = read_locked(self, self.TARGET_LIST_LOCK, function()
      version = read_sync_version(self)
      return read_list_under_lock(self, true)
    end)
    if self.stopped and not err then
      return false
    end
  end
  if err then
    return nil, "failed to fetch target_list from shm: " .. err
  end

  -- every change writes the list, so a missing list was evicted from a full
  -- shm (or the checker never had a target): nothing tells which targets are
  -- listed, and only the statuses are compared
  local members = raw ~= nil and (raw ~= self.synced_list or self.membership_changed)
  reconcile_stats.compared = reconcile_stats.compared + 1
  if members then
    reconcile_stats.members = reconcile_stats.members + 1
  end

  self.syncing = true
  local ok, corrected, covered = pcall(sync_targets, self, budget, raw, members, version)
  self.syncing = nil

  if ok and corrected then
    -- What shm could not tell may still come in an event that is late: only
    -- a comparison that read everything covers the changes up to its
    -- version. After any other, every event is applied and followed by a
    -- comparison (see `on_event`).
    self.version_applied = covered and version or nil
    if covered then
      self.removed_versions = nil
      self.removed_versions_n = nil
    end
    -- The version this copy was last compared at, also when shm could not
    -- tell everything: the scan of the timer goes by it then, so that a
    -- change of another checker does not have this one compared again.
    self.version_compared = version
  end

  -- the events that arrived meanwhile
  local queue = self.event_queue
  if queue then
    self.event_queue = nil
    self.event_draining = true
    self.event_draining_queue = queue
    self.event_draining_idx = 1
    local i = 1
    local drain_ok, drain_err = pcall(function()
      while i <= #queue do
        if self.stopped then
          break
        end
        apply_event(self, queue[i], queue[i + 1])
        -- an error after this point cannot apply the event a second time
        i = i + 2
        self.event_draining_idx = i
        sync_spend(budget, 1)
      end
    end)

    if self.stopped or not drain_ok then
      local remaining = {}
      local function append(source, from)
        for j = from, #source, 2 do
          if #remaining >= MAX_QUEUED_EVENTS * 2 then
            self.event_queue_overflow = true
            resync_pending[self] = true
            return
          end
          remaining[#remaining + 1], remaining[#remaining + 2] = source[j], source[j + 1]
        end
      end
      append(queue, i)
      if self.event_queue then
        append(self.event_queue, 1)
      end
      self.event_queue = remaining
    end
    self.event_draining = nil
    self.event_draining_queue = nil
    self.event_draining_idx = nil
    if not drain_ok then
      error(drain_err)
    end
    if self.event_queue and not self.stopped then
      -- events that arrived during the drain get their own run
      resync_pending[self] = true
    end
  end
  if self.event_queue_overflow then
    self.event_queue_overflow = nil
    resync_pending[self] = true
  end

  if not ok then
    return nil, corrected
  end
  if not corrected then
    if not self.stopped then
      resync_pending[self] = true
    end
    return false
  end

  if corrected > 0 then
    reconcile_stats.corrected = reconcile_stats.corrected + corrected
    -- also expected when the timer runs between a change and its event
    self:log(INFO, "reconciled ", corrected, " target(s) with shm")
  end
  return corrected
end


-- Closes the holes that collected checkers left in `checkers`. Only called
-- by the timer when it is not walking the array.
local function compact_checkers()
  local kept = 0
  for i = 1, checkers_n do
    local checker_obj = checkers[i]
    if checker_obj then
      kept = kept + 1
      if kept ~= i then
        checkers[kept] = checker_obj
        checkers[i] = nil
      end
    end
  end
  checkers_n = kept
end


-- The background comparison: marks the next checkers in turn, for
-- SWEEP_UNITS of work per run of the timer.
local function sweep()
  if sweep_pos == 0 then
    -- between two rounds
    if reconcile_tick < sweep_round_tick + SWEEP_ROUND_TICKS then
      return
    end
    sweep_round_tick = reconcile_tick
    sweep_debt = 0
    if sweep_holes * 4 > checkers_n then
      compact_checkers()
    end
    sweep_holes = 0
  end

  sweep_debt = sweep_debt - SWEEP_UNITS
  -- at most this many slots are looked at, so that a run of holes or of
  -- stopped checkers costs no more than the work it replaces
  local slots = SWEEP_UNITS
  while sweep_debt < 0 and slots > 0 do
    sweep_pos = sweep_pos + 1
    if sweep_pos > checkers_n then
      -- the round is done
      sweep_pos = 0
      return
    end
    slots = slots - 1
    local checker_obj = checkers[sweep_pos]
    if not checker_obj then
      sweep_holes = sweep_holes + 1
    elseif not checker_obj.stopped then
      resync_pending[checker_obj] = true
      sweep_debt = sweep_debt + SYNC_COST_CHECKER
                   + (checker_obj.targets and #checker_obj.targets or 0)
    end
  end
end


-- One run of the timer, see the top of this section.
local function run_reconcile()
  local budget = { left = SYNC_BATCH }

  repeat
    reconcile_again = false
    reconcile_tick = reconcile_tick + 1
    reconcile_stats.runs = reconcile_stats.runs + 1

    sweep()

    -- was anything announced in a shm that did not arrive here as an event?
    for t = 1, #shm_trackers do
      local tracker = shm_trackers[t]
      local shm_name = tracker.name
      local version = tracker.shm:get(SHM_VERSION_KEY)
      local expected = tracker.expected
      if version ~= expected then
        local missed = true
        if version and expected and version > expected then
          -- the shm is ahead: the events may be on their way. With
          -- lua-resty-worker-events they wait in its shm for the next poll:
          -- they are dispatched now.
          if poll_dispatches then
            pcall(worker_events.poll)
            expected = tracker.expected
          end
          if not (expected and expected >= version) then
            ngx_sleep(EVENT_GRACE)
            expected = tracker.expected
          end
          missed = not (expected and expected >= version)
        end
        -- (otherwise the version key was evicted from a full shm, and maybe
        -- made again: nothing tells what happened meanwhile)

        if missed then
          reconcile_stats.scans = reconcile_stats.scans + 1
          -- what is announced from here on is counted on top of this
          shm_version_set(tracker, tracker.shm:get(SHM_VERSION_KEY))

          -- checkers created meanwhile are up to date
          for i = 1, checkers_n do
            local checker_obj = checkers[i]
            if checker_obj and checker_obj.shm_name == shm_name and not checker_obj.stopped
               and checker_obj.shm:get(checker_obj.TARGET_VERSION)
                   ~= (checker_obj.version_applied or checker_obj.version_compared)
            then
              resync_pending[checker_obj] = true
            end
            sync_spend(budget, 1)
          end
        end
      end
    end

    if next(resync_pending) then
      -- a copy: the loop below yields, and checkers are added meanwhile
      local list, n = {}, 0
      for checker_obj in pairs(resync_pending) do
        n = n + 1
        list[n] = checker_obj
      end
      resync_pending = setmetatable({}, WEAK_KEYS)

      for i = 1, n do
        local checker_obj = list[i]
        list[i] = false
        if not checker_obj.stopped then
          -- an error is kept from ending the run: the other checkers are
          -- still compared
          local pok, ok, err = pcall(sync_from_shm, checker_obj, budget)
          if not pok then
            ok, err = nil, ok
          end
          if ok == nil then
            -- tried again on the next run of the timer
            resync_pending[checker_obj] = true
            local now = ngx_now()
            local last = checker_obj.sync_error_logged
            if not last or now < last or now - last >= SYNC_ERROR_LOG_INTERVAL then
              checker_obj.sync_error_logged = now
              checker_obj:log(ERR, "failed to reconcile targets with shm (it is tried ",
                                   "again on every run of the timer): ", err)
            end
          elseif checker_obj.sync_error_logged then
            -- a failure after this one is a new one
            checker_obj.sync_error_logged = nil
          end
          sync_spend(budget, SYNC_COST_CHECKER)
        end
      end
    end
  until not reconcile_again or ngx_worker_exiting()
end


-- The timer of each worker, every RECONCILE_INTERVAL.
local function reconcile(premature)
  if premature then
    return
  end
  if reconciling then
    -- the previous run is not done: it yields while it works. It goes
    -- around once more when it is, so that nothing runs twice at a time.
    reconcile_again = true
    return
  end

  reconciling = true
  local ok, err = pcall(run_reconcile)
  reconciling = false
  if not ok then
    ngx_log(ERR, LOG_PREFIX, "failed to reconcile targets with shm: ", err)
  end
end


------------------------------------------------------------------------------
-- Initializing.
-- @section initializing
------------------------------------------------------------------------------

-- Log a message specific to this checker
-- @param level standard ngx log level constant
function checker:log(level, ...)
  ngx_log(level, worker_color(self.LOG_PREFIX), ...)
end


-- Raises an event for a change of the targets: a status, a target added or
-- removed, all of them cleared. The change is numbered (see `bump_versions`),
-- and the numbers go with the event.
function checker:raise_event(event_name, ip, port, hostname, hostheader_marker)
  local version, shm_version = bump_versions(self)
  local target = {
    ip = ip,
    port = port,
    hostname = hostname,
    hostheader_marker = hostheader_marker,
    version = version,
    shm_version = shm_version,
    shm = self.shm_name,
  }
  -- Not counted here for this worker: its own event can be lost as well, and
  -- its copy is only changed by the event.
  worker_events.post(self.EVENT_SOURCE, event_name, target)
end


--- Stop the background health checks.
-- The timers will be flagged to exit, but will not exit immediately. Only
-- after the current timers have expired they will be marked as stopped.
-- @return `true`
function checker:stop()
  self.checks.active.healthy.active = false
  self.checks.active.unhealthy.active = false
  worker_events.unregister(self.ev_callback, self.EVENT_SOURCE)
  -- not reconciled with shm while it gets no events
  self.stopped = true
  self:log(DEBUG, "healthchecker stopped")
  return true
end


--- Start the background health checks.
-- @return `true`, or `nil + error`.
function checker:start()
  if self.checks.active.healthy.interval > 0 then
    self.checks.active.healthy.active = true
    -- the first active check happens only after `interval`
    self.checks.active.healthy.last_run = ngx_now()
  end

  if self.checks.active.unhealthy.interval > 0 then
    self.checks.active.unhealthy.active = true
    self.checks.active.unhealthy.last_run = ngx_now()
  end

  worker_events.unregister(self.ev_callback, self.EVENT_SOURCE)  -- ensure we never double subscribe
  worker_events.register_weak(self.ev_callback, self.EVENT_SOURCE)

  if self.stopped then
    -- the events raised while it was stopped did not get here: the next run
    -- of the reconcile timer compares the copy with shm
    self.stopped = nil
    resync_pending[self] = true
  end

  self:log(DEBUG, "active check flagged as active")
  return true
end


--============================================================================
-- Create health-checkers
--============================================================================


local NO_DEFAULT = {}
local MAXNUM = 2^31 - 1


local function fail(ctx, k, msg)
  ctx[#ctx + 1] = k
  error(table.concat(ctx, ".") .. ": " .. msg, #ctx + 1)
end


local function fill_in_settings(opts, defaults, ctx)
  ctx = ctx or {}
  local obj = {}
  for k, default in pairs(defaults) do
    local v = opts[k]

    -- basic type-check of configuration
    if default ~= NO_DEFAULT
       and v ~= nil
       and type(v) ~= type(default) then
      fail(ctx, k, "invalid value")
    end

    if v ~= nil then
      if type(v) == "table" then
        if default[1] then -- do not recurse on arrays
          obj[k] = v
        else
          ctx[#ctx + 1] = k
          obj[k] = fill_in_settings(v, default, ctx)
          ctx[#ctx + 1] = nil
        end
      else
        if type(v) == "number" and (v < 0 or v > MAXNUM) then
          fail(ctx, k, "must be between 0 and " .. MAXNUM)
        end
        obj[k] = v
      end
    elseif default ~= NO_DEFAULT then
      if type(default) == "table" and not default[1] then
        obj[k] = fill_in_settings(EMPTY, default, ctx)
      else
        obj[k] = deepcopy(default)
      end
    end

  end
  return obj
end


local defaults = {
  name = NO_DEFAULT,
  shm_name = NO_DEFAULT,
  type = NO_DEFAULT,
  status_ver = 0,
  events_module = "resty.worker.events",
}


local checks_defaults = {
  checks = {
    active = {
      type = "http",
      timeout = 1,
      concurrency = 10,
      http_method = "GET",
      http_path = "/",
      http_req_body = "",
      https_sni = NO_DEFAULT,
      https_verify_certificate = true,
      headers = {""},
      healthy = {
        interval = 0, -- 0 = disabled by default
        http_statuses = { 200, 302 },
        successes = 2,
      },
      unhealthy = {
        interval = 0, -- 0 = disabled by default
        http_statuses = { 429, 404,
                          500, 501, 502, 503, 504, 505 },
        tcp_failures = 2,
        timeouts = 3,
        http_failures = 5,
      },
      req_headers = {""},
    },
    passive = {
      type = "http",
      healthy = {
        http_statuses = { 200, 201, 202, 203, 204, 205, 206, 207, 208, 226,
                          300, 301, 302, 303, 304, 305, 306, 307, 308 },
        successes = 5,
      },
      unhealthy = {
        http_statuses = { 429, 500, 503 },
        tcp_failures = 2,
        timeouts = 7,
        http_failures = 5,
      },
    },
  },
}


local function to_set(tbl, key)
  local set = {}
  for _, item in ipairs(tbl[key]) do
    set[item] = true
  end
  tbl[key] = set
end


local check_valid_type
do
  local valid_types = {
    http = true,
    tcp = true,
    https = true,
  }
  check_valid_type = function(var, val)
    assert(valid_types[val],
           var .. " can only be 'http', 'https' or 'tcp', got '" ..
           tostring(val) .. "'")
  end
end


local function parse_checks(checks, top_type)
  local parsed = fill_in_settings({ checks = checks }, checks_defaults).checks

  -- If using deprecated self.type, that takes precedence over
  -- a default value. TODO: remove this in a future version
  if top_type then
    check_valid_type("type", top_type)
    local raw_active = checks and checks.active
    local raw_passive = checks and checks.passive
    parsed.active.type = (raw_active and raw_active.type) or top_type
    parsed.passive.type = (raw_passive and raw_passive.type) or top_type
  end

  assert(parsed.active.healthy.successes < 255,        "checks.active.healthy.successes must be at most 254")
  assert(parsed.active.unhealthy.tcp_failures < 255,   "checks.active.unhealthy.tcp_failures must be at most 254")
  assert(parsed.active.unhealthy.http_failures < 255,  "checks.active.unhealthy.http_failures must be at most 254")
  assert(parsed.active.unhealthy.timeouts < 255,       "checks.active.unhealthy.timeouts must be at most 254")
  assert(parsed.passive.healthy.successes < 255,       "checks.passive.healthy.successes must be at most 254")
  assert(parsed.passive.unhealthy.tcp_failures < 255,  "checks.passive.unhealthy.tcp_failures must be at most 254")
  assert(parsed.passive.unhealthy.http_failures < 255, "checks.passive.unhealthy.http_failures must be at most 254")
  assert(parsed.passive.unhealthy.timeouts < 255,      "checks.passive.unhealthy.timeouts must be at most 254")

  check_valid_type("checks.active.type", parsed.active.type)
  check_valid_type("checks.passive.type", parsed.passive.type)
  assert(parsed.active.https_sni == nil
         or (type(parsed.active.https_sni) == "string"
             and not string_find(parsed.active.https_sni, "[\r\n%z]")),
         "checks.active.https_sni must be a string without CR/LF")
  assert(#parsed.active.http_method > 0
         and not string_find(parsed.active.http_method, "[%s%z]"),
         "checks.active.http_method must not contain whitespace or CR/LF")
  assert(not string_find(parsed.active.http_path, "[%s%z]"),
         "checks.active.http_path must not contain whitespace or CR/LF")
  parsed.active.req_headers = deepcopy(parsed.active.req_headers)
  if is_array(parsed.active.req_headers) then
    local hdr_count = nkeys(parsed.active.req_headers)
    for k in pairs(parsed.active.req_headers) do
      assert(type(k) == "number" and k >= 1 and math_floor(k) == k,
             "checks.active.req_headers entries must be a dense array")
    end
    for i = 1, hdr_count do
      local line = parsed.active.req_headers[i]
      assert(line ~= nil, "checks.active.req_headers entries must be a dense array")
      assert(type(line) == "string" and not string_find(line, "[\r\n%z]"),
             "checks.active.req_headers entries must be strings without CR/LF")
    end
  else
    for k, vals in pairs(parsed.active.req_headers) do
      assert(type(k) == "string" and #k > 0 and not string_find(k, "[\r\n%z:]"),
             "checks.active.req_headers header names must be valid strings")
      if type(vals) == "table" then
        local val_count = nkeys(vals)
        for vk in pairs(vals) do
          assert(type(vk) == "number" and vk >= 1 and math_floor(vk) == vk,
                 "checks.active.req_headers value lists must be dense arrays")
        end
        for i = 1, val_count do
          local val = vals[i]
          assert(val ~= nil and type(val) ~= "table"
                 and not string_find(tostring(val), "[\r\n%z]"),
                 "checks.active.req_headers values must not contain CR/LF")
        end
      else
        assert(not string_find(tostring(vals), "[\r\n%z]"),
               "checks.active.req_headers values must not contain CR/LF")
      end
    end
  end

  to_set(parsed.active.unhealthy, "http_statuses")
  to_set(parsed.active.healthy, "http_statuses")
  to_set(parsed.passive.unhealthy, "http_statuses")
  to_set(parsed.passive.healthy, "http_statuses")

  return parsed
end


--- Update the `checks` configuration of a running healthchecker in place,
-- preserving accumulated target health state and active probe cadence.
-- @param checks table with active/passive check settings (same schema as `new{ checks = ... }`).
-- @return `true` on success.
function checker:update_checks(checks)
  assert(type(checks) == "table", "checks must be a table")
  local next_checks = parse_checks(checks, self.type)

  if not self.stopped then
    local now = ngx_now()
    local prev_active = self.checks and self.checks.active
    if next_checks.active.healthy.interval > 0 then
      next_checks.active.healthy.active = true
      next_checks.active.healthy.last_run =
        (prev_active and prev_active.healthy.active and prev_active.healthy.last_run) or now
    end
    if next_checks.active.unhealthy.interval > 0 then
      next_checks.active.unhealthy.active = true
      next_checks.active.unhealthy.last_run =
        (prev_active and prev_active.unhealthy.active and prev_active.unhealthy.last_run) or now
    end
  end

  self.checks = next_checks
  return true
end

--- Creates a new health-checker instance.
-- It will be started upon creation.
--
-- *NOTE*: the returned `checker` object must be anchored, if not it will be
-- removed by Lua's garbage collector and the healthchecks will cease to run.
-- @param opts table with checker options. Options are:
--
-- * `name`: name of the health checker
-- * `shm_name`: the name of the `lua_shared_dict` specified in the Nginx configuration to use
-- * `ssl_cert`: certificate for mTLS connections (string or parsed object)
-- * `ssl_key`: key for mTLS connections (string or parsed object)
-- * `checks.active.type`: "http", "https" or "tcp" (default is "http")
-- * `checks.active.timeout`: socket timeout for active checks (in seconds)
-- * `checks.active.concurrency`: number of targets to check concurrently
-- * `checks.active.http_method`: method to use in the HTTP request to run on active checks (default is `GET`)
-- * `checks.active.http_path`: path to use in the HTTP request to run on active checks
-- * `checks.active.http_req_body`: body to send in the HTTP request to run on active checks (a non-empty body adds a `Content-Length` header)
-- * `checks.active.https_sni`: SNI server name incase of HTTPS
-- * `checks.active.https_verify_certificate`: boolean indicating whether to verify the HTTPS certificate
-- * `checks.active.headers`: one or more lists of values indexed by header name
-- * `checks.active.healthy.interval`: interval between checks for healthy targets (in seconds)
-- * `checks.active.healthy.http_statuses`: which HTTP statuses to consider a success
-- * `checks.active.healthy.successes`: number of successes to consider a target healthy
-- * `checks.active.unhealthy.interval`: interval between checks for unhealthy targets (in seconds)
-- * `checks.active.unhealthy.http_statuses`: which HTTP statuses to consider a failure
-- * `checks.active.unhealthy.tcp_failures`: number of TCP failures to consider a target unhealthy
-- * `checks.active.unhealthy.timeouts`: number of timeouts to consider a target unhealthy
-- * `checks.active.unhealthy.http_failures`: number of HTTP failures to consider a target unhealthy
-- * `checks.passive.type`: "http", "https" or "tcp" (default is "http"; for passive checks, "http" and "https" are equivalent)
-- * `checks.passive.healthy.http_statuses`: which HTTP statuses to consider a failure
-- * `checks.passive.healthy.successes`: number of successes to consider a target healthy
-- * `checks.passive.unhealthy.http_statuses`: which HTTP statuses to consider a success
-- * `checks.passive.unhealthy.tcp_failures`: number of TCP failures to consider a target unhealthy
-- * `checks.passive.unhealthy.timeouts`: number of timeouts to consider a target unhealthy
-- * `checks.passive.unhealthy.http_failures`: number of HTTP failures to consider a target unhealthy
--
-- If any of the health counters above (e.g. `checks.passive.unhealthy.timeouts`)
-- is set to zero, the according category of checks is not taken to account.
-- This way active or passive health checks can be disabled selectively.
--
-- @return checker object, or `nil + error`
function _M.new(opts)

  opts = opts or {}

  local self = fill_in_settings(opts, defaults)

  load_events_module(self)

  if opts.test then
    self.test_get_counter = test_get_counter
    self.checker_callback_count = 0
  end

  assert(self.name, "required option 'name' is missing")
  assert(self.shm_name, "required option 'shm_name' is missing")

  self.checks = parse_checks(opts.checks, self.type)

  self.shm = watched_shm(tostring(opts.shm_name))
  assert(self.shm, ("no shm found by name '%s'"):format(opts.shm_name))

  -- load certificate and key
  if opts.ssl_cert and opts.ssl_key then
    if type(opts.ssl_cert) == "cdata" then
      self.ssl_cert = opts.ssl_cert
    else
      self.ssl_cert = assert(ssl.parse_pem_cert(opts.ssl_cert))
    end

    if type(opts.ssl_key) == "cdata" then
      self.ssl_key = opts.ssl_key
    else
      self.ssl_key = assert(ssl.parse_pem_priv_key(opts.ssl_key))
    end

  end

  -- other properties
  self.targets = nil     -- list of targets, initially loaded, maintained by events
  self.target_hostheaders = {}
  self.events = nil      -- hash table with supported events (prevent magic strings)
  self.ev_callback = nil -- callback closure per checker instance

  -- decorate with methods and constants
  self.events = EVENTS
  for k,v in pairs(checker) do
    self[k] = v
  end

  -- prepare shm keys
  self.TARGET_STATE     = SHM_PREFIX .. self.name .. ":state"
  self.TARGET_COUNTER   = SHM_PREFIX .. self.name .. ":counter"
  self.TARGET_LIST      = SHM_PREFIX .. self.name .. ":target_list"
  self.TARGET_LIST_STAGING = STAGED_LIST_PREFIX .. self.name
  self.TARGET_LIST_LOCK = SHM_PREFIX .. self.name .. ":target_list_lock"
  self.TARGET_LOCK      = SHM_PREFIX .. self.name .. ":target_lock"
  self.TARGET_VERSION   = SHM_PREFIX .. self.name .. ":version"
  self.PERIODIC_LOCK    = SHM_PREFIX .. ":period_lock:"
  -- prepare constants
  self.EVENT_SOURCE     = EVENT_SOURCE_PREFIX .. " [" .. self.name .. "]"
  self.LOG_PREFIX       = LOG_PREFIX .. "(" .. self.name .. ") "

  -- The versions are read before the targets are loaded: every change up to
  -- them is in what is loaded, and the events of later changes are applied on
  -- top of it.
  track_shm_version(self)
  self.shm:add(self.TARGET_VERSION, version_init())
  local loaded_version = self.shm:get(self.TARGET_VERSION)
  self.version_applied = loaded_version

  -- load the initial target list, and register for events directly after:
  -- order is important!
  do
    -- Lock the list, in case it is being cleared by another worker
    local ok, err = locking_target_list(self, function(target_list)

      self.targets = target_list
      self:log(DEBUG, "Got initial target list (", #self.targets, " targets)")

      -- load individual statuses
      for _, target in ipairs(self.targets) do
        local state_key = key_for(self.TARGET_STATE, target.ip, target.port, target.hostname or target.ip)
        self.target_hostheaders[state_key] = target.hostheader or false
        target.internal_health = INTERNAL_STATES[self.shm:get(state_key)]
        self:log(DEBUG, "Got initial status ", target.internal_health, " ",
                        target.hostname, " ", target.ip, ":", target.port)
        if target.internal_health then
          target.version = loaded_version
        else
          -- its state key was evicted from a full shm: the event of its last
          -- change can still tell when it is late, so no event is taken for
          -- covered by this load
          self.version_applied = nil
        end
        -- fill-in the hash part for easy lookup
        self.targets[target.ip] = self.targets[target.ip] or {}
        self.targets[target.ip][target.port] = self.targets[target.ip][target.port] or {}
        self.targets[target.ip][target.port][target.hostname or target.ip] = target
      end

      return true
    end, true)
    if not ok then
      -- locking failed, we don't protect `targets` of being nil in other places
      -- so consider this as not recoverable
      return nil, "Error loading initial target list: " .. err
    end

    self.ev_callback = function(data, event)
      -- just a wrapper to be able to access `self` as a closure
      return on_event(self, event, data)
    end

    -- Subscribe before polling. The events dispatched by that poll (with
    -- lua-resty-events, the ones delivered while it sleeps) include changes
    -- made after the targets were loaded above; if the checker subscribes
    -- only in start(), they are dropped for it and its copy stays wrong until
    -- the same target changes again. Events about earlier changes can be
    -- dispatched as well: they are applied in order, on top of a state that
    -- already includes them. start() unsubscribes and subscribes again, so
    -- the checker stays subscribed once.
    -- Not when the load was deferred to a timer (the lock was busy in a phase
    -- that cannot yield): `targets` is still nil and the handler cannot run.
    if self.targets then
      worker_events.register_weak(self.ev_callback, self.EVENT_SOURCE)
    end

    -- handle events to sync up in case there was a change by another worker
    local pok, perr = pcall(worker_events.poll, worker_events)
    if not pok then
      -- e.g. lua-resty-events' poll() sleeps, which some phases do not allow:
      -- leave no subscription behind for a checker that is never returned
      worker_events.unregister(self.ev_callback, self.EVENT_SOURCE)
      error(perr, 0)
    end
  end

  -- turn on active health check
  local ok, err = self:start()
  if not ok then
    self:stop()
    return nil, err
  end

  -- if active checker is not running, start it
  if active_check_timer == nil then

    self:log(DEBUG, "worker ", ngx_worker_id(), " (pid: ", ngx_worker_pid(), ") ",
      "starting active check timer")
    local shm, key = self.shm, self.PERIODIC_LOCK
    local cleanup_key = key .. ":cleanup"
    active_check_timer, err = resty_timer({
      recurring = true,
      interval = CHECK_INTERVAL,
      jitter = CHECK_JITTER,
      detached = false,
      expire = function()

        local cur_time = ngx_now()

        -- Stale-target cleanup is decoupled from active probing and the
        -- periodic lock. A passive-only deployment (checks.passive but no
        -- active interval) has no active checker on any worker, yet still marks
        -- targets via delayed_clear() and must purge them; gating cleanup on
        -- the periodic lock (which only an active worker ever holds) would leak
        -- those targets forever (apache/apisix#13385).
        --
        -- A single worker per window is elected via an atomic shm:add on
        -- cleanup_key (TTL = CLEANUP_INTERVAL): any worker can win, including a
        -- passive-only one, so the leak fix holds, while the other workers skip
        -- the pass and do not all contend on each checker's TARGET_LIST_LOCK.
        -- The elected worker purges every checker in its own `hcs` in one pass.
        -- Purging writes to the shared shm target_list, so cleaning a checker on
        -- any one worker is globally effective; if checkers are distributed
        -- asymmetrically across workers, a given upstream is purged in whichever
        -- window a worker that owns its checker wins the election -- eventually
        -- consistent rather than every-worker-every-window.
        local won, add_err = shm:add(cleanup_key, ngx_worker_pid(), CLEANUP_INTERVAL)
        if won then
          for _, checker_obj in pairs(hcs) do
            -- clear targets marked for delayed removal
            locking_target_list(checker_obj, function(target_list, source)
              local removed_targets = {}
              local index = 1
              while index <= #target_list do
                local target = target_list[index]
                if target.purge_time and target.purge_time <= cur_time then
                  table_insert(removed_targets, target)
                  table_remove(target_list, index)
                else
                  index = index + 1
                end
              end

              if #removed_targets > 0 then
                -- each checker has its own shm: `shm` above is the one of the
                -- checker that started this timer
                local ok, err = store_target_list(checker_obj, target_list, source)
                if not ok then
                  return nil, "failed to store target_list in shm: " .. err
                end

                for _, target in ipairs(removed_targets) do
                  clear_target_data_from_shm(checker_obj, target.ip, target.port, target.hostname)
                  if checker_obj.target_hostheaders then
                    checker_obj.target_hostheaders[key_for(checker_obj.TARGET_STATE, target.ip, target.port, target.hostname or target.ip)] = nil
                  end
                  checker_obj:raise_event(checker_obj.events.remove, target.ip, target.port, target.hostname)
                end
              end
            end)
          end
        elseif add_err ~= "exists" then
          ngx_log(ERR, "failed to elect cleanup worker for '", cleanup_key, "': ", add_err)
        end

        -- The periodic lock distributes ACTIVE probing to a single worker. A
        -- worker with no active checker must release the lock (if it holds it)
        -- and back off, so a worker that still owns active checkers can take
        -- over; otherwise active health checks stay stuck after a disable ->
        -- re-enable cycle (apache/apisix#13235). This is gated on
        -- has_active_checker rather than on `hcs` being non-empty, because a
        -- disabled checker lingers in the weak `hcs` table with active=false
        -- until it is garbage collected.
        local has_active_checker = false
        for _, checker_obj in pairs(hcs) do
          if checker_obj.checks.active.healthy.active or
             checker_obj.checks.active.unhealthy.active then
            has_active_checker = true
            break
          end
        end

        if not has_active_checker then
          -- release the lock only if we are still the holder, so a worker that
          -- still owns active checkers can take over
          if shm:get(key) == ngx_worker_pid() then
            shm:delete(key)
          end
          return
        end

        if get_periodic_lock(shm, key) then
          renew_periodic_lock(shm, key)
        else
          return
        end

        -- active probing: only the periodic-lock holder runs the probes
        for _, checker_obj in pairs(hcs) do
          if checker_obj.checks.active.healthy.active and
            (checker_obj.checks.active.healthy.last_run +
              checker_obj.checks.active.healthy.interval <= cur_time)
          then
            checker_obj.checks.active.healthy.last_run = cur_time
            checker_callback(checker_obj, "healthy")
          end

          if checker_obj.checks.active.unhealthy.active and
            (checker_obj.checks.active.unhealthy.last_run +
              checker_obj.checks.active.unhealthy.interval <= cur_time)
          then
            checker_obj.checks.active.unhealthy.last_run = cur_time
            checker_callback(checker_obj, "unhealthy")
          end
        end
      end,
    })
    if not active_check_timer then
      self:log(ERR, "Could not start active check timer: ", err)
    end
  end

  table.insert(hcs, self)

  -- Every worker compares its copy of the targets with shm
  -- (apache/apisix#13888), in a timer of its own: the probes of the active
  -- check timer can take long, and only one worker runs them.
  if not reconcile_timer then
    local timer_ok, timer_err = ngx_timer_every(RECONCILE_INTERVAL, reconcile)
    if timer_ok then
      reconcile_timer = true
    else
      -- tried again by the next checker created in this worker
      self:log(ERR, "could not start the reconcile timer: ", timer_err)
    end
  end

  -- for the scans and the background comparison of the reconcile timer
  checkers_n = checkers_n + 1
  checkers[checkers_n] = self

  -- A change made while this checker was being created can have had its
  -- event dispatched before the checker subscribed: compare once if so.
  if self.shm:get(self.TARGET_VERSION) ~= self.version_applied then
    resync_pending[self] = true
  end

  -- TODO: push entire config in debug level logs
  self:log(DEBUG, "Healthchecker started!")
  return self
end


function _M.get_target_list(name, shm_name)
  local self = {
    name = name,
    shm_name = shm_name,
    log = checker.log,
  }
  self.shm = ngx.shared[tostring(shm_name)]
  assert(self.shm, ("no shm found by name '%s'"):format(shm_name))
  self.TARGET_STATE     = SHM_PREFIX .. self.name .. ":state"
  self.TARGET_COUNTER   = SHM_PREFIX .. self.name .. ":counter"
  self.TARGET_LIST      = SHM_PREFIX .. self.name .. ":target_list"
  self.TARGET_LIST_STAGING = STAGED_LIST_PREFIX .. self.name
  self.TARGET_LIST_LOCK = SHM_PREFIX .. self.name .. ":target_list_lock"
  self.TARGET_LOCK      = SHM_PREFIX .. self.name .. ":target_lock"
  self.LOG_PREFIX       = LOG_PREFIX .. "(" .. self.name .. ") "

  local ok, err = read_locked(self, self.TARGET_LIST_LOCK, with_target_list, self, function(target_list)
    self.targets = target_list
    for _, target in ipairs(self.targets) do
      local state_key = key_for(self.TARGET_STATE, target.ip, target.port, target.hostname or target.ip)
      target.status = INTERNAL_STATES[self.shm:get(state_key)]
      if not target.hostheader then
        target.hostheader = nil
      end
    end

    return true
  end, true)

  if not ok then
    return nil, "Error loading target list: " .. tostring(err)
  end

  for _, target in ipairs(self.targets) do
    local hostname = target.hostname or target.ip
    local key = key_for(self.TARGET_LOCK, target.ip, target.port, hostname)
    local counter_ok = read_locked(self, key, function()
      local counter = self.shm:get(key_for(self.TARGET_COUNTER,
        target.ip, target.port, hostname)) or 0
      target.counter = {
        success = ctr_get(counter, CTR_SUCCESS),
        http_failure = ctr_get(counter, CTR_HTTP),
        tcp_failure = ctr_get(counter, CTR_TCP),
        timeout_failure = ctr_get(counter, CTR_TIMEOUT),
      }
      return true
    end)

    if not counter_ok then
      target.counter = {
        success = 0,
        http_failure = 0,
        tcp_failure = 0,
        timeout_failure = 0,
      }
    end
  end

  return self.targets
end


if TESTING then
  -- test-only hook: shorten the stale-target cleanup window so the periodic
  -- cleanup path can be exercised deterministically without waiting for the
  -- default CLEANUP_INTERVAL (CHECK_INTERVAL * 25).
  function _M._set_cleanup_interval(interval)
    CLEANUP_INTERVAL = interval
  end

  -- test-only hooks for the reconciliation: its counters, the work done
  -- between two yields, and one run of the timer made right now
  function _M._reconcile_stats()
    return reconcile_stats
  end

  function _M._set_sync_batch(units)
    SYNC_BATCH = units
  end

  function _M._set_sweep(units, round_ticks)
    SWEEP_UNITS, SWEEP_ROUND_TICKS = units, round_ticks
  end

  function _M._set_event_grace(seconds)
    EVENT_GRACE = seconds
  end

  function _M._set_max_queued_events(count)
    MAX_QUEUED_EVENTS = count
  end

  function _M._set_max_removed_versions(count)
    MAX_REMOVED_VERSIONS = count
  end

  function _M._reconcile()
    return reconcile(false)
  end

  -- test-only hook: shorten the window in which only one capacity report is
  -- logged for a shm
  function _M._set_shm_report_interval(interval)
    SHM_REPORT_INTERVAL = interval
  end
end


return _M
