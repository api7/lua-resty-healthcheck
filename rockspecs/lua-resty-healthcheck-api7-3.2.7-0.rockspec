package = "lua-resty-healthcheck-api7"
version = "3.2.7-0"
source = {
   url = "git://github.com/api7/lua-resty-healthcheck",
   branch = "v3.2.7",
}

description = {
   summary = "Healthchecks for OpenResty to check upstream service status",
   detailed = [[
      lua-resty-healthcheck is a module that can check upstream service
      availability by sending requests and validating responses at timed
      intervals.

      Version 3.2.7 preserves a complete target list when replacing it
      in shared memory fails because of memory pressure.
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
