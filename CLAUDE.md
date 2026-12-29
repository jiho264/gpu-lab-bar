# gpu-lab-bar

macOS menu bar app (single Swift file, `Sources/main.swift`) showing the GPU servers: per-GPU temperature/utilization/power/memory/user, CPU package temperature, 5-minute average load and power and Slurm jobs.

- Meant to be **public** like the sibling tools: no server names, user names or e-mail addresses in files or history; commits use the GitHub noreply identity set in the repo's local git config.
- Live copy: `~/Applications/GpuLabBar.app`, started by LaunchAgent `io.github.gpu-lab-bar`. Server list: `~/.config/gpu-lab-bar/hosts` (not in the repo), `alias [hot-limit]`; the limits are the widget's own, set by the user, and need not match the notification monitor's.
- One long-running ssh session per server (`Feed`) runs a read-only loop (`probe` in `main.swift`): a reading every 1 s while the menu is open, 5 s while closed (`squeue` every 2 s / 10 s). The app switches the speed by writing `fast`/`slow` to the session; the loop exits when stdin closes. A silent session is dropped after 20 s and reconnected. It is meant to look like a live terminal: do not replace it with slow polling or log reading.
- Menu bar (`barImage`, `Server.state`): server names; white idle, green in use, red hot or GPU query failing, grey no ssh connection (colours chosen by the user). The click panel is separate; the user asked to keep it as it is when the bar changed.
- "Terminal ↗" button next to each name in the panel (`openTerminal`): writes `~/.cache/gpu-lab-bar/ssh-<host>.command` and opens it, so no Automation permission is needed.
- Job id of a GPU process: cgroup name, else `scontrol listpids` (some servers' cgroups do not carry it). A process with neither is shown as "outside Slurm".
- 5-minute averages are kept in memory only, so they start over after a restart.
- Change + test: edit, `./install.sh`, then `cat ~/.cache/gpu-lab-bar/last` (latest values and reading counts of the running app). `GpuLabBar --once` prints a fresh reading, `--render file.png` draws the menu content and `--render-bar file.png` the menu bar image (screen capture permission is not granted, so check the menu that way).
