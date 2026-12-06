// Hedy gateway for LuCI: status, settings, service control, paired phones.
// Everything goes through the hedy-gateway CLI, its config file and the
// status file the daemon writes. The SIP password is shown and edited on the
// settings page (behind the LuCI login, like the PBX's own pages); pairing
// secrets other than the URI of a pairing just created never leave the router.
'use strict';

import { readfile, writefile, popen, access, lsdir, mkdir, chmod, rename, unlink, stat } from 'fs';

const PROG = '/usr/sbin/hedy-gateway';
const CONF_DIR = '/etc/hedy';
const CONF = CONF_DIR + '/gateway.conf';
const CANDIDATE = CONF_DIR + '/.gateway.conf.new';
const INIT = '/etc/init.d/hedy-gateway';
const HEDY_SERVICE = 'https://hedy.meikenn.com';

// Keys the settings form edits. state_dir and status_file are kept as they are.
const FORM_KEYS = [ 'name', 'sip_server', 'sip_user', 'sip_port', 'rtp_port',
	'control_listen', 'media_port', 'relay', 'push', 'line_state', 'verbose' ];
const MAX_DIRECT = 8;

function quote(s) {
	return "'" + replace(s, "'", "'\\''") + "'";
}

function command_output(command) {
	const p = popen(command, 'r');
	if (!p)
		return '';
	const out = p.read('all');
	p.close();
	return out ?? '';
}

// Runs a command; returns { out, rc }.
function command_rc(command) {
	const out = command_output(`${command}; echo "rc=$?"`);
	const at = rindex(out, 'rc=');
	return at < 0 ? { out: out, rc: -1 } : { out: substr(out, 0, at), rc: +trim(substr(out, at + 3)) };
}

function parse_json(text) {
	try {
		return json(text);
	}
	catch (e) {
		return null;
	}
}

function line_key(line) {
	const m = match(line, /^[ \t]*([A-Za-z_][A-Za-z0-9_]*)[ \t]*=[ \t]*(.*?)[ \t\r]*$/);
	return m ? [ m[1], m[2] ] : null;
}

function conf_lines() {
	const text = readfile(CONF);
	if (text == null)
		return null;
	const lines = split(text, '\n');
	if (length(lines) && lines[-1] == '')
		pop(lines);
	return lines;
}

// Only the keys the page needs; gateway.conf also holds the SIP password.
function config() {
	const lines = conf_lines();
	if (lines == null)
		return null;
	const keys = { name: 'Hedy gateway', sip_server: '127.0.0.1:5060', status_file: '/tmp/hedy-gateway.json', line_state: '', relay: '' };
	for (let line in lines) {
		const kv = line_key(line);
		if (kv && exists(keys, kv[0]))
			keys[kv[0]] = kv[1];
	}
	return keys;
}

function cli(args) {
	return command_output(`${PROG} ${args} -c ${quote(CONF)} 2>/dev/null`);
}

function devices() {
	const list = parse_json(cli('devices --json'));
	return type(list) == 'array' ? list : null;
}

function check(path) {
	const res = parse_json(command_output(`${PROG} check -c ${quote(path)} --json 2>/dev/null`));
	return type(res) == 'object' ? res : { ok: false, errors: [ 'check failed' ], warnings: [], auto_direct: '' };
}

function relay_host(url) {
	const m = match(url ?? '', /^[A-Za-z][A-Za-z0-9+.-]*:\/\/(\[[^\]]+\]|[^\/:?#]+)/);
	return m ? m[1] : (url ?? '');
}

// The daemon rewrites the file only when something changes, so its age says
// nothing; the pid it names must still be a hedy-gateway process.
function alive(pid) {
	const cmdline = pid > 0 ? readfile(`/proc/${pid}/cmdline`) : null;
	return cmdline != null && index(cmdline, 'hedy-gateway') >= 0;
}

function enabled() {
	for (let name in (lsdir('/etc/rc.d') ?? []))
		if (match(name, /^S[0-9]+hedy-gateway$/))
			return true;
	return false;
}

function running() {
	return trim(command_output(`${INIT} running >/dev/null 2>&1 && echo yes`)) == 'yes';
}

function valid_name(name) {
	return length(name) && length(name) <= 63 && !match(name, /[[:cntrl:]]/);
}

function valid_id(id) {
	return match(id ?? '', /^[0-9a-f]{32}$/);
}

// New file content: the form's keys replace or remove their lines in place,
// direct= lines are replaced as a block, everything else (comments, unknown
// keys, state_dir, status_file, the password unless replaced) is kept.
// auto: the gateway's automatic address for this configuration. Left in the
// list it stays automatic (not written, so it follows the router's address);
// removed from the list, an empty direct= line turns it off. null: write the
// list as it is.
function render(lines, values, direct, password, auto) {
	const out = [], done = {};
	let direct_done = false, password_done = false;
	const put_direct = () => {
		if (!direct_done) {
			if (length(auto) && index(direct, auto) < 0)
				push(out, 'direct=');
			for (let d in direct)
				if (auto == null || d != auto)
					push(out, `direct=${d}`);
		}
		direct_done = true;
	};
	for (let line in lines) {
		const kv = line_key(line);
		const key = kv?.[0];
		if (key == 'sip_bind' || key == 'sip_domain')
			continue;
		if (key == 'direct')
			put_direct();
		else if (key == 'sip_password' && password != null) {
			if (!password_done)
				push(out, `sip_password=${password}`);
			password_done = true;
		}
		else if (key != null && exists(values, key)) {
			if (!done[key] && length(values[key]))
				push(out, `${key}=${values[key]}`);
			done[key] = true;
		}
		else
			push(out, line);
	}
	for (let key in FORM_KEYS)
		if (exists(values, key) && !done[key] && length(values[key]))
			push(out, `${key}=${values[key]}`);
	if (password != null && !password_done)
		push(out, `sip_password=${password}`);
	put_direct();
	return join('\n', out) + '\n';
}

const methods = {
	status: {
		call: function() {
			const conf = config();
			const result = {
				installed: !!access(PROG, 'x'),
				configured: conf != null,
				enabled: enabled(),
				running: false,
				name: conf?.name ?? '',
				pbx: conf?.sip_server ?? '',
				line_monitored: !!length(conf?.line_state ?? ''),
				relay: conf?.relay ? relay_host(conf.relay) : ''
			};
			if (!result.installed || !conf)
				return result;

			result.devices = devices();
			const st = length(conf.status_file) ? parse_json(readfile(conf.status_file) ?? 'null') : null;
			if (type(st) != 'object' || !st.running || !alive(+st.pid))
				return result;

			result.running = true;
			result.version = st.version ?? '';
			result.started = +(st.started ?? 0);
			result.sip_registered = !!st.sip_registered;
			result.relay = relay_host(st.relay);
			result.relay_connected = !!st.relay_connected;
			result.turn_ready = !!st.turn_ready;
			result.in_call = !!st.in_call;
			result.online = type(st.online) == 'array' ? st.online : [];
			result.line = type(st.line) == 'object' ? st.line : {};
			return result;
		}
	},

	config_get: {
		call: function() {
			const lines = conf_lines();
			const values = {}, direct = [];
			let password = '', directExplicit = false;
			for (let line in (lines ?? [])) {
				const kv = line_key(line);
				if (!kv)
					continue;
				if (kv[0] == 'direct') {
					if (length(kv[1]))
						push(direct, kv[1]);
					else
						directExplicit = true;
				}
				else if (kv[0] == 'sip_password')
					password = kv[1];
				else if (index(FORM_KEYS, kv[0]) >= 0 && !exists(values, kv[0]))
					values[kv[0]] = kv[1];
			}
			if (lines == null) {
				const configuredName = trim(command_output("uci -q get 'system.@system[0].hostname'"));
				const name = configuredName || trim(readfile('/proc/sys/kernel/hostname') ?? '');
				if (match(name, /^[A-Za-z0-9_.-]{1,63}$/))
					values.name = name;
			}
			const res = check(lines != null ? CONF : '/dev/null');
			if (!directExplicit && res.auto_direct && length(direct) < MAX_DIRECT && index(direct, res.auto_direct) < 0)
				push(direct, res.auto_direct);
			return {
				exists: lines != null,
				values: values,
				direct: direct,
				password: password,
				auto_direct: res.auto_direct ?? '',
				errors: lines != null ? (res.errors ?? []) : [],
				warnings: lines != null ? (res.warnings ?? []) : [],
				hedy_service: HEDY_SERVICE
			};
		}
	},

	config_set: {
		args: { values: {}, direct: [], password: '', start: false },
		call: function(request) {
			const args = request.args ?? {};
			const values = {}, direct = [];
			for (let key, value in (type(args.values) == 'object' ? args.values : {})) {
				if (index(FORM_KEYS, key) < 0 || type(value) != 'string' || length(value) > 255 || match(value, /[\r\n]/))
					return { error: `invalid ${key}` };
				values[key] = trim(value);
			}
			for (let d in (type(args.direct) == 'array' ? args.direct : [])) {
				if (type(d) != 'string' || !length(trim(d)) || length(d) > 127 || match(d, /[\r\n\s]/))
					return { error: 'invalid direct address' };
				push(direct, trim(d));
			}
			if (length(direct) > MAX_DIRECT)
				return { error: 'too many direct addresses' };
			let password = null;
			if (type(args.password) == 'string') {
				if (length(args.password) > 127 || match(args.password, /[\r\n]/))
					return { error: 'invalid password' };
				password = args.password;
			}
			if (!access(PROG, 'x'))
				return { error: 'gateway not installed' };

			let lines = conf_lines();
			const first = lines == null;
			if (first) {
				lines = [ '# Hedy gateway (see the hedy-gateway README); written by LuCI', 'state_dir=/etc/hedy/state' ];
				mkdir(CONF_DIR, 0o700);
			}
			// First the automatic address of the new settings (the PBX route and
			// app listener decide it), then the file with it left automatic.
			unlink(CANDIDATE);
			if (!writefile(CANDIDATE, render(lines, values, direct, password, null))) {
				unlink(CANDIDATE);
				return { error: 'cannot write the configuration' };
			}
			chmod(CANDIDATE, 0o600);
			const auto = check(CANDIDATE).auto_direct ?? '';
			const text = render(lines, values, direct, password, auto);

			unlink(CANDIDATE);
			if (!writefile(CANDIDATE, text)) {
				unlink(CANDIDATE);
				return { error: 'cannot write the configuration' };
			}
			chmod(CANDIDATE, 0o600);
			const res = check(CANDIDATE);
			if (!res.ok) {
				unlink(CANDIDATE);
				return { error: 'invalid', errors: res.errors ?? [], warnings: res.warnings ?? [] };
			}
			if (!rename(CANDIDATE, CONF)) {
				unlink(CANDIDATE);
				return { error: 'cannot replace the configuration' };
			}

			if (first || args.start) {
				// Keep the configuration and the paired phones across firmware upgrades.
				const keep = readfile('/etc/sysupgrade.conf') ?? '';
				if (!match('\n' + keep + '\n', /\n\/etc\/hedy\/?\n/))
					writefile('/etc/sysupgrade.conf', keep + (length(keep) && substr(keep, -1) != '\n' ? '\n' : '') + '/etc/hedy/\n');
				command_output(`${INIT} enable >/dev/null 2>&1`);
			}
			command_output(`${INIT} restart >/dev/null 2>&1`);
			return { saved: true, first: first, warnings: res.warnings ?? [] };
		}
	},

	service: {
		args: { action: '' },
		call: function(request) {
			const action = request.args?.action ?? '';
			if (index([ 'start', 'stop', 'restart', 'enable', 'disable' ], action) < 0)
				return { error: 'invalid action' };
			if (!access(INIT, 'x'))
				return { error: 'no init script' };
			if (action != 'stop' && action != 'disable' && !access(CONF, 'r'))
				return { error: 'not set up' };
			command_output(`${INIT} ${action} >/dev/null 2>&1`);
			return { enabled: enabled(), running: running() };
		}
	},

	log: {
		call: function() {
			const out = command_output('logread -e hedy-gateway 2>/dev/null | tail -n 100');
			const lines = [];
			for (let line in split(out, '\n')) {
				if (!length(line))
					continue;
				// "Wed Dec  2 16:55:13 2026 daemon.err hedy-gateway[31609]: 16:55:13.626 SIP: ..."
				// -> "Dec  2 16:55:13.626 SIP: ..."
				const m = match(line, /^[A-Z][a-z]{2} ([A-Z][a-z]{2} +[0-9]+) [0-9:]+ [0-9]{4} [^ ]+ hedy-gateway\[[0-9]+\]: ([0-9:.]+ )?(.*)$/);
				push(lines, m ? `${m[1]} ${m[2] ?? ''}${m[3]}` : line);
			}
			return { lines: lines };
		}
	},

	pair: {
		args: { name: '' },
		call: function(request) {
			const name = trim(request.args?.name ?? '');
			if (name != '' && !valid_name(name))
				return { error: 'invalid name' };
			if (!access(PROG, 'x') || !access(CONF, 'r'))
				return { error: 'gateway not set up' };
			const device = parse_json(cli(`pair --name ${quote(name)} --json --pending`));
			if (type(device) != 'object' || !valid_id(device.id) || !device.uri)
				return { error: 'pairing failed' };
			return { id: device.id, name: device.name, uri: device.uri };
		}
	},

	rename: {
		args: { id: '', name: '' },
		call: function(request) {
			const id = request.args?.id ?? '';
			const name = trim(request.args?.name ?? '');
			if (!valid_id(id))
				return { error: 'invalid id' };
			if (name != '' && !valid_name(name))
				return { error: 'invalid name' };
			const out = cli(`rename ${quote(id)} ${quote(name)}`);
			return match(out, /^renamed /) ? { renamed: id, name: name } : { error: 'no such device' };
		}
	},

	push_test: {
		args: { id: '' },
		call: function(request) {
			const id = request.args?.id ?? '';
			if (!valid_id(id))
				return { error: 'invalid id' };
			const res = command_rc(`${PROG} push-test -c ${quote(CONF)} ${quote(id)} 2>&1`);
			// Last line of the gateway's log output, without its timestamp.
			const lines = filter(split(trim(res.out), '\n'), l => !match(l, /unknown key/));
			const last = replace(lines[-1] ?? '', /^[0-9:.]+ /, '');
			return { ok: res.rc == 0, message: last };
		}
	},

	revoke: {
		args: { id: '' },
		call: function(request) {
			const id = request.args?.id ?? '';
			if (!valid_id(id))
				return { error: 'invalid id' };
			const out = cli(`revoke ${quote(id)}`);
			return match(out, /^revoked /) ? { revoked: id } : { error: 'no such device' };
		}
	},

	restart: {
		call: function() {
			if (!access(INIT, 'x'))
				return { error: 'no init script' };
			command_output(`${INIT} restart >/dev/null 2>&1`);
			return { restarted: true };
		}
	}
};

return { 'luci.hedy': methods };
