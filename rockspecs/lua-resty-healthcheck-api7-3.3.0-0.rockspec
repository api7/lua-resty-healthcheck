package = "lua-resty-healthcheck-api7"
version = "3.3.0-0"
source = {
   url = "git://github.com/api7/lua-resty-healthcheck",
   branch = "v3.3.0",
}

description = {
   summary = "Healthchecks for OpenResty to check upstream service status",
   detailed = [[
      lua-resty-healthcheck is a module that can check upstream service
      availability by sending requests and validating responses at timed
      intervals.

      Version 3.3.0 adds declarative checker:set_targets() reconciliation,
      in-place checker:update_checks() configuration updates, and hardened
      get_target_list() decoding.
   ]],
   homepage = "https://github.com/api7/lua-resty-healthcheck",
   license = "Apache 2.0"
}

dependencies = {
  "penlight >= 1.9.2",
  "lua-resty-timer ~> 1",
}
build = {
   type = "builtin",
   modules = {
      ["resty.healthcheck"] = "lib/resty/healthcheck.lua",
   }
}
