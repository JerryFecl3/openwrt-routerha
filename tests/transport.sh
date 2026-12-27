#!/bin/sh
set -eu
# No forwarding, bridging, root access, external uplinks or persistent netns.
exec unshare -Urn sh -eu <<'ISOLATED'
	export ROUTERHA_ISOLATED_VETH=1
	ip link add name rha-test0 type veth peer name rha-test1
	unshare -n sleep 20 & pid=$!
	trap "kill $pid 2>/dev/null || :" EXIT
	for i in 1 2 3 4 5; do
		test "$(readlink /proc/self/ns/net)" != "$(readlink /proc/$pid/ns/net)" && break
		sleep 0.1
	done
	test "$(readlink /proc/self/ns/net)" != "$(readlink /proc/$pid/ns/net)"
	ip link set rha-test1 netns "$pid"
	peer() { nsenter --net -t "$pid" "$@"; }
	# Install primary and secondary addresses to verify explicit source binding.
	ip addr add 192.0.2.20/24 dev rha-test0
	ip addr add 192.0.2.10/24 dev rha-test0
	peer ip addr add 192.0.2.21/24 dev rha-test1
	peer ip addr add 192.0.2.11/24 dev rha-test1
	ip link set rha-test0 up
	peer ip link set rha-test1 up
	peer "${UCODE:-ucode}" tests/transport.uc 1 & child=$!
	"${UCODE:-ucode}" tests/transport.uc 0
	wait "$child"
ISOLATED
