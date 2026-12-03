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
          return sync:get("v2_probed")
        end, "worker 0 v2 probe")

        local real = c.shm
        local writes = 0
        c.shm = setmetatable({}, {
          __index = function(_, method)
            return function(_, key, ...)
              if method == "set" or method == "safe_set" or method == "safe_add" or method == "delete" then
                writes = writes + 1
              end
              return real[method](real, key, ...)
            end
          end,
        })
        assert(c:set_targets(v2_targets))
        c.shm = real
        assert(writes == 0, "expected idempotent no-op on worker 1, got writes=" .. writes)
        assert(sync:set("w1_reconciled", true))
      end

      wait_for(function()
        we.poll()
        return sync:get("w1_reconciled")
           and c:get_target_status(ip, 11111) == false
           and c:get_target_status(ip, 22222) == false
           and c:get_target_status(ip, 33333) == true
      end, "final convergence")

      assert(sync:set("done:" .. wid, true))
    end)
    if not ok then
      sync:set("error", tostring(err))
    end
  end))
end

return { run_worker = run_worker }
