# admin_tools

Small scripts for looking after Kubuntu laptops, mostly with Claude
Code's help.  Each one explains itself at the top of the file.

| File | What it does |
|---|---|
| `run_claude.sh` | Runs Claude Code on one of several Claude accounts, keeps an AI context folder the same on two machines (`mirror`), and lets Claude on one laptop take charge of another over `ssh` (`target`). |
| `backup.sh` | Backs up the whole system disk to a USB stick with `rsync`, showing progress. |
| `bin/90-wifi-mode` | NetworkManager dispatcher script: runs a Wi-Fi hotspot while a wired connection is up. |
| `bin/display-layout` | Mirrors the laptop panel and an HDMI monitor on KDE Plasma under X11 (does nothing on Wayland). |
| `bin/controller-sudo` | `sudo controller-sudo enable` lets you use `sudo` without a password while another machine drives an upgrade over `ssh`; `disable` takes it away again. |
| `sshd-key-only.conf` | SSH server settings that allow keys only, never passwords. |

## `run_claude`

Link it into your `PATH`:

    ln -s "$PWD/run_claude.sh" ~/.local/bin/run_claude
    run_claude --help
    run_claude --test        # tests it in a throwaway folder

Each account is named after the card that pays for it.  The accounts
are listed in `~/.config/run_claude/accounts` (kept private, mode 600);
`run_claude add CARD EMAIL LAST4` adds one.  Each gets its own Claude
Code settings folder, `~/.claude-CARD/`, sharing past sessions, memory,
settings and skills through `~/.claude/`.

`mirror` and `target` read `~/.config/run_claude/config`:

    admin notes/admin        # the folder Claude works in (under $HOME)
    mirror src/my_tools      # more folders to keep the same (optional)

### Taking charge of another laptop

`run_claude CARD target NAME`, run on one laptop (CONTROLLER), makes
`ssh target` reach laptop NAME (TARGET), then starts Claude in the
admin folder, told to read its `Next_Step.md`.  Claude gets the two
names in the environment variables `UPGRADE_TARGET` and
`UPGRADE_CONTROLLER`, so the notes never need to name the machines.

* If NAME's own system answers `ssh`, it uses that, after syncing the
  admin folder with `mirror`.
* If not, it prints one line to type on NAME booted from a Kubuntu USB
  drive ("Try Kubuntu"): `nc CONTROLLER.local 4444 | sudo bash`.  That
  runs a short script, once, which installs an SSH server that lets in
  only CONTROLLER's key and mounts NAME's own disk read only at
  `/mnt/laptop`.  From then on everything goes over `ssh`.  Use it only
  on a network you trust: for that minute, whatever arrives on the port
  runs as root.

For Claude to do the work, `sudo` on TARGET has to work without a
password (`sudo bin/controller-sudo enable` on TARGET, and `disable`
afterwards), and
`tmux` there keeps long jobs running if the connection drops.

## License

MIT No Attribution; see `LICENSE`.
