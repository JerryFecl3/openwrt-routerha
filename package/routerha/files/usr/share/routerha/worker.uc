import * as fs from 'fs';
import { apply } from './network.uc';

if (ARGV[0] == 'cleanup' && !ARGV[2]) {
	let errors = apply({}, 'BACKUP', 'cleanup');
	for (let e in errors)
		warn(e + '\n');
	exit(length(errors) ? 1 : 0);
}

const dir = ARGV[2] + '/';
let cfg = json(fs.readfile(dir + 'job.json'));
let errors = apply(cfg, ARGV[1], ARGV[0]);
if (length(errors)) {
	fs.writefile(dir + 'errors.json', sprintf('%J', errors));
	exit(1);
}
