'use strict';
'require view';
'require dom';
'require form';
'require poll';
'require rpc';
'require ui';
'require uqr';

const callStatus = rpc.declare({ object: 'luci.hedy', method: 'status', expect: { '': {} } });
const callConfigGet = rpc.declare({ object: 'luci.hedy', method: 'config_get', expect: { '': {} } });
const callConfigSet = rpc.declare({ object: 'luci.hedy', method: 'config_set', params: [ 'values', 'direct', 'password', 'start' ], expect: { '': {} } });
const callService = rpc.declare({ object: 'luci.hedy', method: 'service', params: [ 'action' ], expect: { '': {} } });
const callLog = rpc.declare({ object: 'luci.hedy', method: 'log', expect: { lines: [] } });
const callPair = rpc.declare({ object: 'luci.hedy', method: 'pair', params: [ 'name' ], expect: { '': {} } });
const callRename = rpc.declare({ object: 'luci.hedy', method: 'rename', params: [ 'id', 'name' ], expect: { '': {} } });
const callPushTest = rpc.declare({ object: 'luci.hedy', method: 'push_test', params: [ 'id' ], expect: { '': {} } });
const callRevoke = rpc.declare({ object: 'luci.hedy', method: 'revoke', params: [ 'id' ], expect: { '': {} } });

const HEDY_SERVICE = 'https://hedy.meikenn.com';

let styleLoaded;

/* Display only: "+819012345678" -> "(+81) 090-1234-5678"; other forms unchanged.
 * Country codes are prefix-free (ITU-T E.164): 1 and 7, a list of two-digit
 * codes, otherwise three digits. Japanese numbers are shown in the national
 * form people write (trunk prefix 0, hyphens where the numbering plan splits
 * them); other countries' numbers follow the country code ungrouped. */
const TWO_DIGIT_CC = ' 20 27 30 31 32 33 34 36 39 40 41 43 44 45 46 47 48 49 51 52 53 54 55 56 57 58 60 61 62 63 64 65 66 81 82 84 86 90 91 92 93 94 95 98 ';
/* Japanese national formats from libphonenumber's metadata (first match wins). */
const JP_FORMATS = [
	[/^(?:(?:12|57|99)0)/, /^(\d{3})(\d{3})(\d{3})$/],
	[/^(?:1(?:267|3(?:7[247]|9[278])|466|5(?:47|58|64)|6(?:3[245]|48|5[4-68]))|499[2468]|5(?:769|979[2-69])|7468|8(?:3(?:8[7-9]|96[2457-9])|477|51[2-9])|9(?:802|9(?:1[23]|69))|1(?:45|58)[67])/, /^(\d{4})(\d)(\d{4})$/],
	[/^(?:60)/, /^(\d{2})(\d{3})(\d{4})$/],
	[/^(?:3|4(?:2(?:0|9[02-69])|7(?:0[019]|1))|6[1-9])/, /^(\d)(\d{4})(\d{4})$/],
	[/^(?:1(?:1|5(?:4[018]|5[017])|77|88|9[69])|2(?:2[127]|3[0-269]|4[59]|5(?:[1-3]|5[0-69]|9(?:17|99))|6(?:2|4[016-9])|7(?:[1-35]|8[0189])|8(?:[16]|3[0134]|9[0-5])|9(?:[028]|17))|4(?:2(?:[13-79]|8[014-6])|3[0-57]|[45]|6[248]|7[2-47]|9[29])|5(?:2|3(?:[045]|9(?:[0-58]|6[4-9]|7[0-35689]))|4[0-369]|5[29]|8[02389]|9[0-3])|7(?:2[02-46-9]|34|[58]|6[0249]|7[57]|9(?:[23]|4[0-59]|5[01569]|6[0167]))|8(?:2(?:[1258]|4[0-39]|9[0169])|3(?:[29]|60|7(?:[017-9]|6[6-8]))|49|51|6(?:[0-24]|36[2-57-9]|5(?:[0-389]|5[23])|6(?:[01]|9[178])|7(?:2[2-468]|3[78])|9[0145])|7[0-468]|8[68])|9(?:4[15]|5[138]|7[156]|8[189]|9(?:[1289]|3(?:31|4[357])|4[0178]))|(?:8294|96)[1-3]|2(?:57|93)[015-9]|(?:223|8699)[014-9]|(?:25[0468]|422|838)[01]|(?:48|8292|9[23])[1-9]|(?:47[59]|59[89]|8(?:68|9))[019])/, /^(\d{2})(\d{3})(\d{4})$/],
	[/^(?:[14]|[289][2-9]|5[3-9]|7[2-4679])/, /^(\d{3})(\d{2})(\d{4})$/],
	[/^(?:800)/, /^(\d{3})(\d{3})(\d{4})$/],
	[/^(?:[25-9])/, /^(\d{2})(\d{4})(\d{4})$/],
];
function displayNumber(number) {
	const m = /^\+([1-9][0-9]{3,14})$/.exec(String(number || ''));
	if (!m) return number;
	const d = m[1];
	const cc = (d[0] === '1' || d[0] === '7') ? d[0] : TWO_DIGIT_CC.includes(' ' + d.slice(0, 2) + ' ') ? d.slice(0, 2) : d.slice(0, 3);
	let rest = d.slice(cc.length);
	if (cc === '81') {
		const f = JP_FORMATS.find(([leading, pattern]) => leading.test(rest) && pattern.test(rest));
		rest = '0' + (f ? f[1].exec(rest).slice(1).join('-') : rest);
	}
	return '(+' + cc + ') ' + rest;
}
function loadStyle() {
	if (!styleLoaded) styleLoaded = new Promise(resolve => {
		const url = new URL(L.resource('hedy/hedy.css'), document.baseURI);
		if (L.env.resource_version)
			url.searchParams.set('v', L.env.resource_version);
		const link = E('link', { rel: 'stylesheet', href: url.href });
		link.onload = link.onerror = () => resolve();
		document.head.appendChild(link);
	});
	return styleLoaded;
}

function accessName(access) {
	if (/^3GPP-NR/.test(access)) return _('5G NR');
	if (/^3GPP-E-UTRAN/.test(access)) return _('LTE');
	return access || '';
}

function sinceText(seconds) {
	if (!seconds) return '';
	const minutes = Math.max(0, Math.floor((Date.now() / 1000 - seconds) / 60));
	if (minutes < 1) return _('Just started');
	if (minutes < 60) return _('For %d min').format(minutes);
	const hours = Math.floor(minutes / 60);
	if (hours < 48) return _('For %d h %d min').format(hours, minutes % 60);
	return _('For %d days').format(Math.floor(hours / 24));
}

function dateText(seconds) {
	if (!seconds) return '—';
	const d = new Date(seconds * 1000);
	/* Date and time wrap as whole parts in narrow table cells. */
	return E('span', { class: 'hy-date' }, [
		E('span', {}, '%04d-%02d-%02d'.format(d.getFullYear(), d.getMonth() + 1, d.getDate())), ' ',
		E('span', {}, '%02d:%02d'.format(d.getHours(), d.getMinutes()))
	]);
}

function copyText(text) {
	if (navigator.clipboard && window.isSecureContext)
		return navigator.clipboard.writeText(text);
	/* LuCI over plain http is not a secure context: no clipboard API. */
	const area = E('textarea', { readonly: '', style: 'position:fixed;top:0;left:0;opacity:0' }, text);
	document.body.appendChild(area);
	area.select();
	let ok = false;
	try { ok = document.execCommand('copy'); } catch (e) {}
	area.value = '';
	area.remove();
	return ok ? Promise.resolve() : Promise.reject();
}

function tile(label, value, sub, dot) {
	return E('div', { class: 'hy-tile' }, [
		E('div', { class: 'hy-tile-label' }, label),
		E('div', { class: 'hy-tile-value' }, [ ...(dot != null ? [ E('span', { class: 'hy-dot ' + dot }) ] : []), E('span', {}, value) ]),
		E('div', { class: 'hy-tile-sub' }, sub || '')
	]);
}

function state(label, dot) {
	return E('span', { class: 'hy-state' }, [ E('span', { class: 'hy-dot ' + (dot || '') }), label ]);
}

function nameBytes(name) {
	return new TextEncoder().encode(name).length;
}

/* host, host:port, [v6] or [v6]:port; the gateway checks the same with `check`. */
function hostPort(value, needPort) {
	const m = /^\[([0-9A-Fa-f:.]+)\](?::(\d{1,5}))?$/.exec(value) || /^([A-Za-z0-9_.-]+)(?::(\d{1,5}))?$/.exec(value);
	if (!m || (needPort && !m[2]))
		return false;
	return !m[2] || (+m[2] >= 1 && +m[2] <= 65535);
}

function listenerPort(value, requirePort) {
	const input = value.trim();
	return !input || (/^\d+$/.test(input)
		? +input >= 1 && +input <= 65535
		: hostPort(input, requirePort));
}

function settingsPayload(read) {
	const get = key => String(read(key) ?? '').trim();
	const pushMode = get('push_mode');
	return {
		values: {
			name: get('name'),
			sip_server: get('sip_server'),
			sip_user: get('sip_user'),
			rtp_port: get('rtp_port'),
			control_listen: get('control_listen'),
			media_port: get('media_port'),
			relay: get('relay_mode') == 'custom' ? get('relay_url') : '',
			push: pushMode == 'hedy' ? HEDY_SERVICE : pushMode == 'custom' ? get('push_url') : 'off',
			line_state: get('line_state'),
			verbose: get('verbose') == '0' ? '' : get('verbose')
		},
		direct: [].concat(read('direct') || []).map(address => address.trim()).filter(Boolean),
		password: get('sip_password')
	};
}

function httpsUrl(value) {
	return /^https:\/\/[^\s\/?#]+(\/\S*)?$/.test(value);
}

function sameUrl(a, b) {
	return (a || '').replace(/\/+$/, '') == (b || '').replace(/\/+$/, '');
}

function sleep(ms) {
	return new Promise(resolve => setTimeout(resolve, ms));
}

return view.extend({
	load() {
		return Promise.all([ L.resolveDefault(callStatus(), {}), L.resolveDefault(callConfigGet(), {}), loadStyle() ]);
	},

	/* ---------- status ---------- */

	renderTiles(st) {
		const running = st.running;
		const line = st.line || {};
		let gateway;

		if (!st.installed)
			gateway = tile(_('Gateway'), _('Not installed'), _('/usr/sbin/hedy-gateway is missing'), 'is-bad');
		else if (!st.configured)
			gateway = tile(_('Gateway'), _('Not set up'), _('Fill in the settings below'), 'is-warn');
		else if (running)
			gateway = tile(_('Gateway'), _('Running'), sinceText(st.started), 'is-ok');
		else
			gateway = tile(_('Gateway'), _('Stopped'), st.enabled ? _('The service is not running') : _('The service is disabled'), 'is-bad');

		this.tiles.replaceChildren(
			gateway,
			!running ? tile(_('PBX (SIP)'), '—', st.pbx) :
				tile(_('PBX (SIP)'), st.sip_registered ? _('Registered') : _('Not registered'), st.pbx, st.sip_registered ? 'is-ok' : 'is-warn'),
			!st.line_monitored ? tile(_('Phone line'), _('Not monitored'), _('No line state file'), '') :
				!running ? tile(_('Phone line'), '—', '') :
				tile(_('Phone line'), line.registered ? _('Registered') : _('Not registered'),
					line.registered ? [ displayNumber(line.number), accessName(line.access) ].filter(s => s).join(' · ') : '',
					line.registered ? 'is-ok' : 'is-bad'),
			!running ? tile(_('Call'), '—', '') :
				tile(_('Call'), st.in_call ? _('In a call') : _('Idle'), '', st.in_call ? 'is-call' : '')
		);
	},

	renderDevices(st) {
		const devices = (st.devices || []).slice().sort((a, b) => (b.created || 0) - (a.created || 0));
		const online = new Set(st.running ? (st.online || []) : []);
		const fresh = this.pairing?.id;

		this.count.textContent = st.devices == null ? '' : _('%d of %d online').format(devices.filter(d => online.has(d.id)).length, devices.length);
		this.count.hidden = !devices.length;

		/* Rebuild the rows only when the list changes, so buttons keep focus between polls. */
		const key = JSON.stringify([ devices, fresh ]);
		if (key != this.devicesKey) {
			this.devicesKey = key;
			const rows = devices.map(d => E('tr', { class: 'tr cbi-section-table-row' + (d.id == fresh ? ' hy-fresh' : '') }, [
				E('td', { class: 'td cbi-value-field hy-name', 'data-title': _('Name') }, [
					d.name ? E('strong', {}, d.name) : E('em', {}, _('none')),
					...(d.id == fresh ? [ ' ', E('span', { class: 'hy-badge' }, _('New')) ] : [])
				]),
				E('td', { class: 'td cbi-value-field hy-device-id', 'data-title': _('Device ID') }, d.id),
				E('td', { class: 'td cbi-value-field', 'data-title': _('Paired on') }, dateText(d.created)),
				E('td', { class: 'td cbi-value-field', 'data-title': _('Incoming call push') }, d.push ? _('Token registered') : _('No token registered')),
				E('td', { class: 'td cbi-value-field', 'data-title': _('Status'), 'data-hy-device': d.id }),
				E('td', { class: 'td cbi-section-table-cell nowrap cbi-section-actions' }, E('div', { class: 'hy-actions' }, [
					E('button', { class: 'btn cbi-button cbi-button-edit', click: ui.createHandlerFn(this, 'handleRename', d) }, _('Rename')),
					E('button', {
						class: 'btn cbi-button cbi-button-neutral', disabled: d.push ? null : '',
						title: d.push ? null : _('The device has not enabled notifications'),
						click: ui.createHandlerFn(this, 'handlePushTest', d)
					}, _('Test notification')),
					E('button', { class: 'btn cbi-button cbi-button-remove', click: ui.createHandlerFn(this, 'handleRevoke', d) }, _('Revoke'))
				]))
			]));
			if (!rows.length)
				rows.push(E('tr', { class: 'tr cbi-section-table-row placeholder' }, E('td', { class: 'td' },
					E('em', {}, st.devices == null ? _('The list of devices could not be read.') : _('No devices are paired yet.')))));
			this.tableBody.replaceChildren(...rows);
		}
		for (const cell of this.table.querySelectorAll('[data-hy-device]')) {
			const id = cell.getAttribute('data-hy-device');
			cell.replaceChildren(!st.running ? state('—') : online.has(id) ? state(_('Online'), 'is-ok') : state(_('Offline')));
		}
	},

	renderService(st) {
		this.serviceState.replaceChildren(
			st.running ? state(_('Running'), 'is-ok') : state(_('Stopped'), st.configured ? 'is-bad' : '')
		);
		const can = st.installed && st.configured;
		this.serviceButtons.start.hidden = !!st.running;
		this.serviceButtons.stop.hidden = !st.running;
		this.serviceButtons.start.disabled = !can || st.running;
		this.serviceButtons.stop.disabled = !st.running;
		this.serviceButtons.restart.disabled = !can;
	},

	update(st) {
		this.status = st;
		this.renderTiles(st);
		this.renderDevices(st);
		this.renderService(st);
		for (const node of this.needsConfig)
			node.hidden = !st.configured;
		this.pairButton.disabled = !st.installed || !st.configured;

		const p = this.pairing;
		if (p && !document.body.classList.contains('modal-overlay-active'))
			this.closePairing(); /* modal closed some other way: drop the link */
		else if (p && !p.done && st.running && (st.online || []).includes(p.id))
			this.showPaired(p);
	},

	refresh() {
		return L.resolveDefault(callStatus(), null).then(st => st && this.update(st));
	},

	/* ---------- paired phones ---------- */

	handleRevoke(device) {
		return new Promise(resolve => {
			ui.showModal(_('Revoke this device?'), [
				E('p', _('The device can no longer connect to this router. To use it again, pair it again.')),
				E('div', { class: 'right' }, [
					E('button', { class: 'btn cbi-button', click: () => { ui.hideModal(); resolve(); } }, _('Cancel')),
					' ',
					E('button', {
						class: 'btn cbi-button cbi-button-negative',
						click: ui.createHandlerFn(this, () => callRevoke(device.id).then(res => {
							ui.hideModal();
							if (!res?.revoked)
								ui.addNotification(null, E('p', _('Could not revoke the device: %s').format(res?.error || '?')), 'danger');
							return this.refresh();
						}).catch(err => {
							ui.hideModal();
							ui.addNotification(null, E('p', err.message), 'danger');
						}).finally(resolve))
					}, _('Revoke'))
				])
			]);
		});
	},

	handleRename(device) {
		return new Promise(resolve => {
			const input = E('input', {
				id: 'hedy-rename', type: 'text', class: 'cbi-input-text', value: device.name || '', maxlength: 63,
				'aria-label': _('Name')
			});
			const error = E('p', { class: 'cbi-value-error', role: 'alert', hidden: '' });
			const showError = text => {
				error.textContent = text;
				error.hidden = false;
			};
			const save = E('button', {
				class: 'btn cbi-button cbi-button-positive',
				click: ui.createHandlerFn(this, async () => {
					error.hidden = true;
					const name = input.value.trim();
					if (nameBytes(name) > 63) {
						showError(_('The name is too long.'));
						return;
					}
					try {
						const res = await callRename(device.id, name);
						if (!res?.renamed) {
							showError(_('Could not rename the device: %s').format(res?.error || '?'));
							return;
						}
					} catch (err) {
						showError(err.message);
						return;
					}
					ui.hideModal();
					resolve();
					return this.refresh();
				})
			}, _('Save'));
			input.addEventListener('keydown', ev => { if (ev.key == 'Enter') save.click(); });
			ui.showModal(_('Rename device'), [
				E('div', { class: 'hy-page hy-modal-form' }, [ E('label', {}, [ E('span', {}, _('Name')), input ]), error ]),
				E('div', { class: 'right' }, [
					E('button', { class: 'btn cbi-button', click: () => { ui.hideModal(); resolve(); } }, _('Cancel')),
					' ', save
				])
			]);
			input.focus();
			input.select();
		});
	},

	handlePushTest(device) {
		return callPushTest(device.id).then(res => {
			if (res?.ok)
				ui.addNotification(null, E('p', _('Test notification sent.')), 'info');
			else
				ui.addNotification(null, E('p', _('Test notification failed: %s').format(res?.message || res?.error || '?')), 'danger');
		}).catch(err => ui.addNotification(null, E('p', err.message), 'danger'));
	},

	/* ---------- pairing ---------- */

	handlePair() {
		const endpoints = this.settingsMap ? this.formValue('direct') : this.loaded?.direct;
		if (!(endpoints || []).some(address => address.trim())) {
			ui.addNotification(null, E('p', _('Add at least one gateway endpoint before pairing a device.')), 'warning');
			return;
		}

		return callPair('').then(res => {
			if (!res?.uri) {
				ui.addNotification(null, E('p', _('Pairing failed: %s').format(res?.error || _('no answer from the gateway'))), 'danger');
				return;
			}
			this.showPairing(res);
			return this.refresh();
		}).catch(err => ui.addNotification(null, E('p', _('Pairing failed: %s').format(err.message)), 'danger'));
	},

	showPairing(device) {
		let uri = device.uri;
		const svg = E(uqr.renderSVG(uri, { pixelSize: 4, ecc: 'M', whiteColor: 'white', blackColor: 'black' }));
		/* uqr sets only width and height: add a viewBox so the code scales with the box. */
		svg.setAttribute('viewBox', '0 0 %d %d'.format(+svg.getAttribute('width'), +svg.getAttribute('height')));
		const qr = E('div', { class: 'hy-qr' }, svg);
		const copy = E('button', {
			type: 'button', class: 'btn cbi-button cbi-button-action',
			click: ev => copyText(uri || '').then(() => {
				ev.target.textContent = _('Copied');
				setTimeout(() => ev.target.textContent = _('Copy link'), 1500);
			}, () => ui.addNotification(null, E('p', _('The link could not be copied.')), 'warning'))
		}, _('Copy link'));
		const actions = E('div', { class: 'hy-pair-actions' }, [
			copy,
			/* Viewing this page on the iPhone itself: the link opens Hedy directly. */
			...(/iPhone|iPad|iPod/.test(navigator.userAgent) ? [ E('a', { class: 'btn cbi-button cbi-button-action', href: uri }, _('Open in Hedy')) ] : [])
		]);
		const waiting = E('div', { class: 'hy-pair-state' }, [ E('span', { class: 'hy-spinner' }), _('Waiting for the device to connect…') ]);
		const done = E('button', { class: 'btn cbi-button cbi-button-neutral', click: () => this.closePairing() }, _('Close'));
		const content = E('div', { class: 'hy-page hy-pair' }, [
			E('p', { class: 'hy-pair-lead' }, _('Scan with the iPhone camera or the Scan button in Hedy.')),
			qr,
			actions,
			E('p', { class: 'hy-pair-note' }, _('This code is for one device and is shown only once. Anyone who has it can use your line: do not share it.')),
			waiting,
			E('div', { class: 'right' }, done)
		]);

		this.pairing = {
			id: device.id, content: content, qr: qr, actions: actions, waiting: waiting, done: false, button: done,
			clear() { uri = null; this.qr.replaceChildren(); this.actions.replaceChildren(); },
			/* The gateway keeps an unused code for 10 minutes (PAIR_TTL_SECONDS). */
			timer: setTimeout(() => this.expirePairing(), 10 * 60 * 1000)
		};
		ui.showModal(_('Add device'), content);
	},

	expirePairing() {
		const p = this.pairing;
		if (!p || p.done)
			return;
		p.done = true;
		p.clear();
		p.qr.replaceWith(E('p', { class: 'hy-pair-lead' }, _('This code has expired. Close this window and add the device again.')));
		for (const node of p.content.querySelectorAll('.hy-pair-note, .hy-pair-actions'))
			node.remove();
		p.waiting.remove();
	},

	showPaired(p) {
		clearTimeout(p.timer);
		p.done = true;
		p.clear();
		p.qr.replaceWith(E('div', { class: 'hy-paired' }, [
			E('div', { class: 'hy-paired-mark' }, '✓'),
			E('div', { class: 'hy-paired-title' }, _('Paired'))
		]));
		for (const node of p.content.querySelectorAll('.hy-pair-lead, .hy-pair-note, .hy-pair-actions'))
			node.remove();
		p.waiting.remove();
		p.button.textContent = _('Done');
		p.button.classList.replace('cbi-button-neutral', 'cbi-button-action');
	},

	closePairing() {
		const p = this.pairing;
		this.pairing = null;
		if (p) {
			clearTimeout(p.timer);
			p.clear();
			p.content.replaceChildren();
		}
		ui.hideModal();
		this.devicesKey = null;
		if (this.status)
			this.renderDevices(this.status);
	},

	/* ---------- settings ---------- */

	/* Form data from config_get; empty strings fall back to the gateway's defaults. */
	formData(cfg) {
		const v = cfg.values || {};
		const first = !cfg.exists;
		const push = v.push ?? '';
		const relay = v.relay ?? '';
		let push_mode, push_url = '';
		if (push == 'off' || (!push && !relay && !first))
			push_mode = 'off';            /* no push= and no relay: the gateway does not push */
		else if (first || sameUrl(push || relay, HEDY_SERVICE))
			push_mode = 'hedy';
		else {
			push_mode = 'custom';
			push_url = push || relay;     /* no push=: pushes go to the relay */
		}
		return {
			name: v.name ?? (first ? 'Hedy gateway' : ''),
			sip_server: v.sip_server?.trim() || '127.0.0.1:5060',
			sip_user: v.sip_user ?? (first ? 'hedy' : ''),
			sip_password: cfg.password ?? '',
			push_mode: push_mode,
			push_url: push_url,
			relay_mode: relay ? 'custom' : 'off',
			relay_url: relay,
			direct: (cfg.direct || []).slice(),
			rtp_port: v.rtp_port ?? '',
			control_listen: v.control_listen ?? '',
			media_port: v.media_port ?? '',
			line_state: v.line_state ?? '',
			verbose: v.verbose ?? '0'
		};
	},

	renderSettings(cfg) {
		this.config = cfg;
		this.loaded = this.formData(cfg);
		this.savedSettings = JSON.stringify(settingsPayload(key => this.loaded[key]));
		const m = new form.JSONMap({ settings: Object.assign({}, this.loaded) });
		this.settingsMap = m;
		const s = m.section(form.NamedSection, 'settings', 'settings');
		s.anonymous = true;
		s.tab('pbx', _('PBX (SIP)'));
		s.tab('remote', _('Push & relay'));
		s.tab('advanced', _('Advanced'));
		s.tab('service', _('Service'));
		const service = s.taboption('service', form.DummyValue, '_service');
		service.render = () => Promise.resolve(this.serviceNode);
		let o;

		o = s.taboption('advanced', form.Value, 'name', _('Gateway name'));
		o.rmempty = false;
		o.validate = (id, value) => !value.trim() ? _('Required') : nameBytes(value.trim()) > 63 ? _('Too long') : true;

		o = s.taboption('pbx', form.Value, 'sip_server', _('PBX address'));
		o.placeholder = '127.0.0.1:5060';
		o.rmempty = false;
		o.validate = (id, value) => hostPort(value.trim(), false) ? true : _('Expecting: host or host:port');

		o = s.taboption('pbx', form.Value, 'sip_user', _('Account'));
		o.placeholder = 'hedy';
		o.validate = (id, value) => !value || /^[^\s"<>@;:\/?#]+$/.test(value) ? true : _('Invalid account name');


		o = s.taboption('pbx', form.Value, 'sip_password', _('Password'));
		o.password = true;
		o.validate = (id, value) => /[\r\n]/.test(value) ? _('Invalid password') : true;

		o = s.taboption('remote', form.ListValue, 'push_mode', _('Push service'), _('Rings the app for calls and messages while it is closed'));
		o.widget = 'radio';
		o.orientation = 'vertical';
		o.value('hedy', _('Hedy push service'));
		o.value('custom', _('Custom'));
		o.value('off', _('Off'));
		o.onchange = (ev, id, value) => {
			this.updatePushNote(value);
			this.revalidate('push_url');
		};

		o = s.taboption('remote', form.Value, 'push_url', _('Push URL'));
		o.depends('push_mode', 'custom');
		o.placeholder = 'https://push.example.com';
		/* Not rmempty=false: that makes LuCI's widget require a value even while
		 * the field is hidden. The validator below requires it only for Custom. */
		/* Only checked while "Custom" is chosen: a hidden field must not keep the
		 * tab's invalid-field badge. */
		o.validate = (id, value) => this.formValue('push_mode') != 'custom' || httpsUrl(value.trim()) ? true : _('Expecting an https:// URL');
		o.onchange = () => this.revalidate('push_url');

		o = s.taboption('remote', form.ListValue, 'relay_mode', _('Relay'), _('Away from home without VPN'));
		o.widget = 'radio';
		o.orientation = 'vertical';
		o.value('off', _('Off'));
		o.value('custom', _('Custom'));
		o.onchange = () => {
			this.updateRescanNote();
			this.revalidate('relay_url');
		};

		o = s.taboption('remote', form.Value, 'relay_url', _('Relay URL'));
		o.depends('relay_mode', 'custom');
		o.placeholder = HEDY_SERVICE;
		/* Not rmempty=false: that makes LuCI's widget require a value even while
		 * the field is hidden. The validator below requires it only for Custom. */
		o.validate = (id, value) => this.formValue('relay_mode') != 'custom' || httpsUrl(value.trim()) ? true : _('Expecting an https:// URL');
		o.onchange = () => {
			this.updateRescanNote();
			this.revalidate('relay_url');
		};

		o = s.taboption('advanced', form.DynamicList, 'direct', _('Connection addresses'),
			_('IP or domain with port, e.g. proxy.example.com:7788'));
		o.placeholder = 'proxy.example.com:7788';
		o.validate = (id, value) => !value || hostPort(value.trim(), true) ? true : _('Expecting: host:port');
		o.onchange = () => this.updateRescanNote();

		o = s.taboption('advanced', form.Value, 'control_listen', _('App listener'),
			_('Direct app connections (TCP), e.g. [::]:7788'));
		o.placeholder = '[::]:7788';
		o.validate = (id, value) => listenerPort(value, false) ? true : _('Expecting a port or address:port');

		o = s.taboption('advanced', form.Value, 'media_port', _('Media port'),
			_('UDP, e.g. 7789 or [::]:7789'));
		o.validate = (id, value) => listenerPort(value, true) ? true : _('Expecting a port or address:port');
		o.placeholder = '[::]:7789';

		o = s.taboption('advanced', form.Value, 'rtp_port', _('RTP port'),
			_('PBX audio (UDP), e.g. 7790'));
		o.datatype = 'port';
		o.placeholder = '7790';

		o = s.taboption('advanced', form.Value, 'line_state', _('Line state file'),
			_('Optional, for line monitoring'));
		o.validate = (id, value) => !value || /^\/\S*$/.test(value) ? true : _('Expecting an absolute path');

		o = s.taboption('advanced', form.ListValue, 'verbose', _('Logging'),
			_('Full logs may include keys'));
		o.value('0', _('Normal'));
		o.value('1', _('Verbose'));
		o.value('2', _('Full (includes keys)'));

		return m.render().then(node => {
			for (const [field, title] of [
				['name', _('App connections')],
				['rtp_port', _('PBX audio')],
				['line_state', _('Monitoring and logs')]
			]) {
				node.querySelector(`[data-tab="advanced"] [data-name="${field}"]`)
					?.before(E('h4', { class: 'hy-advanced-heading' }, title));
			}
			const first = !cfg.exists;
			this.rescanNote = E('div', { class: 'hy-notice is-warn', hidden: '' },
				_('New QR codes carry the relay and direct addresses. Paired devices must re-scan to use the change.'));
			const saveButton = E('button', {
				type: 'button', class: 'btn cbi-button cbi-button-apply',
				click: ev => this.handleSaveSettings(ev.currentTarget)
			}, first ? _('Save & start') : _('Save & apply'));
			const problems = (cfg.errors || []).map(e => E('li', {}, e));
			requestAnimationFrame(() => this.updatePushNote(this.loaded.push_mode));
			return E('div', { class: 'hy-settings' }, [
				...(problems.length ? [ E('div', { class: 'hy-notice is-bad' }, [ E('span', {}, [ _('The current configuration has errors:'), E('ul', {}, problems) ]) ]) ] : []),
				this.rescanNote,
				node,
				E('div', { class: 'hy-settings-actions' }, saveButton)
			]);
		});
	},

	/* With push off the description turns into a warning. */
	updatePushNote(mode) {
		const node = this.settingsNode.querySelector('[data-name="push_mode"] .cbi-value-description');
		if (!node)
			return;
		node.textContent = mode == 'off' ? _('No calls or messages while the app is closed.') : _('Rings the app for calls and messages while it is closed');
		node.classList.toggle('hy-inline-note', mode == 'off');
	},

	/* Re-check a field whose rule depends on another (after LuCI has shown or
	 * hidden it) and recount the tabs' invalid-field badges. */
	revalidate(name) {
		requestAnimationFrame(() => {
			const o = this.settingsMap.lookupOption(name, 'settings');
			const el = o ? o[0].getUIElement('settings') : null;
			if (el)
				el.triggerValidation();
			ui.tabs.updateTabs(null, this.settingsNode);
		});
	},

	formValue(name) {
		const o = this.settingsMap.lookupOption(name, 'settings');
		return o ? o[0].formvalue('settings') : null;
	},

	updateRescanNote() {
		const relay = this.formValue('relay_mode') == 'custom' ? (this.formValue('relay_url') || '').trim() : '';
		const direct = (this.formValue('direct') || []).map(d => d.trim()).filter(d => d);
		const changed = !sameUrl(relay, this.loaded.relay_mode == 'custom' ? this.loaded.relay_url : '') ||
			JSON.stringify(direct) != JSON.stringify(this.loaded.direct);
		this.rescanNote.hidden = !changed || !this.config.exists;
	},

	async handleSaveSettings(button) {
		if (this.saving)
			return;
		this.saving = button.disabled = true;
		let applying = false;
		const endProgress = () => {
			if (applying) {
				applying = false;
				ui.changes.displayStatus(null);
			}
		};
		const report = (text, type, details = []) => {
			endProgress();
			ui.addNotification(null, [
				E('p', text),
				...(details.length ? [ E('ul', {}, details.map(detail => E('li', {}, detail))) ] : [])
			], type);
		};

		const m = this.settingsMap;
		const first = !this.config.exists;
		let saved = false;
		try {
			await m.parse();
			const payload = settingsPayload(key => m.data.get('json', 'settings', key));
			if (!first && JSON.stringify(payload) === this.savedSettings) {
				report(_('No settings changed.'), 'info');
				return;
			}

			applying = true;
			ui.changes.displayStatus('notice spinning', E('p', _('Starting configuration apply…')));
			const { values, direct, password } = payload;
			const res = await callConfigSet(values, direct, password, first);
			if (res?.error == 'invalid') {
				report(_('The settings were not saved'), 'danger', res.errors || []);
				return;
			}
			if (!res?.saved) {
				report(_('The settings were not saved: %s').format(res?.error || _('no answer from the gateway')), 'danger');
				return;
			}
			saved = true;
			ui.changes.displayStatus('notice spinning', E('p', _('Settings saved. Checking PBX registration…')));
			const st = await this.waitForRegistration();
			const cfg = await callConfigGet();
			dom.content(this.settingsNode, await this.renderSettings(cfg));
			const warnings = (res.warnings || []).filter(w => !/unknown key/.test(w));
			if (!st?.running)
				report(_('Saved. The gateway is not running.'), 'danger', warnings);
			else if (st.sip_registered)
				report(_('Saved. Registered with the PBX.'), 'info', warnings);
			else
				report(_('Saved. Not registered with the PBX yet: check the server, account and password.'), 'warning', warnings);
			return this.loadLog();
		} catch (err) {
			report(saved ? _('Settings saved. The current status could not be refreshed.') : err.message, 'danger');
		} finally {
			endProgress();
			this.saving = button.disabled = false;
		}
	},

	async waitForRegistration() {
		const deadline = Date.now() + 15000;
		let st;
		do {
			st = await L.resolveDefault(callStatus(), null);
			if (st)
				this.update(st);
			if (st?.running && st.sip_registered || Date.now() >= deadline)
				return st;
			await sleep(750);
		} while (true);
	},

	/* ---------- service ---------- */

	handleService(action) {
		return callService(action).then(res => {
			if (res?.running == null)
				ui.addNotification(null, E('p', _('The service could not be changed: %s').format(res?.error || '?')), 'danger');
			/* The daemon needs a moment to write its first status. */
			return sleep(action == 'enable' || action == 'disable' ? 0 : 2000);
		}).then(() => Promise.all([ this.refresh(), this.loadLog() ]));
	},

	loadLog() {
		return L.resolveDefault(callLog(), []).then(lines => {
			const pre = this.logView;
			const atEnd = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 4;
			pre.classList.toggle('is-empty', !lines.length);
			const text = lines.length ? lines.join('\n') : _('No log entries.');
			if (pre.textContent !== text)
				pre.textContent = text;
			if (atEnd || !this.logLoaded)
				pre.scrollTop = pre.scrollHeight;
			this.logLoaded = true;
		});
	},

	renderServiceSection() {
		const button = (label, action, cls) => E('button', {
			class: 'btn cbi-button' + (cls ? ' ' + cls : ''), click: ui.createHandlerFn(this, 'handleService', action)
		}, label);
		this.serviceState = E('div', { class: 'hy-service-state' });
		this.serviceButtons = {
			start: button(_('Start'), 'start', 'cbi-button-positive'),
			stop: button(_('Stop'), 'stop', 'hy-service-stop'),
			restart: button(_('Restart'), 'restart', 'cbi-button-action')
		};
		this.logView = E('pre', { class: 'hy-log is-empty', tabindex: 0, 'aria-label': _('Log') }, _('Loading…'));
		return E('div', { class: 'hy-service' }, [
			E('div', { class: 'hy-service-row' }, [
				this.serviceState,
				E('div', { class: 'hy-service-buttons' }, Object.values(this.serviceButtons))
			]),
			this.logView
		]);
	},

	/* ---------- page ---------- */

	render(data) {
		const [ st, cfg ] = data;
		this.tiles = E('div', { class: 'hy-tiles' });
		this.count = E('span', { class: 'hy-badge', hidden: '' });
		const columns = [_('Name'), _('Device ID'), _('Paired on'), _('Incoming call push'), _('Status')];
		const tableHead = E('thead', { class: 'thead cbi-section-thead' },
			E('tr', { class: 'tr cbi-section-table-titles anonymous' }, [
				...columns.map(title => E('th', { class: 'th cbi-section-table-cell' }, title)),
				E('th', { class: 'th cbi-section-actions' })
			]));
		this.tableBody = E('tbody', { class: 'tbody cbi-section-tbody' });
		this.table = E('table', { class: 'table cbi-section-table hy-devices' }, [tableHead, this.tableBody]);
		this.pairButton = E('button', { class: 'cbi-button cbi-button-add', click: ui.createHandlerFn(this, 'handlePair') }, _('Add device'));
		this.settingsNode = E('div', {}, E('em', {}, _('Loading…')));

		const head = (title, ...extra) => E('div', { class: 'hy-section-head' }, [ E('h3', { class: 'hy-h' }, [ title, ...extra ]) ]);

		const phones = E('div', { class: 'cbi-section cbi-tblsection hy-paired-devices' }, [
			E('div', { class: 'hy-section-head' }, [
				E('h3', { class: 'hy-h' }, [_('Paired devices'), this.count]),
				this.pairButton
			]),
			this.table
		]);
		this.needsConfig = [ phones ];

		const settings = E('div', { class: 'cbi-section hy-section hy-form-card' }, [ head(_('Settings')), this.settingsNode ]);
		this.serviceNode = this.renderServiceSection();

		const node = E('div', { class: 'cbi-map hy-page' }, [
			E('h2', { name: 'content' }, _('Hedy Gateway')),
			E('div', { class: 'cbi-map-descr' }, _('Use this router’s SIM for calls and SMS in Hedy.')),
			...(cfg.exists === false ? [ E('div', { class: 'hy-notice' }, _('Not set up yet. Check the settings, then Save & start.')) ] : []),
			E('div', { class: 'hy-section' }, this.tiles),
			/* First run: the settings come first. */
			...(cfg.exists === false ? [ settings, phones ] : [ phones, settings ])
		]);

		this.update(st);
		this.renderSettings(cfg).then(n => dom.content(this.settingsNode, n));
		this.loadLog();
		poll.add(() => Promise.all([
			this.refresh(),
			this.settingsNode.querySelector('[data-tab="service"][data-tab-active="true"]') ? this.loadLog() : null
		]), 5);
		return node;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
