// Run only on the isolated two-namespace veth fixture.
import * as fs from 'fs';
import * as uloop from 'uloop';
import { create, PORT } from '../package/routerha/files/usr/share/routerha/election.uc';
import { open } from '../package/routerha/files/usr/share/routerha/transport.uc';

assert(getenv("ROUTERHA_ISOLATED_VETH") == "1", "Use tests/transport.sh");
const n = int(ARGV[0]);
assert(n === 0 || n === 1);
const device = 'rha-test' + n;
const ip = '192.0.2.' + (10 + n), peer = '192.0.2.' + (11 - n);
let links = split(trim(fs.readfile('/proc/net/dev')), '\n');
assert(length(links) == 4 && trim(split(links[2], ':')[0]) == 'lo' &&
	trim(split(links[3], ':')[0]) == device, 'Refusing a non-isolated topology');

function now() {
	let t = clock(true);
	return t[0] * 1000 + int(t[1] / 1000000);
}

uloop.init();
let node = create({
	ip, hostname: device, cluster_id: 'a82f6c39d1074eb2', priority: 100,
	preempt: false, preempt_delay: 0
}, now());
let seen = 0, role = 'BACKUP', stream;
function evaluate() {
	let next = node.tick(now(), true);
	if (role != next) {
		role = next;
		assert(stream.send(node.heartbeat()));
	}
}
stream = open(device, ip, (src, port, raw) => {
	if (src == ip)
		return;
	assert(src == peer && port == PORT && node.receive(src, port, raw, now()));
	seen++;
	evaluate();
});
assert(stream.send(node.heartbeat()));
let timer = uloop.interval(1000, () => assert(stream.send(node.heartbeat())));
let tick = uloop.interval(200, evaluate);
let stable = false;
let check = uloop.timer(4200, () => {
	let status = node.status(now());
	assert(status.master_ip == '192.0.2.11' && length(status.peers) == 1);
	assert(status.local.role == (n ? 'MASTER' : 'BACKUP'));
	stable = true;
	// Simulate abrupt loss of the winner. The other node must take over.
	if (n) uloop.end();
});
let done = uloop.timer(8000, () => uloop.end());
uloop.run();
assert(seen > 2, 'No valid peer stream received');
assert(stable && role == 'MASTER');
if (!n) assert(!length(node.status(now()).peers));
stream.close();
stream.close();
assert(!stream.send(node.heartbeat()));
let reopened = open(device, ip, () => {});
reopened.close();
uloop.done();
printf("ok: %s received %d peer broadcasts on UDP/%d, %s\n", device, seen, PORT, n ? 'elected' : 'took over');
