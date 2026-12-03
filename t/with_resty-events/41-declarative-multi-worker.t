use Test::Nginx::Socket::Lua;
use Cwd qw(cwd);

workers(2);
master_on();

plan tests => repeat_each() * blocks() * 4;

my $pwd = cwd();
$ENV{TEST_NGINX_SERVROOT} = server_root();

our $HttpConfig = qq{
    lua_package_path "$pwd/lib/?.lua;$pwd/?.lua;;";
    lua_shared_dict test_shm 1m;
    lua_shared_dict test_sync 128k;

    init_worker_by_lua_block {
        local we = require "resty.events.compat"
        assert(we.configure({
            unique_timeout = 5,
            broker_id = 0,
            listening = "unix:$ENV{TEST_NGINX_SERVROOT}/worker_events.sock"
        }))
        assert(we.configured())
        require("t.declarative-multi-worker").run_worker(we, "resty.events")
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

run_tests();

__DATA__

=== TEST 1: second worker skips redundant set_targets writes and preserves probed unhealthy status
--- http_config eval: $::HttpConfig
--- config
    location = /t {
        content_by_lua_block {
            local sync = ngx.shared.test_sync
            local deadline = ngx.now() + 8
            while not (sync:get("done:0") and sync:get("done:1")) do
                assert(not sync:get("error"), sync:get("error"))
                ngx.update_time()
                assert(ngx.now() < deadline, "workers did not finish")
                ngx.sleep(0.02)
            end
            assert(assert(sync:get("pid:0")) ~= assert(sync:get("pid:1")))
            ngx.say("multi-worker declarative sync ok")
        }
    }
--- request
GET /t
--- response_body
multi-worker declarative sync ok
--- timeout: 10
--- no_error_log
lua entry thread aborted
trying to remove an unknown target
