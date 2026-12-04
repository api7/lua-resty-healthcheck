local hc = require "resty.healthcheck"
local ip = "127.0.0.1"

local function run_worker(we, events_module)
  local sync = ngx.shared.test_sync
  local wid = ngx.worker.id()
  assert(ngx.worker.count() == 2)

  we.register(function()
    assert(sync:set("connected:" .. wid, true))
  end, "decl-barrier", "ping")

  local function wait_for(cond, what)
    local deadline = ngx.now() + 6
    while not cond() do
      assert(not sync:get("error"), sync:get("error"))
      ngx.update_time()
      assert(ngx.now() < deadline, "timed out waiting for " .. what)
      ngx.sleep(0.01)
    end
  end

  local function arrive(phase)
    assert(sync:set(phase .. ":" .. wid, true))
    wait_for(function()
      return sync:get(phase .. ":0") and sync:get(phase .. ":1")
    end, phase)
  end

  local function count_writes(c, fn)
    local real = c.shm
    local writes = 0
    c.shm = setmetatable({}, {
      __index = function(_, method)
        return function(_, key, ...)
          if method == "set" or method == "safe_set" or method == "safe_add"
             or method == "delete" or method == "incr"
          then
            writes = writes + 1
          end
          return real[method](real, key, ...)
        end
      end,
    })
    local ok, err = fn()
    c.shm = real
    assert(ok, err)
    return writes
  end

  assert(ngx.timer.at(0, function()
    local ok, err = pcall(function()
      assert(sync:set("pid:" .. wid, ngx.worker.pid()))
      local c = assert(hc.new({
        name = "shared-decl",
        shm_name = "test_shm",
        events_module = events_module,
        checks = {
          active = {
            healthy = { interval = 0 },
            unhealthy = { interval = 0 },
          },
          passive = {
            type = "http",
            unhealthy = { http_statuses = { 500 }, http_failures = 3 },
          },
        },
      }))

      wait_for(function()
        we.post("decl-barrier", "ping", wid)
        we.poll()
        return sync:get("connected:0") and sync:get("connected:1")
      end, "event transport")
      arrive("ready")

      if wid == 0 then
        assert(c:set_targets({
          { ip = ip, port = 11111, is_healthy = false, hostheader = "old.local" },
          { ip = ip, port = 22222, is_healthy = false },
        }))
        assert(sync:set("seeded", true))
      end

      wait_for(function()
        we.poll()
        return sync:get("seeded")
           and c:get_target_status(ip, 11111) == false
           and c:get_target_status(ip, 22222) == false
      end, "initial convergence")
      arrive("initial")

      local v2_targets = {
        { ip = ip, port = 11111, is_healthy = true, hostheader = "new.local" },
        { ip = ip, port = 22222, is_healthy = true },
        { ip = ip, port = 33333, is_healthy = true },
      }

      if wid == 0 then
        assert(c:set_targets(v2_targets))
        wait_for(function()
          we.poll()
          return c:get_target_status(ip, 11111) == true
             and c:get_target_status(ip, 33333) == true
        end, "worker 0 v2 healthy")
        -- Probe marks the new Host unhealthy before worker 1 runs set_targets.
        assert(c:set_target_status(ip, 11111, nil, false))
        assert(sync:set("v2_probed", true))
      else
        wait_for(function()
          we.poll()
          local key_11111 = c.TARGET_STATE .. ":" .. ip .. ":11111:" .. ip
          return sync:get("v2_probed")
             and c.target_hostheaders
             and c.target_hostheaders[key_11111] == "new.local"
        end, "worker 0 v2 probe and peer hostheader")

        local writes = count_writes(c, function()
          return c:set_targets(v2_targets)
        end)
        assert(writes == 0, "expected idempotent no-op on worker 1, got writes=" .. writes)
        assert(sync:set("w1_reconciled", true))
      end

      wait_for(function()
        we.poll()
        return sync:get("w1_reconciled")
           and c:get_target_status(ip, 11111) == false
           and c:get_target_status(ip, 22222) == false
           and c:get_target_status(ip, 33333) == true
      end, "v2 convergence")
      arrive("v2_done")

      -- Evict TARGET_LIST and let worker 1 recover it: worker 1 must already
      -- know 11111's hostheader is "new.local" and preserve its false status.
      if wid == 0 then
        ngx.shared.test_shm:delete(c.TARGET_LIST)
        assert(sync:set("list_evicted", true))
      else
        wait_for(function()
          return sync:get("list_evicted")
        end, "list eviction")
        assert(c:set_targets(v2_targets))
        assert(c:get_target_status(ip, 11111) == false,
               "worker 1 reset 11111 status after list eviction due to stale hostheader")
        assert(ngx.shared.test_shm:get(c.TARGET_STATE .. ":" .. ip .. ":11111:" .. ip) == 2,
               "shared state for 11111 was reset after list eviction")
        assert(sync:set("list_restored", true))
      end
      wait_for(function()
        return sync:get("list_restored")
      end, "list restored")
      arrive("eviction_checked")

      -- Drive 33333 to mostly_healthy (1/3), then let worker 0 remove 33333.
      -- Worker 1 reports another passive 500 before polling (leaving a stray
      -- TARGET_COUNTER while state_key is nil) and calls set_targets: it must
      -- clean the stray counter and retire 33333 locally without warn logs.
      if wid == 0 then
        assert(c:report_http_status(ip, 33333, ip, 500, "passive"))
        assert(sync:set("v3_mostly_healthy", true))
      end
      wait_for(function()
        we.poll()
        return sync:get("v3_mostly_healthy")
      end, "33333 mostly_healthy")
      arrive("v3_ready")

      local v3_targets = {
        { ip = ip, port = 11111, is_healthy = true, hostheader = "new.local" },
        { ip = ip, port = 22222, is_healthy = true },
      }
      if wid == 0 then
        assert(c:set_targets(v3_targets))
        assert(sync:set("v3_written", true))
      else
        wait_for(function()
          return sync:get("v3_written")
        end, "v3_written")
        assert(c:report_http_status(ip, 33333, ip, 500, "passive"))
        assert(c:set_targets(v3_targets))
        assert(ngx.shared.test_shm:get(c.TARGET_COUNTER .. ":" .. ip .. ":33333:" .. ip) == nil,
               "stray passive counter was not cleaned on local retirement")
        assert(c:get_target_status(ip, 33333) == nil, "worker 1 did not retire 33333")
        assert(sync:set("v3_w1_done", true))
      end

      wait_for(function()
        we.poll()
        return sync:get("v3_w1_done")
           and c:get_target_status(ip, 11111) == false
           and c:get_target_status(ip, 22222) == false
           and c:get_target_status(ip, 33333) == nil
      end, "v3 convergence")

      assert(sync:set("done:" .. wid, true))
    end)
    if not ok then
      sync:set("error", tostring(err))
    end
  end))
end

return { run_worker = run_worker }
