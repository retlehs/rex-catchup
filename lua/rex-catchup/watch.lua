-- watch.lua: shows a notification when a repo is behind its remote's default branch.
-- Activity in Rex starts the checks.
--
-- It saves the repos that are behind to a state file. The catchup action in init.lua
-- lists them. The catchup_watch action starts this script with its arguments. Don't run
-- it by hand because catchup wouldn't see its state.
--
-- state     path of the state file (required)
-- own       this session was made for the watcher and can close with it
-- shortcut  key that runs catchup (shown in notifications)
-- interval  minimum seconds between checks of one repo (default 600)
-- away      seconds without keyboard or mouse input that count as away (default 600)
-- tick      seconds between housekeeping passes (default 30) for the smoke test

local INTERVAL = rex.args.interval or 600
local AWAY = rex.args.away or 600
local TICK = rex.args.tick or 30

-- Never let git or ssh stop to ask for credentials.
local GIT_ENV = {
  GIT_TERMINAL_PROMPT = "0",
  -- Don't open a window for them either. You didn't ask for this check.
  GIT_ASKPASS = "", -- none, and git's message is clearer than with one that fails
  SSH_ASKPASS = "",
  GCM_INTERACTIVE = "never",
  LANGUAGE = "en", -- check reads git's messages
  -- Don't take index.lock just to read status; an agent may be using git here.
  GIT_OPTIONAL_LOCKS = "0",
  -- Don't fetch a commit in a partial clone just to look it up.
  GIT_NO_LAZY_FETCH = "1",
}

local STATE = assert(rex.args.state, "state is required. Start this with: rex do catchup_watch")
local STATE_DIR = STATE:match("^(.*)/")
local SCRIPT = debug.getinfo(1, "S").source:gsub("^@", "")
local shared = dofile(SCRIPT:match("^(.*)/") .. "/shared.lua")
local tab = dofile(SCRIPT:match("^(.*)/") .. "/tab.lua")
local SAFE, TERMINAL, cause = shared.SAFE, shared.TERMINAL, shared.cause

-- The shortcut in macOS symbols such as ⌥⌘P for alt+cmd+p. Named keys such as enter
-- stay as they are.
local SYMBOLS = { ctrl = "⌃", alt = "⌥", opt = "⌥", shift = "⇧", cmd = "⌘" }
local SHORTCUT = rex.args.shortcut and rex.args.shortcut:gsub("(%a+)%+", function(key)
  return SYMBOLS[key]
end):gsub("^([^%a]*%a)$", string.upper)

local dirs = {}    -- directory -> { common, root, name, at } (common is nil outside a repo)
local repos = {}   -- git common dir -> { checked, retry_at, fails, failed, alerted, pending, behind }
local working = {} -- block ID -> session ID of blocks with a working agent
local away = false -- hold alerts because nobody is at the keyboard

-- Remove control characters. Names and commit messages are untrusted.
local function clean(text) return (text:gsub("%c", " "):gsub("\194[\128-\159]", " ")) end

-- Start git. Returns a function that waits for it and returns its output. That function
-- returns nil and the reason if git failed.
local function start(dir, ...)
  local env = (...) == "ls-remote" and shared.network_env(dir, GIT_ENV, 10) or GIT_ENV
  local h = rex.exec.start({ "git", "-c", SAFE, "-C", dir, ... }, { env = env, timeout = 20 })
  return function()
    local r = h and h:wait()
    if r and r.ok then return (r.stdout:gsub("\n$", "")) end -- a path can end in a space
    return nil, r and r.stderr or "git did not run"
  end
end
local function git(dir, ...) return start(dir, ...)() end
local function ask(co) return start(co.root, "ls-remote", "--symref", "origin", "HEAD") end

-- Ask Rex for a native notification with OSC 777. Rex shows it only when this
-- script's own tab isn't on screen. osascript isn't used because macOS silently
-- drops its banners unless Script Editor has notification permission.
local function notify(title, text)
  -- Commit messages are untrusted: strip control characters so they can't end
  -- the sequence early and start another. Semicolons separate the fields.
  title = title:gsub("%c", " "):gsub(";", ",")
  text = text:gsub("%c", " ")
  io.write("\27]777;notify;", title, ";", text, "\7")
  io.flush()
end

-- Look up the checkout of a directory. Worktrees of one clone share a common dir and
-- one entry in repos. Submodules are skipped because they belong at the commit that
-- their parent pins.
local function checkout_for(dir)
  local hit = dirs[dir]
  if not hit or os.time() - hit.at >= 60 then
    hit = { at = os.time() }
    local out = git(dir, "rev-parse", "--path-format=absolute", "--git-common-dir",
      "--show-toplevel", "--show-superproject-working-tree")
    local common, root = (out or ""):match("^([^\n]+)\n([^\n]+)$")
    if common then hit.common, hit.root, hit.name = common, root, root:match("([^/]+)$") end
    dirs[dir] = hit
  end
  return hit.common and hit
end

-- Cut text to a number of UTF-8 characters. Rex 1.0.1 has no utf8 library here although
-- its docs list one.
local function shorten(text, limit)
  local chars = {}
  for char in text:gmatch("[%z\1-\127\192-\255][\128-\191]*") do
    if #chars == limit then return table.concat(chars, "", 1, limit - 1) .. "…" end
    chars[#chars + 1] = char
  end
  return text
end

local function exists(path)
  local file = io.open(path)
  if file then file:close() end
  return file ~= nil
end

-- Check if you have a commit in HEAD, the local default branch, or a branch that a
-- worktree is on. A checkout on the default branch must have the commit itself. The
-- first two commands both fail and return nil if the commit isn't in the clone. git also
-- lists the worktree of a branch after its folder is deleted.
local function has_commit(co, sha, branch)
  local list = git(co.root, "for-each-ref", "--format=%(refname) %(worktreepath)", "--contains", sha, "refs/heads") or ""
  local have = false
  for ref, tree in list:gmatch("(%S+) ([^\n]*)") do
    have = have or ref == "refs/heads/" .. branch or tree ~= "" and exists(tree)
  end
  if not have and not git(co.root, "merge-base", "--is-ancestor", sha, "HEAD") then return false end
  local without = git(co.root, "for-each-ref", "--format=%(worktreepath)", "--no-contains", sha, "refs/heads/" .. branch)
  -- git also lists the directory of a bare repo. It has no files.
  return without == nil or without == "" or git(without, "rev-parse", "--is-inside-work-tree") ~= "true"
end

-- Find the checkout to pull in. Returns its root and name. Returns nil if there are
-- none left. The order is: the worktree on the branch / the clone's own checkout / the
-- one given / any other. This asks the shared git directory in common because an
-- agent's worktree can be deleted at any time. git can list a directory that isn't a
-- checkout or that now belongs to another repo. Check each one.
local function home(common, co, branch)
  local function ask(...) return git("/", "--git-dir=" .. common, ...) or "" end
  local trees = {}
  for root in ("\n" .. ask("worktree", "list", "--porcelain")):gmatch("\nworktree ([^\n]+)") do trees[#trees + 1] = root end
  local on_branch = ask("for-each-ref", "--format=%(worktreepath)", "refs/heads/" .. branch)
  for _, root in ipairs { on_branch, trees[1] or "", co.root, unpack(trees) } do
    if root ~= "" and git(root, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir")
      == root .. "\n" .. common then return root, root:match("([^/]+)$") end
  end
end

local function github(co) return shared.slug(git(co.root, "remote", "get-url", "origin") or "") end

local function web_page(co)
  local slug = github(co)
  return slug and slug:find("^[%w._-]+/[%w._-]+$") and "https://github.com/" .. slug or nil
end

-- The commit to compare with. It is HEAD if there's no local default branch.
local function local_tip(co, branch)
  return git(co.root, "rev-parse", "--quiet", "--verify", "refs/heads/" .. branch) or git(co.root, "rev-parse", "--quiet", "--verify", "HEAD")
end

-- The people behind some commits. names has their authors with the latest first.
local function people(names)
  local seen, list = {}, {}
  for _, name in ipairs(names) do
    name = name:gsub("%c", " "):gsub("%[bot%]$", ""):match("^%s*(.-)%s*$")
    if name ~= "" and not seen[name] then
      seen[name] = true
      list[#list + 1] = name
    end
  end
  if #list < 2 then return list[1] and shorten(list[1], 30) end
  local function first(name) return shorten(name:match("^%S+"), 20) end
  return first(list[1]) .. " and " .. (#list == 2 and first(list[2]) or #list - 1 .. " others")
end

-- Look up the new commits. Returns their number, their latest subjects, the names of the
-- authors in one text, the commit to compare with, the author of each subject, and the
-- local commit that this counted from. Unknown values are nil and unknown lists are empty.
local function new_commits(co, branch, sha)
  -- Count from the commit that local and remote share. catchup does the same. A count
  -- from origin/<branch> would miss commits that were fetched but not pulled.
  local tip = local_tip(co, branch)
  local base = tip and (git(co.root, "merge-base", tip, sha) or git(co.root, "merge-base", tip, "refs/remotes/origin/" .. branch))
  local count
  local names, subjects, authors = {}, {}, {}
  -- Each commit has two lines with its author and its subject. The latest is first.
  local function add(lines)
    for name, subject in lines:gmatch("([^\n]*)\n([^\n]*)\n") do
      names[#names + 1] = name
      if #subjects < 50 and subject ~= "" then
        subjects[#subjects + 1], authors[#subjects + 1] = clean(subject), clean(name):gsub("%[bot%]$", "")
      end
    end
  end
  if git(co.root, "cat-file", "-e", sha .. "^{commit}") then
    local log = tip and git(co.root, "log", "--no-show-signature", "--format=%an%n%s", tip .. ".." .. sha)
    if log then
      add(log .. "\n")
      count = #names
    else
      subjects[1] = git(co.root, "log", "-1", "--no-show-signature", "--format=%s", sha)
      subjects[1] = subjects[1] and clean(subjects[1])
    end
  elseif tip then
    local slug = github(co)
    -- GitHub doesn't know the local commit if you haven't pushed it. The shared one can
    -- be older.
    for _, from in ipairs(slug and { tip, base ~= tip and base or nil } or {}) do
      local r = rex.exec({
        "gh", "api", ("repos/%s/compare/%s...%s"):format(slug, from, sha),
        -- The count comes first. The rest is for add. The answer only has the first
        -- commits if there are many.
        "--jq", 'if .ahead_by == (.commits | length) then . else .commits = [] end | .ahead_by, '
          .. '(.commits | reverse | .[].commit | (.author.name // ""), (.message | split("\\n")[0] // ""))',
      }, { timeout = 15 })
      if r and r.ok then
        local rest
        count, rest = r.stdout:match("^(%d+)\n(.*)$")
        add(rest or "")
        base = from
        break
      end
    end
  end
  return tonumber(count), subjects, people(names), base, authors, tip
end

-- What prevents a pull. An example is "you have local commits". Returns nil if nothing
-- does.
local function obstacle(b)
  local current = git(b.root, "symbolic-ref", "-q", "HEAD")
  if current ~= "refs/heads/" .. b.branch then
    return clean("you're on " .. (current and current:gsub("^refs/heads/", "") or "a detached HEAD"))
  elseif git(b.root, "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=all") ~= "" then
    return "you have uncommitted changes"
  elseif (git(b.root, "rev-list", "--count", b.sha .. "..HEAD")
    or git(b.root, "rev-list", "--count", "refs/remotes/origin/" .. b.branch .. "..HEAD") or "0") ~= "0" then
    return "you have local commits"
  end
end

local function news(b)
  if not b.count then return clean("new commits on " .. b.branch) end
  local commits = b.count == 1 and "commit" or "commits"
  return clean(b.who and ("%s pushed %s %s"):format(b.who, b.count, commits)
    or ("%s new %s on %s"):format(b.count, commits, b.branch))
end

local function roots()
  local list = {}
  for _, repo in pairs(repos) do
    if repo.seen then list[#list + 1] = (repo.behind or repo.co).root end
  end
  table.sort(list)
  return list
end
local batch = {} -- the repos in the current check, for names that can be told apart
local function name_of(root)
  local list = roots()
  for _, co in ipairs(batch) do list[#list + 1] = co.root end
  return clean(shared.name(root, list))
end

local function announce(b, blocked)
  local text = { b.subjects[1] and shorten(b.subjects[1], 60) }
  text[#text + 1] = SHORTCUT and SHORTCUT .. (blocked and " to catch up" or " to pull") or blocked
  -- Put names first because macOS cuts off a long title.
  notify(name_of(b.root) .. ": " .. news(b), table.concat(text, " · "))
end

local pid, window_id, saved, labeled
local last_tick = os.time()
local problem -- what's wrong with the watcher itself, for the tab
local changes -- the pane that shows a repo's changes
local leftover -- the one that the last watcher had open
local showing -- the repo in that pane
local ready = false -- whether the first checks are done
local without_origin -- the name of a repo that can't be checked
local alerted_before = {} -- git common dir -> the commit that the last watcher notified about
local own_session = rex.session_id -- the one that was made for the watcher
local has_keys = false
-- The shortcut needs this because it runs without your shell's environment.
local ENV = { PATH = os.getenv("PATH"), SSH_AUTH_SOCK = os.getenv("SSH_AUTH_SOCK") }

-- The process ID of another watcher that has the state file or nil. Then come the text of
-- the file and the state in it if it's valid.
local function other_watcher()
  local state, text, other = shared.read_state(STATE, SCRIPT)
  return other ~= pid and other or nil, text, state
end

-- Stop because another watcher is running. Two would send every banner twice. This also
-- closes a pane that was made for this watcher.
local function give_way(other)
  print("Already running as process " .. other .. ".")
  if rex.args.own then shared.close(rex.session_id, rex.block_id, own_session) end
  rex.stop(1)
end

local ORDER = { behind = 1, failed = 2, ok = 3 }
local function show()
  local list = {}
  for common, repo in pairs(repos) do
    local b, failed = repo.behind, repo.failed
    if repo.seen then
      local root = (b or repo.co).root
      local row = { key = common, root = root, name = name_of(root), web = repo.web or nil,
        state = b and "behind" or failed and "failed" or "ok", at = repo.at, why = failed and failed.why,
        missing_from = not b and repo.elsewhere and repo.latest and clean(repo.latest.branch) or nil }
      if b then
        row.count, row.news, row.subjects, row.authors = b.count, news(b), b.subjects, b.authors
        row.hint = repo.blocked and repo.blocked:gsub("^%l", string.upper)
        row.changes = (b.base or b.tip) ~= nil
        row.compare = repo.web and b.base and repo.web .. "/compare/" .. b.base .. "..." .. b.sha
      end
      list[#list + 1] = row
    end
  end
  table.sort(list, function(a, b)
    if a.state ~= b.state then return ORDER[a.state] < ORDER[b.state] end
    if a.name ~= b.name then return a.name < b.name end
    return a.key < b.key
  end)
  tab.show { repos = list, problem = problem, checking = not ready,
    without_origin = without_origin and clean(without_origin) }
end

-- Save and show the repos that are behind. The tab's label has the counts and the time.
-- The watcher isn't running if the time stops.
local saved_key -- the selected repo in the saved state
local function publish()
  if window_id then show() end -- not before the first lines are printed
  local behind, failed = {}, 0
  for _, repo in pairs(repos) do
    if repo.behind then behind[#behind + 1] = repo.behind end
    if repo.failed then failed = failed + 1 end
  end
  table.sort(behind, function(a, b) return a.name < b.name end)
  local chosen = repos[tab.selected() or ""]
  -- Only a pane that was made for this can be closed. The same is true for using its
  -- session again.
  local own = rex.args.own
  local known = roots()
  local alerted = {}
  for common, sha in pairs(alerted_before) do alerted[#alerted + 1] = { common = common, sha = sha } end
  for common, repo in pairs(repos) do
    if repo.alerted and not repo.unsure then alerted[#alerted + 1] = { common = common, sha = repo.alerted } end
  end
  table.sort(alerted, function(a, b) return a.common .. a.sha < b.common .. b.sha end)
  local text = rex.json.encode({ pid = pid, alerted = alerted, env = ENV, repos = behind, roots = known, failed = failed, ready = ready, keys = has_keys,
    session = own and own_session or nil, block = own and rex.block_id or nil, changes = own and (changes or leftover) or nil,
    changes_root = own and changes and showing.root or nil,
    selected = chosen and (chosen.behind or chosen.co).root or nil })
  if text ~= saved then
    -- Rename into place so that catchup never reads half a file.
    local temporary = STATE .. "." .. pid .. ".tmp" -- another watcher can be starting too
    local file, err = io.open(temporary, "w")
    local ok = file
    if file then
      ok, err = file:write(text)
      local closed, close_err = file:close()
      if ok and not closed then ok, err = nil, close_err end
      if ok then ok, err = os.rename(temporary, STATE) end
      if not ok then os.remove(temporary) end
    end
    -- The next tick tries again if that failed.
    if ok then
      saved, saved_key = text, tab.selected()
    else
      saved = nil
      tab.restore(saved_key) -- the shortcut uses the saved one
    end
    local now = not ok and clean("Can't save the list: " .. tostring(err)) or nil
    if now ~= problem then
      problem = now
      if window_id then show() end
    end
  end
  local parts = {}
  if #behind > 0 then parts[1] = #behind .. (#behind == 1 and " repo" or " repos") .. " behind" end
  if failed > 0 then
    parts[#parts + 1] = failed .. (#behind > 0 and "" or failed == 1 and " repo" or " repos") .. " not checked"
  end
  local label = (#parts > 0 and table.concat(parts, ", ") or not ready and "checking…"
    or #known == 0 and "no repos yet" or "all clear") .. " · " .. os.date("%H:%M")
  if window_id and label ~= labeled then
    rex.session.set_window_label { session_id = rex.session_id, window_id = window_id, label = label }
    labeled = label
  end
end

local function is_due(co, now)
  local repo = repos[co.common]
  return not repo or now - repo.checked >= INTERVAL and now >= repo.retry_at
end

local function origin_ref(co, branch)
  return git("/", "--git-dir=" .. co.common, "rev-parse", "--quiet", "--verify", "refs/remotes/origin/" .. branch)
end

-- You have the remote's latest commit. Your checkout can still be without it.
local function caught_up(co, repo, sha)
  repo.behind, repo.pending = nil, nil
  repo.elsewhere = not git(co.root, "merge-base", "--is-ancestor", sha, "HEAD")
end

-- Find out if a repo is behind the remote's latest commit. Sets repo.behind.
local function compare(co, repo, sha, branch)
  if has_commit(co, sha, branch) then return caught_up(co, repo, sha) end
  local b = repo.behind
  if not b or b.sha ~= sha or b.branch ~= branch or b.again then
    local count, subjects, who, base, authors, tip = new_commits(co, branch, sha)
    local root, name = home(co.common, co, branch)
    if not root then return end
    -- Asking GitHub takes time. You can have pulled since.
    if has_commit(co, sha, branch) then return caught_up(co, repo, sha) end
    repo.behind = { common = co.common, root = root, name = name, branch = branch, sha = sha, count = count,
      subjects = subjects, authors = authors, who = who, base = base, tip = tip,
      told = repo.alerted == sha and not repo.unsure or nil }
  end
  repo.blocked = obstacle(repo.behind)
end

-- Show a notification about new commits once.
local function tell(repo)
  local b = repo.behind
  if not b then return end
  if repo.alerted == b.sha then
    if not repo.unsure then repo.pending, b.told = nil, true end
  elseif away then
    repo.pending = true -- nobody would see it now, and the sweep on return checks this again
  else
    announce(b, repo.blocked)
    repo.alerted, repo.unsure, repo.pending, b.told = b.sha, nil, nil, true
  end
end

-- Check a repo. Returns true if the remote answered. Returns false if it couldn't be
-- reached. Returns nil if this wasn't the time to ask. answer is the result of an
-- earlier call to ask.
local function check(co, answer)
  local now = os.time()
  if not is_due(co, now) then return nil end
  local repo = repos[co.common] or { checked = 0, retry_at = 0, alerted = alerted_before[co.common] }
  repos[co.common], alerted_before[co.common] = repo, nil
  if not git(co.root, "remote", "get-url", "origin") then
    -- Don't count this if the checkout was deleted. The repo can have others.
    if git(co.root, "rev-parse", "--git-dir") then
      repo.checked, repo.failed, repo.behind, repo.pending, repo.seen, repo.latest = now, nil, nil, nil, nil, nil
      without_origin = co.root:match("[^/]*$")
      publish()
    end
    return nil
  end

  local out, err = (answer or ask(co))()
  -- This holds up the ticks but the Mac wasn't asleep. The limit is the timeout of ask.
  last_tick = last_tick + math.min(os.time() - now, 20)
  repo.seen, repo.co, repo.at, repo.web = true, co, os.date("%H:%M"), web_page(co)
  local branch = out and out:match("ref: refs/heads/(%S+)%s+HEAD")
  -- Match at the start of a line because a branch name can end in hex digits.
  local sha = out and ("\n" .. out):match("\n(%x+)%s+HEAD")
  -- A repo without any branches is empty. That's fine.
  if out and not branch then
    local heads, why = git(co.root, "ls-remote", "--heads", "origin")
    if not heads then out, err = nil, why
    elseif sha or heads ~= "" then out, err = nil, "origin has no default branch" end
  end
  if not out then
    if err == "" then err = "timed out" end
    repo.fails = (repo.fails or 0) + 1
    repo.retry_at = os.time() + shared.retry_wait(repo.fails, INTERVAL)
    repo.failed = { co = co, why = clean(cause(err) or err) }
    publish()
    return not (err:find("resolve host", 1, true) or err:find("timed out", 1, true)
      or err:find("unreachable", 1, true) or err:find("Can't assign requested address", 1, true))
  end
  repo.checked, repo.failed, repo.fails, repo.ask_again = now, nil, nil, nil
  if not sha then -- it's empty now
    repo.behind, repo.pending, repo.latest = nil, nil, nil
    publish()
    return true
  end

  -- The same commit is news again if the remote went back in between.
  if repo.alerted ~= sha then
    local b = repo.behind
    -- A prompt for an old commit can end late.
    repo.alerted, repo.unsure = b and b.sha == sha and b.told and sha or nil, nil
  end
  -- Keep the ref from before the question. update then sees a fetch that ran meanwhile.
  local before = repo.latest and repo.latest.branch == branch and repo.latest
  repo.latest = { sha = sha, branch = branch, ref = before and before.ref or origin_ref(co, branch) }
  compare(co, repo, sha, branch)
  if repo.behind then repo.behind.ref = repo.latest.ref end
  publish()
  tell(repo)
  publish()
  return true
end

-- Take a repo off the list because it has no checkout left. Keep it if git can't tell.
local function drop(common, repo)
  repo.refs = nil
  if not git("/", "--git-dir=" .. common, "worktree", "list") then return end
  repo.seen, repo.failed, repo.behind, repo.pending, repo.latest = nil, nil, nil, nil, nil
end

-- Find a checkout to check a repo in. Use another one if the given one was deleted.
-- This happens to the worktrees of agents. Take the repo off the list if there are none
-- left.
local function checkout_in(common, repo, co)
  if git(co.root, "rev-parse", "--path-format=absolute", "--git-common-dir") == common then return co end
  local root, name = home(common, co, "")
  if root then
    repo.co = { common = common, root = root, name = name }
    return repo.co
  end
  drop(common, repo)
end

-- Check several repos and pass each result to note. This asks up to 8 remotes at the
-- same time. Remotes that failed before come last so that dead ones don't hold up the
-- others.
local function check_all(list, note)
  local due, failed, rest, seen = {}, {}, {}, {}
  batch = list
  for _, co in ipairs(list) do
    local repo = repos[co.common]
    local to = seen[co.common] and rest or is_due(co, os.time()) and (repo and repo.failed and failed or due)
    if to then to[#to + 1] = co end
    seen[co.common] = true
  end
  for _, co in ipairs(failed) do due[#due + 1] = co end
  for i = 1, #due, 8 do
    local answers = {}
    for n = i, math.min(i + 7, #due) do answers[n] = ask(due[n]) end
    for n = i, math.min(i + 7, #due) do note(due[n], check(due[n], answers[n])) end
  end
  for _, co in ipairs(rest) do note(co, check(co)) end
  batch = {}
end

local function checkout_of(session_id, block_id, owner)
  local dir = shared.block_dir(session_id, block_id, owner)
  return dir and checkout_for(dir)
end

local function check_block(session_id, block_id, owner)
  local co = checkout_of(session_id, block_id, owner)
  if co then check(co) end
end

-- Returns whether an agent works in a terminal and the process that reported it.
local function is_working(session_id, block_id)
  local s = rex.call(TERMINAL .. ".program_status", {
    session_id = session_id, block_id = block_id, args = {},
  })
  for _, record in ipairs(s and s.records or {}) do
    if record.state == "working" then return true, record.owner end
  end
  return false
end

local function each_terminal(session_id, active_only, fn)
  local view = rex.session.view { session_id = session_id }
  for _, window in ipairs(view and view.windows or {}) do
    if not active_only or window.window_id == view.active_window_id then
      for _, layer in ipairs(window.layers or {}) do
        for _, block in ipairs(layer.blocks or {}) do
          if block.creator_name == TERMINAL then fn(session_id, block.block_id) end
        end
      end
    end
  end
end

-- Update what's known about a repo without asking the remote. Drop it if it was pulled
-- or deleted. Follow the branch if another worktree has it now. This runs often for every
-- repo. Most of it only runs after a branch or HEAD changed. git status can be slow in a
-- big repo. blocked says whether to run it anyway.
local function update(common, repo, blocked)
  local b, latest = repo.behind, repo.latest
  if not latest then return end
  local refs = git("/", "--git-dir=" .. common, "for-each-ref", "--format=%(refname) %(objectname) %(worktreepath)",
    "refs/heads", "refs/remotes/origin/" .. latest.branch)
  local here = git((b or repo.co).root, "rev-parse", "--path-format=absolute", "--git-common-dir", "HEAD")
  local there = here and here:sub(1, #common + 1) == common .. "\n"
  local now = refs and there and refs .. "\n" .. here or nil
  if now and now == repo.refs then
    if b and blocked then repo.blocked = obstacle(b) end
    return
  end
  repo.refs = now
  if not b and not there and not checkout_in(common, repo, repo.co) then return end

  -- A fetch after the last check can bring newer commits. The shortcut fetches too.
  local co = b or repo.co
  local fetched = refs and origin_ref(co, latest.branch)
  local newer = fetched and fetched ~= latest.ref and fetched ~= latest.sha
  if fetched then latest.ref = fetched end
  if newer and not git("/", "--git-dir=" .. common, "merge-base", "--is-ancestor", latest.sha, fetched) then
    newer, repo.ask_again = false, true -- a slow fetch can bring an older commit
  end
  if newer then latest.sha = fetched end
  if newer or not b then
    -- You can also go back to an old commit or branch.
    compare(co, repo, latest.sha, latest.branch)
    -- You had these commits before. They aren't news.
    if repo.behind and not newer then repo.alerted, repo.unsure, repo.behind.told = latest.sha, nil, true end
    tell(repo)
    b = repo.behind
  end
  if not b then return end
  b.ref = latest.ref
  local root, name = home(common, b, b.branch)
  if not root then return drop(common, repo) end
  b.root, b.name = root, name
  if has_commit(b, b.sha, b.branch) then return caught_up(repo.co, repo, b.sha) end
  repo.blocked = obstacle(b)
  -- You can have pulled a part of the commits by hand. A fetch can bring the details that
  -- were missing.
  local tip = local_tip(b, b.branch)
  local unknown = not b.count or #b.subjects == 0
  if tip and (tip ~= b.tip or unknown and git(b.root, "cat-file", "-e", b.sha .. "^{commit}")) then
    local subject, author = b.subjects[1], b.authors[1]
    b.count, b.subjects, b.who, b.base, b.authors, b.tip = new_commits(b, b.branch, b.sha)
    if #b.subjects == 0 then b.subjects, b.authors = { subject }, { author } end -- it's still the latest one
  end
end

-- Check the active tab of every session and the repos that got new commits while you
-- were away. Each check resets its repo's time so that several panes in one repo share
-- a check. Later ticks try again up to 10 times if nothing can be reached. This can
-- happen just after waking. One dead remote doesn't count.
local sweeps_left = 0
local function sweep()
  local reached, failed, list = false, false, {}
  for common, repo in pairs(repos) do
    update(common, repo) -- the worktree it was found in can be gone by now
    if repo.pending or repo.behind and repo.unsure then
      local b = repo.behind
      list[#list + 1] = { common = common, root = b.root, name = b.name }
    end
  end
  for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
    each_terminal(s.session_id, true, function(...) list[#list + 1] = checkout_of(...) or nil end)
  end
  for _, co in ipairs(list) do
    local repo = repos[co.common]
    if repo then repo.retry_at, repo.fails = 0, nil end
  end
  check_all(list, function(_, result)
    reached, failed = reached or result == true, failed or result == false
  end)
  sweeps_left = failed and not reached and sweeps_left - 1 or 0
end

local function start_sweep()
  for _, repo in pairs(repos) do repo.checked = 0 end -- whenever they were checked
  sweeps_left = 10
  sweep()
end

local function idle_seconds()
  local r = rex.exec({ "ioreg", "-c", "IOHIDSystem", "-d", "4" }, { timeout = 5 })
  local ns = r and r.stdout:match('"HIDIdleTime" = (%d+)')
  return ns and tonumber(ns) / 1e9 or 0
end

away = idle_seconds() >= AWAY -- as after a restart while nobody is there

local function on_activity(ctx) check_block(ctx.session_id, ctx.block_id) end

rex.on("terminal.pwd_changed", on_activity)
-- Rex samples the foreground process. Very fast commands such as ls don't fire this.
rex.on("terminal.process_changed", on_activity)
rex.on("terminal.program_status_changed", function(ctx, ev)
  if ev.record and ev.record.state == "working" then
    working[ctx.block_id] = ctx.session_id
    check_block(ctx.session_id, ctx.block_id, ev.record.owner)
  end
end)
rex.on("terminal.size_changed", function(ctx, ev)
  if ctx.block_id == rex.block_id then tab.resize(ev.columns, ev.rows) end
end)

local function update_all(blocked)
  for common, repo in pairs(repos) do
    if exists(common .. "/HEAD") then update(common, repo, blocked) else repos[common] = nil end
  end
end

rex.on("active_window_changed", function(ctx)
  each_terminal(ctx.session_id, true, check_block)
  -- You can be looking at this tab now.
  if ctx.session_id == rex.session_id then
    update_all(true)
    publish()
  end
end)

-- What the keys in this tab do. Each gets the key of a repo.
local keys = { selected = publish }

local catching = {} -- the repos that it runs for
function keys.catch_up(common)
  local repo = repos[common]
  if not repo then return end
  local root = (repo.behind or repo.co).root
  -- Another repo can be in the folder of a deleted worktree.
  if git(root, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir") ~= root .. "\n" .. common then
    update(common, repo, true)
    return publish()
  end
  local doing = "Catching up " .. name_of(root) .. "…"
  tab.say(doing)
  if catching[common] then return end
  -- This waits for your answer. Let it outlive the watcher.
  local ran, err = rex.exec.start({ rex.args.rex or "rex", "do", "catchup", "--json", "-b", rex.block_id, "dir=" .. root },
    { detach = true })
  if not ran then return tab.say(clean("Couldn't run rex: " .. tostring(err))) end
  catching[common] = true
  local timer
  timer = rex.every(1, function()
    local r = ran:wait(0)
    if not r then return end
    timer:cancel()
    catching[common] = nil
    local text = r.ok and rex.json.decode(r.stdout) or not r.ok and (cause(r.stderr) or "Couldn't catch up")
    tab.say(type(text) == "string" and text ~= "canceled" and clean(text) or nil)
    update(common, repo, true)
    publish()
  end)
end

-- Open the commits and their diff in a pane next to this one. This can fetch them first
-- like the shortcut does.
function keys.changes(common)
  local b = repos[common] and repos[common].behind
  local from = b and (b.tip or b.base)
  if not from then return end
  if changes then rex.call("block.close", { session_id = rex.session_id, block_id = changes }) end
  -- rex.call would keep the pane at its first size because this script stays connected.
  -- rex split lets your app set the size.
  local r = rex.exec({ rex.args.rex or "rex", "split", "--split=below", "--json", "-s", rex.session_id,
    "-b", rex.block_id, "--label", name_of(b.root), "--", "/bin/sh", "-c", [[
      if ! GIT_NO_LAZY_FETCH=1 git -c "$1" -C "$2" cat-file -e "$5^{commit}" 2>/dev/null; then
        echo "Fetching…"
        git -c "$1" -C "$2" fetch --quiet --refmap= --no-recurse-submodules --no-write-fetch-head origin "+refs/heads/$3:refs/remotes/origin/$3" ||
          { echo "Press Return to close."; read -r _; exit; }
      fi
      # --cc shows how a merge resolved its conflicts. Stay open if all of it fits on the
      # screen.
      pager=$(git -c "$1" -C "$2" var GIT_PAGER)
      [ "$(git -c "$1" -C "$2" config --type=bool pager.log 2>/dev/null)" != false ] || pager=cat
      sleep 0.3 & quick=$!
      LESS="${LESS:--R} -+F" git -c "$1" -C "$2" log --stat --patch --cc "$4..$5"
      # Your pager can be one that doesn't wait.
      if [ "${pager:-cat}" = cat ] || kill -0 $quick 2>/dev/null; then echo "Press Return to close."; read -r _; fi
    ]], "catchup", SAFE, b.root, b.branch, from, b.sha }, { timeout = 10 })
  local made = r and r.ok and rex.json.decode(r.stdout)
  changes, showing = made and made.block_ids and made.block_ids[1], b
  tab.say(not changes and clean("Couldn't open the changes: " .. (r and cause(r.stderr) or "rex didn't run")) or nil)
  publish()
end

-- Open a page in the browser of the Mac or phone that you're using. Use this Mac's
-- browser if that fails.
function keys.open(url)
  local r = rex.exec({ rex.args.rex or "rex", "open", url }, { timeout = 5 })
  if not (r and r.ok) then rex.exec({ "open", url }, { timeout = 5 }) end
end

function keys.check()
  tab.say("Checking…")
  dirs = {} -- one can be a repo by now
  local list = {}
  for common, repo in pairs(repos) do
    repo.checked, repo.retry_at, repo.fails = 0, 0, nil
    local b = repo.behind
    if b and (not b.count or #b.subjects == 0) then b.again = true end -- look up the details again
    local co = b and { common = common, root = b.root, name = b.name } or repo.co
    list[#list + 1] = co and checkout_in(common, repo, co) or nil
  end
  start_sweep() -- finds repos that aren't in the list yet
  check_all(list, function() end)
  update_all()
  publish()
  tab.say()
end

-- Keep the list right between checks. Only failed checks are repeated so that the label
-- doesn't keep showing a remote that is back. check_all skips those that must still wait.
-- You can pull from your phone while you're away from the Mac.
local function refresh()
  local again = {}
  update_all()
  if away then return end
  for common, repo in pairs(repos) do
    local failed = repo.failed
    local co = failed and checkout_in(common, repo, failed.co)
    if co then
      failed.co = co
      again[#again + 1] = co
    end
    if repo.ask_again and repo.co then
      repo.checked = 0
      again[#again + 1] = repo.co
    end
  end
  check_all(again, function() end)
end

local function forget_old_dirs()
  for dir, hit in pairs(dirs) do
    if os.time() - hit.at >= 60 then dirs[dir] = nil end
  end
end

local function check_working()
  local list = {}
  for block_id, session_id in pairs(working) do
    local yes, owner = is_working(session_id, block_id)
    if yes then
      list[#list + 1] = checkout_of(session_id, block_id, owner) or nil
    else
      working[block_id] = nil
    end
  end
  check_all(list, function() end)
end

rex.every(TICK, function()
  local other, text = other_watcher()
  if other then give_way(other) end
  if not text then saved = nil end -- write it again if it's gone or broken
  local now, idle = os.time(), idle_seconds()
  -- A long gap between ticks means the Mac was asleep.
  if now - last_tick > AWAY + TICK then away = true end
  last_tick = now
  if idle >= AWAY then
    away = true
  elseif away then
    away = false
    start_sweep()
  elseif sweeps_left > 0 then
    sweep()
  end
  forget_old_dirs()
  refresh()
  publish()
  -- Keep checking during long agent turns. The interval still applies.
  check_working()
end)

-- The shortcut leaves this file with a commit that it shows you. The tab is then right at
-- once and you don't get a notification about it. The first line is "asking" before a prompt
-- opens. It is "seen" or "unseen" after that. repo.unsure is a commit that only counts as
-- seen because of an open prompt. It isn't saved. It expires because the second message can
-- get lost.
local function take_back(common, repo)
  local sha = repo.unsure.sha
  repo.unsure = nil
  if repo.alerted ~= sha then return end
  repo.alerted = nil
  update(common, repo) -- you can have pulled while the prompt was open
  if repo.behind and repo.behind.sha == sha then tell(repo) end
end

local function read_message()
  local file = io.open(STATE .. ".saw")
  if not file then return end
  local what, sha, common = file:read("*l", "*l", "*a")
  file:close()
  os.remove(STATE .. ".saw")
  local repo = repos[common]
  if repo then
    local b = repo.behind
    if b and b.sha == sha and b.told then repo.alerted = sha end -- a late answer replaced it
    if what == "seen" then
      repo.alerted, repo.unsure = sha, nil
    elseif what == "asking" and repo.alerted ~= sha then
      repo.alerted, repo.unsure = sha, { sha = sha, ends = os.time() + 330 } -- Rex closes it after 300
    elseif what == "unseen" and repo.unsure and repo.unsure.sha == sha then
      take_back(common, repo)
    end
    if repo.behind and repo.behind.sha == sha then tell(repo) end
    if repo.failed and what == "seen" then -- origin just answered the shortcut
      repo.checked, repo.retry_at = 0, 0
      check(repo.co)
    end
  end
  update_all()
  publish()
end

rex.every(1, function()
  read_message() -- the answer can be there since before the Mac went to sleep
  for common, repo in pairs(repos) do
    if repo.unsure and os.time() >= repo.unsure.ends then
      take_back(common, repo)
      publish()
    end
  end
end)

-- Read back the repos that were behind when the last watcher stopped.
local session_before
local function remember(state)
  local list = state and state.repos
  session_before = state and state.session
  -- Rex restarted if this is the same pane. You can have moved it to a session of yours
  -- before that.
  if state and state.block == rex.block_id then own_session = session_before end
  for _, told in ipairs(state and type(state.alerted) == "table" and state.alerted or {}) do
    if type(told) == "table" and type(told.common) == "string" and exists(told.common .. "/HEAD") then
      alerted_before[told.common] = told.sha
    end
  end
  -- Only close it in the watcher's own session. You can be working in the pane elsewhere.
  leftover = state and type(state.changes) == "string" and state.session == rex.session_id and state.changes or nil
  for _, b in ipairs(type(list) == "table" and list or {}) do
    if shared.is_repo(b) then
      repos[b.common] = { checked = 0, retry_at = 0, seen = true, web = web_page(b),
        co = { common = b.common, root = b.root, name = b.name },
        latest = { sha = b.sha, branch = b.branch, ref = b.ref },
        behind = b, alerted = b.told and b.sha or nil, pending = not b.told or nil }
      alerted_before[b.common] = nil
    end
  end
end

rex.exec { "mkdir", "-p", STATE_DIR }
pid = tonumber(rex.exec({ "/bin/sh", "-c", "echo $PPID" }).stdout)
-- Two watchers that start together can both find nobody here. Both then save their own
-- process ID. The one that saved last stays.
for _, wait in ipairs { 0, 0.5 } do
  rex.sleep(wait)
  local other, _, state = other_watcher()
  if other then give_way(other) end
  if wait == 0 then remember(state) end
  publish()
end

-- Find agents that were already working and check what's on screen. This waits for a
-- timer because the script can't read other sessions until its top level has finished.
rex.after(0.5, function()
  local list = rex.call("session.list") or {}
  for _, s in ipairs(list.sessions or {}) do
    each_terminal(s.session_id, false, function(session_id, block_id)
      if is_working(session_id, block_id) then working[block_id] = session_id end
    end)
  end
  -- Another watcher can have saved the state since.
  for _, s in ipairs(list.sessions or {}) do
    if s.session_id == session_before then own_session = session_before end
  end
  local own = rex.session.describe_block { block_id = rex.block_id }
  window_id = own and own.block.window_id
  if leftover then rex.call("block.close", { session_id = rex.session_id, block_id = leftover }) end
  leftover = nil
  tab.start()
  update_all()
  publish()
  start_sweep()
  check_working()
  ready = true
  publish()
end)

if not tab.open(keys) then
  print("Couldn't read the keyboard.")
  rex.stop(1)
end
has_keys = true
publish()
