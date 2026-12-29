# rex-catchup

An add-on for [Rex](https://www.superlogical.com/rex/docs) that notifies you when a teammate or agent pushes to `main`. Press <kbd>⌥⌘P</kbd> to pull:

![Rex with an agent at work in acme-api. A notification says that Scott and Codex pushed to acme-api. The sidebar says 1 repo behind.](.github/images/notification.png)

rex-catchup checks a repo when you or an agent use it. It waits 10 minutes before it checks the same repo again.

Pick **Git: Open Catchup** in the command palette to see the new commits:

![The Catchup tab lists three repos. Scott and Codex pushed 2 commits to acme-api, and the diff of the latest one is open below.](.github/images/tab.png)

You can also tell your coding agent what changed when you pull:

![A prompt for acme-api, which is 2 commits behind. The first choice is to pull and tell the agent, the second one is only to pull, and the last one is Not now.](.github/images/pull.png)

rex-catchup writes a note in the agent's prompt. The note asks the agent to look at the diff and check that its work still fits. Press Return to send it.

## Install

rex-catchup only runs on macOS. Sign in to the [GitHub CLI](https://cli.github.com) to see names and commit messages in notifications.

```sh
git clone https://github.com/retlehs/rex-catchup ~/.config/rex/rex-catchup
```

Add this to `~/.config/rex/init.lua`:

```lua
require("rex-catchup").setup()
```

Then reload Rex and start the watcher. You only need to do this once. The watcher starts again when Rex restarts.

```sh
rex config check && rex config reload
rex do catchup_watch
```

<details>
<summary>Install with Amber</summary>

Add this to `plugins` in `amber.setup`:

```lua
{ "retlehs/rex-catchup", version = "^0.1.0", opts = {} }
```

```sh
rex config reload
amber install --plain
rex do catchup_watch
```

</details>

## Safety

- It only pulls when you tell it to. Every pull is a fast-forward.
- It never stashes, rebases, pushes, or switches branches.
- It doesn't pull if you have uncommitted changes, local commits, or an unfinished merge or rebase.
- It doesn't overwrite untracked files like `.env`.
- It tells you why it can't pull. Your agent can help if uncommitted changes or local commits are in the way.
- It can update your local `main` while you're on a feature branch. Your files don't change.
- It warns you before a pull if an agent is busy in the repo.

## Agents

rex-catchup works with agents that [report their status](https://www.superlogical.com/rex/docs/build/program-status) to Rex, such as Amp, Claude Code, Codex, and Pi. You can copy the note for other agents.

## On your iPhone

Pick **Git: Catch Up…** in the command palette of [Rex for iOS](https://apps.apple.com/us/app/rex-by-superlogical/id6813649254):

![Two iPhones with Rex. The first one shows the Catchup tab, with 2 new commits from Scott and Codex. The second one shows the choices for a pull.](.github/images/phone.png)

## Options

These are the defaults:

```lua
require("rex-catchup").setup {
  shortcut = "alt+cmd+p", -- false for no shortcut
  interval = 600,         -- minimum seconds between checks of one repo
  away = 600,             -- seconds without input before notifications wait for you
}
```

Restart the watcher after you change an option or update rex-catchup:

```sh
rex config reload
rex do catchup_stop
rex do catchup_watch
```

## Uninstall

Run `rex do catchup_stop`, remove the `require` line, and run `rex config reload`. Then delete `~/.config/rex/rex-catchup` and `~/.local/state/rex-catchup`.

## More

See [the docs](DOCS.md) for scripts, updates, limits, and troubleshooting.