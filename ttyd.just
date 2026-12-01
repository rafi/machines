# ttyd for remote viewing
# serve: runs in the foreground until Ctrl-C. It starts ttyd on this
# laptop's loopback and opens an SSH remote forward to the node (through the
# server, like `just moshi login`), so the cluster can reach it. Authelia
# logs the user in at the Gateway and ttyd trusts the Remote-User header it
# sets: see kubernetes/README.md for the node's side.
# Values from pass are never printed.
#
# - Auth proxy: https://github.com/tsl0922/ttyd/wiki/Auth-Proxy
#

_default:
	@just --list ttyd --unsorted

# One laptop at a time: the node's port is taken while another laptop's
# forward is up, and the second `serve` fails instead of replacing it.
# The browser attaches to your tmux session (start one first). -W lets it
# type, -O refuses cross-site WebSocket origins.
# target: another ssh target for the node (default: ssh://$USER@s.<domain>:443).
[doc('Serve a local tmux session at tty.<domain> until Ctrl-C')]
[script]
serve target='':
	#!/usr/bin/env bash
	set -euo pipefail
	tmux has-session 2>/dev/null || { echo >&2 "no tmux session to attach to: start one first"; exit 1; }
	ttyd -i 127.0.0.1 -p 7681 -H Remote-User \
		-t fontSize=20 -t "fontFamily=PragmataPro Mono Liga" \
		-t enableSixel=true \
		-O tmux attach &
	trap 'kill "$!" 2>/dev/null || true' EXIT
	# 10.42.0.1 is the node's pod-network address: the remote forward must
	# not listen on the node's LAN address. The keepalive frees the node's
	# port soon after this laptop sleeps or leaves the network.
	echo "Serving at tty.<domain>. Ctrl-C to stop."
	ssh -N -o ControlMaster=no -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
		-R 10.42.0.1:7681:127.0.0.1:7681 {{ target }}
