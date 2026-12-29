-- For an install with Git. The add-on itself is in lua/rex-catchup.
local dir = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/[^/]+$")
return dofile(dir .. "/lua/rex-catchup/init.lua")
