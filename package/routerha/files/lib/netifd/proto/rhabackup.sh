#!/bin/sh
. /lib/functions.sh
. ../netifd-proto.sh
init_proto "$@"
proto_rhabackup_init_config() {
	no_proto_task=1
	proto_config_add_string "next_hop"
}
proto_rhabackup_setup() {
	local next_hop
	json_get_var next_hop next_hop
	[ "$1" = ha_backup ] && [ -n "$next_hop" ] || return 1
	proto_init_update "$2" 1
	proto_add_ipv4_route 0.0.0.0 0 "$next_hop"
	proto_add_dns_server "$next_hop"
	proto_send_update "$1"
}
proto_rhabackup_teardown() { :; }
add_protocol rhabackup
