# gpu-lab-bar

A macOS menu bar widget for a handful of GPU servers, over plain ssh. Nothing is installed on the servers.

- Menu bar: the server names in two rows. White: idle. Green: in use. Red: hot (every GPU at or above its limit) or the GPU query fails. Grey: no ssh connection, or no answer yet.
- Click: a "Terminal ↗" button per server opens Terminal with `ssh user@server`; for every server, each GPU's temperature, utilization, power, memory and user; CPU package temperature; 5-minute average load and total GPU power; Slurm jobs with user and run time.

## Requirements

- macOS with the Swift command line tools.
- ssh key login to each server through an alias in `~/.ssh/config`.
- On the servers: Linux, `nvidia-smi`, and optionally Slurm.

## Install

```sh
./install.sh   # first run creates ~/.config/gpu-lab-bar/hosts
./install.sh   # after editing that file
```

Remove with `./uninstall.sh`.
