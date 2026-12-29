-- Look for agents in a checkout. Any program that reports its status to Rex (OSC 7501)
-- counts.
local TERMINAL = "com.superlogical.terminal"
local shared = dofile(debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/") .. "/shared.lua")

-- Never write to these. A shell would run the text as a command. The others lead to
-- another machine where nothing was pulled.
local NEVER = {}
for name in ("sh bash zsh fish dash ksh mksh csh tcsh nu elvish xonsh pwsh ssh mosh mosh-client et"):gmatch("%S+") do
  NEVER[name] = true
end

local function call(method, target)
  return rex.call(TERMINAL .. "." .. method,
    { session_id = target.session_id, block_id = target.block_id, args = {} })
end

-- Another worktree or repo can sit inside root. nil if git can't tell.
local function in_checkout(root, dir)
  if dir ~= root and dir:sub(1, #root + 1) ~= root .. "/" then return false end
  local r = rex.exec({ "git", "-c", "safe.bareRepository=explicit", "-C", dir, "rev-parse", "--show-toplevel" },
    { timeout = 2 })
  if not (r and r.ok) then return nil end
  return r.stdout:gsub("\n$", "") == root
end

-- Whether dir is in any worktree of a repo. nil if git can't tell.
local function in_repo(common, dir)
  local r = rex.exec({ "git", "-c", "safe.bareRepository=explicit", "-C", dir, "rev-parse", "--path-format=absolute",
    "--git-common-dir" }, { timeout = 2 })
  if not r or r.timed_out then return nil end
  return r.ok and r.stdout:gsub("\n$", "") == common
end

local function is_never(path) return NEVER[(path or ""):match("[^/]*$"):gsub("^%-", "")] end

-- Whether text can be pasted without a program taking each letter as a command.
local function takes_paste(target)
  local modes = call("modes", target)
  for _, mode in ipairs(modes and modes.modes or {}) do
    if mode.name == "bracketed_paste" then return mode.set end
  end
  return false
end

-- Returns "active" / "idle" / "unknown" or nil. "idle" comes with the program's name.
-- Then come its directory and process ID.
local function look(target)
  local status, err = call("program_status", target)
  -- A pane can close while this runs. That's not one that can't be read.
  if not status and tostring(err):find("not_found", 1, true) then return nil end
  local records = status and status.records or {}
  if status and #records == 0 then return nil end
  local process, gone = call("process", target)
  if not process and tostring(gone):find("not_found", 1, true) then return nil end
  local front = process and process.foreground or {}
  if not status then return "unknown", nil, front.cwd end
  for _, record in ipairs(records) do
    if record.state == "working" or record.state == "blocked" then
      return "active", nil, shared.dir_of(process, record.owner)
    end
  end
  for _, record in ipairs(records) do
    -- "done" outlives the program that reported it. The reporter must still be the
    -- running program or the message would go to a shell. Shells are also ruled out by
    -- name because a shell and its programs can look like one process.
    if (record.state == "idle" or record.state == "done") and record.owner and record.owner.pid == front.pid
      and record.owner.name == front.name and not is_never(front.argv0) and not is_never(front.path) and takes_paste(target) then
      return "idle", record.effective_app or front.name or "agent", front.cwd, front.pid
    end
  end
end

-- Calls fn(target) for each terminal of every session until it returns true. target has
-- session_id, window_id, block_id, and place. place describes the location in words.
-- Returns false if the sessions or one of them can't be read.
local function each(fn)
  local list = rex.call("session.list")
  if not list then return false end
  local missed = {}
  for _, session in ipairs(list.sessions or {}) do
    -- A call for a session needs this. A session can end while this runs.
    local attached = rex.call("session.attach", { session_id = session.session_id })
    if not attached then missed[session.session_id] = true end
    for tab, window in ipairs(attached and attached.view.windows or {}) do
      local pane = 0
      for _, layer in ipairs(window.layers or {}) do
        for _, block in ipairs(layer.blocks or {}) do
          pane = pane + 1
          if block.creator_name == TERMINAL then
            -- Rex calls a tab without a name something like Window fc99e102.
            local label = window.label or ""
            if label == "" or label:find("^Window %x+$") then label = tab end
            if fn { session_id = session.session_id, window_id = window.window_id, block_id = block.block_id,
              place = ("%s, tab %s, pane %d"):format(session.label or "", label, pane) } then return end
          end
        end
      end
    end
  end
  if not next(missed) then return end
  list = rex.call("session.list")
  for _, session in ipairs(list and list.sessions or {}) do
    if missed[session.session_id] then return false end
  end
  if not list then return false end
end

local M = {}

-- Returns active and idle. active is "yes" if an agent is working there or waiting for
-- an answer. It is "unknown" if that can't be read and "no" otherwise. idle lists the
-- agents that wait for you to type. except is a block to leave out. active counts agents
-- in all worktrees if common is given. It is the shared git directory.
function M.find(root, except, common)
  local active, idle = "no", {}
  local listed = each(function(target)
    if target.block_id == except then return end
    local state, app, dir, pid = look(target)
    if (state == "active" or state == "unknown") and active ~= "yes" then
      -- Count it if git can't tell. This decides if a pull warns you.
      local here = dir
      if dir and common then here = in_repo(common, dir) elseif dir then here = in_checkout(root, dir) end
      if here ~= false then active = dir and state == "active" and "yes" or "unknown" end
    elseif state == "idle" and dir and in_checkout(root, dir) then
      target.app, target.pid = app, pid
      idle[#idle + 1] = target
    end
  end)
  return { active = listed == false and active == "no" and "unknown" or active, idle = idle }
end

-- Put a message in the prompt of an agent from find and focus it. This only happens if
-- the agent is still there and idle. Returns its current place and whether it has the
-- focus. Returns nil if it failed. This never presses Return. Rex can't tell if there's
-- a draft in the prompt or if a menu is open. You can.
function M.tell(root, agent, message)
  -- A line break would press Return without bracketed paste.
  assert(not message:find("%c"), "message must be one line")
  local put, focused
  each(function(target)
    if target.block_id ~= agent.block_id then return end
    local state, _, dir, pid = look(target)
    -- Another agent can be running in that pane by now.
    if state == "idle" and pid == agent.pid and dir and in_checkout(root, dir)
      and rex.call("block.event", { session_id = target.session_id, block_id = target.block_id,
        event = { type = "paste", payload = { text = message } } }) then
      put = target
      focused = rex.call("session.focus_block", { session_id = target.session_id, block_id = target.block_id }) ~= nil
    end
    return true
  end)
  return put, focused
end

return M
