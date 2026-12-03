local healthcheck = require "resty.healthcheck"
local lock = require "resty.lock"
local ip = "127.0.0.1"

local function wait_until(predicate, reason, timeout)
  local deadline = ngx.now() + (timeout or 5)
  while not predicate() do
    assert(ngx.now() < deadline, reason or "timed out")
    ngx.sleep(0.02)
  end
end

local function flush_events(we)
  local seen = false
  local function marker() seen = true end
  we.register(marker, "test-declarative-flush", "marker")
  assert(we.post("test-declarative-flush", "marker", true) ~= nil)
  wait_until(function()
    we.poll()
    return seen
  end, "timed out waiting for event delivery")
  we.unregister(marker, "test-declarative-flush", "marker")
end

local function wrap_shm_stats(checker, fail_mode)
  local real = checker.shm
  local primary, staged = checker.TARGET_LIST, checker.TARGET_LIST_STAGING
  local huge = string.rep("x", ngx.shared.test_shm:capacity() + 1)
  local stats = { main_writes = 0, stage_writes = 0 }
  checker.shm = setmetatable({}, {
    __index = function(_, method)
      return function(_, key, ...)
        if key == staged and method == "safe_set" then
          stats.stage_writes = stats.stage_writes + 1
          if fail_mode == "stage" then
            fail_mode = nil
            return real:safe_set(staged, huge)
          end
        elseif key == primary and (method == "safe_set" or method == "safe_add" or method == "set") then
          stats.main_writes = stats.main_writes + 1
          if fail_mode == "primary_initial" then
            fail_mode = nil
            return real:safe_add(primary, huge)
          end
        end
        return real[method](real, key, ...)
      end
    end,
  })
  return stats
end

local function run(new_checker, we, op)
  local raw = ngx.shared.test_shm

  if op == "idempotent_and_purge" then
    local c = new_checker()
    local events = 0
    we.register(function() events = events + 1 end, c.EVENT_SOURCE)
    local stats = wrap_shm_stats(c)

    local desired = {
      { ip = ip, port = 11111, hostname = "a.local", is_healthy = false, hostheader = "h.local", meta = { rack = 1 } },
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = true, meta = { rack = 2 } },
      -- duplicate identity is ignored like add_target
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = false, meta = { rack = 9 } },
    }
    assert(c:set_targets(desired))
    flush_events(we)
    assert(stats.main_writes == 1 and stats.stage_writes == 0)
    assert(events == 2)
    assert(c:get_target_status(ip, 11111, "a.local") == false)
    assert(c:get_target_status(ip, 22222, "b.local") == true)

    -- Identical desired set performs zero writes and emits zero events.
    assert(c:set_targets({
      { ip = ip, port = 11111, hostname = "a.local", is_healthy = true, hostheader = "h.local", meta = { rack = 1 } },
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = true, meta = { rack = 2 } },
    }))
    flush_events(we)
    assert(stats.main_writes == 1 and stats.stage_writes == 0 and events == 2)
    assert(c:get_target_status(ip, 11111, "a.local") == false)

    -- Evicting a state key bypasses the fast path and backfills from worker state.
    raw:delete(c.TARGET_STATE .. ":" .. ip .. ":11111:a.local")
    assert(c:set_targets({
      { ip = ip, port = 11111, hostname = "a.local", is_healthy = true, hostheader = "h.local", meta = { rack = 1 } },
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = true, meta = { rack = 2 } },
    }))
    flush_events(we)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":11111:a.local") == 2)

    -- Marking for delayed_clear and re-applying set_targets clears purge_time
    -- while keeping the unhealthy status intact.
    assert(c:delayed_clear(60))
    assert(c:set_targets({
      { ip = ip, port = 11111, hostname = "a.local", is_healthy = true, hostheader = "h.local", meta = { rack = 1 } },
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = true, meta = { rack = 2 } },
    }))
    local list = assert(healthcheck.get_target_list("testing", "test_shm"))
    assert(#list == 2 and list[1].purge_time == nil and list[2].purge_time == nil)
    ngx.say("ok writes=", stats.main_writes, " a=", tostring(c:get_target_status(ip, 11111, "a.local")))
    return
  end

  if op == "mixed_batch_and_hostheader" then
    local c = new_checker()
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = false, hostheader = "old.local" },
      { ip = ip, port = 22222, is_healthy = false, hostheader = "keep.local" },
      { ip = ip, port = 33333, is_healthy = true },
    }))
    assert(c:report_tcp_failure(ip, 11111, ip, "connect", "passive"))
    flush_events(we)

    local stats = wrap_shm_stats(c)
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true, hostheader = "new.local" },
      { ip = ip, port = 22222, is_healthy = true, hostheader = "keep.local" },
      { ip = ip, port = 44444, is_healthy = true },
    }))
    flush_events(we)

    assert(stats.stage_writes == 1 and stats.main_writes == 1)
    assert(c:get_target_status(ip, 11111) == true, "changed hostheader did not reset status")
    assert(raw:get(c.TARGET_COUNTER .. ":" .. ip .. ":11111:" .. ip) == nil)
    assert(c:get_target_status(ip, 22222) == false, "unchanged hostheader lost unhealthy status")
    assert(c:get_target_status(ip, 33333) == nil)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":33333:" .. ip) == nil)
    assert(c:get_target_status(ip, 44444) == true)

    local list = assert(healthcheck.get_target_list("testing", "test_shm"))
    assert(#list == 3 and list[1].hostheader == "new.local" and list[2].hostheader == "keep.local")
    ngx.say("mixed ok")
    return
  end

  if op == "rollback_on_failure" then
    local c = new_checker()
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = false, hostheader = "old.local" },
      { ip = ip, port = 22222, is_healthy = false },
    }))
    raw:set(c.TARGET_COUNTER .. ":" .. ip .. ":11111:" .. ip, 256)
    flush_events(we)
    local before = assert(raw:get(c.TARGET_LIST))

    wrap_shm_stats(c, "stage")
    local ok, err = c:set_targets({
      { ip = ip, port = 11111, is_healthy = true, hostheader = "new.local" },
      { ip = ip, port = 44444, is_healthy = true },
    })
    assert(not ok and err:find("failed to store target_list in shm: no memory", 1, true) == 1, tostring(err))
    assert(raw:get(c.TARGET_LIST) == before)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":11111:" .. ip) == 2)
    assert(raw:get(c.TARGET_COUNTER .. ":" .. ip .. ":11111:" .. ip) == 256)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":44444:" .. ip) == nil)
    assert(c:get_target_status(ip, 22222) == false)

    -- Unserializable metadata also rolls back state writes cleanly.
    c.shm = new_checker().shm
    ok, err = c:set_targets({
      { ip = ip, port = 11111, is_healthy = true, hostheader = "new.local" },
      { ip = ip, port = 44444, is_healthy = true, meta = { bad = function() end } },
    })
    assert(not ok and err:find("failed to store target_list in shm: ", 1, true) == 1)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":11111:" .. ip) == 2)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":44444:" .. ip) == nil)
    ngx.say("rollback ok")
    return
  end

  if op == "evicted_list_recovery" then
    local c = new_checker()
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true },
      { ip = ip, port = 22222, is_healthy = false },
      { ip = ip, port = 33333, is_healthy = false },
    }))
    flush_events(we)
    assert(c:get_target_status(ip, 22222) == false and c:get_target_status(ip, 33333) == false)

    -- Independently evict the shared target list, then fail the first batch write.
    raw:delete(c.TARGET_LIST)
    wrap_shm_stats(c, "primary_initial")
    local ok, err = c:set_targets({
      { ip = ip, port = 11111, is_healthy = true },
      { ip = ip, port = 22222, is_healthy = true },
      { ip = ip, port = 44444, is_healthy = true },
    })
    assert(not ok and err:find("no memory", 1, true))
    assert(raw:get(c.TARGET_LIST) == nil)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":44444:" .. ip) == nil)

    -- A background reconciliation while the list is still absent keeps local knowledge of 33333.
    healthcheck._reconcile()
    assert(c:get_target_status(ip, 33333) == false)

    -- Retry succeeds: 22222 stays unhealthy, 33333 state is removed, 44444 is added healthy.
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true },
      { ip = ip, port = 22222, is_healthy = true },
      { ip = ip, port = 44444, is_healthy = true },
    }))
    flush_events(we)
    assert(c:get_target_status(ip, 22222) == false)
    assert(c:get_target_status(ip, 33333) == nil)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":33333:" .. ip) == nil)
    assert(c:get_target_status(ip, 44444) == true)

    -- Re-adding 33333 starts fresh as healthy rather than inheriting stale state.
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true },
      { ip = ip, port = 22222, is_healthy = true },
      { ip = ip, port = 33333, is_healthy = true },
      { ip = ip, port = 44444, is_healthy = true },
    }))
    flush_events(we)
    assert(c:get_target_status(ip, 33333) == true)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":33333:" .. ip) == 1)
    ngx.say("evicted recovery ok")
    return
  end

  if op == "get_target_list_errors" then
    local c = new_checker()
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true },
      { ip = ip, port = 22222, is_healthy = true },
    }))
    assert(c:report_tcp_failure(ip, 11111, ip, "connect", "passive"))
    flush_events(we)

    -- Hold "nil:..." to prove TARGET_LOCK is namespaced per checker (if nil,
    -- reading 11111's counter times out and falls back to 0 instead of 1).
    -- 22222 has no counter key in shm and must report 0 without throwing.
    local holder = assert(lock:new("test_shm", { timeout = 0 }))
    assert(holder:lock("nil:" .. ip .. ":11111:" .. ip))
    local t0 = ngx.now()
    local list, list_err = healthcheck.get_target_list("testing", "test_shm")
    ngx.update_time()
    local elapsed = ngx.now() - t0
    assert(holder:unlock())
    assert(list and #list == 2, list_err)
    assert(elapsed < 1, "get_target_list blocked on unnamespaced nil lock")
    assert(list[1].counter.tcp_failure == 1, "expected tcp_failure=1")
    assert(list[2].counter.tcp_failure == 0 and list[2].counter.success == 0)

    -- Fail TARGET_LIST_LOCK acquisition and ensure get_target_list returns
    -- nil + error cleanly instead of crashing on ipairs(nil).
    local shm_mt = getmetatable(raw).__index
    local orig_add = shm_mt.add
    shm_mt.add = function(dict, key, ...)
      if tostring(key):find(":target_list_lock", 1, true) then
        return false, "no memory"
      end
      return orig_add(dict, key, ...)
    end
    local failed_list, failed_err = healthcheck.get_target_list("testing", "test_shm")
    shm_mt.add = orig_add
    assert(failed_list == nil and failed_err:find("Error loading target list:", 1, true) == 1,
           tostring(failed_err))
    ngx.say("get_target_list error handling ok")
    return
  end

  if op == "update_checks_live" then
    local c = new_checker({
      active = {
        type = "http",
        http_path = "/probe-old",
        req_headers = { "X-Check: old" },
        healthy = { interval = 60, http_statuses = { 200 }, successes = 1 },
        unhealthy = { interval = 60, http_statuses = { 500 }, http_failures = 1 },
      },
    })
    assert(c:set_targets({
      { ip = ip, port = 2129, is_healthy = true },
      { ip = ip, port = 2130, is_healthy = false },
    }))
    flush_events(we)

    -- Switch to a fast interval, a new path, and a new header in place.
    -- 2129 returns 503 on /probe-new (now configured in unhealthy.http_statuses),
    -- while 2130 stays preserved until probed and recovers on 204 (newly healthy).
    assert(c:update_checks({
      active = {
        type = "http",
        http_path = "/probe-new",
        req_headers = { ["X-Check"] = "new" },
        healthy = { interval = 0.1, http_statuses = { 204 }, successes = 1 },
        unhealthy = { interval = 0.1, http_statuses = { 503 }, http_failures = 1 },
      },
    }))
    wait_until(function()
      we.poll()
      return c:get_target_status(ip, 2129) == false
         and c:get_target_status(ip, 2130) == true
    end, "updated active checks did not take effect")

    -- Disabling active intervals releases the periodic lock.
    assert(c:update_checks({
      active = {
        healthy = { interval = 0 },
        unhealthy = { interval = 0 },
      },
    }))
    wait_until(function()
      return raw:get(c.PERIODIC_LOCK) == nil
    end, "periodic lock was not released after disabling active checks")

    -- Updating checks while stopped keeps active flags off until start().
    assert(c:stop())
    assert(c:update_checks({
      active = {
        healthy = { interval = 1 },
        unhealthy = { interval = 1 },
      },
    }))
    assert(not c.checks.active.healthy.active and not c.checks.active.unhealthy.active)
    assert(c:start())
    assert(c.checks.active.healthy.active and c.checks.active.unhealthy.active)
    ngx.say("update_checks ok")
    return
  end
end

return { run = run }
