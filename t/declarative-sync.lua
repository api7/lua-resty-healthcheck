local healthcheck = require "resty.healthcheck"
local lock = require "resty.lock"
local nkeys = require "table.nkeys"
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
  local stats = { main_writes = 0, stage_writes = 0, any_writes = 0 }
  checker.shm = setmetatable({}, {
    __index = function(_, method)
      return function(_, key, ...)
        if method == "set" or method == "safe_set" or method == "safe_add"
           or method == "delete" or method == "incr"
        then
          stats.any_writes = stats.any_writes + 1
        end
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
    assert(nkeys(c.target_hostheaders) == 2)

    -- Identical desired set performs zero writes and emits zero events.
    local writes_before = stats.any_writes
    assert(c:set_targets({
      { ip = ip, port = 11111, hostname = "a.local", is_healthy = true, hostheader = "h.local", meta = { rack = 1 } },
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = true, meta = { rack = 2 } },
    }))
    flush_events(we)
    assert(stats.any_writes == writes_before and events == 2)
    assert(c:get_target_status(ip, 11111, "a.local") == false)

    -- Evicting a state key bypasses the fast path and backfills from worker state
    -- without rewriting the unchanged target list.
    raw:delete(c.TARGET_STATE .. ":" .. ip .. ":11111:a.local")
    assert(c:set_targets({
      { ip = ip, port = 11111, hostname = "a.local", is_healthy = true, hostheader = "h.local", meta = { rack = 1 } },
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = true, meta = { rack = 2 } },
    }))
    flush_events(we)
    assert(stats.main_writes == 1)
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
    local recorded_main_writes = stats.main_writes
    local recorded_a = c:get_target_status(ip, 11111, "a.local")

    -- Changing metadata or order rewrites target_list while preserving unhealthy state.
    assert(c:set_targets({
      { ip = ip, port = 22222, hostname = "b.local", is_healthy = true, meta = { rack = 2 } },
      { ip = ip, port = 11111, hostname = "a.local", is_healthy = true, hostheader = "h.local", meta = { rack = 3 } },
    }))
    list = assert(healthcheck.get_target_list("testing", "test_shm"))
    assert(list[1].port == 22222 and list[2].port == 11111 and list[2].meta.rack == 3)
    assert(c:get_target_status(ip, 11111, "a.local") == false)

    -- Reconciling to an empty target list removes everything and prunes hostheaders;
    -- a second empty call is an idempotent zero-write no-op.
    assert(c:set_targets({}))
    flush_events(we)
    assert(c:get_target_status(ip, 11111, "a.local") == nil)
    assert(nkeys(c.target_hostheaders) == 0)
    writes_before = stats.any_writes
    assert(c:set_targets({}))
    assert(stats.any_writes == writes_before)

    ngx.say("ok writes=", recorded_main_writes, " a=", tostring(recorded_a))
    return
  end

  if op == "mixed_batch_and_hostheader" then
    local c = new_checker()
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = false, hostheader = "old.local" },
      { ip = ip, port = 55555, is_healthy = false, hostheader = "old2.local" },
      { ip = ip, port = 22222, is_healthy = false, hostheader = "keep.local" },
      { ip = ip, port = 33333, is_healthy = true, hostheader = "gone.local" },
    }))
    flush_events(we)

    -- Report one passive success on unhealthy 11111 (1/5 -> mostly_unhealthy)
    -- so TARGET_COUNTER is actually populated before hostheader changes.
    assert(c:report_success(ip, 11111, ip, "passive"))
    flush_events(we)
    local ctr_key_11111 = c.TARGET_COUNTER .. ":" .. ip .. ":11111:" .. ip
    assert(raw:get(ctr_key_11111) ~= nil, "precondition failed: counter was not created")

    local seen_events = {}
    we.register(function(target, ev)
      if type(target) == "table" and target.port then
        seen_events[#seen_events + 1] = ev .. ":" .. tostring(target.port)
      end
    end, c.EVENT_SOURCE)

    local stats = wrap_shm_stats(c)
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true, hostheader = "new.local" },
      { ip = ip, port = 55555, is_healthy = false, hostheader = "new2.local" },
      { ip = ip, port = 22222, is_healthy = true, hostheader = "keep.local" },
      { ip = ip, port = 44444, is_healthy = true },
    }))
    flush_events(we)

    assert(stats.stage_writes == 1 and stats.main_writes == 1)
    assert(c:get_target_status(ip, 11111) == true, "changed hostheader did not reset status")
    assert(raw:get(ctr_key_11111) == nil, "changed hostheader did not clear counter")
    assert(c:get_target_status(ip, 55555) == false, "changed hostheader with is_healthy=false lost status")
    assert(c:get_target_status(ip, 22222) == false, "unchanged hostheader lost unhealthy status")
    assert(c:get_target_status(ip, 33333) == nil)
    assert(raw:get(c.TARGET_STATE .. ":" .. ip .. ":33333:" .. ip) == nil)
    assert(c:get_target_status(ip, 44444) == true)
    assert(nkeys(c.target_hostheaders) == 4)
    assert(c.target_hostheaders[c.TARGET_STATE .. ":" .. ip .. ":33333:" .. ip] == nil)

    for _, item in ipairs(seen_events) do
      assert(item ~= "remove:11111" and item ~= "remove:55555",
             "unexpected spurious remove event on hostheader update: " .. item)
    end

    local list = assert(healthcheck.get_target_list("testing", "test_shm"))
    assert(#list == 4 and list[1].hostheader == "new.local" and list[2].hostheader == "new2.local")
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

    -- Input validation rejects malformed targets before touching shm.
    local bad_inputs = {
      "not-a-table",
      { "not-an-entry-table" },
      { { ip = ngx.null, port = 11111 } },
      { { ip = "", port = 11111 } },
      { { ip = "127.0.0.1\r\n", port = 11111 } },
      { { ip = ip, port = 0 / 0 } },
      { { ip = ip, port = math.huge } },
      { { ip = ip, port = 0 } },
      { { ip = ip, port = 65536 } },
      { { ip = ip, port = 80.5 } },
      { { ip = ip, port = 11111, hostname = 123 } },
      { { ip = ip, port = 11111, hostname = ngx.null } },
      { { ip = ip, port = 11111, hostname = "" } },
      { { ip = ip, port = 11111, hostname = "bad.local\r\nX-Injected: 1" } },
      { { ip = ip, port = 11111, hostheader = 123 } },
      { { ip = ip, port = 11111, hostheader = true } },
      { { ip = ip, port = 11111, hostheader = ngx.null } },
      { { ip = ip, port = 11111, hostheader = "" } },
      { { ip = ip, port = 11111, hostheader = "bad.local\r\nX-Injected: 1" } },
      { { ip = ip, port = 11111, is_healthy = "yes" } },
      { { ip = ip, port = 11111, is_healthy = ngx.null } },
    }
    for _, bad in ipairs(bad_inputs) do
      local pok = pcall(c.set_targets, c, bad)
      assert(not pok, "expected invalid set_targets input to fail")
    end
    assert(raw:get(c.TARGET_LIST) == before)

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

    -- Evict TARGET_LIST while all state keys stay intact; a peer initialized
    -- during eviction must see TARGET_VERSION advance when c restores the list.
    raw:delete(c.TARGET_LIST)
    local peer = new_checker()
    assert(peer:get_target_status(ip, 22222) == nil)
    local ver_before = assert(raw:get(c.TARGET_VERSION))
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true },
      { ip = ip, port = 22222, is_healthy = true },
      { ip = ip, port = 33333, is_healthy = true },
      { ip = ip, port = 44444, is_healthy = true },
    }))
    assert(raw:get(c.TARGET_VERSION) > ver_before, "restoring evicted list did not bump version")
    ngx.sleep(0.01)
    healthcheck._reconcile()
    assert(peer:get_target_status(ip, 22222) == false, "peer did not reconcile restored list")

    -- Evict TARGET_LIST again and restore an empty list from a fresh peer:
    -- version must bump so existing workers reconcile and drop removed targets.
    raw:delete(c.TARGET_LIST)
    local empty_peer = new_checker()
    ver_before = assert(raw:get(c.TARGET_VERSION))
    assert(empty_peer:set_targets({}))
    assert(raw:get(c.TARGET_VERSION) > ver_before, "restoring empty evicted list did not bump version")
    ngx.sleep(0.01)
    healthcheck._reconcile()
    assert(c:get_target_status(ip, 22222) == nil, "c did not reconcile empty restored list")

    ngx.say("evicted recovery ok")
    return
  end

  if op == "get_target_list_errors" then
    local c = new_checker()
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true },
      { ip = ip, port = 22222, is_healthy = true },
    }))
    flush_events(we)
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

    -- Invalid update_checks inputs raise structured errors and leave checks intact.
    local bad_checks = {
      "not-a-table",
      { active = "bad" },
      { active = { timeout = -1 } },
      { active = { https_sni = ngx.null } },
      { active = { https_sni = 123 } },
      { active = { http_method = "GET /evil" } },
      { active = { http_path = "/bad\r\nX-Evil: 1" } },
      { active = { req_headers = { "X-Bad: a\r\nX-Evil: b" } } },
      { active = { req_headers = { ["X-Bad\r\n"] = "v" } } },
      { active = { req_headers = { ["X-Ok"] = "v\r\nX-Evil: 1" } } },
    }
    assert(not pcall(c.update_checks, c, nil), "expected nil update_checks input to fail")
    for _, bad in ipairs(bad_checks) do
      local pok = pcall(c.update_checks, c, bad)
      assert(not pok, "expected invalid update_checks input to fail")
    end
    assert(c.checks.active.http_path == "/probe-old")

    -- Preserve last_run across active interval updates so probe cadence is not reset.
    c.checks.active.healthy.last_run = 12345
    assert(c:update_checks({
      active = {
        type = "http",
        http_path = "/probe-old",
        healthy = { interval = 30, http_statuses = { 200 }, successes = 1 },
        unhealthy = { interval = 60, http_statuses = { 500 }, http_failures = 1 },
      },
    }))
    assert(c.checks.active.healthy.last_run == 12345)
    c.checks.active.healthy.last_run = 0
    c.checks.active.unhealthy.last_run = 0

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
      passive = {
        type = "http",
        unhealthy = { http_statuses = { 418 }, http_failures = 1 },
      },
    }))
    wait_until(function()
      we.poll()
      return c:get_target_status(ip, 2129) == false
         and c:get_target_status(ip, 2130) == true
    end, "updated active checks did not take effect")

    -- Updated passive checks also take effect in place (pause active probing so
    -- a 204 active probe cannot recover 2130 before asserting passive 418).
    assert(c:update_checks({
      active = {
        type = "http",
        healthy = { interval = 0 },
        unhealthy = { interval = 0 },
      },
      passive = {
        type = "http",
        unhealthy = { http_statuses = { 418 }, http_failures = 1 },
      },
    }))
    assert(c:report_http_status(ip, 2130, ip, 418, "passive"))
    flush_events(we)
    assert(c:get_target_status(ip, 2130) == false, "updated passive checks did not take effect")

    -- Clearing custom req_headers with {} probes cleanly without nil formatting errors.
    assert(c:update_checks({
      active = {
        type = "http",
        http_path = "/probe-empty-hdr",
        req_headers = {},
        healthy = { interval = 0.1, http_statuses = { 200 }, successes = 1 },
        unhealthy = { interval = 0.1, http_statuses = { 500 }, http_failures = 1 },
      },
    }))
    wait_until(function()
      we.poll()
      return c:get_target_status(ip, 2129) == true
    end, "empty req_headers probe did not recover 2129")

    -- Wire-level verification that set_targets updating hostheader changes the
    -- active HTTP probe's Host header on the wire.
    assert(c:update_checks({
      active = {
        type = "http",
        http_path = "/probe-host",
        req_headers = {},
        healthy = { interval = 0.1, http_statuses = { 200 }, successes = 1 },
        unhealthy = { interval = 0.1, http_statuses = { 503 }, http_failures = 1 },
      },
    }))
    raw:delete("probe_host_v1_seen")
    assert(c:set_targets({
      { ip = ip, port = 2129, is_healthy = false, hostheader = "v1.example.test" },
    }))
    wait_until(function()
      we.poll()
      return raw:get("probe_host_v1_seen") == true
    end, "timed out waiting for v1 Host probe")
    flush_events(we)
    assert(c:get_target_status(ip, 2129) == false, "v1 Host unexpectedly succeeded")
    assert(c:set_targets({
      { ip = ip, port = 2129, is_healthy = false, hostheader = "v2.example.test" },
    }))
    wait_until(function()
      we.poll()
      return c:get_target_status(ip, 2129) == true
    end, "updated hostheader was not sent on active HTTP probe")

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

  if op == "cjson_fallback" then
    local c = new_checker()
    local stats = wrap_shm_stats(c)
    -- Regression checks: sparse target arrays and key-colliding distinct tuples must fail loudly.
    local sparse_ok, sparse_err = pcall(c.set_targets, c, { [2] = { ip = ip, port = 11111 } })
    assert(not sparse_ok and tostring(sparse_err):find("dense array", 1, true),
           "sparse targets should be rejected")
    local col_ok, col_err = pcall(c.set_targets, c, {
      { ip = "::1", port = 80, hostname = "443:2001:db8::1" },
      { ip = "::1:80", port = 443, hostname = "2001:db8::1" },
    })
    assert(not col_ok and tostring(col_err):find("collides", 1, true),
           "colliding target tuples should be rejected")

    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = false, meta = { env = "blue", rack = "a", [1] = "blue" } },
    }))
    flush_events(we)
    assert(c:get_target_status(ip, 11111) == false)
    local writes_before = stats.any_writes
    assert(c:set_targets({
      { ip = ip, port = 11111, is_healthy = true, meta = { env = "blue", rack = "a", [1] = "blue" } },
    }))
    assert(stats.any_writes == writes_before)

    local ok, err = c:set_targets({
      { ip = ip, port = 11111, is_healthy = true, meta = { bad = function() end } },
    })
    assert(not ok and err:find("failed to store target_list in shm: ", 1, true) == 1)
    assert(c:get_target_status(ip, 11111) == false)

    assert(c:set_targets({}))
    flush_events(we)
    assert(c:get_target_status(ip, 11111) == nil)
    writes_before = stats.any_writes
    assert(c:set_targets({}))
    assert(stats.any_writes == writes_before)
    ngx.say("cjson fallback ok")
    return
  end
end

return { run = run }
