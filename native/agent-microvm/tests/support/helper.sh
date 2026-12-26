#!/bin/sh
# Stands in for virtiofsd: tells the FIFO beside the run folder that the launcher started
# it, and never opens its socket.
folder=$(dirname "${1#--socket-path=}")
echo started > "$(dirname "$folder")/started"
exec sleep 60
