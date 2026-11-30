#!/bin/sh
# Stop the services that scripts/up.sh started and close their tmux session.
set -eu

session=telco

if tmux has-session -t "$session" 2>/dev/null; then
    # Ctrl-C in every pane, so each service shuts down as it would by hand.
    for pane in $(tmux list-panes -s -t "$session" -F '#{pane_id}'); do
        tmux send-keys -t "$pane" C-c
    done
    sleep 2
    tmux kill-session -t "$session"
fi
