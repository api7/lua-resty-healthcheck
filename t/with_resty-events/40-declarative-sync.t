use Test::Nginx::Socket::Lua;
use Cwd qw(cwd);

workers(1);

plan tests => repeat_each() * blocks() * 3;

my $pwd = cwd();
$ENV{TEST_NGINX_SERVROOT} = server_root();

our $HttpConfig = qq{
    lua_package_path "$pwd/lib/?.lua;$pwd/?.lua;;";
    lua_shared_dict test_shm 512k;

    server {
        listen 2129;
        location = /probe-old { return 200; }
        location = /probe-new {
            content_by_lua_block {
                if ngx.req.get_headers()["X-Check"] == "new" then
                    return ngx.exit(503)
                end
                return ngx.exit(200)
            }
        }
        location = /probe-empty-hdr {
            content_by_lua_block {
                if ngx.req.get_headers()["X-Check"] ~= nil then
                    return ngx.exit(500)
                end
                return ngx.exit(200)
            }
        }
        location = /probe-host {
            content_by_lua_block {
                if ngx.var.http_host == "v1.example.test" then
                    ngx.shared.test_shm:set("probe_host_v1_seen", true)
                end
                if ngx.var.http_host == "v2.example.test" then
                    return ngx.exit(200)
                end
                return ngx.exit(503)
            }
        }
        location = /probe-slow {
            content_by_lua_block {
                ngx.shared.test_shm:set("slow_probe_in_flight", true)
                ngx.sleep(0.15)
                return ngx.exit(200)
            }
        }
    }

    server {
        listen 2130;
        location = /probe-old { return 500; }
        location = /probe-new {
            content_by_lua_block {
                if ngx.req.get_headers()["X-Check"] == "new" then
                    return ngx.exit(204)
                end
                return ngx.exit(500)
            }
        }
    }

    init_by_lua_block {
        _G.__TESTING_HEALTHCHECKER = true

        function new_checker(checks)
            return assert(require("resty.healthcheck").new({
                name = "testing",
                shm_name = "test_shm",
                events_module = "resty.events",
                checks = checks or {
                    active = {
                        healthy = { interval = 0 },
                        unhealthy = { interval = 0 },
                    },
                    passive = {
                        type = "tcp",
                        unhealthy = { tcp_failures = 2 },
                    },
                },
            }))
        end
    }

    init_worker_by_lua_block {
        local we = require "resty.events.compat"
        assert(we.configure({
            unique_timeout = 5,
            broker_id = 0,
            listening = "unix:$ENV{TEST_NGINX_SERVROOT}/worker_events.sock"
        }))
        assert(we.configured())
    }

    server {
        server_name kong_worker_events;
        listen unix:$ENV{TEST_NGINX_SERVROOT}/worker_events.sock;
        access_log off;
        location / {
            content_by_lua_block {
                require("resty.events.compat").run()
            }
        }
    }
};

our $Config = q{
    location = /non_yieldable_lock_probe {
        content_by_lua_block { ngx.print("ok") }
        log_by_lua_block {
            local c = _G.__NON_YIELDABLE_CHECKER
            if c then
                local lck = assert(require("resty.lock"):new("test_shm", { timeout = 0 }))
                assert(lck:lock(c.TARGET_LIST_LOCK))
                local ok, err = c:set_targets({ { ip = "127.0.0.1", port = 11111 } })
                assert(lck:unlock())
                ngx.shared.test_shm:set("non_yieldable_lock_res",
                                        tostring(ok) .. "|" .. tostring(err))
            end
        }
    }
    location ~ ^/test/(.*)$ {
        content_by_lua_block {
            if ngx.var.uri == "/test/cjson_fallback" then
                package.loaded["string.buffer"] = nil
                package.preload["string.buffer"] = function() error("string.buffer unavailable") end
            end
            local we = require "resty.events.compat"
            require("t.declarative-sync").run(new_checker, we, ngx.var.uri:sub(7))
        }
    }
};

run_tests();

__DATA__


=== TEST 1: set_targets is idempotent, deduplicates inputs, backfills evicted states, and clears purge_time
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /test/idempotent_and_purge
--- response_body
ok writes=3 a=false
--- no_error_log
lua entry thread aborted


=== TEST 2: set_targets reconciles additions, removals, and hostheader changes in one batch
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /test/mixed_batch_and_hostheader
--- response_body
mixed ok
--- no_error_log
lua entry thread aborted


=== TEST 3: set_targets rolls back state changes on list write or serialization failure
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /test/rollback_on_failure
--- response_body
rollback ok
--- no_error_log
lua entry thread aborted


=== TEST 4: set_targets recovers removals and preserves unhealthy survivors after list eviction
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /test/evicted_list_recovery
--- response_body
evicted recovery ok
--- no_error_log
lua entry thread aborted


=== TEST 5: get_target_list handles zero counters, checker-scoped locks, and lock failures cleanly
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /test/get_target_list_errors
--- response_body
get_target_list error handling ok
--- no_error_log
lua entry thread aborted


=== TEST 6: update_checks applies new probe settings in place and releases periodic lock when disabled
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /test/update_checks_live
--- response_body
update_checks ok
--- no_error_log
lua entry thread aborted
--- timeout: 10


=== TEST 7: set_targets works with cjson.safe fallback including empty lists and invalid metadata
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /test/cjson_fallback
--- response_body
cjson fallback ok
--- no_error_log
lua entry thread aborted
