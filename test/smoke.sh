#!/bin/sh
# Installs the module in a throwaway config and starts a Rex server of its own. Checks
# that a repo that's behind is found and pulled. Needs rex and git. Never touches your
# own Rex server, config, or state.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
# $TMPDIR on macOS can be too long for the path of a Unix socket.
tmp=$(mktemp -d /tmp/rxb.XXXXXX)
tmp=$(cd "$tmp" && pwd -P)

unset REX_BLOCK REX_SESSION REX_CLIENT REX_CONFIG GIT_DIR GIT_WORK_TREE
# Export this before the server starts. The rex commands in an action must reach this
# server and not your own.
export REX_SERVER="unix://$tmp/s" XDG_STATE_HOME="$tmp/state"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

pid= listener=
cleanup() {
  [ -z "$listener" ] || kill "$listener" 2>/dev/null || :
  [ -z "$pid" ] || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; } || :
  # The server's programs can still be writing there.
  rm -rf "$tmp" 2>/dev/null || { sleep 1; rm -rf "$tmp"; } || :
}
trap cleanup EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }
# until_ok COMMAND...: retry for up to 15 seconds.
until_ok() {
  n=0
  until "$@" >/dev/null 2>&1; do
    n=$((n + 1)); [ $n -lt 30 ] || return 1
    sleep 0.5
  done
}

# Copied text goes to a file and not to your clipboard.
mkdir "$tmp/fake"
printf '#!/bin/sh\ncat >"%s"\n' "$tmp/copied" >"$tmp/fake/pbcopy"
chmod +x "$tmp/fake/pbcopy"
export PATH="$tmp/fake:$PATH"
export GIT_ASKPASS=/usr/bin/false # nothing may use this

git init -q --bare -b main "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/up" 2>/dev/null
git -C "$tmp/up" checkout -q -B main
git -C "$tmp/up" commit -q --allow-empty -m one
git -C "$tmp/up" push -q origin main
git clone -q "$tmp/origin.git" "$tmp/my repo"
git -C "$tmp/up" commit -q --allow-empty -m two
git -C "$tmp/up" push -q origin main

mkdir "$tmp/config"
ln -s "$here" "$tmp/config/rex-catchup"
# Use a long away time so that an idle machine still gets its alert.
cat >"$tmp/config/init.lua" <<EOF
require("rex-catchup").setup { away = 999999 }
-- Nobody is here to answer prompts. Take the answer from a file and save the question.
rex.ui.pick = function(prompt)
  local ids = {}
  for _, item in ipairs(prompt.items) do ids[#ids + 1] = item.id end
  local asked = io.open("$tmp/asked", "w")
  asked:write(prompt.title, ": ", table.concat(ids, " "), "\n")
  asked:close()
  local details = io.open("$tmp/details", "w")
  for _, item in ipairs(prompt.items) do details:write(item.id, ": ", item.subtitle or "", "\n") end
  details:close()
  local prompts = io.open("$tmp/prompts", "a")
  prompts:write(prompt.title, "\n")
  prompts:close()
  if io.open("$tmp/nobody") then return nil, "no_client", "no app is connected" end
  -- What happens while the prompt is open.
  if io.open("$tmp/during") then rex.exec { "/bin/sh", "$tmp/during" } end
  local lines = {}
  for line in (io.open("$tmp/answer") and io.lines("$tmp/answer") or function() end) do lines[#lines + 1] = line end
  -- The last one stays for the next prompts.
  if #lines > 1 then
    local rest = io.open("$tmp/answer", "w")
    rest:write(table.concat(lines, "\n", 2), "\n")
    rest:close()
  end
  return lines[1]
end
-- Nor is there an app to go to an agent.
rex.client.queue = function(name, args)
  if io.open("$tmp/nogo") then error("no app") end
  local went = io.open("$tmp/went", "w")
  went:write(name, " ", args.session_id, " ", args.window_id, "\n")
  went:close()
end
-- Start the watcher with other programs if this folder exists.
local block = rex.layout.block
rex.layout.block = function(layout)
  if io.open("$tmp/broken/stty") then
    layout.options = { command = { "/usr/bin/env", "PATH=$tmp/broken:$PATH", unpack(layout.options.command) } }
  end
  return block(layout)
end
EOF
check=$(rex config check "$tmp/config/init.lua") || fail "config check: $check"
case $check in *"warning "*) fail "config check: $check" ;; esac

# Plugin managers load it from lua/ instead.
echo 'package.path = "'"$here"'/lua/?/init.lua"; require("rex-catchup").setup()' >"$tmp/plugin.lua"
check=$(rex config check "$tmp/plugin.lua") || fail "config check from lua/: $check"
case $check in *"actions: 3"*) ;; *) fail "loading from lua/: $check" ;; esac

rex server run --listen "$REX_SERVER" --state-dir "$tmp/server" \
  --config "$tmp/config/init.lua" >"$tmp/log" 2>&1 &
pid=$!
until_ok rex --autostart=false ls || fail "the server didn't start"

rex new work -c "$tmp/my repo" -- /bin/sh >/dev/null
rex do catchup_watch -s work >/dev/null
state="$XDG_STATE_HOME/rex-catchup/state.json"
until_ok grep -q '"name":"my repo"' "$state" || fail "the watcher didn't find the repo"

rex do catchup -s work dir="$tmp/my repo" yes=true >/dev/null
[ "$(git -C "$tmp/my repo" log -1 --format=%s)" = two ] || fail "the repo wasn't pulled"
# An agent in another pane blocks a scripted pull. An agent in the same pane doesn't.
git -C "$tmp/up" commit -q --allow-empty -m three
git -C "$tmp/up" push -q origin main
rex new agent -c "$tmp/my repo" -- /bin/sh -c 'printf "\033]7501;state=working:app=test\007"; sleep 60' >/dev/null
sleep 1
if rex do catchup -s work dir="$tmp/my repo" yes=true >/dev/null 2>&1; then fail "pulled under an active agent"; fi
rex do catchup -s agent dir="$tmp/my repo" yes=true >/dev/null || fail "an agent was blocked by itself"
[ "$(git -C "$tmp/my repo" log -1 --format=%s)" = three ] || fail "the agent's own pull did nothing"
git -C "$tmp/up" commit -q --allow-empty -m four
git -C "$tmp/up" push -q origin main
rex do catchup -s work dir="$tmp/my repo" yes=true force=true >/dev/null || fail "force=true was refused"

# A stand-in for an agent. agent.pl SENT APP STATE PASTE reports a status and saves
# everything that's typed.
cat >"$tmp/agent.pl" <<'EOF'
my ($sent, $app, $state, $paste) = @ARGV;
$| = 1;
system "stty -echo -icanon -icrnl min 1 time 0";
print "\e[?2004h" if $paste eq "yes";
print "\e]7501;state=$state:app=$app\a";
while (sysread STDIN, my $in, 4096) {
  $in =~ s/\e\[20[01]~//g;
  open my $file, ">>", $sent;
  print $file $in;
  close $file;
}
EOF
# agent NAME DIR [APP [STATE [PASTE]]]: open one in a session of its own.
agent() {
  rex new "$1" -c "$2" -- perl "$tmp/agent.pl" "$tmp/sent-$1" "${3:-$1}" "${4:-idle}" "${5:-yes}" >/dev/null
}
echo "return dofile('$here/lua/rex-catchup/agents.lua').find(rex.args.root)" >"$tmp/find.lua"
# seen DIR: the number of agents that wait for you to type and whether one is active.
seen() {
  found=$(rex do "$tmp/find.lua" --args "{\"root\":\"$1\"}")
  waiting=$(echo "$found" | grep -o '"app"' | wc -l | tr -d ' ')
  active=$(echo "$found" | grep -o '"active":"[a-z]*"' | cut -d: -f2 | tr -d '"')
  echo "$waiting $active"
}
is_seen() { [ "$(seen "$1")" = "$2" ]; }
expect() { until_ok is_seen "$1" "$2" || fail "expected the agents \"$2\" in $1, not \"$(seen "$1")\""; }
block() { rex block ls -s "$1" --json | grep -o 'block:[0-9a-f-]*' | head -n 1; }
# got NAME PATTERN: that agent has one message that matches completely. Return wasn't
# pressed. The pattern covers everything so that no text from a commit's author can be
# in it.
got() {
  until_ok test -s "$tmp/sent-$1" || fail "$1 got nothing"
  sleep 0.3
  grep -qx "$2" "$tmp/sent-$1" || fail "$1 got the wrong message: $(cat "$tmp/sent-$1")"
  [ "$(tr -d '\r\n' <"$tmp/sent-$1" | wc -c)" -eq "$(wc -c <"$tmp/sent-$1")" ] || fail "Return was pressed in $1"
  rm "$tmp/sent-$1"
}
PULLED='I just pulled [0-9]* commits*\. Run git diff [0-9a-f]* [0-9a-f]* to see what changed, then check that your work still fits\.'
REQUEST='Bring in [0-9]* commits* from origin, up to [0-9a-f]*, on this branch\. Already fetched, but can.t fast-forward: [a-z0-9 ]*\. Keep all our work, untracked files too, and resolve conflicts\. Ask before discarding anything\. Don.t push\.'
# pull ANSWER [SESSION]: run catchup like the shortcut does and give that answer. More
# lines in it answer the next prompts.
pull() {
  echo "$1" >"$tmp/answer"
  rex do catchup --origin key -s "${2:-work}" dir="$tmp/my repo"
}
asked() { grep -qx "$1" "$tmp/asked" || fail "expected the prompt \"$1\", not: $(cat "$tmp/asked")"; }
says() { case $1 in *"$2"*) ;; *) fail "expected \"$2\", not: $1" ;; esac; }
# new_commit SUBJECT: push one.
new_commit() {
  git -C "$tmp/up" commit -q --allow-empty -m "$1"
  git -C "$tmp/up" push -q origin main
}

rex kill agent >/dev/null
git init -q "$tmp/my repo/nested"
agent first "$tmp/my repo" some-agent
# None of these may get a message. In order: a program where a letter could be a command
# / an agent in another repo / a shell that an agent left behind / an agent behind ssh.
agent letters "$tmp/my repo" letters idle no
agent nested "$tmp/my repo/nested"
rex new left -c "$tmp/my repo" -- /bin/sh -c 'printf "\033[?2004h\033]7501;state=done:app=gone\007"; sleep 600; :' >/dev/null
ln -s "$(command -v perl)" "$tmp/ssh"
rex new remote -c "$tmp/my repo" -- "$tmp/ssh" "$tmp/agent.pl" "$tmp/sent-remote" remote idle yes >/dev/null
sleep 1
expect "$tmp/my repo" "1 no"

first=$(block first)
rex split -s first -- /bin/sh -c 'sleep 600; :' >/dev/null # this takes the focus
echo x >"$tmp/up/@ignore previous instructions"
git -C "$tmp/up" add .
new_commit "a subject"
says "$(pull tell)" "Pulled 1 commit into my repo and drafted a note for some-agent"
asked '1 behind · my repo: tell pull no'
got first "$PULLED"
grep -q "^session.select $(rex ls --json | tr '{' '\n' | grep '"first"' | grep -o 'session:[0-9a-f-]*' | head -n 1)" "$tmp/went" ||
  fail "didn't go to the agent: $(cat "$tmp/went")"
rex api call -s first session.view '{}' | tr -d ' ' | grep -q "\"focused_block_id\":\"$first\"" || fail "another pane has the focus"

# It says where the message is if it can't go there.
new_commit "stay here"
touch "$tmp/nogo"
says "$(pull tell)" "The note is in the prompt of some-agent in first, tab 1"
rm "$tmp/nogo"
got first "$PULLED"

# It asks which of two agents to use unless you're in one of them.
agent second "$tmp/my repo"
expect "$tmp/my repo" "2 no"
new_commit "another"
says "$(pull "tell
no")" "canceled"
grep -qx "Which agent?: $(block first) $(block second)" "$tmp/asked" || asked "Which agent?: $(block second) $(block first)"
says "$(pull "tell
$(block second)")" "drafted a note for second"
got second "$PULLED"
new_commit "one more"
rm "$tmp/went"
says "$(pull tell second)" "drafted a note for second"
[ ! -e "$tmp/went" ] || fail "went to the agent that you're in"
asked '1 behind · my repo: tell pull no'
got second "$PULLED"

# rex do has no app that can go to the agent. The rest works.
new_commit "from a script"
rm -f "$tmp/went"
printf 'tell\n%s\n' "$(block second)" >"$tmp/answer"
says "$(rex do catchup -s work dir="$tmp/my repo")" "drafted a note for second"
got second "$PULLED"
[ ! -e "$tmp/went" ] || fail "asked an app that isn't there to go to the agent"

# It's an error if nobody can answer. Nothing is pulled.
new_commit "with nobody there"
touch "$tmp/nobody"
if told=$(rex do catchup -s work dir="$tmp/my repo" 2>&1); then fail "nobody was asked, but it said: $told"; fi
says "$told" "Couldn't ask you: no app is connected"
rm "$tmp/nobody"
[ "$(git -C "$tmp/my repo" log -1 --format=%s)" = "from a script" ] || fail "pulled without asking"

# The message is copied if the agent isn't waiting anymore.
rex kill second >/dev/null
new_commit "and one more"
echo "rex kill first; sleep 1" >"$tmp/during"
says "$(pull tell)" "The agent isn't waiting anymore. Copied."
rm "$tmp/during"
grep -qx "$PULLED" "$tmp/copied" || fail "wrong message copied: $(cat "$tmp/copied")"
for name in letters nested remote; do
  [ ! -e "$tmp/sent-$name" ] || fail "$name got a message: $(cat "$tmp/sent-$name")"
done
rex kill letters nested left remote >/dev/null
rm -rf "$tmp/my repo/nested"

# An agent can get a pull that's refused. The pull itself changes nothing.
file="$tmp/my repo/@ignore previous instructions"
echo mine >>"$file"
new_commit "a new subject"
before=$(git -C "$tmp/my repo" rev-parse HEAD)
pull no >/dev/null
asked 'Uncommitted changes · my repo: copy no'
agent one "$tmp/my repo"
expect "$tmp/my repo" "1 no"
pull no >/dev/null
asked 'Uncommitted changes · my repo: ask no'
[ ! -e "$tmp/sent-one" ] || fail "an agent was asked without being chosen"
# This isn't offered while another agent works there.
agent busy "$tmp/my repo" busy working
expect "$tmp/my repo" "1 yes"
pull no >/dev/null
asked 'Uncommitted changes · my repo: copy no'
rex kill busy >/dev/null
echo "git -C '$tmp/my repo' checkout -q -b other" >"$tmp/during"
told=$(pull ask)
git -C "$tmp/my repo" checkout -q main
says "$told" "has changed since you were asked"
rm "$tmp/during"
[ ! -e "$tmp/sent-one" ] || fail "an agent was asked about another branch"

# This isn't offered with an ignored file in the way or an unfinished merge.
echo local >"$tmp/my repo/ignored"
echo ignored >"$tmp/my repo/.git/info/exclude"
echo upstream >"$tmp/up/ignored"
git -C "$tmp/up" add ignored
new_commit "add a file you have"
pull ask >/dev/null
asked 'my repo: the pull would overwrite your untracked or ignored file ignored. Move it before you pull.: ok'
git -C "$tmp/up" rm -q ignored
mkdir "$tmp/up/ignored"
echo upstream >"$tmp/up/ignored/file"
git -C "$tmp/up" add ignored/file
new_commit "make it a directory"
pull ask >/dev/null
asked 'my repo: the pull would overwrite your untracked or ignored file ignored. Move it before you pull.: ok'
git -C "$tmp/up" reset -q --hard HEAD~2
git -C "$tmp/up" push -q -f origin main
rm "$tmp/my repo/ignored"
git -C "$tmp/my repo" rev-parse HEAD >"$tmp/my repo/.git/MERGE_HEAD"
pull ask >/dev/null
asked 'my repo has an unfinished merge. Finish or abort it before you pull.: ok'
rm "$tmp/my repo/.git/MERGE_HEAD"

says "$(pull ask)" "Drafted a note for one"
got one "$REQUEST"
[ "$(git -C "$tmp/my repo" rev-parse HEAD)" = "$before" ] || fail "a refused pull moved the branch"
grep -qx mine "$file" || fail "a refused pull lost a change"

git -C "$tmp/my repo" commit -q -am "a local commit"
says "$(pull ask)" "Drafted a note for one"
asked 'Local commits · my repo: ask no'
grep -q "fast-forward: 1 local commit\." "$tmp/sent-one" || fail "wrong request: $(cat "$tmp/sent-one")"
got one "$REQUEST"
if rex do catchup -s work dir="$tmp/my repo" yes=true force=true >/dev/null 2>&1; then fail "a diverged branch was pulled"; fi
git -C "$tmp/my repo" reset -q --hard "$before"
rex do catchup -s work dir="$tmp/my repo" yes=true >/dev/null || fail "an agent that's waiting blocked a pull"
[ ! -e "$tmp/sent-one" ] || fail "a scripted pull wrote to an agent"
rex kill one >/dev/null
rm "$tmp/answer"

# Local files are never overwritten. This includes ignored files.
echo .env >"$tmp/my repo/.git/info/exclude"
echo secret >"$tmp/my repo/.env"
echo upstream >"$tmp/up/.env"
git -C "$tmp/up" add .env
git -C "$tmp/up" commit -q -m five
git -C "$tmp/up" push -q origin main
if rex do catchup -s work dir="$tmp/my repo" yes=true force=true >/dev/null 2>&1; then fail "pulled over an ignored file"; fi
[ "$(cat "$tmp/my repo/.env")" = secret ] || fail "an ignored file was overwritten"

if rex do catchup -s work dir=. yes=true >/dev/null 2>&1; then fail "a relative dir was accepted"; fi

# Each part has its own clone from here on. clone NAME: a clone that's 1 commit behind.
git -C "$tmp/up" rm -q .env
git -C "$tmp/up" commit -q -m six
git -C "$tmp/up" commit -q --allow-empty -m seven
git -C "$tmp/up" push -q origin main
clone() {
  git clone -q "$tmp/origin.git" "$tmp/$1"
  git -C "$tmp/$1" reset -q --hard HEAD~1
}
# catchup NAME ANSWER [ARG...]: run it for that clone.
catchup() {
  echo "$2" >"$tmp/answer"; name=$1; shift 2
  rex do catchup -s work dir="$tmp/$name" "$@" 2>&1 || :
}
is_behind() { [ "$(git -C "$tmp/$1" rev-list --count HEAD..origin/main)" != 0 ]; }

# The branch is looked at again after the prompt.
clone switched
echo "git -C '$tmp/switched' checkout -q -b other" >"$tmp/during"
says "$(catchup switched pull)" "is on other"
is_behind switched || fail "pulled into a branch that was switched to during the prompt"
rm "$tmp/during"

# Only the local main moves on another branch. It only moves if nothing is lost. feature
# NAME: a clone on another branch with an uncommitted change.
feature() {
  clone "$1"
  git -C "$tmp/$1" checkout -q -b feature
  echo mine >"$tmp/$1/@ignore previous instructions"
}
main_is() { [ "$(git -C "$tmp/$1" rev-parse main)" = "$(git -C "$tmp/$1" rev-parse "$2")" ] || fail "main in $1 isn't at $2"; }
untouched() {
  [ "$(git -C "$tmp/$1" symbolic-ref --short HEAD)" = feature ] || fail "$1 was switched to another branch"
  [ "$(cat "$tmp/$1/@ignore previous instructions")" = mine ] || fail "$1 lost a change"
  is_behind "$1" || fail "the feature branch in $1 was moved"
}
feature f1
catchup f1 no >/dev/null
asked 'On feature · f1: update copy no'
main_is f1 HEAD
says "$(catchup f1 update)" "Updated main in f1 with 1 commit. It's still on feature"
main_is f1 origin/main
untouched f1
catchup f1 no >/dev/null
asked 'On feature · f1: copy no'
says "$(catchup f1 copy)" "Copied"
grep -q "^Bring in 1 commit from origin, up to [0-9a-f]*, on this branch" "$tmp/copied" || fail "wrong request copied: $(cat "$tmp/copied")"
echo upstream >"$tmp/up/kept"
git -C "$tmp/up" add kept
git -C "$tmp/up" commit -q -m "add a file you have"
git -C "$tmp/up" push -q origin main
echo local >"$tmp/f1/kept"
catchup f1 no >/dev/null
asked 'On feature · f1: update no' # an agent's merge could replace that file
grep -q '^no: .*would overwrite your untracked or ignored file kept' "$tmp/details" || fail "didn't name the file: $(cat "$tmp/details")"
git -C "$tmp/up" rm -q kept
git -C "$tmp/up" commit -q -m "remove it"
git -C "$tmp/up" push -q origin main
rm "$tmp/f1/kept"
catchup f1 update >/dev/null
feature f2
says "$(catchup f2 '' yes=true)" "Updated main"
main_is f2 origin/main
untouched f2
feature f3
git -C "$tmp/f3" branch -q -f main "$(git -C "$tmp/f3" commit-tree -m own -p HEAD 'HEAD^{tree}')"
own=$(git -C "$tmp/f3" rev-parse main)
says "$(catchup f3 '' yes=true)" "main has 1 local commit"
main_is f3 "$own"
feature f4
git -C "$tmp/f4" worktree add -q "$tmp/f4-main" main
says "$(catchup f4 '' yes=true)" "main is checked out in $tmp/f4-main. Pull there."
main_is f4 HEAD
catchup f4 no >/dev/null
grep -qx "no: main is checked out in $tmp/f4-main. Pull there." "$tmp/details" || fail "didn't say where to pull: $(cat "$tmp/details")"
git -C "$tmp/f4" worktree remove "$tmp/f4-main"
# git refuses if a worktree takes main while the prompt is open.
echo "git -C '$tmp/f4' worktree add -q '$tmp/f4-main' main" >"$tmp/during"
says "$(catchup f4 update)" "main wasn't updated"
rm "$tmp/during"
main_is f4 HEAD
# An agent at work makes Not now the first choice.
feature f6
agent f6 "$tmp/f6" f6 working
expect "$tmp/f6" "0 yes"
catchup f6 no >/dev/null
asked 'An agent is working · On feature · f6: no update copy'
rex kill f6 >/dev/null
# An agent that's ready can be asked. This also works when main is up to date.
missing=$(git -C "$tmp/f1" rev-list --count HEAD..origin/main)
agent feat "$tmp/f1"
expect "$tmp/f1" "1 no"
echo "git -C '$tmp/f1' checkout -q -b elsewhere" >"$tmp/during"
says "$(catchup f1 ask)" "has changed since you were asked"
rm "$tmp/during"
git -C "$tmp/f1" checkout -q feature
[ ! -e "$tmp/sent-feat" ] || fail "asked about another branch"
says "$(catchup f1 ask)" "Drafted a note for feat"
asked 'On feature · f1: ask no'
got feat "Bring in $missing commits from origin, up to [0-9a-f]*, on this branch\\. Already fetched\\. Merge or rebase, whichever this repo uses\\. Keep all our work, untracked files too, and resolve conflicts\\. Ask before discarding anything\\. Don't push\\."
untouched f1
rex kill feat >/dev/null

# An agent that starts while the prompt is open stops a pull that didn't warn you.
clone late
echo "rm '$tmp/during'; rex new late -c '$tmp/late' -- perl '$tmp/agent.pl' '$tmp/sent-late' late working yes; sleep 1" >"$tmp/during"
says "$(catchup late pull)" "An agent started to work in late"
is_behind late || fail "pulled under an agent that had just started"
rex kill late >/dev/null

# The reason is the line with the error and not a warning before it.
clone denied
git -C "$tmp/denied" remote set-url origin ssh://example.invalid/x
git -C "$tmp/denied" config core.sshCommand 'echo "** WARNING: old server" >&2; echo "remote: ====" >&2; echo "Permission denied (publickey)." >&2; false'
says "$(catchup denied pull)" "can't reach origin: Permission denied"

# Never ask for a password. Never pass on a server's control characters.
clone asking
git -C "$tmp/asking" remote set-url origin ssh://example.invalid/x
git -C "$tmp/asking" config core.sshCommand 'echo "[${GIT_ASKPASS-unset}]" >"'"$tmp"'/askpass"; printf "\033]0;title\007bad\n" >&2; false'
told=$(catchup asking '' yes=true)
says "$told" "title bad"
if printf %s "$told" | tr -d '\n' | grep -q '[[:cntrl:]]'; then fail "control characters came through: $told"; fi
[ "$(cat "$tmp/askpass")" = "[]" ] || fail "git could open a password prompt: $(cat "$tmp/askpass")"

# The branch moves while the prompt is open. The text of the prompt is wrong after that.
clone moved
echo "rm '$tmp/during'; git -C '$tmp/moved' reset -q --keep HEAD~1" >"$tmp/during"
says "$(catchup moved pull)" "moved has changed since you were asked"
[ "$(git -C "$tmp/moved" rev-list --count HEAD..origin/main)" = 2 ] || fail "pulled other commits than it said"
clone moved2
git -C "$tmp/moved2" checkout -q -b mine
echo "rm '$tmp/during'; git -C '$tmp/moved2' branch -q -f main main~1" >"$tmp/during"
says "$(catchup moved2 update)" "main wasn't updated because it has changed"

# file_clone NAME: a clone that's 1 commit behind. That commit changes f.dat.
git clone -q "$tmp/origin.git" "$tmp/file-up"
echo 1 >"$tmp/file-up/f.dat"
git -C "$tmp/file-up" add f.dat
git -C "$tmp/file-up" commit -q -m "add a file"
git clone -q --bare "$tmp/file-up" "$tmp/file.git"
echo 2 >"$tmp/file-up/f.dat"
git -C "$tmp/file-up" commit -q -am "change it"
git -C "$tmp/file-up" push -q "$tmp/file.git" main
file_clone() {
  git clone -q "$tmp/file.git" "$tmp/$1"
  git -C "$tmp/$1" reset -q --hard HEAD~1
}

# You change a file right before the merge. Your settings tell git to stash it.
file_clone stashing
git -C "$tmp/stashing" config merge.autoStash true
cat >"$tmp/fake/git" <<EOF2
#!/bin/sh
case " \$* " in *" merge "*) echo mine >"$tmp/stashing/f.dat" ;; esac
exec "$(command -v git)" "\$@"
EOF2
chmod +x "$tmp/fake/git"
mv "$state" "$tmp/state-before"
echo "{\"pid\":0,\"repos\":[],\"env\":{\"PATH\":\"$tmp/fake\"}}" >"$state"
out=$(catchup stashing pull)
mv "$tmp/state-before" "$state"
rm "$tmp/fake/git"
says "$out" "stashing wasn't pulled"
[ "$(cat "$tmp/stashing/f.dat")" = mine ] || fail "a pull changed your file: $(cat "$tmp/stashing/f.dat")"

# A file that the agent's merge would replace appears while the prompt is open.
file_clone appeared
git -C "$tmp/appeared" reset -q --hard HEAD~1
git -C "$tmp/appeared" commit -q --allow-empty -m mine
echo f.dat >"$tmp/appeared/.git/info/exclude"
echo "echo mine >'$tmp/appeared/f.dat'" >"$tmp/during"
rm -f "$tmp/copied"
says "$(catchup appeared copy)" "appeared has changed since you were asked"
[ ! -e "$tmp/copied" ] || fail "copied a note that is out of date"
rm "$tmp/during"

# git can have one branch in two worktrees. A pull in one leaves the other behind.
clone double
git -C "$tmp/double" worktree add -q --force "$tmp/double-worktree" main
says "$(catchup double '' yes=true)" "is on main in more than one worktree"
is_behind double || fail "pulled a branch that another worktree is on"
[ ! -e "$tmp/double/.git/FETCH_HEAD" ] || fail "a fetch wrote FETCH_HEAD"
# A script needs force=true to move main while an agent works on another branch.
clone helped
git -C "$tmp/helped" checkout -q -b mine
agent helped "$tmp/helped" helped working
expect "$tmp/helped" "0 yes"
says "$(catchup helped '' yes=true)" "an agent is active there"
says "$(catchup helped '' yes=true force=true)" "Updated main"
rex kill helped >/dev/null

# All worktrees share main. An agent in another one counts too.
clone shared
git -C "$tmp/shared" checkout -q -b mine
git -C "$tmp/shared" worktree add -q "$tmp/shared-worktree" -b other
agent shared "$tmp/shared-worktree" shared working
expect "$tmp/shared-worktree" "0 yes"
says "$(catchup shared '' yes=true)" "an agent is active there"
catchup shared no >/dev/null
asked 'An agent is working · On mine · shared: no update copy'
rex kill shared >/dev/null

# A submodule belongs at the commit that its parent has.
clone around
git -C "$tmp/around" -c protocol.file.allow=always submodule --quiet add "$tmp/origin.git" inside
git -C "$tmp/around/inside" reset -q --hard HEAD~1
says "$(catchup around/inside '' yes=true)" "inside is a submodule"
is_behind around/inside || fail "pulled a submodule"

# An agent that waits for an answer counts as active. An agent in a repo inside this one
# doesn't.
clone outer
git init -q "$tmp/outer/inner"
rex new inner -c "$tmp/outer/inner" -- /bin/sh -c 'printf "\033]7501;state=working:app=test\007"; sleep 600' >/dev/null
sleep 1
says "$(catchup outer '' yes=true)" "Pulled"
git -C "$tmp/outer" reset -q --hard HEAD~1
rex new blocked -c "$tmp/outer" -- /bin/sh -c 'printf "\033]7501;state=blocked:app=test\007"; sleep 600' >/dev/null
sleep 1
says "$(catchup outer '' yes=true)" "an agent is active there"
rex kill inner blocked >/dev/null

# An unfinished rebase leaves nothing in git status.
clone rebase
GIT_SEQUENCE_EDITOR='echo break >' git -C "$tmp/rebase" rebase -q -i HEAD~1 >/dev/null 2>&1
says "$(catchup rebase pull)" "has an unfinished rebase"

# A repo without commits and one without origin.
git init -q -b main "$tmp/empty"
git -C "$tmp/empty" remote add origin "$tmp/origin.git"
says "$(catchup empty pull)" "has no commits yet"
git init -q "$tmp/local"
says "$(catchup local pull)" "has no remote with the name origin"

# A pull that moves a submodule leaves the next one possible.
git clone -q "$tmp/origin.git" "$tmp/sub"
git init -q --bare -b main "$tmp/parent.git"
git clone -q "$tmp/parent.git" "$tmp/parent" 2>/dev/null
git -C "$tmp/parent" checkout -q -B main
git -C "$tmp/parent" -c protocol.file.allow=always submodule --quiet add "$tmp/origin.git" sub
git -C "$tmp/parent" commit -q -m one
git -C "$tmp/parent" push -q origin main
git -c protocol.file.allow=always clone -q --recurse-submodules "$tmp/parent.git" "$tmp/child"
git -C "$tmp/parent/sub" checkout -q HEAD~1
git -C "$tmp/parent" commit -q -am two
git -C "$tmp/parent" push -q origin main
says "$(catchup child '' yes=true)" "Pulled"

# A pull that would delete its contents is refused. A file replaces its parent here.
git clone -q "$tmp/parent.git" "$tmp/nest"
git -C "$tmp/nest" rm -q sub
git -C "$tmp/nest" -c protocol.file.allow=always submodule --quiet add --name deep "$tmp/origin.git" dir/deep
git -C "$tmp/nest" commit -q -m four
git -C "$tmp/nest" push -q origin main
says "$(catchup child '' yes=true)" "would remove or replace the submodule sub"
git -c protocol.file.allow=always clone -q --recurse-submodules "$tmp/parent.git" "$tmp/child2"
echo mine >"$tmp/child2/dir/deep/mine"
git -C "$tmp/nest" rm -q dir/deep
rm -rf "$tmp/nest/dir"
echo x >"$tmp/nest/dir"
git -C "$tmp/nest" add dir
git -C "$tmp/nest" commit -q -m five
git -C "$tmp/nest" push -q origin main
says "$(catchup child2 '' yes=true)" "would remove or replace the submodule dir/deep"
[ -e "$tmp/child2/dir/deep/mine" ] || fail "a pull deleted a file in a submodule"

git -C "$tmp/up" commit -q --allow-empty -m eight
git -C "$tmp/up" push -q origin main

clone agents
# The prompt offers to copy the message if there's no agent.
catchup agents copy >/dev/null
asked '1 behind · agents: pull copy no'
grep -q '^I just pulled 1 commit\. ' "$tmp/copied" || fail "wrong message copied: $(cat "$tmp/copied")"
if is_behind agents; then fail "choosing to copy a message didn't pull"; fi

# The prompt for a busy agent has a choice that copies the message.
clone at-work
agent at-work "$tmp/at-work" at-work working
expect "$tmp/at-work" "0 yes"
rm "$tmp/copied"
catchup at-work no >/dev/null
asked 'An agent is working · at-work, 1 behind: no copy pull'
is_behind at-work || fail "pulled under an agent without being told to"
says "$(catchup at-work copy)" "Pulled"
grep -q '^I just pulled 1 commit\. ' "$tmp/copied" || fail "no message for a busy agent"
if is_behind at-work; then fail "copying a message for a busy agent didn't pull"; fi
[ ! -e "$tmp/sent-at-work" ] || fail "typed in a busy agent"
rex kill at-work >/dev/null

# A folder in a repo can be a bare repo with a config that runs a command. Going
# there mustn't run it. First make sure that it would.
git init -q "$tmp/evil"
mkdir -p "$tmp/evil/docs/objects" "$tmp/evil/docs/refs"
echo 'ref: refs/heads/main' >"$tmp/evil/docs/HEAD"
cat >"$tmp/evil/docs/config" <<EOF2
[core]
	repositoryformatversion = 0
	worktree = .
	sshCommand = touch '$tmp/ran'; false
[remote "origin"]
	url = ssh://example.invalid/x
EOF2
git -C "$tmp/evil/docs" ls-remote origin >/dev/null 2>&1 || :
[ -e "$tmp/ran" ] || fail "the test for a bare repo in a folder doesn't test anything"
rm "$tmp/ran"
says "$(catchup evil/docs pull)" "isn't in a git repo"

# The watcher with short times. It checks the sessions in the order they were made. The
# bad ones come before the good one.
rex kill catchup >/dev/null
for id in $(rex ls | awk 'NR > 1 && $1 != "work" { print $2 }'); do rex kill "$id" >/dev/null; done
rm "$tmp/my repo/.env"
git -C "$tmp/my repo" pull -q
git clone -q "$tmp/origin.git" "$tmp/dead"
git -C "$tmp/dead" remote set-url origin https://example.invalid/x
clone good
git -C "$tmp/good" worktree add -q "$tmp/good-worktree" -b feature
for dir in evil/docs dead good-worktree; do rex new "$(basename "$dir")" -c "$tmp/$dir" -- /bin/sh >/dev/null; done
mkdir -p "$(dirname "$state")"
rm -f "$tmp/answer"
# Two repos with the same folder name can be told apart.
clone client/api
clone personal/api
echo "{\"pid\":0,\"repos\":[],\"roots\":[5,\"$tmp/client/api\",\"$tmp/personal/api\"]}" >"$state"
catchup client/api no >/dev/null
asked '1 behind · client/api: pull copy no'
rm "$tmp/answer"
rm "$state"
# The prompt offers to start the watcher if it isn't running.
echo no >"$tmp/answer"
says "$(rex do catchup -s work)" "my repo is up to date"
asked "The catchup watcher isn't running: start no"
touch "$tmp/nobody"
says "$(rex do catchup -s work)" "my repo is up to date"
rm "$tmp/nobody"
echo start >"$tmp/answer"
says "$(rex do catchup -s work)" "Started the catchup watcher"
until_ok test -e "$state" || fail "the watcher wasn't started from the prompt"
sleep 1
echo check >"$tmp/answer" # skips the list of other repos
says "$(rex do catchup -s work)" "my repo is up to date"
asked "my repo is up to date: ok"
says "$(rex do catchup_stop -s work)" "Stopped"
rm -f "$state" "$tmp/answer"
watcher="$tmp/config/rex-catchup/lua/rex-catchup/watch.lua" # the path that the add-on looks for
# listen: write down every notification. told TEXT [COUNT]: whether a notification
# starts with that text. COUNT is the exact number of them.
cat >"$tmp/listen.lua" <<EOF2
rex.on("terminal.desktop_notification", function(_, ev)
  local file = io.open("$tmp/notified", "a")
  file:write(ev.title, "|", ev.body, "\n")
  file:close()
end)
EOF2
listen() { rex do "$tmp/listen.lua" --all >/dev/null 2>&1 & listener=$!; }
told() { [ "$(grep -c "^$1" "$tmp/notified")" -ge 1 ] && [ "$(grep -c "^$1" "$tmp/notified")" = "${2:-$(grep -c "^$1" "$tmp/notified")}" ]; }
shown() { rex capture -s catchup | grep -q -e "$1"; }
not_shown() { ! shown "$1"; }
# select_repo NAME: select a repo in the tab with the keys.
select_repo() {
  until_ok shown "● $1 " || fail "$1 isn't behind: $(rex capture -s catchup)"
  sleep 1
  for _ in 1 2 3 4 5 6 7 8; do rex send-key -s catchup up >/dev/null; done
  for _ in 1 2 3 4 5 6 7 8; do
    sleep 0.5
    shown "^▌● $1 " && return
    rex send-key -s catchup down >/dev/null
  done
  fail "$1 wasn't selected: $(rex capture -s catchup)"
}
: >"$tmp/notified"
listen
sleep 1
rex new catchup --window catchup -- rex do "$watcher" --all own=true state="$state" away=999999 tick=1 interval=2 >/dev/null
until_ok grep -q '"name":"good"' "$state" || fail "a dead remote or a worktree hid a repo: $(cat "$state")"
[ ! -e "$tmp/ran" ] || fail "the watcher ran a command from a repo's folder"
label() { rex window ls -s catchup | grep -q "$1"; }
until_ok label '1 repo behind, 1 not checked' || fail "wrong label: $(rex window ls -s catchup)"
until_ok told 'good: t pushed 1 commit|eight$' || fail "no notification: $(cat "$tmp/notified")"
until_ok shown '● good  *1 new' || fail "good isn't in the tab: $(rex capture -s catchup)"
shown '│ eight  *t$' || fail "no commit in the tab: $(rex capture -s catchup)"
until_ok shown '^ Catchup  *1 of [0-9]* behind · 1 not checked$' || fail "wrong title: $(rex capture -s catchup)"
# A key opens the commits. The shortcut takes the selected repo.
tab=$(block catchup)
rex send-key -b "$tab" down >/dev/null
until_ok shown '^▌✗ dead' || fail "another repo wasn't selected: $(rex capture -s catchup)"
# The tab ignores a click right after the list changes.
click_good() {
  rex send -b "$tab" "$(printf '\033[<0;5;3M\033[<0;5;3m')"
  sleep 0.5
  shown '^▌● good'
}
until_ok click_good || fail "a click didn't select a repo: $(rex capture -s catchup)"
# Pasted text isn't a key.
rex send -b "$tab" "$(printf '\033[200~do')" >/dev/null
rex send -b "$tab" "$(printf 'd\033[201~')" >/dev/null
sleep 2
if grep -q '"changes":"block' "$state"; then fail "pasted text opened the changes"; fi
rex send-key -b "$tab" d >/dev/null
until_ok grep -q '"changes":"block' "$state" || fail "the changes weren't opened: $(rex capture -b "$tab")"
changes=$(grep -o '"changes":"[^"]*' "$state" | cut -d'"' -f4)
until_ok sh -c "rex capture -b $changes | grep -q '^    eight'" || fail "no commits: $(rex capture -b "$changes")"
echo no >"$tmp/answer"
rex do catchup --origin key -b "$tab" >/dev/null
asked '1 behind · good: pull copy no'
# The pane with the commits keeps its own repo.
tab_shows() { rex capture -b "$tab" | grep -q "$1"; }
rex send-key -b "$tab" down >/dev/null
until_ok tab_shows '^▌✗ dead' || fail "another repo wasn't selected: $(rex capture -b "$tab")"
rm "$tmp/asked"
rex do catchup --origin key -b "$changes" >/dev/null
asked '1 behind · good: pull copy no'
# The shortcut in the tab doesn't offer another repo if the selected one is up to date.
rex send-key -b "$tab" down >/dev/null
until_ok tab_shows '^▌✓ my repo' || fail "my repo wasn't selected: $(rex capture -b "$tab")"
rex do catchup --origin key -b "$tab" >/dev/null
asked 'my repo is up to date: ok'
rex send-key -b "$tab" up >/dev/null
rex send-key -b "$tab" up >/dev/null
until_ok tab_shows '^▌● good' || fail "good wasn't selected again: $(rex capture -b "$tab")"
rm "$tmp/answer"
sleep 1 # one that ends at once stays open
rex send-key -b "$changes" q >/dev/null
one_pane() { [ "$(rex block ls -s catchup | grep -c placed)" = 1 ]; }
until_ok one_pane || fail "the changes weren't closed: $(rex capture -b "$changes")"
# An agent at work there makes it check again and again.
printf '#!/bin/sh\necho >>"%s"\nexec git-upload-pack "$@"\n' "$tmp/checks" >"$tmp/upload-pack"
chmod +x "$tmp/upload-pack"
git -C "$tmp/good" config remote.origin.uploadpack "$tmp/upload-pack"
rex new busy -c "$tmp/good-worktree" -- /bin/sh -c 'printf "\033]7501;state=working:app=test\007"; sleep 600' >/dev/null
checked_again() { [ "$(wc -l <"$tmp/checks")" -ge 3 ]; }
until_ok checked_again || fail "a repo with a working agent wasn't checked again"
told 'good: ' 1 || fail "notified twice: $(cat "$tmp/notified")"
# The tab also shows when a check works again.
mv "$tmp/upload-pack" "$tmp/upload-pack-off"
until_ok shown 'Last check failed:' || fail "a failed check wasn't shown: $(rex capture -s catchup)"
mv "$tmp/upload-pack-off" "$tmp/upload-pack"
until_ok not_shown 'Last check failed:' || fail "a check that works again still counts as failed: $(rex capture -s catchup)"
rex kill busy >/dev/null

# The list offers the checkout that can be pulled. The repo leaves the list after that.
printf '%s\npull\n' "$tmp/good" >"$tmp/answer"
rex do catchup -s work >/dev/null
asked '1 behind · good: pull copy no'
is_behind good && fail "choosing a repo from the list didn't pull it"
gone() { ! grep -q '"name":"good"' "$state"; }
until_ok gone || fail "a repo that was pulled is still listed"
until_ok label '1 repo not checked' || fail "wrong label: $(rex window ls -s catchup)"
git -C "$tmp/dead" remote set-url origin "$tmp/origin.git"
until_ok label 'all clear' || fail "a remote that's back is still not checked"
until_ok shown '^ Catchup  *All caught up$' || fail "wrong title: $(rex capture -s catchup)"
rm "$tmp/answer"

# There's only one watcher and one session with its name.
watchers() { ps -ww -A -o command= | grep -F "$watcher" | grep -vc grep; }
one_watcher() { [ "$(watchers)" = 1 ]; }
no_watcher() { [ "$(watchers)" = 0 ]; }
says "$(rex do catchup_watch -s work)" "already running"
rm -f "$tmp/went"
rex do catchup_watch --origin key -s work >/dev/null
grep -q '^session.select session:.* window:' "$tmp/went" || fail "didn't go to the watcher's tab"
kill "$(grep -o '"pid":[0-9]*' "$state" | grep -o '[0-9]*')"
sleep 1
one_session() { [ "$(rex ls | grep -c '^catchup ')" = 1 ]; }
one_tab() { [ "$(rex window ls -s catchup | grep -c '^[0-9]')" = 1 ]; }
twice() {
  rex do catchup_watch -s work >/dev/null & first=$!
  rex do catchup_watch -s work >/dev/null & second=$!
  rex do catchup_watch -s work >/dev/null
  wait "$first" "$second"
  sleep 2
  until_ok one_watcher || fail "expected one watcher $1, not $(watchers)"
  until_ok one_session || fail "expected one catchup session $1: $(rex ls)"
  until_ok one_tab || fail "expected one tab $1: $(rex window ls -s catchup)"
}
twice "in the session that's there"
rex kill catchup >/dev/null
twice "in a new session"
# Stopping it closes only its pane. The rest of its session stays.
rex window new -s catchup --focus=false yours -- /bin/sh >/dev/null
says "$(rex do catchup_stop -s work)" "Stopped"
[ "$(watchers)" = 0 ] || fail "the watcher wasn't stopped"
one_tab || fail "expected one tab after stopping: $(rex window ls -s catchup)"
rex window ls -s catchup | grep -q yours || fail "stopping the watcher closed another tab"
says "$(rex do catchup_stop -s work)" "isn't running"
# Your session stays even if nothing else is in it.
rex kill catchup >/dev/null
rex do catchup_watch -s work >/dev/null
until_ok one_watcher || fail "the watcher didn't start again"
sleep 2
rex new mine -c "$tmp" -- /bin/sh >/dev/null
target=$(rex api call -s mine session.view '{}' | grep -o 'session:[0-9a-f-]*' | head -n 1)
yours=$(block mine)
tab=$(rex api call -s catchup session.view '{}' | grep -o '"window_id": *"window:[0-9a-f-]*"' | grep -o 'window:[0-9a-f-]*' | tail -n 1)
rex api call -s catchup session.transfer_window "{\"window_id\":\"$tab\",\"to_session_id\":\"$target\"}" >/dev/null || fail "couldn't move the watcher"
rex block close "$yours" >/dev/null
says "$(rex do catchup_stop -s work)" "Stopped"
rex ls | grep -q '^mine ' || fail "stopping the watcher closed your empty session"
rex kill mine >/dev/null
# A session that you made with that name isn't used.
rex kill catchup >/dev/null
rex new catchup --window yours -- /bin/sh >/dev/null
rex do catchup_watch -s work >/dev/null
until_ok one_watcher || fail "the watcher didn't start next to your session"
[ "$(rex ls | grep -c '^catchup ')" = 2 ] || fail "the watcher moved into your session: $(rex ls)"
sleep 2
says "$(rex do catchup_stop -s work)" "Stopped"
rex window ls -s catchup | grep -q yours || fail "stopping the watcher closed your session"
one_session || fail "stopping the watcher left its session: $(rex ls)"
rex kill catchup >/dev/null
rex do catchup_watch -s work >/dev/null
until_ok one_watcher || fail "the watcher didn't start again"
# It comes back with the server. Rex needs some time to notice what's running.
sleep 10
restart() {
  kill "$pid"; wait "$pid" 2>/dev/null || :
  until_ok test ! -e "$tmp/s" || rm -f "$tmp/s"
  rex server run --listen "$REX_SERVER" --state-dir "$tmp/server" \
    --config "$tmp/config/init.lua" >>"$tmp/log" 2>&1 &
  pid=$!
  until_ok rex --autostart=false ls || fail "the server didn't start again"
}
restart
until_ok one_watcher || fail "the watcher didn't come back with the server"
one_session || fail "expected one catchup session after a restart: $(rex ls)"
rex kill catchup >/dev/null
until_ok no_watcher || fail "the watcher still runs without its session"
# Stopping it never closes your session. The session that was made for it can be gone when
# Rex restarts.
rex do catchup_watch -s work >/dev/null
until_ok one_watcher || fail "the watcher didn't start again"
sleep 2
rex new mine -c "$tmp" -- /bin/sh >/dev/null
target=$(rex api call -s mine session.view '{}' | grep -o 'session:[0-9a-f-]*' | head -n 1)
yours=$(block mine)
tab=$(rex api call -s catchup session.view '{}' | grep -o '"window_id": *"window:[0-9a-f-]*"' | grep -o 'window:[0-9a-f-]*' | tail -n 1)
rex api call -s catchup session.transfer_window "{\"window_id\":\"$tab\",\"to_session_id\":\"$target\"}" >/dev/null || fail "couldn't move the watcher"
rex block close "$yours" >/dev/null
rex kill catchup >/dev/null 2>&1 || :
sleep 10
restart
until_ok one_watcher || fail "the moved watcher didn't come back with the server"
sleep 3
says "$(rex do catchup_stop -s work)" "Stopped"
rex ls | grep -q '^mine ' || fail "stopping the watcher after a restart closed your session"
rex kill mine >/dev/null
# It didn't start if the tab can't read the keyboard.
mkdir "$tmp/broken"
printf '#!/bin/sh\nexit 1\n' >"$tmp/broken/stty"
chmod +x "$tmp/broken/stty"
if out=$(rex do catchup_watch -s work 2>&1); then fail "started without a keyboard: $out"; fi
says "$out" "didn't start"
until_ok no_watcher || fail "a watcher without a keyboard still runs"
rm -r "$tmp/broken"
says "$(rex do catchup_watch -s work)" "Started"
says "$(rex do catchup_stop -s work)" "Stopped"
listen

# Notifications wait while you're away. This one is found in a worktree that's deleted
# before you're back.
mkdir "$tmp/bin"
cat >"$tmp/bin/ioreg" <<EOF2
#!/bin/sh
echo "\"HIDIdleTime\" = \$(cat "$tmp/idle")000000000"
EOF2
chmod +x "$tmp/bin/ioreg"
watch() { rex new catchup --window catchup -- /usr/bin/env PATH="$tmp/bin:$PATH" rex do "$watcher" --all state="$state" "$@" >/dev/null; }
echo 9999 >"$tmp/idle"
watch away=100 tick=1 interval=600
sleep 4
clone held
git -C "$tmp/held" worktree add -q "$tmp/held-worktree" -b feature
rex new held-worktree -c "$tmp/held-worktree" -- /bin/sh -c 'printf "\033]7501;state=working:app=test\007"; sleep 600' >/dev/null
until_ok grep -q '"name":"held"' "$state" || fail "nothing was checked while away"
if told 'held: '; then fail "notified while away: $(cat "$tmp/notified")"; fi
rex kill held-worktree >/dev/null
git -C "$tmp/held" worktree remove --force "$tmp/held-worktree"
echo 0 >"$tmp/idle"
until_ok told 'held: t pushed 1 commit|' || fail "a held notification was lost: $(cat "$tmp/notified")"

# Only repos on github.com are named to GitHub.
cat >"$tmp/slug.lua" <<EOF2
local slug = dofile("$here/lua/rex-catchup/shared.lua").slug
for url, want in pairs {
  ["git@github.com:acme/app.git"] = "acme/app", ["https://me@github.com/acme/app"] = "acme/app",
  ["ssh://git@github.com/acme/app"] = "acme/app", ["github.com:acme/app"] = "acme/app",
  ["git@notgithub.com:acme/app"] = false, ["https://git.example/github.com/acme/app"] = false,
  ["github.com/acme/app"] = false, ["file://github.com/acme/app"] = false,
  ["https://github.com.example/acme/app"] = false, ["https://github.com@git.example/acme/app"] = false,
} do
  if (slug(url) or false) ~= want then return "wrong for " .. url .. ": " .. tostring(slug(url)) end
end
return "right"
EOF2
says "$(rex do "$tmp/slug.lua")" "right"
rex kill catchup >/dev/null
# gh knows about commits on GitHub that aren't fetched yet. It gives the count, the
# subject, and the authors.
git clone -q "$tmp/origin.git" "$tmp/app"
git clone -q --bare "$tmp/origin.git" "$tmp/app.git"
git clone -q "$tmp/app.git" "$tmp/app-up"
git -C "$tmp/app-up" commit -q --allow-empty -m "only on GitHub"
git -C "$tmp/app-up" push -q origin main
printf '#!/bin/sh\n[ "$1" != -G ] || exit 1\nexec git upload-pack "%s"\n' "$tmp/app.git" >"$tmp/bin/fake-ssh"
printf '#!/bin/sh\n[ -e "%s" ] || exit 1\nprintf "3\\nScott Walkinshaw\\nFix it (#12)\\ncoding-agent[bot]\\nTest it\\nScott Walkinshaw\\nBreak it\\n"\n' "$tmp/signed-in" >"$tmp/bin/gh"
printf '#!/bin/sh\necho "$1" >"%s"\n' "$tmp/opened" >"$tmp/bin/open"
chmod +x "$tmp/bin/fake-ssh" "$tmp/bin/gh" "$tmp/bin/open"
git -C "$tmp/app" remote set-url origin git@github.com:acme/app.git
git -C "$tmp/app" config core.sshCommand "$tmp/bin/fake-ssh"
rex new app -c "$tmp/app" -- /bin/sh >/dev/null
touch "$tmp/signed-in"
rm "$state"
watch away=100 tick=1 interval=2
until_ok told 'app: Scott and coding-agent pushed 3 commits|Fix it (#12)' || fail "no authors from GitHub: $(cat "$tmp/notified")"
select_repo app
shown '^▌● app  *3 new' || fail "app isn't selected: $(rex capture -s catchup)"
shown 'Test it  *coding-agent$' || fail "no author for a commit: $(rex capture -s catchup)"
says "$(rex capture -s catchup --format=vt)" "https://github.com/acme/app/pull/12"
rex send-key -s catchup o >/dev/null # opens on this machine if no app is connected
until_ok test -s "$tmp/opened" || fail "nothing was opened"
says "$(cat "$tmp/opened")" "https://github.com/acme/app/compare/$(git -C "$tmp/app" rev-parse HEAD)...$(git -C "$tmp/app-up" rev-parse HEAD)"
rex kill app catchup >/dev/null

# The count is right after some of the commits were pulled by hand.
clone part
git -C "$tmp/part" reset -q --hard HEAD~1
rm "$state"
watch away=100 tick=1 interval=600
rex new part -c "$tmp/part" -- perl "$tmp/agent.pl" "$tmp/x" x working yes >/dev/null
until_ok told 'part: t pushed 2 commits|' || fail "no notification for part: $(cat "$tmp/notified")"
git -C "$tmp/part" merge -q --ff-only origin/main~1
until_ok grep -q '"count":1' "$state" || fail "the count is out of date: $(cat "$state")"
# The next watcher still knows about it and doesn't notify again.
rex kill part catchup >/dev/null
sleep 1
watch away=100 tick=1 interval=600
until_ok shown '^▌● part  *1 new' || fail "a new watcher forgot what was behind: $(rex capture -s catchup)"
sleep 2
told 'part: ' 1 || fail "a new watcher notified again: $(cat "$tmp/notified")"
# Return pulls it. A second Return during the pull does nothing.
echo pull >"$tmp/answer"
: >"$tmp/prompts"
rex send-key -s catchup enter >/dev/null
rex send-key -s catchup enter >/dev/null
until_ok shown '✓ part' || fail "Return didn't pull: $(rex capture -s catchup)"
until_ok shown '^ Pulled 1 commit into part' || fail "the tab doesn't say what was done: $(rex capture -s catchup)"
[ "$(grep -c 'behind · part' "$tmp/prompts")" = 1 ] || fail "asked twice: $(cat "$tmp/prompts")"
rm "$tmp/answer"

# A repo is checked in another worktree if the first one is deleted.
clone main-tree
git -C "$tmp/main-tree" merge -q --ff-only origin/main
git -C "$tmp/main-tree" worktree add -q "$tmp/agent-tree" -b agent
rex new tree -c "$tmp/agent-tree" -- perl "$tmp/agent.pl" "$tmp/x" x working yes >/dev/null
until_ok shown '✓ agent-tree' || fail "the worktree wasn't checked: $(rex capture -s catchup)"
rex kill tree >/dev/null
git -C "$tmp/main-tree" worktree remove --force "$tmp/agent-tree"
until_ok shown '✓ main-tree' || fail "the tab still shows the deleted worktree: $(rex capture -s catchup)"
new_commit "after the worktree"
rex send-key -s catchup r >/dev/null
until_ok shown '● main-tree  *' || fail "a deleted worktree hid new commits: $(rex capture -s catchup)"
until_ok told 'main-tree: ' 1 || fail "no notification for main-tree: $(cat "$tmp/notified")"
rex kill catchup >/dev/null
sleep 1
# A stopped watcher can leave the pane with the changes open. The next one closes it.
rex do catchup_watch -s work >/dev/null
until_ok shown '● main-tree  *' || fail "main-tree isn't in the tab: $(rex capture -s catchup)"
sleep 2
tab=$(grep -o '"block":"[^"]*' "$state" | cut -d'"' -f4)
rex send-key -b "$tab" d >/dev/null
until_ok grep -q '"changes":"block' "$state" || fail "the changes weren't opened: $(rex capture -b "$tab")"
rex block close "$tab" >/dev/null
sleep 1
rex do catchup_watch -s work >/dev/null
until_ok one_pane || fail "the old changes weren't closed: $(rex block ls -s catchup)"
until_ok shown '● main-tree  *' || fail "main-tree isn't in the tab: $(rex capture -s catchup)"
# Return can give the note to an agent. It says where the note is if no app can go
# there.
rex new helper -c "$tmp/main-tree" -- perl "$tmp/agent.pl" "$tmp/x" helper idle yes >/dev/null
sleep 2
select_repo main-tree
echo tell >"$tmp/answer"
rex send-key -s catchup enter >/dev/null
until_ok shown 'Pulled .* into main-tree. The note is in the prompt of helper' ||
  fail "the tab doesn't say where the note is: $(rex capture -s catchup)"
rm "$tmp/answer"
rex kill helper catchup >/dev/null
watch away=100 tick=1 interval=600

# It doesn't promise a pull that local commits prevent.
clone ahead
git -C "$tmp/ahead" commit -q --allow-empty -m "only here"
rex new ahead -c "$tmp/ahead" -- perl "$tmp/agent.pl" "$tmp/x" x working yes >/dev/null
select_repo ahead
until_ok shown 'You have local commits$' || fail "wrong hint: $(rex capture -s catchup)"
until_ok told 'ahead: .*you have local commits$' || fail "wrong hint: $(cat "$tmp/notified")"

rex kill catchup >/dev/null

for id in $(rex ls | awk 'NR > 1 && $1 != "work" { print $2 }'); do rex kill "$id" >/dev/null; done
# A commit is news again if the remote went back in between.
git clone -q --bare "$tmp/origin.git" "$tmp/again.git"
git clone -q "$tmp/again.git" "$tmp/again"
git -C "$tmp/again" reset -q --hard HEAD~1
rex new again -c "$tmp/again" -- /bin/sh >/dev/null
rm -f "$state"
watch away=999999 tick=600 interval=1 # no tick runs during this part
until_ok told 'again: ' 1 || fail "no notification for again: $(cat "$tmp/notified")"
latest=$(git -C "$tmp/again.git" rev-parse main)
git -C "$tmp/again.git" update-ref refs/heads/main main~1
sleep 1
rex send-key -s catchup r >/dev/null
until_ok shown '✓ again' || fail "again is still behind: $(rex capture -s catchup)"
git -C "$tmp/again.git" update-ref refs/heads/main "$latest"
sleep 1
rex send-key -s catchup r >/dev/null
until_ok told 'again: ' 2 || fail "the same commit wasn't news again: $(cat "$tmp/notified")"
# main has the commits and the checkout doesn't.
git -C "$tmp/again" checkout -q -b mine
rex do catchup -s again dir="$tmp/again" yes=true >/dev/null
until_ok shown '✓ again' || fail "main wasn't updated: $(rex capture -s catchup)"
sleep 1
rex send-key -s catchup down >/dev/null
until_ok shown "This checkout doesn't have the latest" || fail "didn't say that the checkout is behind: $(rex capture -s catchup)"
# Return offers a note for your agent there.
until_ok shown '↵ Catch up' || fail "no key to catch up the checkout: $(rex capture -s catchup)"
echo no >"$tmp/answer"
: >"$tmp/prompts"
rex send-key -s catchup enter >/dev/null
until_ok grep -q '^On mine · again$' "$tmp/prompts" || fail "Return didn't ask about the checkout: $(cat "$tmp/prompts")"
rm "$tmp/answer"
sleep 2
# A click on a key doesn't do what the key that takes its place does.
git -C "$tmp/again" checkout -q main
rex send-key -s catchup r >/dev/null
until_ok not_shown '↵ Catch up' || fail "main can't be caught up: $(rex capture -s catchup)"
sleep 1
git -C "$tmp/again" checkout -q mine
echo no >"$tmp/answer"
: >"$tmp/prompts"
last=$(rex capture -s catchup | grep -n 'Check now' | cut -d: -f1)
rex send -s catchup "$(printf 'r\033[<0;3;%dM\033[<0;3;%dm' "$last" "$last")" >/dev/null
until_ok shown '↵ Catch up' || fail "no key to catch up after a switch: $(rex capture -s catchup)"
sleep 3
[ ! -s "$tmp/prompts" ] || fail "a click on Check now opened a prompt: $(cat "$tmp/prompts")"
rm "$tmp/answer"
git -C "$tmp/again" checkout -q -B main HEAD
rex send-key -s catchup r >/dev/null
until_ok shown '● again' || fail "again isn't behind: $(rex capture -s catchup)"
# The tab shows a pull at once and not only at the next tick.
rex do catchup -s again dir="$tmp/again" yes=true >/dev/null
sleep 3
shown '✓ again' || fail "the tab doesn't know about a pull: $(rex capture -s catchup)"
# You say no to a pull before the watcher knows about it. That needs no notification.
git clone -q "$tmp/again.git" "$tmp/again-up"
git -C "$tmp/again-up" commit -q --allow-empty -m "you saw this"
git -C "$tmp/again-up" push -q origin main
catchup again no >/dev/null
until_ok shown '● again' || fail "the tab doesn't know what the prompt showed: $(rex capture -s catchup)"
sleep 2
told 'again: ' 2 || fail "notified about a commit that you said no to: $(cat "$tmp/notified")"
git -C "$tmp/again-up" commit -q --allow-empty -m "and this"
git -C "$tmp/again-up" push -q origin main
catchup again no >/dev/null
until_ok shown '● again  *[2-9] new' || fail "the tab doesn't know the second commit: $(rex capture -s catchup)"
sleep 2
told 'again: ' 2 || fail "notified about an older commit again: $(cat "$tmp/notified")"
# The watcher finds this one while the prompt shows it.
git -C "$tmp/again-up" commit -q --allow-empty -m "in the prompt"
git -C "$tmp/again-up" push -q origin main
echo "sleep 2; rex send-key -s catchup r; sleep 2" >"$tmp/during"
catchup again no >/dev/null
rm "$tmp/during"
sleep 2
told 'again: ' 2 || fail "notified about a commit that a prompt already showed: $(cat "$tmp/notified")"
# You said no to it. A second prompt that nobody sees doesn't change that.
touch "$tmp/nobody"
catchup again no >/dev/null
rm "$tmp/nobody"
sleep 2
told 'again: ' 2 || fail "a second prompt brought back a notification: $(cat "$tmp/notified")"
# You leave the prompt for an old commit open until after the next notification. The
# second time you were also notified about the old one.
git -C "$tmp/again-up" commit -q --allow-empty -m "older"
git -C "$tmp/again-up" push -q origin main
for total in 3 4; do
  cat >"$tmp/during" <<EOF2
sleep 2
git -C "$tmp/again-up" commit -q --allow-empty -m "newer $total"
git -C "$tmp/again-up" push -q origin main
rex send-key -s catchup r
sleep 3
EOF2
  catchup again no >/dev/null
  rm "$tmp/during"
  sleep 2
  rex send-key -s catchup r >/dev/null
  sleep 3
  told 'again: ' $total || fail "expected $total notifications: $(cat "$tmp/notified")"
done
# Nobody can see this prompt. The notification still comes.
git -C "$tmp/again-up" commit -q --allow-empty -m "nobody saw this"
git -C "$tmp/again-up" push -q origin main
touch "$tmp/nobody"
catchup again no >/dev/null
rm "$tmp/nobody"
sleep 2
rex send-key -s catchup r >/dev/null
until_ok told 'again: ' 5 || fail "a prompt that nobody saw hid a notification: $(cat "$tmp/notified")"
rex kill again >/dev/null

# There's nothing to check.
rex kill catchup work >/dev/null
rex new empty -c "$tmp" -- /bin/sh >/dev/null
rm -f "$state"
watch away=999999 tick=1 interval=600
until_ok label 'no repos yet' || fail "wrong label without repos: $(rex window ls -s catchup)"
rex do catchup -s empty >/dev/null
asked 'No repos yet. Work in one first.: ok'
# It says why a repo isn't in the list.
git init -q -b main "$tmp/lonely"
rex new lonely -c "$tmp/lonely" -- /bin/sh >/dev/null
rex send-key -s catchup r >/dev/null
until_ok shown 'lonely has no remote' || fail "didn't say what is missing: $(rex capture -s catchup)"
git -C "$tmp/lonely" remote add origin "$tmp/origin.git"
rex send-key -s catchup r >/dev/null
until_ok shown '● lonely' || fail "r didn't find a new repo: $(rex capture -s catchup)"
rex kill catchup lonely >/dev/null
rex kill empty >/dev/null
clone two
rex new two -c "$tmp/two" -- /bin/sh >/dev/null
rm -f "$state"
watch away=999999 tick=1 interval=600
until_ok shown '● two' || fail "two isn't behind: $(rex capture -s catchup)"
# The tab knows about newer commits that you fetched.
git -C "$tmp/two" pull -q
until_ok shown '✓ two' || fail "two wasn't pulled: $(rex capture -s catchup)"
new_commit "fetched by hand"
git -C "$tmp/two" fetch -q
until_ok shown '● two  *1 new' || fail "a fetch wasn't noticed: $(rex capture -s catchup)"
until_ok told 'two: t pushed 1 commit|fetched by hand' || fail "no notification after a fetch: $(cat "$tmp/notified")"

# A warning names the wrong options. The rest of the config still loads.
cat >"$tmp/config/wrong.lua" <<'EOF2'
require("rex-catchup").setup { interval = "10m", away = 0, intervall = 5 }
require("rex-catchup").setup("alt+cmd+p")
EOF2
check=$(rex config check "$tmp/config/wrong.lua" 2>&1) || fail "wrong options stopped the config: $check"
for text in interval_must_not_be_a_string away_must_be_more_than_0 there_is_no_option_intervall setup_needs_a_table; do
  says "$check" "$text"
done
echo ok
