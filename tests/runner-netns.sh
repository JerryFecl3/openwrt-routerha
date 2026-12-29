#!/bin/bash
# Exercise the real async runner, timeout and process group in a throwaway root.
set -euo pipefail
src=${1:?Pass the extracted OpenWrt rootfs directory}
test -x "$src/usr/bin/ucode" && test -x "$src/usr/libexec/timeout-coreutils"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -a "$src" "$work/root"
r=$work/root
mkdir -p "$r"/{proc,tmp/run/routerha,etc/routerha,usr/share/routerha}
cp package/routerha/files/usr/share/routerha/{executor,runner}.uc "$r/usr/share/routerha/"
cat > "$r/usr/share/routerha/worker.uc" <<'UC'
import * as fs from 'fs';
let f = fs.open('/tmp/order','a');
f.write('network ' + ARGV[1] + '\n');
f.close();
UC
cat > "$r/etc/routerha/master.sh" <<'SH'
echo "hook $1" >> /tmp/order
if [ "$1" = MASTER ]; then
    trap '' TERM
    sleep 120 &
    echo $! >/tmp/sleeper
    wait
fi
SH
echo 'echo "backup $1" >> /tmp/order' > "$r/etc/routerha/backup.sh"
cat > "$r/etc/init.d/sample" <<'SH'
#!/bin/sh
echo "service $1" >> /tmp/order
[ "$1" != start ]
SH
chmod +x "$r/etc/init.d/sample"
cat > "$r/etc/init.d/slow" <<'SH'
#!/bin/sh
echo "slow $1" >> /tmp/order
if [ "$1" = restart ]; then
    sleep 11
    echo ready >> /tmp/order
fi
SH
cat > "$r/etc/init.d/stuck" <<'SH'
#!/bin/sh
sleep 120
echo unexpected >> /tmp/order
SH
chmod +x "$r/etc/init.d/slow" "$r/etc/init.d/stuck"
cat > "$r/tmp/run.uc" <<'UC'
import * as fs from 'fs';
import * as uloop from 'uloop';
import { queue } from '/usr/share/routerha/executor.uc';
import { now, run } from '/usr/share/routerha/runner.uc';
uloop.init();
const cfg = { modules:{scripts:true}, gateway:{}, services: [
	{name:'slow',master:'enable_restart',backup:'none',start_timeout:45},
	{name:'stuck',master:'start',backup:'none',start_timeout:1},
	{name:'sample',master:'start',backup:'disable_stop'}
] };
let ticks = 0, start = now(), end, count = 0;
const q = queue((role, mode, done) => {
	if (role == 'BACKUP')
		assert(now() - end >= 3000);
	run(cfg, role, mode, errors => {
		if (role == 'MASTER') {
			end = now();
			assert(end - start >= 28000 && ticks > 100);
			assert(length(errors) == 3 && index(errors[0],'master.sh') >= 0 &&
				index(errors[1],'stuck start') >= 0 && index(errors[1],'限时 1 秒') >= 0 &&
				index(errors[2],'sample start') >= 0, sprintf('%J', errors));
			let pid = trim(fs.readfile('/tmp/sleeper'));
			let stat = fs.readfile('/proc/' + pid + '/stat');
			assert(!stat || index(stat, ') Z ') >= 0, 'hook descendant still alive');
		}
		else
			assert(!length(errors));
		count++;
		done(errors);
	});
}, now);
q.request('MASTER');
let t = uloop.interval(200, () => {
	ticks++;
	if (ticks == 1) {
		assert(now() - start < 1000 && !fs.access('/tmp/order'));
		assert(q.status().current == 'MASTER');
		q.request('BACKUP');
		assert(q.status().pending == 'BACKUP');
	}
	if (now() - start < 950)
		assert(!fs.access('/tmp/order'));
	if (ticks == 10) q.request('MASTER');
	if (ticks == 15) q.stop();
	q.advance();
	if (q.drained()) uloop.end();
});
uloop.run();
assert(count == 2);
assert(fs.readfile('/tmp/order') == 'network MASTER\nhook MASTER\nslow enable\nslow restart\nready\nservice start\nnetwork BACKUP\nbackup BACKUP\nservice disable\nservice stop\n');
print('ok: timers, hung hook, 11s restart, 1s timeout, partial failure, STOP, cooldown and order\n');
UC
cat > "$r/tmp/no-snapshot.uc" <<'UC'
import * as fs from 'fs';
import * as uloop from 'uloop';
import { run } from '/usr/share/routerha/runner.uc';
uloop.init();
const cfg = { modules:{scripts:true}, networks:['wan'], services:[{name:'sample',backup:'stop'}] };
let finished = false;
run(cfg, 'BACKUP', 'switch', errors => {
	assert(length(errors) == 1 && index(errors[0], '网络执行参数') >= 0);
	cfg.networks = [];
	run(cfg, 'BACKUP', 'switch', errors => {
		assert(!length(errors));
		finished = true;
		uloop.end();
	});
});
uloop.run();
assert(finished && fs.readfile('/tmp/order') == 'backup BACKUP\nservice stop\nbackup BACKUP\nservice stop\n');
print('ok: network snapshot failure does not cancel independent steps\n');
UC
unshare -Urnmpf bash -euc '
    mount -t proc proc "$1/proc"
    touch "$1/dev/null"
    mount --bind /dev/null "$1/dev/null"
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    chroot "$1" /usr/bin/ucode /tmp/run.uc
    : > "$1/tmp/order"
    # Keep the lock writable, make snapshot creation impossible.
    dir="$1/tmp/run/routerha"
    touch "$1/tmp/lock"
    mount --bind "$dir" "$dir"
    mount --bind "$1/tmp/lock" "$dir/step.lock"
    mount -o remount,bind,ro "$dir"
    exec chroot "$1" /usr/bin/ucode /tmp/no-snapshot.uc
' bash "$r"
