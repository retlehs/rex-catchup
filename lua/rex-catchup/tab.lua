-- tab.lua: draws the watcher's tab and handles its keys and clicks. The repos are on
-- the left. The news of the selected repo is on the right or below in a narrow pane.
-- watch.lua provides the content.
local M = {}

local columns, height = 80, 24
local view = { repos = {}, checking = true }
local selected -- the key of a repo
local chosen = false -- whether you selected it
local moved = 0 -- how many times the list changed just now
local shifted = 0 -- how many times the keys in the bottom row changed just now
local top = 1 -- the first repo that's listed, if they don't all fit
local spots = {} -- what can be clicked: { row, from, to, run }
local actions = {}
local started, drawn, message

local function style(code, text) return "\27[" .. code .. "m" .. text .. "\27[0m" end
local BOLD, DIM, RED, GREEN, YELLOW, BLUE = 1, 2, 31, 32, 33, 34

-- A link for ⌘-click. Returns only the text if there's no address.
local function link(url, text)
  return url and "\27]8;;" .. url .. "\27\\" .. text .. "\27]8;;\27\\" or text
end

-- The most columns that a UTF-8 character can take. Rex has no function for this.
local function width_of(char)
  if #char == 4 then return 2 end
  if #char == 2 then return char >= "\204\128" and char <= "\205\175" and 0 or 1 end -- accents
  if #char == 1 then return 1 end
  if char == "\226\128\141" then return 0 end -- joins two emoji
  local wide = char >= "\226\140\128" and char < "\226\148\128" or char >= "\226\150\160" and char < "\226\176\128"
    or char >= "\227\128\128" and char < "\237\158\176" or char >= "\239\164\128" and char < "\239\172\128"
    or char >= "\239\188\129" and char <= "\239\189\160"
  return wide and 2 or 1
end
local CHAR = "[%z\1-\127\192-\255][\128-\191]*"
local function width(text)
  local sum = 0
  for char in text:gmatch(CHAR) do sum = sum + width_of(char) end
  return sum
end
local function fit(text, limit)
  if width(text) <= limit then return text end
  local out, used = {}, 1
  for char in text:gmatch(CHAR) do
    used = used + width_of(char)
    if used > limit then break end
    out[#out + 1] = char
  end
  return limit > 0 and table.concat(out) .. "…" or ""
end
local function wrap(text, limit)
  local lines = { "" }
  for word in text:gmatch("%S+") do
    local last = lines[#lines]
    if last ~= "" and width(last) + 1 + width(word) <= limit then
      lines[#lines] = last .. " " .. word
    else
      if last ~= "" then lines[#lines + 1] = "" end
      for char in word:gmatch(CHAR) do
        if width(lines[#lines] .. char) > limit then lines[#lines + 1] = "" end
        lines[#lines] = lines[#lines] .. char
      end
    end
  end
  return lines
end

-- Link the pull requests in a commit's subject.
local function with_links(subject, web)
  if not web then return subject end
  return (subject:gsub("%f[%w#](#(%d+))()", function(text, number, after)
    -- Skip a number that was cut off and a word such as #1st.
    if subject:find("^[%w_]", after) or subject:find("^…", after) then return end
    return link(web .. "/pull/" .. number, text)
  end))
end

-- The checkout can be on a branch without the new commits. An agent can add them.
local function can_catch_up(repo)
  return repo.state == "behind" or repo.state == "ok" and repo.missing_from ~= nil
end

local function current()
  for i, repo in ipairs(view.repos) do
    if repo.key == selected then return repo, i end
  end
  return view.repos[1], 1
end

-- The lines about a repo. Each is a text or a table with a second text for the far end.
local function details(repo, w, h)
  local at = repo.at and not repo.why and "checked " .. repo.at or ""
  if width(at) + 12 > w then at = "" end
  local lines = { { link(repo.web, style(BOLD, fit(repo.name, w - (at ~= "" and width(at) + 2 or 0)))), at } }
  local function add(text, code)
    for _, line in ipairs(wrap(text, w)) do lines[#lines + 1] = code and style(code, line) or line end
  end
  if repo.state == "behind" then
    add(repo.news)
    lines[#lines + 1] = ""
    local why = repo.why and "Last check failed: " .. repo.why
    local after = (repo.hint and 1 + #wrap(repo.hint, w) or 0) + (why and 1 + #wrap(why, w) or 0)
    local room = math.max(1, h - #lines - after)
    local total = repo.count or #repo.subjects
    local shown = math.min(#repo.subjects, total > room and room - 1 or room)
    local by = w >= 50
    for i = 1, shown do
      local author = by and repo.authors[i] and fit(repo.authors[i], 18) or ""
      local subject = fit(repo.subjects[i], w - (author ~= "" and width(author) + 2 or 0))
      lines[#lines + 1] = { with_links(subject, repo.web), author }
    end
    if shown > 0 and total > shown then
      lines[#lines + 1] = style(DIM, "+ " .. total - shown .. " more")
    elseif #repo.subjects == 0 then
      lines[#lines] = nil -- the empty line
    end
    if repo.hint then
      lines[#lines + 1] = ""
      add(repo.hint, YELLOW)
    end
    if why then
      lines[#lines + 1] = ""
      add(why, RED)
    end
  elseif repo.state == "failed" then
    add("Check failed at " .. repo.at, RED)
    lines[#lines + 1] = ""
    add(repo.why)
  else
    lines[#lines + 1] = style(GREEN, "✓") .. " Up to date"
    if repo.missing_from then add("This checkout doesn't have the latest commits of " .. repo.missing_from .. ".", YELLOW) end
  end
  return lines
end

local function draw()
  if not started then return end
  local out = {}
  spots = {}
  local function put(row, column, text)
    if row >= 1 and row <= height then out[#out + 1] = "\27[" .. row .. ";" .. column .. "H" .. text end
  end
  local function spot(row, from, to, run) spots[#spots + 1] = { row = row, from = from, to = to, run = run } end

  local repo, index = current()
  local behind, failed = 0, 0
  for _, r in ipairs(view.repos) do
    if r.state == "behind" then behind = behind + 1 end
    if r.why then failed = failed + 1 end
  end
  local summary = {}
  if #view.repos > 0 then
    summary[1] = behind > 0 and behind .. " of " .. #view.repos .. " behind"
      or failed == 0 and (view.checking and "Checking…" or "All caught up") or nil
    if failed > 0 then summary[#summary + 1] = failed .. " not checked" end
  end
  summary = table.concat(summary, " · ")
  put(1, 2, style(BOLD, "Catchup"))
  if width(summary) + 11 <= columns then put(1, columns - width(summary), style(DIM, summary)) end

  local first, last = 3, height - 2 -- the rows between the title and the keys
  local room = last - first + 1
  if not repo and view.checking then
    put(first, 2, "Checking…")
  elseif not repo then
    put(first, 2, "No repos yet")
    local why = view.without_origin and view.without_origin .. " has no remote with the name origin."
      or "A repo shows up here after you work in it or go to its tab."
    for i, line in ipairs(wrap(why, columns - 3)) do
      put(first + i, 2, style(DIM, line))
    end
  elseif room > 0 then
    local side = columns >= 70
    local longest = 0
    for _, r in ipairs(view.repos) do longest = math.max(longest, width(r.name)) end
    local list_width = side and math.min(math.max(longest + 13, 24), math.floor(columns * 0.4)) or columns - 1
    local list_height = side and room or math.min(#view.repos, math.max(1, math.floor(room / 3)))
    top = math.max(1, math.min(top, #view.repos - list_height + 1))
    top = math.min(math.max(top, index - list_height + 1), index)
    for i = top, math.min(#view.repos, top + list_height - 1) do
      local r, row = view.repos[i], first + i - top
      local on = r == repo
      local mark = r.state == "behind" and style(YELLOW, "●") or r.state == "failed" and style(RED, "✗") or style(GREEN, "✓")
      local note = r.state == "behind" and (r.count and r.count .. " new" or "new") or r.state == "failed" and "failed" or ""
      local name = fit(r.name, list_width - 6 - #note)
      put(row, 1, (on and style(BLUE, "▌") or " ") .. mark .. " "
        .. (on and style(BOLD, name) or r.state == "ok" and style(DIM, name) or name))
      if note ~= "" and list_width - #note > 4 then put(row, list_width - #note, style(DIM, note)) end
      spot(row, 1, list_width, function() M.select(r.key) end)
    end
    local left, start, space = 2, first + list_height + 1, columns - 2
    if side then
      left, start, space = list_width + 4, first, columns - list_width - 4
      for row = first, last do put(row, list_width + 2, style(DIM, "│")) end
    end
    local h = last - start + 1
    for i, line in ipairs(details(repo, space, h)) do
      if i > h then break end
      if type(line) == "table" then
        put(start + i - 1, left, line[1])
        if line[2] ~= "" then put(start + i - 1, left + space - width(line[2]), style(DIM, line[2])) end
      else
        put(start + i - 1, left, line)
      end
    end
  end

  local note = message or view.problem
  if note then put(height - 1, 2, style(message and DIM or RED, fit(note, columns - 2))) end
  local column = 2
  local function key(name, label, run)
    local size = width(name) + 1 + width(label)
    if column + size > columns + 1 then return end
    put(height, column, style(BOLD, name) .. " " .. style(DIM, label))
    if run then spot(height, column, column + size - 1, run) end
    column = column + size + 3
  end
  if repo and can_catch_up(repo) then key("↵", "Catch up", function() M.press("\n") end) end
  if repo and repo.changes then key("d", "Changes", function() M.press("d") end) end
  if repo and repo.web then key("o", "GitHub", function() M.press("o") end) end
  key("r", "Check now", function() M.press("r") end)
  if #view.repos > 1 then key("↑↓", "Select") end

  local frame = table.concat(out)
  if frame == drawn then return end
  drawn = frame
  -- The terminal shows nothing between these two. This prevents flicker.
  io.write("\27[?2026h\27[2J", frame, "\27[?2026l")
  io.flush()
end

-- Whether the bottom row shows the same keys for both repos.
local function same_keys(a, b)
  return (a and can_catch_up(a)) == (b and can_catch_up(b)) and (a and a.changes) == (b and b.changes)
    and (a and a.web ~= nil) == (b and b.web ~= nil)
end

function M.select(key)
  chosen = true
  if key == selected then return end
  local was = current()
  selected = key
  -- Another key can be where you click now.
  if not same_keys(was, (current())) then
    shifted = shifted + 1
    rex.after(0, function() rex.after(0.3, function() shifted = shifted - 1 end) end)
  end
  draw()
  actions.selected()
end

-- Select a repo again if it's still in the list.
function M.restore(key)
  for _, repo in ipairs(view.repos) do
    if repo.key == key then selected, chosen = key, true end
  end
  draw()
end

function M.selected()
  local repo = current()
  return repo and repo.key
end

local function move(by)
  local _, index = current()
  local to = view.repos[math.max(1, math.min(#view.repos, index + by))]
  if to then M.select(to.key) end
end

function M.press(name)
  if message then M.say() end -- you've seen it
  local repo = current()
  if name == "up" or name == "k" then move(-1)
  elseif name == "down" or name == "j" then move(1)
  elseif name == "r" then actions.check()
  elseif not repo then return
  elseif moved > 0 then return -- you may have meant another one
  elseif name == "o" and repo.web then actions.open(repo.compare or repo.web)
  elseif (name == "\n" or name == "\r") and can_catch_up(repo) then actions.catch_up(repo.key)
  elseif name == "d" and repo.changes then actions.changes(repo.key) end
end

local function click(row, column)
  if moved > 0 or row == height and shifted > 0 then return end
  for _, s in ipairs(spots) do
    if s.row == row and column >= s.from and column <= s.to then return s.run() end
  end
end

-- The typed input. It can come in pieces or as several keys at once. Pasted text isn't
-- meant as keys.
local typed = ""
local PASTE, PASTE_END = "\27[200~", "\27[201~"
function M.input(data)
  typed = typed .. data
  while typed ~= "" do
    local button, column, row, kind, rest = typed:match("^\27%[<(%d+);(%d+);(%d+)([Mm])(.*)$")
    if typed:sub(1, #PASTE) == PASTE then
      local _, last = typed:find(PASTE_END, #PASTE + 1, true)
      if not last then
        typed = PASTE .. typed:sub(#PASTE + 1):sub(1 - #PASTE_END) -- a part of the end can be there
        return
      end
      typed = typed:sub(last + 1)
    elseif button then
      typed = rest
      if kind == "M" then
        if button == "0" then click(tonumber(row), tonumber(column))
        elseif button == "64" then move(-1)
        elseif button == "65" then move(1) end
      end
    elseif typed:find("^\27[%[O][%d;<?]*$") then
      return -- the rest is still to come
    elseif typed == "\27" then
      -- The rest can still come unless it was Esc.
      rex.after(0.1, function() if typed == "\27" then typed = "" end end)
      return
    elseif typed:find("^\27[%[O]") then
      local code, after = typed:match("^\27[%[O][%d;<?]*(.)(.*)$")
      typed = after
      if code == "A" then M.press("up") elseif code == "B" then M.press("down") end
    elseif typed:find("^\27") then
      typed = typed:sub(3) -- a key with alt
    else
      local name = typed:sub(1, 1)
      typed = typed:sub(2)
      M.press(name)
    end
  end
end

function M.resize(w, h)
  if not (w and h) or w < 1 or h < 1 then return end
  columns, height, drawn = w, h, nil
  draw()
end

-- Show a short message. Call this without a text to remove it.
function M.say(text)
  message = text
  draw()
end

-- repos is a list in display order. Each repo has a key, a name, and a state. The state
-- is behind / failed / ok.
function M.show(now)
  local was, before = current(), {}
  for i, repo in ipairs(view.repos) do before[i] = repo.key .. repo.root end -- it can be another worktree
  view = now
  local is
  for _, repo in ipairs(view.repos) do
    if repo.key == selected then is = repo end
  end
  -- Go to the first repo if you pulled the selected one. Also go there if you didn't
  -- select one yourself and the selected one needs nothing.
  if not is or is.state ~= "behind" and (not chosen or was.state == "behind" and is.state == "ok") then
    is, chosen = view.repos[1], false
  end
  local same = selected == (is and is.key) and #before == #view.repos
  for i, repo in ipairs(view.repos) do same = same and before[i] == repo.key .. repo.root end
  if not same_keys(was, is) then same = false end
  selected = is and is.key
  -- Keys and clicks wait while a check runs. They were meant for the old list. Ignore
  -- those that come right after a change. The second timer starts when the check is
  -- done because the first one waits for that too.
  if not same then
    moved = moved + 1
    rex.after(0, function() rex.after(0.3, function() moved = moved - 1 end) end)
  end
  draw()
end

-- Take over the screen. Returns nil if keys can't work. Call this while the script first
-- runs because anything that starts later ends too soon.
function M.open(given)
  actions = given
  local size = rex.exec { "/bin/sh", "-c", "stty size </dev/tty" }
  if not (size and size.ok) then return nil end
  local h, w = size.stdout:match("(%d+) (%d+)")
  if h and tonumber(h) > 0 then columns, height = tonumber(w), tonumber(h) end
  -- Rex Lua can't read keys. A program does that and restores the terminal after.
  return rex.exec.start({ "/bin/sh", "-c", [[
    exec </dev/tty || exit
    saved=$(stty -g)
    trap 'stty "$saved"; printf "\033[?2004l\033[?1000l\033[?1006l\033[?25h\033[?7h\033[?1049l" >/dev/tty' EXIT
    trap exit HUP INT TERM
    stty -echo -icanon min 1 time 0
    cat
  ]] }, { stdout = M.input, stderr = false })
end

-- Draw from now on. Rex can print something of its own before this.
function M.start()
  started = true
  -- Use another screen with clicks and marked pastes. Hide the cursor and don't wrap.
  io.write("\27[?1049h\27[?25l\27[?7l\27[?1000h\27[?1006h\27[?2004h")
  draw()
end

return M
