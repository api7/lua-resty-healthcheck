local healthcheck = require "resty.healthcheck"
local lock = require "resty.lock"
local ip = "127.0.0.1"

local function wait_until(predicate, reason)
  local deadline = ngx.now() + 5
  while not predicate() do
    assert(ngx.now() < deadline, reason or "timed out waiting for purge")
    ngx.sleep(0.01)
  end
end

local function observe(checker, fault, alternate)
  local real = checker.shm
  local primary, staged = checker.TARGET_LIST, checker.TARGET_LIST_STAGING
  local huge = string.rep("x", ngx.shared.test_shm:capacity() + 1)
  local stats = { reads = 0, main_writes = 0, stage_writes = 0, attempts = 0 }
  checker.shm = setmetatable({}, {
    __index = function(_, method)
      return function(_, key, ...)
        if key == primary and method == "get" then
          stats.reads = stats.reads + 1
        elseif key == staged and method == "safe_set" then
          stats.stage_writes = stats.stage_writes + 1
          local probe = assert(lock:new(checker.shm_name, { timeout = 0 }))
          local elapsed, err = probe:lock(checker.TARGET_LIST_LOCK)
          assert(not elapsed and err == "timeout", "staged outside the list lock")
          if fault == "stage" then
            fault = nil
            return real:safe_set(staged, huge)
          end
        elseif key == primary and (method == "safe_set" or method == "safe_add" or method == "set") then
          stats.main_writes = stats.main_writes + 1
          if fault == "primary" or fault == "winner" then
            local ok, err = real[method](real, key, huge)
            assert(not ok and err == "no memory" and real:get(key) == nil)
            if fault == "winner" then
              assert(real:safe_add(primary, alternate))
              fault = nil
            else
              fault = "restore"
            end
            return ok, err
          elseif fault == "restore" and method == "safe_add" then
            fault = nil
            stats.attempts = stats.attempts + 1
            return real:safe_add(primary, huge)
          elseif fault == "fallback_only" then
            assert(method == "safe_add")
            return real:safe_add(primary, huge)
          end
        elseif fault == "state" and key == checker.TARGET_STATE .. ":" .. ip .. ":33333:" .. ip then
          assert(method == "safe_set", "a state write could evict the current list")
          return real:safe_set(key, huge)
        end
        return real[method](real, key, ...)
      end
    end,
  })
  return stats
end

local function run(new_checker, op)
  local checker = new_checker()
  local raw = ngx.shared.test_shm
  local primary, staged = checker.TARGET_LIST, checker.TARGET_LIST_STAGING
  if op == "full_shrink" then
    -- A second copy of this list cannot fit. Clearing only needs to stage
    -- the new empty list. A later growth that cannot fit must keep it.
    assert(checker:add_target(ip, 11111, "a.local", false, nil,
                              { blob = string.rep("x", 320 * 1024) }))
    local large = assert(raw:get(primary))
    local reserved, err = raw:safe_add("old-copy-control", large)
    assert(not reserved and err == "no memory")
    assert(checker:clear())
    assert(raw:get(primary) and raw:get(staged) == nil)
    assert(new_checker():get_target_status(ip, 11111, "a.local") == nil)
    ngx.say("cleared")
    return
  end
  local alternate
  if op == "occupied" or op == "stale_stage" then
    assert(checker:clear())
    alternate = assert(raw:get(primary))
  end
  if op ~= "initial" then
    assert(checker:add_target(ip, 11111, "a.local", false, "probe.local", { rack = 7 }))
    assert(checker:add_target(ip, 22222, "b.local", true))
  end
  if op == "timer" then
    assert(checker:delayed_clear(0))
    healthcheck._set_cleanup_interval(0.1)
  end
  local before = raw:get(primary)
  if op == "stale_stage" then
    -- A worker exited after the previous primary was published.
    assert(raw:safe_add(staged, alternate))
  end
  local mode = ({ remove = "stage", clear = "stage", delayed = "stage", timer = "stage",
                  occupied = "winner", fallback = "primary", stale_stage = "primary",
                  state = "state" })[op]
  local count = observe(checker, mode, alternate)
  local ok, err
  if op == "add" or op == "initial" or op == "state" then
    -- Public metadata, without replacing any dict argument, triggers real
    -- allocation failure on the first primary write or on the staged write.
    local meta = op ~= "state" and { blob = string.rep("x", raw:capacity() + 1) } or nil
    ok, err = checker:add_target(ip, 33333, nil, true, nil, meta)
  elseif op == "remove" or op == "occupied" or op == "fallback" or op == "stale_stage" then
    ok, err = checker:remove_target(ip, 11111, "a.local")
  elseif op == "clear" then
    ok, err = checker:clear()
  elseif op == "delayed" then
    ok, err = checker:delayed_clear(60)
  elseif op == "timer" then
    wait_until(function() return count.stage_writes > 0 or count.main_writes > 0 end)
    ngx.say("retained=", raw:get(primary) == before, " writes=", count.main_writes)
    wait_until(function()
      return raw:get(primary) ~= before and #healthcheck.get_target_list("testing", "test_shm") == 0
    end)
    ngx.say("purged")
    return
  elseif op == "encoding" or op == "encoding_cjson" then
    ok, err = checker:add_target(ip, 33333, nil, true, nil, { invalid = function() end })
    assert(ok == nil and err:find("failed to store target_list in shm: ", 1, true) == 1,
           tostring(err))
    assert(err:find("seriali", 1, true), err)
    assert(raw:get(checker.TARGET_STATE .. ":" .. ip .. ":33333:" .. ip) == nil)
    ngx.say("retained=", raw:get(primary) == before, " writes=", count.main_writes,
            " staged=", count.stage_writes)
    return
  elseif op == "fast" then
    assert(checker:add_target(ip, 33333, nil, true))
    assert(checker:remove_target(ip, 11111, "a.local"))
    assert(checker:delayed_clear(60))
    assert(checker:clear())
    ngx.say("reads=", count.reads, " writes=", count.main_writes, " staged=", count.stage_writes)
    return
  end

  ngx.say(tostring(ok), " ", tostring(err))
  if op == "initial" then
    ngx.say("absent=", raw:get(primary) == nil, " staged=", tostring(raw:get(staged)))
  elseif op == "occupied" then
    ngx.say("untouched=", raw:get(primary) == alternate, " staged=", tostring(raw:get(staged)))
  elseif op == "fallback" or op == "stale_stage" then
    local saved = assert(raw:get(staged))
    assert(raw:get(primary) == nil and saved ~= before and saved ~= alternate)
    observe(checker, "fallback_only")
    local retry, retry_err = checker:clear()
    assert(not retry and retry_err == "failed to store target_list in shm: no memory")
    assert(raw:get(staged) == saved and raw:get(primary) == nil)
    -- The fresh checker can repair the legacy key once capacity allows it.
    local fresh = new_checker()
    ngx.say("a=", tostring(fresh:get_target_status(ip, 11111, "a.local")),
            " b=", tostring(fresh:get_target_status(ip, 22222, "b.local")))
    assert(raw:get(primary) == saved and raw:get(staged) == nil)
    assert(fresh:clear())
    ngx.say("retry cleared")
  else
    local fresh = new_checker()
    ngx.say("retained=", before == raw:get(primary), " a=",
            tostring(fresh:get_target_status(ip, 11111, "a.local")),
            " b=", tostring(fresh:get_target_status(ip, 22222, "b.local")),
            " staged=", tostring(raw:get(staged)))
  end
end

-- Capture the real events from fn so the test can control their delivery order.
local function hold_events(we, fn)
  local post, held = we.post, {}
  we.post = function(source, event, data)
    held[#held + 1] = {source, event, data}
    return true
  end
  local ok, err = pcall(fn)
  we.post = post
  assert(ok, err)
  return held
end

local function check_event_result(result, err)
  -- worker-events 0.3.3 returns false without an error for a recursive poll.
  assert(result ~= nil and not err, err)
end

local function flush_events(we)
  local seen = false
  local function marker() seen = true end
  we.register(marker, "test-flush", "marker")
  check_event_result(we.post("test-flush", "marker", true))
  wait_until(function()
    check_event_result(we.poll())
    return seen
  end, "timed out waiting for event delivery")
  we.unregister(marker, "test-flush", "marker")
end

-- Start a comparison while a real list lock prevents it from reading the stage.
local function block_list_read(c, fail_read)
  assert(c:stop())
  assert(c:start())  -- schedule this checker for the next comparison
  local shm = c.shm
  local owner = assert(lock:new(c.shm_name))
  assert(owner:lock(c.TARGET_LIST_LOCK))
  local raw = assert(shm:get(c.TARGET_LIST))
  assert(shm:safe_add(c.TARGET_LIST_STAGING, raw))
  shm:delete(c.TARGET_LIST)

  local missing = assert(require("ngx.semaphore").new())
  local reads = 0
  c.shm = setmetatable({ get = function(_, key)
    if key == c.TARGET_LIST then
      reads = reads + 1
      if reads == 1 then
        assert(shm:get(key) == nil)
        missing:post()
      elseif reads == 2 and fail_read then
        return nil, "injected list read failure"
      end
    end
    return shm:get(key)
  end }, { __index = shm })

  local pass = ngx.thread.spawn(healthcheck._reconcile)
  assert(missing:wait(1))
  assert(reads == 1, "the comparison did not wait for the list lock")
  return owner, function()
    assert(ngx.thread.wait(pass))
    assert(reads >= 2, "the comparison never retried the primary under the lock")
    c.shm = shm
  end
end

local function check_version_reset(c, we, port, before_lock)
  local shm, version_key = c.shm, c.TARGET_VERSION
  local original = assert(shm:get(version_key))
  -- A removal from the old epoch has a higher version than the next re-add.
  assert(shm:set(version_key, original + 100000))
  assert(c:remove_target(ip, port, ip))
  flush_events(we)
  assert(c:get_target_status(ip, port) == nil and c.removed_versions_n == 1)

  -- Only one of the two version samples is missing. The list read fails in
  -- both cases, so no later successful comparison can erase the old marker.
  if before_lock then
    shm:delete(version_key)
  end
  local owner, finish = block_list_read(c, true)
  if before_lock then
    assert(shm:set(version_key, original + 1))
  else
    shm:delete(version_key)
  end
  assert(owner:unlock())
  finish()
  assert(c.sync_error_logged, "the protected list read did not fail")
  if not before_lock then
    assert(shm:safe_add(version_key, original + 1))
  end

  assert(c:add_target(ip, port, ip, false))
  flush_events(we)
  assert(shm:get(version_key) == original + 2)
  assert(c:get_target_status(ip, port) == false, "old removal marker suppressed the re-add")
end

local function reconcile_while_locked(c, mode, we)
  local port = 11111
  assert(c:add_target(ip, port, nil, true))
  flush_events(we)
  assert(c:get_target_status(ip, port) == true)
  if mode == "version_before_lock" or mode == "version_under_lock" then
    return check_version_reset(c, we, port, mode == "version_before_lock")
  end
  local shm = c.shm
  local owner, finish = block_list_read(c, mode == "read_error")
  local held = hold_events(we, function()
    assert(c:set_target_status(ip, port, nil, true))
    assert(c:set_target_status(ip, port, nil, false))
  end)
  assert(#held == 2 and held[2][3].version == held[1][3].version + 1)
  assert(shm:get(c.TARGET_VERSION) == held[2][3].version)
  -- Deliver the newest status while the comparison is still waiting.
  check_event_result(we.post(unpack(held[2])))
  flush_events(we)
  if mode == "read_error" or mode == "stop" then
    assert(c:get_target_status(ip, port) == false, "status was delayed behind the list lock")
  end
  if mode == "stop" then
    assert(c:stop())
    -- A change after stop reaches shm but the stopped checker misses the event.
    assert(c:set_target_status(ip, port, nil, true))
    flush_events(we)
  end
  assert(owner:unlock())
  local clear_event
  if mode == "clear" then
    -- Run both mutations before the waiter wakes. Hold their broadcasts so
    -- the add after the clear is delivered ahead of the clear itself.
    local changes = hold_events(we, function()
      assert(c:clear())
      assert(c:add_target(ip, port + 1, nil, true))
    end)
    assert(#changes == 2 and changes[1][2] == c.events.clear)
    clear_event = changes[1]
    assert(owner:lock(c.TARGET_LIST_LOCK))
    check_event_result(we.post(unpack(changes[2])))
    flush_events(we)
    assert(owner:unlock())
  end
  finish()
  if mode == "stop" then
    assert(c:get_target_status(ip, port) == false, "comparison changed the stopped checker")
    assert(c:start())
    healthcheck._reconcile()
    assert(c:get_target_status(ip, port) == true, "restarted checker did not catch up")
    return
  elseif mode == "clear" then
    assert(c:get_target_status(ip, port) == nil, "comparison changed the cleared checker")
    assert(c:get_target_status(ip, port + 1) == true, "add after clear was lost")
    check_event_result(we.post(unpack(clear_event)))
    flush_events(we)
    assert(c:get_target_status(ip, port) == nil, "late clear recreated a target")
    assert(c:get_target_status(ip, port + 1) == true, "late clear erased a newer target")
    return
  elseif mode == "read_error" then
    assert(c.sync_error_logged, "the list read error was not reported")
    assert(c:get_target_status(ip, port) == false, "failed read reversed the delivered status")
  end
  -- A later delivery of the older event must not reverse the new status.
  check_event_result(we.post(unpack(held[1])))
  flush_events(we)
  assert(c:get_target_status(ip, port) == false, "late status replaced the newer one")
  if mode == "read_error" then
    healthcheck._reconcile()
    assert(not c.sync_error_logged, "failed comparison was not retried")
  end
end

return { run = run, reconcile_while_locked = reconcile_while_locked }
