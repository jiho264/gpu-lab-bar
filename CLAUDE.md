# gpu-lab-bar

macOS menu bar app (single Swift file, `Sources/main.swift`) showing the GPU servers: per-GPU temperature/utilization/power/memory/user, CPU temperatures, 5-minute averages and Slurm jobs.

- Meant to be **public** like the sibling tools: no server names, user names or e-mail addresses in files or history; commits use the GitHub noreply identity set in the repo's local git config.
- Live copy: `~/Applications/GpuLabBar.app`, started by LaunchAgent `io.github.gpu-lab-bar`. Server list: `~/.config/gpu-lab-bar/hosts` (not in the repo), `alias [hot-limit]`; keep the limits in step with gpu-ntfy-monitor's `LIMIT`.
- Every 15 s it sends one read-only script (`probe` in `main.swift`) to each server over ssh; connections are reused (ControlMaster, sockets in `~/.cache/gpu-lab-bar/`).
- Job id of a GPU process: cgroup name, else `scontrol listpids` (some servers' cgroups do not carry it). A process with neither is shown as "outside Slurm".
- 5-minute averages are kept in memory only, so they start over after a restart.
- Change + test: edit, `./install.sh`, then `cat ~/.cache/gpu-lab-bar/last` (answers seen by the running app). `GpuLabBar --once` prints a fresh reading, `--render file.png` draws the menu content (screen capture permission is not granted, so check the menu that way).
