use Test::Nginx::Socket::Lua;
use Cwd qw(cwd);

workers(1);

plan tests => repeat_each() * blocks() * 3;

my $pwd = cwd();

our $HttpConfig = qq{
    lua_package_path "$pwd/lib/?.lua;$pwd/?.lua;;";
    lua_shared_dict test_shm 512k;
    lua_shared_dict my_worker_events 8m;

    init_by_lua_block {
        _G.__TESTING_HEALTHCHECKER = true

        function new_checker()
            if not worker_events_configured then
                local we = require "resty.worker.events"
                assert(we.configure{ shm = "my_worker_events", interval = 0.1 })
                worker_events_configured = true
            end
            return assert(require("resty.healthcheck").new({
                name = "testing",
                shm_name = "test_shm",
                checks = {
                    active = {
                        healthy = { interval = 0 },
                        unhealthy = { interval = 0 },
                    },
                },
            }))
        end
    }
};

our $Config = q{
    location = /t {
        content_by_lua_block {
            -- Drive the reconciliation timer explicitly while its list read is blocked.
            ngx.timer.every = function() return true end
            local c = new_checker()
            local we = require "resty.worker.events"
            require("t.target-list-replacement").reconcile_while_locked(c, ngx.var.arg_mode, we)
            ngx.say("ok")
        }
    }
};

run_tests();

__DATA__

=== TEST 1: a comparison waiting on the target list lock keeps a newer event ahead of a late older status
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /t?mode=status
--- response_body
ok
--- no_error_log
lua entry thread aborted


=== TEST 2: a comparison waiting on the target list lock retains a delivered status after a failed list read
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /t?mode=read_error
--- response_body
ok
--- no_error_log
lua entry thread aborted


=== TEST 3: a comparison waiting on the target list lock leaves a stopped checker unchanged until restart
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /t?mode=stop
--- response_body
ok
--- no_error_log
lua entry thread aborted


=== TEST 4: a comparison waiting on the target list lock preserves a concurrent clear
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /t?mode=clear
--- response_body
ok
--- no_error_log
lua entry thread aborted


=== TEST 5: a version lost before the list lock allows a re-add even if the list read fails
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /t?mode=version_before_lock
--- response_body
ok
--- no_error_log
lua entry thread aborted


=== TEST 6: a version lost while waiting for the list lock allows a re-add even if the list read fails
--- http_config eval: $::HttpConfig
--- config eval: $::Config
--- request
GET /t?mode=version_under_lock
--- response_body
ok
--- no_error_log
lua entry thread aborted
