'use strict';
'require view';
'require ui';
'require uci';
'require rpc';
'require poll';
'require fs';
'require network';
'require wiflow.kit as K';

/* Setup: one page. The blue block (Internet and source WiFi, guest WiFi, link), the device and
   maintenance cards. The guest WiFi name and the web login are set in the Wiflow app, not here.
   The source WiFi button scans, joins and connects in one go: nothing waits to be applied. */

const chip = K.chip, btn = K.btn, row = K.row, panel = K.panel, svg = K.svg, band = K.band, sig = K.sig;

const callStatus = rpc.declare({ object: 'wiflow', method: 'status', expect: { '': {} } });
const callPair = rpc.declare({ object: 'wiflow', method: 'pair', params: [ 'code' ] });
const callJobClear = rpc.declare({ object: 'wiflow', method: 'job_clear' });
const callReboot = rpc.declare({ object: 'system', method: 'reboot', expect: { result: 0 } });
const callValidate = rpc.declare({ object: 'system', method: 'validate_firmware_image', params: [ 'path' ], expect: { '': { valid: false, forcable: true } } });
const CONFIGS = [ 'wireless', 'network', 'firewall' ];
const LAN = '10.0.0.1';

function ifaces() { return uci.sections('wireless', 'wifi-iface'); }
function bandOf(dev) { return uci.get('wireless', dev, 'band') || ''; }
function ownSsids() { return ifaces().filter(i => i.mode == 'ap').map(i => i.ssid); }
function staOf() { return ifaces().find(i => i.mode == 'sta'); }

function encOf(enc) {
	enc = enc || {};
	const auth = L.toArray(enc.authentication), wpa = L.toArray(enc.wpa);
	if (Array.isArray(enc.wep)) return 'wep-open';
	if (wpa.length && auth.indexOf('psk') >= 0) return (wpa.indexOf(2) >= 0 || wpa.indexOf(3) >= 0) ? 'psk2' : 'psk';
	if (wpa.length && auth.indexOf('sae') >= 0) return 'sae';
	return enc.enabled ? 'psk2' : 'none';
}

function encLabel(enc) {
	enc = enc || {};
	if (!enc.enabled) return _('Open');
	const wpa = L.toArray(enc.wpa), auth = L.toArray(enc.authentication);
	if (auth.indexOf('sae') >= 0) return wpa.indexOf(2) >= 0 ? 'WPA2/3' : 'WPA3';
	if (Array.isArray(enc.wep)) return 'WEP';
	return wpa.indexOf(2) >= 0 || wpa.indexOf(3) >= 0 ? 'WPA2' : wpa.length ? 'WPA' : _('Protected');
}

function confirmBox(title, text, label, fn, danger) {
	K.dialog(title, E('p', {}, text), [
		btn('g', _('Close dialog'), ui.hideModal),
		btn(danger ? 'd' : 'p', label, fn)
	]);
}

function hv(label, value, icon) {
	return E('div', {}, [ E('span', {}, label), E('b', {}, value) ]);
}

function hl(icon, text) {
	return E('div', { 'class': 'w-hl' }, [ E('i', {}, svg(icon)), text ]);
}

return view.extend({
	load() {
		return Promise.all([ uci.load(CONFIGS), callStatus() ]).then(r => r[1]);
	},

	/* ---- the blue block ---- */

	hero() {
		const s = this.st, inet = s.internet || {}, src = s.source || {}, w = s.wp || {};
		const online = !!inet.online;
		const via = src.via == 'lan' ? _('Cable') : src.via == 'wifi' ? 'WiFi' : '—';
		const aps = ifaces().filter(i => i.mode == 'ap');
		const bands = aps.map(a => bandOf(a.device)).filter((b, i, l) => b && l.indexOf(b) == i);
		const guestName = (s.networks || []).map(n => n.ssid)[0] || (aps[0] && aps[0].ssid) || '—';

		const left = E('div', { 'class': 'w-hs' }, [
			hl('globe', 'Internet'),
			E('div', { 'class': 'w-hb' + (online ? '' : ' w-off') }, [ E('span', { 'class': 'w-dot' }), online ? _('Online') : _('Offline') ]),
			E('div', { 'class': 'w-hm' }, [
				hv(_('Source WiFi'), src.ssid || (staOf() ? staOf().ssid : '—')),
				hv(_('Connection'), via),
				hv(_('IP address'), src.ip || '—')
			]),
			E('div', { 'class': 'w-hbs' }, btn('h', _('Source WiFi'), () => this.scan()))
		]);

		const guest = [
			hl('wifi', _('Guest WiFi')),
			E('div', { 'class': 'w-hv' }, guestName),
			E('div', { 'class': 'w-hm' }, [ hv(_('Band'), bands.length > 1 ? _('Auto 2.4 / 5 GHz') : bands.length ? band(bands[0]) : '—') ])
		];
		let link;
		if (w.paired)
			link = [
				hl('link', _('Link')),
				E('div', { 'class': 'w-hv' }, [ w.location || '—', E('span', { 'class': 'w-hc' }, w.online ? _('Linked') : _('No contact')) ]),
				E('div', { 'class': 'w-hm' }, [ hv(_('Account ID'), w.account || '—') ])
			];
		else {
			const code = E('input', { 'type': 'text', 'maxlength': '14', 'autocomplete': 'off', 'spellcheck': 'false', 'placeholder': _('Connection code'), 'aria-label': _('Connection code'), 'autocapitalize': 'characters' });
			code.addEventListener('input', () => { const v = code.value.toUpperCase(); if (v !== code.value) code.value = v; });
			code.addEventListener('keydown', ev => { if (ev.key == 'Enter') go.click(); });
			const go = btn('h', _('Link'), () => this.follow(_('Linking…'), () => callPair(code.value)));
			link = [ hl('link', _('Link')), E('div', { 'class': 'w-hf' }, [ E('div', { 'class': 'w-in w-cd' }, code), go ]) ];
		}
		return E('section', { 'class': 'w-hero' }, [ left, E('div', { 'class': 'w-hg' }, guest.concat([ E('div', { 'class': 'w-hsep' }) ], link)) ]);
	},

	/* ---- cards ---- */

	devicePanel() {
		const d = this.st.device || {};
		return panel('cpu', _('Device'), '', [
			row(_('Device name'), (this.st.wp && this.st.wp.paired && this.st.wp.device_name) || 'Wiflow Router', { t: 1 }),
			row(_('Model'), d.model_name || 'NR3053', { t: 1 }),
			row(_('Device ID'), d.id || '—', { t: 1 }),
			row(_('Version'), 'Wiflow OS ' + (d.os || '—'), { t: 1 })
		], 'w-half');
	},

	maintenancePanel() {
		const item = (k, b) => E('div', { 'class': 'w-row' }, [ E('div', { 'class': 'w-k' }, k), b ]);
		return panel('layers', _('Maintenance'), '', [
			item(_('Backup'), btn('s', _('Download file'), () => this.backup(), { sm: true })),
			item(_('Restore'), btn('s', _('Choose file'), () => this.restore(), { sm: true })),
			item(_('Flash firmware'), btn('s', _('Choose file'), () => this.flash(), { sm: true })),
			item(_('Router'), btn('d', _('Restart router'), () => this.reboot(), { sm: true }))
		], 'w-half');
	},

	draw() {
		return E('div', { 'class': 'w-setup' }, [
			K.head(_('Setup')),
			this.hero(),
			E('div', { 'class': 'w-gr', 'style': 'margin-top:16px' }, [ this.devicePanel(), this.maintenancePanel() ]),
			E('div', { 'class': 'w-lo' }, btn('d', [ svg('out'), _('Sign out') ], () => { location.href = L.url('admin/logout'); }))
		]);
	},

	redraw() {
		if (this.body) this.body.replaceChildren(this.draw());
	},

	/* ---- link to the Wiflow account ---- */

	/* Pairing runs as a background job on the router: follow it until it ends. */
	follow(title, start) {
		const msg = E('span', {}, _('Starting…'));
		K.dialog(title, K.waitBox(msg), []);
		const deadline = Date.now() + 90000;
		const poll1 = () => new Promise(r => setTimeout(r, 1200)).then(callStatus).then(st => {
			const j = st && st.job;
			if (j && j.state == 'running') {
				msg.textContent = j.message || '…';
				return Date.now() < deadline ? poll1() : null;
			}
			return j;
		}, () => (Date.now() < deadline ? poll1() : null));
		return Promise.resolve(start()).then(r => {
			if (!r || r.ok === false) {
				ui.hideModal();
				ui.addNotification(null, E('p', {}, (r && r.error) || _('Could not start.')), 'danger');
				return;
			}
			return poll1().then(j => {
				ui.hideModal();
				callJobClear();
				if (j && j.state == 'success')
					location.reload();
				else
					ui.addNotification(null, E('p', {}, (j && j.message) || _('The router did not answer. Reload the page in a minute.')), 'danger');
			});
		});
	},

	/* ---- source WiFi: scan, join, connect ---- */

	/* Scan both bands, refreshing every 8 s until stopped or closed. */
	scan() {
		let timer = 0, stopped = false;
		const body = E('div', {}, K.waitBox(_('Starting the scan…')));
		const halt = () => { stopped = true; window.clearTimeout(timer); };
		K.dialog(_('Source WiFi'), body, [ btn('g', _('Close dialog'), () => { halt(); ui.hideModal(); }) ], { wide: true });
		// results are kept by BSSID, an entry that is missed once stays (dimmed) and is dropped after 3 misses
		const cache = {};
		const list = rows => {
			if (!rows.length) { body.replaceChildren(K.waitBox(_('No networks found'))); return; }
			body.replaceChildren(E('div', {}, rows.map(r => E('div', { 'class': 'w-net' + (r.ssid ? '' : ' w-hid') + (r.miss ? ' w-stale' : '') }, [
				E('div', { 'class': 'w-i' }, [
					E('div', { 'class': 'w-n' }, r.ssid || _('Hidden network')),
					E('div', { 'class': 'w-m' }, [ sig(r.signal || -90), E('span', {}, (r.signal || -90) + ' dBm · ' + band(r.band) + ' · ' + encLabel(r.encryption)) ])
				]),
				btn('p', _('Join'), () => { halt(); this.join(r); }, { sm: true })
			]))));
		};
		const run = () => network.getWifiDevices().then(devs => Promise.all(devs.filter(d => bandOf(d.getName())).map(d =>
			d.getScanList().then(l => l.map(r => Object.assign({}, r, { dev: d.getName(), band: bandOf(d.getName()), modes: d.getHTModes() || [] })), () => [])
		))).then(all => {
			if (stopped) return;
			const own = ownSsids(), seen = {};
			[].concat.apply([], all).forEach(r => {
				if (!r.bssid || (r.ssid && own.indexOf(r.ssid) >= 0)) return;
				seen[r.bssid] = 1;
				cache[r.bssid] = Object.assign(r, { miss: 0 });
			});
			Object.keys(cache).forEach(k => { if (!seen[k] && ++cache[k].miss > 3) delete cache[k]; });
			list(Object.keys(cache).map(k => cache[k]).sort((x, y) => (y.signal || -200) - (x.signal || -200)));
		}).catch(() => {}).then(() => { if (!stopped) timer = window.setTimeout(run, 8000); });
		run();
	},

	/* Password, then connect. */
	join(bss) {
		const open = !bss.encryption || !bss.encryption.enabled;
		const hidden = !bss.ssid;
		const nm = hidden ? E('input', { 'type': 'text', 'autocomplete': 'off', 'aria-label': _('Source WiFi name') }) : null;
		const next = key => this.connect(hidden ? Object.assign({}, bss, { ssid: nm.value.trim(), hid: true }) : bss, key);
		if (open && !hidden) return next('');
		const pw = E('input', { 'type': 'password', 'autocomplete': 'off', 'aria-label': _('WPA password') });
		const go = btn('p', _('Connect'), () => next(open ? '' : pw.value));
		const check = () => { go.disabled = (hidden && !nm.value.trim()) || (!open && pw.value.length < 8); };
		pw.addEventListener('input', check);
		if (nm) nm.addEventListener('input', check);
		pw.addEventListener('keydown', ev => { if (ev.key == 'Enter' && !go.disabled) go.click(); });
		check();
		K.dialog(bss.ssid || _('Hidden network'), E('div', { 'class': 'w-fgrid', 'style': 'padding-bottom:12px' }, [].concat(hidden ? [ K.field(_('Source WiFi name'), nm) ] : [], open ? [] : [ K.field(_('WPA password'), pw, { pw: 1 }) ])), [
			btn('g', _('Close dialog'), ui.hideModal), go
		]);
		(nm || pw).focus();
	},

	/* Write the source WiFi (radio, interface, network, firewall zone) and apply at once. */
	stage(bss, key) {
		const mode = encOf(bss.encryption);
		ifaces().filter(i => i.mode == 'sta').forEach(i => uci.remove('wireless', i['.name']));

		const dev = bss.dev;
		uci.unset('wireless', dev, 'disabled');
		uci.set('wireless', dev, 'channel', String(bss.channel));
		// channel width of the source, as the stock "Join network" does it, with the modes this radio offers
		const modes = bss.modes || [];
		if (modes.length) {
			let w = bss.vht_operation ? (bss.vht_operation.channel_width || 20) : (bss.ht_operation && bss.ht_operation.secondary_channel_offset != 'no secondary') ? 40 : 20;
			const pre = bss.band == '2g' ? [ 'HE', 'HT' ] : [ 'HE', 'VHT', 'HT' ];
			let pick = null;
			for (; w >= 20 && !pick; w /= 2)
				for (let i = 0; i < pre.length && !pick; i++)
					if (modes.indexOf(pre[i] + w) >= 0) pick = pre[i] + w;
			if (pick) uci.set('wireless', dev, 'htmode', pick);
		}

		const sid = uci.add('wireless', 'wifi-iface', 'wiflow_src');
		uci.set('wireless', sid, 'device', dev);
		uci.set('wireless', sid, 'mode', 'sta');
		uci.set('wireless', sid, 'network', 'wwan');
		uci.set('wireless', sid, 'ssid', bss.ssid);
		if (bss.hid && bss.bssid) uci.set('wireless', sid, 'bssid', bss.bssid);
		uci.set('wireless', sid, 'encryption', mode);
		if (mode == 'wep-open') { uci.set('wireless', sid, 'key', '1'); uci.set('wireless', sid, 'key1', key); }
		else if (mode != 'none') uci.set('wireless', sid, 'key', key);

		// the network of the source WiFi: DHCP, in the WAN zone, second to the cable
		if (!uci.get('network', 'wwan')) uci.add('network', 'interface', 'wwan');
		uci.set('network', 'wwan', 'proto', 'dhcp');
		uci.set('network', 'wwan', 'metric', '20');
		const wz = uci.sections('firewall', 'zone').find(z => z.name == 'wan');
		if (wz) {
			const nets = L.toArray(wz.network);
			if (nets.indexOf('wwan') < 0)
				uci.set('firewall', wz['.name'], 'network', nets.concat('wwan'));
		}
	},

	/* Connect now and wait while the router restarts its WiFi (the page may lose contact). */
	connect(bss, key) {
		const total = 90;
		const msg = E('span', {}, _('Please wait… %d seconds').format(total));
		K.dialog(_('Connect'), K.waitBox(msg), []);
		const t0 = Date.now();
		const left = () => Math.max(0, total - Math.floor((Date.now() - t0) / 1000));
		const tick = window.setInterval(() => { msg.textContent = _('Please wait… %d seconds').format(left()); }, 1000);
		const finish = () => {
			window.clearInterval(tick);
			uci.unload(CONFIGS);
			return uci.load(CONFIGS).then(() => callStatus().then(s => { this.st = s; }, () => {})).then(() => {
				ui.hideModal();
				this.redraw();
			}, () => { ui.hideModal(); });
		};
		const watch = () => {
			if (left() <= 0) return finish();
			return new Promise(r => setTimeout(r, 3000)).then(callStatus).then(s => {
				if (s.source && s.source.via == 'wifi' && s.internet && s.internet.online) return finish();
				return watch();
			}, watch);
		};
		this.stage(bss, key);
		return uci.save().then(() => uci.callApply(0, false)).then(() => new Promise(r => setTimeout(r, 4000)), () => new Promise(r => setTimeout(r, 4000))).then(watch);
	},

	/* ---- maintenance ---- */

	backup() {
		const f = E('form', { 'method': 'post', 'action': L.env.cgi_base + '/cgi-backup', 'style': 'display:none' }, E('input', { 'type': 'hidden', 'name': 'sessionid', 'value': rpc.getSessionID() }));
		document.body.appendChild(f);
		f.submit();
		f.remove();
	},

	restore() {
		return K.pickFile('/tmp/backup.tar.gz').then(() => {
			confirmBox(_('Restore'), _('The settings in the file replace the settings of this router, then the router restarts.'), _('Restore'), () => {
				K.dialog(_('Restoring…'), K.waitBox(_('The router restarts when finished.')), []);
				fs.exec('/sbin/sysupgrade', [ '--restore-backup', '/tmp/backup.tar.gz' ]).then(() => fs.exec('/sbin/reboot'));
				ui.awaitReconnect(LAN);
			});
		}).catch(e => ui.addNotification(null, E('p', {}, String(e && e.message || e)), 'danger'));
	},

	reboot() {
		confirmBox(_('Restart router'), _('The router restarts. Guests lose Internet for about a minute.'), _('Restart router'), () => {
			K.dialog(_('Restarting…'), K.waitBox(_('Waiting for the router…')), []);
			callReboot().then(() => ui.awaitReconnect());
		}, true);
	},

	flash() {
		return K.pickFile('/tmp/firmware.bin').then(reply => {
			K.dialog(_('Checking the file…'), K.waitBox(_('Checking the file…')), []);
			return Promise.all([ callValidate('/tmp/firmware.bin'), fs.exec('/sbin/sysupgrade', [ '--test', '/tmp/firmware.bin' ]) ]).then(r => [ reply, r[0], r[1] ]);
		}).then(r => {
			const reply = r[0], ok = r[1].valid && r[2].code == 0;
			const keep = E('input', { 'type': 'checkbox' });
			keep.checked = !!r[1].allow_backup;
			keep.disabled = !r[1].allow_backup;
			const go = btn('p', _('Update'), () => {
				K.dialog(_('Updating…'), K.waitBox(_('Do not turn the router off. This takes a few minutes.')), []);
				const keepOn = keep.checked;
				fs.exec('/sbin/sysupgrade', (keepOn ? [] : [ '-n' ]).concat('/tmp/firmware.bin'));
				ui.awaitReconnect(keepOn ? window.location.host : LAN);
			});
			go.disabled = !ok;
			K.dialog(_('Flash firmware'), E('div', {}, [
				E('div', { 'class': 'w-lgl' }, [
					reply.size ? E('div', {}, [ E('b', {}, _('Size')), E('span', {}, '%1024.2mB'.format(reply.size)) ]) : '',
					reply.sha256sum ? E('div', {}, [ E('b', {}, 'SHA256'), E('span', {}, reply.sha256sum) ]) : ''
				]),
				ok ? E('p', { 'style': 'padding-top:12px' }, E('label', {}, [ keep, E('span', {}, _('Keep settings')) ])) : E('p', { 'style': 'padding-top:12px;color:var(--bad)' }, _('This file is not a firmware for this router.'))
			]), [ btn('g', _('Close dialog'), () => fs.remove('/tmp/firmware.bin').finally(ui.hideModal)), go ]);
		}).catch(e => {
			ui.hideModal();
			ui.addNotification(null, E('p', {}, String(e && e.message || e)), 'danger');
		});
	},

	render(st) {
		this.st = st;
		this.body = E('div', {}, this.draw());
		/* Redraw only while nothing is being typed or shown in a dialog. */
		poll.add(() => callStatus().then(n => {
			if (!n || document.body.classList.contains('modal-overlay-active')) return;
			const a = document.activeElement;
			if (a && a.tagName == 'INPUT' && this.body.contains(a)) return;
			this.st = n;
			this.redraw();
		}), 10);
		return this.body;
	},

	handleSave: null, handleSaveApply: null, handleReset: null
});
