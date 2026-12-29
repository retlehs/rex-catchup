-- What init.lua and watch.lua share.
local M = {}

M.TERMINAL = "com.superlogical.terminal"
-- A folder in a repo can itself be a bare repo with a config that runs a command. git
-- would use it in that folder without this setting.
M.SAFE = "safe.bareRepository=explicit"

-- The line of git's output that says what went wrong or nil. A server's banner can come
-- before it. Warnings and hints can too. Some lines continue on the next one.
function M.cause(output)
  local first, lines, from_server = nil, {}, {}
  for line in (output or ""):gmatch("[^\n]+") do
    local text = line:gsub("^remote:%s*", ""):gsub("^remote:%s*", ""):match("^%s*(.-)%s*$")
    first = first or text
    local last = lines[#lines]
    if last and (last:find(":$") or last:find("; try running$")) then
      lines[#lines] = last .. " " .. text
    elseif text:find("%a") and not text:find("^[%*@#]") and not text:lower():find("^warning:") and not text:find("^hint:") then
      lines[#lines + 1] = text
      from_server[#lines] = line:find("^remote:") ~= nil
    end
  end
  -- The last of these says how to repair it.
  for _, known in ipairs { "Permission denied", "Host key verification failed", "not found", "; try running " } do
    for _, line in ipairs(lines) do
      if line:find(known, 1, true) then return line end
    end
  end
  for i, line in ipairs(lines) do
    -- git only adds that it couldn't read from the remote when ssh fails.
    if from_server[i] or line:find("^ssh: ") or line:find("^error: ")
      or line:find("^fatal: ") and not line:find("Could not read from remote", 1, true) then return line end
  end
  return lines[1] or first
end

-- The environment for a command that connects to origin. It never asks for anything.
-- GIT_SSH_COMMAND overrides core.sshCommand and must build on the user's own.
function M.network_env(dir, base, seconds)
  local set = rex.exec({ "git", "-c", M.SAFE, "-C", dir, "config", "core.sshCommand" }, { env = base })
  local ssh = os.getenv("GIT_SSH_COMMAND") or (set and set.ok and set.stdout:match("[^\n]+")) or "ssh"
  local env = { GIT_SSH_COMMAND = ssh .. " -o BatchMode=yes -o ConnectTimeout=" .. seconds }
  for k, v in pairs(base) do env[k] = v end
  return env
end

-- The directory of a terminal from Rex's answer about its processes or nil. An agent can
-- run a program in another directory. owner is the process that reported a status. Its
-- directory comes first.
function M.dir_of(p, owner)
  local dir = p and p.foreground and p.foreground.cwd
  for _, a in ipairs(p and p.ancestors or {}) do
    dir = dir or a.cwd
    if owner and a.pid == owner.pid and a.cwd then return a.cwd end
  end
  return dir
end

function M.block_dir(session_id, block_id, owner)
  return M.dir_of(rex.call(M.TERMINAL .. ".process", { session_id = session_id, block_id = block_id, args = {} }), owner)
end

-- Close a pane. Close its session too if nothing else is in it because Rex would keep
-- an empty one. Never close a session other than own. You can have moved the pane to one
-- of yours.
function M.close(session_id, block_id, own)
  local all = rex.call("session.list_blocks", { session_id = session_id })
  if session_id == own and all and #all.blocks == 1 and all.blocks[1].block_id == block_id then
    rex.call("session.destroy", { session_id = session_id })
  else
    rex.call("block.close", { session_id = session_id, block_id = block_id })
  end
end

-- The folder name of a repo. Adds parent folders if another one of these paths ends in the
-- same name. An example is client/api.
function M.name(root, roots)
  local size = #root:match("[^/]*$")
  for _, other in ipairs(roots) do
    while type(other) == "string" and other ~= root and other:sub(-size - 1) == root:sub(-size - 1) do
      size = size + 1 + #root:sub(1, -size - 2):match("[^/]*$")
    end
  end
  return root:sub(-size)
end

-- The owner and name of a repo on github.com or nil. This matches only the host itself.
-- Repos on other hosts are never named to GitHub. A path on this Mac can also start with
-- github.com.
function M.slug(url)
  local scheme, rest = url:match("^(%a[%w+.-]*)://(.*)$")
  if scheme == "file" then return nil end
  local slug = (rest or url):gsub("^[^/@]*@", ""):match(rest and "^github%.com[:/]([^/]+/[^/]+)$" or "^github%.com:([^/]+/[^/]+)$")
  return slug and slug:gsub("%.git$", "") or nil
end

-- Whether a repo from the saved state is complete.
function M.is_repo(b)
  if type(b) ~= "table" or type(b.subjects) ~= "table" or type(b.authors) ~= "table" then return false end
  for _, field in ipairs { "common", "root", "name", "branch", "sha" } do
    if type(b[field]) ~= "string" then return false end
  end
  return true
end

-- Read the state file. Returns it as a table and as text. The third result is the
-- process ID of the watcher that saved it if that still runs.
function M.read_state(path, script)
  local file = io.open(path)
  local text = file and file:read("*a")
  if file then file:close() end
  local state = text and rex.json.decode(text)
  if type(state) ~= "table" then return nil end
  local r = state.pid and rex.exec { "/bin/ps", "-ww", "-o", "command=", "-p", tostring(state.pid) }
  return state, text, r and r.stdout:find("do " .. script, 1, true) and state.pid or nil
end

-- The seconds to wait after a number of failed checks in a row. A dead remote can block
-- the watcher for 20 seconds.
function M.retry_wait(fails, interval)
  return math.min(60 * 2 ^ (fails - 1), interval)
end

return M
