import * as socket from 'socket';
import * as uloop from 'uloop';
import { PORT, MAX_PACKET } from './election.uc';

const broadcast = { address: '255.255.255.255', port: PORT };

// Linux delivers limited broadcasts to the broadcast bind, not to the
// management-address bind. Pin both sockets to the same underlying device.
export function open(device, ip, callback) {
	if (!device || !ip || ip == '0.0.0.0' || length(iptoarr(ip)) != 4)
		die('RouterHA UDP requires a device and an IPv4 management address');
	let tx, rx, watcher;

	function close() {
		if (watcher) watcher.delete();
		if (rx) rx.close();
		if (tx) tx.close();
		watcher = rx = tx = null;
	}

	function send(raw) {
		return !!tx && length(raw) <= MAX_PACKET &&
			tx.send(raw, socket.MSG_DONTWAIT, broadcast) === length(raw);
	}

	try {
		const flags = socket.SOCK_DGRAM | socket.SOCK_CLOEXEC | socket.SOCK_NONBLOCK;
		tx = socket.create(socket.AF_INET, flags);
		rx = socket.create(socket.AF_INET, flags);
		if (!tx || !rx ||
		    !tx.setopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, device) ||
		    !rx.setopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, device) ||
		    !tx.setopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1) ||
		    !tx.setopt(socket.IPPROTO_IP, socket.IP_TTL, 1) ||
		    !tx.bind({ address: ip, port: PORT }) || !rx.bind(broadcast))
			die('RouterHA UDP: ' + socket.error());

		watcher = uloop.handle(rx, () => {
			let src = {};
			// One extra byte detects oversized or truncated datagrams.
			let raw = rx.recv(MAX_PACKET + 1, socket.MSG_DONTWAIT, src);
			if (raw != null && length(raw) <= MAX_PACKET)
				callback(src.address, src.port, raw);
		}, uloop.ULOOP_READ);
		if (!watcher)
			die('RouterHA UDP: ' + uloop.error());
	}
	catch (err) {
		close();
		die(err.message);
	}

	return { send, close };
}
