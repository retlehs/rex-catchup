# Docs

- [Actions](#actions)
- [When it checks a repo](#when-it-checks-a-repo)
- [What it does to your repos](#what-it-does-to-your-repos)
- [On a feature branch](#on-a-feature-branch)
- [Agents](#agents)
- [Scripts](#scripts)
- [Update](#update)
- [Troubleshooting](#troubleshooting)
- [Limits](#limits)

## Actions

| Action | In the command palette | What it does |
| --- | --- | --- |
| `catchup` | Git: Catch Up… | Lists the repos that are behind and pulls the one you pick. It checks the repo in the current pane if no other repo is behind. |
| `catchup_watch` | Git: Open Catchup | Goes to the watcher's tab. Starts the watcher if it isn't running. |
| `catchup_stop` | Git: Stop Catchup Watcher | Stops the watcher and closes its pane. |

The watcher runs in its own session named `catchup`. Its tab shows how many repos are behind and the time of its last update: `2 repos behind · 14:05`. It also counts repos that it couldn't check: `1 repo not checked · 14:05`. The watcher isn't running if the time stops moving.

The tab lists your repos. The repos that are behind come first. The new commits of the selected repo are next to the list.

| Key | What it does |
| --- | --- |
| <kbd>↑</kbd> <kbd>↓</kbd> | Selects a repo |
| <kbd>Return</kbd> | Catches up the selected repo if it's behind or if your branch doesn't have the latest commits. The shortcut does the same in this tab. It also works if the repo is up to date. The shortcut also takes you to the agent when you give it a note. <kbd>Return</kbd> can only do that if Remote Control is on in Rex and one app is connected. It tells you where the note is if it can't take you there. |
| <kbd>d</kbd> | Opens the commits from the last check and their diff in a pane below. A pull also brings any newer commits. Press <kbd>q</kbd> to close it. |
| <kbd>o</kbd> | Opens the new commits on GitHub |
| <kbd>r</kbd> | Checks all the repos in the list now |

You can also click a repo or a key. The watcher stops if you close the tab. Pick **Git: Open Catchup** to open it again. It still knows which repos were behind.

## When it checks a repo

- An agent starts to work in it or keeps working in it.
- You run a command in it, `cd` into it, or go to its tab.
- You come back after 10 minutes away. The watcher asks macOS how long there was no input. It then checks the active tab of each session within about 30 seconds.

The watcher checks a repo at most once every 10 minutes. It can check sooner when you come back. It can try again after a minute if a check failed. The wait gets longer after each failure and stops at 10 minutes. Press <kbd>r</kbd> in the tab to check right away. It doesn't check repos that you don't use unless their last check failed.

You get one notification each time the remote branch changes. Notifications wait for you while you're away. They don't repeat when the watcher restarts.

## What it does to your repos

**The watcher changes nothing.** It uses `git ls-remote` to ask `origin` for the default branch and its latest commit. It compares that commit with your local branches. It doesn't fetch. It can use `gh` for repos on github.com to get the number of new commits, their authors, and their subjects. This sends the name of the repo and two commit IDs to GitHub. The notification names the authors of the commits. The person who pushed or merged them can be someone else.

**The shortcut fetches.** <kbd>d</kbd> in the watcher's tab also fetches if you don't have the commits yet. Both get the default branch from `origin` before they show you anything. This updates `origin/main` and can add new tags. Your files and local branches don't change.

**A pull is `git merge --ff-only`.** It doesn't happen if:

- You have uncommitted changes to tracked files.
- You have local commits that aren't on the remote.
- A merge, rebase, cherry-pick, revert, or `git am` isn't finished.
- It would overwrite an untracked or ignored file such as `.env`.
- It would remove a submodule or replace it with a file.
- The branch changed while the prompt was open.
- More than one worktree is on the branch.

Your Git hooks run with the `PATH` of your login shell. They don't find programs that only an interactive shell adds in a file such as `.zshrc`. You don't see errors from a `post-merge` hook.

## On a feature branch

You get other choices when you're not on the default branch:

- **Update main** moves your local `main` to the latest commit. Your files and your branch don't change. You can use it with uncommitted changes. You don't get this choice if `main` has local commits or if another worktree is on it.
- **Ask the agent to bring them in** writes a note that asks your agent to add the new commits to your branch. The agent uses a merge or a rebase to match the repo.

## Agents

An agent counts as waiting if it reports that it's idle and you could type in its prompt.

- **Pull and tell the agent** pulls and goes to the agent. It writes a note in the agent's prompt with the range of the new commits. The note asks the agent to check that its work still fits.
- **Ask the agent to bring them in** appears when uncommitted changes or local commits are in the way. The note asks the agent to add the new commits and keep all your work. It tells the agent to ask before it discards anything and not to push.
- **Copy a note for your agent** appears when no agent is waiting. It also appears if your agent doesn't report its status. OpenCode is one example.

You press Return to send the note. rex-catchup never sends it. The note goes after any text that you already typed. The note can get lost if one of the agent's menus is open. Close the menu and tell the agent to look at the new commits.

More than one agent can be waiting. rex-catchup uses the one in the current pane or asks you which one.

You get a warning before a pull if an agent is working in the repo or waiting for your answer. **Not now** is then the first choice. You can also pull and copy a note to give the agent later. You don't get a warning about an agent that doesn't report its status.

## Scripts

```sh
rex do catchup dir=/path/to/repo yes=true
```

| Argument | What it does |
| --- | --- |
| `dir` | The absolute path of the repo |
| `yes=true` | Pulls without asking. It still doesn't pull if something is in the way. It only updates your local `main` if you're on a feature branch. |
| `force=true` | Pulls even if an agent in another pane is active in the repo |

Tell your agent to pull only when you ask if you let it use this.

## Update

```sh
git -C ~/.config/rex/rex-catchup pull # or: amber update --plain retlehs/rex-catchup
rex config reload
rex do catchup_stop
rex do catchup_watch
```

`amber clean` deletes Amber's copy after you uninstall.

## Troubleshooting

**No notifications.** Keep the watcher's tab in the background. Rex doesn't notify you from a tab that's on screen. Check that **Terminal notifications** is on in Settings > Notifications in Rex. Check that macOS allows notifications from Rex.

**A notification doesn't say who pushed.** Sign in to `gh`. The remote has to be on github.com. You only get the count if there are more than 250 new commits.

**"can't reach origin" or "not checked".** Open the watcher's tab and select the repo to see why it says "not checked". Check your network or VPN if the host can't be found. Use an SSH agent or a saved credential if the sign-in failed. Git can't ask for a password here. Set `SSH_AUTH_SOCK` in a file for login shells such as `.zprofile` if you set it yourself.

**"the fetch took too long".** The shortcut gives a fetch 7 seconds. Run `git fetch` in the repo and try again.

**"Still pulling".** The pull takes more than 5 seconds and continues in the background. A script gets an error. Run `git status` in a moment.

**A wrong option.** `rex config check` shows a warning with `rex-catchup` and a reason such as `away_must_be_more_than_0`. rex-catchup then uses the default. A wrong key in `shortcut` is an error that stops Rex from loading your config. Set the option `rex` to the path of the Rex program if Rex can't find it.

## Limits

- It only looks at the default branch of the remote named `origin`. This is usually your fork and not the upstream repo if you work in a fork.
- All worktrees of a clone count as one repo.
- It ignores submodules. A pull doesn't update them. Run `git submodule update` if you need to.
- It can't pull in a session on another host. It only runs on macOS.
- Very fast commands such as `ls` don't start a check.
- It runs Git in the repos you go into. Check that you trust a downloaded archive if it has a `.git` directory in it. Repos that you clone are fine.

## Development

`sh test/smoke.sh` runs all the tests on its own Rex server. It doesn't touch yours.
