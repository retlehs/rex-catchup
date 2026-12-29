-- rex-catchup: shows when a repo is behind its remote's default branch and pulls it.
-- Add this to your Rex config in ~/.config/rex/init.lua:
--
--   require("rex-catchup").setup()
--
-- For scripts: rex do catchup dir=/path/to/repo yes=true
-- This fails if an agent in another pane is active in the repo. force=true skips that check.

local DIR = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/[^/]+$")
local WATCHER = DIR .. "/watch.lua"
local shared = dofile(DIR .. "/shared.lua")
local agents = dofile(DIR .. "/agents.lua")
local SAFE, TERMINAL, cause = shared.SAFE, shared.TERMINAL, shared.cause
-- The watcher gets this path as an argument. It runs with your shell's environment and
-- this file runs with the Rex server's. XDG_STATE_HOME can differ between them.
local STATE = (os.getenv("XDG_STATE_HOME") or os.getenv("HOME") .. "/.local/state")
  .. "/rex-catchup/state.json"

local options = {} -- what setup was given
local watch_command -- the watcher's command line for the resume rule

-- Actions run with a minimal PATH. It hides the programs that git's hooks and filters
-- use. use_shell_env adds the PATH from your shell.
local BASE_PATH = "/opt/homebrew/bin:/usr/local/bin:" .. (os.getenv("PATH") or "/usr/bin:/bin")
local GIT_ENV = {
  PATH = BASE_PATH,
  -- Never ask for a password. This includes windows.
  GIT_TERMINAL_PROMPT = "0",
  GIT_ASKPASS = "",
  SSH_ASKPASS = "",
  GCM_INTERACTIVE = "never",
  LANGUAGE = "en", -- fast_forward reads git's messages
  -- Don't take index.lock just to read status; an agent may be using git here.
  GIT_OPTIONAL_LOCKS = "0",
}

local TIMED_OUT = "no response after 7 seconds"
local DETACHED = "a detached HEAD"

-- The watcher runs in a terminal and has the environment of your login shell. It saves
-- what git needs from that. The socket of an SSH agent can be gone if the watcher is.
local function use_shell_env(env, running)
  env = type(env) == "table" and env or {}
  GIT_ENV.PATH = (type(env.PATH) == "string" and env.PATH .. ":" or "") .. BASE_PATH
  GIT_ENV.SSH_AUTH_SOCK = running and type(env.SSH_AUTH_SOCK) == "string" and env.SSH_AUTH_SOCK or nil
end

-- Start git. Returns a function that waits for it and returns its output. That function
-- returns nil and the reason if git failed. Independent questions can run at the same
-- time this way. An action has 30 seconds without the prompts. Network calls get 7
-- seconds each to leave room for the rest.
local function start(dir, ...)
  local env = GIT_ENV
  if (...) == "ls-remote" or (...) == "fetch" then
    env = shared.network_env(dir, GIT_ENV, 6)
  end
  local h, err = rex.exec.start({ "git", "-c", SAFE, "-c", "core.quotePath=false", "-C", dir, ... },
    { env = env, timeout = 7 })
  local r
  return function()
    if h then r, err = h:wait() end
    h = nil
    if r and r.ok then return (r.stdout:gsub("\n$", "")) end -- a path can end in a space
    if r and r.timed_out then return nil, TIMED_OUT end
    return nil, r and r.stderr:gsub("%s+$", "") or err
  end
end
local function git(dir, ...) return start(dir, ...)() end

-- Start to check if ref contains a commit. Returns a function that gives the answer.
-- git would download a missing commit in a partial clone just to look it up. This has
-- to be quick.
local function contains(root, ref, sha)
  local env = { GIT_NO_LAZY_FETCH = "1" }
  for k, v in pairs(GIT_ENV) do env[k] = v end
  local h = rex.exec.start({ "git", "-c", SAFE, "-C", root, "merge-base", "--is-ancestor", sha, ref },
    { env = env, timeout = 7 })
  return function()
    local r = h and h:wait()
    return r ~= nil and r.ok
  end
end

local in_the_way -- defined below

-- Fast-forward to sha. This is detached and has no timeout because killing git partway
-- leaves a half-updated checkout. Output goes to a file so that a slow hook can still
-- write after this action ends. The checkout must still be on branch and at old. The
-- script checks that right before the merge.
local function fast_forward(root, sha, branch, old)
  local yours = in_the_way(root, sha)
  local path = os.tmpname()
  -- git replaces ignored files such as a local .env by default when the new commits
  -- track a file with the same name. --no-overwrite-ignore prevents that.
  local h, err = rex.exec.start({
    "/bin/sh", "-c", [[
      [ "$(git -C "$1" symbolic-ref -q HEAD) $(git -C "$1" rev-parse HEAD)" = "$4" ] || { echo changed >"$3"; exit 1; }
      exec git -C "$1" merge --ff-only --no-squash --no-autostash --no-overwrite-ignore --quiet "$2" >"$3" 2>&1]],
    "sh", root, sha, path, "refs/heads/" .. branch .. " " .. old,
  }, { env = GIT_ENV, detach = true, stdout = false, stderr = false })
  if not h then return "failed", err end
  local r = h:wait(5)
  if r and not r.ok then
    local file = io.open(path)
    local changed = file and file:read("*l") == "changed"
    if file then file:close() end
    if changed then
      os.remove(path)
      return "changed"
    end
  end
  -- git runs post-merge after the pull itself is done. That hook can take long. It can
  -- also switch to another branch.
  local done = r and r.ok or not r and contains(root, "refs/heads/" .. branch, sha)()
  if not r and not done then
    os.remove(path) -- git can still write to it, and it's gone when git is done
    return "running"
  end
  local file = io.open(path)
  local output = file and file:read("*a") or ""
  if file then file:close() end
  os.remove(path)
  if done then return "done" end
  local blocking = output:match("untracked working tree files[^\n]*\n%s*([^\n]+)")
  if blocking then return "failed", "it would overwrite your untracked or ignored file " .. blocking .. ". Move it before you pull." end
  local reason = cause(output) or "git gave no reason"
  -- git looks for these before it changes anything.
  if output:find("untracked files", 1, true) or output:find("Your local changes to the following files would be", 1, true) then return "failed", reason end
  -- The checkout was clean before. Something such as a broken filter can stop git
  -- halfway and leave changed or added files. A file that was in the way before is
  -- yours.
  if git(root, "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=all") ~= ""
    or yours == nil and in_the_way(root, sha) then
    return "partial", reason
  end
  return "failed", reason
end

-- Check for active agents in this repo. Returns "yes" or "no". Returns nil if it can't
-- tell. The second result is the list of agents that wait for you to type. It has only
-- the agent in the block prefer if that agent is waiting. except is a block to leave
-- out so that an agent doesn't block itself. everywhere is for a change that all
-- worktrees share.
local function check_agents(root, except, prefer, everywhere)
  local common = everywhere and git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
  if everywhere and not common then return nil, {} end
  local found = agents.find(root, except, common)
  local idle = found.idle
  for _, agent in ipairs(idle) do
    if agent.block_id == prefer then idle = { agent } end
  end
  return found.active ~= "unknown" and found.active or nil, idle
end

-- The short ID of a commit. Returns the full ID if a tag or branch has the short one as
-- its name. git would use that tag or branch and the agent would see the wrong commit.
local function brief(root, sha)
  local short = sha:sub(1, 12)
  return git(root, "rev-parse", "--quiet", "--verify", short) == sha and short or sha
end

local function pulled(root, old, sha, commits)
  return ("I just pulled %s. Run git diff %s %s to see what changed, "
    .. "then check that your work still fits."):format(commits, brief(root, old), brief(root, sha))
end

-- The request for an agent when commits can't be fast-forwarded. because is the reason.
-- It is nil on a branch that isn't the remote's default.
local function request(root, sha, commits, because)
  local how = because and "Already fetched, but can't fast-forward: " .. because .. "."
    or "Already fetched. Merge or rebase, whichever this repo uses."
  return ("Bring in %s from origin, up to %s, on this branch. %s "
    .. "Keep all our work, untracked files too, and resolve conflicts. "
    .. "Ask before discarding anything. Don't push."):format(commits, brief(root, sha), how)
end

-- Copy a message to paste into an agent. Returns whether it worked.
local function copy(message)
  local r = rex.exec({ "/bin/sh", "-c", 'printf %s "$1" | pbcopy', "sh", message }, { timeout = 3 })
  return r ~= nil and r.ok
end
local COPIED, NOT_COPIED = "Copied. Paste it into your agent", "couldn't copy the note"

-- Show a prompt. Returns the ID of your choice or nil. It's an error if nobody can
-- answer. done is optional and gets whether you saw the prompt.
local function pick(prompt, done)
  local choice, why, detail = rex.ui.pick(prompt)
  if done then done(choice ~= nil or not why or why == "cancelled") end
  if choice == nil and why and why ~= "cancelled" and why ~= "timeout" then
    error(("Couldn't ask you: %s. Use yes=true in a script."):format(detail or why), 0)
  end
  return choice
end

-- Ask which agent to use. Returns nil if you don't choose.
local function which(idle)
  if #idle == 1 then return idle[1] end
  local items = {}
  for i, agent in ipairs(idle) do
    items[i] = { id = agent.block_id, title = agent.app, subtitle = agent.place }
  end
  local choice = pick { title = "Which agent?", items = items }
  for _, agent in ipairs(idle) do
    if agent.block_id == choice then return agent end
  end
end

-- Put a message in an agent's prompt and go there so that you can read and send it.
-- Copy the message if the agent isn't waiting anymore. Returns whether all of that
-- worked. The second result is what to say if it didn't. An agent reads this as your
-- own words. Never include text that a commit's author chose. File names count too.
local function hand_to(root, agent, message, ctx)
  local there, went = agents.tell(root, agent, message)
  if not there then
    return false, copy(message) and "The agent isn't waiting anymore. " .. COPIED
      or "The agent isn't waiting anymore. Couldn't copy the note"
  end
  -- agents.lua has focused the pane. The app goes there after the action is done. There
  -- is no app when this runs from rex do. The command would fail at that point.
  local by_hand = ctx.origin == "key" or ctx.origin == "palette"
  local watcher = not by_hand and shared.read_state(STATE, WATCHER)
  if watcher and ctx.block_id and ctx.block_id == watcher.block then
    -- Return in the watcher's tab uses rex do. This works only if Remote Control is on
    -- and one app is connected.
    local r = rex.exec({ options.rex or "rex", "do", "session.select", "session_id=" .. there.session_id,
      "window_id=" .. there.window_id }, { env = GIT_ENV, timeout = 3 })
    went = went and r ~= nil and r.ok
  elseif by_hand and agent.block_id ~= ctx.block_id then
    -- Not went = pcall(…) and went: in Rex's Lua that leaves went true if pcall fails.
    if not pcall(rex.client.queue, "session.select", { session_id = there.session_id, window_id = there.window_id }) then
      went = false
    end
  end
  if not went then return false, ("The note is in the prompt of %s in %s"):format(agent.app, there.place) end
  return true
end

-- Find an untracked or ignored file that these commits would replace. git merge and git
-- rebase silently replace ignored files such as a local .env. A file is also in the way
-- if the commits have a directory with its name. .env and .ENV are the same file on a
-- disk that ignores case. Returns nil if there is none. Returns false if it can't tell.
function in_the_way(root, sha)
  local r = rex.exec({ "/bin/sh", "-c", [[
    git -C "$1" merge-base HEAD "$2" >/dev/null || exit
    # The pipe below hides an error of git diff.
    git -C "$1" diff --name-only "HEAD...$2" >/dev/null || exit
    # The ./ is so that git doesn't read a name that starts with a colon as magic.
    git -C "$1" diff --line-prefix=./ --name-only -z "HEAD...$2" | xargs -0 sh -c '
      [ $# = 0 ] && exit
      for path; do
        while case $path in */*) ;; *) false ;; esac; do
          path=${path%/*}
          if [ -L "$0/$path" ] || { [ -e "$0/$path" ] && [ ! -d "$0/$path" ]; }; then set -- "$@" "$path"; fi
        done
      done
      icase=
      [ "$(git -C "$0" config --type=bool core.ignorecase)" != true ] || icase=--icase-pathspecs
      exec git -c core.quotePath=false --noglob-pathspecs $icase -C "$0" ls-files --others -- "$@"' "$1"
  ]], "sh", root, sha }, { env = GIT_ENV, timeout = 3 })
  if not r or not r.ok then return false end
  return r.stdout:match("[^\n]+")
end

-- Find a submodule that these commits remove or replace. git silently deletes the
-- changes in it if a file takes its place or its parent's. Returns nil if there is
-- none. Returns false if it can't tell.
local function lost_submodule(root, sha)
  local changes = git(root, "diff", "--raw", "--no-renames", "--ignore-submodules=none", "HEAD..." .. sha)
  if not changes then return false end
  for old, new, path in ("\n" .. changes):gmatch("\n:(%d+) (%d+) [^\t]*\t([^\n]+)") do
    if old == "160000" and new ~= "160000" then return path end
  end
end

local function exists(path)
  local file = io.open(path)
  if file then file:close() end
  return file ~= nil
end

local PARTWAY = { MERGE_HEAD = "merge", CHERRY_PICK_HEAD = "cherry-pick", REVERT_HEAD = "revert" }
local function look(root)
  local asked = {
    paths = start(root, "rev-parse", "--path-format=absolute", "--git-path", "rebase-merge", "--git-path", "rebase-apply",
      "--git-path", "sequencer/todo"),
    head = start(root, "rev-parse", "--quiet", "--verify", "HEAD"),
    current = start(root, "symbolic-ref", "-q", "HEAD"),
    -- A pull can leave a submodule at its old commit. That isn't your change.
    -- lost_submodule later refuses a pull that would touch the contents of one.
    dirty = start(root, "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=all"),
    -- A staged submodule is your change. A nested repo in it can hold work.
    staged = start(root, "diff", "--cached", "--quiet", "--ignore-submodules=none"),
    trees = start(root, "worktree", "list", "--porcelain"),
    common = start(root, "rev-parse", "--path-format=absolute", "--git-common-dir"),
  }
  for ref in pairs(PARTWAY) do asked[ref] = start(root, "rev-parse", "--quiet", "--verify", "--symbolic-full-name", ref) end
  return asked
end

-- Find out why the checkout can't be pulled into right now. Returns the reason as a
-- sentence and as a few words. Returns nil if a pull is fine. Untracked files are fine
-- here because fast_forward refuses to overwrite them. The third result is the current
-- branch or "a detached HEAD" if the only problem is the branch. asked is the result of
-- an earlier call to look. A nil result means that all of git's answers are in. No git
-- command is still running when the pull starts.
local function blocker(root, branch, asked)
  asked = asked or look(root)
  -- Look for a rebase before the branch because a rebase detaches HEAD.
  local paths = asked.paths()
  if not paths then return "couldn't be checked. Try again.", "not checked" end
  for path in paths:gmatch("[^\n]+") do
    if exists(path) then
      local what = exists(path .. "/applying") and "git am" or "rebase"
      -- Only the list of a cherry-pick or revert shows that it isn't finished between
      -- two commits.
      if path:find("/todo$") then what = (io.lines(path)() or ""):find("^revert") and "revert" or "cherry-pick" end
      return ("has an unfinished %s. Finish or abort it before you pull."):format(what), "unfinished " .. what
    end
  end
  if not asked.head() then
    return "has no commits yet. Run git pull there to get the first ones.", "no commits yet"
  end
  for ref, what in pairs(PARTWAY) do
    -- A tag can have that name too. Its full name starts with refs.
    local name = asked[ref]()
    if name and not name:find("^refs/") then
      return ("has an unfinished %s. Finish or abort it before you pull."):format(what), "unfinished " .. what
    end
  end
  local current = asked.current()
  if current ~= "refs/heads/" .. branch then
    local on = current and current:gsub("^refs/heads/", "") or DETACHED
    return ("is on %s. Switch to %s to pull."):format(on, branch), "on " .. on, on
  end
  local dirty = asked.dirty()
  if not dirty then return "couldn't be checked for changes. Try again.", "not checked" end
  if dirty == "" and not asked.staged() then dirty = "staged" end
  if dirty ~= "" then return "has uncommitted changes. Commit or stash them before you pull.", "uncommitted changes" end
  local trees = asked.trees()
  if not trees then return "couldn't be checked for worktrees. Try again.", "not checked" end
  -- Main and main are the same branch on a disk that ignores case.
  local paths, line = {}, "\nbranch refs/heads/" .. branch:lower() .. "\n"
  for tree in (trees .. "\n\n"):gmatch("(.-)\n\n") do
    local path = tree:match("^worktree ([^\n]+)")
    if path and (tree .. "\n"):lower():find(line, 1, true) and exists(path .. "/.git") then
      paths[#paths + 1] = path
    end
  end
  -- git worktree add --force allows this. A pull would leave the files of the others
  -- behind. git also lists a deleted worktree. Another repo can be in its folder now.
  local on_branch = 0
  if #paths > 1 then
    local own = asked.common()
    for _, path in ipairs(paths) do
      local its = git(path, "rev-parse", "--path-format=absolute", "--git-common-dir")
      if not own or not its then return "couldn't be checked for worktrees. Try again.", "not checked" end
      if its == own then on_branch = on_branch + 1 end
    end
  end
  if on_branch > 1 then
    return ("is on %s in more than one worktree. Switch the others to another branch before you pull."):format(branch),
      "on " .. branch .. " twice"
  end
end

-- Tell the watcher that you know about a commit. It then updates its tab and doesn't
-- notify you. Pass "asking" before a prompt opens. Pass "unseen" if nobody saw it.
local function saw(root, sha, what, common)
  common = common or git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
  local file = common and io.open(STATE .. ".saw.tmp", "w")
  if not file then return end
  file:write(what or "seen", "\n", sha, "\n", common)
  file:close()
  os.rename(STATE .. ".saw.tmp", STATE .. ".saw")
end

-- Show a prompt about a commit. The watcher can find that commit while the prompt is open.
local function pick_about(root, sha, prompt)
  -- The worktree can be deleted while the prompt is open.
  local common = git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
  saw(root, sha, "asking", common)
  return pick(prompt, function(seen) saw(root, sha, seen and "seen" or "unseen", common) end)
end

local function count(n, what) return n .. " " .. what .. (n == 1 and "" or "s") end

-- Count the commits that only a has and that only b has. Returns nil if git can't tell.
local function compare(root, a, b)
  local both = git(root, "rev-list", "--count", "--left-right", a .. "..." .. b) or ""
  local left, right = both:match("^(%d+)%s+(%d+)$")
  return tonumber(left), tonumber(right)
end

-- Check if the local branch can be checked out under another name. That can be a
-- symbolic ref. It can also be Main on a disk that ignores case. git doesn't check for
-- this when it moves a branch. The files would stay behind.
local function another_name(root, branch)
  if git(root, "symbolic-ref", "--quiet", "refs/heads/" .. branch) then return true end
  local list = git(root, "worktree", "list", "--porcelain")
  return not list or ("\n" .. list .. "\n"):lower():find("\nbranch refs/heads/" .. branch:lower() .. "\n", 1, true) ~= nil
end

-- Offer to hand these commits to an agent when they can't be fast-forwarded. subtitle
-- is for that choice. It is nil if there is no such choice. update is an optional extra
-- item with run for what it does. job.short is the short reason from blocker. job.hint
-- says why there is no update.
local function offer(job, title, subtitle, message, update)
  local root, name, fail = job.root, job.name, job.fail
  local before = git(root, "rev-parse", "HEAD")
  local active, idle = check_agents(root, nil, job.ctx.block_id)
  if active ~= "no" then idle = {} end
  local items = {}
  if update then items[1] = { id = "update", title = update.title, subtitle = update.subtitle, icon = "branch" } end
  if subtitle then
    items[#items + 1] = #idle > 0
      and { id = "ask", title = "Ask the agent to bring them in", icon = "terminal",
        subtitle = subtitle .. " · drafts a note" }
      or { id = "copy", title = "Copy a note for your agent", icon = "branch", subtitle = subtitle }
  end
  local no = { id = "no", title = "Not now", subtitle = job.hint }
  -- Return picks the first item. Make that the safe one.
  if update then active = check_agents(root, nil, nil, true) end
  local warn = update and active ~= "no"
  table.insert(items, warn and 1 or #items + 1, no)
  if warn then title = (active and "An agent is working · " or "Couldn't check for agents · ") .. title end
  local choice = pick_about(root, job.sha, { title = title, items = items })
  if choice == "update" then
    if not warn and check_agents(root, nil, nil, true) ~= "no" then return fail("An agent started to work in " .. name .. ". Try again.") end
    return update.run()
  end
  local agent = choice == "ask" and which(idle)
  if not agent and choice ~= "copy" then return "canceled" end
  -- The prompt may have been open for a while. The request describes the state before
  -- it. hand_to checks the agent itself again.
  local _, now = blocker(root, job.branch)
  if not before or now ~= job.short or git(root, "rev-parse", "HEAD") ~= before or in_the_way(root, job.sha) ~= nil
    or agent and check_agents(root) ~= "no" then
    return fail(name .. " has changed since you were asked. There's no note for your agent. Try again.")
  end
  if not agent then return copy(message) and job.say(COPIED) or fail(name .. ": " .. NOT_COPIED) end
  local done, note = hand_to(root, agent, message, job.ctx)
  return done and "Drafted a note for " .. agent.app or job.say(note)
end

-- Why a script can't update this repo because of an agent. Returns nil if it can. An agent
-- may run the script itself. It isn't in its own way.
local function agent_in_the_way(job, args, everywhere)
  local active = args.force and "no" or check_agents(job.root, job.ctx.block_id, nil, everywhere)
  if active == "no" then return nil end
  return job.name .. (active and ": an agent is active there" or ": couldn't check for active agents")
    .. ". Pass force=true to pull anyway."
end

-- Catch up a checkout that isn't on the remote's default branch. on is the name of its
-- branch. This never changes its files. It moves the local default branch or asks an
-- agent to add the commits to the current branch.
local function catch_up_branch(job, args, on, sha)
  local root, name, branch, say, fail = job.root, job.name, job.branch, job.say, job.fail
  local here, missing = compare(root, "HEAD", sha)
  local tip = git(root, "rev-parse", "--quiet", "--verify", "refs/heads/" .. branch)
  local own, behind
  if tip then own, behind = compare(root, tip, sha) end
  if not here then return fail(name .. ": couldn't compare it with origin. Try again.") end

  -- Moving a branch that a worktree is on would leave its files behind.
  local path = git(root, "for-each-ref", "--format=%(worktreepath)", "refs/heads/" .. branch)
  -- A bare repo has a branch but no files. A repo with an index has files even if its
  -- settings say that it's bare.
  if path and path ~= "" and not exists(path .. "/.git/index") and ((git(root, "worktree", "list", "--porcelain") or "") .. "\n")
    :find("worktree " .. path .. "\nbare\n", 1, true) then path = "" end
  local why, current -- current is set if there's nothing to update
  if not path then why = "couldn't be checked for worktrees. Try again."
  elseif not own then why = ("has no local %s to update"):format(branch)
  elseif behind == 0 then
    why, current = "", ("%s: %s is up to date"):format(name, branch)
    if missing > 0 then
      current = ("%s. %s is %s behind"):format(current, on == DETACHED and "This checkout" or on,
        count(missing, "commit"))
    end
  elseif path ~= "" then
    why = ("is on %s. %s is checked out in %s. "):format(on, branch, path)
      .. (exists(path) and "Pull there."
        or "That folder is gone. Run git worktree repair in it if you moved it. Run git worktree prune if you deleted it.")
  elseif another_name(root, branch) then
    why = ("is on %s. Moving %s could move a branch that's checked out. Switch to %s to pull."):format(
      on, branch, branch)
  elseif own > 0 then
    why = ("is on %s. %s has %s. Rebase or merge by hand."):format(on, branch, count(own, "local commit"))
  end
  if current then saw(root, sha) end
  local function update()
    if git(root, "rev-parse", "refs/heads/" .. branch) ~= tip or another_name(root, branch) then
      return fail(name .. ": " .. branch .. " wasn't updated because it has changed since you were asked. Try again.")
    end
    -- git only fast-forwards without a +. It refuses if a worktree is on the branch by
    -- now.
    local ok, err = git(root, "fetch", ".", "--quiet", "--no-tags", "--no-recurse-submodules",
      "--no-write-fetch-head", sha .. ":refs/heads/" .. branch)
    if not ok then
      err = cause(err) or "it can't be fast-forwarded"
      return fail(("%s: %s wasn't updated: %s"):format(name, branch, err))
    end
    saw(root, sha)
    local now = git(root, "symbolic-ref", "-q", "HEAD") -- you can have switched during the prompt
    return ("Updated %s in %s with %s. It's still on %s"):format(branch, name, count(behind, "commit"),
      now and now:gsub("^refs/heads/", "") or DETACHED)
  end
  if args.yes then
    if current then return current end
    if why then return fail(name .. " " .. why) end
    local agent = agent_in_the_way(job, args, true)
    if agent then return fail(agent) end
    return update()
  end

  local file = on ~= DETACHED and missing > 0 and in_the_way(root, sha)
  local ask = file == nil and lost_submodule(root, sha) == nil
  if file then job.hint = "The new commits would overwrite your untracked or ignored file " .. file .. "." end
  if why and not ask then
    if current then return job.settled(current .. (file and ". " .. job.hint or "")) end
    return fail(name .. " " .. why)
  end
  local start_of_why = "is on " .. on .. ". "
  if why and why:sub(1, #start_of_why) == start_of_why then job.hint = why:sub(#start_of_why + 1) end
  return offer(job, "On " .. on .. " · " .. name, ask and ("%s is %s behind"):format(on, count(missing, "commit")) or nil,
    request(root, sha, count(missing, "commit")), not why and { title = "Update " .. branch, run = update,
      subtitle = ("%s. Your files don't change."):format(count(behind, "new commit")) } or nil)
end

-- The last saved state of the watcher. Returns the repos and whether the watcher still
-- runs. Then come the environment for use_shell_env and the session that was made for
-- the watcher. The last result is the whole state.
local function watcher_state()
  local state, _, pid = shared.read_state(STATE, WATCHER)
  if not state then return {}, false, nil, nil, {} end
  local repos = {}
  for _, repo in ipairs(type(state.repos) == "table" and state.repos or {}) do
    if shared.is_repo(repo) then repos[#repos + 1] = repo end
  end
  return repos, pid ~= nil, state.env, state.session, state
end

-- Items for the repos that are still behind. The focused repo comes first. This only
-- reads local data so that the list opens at once. Another repo can be in the folder of a
-- deleted one.
local function behind_items(repos, focused, roots)
  local items, asked, pulled_in = {}, {}, {}
  for i, repo in ipairs(repos) do
    if i % 8 == 1 then
      for n = i, math.min(i + 7, #repos) do
        local r = repos[n]
        asked[n], pulled_in[n] = look(r.root), contains(r.root, "refs/heads/" .. r.branch, r.sha)
      end
    end
    if asked[i].common() == repo.common and not pulled_in[i]() then
      local _, why = blocker(repo.root, repo.branch, asked[i])
      local behind = repo.count and repo.count .. " behind" or "behind"
      local item = { id = repo.root, title = shared.name(repo.root, roots), icon = "branch",
        subtitle = repo.subjects and repo.subjects[1], detail = why and behind .. ", " .. why or behind }
      if repo.root == focused then table.insert(items, 1, item) else items[#items + 1] = item end
    end
  end
  return items
end

-- Find a pane. Returns the arguments of session.select or nil. You can have moved the
-- pane to another session.
local function find_block(id)
  for _, s in ipairs(id and (rex.call("session.list") or {}).sessions or {}) do
    rex.call("session.attach", { session_id = s.session_id })
    local all = rex.call("session.list_blocks", { session_id = s.session_id })
    for _, block in ipairs(all and all.blocks or {}) do
      if block.block_id == id then return { session_id = s.session_id, window_id = block.window_id } end
    end
  end
end

-- These two return what to say, the place of the watcher's tab, and whether this failed.
local function wait_for_watcher(place)
  for _ = 1, 80 do
    local now, _, pid = shared.read_state(STATE, WATCHER)
    if pid and now.keys then return "Started the catchup watcher", place end
    rex.exec { "sleep", "0.1" } -- an action has no rex.sleep
  end
  return "The catchup watcher didn't start. Look at its tab.", place, true
end

local function start_watcher()
  local _, running, _, session, state = watcher_state()
  if running and state.keys == false then return wait_for_watcher(find_block(state.block)) end
  if running then return "The catchup watcher is already running", find_block(state.block) end
  local layout = rex.layout.block { flavor = TERMINAL .. ".shell", label = "Catchup", options = { command = watch_command } }
  -- A stopped watcher leaves its session behind. Start in that one. A session that you
  -- made can have the same name. Leave that one alone.
  local there
  for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    if s.session_id == session then there = session end
  end
  local made, err
  if there then
    rex.call("session.attach", { session_id = there })
    made, err = rex.call("session.new_window", { session_id = there, label = "catchup", focus = false, layout = layout })
  else
    made, err = rex.call("session.create", { label = "catchup", initial_windows = { { window_label = "catchup", layout = layout } } })
  end
  if not made then return "Couldn't start the catchup watcher: " .. tostring(err), nil, true end
  local window = there and made or (made.initial_windows or {})[1]
  local place = window and { session_id = there or made.session_id, window_id = window.window_id }
  return wait_for_watcher(place)
end

local function stop_watcher()
  local state, _, pid = shared.read_state(STATE, WATCHER)
  if not pid then return "The catchup watcher isn't running" end
  if state.block then
    -- Close the pane with a repo's changes first. The last pane can then close the
    -- session.
    for _, id in ipairs { state.changes or state.block, state.block } do
      local there = find_block(id)
      -- The changes of an earlier watcher have no changes_root. You can be working in that
      -- pane if you moved it.
      if there and (id == state.block or state.changes_root or there.session_id == state.session) then
        shared.close(there.session_id, id, state.session)
      end
    end
  else
    rex.exec { "kill", tostring(pid) } -- you started it by hand and the pane is yours
  end
  for _ = 1, 30 do
    if not select(3, shared.read_state(STATE, WATCHER)) then return "Stopped the catchup watcher" end
    rex.exec { "sleep", "0.1" }
  end
  return "Couldn't stop the catchup watcher", nil, true
end

local M = {}
local KNOWN = {
  shortcut = { string = true, boolean = true }, rex = { string = true },
  interval = { number = true }, away = { number = true },
}

-- shortcut  key for catchup (default "alt+cmd+p") or false for none
-- interval  minimum seconds between checks of one repo (default 600)
-- away      seconds without input that count as away (default 600)
-- rex       path of the rex program if Rex can't find it
function M.setup(opts)
  -- An error here would stop the rest of the user's config from loading. rex.log
  -- doesn't reach rex config check. That command shows an unknown setting as a warning
  -- with its name. The name is the message.
  local function warn(text) rex.set("rex-catchup." .. text:gsub("[^%w_]", "_"), true) end
  if opts ~= nil and type(opts) ~= "table" then
    warn("setup_needs_a_table")
    opts = nil
  end
  options = {}
  for name, value in pairs(opts or {}) do
    local want = KNOWN[name]
    if not want then
      warn("there_is_no_option_" .. tostring(name))
    elseif type(value) == "number" and value <= 0 then
      warn(name .. "_must_be_more_than_0")
    elseif not want[type(value)] then
      warn(name .. "_must_not_be_a_" .. type(value))
    else
      options[name] = value
    end
  end
  local shortcut = options.shortcut
  if shortcut == nil or shortcut == true then shortcut = "alt+cmd+p" end

  watch_command = { options.rex or "rex", "do", WATCHER, "--all", "own=true", "state=" .. STATE }
  if options.interval then table.insert(watch_command, "interval=" .. options.interval) end
  if options.away then table.insert(watch_command, "away=" .. options.away) end
  if shortcut then table.insert(watch_command, "shortcut=" .. shortcut) end
  if options.rex then table.insert(watch_command, "rex=" .. options.rex) end

  local function watcher_action(name, title, description, change)
    rex.action {
      name = name,
      title = title,
      description = description,
      category = "Git",
      run = function(ctx)
        local text, there, failed = change()
        -- rex do prints the returned text. Don't open a prompt too.
        if ctx.origin ~= "key" and ctx.origin ~= "palette" then
          if failed then error(text, 0) end
          return text
        end
        if there and pcall(rex.client.queue, "session.select", there) then return text end
        rex.ui.pick { title = text, items = { { id = "ok", title = "OK" } }, timeout = 3 }
        return text
      end,
    }
  end
  watcher_action("catchup_watch", "Git: Open Catchup",
    "Go to the tab that shows the repos with new commits. Starts the watcher if it isn't running.", start_watcher)
  watcher_action("catchup_stop", "Git: Stop Catchup Watcher",
    "Stop watching for new commits and close the watcher's pane.", stop_watcher)

  -- Bring the watcher back after the Rex server restarts.
  rex.set("resume.trust.rex-catchup", { command = watch_command, detect = true })

  rex.action {
    name = "catchup",
    title = "Git: Catch Up…",
    description = "Fast-forward a repo that's behind its remote's default branch. Only the local default "
      .. "branch moves if the repo is on another branch. Opens a prompt in the Rex app. Use dir (an "
      .. "absolute path) and yes=true to skip the prompt. That fails if an agent in another pane is "
      .. "active in the repo. Use force=true to pull anyway.",
    category = "Git",
    keywords = "git pull main update behind catchup",
    args = { dir = "string?", yes = "boolean?", force = "boolean?" },
    run = function(ctx, args)
      -- Show a message. Only return it if nobody is there to read it. Strip control
      -- characters because it can have a file name or a server's words in it.
      local function say(text)
        text = text:gsub("%c", " ")
        if not args.yes then
          rex.ui.pick { title = text, items = { { id = "ok", title = "OK" } }, timeout = 3 }
        end
        return text
      end
      local function fail(text)
        text = text:gsub("%c", " ")
        if args.yes then error(text, 0) end
        rex.ui.pick { title = text, items = { { id = "ok", title = "OK" } }, timeout = 10 }
        return text
      end

      -- An action runs in the Rex server and can't see the caller's directory.
      if args.dir and args.dir:sub(1, 1) ~= "/" then
        return fail("dir must be an absolute path. This isn't one: " .. args.dir)
      end
      -- This can open a list without dir. yes=true promises not to do that.
      if args.yes and not args.dir then return fail("yes=true needs dir=/path/to/repo") end

      local repos, running, env, _, state = watcher_state()
      use_shell_env(env, running)
      local roots = type(state.roots) == "table" and state.roots or {}
      -- Say that there's nothing to pull. Offer to start the watcher if it isn't running.
      local function settled(text)
        if running or args.dir or args.yes then return say(text) end
        local choice = rex.ui.pick { title = "The catchup watcher isn't running", items = {
          { id = "start", title = "Start the catchup watcher", subtitle = text:gsub("%c", " "), icon = "clock" },
          { id = "no", title = "Not now" },
        } }
        return choice == "start" and say((start_watcher())) or text
      end

      -- Git runs on this Mac. The directories of a remote session aren't on it. The
      -- watcher's own tab uses the repo that is selected there. The pane with a repo's
      -- changes uses that repo.
      local chosen = args.dir
      if not chosen and running and ctx.block_id then
        if ctx.block_id == state.block then chosen = state.selected
        elseif ctx.block_id == state.changes then chosen = state.changes_root end
        if type(chosen) ~= "string" then chosen = nil end
      end
      local dir = chosen
        or (not ctx.server and ctx.block_id and shared.block_dir(ctx.session_id, ctx.block_id))
      local root = dir and git(dir, "rev-parse", "--show-toplevel")

      if not chosen then
        local items = behind_items(repos, root, roots)
        -- Go straight to the focused repo when there's nothing else to offer.
        if not root or #items > 1 or (items[1] and items[1].id ~= root) then
          local title = #items == 0 and "Nothing is behind"
            or #items == 1 and "1 repo is behind" or #items .. " repos are behind"
          if #items > 0 and root and items[1].id ~= root then
            items[#items + 1] = { id = "check", title = "Check " .. shared.name(root, roots),
              subtitle = "This pane's repo" }
          end
          if not running then
            title = #items == 0 and "The catchup watcher isn't running" or title .. " (watcher isn't running)"
            items[#items + 1] = { id = "start", title = "Start the catchup watcher", icon = "clock" }
          end
          if #items == 0 and running then
            local failed = tonumber(state.failed) or 0
            if state.ready == false then title = "Still checking for new commits"
            elseif #roots == 0 then title = "No repos yet. Work in one first."
            elseif failed == #roots then
              title = failed == 1 and "Couldn't check your repo" or ("Couldn't check any of your %d repos"):format(failed)
            elseif failed > 0 then
              title = ("Nothing is behind. %s checked"):format(failed == 1 and "1 repo wasn't" or failed .. " repos weren't")
            end
          end
          if #items == 0 and ctx.server then title = "This session is on another host" end
          if #items == 0 then return say(title) end
          local choice = pick { title = title, items = items }
          if not choice then return "canceled" end
          if choice == "start" then return say((start_watcher())) end
          if choice ~= "check" then root = choice end
        end
      end
      if not root then return fail("This directory isn't in a git repo") end
      local name = shared.name(root, roots)

      if not git(root, "remote", "get-url", "origin") then
        return fail(name .. " has no remote with the name origin")
      end
      local parent = git(root, "rev-parse", "--show-superproject-working-tree")
      if not parent then return fail(name .. " couldn't be checked. Try again.") end
      if parent ~= "" then return fail(name .. " is a submodule. Pull it by hand.") end
      -- Fetch only this branch. The repo's own settings can include local branches.
      -- They can also include submodules on a server that is gone.
      local function fetch(branch)
        return start(root, "fetch", "--quiet", "--refmap=", "--no-recurse-submodules", "--no-write-fetch-head", "origin",
          "+refs/heads/" .. branch .. ":refs/remotes/origin/" .. branch)
      end
      -- The default branch is nearly always the same as when this was cloned. Fetch it
      -- while asking. Fetch the new one after that if it has changed.
      local guess = git(root, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD")
      guess = guess and guess:match("^refs/remotes/origin/(.+)$")
      local fetched = guess and fetch(guess)
      -- Rex ends everything that still runs when an action returns. A fetch that ends
      -- partway can leave a lock behind. The next git pull would fail.
      local function refuse(text)
        if fetched then fetched() end
        return fail(text)
      end
      local head, err = git(root, "ls-remote", "--symref", "origin", "HEAD")
      if not head then return refuse(name .. ": can't reach origin: " .. (cause(err) or "no reason given")) end
      local branch = head:match("ref: refs/heads/(%S+)%s+HEAD")
      if not branch then
        local empty = git(root, "ls-remote", "--heads", "origin") == ""
        return refuse(name .. (empty and ": origin has no commits yet" or ": origin has no default branch"))
      end

      local why, short, on = blocker(root, branch)
      local dirty = short == "uncommitted changes"
      local job = { ctx = ctx, root = root, name = name, branch = branch, short = short, say = say, fail = fail, settled = settled }
      if why and not dirty and not on then return refuse(name .. " " .. why) end

      local remote_ref = "refs/remotes/origin/" .. branch
      if fetched and guess ~= branch then fetched() end
      local ok, fetch_err = (guess == branch and fetched or fetch(branch))()
      -- Someone can push after the early fetch.
      if ok and guess == branch and git(root, "rev-parse", remote_ref) ~= ("\n" .. head):match("\n(%x+)%s+HEAD") then
        ok, fetch_err = fetch(branch)()
      end
      if fetch_err == TIMED_OUT then
        return fail(name .. ": the fetch took too long. Run git fetch there and try again.")
      end
      if not ok then return fail(name .. ": fetch failed: " .. (cause(fetch_err) or "no reason given")) end
      local sha = git(root, "rev-parse", remote_ref)
      job.sha = sha
      if sha and on then
        return catch_up_branch(job, args, on, sha)
      end
      local old = git(root, "rev-parse", "HEAD")
      local ahead, behind
      if sha and old then ahead, behind = compare(root, old, sha) end
      if not behind then return fail(name .. ": couldn't compare it with origin. Try again.") end
      if behind == 0 then
        saw(root, sha)
        return settled(name .. " is up to date")
      end
      local commits, own = count(behind, "commit"), count(ahead, "local commit")
      local submodule = lost_submodule(root, sha)
      if submodule then
        return fail(("%s: the pull would remove or replace the submodule %s. Pull by hand."):format(name, submodule))
      end
      if dirty or ahead ~= 0 then
        local text = dirty and name .. " " .. why
          or ("%s has %s and is %s behind. Rebase or merge by hand."):format(name, own, commits)
        if args.yes then return fail(text) end
        local file = in_the_way(root, sha)
        if file then return fail(name .. ": the pull would overwrite your untracked or ignored file " .. file .. ". Move it before you pull.") end
        if file == false or submodule == false then return fail(text) end
        local because = {}
        if dirty then because[1] = "uncommitted changes" end
        if ahead ~= 0 then because[#because + 1] = own end
        local message = request(root, sha, commits, table.concat(because, " and "))
        return offer(job, (dirty and "Uncommitted changes · " or "Local commits · ") .. name,
          ("%s behind %s"):format(commits, branch), message)
      end
      if submodule == false then return fail(name .. ": couldn't check its submodules. Try again.") end
      local target, copying = nil, false
      if args.yes then
        local agent = agent_in_the_way(job, args)
        if agent then return fail(agent) end
      else
        local agent, idle = check_agents(root, nil, ctx.block_id)
        -- The app on a phone shows only the start of a title.
        local title = ("%d behind · %s"):format(behind, name)
        local pull = { id = "pull", title = #idle > 0 and "Just pull" or "Pull", icon = "branch",
          subtitle = (git(root, "log", "-1", "--no-show-signature", "--format=%s", sha) or ""):gsub("%c", " ") }
        local copy_note = { id = "copy", icon = "branch", subtitle = pull.subtitle,
          title = "Pull and copy a note for your agent" }
        local items = { pull, { id = "no", title = "Not now" } }
        if #idle > 0 then
          table.insert(items, 1, { id = "tell", icon = "terminal", subtitle = "Drafts a note for you to send",
            title = "Pull and tell the agent" })
        else
          table.insert(items, 2, copy_note)
        end
        if agent ~= "no" then
          -- Return picks the first item. Make that the safe one.
          title = agent and ("An agent is working · %s, %d behind"):format(name, behind)
            or ("Couldn't check for agents · %s, %d behind"):format(name, behind)
          pull.title = "Pull anyway"
          items = { items[#items], copy_note, pull }
        end
        local choice = pick_about(root, sha, { title = title, items = items })
        if choice ~= "pull" and choice ~= "tell" and choice ~= "copy" then return "canceled" end
        copying = choice == "copy"
        if choice == "tell" then
          target = which(idle)
          if not target then return "canceled" end
        end
        -- You weren't warned about one that started while the prompt was open.
        if agent == "no" and check_agents(root) ~= "no" then
          return fail("An agent started to work in " .. name .. ". Try again.")
        end
      end
      -- The prompt may have been open for a while. Looking for agents also takes a
      -- moment.
      why = blocker(root, branch)
      if why then return fail(name .. " " .. why) end

      -- The fetch is done. This is the rest of git pull --ff-only for the exact commit
      -- in the prompt.
      local result, reason = fast_forward(root, sha, branch, old)
      if result == "changed" then
        return fail(name .. " has changed since you were asked. It wasn't pulled. Try again.")
      elseif result == "running" then
        if args.yes then
          return fail(("Still pulling %s into %s in the background. Check git status there before you go on."):format(commits, name))
        end
        return say(("Still pulling %s into %s in the background%s"):format(commits, name,
          (target or copying) and ". There's no note for your agent" or ""))
      elseif result == "failed" then
        return fail(("%s wasn't pulled: %s"):format(name, reason))
      elseif result == "partial" then
        return fail(("%s: git stopped partway and some files changed. Look at git status. %s"):format(name, reason))
      end
      saw(root, sha)
      local text = ("Pulled %s into %s"):format(commits, name)
      if (target or copying) and not contains(root, "HEAD", sha)() then
        return say(text .. ". The checkout has moved since. There's no note for your agent")
      end
      if target then
        local done, note = hand_to(root, target, pulled(root, old, sha, commits), ctx)
        if not done then return say(text .. ". " .. note) end
        text = text .. " and drafted a note for " .. target.app
      elseif copying and not copy(pulled(root, old, sha, commits)) then
        return fail(text .. ". Couldn't copy the note")
      end
      -- You already chose this. Don't open another prompt for it. Rex has no other way
      -- for an action to show a message.
      return text
    end,
  }

  if shortcut then rex.bind(shortcut, "catchup") end
end

return M
