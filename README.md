<img src="icon.png" alt="cmds icon: a hand-drawn >-< face in a box" width="128">

# cmds

A small Windows app that saves the commands you always forget, and starts or stops them with one click.

Save a command once with its folder, then press ▶. No more opening a terminal and typing `cd` every time you turn on your laptop.

## Features

- **Start and stop** each command, a whole group, or everything
- **Status** for each command: Running, Starting, Stopped, Exited, Done or Failed
- **Live logs** while a command runs
- **Several steps in one command**, run in order, stopping at the first one that fails
- **Groups** to keep a project's commands together
- **Choice of shell**: Command Prompt, Windows PowerShell, PowerShell 7, Git Bash or WSL. Only the ones on your computer are offered
- **SSH key** setting for commands that start with `ssh`
- **Search** by name, command or group

## Requirements

Windows 10 or 11. It uses Windows PowerShell 5.1, which is already installed. There is nothing else to install.

## How to use

1. Download or clone this repo.
2. Double-click `cmds.bat`.
3. Click **Add command** and fill in the form.

To start with some examples, copy `commands.example.json` to `commands.json` before you open the app.

## Your commands

They are saved in `commands.json`, next to the app. Git ignores this file, because it can hold your server names and folder paths.

| Field | Needed | What it is |
|---|---|---|
| `name` | yes | Name shown in the list |
| `folder` | yes | Folder the command runs in |
| `command` | yes | One step per line. Lines starting with `#` are notes |
| `group` | no | Commands with the same group are shown together |
| `shell` | no | `cmd` (default), `powershell`, `pwsh`, `bash` or `wsl` |
| `sshKey` | no | Path to a key file, or the folder it is in. Never paste the key itself |
| `port` | no | Used to tell if the command is running |
| `url` | no | Page to open. Uses `http://localhost:<port>` when empty |

## Good to know

- Closing the window does not stop your commands. Press ■ or **Stop all** first.
- A group starts its commands in list order, so put a database above the app that needs it.
- Stop never closes Docker Desktop, WSL or Windows itself, even if one of them holds the port. Use `docker compose stop` for containers.
- A key with a passphrase only works through `ssh-agent`, because commands run hidden and cannot ask for it.

## Files

| File | What it is |
|---|---|
| `launcher.ps1` | The app |
| `cmds.bat` | Opens the app |
| `cmds.ico` | App icon |
| `icon.png` | The same icon, shown in this README |
| `commands.example.json` | Example commands |
| `logs/` | Output of your commands, created by the app |
