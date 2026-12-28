# gpu-lab-bar

A macOS menu bar widget for a handful of GPU servers, over plain ssh. Nothing is installed on the servers.

- Menu bar: GPUs in use / total, and the hottest GPU temperature (red when a server is hot).
- Click: for every server, each GPU's temperature, utilization, power, memory and user; CPU package and core/CCD temperatures; 5-minute average utilization and total GPU power; Slurm jobs with user and run time.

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
