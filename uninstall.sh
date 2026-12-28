#!/bin/zsh
# Stop GpuLabBar and remove the app, its LaunchAgent and cache. The hosts file is kept.
LABEL=io.github.gpu-lab-bar
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null
rm -rf "$HOME/Applications/GpuLabBar.app" "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/.cache/gpu-lab-bar"
echo "removed (kept ~/.config/gpu-lab-bar/hosts)"
